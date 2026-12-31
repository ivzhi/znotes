//! Changes the delimiter of a CSV text: only what stands between the fields, and quotes around a field that needs them now.
//! Nothing here knows about znotes.
//!
//! The text is expected to have no errors (`check`): a broken field is copied as it is.

use crate::parse::{line_break, sep_line, Break, Delimiter, End, Reader};
use std::ops::Range;

/// How often `tick` is called, in bytes.
const STEP: usize = 1 << 20;
/// znotes takes no more bytes than this in one edit, so a large text is put in by several.
const CHUNK: usize = 16 << 20;
/// Up to this many line feeds they are always kept out of the edits (`split_feeds`): it costs little.
const FEW_FEEDS: usize = 10_000;

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Converted {
    pub text: String,
    /// Delimiters that were replaced and fields that got quotes.
    pub replaced: u32,
    pub quoted: u32,
    /// The delimiter to change from is not between any fields: the text is the old one, with its line `sep=X`.
    pub is_absent: bool,
    /// Where the text may be cut into pieces: the same places of the old and of the new text, at starts of records.
    pub cuts: Vec<(usize, usize)>,
    /// The places of `marks` in the new text: the same record and field.
    pub marks: Vec<usize>,
}

/// `from`: the delimiter the text is read by, `None`: one column. `marks`: places to follow, in bytes. `tick` gets the bytes
/// that are done from time to time; its `false` ends the work, and there is no result.
pub fn convert(
    text: &str,
    from: Option<Delimiter>,
    to: Delimiter,
    marks: &[usize],
    tick: &mut dyn FnMut(usize) -> bool,
) -> Option<Converted> {
    convert_in(text, from, to, marks, CHUNK, tick)
}

fn convert_in(
    text: &str,
    from: Option<Delimiter>,
    to: Delimiter,
    marks: &[usize],
    chunk: usize,
    tick: &mut dyn FnMut(usize) -> bool,
) -> Option<Converted> {
    let mut out = Out { text, out: String::with_capacity(text.len() + text.len() / 16), copied: 0 };
    let mut found = Converted { marks: vec![usize::MAX; marks.len()], ..Converted::default() };
    let mut order: Vec<usize> = (0..marks.len()).collect();
    order.sort_by_key(|i| marks[*i]);
    let mut order = order.into_iter().peekable();
    let (changes, mut is_absent) = (from != Some(to), from.is_some());
    let mut start = 0;
    if let Some(line) = sep_line(text) {
        start = line.end;
        while let Some(i) = order.next_if(|i| marks[*i] < start) {
            found.marks[i] = marks[i];
        }
        // "sep=X": the delimiter is its fifth byte.
        if line.delimiter != to {
            out.replace(4..5, to);
        }
    }
    let mut reader = Reader::new(text, start, from);
    let (mut next_tick, mut at_record, mut last_cut) = (STEP, true, 0);
    while !reader.is_done() || !at_record {
        let at = reader.at;
        let new_at = out.place(at);
        // A record longer than a piece is cut between its fields.
        let size = new_at - last_cut;
        if size >= chunk && (at_record || size >= chunk * 2) {
            found.cuts.push((at, new_at));
            last_cut = new_at;
        }
        let (field, end) = reader.field();
        let raw = &text[field.start..field.end];
        let quote = !field.quoted && raw.as_bytes().contains(&to.byte());
        // Marks up to the end of the field, with those in what stands before it.
        while let Some(i) = order.next_if(|i| marks[*i] <= field.end) {
            let inside = marks[i].saturating_sub(field.start);
            let added = if quote && marks[i] >= field.start {
                1 + raw.as_bytes()[..inside].iter().filter(|b| **b == b'"').count()
            } else {
                0
            };
            found.marks[i] = new_at + inside + added;
        }
        if quote {
            out.quote(field.start..field.end);
            found.quoted += 1;
        }
        if end == End::Delimiter {
            is_absent = false;
            if changes {
                out.replace(field.end..field.end + 1, to);
                found.replaced += 1;
            }
        }
        at_record = end != End::Delimiter;
        if reader.at >= next_tick {
            next_tick = reader.at + STEP;
            if !tick(reader.at) {
                return None;
            }
        }
    }
    if is_absent {
        return Some(Converted { text: text.into(), marks: marks.to_vec(), is_absent, ..Converted::default() });
    }
    let end = out.place(text.len());
    for i in order {
        found.marks[i] = end.saturating_sub(text.len().saturating_sub(marks[i]));
    }
    out.copy_to(text.len());
    found.text = out.out;
    Some(found)
}

/// The new text: what does not change is copied in long runs.
struct Out<'a> {
    text: &'a str,
    out: String,
    /// Bytes of `text` that are in `out`.
    copied: usize,
}

