//! A table in place of the text: of the whole file, or of a selected part. The text is not touched by it.

mod block;
pub mod data;
mod view;

use crate::app::{later, App};
use crate::doc::{self, Choice};
use crate::parse::Delimiter;
use crate::strings;
use crate::worker::Key;
use data::{Data, MOST_COLUMNS};
use std::rc::Rc;
use std::time::Duration;
pub use view::{place, Widths};
use view::{Msg, Place, View};
use znotes_plugin::*;

/// Panels in the session. That of a part never comes back after a restart: nothing creates it then.
const WHOLE: &str = "table";
const PART: &str = "part";
/// After an edit under the table: undo and redo come one after another, too.
pub const PAUSE: Duration = Duration::from_millis(80);

/// The part of a document in a table. What is chosen for it does not change the tab.
pub struct Part {
    pub range: Range16,
    pub delimiter: Option<Delimiter>,
    /// `None`: as for a check of this part.
    pub header: Option<bool>,
}

pub struct Table {
    panel: Panel,
    pub part: Option<Part>,
    /// Made when the tab is on the screen.
    view: Option<View>,
    /// Where to go with the next data; `None`: to the cursor of the text.
    place: Option<Place>,
    /// The table shows the text as it is now.
    pub is_fresh: bool,
    /// The user has gone to another cell, or the text has changed: the cursor of the text is not there.
    is_moved: bool,
}

impl Table {
    fn new(panel: Panel, part: Option<Part>) -> Table {
        Table { panel, part, view: None, place: None, is_fresh: false, is_moved: false }
    }

    pub fn range(&self) -> Option<Range16> {
        self.part.as_ref().map(|p| p.range)
    }

    /// Of the text that is shown now.
    pub fn data(&self) -> Option<Rc<Data>> {
        self.view.as_ref()?.data()
    }

    /// The current cell and its place in the document.
    pub fn current(&self) -> Option<(data::Cell, u32)> {
        let view = self.view.as_ref().filter(|_| self.is_fresh)?;
        let cell = view.current()?;
        Some((cell, view.data()?.unit_of(cell)?))
    }

    /// Tests: as JSON.
    pub fn state(&self) -> String {
        let view = self.view.as_ref().map(|v| format!(",{}", v.state())).unwrap_or_default();
        format!("{{\"ready\":{},\"part\":{}{view}}}", self.is_fresh, self.part.is_some())
    }

    /// What the buttons show while this table is open.
    pub fn choice(&self, tab: Choice) -> Choice {
        let Some(part) = &self.part else { return tab };
        let header = part.header.or(self.data().map(|d| d.header)).unwrap_or(tab.header);
        Choice { delimiter: part.delimiter, header }
    }

    /// The text has changed.
    pub fn edited(&mut self) {
        self.is_fresh = false;
        self.is_moved = true;
        // Not to the cursor: undo moves it.
        self.place = self.data().map(|_| Place::Same);
    }

    /// The same text will be read in another way.
    fn read_again(&mut self) {
        self.place = self.current().map(|c| Place::At(c.1)).or(self.place);
        self.is_fresh = false;
    }
}

/// The panel of the whole file: znotes shows it at once if the session remembers it on the screen.
pub fn create_panel(host: Host, doc: Doc) -> Option<Panel> {
    doc.create_panel(&PanelDesc::cover(WHOLE, &strings::TABLE_NAME.get(host))).ok()
}

impl App {
    // ---- Commands ------------------------------------------------------------------------------------------

    /// From the text to the table and back.
    pub fn switch_table(&mut self, key: Key) -> Result<()> {
        let Some(tab) = self.tabs.get(&key) else { return Ok(()) };
        if tab.table.is_some() {
            return self.show_text(key, false);
        }
        // The button of a CSV file is always about the whole file.
        if tab.own {
            return self.show_table(key, None);
        }
        match self.selected_part(key)? {
            Ok(part) => self.show_table(key, part),
            Err(()) => self.tell(key, &strings::SEVERAL_TABLES.get(self.host)),
        }
    }

