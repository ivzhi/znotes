//! The toolbox above the formatted text: its buttons and commands, and which of them are pressed or have nothing to do.
//! What they do is in `edits`; the windows of links and images are in `forms`.

use crate::app::App;
use crate::edits::{Button, Change, List, Page, Style};
use crate::modes::Mode;
use crate::strings::{self, Text};
use znotes_plugin::*;

/// The number of heading levels, plain text included.
const LEVELS: usize = 7;
/// A choice in the list of headings runs `heading:<level>`; `heading-<level>` is the command of the menu.
const HEADING: &str = "heading";

struct Item {
    button: Button,
    /// Of the command and of the button.
    id: &'static str,
    title: &'static Text,
    symbol: &'static str,
    shortcut: Option<&'static str>,
    /// Buttons that do an action have no state to show.
    toggle: bool,
    /// A line before it.
    apart: bool,
}

const fn item(button: Button, id: &'static str, title: &'static Text, symbol: &'static str) -> Item {
    Item { button, id, title, symbol, shortcut: None, toggle: true, apart: false }
}

/// After the list of headings, from left to right.
const ITEMS: [Item; 12] = [
    Item { shortcut: Some("cmd+b"), ..item(Button::Style(Style::Bold), "bold", &strings::BOLD, "bold") },
    Item { shortcut: Some("cmd+i"), ..item(Button::Style(Style::Italic), "italic", &strings::ITALIC, "italic") },
    item(Button::Style(Style::Strike), "strikethrough", &strings::STRIKETHROUGH, "strikethrough"),
    item(Button::Style(Style::Code), "code", &strings::CODE, "chevron.left.forwardslash.chevron.right"),
    Item { apart: true, ..item(Button::List(List::Bulleted), "bulleted-list", &strings::BULLETED_LIST, "list.bullet") },
    item(Button::List(List::Numbered), "numbered-list", &strings::NUMBERED_LIST, "list.number"),
    item(Button::List(List::Check), "checklist", &strings::CHECKLIST, "checklist"),
    item(Button::Quote, "quote", &strings::QUOTE, "text.quote"),
    item(Button::CodeBlock, "code-block", &strings::CODE_BLOCK, "curlybraces"),
    Item { shortcut: Some("cmd+k"), apart: true, ..item(Button::Link, "link", &strings::LINK_COMMAND, "link") },
    item(Button::Image, "image", &strings::IMAGE_COMMAND, "photo"),
    Item { toggle: false, ..item(Button::Rule, "rule", &strings::RULE, "minus") },
];

fn heading_title(host: Host, level: usize) -> String {
    match level {
        0 => strings::PLAIN_TEXT.get(host).into_owned(),
        n => strings::HEADING_LEVEL.with(host, &n.to_string()),
    }
}

/// The name of the action in "Undo".
pub fn undo_name(host: Host, button: Button) -> String {
    match button {
        Button::Heading(level) => heading_title(host, level.into()),
        Button::Link => strings::LINK.get(host).into_owned(),
        Button::Image => strings::IMAGE.get(host).into_owned(),
        _ => ITEMS.iter().find(|i| i.button == button).map_or(String::new(), |i| i.title.get(host).into_owned()),
    }
}

pub fn register(host: Host) -> Result<()> {
    for level in 0..LEVELS {
        let (id, shortcut) = (format!("{HEADING}-{level}"), format!("opt+cmd+{level}"));
        host.register_command(&Command::titled(&id, &heading_title(host, level)).shortcut(&shortcut))?;
    }
    for i in &ITEMS {
        host.register_command(&Command { shortcut: i.shortcut, ..Command::titled(i.id, &i.title.get(host)) })?;
    }
    Ok(())
}

/// The button of a command.
pub fn button(command: &str) -> Option<Button> {
    let level = command.strip_prefix(HEADING).and_then(|l| l.strip_prefix([':', '-']));
    match level {
        Some(l) => l.parse().ok().filter(|l| usize::from(*l) < LEVELS).map(Button::Heading),
        None => ITEMS.iter().find(|i| i.id == command).map(|i| i.button),
    }
}

/// What the buttons show. A bit for every one of `ITEMS`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Buttons {
    pressed: u16,
    enabled: u16,
    /// The level all the selected lines have.
    level: Option<u8>,
    headings: bool,
}

impl Buttons {
    /// Before the first answer: nothing is known, and a press looks at the text itself.
    pub const UNKNOWN: Buttons = Buttons { pressed: 0, enabled: u16::MAX, level: None, headings: true };

    pub fn of(text: &str, selection: &[Range16]) -> Buttons {
        let page = Page::new(text, selection);
        let bits = |has: &dyn Fn(Button) -> bool| {
            ITEMS.iter().enumerate().filter(|(_, i)| has(i.button)).fold(0, |bits, (n, _)| bits | 1 << n)
        };
        Buttons {
            pressed: bits(&|b| page.pressed(b)),
            enabled: bits(&|b| page.enabled(b)),
            level: (0..LEVELS as u8).find(|l| page.pressed(Button::Heading(*l))),
            headings: page.enabled(Button::Heading(0)),
        }
    }

