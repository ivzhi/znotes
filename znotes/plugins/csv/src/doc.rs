//! What is known about the text of a tab, and what is said about it.

use crate::check::{shift, Finding, Kind, Report};
use crate::parse::{Break, Delimiter};
use crate::strings::{self, Text};
use std::sync::Arc;
use znotes_plugin::sys::{ZN_COLOR_HIGHLIGHT, ZN_COLOR_WARNING, ZN_STYLE_UNDERLINE};
use znotes_plugin::*;

/// Between texts in the status bar.
const SEPARATOR: &str = " · ";
/// Characters of a name of a column in the status bar.
const NAME: usize = 40;

/// What the user has chosen for a tab. The session keeps it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Choice {
    /// `None`: it is found in the text.
    pub delimiter: Option<Delimiter>,
    pub header: bool,
}

impl Default for Choice {
    fn default() -> Self {
        Choice { delimiter: None, header: true }
    }
}

impl Choice {
    /// Lines `key=value`: unknown ones are for a newer version of the plugin.
    pub fn decode(bytes: &[u8]) -> Choice {
        let mut choice = Choice::default();
        for (key, value) in std::str::from_utf8(bytes).unwrap_or("").lines().filter_map(|l| l.split_once('=')) {
            match key {
                "delimiter" => choice.delimiter = Delimiter::ALL.into_iter().find(|d| d.name() == value),
                "header" => choice.header = value != "no",
                _ => {}
            }
        }
        choice
    }

    /// Empty: nothing was chosen.
    pub fn encode(self) -> String {
        let mut out = String::new();
        if let Some(d) = self.delimiter {
            out += &format!("delimiter={}\n", d.name());
        }
        if !self.header {
            out += "header=no\n";
        }
        out
    }
}

impl Delimiter {
    /// In the session, never on the screen.
    pub fn name(self) -> &'static str {
        match self {
            Delimiter::Comma => "comma",
            Delimiter::Semicolon => "semicolon",
            Delimiter::Tab => "tab",
            Delimiter::Pipe => "pipe",
        }
    }

    pub fn title(self) -> &'static Text {
        match self {
            Delimiter::Comma => &strings::COMMA,
            Delimiter::Semicolon => &strings::SEMICOLON,
            Delimiter::Tab => &strings::TAB,
            Delimiter::Pipe => &strings::PIPE,
        }
    }
}

/// The title of a delimiter that may be none.
pub fn title(delimiter: Option<Delimiter>) -> &'static Text {
    delimiter.map_or(&strings::ONE_COLUMN, Delimiter::title)
}

/// Where the columns are. Edits make only what is behind them unknown.
pub struct Columns {
    pub delimiter: Option<Delimiter>,
    first: u32,
    starts: Arc<Vec<u32>>,
    names: Vec<String>,
    names_end: u32,
    /// Starts of records from here on are out of date.
    valid: u32,
    names_valid: bool,
}

impl Columns {
    pub fn text_changed(&mut self, start: u32) {
        self.valid = self.valid.min(start);
        // The end, too: a character typed there is a part of the name.
        self.names_valid &= start > self.names_end;
    }

    /// The start of a record not behind the cursor: the last one that is known for sure.
    pub fn record_before(&self, cursor: u32) -> Option<u32> {
        // An edit cannot move the start of the text, but a line `sep=X` before it can change.
        let first = (self.first <= cursor && (self.first == 0 || self.first < self.valid)).then_some(self.first);
        // The break before a record may be a part of what was typed at its start.
        let known = self.starts.partition_point(|s| *s <= cursor && *s < self.valid);
        known.checked_sub(1).map(|i| self.starts[i]).or(first)
    }

    /// The first record from this place on, if its start is known for sure.
    pub fn record_after(&self, from: u32) -> Option<u32> {
        let i = self.starts.partition_point(|s| *s < from);
        let first = Some(self.first).filter(|f| *f >= from);
        first.or(self.starts.get(i).copied()).filter(|s| *s < self.valid)
    }

