//! The backup file: what a relay would hold, in a file that only the twelve
//! words open ([ADR 0041](../../docs/decisions.md#adr-0041)).
//!
//! This module is the container and nothing else. [`crate::note::NoteCore`]
//! decides what goes in ([`crate::note::NoteCore::write_backup`]) and what a
//! restore does with it ([`crate::note::NoteCore::restore_backup`]).
//!
//! Neither side ever holds more than a frame and one record, and an attachment
//! passes through in pieces ([`BackupWriter::media_bytes`],
//! [`BackupReader::read_media`]) rather than as a record's contents, so what a
//! backup costs in memory does not grow with the attachments in it.
//!
//! # Layout
//!
//! ```text
//! header  = MAGIC | version (1 byte) | salt (32 bytes)
//! frame*  = nonce (24) | XChaCha20-Poly1305(plaintext, aad) incl. tag (16)
//! aad     = header | frame index (u64 BE) | last (1 byte)
//! ```
//!
//! Every frame but the last holds exactly [`FRAME_PLAIN`] bytes of plaintext;
//! the last holds at most that, and may hold none. The plaintext, frames laid
//! end to end, is a sequence of records ending in [`Record::End`], after which
//! nothing may follow. Binding the index and the last-frame flag into every
//! frame refuses reordering, splicing and truncation; requiring `End` refuses
//! a file whose last frame was dropped along with the flag's meaning.
//!
//! The file key is `HKDF-SHA256(salt, account root, INFO)`. The clear header
//! names no account, so two backups of one account cannot be linked without
//! the words.

use crate::account::AccountRoot;
use crate::attachment::MediaRef;
use crate::crypto::{random_bytes, MAX_ENVELOPE_BYTES};
use crate::error::{CoreError, Result};
use crate::ids::NoteId;
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use hkdf::Hkdf;
use sha2::Sha256;
use std::io::{Read, Write};

/// What every backup file starts with.
pub const MAGIC: &[u8] = b"EASYNOTES-BACKUP\n";
/// The format this build writes. A later build keeps a reader for every
/// version it ever wrote ([ADR 0029](../../docs/decisions.md#adr-0029)).
pub const VERSION: u8 = 1;
/// Plaintext per frame.
pub const FRAME_PLAIN: usize = 64 * 1024;

const INFO: &[u8] = b"easynotes/backup-file/v1";
const SALT_LEN: usize = 32;
const NONCE_LEN: usize = 24;
const TAG_LEN: usize = 16;
const HEADER_LEN: usize = MAGIC.len() + 1 + SALT_LEN;
const FRAME_SEALED: usize = NONCE_LEN + FRAME_PLAIN + TAG_LEN;
/// The largest attachment variant a backup carries. Well above what any
/// attachment may be (ADR 0027), and low enough that a damaged length cannot
/// ask for an allocation that takes the device down.
const MAX_MEDIA_BYTES: u64 = 1 << 30;

const TAG_TOPIC: u8 = 1;
const TAG_ENVELOPE: u8 = 2;
const TAG_MEDIA: u8 = 3;
const TAG_END: u8 = 4;

fn damaged() -> CoreError {
    CoreError::Backup("This backup file is damaged or incomplete.")
}

fn wrong_size() -> CoreError {
    CoreError::Crypto("an attachment is not the size it says")
}

fn io(e: std::io::Error) -> CoreError {
    CoreError::Storage(e.to_string())
}

/// One record of a backup.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Record {
    /// The envelopes that follow, up to the next `Topic`, are this document's.
    /// The account document comes first.
    Topic { note: NoteId, account: bool },
    /// One envelope, exactly as a relay would hold it.
    Envelope(Vec<u8>),
    /// One sealed attachment variant follows, exactly as a relay would hold
    /// it: [`MediaRef::sealed_len`] bytes, written with
    /// [`BackupWriter::media_bytes`] and read with
    /// [`BackupReader::read_media`].
    Media { note: NoteId, media: MediaRef },
    /// The end: how much came before it. A file without one is refused.
    End(Counts),
}

/// What a backup holds, counted.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    pub topics: u64,
    pub envelopes: u64,
    pub media: u64,
}

impl Counts {
    fn count(&mut self, record: &Record) {
        match record {
            Record::Topic { .. } => self.topics += 1,
            Record::Envelope(_) => self.envelopes += 1,
            Record::Media { .. } => self.media += 1,
            Record::End(_) => {}
        }
    }
}

