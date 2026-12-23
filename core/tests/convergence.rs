//! M1 acceptance: two cores that diverge must converge to *identical* state, and
//! the path there must survive duplicates, reordering and a network partition.
//!
//! Every test runs against both CRDT backends, so decision D1 cannot be made by
//! accident — whichever we pick, the behaviour asserted here is the behaviour we
//! are picking.

use easynotes_core::crdt::{Colour, Edit, NoteDoc, NoteView};
use easynotes_core::ids::{ItemId, NoteId};
use easynotes_core::note::{NoteCore, NoteKind};
use easynotes_core::store::{MemoryKeyring, MemoryStore};

type Core<D> = NoteCore<D, MemoryStore, MemoryKeyring>;

fn core<D: NoteDoc>() -> Core<D> {
    NoteCore::open(MemoryStore::new(), MemoryKeyring::new()).unwrap()
}

/// Two cores sharing one note, as the demo has them.
fn pair<D: NoteDoc>() -> (Core<D>, Core<D>, NoteId) {
    let mut a = core::<D>();
    let id = a.create_note(NoteKind::Checklist).unwrap();
    let blob = a.export_share_blob(id).unwrap();
    let mut b = core::<D>();
    assert_eq!(b.import_share_blob(&blob).unwrap(), id);
    (a, b, id)
}

/// Deliver envelopes to a core, ignoring the ones it already has.
fn deliver<D: NoteDoc>(to: &mut Core<D>, id: NoteId, envelopes: &[Vec<u8>]) {
    for e in envelopes {
        to.apply_remote(id, e).unwrap();
    }
}

fn texts(view: &NoteView) -> Vec<String> {
    view.items.iter().map(|i| i.text.clone()).collect()
}

// ---------------------------------------------------------------------------
// The generic bodies. Each is instantiated per backend at the bottom.
// ---------------------------------------------------------------------------

fn edits_flow_one_way<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let mut wire = vec![a.set_title(id, "Groceries").unwrap()];
    for item in ["milk", "bread", "eggs"] {
        wire.push(a.add_item(id, item).unwrap().1);
    }
    deliver(&mut b, id, &wire);

    let view = b.view(id).unwrap();
    assert_eq!(view.title, "Groceries");
    assert_eq!(texts(&view), ["milk", "bread", "eggs"]);
    assert_eq!(a.view(id).unwrap(), view);
}

fn a_check_flows_back<D: NoteDoc>() {
    // Demo step 3.
    let (mut a, mut b, id) = pair::<D>();
    let mut wire = Vec::new();
    let mut ids = Vec::new();
    for item in ["milk", "bread", "eggs"] {
        let (item_id, e) = a.add_item(id, item).unwrap();
        ids.push(item_id);
        wire.push(e);
    }
    deliver(&mut b, id, &wire);

    let back = b.set_checked(id, ids[1], true).unwrap();
    a.apply_remote(id, &back).unwrap();

    let view = a.view(id).unwrap();
    assert!(view.item(ids[1]).unwrap().checked);
    assert_eq!(view.checked_count(), 1);
    assert_eq!(a.view(id).unwrap(), b.view(id).unwrap());
}

fn converges_after_a_partition<D: NoteDoc>() {
    // Demo step 4, the one that matters: both sides go offline, both edit, both
    // come back. A adds an item; B renames one and reorders.
    let (mut a, mut b, id) = pair::<D>();
    let mut setup = Vec::new();
    let mut ids = Vec::new();
    for item in ["milk", "bread", "eggs"] {
        let (item_id, e) = a.add_item(id, item).unwrap();
        ids.push(item_id);
        setup.push(e);
    }
    deliver(&mut b, id, &setup);
    assert_eq!(a.view(id).unwrap(), b.view(id).unwrap());

    // --- partition ---
    let from_a = vec![a.add_item(id, "coffee").unwrap().1];
    let from_b = vec![
        b.set_item_text(id, ids[2], "eggs (12)").unwrap().unwrap(),
        b.move_item(id, ids[2], 0).unwrap(),
    ];
    // --- heal, each side receiving the other's backlog ---
    deliver(&mut a, id, &from_b);
    deliver(&mut b, id, &from_a);

    let va = a.view(id).unwrap();
    let vb = b.view(id).unwrap();
    assert_eq!(va, vb, "the two devices did not converge");

    let t = texts(&va);
    assert_eq!(t.len(), 4, "expected four items, got {t:?}");
    assert_eq!(
        t.iter().filter(|s| s.starts_with("eggs")).count(),
        1,
        "eggs was duplicated: {t:?}"
    );
    assert!(
        t.contains(&"coffee".to_string()),
        "A's offline add was lost: {t:?}"
    );
    assert_eq!(
        t[0], "eggs (12)",
        "B's reorder and rename did not both survive: {t:?}"
    );
}

