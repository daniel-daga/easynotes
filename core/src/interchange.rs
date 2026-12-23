//! A note's text for somewhere that has no tables: a share, a copy, an export,
//! a card, a search ([ADR 0042](../../docs/decisions.md#adr-0042)).
//!
//! In a document a table is a character in the body and a map beside it. Out of
//! one it is a Markdown table, or tab-separated lines where that is what the
//! other side reads, and both come back in through here too. One place for both
//! directions, so that they cannot disagree about what a line means.

use crate::crdt::table::ANCHOR;
use crate::crdt::{NoteView, TableView};

/// The text between two of a view's tables, or one of the tables.
enum Part<'a> {
    Text(String),
    Table(&'a TableView),
}

/// The body taken apart at its tables, without the line each anchor stands on,
/// and then the tables that have no place in it.
///
/// No text here has an [`ANCHOR`] in it, one of a table's or not: outside a
/// document the character stands for nothing.
fn parts(view: &NoteView) -> (Vec<Part<'_>>, Vec<&TableView>) {
    let body: Vec<char> = view.body.chars().collect();
    let text = |from: usize, to: usize| {
        let text = body[from..to].iter().filter(|c| **c != ANCHOR);
        Part::Text(text.collect())
    };
    let mut parts = Vec::new();
    let mut loose = Vec::new();
    let mut start = 0;
    // In display order, so the anchors only ever go forward.
    for table in &view.tables {
        let Some(at) = table.at else {
            loose.push(table);
            continue;
        };
        let line_start = at > start && body[at - 1] == '\n';
        parts.push(text(start, at - usize::from(line_start)));
        parts.push(Part::Table(table));
        start = at + 1 + usize::from(body.get(at + 1) == Some(&'\n'));
    }
    parts.push(text(start, body.len()));
    (parts, loose)
}

/// The body with every table written out as Markdown where it stands, and the
/// ones that stand nowhere at the end. For a note without tables, the body.
pub fn body_text(view: &NoteView) -> String {
    let (parts, loose) = parts(view);
    let mut out = String::new();
    let mut after_table = false;
    // A blank line on either side of a table: without one, a reader takes the
    // line after it for one more row.
    let gap = |out: &mut String| {
        while !out.is_empty() && !out.ends_with("\n\n") {
            out.push('\n');
        }
    };
    for part in parts.into_iter().chain(loose.into_iter().map(Part::Table)) {
        match part {
            Part::Text(text) => {
                if after_table && !text.is_empty() {
                    out.push('\n');
                    if !text.starts_with('\n') {
                        out.push('\n');
                    }
                }
                after_table &= text.is_empty();
                out.push_str(&text);
            }
            Part::Table(table) => {
                gap(&mut out);
                out.push_str(&to_markdown(&table.cells));
                after_table = true;
            }
        }
    }
    out
}

/// What the index keeps of the body and the tables: the lines with something on
/// them, a table's row being one, and separately the rows of the tables that
/// are drawn after everything else.
pub(crate) fn index_lines(view: &NoteView) -> (Vec<String>, Vec<String>) {
    let (parts, loose) = parts(view);
    let mut body = Vec::new();
    for part in parts {
        match part {
            Part::Text(text) => body.extend(crate::index::body_lines(&text)),
            Part::Table(table) => body.extend(row_lines(table)),
        }
    }
    (body, loose.into_iter().flat_map(row_lines).collect())
}

/// A table's rows as a card shows them: what is in the cells and nothing of the
/// grid.
fn row_lines(table: &TableView) -> impl Iterator<Item = String> + '_ {
    table.cells.iter().filter_map(|row| {
        let cells: Vec<String> = row
            .iter()
            .map(|cell| cell.split_whitespace().collect::<Vec<_>>().join(" "))
            .filter(|cell| !cell.is_empty())
            .collect();
        (!cells.is_empty()).then(|| cells.join(" · "))
    })
}

/// A table as Markdown, its first row as the header, since Markdown has no table
/// without one. No line break at the end.
///
/// A line break in a cell becomes `<br>`, which is what renders as one. Space at
/// the edges of a cell does not survive: Markdown pads cells with it.
pub fn to_markdown(cells: &[Vec<String>]) -> String {
    let line = |cells: Vec<String>| format!("| {} |", cells.join(" | "));
    let mut lines = Vec::with_capacity(cells.len() + 1);
    for (i, row) in cells.iter().enumerate() {
        lines.push(line(row.iter().map(|cell| escape(cell)).collect()));
        if i == 0 {
            lines.push(line(vec!["---".into(); row.len()]));
        }
    }
    lines.join("\n")
}