    /// The titles have to outlive the items.
    pub fn titles(host: Host) -> Titles {
        Titles {
            heading: strings::HEADING.get(host).into_owned(),
            levels: (0..LEVELS).map(|l| heading_title(host, l)).collect(),
            items: ITEMS.iter().map(|i| i.title.get(host).into_owned()).collect(),
        }
    }

    pub fn items<'a>(&self, titles: &'a Titles) -> Vec<ToolbarItem<'a>> {
        let levels = titles.levels.iter().map(String::as_str).collect();
        let headings = ToolbarItem {
            disabled: !self.headings,
            selected: self.level.filter(|_| self.headings).map(u16::from),
            ..ToolbarItem::dropdown(HEADING, &titles.heading, HEADING, levels)
        };
        let mut out = vec![ToolbarItem::separator("toolbox"), headings];
        for (n, (i, title)) in ITEMS.iter().zip(&titles.items).enumerate() {
            if i.apart {
                out.push(ToolbarItem::separator(""));
            }
            let has = |bits: u16| bits >> n & 1 == 1;
            let item = if i.toggle {
                ToolbarItem::toggle(i.id, title, i.id, has(self.pressed))
            } else {
                ToolbarItem::button(i.id, title, i.id)
            };
            out.push(ToolbarItem { disabled: !has(self.enabled), ..item.symbol(i.symbol) });
        }
        out
    }
}

pub struct Titles {
    heading: String,
    levels: Vec<String>,
    items: Vec<String>,
}

/// The state of the buttons of a tab. It is found in the background: the text may be long.
pub struct Toolbox {
    pub shown: Buttons,
    /// The text and the selection of `shown`, or of the question the worker has now.
    pub asked: Option<(u64, Vec<Range16>)>,
    waiting: bool,
    /// They have changed since the question.
    again: bool,
}

impl Toolbox {
    pub const fn new() -> Toolbox {
        Toolbox { shown: Buttons::UNKNOWN, asked: None, waiting: false, again: false }
    }

    /// Tests: the buttons are up to date.
    pub fn is_ready(&self, doc: Doc) -> bool {
        let now = || Ok::<_, Error>((doc.info()?.rev, doc.selection()?.ranges));
        !self.waiting && now().is_ok_and(|n| self.asked.as_ref() == Some(&n))
    }
}

/// How far a place moves when the host makes the line breaks of the document from the lone `\n` in `edits`.
fn breaks_before(edits: &[Edit], place: u32) -> u32 {
    let (mut moved, mut breaks) = (0i64, 0);
    for e in edits {
        let start = i64::from(e.range.start) + moved;
        let mut last = 0;
        for (at, unit) in e.text.encode_utf16().enumerate() {
            if unit == u16::from(b'\n') && last != u16::from(b'\r') && start + (at as i64) < i64::from(place) {
                breaks += 1;
            }
            last = unit;
        }
        moved += i64::from(utf16_len(&e.text)) - i64::from(e.range.len);
    }
    breaks
}

/// One step of Undo. Then the same text is selected.
pub fn apply(doc: Doc, rev: u64, change: Change, name: &str) -> Result<()> {
    let Change { edits, mut selection } = change;
    let before = i64::from(doc.info()?.length);
    let added: i64 = edits.iter().map(|e| i64::from(utf16_len(&e.text)) - i64::from(e.range.len)).sum();
    doc.apply_edits(rev, &edits, name)?;
    if i64::from(doc.info()?.length) != before + added {
        for r in &mut selection {
            let (start, end) = (r.start + breaks_before(&edits, r.start), r.end() + breaks_before(&edits, r.end()));
            *r = Range16::new(start, end - start);
        }
    }
    doc.set_selection(&selection)
}

/// The text of a document with its revision and what is selected in it.
pub fn read(doc: Doc) -> Result<(String, u64, Vec<Range16>)> {
    let info = doc.info()?;
    Ok((doc.text_range(Range16::new(0, info.length))?, info.rev, doc.selection()?.ranges))
}

impl App {
    /// A button or its command, in any mode.
    pub fn press(&mut self, key: u64, button: Button) -> Result<()> {
        let Some(doc) = self.tabs.get(&key).map(|t| t.doc) else { return Ok(()) };
        if matches!(button, Button::Link | Button::Image) {
            return self.open_form(key, button);
        }
        let (text, rev, selection) = read(doc)?;
        let page = Page::new(&text, &selection);
        match button {
            Button::List(_) if !page.enabled(button) => Ok(()),
            Button::List(list) => {
                let command = match list {
                    List::Bulleted => HostCommand::BulletedList,
                    List::Numbered => HostCommand::NumberedList,
                    List::Check => HostCommand::Checklist,
                };
                doc.run_host_command(rev, command, None)
            }
            _ => match page.press(button) {
                Some(change) => apply(doc, rev, change, &undo_name(self.host, button)),
                None => Ok(()),
            },
        }
    }

