//! Reseeding a device for an empty relay, without a relay
//! ([ADR 0040](../../docs/decisions.md#adr-0040)).
//!
//! `relay/tests/relay_move.rs` moves whole accounts between two real relays.
//! These check what `reseed` leaves in the store, envelope by envelope, and
//! hand the result to a second device directly, as an empty relay would.

use easynotes_core::crdt::DefaultNoteDoc;
use easynotes_core::ids::NoteId;
use easynotes_core::note::{NoteCore, NoteKind, SyncCursor};
use easynotes_core::store::{MemoryKeyring, MemoryStore};

type Core = NoteCore<DefaultNoteDoc, MemoryStore, MemoryKeyring>;

fn blank() -> Core {
    NoteCore::open(MemoryStore::new(), MemoryKeyring::new()).unwrap()
}

/// A device that has synced `note` and dropped everything the relay
/// acknowledged, as one that has been in use for a while has.
fn synced_and_compacted(core: &mut Core, note: NoteId) {
    for id in [note, core.account_id().unwrap()] {
        let newest = core
            .unsent(id, None)
            .unwrap()
            .iter()
            .map(|(counter, _)| *counter)
            .max();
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
    assert!(
        core.unsent(note, core.sync_cursor(note).unwrap().sent_upto)
            .unwrap()
            .is_empty(),
        "nothing of the note would be sent any more"
    );
}

/// Everything `core` would send to a relay that has seen nothing.
fn outbox(core: &Core, id: NoteId) -> Vec<Vec<u8>> {
    core.unsent(id, core.sync_cursor(id).unwrap().sent_upto)
        .unwrap()
        .into_iter()
        .map(|(_, raw)| raw)
        .collect()
}

/// What another device of the same person, on the new relay, ends up with.
fn arrive(from: &Core, phrase: &easynotes_core::account::RecoveryPhrase, note: NoteId) -> Core {
    let mut other = blank();
    other.adopt_account(phrase).unwrap();
    for raw in outbox(from, from.account_id().unwrap()) {
        other.apply_remote_account(&raw).unwrap();
    }
    other.adopt_note_keys().unwrap();
    for raw in outbox(from, note) {
        other.apply_remote(note, &raw).unwrap();
    }
    other
}

fn texts(core: &mut Core, note: NoteId) -> Vec<String> {
    core.open_note(note)
        .unwrap()
        .items
        .into_iter()
        .map(|item| item.text)
        .collect()
}

#[test]
fn a_compacted_note_is_whole_in_the_outbox_again() {
    let mut a = blank();
    let phrase = a.create_account().unwrap();
    let note = a.create_note(NoteKind::Checklist).unwrap();
    a.set_title(note, "Groceries").unwrap();
    a.add_item(note, "milk").unwrap();
    a.add_item(note, "bread").unwrap();
    synced_and_compacted(&mut a, note);

    let report = a.reseed().unwrap();
    assert!(report.account);
    assert_eq!(report.notes, [note]);
    assert!(report.unreachable.is_empty() && report.too_large.is_empty());
    assert_eq!(a.sync_cursor(note).unwrap(), SyncCursor::default());
    assert_eq!(outbox(&a, note).len(), 1, "one envelope holds the note");

    let mut b = arrive(&a, &phrase, note);
    assert_eq!(texts(&mut b, note), ["milk", "bread"]);
    assert_eq!(b.open_note(note).unwrap().title, "Groceries");
}

#[test]
fn compacting_before_the_move_connects_keeps_what_reseed_queued() {
    let mut a = blank();
    let phrase = a.create_account().unwrap();
    let note = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(note, "milk").unwrap();
    synced_and_compacted(&mut a, note);

    a.reseed().unwrap();
    a.compact(note).unwrap();
    assert_eq!(outbox(&a, note).len(), 1);

    let mut b = arrive(&a, &phrase, note);
    assert_eq!(texts(&mut b, note), ["milk"]);
}

#[test]
fn reseeding_twice_sends_the_note_twice_and_shows_it_once() {
    let mut a = blank();
    let phrase = a.create_account().unwrap();
    let note = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(note, "milk").unwrap();
    synced_and_compacted(&mut a, note);

    a.reseed().unwrap();
    a.reseed().unwrap();
    assert_eq!(outbox(&a, a.account_id().unwrap()).len(), 1);

    let mut b = arrive(&a, &phrase, note);
    assert_eq!(texts(&mut b, note), ["milk"]);
    assert_eq!(texts(&mut a, note), ["milk"]);
}

#[test]
fn a_topic_the_old_relay_purged_is_not_gone_on_the_new_one() {
    let mut a = blank();
    a.create_account().unwrap();
    let note = a.create_note(NoteKind::Checklist).unwrap();
    a.mark_gone(note).unwrap();
    assert!(a.is_gone(note).unwrap());

    a.reseed().unwrap();
    assert!(!a.is_gone(note).unwrap());
}

#[test]
fn a_device_without_an_account_has_nothing_to_move() {
    let mut a = blank();
    a.create_note(NoteKind::Checklist).unwrap();
    assert_eq!(a.move_preview().unwrap(), Default::default());
    let report = a.reseed().unwrap();
    assert!(!report.account);
    assert!(report.notes.is_empty());
}

#[test]
fn a_note_larger_than_one_envelope_is_reported_and_keeps_its_log() {
    let mut a = blank();
    a.create_account().unwrap();
    let note = a.create_note(NoteKind::Checklist).unwrap();
    let line = "x".repeat(64 * 1024);
    for _ in 0..20 {
        a.add_item(note, line.clone()).unwrap();
    }
    let before = outbox(&a, note).len();

    let report = a.reseed().unwrap();
    assert_eq!(report.too_large, [note]);
    assert!(report.notes.is_empty());
    assert_eq!(
        outbox(&a, note).len(),
        before,
        "what was in the log is still queued, and nothing was added"
    );
}

#[test]
fn left_to_send_names_what_the_relay_has_not_acknowledged() {
    let mut a = blank();
    assert!(a.left_to_send().unwrap().is_empty(), "no account, nothing");
    a.create_account().unwrap();
    let account = a.account_id().unwrap();
    let note = a.create_note(NoteKind::Checklist).unwrap();
    a.add_item(note, "milk").unwrap();
    let left = a.left_to_send().unwrap();
    assert!(left.contains(&note) && left.contains(&account));

    synced_and_compacted(&mut a, note);
    assert!(
        a.left_to_send().unwrap().is_empty(),
        "everything acknowledged: nothing left"
    );

    a.add_item(note, "after the move").unwrap();
    assert_eq!(a.left_to_send().unwrap(), [note]);

    // Reseeding for a new relay queues every document whole again.
    a.reseed().unwrap();
    let left = a.left_to_send().unwrap();
    assert!(left.contains(&note) && left.contains(&account));
}
