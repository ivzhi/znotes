//! Markdown dialect of every mode (CommonMark + GFM) and positions of its nodes in the document.

use comrak::nodes::{NodeValue, Sourcepos};
use comrak::{parse_document, Anchorizer, Arena, Options};
use core::ops::Range;
use znotes_plugin::{Range16, TextIndex};

/// CommonMark with tables, task lists, strikethrough, autolinks and a YAML block at the top of the file.
pub fn options() -> Options<'static> {
    let mut o = Options::default();
    o.extension.strikethrough = true;
    o.extension.table = true;
    o.extension.autolink = true;
    o.extension.tasklist = true;
    o.extension.front_matter_delimiter = Some("---".into());
    o
}

/// Where the heading that `#name` leads to starts. Names are made as on GitHub.
pub fn heading(text: &str, name: &str) -> Option<u32> {
    let arena = Arena::new();
    let root = parse_document(&arena, text, &options());
    let mut names = Anchorizer::new();
    let mut like = None; // the same but for the case
    for n in root.descendants() {
        if !matches!(n.data.borrow().value, NodeValue::Heading(_)) {
            continue;
        }
        let (id, at) = (names.anchorize(&n.collect_text()), n.data.borrow().sourcepos);
        if id == name {
            like = Some(at);
            break;
        }
        if like.is_none() && id == name.to_lowercase() {
            like = Some(at);
        }
    }
    like.map(|at| SourceMap::new(text).range(at).start)
}

/// What the character between the brackets of a check box becomes after a click. `line` is the line up to the closing
/// bracket. `None`: this is not a check box, or it is not in the state `done` the reader saw.
pub fn toggled(line: &str, done: bool) -> Option<&'static str> {
    let (before, mark) = line.strip_suffix(']')?.rsplit_once('[')?;
    // Nothing but markers of quotes and lists.
    let markers = before.chars().all(|c| c.is_ascii_digit() || " \t>-+*.)".contains(c));
    let was = match mark {
        " " => false,
        "x" | "X" => true,
        _ => return None,
    };
    (markers && !before.trim().is_empty() && was == done).then_some(if done { " " } else { "x" })
}

/// Converts positions of the parser (1-based lines, 1-based UTF-8 columns) into UTF-16 ranges of the document.
pub struct SourceMap {
    pub index: TextIndex,
    /// Byte offset of every line. As for the parser, a line ends with LF, CRLF or CR.
    pub lines: Vec<usize>,
}

impl SourceMap {
    pub fn new(text: &str) -> Self {
        let bytes = text.as_bytes();
        let ends = |i: &usize| bytes[*i] == b'\n' || bytes[*i] == b'\r' && bytes.get(i + 1) != Some(&b'\n');
        let lines = core::iter::once(0).chain((0..bytes.len()).filter(ends).map(|i| i + 1)).collect();
        SourceMap { index: TextIndex::new(text), lines }
    }

    /// The end of a position is the first byte of its last character.
    pub fn range(&self, p: Sourcepos) -> Range16 {
        self.index.range16(self.bytes(p))
    }

    pub fn bytes(&self, p: Sourcepos) -> Range<usize> {
        self.byte(p.start.line, p.start.column.max(1) - 1)..self.byte(p.end.line, p.end.column)
    }

