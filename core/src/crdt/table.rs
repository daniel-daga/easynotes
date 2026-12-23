//! Tables in a note ([ADR 0042](../../../docs/decisions.md#adr-0042)).
//!
//! What both backends share: how a table is spelled in the document, and how
//! what is there becomes a [`TableView`].
//!
//! ```text
//! body              … "\n" U+FFFC "\n" …      the character carries `table: <id>`
//! root "t:<id>"     map { "order", "removed"?, "r:<line>": map { "order" },
//!                                              "c:<line>": map { "order" } }
//! root "x:<table>:<row>:<column>"             the cell's text
//! ```
//!
//! Three choices there are not free, and each has a cheaper-looking alternative
//! that loses something:
//!
//! * **A character marks the place, not an embedded object.** A build from
//!   before tables works out where to splice from the body *as a string*, and an
//!   embed is not in that string: every edit it makes after one lands a place
//!   early. A character is counted by everybody. What such a build shows is the
//!   bare character, and it may delete it — which is why a table without a place
//!   is drawn at the end rather than not at all.
//! * **A cell's text hangs off the root, not off its table.** Nobody creates a
//!   cell: the one where a new row crosses a column somebody else just added
//!   exists for both of them at once. A text made inside the table's map would be
//!   two texts under one key, and one person's words would go.
//! * **A row is a map holding only its order**, though a register would do for
//!   the order alone. Moving a row writes into the map, so moving one that
//!   somebody has just deleted cannot bring it back.
//!
//! None of these keys can be read as an item ID, since `:` is not base64url, so a
//! build that does not know them skips them and keeps them.

use super::ItemView;
use crate::ids::{ItemId, LineId, TableId};
use std::collections::HashSet;

/// The character that stands where a table does: U+FFFC, which Unicode keeps for
/// "something that is not text goes here".
///
/// It is an anchor only while it carries a table's ID. One on its own came from
/// a paste or an input method.
pub const ANCHOR: char = '\u{FFFC}';

/// The attribute on [`ANCHOR`] that says which table it stands for.
pub(crate) const ANCHOR_ATTR: &str = "table";

/// The most rows and columns a table is *given*. Two people adding at once can go
/// past it between them; the merge keeps both, and the next add is refused.
pub const MAX_ROWS: usize = 100;
pub const MAX_COLUMNS: usize = 20;

/// Which way a line of a table runs. Rows and columns follow the same rules
/// throughout, so there is one of everything and this says which is meant.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Axis {
    Row,
    Column,
}

impl Axis {
    pub(crate) fn other(self) -> Self {
        match self {
            Axis::Row => Axis::Column,
            Axis::Column => Axis::Row,
        }
    }

    fn prefix(self) -> &'static str {
        match self {
            Axis::Row => "r:",
            Axis::Column => "c:",
        }
    }
}

/// One row or column.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TableLine {
    pub id: LineId,
    pub order: String,
}

/// A table as the UI sees it. Always at least one row and one column: a table
/// without either is not in the view.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TableView {
    pub id: TableId,
    /// Where the table's [`ANCHOR`] is in [`super::NoteView::body`], in
    /// characters, or `None` for a table that has lost its place and is drawn at
    /// the end of the note.
    pub at: Option<usize>,
    /// Orders the tables that have no place among themselves.
    pub order: String,
    pub rows: Vec<TableLine>,
    pub columns: Vec<TableLine>,
    /// A row at a time, in the order of `rows` and `columns`.
    pub cells: Vec<Vec<String>>,
}

impl TableView {
    pub fn lines(&self, axis: Axis) -> &[TableLine] {
        match axis {
            Axis::Row => &self.rows,
            Axis::Column => &self.columns,
        }
    }

    pub fn position(&self, axis: Axis, line: LineId) -> Option<usize> {
        self.lines(axis).iter().position(|l| l.id == line)
    }

