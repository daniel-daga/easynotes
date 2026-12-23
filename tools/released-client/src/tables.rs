//! A released app on a note with a table in it
//! ([ADR 0042](../../../docs/decisions.md#adr-0042)).

use crate::{new, old};
use current::crdt::table::ANCHOR;
use current::crdt::{Axis, TableView};

fn grid(rows: &[&[&str]]) -> Vec<Vec<String>> {
    rows.iter()
        .map(|row| row.iter().map(|s| s.to_string()).collect())
        .collect()
}

/// `@` for the character a table stands at, so that a body can be read.
fn text(s: &str) -> String {
    s.replace('@', &ANCHOR.to_string())
}

const CELLS: &[&[&str]] = &[&["item", "amount"], &["milk", "2"]];

impl new::Device {
    fn tables(&self) -> Vec<TableView> {
        self.core.view(self.id).unwrap().tables
    }

    fn table(&self) -> TableView {
        let mut tables = self.tables();
        assert_eq!(tables.len(), 1);
        tables.remove(0)
    }

    fn fills(&mut self, row: usize, column: usize, to: &str) {
        let t = self.table();
        let (row_id, column_id) = (t.rows[row].id, t.columns[column].id);
        self.core
            .edit_cell(self.id, t.id, row_id, column_id, &t.cells[row][column], to)
            .unwrap();
    }
}

/// Everybody online: each hears what the others wrote.
fn meet(news: &mut [&mut new::Device], olds: &mut [&mut old::Device]) {
    let mut wire = Vec::new();
    for device in news.iter_mut() {
        wire.extend(device.news());
    }
    for device in olds.iter_mut() {
        wire.extend(device.news());
    }
    // Hearing oneself is nothing new.
    for device in news.iter_mut() {
        device.hears(&wire);
    }
    for device in olds.iter_mut() {
        device.hears(&wire);
    }
    for device in news.iter().skip(1) {
        assert_eq!(
            news[0].core.view(news[0].id).unwrap(),
            device.core.view(device.id).unwrap()
        );
    }
    for device in olds.iter() {
        assert_eq!(news[0].body(), device.body(), "the versions disagree");
    }
}

/// Two people on a note with [`CELLS`] between "before" and "after", one of
/// whom has not updated.
fn a_table_between_them() -> (new::Device, old::Device) {
    let mut ann = new::Device::with_note("before\nafter");
    let mut ben = old::Device::joining(&ann.blob());
    ann.core.insert_table(ann.id, 7, grid(CELLS)).unwrap();
    meet(&mut [&mut ann], &mut [&mut ben]);
    assert_eq!(ben.body(), text("before\n@\nafter"));
    (ann, ben)
}

#[test]
fn it_types_on_both_sides_and_the_table_stays() {
    let (mut ann, mut ben) = a_table_between_them();
    // At the same moment as somebody fills in a cell.
    ben.types(&text("before 🎉\n@\nafter"));
    ben.types(&text("before 🎉\n@\n🎉 after"));
    ann.fills(1, 1, "3");
    ann.types(&text("well before\n@\nafter"));
    meet(&mut [&mut ann], &mut [&mut ben]);

    assert_eq!(ann.body(), text("well before 🎉\n@\n🎉 after"));
    let table = ann.table();
    assert_eq!(table.at, Some(14));
    assert_eq!(table.cells, grid(&[&["item", "amount"], &["milk", "3"]]));
}

#[test]
fn it_reads_the_note_from_a_base_and_makes_one() {
    let (mut ann, mut ben) = a_table_between_them();
    let row = ann.table().rows[0].id;
    let table = ann.table().id;
    ann.core
        .move_table_line(ann.id, table, Axis::Row, row, 1)
        .unwrap();
    ann.core
        .insert_table_line(ann.id, table, Axis::Column, 2)
        .unwrap();
    ann.fills(0, 2, "oat");
    meet(&mut [&mut ann], &mut [&mut ben]);
    let there = ann.table();

    // The relay asks the old app, and keeps only what it says.
    let mut cem = new::Device::joining(&ann.blob());
    cem.hears(&[ben.base()]);
    assert_eq!(
        cem.core.view(cem.id).unwrap(),
        ann.core.view(ann.id).unwrap()
    );
    assert_eq!(cem.table(), there);

    // And another old app has nothing but the new one's.
    let mut dan = old::Device::joining(&ann.blob());
    dan.hears(&[ann.base()]);
    dan.types(&text("before\n@\nafter, says Dan"));
    let news = dan.news();
    ann.hears(&news);
    assert_eq!(ann.body(), text("before\n@\nafter, says Dan"));
    assert_eq!(ann.table().cells, there.cells);
}

#[test]
fn it_keeps_the_table_through_a_relaunch_and_an_update() {
    let (mut ann, mut ben) = a_table_between_them();
    // Its log becomes one envelope, and then the app is closed.
    ben.core.compact(ben.id).unwrap();
    let (rows, id, sent) = ben.closed();
    let mut ben = old::Device::started_on(rows, &id, sent);
    assert_eq!(ben.card, ["before", &text("@"), "after"]);
    ben.types(&text("before\n@\nafter all"));
    assert_eq!(ben.body(), text("before\n@\nafter all"));

    // The same device, updated, has the table without asking anybody.
    let (rows, id, sent) = ben.closed();
    let mut ben = new::Device::started_on(rows, &id, sent);
    assert_eq!(ben.table().cells, grid(CELLS));
    assert_eq!(ben.table().at, Some(7));
    assert_eq!(
        ben.card,
        ["before", "item · amount", "milk · 2", "after all"],
        "the card is still the one the old app indexed"
    );
    ben.fills(0, 0, "thing");
    meet(&mut [&mut ann, &mut ben], &mut []);
    assert_eq!(ann.table().cells[0][0], "thing");
}

