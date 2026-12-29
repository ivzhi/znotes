//! Rules of tables: where their cells are, and what the actions with rows, columns and alignment do to the source.
//! No AppKit and no host here.
//!
//! The parser only decides what is a table. It drops extra cells and does not tell a missing cell from an empty one, so
//! the cells are found here.

use crate::blocks::{self, split_eol, Gap};
use crate::edits::Change;
use crate::parse::{parse, SourceMap};
use comrak::nodes::{AstNode, NodeValue, TableAlignment};
use comrak::Arena;
use core::ops::Range;
use std::borrow::Cow;
use znotes_plugin::{utf16_len, Edit, Range16, TextIndex};

/// A larger table stays as it is in the source.
const MOST_CELLS: usize = 2_000;
/// In all grids of a document. The tables after that stay as they are in the source.
pub const MOST_CELLS_IN_ALL: usize = 200_000;
/// Columns and rows of a new table.
pub const NEW_SIZE: core::ops::RangeInclusive<usize> = 1..=10;
const EMPTY: &str = "  ";
/// Empty cells and the space before a text. What a missing cell needs before it is an end of this text, shared by all cells.
const FILL: &str = {
    const BYTES: [u8; 3 * MOST_CELLS + 1] = {
        let mut b = [b' '; 3 * MOST_CELLS + 1];
        let mut i = 2;
        while i < b.len() {
            b[i] = b'|';
            i += 3;
        }
        b
    };
    match core::str::from_utf8(&BYTES) {
        Ok(s) => s,
        Err(_) => panic!(),
    }
};
/// znotes lays out longer lines (UTF-16 units) in its own way and shows nothing in place of them.
const LONGEST_LINE: u32 = 10_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    RowAbove,
    RowBelow,
    ColumnLeft,
    ColumnRight,
    DeleteRow,
    DeleteColumn,
    DeleteTable,
    Align(TableAlignment),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Cell {
    /// Everything between the separators, with the spaces around the text.
    pub place: Range16,
    /// The text without spaces around it, or where to type it.
    pub range: Range16,
    /// The row is too short and has no such cell: what the first typed text needs before and after it.
    pub missing: Option<[Cow<'static, str>; 2]>,
}

/// Where the cursor is, as znotes shows it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Shown {
    /// In this cell of a grid of so many rows and columns.
    Grid { cell: (usize, usize), size: (usize, usize) },
    /// In the source of the table.
    Source,
    /// The grid for this text is not there yet, or znotes cannot tell.
    Unknown,
}

/// What an action does, and the cell the cursor is in after it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Done {
    pub change: Change,
    pub cell: Option<(usize, usize)>,
}

/// A table that can be shown as a grid.
#[derive(Debug)]
pub struct Table<'a> {
    document: &'a str,
    pub align: Vec<TableAlignment>,
    /// The header is the first. Every row has a cell for every column.
    pub rows: Vec<Vec<Cell>>,
    /// The header, the delimiter row and the other rows.
    lines: Vec<Line<'a>>,
    /// There is text right above and right below.
    tight: bool,
    /// The line break right above is CR.
    cr_above: bool,
    /// LF is right below: after a CR it would be a part of one CRLF.
    lf_below: bool,
}

#[derive(Debug)]
struct Line<'a> {
    /// In the document, in UTF-16 units.
    start: u32,
    text: &'a str,
    /// Its line break. Empty at the end of the document.
    eol: &'a str,
}

/// A replacement in one line of a table: the line, bytes in it with its line break, and the new text.
type Patch = (usize, Range<usize>, String);

/// The table with the selection, and the cell where it starts.
pub fn at<'a>(text: &'a str, selection: &[Range16]) -> Option<(Table<'a>, (usize, usize))> {
    let [selected] = selection else { return None };
    let table = find(text, selected.start).filter(|t| selected.end() <= t.range().end())?;
    let cell = table.cell_at(selected.start)?;
    Some((table, cell))
}

/// The table with this place, also one after the limit of the document. The cells of the others are not read.
fn find(text: &str, at: u32) -> Option<Table<'_>> {
    let arena = Arena::new();
    let root = parse(&arena, text);
    let map = SourceMap::new(text);
    let line = map.lines.partition_point(|start| map.index.to_utf16(*start) <= at);
    let node = root.children().find(|n| {
        let data = n.data.borrow();
        matches!(data.value, NodeValue::Table(_))
            && (data.sourcepos.start.line..=data.sourcepos.end.line).contains(&line)
    })?;
    Table::new(text, &map, node).filter(|t| t.range().start <= at && at <= t.range().end())
}

/// Tables of the document that can be shown as grids. Those in lists and quotes, with extra cells in a row or with too
/// many cells are left out.
#[cfg(test)]
fn tables(text: &str) -> Vec<Table<'_>> {
    let arena = Arena::new();
    let root = parse(&arena, text);
    let map = SourceMap::new(text);
    root.children().filter_map(|n| Table::new(text, &map, n)).collect()
}

/// FR-T1: a new table after the block with the selection. `rows`: without the header. `None`: not available here.
pub fn insert(text: &str, selection: &[Range16], columns: usize, rows: usize) -> Option<Change> {
    let [selected] = selection else { return None };
    if !NEW_SIZE.contains(&columns) || !NEW_SIZE.contains(&rows) {
        return None;
    }
    let map = SourceMap::new(text);
    let closed = |v: &NodeValue| matches!(v, NodeValue::CodeBlock(_) | NodeValue::Table(_) | NodeValue::FrontMatter(_));
    let Gap { at, before, after, eol } = blocks::gap(text, &map, *selected, closed)?;
    let row = |cell: &str| format!("|{}", format!("{cell}|").repeat(columns));
    let mut new = vec![row(EMPTY); rows + 2];
    new[1] = row(" --- ");
    let new = format!("{before}{}{after}", new.join(eol));

    let start = map.index.to_utf16(at) + utf16_len(&before);
    // After an unclosed comment, for example, it would not be a table.
    let whole = format!("{}{new}{}", &text[..at], &text[at..]);
    let same = |t: &Table| t.lines[0].start == start && t.align.len() == columns && t.rows.len() == rows + 1;
    if !find(&whole, start).as_ref().is_some_and(same) {
        return None;
    }
    let at = map.index.to_utf16(at);
    let selection = match selected.is_empty() {
        true => Range16::new(start + 2, 0),
        false => {
            // The selection may start inside of CRLF, after the place of the table.
            let start = selected.start.min(at);
            Range16::new(start, selected.end().min(at) - start)
        }
    };
    Some(Change { edits: vec![Edit::new(Range16::new(at, 0), new)], selection: vec![selection] })
}

