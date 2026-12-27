//! Where a new block goes: after the one with the selection, with empty lines around. No AppKit and no host here.

use crate::edits::Change;
use crate::parse::{options, SourceMap};
use comrak::nodes::NodeValue;
use comrak::{parse_document, Arena};
use znotes_plugin::{utf16_len, Edit, Range16};

/// A place for a new block and what stands around it there.
pub struct Gap<'a> {
    /// The end of a line, in bytes.
    pub at: usize,
    pub before: String,
    pub after: &'a str,
    pub eol: &'a str,
}

/// A line without its line break, and that line break.
pub fn split_eol(line: &str) -> (&str, &str) {
    line.split_at(line.trim_end_matches(['\r', '\n']).len())
}

/// The gap after the block of the document itself: a list or a quote stays whole. `None`: the selection touches a block
/// that is `closed`.
pub fn gap<'a>(text: &'a str, map: &SourceMap, selected: Range16, closed: fn(&NodeValue) -> bool) -> Option<Gap<'a>> {
    let count = map.lines.len();
    let source = |l: usize| split_eol(&text[map.lines[l]..*map.lines.get(l + 1).unwrap_or(&text.len())]);
    let blank = |l: usize| source(l).0.trim().is_empty();
    let line_at = |at: u32| map.lines.partition_point(|l| *l <= map.index.to_utf8(at)) - 1;
    let (first, mut last) = (line_at(selected.start), line_at(selected.end()));
    // A selection that ends at the start of a line does not touch it.
    if last > first && map.index.to_utf8(selected.end()) == map.lines[last] {
        last -= 1;
    }

    let arena = Arena::new();
    let root = parse_document(&arena, text, &options());
    let mut tops = Vec::new();
    for n in root.descendants().skip(1) {
        let data = n.data.borrow();
        let lines = data.sourcepos.start.line.max(1) - 1..data.sourcepos.end.line.min(count);
        if closed(&data.value) && lines.start <= last && first < lines.end {
            return None;
        }
        if n.parent().is_some_and(|p| p.same_node(root)) {
            tops.push(lines);
        }
    }
    let line = match tops.iter().find(|t| t.contains(&last)) {
        Some(top) => (last..top.end).rev().find(|l| !blank(*l)).unwrap_or(last),
        None if blank(last) => last,
        // A definition of a link is not a block for the parser.
        None => (last..count).take_while(|l| !blank(*l) && !tops.iter().any(|t| t.contains(l))).last()?,
    };

    let (body, eol) = source(line);
    let eol = [eol, source(line.saturating_sub(1)).1].into_iter().find(|e| !e.is_empty()).unwrap_or("\n");
    let before = match blank(line) {
        true if body.is_empty() && (line == 0 || blank(line - 1)) => String::new(),
        true => eol.to_string(),
        false => eol.repeat(2),
    };
    let after = if line + 1 < count && blank(line + 1) { "" } else { eol };
    Some(Gap { at: map.lines[line] + body.len(), before, after, eol })
}