    pub fn name(&self, column: u32) -> Option<&str> {
        let name = self.names.get(column as usize - 1).filter(|_| self.names_valid)?;
        Some(name.trim()).filter(|n| !n.is_empty())
    }
}

/// Issues to go through.
#[derive(Default)]
pub struct Issues {
    pub findings: Vec<Finding>,
    /// The one the user went to last: several may be at the same place.
    current: Option<usize>,
}

impl Issues {
    pub fn edited(&mut self, start: u32, removed: u32, added: u32) {
        shift(&mut self.findings, start, removed, added);
        self.current = None;
    }

    /// The next one from the cursor, or the previous. After the last one the first comes.
    pub fn go(&mut self, cursor: u32, forward: bool) -> Option<&Finding> {
        let n = self.findings.len();
        if n == 0 {
            return None;
        }
        let here = self.current.filter(|i| self.findings.get(*i).is_some_and(|f| f.at == cursor));
        let i = match (here, forward) {
            (Some(i), true) => i + 1,
            (Some(i), false) => i + n - 1,
            (None, true) => self.findings.partition_point(|f| f.at <= cursor),
            (None, false) => self.findings.partition_point(|f| f.at < cursor) + n - 1,
        } % n;
        self.current = Some(i);
        self.findings.get(i)
    }

    /// The first one under the cursor, errors before warnings.
    pub fn under(&self, cursor: u32) -> Option<&Finding> {
        if let Some(f) = self.current.and_then(|i| self.findings.get(i)).filter(|f| f.at == cursor) {
            return Some(f);
        }
        let mut here = self.findings.iter().filter(|f| f.has(cursor));
        let first = here.next()?;
        Some(if first.kind.is_error() { first } else { here.find(|f| f.kind.is_error()).unwrap_or(first) })
    }

    /// To tell when there is none under the cursor.
    pub fn most_important(&self) -> Option<&Finding> {
        self.findings.iter().find(|f| f.kind.is_error()).or(self.findings.first())
    }
}

/// What the window with the result tells.
pub struct Summary {
    pub delimiter: Option<Delimiter>,
    pub records: u32,
    pub columns: u32,
    pub breaks: Vec<(Break, u32)>,
    pub errors: u32,
    pub warnings: u32,
    /// Issues that can be gone through: there may be more.
    pub kept: u32,
    pub first: Option<Finding>,
}

/// What a check has found, for the different uses.
pub fn split(report: Report) -> (Columns, Issues, Summary) {
    let Report { delimiter, records, columns, breaks, first, starts, names, names_end, .. } = report;
    let Report { findings, errors, warnings, .. } = report;
    let kept = findings.len() as u32;
    let first_issue = findings.first().cloned();
    let summary = Summary { delimiter, records, columns, breaks, errors, warnings, kept, first: first_issue };
    let columns = Columns { delimiter, first, starts, names, names_end, valid: u32::MAX, names_valid: true };
    (columns, Issues { findings, current: None }, summary)
}

/// An error is underlined on a background, a warning is only underlined. An empty line has nothing to underline: a bar.
pub fn marks(findings: &[Finding]) -> Vec<Decoration> {
    let mark = |(id, f): (u64, &Finding)| {
        let range = Range16::new(f.mark.0, f.mark.1 - f.mark.0);
        let kind = match f.kind {
            Kind::Blank => DecorationKind::Block { bg: 0, bar: ZN_COLOR_WARNING },
            _ => DecorationKind::Style {
                flags: ZN_STYLE_UNDERLINE,
                font_scale: 0.0,
                fg: 0,
                bg: if f.kind.is_error() { ZN_COLOR_HIGHLIGHT } else { 0 },
            },
        };
        Decoration { id, range, kind }
    };
    (0..).zip(findings).filter(|(_, f)| f.mark.0 < f.mark.1).map(mark).collect()
}