fn escape(cell: &str) -> String {
    let mut out = String::with_capacity(cell.len());
    let mut rest = cell.trim();
    while let Some(c) = rest.chars().next() {
        match c {
            '\\' | '|' => out.extend(['\\', c]),
            // Somebody who typed `<br>` meant the characters.
            '<' if line_break(rest).is_some() => out.push_str("\\<"),
            '\r' if rest[1..].starts_with('\n') => {}
            '\n' | '\r' => out.push_str("<br>"),
            ANCHOR => {}
            _ => out.push(c),
        }
        rest = &rest[c.len_utf8()..];
    }
    out
}

/// The length of the `<br>` that `text` starts with, in any of its spellings.
fn line_break(text: &str) -> Option<usize> {
    let end = text.find('>')?;
    let name = text[..end].strip_prefix('<')?.trim_end_matches('/');
    name.trim_end()
        .eq_ignore_ascii_case("br")
        .then_some(end + 1)
}

/// A table as tab-separated lines, which is what a spreadsheet puts on the
/// clipboard and takes from it. A cell holding a tab or a line break is quoted,
/// as a spreadsheet does it.
pub fn to_tsv(cells: &[Vec<String>]) -> String {
    let lines: Vec<String> = cells
        .iter()
        .map(|row| {
            let cells: Vec<String> = row
                .iter()
                .map(|cell| cell.replace(ANCHOR, ""))
                .map(|cell| {
                    if cell.contains(['\t', '\n', '\r']) || cell.starts_with('"') {
                        format!("\"{}\"", cell.replace('"', "\"\""))
                    } else {
                        cell
                    }
                })
                .collect();
            cells.join("\t")
        })
        .collect();
    lines.join("\n")
}

/// A piece of text from outside: prose, or a table that was written in it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Block {
    /// As it was, line breaks included, except the one between it and a table.
    Text(String),
    /// A row at a time, every row as long as the longest.
    Table(Vec<Vec<String>>),
}

/// Take text apart at the Markdown tables in it.
///
/// A table is a line with a `|` in it over a delimiter row with as many cells,
/// and then every line down to the first without a `|`. That last is stricter
/// than Markdown, which takes any line for a row until a blank one: here it is
/// somebody's sentence, and it stays one. Nothing in a code fence is a table.
pub fn read_markdown(text: &str) -> Vec<Block> {
    let lines: Vec<&str> = text.split('\n').collect();
    let mut blocks = Vec::new();
    let mut prose: Vec<&str> = Vec::new();
    let mut fence: Option<&str> = None;
    let mut i = 0;
    while i < lines.len() {
        let line = lines[i];
        let trimmed = line.trim_start();
        let mark = ["```", "~~~"].into_iter().find(|m| trimmed.starts_with(m));
        match (fence, mark) {
            (None, Some(_)) => fence = mark,
            (Some(open), Some(mark)) if open == mark => fence = None,
            _ => {}
        }
        let head = if fence.is_none() { row(line) } else { None };
        let is_table = head.as_ref().is_some_and(|head| {
            let below = lines.get(i + 1).and_then(|below| row(below));
            below.is_some_and(|below| {
                below.len() == head.len() && below.iter().all(|cell| is_delimiter(cell))
            })
        });
        let Some(head) = head.filter(|_| is_table) else {
            prose.push(line);
            i += 1;
            continue;
        };
        let mut cells = vec![head];
        i += 2;
        while let Some(row) = lines.get(i).and_then(|line| row(line)) {
            cells.push(row);
            i += 1;
        }
        if !prose.is_empty() {
            blocks.push(Block::Text(prose.join("\n")));
            prose.clear();
        }
        let cells = cells
            .into_iter()
            .map(|row| row.iter().map(|cell| unescape(cell)).collect())
            .collect();
        blocks.push(Block::Table(filled(cells)));
    }
    if !prose.is_empty() {
        blocks.push(Block::Text(prose.join("\n")));
    }
    blocks
}