fn cipher(root: &AccountRoot, salt: &[u8; SALT_LEN]) -> XChaCha20Poly1305 {
    let mut key = [0u8; 32];
    Hkdf::<Sha256>::new(Some(salt), root.as_bytes())
        .expand(INFO, &mut key)
        .expect("32 bytes is a valid HKDF-SHA256 output length");
    XChaCha20Poly1305::new((&key).into())
}

fn aad(header: &[u8], index: u64, last: bool) -> Vec<u8> {
    let mut aad = Vec::with_capacity(header.len() + 9);
    aad.extend_from_slice(header);
    aad.extend_from_slice(&index.to_be_bytes());
    aad.push(last as u8);
    aad
}

/// Gives the sealed bytes of an attachment variant a device holds, `None` for
/// one it does not.
pub type MediaSource<'a> = dyn FnMut(NoteId, &MediaRef) -> Result<Option<Vec<u8>>> + 'a;
/// Keeps one sealed attachment variant from a backup, checking it against its
/// descriptor first.
pub type MediaSink<'a> = dyn FnMut(NoteId, &MediaRef, &[u8]) -> Result<()> + 'a;

/// Writes a backup as it goes, frame by frame.
pub struct BackupWriter<W: Write> {
    out: W,
    cipher: XChaCha20Poly1305,
    header: Vec<u8>,
    plain: Vec<u8>,
    index: u64,
    counts: Counts,
    /// What [`Record::Media`] announced and [`BackupWriter::media_bytes`] has
    /// not been given yet.
    media_left: u64,
}

impl<W: Write> BackupWriter<W> {
    /// Start a backup sealed for the account `root` opens.
    pub fn new(mut out: W, root: &AccountRoot) -> Result<Self> {
        let mut salt = [0u8; SALT_LEN];
        random_bytes(&mut salt);
        let mut header = Vec::with_capacity(HEADER_LEN);
        header.extend_from_slice(MAGIC);
        header.push(VERSION);
        header.extend_from_slice(&salt);
        out.write_all(&header).map_err(io)?;
        Ok(Self {
            out,
            cipher: cipher(root, &salt),
            header,
            plain: Vec::with_capacity(FRAME_PLAIN),
            index: 0,
            counts: Counts::default(),
            media_left: 0,
        })
    }

    /// Add one record. [`Record::End`] is written by [`BackupWriter::finish`],
    /// and the bytes a [`Record::Media`] announces by
    /// [`BackupWriter::media_bytes`], before anything else may follow.
    pub fn write(&mut self, record: &Record) -> Result<()> {
        self.media_complete()?;
        match record {
            Record::Topic { note, account } => {
                self.put(&[TAG_TOPIC])?;
                self.put(note.as_bytes())?;
                self.put(&[*account as u8])?;
            }
            Record::Envelope(bytes) => {
                if bytes.len() > MAX_ENVELOPE_BYTES {
                    return Err(CoreError::TooLarge {
                        limit: MAX_ENVELOPE_BYTES,
                    });
                }
                self.put(&[TAG_ENVELOPE])?;
                self.put(&(bytes.len() as u32).to_be_bytes())?;
                self.put(bytes)?;
            }
            Record::Media { note, media } => {
                let len = media.sealed_len();
                if len > MAX_MEDIA_BYTES {
                    return Err(wrong_size());
                }
                let described =
                    serde_json::to_vec(media).map_err(|e| CoreError::Storage(e.to_string()))?;
                self.put(&[TAG_MEDIA])?;
                self.put(note.as_bytes())?;
                self.put(&(described.len() as u32).to_be_bytes())?;
                self.put(&described)?;
                self.put(&len.to_be_bytes())?;
                self.media_left = len;
            }
            Record::End(_) => {
                return Err(CoreError::Crypto("a backup ends with finish"));
            }
        }
        self.counts.count(record);
        Ok(())
    }

    /// The next piece of the attachment variant the last record announced, of
    /// any length; the pieces together are exactly as long as it said.
    pub fn media_bytes(&mut self, sealed: &[u8]) -> Result<()> {
        self.media_left = self
            .media_left
            .checked_sub(sealed.len() as u64)
            .ok_or_else(wrong_size)?;
        self.put(sealed)
    }

    fn media_complete(&self) -> Result<()> {
        match self.media_left {
            0 => Ok(()),
            _ => Err(wrong_size()),
        }
    }

