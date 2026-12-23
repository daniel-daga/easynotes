//! What this person adds over and over: the per-note history and the lines it
//! offers back.
//!
//! Three claims, and they are the reason the feature is allowed to exist at all:
//!
//! * it never touches the note — no envelope, no CRDT edit, nothing a partner or
//!   the relay can see;
//! * it is per note, so the history of one list is not a profile of a person;
//! * it is forgettable, and forgetting it is one call.
//!
//! The ranking itself is unit-tested in `crate::suggestions`; what is tested here
//! is the plumbing through a real core and the promises above.

use easynotes_core::crdt::NoteDoc;
use easynotes_core::ids::{ItemId, NoteId};
use easynotes_core::note::NoteCore;
use easynotes_core::store::{MemoryKeyring, MemoryStore};
use easynotes_core::suggestions::History;

type Core<D> = NoteCore<D, MemoryStore, MemoryKeyring>;

const DAY: i64 = 86_400;
const NOW: i64 = 400 * DAY;

fn core<D: NoteDoc>() -> Core<D> {
    NoteCore::open(MemoryStore::new(), MemoryKeyring::new()).unwrap()
}

fn pair<D: NoteDoc>() -> (Core<D>, Core<D>, NoteId) {
    let mut a = core::<D>();
    let id = a.create_note(Default::default()).unwrap();
    let blob = a.export_share_blob(id).unwrap();
    let mut b = core::<D>();
    assert_eq!(b.import_share_blob(&blob).unwrap(), id);
    let created: Vec<Vec<u8>> = a
        .unsent(id, None)
        .unwrap()
        .into_iter()
        .map(|(_, e)| e)
        .collect();
    for e in created {
        b.apply_remote(id, &e).unwrap();
    }
    (a, b, id)
}

/// Added on two occasions, which is what a blank row asks for.
fn remember_twice<D: NoteDoc>(core: &mut Core<D>, id: NoteId, text: &str) {
    core.remember_item(id, text, None, NOW).unwrap();
    core.remember_item(id, text, None, NOW).unwrap();
}

fn add_crossed<D: NoteDoc>(core: &mut Core<D>, id: NoteId, text: &str) -> ItemId {
    let (item, _) = core.add_item(id, text).unwrap();
    core.set_checked(id, item, true).unwrap();
    item
}

// ---------------------------------------------------------------------------

fn what_was_added_comes_back_and_nothing_is_sent<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    let before = a.unsent(id, None).unwrap().len();

    remember_twice(&mut a, id, "Milk");
    remember_twice(&mut a, id, "Bread");
    a.remember_item(id, "Milk", None, NOW + 60).unwrap();

    assert_eq!(
        a.suggestions(id, "", 5, NOW).unwrap(),
        ["Milk", "Bread"],
        "three times is a stronger offer than twice"
    );
    assert_eq!(
        a.unsent(id, None).unwrap().len(),
        before,
        "remembering is this device's own: there is nothing to send"
    );
}

fn nothing_already_on_the_list_is_suggested<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    a.add_item(id, "milk").unwrap();
    remember_twice(&mut a, id, "Milk");
    remember_twice(&mut a, id, "Butter");

    // Matching a line already on the list is not a suggestion, whatever case it
    // was remembered in.
    assert_eq!(a.suggestions(id, "", 5, NOW).unwrap(), ["Butter"]);
}

fn a_history_belongs_to_one_list<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    let other = a.create_note(Default::default()).unwrap();
    a.remember_item(id, "Milk", None, NOW).unwrap();

    assert_eq!(a.suggestions(id, "mi", 5, NOW).unwrap(), ["Milk"]);
    assert!(
        a.suggestions(other, "mi", 5, NOW).unwrap().is_empty(),
        "another list learns nothing about this one"
    );
}