    pub fn cell(&self, row: LineId, column: LineId) -> Option<&str> {
        let row = self.position(Axis::Row, row)?;
        let column = self.position(Axis::Column, column)?;
        Some(&self.cells[row][column])
    }
}

/// A table as [`super::Edit::AddTable`] adds it, with everything already worked
/// out: the backends never have to reason about positions.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NewTable {
    pub id: TableId,
    pub order: String,
    /// Where in the body it goes, in characters.
    pub at: usize,
    /// How many characters from there it takes the place of.
    pub replaces: usize,
    /// Whether a line break is needed on either side to give the anchor a line
    /// of its own.
    pub break_before: bool,
    pub break_after: bool,
    pub rows: Vec<TableLine>,
    pub columns: Vec<TableLine>,
    /// As [`TableView::cells`]. Blank ones are not written.
    pub cells: Vec<Vec<String>>,
}

/// The fields of a table's map, and of a line's.
pub(crate) mod field {
    pub const ORDER: &str = "order";
    /// `true` once removed and never written `false`, as for an attachment.
    pub const REMOVED: &str = "removed";
}

pub(crate) fn table_key(id: TableId) -> String {
    format!("t:{}", id.encode())
}

pub(crate) fn parse_table_key(key: &str) -> Option<TableId> {
    TableId::decode(key.strip_prefix("t:")?).ok()
}

pub(crate) fn line_key(axis: Axis, id: LineId) -> String {
    format!("{}{}", axis.prefix(), id.encode())
}

pub(crate) fn parse_line_key(key: &str) -> Option<(Axis, LineId)> {
    [Axis::Row, Axis::Column].into_iter().find_map(|axis| {
        let id = LineId::decode(key.strip_prefix(axis.prefix())?).ok()?;
        Some((axis, id))
    })
}

pub(crate) fn cell_key(table: TableId, row: LineId, column: LineId) -> String {
    format!("x:{}:{}:{}", table.encode(), row.encode(), column.encode())
}

/// The key of the cell where `line` crosses `other`, `line` running along `axis`.
pub(crate) fn crossing_key(table: TableId, axis: Axis, line: LineId, other: LineId) -> String {
    match axis {
        Axis::Row => cell_key(table, line, other),
        Axis::Column => cell_key(table, other, line),
    }
}

/// Every anchor in a body, in order, given its text in runs and the table each
/// run is marked with.
///
/// A run is not always the one character: what somebody types straight after an
/// anchor can take the attribute on with it.
pub(crate) fn anchors<'a>(
    runs: impl IntoIterator<Item = (&'a str, Option<&'a str>)>,
) -> Vec<(TableId, usize)> {
    let mut found = Vec::new();
    let mut at = 0;
    for (text, mark) in runs {
        let table = mark.and_then(|id| TableId::decode(id).ok());
        for c in text.chars() {
            if let (ANCHOR, Some(table)) = (c, table) {
                found.push((table, at));
            }
            at += 1;
        }
    }
    found
}

/// What to take out of `body` to take out the anchor at `at`: `(start, length)`
/// in characters. The line goes with it when the anchor was all that was on it.
pub(crate) fn anchor_cut(body: &str, at: usize) -> (usize, usize) {
    let before = at.checked_sub(1).and_then(|i| body.chars().nth(i));
    let after = body.chars().nth(at + 1);
    match (before, after) {
        (None | Some('\n'), Some('\n')) => (at, 2),
        (Some('\n'), None) => (at - 1, 2),
        _ => (at, 1),
    }
}

/// A table's map as a backend reads it, before anything is sorted.
#[derive(Default)]
pub(crate) struct RawTable {
    pub order: String,
    pub removed: bool,
    pub lines: Vec<(Axis, TableLine)>,
}

