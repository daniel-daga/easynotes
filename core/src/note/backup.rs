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
//!
//! Both are made of parts, because a caller with a disk holds the core behind
//! a lock that the screens need too. What needs the core
//! ([`NoteCore::write_backup_notes`], [`NoteCore::apply_backup`]) is separate
//! from copying attachments, which can take minutes and needs only the file
//! and the media store. In the file the attachments therefore come after every
//! note. The format does not mind: each names the note it belongs to, and
//! files from before have them between the notes.

use super::*;
use crate::attachment::MediaRef;
use crate::backup::{BackupReader, BackupWriter, MediaSink, MediaSource, Record};
use crate::ids::MediaObjectId;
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
    /// Holds one attachment variant in memory at a time. The parts it is made
    /// of let a caller do better: [`NoteCore::backup_writer`],
    /// [`NoteCore::write_backup_notes`], then the variants.
    pub fn write_backup<W: Write>(
        &mut self,
        out: W,
        media: &mut MediaSource<'_>,
    ) -> Result<(W, BackupReport)> {
        let mut file = self.backup_writer(out)?;
        let (mut report, variants) = self.write_backup_notes(&mut file)?;
        for (note, variant) in variants {
            match media(note, &variant)? {
                Some(sealed) => {
                    file.write(&Record::Media {
                        note,
                        media: variant,
                    })?;
                    file.media_bytes(&sealed)?;
                    report.media += 1;
                }
                None => report.missing_media += 1,
            }
        }
        let (out, _) = file.finish()?;
        Ok((out, report))
    }

    /// Start a backup file of this collection, sealed under its account root.
    pub fn backup_writer<W: Write>(&self, out: W) -> Result<BackupWriter<W>> {
        let root = self.keyring.account_root()?.ok_or(CoreError::NoAccount)?;
        BackupWriter::new(out, &root)
    }

    /// Write everything but the attachments to a backup file, and return the
    /// attachment variants the notes in it name, for the caller to add those
    /// it holds, count both kinds in the report, and finish the file.
    ///
    /// Writes nothing to the log. The whole of each note is sealed under a
    /// counter this device then never uses again, so the envelope in the file
    /// cannot collide with one it sends later.
    pub fn write_backup_notes<W: Write>(
        &mut self,
        file: &mut BackupWriter<W>,
    ) -> Result<(BackupReport, Vec<(NoteId, MediaRef)>)> {
        let mut report = BackupReport::default();
        let mut variants = Vec::new();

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
                variants.push((id, attachment.media.original));
                if let Some(thumbnail) = attachment.media.thumbnail {
                    variants.push((id, thumbnail.media));
                }
            }
        }
        Ok((report, variants))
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
    ///
    /// Holds one attachment variant in memory at a time; see
    /// [`NoteCore::apply_backup`] for the parts it is made of.
    pub fn restore_backup<R: Read + Seek>(
        &mut self,
        mut input: R,
        media: &mut MediaSink<'_>,
    ) -> Result<RestoreReport> {
        let start = input.stream_position().map_err(storage)?;
        let mut check = self.backup_reader(&mut input)?;
        while check.read_record()?.is_some() {}
        input.seek(SeekFrom::Start(start)).map_err(storage)?;
        let (report, wanted) = self.apply_backup(&mut self.backup_reader(&mut input)?)?;
        if !wanted.is_empty() {
            input.seek(SeekFrom::Start(start)).map_err(storage)?;
            let mut file = self.backup_reader(&mut input)?;
            while let Some(record) = file.read_record()? {
                let Record::Media {
                    note,
                    media: variant,
                } = record
                else {
                    continue;
                };
                if wanted.contains(&(note, variant.object)) {
                    let sealed = file.read_media(variant.sealed_len() as usize)?;
                    media(note, &variant, &sealed)?;
                }
            }
        }
        Ok(report)
    }

    /// Open a backup file with this collection's account root; another
    /// account's is refused.
    pub fn backup_reader<R: Read>(&self, input: R) -> Result<BackupReader<R>> {
        let root = self.keyring.account_root()?.ok_or(CoreError::NoAccount)?;
        BackupReader::open(input, &root)
    }

    /// Apply everything in a backup file but the attachments, and return which
    /// attachment variants in it belong here: all but those of a deleted note.
    ///
    /// The caller has read `file` to its end once before, so that a damaged
    /// one changes nothing, and reads it once more for the variants.
    pub fn apply_backup<R: Read>(
        &mut self,
        file: &mut BackupReader<R>,
    ) -> Result<(RestoreReport, HashSet<(NoteId, MediaObjectId)>)> {
        let mut wanted = HashSet::new();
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
                Record::Media { note, media } => {
                    if !account::is_deleted(self.account.doc.entries(), note) {
                        wanted.insert((note, media.object));
                    }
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
        report.media = wanted.len() as u32;
        self.refresh_library();
        Ok((report, wanted))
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
