//! Tables in a note ([ADR 0042](../../docs/decisions.md#adr-0042)): what two
//! people can do to one at the same moment, and what a build that has never
//! heard of them does to it. Over both CRDT backends, like `convergence.rs`.

use easynotes_core::crdt::table::{ANCHOR, MAX_COLUMNS, MAX_ROWS};
use easynotes_core::crdt::{Axis, Edit, NewItem, NoteDoc, NoteView, TableView};
use easynotes_core::error::CoreError;
use easynotes_core::ids::{ItemId, LineId, NoteId, TableId};
use easynotes_core::note::{NoteCore, NoteKind};
use easynotes_core::store::{MemoryKeyring, MemoryStore};

type Core<D> = NoteCore<D, MemoryStore, MemoryKeyring>;

fn core<D: NoteDoc>() -> Core<D> {
    NoteCore::open(MemoryStore::new(), MemoryKeyring::new()).unwrap()
}

/// Everything `from` has written goes to `to`. Re-delivery is a no-op, so this
/// is all a test needs to say "and now they are both online".
fn send<D: NoteDoc>(from: &Core<D>, to: &mut Core<D>, id: NoteId) {
    for (_, envelope) in from.unsent(id, None).unwrap() {
        to.apply_remote(id, &envelope).unwrap();
    }
}

fn sync<D: NoteDoc>(a: &mut Core<D>, b: &mut Core<D>, id: NoteId) -> NoteView {
    send(a, b, id);
    send(b, a, id);
    let view = a.view(id).unwrap();
    assert_eq!(
        view,
        b.view(id).unwrap(),
        "the two devices did not converge"
    );
    view
}

fn grid(rows: &[&[&str]]) -> Vec<Vec<String>> {
    rows.iter()
        .map(|row| row.iter().map(|s| s.to_string()).collect())
        .collect()
}

/// Two devices on one text note that says `body`.
fn text_pair<D: NoteDoc>(body: &str) -> (Core<D>, Core<D>, NoteId) {
    let mut a = core::<D>();
    let id = a.create_note(NoteKind::Text).unwrap();
    a.set_body(id, body).unwrap();
    let mut b = core::<D>();
    b.import_share_blob(&a.export_share_blob(id).unwrap())
        .unwrap();
    sync(&mut a, &mut b, id);
    (a, b, id)
}

/// The same with a table between the note's two lines.
fn table_pair<D: NoteDoc>(cells: &[&[&str]]) -> (Core<D>, Core<D>, NoteId, TableId) {
    let (mut a, mut b, id) = text_pair::<D>("before\nafter");
    let (table, _) = a.insert_table(id, 7, grid(cells)).unwrap();
    sync(&mut a, &mut b, id);
    (a, b, id, table)
}

fn the_table(view: &NoteView) -> &TableView {
    assert_eq!(view.tables.len(), 1);
    &view.tables[0]
}

fn line<D: NoteDoc>(core: &Core<D>, id: NoteId, axis: Axis, index: usize) -> LineId {
    the_table(&core.view(id).unwrap()).lines(axis)[index].id
}

/// Type `to` into a cell named by where it is.
fn fill<D: NoteDoc>(core: &mut Core<D>, id: NoteId, row: usize, column: usize, to: &str) {
    let view = core.view(id).unwrap();
    let table = the_table(&view);
    let from = &table.cells[row][column];
    core.edit_cell(
        id,
        table.id,
        table.rows[row].id,
        table.columns[column].id,
        from,
        to,
    )
    .unwrap();
}

/// What stands at each table's place in the body.
fn assert_anchored(view: &NoteView) {
    let body: Vec<char> = view.body.chars().collect();
    for table in &view.tables {
        assert_eq!(table.at.map(|at| body[at]), Some(ANCHOR));
    }
}

// ---------------------------------------------------------------------------

fn a_table_arrives_whole_and_in_its_place<D: NoteDoc>() {
    let (a, b, id, table) = table_pair::<D>(&[&["item", "amount"], &["milk", "2"]]);
    let view = b.view(id).unwrap();
    assert_eq!(view.body, format!("before\n{ANCHOR}\nafter"));
    let shown = the_table(&view);
    assert_eq!((shown.id, shown.at), (table, Some(7)));
    assert_eq!(shown.cells, grid(&[&["item", "amount"], &["milk", "2"]]));
    assert_eq!(a.view(id).unwrap(), view);
}