    pub fn show_part(&mut self, key: Key) -> Result<()> {
        match self.selected_part(key)? {
            Ok(Some(part)) => self.show_table(key, Some(part)),
            Ok(None) => {
                // All of the text may be selected: that is a part, too.
                let Some(tab) = self.tabs.get(&key) else { return Ok(()) };
                match tab.doc.selection()?.ranges.iter().find(|r| !r.is_empty()) {
                    Some(all) => self.show_table(key, Some(*all)),
                    None => self.tell(key, &strings::NO_SELECTION.get(self.host)),
                }
            }
            Err(()) => self.tell(key, &strings::SEVERAL_TABLES.get(self.host)),
        }
    }

    pub fn widen(&mut self, key: Key, wider: bool) -> Result<()> {
        match self.tabs.get(&key).and_then(|t| t.table.as_ref()?.view.as_ref()) {
            Some(view) => view.widen(wider),
            None => return self.tell(key, &strings::NO_TABLE.get(self.host)),
        }
        Ok(())
    }

    /// The delimiter or the header of a part. False: no part is shown.
    pub fn choose_for_part(&mut self, key: Key, delimiter: Option<Option<Delimiter>>) -> bool {
        let Some(tab) = self.tabs.get_mut(&key) else { return false };
        let (own, choice) = (tab.own, tab.choice);
        let Some(table) = tab.table.as_mut().filter(|t| t.part.is_some()) else { return false };
        let header = !table.choice(choice).header;
        table.read_again();
        let Some(part) = &mut table.part else { return false };
        match delimiter {
            Some(d) => part.delimiter = d,
            None => part.header = Some(header),
        }
        // A part in the middle of a CSV file says nothing about the header of the file.
        if delimiter.is_none() && !own {
            tab.choice.header = header;
            let _ = tab.doc.set_state(tab.choice.encode().as_bytes());
        }
        self.load_table(key);
        true
    }

    /// The whole text in the table will be read in another way.
    pub fn choice_changed(&mut self, key: Key) {
        if let Some(table) = self.tabs.get_mut(&key).and_then(|t| t.table.as_mut()) {
            table.read_again();
            self.load_table(key);
        }
    }

    // ---- Showing and hiding --------------------------------------------------------------------------------

    fn show_table(&mut self, key: Key, part: Option<Range16>) -> Result<()> {
        let host = self.host;
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        if let Some(old) = tab.table.take().filter(|t| t.part.is_some()) {
            old.panel.destroy()?;
        }
        let title = strings::TABLE_NAME.get(host);
        let panel = match (part, tab.panel) {
            (None, Some(panel)) => panel,
            (None, None) => return Err(Error::STALE),
            (Some(_), _) => tab.doc.create_panel(&PanelDesc::cover(PART, &title))?,
        };
        let part = part.map(|range| Part { range, delimiter: None, header: None });
        tab.table = Some(Table::new(panel, part));
        panel.set_visible(true)?;
        self.load_table(key);
        self.show_toolbar(key)?;
        self.show_status(key)
    }

