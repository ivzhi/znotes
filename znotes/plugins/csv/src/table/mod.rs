//! A table in place of the text: of the whole file, or of a selected part. Only the cells that the user changes are written.

mod block;
mod cell;
pub mod data;
mod editor;
mod soft;
mod view;

use crate::app::{later, now, App};
use crate::check::utf16;
use crate::colors;
use crate::delimiter::detect;
use crate::doc::{self, Choice};
use crate::parse::Delimiter;
use crate::strings;
use crate::worker::Key;
use cell::Target;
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
    /// The revision of the text in the table, and those that its last change of a cell has made: behind the first one, up to
    /// the second.
    rev: u64,
    own: (u64, u64),
    /// The user has gone to another cell, or the text has changed: the cursor of the text is not there.
    is_moved: bool,
}

impl Table {
    fn new(panel: Panel, part: Option<Part>) -> Table {
        Table { panel, part, view: None, place: None, is_fresh: false, rev: 0, own: (0, 0), is_moved: false }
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

    /// The text has changed. False: the table of this part has to go.
    pub fn edited(&mut self, rev: u64, range: Range16, added: u32) -> bool {
        self.is_moved = true;
        if rev > self.own.0 && rev <= self.own.1 {
            return true;
        }
        if let Some(view) = &self.view {
            view.text_changed(range.start, range.len, added);
        }
        self.set_stale();
        // Not to the cursor: undo moves it.
        self.place = self.data().map(|_| Place::Same);
        let Some(part) = &mut self.part else { return true };
        // Undo of a change that was made here.
        let is_inside = range.start >= part.range.start && range.end() <= part.range.end();
        if is_inside && self.own.1 > 0 {
            part.range.len = part.range.len - range.len + added;
            return true;
        }
        false
    }

    fn set_stale(&mut self) {
        self.is_fresh = false;
        if let Some(view) = &self.view {
            view.set_stale();
        }
    }

    /// The same text will be read in another way.
    fn read_again(&mut self) {
        self.place = self.current().map(|c| Place::At(c.1)).or(self.place);
        self.set_stale();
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
            let _ = tab.save();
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
        self.leave_cell(key);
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
        self.leave_cell(key);
        let Some(table) = self.tabs.get_mut(&key).and_then(|t| t.table.take()) else { return Ok(()) };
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
            let write = Rc::new(move || {
                now(host, |a| a.finish_cell(key)).unwrap_or_else(|| {
                    // The plugin is in the middle of something.
                    later(host, move |a| {
                        a.finish_cell(key);
                    });
                    false
                })
            });
            table.view = table.panel.view().and_then(|c| View::new(host, &c, emit, write, tab.widths.clone()));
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
        table.rev = tab.doc.info()?.rev;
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
            Msg::TooLong => self.tell(key, &strings::CELL_TOO_LONG.with(host, &[&editor::LONGEST.to_string()])),
            Msg::Closed => {
                if let Some(view) = &table.view {
                    view.remove_closed();
                }
                Ok(())
            }
        }
    }

    // ---- Changes of cells ----------------------------------------------------------------------------------

    fn view(&self, key: Key) -> Option<&View> {
        self.tabs.get(&key)?.table.as_ref()?.view.as_ref()
    }

    /// Writes the open cell into the text and closes it. False: it could not be written, so it is still open.
    pub fn finish_cell(&mut self, key: Key) -> bool {
        let Some((target, value, is_lost)) = self.view(key).and_then(View::typed) else { return true };
        let written = match target.text(&value) {
            None => Ok(Ok(())),
            Some(_) if is_lost => Ok(Err(&strings::CELL_CHANGED)),
            Some(new) => self.write_cell(key, &target, &new),
        };
        let why = match written {
            Ok(Ok(())) => {
                if let Some(view) = self.view(key) {
                    view.close_editor();
                }
                return true;
            }
            Ok(Err(why)) => why,
            Err(e) => {
                self.host.log(LogLevel::Warn, &format!("a cell is not written: {e}"));
                &strings::CELL_FAILED
            }
        };
        let _ = self.tell(key, &why.get(self.host));
        false
    }

    /// The table goes away. What cannot be written is not lost: it goes to the clipboard.
    pub fn leave_cell(&mut self, key: Key) {
        if self.finish_cell(key) {
            return;
        }
        let Some(view) = self.view(key) else { return };
        if let Some((_, value, _)) = view.typed() {
            view::copy(&value);
        }
        view.close_editor();
        let _ = self.tell(key, &strings::CELL_COPIED.get(self.host));
    }

    pub fn leave_cells(&mut self) {
        for key in self.tabs.keys().copied().collect::<Vec<_>>() {
            self.leave_cell(key);
        }
    }