fn a_table_gets_a_line_of_its_own<D: NoteDoc>() {
    for (body, at, expected) in [
        ("", 0, "@\n"),
        ("one", 0, "@\none"),
        ("one", 99, "one\n@\n"),
        ("one\n", 4, "one\n@\n"),
        ("grün🎉e", 5, "grün🎉\n@\ne"),
        ("a\n\nb", 2, "a\n@\nb"),
    ] {
        let (mut a, _, id) = text_pair::<D>(body);
        a.insert_table(id, at, grid(&[&["", ""], &["", ""]]))
            .unwrap();
        let view = a.view(id).unwrap();
        assert_eq!(view.body.replace(ANCHOR, "@"), expected, "{body:?} at {at}");
        assert_anchored(&view);
    }
}

fn short_rows_are_filled_up<D: NoteDoc>() {
    let (mut a, _, id) = text_pair::<D>("");
    a.insert_table(id, 0, grid(&[&["a"], &["b", "c"]])).unwrap();
    assert_eq!(
        the_table(&a.view(id).unwrap()).cells,
        grid(&[&["a", ""], &["b", "c"]])
    );
}

fn two_tables_are_drawn_where_they_stand<D: NoteDoc>() {
    let (mut a, mut b, id) = text_pair::<D>("one\ntwo");
    // The second is put above the first, so making order and place disagree.
    a.insert_table(id, 7, grid(&[&["below"]])).unwrap();
    a.insert_table(id, 0, grid(&[&["above"]])).unwrap();
    let names = |view: &NoteView| -> Vec<String> {
        view.tables.iter().map(|t| t.cells[0][0].clone()).collect()
    };
    let view = sync(&mut a, &mut b, id);
    assert_anchored(&view);
    assert_eq!(names(&view), ["above", "below"]);
    // And they keep that order once neither has a place.
    a.set_kind(id, NoteKind::Checklist).unwrap();
    assert_eq!(names(&sync(&mut a, &mut b, id)), ["above", "below"]);
}

fn two_people_adding_a_table_at_once_get_both<D: NoteDoc>() {
    for body in ["", "text"] {
        let (mut a, mut b, id) = text_pair::<D>(body);
        a.insert_table(id, 0, grid(&[&["a"]])).unwrap();
        b.insert_table(id, 0, grid(&[&["b"]])).unwrap();
        let view = sync(&mut a, &mut b, id);
        assert_eq!(view.tables.len(), 2);
        assert_anchored(&view);
    }
}

fn typing_around_a_table_moves_its_place<D: NoteDoc>() {
    let (mut a, mut b, id, _) = table_pair::<D>(&[&["x"]]);
    a.edit_body(
        id,
        &format!("before\n{ANCHOR}\nafter"),
        &format!("ä🎉 before\n{ANCHOR}\nafter"),
    )
    .unwrap();
    // Straight after the anchor, where the text can take its attribute on.
    b.edit_body(
        id,
        &format!("before\n{ANCHOR}\nafter"),
        &format!("before\n{ANCHOR}\nand after"),
    )
    .unwrap();
    b.edit_body_splice(id, 8, 0, "!", b.rev(id).unwrap())
        .unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(view.body, format!("ä🎉 before\n{ANCHOR}!\nand after"));
    assert_eq!(the_table(&view).at, Some(10));
}

/// One edit that changes the text on either side of two tables, as a replace-all
/// or a sync that was held back makes. Neither table loses its place.
fn one_edit_on_both_sides_of_a_table_leaves_it_there<D: NoteDoc>() {
    let (mut a, mut b, id, _) = table_pair::<D>(&[&["x"]]);
    a.insert_table(id, 0, grid(&[&["y"]])).unwrap();
    a.set_body(id, format!("ä{ANCHOR}\nBEFORE\n{ANCHOR}\nAFTER🎉"))
        .unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(view.body, format!("ä{ANCHOR}\nBEFORE\n{ANCHOR}\nAFTER🎉"));
    let places: Vec<_> = view.tables.iter().map(|t| t.at).collect();
    assert_eq!(places, [Some(1), Some(10)]);
}

