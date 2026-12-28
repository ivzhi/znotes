//! The toolbox above the formatted text: its buttons and commands, and which of them are pressed or have nothing to do.
//! What they do is in `edits`; the windows of links and images are in `forms`.

use crate::app::App;
use crate::blocks;
use crate::diagram_wire::Language;
use crate::edits::{Button, Change, List, Page, Style, TooHard};
use crate::modes::{self, Mode};
use crate::strings::{self, Text};
use crate::table::{self, Action, Done, Shown, Table};
use crate::templates::{self, Template};
use comrak::nodes::TableAlignment;
use znotes_plugin::sys::{ZN_TABLE_ADD_ROW, ZN_TABLE_DELETE_ROW};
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
const ITEMS: [Item; 14] = [
    Item { shortcut: Some("cmd+b"), ..item(Button::Style(Style::Bold), "bold", &strings::BOLD, "bold") },
    Item { shortcut: Some("cmd+i"), ..item(Button::Style(Style::Italic), "italic", &strings::ITALIC, "italic") },
    item(Button::Style(Style::Strike), "strikethrough", &strings::STRIKETHROUGH, "strikethrough"),
    item(Button::Style(Style::Highlight), "highlight", &strings::HIGHLIGHT, "highlighter"),
    item(Button::Style(Style::Code), "code", &strings::CODE, "chevron.left.forwardslash.chevron.right"),
    Item { apart: true, ..item(Button::List(List::Bulleted), "bulleted-list", &strings::BULLETED_LIST, "list.bullet") },
    item(Button::List(List::Numbered), "numbered-list", &strings::NUMBERED_LIST, "list.number"),
    item(Button::List(List::Check), "checklist", &strings::CHECKLIST, "checklist"),
    item(Button::Quote, "quote", &strings::QUOTE, "text.quote"),
    item(Button::CodeBlock, "code-block", &strings::CODE_BLOCK, "curlybraces"),
    Item { shortcut: Some("cmd+k"), apart: true, ..item(Button::Link, "link", &strings::LINK_COMMAND, "link") },
    item(Button::Image, "image", &strings::IMAGE_COMMAND, "photo"),
    Item { toggle: false, ..item(Button::Table, TABLE, &strings::TABLE_COMMAND, "tablecells") },
    Item { toggle: false, ..item(Button::Rule, "rule", &strings::RULE, "minus") },
];

/// In a table its button is a list: a choice runs `table:<number>`.
const TABLE: &str = "table";

/// What can be done with the table of the cursor, in the menu and in the list. `None`: show its source.
const TABLE_ACTIONS: [(&str, &Text, Option<Action>); 12] = [
    ("table-row-above", &strings::ROW_ABOVE, Some(Action::RowAbove)),
    ("table-row-below", &strings::ROW_BELOW, Some(Action::RowBelow)),
    ("table-column-left", &strings::COLUMN_LEFT, Some(Action::ColumnLeft)),
    ("table-column-right", &strings::COLUMN_RIGHT, Some(Action::ColumnRight)),
    ("table-delete-row", &strings::DELETE_ROW, Some(Action::DeleteRow)),
    ("table-delete-column", &strings::DELETE_COLUMN, Some(Action::DeleteColumn)),
    ("table-delete", &strings::DELETE_TABLE, Some(Action::DeleteTable)),
    ("table-align-left", &strings::ALIGN_LEFT, Some(Action::Align(TableAlignment::Left))),
    ("table-align-center", &strings::ALIGN_CENTER, Some(Action::Align(TableAlignment::Center))),
    ("table-align-right", &strings::ALIGN_RIGHT, Some(Action::Align(TableAlignment::Right))),
    ("table-align-none", &strings::ALIGN_NONE, Some(Action::Align(TableAlignment::None))),
    ("table-source", &strings::TABLE_SOURCE, None),
];

/// The number in `TABLE_ACTIONS` of a command.
pub fn table_action(command: &str) -> Option<usize> {
    match command.strip_prefix(TABLE).and_then(|n| n.strip_prefix(':')) {
        Some(n) => n.parse().ok().filter(|n| *n < TABLE_ACTIONS.len()),
        None => TABLE_ACTIONS.iter().position(|a| a.0 == command),
    }
}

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
        Button::Table => strings::TABLE.get(host).into_owned(),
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
    for (id, title, _) in &TABLE_ACTIONS {
        host.register_command(&Command::titled(id, &title.get(host)))?;
    }
    for t in &templates::ALL {
        host.register_command(&Command::titled(&t.command(), &diagram_title(host, t)))?;
    }
    Ok(())
}