fn converges_whatever_order_updates_arrive_in<D: NoteDoc>() {
    // The relay guarantees per-note ordering, but a client that reconnects mid-fanout
    // can still see updates out of order. Convergence must not depend on it.
    let (mut a, mut b, id) = pair::<D>();
    let mut wire = Vec::new();
    let mut ids = Vec::new();
    for item in ["a", "b", "c", "d"] {
        let (item_id, e) = a.add_item(id, item).unwrap();
        ids.push(item_id);
        wire.push(e);
    }
    wire.push(a.set_checked(id, ids[1], true).unwrap());
    wire.push(a.move_item(id, ids[3], 0).unwrap());
    wire.push(a.remove_item(id, ids[0]).unwrap());

    // Reversed, then with every update delivered twice.
    let mut shuffled: Vec<Vec<u8>> = wire.iter().rev().cloned().collect();
    shuffled.extend(wire.iter().cloned());
    deliver(&mut b, id, &shuffled);

    assert_eq!(a.view(id).unwrap(), b.view(id).unwrap());
}

fn a_replayed_update_changes_nothing<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let (_, e) = a.add_item(id, "milk").unwrap();
    let first = b.apply_remote(id, &e).unwrap();
    let second = b.apply_remote(id, &e).unwrap();
    let third = b.apply_remote(id, &e).unwrap();
    assert_eq!(first, second);
    assert_eq!(second, third);
    assert_eq!(first.items.len(), 1);
    // And the replays did not grow the log.
    assert_eq!(b.store().len(id), 1);
}

fn concurrent_moves_of_the_same_item_do_not_duplicate_it<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let mut setup = Vec::new();
    let mut ids = Vec::new();
    for item in ["one", "two", "three", "four"] {
        let (item_id, e) = a.add_item(id, item).unwrap();
        ids.push(item_id);
        setup.push(e);
    }
    deliver(&mut b, id, &setup);

    // Both devices drag "four" somewhere, at the same time, to different places.
    let ea = a.move_item(id, ids[3], 0).unwrap();
    let eb = b.move_item(id, ids[3], 2).unwrap();
    a.apply_remote(id, &eb).unwrap();
    b.apply_remote(id, &ea).unwrap();

    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap(), "concurrent moves diverged");
    assert_eq!(
        va.items.len(),
        4,
        "an item was duplicated or lost: {:?}",
        texts(&va)
    );
    assert_eq!(
        texts(&va).iter().filter(|s| *s == "four").count(),
        1,
        "the moved item appears more than once"
    );
}

/// Two people each add an item to the same list at the same moment, so both
/// items hold the same order key. There is no key between them, and asking for
/// one used to panic.
fn inserting_between_two_concurrent_adds_works<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let ea = a.add_item(id, "one").unwrap().1;
    let eb = b.add_item(id, "two").unwrap().1;
    a.apply_remote(id, &eb).unwrap();
    b.apply_remote(id, &ea).unwrap();
    let keys = a.view(id).unwrap().order_keys();
    assert_eq!(keys[0], keys[1], "the case this test is about");

    let first = a.view(id).unwrap().items[0].id;
    let (_, envelope) = a.insert_item_after(id, first, "three").unwrap();
    b.apply_remote(id, &envelope).unwrap();
    assert_eq!(texts(&a.view(id).unwrap())[2], "three");
    assert_eq!(a.view(id).unwrap(), b.view(id).unwrap());
}

fn a_concurrent_rename_and_check_both_survive<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "eggs").unwrap();
    b.apply_remote(id, &e).unwrap();

    let ea = a.set_item_text(id, item, "eggs (12)").unwrap().unwrap();
    let eb = b.set_checked(id, item, true).unwrap();
    a.apply_remote(id, &eb).unwrap();
    b.apply_remote(id, &ea).unwrap();

    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap());
    let it = va.item(item).unwrap();
    assert_eq!(it.text, "eggs (12)", "the rename was lost");
    assert!(it.checked, "the check was lost");
}

/// Two people type into one item, and the one who heard about the other's line
/// keeps both. An item is a single string, so a plain write replaces the peer's
/// words; a field sends the splice it made, and the core replays it.
fn an_item_edit_replays_onto_a_peer_line<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "milk").unwrap();
    b.apply_remote(id, &e).unwrap();

    // A appends at the end of the line.
    let from_a = a
        .edit_item_text(id, item, "milk", "milk and eggs")
        .unwrap()
        .unwrap();
    b.apply_remote(id, &from_a).unwrap();

    // B's field was still showing "milk" and appends after it, so B's splice is
    // replayed onto A's line rather than replacing it.
    let from_b = b
        .edit_item_text(id, item, "milk", "milk, please")
        .unwrap()
        .unwrap();
    a.apply_remote(id, &from_b).unwrap();

    let text = a.view(id).unwrap().items[0].text.clone();
    assert!(text.contains("eggs"), "A's words are gone: {text:?}");
    assert!(text.contains("please"), "B's words are gone: {text:?}");
    assert_eq!(text, b.view(id).unwrap().items[0].text, "diverged");
}