#[test]
fn it_deletes_the_character_and_the_table_goes_to_the_end() {
    let (mut ann, mut ben) = a_table_between_them();
    ben.types("before\nafter");
    ann.fills(0, 0, "thing");
    meet(&mut [&mut ann], &mut [&mut ben]);
    assert_eq!(ann.body(), "before\nafter");
    assert_eq!(ann.table().at, None);
    assert_eq!(
        ann.table().cells,
        grid(&[&["thing", "amount"], &["milk", "2"]])
    );
}

/// One edit that reaches across the character, such as a paste over everything,
/// replaces it. That app cannot be changed any more; what matters is that only
/// the place is lost.
#[test]
fn it_edits_across_the_character_and_only_the_place_is_lost() {
    let (mut ann, mut ben) = a_table_between_them();
    ben.types(&text("Before\n@\nAfter"));
    meet(&mut [&mut ann], &mut [&mut ben]);
    assert_eq!(ann.table().at, None);
    assert_eq!(ann.table().cells, grid(CELLS));
}

#[test]
fn it_switches_the_note_to_a_checklist_and_back() {
    let (mut ann, mut ben) = a_table_between_them();
    ben.switches_to(old::NoteKind::Checklist);
    meet(&mut [&mut ann], &mut [&mut ben]);
    // It makes an item of the character, which only it shows.
    assert_eq!(ben.items(), ["before", &text("@"), "after"]);
    assert_eq!(ann.items(), ["before", "after"]);
    assert_eq!(ann.table().at, None);
    assert_eq!(ann.table().cells, grid(CELLS));

    ann.fills(1, 0, "oat milk");
    ben.switches_to(old::NoteKind::Text);
    meet(&mut [&mut ann], &mut [&mut ben]);
    assert_eq!(ann.items(), [""; 0]);
    assert_eq!(ann.table().cells[1][0], "oat milk");
}

#[test]
fn a_removed_table_stays_removed_whatever_it_types() {
    let (mut ann, mut ben) = a_table_between_them();
    let table = ann.table().id;
    ann.core.remove_table(ann.id, table).unwrap();
    ben.types(&text("before\n@\nafter!"));
    meet(&mut [&mut ann], &mut [&mut ben]);
    assert!(ann.tables().is_empty());
    assert!(ann.body().ends_with("after!"));
}

/// A generator small enough to be here, so that a failing seed can be run again.
struct Dice(u64);

#[test]
fn a_table_it_typed_beside_becomes_text_and_a_table_again() {
    let (mut ann, mut ben) = a_table_between_them();
    let table = ann.table().id;
    ann.core.table_to_text(ann.id, table).unwrap();
    ben.types(&text("before\n@\nafter 🎉"));
    meet(&mut [&mut ann], &mut [&mut ben]);
    let markdown = "| item | amount |\n| --- | --- |\n| milk | 2 |";
    assert_eq!(ben.body(), format!("before\n{markdown}\nafter 🎉"));
    assert!(ann.tables().is_empty());

    ann.core.text_to_table(ann.id, markdown, 7).unwrap();
    ben.types(&format!("well before\n{markdown}\nafter 🎉"));
    meet(&mut [&mut ann], &mut [&mut ben]);
    assert_eq!(ben.body(), text("well before\n@\nafter 🎉"));
    assert_eq!(ann.table().cells, grid(CELLS));
}

impl Dice {
    fn roll(&mut self, sides: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % sides as u64) as usize
    }

    /// `text` with one splice somewhere in it.
    fn edited(&mut self, text: &str) -> String {
        let mut chars: Vec<char> = text.chars().collect();
        let at = self.roll(chars.len() + 1);
        let end = (at + self.roll(4)).min(chars.len());
        chars.splice(at..end, ["ä🎉", "x\ny", "\n", ""][self.roll(4)].chars());
        chars.into_iter().collect()
    }
}

/// Two updated devices and one that is not, typing anywhere, the character
/// included. Nobody removes the table, so every word anybody put in it is there
/// at the end, wherever it is drawn.
#[test]
fn whatever_it_types_no_cell_changes() {
    for seed in 1..=100u64 {
        let mut dice = Dice(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15));
        let (mut ann, mut ben) = a_table_between_them();
        let mut cem = new::Device::joining(&ann.blob());
        cem.hears(&[ann.base()]);
        let mut cells = grid(CELLS);
        for round in 0..6 {
            for _ in 0..dice.roll(4) {
                let to = dice.edited(&ben.body());
                ben.types(&to);
            }
            // Ann types and Cem fills in cells, so what the cells must say does
            // not depend on how two edits to one of them merge.
            if dice.roll(2) == 0 {
                let to = dice.edited(&ann.body());
                ann.types(&to);
            }
            let (row, column) = (dice.roll(2), dice.roll(2));
            let word = format!("{seed}.{round}");
            cem.fills(row, column, &word);
            cells[row][column] = word;
            if dice.roll(4) == 0 {
                ben.core.compact(ben.id).unwrap();
            }
            if dice.roll(4) == 0 {
                let (rows, id, sent) = ben.closed();
                ben = old::Device::started_on(rows, &id, sent);
            }
            meet(&mut [&mut ann, &mut cem], &mut [&mut ben]);
            assert_eq!(ann.table().cells, cells, "seed {seed}, round {round}");
        }
        let mut last = new::Device::joining(&ann.blob());
        last.hears(&[ben.base()]);
        assert_eq!(
            last.core.view(last.id).unwrap(),
            ann.core.view(ann.id).unwrap(),
            "seed {seed}: the old app's base"
        );
    }
}
