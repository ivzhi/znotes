//! What a table shows: the text, where its records are, and the fields of those records that are on the screen.
//!
//! Nothing here knows about znotes and macOS. Rows and columns are numbers from 0, the header is not a row.

use super::cell::Target;
use crate::check::{shift, utf16, Finding, Report};
use crate::convert::usual_break;
use crate::delimiter::floor;
use crate::parse::{Break, Delimiter, End, Field, Reader};
use std::cell::RefCell;
use std::collections::HashMap;
use std::ops::RangeInclusive;
use std::sync::Arc;

/// A table with more columns is not shown.
pub const MOST_COLUMNS: u32 = 5000;
/// Bytes of a value that are looked at for a cell: a value may have the whole file in it.
const CELL: usize = 1200;
/// Rows whose values decide how wide a column is: the first and the last ones.
const FIRST: usize = 100;
const LAST: usize = 20;
/// Characters of a value that decide how wide its column is.
const SAMPLE: usize = 80;
/// Records whose fields are remembered: more than there are on a screen.
const PARSED: usize = 512;

/// Row and column.
pub type Cell = (usize, usize);

#[derive(Debug)]
pub struct Data {
    /// Only the part of the document that is shown.
    text: String,
    /// The UTF-16 offset of `text` in the document.
    base: u32,
    /// Where records start, in units of the document.
    units: Arc<Vec<u32>>,
    /// The same in bytes of `text`. `None`: the text is ASCII, they are equal but for `base`.
    bytes: Option<Vec<u32>>,
    pub delimiter: Option<Delimiter>,
    /// For a new line in a value.
    pub line_break: Break,
    pub header: bool,
    names: Vec<String>,
    /// Records that are shown, with the header.
    records: usize,
    pub columns: usize,
    /// The longest value of every column among those that were looked at.
    samples: Vec<String>,
    /// The first error: the table ends before it.
    pub error: Option<Finding>,
    parsed: RefCell<HashMap<usize, Arc<Vec<Field>>>>,
}

/// A sign in the place of a character that has no look of its own.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Sign {
    /// A line break or a tab: they are a usual part of a value.
    Space,
    /// NUL and other characters that cannot be read.
    Bad,
}

/// A text with signs, and where they are, in UTF-16 units.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Shown {
    pub text: String,
    pub signs: Vec<(usize, Sign)>,
}

impl Data {
    /// `text` ends where the shown part ends; the part starts at the byte `start`.
    pub fn new(mut text: String, start: usize, report: &Report) -> Data {
        let base = utf16(&text.as_bytes()[..start]) as u32;
        // Between records, if there are several: a value may have any other.
        let line_break = match &*report.breaks {
            [(b, _)] if start == 0 => *b,
            _ => usual_break(&text),
        };
        if start > 0 {
            text.drain(..start);
            text.shrink_to_fit();
        }
        let is_ascii = text.is_ascii();
        let units = report.starts.clone();
        let bytes = (!is_ascii).then(|| byte_starts(&text, base, &units));
        let error = report.findings.iter().find(|f| f.kind.is_error()).cloned();
        let records = error.as_ref().map_or(report.records, |e| e.record - 1) as usize;
        let mut data = Data {
            text,
            base,
            units,
            bytes,
            delimiter: report.delimiter,
            line_break,
            header: report.header && records > 0,
            names: if report.header { report.names.clone() } else { vec![] },
            records,
            columns: if records > 0 { report.widest as usize } else { 0 },
            samples: vec![],
            error,
            parsed: RefCell::default(),
        };
        if report.widest <= MOST_COLUMNS {
            data.samples = data.find_samples();
        }
        data
    }

    pub fn rows(&self) -> usize {
        self.records - usize::from(self.header)
    }

    /// As in the findings, from 1.
    pub fn record(&self, row: usize) -> usize {
        row + usize::from(self.header) + 1
    }

    fn start(&self, record: usize) -> usize {
        match &self.bytes {
            Some(b) => b[record] as usize,
            None => (self.units[record] - self.base) as usize,
        }
    }