/// FR-D20: a block of code after the one with the selection, whatever that is. Then the cursor is at the start of the
/// code. `None`: there is no place, as after a fence that is not closed.
pub fn insert_code(text: &str, selection: &[Range16], language: &str, code: &str) -> Option<Change> {
    let selected = *selection.iter().max_by_key(|s| s.end())?;
    let map = SourceMap::new(text);
    let Gap { at, before, after, eol } = gap(text, &map, selected, |_| false)?;
    let head = format!("{before}```{language}{eol}");
    let new = format!("{head}{}{eol}```{after}", code.replace('\n', eol));

    // Is it read as one block, with nothing else in it?
    let whole = format!("{}{new}{}", &text[..at], &text[at..]);
    let start = SourceMap::new(&whole).lines.partition_point(|l| *l <= at + before.len());
    let arena = Arena::new();
    let root = parse_document(&arena, &whole, &options());
    let one = |s: &str| s.replace("\r\n", "\n").replace('\r', "\n");
    let found = root.children().any(|n| {
        let data = n.data.borrow();
        let NodeValue::CodeBlock(c) = &data.value else { return false };
        data.sourcepos.start.line == start && c.closed && c.info == language && one(&c.literal).trim_end() == code
    });
    if !found {
        return None;
    }
    let at = map.index.to_utf16(at);
    let cursor = Range16::new(at + utf16_len(&head), 0);
    Some(Change { edits: vec![Edit::new(Range16::new(at, 0), new)], selection: vec![cursor] })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `¦` is the cursor, `‹` and `›` are the ends of a selected text. The new block is `<new>`.
    fn inserted(marked: &str) -> Option<String> {
        let (mut text, mut selection, mut start) = (String::new(), Vec::new(), 0);
        for c in marked.chars() {
            let at = utf16_len(&text);
            match c {
                '¦' => selection.push(Range16::new(at, 0)),
                '‹' => start = at,
                '›' => selection.push(Range16::new(start, at - start)),
                c => text.push(c),
            }
        }
        let change = insert_code(&text, &selection, "mermaid", "a\n\n  b")?;
        let [edit] = &change.edits[..] else { panic!("{change:?}") };
        assert!(edit.range.is_empty(), "nothing is deleted");
        let mut units: Vec<u16> = text.encode_utf16().collect();
        let at = edit.range.start as usize;
        units.splice(at..at, edit.text.encode_utf16());
        let [cursor] = change.selection[..] else { panic!("{change:?}") };
        assert!(cursor.is_empty());
        units.insert(cursor.start as usize, '¦' as u16);
        Some(String::from_utf16(&units).unwrap())
    }

    /// With every kind of line break.
    fn check(before: &str, after: &str) {
        for eol in ["\n", "\r", "\r\n"] {
            let new = if before.contains('\n') { eol } else { "\n" };
            let want = after.replace("<new>", "```mermaid\n¦a\n\n  b\n```").replace('\n', new);
            assert_eq!(inserted(&before.replace('\n', eol)), Some(want), "{before:?} with {eol:?}");
        }
    }

    #[test]
    fn after_the_block_with_the_cursor() {
        for (before, after) in [
            ("¦", "<new>\n"),
            ("а¦", "а\n\n<new>\n"),
            ("а¦ 😀\nб", "а 😀\nб\n\n<new>\n"),
            ("а¦\n", "а\n\n<new>\n"),
            ("а¦\n\nб", "а\n\n<new>\n\nб"),
            ("а\n¦\nб", "а\n\n<new>\n\nб"),
            ("а\n\n¦\n\nб", "а\n\n<new>\n\nб"),
            ("а\n\n¦", "а\n\n<new>\n"),
            ("# а¦\nб", "# а\n\n<new>\n\nб"),
            // Whole lists and quotes.
            ("- а¦\n- б\n\n  в\n\nг", "- а\n- б\n\n  в\n\n<new>\n\nг"),
            ("1. а\n   - б¦\n2. в", "1. а\n   - б\n2. в\n\n<new>\n"),
            ("> а¦\n> - б\nв\n\nг", "> а\n> - б\nв\n\n<new>\n\nг"),
            // Blocks where nothing else can be inserted.
            ("|а¦|\n|-|\n|б|\n\nв", "|а|\n|-|\n|б|\n\n<new>\n\nв"),
            ("```js\nа¦\n\nб\n```\nв", "```js\nа\n\nб\n```\n\n<new>\n\nв"),
            ("- ~~~\n  а¦\n  ~~~\n\nв", "- ~~~\n  а\n  ~~~\n\n<new>\n\nв"),
            ("    а¦\n    б\n\nв", "    а\n    б\n\n<new>\n\nв"),
            ("---\nа¦: б\n---\nв", "---\nа: б\n---\n\n<new>\n\nв"),
            ("<div>¦\nа\n</div>\n\nв", "<div>\nа\n</div>\n\n<new>\n\nв"),
            ("[а]: u¦\n[б]: u\n\nв", "[а]: u\n[б]: u\n\n<new>\n\nв"),
            // In a list or a quote a fence ends with it.
            ("- ```\n  а¦\n\nв", "- ```\n  а\n\n<new>\n\nв"),
            // Selections: after the last one.
            ("‹а\n\nб›\n\nв", "а\n\nб\n\n<new>\n\nв"),
            ("‹а\n\n›б", "а\n\n<new>\n\nб"),
            ("а¦\n\nб¦\n\nв", "а\n\nб\n\n<new>\n\nв"),
        ] {
            check(before, after);
        }
    }

    #[test]
    fn no_place() {
        for text in ["```\nа¦", "```\nа¦\n\nб\n", "~~~\n¦", "<!-- а¦\n\nб", "<script>\n¦\n", "а\n\n```\n\nб¦"]
        {
            assert_eq!(inserted(text), None, "{text:?}");
        }
        assert_eq!(insert_code("а", &[], "mermaid", "a"), None);
    }
}