fn an_anchor_somebody_pasted_is_not_a_table<D: NoteDoc>() {
    let (mut a, _, id) = text_pair::<D>(&format!("x{ANCHOR}y"));
    assert!(a.view(id).unwrap().tables.is_empty());
    let (table, _) = a.insert_table(id, 3, grid(&[&["x"]])).unwrap();
    let view = a.view(id).unwrap();
    assert_eq!(the_table(&view).at, Some(4));
    // Nor is one pasted right behind a real one.
    a.edit_body_splice(id, 5, 0, &ANCHOR.to_string(), a.rev(id).unwrap())
        .unwrap();
    assert_eq!(the_table(&a.view(id).unwrap()).at, Some(4));
    a.remove_table(id, table).unwrap();
    assert!(a.view(id).unwrap().body.starts_with(&format!("x{ANCHOR}y")));
}

fn typing_in_different_cells_keeps_both<D: NoteDoc>() {
    let (mut a, mut b, id, _) = table_pair::<D>(&[&["", ""]]);
    fill(&mut a, id, 0, 0, "milk");
    fill(&mut b, id, 0, 1, "2");
    assert_eq!(
        the_table(&sync(&mut a, &mut b, id)).cells,
        grid(&[&["milk", "2"]])
    );
}

/// The cell has never held anything, so neither device has seen it made.
fn typing_in_one_blank_cell_keeps_both<D: NoteDoc>() {
    let (mut a, mut b, id, _) = table_pair::<D>(&[&["", ""]]);
    fill(&mut a, id, 0, 0, "grün🎉 ");
    fill(&mut b, id, 0, 0, "eggs ");
    let text = the_table(&sync(&mut a, &mut b, id)).cells[0][0].clone();
    assert!(text.contains("grün🎉 ") && text.contains("eggs "), "{text}");

    // And it goes on being one cell: an edit across the seam, one at either
    // end, and one from each side at once.
    fill(&mut a, id, 0, 0, "x");
    let text = the_table(&sync(&mut a, &mut b, id)).cells[0][0].clone();
    assert_eq!(text, "x");
    fill(&mut b, id, 0, 0, "<x>");
    fill(&mut a, id, 0, 0, "x!");
    let text = the_table(&sync(&mut a, &mut b, id)).cells[0][0].clone();
    for part in ["<", "x", ">", "!"] {
        assert!(text.contains(part), "{part} is gone from {text}");
    }
}

/// The cell nobody made: one person adds a row, the other a column, and both
/// type where they cross once they see it.
fn a_new_row_crossing_a_new_column_takes_text_from_both<D: NoteDoc>() {
    let (mut a, mut b, id, table) = table_pair::<D>(&[&["a"]]);
    a.insert_table_line(id, table, Axis::Row, 1).unwrap();
    b.insert_table_line(id, table, Axis::Column, 1).unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(the_table(&view).cells, grid(&[&["a", ""], &["", ""]]));
    fill(&mut a, id, 1, 1, "one ");
    fill(&mut b, id, 1, 1, "two ");
    let text = the_table(&sync(&mut a, &mut b, id)).cells[1][1].clone();
    assert!(text.contains("one ") && text.contains("two "), "{text}");
}

fn a_cell_edit_from_a_stale_screen_keeps_what_arrived<D: NoteDoc>() {
    let (mut a, mut b, id, table) = table_pair::<D>(&[&["milk"]]);
    fill(&mut a, id, 0, 0, "oat milk");
    send(&a, &mut b, id);
    let (row, column) = (line(&b, id, Axis::Row, 0), line(&b, id, Axis::Column, 0));
    b.edit_cell(id, table, row, column, "milk", "milk, 2 l")
        .unwrap()
        .unwrap();
    assert_eq!(
        the_table(&sync(&mut a, &mut b, id)).cells[0][0],
        "oat milk, 2 l"
    );
    // Saying what is already there writes nothing.
    assert!(b
        .edit_cell(id, table, row, column, "x", "x")
        .unwrap()
        .is_none());
}