fn diagram_title(host: Host, template: &Template) -> String {
    template.title.with(host, templates::name(template.language))
}

/// The button "Diagram": a list of templates. It is always available, and says why when there is no place.
pub struct DiagramTitles {
    title: String,
    options: Vec<String>,
}

impl DiagramTitles {
    pub fn new(host: Host, first: Language) -> DiagramTitles {
        DiagramTitles {
            title: strings::DIAGRAM.get(host).into_owned(),
            options: templates::list(first).map(|t| diagram_title(host, t)).collect(),
        }
    }

    pub fn items(&self) -> [ToolbarItem<'_>; 2] {
        let options = self.options.iter().map(String::as_str).collect();
        let list = ToolbarItem::dropdown(templates::COMMAND, &self.title, templates::COMMAND, options).title_only();
        [ToolbarItem::separator("diagrams"), list]
    }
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
    /// The cursor is in a table that can be changed.
    table: bool,
}

impl Buttons {
    /// Before the first answer, and for a markup that is too hard: nothing is known, and a press looks at the text
    /// itself.
    pub const UNKNOWN: Buttons = Buttons { pressed: 0, enabled: u16::MAX, level: None, headings: true, table: false };

    pub fn of(text: &str, selection: &[Range16]) -> Buttons {
        let page = Page::new(text, selection);
        let (mut pressed, mut enabled) = (0, 0);
        for (n, i) in ITEMS.iter().enumerate() {
            let state = page.state(i.button);
            pressed |= u16::from(state.0) << n;
            enabled |= u16::from(state.1) << n;
        }
        let level = (0..LEVELS as u8).find(|l| page.pressed(Button::Heading(*l)));
        let headings = page.enabled(Button::Heading(0));
        let Ok(table) = page.done(page.in_grid()) else { return Buttons::UNKNOWN };
        let table = table && table::at(text, selection).is_some();
        Buttons { pressed, enabled, level, headings, table }
    }

