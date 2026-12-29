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

/// Blocks that have an end, but for those that start on a line of `not`. Whether they are blocks at all only the parser
/// knows: see `parse`.
fn find(text: &str, not: impl Fn(usize) -> bool) -> Vec<Directive> {
    let mut out = Vec::new();
    let mut open: Option<((usize, usize), usize)> = None;
    let (mut at, mut number, mut after_cr) = (0, 0, false);
    for line in text.split_inclusive(['\n', '\r']) {
        let start = at;
        at += line.len();
        if std::mem::replace(&mut after_cr, line.ends_with('\r')) && line == "\n" {
            continue;
        }
        number += 1;
        if let Some((from, first)) = open {
            // The last line of a block: nothing but marks after those of quotes.
            let inner = line.trim_start_matches([' ', '\t', '>']);
            let marks = inner.trim_end();
            if marks.len() >= from.1 && is_end(marks) {
                let close = (start + line.len() - inner.len(), marks.len());
                out.push(Directive { open: from, close, lines: (first, number) });
                open = None;
                continue;
            }
        }
        let content = content(line);
        let marks = content.len() - content.trim_start_matches(MARK).len();
        if marks < SHORTEST {
            continue;
        }
        if let Some(word) = content[marks..].split_whitespace().next() {
            // Whatever block starts here, one before it has no end: it is a text.
            let its = ((start + line.len() - content.len(), marks), number);
            open = (word.eq_ignore_ascii_case(WORD) && !not(number)).then_some(its);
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

/// How many of them, from the first one, the parser has taken for whole blocks.
fn are_blocks(root: Node, all: &[Directive]) -> usize {
    if all.is_empty() {
        return 0;
    }
    let mut found = HashSet::new();
    for n in root.descendants() {
        let data = n.data.borrow();
        if matches!(&data.value, NodeValue::CodeBlock(c) if c.fenced && c.closed) {
            found.insert((data.sourcepos.start.line, data.sourcepos.end.line));
        }
    }
    all.iter().take_while(|d| found.contains(&d.lines)).count()
}

/// Whether the parser has read all of them as blocks.
pub fn are_all_blocks(root: Node, all: &[Directive]) -> bool {
    are_blocks(root, all) == all.len()
}

/// Lines where no block can start: they are in code or in HTML.
fn taken(root: Node) -> HashSet<usize> {
    let mut out = HashSet::new();
    for n in root.descendants() {
        let data = n.data.borrow();
        let its = data.sourcepos;
        match &data.value {
            NodeValue::CodeBlock(c) => out.extend(its.start.line + usize::from(c.fenced)..=its.end.line),
            NodeValue::HtmlBlock(_) => out.extend(its.start.line..=its.end.line),
            _ => {}
        }
    }
    out
}

/// So many times the parser looks for these blocks in a document, whatever is in it.
const LOOKS: usize = 12;

/// These blocks of the document. `look` shows a tree of a text, which is dropped then. A block that is none hides from
/// the parser what stands after it. So only the first wrong one is taken away at a time, and the parser says where code
/// is without it.
pub fn blocks(text: &str, look: impl Fn(&str, &mut dyn FnMut(Node))) -> Vec<Directive> {
    if !text.contains(":::") {
        return Vec::new();
    }
    let see = |all: &[Directive]| {
        let mut seen = (0, HashSet::new());
        look(&as_fences(text, all), &mut |root| seen = (are_blocks(root, all), taken(root)));
        seen
    };
    let (mut wrong, mut code) = (HashSet::new(), HashSet::new());
    let mut all = find(text, |_| false);
    let mut left = LOOKS;
    while left > 0 && !all.is_empty() {
        left -= 1;
        let (good, seen) = see(&all);
        let first = all.get(good).map(|d| d.lines.0);
        match first {
            Some(line) => {
                wrong.insert(line);
                all.truncate(good);
                if left == 0 {
                    break;
                }
                // In code there may be more of them.
                if seen.contains(&line) {
                    left -= 1;
                    code = see(&all).1;
                }
            }
            None if code.is_empty() => break,
            // What stands in blocks that were not known yet has been read as Markdown, so there was less code than it said.
            None => code = seen,
        }
        let again = find(text, |line| wrong.contains(&line) || code.contains(&line));
        if first.is_none() && again == all {
            break;
        }
        if left == 0 {
            // Only those that are blocks for sure.
            break;
        }
        all = again;
    }
    all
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
            "::: mermaid\nx\n\n::: warning\ny\n:::\n\n::: mermaid\nA\n\n- B\n:::\n",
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
            // The end is of the other one.
            "::: mermaid\nA\n\n# Head\n\n::: warning\nhello\n:::\n",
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
        let good = "::: mermaid\nC\n:::\n";
        for (wrong, code) in [
            ("> ::: mermaid\n> A\n\n:::\n", vec![]),
            ("- ::: mermaid\n  A\n\n:::\n", vec![]),
            ("<div>\n::: mermaid\nB\n:::\n</div>\n", vec![]),
            ("::: mermaid\nA\n\n::: warning\nB\n:::\n", vec![]),
            // Code that ends with its list or quote.
            ("- ```\n  code\n", vec!["code\n"]),
            ("> ```\n> code\n", vec!["code\n"]),
            ("- ```\n  ::: mermaid\n  A\n", vec!["::: mermaid\nA\n"]),
            // No fence.
            ("    ```\n", vec!["```\n"]),
            ("a\n    ```\n", vec![]),
        ] {
            let all = [&code[..], &["C\n"]].concat();
            // The empty line after it may be of the code too.
            let found = |text: &str| blocks(text).iter().map(|b| b.replace("\n\n", "\n")).collect::<Vec<_>>();
            assert_eq!(found(&format!("{wrong}\n{good}")), all, "{wrong:?}");
            let twice = format!("{wrong}\n{good}\n{wrong}\n{good}");
            assert_eq!(found(&twice), [&all[..], &all[..]].concat(), "{wrong:?}");
        }
        // All that stand in code are left out at once, however many there are.
        let example = format!("```\n{good}```\n\n");
        let found = blocks(&format!("> ::: mermaid\n> A\n\n{}{good}", example.repeat(50)));
        assert!(found.len() == 51 && found[50] == "C\n", "{found:?}");
        // The parser finds a fence in the first one until it is known to be a block.
        let text = format!("> ::: mermaid\n> A\n\n:::\n\n::: mermaid\n```\nB\n:::\n\n{good}");
        assert_eq!(blocks(&text), ["```\nB\n", "C\n"]);
        // There are more wrong ones than it is looked at: what has been found stays.
        let text = format!("{good}\n{}", "> ::: mermaid\n> A\n\n:::\n\n".repeat(20));
        assert_eq!(blocks(&text), ["C\n"]);
    }
}