/// Enter in the middle of a line: the item keeps the words left of the caret
/// and a new item right after it gets the rest, on both devices.
fn a_split_keeps_both_halves_in_place<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let mut wire = Vec::new();
    let mut ids = Vec::new();
    for item in ["milk", "bread and butter", "eggs"] {
        let (item, e) = a.add_item(id, item).unwrap();
        ids.push(item);
        wire.push(e);
    }
    deliver(&mut b, id, &wire);

    let (new, envelopes) = a
        .split_item(id, ids[1], "bread and butter", "bread", " and butter")
        .unwrap();
    assert_eq!(envelopes.len(), 2);
    let view = a.view(id).unwrap();
    assert_eq!(texts(&view), ["milk", "bread", " and butter", "eggs"]);
    assert_eq!(view.items[2].id, new);
    assert!(!view.items[2].checked);

    // The new item goes first: a peer that has only it sees the tail twice for
    // a moment, never nowhere.
    b.apply_remote(id, &envelopes[0]).unwrap();
    assert_eq!(
        texts(&b.view(id).unwrap()),
        ["milk", "bread and butter", " and butter", "eggs"]
    );
    b.apply_remote(id, &envelopes[1]).unwrap();
    assert_eq!(b.view(id).unwrap(), view);
}

/// The caret at the start or at the end is the same split with one side empty.
fn a_split_at_either_end<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    let (first, _) = a.add_item(id, "milk").unwrap();
    let (last, _) = a.add_item(id, "eggs").unwrap();

    // At the start: the item empties and the new one takes every word.
    let (_, envelopes) = a.split_item(id, first, "milk", "", "milk").unwrap();
    assert_eq!(envelopes.len(), 2);
    assert_eq!(texts(&a.view(id).unwrap()), ["", "milk", "eggs"]);

    // At the end: nothing to take away, so the one edit that adds the item.
    let (_, envelopes) = a.split_item(id, last, "eggs", "eggs", "").unwrap();
    assert_eq!(envelopes.len(), 1);
    assert_eq!(texts(&a.view(id).unwrap()), ["", "milk", "eggs", ""]);
}

/// Enter at the end of a line: one edit puts the new item right after it, so a
/// peer never sees it at the foot of the list on its way there.
fn an_insert_after_lands_in_place_in_one_edit<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let mut wire = Vec::new();
    let mut ids = Vec::new();
    for item in ["milk", "bread", "eggs"] {
        let (item, e) = a.add_item(id, item).unwrap();
        ids.push(item);
        wire.push(e);
    }
    deliver(&mut b, id, &wire);

    let (new, envelope) = a.insert_item_after(id, ids[0], "").unwrap();
    let view = a.view(id).unwrap();
    assert_eq!(texts(&view), ["milk", "", "bread", "eggs"]);
    assert_eq!(view.items[1].id, new);

    b.apply_remote(id, &envelope).unwrap();
    assert_eq!(b.view(id).unwrap(), view);

    // After the last item is the end of the list.
    a.insert_item_after(id, ids[2], "jam").unwrap();
    assert_eq!(
        texts(&a.view(id).unwrap()),
        ["milk", "", "bread", "eggs", "jam"]
    );
}

/// A crossed-off line keeps its tick on the half that stays; the half that
/// moves out is something new to do.
fn a_split_of_a_crossed_off_item<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    let (item, _) = a.add_item(id, "milk bread").unwrap();
    a.set_checked(id, item, true).unwrap();

    let (new, _) = a
        .split_item(id, item, "milk bread", "milk", " bread")
        .unwrap();
    let view = a.view(id).unwrap();
    assert!(view.item(item).unwrap().checked);
    assert_eq!(view.item(item).unwrap().text, "milk");
    assert!(!view.item(new).unwrap().checked);
    assert_eq!(view.item(new).unwrap().text, " bread");
}