impl<'a> Table<'a> {
    /// `None`: not a table, or one that is shown as the source.
    pub fn new<'n>(text: &'a str, map: &SourceMap, node: &'n AstNode<'n>) -> Option<Table<'a>> {
        let data = node.data.borrow();
        let NodeValue::Table(table) = &data.value else { return None };
        let inside = node.parent().is_none_or(|p| !matches!(p.data.borrow().value, NodeValue::Document));
        if inside || table.num_columns * table.num_rows > MOST_CELLS {
            return None;
        }
        let (first, last) = (data.sourcepos.start.line - 1, data.sourcepos.end.line);
        let lines = (first..last).map(|l| {
            let mut start = map.lines[l];
            // A byte order mark is not a part of the first line.
            start += if l == 0 && text.starts_with('\u{feff}') { 3 } else { 0 };
            let (text, eol) = split_eol(&text[start..*map.lines.get(l + 1).unwrap_or(&text.len())]);
            Line { start: map.index.to_utf16(start), text, eol }
        });
        let lines: Vec<_> = lines.collect();
        if lines.iter().any(|l| utf16_len(l.text) > LONGEST_LINE) {
            return None;
        }
        let columns = table.num_columns;
        let mut rows = Vec::new();
        for (i, line) in lines.iter().enumerate() {
            let row = Row::read(line.text);
            let count = row.cells.len();
            // An extra cell would be hidden.
            if count > columns || i < 2 && count < columns {
                return None;
            }
            if i != 1 {
                rows.push(row.grid(line, columns));
            }
        }
        let filled = |l: usize| {
            let line = map.lines.get(l).map(|start| &text[*start..*map.lines.get(l + 1).unwrap_or(&text.len())]);
            line.is_some_and(|l| !l.trim().is_empty())
        };
        let tight = first > 0 && filled(first - 1) && filled(last);
        let cr_above = text[..map.lines[first]].ends_with('\r');
        let lf_below = map.lines.get(last).is_some_and(|l| text[*l..].starts_with('\n'));
        let align = table.alignments.clone();
        (rows.len() == table.num_rows).then_some(Table {
            document: text,
            align,
            rows,
            lines,
            tight,
            cr_above,
            lf_below,
        })
    }

    /// Its lines without the last line break.
    pub fn range(&self) -> Range16 {
        let (first, last) = (&self.lines[0], &self.lines[self.lines.len() - 1]);
        Range16::new(first.start, last.start + utf16_len(last.text) - first.start)
    }

    /// Where the hidden backslashes are: in a cell every `|` has one before it.
    pub fn escapes(&self) -> Vec<Range16> {
        let mut out = Vec::new();
        for line in self.lines.iter().enumerate().filter(|(i, _)| *i != 1).map(|(_, l)| l) {
            let (mut escaped, mut at) = (false, line.start);
            for c in line.text.chars() {
                if c == '|' && escaped {
                    out.push(Range16::new(at - 1, 1));
                }
                escaped = c == '\\' && !escaped;
                at += c.len_utf16() as u32;
            }
        }
        out
    }

    /// The row and the column of a position. Missing cells are all in one place: it is the first of them.
    pub fn cell_at(&self, at: u32) -> Option<(usize, usize)> {
        let i = self.lines.iter().position(|l| (l.start..=l.start + utf16_len(l.text)).contains(&at))?;
        let row = i.checked_sub(usize::from(i > 0)).filter(|_| i != 1)?;
        let line = &self.lines[i];
        let source = Row::read(line.text);
        // A cell goes up to the `|` after it.
        let ends = source.places().into_iter().map(|p| line.start + utf16_len(&line.text[..p.end]));
        let last = self.align.len() - 1;
        Some((row, ends.take_while(|end| *end < at).count().min(last)))
    }

    /// The cell an action works in. `cell` is that of the selection, which is not enough: missing cells of a row are all at one
    /// place, and only znotes knows in which of them it shows the cursor. `None`: it could be another column.
    pub fn cell_for(&self, action: Action, shown: Shown, cell: (usize, usize), at: u32) -> Option<(usize, usize)> {
        let row = self.rows.get(cell.0)?;
        match shown {
            // A grid of an older text may have the same place in another row, or another number of columns.
            Shown::Grid { cell: known, size }
                if known.0 == cell.0 && size == (self.rows.len(), self.align.len()) && known.1 < size.1 =>
            {
                return Some(known);
            }
            _ if matches!(action, Action::RowAbove | Action::RowBelow | Action::DeleteRow | Action::DeleteTable) => {}
            // Missing cells are not seen in the source.
            Shown::Source if row[cell.1].missing.is_some() => return None,
            Shown::Source => {}
            _ if row.iter().filter(|c| (c.range.start..=c.range.end()).contains(&at)).count() > 1 => return None,
            _ => {}
        }
        Some(cell)
    }

    /// FR-T7: what an action does from this cell, in one step of undo. `None`: not available, or nothing to change.
    pub fn change(&self, action: Action, cell: (usize, usize), selection: Range16) -> Option<Done> {
        let (row, column) = cell;
        if row >= self.rows.len() || column >= self.align.len() {
            return None;
        }
        match action {
            // Nothing goes above the header, and a table cannot be without it.
            Action::RowAbove | Action::DeleteRow if row == 0 => None,
            Action::RowAbove => Some(self.add_row(row, column)),
            Action::RowBelow => Some(self.add_row(row + 1, column)),
            Action::DeleteRow => Some(self.delete_row(row, column)),
            Action::ColumnLeft => Some(self.add_column(row, column)),
            Action::ColumnRight => Some(self.add_column(row, column + 1)),
            Action::DeleteColumn if self.align.len() > 1 => self.delete_column(row, column),
            Action::DeleteColumn | Action::DeleteTable => Some(Done { change: self.delete(), cell: None }),
            Action::Align(to) => {
                self.set_align(column, to, selection).map(|change| Done { change, cell: Some((row, column)) })
            }
        }
    }

    /// `row`: the number of the new one. It is also the number of the line before it.
    fn add_row(&self, row: usize, column: usize) -> Done {
        let columns = self.align.len();
        let mut new = Row::read(self.lines[1].text);
        new.cells = vec![EMPTY.to_string(); columns];
        (new.open, new.closed, new.tail) = (true, Row::read(self.lines[0].text).closed, "");
        new.fix(row + 1, columns);
        let line = &self.lines[row];
        let eol = if line.eol.is_empty() { self.lines[0].eol } else { line.eol };
        let end = line.text.len();
        self.finish(vec![(row, end..end, format!("{eol}{}", new.write()))], row, column)
    }

    fn delete_row(&self, row: usize, column: usize) -> Done {
        let (i, line) = (row + 1, &self.lines[row + 1]);
        let before = &self.lines[i - 1];
        // The last LF stays where the one below would become a part of the line break above.
        let joined = before.eol == "\r" && self.lf_below && i + 1 == self.lines.len();
        let end = line.text.len() + line.eol.len() - usize::from(joined);
        let mut patches = vec![(i, 0..end, String::new())];
        if line.eol.is_empty() {
            let end = before.text.len();
            patches.insert(0, (i - 1, end..end + before.eol.len(), String::new()));
        }
        self.finish(patches, row.min(self.rows.len() - 2), column)
    }

    /// `at`: the number of the new column.
    fn add_column(&self, row: usize, at: usize) -> Done {
        let columns = self.align.len();
        let patches = self.rewrite(|i, line| {
            let count = line.cells.len();
            // The new cell is one more missing cell. Without the last `|` it could not be written in the same style.
            if i > 1 && (at > count || at == count && (count < columns || !line.closed)) {
                return false;
            }
            if at == 0 && !line.open {
                line.cells[0].insert(0, ' ');
            }
            if at == count && !line.closed {
                line.cells[count - 1].push(' ');
            }
            line.cells.insert(at, if i == 1 { " --- " } else { EMPTY }.to_string());
            line.fix(i, columns + 1);
            true
        });
        self.finish(patches, row, at)
    }

    /// `None`: the rest would not be a table. For example, a header of dashes makes a header of the text above.
    fn delete_column(&self, row: usize, column: usize) -> Option<Done> {
        let left = self.align.len() - 1;
        let patches = self.rewrite(|i, line| {
            if column < line.cells.len() {
                line.cells.remove(column);
                if line.cells.is_empty() {
                    line.cells.push(EMPTY.to_string());
                }
            } else if left > 1 {
                return false;
            }
            line.fix(i, left);
            true
        });
        let done = self.finish(patches, row, column.min(left - 1));
        let index = TextIndex::new(self.document);
        let mut whole = self.document.to_string();
        for e in done.change.edits.iter().rev() {
            whole.replace_range(index.to_utf8(e.range.start)..index.to_utf8(e.range.end()), &e.text);
        }
        let same = |t: &Table| {
            t.lines[0].start == self.lines[0].start && t.align.len() == left && t.rows.len() == self.rows.len()
        };
        find(&whole, self.lines[0].start).as_ref().is_some_and(same).then_some(done)
    }

    /// The width of the cell stays the same when it can.
    fn set_align(&self, column: usize, to: TableAlignment, selection: Range16) -> Option<Change> {
        let (left, right) = match to {
            TableAlignment::None => ("", ""),
            TableAlignment::Left => (":", ""),
            TableAlignment::Center => (":", ":"),
            TableAlignment::Right => ("", ":"),
        };
        let patches = self.rewrite(|i, line| {
            if i == 1 && self.align[column] != to {
                let old = trim(&line.cells[column]).to_string();
                let dashes = old.len().saturating_sub(left.len() + right.len()).max(1);
                let new = format!("{left}{}{right}", "-".repeat(dashes));
                line.cells[column] = line.cells[column].replace(&old, &new);
                // `---` alone under a text would make it a heading.
                if to == TableAlignment::None && self.align.len() == 1 && !line.open && !line.closed {
                    line.fix(i, 1);
                }
            }
            i == 1
        });
        let edits = self.edits(&patches);
        let edit = edits.first()?;
        let mut selection = selection;
        if selection.start >= edit.range.end() {
            selection.start = selection.start - edit.range.len + utf16_len(&edit.text);
        }
        Some(Change { edits, selection: vec![selection] })
    }

    fn delete(&self) -> Change {
        let (first, last) = (&self.lines[0], &self.lines[self.lines.len() - 1]);
        // An empty line stays where the text above would become one block with the text below.
        let mut end = last.start + utf16_len(last.text) + if self.tight { 0 } else { utf16_len(last.eol) };
        // CR above and LF below would become one line break: one more LF, and the cursor goes after the first.
        let below = if self.tight { last.eol == "\n" } else { self.lf_below };
        let joined = self.cr_above && below;
        let new = if joined && self.tight { "\n" } else { "" };
        end -= u32::from(joined && !self.tight);
        let edit = Edit::new(Range16::new(first.start, end - first.start), new);
        Change { edits: vec![edit], selection: vec![Range16::new(first.start + u32::from(joined), 0)] }
    }

    /// `change` gets the number of a line and returns whether it has changed it.
    fn rewrite(&self, change: impl Fn(usize, &mut Row) -> bool) -> Vec<Patch> {
        let mut patches = Vec::new();
        for (i, line) in self.lines.iter().enumerate() {
            let mut row = Row::read(line.text);
            if !change(i, &mut row) {
                continue;
            }
            // Only the part that is different.
            let (old, new) = (line.text, row.write());
            let same = |(a, b): &(char, char)| a == b;
            let start: usize = old.chars().zip(new.chars()).take_while(same).map(|c| c.0.len_utf8()).sum();
            let ends = old[start..].chars().rev().zip(new[start..].chars().rev());
            let end: usize = ends.take_while(same).map(|c| c.0.len_utf8()).sum();
            if old != new {
                patches.push((i, start..old.len() - end, new[start..new.len() - end].to_string()));
            }
        }
        patches
    }

    fn edits(&self, patches: &[Patch]) -> Vec<Edit> {
        let mut edits: Vec<Edit> = Vec::new();
        for (i, range, new) in patches {
            let line = &self.lines[*i];
            let units = |at: usize| {
                let in_text = at.min(line.text.len());
                line.start + utf16_len(&line.text[..in_text]) + (at - in_text) as u32
            };
            let (start, end) = (units(range.start), units(range.end));
            match edits.last_mut() {
                Some(last) if last.range.end() == start => {
                    last.range.len += end - start;
                    last.text.push_str(new);
                }
                _ => edits.push(Edit::new(Range16::new(start, end - start), new.as_str())),
            }
        }
        edits
    }

    /// The cursor goes to a cell of the new table.
    fn finish(&self, patches: Vec<Patch>, row: usize, column: usize) -> Done {
        let mut text = String::new();
        for (i, line) in self.lines.iter().enumerate() {
            let mut source = format!("{}{}", line.text, line.eol);
            if let Some((_, range, new)) = patches.iter().find(|p| p.0 == i) {
                source.replace_range(range.clone(), new);
            }
            text += &source;
        }
        let number = row + usize::from(row > 0);
        let start = SourceMap::new(&text).lines[number];
        let end = text[start..].find(['\r', '\n']).map_or(text.len(), |e| start + e);
        let at = start + Row::read(&text[start..end]).content(column).start;
        let cursor = Range16::new(self.lines[0].start + utf16_len(&text[..at]), 0);
        let change = Change { edits: self.edits(&patches), selection: vec![cursor] };
        Done { change, cell: Some((row, column)) }
    }
}