    /// Write [`Record::End`] and the last frame, and hand back the output.
    pub fn finish(mut self) -> Result<(W, Counts)> {
        self.media_complete()?;
        let counts = self.counts;
        self.put(&[TAG_END])?;
        for n in [counts.topics, counts.envelopes, counts.media] {
            self.put(&n.to_be_bytes())?;
        }
        let rest = std::mem::take(&mut self.plain);
        self.seal(&rest, true)?;
        self.out.flush().map_err(io)?;
        Ok((self.out, counts))
    }

    /// Buffer plaintext, sealing every full frame. A frame is sealed only once
    /// more is known to follow it, so the one [`BackupWriter::finish`] seals
    /// is always the last.
    fn put(&mut self, mut bytes: &[u8]) -> Result<()> {
        while !bytes.is_empty() {
            if self.plain.len() == FRAME_PLAIN {
                let full = std::mem::replace(&mut self.plain, Vec::with_capacity(FRAME_PLAIN));
                self.seal(&full, false)?;
            }
            let take = (FRAME_PLAIN - self.plain.len()).min(bytes.len());
            self.plain.extend_from_slice(&bytes[..take]);
            bytes = &bytes[take..];
        }
        Ok(())
    }

    fn seal(&mut self, plain: &[u8], last: bool) -> Result<()> {
        let mut nonce = [0u8; NONCE_LEN];
        random_bytes(&mut nonce);
        let aad = aad(&self.header, self.index, last);
        let sealed = self
            .cipher
            .encrypt(
                XNonce::from_slice(&nonce),
                Payload {
                    msg: plain,
                    aad: &aad,
                },
            )
            .map_err(|_| CoreError::Crypto("could not seal a backup frame"))?;
        self.out.write_all(&nonce).map_err(io)?;
        self.out.write_all(&sealed).map_err(io)?;
        self.index += 1;
        Ok(())
    }
}

/// Reads a backup back, record by record. Nothing is returned that has not
/// opened under the account's key.
pub struct BackupReader<R: Read> {
    input: R,
    cipher: XChaCha20Poly1305,
    header: Vec<u8>,
    plain: Vec<u8>,
    at: usize,
    index: u64,
    /// The first byte of the next frame, read to learn that there is one.
    carry: Option<u8>,
    last_seen: bool,
    ended: bool,
    counts: Counts,
    /// What is left of the attachment variant the last record announced.
    media_left: u64,
}

impl<R: Read> BackupReader<R> {
    /// Open a backup with the account `root`. A file that is not a backup, of
    /// a version this build cannot read, or of another account is refused here,
    /// before any record is returned: the first frame either opens or it does
    /// not.
    pub fn open(mut input: R, root: &AccountRoot) -> Result<Self> {
        let mut header = vec![0u8; HEADER_LEN];
        read_up_to(&mut input, &mut header)
            .and_then(|n| {
                if n == HEADER_LEN {
                    Ok(())
                } else {
                    Err(damaged())
                }
            })
            .map_err(|_| CoreError::Backup("This is not an EasyNotes backup file."))?;
        if &header[..MAGIC.len()] != MAGIC {
            return Err(CoreError::Backup("This is not an EasyNotes backup file."));
        }
        if header[MAGIC.len()] != VERSION {
            return Err(CoreError::Backup(
                "This backup was made by a newer version of EasyNotes. Update the app to restore it.",
            ));
        }
        let salt: [u8; SALT_LEN] = header[MAGIC.len() + 1..]
            .try_into()
            .expect("the header ends with the salt");
        let mut reader = Self {
            input,
            cipher: cipher(root, &salt),
            header,
            plain: Vec::new(),
            at: 0,
            index: 0,
            carry: None,
            last_seen: false,
            ended: false,
            counts: Counts::default(),
            media_left: 0,
        };
        reader.next_frame().map_err(|e| match e {
            CoreError::Backup(_) if reader.index == 0 => CoreError::Backup(
                "This backup belongs to another account, or is damaged. Nothing was restored.",
            ),
            e => e,
        })?;
        Ok(reader)
    }