    /// `go`: the cursor goes to the current cell; otherwise only when it was moved.
    pub fn show_text(&mut self, key: Key, go: bool) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let Some(table) = tab.table.take() else { return Ok(()) };
        // Before the view goes away: znotes gives its focus to the text.
        match table.part {
            Some(_) => table.panel.destroy()?,
            None => table.panel.set_visible(false)?,
        }
        self.table_closed(key, table, go)
    }

    fn table_closed(&mut self, key: Key, table: Table, go: bool) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let doc = tab.doc;
        // It was only for the table.
        let is_loading = tab.work.take_if(|w| w.keep && !w.asked).is_some();
        if is_loading {
            self.worker.stop(key);
        }
        if let Some((_, unit)) = table.current().filter(|_| go || table.is_moved) {
            doc.set_selection(&[Range16::new(unit, 0)])?;
        }
        drop(table);
        self.check_if_needed(key);
        self.show_toolbar(key)?;
        self.show_status(key)
    }

    /// A panel of ours was shown or hidden: by us, by the session, or by a command of znotes that needs the text.
    pub fn panel_turned(&mut self, key: Key, panel: Panel, is_visible: bool) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let is_shown = tab.table.as_ref().is_some_and(|t| t.panel == panel);
        if is_visible && !is_shown && tab.panel == Some(panel) {
            tab.table = Some(Table::new(panel, None));
            if self.host.active_doc()?.is_some_and(|d| d.handle() == key) {
                self.wake(key)?;
            }
            return self.show_toolbar(key);
        }
        if is_visible || !is_shown {
            return Ok(());
        }
        let Some(table) = tab.table.take() else { return Ok(()) };
        if table.part.is_some() {
            panel.destroy()?;
        }
        self.table_closed(key, table, false)
    }

    pub fn panel_destroyed(&mut self, key: Key, panel: Panel) {
        if let Some(tab) = self.tabs.get_mut(&key) {
            tab.table.take_if(|t| t.panel == panel);
            tab.panel.take_if(|p| *p == panel);
        }
    }

    /// Later: the event about the edit comes from the middle of it.
    pub fn close_part_later(&self, key: Key) {
        later(self.host, move |a| {
            let is_part = a.tabs.get(&key).and_then(|t| t.table.as_ref()).is_some_and(|t| t.part.is_some());
            if is_part {
                let _ = a.show_text(key, false);
            }
        });
    }

    // ---- Data ----------------------------------------------------------------------------------------------

    /// Reads the text for the table, if it has to be read and nobody does it.
    pub fn table_if_needed(&mut self, key: Key) {
        let Some(tab) = self.tabs.get(&key) else { return };
        let is_done = tab.table.as_ref().is_none_or(|t| t.is_fresh);
        if !is_done && tab.is_awake && tab.work.as_ref().is_none_or(|w| !w.keep && !w.asked) {
            self.load_table(key);
        }
    }

    fn load_table(&mut self, key: Key) {
        let host = self.host;
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.is_awake) else { return };
        let Some(table) = &mut tab.table else { return };
        if table.view.is_none() {
            let emit = Rc::new(move |m| {
                later(host, move |a| a.table_says(key, m));
            });
            table.view = table.panel.view().and_then(|c| View::new(host, &c, emit, tab.widths.clone()));
        }
        let part = table.range();
        self.start(key, Duration::ZERO, false, part, None);
    }

    /// The worker has read the text for the table that is shown.
    pub fn table_ready(&mut self, key: Key, data: Data) -> Result<()> {
        let host = self.host;
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        if data.columns > MOST_COLUMNS as usize {
            self.show_text(key, false)?;
            return self.tell(key, &strings::TOO_WIDE.with(host, &[&MOST_COLUMNS.to_string()]));
        }
        let cursor = tab.doc.selection()?.ranges.first().map_or(0, |r| r.start);
        let Some(table) = &mut tab.table else { return Ok(()) };
        let Some(view) = &mut table.view else { return Ok(()) };
        let error = data.error.as_ref().map(|e| strings::BEFORE_ERROR.with(host, &[&doc::describe(host, e)]));
        // A check reads the text for the table once more: the user stays where they are.
        let first = if view.data().is_some() { Place::Same } else { Place::At(cursor) };
        let place = table.place.take().unwrap_or(first);
        view.set_data(data, place, error.as_deref());
        table.is_fresh = true;
        // The keys have come to the table: where is it?
        let text = view.data().zip(view.current()).map(|(d, c)| view::describe(host, &d, c));
        let text = error.or(text).filter(|_| place != Place::Same);
        if let Some(text) = text {
            self.say(&text);
        }
        Ok(())
    }

    fn table_says(&mut self, key: Key, message: Msg) {
        // Nobody is there to tell: the tab may be closed by now.
        let _ = self.table_said(key, message);
    }

    fn table_said(&mut self, key: Key, message: Msg) -> Result<()> {
        let host = self.host;
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let Some(table) = &mut tab.table else { return Ok(()) };
        match message {
            Msg::Moved => {
                table.is_moved = true;
                tab.note = None;
                let data = table.data();
                let cell = table.view.as_ref().and_then(|v| v.current());
                if let Some((data, cell)) = data.zip(cell) {
                    self.say(&view::describe(host, &data, cell));
                }
                self.show_status(key)
            }
            Msg::Open => self.show_text(key, true),
            Msg::Error => {
                let error = table.data().filter(|_| table.is_fresh).and_then(|d| d.error.clone());
                let doc = tab.doc;
                self.show_text(key, false)?;
                let Some(error) = error else { return Ok(()) };
                doc.set_selection(&[Range16::new(error.at, 0)])?;
                self.say(&doc::describe(host, &error));
                self.show_status(key)
            }
            Msg::Columns => {
                if let Some(view) = &mut table.view {
                    view.add_columns();
                }
                Ok(())
            }
            Msg::TooMuch => self.tell(key, &strings::TOO_MUCH.get(host)),
        }
    }
}