/// A line of a table: `|` between the cells, and maybe before the first and after the last one.
#[derive(Debug)]
struct Row<'a> {
    indent: &'a str,
    open: bool,
    /// With the spaces around.
    cells: Vec<String>,
    closed: bool,
    /// Spaces at the end.
    tail: &'a str,
}

impl<'a> Row<'a> {
    /// The same rules as those of the parser.
    fn read(line: &'a str) -> Row<'a> {
        let start = line.len() - line.trim_start_matches(is_space).len();
        let end = line.trim_end_matches(is_space).len().max(start);
        let (indent, tail) = (&line[..start], &line[end..]);
        let open = line[start..end].starts_with('|');
        let mut cells = Vec::new();
        let mut from = start + usize::from(open);
        let mut escaped = false;
        for (i, b) in line.bytes().enumerate().take(end).skip(from) {
            if b == b'|' && !escaped {
                cells.push(line[from..i].to_string());
                from = i + 1;
            }
            escaped = b == b'\\' && !escaped;
        }
        let closed = from == end && !cells.is_empty();
        if from < end {
            cells.push(line[from..end].to_string());
        }
        Row { indent, open, cells, closed, tail }
    }

    fn write(&self) -> String {
        let edge = |is: bool| if is { "|" } else { "" };
        [self.indent, edge(self.open), &self.cells.join("|"), edge(self.closed), self.tail].concat()
    }

    /// Where the cells are in the line.
    fn places(&self) -> Vec<Range<usize>> {
        let mut at = self.indent.len() + usize::from(self.open);
        let place = |c: &String| {
            let start = at;
            at += c.len() + 1;
            start..start + c.len()
        };
        self.cells.iter().map(place).collect()
    }

    /// The text of a cell in the line, or where to type it.
    fn content(&self, column: usize) -> Range<usize> {
        let places = self.places();
        let Some(place) = places.get(column) else {
            let end = places.last().map_or(0, |p| p.end) + usize::from(self.closed);
            return end..end;
        };
        let cell = &self.cells[column];
        let text = trim(cell);
        let before = cell.len() - cell.trim_start_matches(is_space).len();
        let start = place.start + if text.is_empty() { cell.len().min(1) } else { before };
        start..start + text.len()
    }

    /// Its cells in the document, with the missing ones up to `columns`.
    fn grid(&self, line: &Line, columns: usize) -> Vec<Cell> {
        let mut cells = Vec::with_capacity(columns);
        let mut start = line.start + utf16_len(self.indent) + u32::from(self.open);
        for cell in &self.cells {
            let (text, len) = (trim(cell), utf16_len(cell));
            let before = if text.is_empty() {
                len.min(1)
            } else {
                (cell.len() - cell.trim_start_matches(is_space).len()) as u32
            };
            let range = Range16::new(start + before, utf16_len(text));
            cells.push(Cell { place: Range16::new(start, len), range, missing: None });
            start += len + 1;
        }
        // After the last cell, and after its `|` when it has one.
        let end = Range16::new(start - u32::from(!self.closed), 0);
        for empty in 0..columns.saturating_sub(self.cells.len()) {
            // An open row needs a `|` before them, too: the end of one more empty cell.
            let (len, after) = if self.closed { (3 * empty + 1, " |") } else { (3 * empty + 3, "") };
            let missing = Some([FILL[FILL.len() - len..].into(), after.into()]);
            cells.push(Cell { place: end, range: end, missing });
        }
        cells
    }

    /// Adds `|` at the edges of a changed line where the table would break without them. `line`: its number in the
    /// table; `columns`: how many the table has now.
    fn fix(&mut self, line: usize, columns: usize) {
        let first = trim(&self.cells[0]);
        // `- ` in the delimiter row would begin a list.
        let list = || first == "-" && self.cells[0].ends_with(is_space);
        let breaks = if line == 1 { list() } else { begins_block(first) };
        let last = self.cells.len() - 1;
        if !self.open {
            self.open = columns == 1 || breaks;
            let text = self.cells[0].trim_start_matches(is_space);
            self.cells[0] = match self.open {
                true if text.is_empty() => EMPTY.to_string(),
                true => format!(" {text}"),
                false => text.to_string(),
            };
        }
        if !self.closed {
            let text = self.cells[last].trim_end_matches(is_space);
            self.closed = columns == 1 || text.is_empty() && (line == 0 || last == 0);
            self.cells[last] = match self.closed {
                true if text.is_empty() => EMPTY.to_string(),
                true => format!("{text} "),
                false => text.to_string(),
            };
        }
    }
}

/// Whether a line that starts with this cell may be something else than a row: a list, a heading, a quote.
fn begins_block(cell: &str) -> bool {
    let after = cell.trim_start_matches(|c: char| c.is_ascii_digit());
    let number = after.len() < cell.len() && after.starts_with(['.', ')']);
    number || !cell.starts_with(char::is_alphanumeric)
}

/// Spaces around a cell, as for the parser. Others, such as a no-break space, are its text.
fn is_space(c: char) -> bool {
    matches!(c, ' ' | '\t')
}

fn trim(cell: &str) -> &str {
    cell.trim_matches(is_space)
}

#[cfg(test)]
mod tests {
    use super::Action::*;
    use super::*;
    use TableAlignment::{Center, Left, None as Unset, Right};

