//! Checks a whole CSV text: errors, warnings, a summary, and where every record starts.
//!
//! The reader works with bytes. The report is for znotes: its offsets are UTF-16 units of the document.

use crate::delimiter::floor;
use crate::parse::{sep_line, Break, Delimiter, End, Field, Flaw, Reader};
use std::collections::HashMap;
use std::ops::Range;
use std::sync::Arc;

/// Findings that are kept and shown. All of them are counted.
pub const SHOWN: usize = 1000;
/// How often `tick` is called, in bytes.
const STEP: usize = 1 << 20;
/// The longest underlined piece, in bytes. A record can have the whole file in it.
const LONGEST_MARK: usize = 4096;
/// Bytes of a name of a column that are kept, and names that are looked at: a file can be one endless line.
const NAME: usize = 120;
const NAMES: usize = 16_384;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Kind {
    Unclosed,
    AfterQuote,
    /// `usual`: how many fields most records have.
    Fields {
        found: u32,
        usual: u32,
    },
    Quote,
    SpaceBeforeQuote,
    Blank,
    Breaks {
        found: Break,
        usual: Break,
    },
    NoName,
    /// `first`: the column that has this name already.
    SameName {
        name: String,
        first: u32,
    },
}

impl Kind {
    /// The rest are warnings.
    pub fn is_error(&self) -> bool {
        matches!(self, Kind::Unclosed | Kind::AfterQuote)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Finding {
    pub kind: Kind,
    /// Where the cursor goes, in UTF-16 units.
    pub at: u32,
    /// What is underlined: start and end. Empty: there is no text to underline.
    pub mark: (u32, u32),
    /// Of the file, from 1. Breaks inside quotes count, too.
    pub line: u32,
    /// Of the checked text, from 1. The header is a record, the line `sep=X` is not.
    pub record: u32,
    pub column: u32,
}

impl Finding {
    /// Is the cursor in it?
    pub fn has(&self, cursor: u32) -> bool {
        // An empty line ends where the next one begins, and the cursor there is in the next one.
        let is_at_end = cursor == self.mark.1 && self.kind != Kind::Blank;
        self.at == cursor || (self.mark.0..self.mark.1).contains(&cursor) || is_at_end
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Report {
    /// `None`: one column.
    pub delimiter: Option<Delimiter>,
    pub records: u32,
    /// Fields of most records.
    pub columns: u32,
    /// Fields of the longest record before the first error.
    pub widest: u32,
    /// The first record is names of columns.
    pub header: bool,
    /// Breaks between records and how many of each, the most frequent first. The last break of the text counts only when
    /// there is no other.
    pub breaks: Vec<(Break, u32)>,
    pub errors: u32,
    pub warnings: u32,
    /// By their places, no more than `SHOWN`. Errors are not pushed out by warnings.
    pub findings: Vec<Finding>,
    /// Where the first record is or would be: behind the line `sep=X`. UTF-16, as all below.
    pub first: u32,
    /// Where records start.
    pub starts: Arc<Vec<u32>>,
    /// Fields of the first record, and where it ends.
    pub names: Vec<String>,
    pub names_end: u32,
}

/// A finding with offsets in bytes of the checked part.
struct Found {
    kind: Kind,
    at: usize,
    mark: Range<usize>,
    record: usize,
    column: u32,
}

/// The first findings of one kind, and the number of all.
#[derive(Default)]
struct List {
    first: Vec<Found>,
    all: u32,
}

impl List {
    fn add(&mut self, found: impl FnOnce() -> Found) {
        self.all += 1;
        if self.first.len() < SHOWN {
            self.first.push(found());
        }
    }
}

/// Checks `part` of `whole`. `header`: the first record is names of columns. `tick` gets the bytes that are done from time to
/// time; its `false` ends the work, and there is no report.
pub fn check(
    whole: &str,
    part: Range<usize>,
    delimiter: Option<Delimiter>,
    header: bool,
    tick: &mut dyn FnMut(usize) -> bool,
) -> Option<Report> {
    let text = &whole[part.clone()];
    let first = sep_line(text).map_or(0, |l| l.end);
    let mut reader = Reader::new(text, first, delimiter);
    let (mut errors, mut quotes, mut blanks) = (List::default(), List::default(), List::default());
    let mut starts: Vec<u32> = Vec::new();
    let mut sizes = Sizes::default();
    let (mut names, mut names_end): (Vec<Field>, _) = (Vec::new(), 0);
    let mut breaks: Breaks = [(0, None); 3];
    let mut last_break = None;
    // The last record that is not empty.
    let mut last_full = 0;
    let mut widest = 0;
    let mut next_tick = STEP;
    let mut is_unclosed = false;
    while !reader.is_done() {
        let (start, record) = (reader.at, starts.len() + 1);
        starts.push(start as u32);
        let mut column = 1;
        let (last, end) = loop {
            let (field, end) = reader.field();
            if record == 1 {
                names_end = field.end;
                if names.len() < NAMES {
                    names.push(field);
                }
            }
            if let Some(flaw) = field.flaw {
                let list =
                    if matches!(flaw, Flaw::Unclosed(_) | Flaw::AfterQuote(_)) { &mut errors } else { &mut quotes };
                list.add(|| broken_field(text, &field, flaw, record, column));
                is_unclosed = matches!(flaw, Flaw::Unclosed(_));
            }
            if end != End::Delimiter {
                break (field, end);
            }
            column += 1;
        };
        if errors.all == 0 {
            widest = widest.max(column);
        }
        if column == 1 && last.is_empty() {
            let mark = last.end..reader.at;
            blanks.add(|| Found { kind: Kind::Blank, at: start, mark, record, column });
        } else {
            last_full = record;
            // What the open quote has swallowed says nothing about the number of fields.
            if !is_unclosed {
                sizes.add(column);
            }
        }
        // A break is between records when another record comes after it.
        if let Some((b, place)) = last_break.take() {
            count_break(&mut breaks, b, place);
        }
        if let End::Break(b) = end {
            last_break = Some((b, (last.start, last.end, record, column)));
        }
        if reader.at >= next_tick {
            next_tick = reader.at + STEP;
            if !tick(reader.at) {
                return None;
            }
        }
    }
    if let Some((b, place)) = last_break.filter(|_| breaks.iter().all(|b| b.0 == 0)) {
        count_break(&mut breaks, b, place);
    }

    let (usual, all_odd) = sizes.usual().unwrap_or((names.len() as u32, 0));
    let mut warnings = vec![quotes];
    let mut records = starts.len();
    if usual > 1 {
        // Empty lines at the end of a file are harmless.
        blanks.all -= (records - last_full) as u32;
        blanks.first.retain(|f| f.record < last_full);
        records = last_full;
        warnings.push(blanks);
    }
    warnings.push(List { first: odd_records(text, &starts, delimiter, usual, all_odd), all: all_odd });
    warnings.extend(odd_break(&breaks));
    if header && !(names.len() == 1 && names[0].is_empty() && usual > 1) {
        warnings.push(bad_names(text, &names));
    }

    let mut findings = errors.first;
    let room = SHOWN - findings.len();
    let count = warnings.iter().map(|l| l.all).sum();
    let mut found: Vec<Found> = warnings.into_iter().flat_map(|l| l.first).collect();
    found.sort_by_key(|f| f.at);
    findings.extend(found.into_iter().take(room));
    findings.sort_by_key(|f| f.at);

    let mut breaks: Vec<_> = Break::ALL.into_iter().zip(breaks).map(|(b, (n, _))| (b, n)).filter(|b| b.1 > 0).collect();
    breaks.sort_by_key(|b| std::cmp::Reverse(b.1));
    let mut units = Units::new(whole);
    let findings = place(whole, part.start, findings);
    let names_end = utf16(&whole.as_bytes()[..part.start + names_end]) as u32;
    let first = units.at(part.start + first);
    for s in &mut starts {
        *s = units.at(part.start + *s as usize);
    }
    let name = |f: &Field| {
        let name = f.value(text);
        name[..floor(&name, NAME)].to_string()
    };
    Some(Report {
        delimiter,
        records: records as u32,
        columns: usual,
        widest,
        header,
        breaks,
        errors: errors.all,
        warnings: count,
        findings,
        first,
        starts: Arc::new(starts),
        names: names.iter().map(name).collect(),
        names_end,
    })
}

/// How many records have how many fields.
#[derive(Default)]
struct Sizes {
    counts: HashMap<u32, u32>,
    /// The same number in a row, not in `counts` yet: millions of records are usually equal.
    run: (u32, u32),
    first: Option<u32>,
}

impl Sizes {
    fn add(&mut self, size: u32) {
        self.first.get_or_insert(size);
        if self.run.0 != size {
            self.end_run();
            self.run.0 = size;
        }
        self.run.1 += 1;
    }

    fn end_run(&mut self) {
        let (size, n) = std::mem::take(&mut self.run);
        if n > 0 {
            *self.counts.entry(size).or_default() += n;
        }
    }

    /// The most frequent number of fields, that of the first record if several are; and how many records have another one.
    fn usual(mut self) -> Option<(u32, u32)> {
        self.end_run();
        let most = *self.counts.values().max()?;
        let mut common = self.counts.iter().filter(|c| *c.1 == most).map(|c| *c.0);
        let usual = match (common.next(), common.next()) {
            (Some(one), None) => one,
            _ => self.first?,
        };
        Some((usual, self.counts.iter().filter(|c| *c.0 != usual).map(|c| c.1).sum()))
    }
}

/// Where the first break of a kind is: start of the field before it, the break itself, record, column.
type BreakPlace = (usize, usize, usize, u32);
/// Of every kind: how many, and the first one.
type Breaks = [(u32, Option<BreakPlace>); 3];

fn count_break(breaks: &mut Breaks, kind: Break, place: BreakPlace) {
    let b = &mut breaks[kind as usize];
    b.0 += 1;
    b.1.get_or_insert(place);
}

fn broken_field(text: &str, field: &Field, flaw: Flaw, record: usize, column: u32) -> Found {
    let (kind, at, mark) = match flaw {
        Flaw::Unclosed(at) => {
            let line = text[at..].find(['\n', '\r']).map_or(text.len(), |n| at + n);
            (Kind::Unclosed, at, at..line)
        }
        Flaw::AfterQuote(at) => (Kind::AfterQuote, at, at..field.end),
        Flaw::Quote(at) => (Kind::Quote, at, field.start..field.end),
        Flaw::SpaceBeforeQuote(at) => (Kind::SpaceBeforeQuote, field.start, field.start..at + 1),
    };
    Found { kind, at, mark, record, column }
}

/// The first records with another number of fields. Only they are read again: usually there are none.
fn odd_records(text: &str, starts: &[u32], delimiter: Option<Delimiter>, usual: u32, all: u32) -> Vec<Found> {
    let mut odd = Vec::new();
    let wanted = (all as usize).min(SHOWN);
    for (i, start) in starts.iter().enumerate() {
        if odd.len() == wanted {
            break;
        }
        let start = *start as usize;
        let mut reader = Reader::new(text, start, delimiter);
        // `extra`: the first field too many.
        let (mut found, mut extra) = (0, None);
        let last = loop {
            let (field, end) = reader.field();
            found += 1;
            if found == usual + 1 {
                extra = Some(field.start);
            }
            if end != End::Delimiter {
                break field;
            }
        };
        let is_blank = found == 1 && last.is_empty();
        if found == usual || is_blank || matches!(last.flaw, Some(Flaw::Unclosed(_))) {
            continue;
        }
        let kind = Kind::Fields { found, usual };
        odd.push(match extra {
            // With the delimiter before it: the field may be empty.
            Some(at) => Found { kind, at, mark: at - 1..last.end, record: i + 1, column: usual + 1 },
            None => Found { kind, at: last.start, mark: start..last.end, record: i + 1, column: found },
        });
    }
    odd
}

/// Breaks between records are not all the same: one warning, on the first break of the rarest kind.
fn odd_break(breaks: &Breaks) -> Option<List> {
    let mut kinds: Vec<_> =
        Break::ALL.into_iter().zip(breaks).filter_map(|(kind, (n, first))| Some((kind, *n, (*first)?))).collect();
    if kinds.len() < 2 {
        return None;
    }
    kinds.sort_by_key(|k| k.2 .1);
    let (least, most) = (kinds.iter().map(|k| k.1).min()?, kinds.iter().map(|k| k.1).max()?);
    let usual = kinds.iter().find(|k| k.1 == most)?.0;
    let odd = kinds.iter().find(|k| k.1 == least && k.0 != usual)?;
    let (found, (field, at, record, column)) = (odd.0, odd.2);
    // The underline of a break itself is not seen: the field before it is underlined.
    let first = vec![Found { kind: Kind::Breaks { found, usual }, at, mark: field..at, record, column }];
    Some(List { first, all: 1 })
}

fn bad_names(text: &str, names: &[Field]) -> List {
    let (mut list, mut seen) = (List::default(), HashMap::new());
    for (field, column) in names.iter().zip(1..) {
        if matches!(field.flaw, Some(Flaw::Unclosed(_))) {
            continue;
        }
        let name = field.value(text);
        let found = |kind| Found { kind, at: field.start, mark: field.start..field.end, record: 1, column };
        if name.trim().is_empty() {
            list.add(|| {
                // An empty field is seen by the delimiter next to it.
                let next = text[field.end..].starts_with(|c| !matches!(c, '\n' | '\r'));
                let mark = match field.is_empty() {
                    false => field.start..field.end,
                    true if next => field.end..field.end + 1,
                    true => field.start.saturating_sub(usize::from(column > 1))..field.end,
                };
                Found { mark, ..found(Kind::NoName) }
            });
            continue;
        }
        match seen.get(&name) {
            Some(first) => {
                let name = name[..floor(&name, NAME)].to_string();
                list.add(|| found(Kind::SameName { name, first: *first }));
            }
            None => {
                seen.insert(name, column);
            }
        }
    }
    list
}

/// Turns byte offsets, which only grow, into UTF-16 offsets.
struct Units<'a> {
    text: &'a str,
    byte: usize,
    unit: usize,
}

impl<'a> Units<'a> {
    fn new(text: &'a str) -> Self {
        Units { text, byte: 0, unit: 0 }
    }

    fn at(&mut self, byte: usize) -> u32 {
        self.unit += utf16(&self.text.as_bytes()[self.byte..byte]);
        self.byte = byte;
        self.unit as u32
    }
}

/// Length in UTF-16 units: every character has one byte that is not a continuation, those of four bytes take two units.
pub fn utf16(bytes: &[u8]) -> usize {
    // In pieces, so that the sums fit into a byte and the compiler can work on many bytes at once.
    bytes
        .chunks(127)
        .map(|c| {
            c.iter().map(|b| u8::from(b & 0xc0 != 0x80) + u8::from(*b >= 0xf0)).fold(0u8, u8::wrapping_add) as usize
        })
        .sum()
}

/// Lines and UTF-16 offsets of the findings, in one walk over the text.
fn place(whole: &str, before: usize, found: Vec<Found>) -> Vec<Finding> {
    let bytes = whole.as_bytes();
    let (mut units, mut line, mut counted) = (Units::new(whole), 1, 0);
    let mut out = Vec::with_capacity(found.len());
    for f in found {
        let at = before + f.at;
        for i in counted..at {
            // CRLF is counted at its end.
            line += u32::from(bytes[i] == b'\n' || bytes[i] == b'\r' && bytes.get(i + 1) != Some(&b'\n'));
        }
        counted = counted.max(at);
        // The mark is around the place: near, so it is measured from there.
        let mark = before + f.mark.start..before + f.mark.end;
        let start = if at > mark.start + LONGEST_MARK / 2 { at } else { mark.start };
        let end = floor(whole, mark.end.min(start + LONGEST_MARK)).max(start);
        let unit = units.at(at);
        let from = |byte: usize| match byte < at {
            true => unit - utf16(&bytes[byte..at]) as u32,
            false => unit + utf16(&bytes[at..byte]) as u32,
        };
        let mark = (from(start), from(end));
        out.push(Finding { kind: f.kind, at: unit, mark, line, record: f.record as u32, column: f.column });
    }
    out
}

/// After an edit: findings before it stay, those behind it move, those it touches are gone.
pub fn shift(findings: &mut Vec<Finding>, start: u32, removed: u32, added: u32) {
    let end = start + removed;
    findings.retain_mut(|f| {
        let (first, last) = (f.at.min(f.mark.0), f.at.max(f.mark.1));
        if last < start {
            return true;
        }
        let is_behind = first > end;
        if is_behind {
            for at in [&mut f.at, &mut f.mark.0, &mut f.mark.1] {
                *at = *at - removed + added;
            }
        }
        is_behind
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::delimiter::detect;

    fn report(text: &str) -> Report {
        check(text, 0..text.len(), detect(text, false), true, &mut |_| true).unwrap()
    }

    /// Kind, line, record and column of every finding.
    fn found(text: &str) -> Vec<(Kind, u32, u32, u32)> {
        let r = report(text);
        assert_eq!(r.findings.len() as u32, r.errors + r.warnings);
        r.findings.into_iter().map(|f| (f.kind, f.line, f.record, f.column)).collect()
    }

    /// Texts under the marks.
    fn marked(text: &str) -> Vec<&str> {
        assert!(text.is_ascii());
        report(text).findings.iter().map(|f| &text[f.mark.0 as usize..f.mark.1 as usize]).collect()
    }

    fn same(name: &str, first: u32) -> Kind {
        Kind::SameName { name: name.into(), first }
    }

    #[test]
    fn good_files_have_no_findings() {
        for text in [
            "",
            "Иванов;1,5\nПетров;2,5\n",
            "sep=|\na,b|c\n",
            "a,b\r\n\"c\nd\",e\r\n",
            "a;b\nc;d",
            "a,b\n1,2\n\n\n",
            "a\nb\n\nc\n",
            "a,b\r1,2\r",
            // The last break is not between records.
            "a,b\r\n1,2\n",
        ] {
            assert_eq!(found(text), [], "{text:?}");
        }
    }

    #[test]
    fn the_summary() {
        let r = report("a;b\nc;d");
        assert_eq!(
            (r.delimiter, r.records, r.columns, &*r.breaks),
            (Some(Delimiter::Semicolon), 2, 2, &[(Break::Lf, 1)][..])
        );
        let r = report("sep=|\r\na,b|c\r\n");
        assert_eq!((r.records, r.columns, &*r.breaks), (1, 2, &[(Break::CrLf, 1)][..]));
        assert_eq!((&*r.names, r.names_end, &**r.starts), (&["a,b".to_string(), "c".into()][..], 12, &[7][..]));
        let r = report("a,b\n1,2\n\n\n");
        assert_eq!((r.records, r.columns), (2, 2));
        let r = report("");
        assert_eq!((r.records, r.columns, r.breaks.len()), (0, 0, 0));
        assert_eq!(report("a,b\n1,2,3\n4\n").widest, 3);
        assert_eq!(report("a,b\n1,2,3\n\"x\"y,5,6,7,8\n1,2,3,4,5\n").widest, 3, "an error comes first");
        assert_eq!(report("a\nb\n\n").records, 3, "an empty value of the only column");
    }

    #[test]
    fn another_number_of_fields() {
        let text = "a,b,c\n1,\"2\n2\",3\n4,5\n";
        assert_eq!(found(text), [(Kind::Fields { found: 2, usual: 3 }, 4, 3, 2)]);
        assert_eq!(marked(text), ["4,5"]);
        let text = "a,b\n1,2\n1,2,\n";
        assert_eq!(found(text), [(Kind::Fields { found: 3, usual: 2 }, 3, 3, 3)]);
        assert_eq!(marked(text), [","]);
        // As often as each other: the first record is right.
        assert_eq!(found("a,b\n1,2,3\n"), [(Kind::Fields { found: 3, usual: 2 }, 2, 2, 3)]);
    }

    #[test]
    fn breaks_between_records() {
        let odd = |found, usual| Kind::Breaks { found, usual };
        let text = "a,b\r\nc,d\ne,f\r\ng,h";
        assert_eq!(found(text), [(odd(Break::Lf, Break::CrLf), 2, 2, 2)]);
        assert_eq!((report(text).findings[0].at, marked(text)), (8, vec!["d"]));
        // Equally often: the first other one.
        assert_eq!(found("a,b\nc,d\r\ne,f")[0].0, odd(Break::CrLf, Break::Lf));
        assert_eq!(found("a,b\nc,d\r\ne,f\r\ng,h"), [(odd(Break::Lf, Break::CrLf), 1, 1, 2)]);
        assert_eq!(report("a,b\r\nc,d\ne,f\r\ng,h").breaks, [(Break::CrLf, 2), (Break::Lf, 1)]);
    }

    #[test]
    fn empty_lines() {
        assert_eq!(found("a,b\n\nc,d\n\n"), [(Kind::Blank, 2, 2, 1)]);
        assert_eq!(found("\na,b\nc,d\n"), [(Kind::Blank, 1, 1, 1)]);
        assert_eq!(report("a,b\n\n\nc,d\n\n").records, 4);
        // The cursor before `c` is not in the empty line.
        let f = &report("a,b\r\n\r\nc,d\r\n").findings[0];
        assert_eq!([4, 5, 7].map(|cursor| f.has(cursor)), [false, true, false]);
    }

    #[test]
    fn quotes() {
        assert_eq!(found("a, \"b\""), [(Kind::SpaceBeforeQuote, 1, 1, 2)]);
        assert_eq!(marked("a, \"b\""), [" \""]);
        assert_eq!(found("a,5\" x\n"), [(Kind::Quote, 1, 1, 2)]);
        assert_eq!(found("\"a\"x,b"), [(Kind::AfterQuote, 1, 1, 1)]);
        assert_eq!(marked("\"a\"x,b"), ["x"]);
        let text = "a,b\n1,\"2\n3,4\n5,6\n";
        assert_eq!(found(text), [(Kind::Unclosed, 2, 2, 2)]);
        assert_eq!((report(text).findings[0].at, marked(text)), (6, vec!["\"2"]));
        assert_eq!((report(text).errors, report(text).warnings), (1, 0));
    }

    #[test]
    fn names_of_columns() {
        assert_eq!(found("id,,id"), [(Kind::NoName, 1, 1, 2), (same("id", 1), 1, 1, 3)]);
        assert_eq!(marked("id,,id"), [",", "id"]);
        assert_eq!(marked("id,\n1,2\n"), [","]);
        assert_eq!(marked("id,\"\"\n1,2\n"), ["\"\""]);
        let text = "id,,id";
        let r = check(text, 0..6, Some(Delimiter::Comma), false, &mut |_| true).unwrap();
        assert_eq!((r.warnings, r.names.len()), (0, 3));
    }

    #[test]
    fn a_part_of_a_text() {
        let text = "Привет 😀\r\nmore\nя;b\n1;2;3\nend";
        let part = text.find('я').unwrap()..text.find("\nend").unwrap();
        let r = check(text, part, Some(Delimiter::Semicolon), true, &mut |_| true).unwrap();
        let f = &r.findings[0];
        assert_eq!((f.line, f.record, f.column), (4, 2, 3));
        let unit = |s: &str| text[..text.find(s).unwrap()].encode_utf16().count() as u32;
        assert_eq!((f.at, f.mark), (unit("3\nend"), (unit(";3"), unit("\nend"))));
        assert_eq!(*r.starts, [unit("я;"), unit("1;2")]);
        assert_eq!(r.names_end, unit("\n1;"));
    }

    #[test]
    fn findings_are_counted_and_the_first_are_shown() {
        // The error is behind thousands of warnings.
        let text = "a,b\n".to_string() + &"1,2\n".repeat(5000) + &"1,2,3\n".repeat(3000) + "\"x\"y,1\n";
        let r = report(&text);
        assert_eq!((r.errors, r.warnings, r.findings.len()), (1, 3000, SHOWN));
        assert_eq!(r.findings.last().unwrap().kind, Kind::AfterQuote);
        assert_eq!(r.findings[0].line, 5002);
        assert!(r.findings.is_sorted_by_key(|f| f.at));
    }

    #[test]
    fn a_long_record_is_not_underlined_whole() {
        let text = "a,b\n1,2\n".to_string() + &"ё".repeat(5000) + "\n1,2\n";
        let f = &report(&text).findings[0];
        assert!(f.mark.1 - f.mark.0 <= LONGEST_MARK as u32 / 2);
        assert_eq!(f.at, f.mark.0);
    }

    #[test]
    fn the_work_can_be_stopped() {
        let text = "a,b\n".repeat(STEP);
        let mut calls = 0;
        let r = check(&text, 0..text.len(), Some(Delimiter::Comma), true, &mut |_| {
            calls += 1;
            calls < 3
        });
        assert_eq!((r, calls), (None, 3));
    }

    #[test]
    fn any_text_is_read() {
        // All texts of up to 7 characters that mean something to CSV.
        let letters = ['a', ',', '"', '\n', '\r', ' ', '😀'];
        for length in 0..=6u32 {
            for mut n in 0..letters.len().pow(length) {
                let mut text = String::new();
                for _ in 0..length {
                    text.push(letters[n % letters.len()]);
                    n /= letters.len();
                }
                let r = report(&text);
                let end = text.encode_utf16().count() as u32;
                assert_eq!(r.findings.len() as u32, r.errors + r.warnings, "{text:?}");
                assert!(r.findings.iter().all(|f| f.mark.0 <= f.mark.1 && f.mark.1 <= end && f.has(f.at)), "{text:?}");
                assert!(r.starts.is_sorted() && r.starts.iter().all(|s| *s < end), "{text:?}");
            }
        }
    }

    #[test]
    fn edits_move_findings() {
        let text = "a,b\n1\n1,2\n3\n1,2\n";
        let old = report(text).findings;
        assert_eq!(old.iter().map(|f| f.at).collect::<Vec<_>>(), [4, 10]);
        let after = |start, removed, added| {
            let mut f = old.clone();
            shift(&mut f, start, removed, added);
            f.iter().map(|f| f.at).collect::<Vec<_>>()
        };
        assert_eq!(after(0, 0, 3), [7, 13]);
        assert_eq!(after(5, 0, 2), [12], "typed at the end of the first one");
        assert_eq!(after(7, 1, 0), [4, 9]);
        assert_eq!(after(12, 1, 0), [4, 10]);
        assert_eq!(after(0, 19, 0), []);
    }

    #[test]
    fn utf16_lengths() {
        for text in ["", "abc", "Привет", "a😀я€", &"я😀".repeat(500)] {
            assert_eq!(utf16(text.as_bytes()), text.encode_utf16().count());
        }
    }

    /// `cargo test --release -- --ignored --nocapture speed`
    #[test]
    #[ignore]
    fn speed() {
        let line = "1024,name of a thing,\"quoted, text\",3.14159,2026-12-29,aaaaaaa,bbbbbbb,ccccccc,ddddd,eeeee\n";
        for (name, line) in [("10 columns", line), ("2 columns", "1,2\n"), ("cyrillic", "Иванов;Петров;Сидоров\n")]
        {
            let text = line.repeat(50_000_000 / line.len());
            let start = std::time::Instant::now();
            let r = report(&text);
            println!("{name}: {} records, {:?}", r.records, start.elapsed());
        }
    }
}