fn lines_are_added_moved_and_removed<D: NoteDoc>() {
    let (mut a, mut b, id, table) = table_pair::<D>(&[&["a1", "b1"], &["a2", "b2"]]);
    a.insert_table_line(id, table, Axis::Row, 1).unwrap();
    a.insert_table_line(id, table, Axis::Column, 0).unwrap();
    assert_eq!(
        the_table(&a.view(id).unwrap()).cells,
        grid(&[&["", "a1", "b1"], &["", "", ""], &["", "a2", "b2"]])
    );
    let last = line(&a, id, Axis::Row, 2);
    a.move_table_line(id, table, Axis::Row, last, 0).unwrap();
    let b_column = line(&a, id, Axis::Column, 2);
    a.move_table_line(id, table, Axis::Column, b_column, 1)
        .unwrap();
    assert_eq!(
        the_table(&a.view(id).unwrap()).cells,
        grid(&[&["", "b2", "a2"], &["", "b1", "a1"], &["", "", ""]])
    );
    let blank = line(&a, id, Axis::Column, 0);
    a.remove_table_line(id, table, Axis::Column, blank).unwrap();
    let blank = line(&a, id, Axis::Row, 2);
    a.remove_table_line(id, table, Axis::Row, blank).unwrap();
    assert_eq!(
        the_table(&sync(&mut a, &mut b, id)).cells,
        grid(&[&["b2", "a2"], &["b1", "a1"]])
    );
}

fn moving_one_row_twice_at_once_leaves_one_row<D: NoteDoc>() {
    let (mut a, mut b, id, table) = table_pair::<D>(&[&["1"], &["2"], &["3"]]);
    let row = line(&a, id, Axis::Row, 2);
    a.move_table_line(id, table, Axis::Row, row, 0).unwrap();
    b.move_table_line(id, table, Axis::Row, row, 1).unwrap();
    let view = sync(&mut a, &mut b, id);
    let mut cells = the_table(&view).cells.concat();
    cells.sort();
    assert_eq!(cells, ["1", "2", "3"]);
}

/// Both rows get the same order key, and a third still fits between them.
fn two_rows_added_at_once_are_both_there<D: NoteDoc>() {
    let (mut a, mut b, id, table) = table_pair::<D>(&[&["head"]]);
    a.insert_table_line(id, table, Axis::Row, 1).unwrap();
    b.insert_table_line(id, table, Axis::Row, 1).unwrap();
    assert_eq!(the_table(&sync(&mut a, &mut b, id)).rows.len(), 3);
    a.insert_table_line(id, table, Axis::Row, 2).unwrap();
    assert_eq!(the_table(&sync(&mut a, &mut b, id)).rows.len(), 4);
}

/// Deleting wins, whatever the other person was doing to the row, and neither
/// typing in it nor moving it brings it back.
fn a_deleted_row_stays_deleted<D: NoteDoc>() {
    let (mut a, mut b, id, table) = table_pair::<D>(&[&["1"], &["2"], &["3"]]);
    let row = line(&a, id, Axis::Row, 1);
    a.remove_table_line(id, table, Axis::Row, row).unwrap();
    fill(&mut b, id, 1, 0, "2, typed meanwhile");
    b.move_table_line(id, table, Axis::Row, row, 0).unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(the_table(&view).cells, grid(&[&["1"], &["3"]]));

    let column = line(&b, id, Axis::Column, 0);
    for refused in [
        b.edit_cell(id, table, row, column, "", "x").map(|_| ()),
        b.move_table_line(id, table, Axis::Row, row, 0).map(|_| ()),
        b.remove_table_line(id, table, Axis::Row, row).map(|_| ()),
    ] {
        assert!(matches!(refused, Err(CoreError::UnknownTable(_))));
    }
}

fn removing_the_last_line_removes_the_table<D: NoteDoc>() {
    for axis in [Axis::Row, Axis::Column] {
        let (mut a, mut b, id, table) = table_pair::<D>(&[&["1"]]);
        let only = line(&a, id, axis, 0);
        a.remove_table_line(id, table, axis, only).unwrap();
        let view = sync(&mut a, &mut b, id);
        assert!(view.tables.is_empty());
        assert_eq!(view.body, "before\nafter");
    }
}

/// Each deletes the row the other kept. What is left is a table with nothing in
/// it, which is not drawn; a row added to it meanwhile keeps it there.
fn two_people_can_empty_a_table_between_them<D: NoteDoc>() {
    for third in [false, true] {
        let (mut a, mut b, id, table) = table_pair::<D>(&[&["1"], &["2"]]);
        let (first, second) = (line(&a, id, Axis::Row, 0), line(&a, id, Axis::Row, 1));
        a.remove_table_line(id, table, Axis::Row, first).unwrap();
        b.remove_table_line(id, table, Axis::Row, second).unwrap();
        if third {
            b.insert_table_line(id, table, Axis::Row, 1).unwrap();
        }
        let view = sync(&mut a, &mut b, id);
        assert_eq!(view.tables.len(), usize::from(third));
    }
}