    const EOLS: [&str; 3] = ["\n", "\r", "\r\n"];
    const ACTIONS: [Action; 11] = [
        RowAbove,
        RowBelow,
        ColumnLeft,
        ColumnRight,
        DeleteRow,
        DeleteColumn,
        DeleteTable,
        Align(Unset),
        Align(Left),
        Align(Center),
        Align(Right),
    ];

    fn apply(text: &str, change: &Change) -> String {
        let mut units: Vec<u16> = text.encode_utf16().collect();
        let mut end = units.len();
        for e in change.edits.iter().rev() {
            assert!(e.range.end() as usize <= end, "{change:?}");
            end = e.range.start as usize;
            units.splice(e.range.start as usize..e.range.end() as usize, e.text.encode_utf16());
        }
        String::from_utf16(&units).unwrap()
    }

    fn slice(text: &str, r: Range16) -> String {
        let units: Vec<u16> = text.encode_utf16().collect();
        String::from_utf16(&units[r.start as usize..r.end() as usize]).unwrap()
    }

    /// `¦` is a cursor, `‹` and `›` are the ends of a selected text.
    fn read(marked: &str) -> (String, Range16) {
        let at = |c: char| marked.find(c).map(|i| utf16_len(&marked[..i]));
        let selection = match (at('¦'), at('‹'), at('›')) {
            (Some(at), ..) => Range16::new(at, 0),
            (_, Some(start), Some(end)) => Range16::new(start, end - 1 - start),
            _ => Range16::new(0, 0),
        };
        (marked.replace(['¦', '‹', '›'], ""), selection)
    }

    fn write(text: &str, change: &Change) -> String {
        let [s] = change.selection[..] else { panic!("{change:?}") };
        let mut units: Vec<u16> = apply(text, change).encode_utf16().collect();
        let marks = if s.is_empty() { vec![(s.start, "¦")] } else { vec![(s.end(), "›"), (s.start, "‹")] };
        for (at, mark) in marks {
            units.splice(at as usize..at as usize, mark.encode_utf16());
        }
        String::from_utf16(&units).unwrap()
    }

    /// An action in the cell with the cursor, when znotes cannot tell which one it is.
    fn act(action: Action, marked: &str) -> Option<String> {
        act_in(Shown::Unknown, action, marked)
    }

    fn act_in(shown: Shown, action: Action, marked: &str) -> Option<String> {
        let (text, selection) = read(marked);
        let (table, cell) =
            tables(&text).into_iter().find_map(|t| Some((t.cell_at(selection.start)?, t)).map(|(c, t)| (t, c)))?;
        let cell = table.cell_for(action, shown, cell, selection.start)?;
        Some(write(&text, &table.change(action, cell, selection)?.change))
    }

    fn check(action: Action, before: &str, after: &str) {
        for eol in EOLS {
            let got = act(action, &before.replace('\n', eol));
            assert_eq!(got, Some(after.replace('\n', eol)), "{action:?} {before:?} with {eol:?}");
        }
    }

    /// What the parser sees: alignment and the texts of the cells, by rows.
    type Grid = (Vec<TableAlignment>, Vec<Vec<String>>);

    /// The table that starts in this line, as the parser sees it.
    fn parsed(text: &str, line: usize) -> Option<Grid> {
        let arena = Arena::new();
        let root = parse(&arena, text);
        let node = root.children().find(|n| {
            let data = n.data.borrow();
            matches!(data.value, NodeValue::Table(_)) && data.sourcepos.start.line == line
        })?;
        let NodeValue::Table(table) = &node.data.borrow().value else { return None };
        let rows = node.children().map(|r| r.children().map(|c| c.collect_text()).collect());
        Some((table.alignments.clone(), rows.collect()))
    }

    // ---- Cells -----------------------------------------------------------------------------------------------

    #[test]
    fn cells_of_a_table() {
        for eol in EOLS {
            let text = "😀\nтекст\n| а😀 |б\\|в||\n|:-|-:|:-:|\n  1 | `x\\|y`\\\\|  \n\n".replace('\n', eol);
            let all = tables(&text);
            let [table] = &all[..] else { panic!("{all:?}") };
            assert_eq!(table.align, [Left, Right, Center]);
            let cells = |r: usize| table.rows[r].iter().map(|c| slice(&text, c.range)).collect::<Vec<_>>();
            assert_eq!(cells(0), ["а😀", "б\\|в", ""]);
            assert_eq!(cells(1), ["1", "`x\\|y`\\\\", ""]);
            let missing: Vec<_> = table.rows.iter().flatten().map(|c| c.missing.is_some()).collect();
            assert_eq!(missing, [false, false, false, false, false, true]);
            for (r, row) in table.rows.iter().enumerate() {
                for (c, cell) in row.iter().enumerate() {
                    assert_eq!(table.cell_at(cell.range.start), Some((r, c)));
                    assert_eq!(table.cell_at(cell.range.end()), Some((r, c)));
                }
            }
            assert_eq!(table.cell_at(0), None);
            assert_eq!(table.cell_at(table.lines[1].start + 1), None);
        }
        // A byte order mark is not a part of the table.
        let table = &tables("\u{feff}a|b\n-|-\n")[0];
        assert_eq!(table.rows[0][0].range, Range16::new(1, 1));
    }