/// A split made against a line a peer has since changed keeps the peer's
/// words: the head is a splice, replayed like any edit to the line.
fn a_split_keeps_a_peer_edit_it_crossed<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "milk bread").unwrap();
    b.apply_remote(id, &e).unwrap();

    let from_b = b
        .edit_item_text(id, item, "milk bread", "oat milk bread")
        .unwrap()
        .unwrap();
    let (_, envelopes) = a
        .split_item(id, item, "milk bread", "milk", " bread")
        .unwrap();
    a.apply_remote(id, &from_b).unwrap();
    deliver(&mut b, id, &envelopes);

    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap(), "diverged");
    assert!(va.items[0].text.contains("oat"), "B's words are gone");
    assert!(texts(&va).contains(&" bread".to_owned()));

    // And in the other order: the peer's edit had already arrived here.
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "milk bread").unwrap();
    b.apply_remote(id, &e).unwrap();
    let from_b = b
        .edit_item_text(id, item, "milk bread", "oat milk bread")
        .unwrap()
        .unwrap();
    a.apply_remote(id, &from_b).unwrap();
    let (_, envelopes) = a
        .split_item(id, item, "milk bread", "milk", " bread")
        .unwrap();
    deliver(&mut b, id, &envelopes);
    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap(), "diverged");
    assert_eq!(texts(&va), ["oat milk", " bread"]);
}

fn a_split_of_a_missing_item_is_refused<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    let err = a
        .split_item(id, ItemId::random(), "milk", "mi", "lk")
        .unwrap_err();
    assert!(
        matches!(err, easynotes_core::CoreError::UnknownItem(_)),
        "{err:?}"
    );
}

/// The cheese/whiskey case: a blank item exists on both devices, and each types
/// a word into it before the other's word arrives.
fn concurrent_typing_in_one_item_keeps_both<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "").unwrap();
    b.apply_remote(id, &e).unwrap();

    let ea = a.edit_item_text(id, item, "", "cheese").unwrap().unwrap();
    let eb = b.edit_item_text(id, item, "", "whiskey").unwrap().unwrap();
    a.apply_remote(id, &eb).unwrap();
    b.apply_remote(id, &ea).unwrap();

    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap(), "concurrent typing diverged");
    let text = &va.item(item).expect("the item is still there").text;
    assert!(
        text.contains("cheese") && text.contains("whiskey"),
        "a word was lost: {text:?}"
    );
}

fn concurrent_typing_at_different_places_in_one_item_interleaves<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "milk bread").unwrap();
    b.apply_remote(id, &e).unwrap();

    let ea = a
        .edit_item_text(id, item, "milk bread", "oat milk bread")
        .unwrap()
        .unwrap();
    let eb = b
        .edit_item_text(id, item, "milk bread", "milk bread eggs")
        .unwrap()
        .unwrap();
    a.apply_remote(id, &eb).unwrap();
    b.apply_remote(id, &ea).unwrap();

    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap());
    assert_eq!(va.item(item).unwrap().text, "oat milk bread eggs");
}

/// The two backends count text in different units; a character wider than one
/// of them is where they would disagree, if they did.
fn typing_outside_ascii_in_one_item_converges<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "Grüße 👋").unwrap();
    b.apply_remote(id, &e).unwrap();

    let ea = a
        .edit_item_text(id, item, "Grüße 👋", "Liebe Grüße 👋")
        .unwrap()
        .unwrap();
    let eb = b
        .edit_item_text(id, item, "Grüße 👋", "Grüße 👋👋")
        .unwrap()
        .unwrap();
    a.apply_remote(id, &eb).unwrap();
    b.apply_remote(id, &ea).unwrap();

    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap());
    assert_eq!(va.item(item).unwrap().text, "Liebe Grüße 👋👋");
}

fn a_concurrent_delete_and_edit_do_not_resurrect_a_ghost<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "bread").unwrap();
    b.apply_remote(id, &e).unwrap();

    let del = a.remove_item(id, item).unwrap();
    let edit = b.set_item_text(id, item, "sourdough").unwrap().unwrap();
    a.apply_remote(id, &edit).unwrap();
    b.apply_remote(id, &del).unwrap();

    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap(), "delete-vs-edit diverged");
    // Whichever way the CRDT resolves it, both devices must show the same thing,
    // and an item that does survive must not be a half-built husk.
    if let Some(it) = va.item(item) {
        assert!(
            !it.text.is_empty() && !it.order.is_empty(),
            "resurrected a partial item: {it:?}"
        );
    }
}

fn a_blank_item_dropped_on_one_device_is_hidden_everywhere<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "").unwrap();
    b.apply_remote(id, &e).unwrap();

    let drop = a.drop_if_blank(id, item).unwrap();
    b.apply_remote(id, &drop).unwrap();

    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap());
    assert!(va.item(item).is_none(), "a dropped blank is still shown");
    assert_eq!(va.dropped_items, vec![item]);
}

fn text_typed_into_a_blank_a_peer_dropped_brings_it_back<D: NoteDoc>() {
    // A closes the note; its clean-up drops the blank. B, whose screen still
    // shows the row, had already typed "cheese" into it. Neither has heard from
    // the other yet.
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "").unwrap();
    b.apply_remote(id, &e).unwrap();

    let drop = a.drop_if_blank(id, item).unwrap();
    let typed = b.edit_item_text(id, item, "", "cheese").unwrap().unwrap();
    a.apply_remote(id, &typed).unwrap();
    b.apply_remote(id, &drop).unwrap();

    let va = a.view(id).unwrap();
    assert_eq!(va, b.view(id).unwrap());
    assert_eq!(va.item(item).unwrap().text, "cheese");
    assert!(va.dropped_items.is_empty());
}