fn suggestions_turned_off_learn_nothing_and_offer_nothing<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    remember_twice(&mut a, id, "Milk");
    add_crossed(&mut a, id, "Eggs");
    a.set_suggestions_enabled(false).unwrap();

    remember_twice(&mut a, id, "Bread");
    assert!(a.suggestions(id, "", 5, NOW).unwrap().is_empty());

    // And the setting is a placement, not a note: it travels to this person's
    // other devices and to nobody else's.
    a.set_suggestions_enabled(true).unwrap();
    assert_eq!(
        a.suggestions(id, "", 5, NOW).unwrap(),
        ["Milk", "Eggs"],
        "what was learned before the switch is still there"
    );
}

fn forgetting_one_list_forgets_only_that_list<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    let other = a.create_note(Default::default()).unwrap();
    remember_twice(&mut a, id, "Milk");
    remember_twice(&mut a, other, "Cable ties");

    a.forget_history(id).unwrap();

    assert!(a.suggestions(id, "", 5, NOW).unwrap().is_empty());
    assert_eq!(a.suggestions(other, "", 5, NOW).unwrap(), ["Cable ties"]);
}

fn forgetting_everything_says_how_much_there_was<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    let other = a.create_note(Default::default()).unwrap();
    let empty = a.create_note(Default::default()).unwrap();
    remember_twice(&mut a, id, "Milk");
    remember_twice(&mut a, other, "Cable ties");

    assert_eq!(a.forget_all_history().unwrap(), 2);
    assert!(a.suggestions(id, "", 5, NOW).unwrap().is_empty());
    assert!(a.suggestions(other, "", 5, NOW).unwrap().is_empty());
    assert!(
        a.suggestions(empty, "", 5, NOW).unwrap().is_empty(),
        "a list that never had a history is not an error"
    );
    // Nothing left to forget is not an error either.
    assert_eq!(a.forget_all_history().unwrap(), 0);
}

fn a_note_that_loses_its_history_on_deletion_loses_it_for_good<D: NoteDoc>() {
    // Deleting a note for good clears every metadata row it had, the history
    // among them — the promise permanent deletion already makes. The note ID is
    // then unknown, so nothing can ask for the history back.
    let (mut a, _, id) = pair::<D>();
    a.remember_item(id, "Milk", None, NOW).unwrap();
    a.forget_note(id).unwrap();

    assert!(a.suggestions(id, "", 5, NOW).is_err());
}

fn the_newest_spelling_is_the_one_offered<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    a.remember_item(id, "oat milk", None, NOW).unwrap();
    a.remember_item(id, "Oat milk", None, NOW + 60).unwrap();

    assert_eq!(a.suggestions(id, "o", 5, NOW + 60).unwrap(), ["Oat milk"]);
}

fn what_is_crossed_off_is_offered_and_what_is_open_is_not<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    for line in ["Milk", "Oat milk", "Bread"] {
        remember_twice(&mut a, id, line);
    }
    add_crossed(&mut a, id, "milk");
    a.add_item(id, " OAT   milk ").unwrap();
    // Still to do as well as done once: it is on the list.
    add_crossed(&mut a, id, "Bread");
    a.add_item(id, "Bread").unwrap();

    assert_eq!(
        a.suggestions(id, "", 5, NOW).unwrap(),
        ["Milk"],
        "in the spelling this person uses"
    );
}

fn a_heading_holds_nothing_back<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    remember_twice(&mut a, id, "Bread");
    let (heading, _) = a.add_heading(id, "Bread").unwrap();
    assert_eq!(a.suggestions(id, "", 5, NOW).unwrap(), ["Bread"]);

    // Nor is it offered, even with the tick a build that does not know
    // headings can put on one.
    a.forget_history(id).unwrap();
    a.set_checked(id, heading, true).unwrap();
    assert!(a.suggestions(id, "", 5, NOW).unwrap().is_empty());
}