    fn fields(&self, record: usize) -> Arc<Vec<Field>> {
        if let Some(f) = self.parsed.borrow().get(&record) {
            return f.clone();
        }
        let fields = Arc::new(self.read(record));
        let mut parsed = self.parsed.borrow_mut();
        if parsed.len() >= PARSED {
            parsed.clear();
        }
        parsed.insert(record, fields.clone());
        fields
    }

    fn read(&self, record: usize) -> Vec<Field> {
        let mut reader = Reader::new(&self.text, self.start(record), self.delimiter);
        let mut fields = Vec::with_capacity(self.columns);
        loop {
            let (field, end) = reader.field();
            fields.push(field);
            if end != End::Delimiter {
                return fields;
            }
        }
    }

    fn field(&self, (row, column): Cell) -> Option<Field> {
        if row >= self.rows() {
            return None;
        }
        self.fields(self.record(row) - 1).get(column).copied()
    }

    /// The value as it is in the file. `None`: the record is too short to have this cell.
    pub fn value(&self, cell: Cell) -> Option<String> {
        self.field(cell).map(|f| f.value(&self.text).into_owned())
    }

    /// What a cell shows, in one line. A long value is cut: there is no room for it anyway.
    pub fn shown(&self, cell: Cell) -> Option<Shown> {
        self.field(cell).map(|f| one_line(&self.head(&f)))
    }

    /// The start of a value.
    fn head(&self, field: &Field) -> String {
        if field.end - field.start <= CELL {
            return field.value(&self.text).into_owned();
        }
        let start = field.start + usize::from(field.quoted);
        let head = &self.text[start..floor(&self.text, field.start + CELL)];
        if field.quoted {
            head.replace("\"\"", "\"") + "…"
        } else {
            head.to_string() + "…"
        }
    }

    /// The name of a column in the header.
    pub fn name(&self, column: usize) -> Option<String> {
        let name = self.names.get(column).filter(|_| self.header)?;
        Some(one_line(name.trim()).text).filter(|n| !n.is_empty())
    }

    /// The title of a column: its name, or its number.
    pub fn title(&self, column: usize) -> String {
        self.name(column).unwrap_or_else(|| (column + 1).to_string())
    }

    /// The widest text of a column that is known.
    pub fn sample(&self, column: usize) -> &str {
        self.samples.get(column).map_or("", |s| s)
    }

    fn find_samples(&self) -> Vec<String> {
        let mut samples = vec![(0, String::new()); self.columns];
        let rows = self.rows();
        for row in (0..rows.min(FIRST)).chain(rows.saturating_sub(LAST).max(FIRST)..rows) {
            for (field, (longest, sample)) in self.read(self.record(row) - 1).iter().zip(&mut samples) {
                // Bytes are not fewer than characters: most of the values need no counting.
                if field.end - field.start <= *longest {
                    continue;
                }
                let text: String = one_line(&self.head(field)).text.chars().take(SAMPLE).collect();
                let length = text.chars().count();
                if length > *longest {
                    (*longest, *sample) = (length, text);
                }
            }
        }
        samples.into_iter().map(|s| s.1).collect()
    }

    /// The cell where a place of the document is. A place in the header is in the first row under it.
    pub fn cell_at(&self, unit: u32) -> Option<Cell> {
        if self.rows() == 0 || self.columns == 0 {
            return None;
        }
        let record = self.units[..self.records].partition_point(|s| *s <= unit).saturating_sub(1);
        let start = self.start(record);
        let wanted = unit.saturating_sub(self.units[record]) as usize;
        let fields = self.fields(record);
        // Behind the last record, or before the first one.
        let end = fields.last().map_or(start, |f| f.end);
        let column = if utf16(&self.text.as_bytes()[start..end]) < wanted {
            0
        } else {
            let (mut at, mut units) = (start, 0);
            let mut column = 0;
            for (i, f) in fields.iter().enumerate() {
                units += utf16(&self.text.as_bytes()[at..f.start]);
                at = f.start;
                if units > wanted {
                    break;
                }
                column = i;
            }
            column
        };
        Some((record.saturating_sub(usize::from(self.header)), column))
    }