/// Turn a table's map into what a screen sees, or `None` for one it should not:
/// removed, or with nothing in it. Two people can reach the second between them,
/// each deleting one of the last two rows.
pub(crate) fn table_view(
    id: TableId,
    raw: RawTable,
    anchors: &[(TableId, usize)],
    cell: impl Fn(&str) -> String,
) -> Option<TableView> {
    if raw.removed {
        return None;
    }
    let (mut rows, mut columns) = (Vec::new(), Vec::new());
    for (axis, line) in raw.lines {
        match axis {
            Axis::Row => rows.push(line),
            Axis::Column => columns.push(line),
        }
    }
    if rows.is_empty() || columns.is_empty() {
        return None;
    }
    for lines in [&mut rows, &mut columns] {
        lines.sort_by(|a, b| a.order.cmp(&b.order).then_with(|| a.id.cmp(&b.id)));
    }
    let cells = rows
        .iter()
        .map(|row| {
            columns
                .iter()
                .map(|column| cell(&cell_key(id, row.id, column.id)))
                .collect()
        })
        .collect();
    Some(TableView {
        id,
        at: anchors.iter().find(|(t, _)| *t == id).map(|(_, at)| *at),
        order: raw.order,
        rows,
        columns,
        cells,
    })
}

/// Sort tables into display order: where they stand in the body, then the ones
/// that stand nowhere.
pub(crate) fn sort_tables(tables: &mut [TableView]) {
    tables.sort_by(|a, b| {
        let place = |t: &TableView| t.at.unwrap_or(usize::MAX);
        place(a)
            .cmp(&place(b))
            .then_with(|| a.order.cmp(&b.order))
            .then_with(|| a.id.cmp(&b.id))
    });
}

/// Take out of a note's items the ones that are only an anchor.
///
/// A build from before tables that turns such a note into a checklist makes an
/// item of every line, the anchor's included. There are no words in it to lose,
/// so it is kept back the way a blank item a screen dropped is, and shows if
/// anybody types into it. Only called for a note that has had a table.
pub(crate) fn hide_stray_anchors(items: &mut Vec<ItemView>, dropped: &mut Vec<ItemId>) {
    items.retain(|item| {
        let stray = item.text.trim().chars().eq([ANCHOR]);
        if stray {
            dropped.push(item.id);
        }
        !stray
    });
}

/// `text` as it goes at the end of `body`.
pub(crate) fn on_a_new_line(body: &str, text: &str) -> String {
    let apart = if body.is_empty() || body.ends_with('\n') {
        ""
    } else {
        "\n"
    };
    format!("{apart}{text}")
}

/// `body` without the anchors of `tables`: what is left of it is text.
pub(crate) fn without_anchors(body: &str, tables: &[TableView]) -> String {
    let at: HashSet<usize> = tables.iter().filter_map(|t| t.at).collect();
    body.chars()
        .enumerate()
        .filter(|(i, _)| !at.contains(i))
        .map(|(_, c)| c)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_marked_run_is_an_anchor_only_where_the_character_is() {
        let id = TableId::random();
        let mark = id.encode();
        let runs = [
            ("ä\n\u{FFFC}", None),
            ("\u{FFFC}typed after it", Some(mark.as_str())),
            ("\n", None),
            ("\u{FFFC}", Some("not an ID")),
        ];
        assert_eq!(anchors(runs), [(id, 3)]);
    }

    #[test]
    fn an_anchor_takes_its_own_line_with_it_and_nobody_elses() {
        assert_eq!(anchor_cut("a\n\u{FFFC}\nb", 2), (2, 2));
        assert_eq!(anchor_cut("\u{FFFC}\nb", 0), (0, 2));
        assert_eq!(anchor_cut("a\n\u{FFFC}", 2), (1, 2));
        assert_eq!(anchor_cut("\u{FFFC}", 0), (0, 1));
        assert_eq!(anchor_cut("a\u{FFFC}\nb", 1), (1, 1));
        assert_eq!(anchor_cut("a\n\u{FFFC}b", 2), (2, 1));
    }
}