fn typing_into_an_item_already_dropped_is_not_an_error<D: NoteDoc>() {
    // The drop arrived first; B's screen has not redrawn yet and sends a
    // keystroke. The core must take it, and the item comes back with it.
    let (mut a, mut b, id) = pair::<D>();
    let (item, e) = a.add_item(id, "").unwrap();
    b.apply_remote(id, &e).unwrap();
    let drop = a.drop_if_blank(id, item).unwrap();
    b.apply_remote(id, &drop).unwrap();

    let typed = b.edit_item_text(id, item, "", "c").unwrap().unwrap();
    a.apply_remote(id, &typed).unwrap();

    assert_eq!(a.view(id).unwrap().item(item).unwrap().text, "c");
    assert_eq!(a.view(id).unwrap(), b.view(id).unwrap());
}

fn dropping_an_item_that_has_text_leaves_it_shown<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    let (item, _) = a.add_item(id, "bread").unwrap();
    a.drop_if_blank(id, item).unwrap();
    assert_eq!(a.view(id).unwrap().item(item).unwrap().text, "bread");
}

fn many_concurrent_edits_converge<D: NoteDoc>() {
    // A wider sweep than the hand-written cases: both sides interleave adds,
    // toggles, renames and moves while partitioned.
    let (mut a, mut b, id) = pair::<D>();
    let mut setup = Vec::new();
    let mut ids: Vec<ItemId> = Vec::new();
    for i in 0..10 {
        let (item, e) = a.add_item(id, format!("item {i}")).unwrap();
        ids.push(item);
        setup.push(e);
    }
    deliver(&mut b, id, &setup);

    let mut from_a = Vec::new();
    let mut from_b = Vec::new();
    for i in 0..10usize {
        from_a.push(a.set_checked(id, ids[i], i % 2 == 0).unwrap());
        from_a.push(a.move_item(id, ids[i], (i * 3) % 10).unwrap());
        from_b.push(
            b.set_item_text(id, ids[i], format!("renamed {i}"))
                .unwrap()
                .unwrap(),
        );
        from_b.push(b.move_item(id, ids[9 - i], (i * 7) % 10).unwrap());
        if i % 3 == 0 {
            from_a.push(a.add_item(id, format!("extra {i}")).unwrap().1);
        }
    }
    deliver(&mut a, id, &from_b);
    deliver(&mut b, id, &from_a);

    let va = a.view(id).unwrap();
    let vb = b.view(id).unwrap();
    assert_eq!(va, vb, "wide concurrent edit did not converge");
    // Order keys must still be a strictly increasing sequence.
    let keys = va.order_keys();
    let mut sorted = keys.clone();
    sorted.sort();
    assert_eq!(keys, sorted);
}

fn three_devices_converge<D: NoteDoc>() {
    // Nothing in the design limits a note to two members.
    let (mut a, mut b, id) = pair::<D>();
    let blob = a.export_share_blob(id).unwrap();
    let mut c = core::<D>();
    c.import_share_blob(&blob).unwrap();

    let e1 = a.add_item(id, "milk").unwrap().1;
    let e2 = b.add_item(id, "bread").unwrap().1;
    let e3 = c.add_item(id, "eggs").unwrap().1;
    let all = [e1, e2, e3];

    for (core, skip) in [(&mut a, 0usize), (&mut b, 1), (&mut c, 2)] {
        for (i, e) in all.iter().enumerate() {
            if i != skip {
                core.apply_remote(id, e).unwrap();
            }
        }
    }
    assert_eq!(a.view(id).unwrap(), b.view(id).unwrap());
    assert_eq!(b.view(id).unwrap(), c.view(id).unwrap());
    assert_eq!(a.view(id).unwrap().items.len(), 3);
}

fn snapshots_round_trip<D: NoteDoc>() {
    // A snapshot must carry the whole document, so a client can skip the log.
    let mut src = D::create(&[3u8; 16]);
    src.apply_local(&Edit::SetTitle("Groceries".into()))
        .unwrap();
    let mut order = String::new();
    for item in ["milk", "bread", "eggs"] {
        order = if order.is_empty() {
            easynotes_core::order::first_key()
        } else {
            easynotes_core::order::key_after(&order)
        };
        src.apply_local(&Edit::AddItem {
            id: ItemId::random(),
            text: item.into(),
            order: order.clone(),
            heading: false,
        })
        .unwrap();
    }

    let restored = D::load(&[1u8; 16], &src.snapshot()).unwrap();
    assert_eq!(restored.view(), src.view());
    assert_eq!(texts(&restored.view()), ["milk", "bread", "eggs"]);

    // And a document restored from a snapshot must still accept new updates.
    let mut restored = restored;
    let update = src.apply_local(&Edit::SetTitle("Shopping".into())).unwrap();
    restored.apply_remote(&update).unwrap();
    assert_eq!(restored.view().title, "Shopping");
}