    /// `Err` inside: why there is no place to write to.
    fn write_cell(
        &mut self,
        key: Key,
        target: &Target,
        new: &str,
    ) -> Result<std::result::Result<(), &'static strings::Text>> {
        let host = self.host;
        let Some(tab) = self.tabs.get(&key) else { return Err(Error::STALE) };
        let (doc, own, tsv) = (tab.doc, tab.own, tab.tsv);
        let Some(table) = &tab.table else { return Err(Error::STALE) };
        let before = doc.info()?;
        let place = Range16::new(target.at, target.length());
        if place.end() > before.length || doc.text_range(place)? != target.old {
            return Ok(Err(&strings::CELL_CHANGED));
        }
        if let Some(part) = table.range() {
            let next = |at: u32| doc.text_range(Range16::new(at, 1)).unwrap_or_default();
            let is_delimiter =
                |c: &str| c.chars().next() == target.delimiter.map(|d| char::from(d.byte())) && !c.is_empty();
            let is_edge = |at: u32| {
                let c = next(at);
                c.starts_with(['\r', '\n']) || is_delimiter(&c)
            };
            // The cell is missing only in the selection: its record goes on behind it. In another kind of file only a
            // delimiter tells that.
            if target.missing > 0 && place.end() == part.end() && part.end() < before.length {
                let c = next(part.end());
                if is_delimiter(&c) || own && !c.starts_with(['\r', '\n']) {
                    return Ok(Err(&strings::CELL_BEHIND));
                }
            }
            // A selection may begin or end in the middle of a value.
            let is_cut = (place.start == part.start && part.start > 0 && !is_edge(part.start - 1))
                || (place.end() == part.end() && part.end() < before.length && !is_edge(part.end()));
            if own && is_cut {
                return Ok(Err(&strings::CELL_CUT));
            }
        }
        let is_known = table.is_fresh && table.rev == before.rev;
        let read_by = self.reading(key, None)?;

        let (mut unit, mut byte) = (target.at, 0);
        let mut edits = Vec::new();
        for (at, text) in cell::edits(&target.old, new) {
            unit += utf16(&target.old.as_bytes()[byte..at.start]) as u32;
            let length = utf16(&target.old.as_bytes()[at.clone()]) as u32;
            edits.push(Edit::new(Range16::new(unit, length), text));
            (unit, byte) = (unit + length, at.end);
        }
        doc.apply_edits(before.rev, &edits, &strings::CELL_UNDO_NAME.get(host))?;
        // The text is changed: whatever happens now, it must not be written once more.
        let _ = self.cell_written(key, target, before, is_known);
        let _ = self.keep_delimiter(key, target.delimiter, read_by, tsv);
        Ok(Ok(()))
    }

    /// The table shows the new value at once. It is read from the document: znotes may have put other line breaks into it.
    fn cell_written(&mut self, key: Key, target: &Target, before: DocInfo, is_known: bool) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let doc = tab.doc;
        let Some(table) = &mut tab.table else { return Ok(()) };
        let after = doc.info()?;
        // Two changes may be told about together.
        let first = if table.own.1 == before.rev { table.own.0 } else { before.rev };
        (table.own, table.is_moved) = ((first, after.rev), true);
        let grown = |n: u32| n + after.length - before.length;
        if let Some(part) = &mut table.part {
            part.range.len = grown(part.range.len);
        }
        let text = doc.text_range(Range16::new(target.at, grown(target.length())))?;
        if is_known && table.view.as_ref().is_some_and(|v| v.replace(target, &text)) {
            table.rev = after.rev;
        } else {
            table.set_stale();
            table.place = Some(Place::Same);
        }
        Ok(())
    }

    /// The new value may look as if the text had another delimiter. It is read as before, so the old one is chosen then.
    /// `whole`: the delimiter of the whole text before.
    fn keep_delimiter(
        &mut self,
        key: Key,
        delimiter: Option<Delimiter>,
        whole: Option<Delimiter>,
        tsv: bool,
    ) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let Some(table) = &mut tab.table else { return Ok(()) };
        let mut is_whole_read = tab.own;
        if let Some(part) = &mut table.part {
            part.delimiter = part.delimiter.or(delimiter);
        } else {
            is_whole_read = true;
        }
        if !is_whole_read || tab.choice.delimiter.is_some() || whole.is_none() {
            return Ok(());
        }
        let data = table.data().filter(|_| table.is_fresh && table.part.is_none());
        let found = match data {
            Some(data) => detect(data.text(), tsv),
            None => colors::detect_head(tab.doc, 0, tab.doc.info()?.length, tsv)?,
        };
        if found != whole {
            tab.choice.delimiter = whole;
            tab.save()?;
            self.show_toolbar(key)?;
        }
        Ok(())
    }
}