    /// Where the value of a cell begins in the document. For a cell that is not there, the end of its record.
    pub fn unit_of(&self, (row, column): Cell) -> Option<u32> {
        if row >= self.rows() {
            return None;
        }
        let record = self.record(row) - 1;
        let fields = self.fields(record);
        let at = match fields.get(column) {
            Some(f) => f.start + usize::from(f.quoted),
            None => fields.last()?.end,
        };
        Some(self.units[record] + utf16(&self.text.as_bytes()[self.start(record)..at]) as u32)
    }

    /// Everything that is needed to change a cell. `None`: there is no such record.
    pub fn target(&self, cell: Cell) -> Option<Target> {
        let (row, column) = cell;
        if row >= self.rows() || column >= self.columns {
            return None;
        }
        let record = self.record(row) - 1;
        let fields = self.fields(record);
        let (start, end) = (self.start(record), fields.last()?.end);
        let unit = |at: usize| self.units[record] + utf16(&self.text.as_bytes()[start..at]) as u32;
        let field = fields.get(column);
        let place = field.map_or(end..end, |f| f.start..f.end);
        // Such a line has five characters.
        let around = (start == 0 && place.start <= 5).then(|| {
            let behind = &self.text[place.end..];
            (self.text[..place.start].to_string(), behind[..floor(behind, 8)].to_string())
        });
        Some(Target {
            cell,
            record: self.units[record]..unit(end),
            at: unit(place.start),
            old: self.text[place].to_string(),
            value: field.map_or(String::new(), |f| f.value(&self.text).into_owned()),
            quoted: field.is_some_and(|f| f.quoted),
            missing: (column + 1).saturating_sub(fields.len()),
            alone: fields.len() == 1 && column == 0,
            delimiter: self.delimiter,
            around,
        })
    }

    /// The text of the cell in the document is `new` now: the same is done here, without reading all of it again.
    pub fn replace(&mut self, target: &Target, new: &str) {
        let record = self.record(target.cell.0) - 1;
        let fields = self.fields(record);
        let Some(at) = fields.get(target.cell.1).map(|f| f.start).or(fields.last().map(|f| f.end)) else { return };
        self.text.replace_range(at..at + target.old.len(), new);
        let (removed, added) = (target.length(), utf16(new.as_bytes()) as u32);
        for unit in &mut Arc::make_mut(&mut self.units)[record + 1..] {
            *unit = *unit - removed + added;
        }
        match &mut self.bytes {
            Some(bytes) => {
                for byte in &mut bytes[record + 1..] {
                    *byte = *byte - target.old.len() as u32 + new.len() as u32;
                }
            }
            None if !new.is_ascii() => self.bytes = Some(byte_starts(&self.text, self.base, &self.units)),
            None => {}
        }
        let mut errors = self.error.take().into_iter().collect();
        shift(&mut errors, target.at, removed, added);
        self.error = errors.pop();
        self.parsed.borrow_mut().clear();
    }

    /// The part of the document that is shown, or a bit more: behind an error there is text, too.
    pub fn text(&self) -> &str {
        &self.text
    }

    /// Cells for the clipboard, tabs between them. `None`: more than `limit` bytes.
    pub fn tsv(&self, rows: RangeInclusive<usize>, columns: RangeInclusive<usize>, limit: usize) -> Option<String> {
        let (first, last) = (*rows.start(), *rows.end());
        if last >= self.rows() {
            return None;
        }
        // The size is known before the work: the records stand one after another.
        if self.start(self.record(last) - 1) - self.start(self.record(first) - 1) > limit {
            return None;
        }
        let mut out = String::new();
        for row in rows {
            if row > first {
                out.push('\n');
            }
            let fields = self.read(self.record(row) - 1);
            for column in columns.clone() {
                if column > *columns.start() {
                    out.push('\t');
                }
                let Some(field) = fields.get(column) else { continue };
                let value = field.value(&self.text);
                // A quote at the start would be taken for that of the clipboard.
                if value.contains(['\t', '\n', '\r']) || value.starts_with('"') {
                    out.push('"');
                    out.push_str(&value.replace('"', "\"\""));
                    out.push('"');
                } else {
                    out.push_str(&value);
                }
            }
            if out.len() > limit {
                return None;
            }
        }
        Some(out)
    }
}

