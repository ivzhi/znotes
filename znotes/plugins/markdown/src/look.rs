//! The room of the text formatted in place. The numbers are those of `assets/page.css`, so that a document takes the same
//! place in both modes; the tests compare them. All of them are in em of the text, except where points are named.

use znotes_plugin::sys::{ZN_COLOR_NONE, ZN_COLOR_QUOTE_BAR};
use znotes_plugin::Layout;

/// Height of a row of text.
pub const LINE: f32 = 1.55;
/// Under a paragraph, a list, a table, a quote and a block of code.
pub const GAP: f32 = 0.9;

/// Every level of headings has its size.
pub const HEADINGS: [f32; 6] = [2.0, 1.5, 1.25, 1.0, 0.9, 0.85];
/// The sizes in znotes without `decorations.layout`, where nothing else tells a small heading from bold text.
pub const OLD_HEADINGS: [f32; 6] = [1.7, 1.45, 1.3, 1.2, 1.1, 1.0];
/// Of a heading, in em of its own size.
pub const HEADING_LINE: f32 = 1.25;
pub const HEADING_ABOVE: f32 = 1.2;
pub const HEADING_BELOW: f32 = 0.6;
/// The line under the headings of these levels, and how far it is from the text.
pub const RULED: u8 = 2;
pub const HEADING_PAD: f32 = 0.25;
/// In points.
pub const HEADING_RULE: f32 = 1.0;

/// Around the paragraphs of a list with empty lines between its items.
pub const LOOSE: f32 = 0.4;
/// Under a definition.
pub const DETAILS: f32 = 0.4;
/// From the text around to the text of a list item, a definition and a footnote. Its mark is in between.
pub const ITEM_INDENT: f32 = 1.8;
pub const DETAILS_INDENT: f32 = 1.8;
pub const NOTE_INDENT: f32 = 1.4;
/// Marks of lists inside each other, as browsers draw them. Deeper ones have the last.
pub const BULLETS: [&str; 3] = ["•", "◦", "▪"];
/// Under the name of an alert.
pub const ALERT_TITLE: f32 = 0.4;
pub const QUOTE_PAD: f32 = 1.0;
/// In points; znotes draws it so.
pub const QUOTE_BAR: f32 = 3.0;

/// Above and below `---`, and its thickness in points.
pub const RULE_GAP: f32 = 1.5;
pub const RULE: f32 = 2.0;
/// The part of `RULE_GAP` that belongs to the row of the line: so much is left for an empty line.
pub const RULE_ROW: f32 = RULE_GAP - GAP;

/// Size of the text of code, in a line and in a block. What follows is about blocks, in em of it; znotes itself draws the
/// background of code in a line and the cells of tables (`PageLook` in its sources, with the same test).
pub const CODE: f32 = 0.92;
pub const CODE_LINE: f32 = 1.45;
pub const CODE_PAD: (f32, f32) = (0.8, 1.0);
/// In points.
pub const CODE_RADIUS: f32 = 6.0;

/// Whole lines that are laid out together, and what is above them.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Lines {
    pub of: Of,
    pub above: f32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Of {
    Text,
    Heading(u8),
    Rule,
    /// An empty line. The first one after a text is the distance to the next text.
    Blank {
        first: bool,
    },
    /// Only what is above: the lines are laid out by the blocks inside.
    Nothing,
}

/// A list item, a definition or a footnote; or only a line inside of them that does not start at the edge of the window.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Hang {
    /// From the text around.
    pub indent: f32,
    /// So many UTF-16 units from the start of the line are to the left of its text.
    pub chars: u32,
}

pub fn hang(h: Hang) -> Layout {
    Layout { indent: h.indent, hang: h.chars, ..Layout::default() }
}

pub fn heading(level: u8) -> usize {
    usize::from(level.clamp(1, 6)) - 1
}

/// `font`: size of the text in points.
pub fn lines(l: Lines, font: f32) -> Layout {
    let all = Layout { space_before: l.above, ..Layout::default() };
    match l.of {
        Of::Nothing => all,
        Of::Text => Layout { line_height: LINE, ..all },
        Of::Blank { first } => Layout { empty_height: if first { GAP } else { LINE }, line_height: LINE, ..all },
        Of::Rule => Layout { line_height: 2.0 * RULE_ROW + RULE / font.max(1.0), rule_width: RULE, ..all },
        Of::Heading(level) => {
            let size = HEADINGS[heading(level)];
            let all = Layout { line_height: HEADING_LINE * size, ..all };
            if level > RULED {
                return all;
            }
            Layout { rule: ZN_COLOR_QUOTE_BAR, rule_gap: HEADING_PAD * size, rule_width: HEADING_RULE, ..all }
        }
    }
}

/// What a quote takes from the width of its text, in points.
pub fn around_quote(font: f64) -> f64 {
    f64::from(QUOTE_BAR) + 2.0 * f64::from(QUOTE_PAD) * font
}

