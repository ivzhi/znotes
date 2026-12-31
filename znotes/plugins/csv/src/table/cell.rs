//! A new value of one cell: which text it is in the file, and the edits that put it there. Nothing here knows about znotes.

use super::data::Cell;
use crate::check::utf16;
use crate::convert::lone_feeds;
use crate::parse::{sep_line, Break, Delimiter};
use std::ops::Range;

/// The cell that is being changed. It is written by its place in the text, so the table may be read again meanwhile.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub cell: Cell,
    /// Its record and where its text is, in UTF-16 units of the document. A cell that is not there is at the end of the record.
    pub record: Range<u32>,
    pub at: u32,
    /// The text now, with the quotes, and what it means.
    pub old: String,
    pub value: String,
    pub quoted: bool,
    /// Delimiters that the record needs before a cell that is not there.
    pub missing: usize,
    /// The record has no other cells.
    pub alone: bool,
    pub delimiter: Option<Delimiter>,
    /// Of the first record: what stands before the cell and behind it. The line must not become `sep=X`.
    pub around: Option<(String, String)>,
}

impl Target {
    /// Units of the document that are replaced.
    pub fn length(&self) -> u32 {
        utf16(self.old.as_bytes()) as u32
    }

    /// The text for a new value. `None`: it is the same.
    pub fn text(&self, value: &str) -> Option<String> {
        if value == self.value {
            return None;
        }
        let before = self.delimiter.map_or(String::new(), |d| char::from(d.byte()).to_string().repeat(self.missing));
        let is_special = |c: char| match self.delimiter {
            Some(d) => c == char::from(d.byte()),
            // The file would get a delimiter of its own.
            None => Delimiter::ALL.iter().any(|d| c == char::from(d.byte())),
        };
        // An empty line is not a record with one cell.
        let is_blank = self.alone && value.is_empty();
        if !self.quoted && !is_blank && !value.contains(|c| matches!(c, '"' | '\r' | '\n') || is_special(c)) {
            let text = before.clone() + value;
            let is_sep = |(a, b): &(String, String)| sep_line(&format!("{a}{text}{b}")).is_some();
            if !self.around.as_ref().is_some_and(is_sep) {
                return Some(text);
            }
        }
        Some(format!("{before}\"{}\"", value.replace('"', "\"\"")))
    }

    /// The document has changed somewhere. False: the record has, so the cell may be another one now.
    pub fn follow(&mut self, start: u32, removed: u32, added: u32) -> bool {
        if start > self.record.end {
            return true;
        }
        if start + removed > self.record.start || start == self.record.start {
            return false;
        }
        for at in [&mut self.at, &mut self.record.start, &mut self.record.end] {
            *at = *at - removed + added;
        }
        true
    }
}

/// Line breaks of a text that was typed or pasted, as those of the file.
pub fn with_breaks(text: &str, to: Break) -> String {
    text.replace("\r\n", "\n").replace('\r', "\n").replace('\n', to.text())
}