// ---------------------------------------------------------------------------
// Folding a burst of edits into one envelope (ADR 0016)
// ---------------------------------------------------------------------------

/// Type `text` into a text note's body one character at a time, as a screen
/// sends it, and return an envelope per keystroke.
fn type_body<D: NoteDoc>(core: &mut Core<D>, id: NoteId, text: &str) -> Vec<Vec<u8>> {
    let mut envelopes = Vec::new();
    for end in 1..=text.len() {
        let before = core.view(id).unwrap().body;
        let after = format!("{before}{}", &text[end - 1..end]);
        envelopes.extend(core.edit_body(id, &before, &after).unwrap());
    }
    envelopes
}

fn text_pair<D: NoteDoc>() -> (Core<D>, Core<D>, NoteId) {
    let mut a = core::<D>();
    let id = a.create_note(NoteKind::Text).unwrap();
    let blob = a.export_share_blob(id).unwrap();
    let mut b = core::<D>();
    b.import_share_blob(&blob).unwrap();
    // Whatever creating the note wrote, so that the fold is all the guest is
    // missing.
    let created: Vec<Vec<u8>> = a
        .unsent(id, None)
        .unwrap()
        .into_iter()
        .map(|(_, e)| e)
        .collect();
    deliver(&mut b, id, &created);
    (a, b, id)
}

fn a_fold_does_what_its_edits_did<D: NoteDoc>() {
    let (mut a, mut b, id) = text_pair::<D>();
    let typed = type_body(&mut a, id, "hello there");
    assert_eq!(typed.len(), 11, "the test is not typing");

    let folded = a.squash(id, &typed).unwrap();
    assert_eq!(folded.len(), 1, "eleven keystrokes should fold into one");

    deliver(&mut b, id, &folded);
    assert_eq!(b.view(id).unwrap().body, "hello there");
    assert_eq!(b.view(id).unwrap(), a.view(id).unwrap());
}

fn a_peer_that_saw_part_of_a_fold_ends_up_the_same<D: NoteDoc>() {
    // The case the fresh counter exists for: some of the burst reached the relay
    // on a connection that died before its echo came back, so a peer has those
    // and then receives the fold that contains them again.
    let (mut a, mut b, id) = text_pair::<D>();
    let typed = type_body(&mut a, id, "milk");
    deliver(&mut b, id, &typed[..2]);

    // And the peer is not idle meanwhile: an edit of its own lands in the middle
    // of the burst, and the rest of the burst is typed after it.
    let theirs = type_body(&mut b, id, "!");
    deliver(&mut a, id, &theirs);
    let mut burst = typed.clone();
    burst.extend(type_body(&mut a, id, " and eggs"));

    let folded = a.squash(id, &burst).unwrap();
    assert_eq!(folded.len(), 1);
    deliver(&mut b, id, &folded);

    assert_eq!(b.view(id).unwrap(), a.view(id).unwrap());
    let body = a.view(id).unwrap().body;
    for part in ["mi", "!", " and eggs"] {
        assert!(body.contains(part), "{part:?} went missing: {body:?}");
    }
}

fn a_fold_seals_under_a_new_counter<D: NoteDoc>() {
    // Reusing one of its inputs' counters would get the whole fold dropped as a
    // replay by any peer that already had that input.
    let (mut a, _b, id) = pair::<D>();
    let (_, first) = a.add_item(id, "milk").unwrap();
    let (_, second) = a.add_item(id, "bread").unwrap();
    let folded = a.squash(id, &[first.clone(), second.clone()]).unwrap();

    let counter = |e: &[u8]| easynotes_core::crypto::Envelope::decode(e).unwrap().counter;
    assert_eq!(folded.len(), 1);
    assert!(counter(&folded[0]) > counter(&second));

    // And the next edit carries on above it.
    let (_, next) = a.add_item(id, "eggs").unwrap();
    assert!(counter(&next) > counter(&folded[0]));
}

fn a_batch_a_newer_edit_has_overtaken_is_not_folded<D: NoteDoc>() {
    // The engine is folding two edits while a third, made a moment later, is
    // still on its way to it. Folded, the pair would take a counter above the
    // third and be sent first, and its echo would mark the third as sent.
    let (mut a, _b, id) = pair::<D>();
    let (_, first) = a.add_item(id, "milk").unwrap();
    let (_, second) = a.add_item(id, "bread").unwrap();
    a.add_item(id, "eggs").unwrap();

    let batch = [first, second];
    assert_eq!(a.squash(id, &batch).unwrap(), batch);
}