    /// FR-T9, the table in item 6 of the plan.
    #[test]
    fn typing_in_a_missing_cell() {
        for (row, column, after) in [
            ("| 1 |", 2, "| 1 |  | x |"),
            ("| 1 |", 1, "| 1 | x |"),
            ("1 | 2", 2, "1 | 2 | x"),
            ("1 |", 2, "1 |  | x |"),
            ("1", 2, "1 |  | x"),
            ("| 1 \t", 1, "| 1 | x \t"),
            ("1 | 2\\", 2, "1 | 2\\ | x"),
        ] {
            for eol in EOLS {
                let text = format!("a|b|c{eol}-|-|-{eol}{row}{eol}");
                let cell = tables(&text)[0].rows[1][column].clone();
                let [before, end] = cell.missing.unwrap();
                let edits = vec![Edit::new(cell.range, format!("{before}x{end}"))];
                let new = apply(&text, &Change { edits, selection: vec![] });
                assert_eq!(new, format!("a|b|c{eol}-|-|-{eol}{after}{eol}"), "{row:?}");
                let row = &parsed(&new, 1).unwrap().1[1];
                assert_eq!(row.iter().position(|c| c == "x"), Some(column), "{new:?}");
            }
        }
    }

    /// Missing cells take what goes before them from one shared text.
    #[test]
    fn texts_of_missing_cells() {
        // The empty cells before a missing one: 0...999.
        let columns = 1001;
        let header = format!("{}\n{}\n", "a|".repeat(columns), "-|".repeat(columns));
        let lines = [Line { start: 0, text: "|a|", eol: "\n" }, Line { start: 0, text: "a", eol: "\n" }];
        for (line, before, after) in [(&lines[0], "", " |"), (&lines[1], " |", "")] {
            let row = Row::read(line.text);
            for (empty, cell) in row.grid(line, columns).into_iter().skip(1).enumerate() {
                let missing = cell.missing.unwrap();
                let want = [format!("{before}{} ", "  |".repeat(empty)), after.to_string()];
                assert_eq!(missing[..], want, "{empty}");
                assert!(missing.iter().all(|t| matches!(t, Cow::Borrowed(_))), "{empty}");
            }
        }
        // The widest table with a short row.
        assert_eq!(MOST_CELLS / 2, columns - 1);
        assert!(tables(&format!("{header}a\n")).is_empty());
    }

    /// FR-T9 and FR-T10.
    #[test]
    fn shown_as_the_source() {
        for eol in EOLS {
            let grids = |text: &str| tables(&text.replace('\n', eol)).len();
            assert_eq!(grids("|a|b|\n|-|-|\n|1|\n"), 1);
            assert_eq!(grids("|a|b|\n|-|\n|1|2|\n"), 0);
            assert_eq!(grids("|a|b|\n|-|-|\n|1|2|3|\n"), 0);
            assert_eq!(grids("- |a|\n  |-|\n"), 0);
            assert_eq!(grids("> |a|\n> |-|\n"), 0);
            assert_eq!(grids("```\n|a|\n|-|\n```\n"), 0);
            // The header is counted, missing cells too.
            let table = |columns: usize, rows: usize| {
                format!("{}\n{}\n{}", "|a".repeat(columns), "|-".repeat(columns), "|1\n".repeat(rows - 1))
            };
            assert_eq!((grids(&table(20, 100)), grids(&table(3, 667))), (1, 0));
            assert_eq!((grids(&table(2, 1000)), grids(&table(1, 2001))), (1, 0));
        }
    }

    /// The actions do not need a grid on the screen.
    #[test]
    fn actions_after_the_limit() {
        let table = |rows: &str| format!("|a|b|\n|-|-|\n{rows}\n");
        let before = table(&"|1|2|\n".repeat(999)).repeat(MOST_CELLS_IN_ALL / 2_000);
        let act = |action| {
            let text = format!("{before}{}", table("|3|4|\n"));
            let place = Range16::new(utf16_len(&text) - 4, 0);
            let (table, cell) = at(&text, &[place]).unwrap();
            assert_eq!(cell, (1, 1));
            let cell = table.cell_for(action, Shown::Source, cell, place.start).unwrap();
            let new = apply(&text, &table.change(action, cell, place).unwrap().change);
            new.strip_prefix(&before).unwrap().to_string()
        };
        assert_eq!(act(RowBelow), table("|3|4|\n|  |  |\n"));
        assert_eq!(act(DeleteColumn), "|a|\n|-|\n|3|\n\n");
    }

    /// The place of the selection decides, up to the ends of the table.
    #[test]
    fn the_table_with_the_selection() {
        for eol in EOLS {
            let text = "\u{feff}|a|\n|-|\nб\n\n|c|\n|-|\n\n- |d|\n  |-|\n".replace('\n', eol);
            let all = tables(&text);
            for start in 0..=utf16_len(&text) {
                for end in start..=utf16_len(&text) {
                    let want = all.iter().find(|t| t.range().start <= start && end <= t.range().end());
                    let want = want.and_then(|t| Some((t.range(), t.cell_at(start)?)));
                    let got = at(&text, &[Range16::new(start, end - start)]).map(|(t, cell)| (t.range(), cell));
                    assert_eq!(got, want, "{start} {end} with {eol:?}");
                }
            }
        }
    }

    // ---- FR-T7 and FR-T8 ---------------------------------------------------------------------------------------

    #[test]
    fn add_rows() {
        check(RowBelow, "| a | b |\n|---|---|\n| 1 | 2¦ |\nx\n", "| a | b |\n|---|---|\n| 1 | 2 |\n|  | ¦ |\nx\n");
        check(RowAbove, "|a|b|\n|-|-|\n|1¦|2|", "|a|b|\n|-|-|\n| ¦ |  |\n|1|2|");
        check(RowBelow, "|a¦|\n|-|\n|1|\n\nб", "|a|\n|-|\n| ¦ |\n|1|\n\nб");
        check(RowBelow, "|a|\n|-|\n|1¦|", "|a|\n|-|\n|1|\n| ¦ |");
        // Without `|` at the edges: only the first one is needed.
        check(RowBelow, " a | b\n --|--\n 1¦ | 2\n", " a | b\n --|--\n 1 | 2\n | ¦ |\n");
        check(RowBelow, "a |\n--|\n1¦\n", "a |\n--|\n1\n| ¦ |\n");
        check(RowBelow, "a¦\n:-\n", "a\n:-\n| ¦ |\n");
        assert_eq!(act(RowAbove, "|a¦|\n|-|\n|1|"), None);
    }

    #[test]
    fn delete_rows() {
        check(DeleteRow, "|a|b|\n|-|-|\n|1|2¦|\n|3|4|\n", "|a|b|\n|-|-|\n|3|¦4|\n");
        check(DeleteRow, "|a|\n|-|\n|1|\n|2¦|\n\nб", "|a|\n|-|\n|¦1|\n\nб");
        check(DeleteRow, "|a|\n|-|\n|1¦|", "|¦a|\n|-|");
        assert_eq!(act(DeleteRow, "|a¦|\n|-|\n|1|"), None);
    }

    #[test]
    fn add_columns() {
        check(ColumnRight, "| a¦ | b |\n|---|:-:|\n| 1 | 2 |\n", "| a | ¦ | b |\n|---| --- |:-:|\n| 1 |  | 2 |\n");
        check(ColumnLeft, "| a¦ |\n|---|\n| 1 |\n", "| ¦ | a |\n| --- |---|\n|  | 1 |\n");
        check(ColumnRight, "| a¦ |\n|---|\n| 1 |  \n", "| a | ¦ |\n|---| --- |\n| 1 |  |  \n");
        check(ColumnLeft, "a¦ | b\n--|--\n1 | 2\n", "| ¦ | a | b\n--- | --|--\n|  | 1 | 2\n");
        // The header needs the last `|`, the other rows get a missing cell.
        check(ColumnRight, "a | b¦\n--|--\n1 | 2\n", "a | b | ¦ |\n--|-- | ---\n1 | 2\n");
        // A short row stays short.
        check(ColumnRight, "|a|b¦|c|\n|-|-|-|\n|1|\n", "|a|b| ¦ |c|\n|-|-| --- |-|\n|1|\n");
    }