fn a_removed_table_leaves_no_trace_in_the_note<D: NoteDoc>() {
    let (mut a, mut b, id, table) = table_pair::<D>(&[&["secret"]]);
    a.remove_table(id, table).unwrap();
    // Meanwhile: typing in it, giving it a row, and removing it as well.
    fill(&mut b, id, 0, 0, "secret!");
    b.insert_table_line(id, table, Axis::Row, 0).unwrap();
    b.remove_table(id, table).unwrap();
    let view = sync(&mut a, &mut b, id);
    assert!(view.tables.is_empty());
    assert_eq!(view.body, "before\nafter");
    assert!(matches!(
        a.remove_table(id, table),
        Err(CoreError::UnknownTable(_))
    ));
}

fn a_table_has_a_size_limit<D: NoteDoc>() {
    let (mut a, _, id) = text_pair::<D>("");
    let refused = |r: Result<(), CoreError>| assert!(matches!(r, Err(CoreError::Table(_))));
    let blank = |rows, columns| vec![vec![String::new(); columns]; rows];
    refused(a.insert_table(id, 0, blank(0, 0)).map(|_| ()));
    refused(a.insert_table(id, 0, blank(2, 0)).map(|_| ()));
    refused(a.insert_table(id, 0, blank(MAX_ROWS + 1, 1)).map(|_| ()));
    refused(a.insert_table(id, 0, blank(1, MAX_COLUMNS + 1)).map(|_| ()));
    let (table, _) = a.insert_table(id, 0, blank(MAX_ROWS, MAX_COLUMNS)).unwrap();
    for axis in [Axis::Row, Axis::Column] {
        refused(a.insert_table_line(id, table, axis, 0).map(|_| ()));
    }
    let list = a.create_note(NoteKind::Checklist).unwrap();
    refused(a.insert_table(list, 0, blank(1, 1)).map(|_| ()));
}

fn switching_to_a_checklist_keeps_the_table<D: NoteDoc>() {
    let (mut a, mut b, id, table) = table_pair::<D>(&[&["milk", "2"]]);
    a.set_kind(id, NoteKind::Checklist).unwrap();
    fill(&mut b, id, 0, 1, "3");
    let view = sync(&mut a, &mut b, id);
    let texts: Vec<&str> = view.items.iter().map(|i| i.text.as_str()).collect();
    assert_eq!(texts, ["before", "after"]);
    let shown = the_table(&view);
    assert_eq!((shown.id, shown.at), (table, None));
    assert_eq!(shown.cells, grid(&[&["milk", "3"]]));
    // Still a table to work on, and still one when it is text again.
    fill(&mut a, id, 0, 0, "oats");
    a.set_kind(id, NoteKind::Text).unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(the_table(&view).cells, grid(&[&["oats", "3"]]));
    assert!(!view.body.contains(ANCHOR));
}

/// What a build from before tables does to such a note, as the edits it writes:
/// it sees the bare character and treats it as text.
fn an_older_build_cannot_lose_a_table<D: NoteDoc>() {
    // It rewrites the text around the anchor, or deletes it.
    let (mut a, mut b, id, _) = table_pair::<D>(&[&["milk"]]);
    b.apply_local(id, Edit::SetBody(format!("before\n{ANCHOR}\nafter!")))
        .unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(view.body, format!("before\n{ANCHOR}\nafter!"));
    assert_eq!(the_table(&view).at, Some(7));
    b.apply_local(id, Edit::SetBody("gone".into())).unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(the_table(&view).at, None);
    assert_eq!(the_table(&view).cells, grid(&[&["milk"]]));

    // It makes an item of every line, the anchor's included.
    let (mut a, mut b, id, _) = table_pair::<D>(&[&["milk"]]);
    let stray = ItemId::random();
    let item = |id, text: &str, order: &str| NewItem {
        id,
        text: text.into(),
        checked: false,
        order: order.into(),
        heading: false,
    };
    b.apply_local(
        id,
        Edit::ToChecklist {
            items: vec![
                item(ItemId::random(), "before", "K"),
                item(stray, &ANCHOR.to_string(), "V"),
            ],
        },
    )
    .unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(view.items.len(), 1);
    assert_eq!(view.dropped_items, [stray]);
    assert_eq!(the_table(&view).cells, grid(&[&["milk"]]));
    // Words somebody puts in it are words, and shown.
    a.set_item_text(id, stray, "bread").unwrap();
    assert_eq!(sync(&mut a, &mut b, id).items.len(), 2);
}