/// A Markdown row's cells as they are written, or `None` for a line that is not
/// one: it has no `|` that is not escaped.
fn row(line: &str) -> Option<Vec<String>> {
    let line = line.trim();
    let mut cells = vec![String::new()];
    let mut escaped = false;
    for c in line.chars() {
        if c == '|' && !escaped {
            cells.push(String::new());
            continue;
        }
        escaped = c == '\\' && !escaped;
        cells.last_mut().expect("never empty").push(c);
    }
    if cells.len() == 1 {
        return None;
    }
    // The bars at either end are the frame and not a cell.
    if line.starts_with('|') {
        cells.remove(0);
    }
    if cells.len() > 1 && cells.last().is_some_and(String::is_empty) {
        cells.pop();
    }
    for cell in &mut cells {
        *cell = cell.trim().to_owned();
    }
    Some(cells)
}

fn is_delimiter(cell: &str) -> bool {
    let dashes = cell.strip_prefix(':').unwrap_or(cell);
    let dashes = dashes.strip_suffix(':').unwrap_or(dashes);
    !dashes.is_empty() && dashes.chars().all(|c| c == '-')
}

/// The other way round from [`escape`]. A backslash before anything else is a
/// backslash: a path somebody pasted does not lose its separators.
fn unescape(cell: &str) -> String {
    let mut out = String::with_capacity(cell.len());
    let mut rest = cell;
    while let Some(c) = rest.chars().next() {
        let next = rest[c.len_utf8()..].chars().next();
        let taken = match (c, next) {
            ('\\', Some(next @ ('\\' | '|' | '<'))) => {
                out.push(next);
                2
            }
            ('<', _) if line_break(rest).is_some() => {
                out.push('\n');
                line_break(rest).unwrap_or(1)
            }
            (ANCHOR, _) => c.len_utf8(),
            _ => {
                out.push(c);
                c.len_utf8()
            }
        };
        rest = &rest[taken..];
    }
    out
}

/// The table `text` is, if it is one and nothing else: a Markdown table, or
/// lines copied out of a spreadsheet. What a paste is asked before the person
/// is.
pub fn read_table(text: &str) -> Option<Vec<Vec<String>>> {
    let text = text.replace("\r\n", "\n");
    let mut blocks = read_markdown(&text);
    blocks.retain(|block| !matches!(block, Block::Text(text) if text.trim().is_empty()));
    match blocks.as_slice() {
        [Block::Table(_)] => match blocks.remove(0) {
            Block::Table(cells) => Some(cells),
            Block::Text(_) => None,
        },
        _ => read_tsv(&text),
    }
}

/// Tab-separated lines, as a spreadsheet copies them: two or more, all with the
/// same number of cells and at least two.
///
/// Lines that all *begin* with a tab are indented text, code most likely, and
/// not a table whose first column is blank.
fn read_tsv(text: &str) -> Option<Vec<Vec<String>>> {
    let mut rows = vec![Vec::new()];
    let mut rest = text.strip_suffix('\n').unwrap_or(text);
    loop {
        let (cell, after) = tsv_cell(rest);
        rows.last_mut()?.push(cell.replace(ANCHOR, ""));
        let mut chars = after.chars();
        match chars.next() {
            Some('\t') => {}
            Some(_) => rows.push(Vec::new()),
            None => break,
        }
        rest = chars.as_str();
    }
    let width = rows[0].len();
    let is_table = rows.len() > 1
        && width > 1
        && rows.iter().all(|row| row.len() == width)
        && rows.iter().any(|row| !row[0].trim().is_empty());
    is_table.then_some(rows)
}

/// One cell off the front of `text`, and what is left: nothing, or something
/// that starts with the tab or line break that ended it.
fn tsv_cell(text: &str) -> (String, &str) {
    if let Some(quoted) = text.strip_prefix('"') {
        let mut cell = String::new();
        let mut from = 0;
        while let Some(quote) = quoted[from..].find('"').map(|i| from + i) {
            cell.push_str(&quoted[from..quote]);
            let after = &quoted[quote + 1..];
            if after.starts_with('"') {
                cell.push('"');
                from = quote + 2;
            } else if after.is_empty() || after.starts_with(['\t', '\n']) {
                return (cell, after);
            } else {
                break;
            }
        }
    }
    // Not quoted, or quotes that are somebody's own.
    let end = text.find(['\t', '\n']).unwrap_or(text.len());
    (text[..end].to_owned(), &text[end..])
}