    /// The text, the selection or the mode may have changed.
    pub fn look_at_buttons(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        if tab.mode != Some(Mode::Wysiwyg) || tab.big || !self.seen.contains(&key) {
            return;
        }
        if tab.toolbox.waiting {
            tab.toolbox.again = true;
            return;
        }
        let doc = tab.doc;
        let now = || Ok::<_, Error>((doc.info()?.rev, doc.selection()?.ranges));
        let text = now().and_then(|now| {
            if tab.toolbox.asked.as_ref() == Some(&now) {
                return Ok(None);
            }
            Ok(Some((tab.source(now.0)?, now)))
        });
        match text {
            Ok(None) => {}
            Ok(Some((text, now))) => {
                tab.toolbox.waiting = true;
                self.worker.buttons(key, text, now.1.clone());
                tab.toolbox.asked = Some(now);
            }
            Err(e) => self.host.log(LogLevel::Warn, &format!("the buttons are not up to date: {e}")),
        }
    }

    /// `None`: the parser panicked.
    pub fn buttons_found(&mut self, key: u64, buttons: Option<Buttons>) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        tab.toolbox.waiting = false;
        if std::mem::take(&mut tab.toolbox.again) {
            let doc = tab.doc;
            let now = || Ok::<_, Error>((doc.info()?.rev, doc.selection()?.ranges));
            if now().ok() != tab.toolbox.asked {
                return self.look_at_buttons(key);
            }
        }
        tab.toolbox.shown = buttons.unwrap_or(Buttons::UNKNOWN);
        if let Err(e) = self.set_toolbar(key) {
            self.host.log(LogLevel::Warn, &format!("no buttons: {e}"));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commands() {
        assert_eq!(button("bold"), Some(Button::Style(Style::Bold)));
        for id in ["heading:0", "heading-0"] {
            assert_eq!(button(id), Some(Button::Heading(0)), "{id}");
        }
        assert_eq!(button("heading-6"), Some(Button::Heading(6)));
        for id in ["heading", "heading-7", "heading:-1", "heading:256", "mode-source", ""] {
            assert_eq!(button(id), None, "{id}");
        }
        for i in &ITEMS {
            assert_eq!(button(i.id), Some(i.button));
        }
    }

    /// What the buttons show: `+` pressed, `-` grey.
    fn shown(text: &str, selection: &[(u32, u32)]) -> String {
        let selection: Vec<Range16> = selection.iter().map(|s| Range16::new(s.0, s.1)).collect();
        let b = Buttons::of(text, &selection);
        let titles = Titles {
            heading: "h".into(),
            levels: vec![String::new(); LEVELS],
            items: vec![String::new(); ITEMS.len()],
        };
        let mut out = Vec::new();
        for i in b.items(&titles).iter().filter(|i| i.kind != ToolbarKind::Separator) {
            match (i.disabled, i.on, i.selected) {
                (true, on, selected) => {
                    assert!(!on && selected.is_none(), "{}", i.id);
                    out.push(format!("-{}", i.id));
                }
                (_, true, _) => out.push(format!("+{}", i.id)),
                (_, _, Some(level)) => out.push(format!("{level}")),
                _ => {}
            }
        }
        out.join(" ")
    }

    // Criterion 31: FR-W12, W15, W16.
    #[test]
    fn pressed_and_grey() {
        let blocks =
            "-bold -italic -strikethrough -code -bulleted-list -numbered-list -checklist -quote -link -image -rule";
        for (text, selection, want) in [
            ("слово", &[(2, 0)][..], "0"),
            ("## **a** b", &[(6, 0)], "2 +bold"),
            ("**a** b", &[(2, 1)], "0 +bold"),
            ("**a** b", &[(0, 7)], "0"), // only a part is bold
            ("***a***", &[(3, 1)], "0 +bold +italic"),
            ("~~a~~ `b`", &[(2, 1)], "0 +strikethrough"),
            ("- a\n- b", &[(2, 5)], "0 +bulleted-list -link -image"), // two paragraphs
            ("- a\n1. b", &[(2, 6)], "0 -link -image"),               // two kinds
            ("1. a", &[(3, 1)], "0 +numbered-list"),
            ("> a", &[(2, 1)], "0 +quote"),
            ("- [ ] a", &[(6, 1)], "0 +checklist"),
            ("[a](b)", &[(1, 1)], "0 +link"),
            ("# a\nb", &[(2, 3)], "-link -image"), // two levels
            ("a b", &[(0, 1), (2, 1)], "0 -link -image"),
        ] {
            assert_eq!(shown(text, selection), want, "{text:?} {selection:?}");
        }
        let code = shown("```\na\n```", &[(4, 1)]);
        assert_eq!(code, format!("-heading {}", blocks.replace("-link", "+code-block -link")));
    }

    #[test]
    fn places_after_line_breaks() {
        let at = |start, len, text: &str| Edit::new(Range16::new(start, len), text);
        let edits = [at(0, 0, "```\n"), at(3, 2, "\r\n\n"), at(9, 0, "\n```")];
        // "```\nabc\r\n\n…": places in the text with the lone breaks.
        for (place, want) in [(0, 0), (3, 0), (4, 1), (9, 1), (10, 2), (14, 2), (15, 3), (18, 3)] {
            assert_eq!(breaks_before(&edits, place), want, "{place}");
        }
    }
}