fn a_table_survives_a_snapshot_and_a_relaunch<D: NoteDoc>() {
    let (mut a, _, id, table) = table_pair::<D>(&[&["milk", ""], &["", "2"]]);
    let row = line(&a, id, Axis::Row, 0);
    a.move_table_line(id, table, Axis::Row, row, 1).unwrap();
    let before = a.view(id).unwrap();
    a.save_snapshot(id).unwrap();
    a.compact(id).unwrap();
    let (store, keyring) = a.into_parts();
    let mut again = NoteCore::<D, _, _>::open(store, keyring).unwrap();
    assert_eq!(again.open_note(id).unwrap(), before);
}

fn a_fold_of_table_edits_does_what_they_did<D: NoteDoc>() {
    let (mut a, mut b, id) = text_pair::<D>("one");
    let mut wire = Vec::new();
    let (table, envelope) = a.insert_table(id, 1, grid(&[&["", "x"]])).unwrap();
    wire.push(envelope);
    let (row, column) = (line(&a, id, Axis::Row, 0), line(&a, id, Axis::Column, 0));
    let mut from = String::new();
    for c in "oat milk".chars() {
        let to = format!("{from}{c}");
        wire.extend(a.edit_cell(id, table, row, column, &from, &to).unwrap());
        from = to;
    }
    let folded = a.squash(id, &wire).unwrap();
    assert!(folded.len() < wire.len());
    for envelope in &folded {
        b.apply_remote(id, envelope).unwrap();
    }
    assert_eq!(a.view(id).unwrap(), b.view(id).unwrap());
}

fn a_table_becomes_text_and_text_a_table<D: NoteDoc>() {
    let cells = grid(&[&["a|b", ""], &["grün\n🎉", "2"]]);
    let markdown = "| a\\|b |  |\n| --- | --- |\n| grün<br>🎉 | 2 |";
    let (mut a, mut b, id) = text_pair::<D>("🎉 before\nafter");
    let (table, _) = a.insert_table(id, 9, cells.clone()).unwrap();
    sync(&mut a, &mut b, id);
    // At the same moment somebody types around it.
    b.set_body(id, format!("🎉🎉 before\n{ANCHOR}\nafter!"))
        .unwrap();
    a.table_to_text(id, table).unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(view.body, format!("🎉🎉 before\n{markdown}\nafter!"));
    assert!(view.tables.is_empty());

    b.set_body(id, format!("{}\nand", view.body)).unwrap();
    let (again, _) = a.text_to_table(id, markdown, 0).unwrap().unwrap();
    assert_ne!(again, table);
    let view = sync(&mut a, &mut b, id);
    assert_eq!(view.body, format!("🎉🎉 before\n{ANCHOR}\nafter!\nand"));
    assert_eq!(the_table(&view).cells, cells);
    assert_anchored(&view);

    // One without a place goes to the end.
    a.set_body(id, "words").unwrap();
    a.table_to_text(id, again).unwrap();
    let view = sync(&mut a, &mut b, id);
    assert_eq!(view.body, format!("words\n{markdown}"));
    assert!(view.tables.is_empty());
}

fn the_nearest_of_two_texts_becomes_a_table<D: NoteDoc>() {
    let text = "a\tb\n1\t2";
    let (mut a, _, id) = text_pair::<D>(&format!("ä{text} x\n{text}\n"));
    assert!(a.text_to_table(id, "no table", 0).unwrap().is_none());
    assert!(a.text_to_table(id, "c\td\n1\t2", 0).unwrap().is_none());
    a.text_to_table(id, text, 9).unwrap().unwrap();
    let view = a.view(id).unwrap();
    assert_eq!(view.body, format!("ä{text} x\n{ANCHOR}\n"));
    // In the middle of a line it still gets one of its own.
    a.text_to_table(id, text, 9).unwrap().unwrap();
    let view = a.view(id).unwrap();
    assert_eq!(view.body, format!("ä\n{ANCHOR}\n x\n{ANCHOR}\n"));
    assert_eq!(view.tables.len(), 2);
    assert_anchored(&view);
    assert!(a.text_to_table(id, text, 0).unwrap().is_none());
}