    /// The titles have to outlive the items.
    pub fn titles(host: Host) -> Titles {
        Titles {
            heading: strings::HEADING.get(host).into_owned(),
            levels: (0..LEVELS).map(|l| heading_title(host, l)).collect(),
            items: ITEMS.iter().map(|i| i.title.get(host).into_owned()).collect(),
            table: strings::TABLE.get(host).into_owned(),
            actions: TABLE_ACTIONS.iter().map(|a| a.1.get(host).into_owned()).collect(),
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
            if i.button == Button::Table && self.table {
                let actions = titles.actions.iter().map(String::as_str).collect();
                out.push(ToolbarItem::dropdown(TABLE, &titles.table, TABLE, actions).title_only());
                continue;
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
    table: String,
    actions: Vec<String>,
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

/// The same for an action with a table. Then the cursor is in the cell it went to: missing cells are all at one place.
fn apply_to_table(doc: Doc, rev: u64, done: Done, name: &str) -> Result<()> {
    apply(doc, rev, done.change, name)?;
    match done.cell.map_or(Ok(()), |(row, column)| doc.set_table_cursor(row as u32, column as u32)) {
        // An older znotes, or no place for a cursor.
        Err(Error::UNSUPPORTED | Error::NOT_FOUND) => Ok(()),
        set => set,
    }
}

impl App {
    /// A command does nothing in a document over `modes::BIG`, and says why. Ask before the text is read: to read and
    /// parse that much would stop the window.
    pub fn refuses_big(&mut self, key: u64, doc: Doc) -> Result<bool> {
        let big = doc.info()?.length > modes::BIG;
        if big {
            self.tell(key, strings::TOO_BIG.get(self.host).into_owned());
        }
        Ok(big)
    }

    /// A button or its command, in any mode.
    pub fn press(&mut self, key: u64, button: Button) -> Result<()> {
        let Some(doc) = self.tabs.get(&key).map(|t| t.doc) else { return Ok(()) };
        if self.refuses_big(key, doc)? {
            return Ok(());
        }
        if matches!(button, Button::Link | Button::Image | Button::Table) {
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
                Ok(Some(change)) => apply(doc, rev, change, &undo_name(self.host, button)),
                Ok(None) => Ok(()),
                Err(TooHard) => {
                    self.tell_too_hard(key);
                    Ok(())
                }
            },
        }
    }

    /// A new diagram after the block with the cursor, in any mode.
    pub fn insert_diagram(&mut self, key: u64, template: &Template) -> Result<()> {
        let Some(doc) = self.tabs.get(&key).map(|t| t.doc) else { return Ok(()) };
        if self.refuses_big(key, doc)? {
            return Ok(());
        }
        let host = self.host;
        let (text, rev, selection) = read(doc)?;
        let code = template.text(|label| label.get(host).into_owned());
        let Some(change) = blocks::insert_code(&text, &selection, template.language.name(), &code) else {
            self.tell(key, strings::NO_PLACE.get(host).into_owned());
            return Ok(());
        };
        apply(doc, rev, change, &strings::DIAGRAM.get(host))?;
        if self.last_diagram.language != template.language {
            if let Err(e) = self.last_diagram.set(template.language) {
                host.log(LogLevel::Warn, &format!("the last language of diagrams is not saved: {e}"));
            }
            // A choice is a number in the list, which has changed: other windows show it, too.
            for key in self.tabs.keys().copied().collect::<Vec<_>>() {
                if let Err(e) = self.set_toolbar(key) {
                    host.log(LogLevel::Warn, &format!("no buttons: {e}"));
                }
            }
        }
        Ok(())
    }

    pub fn tell_too_hard(&mut self, key: u64) {
        self.tell(key, strings::TOO_HARD.get(self.host).into_owned());
    }

    /// An action with the table of the cursor, by its number in `TABLE_ACTIONS`. Works in any mode.
    pub fn press_table(&mut self, key: u64, number: usize) -> Result<()> {
        let (_, title, action) = &TABLE_ACTIONS[number];
        let Some(doc) = self.tabs.get(&key).map(|t| t.doc) else { return Ok(()) };
        if self.refuses_big(key, doc)? {
            return Ok(());
        }
        let Some(action) = *action else {
            self.show_table_source(key);
            return Ok(());
        };
        let (text, rev, selection) = read(doc)?;
        let Some((table, cell)) = table::at(&text, &selection) else { return Ok(()) };
        self.change_table(key, doc, rev, (&table, cell), action, selection[0], &title.get(self.host))
    }

    /// The action in the cell on the screen. `table`: with the cell of the selection.
    #[allow(clippy::too_many_arguments)]
    fn change_table(
        &self,
        key: u64,
        doc: Doc,
        rev: u64,
        (table, cell): (&Table, (usize, usize)),
        action: Action,
        selection: Range16,
        name: &str,
    ) -> Result<()> {
        let shown = self.shown_cell(key, doc, rev)?;
        let Some(cell) = table.cell_for(action, shown, cell, selection.start) else {
            self.host.log(LogLevel::Info, "no column is changed: it is not known which cell has the cursor");
            return Ok(());
        };
        table.change(action, cell, selection).map_or(Ok(()), |done| apply_to_table(doc, rev, done, name))
    }

    /// Where znotes shows the cursor.
    fn shown_cell(&self, key: u64, doc: Doc, rev: u64) -> Result<Shown> {
        let size = |a: u32, b: u32| (a as usize, b as usize);
        match doc.table_cursor() {
            Ok(Some(c)) => Ok(Shown::Grid { cell: size(c.row, c.column), size: size(c.rows, c.columns) }),
            // The text has just changed, and its grid is on the way.
            Ok(None) if self.tabs.get(&key).and_then(|t| t.look.as_ref()).is_some_and(|l| !l.is_of(rev)) => {
                Ok(Shown::Unknown)
            }
            Ok(None) => Ok(Shown::Source),
            Err(Error::UNSUPPORTED) => Ok(Shown::Unknown),
            Err(e) => Err(e),
        }
    }

    /// znotes asks for a row, or to delete one.
    pub fn table_used(&mut self, doc: Doc, action: f64) {
        let done = read(doc).and_then(|(text, rev, selection)| {
            let Some((table, cell)) = table::at(&text, &selection) else { return Ok(()) };
            match action as u32 {
                ZN_TABLE_ADD_ROW => {
                    let done = table.change(Action::RowBelow, (table.rows.len() - 1, 0), selection[0]);
                    done.map_or(Ok(()), |d| apply_to_table(doc, rev, d, &strings::ROW_BELOW.get(self.host)))
                }
                ZN_TABLE_DELETE_ROW => {
                    let (at, name) = ((&table, cell), strings::DELETE_ROW.get(self.host));
                    self.change_table(doc.handle(), doc, rev, at, Action::DeleteRow, selection[0], &name)
                }
                _ => Ok(()),
            }
        });
        if let Err(e) = done {
            self.host.log(LogLevel::Warn, &format!("the table does not change: {e}"));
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
            assert_eq!((button(i.id), table_action(i.id)), (Some(i.button), None));
        }
        for (n, a) in TABLE_ACTIONS.iter().enumerate() {
            assert_eq!((button(a.0), table_action(a.0)), (None, Some(n)));
            assert_eq!(table_action(&format!("table:{n}")), Some(n));
        }
        assert_eq!((table_action("table:12"), table_action("table:-1"), table_action("table")), (None, None, None));
    }

    /// What the buttons show: `+` pressed, `-` grey.
    fn shown(text: &str, selection: &[(u32, u32)]) -> String {
        let selection: Vec<Range16> = selection.iter().map(|s| Range16::new(s.0, s.1)).collect();
        let b = Buttons::of(text, &selection);
        let titles = Titles {
            heading: "h".into(),
            levels: vec![String::new(); LEVELS],
            items: vec![String::new(); ITEMS.len()],
            table: String::new(),
            actions: vec![String::new(); TABLE_ACTIONS.len()],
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
            "-bold -italic -strikethrough -highlight -code -bulleted-list -numbered-list -checklist -quote -link -image -table -rule";
        for (text, selection, want) in [
            ("слово", &[(2, 0)][..], "0"),
            ("## **a** b", &[(6, 0)], "2 +bold"),
            ("**a** b", &[(2, 1)], "0 +bold"),
            ("**a** b", &[(0, 7)], "0"), // only a part is bold
            ("***a***", &[(3, 1)], "0 +bold +italic"),
            ("~~a~~ `b`", &[(2, 1)], "0 +strikethrough"),
            ("==a== b", &[(2, 1)], "0 +highlight"),
            ("a==b and c==d", &[(5, 0)], "0"),
            ("a\n: b", &[(4, 1)], "0"),
            ("- a\n- b", &[(2, 5)], "0 +bulleted-list -link -image"), // two paragraphs
            ("- a\n1. b", &[(2, 6)], "0 -link -image"),               // two kinds
            ("1. a", &[(3, 1)], "0 +numbered-list"),
            ("> a", &[(2, 1)], "0 +quote"),
            ("- [ ] a", &[(6, 1)], "0 +checklist"),
            ("[a](b)", &[(1, 1)], "0 +link"),
            ("# a\nb", &[(2, 3)], "-link -image"), // two levels
            ("a b", &[(0, 1), (2, 1)], "0 -link -image -table"),
        ] {
            assert_eq!(shown(text, selection), want, "{text:?} {selection:?}");
        }
        let code = shown("```\na\n```", &[(4, 1)]);
        assert_eq!(code, format!("-heading {}", blocks.replace("-link", "+code-block -link")));
    }

    /// In a table the button is a list of actions, and nothing makes a block of it.
    #[test]
    fn buttons_in_a_table() {
        let of = |text: &str, at| Buttons::of(text, &[Range16::new(at, 0)]);
        assert!(of("|a|\n|-|\n", 2).table);
        let blocks = "-heading -bulleted-list -numbered-list -checklist -quote -code-block -rule";
        assert_eq!(shown("|a|\n|-|\n", &[(2, 0)]), blocks);
        // An extra cell: only the source, and no actions. After the table: a new one.
        assert!(!of("|a|\n|-|\n|1|2|", 10).table);
        assert!(shown("|a|\n|-|\n|1|2|", &[(10, 0)]).contains("-table"));
        assert!(!of("|a|\n|-|\n", 8).table);
        assert!(!shown("|a|\n|-|\n", &[(8, 0)]).contains("-table"));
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