    #[test]
    fn delete_columns() {
        check(DeleteColumn, "| a | b¦ | c |\n|--|:-|-:|\n| 1 | 2 | 3 |\n", "| a | ¦c |\n|--|-:|\n| 1 | 3 |\n");
        check(DeleteColumn, "|a|b|c¦|\n|-|-|-|\n|1|2|3|\n|1|2|\n|1|\n", "|a|¦b|\n|-|-|\n|1|2|\n|1|2|\n|1|\n");
        check(DeleteColumn, "a¦ | b | c\n--|--|--\n1 | 2 | 3\n", "¦b | c\n--|--\n2 | 3\n");
        // The only cell of a short row leaves an empty one.
        check(DeleteColumn, "|a¦|b|c|\n|-|-|-|\n|1|\n1\n", "|¦b|c|\n|-|-|\n|  |\n|  |\n");
        // The last column.
        check(DeleteColumn, "б\n\n|a|\n|-|\n|1¦|\n\nв", "б\n\n¦\nв");
    }

    /// Several cells at the place of the cursor: only what does not depend on the column.
    #[test]
    fn columns_from_missing_cells() {
        for row in ["| 1 |¦", "1 |¦", "1¦"] {
            let text = format!("| a | b | c |\n|---|---|---|\n{row}\n");
            for action in [ColumnLeft, ColumnRight, DeleteColumn, Align(TableAlignment::Center)] {
                assert_eq!(act(action, &text), None, "{action:?} {row:?}");
            }
            assert!(act(RowBelow, &text).is_some() && act(DeleteRow, &text).is_some(), "{row:?}");
        }
        // Only one is missing, or the cursor is in a cell of the text.
        check(DeleteColumn, "|a|b|c|\n|-|-|-|\n|1|2|¦\n", "|a|b|\n|-|-|\n|1|¦2|\n");
        check(DeleteColumn, "|a|b|c|\n|-|-|-|\n|1¦|\n|1|2|\n", "|b|c|\n|-|-|\n| ¦ |\n|2|\n");
    }

    /// znotes tells the cell: each of those at one place has its own column.
    #[test]
    fn columns_from_the_cell_on_the_screen() {
        for (row, first) in [("| 1 |¦", "|  | 1 |"), ("1 |¦", "|  | 1 |"), ("1¦", "|  | 1")] {
            let text = |names: &str, row: &str| format!("{names}\n{row}\n");
            let start = text("|a|b|c|d|\n|-|-|-|-|", row);
            let same = row.replace('¦', "");
            for column in 0..4 {
                let shown = Shown::Grid { cell: (1, column), size: (2, 4) };
                let after = |action| act_in(shown, action, &start).unwrap().replace('¦', "");
                let table = |at: usize, name: Option<&str>| {
                    let (mut names, mut dashes) = (vec!["a", "b", "c", "d"], vec!["-"; 4]);
                    match name {
                        Some(name) => {
                            names.insert(at, name);
                            dashes.insert(at, " --- ");
                        }
                        None => {
                            names.remove(at);
                            dashes.remove(at);
                        }
                    }
                    format!("|{}|\n|{}|", names.join("|"), dashes.join("|"))
                };
                let left = if column == 0 { first } else { &same };
                assert_eq!(after(ColumnLeft), text(&table(column, Some("  ")), left), "{row:?} {column}");
                assert_eq!(after(ColumnRight), text(&table(column + 1, Some("  ")), &same), "{row:?} {column}");
                let rest = if column == 0 { "|  |" } else { &same };
                assert_eq!(after(DeleteColumn), text(&table(column, None), rest), "{row:?} {column}");
                let mut dashes = ["-"; 4];
                dashes[column] = ":-:";
                let dashes = format!("|a|b|c|d|\n|{}|", dashes.join("|"));
                assert_eq!(after(Align(Center)), text(&dashes, &same), "{row:?} {column}");
            }
            // A grid of another text: as if znotes could not tell.
            for (cell, size) in [((0, 3), (2, 4)), ((1, 3), (3, 4)), ((1, 3), (2, 5)), ((1, 4), (2, 4))] {
                assert_eq!(act_in(Shown::Grid { cell, size }, DeleteColumn, &start), None, "{cell:?} {size:?}");
                assert!(act_in(Shown::Grid { cell, size }, RowBelow, &start).is_some());
            }
        }
    }

    /// Only the cells of the text are there, and the cursor after the last `|` of a short row is in none.
    #[test]
    fn columns_in_the_source() {
        let text = |row: &str| format!("|a|b|c|\n|-|-|-|\n{row}\n");
        for action in [ColumnLeft, ColumnRight, DeleteColumn, Align(Center)] {
            for row in ["| 1 |¦", "1 |¦", "|1|2|¦"] {
                assert_eq!(act_in(Shown::Source, action, &text(row)), None, "{action:?} {row:?}");
            }
            for row in ["1¦", "| 1¦ |", "|1|2|3|¦"] {
                assert!(act_in(Shown::Source, action, &text(row)).is_some(), "{action:?} {row:?}");
            }
        }
        let after = act_in(Shown::Source, DeleteColumn, &text("1¦"));
        assert_eq!(after.as_deref(), Some("|b|c|\n|-|-|\n| ¦ |\n"));
        assert!(act_in(Shown::Source, DeleteRow, &text("| 1 |¦")).is_some());
    }

    /// Where the cursor goes, also among missing cells.
    #[test]
    fn the_cell_after_an_action() {
        let table = &tables("|a|b|c|\n|-|-|-|\n|1|\n|2|\n")[0];
        for (action, cell, next) in [
            (RowAbove, (1, 2), Some((1, 2))),
            (RowBelow, (1, 2), Some((2, 2))),
            (DeleteRow, (1, 2), Some((1, 2))),
            (DeleteRow, (2, 2), Some((1, 2))),
            (ColumnLeft, (1, 2), Some((1, 2))),
            (ColumnRight, (1, 2), Some((1, 3))),
            (DeleteColumn, (1, 2), Some((1, 1))),
            (DeleteColumn, (1, 1), Some((1, 1))),
            (Align(Right), (1, 2), Some((1, 2))),
            (DeleteTable, (1, 2), None),
        ] {
            let at = table.rows[cell.0][cell.1].range;
            assert_eq!(table.change(action, cell, at).unwrap().cell, next, "{action:?} {cell:?}");
        }
    }

    /// Criterion 63 and the table of the reviewer: rows without `|` at the edges.
    #[test]
    fn edges_that_the_table_needs() {
        for first in ["- x", "# x", "> x", "1. x", "12) x", "", "**x**"] {
            let start = format!("a¦ | b | c\n--|- | --\n1 | {first} | 3\n4 | 5 | 6\n");
            let row = if first.is_empty() { "|  | 3".to_string() } else { format!("| {first} | 3") };
            check(DeleteColumn, &start, &format!("¦b | c\n| - | --\n{row}\n5 | 6\n"));
        }
        // One column: both edges in every row.
        check(DeleteColumn, "a¦ | b\n--|--\n1 | - x\n2\n3 |\n", "| ¦b |\n| -- |\n| - x |\n|  |\n|  |\n");
        check(DeleteColumn, "a | b¦\n--|--\n1 | 2\n3\\\n", "| ¦a |\n| -- |\n| 1 |\n| 3\\ |\n");
        // The last cell of the header is empty now.
        check(DeleteColumn, "a |  | c¦\n--|--|--\n1 |  | 3\n", "a | ¦ |\n--|--\n1 |\n");
        // A row that a deleted cell kept from being a list.
        check(DeleteColumn, "a|b¦|c\n-|-|-\n-|2\n", "a|¦c\n-|-\n| -\n");
    }