impl Out<'_> {
    /// Where the byte `at` of the old text goes. It is not before what was changed last.
    fn place(&self, at: usize) -> usize {
        self.out.len() + at - self.copied
    }

    fn copy_to(&mut self, at: usize) {
        self.out.push_str(&self.text[self.copied..at]);
        self.copied = at;
    }

    fn replace(&mut self, range: Range<usize>, to: Delimiter) {
        self.copy_to(range.start);
        self.out.push(char::from(to.byte()));
        self.copied = range.end;
    }

    fn quote(&mut self, range: Range<usize>) {
        self.copy_to(range.start);
        self.out.push('"');
        for (i, part) in self.text[range.clone()].split('"').enumerate() {
            if i > 0 {
                self.out.push_str("\"\"");
            }
            self.out.push_str(part);
        }
        self.out.push('"');
        self.copied = range.end;
    }
}

/// Must the line feeds that stand alone stay out of the edits? znotes turns such a line feed in the text of an edit into the
/// line break of the tab, and a plugin is not told which one it is. It is that of most lines of the file, so `\n` in a CSV
/// cell of a file with CRLF has to stay where it is. In a file with LF most lines, one edit takes all of the text.
pub fn split_feeds(whole: &str, part: &str) -> bool {
    usual_break(whole) != Break::Lf || lone_feeds(part).nth(FEW_FEEDS).is_none()
}

/// The break of most lines, by the rule of znotes for the break of a file.
pub fn usual_break(text: &str) -> Break {
    let (mut lf, mut crlf, mut cr) = (0, 0, 0);
    let bytes = text.as_bytes();
    let mut at = 0;
    while at < bytes.len() {
        match line_break(bytes, at) {
            Some(b) => {
                match b {
                    Break::CrLf => crlf += 1,
                    Break::Lf => lf += 1,
                    Break::Cr => cr += 1,
                }
                at += b.len();
            }
            None => at += 1,
        }
    }
    if lf + crlf + cr == 0 || (lf > crlf && lf >= cr) {
        Break::Lf
    } else if crlf >= cr {
        Break::CrLf
    } else {
        Break::Cr
    }
}

/// Places of the line feeds that have no CR before them.
pub fn lone_feeds(text: &str) -> impl Iterator<Item = usize> + '_ {
    let bytes = text.as_bytes();
    text.match_indices('\n').map(|m| m.0).filter(move |at| *at == 0 || bytes[at - 1] != b'\r')
}