fn a_line_crossed_off_by_somebody_else_is_offered_once<D: NoteDoc>() {
    let (mut a, mut b, id) = pair::<D>();
    let before = b.unsent(id, None).unwrap().len();
    add_crossed(&mut b, id, "Rye bread");
    add_crossed(&mut b, id, "Rye bread");
    let made: Vec<Vec<u8>> = b
        .unsent(id, None)
        .unwrap()
        .into_iter()
        .skip(before)
        .map(|(_, e)| e)
        .collect();
    for e in made {
        a.apply_remote(id, &e).unwrap();
    }

    // On the first day of this device, with nothing remembered on it.
    assert_eq!(a.suggestions(id, "", 5, NOW).unwrap(), ["Rye bread"]);
    assert_eq!(a.suggestions(id, "ry", 5, NOW).unwrap(), ["Rye bread"]);
    assert_eq!(
        a.forget_all_history().unwrap(),
        0,
        "offering it does not store it"
    );
}

fn a_blank_row_leaves_out_what_was_added_once<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    a.remember_item(id, "Mikl", None, NOW).unwrap();
    assert!(a.suggestions(id, "", 5, NOW).unwrap().is_empty());
    assert_eq!(a.suggestions(id, "m", 5, NOW).unwrap(), ["Mikl"]);
}

fn a_corrected_typo_is_forgotten<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    a.remember_item(id, "Mikl", None, NOW).unwrap();
    a.remember_item(id, "Milk", Some("Mikl"), NOW).unwrap();
    assert_eq!(a.suggestions(id, "mi", 5, NOW).unwrap(), ["Milk"]);
}

fn ticking_is_not_a_use<D: NoteDoc>() {
    let (mut a, _, id) = pair::<D>();
    a.remember_item(id, "Milk", None, NOW).unwrap();
    let (item, _) = a.add_item(id, "Milk").unwrap();
    for checked in [true, false, true] {
        a.set_checked(id, item, checked).unwrap();
    }
    a.remove_item(id, item).unwrap();

    // Added once and gone from the note: were a tick a use, a blank row would
    // have it.
    assert!(a.suggestions(id, "", 5, NOW).unwrap().is_empty());
    assert_eq!(a.suggestions(id, "mi", 5, NOW).unwrap(), ["Milk"]);
}

/// The row as 0.1.18 wrote it, byte for byte: its shape has not changed, and a
/// history kept since then is what the first suggestions are made of.
#[test]
fn a_history_written_by_an_earlier_release_is_read() {
    let raw = br#"{"v":1,"entries":[{"text":"Milk","count":2,"last":34560000}]}"#;
    let history = History::open(raw);
    assert_eq!(history.suggest("", NOW, 5, &[], &[]), ["Milk"]);
    assert_eq!(history.to_bytes(), raw);
}

// ---------------------------------------------------------------------------

macro_rules! backend_suite {
    ($mod_name:ident, $backend:ty, [$($name:ident),* $(,)?]) => {
        mod $mod_name {
            $(
                #[test]
                fn $name() {
                    super::$name::<$backend>()
                }
            )*
        }
    };
}

macro_rules! both_backends {
    ($($name:ident),* $(,)?) => {
        #[cfg(feature = "automerge-backend")]
        backend_suite!(automerge, easynotes_core::crdt::AutomergeNote, [$($name),*]);
        #[cfg(feature = "yrs-backend")]
        backend_suite!(yrs, easynotes_core::crdt::YrsNote, [$($name),*]);
    };
}

both_backends!(
    what_was_added_comes_back_and_nothing_is_sent,
    nothing_already_on_the_list_is_suggested,
    a_history_belongs_to_one_list,
    suggestions_turned_off_learn_nothing_and_offer_nothing,
    forgetting_one_list_forgets_only_that_list,
    forgetting_everything_says_how_much_there_was,
    a_note_that_loses_its_history_on_deletion_loses_it_for_good,
    the_newest_spelling_is_the_one_offered,
    what_is_crossed_off_is_offered_and_what_is_open_is_not,
    a_heading_holds_nothing_back,
    a_line_crossed_off_by_somebody_else_is_offered_once,
    a_blank_row_leaves_out_what_was_added_once,
    a_corrected_typo_is_forgotten,
    ticking_is_not_a_use,
);
