//! Writing a backup file and restoring one
//! ([ADR 0041](../../../docs/decisions.md#adr-0041)).
//!
//! A backup is what a relay that had never seen this account would be given:
//! the account document's log, which is always the whole document, and for
//! every note this device syncs its log as it stands plus the whole document
//! as one envelope of this device's own. Attachment variants this device holds
//! go in sealed, as a relay holds them. Nothing in it is readable without the
//! account root, and [`crate::backup`] seals even what a relay would see.
//!
//! A restore is a sync from a relay that happens to be a file: every envelope
//! goes through the same `apply_remote` an arrival does, so nothing that
//! would be refused from a relay is accepted from a file, and nothing is
//! removed. What it brings that this device did not have is then put into
//! this device's own log whole, so the next connection publishes it.

use super::*;
use crate::backup::{BackupReader, BackupWriter, MediaSink, MediaSource, Record};
use std::io::{Read, Seek, SeekFrom, Write};

/// What [`NoteCore::write_backup`] wrote.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BackupReport {
    /// Notes in the file, the account document not counted.
    pub notes: u32,
    /// Attachment variants in the file.
    pub media: u32,
    /// Attachment variants this device does not hold, and the file therefore
    /// lacks. The notes still name them.
    pub missing_media: u32,
    /// Notes whose whole document is larger than one envelope; their log went
    /// in as it is.
    pub too_large: Vec<NoteId>,
    /// Notes this device has no key for; their log went in as it is, which is
    /// what a device that is given the key later needs.
    pub unreachable: Vec<NoteId>,
}

/// What [`NoteCore::restore_backup`] did.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RestoreReport {
    /// Notes the file brought something new to, the ones this device did not
    /// have at all included.
    pub notes: u32,
    /// Notes in the file this device already had all of.
    pub unchanged: u32,
    /// Notes in the file deleted here since, which stay deleted.
    pub deleted: u32,
    /// Attachment variants written.
    pub media: u32,
}

/// Where a restore is in the file.
enum Topic {
    None,
    Account,
    Note(NoteId),
    /// A note that cannot take anything: deleted here since the backup.
    Skipped,
}

impl<D: NoteDoc, S: OpStore, K: Keyring> NoteCore<D, S, K> {
    /// Write a backup of this collection to `out`
    /// ([ADR 0041](../../../docs/decisions.md#adr-0041)).
    ///
    /// `media` returns the sealed bytes of a variant this device holds, and
    /// `None` for one it does not. Only a collection with an account can be
    /// backed up: the file is sealed under the account root, and a local-only
    /// profile has none.
    ///
    /// Writes nothing to the log. The whole of each note is sealed under a
    /// counter this device then never uses again, so the envelope in the file
    /// cannot collide with one it sends later.
    pub fn write_backup<W: Write>(
        &mut self,
        out: W,
        media: &mut MediaSource<'_>,
    ) -> Result<(W, BackupReport)> {
        let root = self.keyring.account_root()?.ok_or(CoreError::NoAccount)?;
        let mut file = BackupWriter::new(out, &root)?;
        let mut report = BackupReport::default();

        // The account first: a restore needs its records and keys before any
        // note means anything.
        file.write(&Record::Topic {
            note: self.account_id,
            account: true,
        })?;
        for raw in self.store.load(self.account_id)? {
            file.write(&Record::Envelope(raw))?;
        }

        for id in self.syncable()? {
            file.write(&Record::Topic {
                note: id,
                account: false,
            })?;
            report.notes += 1;
            // Packages, envelopes under keys not granted yet, and this
            // device's unsent edits: the log as it stands.
            for raw in self.store.load(id)? {
                file.write(&Record::Envelope(raw))?;
            }
            if self.keyring.note_key(id)?.is_none() {
                report.unreachable.push(id);
                continue;
            }
            match self.seal_whole(id)? {
                Some((sealed, envelope)) => {
                    self.reserve(id, &sealed)?;
                    file.write(&Record::Envelope(envelope))?;
                }
                None => report.too_large.push(id),
            }
            for attachment in self.open_note(id)?.attachments {
                let variants = std::iter::once(attachment.media.original.clone())
                    .chain(attachment.media.thumbnail.map(|t| t.media));
                for variant in variants {
                    match media(id, &variant)? {
                        Some(sealed) => {
                            file.write(&Record::Media {
                                note: id,
                                media: variant,
                                sealed,
                            })?;
                            report.media += 1;
                        }
                        None => report.missing_media += 1,
                    }
                }
            }
        }
        let (out, _) = file.finish()?;
        Ok((out, report))
    }