    #[test]
    fn delete_a_table() {
        check(DeleteTable, "б\n\n|a|b|\n|-|-|\n|1¦|2|\n\nв\n", "б\n\n¦\nв\n");
        check(DeleteTable, "|a¦|\n|-|", "¦");
        // The text around does not become one paragraph or a heading.
        check(DeleteTable, "б\n|a¦|\n|-|\n---\n", "б\n¦\n---\n");
    }

    /// CR above and LF below do not become one CRLF.
    #[test]
    fn delete_between_different_line_breaks() {
        let row = |text: &str| act(DeleteRow, text);
        assert_eq!(row("a|b\n-|-\n1|2\r3¦|4\n\ntext\n"), Some("a|b\n-|-\n¦1|2\r\n\ntext\n".into()));
        assert_eq!(row("a|b\n-|-\n1|2\r3¦|4\r\n\ntext\n"), Some("a|b\n-|-\n¦1|2\r\n\ntext\n".into()));
        assert_eq!(row("a|b\n-|-\r3¦|4\n\ntext\n"), Some("¦a|b\n-|-\r\n\ntext\n".into()));
        // Not the last row, and nothing to join.
        assert_eq!(row("a|b\n-|-\r1¦|2\n3|4\n\nв"), Some("a|b\n-|-\r¦3|4\n\nв".into()));
        assert_eq!(row("a|b\n-|-\r1¦|2\n\rв"), Some("¦a|b\n-|-\r\rв".into()));

        let table = |text: &str| act(DeleteTable, text);
        assert_eq!(table("б\r|a¦|\n|-|\n\nв"), Some("б\r\n¦\nв".into()));
        assert_eq!(table("б\r|a¦|\n|-|\r\n\nв"), Some("б\r\n¦\nв".into()));
        // Text right above and right below.
        assert_eq!(table("б\r|a¦|\n|-|\n---\n"), Some("б\r\n¦\n---\n".into()));
        assert_eq!(table("б\r|a¦|\n|-|\r\n---\n"), Some("б\r¦\r\n---\n".into()));
    }

    /// The text above would become the header.
    #[test]
    fn delete_a_column_before_dashes() {
        for eol in EOLS {
            let text = |above: &str| format!("{above}| №¦ | - |\n|--|--|\n| 1 | 2 |\n").replace('\n', eol);
            assert_eq!(act(DeleteColumn, &text("текст\n")), None);
            let after = "текст\n\n| ¦- |\n|--|\n| 2 |\n".replace('\n', eol);
            assert_eq!(act(DeleteColumn, &text("текст\n\n")), Some(after));
        }
        // The other column can be deleted.
        check(DeleteColumn, "текст\n| № | -¦ |\n|--|--|\n| 1 | 2 |\n", "текст\n| ¦№ |\n|--|\n| 1 |\n");
    }

    /// AC-T4 and FR-T8: only the delimiter row changes.
    #[test]
    fn alignment() {
        let table = |row: &str| format!("|a|b¦|\n{row}\n|1|2|\n");
        for (action, before, after) in [
            (Left, "|-|-----|", "|-|:----|"),
            (Center, "|-| :---- |", "|-| :---: |"),
            (Right, "|-|:-:|", "|-|--:|"),
            (Unset, "|-|:-:|", "|-|---|"),
            (Center, "|:-|-|", "|:-|:-:|"),
        ] {
            check(Align(action), &table(before), &table(after));
        }
        check(Align(Right), "|a|\n|-|\n|1¦|\n", "|a|\n|-:|\n|1¦|\n");
        check(Align(Unset), "a¦\n:--\n1\n", "a¦\n| --- |\n1\n");
        assert_eq!(act(Align(Left), "|a¦|\n|:-|\n"), None);
    }

    /// Nothing outside the table and no cell that does not exist.
    #[test]
    fn no_such_cell() {
        let table = &tables("|a|\n|-|\n")[0];
        for action in ACTIONS {
            for cell in [(1, 0), (0, 1)] {
                assert_eq!(table.change(action, cell, Range16::new(0, 0)), None);
            }
        }
    }

    // ---- FR-T1 -------------------------------------------------------------------------------------------------

    fn insert_at(marked: &str, columns: usize, rows: usize) -> Option<String> {
        let (text, selection) = read(marked);
        insert(&text, &[selection], columns, rows).map(|c| write(&text, &c))
    }

    /// AC-T1.
    #[test]
    fn insert_a_table() {
        const T: &str = "|  |  |  |\n| --- | --- | --- |\n|  |  |  |\n|  |  |  |";
        let new = T.replacen("|  |", "| ¦ |", 1);
        for (before, after) in [
            ("а¦б 😀\n\nв", format!("аб 😀\n\n{new}\n\nв")),
            ("а¦\nб\nв\n", format!("а\nб\nв\n\n{new}\n")),
            ("а\n¦\nб", format!("а\n\n{new}\n\nб")),
            ("а\n\n¦\nб", format!("а\n\n{new}\n\nб")),
            ("- а¦\n- б\n\n  в\n\nг", format!("- а\n- б\n\n  в\n\n{new}\n\nг")),
            ("> а¦\n> б\nв\n", format!("> а\n> б\nв\n\n{new}\n")),
            ("# а¦\nб", format!("# а\n\n{new}\n\nб")),
            ("[а]: u¦\nб", format!("[а]: u\n\n{new}\n\nб")),
            ("|a|\n|-|\n¦\nб", format!("|a|\n|-|\n\n{new}\n\nб")),
            // The selected text stays selected.
            ("‹а› б\n\nв", format!("‹а› б\n\n{T}\n\nв")),
            ("‹а\n\nб\n›\nв", format!("‹а\n\nб›\n\n{T}\n\nв")),
        ] {
            for eol in EOLS {
                let got = insert_at(&before.replace('\n', eol), 3, 2);
                assert_eq!(got, Some(after.replace('\n', eol)), "{before:?} with {eol:?}");
            }
        }
        assert_eq!(insert_at("¦", 3, 2), Some(format!("{new}\n")));
    }

    /// A selection that starts between CR and LF.
    #[test]
    fn insert_inside_a_line_break() {
        for (text, selected, after) in [("\r\n", Range16::new(1, 1), 0), ("а\r\n\r\nб", Range16::new(2, 1), 1)] {
            let change = insert(text, &[selected], 3, 2).unwrap();
            assert_eq!(change.selection, [Range16::new(after, 0)], "{text:?}");
            assert!(!tables(&apply(text, &change)).is_empty(), "{text:?}");
        }
    }

    #[test]
    fn insert_where_and_how_large() {
        for text in ["```\nа¦\n```", "    а¦", "- ~~~\n  а¦\n", "|a¦|\n|-|", "---\nа¦: b\n---\n", "<!-- а¦\n"]
        {
            assert_eq!(insert_at(text, 3, 2), None, "{text:?}");
        }
        assert_eq!(insert("а б", &[Range16::new(0, 0), Range16::new(2, 0)], 3, 2), None);
        for size in [(0, 1), (1, 0), (11, 1), (1, 11)] {
            assert_eq!(insert_at("¦", size.0, size.1), None);
        }
        for columns in NEW_SIZE {
            for rows in NEW_SIZE {
                let (align, grid) = parsed(&insert_at("¦", columns, rows).unwrap().replace('¦', ""), 1).unwrap();
                assert_eq!((align.len(), grid.len()), (columns, rows + 1));
            }
        }
    }

    // ---- Random tables ---------------------------------------------------------------------------------------

    /// Random numbers. `SEED` repeats a failed run.
    fn random() -> impl FnMut(usize) -> usize {
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as u64;
        let mut state = std::env::var("SEED").map_or(now, |s| s.parse().unwrap());
        println!("SEED={state}");
        move |n| {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (state >> 33) as usize % n
        }
    }