pub fn break_name(b: Break) -> &'static str {
    match b {
        Break::CrLf => "CRLF",
        Break::Lf => "LF",
        Break::Cr => "CR",
    }
}

/// "Error: why (line 4, record 3, column 2)": the status bar may have room only for the start.
pub fn describe(host: Host, f: &Finding) -> String {
    let why = match &f.kind {
        Kind::Unclosed => strings::UNCLOSED.with(host, &[]),
        Kind::AfterQuote => strings::AFTER_QUOTE.with(host, &[]),
        Kind::Fields { found, usual } => strings::FIELDS.with(host, &[&found.to_string(), &usual.to_string()]),
        Kind::Quote => strings::QUOTE.with(host, &[]),
        Kind::SpaceBeforeQuote => strings::SPACE_BEFORE_QUOTE.with(host, &[]),
        Kind::Blank => strings::BLANK.with(host, &[]),
        Kind::Breaks { found, usual } => strings::BREAKS.with(host, &[break_name(*found), break_name(*usual)]),
        Kind::NoName => strings::NO_NAME.with(host, &[]),
        Kind::SameName { name, first } => strings::SAME_NAME.with(host, &[&short(name.trim()), &first.to_string()]),
    };
    let what = if f.kind.is_error() { strings::ERROR } else { strings::WARNING };
    what.with(host, &[&f.line.to_string(), &f.record.to_string(), &f.column.to_string(), &why])
}

pub fn describe_column(host: Host, column: u32, name: Option<&str>) -> String {
    match name {
        Some(name) => strings::COLUMN_NAMED.with(host, &[&column.to_string(), &short(name)]),
        None => strings::COLUMN.with(host, &[&column.to_string()]),
    }
}

pub fn short(name: &str) -> String {
    match name.char_indices().nth(NAME) {
        Some((end, _)) => format!("{}…", &name[..end]),
        None => name.to_string(),
    }
}

/// "No issues" or how many there are.
pub fn heading(host: Host, report: &Summary) -> String {
    match report.errors + report.warnings {
        0 => strings::GOOD.with(host, &[]),
        _ => strings::COUNTS.with(host, &[&report.errors.to_string(), &report.warnings.to_string()]),
    }
}

/// What the window with the result says under its title.
pub fn summary(host: Host, report: &Summary, is_part: bool) -> String {
    let breaks = match &*report.breaks {
        [] => strings::NO_BREAKS.with(host, &[]),
        [(one, _)] => break_name(*one).to_string(),
        many => many.iter().map(|(b, n)| format!("{} — {n}", break_name(*b))).collect::<Vec<_>>().join(", "),
    };
    let mut lines = vec![
        strings::DELIMITER_IS.with(host, &[&title(report.delimiter).get(host)]),
        strings::LINE_BREAKS.with(host, &[&breaks]),
        strings::SIZE.with(host, &[&report.records.to_string(), &report.columns.to_string()]),
    ];
    if is_part {
        lines.insert(0, strings::PART.with(host, &[]));
    }
    if let Some(f) = &report.first {
        lines.push(String::new());
        lines.push(describe(host, f));
    }
    if report.kept < report.errors + report.warnings {
        lines.push(strings::SHOWN.with(host, &[&report.kept.to_string()]));
    }
    lines.join("\n")
}

