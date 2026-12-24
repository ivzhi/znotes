//! Markdown dialect of every mode (CommonMark + GFM) and positions of its nodes in the document.

use comrak::nodes::Sourcepos;
use comrak::Options;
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

// The next stages need it.
#[cfg_attr(not(test), allow(dead_code))]
/// Converts positions of the parser (1-based lines, 1-based UTF-8 columns) into UTF-16 ranges of the document.
pub struct SourceMap {
    index: TextIndex,
    /// Byte offset of every line.
    lines: Vec<usize>,
}

#[cfg_attr(not(test), allow(dead_code))]
impl SourceMap {
    pub fn new(text: &str) -> Self {
        let lines =
            core::iter::once(0).chain(text.bytes().enumerate().filter(|b| b.1 == b'\n').map(|b| b.0 + 1)).collect();
        SourceMap { index: TextIndex::new(text), lines }
    }

    /// The end of a position is the first byte of its last character.
    pub fn range(&self, p: Sourcepos) -> Range16 {
        let start = self.index.to_utf16(self.byte(p.start.line, p.start.column.max(1) - 1));
        let end = self.index.to_utf16(self.byte(p.end.line, p.end.column));
        Range16::new(start, end.saturating_sub(start))
    }

    fn byte(&self, line: usize, column: usize) -> usize {
        self.lines.get(line.max(1) - 1).map_or(usize::MAX, |l| l + column)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use comrak::nodes::NodeValue;
    use comrak::{parse_document, Arena};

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
}
