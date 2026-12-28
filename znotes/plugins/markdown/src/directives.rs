//! `::: mermaid` … `:::`, as wikis of Azure DevOps write a diagram. The parser has blocks with such marks, but it takes
//! what is inside for Markdown. So it is given `~~~` instead of these marks: they are as long, and no place in the
//! document moves.

use comrak::nodes::{Node, NodeValue};
use std::borrow::Cow;
use std::collections::HashSet;

const MARK: char = ':';
/// What the parser sees. A fence of code of this kind may have any words after it.
const FENCE: char = '~';
/// Of the marks, as of a fence.
const SHORTEST: usize = 3;
const WORD: &str = "mermaid";

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Directive {
    /// Where the marks of its first and last lines start, and how many there are.
    open: (usize, usize),
    close: (usize, usize),
    /// Numbers of these lines, from one.
    lines: (usize, usize),
}

/// Blocks that have an end. Whether they are blocks at all only the parser knows: see `are_blocks`.
pub fn find(text: &str) -> Vec<Directive> {
    let mut out = Vec::new();
    if !text.contains(":::") {
        return out;
    }
    let mut fence: Option<(char, usize)> = None;
    let mut open: Option<((usize, usize), usize)> = None;
    let (mut at, mut number, mut after_cr) = (0, 0, false);
    for line in text.split_inclusive(['\n', '\r']) {
        let start = at;
        at += line.len();
        if std::mem::replace(&mut after_cr, line.ends_with('\r')) && line == "\n" {
            continue;
        }
        number += 1;
        // The last line of a block: nothing but marks after those of quotes.
        let inner = line.trim_start_matches([' ', '\t', '>']);
        let ends = |mark: char, least: usize| {
            let marks = inner.trim_end();
            (marks.len() >= least && marks.chars().all(|c| c == mark)).then_some(marks.len())
        };
        if let Some((mark, length)) = fence {
            if ends(mark, length).is_some() {
                fence = None;
            }
            continue;
        }
        if let Some((from, first)) = open {
            if let Some(length) = ends(MARK, from.1) {
                let close = (start + line.len() - inner.len(), length);
                out.push(Directive { open: from, close, lines: (first, number) });
                open = None;
                continue;
            }
        }
        let content = content(line);
        let length = |mark: char| content.len() - content.trim_start_matches(mark).len();
        let marks = length(MARK);
        if marks >= SHORTEST && content[marks..].split_whitespace().next().is_some_and(|w| w.eq_ignore_ascii_case(WORD))
        {
            // One before it that has no end yet is a text.
            open = Some(((start + line.len() - content.len(), marks), number));
        } else if open.is_none() {
            let mark = ['`', '~'].into_iter().find(|m| length(*m) >= SHORTEST);
            fence = mark.map(|m| (m, length(m))).filter(|f| f.0 != '`' || !content[f.1..].contains('`'));
        }
    }
    out
}

/// A line without the marks of quotes, lists and definitions before its text.
fn content(line: &str) -> &str {
    let mut rest = line.trim_start_matches('\u{feff}');
    loop {
        rest = rest.trim_start_matches([' ', '\t', '>']);
        let digits = rest.len() - rest.trim_start_matches(|c: char| c.is_ascii_digit()).len();
        let after = match digits {
            0 => rest.strip_prefix(['-', '*', '+', ':']),
            1..=9 => rest[digits..].strip_prefix(['.', ')']),
            _ => None,
        };
        match after.filter(|a| a.starts_with([' ', '\t'])) {
            Some(after) => rest = after,
            None => return rest,
        }
    }
}

/// The text for the parser.
pub fn as_fences<'a>(text: &'a str, all: &[Directive]) -> Cow<'a, str> {
    let mut out = Cow::Borrowed(text);
    for (at, length) in all.iter().flat_map(|d| [d.open, d.close]) {
        out.to_mut().replace_range(at..at + length, &FENCE.to_string().repeat(length));
    }
    out
}

/// Those that the parser has taken for whole blocks. The others stand in code, in HTML, or partly outside of a list.
pub fn are_blocks(root: Node, all: &[Directive]) -> Vec<Directive> {
    let mut found = HashSet::new();
    for n in root.descendants() {
        let data = n.data.borrow();
        if matches!(&data.value, NodeValue::CodeBlock(c) if c.fenced && c.closed) {
            found.insert((data.sourcepos.start.line, data.sourcepos.end.line));
        }
    }
    all.iter().filter(|d| found.contains(&d.lines)).copied().collect()
}

/// Is it the last line of such a block?
pub fn is_end(line: &str) -> bool {
    line.len() >= SHORTEST && line.chars().all(|c| c == MARK)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parse::parse;
    use comrak::Arena;

    /// Texts of blocks of code.
    fn blocks(text: &str) -> Vec<String> {
        let arena = Arena::new();
        let root = parse(&arena, text);
        let code = |n: Node| match &n.data.borrow().value {
            NodeValue::CodeBlock(c) => Some(c.literal.clone()),
            _ => None,
        };
        root.descendants().filter_map(code).collect()
    }

    #[test]
    fn blocks_of_diagrams() {
        for text in [
            "::: mermaid\nA\n\n- B\n:::",
            ":::mermaid\nA\n\n- B\n:::\n",
            "a\n:::: Mermaid x\nA\n\n- B\n::::: \nb",
            "\u{feff}::: mermaid\r\nA\r\n\r\n- B\r\n:::\r\n",
            "::: mermaid\rA\r\r- B\r:::\r",
            "> ::: mermaid\n> A\n>\n> - B\n> :::\n",
            "1. - ::: mermaid\n     A\n\n     - B\n     :::\n",
            "```\n::: mermaid\n```\n\n::: mermaid\nA\n\n- B\n:::\n",
            // The first has no end.
            "::: mermaid\nx\n\n::: mermaid\nA\n\n- B\n:::\n",
        ] {
            let found = blocks(text);
            let last = found.last().unwrap_or_else(|| panic!("{text:?}")).replace("\r\n", "\n").replace('\r', "\n");
            assert_eq!(last, "A\n\n- B\n", "{text:?}");
        }
    }

    #[test]
    fn everything_else_stays_as_it_is() {
        for text in [
            "::: mermaid\nA",
            "::: mermaid\nA\n::\n",
            ":::: mermaid\nA\n:::\n",
            "::: mermaid\nA\n::: x\n",
            "::: warning\nA\n:::\n",
            "::: mermaids\nA\n:::\n",
            ":: mermaid\nA\n::\n",
            "a ::: mermaid\nA\n:::\n",
            // The end is not in the quote, not in the list.
            "> ::: mermaid\n> A\n\n:::\n",
            "- ::: mermaid\n  A\n\n:::\n",
            "<div>\n::: mermaid\nA\n:::\n</div>\n",
        ] {
            assert_eq!(blocks(text), [""; 0], "{text:?}");
        }
        // In code it is code, and what the parser is given instead is not seen.
        for fence in ["```", "~~~", "````"] {
            let inside = "::: mermaid\nA\n:::\n";
            assert_eq!(blocks(&format!("{fence}\n{inside}{fence}\n")), [inside], "{fence}");
        }
        assert_eq!(blocks("    ::: mermaid\n    A\n    :::\n"), ["::: mermaid\nA\n:::\n"]);
    }

    /// One wrong place does not take the others away.
    #[test]
    fn good_blocks_next_to_wrong_ones() {
        let text = "> ::: mermaid\n> A\n\n:::\n\n<div>\n::: mermaid\nB\n:::\n</div>\n\n::: mermaid\nC\n:::\n";
        assert_eq!(blocks(text), ["C\n"]);
    }
}