/// Every row filled up to the longest.
fn filled(mut cells: Vec<Vec<String>>) -> Vec<Vec<String>> {
    let width = cells.iter().map(Vec::len).max().unwrap_or(0);
    for row in &mut cells {
        row.resize(width, String::new());
    }
    cells
}

#[cfg(test)]
mod tests {
    use super::*;

    fn grid(rows: &[&[&str]]) -> Vec<Vec<String>> {
        rows.iter()
            .map(|row| row.iter().map(|s| s.to_string()).collect())
            .collect()
    }

    fn text(s: &str) -> Block {
        Block::Text(s.into())
    }

    #[test]
    fn a_table_is_written_with_its_first_row_as_the_header() {
        assert_eq!(
            to_markdown(&grid(&[&["item", "amount"], &["milk", ""]])),
            "| item | amount |\n| --- | --- |\n| milk |  |"
        );
    }

    /// Whatever is in the cells, it is there again after a trip through either
    /// form.
    #[test]
    fn cells_survive_the_trip_out_and_back() {
        let awkward = [
            "a|b",
            "\\",
            "\\|",
            "\\\\|",
            "|",
            "C:\\new",
            "two\nlines",
            "\n",
            "<br>",
            "\\<br>",
            "<BR />",
            "< br",
            "<b>",
            "---",
            ":-:",
            "\"",
            "\"q\"",
            "a \"b\"",
            "a\tb",
            "ä🎉",
            "",
            "```",
            "<",
            "\\n",
        ];
        for a in awkward {
            for b in awkward {
                for cells in [
                    grid(&[&[a, b], &["x", "y"]]),
                    grid(&[&["x", "y"], &[a, b]]),
                    grid(&[&["x", a, b], &[b, a, "y"], &[a, "z", b]]),
                ] {
                    let trimmed: Vec<Vec<String>> = cells
                        .iter()
                        .map(|row| row.iter().map(|c| c.trim().to_owned()).collect())
                        .collect();
                    let markdown = to_markdown(&cells);
                    assert_eq!(read_table(&markdown), Some(trimmed), "{markdown}");
                    let tsv = to_tsv(&cells);
                    assert_eq!(read_table(&tsv), Some(cells), "{tsv}");
                }
            }
        }
        // One column has no tab to tell it by, so only Markdown carries it.
        for a in awkward {
            let cells = grid(&[&[a.trim()], &["x"], &[a.trim()]]);
            assert_eq!(read_table(&to_markdown(&cells)), Some(cells));
        }
    }

    #[test]
    fn a_table_is_found_in_the_text_around_it() {
        assert_eq!(
            read_markdown("Prices:\n\na | b\n:-- | --:\n1 | 2 | 3\nand a sentence\n"),
            [
                text("Prices:\n"),
                Block::Table(grid(&[&["a", "b", ""], &["1", "2", "3"]])),
                text("and a sentence\n"),
            ]
        );
    }

    #[test]
    fn what_only_looks_like_a_table_stays_text() {
        for prose in [
            "",
            "one | two",
            "one | two\nthree | four",
            "Heading\n---",
            "a | b\n---",
            "a | b\n--- | --- | ---",
            "a \\| b\n--- \\| ---",
            "```\n| a |\n| --- |\n```",
            "~~~ md\n| a |\n| --- |",
        ] {
            assert_eq!(read_markdown(prose), [text(prose)], "{prose}");
            assert_eq!(read_table(prose), None, "{prose}");
        }
    }

    #[test]
    fn a_spreadsheets_clipboard_is_a_table() {
        assert_eq!(
            read_table("item\tamount\r\n\"oat\nmilk\"\t2\r\n"),
            Some(grid(&[&["item", "amount"], &["oat\nmilk", "2"]]))
        );
        // Quotes somebody typed are not a spreadsheet's.
        assert_eq!(
            read_table("\"a\" b\t1\n\"c\t2"),
            Some(grid(&[&["\"a\" b", "1"], &["\"c", "2"]]))
        );
        for prose in [
            "one\ttwo",
            "a\tb\nc",
            "a\tb\nc\td\te",
            "\tif x:\n\t\treturn",
            "\tone\n\ttwo",
            "a\nb",
        ] {
            assert_eq!(read_table(prose), None, "{prose:?}");
        }
    }
}
