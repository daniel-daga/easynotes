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

/// What a move would take, counted before anything is written
/// ([`NoteCore::move_preview`]).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct MovePreview {
    /// Notes whose whole document would go.
    pub notes: Vec<NoteId>,
    /// Of those, the ones anyone besides this person is in: they go with
    /// their members, who stay on the old relay until they move too.
    pub shared: Vec<NoteId>,
    /// Notes this device has a record for and no key, as in
    /// [`ReseedReport::unreachable`].
    pub unreachable: Vec<NoteId>,
}

/// What [`NoteCore::old_relay_plan`] found.
#[derive(Clone, Debug, Default)]
pub struct OldRelayPlan {
    /// What to purge from the old relay, in order: the notes, then the
    /// account document, which is there only if the new relay has it.
    pub purge: Vec<PurgeTarget>,
    /// Notes the new relay has not acknowledged yet. While there are any,
    /// nothing should be purged.
    pub waiting: Vec<NoteId>,
    /// Notes that stay because someone else is, or is being, let in.
    pub shared: Vec<NoteId>,
    /// Notes that stay because the new relay was not sent them whole.
    pub too_large: Vec<NoteId>,
    /// Every attachment in the notes to purge: the new relay must hold their
    /// bytes before the old one forgets them.
    pub media: Vec<(NoteId, crate::attachment::Media)>,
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
            if !self.append_whole(id)? {
                report.too_large.push(id);
                continue;
            }
            if self.holds_back(id)? {
                report.held_back.push(id);
            }
            report.notes.push(id);
        }
        Ok(report)
    }

    /// What [`NoteCore::reseed`] would take to the new relay, read without
    /// writing anything, for the move to say before it is made
    /// ([ADR 0040 §7](../../../docs/decisions.md#adr-0040)).
    pub fn move_preview(&mut self) -> Result<MovePreview> {
        let mut preview = MovePreview::default();
        if !self.has_account() {
            return Ok(preview);
        }
        for id in self.syncable()? {
            if self.keyring.note_key(id)?.is_none() {
                preview.unreachable.push(id);
                continue;
            }
            // A note with no record yet has no one else in it.
            if self.people(id).is_ok_and(|people| people.shared) {
                preview.shared.push(id);
            }
            preview.notes.push(id);
        }
        Ok(preview)
    }

    /// Put the whole of note `id` into its log as one envelope of this
    /// device's own, so that the outbox holds all of it. False, with nothing
    /// written, when that is larger than an envelope may be.
    pub(super) fn append_whole(&mut self, id: NoteId) -> Result<bool> {
        let Some((sealed, envelope)) = self.seal_whole(id)? else {
            return Ok(false);
        };
        self.reserve(id, &sealed)?;
        self.store.append(id, &envelope)?;
        Ok(true)
    }

    /// Spend the counter `sealed` was sealed under, so that it is never sealed
    /// under again, whether or not the envelope goes into the log.
    pub(super) fn reserve(&mut self, id: NoteId, sealed: &Envelope) -> Result<()> {
        let (author, counter) = (sealed.author, sealed.counter);
        let note = self
            .open
            .get_mut(&id)
            .ok_or_else(|| CoreError::UnknownNote(id.encode()))?;
        note.next_counter = note.next_counter.max(counter + 1);
        note.seen.insert((author, counter));
        self.store
            .put_meta(id, NEXT_COUNTER, &(counter + 1).to_be_bytes())
    }

    /// The whole of note `id` as one envelope of this device's own, under its
    /// next counter, sealed and encoded; `None` when that is larger than an
    /// envelope may be. Nothing is written.
    pub(super) fn seal_whole(&mut self, id: NoteId) -> Result<Option<(Envelope, Vec<u8>)>> {
        self.ensure_open(id)?;
        let note = self
            .open
            .get(&id)
            .ok_or_else(|| CoreError::UnknownNote(id.encode()))?;
        let sealed = match Envelope::seal(
            &self.identity,
            id,
            &note.key,
            note.next_counter,
            &note.doc.snapshot(),
        ) {
            Ok(sealed) => sealed,
            Err(CoreError::TooLarge { .. }) => return Ok(None),
            Err(e) => return Err(e),
        };
        let envelope = sealed.encode();
        if envelope.len() > MAX_ENVELOPE_BYTES {
            return Ok(None);
        }
        Ok(Some((sealed, envelope)))
    }

    /// What may go from the relay this account has moved away from, once the
    /// relay it moved to holds it
    /// ([ADR 0040 §6](../../../docs/decisions.md#adr-0040)).
    ///
    /// Only what nobody else reads there and the new relay has whole: the
    /// notes this person owns and shares with nobody, each acknowledged by the
    /// relay this device syncs with now, and then the account document. A
    /// shared note stays, because a member who has not moved still reads it
    /// there; so does a note whose whole document did not fit one envelope,
    /// because the new relay was never sent all of it. A note the new relay
    /// has not acknowledged is in [`OldRelayPlan::waiting`], and while any is,
    /// nothing should go.
    ///
    /// Call it while connected to the new relay: "acknowledged" means by
    /// whichever relay this device last synced with.
    pub fn old_relay_plan(&mut self) -> Result<OldRelayPlan> {
        let mut plan = OldRelayPlan::default();
        if !self.has_account() {
            return Ok(plan);
        }
        let invited: HashSet<NoteId> = self.invites()?.into_iter().map(|i| i.note).collect();
        let mut account = None;
        for target in self.purge_plan()? {
            let id = target.note;
            if target.account {
                account = Some(target);
                continue;
            }
            if account::is_deleted(self.account.doc.entries(), id) {
                continue;
            }
            let people = self.people(id)?;
            if people.shared || !people.adding.is_empty() || invited.contains(&id) {
                plan.shared.push(id);
                continue;
            }
            if self.keyring.note_key(id)?.is_none() || !self.acknowledged(id)? {
                plan.waiting.push(id);
                continue;
            }
            if self.seal_whole(id)?.is_none() {
                plan.too_large.push(id);
                continue;
            }
            let view = self.open_note(id)?;
            plan.media
                .extend(view.attachments.into_iter().map(|a| (id, a.media)));
            plan.purge.push(target);
        }
        if let Some(account) = account {
            if self.acknowledged(account.note)? {
                plan.purge.push(account);
            } else {
                plan.waiting.push(account.note);
            }
        }
        Ok(plan)
    }

    /// The documents with something of this device's own that the relay it
    /// syncs with has not acknowledged, the account document included: what a
    /// device bringing a collection into another profile of the same account
    /// waits for before it lets go ([ADR 0040 §9](../../../docs/decisions.md#adr-0040)).
    /// A note this device has no key for has nothing of its own to send.
    pub fn left_to_send(&self) -> Result<Vec<NoteId>> {
        let mut left = Vec::new();
        let mut documents = self.syncable()?;
        documents.extend(self.account_id());
        for id in documents {
            let account = Some(id) == self.account_id();
            if !account && self.keyring.note_key(id)?.is_none() {
                continue;
            }
            let cursor = self.sync_cursor(id)?;
            if self.holds_back(id)? || !self.unsent(id, cursor.sent_upto)?.is_empty() {
                left.push(id);
            }
        }
        Ok(left)
    }

    /// Whether the relay this device syncs with has acknowledged everything
    /// of its own in `id`, the reseeded whole included.
    fn acknowledged(&self, id: NoteId) -> Result<bool> {
        let cursor = self.sync_cursor(id)?;
        Ok(cursor.last_seq > 0
            && cursor.sent_upto.is_some()
            && !self.holds_back(id)?
            && self.unsent(id, cursor.sent_upto)?.is_empty())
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