    /// The next record, or `None` after [`Record::End`]. The counts in `End`
    /// are checked against what came before it. Whatever
    /// [`BackupReader::read_media`] was not asked for of a [`Record::Media`]
    /// is passed over, but still has to open.
    pub fn read_record(&mut self) -> Result<Option<Record>> {
        if self.ended {
            return Ok(None);
        }
        while !self.read_media(FRAME_PLAIN)?.is_empty() {}
        let tag = self.take(1)?[0];
        let record = match tag {
            TAG_TOPIC => {
                let note = NoteId::from_bytes(self.take(16)?.try_into().expect("16 bytes"));
                let account = match self.take(1)?[0] {
                    0 => false,
                    1 => true,
                    _ => return Err(damaged()),
                };
                Record::Topic { note, account }
            }
            TAG_ENVELOPE => {
                let len = u32::from_be_bytes(self.take(4)?.try_into().expect("4 bytes")) as usize;
                if len > MAX_ENVELOPE_BYTES {
                    return Err(damaged());
                }
                Record::Envelope(self.take(len)?)
            }
            TAG_MEDIA => {
                let note = NoteId::from_bytes(self.take(16)?.try_into().expect("16 bytes"));
                let len = u32::from_be_bytes(self.take(4)?.try_into().expect("4 bytes")) as usize;
                if len > 4096 {
                    return Err(damaged());
                }
                let media: MediaRef =
                    serde_json::from_slice(&self.take(len)?).map_err(|_| damaged())?;
                let len = u64::from_be_bytes(self.take(8)?.try_into().expect("8 bytes"));
                if len > MAX_MEDIA_BYTES || len != media.sealed_len() {
                    return Err(damaged());
                }
                self.media_left = len;
                Record::Media { note, media }
            }
            TAG_END => {
                let mut said = [0u64; 3];
                for n in &mut said {
                    *n = u64::from_be_bytes(self.take(8)?.try_into().expect("8 bytes"));
                }
                let said = Counts {
                    topics: said[0],
                    envelopes: said[1],
                    media: said[2],
                };
                // Nothing after the end: not in this frame, and no frame after
                // it.
                if said != self.counts || self.at != self.plain.len() || !self.last_seen {
                    return Err(damaged());
                }
                self.ended = true;
                return Ok(Some(Record::End(said)));
            }
            _ => return Err(damaged()),
        };
        self.counts.count(&record);
        Ok(Some(record))
    }

    /// The next `max` bytes of the attachment variant the last record
    /// announced; fewer only at its end, and none after it. The digest in its
    /// descriptor is for whoever keeps the bytes to check.
    pub fn read_media(&mut self, max: usize) -> Result<Vec<u8>> {
        let n = self.media_left.min(max as u64);
        let piece = self.take(n as usize)?;
        self.media_left -= n;
        Ok(piece)
    }

    /// `n` bytes of plaintext, across frames.
    fn take(&mut self, n: usize) -> Result<Vec<u8>> {
        let mut out = Vec::with_capacity(n.min(FRAME_PLAIN * 4));
        while out.len() < n {
            if self.at == self.plain.len() {
                if self.last_seen {
                    return Err(damaged());
                }
                self.next_frame()?;
                continue;
            }
            let take = (n - out.len()).min(self.plain.len() - self.at);
            out.extend_from_slice(&self.plain[self.at..self.at + take]);
            self.at += take;
        }
        Ok(out)
    }

    fn next_frame(&mut self) -> Result<()> {
        let mut sealed = vec![0u8; FRAME_SEALED];
        let mut got = 0;
        if let Some(byte) = self.carry.take() {
            sealed[0] = byte;
            got = 1;
        }
        got += read_up_to(&mut self.input, &mut sealed[got..])?;
        sealed.truncate(got);
        // A full frame is the last only if nothing follows it.
        let last = if got == FRAME_SEALED {
            let mut one = [0u8; 1];
            match read_up_to(&mut self.input, &mut one)? {
                0 => true,
                _ => {
                    self.carry = Some(one[0]);
                    false
                }
            }
        } else {
            true
        };
        if sealed.len() < NONCE_LEN + TAG_LEN {
            return Err(damaged());
        }
        let (nonce, body) = sealed.split_at(NONCE_LEN);
        let aad = aad(&self.header, self.index, last);
        let plain = self
            .cipher
            .decrypt(
                XNonce::from_slice(nonce),
                Payload {
                    msg: body,
                    aad: &aad,
                },
            )
            .map_err(|_| damaged())?;
        if !last && plain.len() != FRAME_PLAIN {
            return Err(damaged());
        }
        self.plain = plain;
        self.at = 0;
        self.index += 1;
        self.last_seen = last;
        Ok(())
    }
}

/// Fill as much of `buf` as the input has, retrying short reads.
fn read_up_to(input: &mut impl Read, buf: &mut [u8]) -> Result<usize> {
    let mut got = 0;
    while got < buf.len() {
        match input.read(&mut buf[got..]) {
            Ok(0) => break,
            Ok(n) => got += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => return Err(io(e)),
        }
    }
    Ok(got)
}