fn a_note_leaves_as_markdown<D: NoteDoc>() {
    let table = "| milk | 2 |\n| --- | --- |\n| a\\|b |  |";
    for (body, at, expected) in [
        ("before\nafter", 7, "before\n\n@\n\nafter"),
        ("before\n\n\nafter", 8, "before\n\n@\n\nafter"),
        ("oneline", 3, "one\n\n@\n\nline"),
        ("before\n", 7, "before\n\n@"),
        ("", 0, "@"),
    ] {
        let (mut a, _, id) = text_pair::<D>(body);
        a.insert_table(id, at, grid(&[&["milk", "2"], &["a|b", ""]]))
            .unwrap();
        assert_eq!(
            a.body_text(id).unwrap(),
            expected.replace('@', table),
            "{body:?} at {at}"
        );
    }

    // Two in a row, and one that has lost its place goes last.
    let (mut a, _, id) = text_pair::<D>("x");
    a.insert_table(id, 1, grid(&[&["2"]])).unwrap();
    a.insert_table(id, 0, grid(&[&["1"]])).unwrap();
    let (one, two) = ("| 1 |\n| --- |", "| 2 |\n| --- |");
    assert_eq!(a.body_text(id).unwrap(), format!("{one}\n\nx\n\n{two}"));
    a.set_kind(id, NoteKind::Checklist).unwrap();
    assert_eq!(a.body_text(id).unwrap(), format!("{one}\n\n{two}"));

    // A bare anchor is nothing anywhere else, and text is left alone.
    let (mut a, _, id) = text_pair::<D>(&format!("\n a{ANCHOR}\n\n\n| b\n"));
    assert_eq!(a.body_text(id).unwrap(), "\n a\n\n\n| b\n");
}

fn a_card_and_a_search_read_the_cells<D: NoteDoc>() {
    let (mut a, _, id, _) = table_pair::<D>(&[&["item", "amount"], &["", ""], &["oat\nmilk", "2"]]);
    let preview = |core: &mut Core<D>| core.notes().unwrap()[0].preview.clone();
    assert_eq!(
        preview(&mut a),
        ["before", "item · amount", "oat milk · 2", "after"]
    );
    let hits = a.search("milk before").unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].matched, "before");
    assert_eq!(a.search("oat 2").unwrap()[0].matched, "oat milk · 2");

    // Under the items once it is a checklist, on the card as on the screen.
    a.set_kind(id, NoteKind::Checklist).unwrap();
    assert_eq!(
        preview(&mut a),
        ["before", "after", "item · amount", "oat milk · 2"]
    );
    assert_eq!(a.search("oat").unwrap()[0].matched, "oat milk · 2");
    // And gone with the table.
    let table = the_table(&a.view(id).unwrap()).id;
    a.remove_table(id, table).unwrap();
    assert!(a.search("oat").unwrap().is_empty());
}

/// A small generator, so that a failure names the seed that made it.
struct Dice(u64);

impl Dice {
    fn roll(&mut self, sides: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % sides as u64) as usize
    }
}

fn do_something<D: NoteDoc>(core: &mut Core<D>, id: NoteId, dice: &mut Dice) {
    let view = core.view(id).unwrap();
    let length = view.body.chars().count();
    if view.tables.is_empty() || dice.roll(12) == 0 {
        if view.kind == NoteKind::Text && view.tables.len() < 3 {
            core.insert_table(id, dice.roll(length + 1), grid(&[&["a", "b"], &["c", "d"]]))
                .unwrap();
        } else {
            core.set_kind(id, NoteKind::Text).unwrap();
        }
        return;
    }
    let table = &view.tables[dice.roll(view.tables.len())];
    let axis = [Axis::Row, Axis::Column][dice.roll(2)];
    let lines = table.lines(axis);
    let line = lines[dice.roll(lines.len())].id;
    let to = dice.roll(lines.len() + 1);
    match dice.roll(20) {
        0..=2 => drop(core.insert_table_line(id, table.id, axis, to).unwrap()),
        3..=5 => drop(core.move_table_line(id, table.id, axis, line, to).unwrap()),
        6..=7 => drop(core.remove_table_line(id, table.id, axis, line).unwrap()),
        8 if dice.roll(2) == 0 => drop(core.table_to_text(id, table.id).unwrap()),
        8 => drop(core.remove_table(id, table.id).unwrap()),
        9 => drop(core.set_kind(id, NoteKind::Checklist).unwrap()),
        10..=12 => {
            let at = dice.roll(length + 1);
            let cut = dice.roll(3);
            let word = ["ä🎉", "\n", ""][dice.roll(3)];
            core.edit_body_splice(id, at, cut, word, core.rev(id).unwrap())
                .unwrap();
        }
        _ => {
            let (r, c) = (dice.roll(table.rows.len()), dice.roll(table.columns.len()));
            let from = &table.cells[r][c];
            let mut chars: Vec<char> = from.chars().collect();
            let at = dice.roll(chars.len() + 1);
            let end = (at + dice.roll(3)).min(chars.len());
            chars.splice(at..end, ["ü", "🎉x", ""][dice.roll(3)].chars());
            let to: String = chars.into_iter().collect();
            let (row, column) = (table.rows[r].id, table.columns[c].id);
            core.edit_cell(id, table.id, row, column, from, &to)
                .unwrap();
            let now = core.view(id).unwrap();
            assert_eq!(now.table(table.id).unwrap().cell(row, column), Some(&*to));
        }
    }
}

