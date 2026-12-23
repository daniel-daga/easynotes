//! The backup file ([ADR 0041](../../docs/decisions.md#adr-0041)): the
//! container on its own, and writing and restoring a collection through it.

use easynotes_core::account::RecoveryPhrase;
use easynotes_core::attachment::{MediaRef, CHUNK_SIZE};
use easynotes_core::backup::{BackupReader, BackupWriter, Counts, Record, FRAME_PLAIN, MAGIC};
use easynotes_core::crdt::DefaultNoteDoc;
use easynotes_core::ids::{MediaObjectId, NoteId};
use easynotes_core::note::{NoteCore, NoteKind};
use easynotes_core::store::{MemoryKeyring, MemoryStore};
use easynotes_core::CoreError;
use std::io::Cursor;

type Core = NoteCore<DefaultNoteDoc, MemoryStore, MemoryKeyring>;

fn blank() -> Core {
    NoteCore::open(MemoryStore::new(), MemoryKeyring::new()).unwrap()
}

fn texts(core: &mut Core, note: NoteId) -> Vec<String> {
    core.open_note(note)
        .unwrap()
        .items
        .into_iter()
        .map(|item| item.text)
        .collect()
}

/// A variant of `len` plaintext bytes, as the container sees one: it checks
/// the length against the descriptor, and leaves the digest to the media
/// store.
fn variant(len: u64, fill: u8) -> (MediaRef, Vec<u8>) {
    let media = MediaRef {
        object: MediaObjectId::random(),
        len,
        chunk_size: CHUNK_SIZE,
        digest: [0; 32],
    };
    let sealed = vec![fill; media.sealed_len() as usize];
    (media, sealed)
}

/// Records enough to span several frames, each with the attachment bytes that
/// follow it.
fn records() -> Vec<(Record, Vec<u8>)> {
    let note = NoteId::random();
    let (media, sealed) = variant(3 * FRAME_PLAIN as u64 + 17, 7);
    let account = NoteId::random();
    let topic = |note, account| (Record::Topic { note, account }, Vec::new());
    let envelope = |bytes| (Record::Envelope(bytes), Vec::new());
    vec![
        topic(account, true),
        envelope(vec![1; 300]),
        topic(note, false),
        envelope(vec![2; FRAME_PLAIN + 5]),
        (Record::Media { note, media }, sealed),
    ]
}

fn write(phrase: &RecoveryPhrase, records: &[(Record, Vec<u8>)]) -> Vec<u8> {
    let mut file = BackupWriter::new(Vec::new(), &phrase.root()).unwrap();
    for (record, media) in records {
        file.write(record).unwrap();
        // In pieces that line up with nothing.
        for piece in media.chunks(1000) {
            file.media_bytes(piece).unwrap();
        }
    }
    file.finish().unwrap().0
}

fn read_all(phrase: &RecoveryPhrase, bytes: &[u8]) -> Result<Vec<(Record, Vec<u8>)>, CoreError> {
    let mut reader = BackupReader::open(Cursor::new(bytes), &phrase.root())?;
    let mut out = Vec::new();
    while let Some(record) = reader.read_record()? {
        let mut media = Vec::new();
        loop {
            let piece = reader.read_media(7777)?;
            if piece.is_empty() {
                break;
            }
            media.extend_from_slice(&piece);
        }
        out.push((record, media));
    }
    Ok(out)
}

fn phrase() -> RecoveryPhrase {
    blank().create_account().unwrap()
}

const SEALED_FRAME: usize = 24 + FRAME_PLAIN + 16;
const HEADER: usize = MAGIC.len() + 1 + 32;

#[test]
fn a_backup_reads_back_record_for_record() {
    let phrase = phrase();
    let records = records();
    let bytes = write(&phrase, &records);
    assert!(bytes.len() > HEADER + 3 * SEALED_FRAME, "several frames");
    let mut read = read_all(&phrase, &bytes).unwrap();
    assert_eq!(
        read.pop(),
        Some((
            Record::End(Counts {
                topics: 2,
                envelopes: 2,
                media: 1,
            }),
            Vec::new()
        ))
    );
    assert_eq!(read, records);
}

#[test]
fn an_attachment_nobody_reads_is_passed_over() {
    let phrase = phrase();
    let mut records = records();
    records.extend(self::records());
    let bytes = write(&phrase, &records);
    let mut reader = BackupReader::open(Cursor::new(&bytes), &phrase.root()).unwrap();
    let mut seen = 0;
    while let Some(record) = reader.read_record().unwrap() {
        if matches!(record, Record::Media { .. }) {
            // The first only in part, the second not at all.
            if seen == 0 {
                assert_eq!(reader.read_media(10).unwrap(), [7; 10]);
            }
            seen += 1;
        } else {
            assert!(reader.read_media(10).unwrap().is_empty());
        }
    }
    assert_eq!(seen, 2);
}

