//! The room between the blocks of a document formatted in place: the margins of `assets/page.css`, collapsed as a browser
//! does it, less the empty lines that are there already.

use crate::look::{self, Lines, Of};
use crate::parse::SourceMap;
use comrak::nodes::{AstNode, NodeValue};
use core::ops::Range;

type Bytes = Range<usize>;
type Node<'a> = &'a AstNode<'a>;

/// What a line may be a part of: a paragraph, a heading and the like, with the margins it has together with what is
/// around it.
struct Leaf {
    /// Of the lines.
    first: usize,
    last: usize,
    start: usize,
    of: Of,
    above: f32,
    below: f32,
    /// So much of both is in its own row.
    inside: f32,
    /// Where the outermost quote that starts with it is.
    quote: Option<Bytes>,
}

/// Lines of the whole text, the outer ones first where they start in one place. `ends`: of the lines, without their breaks.
/// `is_blank`: there is nothing in a line but marks of quotes and spaces.
pub fn rows<'a>(
    root: Node<'a>,
    map: &SourceMap,
    ends: &[usize],
    is_blank: impl Fn(usize) -> bool,
) -> Vec<(Bytes, Lines)> {
    let mut leaves = leaves(root, map, ends);
    leaves.sort_by_key(|l| l.start);
    let mut out = Vec::new();
    let mut line = 0;
    // Under the text before.
    let mut below: Option<(f32, f32)> = None;
    let mut blanks = 0;
    let mut leaves = leaves.into_iter().peekable();
    while line < ends.len() {
        // One may start in the last line of another: a paragraph after a definition that is hidden.
        while leaves.next_if(|l| l.last < line).is_some() {}
        let start = map.lines[line];
        let leaf = match leaves.next_if(|l| l.first <= line) {
            Some(l) => l,
            None if is_blank(line) => {
                let end = map.lines.get(line + 1).copied().unwrap_or(ends[line]);
                let first = blanks == 0 && below.is_some();
                out.push((start..end, Lines { of: Of::Blank { first }, above: 0.0 }));
                blanks += 1;
                line += 1;
                continue;
            }
            None => {
                // Something the document does not show, like the address of a link by itself.
                let next = leaves.peek().map_or(ends.len(), |l| l.first);
                let last = (line..next).take_while(|l| !is_blank(*l)).last().unwrap_or(line);
                Leaf { first: line, last, start, of: Of::Text, above: 0.0, below: look::GAP, inside: 0.0, quote: None }
            }
        };
        let gap = below.map_or(0.0, |(below, inside)| {
            let there = if blanks > 0 { look::GAP } else { 0.0 };
            (below.max(leaf.above) - inside - leaf.inside - there).max(0.0)
        });
        // A quote starts below the gap, too.
        let above = match leaf.quote {
            Some(quote) if gap > 0.0 => {
                out.push((quote, Lines { of: Of::Nothing, above: gap }));
                0.0
            }
            _ => gap,
        };
        out.push((leaf.start..ends[leaf.last], Lines { of: leaf.of, above }));
        below = Some((leaf.below, leaf.inside));
        blanks = 0;
        line = leaf.last.max(line) + 1;
    }
    out
}

