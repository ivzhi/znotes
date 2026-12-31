//! Blocks `dsl`: many languages are called so, and only a block that starts with `workspace` is a diagram. One that has
//! been a diagram stays it while its fences and its label are there, whatever is typed in it: an error has to be seen as
//! an error. So the tab remembers where such blocks start.

use crate::html::code_language;
use crate::parse::line_starts;
use crate::structurizr_text::is_structurizr;
use comrak::nodes::{Node, NodeValue};
use std::time::{Duration, Instant};
use znotes_plugin::Range16;

const LABEL: &str = "dsl";
/// What the label of a diagram is read as.
const KNOWN: &str = "structurizr-dsl";

/// A text is asked whether it is one of Structurizr after such a pause in typing: `workspace` may be a part of a word.
pub const PAUSE: Duration = Duration::from_millis(500);

/// Goes to the parser with a text and comes back.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Fences {
    /// Where the lines with the fences of diagrams start, in UTF-16 units.
    pub known: Vec<u32>,
    /// Blocks may become diagrams now: nobody is typing.
    pub fresh: bool,
    /// There are blocks that will, after a pause.
    pub wait: bool,
}

impl Fences {
    /// For a text nobody has typed in.
    #[cfg(test)]
    pub fn new() -> Fences {
        Fences { fresh: true, ..Fences::default() }
    }

    /// Makes the blocks of the document `text` that are diagrams look like ones of Structurizr.
    pub fn settle(&mut self, root: Node, text: &str) {
        self.wait = false;
        let old = std::mem::take(&mut self.known);
        if !text.as_bytes().windows(LABEL.len()).any(|w| w.eq_ignore_ascii_case(LABEL.as_bytes())) {
            return;
        }
        let mut starts = Vec::new();
        // The last line that has been found: bytes and units before it.
        let mut at = (0, 0);
        for node in root.descendants() {
            let mut data = node.data.borrow_mut();
            let line = data.sourcepos.start.line.saturating_sub(1);
            let NodeValue::CodeBlock(block) = &mut data.value else { continue };
            if !block.fenced || !block.closed || !code_language(block).eq_ignore_ascii_case(LABEL) {
                continue;
            }
            if starts.is_empty() {
                starts = line_starts(text);
            }
            let Some(&start) = starts.get(line) else { continue };
            // In the order of the document, but for footnotes.
            if start < at.0 {
                at = (0, 0);
            }
            let units = at.1 + text[at.0..start].encode_utf16().count() as u32;
            at = (start, units);
            if !old.contains(&units) {
                if !is_structurizr(&block.literal) {
                    continue;
                }
                if !self.fresh {
                    self.wait = true;
                    continue;
                }
            }
            self.known.push(units);
            let rest = block.info.trim_start().get(LABEL.len()..).unwrap_or("").to_string();
            block.info = format!("{KNOWN}{rest}");
        }
    }
}

/// What a tab knows about its texts in `dsl`: its blocks, and when something was typed.
#[derive(Default)]
pub struct Dsl {
    known: Vec<u32>,
    typed: Option<Instant>,
    /// The number of the timer for the end of a pause; 0: there is none.
    pub timer: u64,
}

impl Dsl {
    /// `length`: of the new text in place of `range`.
    pub fn edited(&mut self, range: Range16, length: u32) {
        self.typed = Some(Instant::now());
        // The start of a line that is gone: another line is there now.
        self.known.retain(|at| *at < range.start || *at >= range.end());
        self.known.iter_mut().filter(|at| **at >= range.end()).for_each(|at| *at = *at - range.len + length);
    }

    /// How long typing has to stop yet.
    pub fn rest(&self) -> Option<Duration> {
        self.typed.and_then(|t| PAUSE.checked_sub(t.elapsed())).filter(|d| !d.is_zero())
    }

    /// For the parser.
    pub fn fences(&self) -> Fences {
        Fences { known: self.known.clone(), fresh: self.rest().is_none(), wait: false }
    }

    /// What the parser has found in the text as it is now.
    pub fn found(&mut self, fences: Fences) {
        self.known = fences.known;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::html::{render_with, view_blocks};

    fn diagrams(text: &str, fences: &mut Fences) -> Vec<String> {
        let html: String = render_with(text, fences).into_iter().map(|s| s.html).collect();
        assert_eq!(html.matches("<zn-diagram").count(), view_blocks(text, &mut fences.clone()).len(), "{html}");
        view_blocks(text, fences)
    }

    #[test]
    fn a_block_is_known_by_its_text() {
        let text = "я😀\n\n```dsl\nworkspace {\n}\n```\n\n```dsl\nDefinitionBlock\n```\n\n> ~~~ DSL a\n> // b\n> workspace\n> ~~~\n\n```dsl\nworkspace\n";
        let mut fences = Fences::new();
        assert_eq!(diagrams(text, &mut fences), ["workspace {\n}\n", "// b\nworkspace\n"]);
        let at = |what: &str| text[..text.find(what).unwrap()].encode_utf16().count() as u32;
        assert_eq!(fences.known, [at("```dsl"), at("> ~~~")]);
        // Without a label, and with that of Structurizr, nothing has to be known.
        for text in ["```\nworkspace\n```\n", "```structurizr\nmodel\n```\n"] {
            let mut fences = Fences::new();
            diagrams(text, &mut fences);
            assert_eq!(fences.known, [0; 0]);
        }
    }

    #[test]
    fn it_becomes_a_diagram_after_a_pause_and_stays_it() {
        let text = |body: &str| format!("a\n\n```dsl\n{body}\n```\n");
        let mut typing = Fences::default();
        assert_eq!(diagrams(&text("workspace"), &mut typing), [""; 0]);
        assert!(typing.wait);
        let mut fences = Fences::new();
        assert_eq!(diagrams(&text("workspace"), &mut fences).len(), 1);
        // With an error, also while something is typed.
        fences.fresh = false;
        assert_eq!(diagrams(&text("workspac"), &mut fences), ["workspac\n"]);
        // Nothing to draw, but it is the same block.
        assert_eq!(diagrams(&text(""), &mut fences), [""; 0]);
        assert_eq!(diagrams(&text("w"), &mut fences).len(), 1);
        for other in ["a\n\n```dsm\nw\n```\n", "a\n\n```dsl\nw\n"] {
            let mut fences = fences.clone();
            assert_eq!(diagrams(other, &mut fences), [""; 0]);
            assert_eq!((fences.known.len(), fences.wait), (0, false), "{other}");
        }
    }

    #[test]
    fn places_move_with_the_text() {
        let after = |range: (u32, u32), length: u32| {
            let mut dsl = Dsl { known: vec![10, 50], ..Dsl::default() };
            dsl.edited(Range16::new(range.0, range.1), length);
            dsl.known
        };
        assert_eq!(after((0, 0), 3), [13, 53]);
        assert_eq!(after((10, 0), 1), [11, 51]);
        assert_eq!(after((12, 5), 0), [10, 45]);
        assert_eq!(after((5, 5), 0), [5, 45]);
        assert_eq!(after((5, 6), 1), [45]);
        assert_eq!(after((0, 100), 100), [0; 0]);
        assert_eq!(after((60, 0), 5), [10, 50]);
    }

    #[test]
    fn a_pause_is_waited_for_only_after_typing() {
        let mut dsl = Dsl::default();
        assert!(dsl.fences().fresh);
        dsl.edited(Range16::new(0, 0), 1);
        assert!(!dsl.fences().fresh && dsl.rest().is_some_and(|r| r <= PAUSE));
        dsl.typed = Instant::now().checked_sub(PAUSE);
        assert!(dsl.fences().fresh);
    }
}