/// The edits that turn `old` into `converted.text`: bytes of `old` and the text in their place. They do not overlap and go
/// from the start to the end. `after_return`, `before_feed`: a CR comes right before `old` in the document, a line feed right
/// after it.
pub fn edits<'a>(
    old: &str,
    converted: &'a Converted,
    split: bool,
    after_return: bool,
    before_feed: bool,
) -> Vec<(Range<usize>, &'a str)> {
    let new = &converted.text;
    let mut edits = Vec::new();
    let mut put = |mut a: Range<usize>, mut b: Range<usize>| {
        // The LF of a CRLF whose CR is before the edit stays out: znotes would take the two for two breaks and swap them.
        if after_return && a.start == 0 && old[a.clone()].starts_with('\n') {
            (a.start, b.start) = (1, b.start + 1);
        }
        // A CR at the end of an edit and the LF behind it would be taken for two breaks.
        if before_feed && a.end == old.len() && old[a.clone()].ends_with('\r') {
            (a.end, b.end) = (a.end - 1, b.end - 1);
        }
        if old[a.clone()] != new[b.clone()] {
            edits.push((a, &new[b]));
        }
    };
    let mut from = (0, 0);
    for &to in converted.cuts.iter().chain([&(old.len(), new.len())]) {
        let (mut a, mut b) = from;
        if split {
            // The breaks are the same in both texts, so their line feeds go in pairs.
            let feeds = lone_feeds(&old[from.0..to.0]).zip(lone_feeds(&new[from.1..to.1]));
            for (x, y) in feeds {
                put(a..from.0 + x, b..from.1 + y);
                (a, b) = (from.0 + x + 1, from.1 + y + 1);
            }
        }
        put(a..to.0, b..to.1);
        from = to;
    }
    edits
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parse::Field;
    use Delimiter::*;

    fn to(text: &str, from: Delimiter, to: Delimiter) -> (String, u32, u32) {
        let c = convert(text, Some(from), to, &[], &mut |_| true).unwrap();
        (c.text, c.replaced, c.quoted)
    }

    fn done(text: &str, replaced: u32, quoted: u32) -> (String, u32, u32) {
        (text.into(), replaced, quoted)
    }

    #[test]
    fn only_delimiters_between_fields_change() {
        let text = "a;\"x;y\";1,5;\"q\"\"\"\r\n";
        assert_eq!(to(text, Semicolon, Comma), done("a,\"x;y\",\"1,5\",\"q\"\"\"\r\n", 3, 1));
        assert_eq!(to("sep=;\na\"b,c;d\n", Semicolon, Comma), done("sep=,\n\"a\"\"b,c\",d\n", 1, 1));
        assert_eq!(to("SEP=|\r\na|b", Pipe, Tab), done("SEP=\t\r\na\tb", 1, 0));
        // Spaces, empty fields, short records, a break inside quotes, no break at the end.
        assert_eq!(to(" a ,,\"b\nc\" \n\nd,", Comma, Pipe), done(" a ||\"b\nc\" \n\nd|", 3, 0));
        assert_eq!(to("x|y\na|b", Pipe, Pipe), done("x|y\na|b", 0, 0));
    }

    #[test]
    fn one_column() {
        let c = convert("a,b\nc\n", None, Comma, &[], &mut |_| true).unwrap();
        assert_eq!((c.text.as_str(), c.replaced, c.quoted), ("\"a,b\"\nc\n", 0, 1));
    }

    #[test]
    fn a_delimiter_that_is_not_between_fields_changes_nothing() {
        // The line of Excel, a field that would get quotes, the delimiter only in quotes or only in that line, the same one.
        for (text, from, to) in [
            ("sep=;\na;b\n", Comma, Pipe),
            ("sep=;\na;b\n", Comma, Semicolon),
            ("a|b\n", Comma, Pipe),
            ("sep=;\n\"b,c\"\n", Comma, Tab),
            ("sep=;\na,b\n", Semicolon, Comma),
            ("sep=;\na;b\n", Comma, Comma),
        ] {
            let c = convert(text, Some(from), to, &[7, 2], &mut |_| true).unwrap();
            let same = Converted { text: text.into(), marks: vec![7, 2], is_absent: true, ..Converted::default() };
            assert_eq!(c, same, "{text:?}");
        }
        assert!(!convert("a;b", Some(Semicolon), Semicolon, &[], &mut |_| true).unwrap().is_absent);
    }

    #[test]
    fn places_stay_in_their_fields() {
        let text = "sep=;\nab;c\"d,e;f\r\nлм;n\n";
        let marks: Vec<usize> = ["sep", "b;", "d,", "f", "\n", "м", "n\n"].map(|s| text.find(s).unwrap()).to_vec();
        let c = convert(text, Some(Semicolon), Comma, &marks, &mut |_| true).unwrap();
        assert_eq!(c.text, "sep=,\nab,\"c\"\"d,e\",f\r\nлм,n\n");
        let at = |i: usize| c.text[c.marks[i]..].chars().next().unwrap();
        assert_eq!([0, 1, 2, 3, 5, 6].map(at), ['s', 'b', 'd', 'f', 'м', 'n']);
        assert_eq!(c.marks[4], 5, "the break of the first line");
        let end = convert(text, Some(Semicolon), Comma, &[text.len()], &mut |_| true).unwrap();
        assert_eq!(end.marks, [end.text.len()]);
    }

    /// znotes turns a line feed that stands alone into the break of the tab: it must not be in an edit of such a file.
    #[test]
    fn line_feeds_stay_out_of_the_edits() {
        assert!(split_feeds("a;b\r\n\"c\nd\";e\r\n", "a;b"));
        assert!(split_feeds("a\nb\n", "a\nb\n"), "few of them");
        let many = "a;b\n".repeat(FEW_FEEDS + 1);
        assert!(!split_feeds(&many, &many));
        assert!(split_feeds(&("x\r\n".repeat(FEW_FEEDS + 2) + &many), &many));
        assert!(!split_feeds(&("x\r\n".to_string() + &many), &many), "a file with LF");

        for (old, before_feed) in [("a;\"1\n2\";b\r\nc;d\n\n;e\r", false), ("a;b\r", true), ("\nx;y\n", false)] {
            let c = convert(old, Some(Semicolon), Comma, &[], &mut |_| true).unwrap();
            let edits = edits(old, &c, true, false, before_feed);
            assert!(edits.iter().all(|(_, t)| lone_feeds(t).next().is_none()), "{old:?}: {edits:?}");
            assert!(!before_feed || edits.iter().all(|(r, _)| !old[r.clone()].ends_with('\r')));
            assert_eq!(apply(old, &edits), c.text, "{old:?}");
        }
    }

    /// A selection may begin between the CR and the LF of a CRLF, and end there.
    #[test]
    fn a_selection_inside_a_crlf_keeps_it() {
        for feeds in [1, FEW_FEEDS + 1] {
            let old = format!("\n{}c;d\r", "a;b\n".repeat(feeds));
            let split = split_feeds(&old, &old);
            assert_eq!(split, feeds == 1);
            let c = convert(&old, Some(Semicolon), Comma, &[], &mut |_| true).unwrap();
            let edits = edits(&old, &c, split, true, true);
            assert!(edits.iter().all(|(r, _)| r.start > 0 && r.end < old.len()), "{feeds}");
            assert_eq!(apply(&old, &edits), c.text);
        }
        // Nothing but that LF.
        let c = convert("\n", Some(Semicolon), Comma, &[], &mut |_| true).unwrap();
        assert_eq!(edits("\n", &c, false, true, false), []);
    }

    #[test]
    fn a_large_text_is_cut_between_records() {
        let old = "a;b;c\n".repeat(10);
        let c = convert_in(&old, Some(Semicolon), Comma, &[], 15, &mut |_| true).unwrap();
        assert_eq!(c.cuts.iter().map(|c| c.0).collect::<Vec<_>>(), [18, 36, 54]);
        let edits = edits(&old, &c, false, false, false);
        assert_eq!((edits.len(), apply(&old, &edits)), (4, c.text.clone()));
        // One record that is longer.
        let old = "abc;".repeat(20);
        let c = convert_in(&old, Some(Semicolon), Comma, &[], 15, &mut |_| true).unwrap();
        assert!(c.cuts.len() > 1 && c.cuts.iter().all(|c| c.0 % 4 == 0), "{:?}", c.cuts);
    }

    #[test]
    fn stopped() {
        assert_eq!(convert(&"a;b\n".repeat(STEP), Some(Semicolon), Comma, &[], &mut |_| false), None);
    }

    fn apply(old: &str, edits: &[(Range<usize>, &str)]) -> String {
        let mut out = old.to_string();
        for (range, text) in edits.iter().rev() {
            out.replace_range(range.clone(), text);
        }
        out
    }

    /// Values of fields, whether they were in quotes, and what ends them.
    fn read(text: &str, delimiter: Delimiter) -> Vec<(String, bool, End)> {
        let mut reader = Reader::new(text, sep_line(text).map_or(0, |l| l.end), Some(delimiter));
        let (mut fields, mut at_record) = (vec![], true);
        while !reader.is_done() || !at_record {
            let (field, end): (Field, End) = reader.field();
            assert_eq!(field.flaw.filter(|_| field.quoted), None, "{text:?}");
            fields.push((field.value(text).into_owned(), field.quoted, end));
            at_record = end != End::Delimiter;
        }
        fields
    }

    /// Any values survive the change and the way back.
    #[test]
    fn random_texts() {
        let mut seed = 0x2545_f491_4f6c_dd1d_u64;
        let mut random = move |n: usize| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            (seed % n as u64) as usize
        };
        let chars = ['a', 'я', '😀', ' ', ',', ';', '\t', '|', '"', '\n', '\r'];
        let breaks = ["\n", "\r\n", "\r"];
        for _ in 0..3000 {
            let (from, new) = (Delimiter::ALL[random(4)], Delimiter::ALL[random(4)]);
            let mut text = String::new();
            for _ in 0..random(5) {
                for column in 0..=random(4) {
                    if column > 0 {
                        text.push(char::from(from.byte()));
                    }
                    let value: String = (0..random(5)).map(|_| chars[random(chars.len())]).collect();
                    // What cannot stand in a field without quotes.
                    let must = value.starts_with('"') || value.contains([char::from(from.byte()), '\n', '\r']);
                    if must || random(4) == 0 {
                        text += &format!("\"{}\"", value.replace('"', "\"\""));
                    } else {
                        text += &value;
                    }
                }
                text += breaks[random(3)];
            }
            let c = convert(&text, Some(from), new, &[], &mut |_| true).unwrap();
            if c.is_absent {
                assert!(c.text == text && read(&text, from).iter().all(|f| f.2 != End::Delimiter), "{text:?}");
                continue;
            }
            let (before, after) = (read(&text, from), read(&c.text, new));
            assert_eq!(before.len(), after.len(), "{text:?}");
            for (a, b) in before.iter().zip(&after) {
                assert_eq!((&a.0, a.2), (&b.0, b.2), "{text:?}");
                assert!(!a.1 || b.1, "quotes stay: {text:?}");
            }
            assert_eq!(apply(&text, &edits(&text, &c, true, false, false)), c.text);
            let back = convert(&c.text, Some(new), from, &[], &mut |_| true).unwrap();
            let values = |f: Vec<(String, bool, End)>| f.into_iter().map(|f| (f.0, f.2)).collect::<Vec<_>>();
            assert_eq!(values(read(&back.text, from)), values(before), "{text:?}");
        }
    }
}