/// The edits that turn `old` into `new`: bytes of `old` and the text in their place, from the start to the end.
///
/// Only what has changed is in them, and no line feed that was there before: znotes would turn one that stands alone into the
/// break of the tab.
pub fn edits(old: &str, new: &str) -> Vec<(Range<usize>, String)> {
    let same = |a: &mut dyn Iterator<Item = (char, char)>| {
        a.take_while(|(a, b)| a == b).map(|(a, _)| a.len_utf8()).sum::<usize>()
    };
    // Not between CR and LF: znotes would take them for two breaks.
    let splits = |text: &str, at: usize| text[..at].ends_with('\r') && text[at..].starts_with('\n');
    let mut start = same(&mut old.chars().zip(new.chars()));
    if splits(old, start) || splits(new, start) {
        start -= 1;
    }
    let mut end = same(&mut old[start..].chars().rev().zip(new[start..].chars().rev()));
    if splits(old, old.len() - end) || splits(new, new.len() - end) {
        end -= 1;
    }
    let (a, b) = (start..old.len() - end, start..new.len() - end);
    let inside = |text: &str, part: &Range<usize>| {
        let feeds = lone_feeds(text).filter(|at| part.contains(at)).collect::<Vec<_>>();
        feeds
    };
    let feeds = inside(old, &a).into_iter().zip(inside(new, &b)).map(|(x, y)| (x, y, 1));
    let mut from = (a.start, b.start);
    let mut edits = Vec::new();
    for (x, y, skip) in feeds.chain([(a.end, b.end, 0)]) {
        if old[from.0..x] != new[from.1..y] {
            edits.push((from.0..x, new[from.1..y].to_string()));
        }
        from = (x + skip, y + skip);
    }
    edits
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::check::check;
    use crate::delimiter::detect;
    use crate::table::data::Data;

    fn data(text: &str, start: usize, d: Option<Delimiter>, header: bool) -> Data {
        let report = check(text, start..text.len(), d, header, &mut |_| true).unwrap();
        Data::new(text.to_string(), start, &report)
    }

    fn apply(old: &str, edits: &[(Range<usize>, String)]) -> String {
        let mut out = old.to_string();
        for (range, text) in edits.iter().rev() {
            out.replace_range(range.clone(), text);
        }
        out
    }

    fn byte(text: &str, unit: u32) -> usize {
        let units = text.encode_utf16().take(unit as usize).collect::<Vec<_>>();
        String::from_utf16(&units).unwrap().len()
    }

    /// The whole text after a change of a cell, `None`: nothing is written.
    fn put(text: &str, d: Option<Delimiter>, header: bool, cell: Cell, value: &str) -> Option<String> {
        let target = data(text, 0, d, header).target(cell).unwrap();
        let new = target.text(value)?;
        let at = byte(text, target.at);
        assert_eq!(text[at..at + target.old.len()], target.old);
        Some(text[..at].to_string() + &apply(&target.old, &edits(&target.old, &new)) + &text[at + target.old.len()..])
    }

    fn set(text: &str, cell: Cell, value: &str) -> String {
        put(text, detect(text, false), false, cell, value).unwrap()
    }

    #[test]
    fn quotes_only_where_they_are_needed() {
        let text = "a;b\r\n1;\"2\"\r\n";
        assert_eq!(set(text, (0, 0), "x,y"), "x,y;b\r\n1;\"2\"\r\n");
        assert_eq!(set(text, (0, 0), "x;y"), "\"x;y\";b\r\n1;\"2\"\r\n");
        assert_eq!(set(text, (0, 1), "5\""), "a;\"5\"\"\"\r\n1;\"2\"\r\n");
        assert_eq!(set(text, (0, 1), "x\r\ny"), "a;\"x\r\ny\"\r\n1;\"2\"\r\n");
        assert_eq!(set(text, (1, 1), "3"), "a;b\r\n1;\"3\"\r\n", "the quotes stay");
        assert_eq!(set(text, (1, 1), ""), "a;b\r\n1;\"\"\r\n");
        assert_eq!(set(text, (0, 0), ""), ";b\r\n1;\"2\"\r\n");
        assert_eq!(set("a\tb\n", (0, 1), "x\ty"), "a\t\"x\ty\"\n");
        assert_eq!(set("a|b\n", (0, 0), "|"), "\"|\"|b\n");
    }

    #[test]
    fn the_same_value_writes_nothing() {
        let text = "a,\"b\"\"c\"\nd\"e,\"f\"\n1\n";
        for (cell, value) in [((0, 0), "a"), ((0, 1), "b\"c"), ((1, 0), "d\"e"), ((1, 1), "f"), ((2, 1), "")] {
            assert_eq!(put(text, Some(Delimiter::Comma), false, cell, value), None, "{cell:?}");
        }
    }

    #[test]
    fn a_cell_that_is_not_there() {
        assert_eq!(set("a,b,c\n1\n", (1, 2), "x"), "a,b,c\n1,,x\n");
        assert_eq!(set("a,b,c\n1\n", (1, 1), "x,y"), "a,b,c\n1,\"x,y\"\n");
        assert_eq!(set("a,b,c\n1", (1, 2), "x"), "a,b,c\n1,,x");
        assert_eq!(set("a,b\n\nc,d\n", (1, 1), "x"), "a,b\n,x\nc,d\n");
    }

    #[test]
    fn the_table_keeps_its_shape() {
        assert_eq!(set("a\nb\n", (1, 0), ""), "a\n\"\"\n", "not an empty line");
        assert_eq!(set("a,b\n1\n", (1, 0), ""), "a,b\n\"\"\n");
        assert_eq!(set("a\nb", (1, 0), "x,y"), "a\n\"x,y\"", "no delimiter comes into the file");
        assert_eq!(set("a\nb\n", (0, 0), "sep=;"), "\"sep=;\"\nb\n");
        assert_eq!(set("x;y\na;b\n", (0, 0), "sep="), "sep=;y\na;b\n");
        assert_eq!(set("x;\na;b\n", (0, 0), "sep="), "\"sep=\";\na;b\n");
        assert_eq!(set("sep=;b\na;b\n", (0, 1), ""), "sep=;\"\"\na;b\n");
        assert_eq!(set("sep=;\na;b\n", (0, 0), "sep="), "sep=;\nsep=;b\n", "there is such a line already");
    }

    #[test]
    fn only_what_has_changed_is_replaced() {
        assert_eq!(edits("abcd", "abxd"), [(2..3, "x".to_string())]);
        assert_eq!(edits("я😀я", "я😀😀я").iter().map(|e| e.1.as_str()).collect::<Vec<_>>(), ["😀"]);
        assert_eq!(edits("a", "a"), []);
        // The line feeds that stand alone stay out of the edits.
        let (old, new) = ("\"1\n2\n3\"", "\"x\n2\ny\r\n\"");
        let made = edits(old, new);
        assert_eq!(apply(old, &made), new);
        assert!(made.iter().all(|(_, t)| lone_feeds(t).next().is_none()), "{made:?}");
        // CR and LF that come together are one edit.
        for (old, new) in [
            ("a\rX\nb", "a\r\nb"),
            ("a\r\nb", "a\rX\nb"),
            ("a\r\nb", "a\rb"),
            ("a\r\nb", "a\nb"),
            ("\r", "\r\n"),
            ("\n", "\r\n"),
        ] {
            let made = edits(old, new);
            assert_eq!(apply(old, &made), new);
            for (range, text) in made {
                let (before, after) = (&old[..range.start], &old[range.end..]);
                assert!(!(before.ends_with('\r') && (text.clone() + after).starts_with('\n')), "{old:?} {new:?}");
                assert!(!((before.to_string() + &text).ends_with('\r') && after.starts_with('\n')), "{old:?} {new:?}");
            }
        }
    }

    #[test]
    fn breaks_become_those_of_the_file() {
        assert_eq!(with_breaks("a\nb\r\nc\rd", Break::CrLf), "a\r\nb\r\nc\r\nd");
        assert_eq!(with_breaks("a\nb\r\nc\rd", Break::Lf), "a\nb\nc\nd");
        assert_eq!(with_breaks("a\r\n", Break::Cr), "a\r");
    }

    #[test]
    fn the_place_follows_other_changes() {
        let target = data("a,b\nc,d\ne,f\n", 0, Some(Delimiter::Comma), false).target((1, 1)).unwrap();
        assert_eq!((target.record.clone(), target.at), (4..7, 6));
        let follow = |start, removed, added| {
            let mut t = target.clone();
            t.follow(start, removed, added).then_some((t.record.start, t.at))
        };
        assert_eq!(follow(0, 1, 3), Some((6, 8)));
        assert_eq!(follow(0, 4, 0), Some((0, 2)), "the record before is gone");
        assert_eq!(follow(8, 3, 0), Some((4, 6)));
        for (start, removed) in [(4, 0), (6, 1), (7, 0), (7, 1), (3, 2), (0, 12)] {
            assert_eq!(follow(start, removed, 1), None, "{start} {removed}");
        }
    }

    /// Any value is read back as it was given, all other bytes stay, and so does the shape of the table.
    #[test]
    fn random_values() {
        let mut seed = 0x9e37_79b9_7f4a_7c15_u64;
        let mut random = move |n: usize| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            (seed % n as u64) as usize
        };
        let chars = ['a', 'я', '😀', ' ', ',', ';', '\t', '|', '"', '\n', '\r', '=', 's'];
        let words = ["sep=", "sep=;", "sep=,", "\r\n", "\"\""];
        for _ in 0..6000 {
            let kind = random(5);
            let d = Delimiter::ALL.get(kind).copied();
            let special = |v: &str| {
                v.contains(['"', '\n', '\r']) || Delimiter::ALL.iter().any(|d| v.contains(char::from(d.byte())))
            };
            let value = |random: &mut dyn FnMut(usize) -> usize| {
                let word = if random(4) == 0 { words[random(words.len())] } else { "" };
                word.to_string() + &(0..random(4)).map(|_| chars[random(chars.len())]).collect::<String>()
            };
            let end = ["\n", "\r\n", "\r"][random(3)];
            let mut text = String::new();
            for _ in 0..1 + random(4) {
                for column in 0..=(if d.is_some() { random(4) } else { 0 }) {
                    if column > 0 {
                        text.push(char::from(d.unwrap().byte()));
                    }
                    let v = value(&mut random);
                    text += &if special(&v) || random(4) == 0 { format!("\"{}\"", v.replace('"', "\"\"")) } else { v };
                }
                text += end;
            }
            // Empty lines at the end of a file are records only in a table of one column.
            text += "end";
            let mut before = data(&text, 0, d, false);
            if before.rows() == 0 {
                continue;
            }
            let cell = (random(before.rows()), random(before.columns));
            let new = value(&mut random);
            let target = before.target(cell).unwrap();
            let Some(raw) = target.text(&new) else {
                assert_eq!(before.value(cell).unwrap_or_default(), new);
                continue;
            };
            let at = byte(&text, target.at);
            let made = apply(&target.old, &edits(&target.old, &raw));
            assert_eq!(made, raw, "{text:?} {cell:?} {new:?}");
            let changed = text[..at].to_string() + &made + &text[at + target.old.len()..];
            let after = data(&changed, 0, d, false);
            let why = format!("{text:?} -> {changed:?}, {cell:?} {new:?}");
            assert_eq!((after.rows(), after.columns), (before.rows(), before.columns), "{why}");
            for r in 0..after.rows() {
                for c in 0..after.columns {
                    let want = match (r, c) {
                        _ if (r, c) == cell => Some(new.clone()),
                        // The record has got the cells before the new one.
                        _ if r == cell.0 && c < cell.1 => Some(before.value((r, c)).unwrap_or_default()),
                        _ => before.value((r, c)),
                    };
                    assert_eq!(after.value((r, c)), want, "{why}");
                }
            }
            if d.is_none() {
                assert_eq!(detect(&changed, false), detect(&text, false), "{why}");
            }
            // The table on the screen is changed in the same way without reading the text again.
            before.replace(&target, &raw);
            for r in 0..after.rows() {
                for c in 0..after.columns {
                    assert_eq!(before.value((r, c)), after.value((r, c)), "{why}");
                    assert_eq!(before.unit_of((r, c)), after.unit_of((r, c)), "{why}");
                }
            }
        }
    }

    #[test]
    fn a_part_of_a_document() {
        let text = "Письмо 😀\na;b\nя;2\n3;4\n";
        let start = text.find("a;b").unwrap();
        let mut d = data(text, start, Some(Delimiter::Semicolon), true);
        let target = d.target((0, 1)).unwrap();
        assert_eq!(target.at, text[..text.find("2\n").unwrap()].encode_utf16().count() as u32);
        d.replace(&target, "\"😀\n;\"");
        assert_eq!((d.value((0, 1)), d.value((1, 0))), (Some("😀\n;".into()), Some("3".into())));
        assert_eq!(d.unit_of((1, 0)), Some(target.at + 7));
        // ASCII gets another character: its places are not those of the bytes any more.
        let mut d = data("a,b\nc,d\n", 0, Some(Delimiter::Comma), false);
        d.replace(&d.target((0, 0)).unwrap(), "яя");
        assert_eq!((d.value((1, 1)), d.unit_of((1, 1))), (Some("d".into()), Some(7)));
    }

    #[test]
    fn the_break_of_the_file() {
        let usual = |text: &str, start| data(text, start, Some(Delimiter::Comma), false).line_break;
        assert_eq!(usual("a,b\r\nc,\"1\n2\n3\"\r\n", 0), Break::CrLf);
        assert_eq!(usual("a,b", 0), Break::Lf);
        assert_eq!(usual("a\r\nb\r\nc,d", 6), Break::CrLf, "a part without breaks");
        assert_eq!(usual("a\rb\rc\n", 0), Break::Cr);
    }
}