    /// Lines with any edges, and rows that may be short.
    fn random_table(random: &mut impl FnMut(usize) -> usize) -> String {
        const CELLS: [&str; 24] = [
            "",
            "",
            "а",
            "б в",
            "1",
            "15",
            "😀",
            "- x",
            "# x",
            "> x",
            "1. x",
            "2)",
            "-",
            "---",
            "=",
            "**ж**",
            "`к\\|л`",
            "\\|",
            "м\\\\",
            "н\\",
            "<b>",
            "[о](u)",
            "\u{a0}",
            "+",
        ];
        const MARKS: [&str; 7] = ["-", "---", ":-", "-:", ":-:", ":---", "--"];
        const SPACES: [&str; 5] = ["", " ", " ", "  ", "\t"];
        let columns = random(4) + 1;
        let style = random(5);
        let mut out = String::new();
        for i in 0..random(5) + 2 {
            let count = if i > 1 && random(4) == 0 { random(columns) + 1 } else { columns };
            let cells: Vec<String> = (0..count)
                .map(|_| {
                    let text = if i == 1 { MARKS[random(MARKS.len())] } else { CELLS[random(CELLS.len())] };
                    // After a line of text the parser would take such a header for a delimiter row.
                    let text = if i == 0 && text.starts_with('-') { "я" } else { text };
                    // A backslash must not take the `|` after it.
                    let after = if text == "н\\" { " " } else { SPACES[random(SPACES.len())] };
                    [SPACES[random(SPACES.len())], text, after].concat()
                })
                .collect();
            let style = if style == 4 { random(4) } else { style };
            out += ["", "", "  "][random(3)];
            out += if style & 1 == 0 { "|" } else { "" };
            out += &cells.join("|");
            out += if style & 2 == 0 { "|" } else { "" };
            out += ["", "", " "][random(3)];
            out += "\n";
        }
        out
    }

    /// After every action the parser sees the wanted table, and everything around is the same.
    #[test]
    fn random_actions() {
        let mut random = random();
        let mut done = 0;
        for _ in 0..6_000 {
            let eol = EOLS[random(3)];
            let before = ["", "😀 ж\n\n", "б\n", "\n"][random(4)].replace('\n', eol);
            let mut table = random_table(&mut random).replace('\n', eol);
            let after = ["", "\nв\n", "\n|x|\n|-|\n", "\n- г"][random(4)].replace('\n', eol);
            if after.is_empty() && random(2) == 0 {
                table.truncate(split_eol(&table).0.len());
            }
            let line = SourceMap::new(&before).lines.len();
            // Several actions in a row.
            for _ in 0..4 {
                let text = format!("{before}{table}{after}");
                let Some((align, grid)) = parsed(&text, line) else { break };
                let start = utf16_len(&before);
                let all = tables(&text);
                let Some(found) = all.iter().find(|t| t.lines[0].start == start) else { break };
                // A part of the text may have not become a part of the table.
                if found.lines.iter().map(|l| l.text.len() + l.eol.len()).sum::<usize>() != table.len() {
                    break;
                }
                // The parser agrees about the cells: a cell alone in a table has the same text.
                assert_eq!((&found.align, found.rows.len()), (&align, grid.len()), "{text:?}");
                for (row, texts) in found.rows.iter().zip(&grid) {
                    for (cell, want) in row.iter().zip(texts) {
                        let alone = format!("| {} |\n|-|", slice(&text, cell.range));
                        assert_eq!(&parsed(&alone, 1).unwrap().1[0][0], want, "{text:?}");
                    }
                }

                let (row, column) = (random(grid.len()), random(align.len()));
                let action = ACTIONS[random(ACTIONS.len())];
                let cursor = found.rows[row][column].range;
                let (mut align, mut grid) = (align, grid);
                let empty = || String::new();
                let mut want = (row, column);
                let mut allowed = true;
                match action {
                    RowAbove | DeleteRow if row == 0 => allowed = false,
                    RowAbove => grid.insert(row, vec![empty(); align.len()]),
                    RowBelow => {
                        grid.insert(row + 1, vec![empty(); align.len()]);
                        want.0 += 1;
                    }
                    DeleteRow => {
                        grid.remove(row);
                        want.0 = row.min(grid.len() - 1);
                    }
                    ColumnLeft | ColumnRight => {
                        want.1 += usize::from(action == ColumnRight);
                        align.insert(want.1, Unset);
                        grid.iter_mut().for_each(|r| r.insert(want.1, empty()));
                    }
                    DeleteColumn => {
                        align.remove(column);
                        grid.iter_mut().for_each(|r| drop(r.remove(column)));
                        want.1 = column.min(align.len().max(1) - 1);
                    }
                    DeleteTable => align.clear(),
                    Align(to) => {
                        allowed = align[column] != to;
                        align[column] = to;
                    }
                }
                let result = found.change(action, (row, column), cursor);
                assert_eq!(result.is_some(), allowed, "{action:?} {row} {column} {text:?}");
                let Some(Done { change, cell: went }) = result else { continue };
                let new = apply(&text, &change);
                let note = format!("{action:?} {row} {column}: {text:?} -> {new:?}");
                let rest = new.strip_prefix(&before).and_then(|n| n.strip_suffix(&after)).expect(&note);
                let end = start + utf16_len(&table);
                assert!(change.edits.iter().all(|e| start <= e.range.start && e.range.end() <= end), "{note}");
                done += 1;
                if align.is_empty() {
                    assert!(split_eol(rest).0.is_empty(), "{note}");
                    break;
                }
                assert_eq!(parsed(&new, line), Some((align, grid)), "{note}");
                // New line breaks are of the same kind.
                assert_eq!(rest.replace(eol, "").find(['\r', '\n']), None, "{note}");
                // The cursor is in its cell.
                assert_eq!(went, Some(want), "{note}");
                let all = tables(&new);
                let found = all.iter().find(|t| t.lines[0].start == start).expect(&note);
                let cell = &found.rows[want.0][want.1];
                let at = change.selection[0];
                assert!(cell.range.start <= at.start && at.end() <= cell.range.end(), "{at:?} {note}");
                table = rest.to_string();
            }
        }
        assert!(done > 6_000, "only {done} actions");
    }

    /// Any text: there are as many cells as for the parser, and no action fails.
    #[test]
    fn random_texts() {
        const PIECES: [&str; 22] = [
            "a",
            "б",
            "😀",
            " ",
            "  ",
            "\t",
            "|",
            "|",
            "|",
            "\\",
            "\\|",
            "`",
            "\n",
            "\n",
            "\r",
            "\r\n",
            "\n|-|-|\n",
            "\n-|-\n",
            "\n:-\n",
            "- ",
            "\u{b}",
            "\u{feff}",
        ];
        let mut random = random();
        let mut found = 0;
        for _ in 0..20_000 {
            let text: String = (0..random(24) + 3).map(|_| PIECES[random(PIECES.len())]).collect();
            let map = SourceMap::new(&text);
            let arena = Arena::new();
            for node in parse(&arena, &text).children() {
                let Some(table) = Table::new(&text, &map, node) else { continue };
                let NodeValue::Table(parsed) = &node.data.borrow().value else { panic!("{text:?}") };
                let written = table.rows.iter().flatten().filter(|c| c.missing.is_none()).count();
                assert_eq!(written, parsed.num_nonempty_cells, "{text:?}");
                found += 1;
                for (r, row) in table.rows.iter().enumerate() {
                    for (c, cell) in row.iter().enumerate() {
                        for action in ACTIONS {
                            if let Some(done) = table.change(action, (r, c), cell.range) {
                                apply(&text, &done.change);
                            }
                        }
                    }
                }
            }
        }
        assert!(found > 500, "only {found} tables");
    }
}