fn leaves<'a>(root: Node<'a>, map: &SourceMap, ends: &[usize]) -> Vec<Leaf> {
    let mut out = Vec::new();
    let end = ends.last().copied().unwrap_or_default();
    // With the margins and the quote of what is around, where they fall together.
    let mut nodes: Vec<(Node<'a>, f32, f32, Option<Bytes>)> = vec![(root, 0.0, 0.0, None)];
    while let Some((node, above, below, quote)) = nodes.pop() {
        let data = node.data.borrow();
        let (own_above, own_below) = margins(node);
        let (mut above, below) = (above.max(own_above), below.max(own_below));
        let bytes = map.bytes(data.sourcepos);
        let bytes = bytes.start.min(end)..bytes.end.min(end);
        let line_at = |at: usize| map.lines.partition_point(|l| *l <= at).max(1) - 1;
        let (first, mut last) = (line_at(bytes.start), line_at(bytes.end.max(bytes.start + 1) - 1));
        while last > first && ends[last] == map.lines[last] {
            last -= 1;
        }
        let is_quote = matches!(data.value, NodeValue::BlockQuote | NodeValue::Alert(_));
        let mut quote = quote.or(is_quote.then(|| bytes.start..ends[last].max(bytes.start)));
        let leaf = |of, last, above, below, quote| {
            let inside = if of == Of::Rule { look::RULE_ROW } else { 0.0 };
            Leaf { first, last, start: bytes.start, of, above, below, inside, quote }
        };
        let mut children: Vec<Node<'a>> = Vec::new();
        match &data.value {
            NodeValue::Heading(h) => out.push(leaf(Of::Heading(h.level), last, above, below, quote.take())),
            NodeValue::ThematicBreak(_) => out.push(leaf(Of::Rule, first, above, below, quote.take())),
            NodeValue::Document
            | NodeValue::BlockQuote
            | NodeValue::Alert(_)
            | NodeValue::List(_)
            | NodeValue::Item(_)
            | NodeValue::TaskItem(_)
            | NodeValue::DescriptionList
            | NodeValue::DescriptionItem(_)
            | NodeValue::DescriptionTerm
            | NodeValue::DescriptionDetails
            | NodeValue::FootnoteDefinition(_) => {
                children = node.children().collect();
                if matches!(data.value, NodeValue::Alert(_)) {
                    // Its name is not a node.
                    let below = if children.is_empty() { below } else { look::ALERT_TITLE };
                    out.push(leaf(Of::Text, first, above, below, quote.take()));
                    above = 0.0;
                } else if children.is_empty() && !matches!(data.value, NodeValue::Document) {
                    out.push(leaf(Of::Text, last, above, below, quote.take()));
                }
            }
            _ => out.push(leaf(Of::Text, last, above, below, quote.take())),
        }
        let count = children.len();
        for (i, child) in children.into_iter().enumerate().rev() {
            let above = if i == 0 { above } else { 0.0 };
            let below = if i + 1 == count { below } else { 0.0 };
            nodes.push((child, above, below, quote.clone().filter(|_| i == 0)));
        }
    }
    out
}

/// Of a node by itself, as in `page.css`.
fn margins<'a>(node: Node<'a>) -> (f32, f32) {
    let parent = node.parent();
    let in_item = parent.is_some_and(|p| matches!(p.data.borrow().value, NodeValue::Item(_) | NodeValue::TaskItem(_)));
    let (above, below) = match &node.data.borrow().value {
        NodeValue::Heading(h) => {
            let size = look::HEADINGS[look::heading(h.level)];
            (look::HEADING_ABOVE * size, look::HEADING_BELOW * size)
        }
        NodeValue::ThematicBreak(_) => (look::RULE_GAP, look::RULE_GAP),
        NodeValue::Paragraph if is_tight(node) => (0.0, 0.0),
        NodeValue::Paragraph if in_item => (look::LOOSE, look::LOOSE),
        NodeValue::List(_) if in_item => (0.0, 0.0),
        NodeValue::DescriptionDetails => (0.0, look::DETAILS),
        // In em of its own text.
        NodeValue::CodeBlock(_) => (0.0, look::GAP * look::CODE),
        NodeValue::Document
        | NodeValue::Item(_)
        | NodeValue::TaskItem(_)
        | NodeValue::DescriptionItem(_)
        | NodeValue::DescriptionTerm
        | NodeValue::FootnoteDefinition(_) => (0.0, 0.0),
        _ => (0.0, look::GAP),
    };
    let is_last = node.next_sibling().is_none()
        && parent.is_some_and(|p| {
            matches!(
                p.data.borrow().value,
                NodeValue::BlockQuote
                    | NodeValue::Alert(_)
                    | NodeValue::Item(_)
                    | NodeValue::TaskItem(_)
                    | NodeValue::DescriptionDetails
            )
        });
    (above, if is_last { 0.0 } else { below })
}