#[test]
fn an_attachment_is_written_at_exactly_the_length_it_said() {
    let phrase = phrase();
    let (record, sealed) = records().pop().unwrap();
    let begun = || {
        let mut file = BackupWriter::new(Vec::new(), &phrase.root()).unwrap();
        file.write(&record).unwrap();
        file.media_bytes(&sealed[1..]).unwrap();
        file
    };
    assert!(begun().media_bytes(&[7, 7]).is_err(), "too long");
    assert!(begun().write(&record).is_err(), "cut short by a record");
    assert!(begun().finish().is_err(), "cut short by the end");
    let mut whole = begun();
    whole.media_bytes(&[7]).unwrap();
    whole.finish().unwrap();
}

#[test]
fn an_empty_backup_still_ends() {
    let phrase = phrase();
    let bytes = write(&phrase, &[]);
    assert_eq!(
        read_all(&phrase, &bytes).unwrap(),
        [(Record::End(Counts::default()), Vec::new())]
    );
}

#[test]
fn a_damaged_file_is_refused() {
    let phrase = phrase();
    let bytes = write(&phrase, &records());
    let frames: Vec<&[u8]> = bytes[HEADER..].chunks(SEALED_FRAME).collect();
    let rebuilt = |frames: &[&[u8]]| -> Vec<u8> {
        let mut out = bytes[..HEADER].to_vec();
        for frame in frames {
            out.extend_from_slice(frame);
        }
        out
    };

    let mut flipped = bytes.clone();
    let at = HEADER + SEALED_FRAME + 100;
    flipped[at] ^= 1;
    assert!(read_all(&phrase, &flipped).is_err(), "a flipped bit");

    let mut header = bytes.clone();
    header[MAGIC.len() + 3] ^= 1;
    assert!(read_all(&phrase, &header).is_err(), "a changed salt");

    let mut dropped = frames.clone();
    dropped.remove(1);
    assert!(
        read_all(&phrase, &rebuilt(&dropped)).is_err(),
        "a dropped frame"
    );

    let mut swapped = frames.clone();
    swapped.swap(1, 2);
    assert!(
        read_all(&phrase, &rebuilt(&swapped)).is_err(),
        "swapped frames"
    );

    let last = frames.len() - 1;
    assert!(
        read_all(&phrase, &rebuilt(&frames[..last])).is_err(),
        "the last frame cut off"
    );
    assert!(
        read_all(&phrase, &bytes[..bytes.len() - 1]).is_err(),
        "one byte short"
    );
    let mut longer = bytes.clone();
    longer.extend_from_slice(frames[0]);
    assert!(read_all(&phrase, &longer).is_err(), "a frame spliced on");

    let other = write(&phrase, &records());
    let mut spliced = frames.clone();
    spliced[1] = &other[HEADER + SEALED_FRAME..HEADER + 2 * SEALED_FRAME];
    assert!(
        read_all(&phrase, &rebuilt(&spliced)).is_err(),
        "a frame from another backup of the same account"
    );
}

#[test]
fn another_account_or_another_file_is_refused_before_any_record() {
    let bytes = write(&phrase(), &records());
    let Err(CoreError::Backup(why)) = BackupReader::open(Cursor::new(&bytes), &phrase().root())
    else {
        panic!("another account's backup opened");
    };
    assert!(why.contains("another account"), "{why}");

    let Err(CoreError::Backup(why)) = BackupReader::open(
        Cursor::new(b"PK\x03\x04 a zip".as_slice()),
        &phrase().root(),
    ) else {
        panic!("a zip opened");
    };
    assert!(why.contains("not an EasyNotes backup"), "{why}");

    let mut newer = bytes.clone();
    newer[MAGIC.len()] = 2;
    let Err(CoreError::Backup(why)) = BackupReader::open(Cursor::new(&newer), &phrase().root())
    else {
        panic!("a newer version opened");
    };
    assert!(why.contains("newer version"), "{why}");
}

#[test]
fn two_backups_of_one_account_share_nothing_in_the_clear_but_the_format() {
    let phrase = phrase();
    let a = write(&phrase, &records());
    let b = write(&phrase, &records());
    assert_eq!(a[..MAGIC.len() + 1], b[..MAGIC.len() + 1]);
    assert_ne!(a[MAGIC.len() + 1..HEADER], b[MAGIC.len() + 1..HEADER]);
    assert_ne!(a[HEADER..HEADER + 64], b[HEADER..HEADER + 64]);
}

// ---------------------------------------------------------------------------
// Writing and restoring a collection
// ---------------------------------------------------------------------------