/// UTF-16 offsets of the document, which only grow, as bytes of `text`.
fn byte_starts(text: &str, base: u32, units: &[u32]) -> Vec<u32> {
    let bytes = text.as_bytes();
    let (mut at, mut unit) = (0, base);
    let next = |want: &u32| {
        while unit < *want {
            let first = bytes[at];
            let (length, size) = match first {
                0..=0x7f => (1, 1),
                0x80..=0xdf => (2, 1),
                0xe0..=0xef => (3, 1),
                _ => (4, 2),
            };
            at += length;
            unit += size;
        }
        at as u32
    };
    units.iter().map(next).collect()
}

/// The sign for a character that is not seen or would break the line.
fn sign(c: char) -> Option<(char, Sign)> {
    match c {
        '\n' | '\r' | '\u{2028}' | '\u{2029}' => Some(('⏎', Sign::Space)),
        '\t' => Some(('⇥', Sign::Space)),
        '\0'..='\u{1f}' => Some((char::from_u32(0x2400 + c as u32)?, Sign::Bad)),
        '\u{7f}' => Some(('␡', Sign::Bad)),
        '\u{80}'..='\u{9f}' | '\u{fffd}' => Some(('\u{fffd}', Sign::Bad)),
        _ => None,
    }
}

fn with_signs(value: &str, is_kept: impl Fn(char) -> bool) -> Shown {
    let mut shown = Shown { text: String::with_capacity(value.len()), signs: vec![] };
    let mut units = 0;
    let mut chars = value.chars().peekable();
    while let Some(c) = chars.next() {
        let c = match sign(c).filter(|_| !is_kept(c)) {
            Some((s, kind)) => {
                // CRLF is one break.
                if c == '\r' {
                    chars.next_if_eq(&'\n');
                }
                shown.signs.push((units, kind));
                s
            }
            None => c,
        };
        units += c.len_utf16();
        shown.text.push(c);
    }
    shown
}

pub fn one_line(value: &str) -> Shown {
    with_signs(value, |_| false)
}