/// The same as in `html.rs`: such a paragraph has no `<p>`.
fn is_tight<'a>(paragraph: Node<'a>) -> bool {
    let Some(parent) = paragraph.parent() else { return false };
    let around = parent.parent();
    let of = |f: &dyn Fn(&NodeValue) -> bool| around.is_some_and(|a| f(&a.data.borrow().value));
    let value = &parent.data.borrow().value;
    match value {
        NodeValue::DescriptionTerm => true,
        NodeValue::DescriptionDetails => of(&|v| matches!(v, NodeValue::DescriptionItem(i) if i.tight)),
        NodeValue::Item(_) | NodeValue::TaskItem(_) => of(&|v| matches!(v, NodeValue::List(l) if l.tight)),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decorate::{decorations, What};
    use crate::look::{ALERT_TITLE, CODE, GAP, HEADING_ABOVE, HEADING_BELOW, LOOSE, RULE_GAP, RULE_ROW};

    /// Every line of the text as `kind+space`, `.` for the first empty one and `:` for the others.
    #[track_caller]
    fn check(text: &str, want: &[(&str, f32)]) {
        for eol in ["\n", "\r\n", "\r"] {
            let text = text.replace('\n', eol);
            let found: Vec<(String, f32)> = decorations(&text)
                .into_iter()
                .filter_map(|d| match d.what {
                    What::Lines(l) => Some(l),
                    _ => None,
                })
                .map(|l| {
                    let kind = match l.of {
                        Of::Text => "text".to_string(),
                        Of::Heading(level) => format!("h{level}"),
                        Of::Rule => "rule".to_string(),
                        Of::Blank { first } => if first { "." } else { ":" }.to_string(),
                        Of::Nothing => "quote".to_string(),
                    };
                    (kind, l.above)
                })
                .collect();
            let same = found.len() == want.len()
                && found.iter().zip(want).all(|(f, w)| f.0 == w.0 && (f.1 - w.1).abs() < 0.001);
            assert!(same, "{text:?}\n{found:?}\n{want:?}");
        }
    }

    #[test]
    fn an_empty_line_is_a_part_of_the_gap() {
        check("a\nb\n\nc", &[("text", 0.0), (".", 0.0), ("text", 0.0)]);
        check(
            "\n\na\n\n\n\nb\n",
            &[(":", 0.0), (":", 0.0), ("text", 0.0), (".", 0.0), (":", 0.0), (":", 0.0), ("text", 0.0)],
        );
        check("  \na\n \t\nb", &[(":", 0.0), ("text", 0.0), (".", 0.0), ("text", 0.0)]);
        check("", &[]);
    }

    #[test]
    fn headings_and_rules() {
        check(
            "# a\n\nb\n\n## c\nd\n\n### e\n\nf",
            &[
                ("h1", 0.0),
                (".", 0.0),
                ("text", 2.0 * HEADING_BELOW - GAP),
                (".", 0.0),
                ("h2", 1.5 * HEADING_ABOVE - GAP),
                ("text", 1.5 * HEADING_BELOW),
                (".", 0.0),
                ("h3", 1.25 * HEADING_ABOVE - GAP),
                (".", 0.0),
                // The plan: an empty line is higher than what the page has here.
                ("text", 0.0),
            ],
        );
        check("a\n===\nb", &[("h1", 0.0), ("text", 2.0 * HEADING_BELOW)]);
        check("a\n\n---\n\n# b", &[("text", 0.0), (".", 0.0), ("rule", 0.0), (".", 0.0), ("h1", 2.4 - RULE_ROW - GAP)]);
        check("***\na\n***", &[("rule", 0.0), ("text", RULE_GAP - RULE_ROW), ("rule", RULE_GAP - RULE_ROW)]);
    }

    #[test]
    fn lists() {
        check(
            "a\n- b\n  - c\n- d\n\ne",
            &[("text", 0.0), ("text", GAP), ("text", 0.0), ("text", 0.0), (".", 0.0), ("text", 0.0)],
        );
        check("- a\n\n- b\n  c\n\n  d", &[("text", 0.0), (".", 0.0), ("text", 0.0), (".", 0.0), ("text", 0.0)]);
        check("1. a\n\n   b\n2. c\n# d", &[("text", 0.0), (".", 0.0), ("text", 0.0), ("text", LOOSE), ("h1", 2.4)]);
        check("- a\n-\n- b", &[("text", 0.0), ("text", 0.0), ("text", 0.0)]);
        check("a\n: b\n: c\n\nd", &[("text", 0.0), ("text", 0.0), ("text", 0.4), (".", 0.0), ("text", 0.0)]);
    }

    #[test]
    fn quotes_code_and_tables() {
        // The space is outside of the quote that starts there.
        check(
            "# a\n> b\n>\n> > c\n\nd",
            &[("h1", 0.0), ("quote", 1.2), ("text", 0.0), (".", 0.0), ("text", 0.0), (".", 0.0), ("text", 0.0)],
        );
        check("> a\n> # b\n> # c", &[("text", 0.0), ("h1", 2.4), ("h1", 2.4)]);
        check(
            "> [!NOTE]\n> a\n>\n> b\nc\n\nd",
            &[("text", 0.0), ("text", ALERT_TITLE), (".", 0.0), ("text", 0.0), (".", 0.0), ("text", 0.0)],
        );
        check("a\n```\n\n\nb\n```\nc", &[("text", 0.0), ("text", GAP), ("text", GAP * CODE)]);
        check(
            "a\n\n|b|\n|-|\n|c|\n\n    d\n\n    e\n",
            &[("text", 0.0), (".", 0.0), ("text", 0.0), (".", 0.0), ("text", 0.0)],
        );
    }

    #[test]
    fn what_the_document_does_not_show() {
        check("[a]: b\n[c]: d\n\ne", &[("text", 0.0), (".", 0.0), ("text", 0.0)]);
        check("a[^1]\n\n[^1]: b\n\nc", &[("text", 0.0), (".", 0.0), ("text", 0.0), (".", 0.0), ("text", 0.0)]);
        check("---\na: b\n\nc: d\n---\ne", &[("text", 0.0), ("text", GAP)]);
    }

    #[test]
    fn a_deep_document_does_not_take_the_stack() {
        assert!(!decorations(&format!("{}a", "> ".repeat(5_000))).is_empty());
    }
}