/// One text for the status bar out of several, not longer than it may be.
pub fn status(parts: &[String]) -> String {
    let mut text = parts.join(SEPARATOR);
    text.truncate(crate::delimiter::floor(&text, sys::ZN_STATUS_MAX as usize));
    text
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::check::check;

    fn known(text: &str) -> (Columns, Issues) {
        let (columns, issues, _) =
            split(check(text, 0..text.len(), Some(Delimiter::Semicolon), true, &mut |_| true).unwrap());
        (columns, issues)
    }

    #[test]
    fn the_choice_is_kept() {
        for delimiter in [None].into_iter().chain(Delimiter::ALL.map(Some)) {
            for header in [true, false] {
                let choice = Choice { delimiter, header };
                assert_eq!(Choice::decode(choice.encode().as_bytes()), choice);
            }
        }
        assert_eq!(Choice::default().encode(), "");
        let newer = Choice::decode(b"view=table\ndelimiter=pipe\nheader");
        assert_eq!(newer, Choice { delimiter: Some(Delimiter::Pipe), header: true });
        assert_eq!(Choice::decode(b"\xff"), Choice::default());
    }

    #[test]
    fn the_record_of_the_cursor() {
        let (mut c, _) = known("id;name\n1;2\n3;4\n");
        assert_eq!([0, 7, 8, 11, 12, 16].map(|at| c.record_before(at)), [0, 0, 8, 8, 12, 12].map(Some));
        assert_eq!((c.name(2), c.name(3)), (Some("name"), None));
        // Typed at the start of the last record.
        c.text_changed(12);
        assert_eq!([11, 12, 30].map(|at| c.record_before(at)), [Some(8); 3]);
        assert_eq!(c.name(2), Some("name"));
        c.text_changed(7);
        assert_eq!((c.name(2), c.record_before(30)), (None, Some(0)));
        c.text_changed(0);
        assert_eq!(c.record_before(3), Some(0));

        let (mut c, _) = known("sep=;\na;b\n");
        assert_eq!([3, 6].map(|at| c.record_before(at)), [None, Some(6)]);
        c.text_changed(2);
        assert_eq!(c.record_before(9), None);
        assert_eq!(known("").0.record_before(0), Some(0));
    }

    #[test]
    fn going_through_the_issues() {
        // Two issues at the same place of the second record, and one in the last.
        let (_, mut i) = known("a;b\n1; \"2\";\"3\"x\n5;6\n7\n");
        let at: Vec<u32> = i.findings.iter().map(|f| f.at).collect();
        assert_eq!(at, [6, 11, 14, 20]);
        let mut cursor = 0;
        let mut go = |forward| {
            cursor = i.go(cursor, forward).unwrap().at;
            cursor
        };
        assert_eq!([true, true, true, true, true, false, false].map(&mut go), [6, 11, 14, 20, 6, 20, 14]);
        assert_eq!(i.go(12, false).unwrap().at, 11);
        assert!(Issues::default().go(0, true).is_none());

        let (_, mut i) = known("a;a;a\n");
        i.findings[1].at = i.findings[0].at;
        let columns: Vec<u32> = (0..3).map(|_| i.go(2, true).unwrap().column).collect();
        assert_eq!(columns, [2, 3, 2]);
        assert_eq!(i.under(2).unwrap().column, 2);
    }

    #[test]
    fn the_issue_to_tell() {
        let (_, i) = known("a;b\n1\n\"2\"x;3\n");
        assert_eq!(i.under(5).unwrap().kind, Kind::Fields { found: 1, usual: 2 });
        assert!(i.under(0).is_none());
        assert_eq!(i.most_important().unwrap().kind, Kind::AfterQuote, "an error first");
    }

    #[test]
    fn marks_of_issues() {
        let (_, i) = known("a;b\n\n\"2\"x;3\n4\n");
        let marks = marks(&i.findings);
        assert!(matches!(marks[0].kind, DecorationKind::Block { bar: ZN_COLOR_WARNING, .. }));
        assert!(matches!(marks[1].kind, DecorationKind::Style { flags: ZN_STYLE_UNDERLINE, bg, .. } if bg != 0));
        assert!(matches!(marks[2].kind, DecorationKind::Style { flags: ZN_STYLE_UNDERLINE, bg: 0, fg: 0, .. }));
        assert_eq!(marks.len(), 3);
    }

    #[test]
    fn the_status_is_not_too_long() {
        assert_eq!(status(&["a".into(), "b".into()]), "a · b");
        assert_eq!(status(&["я".repeat(2000)]).len(), 1024);
        assert_eq!(short(&"я".repeat(41)), "я".repeat(40) + "…");
    }
}