fn no_media(_: NoteId, _: &MediaRef) -> easynotes_core::Result<Option<Vec<u8>>> {
    Ok(None)
}

fn backup(core: &mut Core) -> Vec<u8> {
    core.write_backup(Vec::new(), &mut no_media).unwrap().0
}

fn restore(
    core: &mut Core,
    bytes: &[u8],
) -> easynotes_core::Result<easynotes_core::note::RestoreReport> {
    core.restore_backup(Cursor::new(bytes), &mut |_, _, _| Ok(()))
}

/// What another device of the account is sent by `from`, as an empty relay
/// would pass it on.
fn arrive(from: &Core, phrase: &RecoveryPhrase, notes: &[NoteId]) -> Core {
    let mut other = blank();
    other.adopt_account(phrase).unwrap();
    let account = from.account_id().unwrap();
    for (_, raw) in from.unsent(account, None).unwrap() {
        other.apply_remote_account(&raw).unwrap();
    }
    other.adopt_note_keys().unwrap();
    for note in notes {
        for (_, raw) in from.unsent(*note, None).unwrap() {
            other.apply_remote(*note, &raw).unwrap();
        }
    }
    other
}

#[test]
fn a_backup_restores_into_a_new_collection_that_then_publishes_it() {
    let mut a = blank();
    let phrase = a.create_account().unwrap();
    let list = a.create_note(NoteKind::Checklist).unwrap();
    a.set_title(list, "Groceries").unwrap();
    a.add_item(list, "milk").unwrap();
    a.add_item(list, "bread").unwrap();
    a.add_tag(list, "home").unwrap();
    let text = a.create_note(NoteKind::Text).unwrap();
    a.set_body(text, "Call the plumber").unwrap();

    let bytes = backup(&mut a);
    // Writing a backup sends nothing and changes nothing anyone sees.
    assert_eq!(texts(&mut a, list), ["milk", "bread"]);

    let mut b = blank();
    b.adopt_account(&phrase).unwrap();
    let report = restore(&mut b, &bytes).unwrap();
    assert_eq!(report.notes, 2);
    assert_eq!(report.unchanged, 0);
    assert_eq!(texts(&mut b, list), ["milk", "bread"]);
    assert_eq!(b.open_note(list).unwrap().title, "Groceries");
    assert_eq!(b.open_note(text).unwrap().body, "Call the plumber");
    assert_eq!(b.tags().len(), 1);

    // An empty relay is all that is left: a third device gets everything
    // from what the restored one sends.
    let mut c = arrive(&b, &phrase, &[list, text]);
    assert_eq!(texts(&mut c, list), ["milk", "bread"]);
    assert_eq!(c.open_note(text).unwrap().body, "Call the plumber");
    assert_eq!(c.tags().len(), 1);
}

#[test]
fn a_restore_into_the_same_collection_adds_and_never_removes() {
    let mut a = blank();
    a.create_account().unwrap();
    let list = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(list, "milk").unwrap();
    let bytes = backup(&mut a);
    a.add_item(list, "eggs").unwrap();

    let report = restore(&mut a, &bytes).unwrap();
    assert_eq!(texts(&mut a, list), ["milk", "eggs"]);
    assert_eq!(report.notes, 0);
    assert_eq!(report.unchanged, 1);
}

#[test]
fn a_restore_cannot_undo_a_later_deletion() {
    let mut a = blank();
    a.create_account().unwrap();
    let keep = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(keep, "milk").unwrap();
    let gone = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(gone, "secret").unwrap();
    let bytes = backup(&mut a);
    a.forget_note(gone).unwrap();

    let report = restore(&mut a, &bytes).unwrap();
    assert_eq!(report.deleted, 1);
    assert!(a.notes().unwrap().iter().all(|n| n.id != gone));
    assert_eq!(texts(&mut a, keep), ["milk"]);
}

#[test]
fn another_accounts_backup_changes_nothing() {
    let mut a = blank();
    a.create_account().unwrap();
    let list = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(list, "milk").unwrap();
    let bytes = backup(&mut a);

    let mut b = blank();
    b.create_account().unwrap();
    let before = b.notes().unwrap().len();
    let Err(CoreError::Backup(why)) = restore(&mut b, &bytes) else {
        panic!("another account's backup was restored");
    };
    assert!(why.contains("another account"), "{why}");
    assert_eq!(b.notes().unwrap().len(), before);
}

#[test]
fn a_damaged_backup_changes_nothing() {
    let mut a = blank();
    let phrase = a.create_account().unwrap();
    let list = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(list, "milk").unwrap();
    let mut bytes = backup(&mut a);
    let last = bytes.len() - 3;
    bytes[last] ^= 1;

    let mut b = blank();
    b.adopt_account(&phrase).unwrap();
    assert!(restore(&mut b, &bytes).is_err());
    assert!(b.notes().unwrap().is_empty(), "nothing was applied");
}