    /// Restore a backup into this collection
    /// ([ADR 0041 §3](../../../docs/decisions.md#adr-0041)).
    ///
    /// The file must open with this collection's account root; another
    /// account's is refused before anything is written. The whole file is read
    /// and checked once before anything is applied, so a damaged or cut-short
    /// file changes nothing. `media` keeps one sealed variant, which it checks
    /// against its descriptor first.
    ///
    /// Adds and never removes: a note deleted here after the backup stays
    /// deleted. What the file brought is put into this device's log whole,
    /// so the next connection publishes it. Call it disconnected.
    pub fn restore_backup<R: Read + Seek>(
        &mut self,
        mut input: R,
        media: &mut MediaSink<'_>,
    ) -> Result<RestoreReport> {
        let root = self.keyring.account_root()?.ok_or(CoreError::NoAccount)?;
        let start = input.stream_position().map_err(storage)?;
        {
            let mut check = BackupReader::open(&mut input, &root)?;
            while check.read_record()?.is_some() {}
        }
        input.seek(SeekFrom::Start(start)).map_err(storage)?;
        let mut file = BackupReader::open(&mut input, &root)?;

        let mut report = RestoreReport::default();
        let mut account_changed = false;
        let mut changed: Vec<NoteId> = Vec::new();
        let mut seen_notes: Vec<NoteId> = Vec::new();
        let mut topic = Topic::None;
        while let Some(record) = file.read_record()? {
            match record {
                Record::Topic { note, account } => {
                    if matches!(topic, Topic::Account) {
                        // Owned notes' keys are in the account document.
                        self.adopt_note_keys()?;
                    }
                    topic = if account {
                        if note != self.account_id {
                            return Err(CoreError::Backup(
                                "This backup belongs to another account. Nothing was restored.",
                            ));
                        }
                        Topic::Account
                    } else if account::is_deleted(self.account.doc.entries(), note) {
                        report.deleted += 1;
                        Topic::Skipped
                    } else {
                        seen_notes.push(note);
                        Topic::Note(note)
                    };
                }
                Record::Envelope(raw) => match topic {
                    Topic::Account => {
                        let env = Envelope::decode(&raw)?;
                        if !self.account.seen.contains(&(env.author, env.counter)) {
                            account_changed = true;
                        }
                        self.apply_remote_account(&raw)?;
                    }
                    Topic::Note(id) => {
                        let new = self.is_new(id, &raw)?;
                        match self.apply_remote(id, &raw) {
                            Ok(_) | Err(CoreError::AccessPending) => {}
                            // Deleted by the account document the file
                            // itself brought: it stays deleted.
                            Err(CoreError::UnknownNote(_)) => {
                                topic = Topic::Skipped;
                                seen_notes.retain(|n| *n != id);
                                report.deleted += 1;
                                continue;
                            }
                            Err(e) => return Err(e),
                        }
                        if new && !changed.contains(&id) {
                            changed.push(id);
                        }
                    }
                    Topic::Skipped => {}
                    Topic::None => {
                        return Err(CoreError::Backup(
                            "This backup file is damaged or incomplete.",
                        ))
                    }
                },
                Record::Media {
                    note,
                    media: variant,
                    sealed,
                } => {
                    if account::is_deleted(self.account.doc.entries(), note) {
                        continue;
                    }
                    media(note, &variant, &sealed)?;
                    report.media += 1;
                }
                Record::End(_) => {}
            }
        }
        if matches!(topic, Topic::Account) {
            self.adopt_note_keys()?;
        }

        // A note someone shared with this person opens with the key in its
        // package, which a connection takes up once the relay's backlog has
        // settled. The relay may be gone, and the file is the backlog: take
        // the key up here. Only for a note this device has no key for, and
        // only the switch to the granted key: an owner's settling (building
        // packages, making removals) still waits for a relay.
        for id in &seen_notes {
            if self.keyring.note_key(*id)?.is_none()
                && self.switch_if_needed(*id)?.is_some()
                && !changed.contains(id)
            {
                changed.push(*id);
            }
        }

        // Publish what came from the file as this device's own, whole: the
        // relay this collection syncs with may never have had it.
        if account_changed {
            let snapshot = self.seal_account_snapshot()?;
            self.store
                .replace_log(self.account_id, std::slice::from_ref(&snapshot))?;
        }
        for id in &changed {
            if self.keyring.note_key(*id)?.is_some() {
                self.append_whole(*id)?;
            }
        }
        report.notes = changed.len() as u32;
        report.unchanged = seen_notes.iter().filter(|id| !changed.contains(id)).count() as u32;
        self.refresh_library();
        Ok(report)
    }

    /// Whether `raw` is an envelope this device has not applied to note `id`.
    fn is_new(&mut self, id: NoteId, raw: &[u8]) -> Result<bool> {
        let env = Envelope::decode(raw)?;
        if env.kind != EnvelopeKind::Update || self.keyring.note_key(id)?.is_none() {
            // Packages and envelopes waiting for a key change nothing that
            // reads until the next settle, which a connection brings.
            return Ok(false);
        }
        if self.record(id).is_none() {
            return Ok(false);
        }
        self.ensure_open(id)?;
        Ok(self
            .open
            .get(&id)
            .is_none_or(|note| !note.seen.contains(&(env.author, env.counter))))
    }
}

fn storage(e: std::io::Error) -> CoreError {
    CoreError::Storage(e.to_string())
}