fn one_envelope_is_left_as_it_is<D: NoteDoc>() {
    let (mut a, _b, id) = pair::<D>();
    let (_, only) = a.add_item(id, "milk").unwrap();
    assert_eq!(a.squash(id, std::slice::from_ref(&only)).unwrap(), [only]);
}

// -- colour, which is shared -------------------------------------------------

fn a_colour_reaches_everyone<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let wire: Vec<Vec<u8>> = a
        .set_colour(id, Some(Colour::Teal))
        .unwrap()
        .into_iter()
        .map(|(_, envelope)| envelope)
        .collect();
    assert_eq!(wire.len(), 1);
    deliver(&mut b, id, &wire);

    let view = b.view(id).unwrap();
    assert_eq!(view.colour, Some(Colour::Teal));
    assert!(view.colour_set);
    // And the card a guest draws reads it, not their own placement.
    assert_eq!(b.notes().unwrap()[0].placement.colour, Some(Colour::Teal));
}

fn concurrent_colours_settle_on_one<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let from_a: Vec<Vec<u8>> = a
        .set_colour(id, Some(Colour::Red))
        .unwrap()
        .into_iter()
        .map(|(_, envelope)| envelope)
        .collect();
    let from_b: Vec<Vec<u8>> = b
        .set_colour(id, Some(Colour::Blue))
        .unwrap()
        .into_iter()
        .map(|(_, envelope)| envelope)
        .collect();
    deliver(&mut a, id, &from_b);
    deliver(&mut b, id, &from_a);

    // One of the two wins, not half of each, and both agree which.
    let a_colour = a.view(id).unwrap().colour;
    assert!(a_colour == Some(Colour::Red) || a_colour == Some(Colour::Blue));
    assert_eq!(b.view(id).unwrap().colour, a_colour);
}

fn a_colour_taken_away_is_taken_away_for_everyone<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let coloured: Vec<Vec<u8>> = a
        .set_colour(id, Some(Colour::Green))
        .unwrap()
        .into_iter()
        .map(|(_, envelope)| envelope)
        .collect();
    deliver(&mut b, id, &coloured);

    // The guest clears it. The owner's own placement still says green, so
    // "no colour" has to be something the note says rather than an absence of
    // one — otherwise the owner's card would fall back to green.
    let cleared: Vec<Vec<u8>> = b
        .set_colour(id, None)
        .unwrap()
        .into_iter()
        .map(|(_, envelope)| envelope)
        .collect();
    deliver(&mut a, id, &cleared);

    assert_eq!(a.view(id).unwrap().colour, None);
    assert!(a.view(id).unwrap().colour_set);
    assert_eq!(a.notes().unwrap()[0].placement.colour, None);
    assert_eq!(b.notes().unwrap()[0].placement.colour, None);
}

// ---------------------------------------------------------------------------
// Instantiation
// ---------------------------------------------------------------------------