#[test]
fn a_collection_without_an_account_cannot_make_one() {
    let mut a = blank();
    a.create_note(NoteKind::Checklist).unwrap();
    assert!(matches!(
        a.write_backup(Vec::new(), &mut no_media),
        Err(CoreError::NoAccount)
    ));
}

#[test]
fn the_envelope_in_a_backup_never_shares_a_counter_with_a_later_edit() {
    let mut a = blank();
    let phrase = a.create_account().unwrap();
    let list = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(list, "milk").unwrap();
    let bytes = backup(&mut a);
    // Sealed after the backup, and under a counter of its own: a device that
    // restored the backup still takes it.
    a.add_item(list, "eggs").unwrap();

    let mut b = blank();
    b.adopt_account(&phrase).unwrap();
    restore(&mut b, &bytes).unwrap();
    for (_, raw) in a.unsent(list, None).unwrap() {
        b.apply_remote(list, &raw).unwrap();
    }
    assert_eq!(texts(&mut b, list), ["milk", "eggs"]);
}

/// A device that has synced for a while and dropped what the relay
/// acknowledged: its log no longer holds the note, only its snapshot row does.
fn synced_and_compacted(core: &mut Core, note: NoteId) {
    use easynotes_core::note::SyncCursor;
    for id in [note, core.account_id().unwrap()] {
        let newest = core.unsent(id, None).unwrap().iter().map(|(c, _)| *c).max();
        core.set_sync_cursor(
            id,
            SyncCursor {
                last_seq: 10,
                sent_upto: newest,
            },
        )
        .unwrap();
    }
    assert!(core.compact(note).unwrap() > 0);
}

#[test]
fn a_compacted_note_is_whole_in_the_backup() {
    let mut a = blank();
    let phrase = a.create_account().unwrap();
    let list = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(list, "milk").unwrap();
    a.add_item(list, "bread").unwrap();
    synced_and_compacted(&mut a, list);

    let bytes = backup(&mut a);
    let mut b = blank();
    b.adopt_account(&phrase).unwrap();
    restore(&mut b, &bytes).unwrap();
    assert_eq!(texts(&mut b, list), ["milk", "bread"]);
}

#[test]
fn attachments_this_device_holds_go_in_sealed_and_come_back() {
    use easynotes_core::attachment::seal::seal_whole;
    use easynotes_core::attachment::store::MediaStore;
    use easynotes_core::attachment::{ContentKey, Media, MediaFormat, Variant};
    use easynotes_core::crypto::MasterKey;
    use easynotes_core::ids::AttachmentId;

    let mut a = blank();
    let phrase = a.create_account().unwrap();
    let list = a.create_note(NoteKind::Checklist).unwrap();
    let key = ContentKey::random();
    let attachment = AttachmentId::random();
    let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
    png.extend_from_slice(&4u32.to_be_bytes());
    png.extend_from_slice(&3u32.to_be_bytes());
    png.resize(2 * FRAME_PLAIN, 0x5A);
    let (original, sealed) =
        seal_whole(&key, list, attachment, Variant::Original, &png, 1 << 20).unwrap();
    let media = Media {
        v: 1,
        format: MediaFormat::Png,
        name: "receipt.png".into(),
        width: Some(4),
        height: Some(3),
        duration_ms: None,
        pages: None,
        key: Some(key),
        original: original.clone(),
        thumbnail: None,
    };
    a.add_attachment(list, attachment, media).unwrap();
    let (_da, store_a) = {
        let dir = tempfile::tempdir().unwrap();
        let store = MediaStore::open(dir.path(), MasterKey::random()).unwrap();
        (dir, store)
    };
    store_a.put_sealed(list, &original, &sealed).unwrap();

    let (bytes, report) = a
        .write_backup(Vec::new(), &mut |note, variant| {
            store_a
                .has(note, variant)
                .then(|| store_a.read_sealed(note, variant))
                .transpose()
        })
        .unwrap();
    assert_eq!((report.media, report.missing_media), (1, 0));

    let dir = tempfile::tempdir().unwrap();
    let store_b = MediaStore::open(dir.path(), MasterKey::random()).unwrap();
    let mut b = blank();
    b.adopt_account(&phrase).unwrap();
    let restored = b
        .restore_backup(Cursor::new(&bytes), &mut |note, variant, sealed| {
            store_b.put_sealed(note, variant, sealed)
        })
        .unwrap();
    assert_eq!(restored.media, 1);
    assert!(store_b.has(list, &original));
    let view = b.open_note(list).unwrap();
    assert_eq!(view.attachments.len(), 1);
    assert_eq!(view.attachments[0].media.name, "receipt.png");
}