/// A whole value: with its line breaks and tabs, but without characters that cannot be read.
pub fn whole(value: &str) -> Shown {
    with_signs(value, |c| matches!(c, '\n' | '\r' | '\t' | '\u{2028}' | '\u{2029}'))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::check::check;
    use crate::delimiter::detect;

    fn part(text: &str, start: usize, header: bool) -> Data {
        let d = detect(&text[start..], false);
        let report = check(text, start..text.len(), d, header, &mut |_| true).unwrap();
        Data::new(text.to_string(), start, &report)
    }

    fn data(text: &str) -> Data {
        part(text, 0, true)
    }

    fn row(d: &Data, row: usize) -> Vec<Option<String>> {
        (0..d.columns).map(|c| d.value((row, c))).collect()
    }

    fn texts(row: &[&str]) -> Vec<Option<String>> {
        row.iter().map(|t| Some(t.to_string())).collect()
    }

    #[test]
    fn values_are_those_of_the_file() {
        let d = data("id;code;long;date\r\nИванов;007;12345678901234567890; 01.02 \r\n\"a\"\"b\";\"x;y\";\"\";😀\r\n");
        assert_eq!((d.rows(), d.columns, d.header), (2, 4, true));
        assert_eq!(row(&d, 0), texts(&["Иванов", "007", "12345678901234567890", " 01.02 "]));
        assert_eq!(row(&d, 1), texts(&["a\"b", "x;y", "", "😀"]));
        assert_eq!((d.title(1), d.record(0)), ("code".to_string(), 2));
        assert_eq!(d.value((2, 0)), None);
    }

    #[test]
    fn short_records_have_no_last_cells() {
        let d = data("a,b\n1,\n2\n3,4,5\n");
        assert_eq!((d.rows(), d.columns), (3, 3));
        assert_eq!(row(&d, 0), [Some("1".into()), Some(String::new()), None]);
        assert_eq!(row(&d, 1), [Some("2".into()), None, None]);
        assert_eq!((d.title(2), d.name(2)), ("3".to_string(), None));
    }

    #[test]
    fn the_line_of_excel_is_not_a_row() {
        let d = data("sep=;\na;b\n1;2\n");
        assert_eq!((d.rows(), d.title(0), row(&d, 0)), (1, "a".to_string(), texts(&["1", "2"])));
        let d = part("sep=;\na;b\n1;2\n", 0, false);
        assert_eq!((d.rows(), d.title(0), row(&d, 0)), (2, "1".to_string(), texts(&["a", "b"])));
        assert_eq!(d.cell_at(0), Some((0, 0)));
    }

    #[test]
    fn little_or_nothing_to_show() {
        let d = data("");
        assert_eq!((d.rows(), d.columns, d.cell_at(0)), (0, 0, None));
        let d = data("a,b\n");
        assert_eq!((d.rows(), d.columns, d.title(1), d.cell_at(1)), (0, 2, "b".to_string(), None));
        let d = data("a\n\nb\n");
        assert_eq!((d.rows(), row(&d, 0), row(&d, 1)), (2, texts(&[""]), texts(&["b"])));
    }

    #[test]
    fn the_table_ends_before_an_error() {
        let d = data("a,b\n1,2\n3,4\n5,6\n\"7,8,9\n1,2\n");
        assert_eq!((d.rows(), d.columns), (3, 2));
        assert_eq!(d.error.as_ref().map(|e| (e.record, e.at)), Some((5, 16)));
        assert_eq!(d.cell_at(20), Some((2, 0)), "the last one that is shown");
        let d = data("\"a\"x,b\n1,2\n");
        assert_eq!((d.rows(), d.columns, d.header), (0, 0, false));
    }

    #[test]
    fn places_of_the_text_and_cells() {
        let text = "имя;b\n😀;\"2;я\";\n3\n";
        let d = data(text);
        let unit = |s: &str| text[..text.find(s).unwrap()].encode_utf16().count() as u32;
        assert_eq!(
            [(0, 0), (0, 1), (0, 2), (1, 0)].map(|c| d.unit_of(c).unwrap()),
            [unit("😀"), unit("2;я"), unit("\n3"), unit("3\n")]
        );
        assert_eq!(d.unit_of((1, 2)), Some(unit("3\n") + 1), "no such cell: the end of the record");
        for cell in [(0, 0), (0, 1), (0, 2), (1, 0)] {
            assert_eq!(d.cell_at(d.unit_of(cell).unwrap()), Some(cell));
        }
        assert_eq!(d.cell_at(unit("я\"") + 1), Some((0, 1)));
        assert_eq!(d.cell_at(unit("b\n")), Some((0, 1)), "the column of the header");
        assert_eq!(d.cell_at(unit("3\n") + 2), Some((1, 0)), "the end of the file");
    }

    #[test]
    fn a_part_of_a_document() {
        for before in ["note\n", "Письмо 😀\n"] {
            let text = before.to_string() + "a;b\nя;2\n";
            let d = part(&text, before.len(), true);
            let base = before.encode_utf16().count() as u32;
            assert_eq!((row(&d, 0), d.unit_of((0, 1))), (texts(&["я", "2"]), Some(base + 6)));
            assert_eq!(d.cell_at(base + 6), Some((0, 1)));
            assert_eq!(d.cell_at(0), Some((0, 0)), "before the part");
        }
    }

    #[test]
    fn signs() {
        let s = one_line("a\r\nb\tc\0\u{fffd}😀\n");
        assert_eq!(s.text, "a⏎b⇥c␀\u{fffd}😀⏎");
        assert_eq!(s.signs, [(1, Sign::Space), (3, Sign::Space), (5, Sign::Bad), (6, Sign::Bad), (9, Sign::Space)]);
        assert_eq!(whole("a\r\nb\tc\u{1}").text, "a\r\nb\tc␁");
    }

    #[test]
    fn a_long_value_is_cut_in_its_cell_only() {
        let long = "я\"\"".repeat(5000);
        let d = data(&format!("a\n\"{long}\"\n{long}\n"));
        assert!(d.shown((0, 0)).unwrap().text.starts_with("я\"я\""));
        assert!(d.shown((0, 0)).unwrap().text.ends_with('…') && d.shown((1, 0)).unwrap().text.ends_with('…'));
        assert!(d.shown((0, 0)).unwrap().text.len() < 2000);
        assert_eq!(d.value((0, 0)).unwrap().chars().count(), 10_000);
        assert_eq!(d.sample(0).chars().count(), SAMPLE);
    }

    #[test]
    fn samples_are_the_longest_values() {
        let d = data("name,b\n1,\"\"\n123,яяя\n12,\n");
        assert_eq!((d.sample(0), d.sample(1)), ("123", "яяя"));
        let d = data(&("a\n".to_string() + &"1\n".repeat(1000) + "last\n"));
        assert_eq!(d.sample(0), "last");
    }

    #[test]
    fn the_clipboard() {
        let d = data("a,b,c\n1,\"x\ty\",3\n4\n\"7\n8\",\"\"\"q\"\"\",\"in\"\"side\"\n");
        assert_eq!(d.tsv(0..=2, 0..=2, 1000).unwrap(), "1\t\"x\ty\"\t3\n4\t\t\n\"7\n8\"\t\"\"\"q\"\"\"\tin\"side");
        assert_eq!(d.tsv(0..=1, 1..=1, 1000).unwrap(), "\"x\ty\"\n");
        assert_eq!(d.tsv(0..=2, 0..=2, 5), None);
        assert_eq!(d.tsv(0..=3, 0..=0, 1000), None);
    }

    /// Every cell of every small text is found again by its place, whatever the text is.
    #[test]
    fn any_text_is_shown() {
        let letters = ['a', ',', '"', '\n', '\r', 'я', '😀'];
        for length in 0..=5u32 {
            for mut n in 0..letters.len().pow(length) {
                let mut text = String::new();
                for _ in 0..length {
                    text.push(letters[n % letters.len()]);
                    n /= letters.len();
                }
                for header in [true, false] {
                    let d = part(&text, 0, header);
                    for r in 0..d.rows() {
                        for c in 0..d.columns {
                            let unit = d.unit_of((r, c)).unwrap();
                            if d.value((r, c)).is_some() {
                                assert_eq!(d.cell_at(unit), Some((r, c)), "{text:?}");
                            }
                        }
                    }
                    for unit in 0..=text.encode_utf16().count() as u32 {
                        assert!(d.cell_at(unit).is_none_or(|(r, c)| r < d.rows() && c < d.columns), "{text:?}");
                    }
                }
            }
        }
    }

    /// `cargo test --release -- --ignored --nocapture speed_of_tables`
    #[test]
    #[ignore]
    fn speed_of_tables() {
        for line in ["1024,name,\"quoted, text\",3.14159,2026-12-29,a,b,c,d,e\n", "1,2\n", "Иванов;Петров;Сидоров\n"]
        {
            let text = line.repeat(50_000_000 / line.len());
            let report = check(&text, 0..text.len(), detect(&text, false), true, &mut |_| true).unwrap();
            let start = std::time::Instant::now();
            let d = Data::new(text, 0, &report);
            println!("{} rows, {:?}", d.rows(), start.elapsed());
        }
    }
}