macro_rules! backend_suite {
    ($mod_name:ident, $backend:ty) => {
        mod $mod_name {
            #[allow(unused_imports)]
            use super::*;

            #[test]
            fn edits_flow_one_way() {
                super::edits_flow_one_way::<$backend>()
            }
            #[test]
            fn a_fold_does_what_its_edits_did() {
                super::a_fold_does_what_its_edits_did::<$backend>()
            }
            #[test]
            fn a_peer_that_saw_part_of_a_fold_ends_up_the_same() {
                super::a_peer_that_saw_part_of_a_fold_ends_up_the_same::<$backend>()
            }
            #[test]
            fn a_fold_seals_under_a_new_counter() {
                super::a_fold_seals_under_a_new_counter::<$backend>()
            }
            #[test]
            fn a_batch_a_newer_edit_has_overtaken_is_not_folded() {
                super::a_batch_a_newer_edit_has_overtaken_is_not_folded::<$backend>()
            }
            #[test]
            fn one_envelope_is_left_as_it_is() {
                super::one_envelope_is_left_as_it_is::<$backend>()
            }
            #[test]
            fn a_colour_reaches_everyone() {
                super::a_colour_reaches_everyone::<$backend>()
            }
            #[test]
            fn concurrent_colours_settle_on_one() {
                super::concurrent_colours_settle_on_one::<$backend>()
            }
            #[test]
            fn a_colour_taken_away_is_taken_away_for_everyone() {
                super::a_colour_taken_away_is_taken_away_for_everyone::<$backend>()
            }
            #[test]
            fn a_check_flows_back() {
                super::a_check_flows_back::<$backend>()
            }
            #[test]
            fn converges_after_a_partition() {
                super::converges_after_a_partition::<$backend>()
            }
            #[test]
            fn converges_whatever_order_updates_arrive_in() {
                super::converges_whatever_order_updates_arrive_in::<$backend>()
            }
            #[test]
            fn a_replayed_update_changes_nothing() {
                super::a_replayed_update_changes_nothing::<$backend>()
            }
            #[test]
            fn concurrent_moves_of_the_same_item_do_not_duplicate_it() {
                super::concurrent_moves_of_the_same_item_do_not_duplicate_it::<$backend>()
            }
            #[test]
            fn inserting_between_two_concurrent_adds_works() {
                super::inserting_between_two_concurrent_adds_works::<$backend>()
            }
            #[test]
            fn a_concurrent_rename_and_check_both_survive() {
                super::a_concurrent_rename_and_check_both_survive::<$backend>()
            }
            #[test]
            fn a_split_keeps_both_halves_in_place() {
                super::a_split_keeps_both_halves_in_place::<$backend>()
            }
            #[test]
            fn a_split_at_either_end() {
                super::a_split_at_either_end::<$backend>()
            }

            #[test]
            fn an_insert_after_lands_in_place_in_one_edit() {
                super::an_insert_after_lands_in_place_in_one_edit::<$backend>()
            }
            #[test]
            fn a_split_of_a_crossed_off_item() {
                super::a_split_of_a_crossed_off_item::<$backend>()
            }
            #[test]
            fn a_split_keeps_a_peer_edit_it_crossed() {
                super::a_split_keeps_a_peer_edit_it_crossed::<$backend>()
            }
            #[test]
            fn a_split_of_a_missing_item_is_refused() {
                super::a_split_of_a_missing_item_is_refused::<$backend>()
            }
            #[test]
            fn an_item_edit_replays_onto_a_peer_line() {
                super::an_item_edit_replays_onto_a_peer_line::<$backend>()
            }
            #[test]
            fn concurrent_typing_in_one_item_keeps_both() {
                super::concurrent_typing_in_one_item_keeps_both::<$backend>()
            }
            #[test]
            fn concurrent_typing_at_different_places_in_one_item_interleaves() {
                super::concurrent_typing_at_different_places_in_one_item_interleaves::<$backend>()
            }
            #[test]
            fn typing_outside_ascii_in_one_item_converges() {
                super::typing_outside_ascii_in_one_item_converges::<$backend>()
            }
            #[test]
            fn a_concurrent_delete_and_edit_do_not_resurrect_a_ghost() {
                super::a_concurrent_delete_and_edit_do_not_resurrect_a_ghost::<$backend>()
            }
            #[test]
            fn a_blank_item_dropped_on_one_device_is_hidden_everywhere() {
                super::a_blank_item_dropped_on_one_device_is_hidden_everywhere::<$backend>()
            }
            #[test]
            fn text_typed_into_a_blank_a_peer_dropped_brings_it_back() {
                super::text_typed_into_a_blank_a_peer_dropped_brings_it_back::<$backend>()
            }
            #[test]
            fn typing_into_an_item_already_dropped_is_not_an_error() {
                super::typing_into_an_item_already_dropped_is_not_an_error::<$backend>()
            }
            #[test]
            fn dropping_an_item_that_has_text_leaves_it_shown() {
                super::dropping_an_item_that_has_text_leaves_it_shown::<$backend>()
            }
            #[test]
            fn many_concurrent_edits_converge() {
                super::many_concurrent_edits_converge::<$backend>()
            }
            #[test]
            fn three_devices_converge() {
                super::three_devices_converge::<$backend>()
            }
            #[test]
            fn snapshots_round_trip() {
                super::snapshots_round_trip::<$backend>()
            }
        }
    };
}

#[cfg(feature = "automerge-backend")]
backend_suite!(automerge, easynotes_core::crdt::AutomergeNote);
#[cfg(feature = "yrs-backend")]
backend_suite!(yrs, easynotes_core::crdt::YrsNote);

/// flutter_rust_bridge dispatches Rust calls onto a worker pool, so a document
/// that cannot cross a thread boundary cannot be driven from Flutter at all.
///
/// This is not hypothetical for Yrs: its `Subscription` handle wraps a
/// `Box<dyn Drop>` that is neither `Send` nor `Sync`, so the natural way to
/// observe updates pins the document to one thread. `YrsNote` uses a *keyed*
/// subscription to avoid holding one. If someone changes that back, this fails.
#[test]
fn both_backends_are_send() {
    fn assert_send<T: Send>() {}
    #[cfg(feature = "automerge-backend")]
    assert_send::<easynotes_core::crdt::AutomergeNote>();
    #[cfg(feature = "yrs-backend")]
    assert_send::<easynotes_core::crdt::YrsNote>();
    assert_send::<NoteCore<easynotes_core::crdt::AutomergeNote, MemoryStore, MemoryKeyring>>();
}
