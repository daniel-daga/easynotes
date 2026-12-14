//! Reseeding: getting ready to give an empty relay everything this device has
//! ([ADR 0040](../../../docs/decisions.md#adr-0040)).
//!
//! A device that has synced for a while no longer holds its notes in a form
//! that resends itself. Compaction keeps only what the relay has not
//! acknowledged ([`NoteCore::compact`]), and the rest lives in a snapshot row
//! that nothing sends. That is right for as long as the relay keeps what it
//! acknowledged, and wrong the moment the account moves to a relay that has
//! never seen it — or the old one is gone.
//!
//! [`NoteCore::reseed`] puts it right without touching the relay: for the
//! account document and every note this device syncs, it writes the whole
//! document into the log as one fresh envelope of this device's own, rewinds
//! the sync cursor so the outbox derived from the log ([ADR 0004](../../../docs/decisions.md#adr-0004))
//! holds it again, marks every access package as not on the relay so it is
//! sent again whoever made it, and forgets that the old relay purged the
//! topic. The next connection — to any relay — then uploads the account first
//! and each note after it, through the sync engine as it already is.
//!
//! Nothing here can lose anything. The log only grows, the snapshot envelope
//! says what the document already says, and the core deduplicates on
//! `(author, counter)` and the CRDT merges what it already contains. Running it
//! twice is safe, which is what makes a move that a crash interrupted
//! resumable: do it again.

use super::*;
use crate::crypto::MAX_ENVELOPE_BYTES;

/// What [`NoteCore::reseed`] did, note by note.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ReseedReport {
    /// Whether there was anything to reseed. False on a device with no
    /// account, which syncs nothing and has nothing a relay could take.
    pub account: bool,
    /// Notes whose whole document is now in the outbox.
    pub notes: Vec<NoteId>,
    /// Notes this device has a record for and no key: a guest's device that
    /// never received the package granting one. Their packages are queued
    /// again, which is how another device that has the key can supply the
    /// rest.
    pub unreachable: Vec<NoteId>,
    /// Notes whose whole document is larger than one envelope may be, so it
    /// cannot be sent as one. What this device has in its log is still queued.
    pub too_large: Vec<NoteId>,
    /// Notes whose own updates are held back until a removal is made
    /// ([ADR 0023](../../../docs/decisions.md#adr-0023)). Their snapshot is
    /// in the log and goes once the removal has.
    pub held_back: Vec<NoteId>,
}

impl<D: NoteDoc, S: OpStore, K: Keyring> NoteCore<D, S, K> {
    /// Make the next connection give a relay everything this device holds, as
    /// if that relay had never seen any of it
    /// ([ADR 0040](../../../docs/decisions.md#adr-0040)).
    ///
    /// The caller disconnects first, and connects to wherever the account is
    /// going afterwards. Connecting to the same relay again is harmless: it
    /// sends what that relay already has, which it stores and every device
    /// ignores.
    pub fn reseed(&mut self) -> Result<ReseedReport> {
        let mut report = ReseedReport::default();
        if !self.has_account() {
            // A local-only profile syncs nothing, so no relay could take
            // anything from it.
            return Ok(report);
        }

        // The whole account document as one envelope with a counter above
        // every one this device has used, in place of the log — what account
        // compaction already does (ADR 0012), and atomic for the same reason.
        // Every other device's edits are in it, and nothing else in this log is
        // ever needed again.
        let snapshot = self.seal_account_snapshot()?;
        self.store
            .replace_log(self.account_id, std::slice::from_ref(&snapshot))?;
        self.rewind(self.account_id)?;
        report.account = true;

        for id in self.syncable()? {
            self.rewind(id)?;
            if self.keyring.note_key(id)?.is_none() {
                report.unreachable.push(id);
                continue;
            }
            self.ensure_open(id)?;
            let identity = &self.identity;
            let note = self
                .open
                .get_mut(&id)
                .ok_or_else(|| CoreError::UnknownNote(id.encode()))?;
            let counter = note.next_counter;
            let sealed =
                match Envelope::seal(identity, id, &note.key, counter, &note.doc.snapshot()) {
                    Ok(sealed) => sealed,
                    Err(CoreError::TooLarge { .. }) => {
                        report.too_large.push(id);
                        continue;
                    }
                    Err(e) => return Err(e),
                };
            let author = sealed.author;
            let envelope = sealed.encode();
            if envelope.len() > MAX_ENVELOPE_BYTES {
                report.too_large.push(id);
                continue;
            }
            note.next_counter += 1;
            note.seen.insert((author, counter));
            self.store.append(id, &envelope)?;
            self.store
                .put_meta(id, NEXT_COUNTER, &(counter + 1).to_be_bytes())?;
            if self.holds_back(id)? {
                report.held_back.push(id);
            }
            report.notes.push(id);
        }
        Ok(report)
    }

    /// Forget everything this device knows about a relay's copy of `id`: where
    /// its cursor was, which of this device's envelopes it acknowledged, which
    /// packages it holds, and whether it purged the topic.
    fn rewind(&mut self, id: NoteId) -> Result<()> {
        self.set_sync_cursor(id, SyncCursor::default())?;
        let mut ledger = self.ledger(id)?;
        if ledger.packages.values().any(|entry| entry.on_relay) {
            for entry in ledger.packages.values_mut() {
                entry.on_relay = false;
            }
            self.store.put_meta(id, ACCESS, &ledger.encode())?;
        }
        if self.is_gone(id)? {
            // Empty rather than absent: the store has no way to remove one
            // row, and `is_gone` reads an empty value as not gone.
            self.store.put_meta(id, GONE, &[])?;
        }
        Ok(())
    }
}