/// Three devices doing anything at all, apart for a while and then together.
fn whatever_three_devices_do_converges<D: NoteDoc>() {
    for seed in 1..=3u64 {
        let mut dice = Dice(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15));
        let (a, b, id) = text_pair::<D>("one\ntwo\nthree");
        let mut c = core::<D>();
        c.import_share_blob(&a.export_share_blob(id).unwrap())
            .unwrap();
        send(&a, &mut c, id);
        let mut devices = [a, b, c];
        // Where each device's log had been sent up to.
        let mut cursors = [None; 3];
        for _ in 0..5 {
            for device in &mut devices {
                for _ in 0..dice.roll(6) {
                    do_something(device, id, &mut dice);
                }
            }
            let sent: Vec<Vec<Vec<u8>>> = devices
                .iter()
                .zip(&mut cursors)
                .map(|(device, cursor)| {
                    let log = device.unsent(id, *cursor).unwrap();
                    *cursor = log.last().map(|(at, _)| *at).or(*cursor);
                    log.into_iter().map(|(_, e)| e).collect()
                })
                .collect();
            for (i, device) in devices.iter_mut().enumerate() {
                // Each hears the others in an order of its own.
                for j in 1..3 {
                    for envelope in &sent[(i + j) % 3] {
                        device.apply_remote(id, envelope).unwrap();
                    }
                }
            }
            let view = devices[0].view(id).unwrap();
            for device in &devices[1..] {
                assert_eq!(view, device.view(id).unwrap(), "seed {seed}");
            }
        }
    }
}

macro_rules! suite {
    ($($name:ident),* $(,)?) => {
        #[cfg(feature = "automerge-backend")]
        mod automerge {
            $(#[test] fn $name() { super::$name::<easynotes_core::crdt::AutomergeNote>() })*
        }
        #[cfg(feature = "yrs-backend")]
        mod yrs {
            $(#[test] fn $name() { super::$name::<easynotes_core::crdt::YrsNote>() })*
        }
    };
}

suite!(
    a_table_arrives_whole_and_in_its_place,
    a_table_gets_a_line_of_its_own,
    short_rows_are_filled_up,
    two_tables_are_drawn_where_they_stand,
    two_people_adding_a_table_at_once_get_both,
    typing_around_a_table_moves_its_place,
    one_edit_on_both_sides_of_a_table_leaves_it_there,
    an_anchor_somebody_pasted_is_not_a_table,
    typing_in_different_cells_keeps_both,
    typing_in_one_blank_cell_keeps_both,
    a_new_row_crossing_a_new_column_takes_text_from_both,
    a_cell_edit_from_a_stale_screen_keeps_what_arrived,
    lines_are_added_moved_and_removed,
    moving_one_row_twice_at_once_leaves_one_row,
    two_rows_added_at_once_are_both_there,
    a_deleted_row_stays_deleted,
    removing_the_last_line_removes_the_table,
    two_people_can_empty_a_table_between_them,
    a_removed_table_leaves_no_trace_in_the_note,
    a_table_has_a_size_limit,
    switching_to_a_checklist_keeps_the_table,
    an_older_build_cannot_lose_a_table,
    a_table_survives_a_snapshot_and_a_relaunch,
    a_fold_of_table_edits_does_what_they_did,
    a_table_becomes_text_and_text_a_table,
    the_nearest_of_two_texts_becomes_a_table,
    a_note_leaves_as_markdown,
    a_card_and_a_search_read_the_cells,
    whatever_three_devices_do_converges,
);