pub fn quote() -> Layout {
    Layout { pad_x: QUOTE_PAD, ..Layout::default() }
}

pub fn code() -> Layout {
    let (y, x) = CODE_PAD;
    // An empty line of code may have only the hidden mark of a quote.
    let line = CODE_LINE * CODE;
    let (pad_x, pad_y) = (x * CODE, y * CODE);
    Layout { line_height: line, empty_height: line, pad_x, pad_y, corner_radius: CODE_RADIUS, ..Layout::default() }
}

const _: () = assert!(ZN_COLOR_NONE == 0, "a layout without a line under it");

#[cfg(test)]
mod tests {
    use super::*;

    const CSS: &str = include_str!("../assets/page.css");

    /// The value of a property in the rule with exactly this selector.
    fn css(selector: &str, property: &str) -> &'static str {
        let rule = |r: &'static str| {
            let (names, body) = r.rsplit_once('{')?;
            let names = names.rsplit_once("*/").map_or(names, |n| n.1).trim();
            (names == selector).then(|| {
                body.split(';').filter_map(|d| d.split_once(':')).find(|d| d.0.trim() == property).map(|d| d.1.trim())
            })?
        };
        let found: Vec<_> = CSS.split('}').filter_map(rule).collect();
        assert_eq!(found.len(), 1, "{property} of {selector}");
        found[0]
    }

    /// Lengths in em, in px and plain numbers.
    fn numbers(selector: &str, property: &str) -> Vec<f32> {
        let number =
            |v: &str| v.trim_end_matches("em").trim_end_matches("px").parse().unwrap_or_else(|_| panic!("{v}"));
        css(selector, property).split_whitespace().map(number).collect()
    }

    #[test]
    fn the_page_has_the_same_numbers() {
        let line = css("body", "font").split(['/', ' ']).nth(1).unwrap();
        assert_eq!(line.parse(), Ok(LINE));
        let blocks = "p, ul, ol, dl, table, pre, blockquote, details";
        assert_eq!(numbers(blocks, "margin"), [0.0, 0.0, GAP]);

        let all = "h1, h2, h3, h4, h5, h6";
        assert_eq!(numbers(all, "margin"), [HEADING_ABOVE, 0.0, HEADING_BELOW]);
        assert_eq!(numbers(all, "line-height"), [HEADING_LINE]);
        assert_eq!(css(all, "font-weight"), "600");
        for (i, size) in HEADINGS.iter().enumerate() {
            assert_eq!(numbers(&format!("h{}", i + 1), "font-size"), [*size]);
        }
        assert_eq!(css("h6", "color"), "var(--dim)");
        assert_eq!(RULED, 2);
        assert_eq!(numbers("h1, h2", "padding-bottom"), [HEADING_PAD]);
        assert_eq!(css("h1, h2", "border-bottom"), format!("{HEADING_RULE}px solid var(--line)"));

        assert_eq!(numbers("li > p", "margin"), [LOOSE, 0.0]);
        assert_eq!(css("li > ul, li > ol", "margin"), "0");
        assert_eq!(numbers("dd", "margin"), [0.0, 0.0, DETAILS, DETAILS_INDENT]);
        assert_eq!(numbers("ul, ol", "padding-left"), [ITEM_INDENT]);
        assert_eq!(numbers("[data-note]", "padding-left"), [NOTE_INDENT]);
        // The number is to the left of the text, and a task has a check box instead of the mark.
        assert_eq!(numbers("[data-note] > p:first-child > sup:first-child", "margin-left"), [-NOTE_INDENT]);
        assert_eq!(css("li.task", "list-style"), "none");
        assert_eq!(numbers(".alert-title", "margin-bottom"), [ALERT_TITLE]);
        assert_eq!(css(".alert-title", "font-weight"), "600");
        assert_eq!(numbers("blockquote", "padding"), [0.0, QUOTE_PAD]);
        assert_eq!(css("blockquote", "border-left"), format!("{QUOTE_BAR}px solid var(--line)"));
        assert_eq!(css("blockquote", "color"), "var(--dim)");
        assert_eq!(numbers("blockquote > :last-child, li > :last-child, dd > :last-child", "margin-bottom"), [0.0]);

        assert_eq!(numbers("hr", "margin"), [RULE_GAP, 0.0]);
        assert_eq!(css("hr", "border-top"), format!("{RULE}px solid var(--line)"));

        assert_eq!(numbers("code, kbd, samp, pre", "font-size"), [CODE]);
        assert_eq!(numbers("pre", "padding"), [CODE_PAD.0, CODE_PAD.1]);
        assert_eq!(numbers("pre", "line-height"), [CODE_LINE]);
        assert_eq!(numbers("pre", "border-radius"), [CODE_RADIUS]);
    }
}