    fn byte(&self, line: usize, column: usize) -> usize {
        self.lines.get(line.max(1) - 1).map_or(usize::MAX, |l| l + column)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Source text of every node of the wanted kind.
    fn sources(text: &str, want: fn(&NodeValue) -> bool) -> Vec<String> {
        let arena = Arena::new();
        let root = parse_document(&arena, text, &options());
        let map = SourceMap::new(text);
        let utf16: Vec<u16> = text.encode_utf16().collect();
        root.descendants()
            .filter(|n| want(&n.data.borrow().value))
            .map(|n| {
                let r = map.range(n.data.borrow().sourcepos);
                String::from_utf16(&utf16[r.start as usize..r.end() as usize]).unwrap()
            })
            .collect()
    }

    #[test]
    fn positions_in_cyrillic_and_emoji() {
        let text = "Привет 😀 **мир 👋🏽** и `код`\n\n- пункт\n  - ещё **жир**\n\n| а😀 | б |\n|--|--|\n| в | *г😀* |\n";
        assert_eq!(sources(text, |v| matches!(v, NodeValue::Strong(_))), ["**мир 👋🏽**", "**жир**"]);
        assert_eq!(sources(text, |v| matches!(v, NodeValue::Code(_))), ["`код`"]);
        assert_eq!(sources(text, |v| matches!(v, NodeValue::Emph(_))), ["*г😀*"]);
        assert_eq!(sources(text, |v| matches!(v, NodeValue::Paragraph))[0], "Привет 😀 **мир 👋🏽** и `код`");
    }

    /// The same nodes in the same places with every kind of line break, and with all of them in one text.
    #[test]
    fn positions_with_every_line_break() {
        let text = "---\na: б\n---\n# 😀 **мир**\n\nя **b**\n  и *к\nд*\n\n> - **x**\n>\n>   `ё`\n\n|a|**я**|\n|-|-|\n|1|*2*|\n\n**я**\n";
        let marked = |v: &NodeValue| matches!(v, NodeValue::Strong(_) | NodeValue::Emph(_) | NodeValue::Code(_));
        let want = ["**мир**", "**b**", "*к\nд*", "**x**", "`ё`", "**я**", "*2*", "**я**"];
        assert_eq!(sources(text, marked), want);
        for eol in ["\r", "\r\n"] {
            assert_eq!(sources(&text.replace('\n', eol), marked), want.map(|w| w.replace('\n', eol)), "{eol:?}");
        }
        let mut breaks = ["\r", "\n", "\r\n"].into_iter().cycle();
        let mixed: String = text.split_inclusive('\n').map(|l| l.replace('\n', breaks.next().unwrap())).collect();
        let got: Vec<_> = sources(&mixed, marked).iter().map(|s| s.replace("\r\n", "\n").replace('\r', "\n")).collect();
        assert_eq!(got, want);
        assert_eq!(SourceMap::new("a\r\r\nb\n\rc\r").lines, [0, 2, 4, 6, 7, 9]);
    }

    /// FR-S15: names of headings as on GitHub.
    #[test]
    fn headings_by_name() {
        let text =
            "😀\n\n# Привет, *мир*!\n\n## A `b` c_d\n\nSame\n====\n\n> # Same\n\n# [Link](x) – 1.2\n\n```\n# no\n```\n";
        let at = |name| heading(text, name).map(|o| text.encode_utf16().skip(o as usize).take(6).collect::<Vec<_>>());
        for (name, start) in [
            ("привет-мир", "# Прив"),
            ("Привет-Мир", "# Прив"),
            ("a-b-c_d", "## A `"),
            ("same", "Same\n="),
            ("same-1", "# Same"),
            ("link--12", "# [Lin"),
        ] {
            assert_eq!(at(name).map(|u| String::from_utf16(&u).unwrap()).as_deref(), Some(start), "{name}");
        }
        for name in ["no", "same-2", "", "мир"] {
            assert_eq!(at(name), None, "{name}");
        }
    }

    /// FR-S7: only a check box, and only in the state that was on the page.
    #[test]
    fn check_boxes() {
        for line in ["- [ ]", "  * [ ]", "> 1. + [ ]", "12) [ ]", "-\t[ ]"] {
            assert_eq!(toggled(line, false), Some("x"), "{line}");
            assert_eq!(toggled(line, true), None, "{line}");
            for x in ["[x]", "[X]"] {
                assert_eq!(toggled(&line.replace("[ ]", x), true), Some(" "), "{line}");
            }
        }
        for line in ["", "]", "[ ]", "  [ ]", "text [ ]", "- a [x]", "- [y]", "- []", "- [ ] ", "- [xx]"] {
            assert_eq!((toggled(line, false), toggled(line, true)), (None, None), "{line}");
        }
    }
}
