//! The plugin: tabs, commands, events of the host.

use crate::check::{utf16, Finding, Report};
use crate::colors::{self, Why};
use crate::doc::{self, Choice, Columns, Issues, Summary};
use crate::forms::{announce, auto_title, Shown, Window};
use crate::parse::{last_column, Delimiter};
use crate::table::{self, data::Data, Table, Widths};
use crate::worker::{Change, Done, Job, Key, Out, Reading, Stamp, Task, Worker};
use crate::{strings, testing};
use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::{Rc, Weak};
use std::sync::Arc;
use std::time::{Duration, Instant};
use znotes_plugin::*;

/// After the last edit, as with JSON in znotes.
const PAUSE: Duration = Duration::from_millis(400);
/// Characters read in one turn of the main thread.
pub const PIECE: u32 = 256_000;
/// A larger text is not checked, in millions of characters.
const LARGEST: u32 = 200;
/// The most text read to find the column of the cursor.
const LONGEST_RECORD: u32 = 65_536;
/// A message stays in the status bar at least this long: the cursor often moves right after it comes.
const NOTE: Duration = Duration::from_secs(2);
/// What the plugin needs from znotes.
const NEEDS: [&str; 3] = ["panels.cover", "status", "commands.any_tab"];
/// Marks of issues: over the colors of the columns.
const LAYER: u32 = 1;
const SETTING: &str = "check_typing";
/// Texts before and after changes of the delimiter that are known again.
const REMEMBERED: usize = 32;

thread_local! {
    /// Plugin instances by handle: what comes through the main queue finds its instance here, or nothing.
    static APPS: RefCell<HashMap<u64, Weak<RefCell<App>>>> = RefCell::default();
}

/// Runs `f` in the main queue, on the instance it was made for.
pub fn later(host: Host, f: impl FnOnce(&mut App) + Send + 'static) -> bool {
    host.post_to_main(move |h| {
        let app = APPS.with_borrow(|a| a.get(&h.raw().1).and_then(Weak::upgrade));
        if let Some(app) = app {
            f(&mut app.borrow_mut());
        }
    })
    .is_ok()
}

thread_local! {
    /// Changes of the text that came while an instance was at work in `now`: the document, the revision, the replaced range
    /// and the units in its place.
    static MISSED: RefCell<Vec<(Doc, u64, Range16, u32)>> = RefCell::default();
}

/// Runs `f` at once: AppKit has called a class of the plugin, and what comes next must find the work done. `None`: the
/// instance is at work already, or it is gone.
///
/// znotes does not know about this call, so it tells about a change of the text from the middle of it.
pub fn now<R>(host: Host, f: impl FnOnce(&mut App) -> R) -> Option<R> {
    let app = APPS.with_borrow(|a| a.get(&host.raw().1).and_then(Weak::upgrade))?;
    let mut app = app.try_borrow_mut().ok()?;
    let result = f(&mut app);
    for (doc, rev, range, added) in MISSED.take() {
        if let Err(e) = app.text_changed(doc, rev, range, added) {
            host.log(LogLevel::Warn, &format!("a change of the text: {e}"));
        }
    }
    Some(result)
}

/// `None`: znotes is too old.
pub struct Csv(Option<Rc<RefCell<App>>>);

impl Plugin for Csv {
    fn init(host: Host) -> Result<Self> {
        if !NEEDS.iter().all(|n| host.has_capability(n)) {
            // Not from here: znotes would add its own message about a failed start.
            host.post_to_main(|h| h.report_error(&strings::UPDATE.get(h)))?;
            return Ok(Csv(None));
        }
        let app = Rc::new(RefCell::new(App::new(host)?));
        APPS.with_borrow_mut(|a| a.insert(host.raw().1, Rc::downgrade(&app)));
        Ok(Csv(Some(app)))
    }

    fn on_event(&mut self, _host: Host, event: Event<'_>) -> Result<()> {
        let Some(app) = &self.0 else { return Ok(()) };
        if let Ok(mut app) = app.try_borrow_mut() {
            return app.event(event);
        }
        if let Event::TextChanged { doc, rev, range, text } = event {
            MISSED.with_borrow_mut(|m| m.push((doc, rev, range, utf16(text.as_bytes()) as u32)));
        }
        Ok(())
    }

    fn on_command(&mut self, _host: Host, id: &str, doc: Option<Doc>) -> Result<()> {
        self.0.as_ref().map_or(Ok(()), |a| a.borrow_mut().command(id, doc))
    }

    fn deinit(&mut self, host: Host) {
        if let Some(mut app) = self.0.as_ref().and_then(|a| a.try_borrow_mut().ok()) {
            app.leave_cells();
        }
        APPS.with_borrow_mut(|a| a.remove(&host.raw().1));
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    Check,
    /// Which text is this: after an edit in a tab that is not checked by itself.
    Recall,
    /// `from`: the delimiter chosen in the window, `None`: one column.
    Convert {
        from: Option<Delimiter>,
        to: Delimiter,
    },
}

/// Work that is being done for a tab.
pub struct Work {
    id: u64,
    kind: Kind,
    /// By a command: the user waits for the result.
    pub asked: bool,
    /// The table on the screen waits for the text.
    pub keep: bool,
    /// `None`: the whole text.
    part: Option<Range16>,
    /// The delimiter chosen in the window with the result before.
    chosen: Option<Delimiter>,
    /// Known when the reading begins.
    rev: Option<u64>,
    /// Shown when the work is long.
    percent: Option<u8>,
}

pub struct Tab {
    pub doc: Doc,
    /// The tab has been on the screen, so its file is read.
    pub is_awake: bool,
    /// A `.csv` or a `.tsv`: it is checked by itself and has marks and buttons.
    pub own: bool,
    pub tsv: bool,
    pub choice: Choice,
    pub columns: Option<Columns>,
    /// Chosen for the tab: colors of the columns. `None`: as in the settings.
    pub colors: Option<bool>,
    /// The part of the text that has them now, and how many pieces.
    pub painted: Option<Range16>,
    pub colored: usize,
    /// The last check of the whole text is out of date, or there was none.
    is_stale: bool,
    /// Of the whole text.
    whole: Option<Issues>,
    /// Of the part that was checked last.
    part: Option<Issues>,
    pub work: Option<Work>,
    pub note: Option<(String, Instant)>,
    /// What the status bar shows now.
    status: String,
    /// What the toolbar shows now.
    toolbar: Option<(String, Choice, bool, bool)>,
    /// What was chosen for the texts before and after a change of the delimiter: undo and redo bring it back.
    known: Vec<(Stamp, Choice)>,
    /// The one of `known` that the text was last.
    at: Option<usize>,
    /// The panel for the table of the whole text, shown or not.
    pub panel: Option<Panel>,
    /// The table in place of the text.
    pub table: Option<Table>,
    pub widths: Widths,
}

pub struct App {
    pub host: Host,
    testing: bool,
    check_typing: bool,
    pub color_columns: bool,
    pub tabs: HashMap<Key, Tab>,
    pub worker: Worker,
    pub window: Option<Window>,
    ids: u64,
    /// Tests: what VoiceOver was given to read, the longest time in one piece of a text, all the time in events
    /// (typing), all finished checks.
    pub announced: Vec<String>,
    pub longest: Duration,
    pub typing: Duration,
    pub checks: u32,
    /// Tests: the time of the edit that changes a delimiter.
    pub applying: Duration,
    /// Tests: znotes refuses the next change of a delimiter.
    pub refuse_next: bool,
    /// Tests: the longest time to color the visible part.
    pub painting: Duration,
}

impl App {
    fn new(host: Host) -> Result<App> {
        for (id, title) in [
            ("table", &strings::SHOW_TABLE),
            ("table-part", &strings::SHOW_PART),
            ("wider", &strings::WIDER),
            ("narrower", &strings::NARROWER),
            ("check", &strings::CHECK),
            ("next", &strings::NEXT),
            ("previous", &strings::PREVIOUS),
            ("convert", &strings::CONVERT),
            ("colors", &strings::COLORS),
        ] {
            host.register_command(&Command::titled(id, &title.get(host)).any_tab())?;
        }
        // The numbers are those of the list in the toolbar.
        for (n, title) in [&strings::AUTO].into_iter().chain(Delimiter::ALL.iter().map(|d| d.title())).enumerate() {
            let title = strings::DELIMITER_IS.with(host, &[&title.get(host)]);
            host.register_command(&Command::titled(&format!("delimiter-{n}"), &title).any_tab())?;
        }
        for (id, title) in [("header", &strings::HEADER), ("stop", &strings::STOP)] {
            host.register_command(&Command::titled(id, &title.get(host)).any_tab())?;
        }
        Ok(App {
            host,
            testing: std::env::var_os("ZNOTES_TEST_SCRIPT").is_some(),
            check_typing: host.setting_bool(SETTING).unwrap_or(true),
            color_columns: host.setting_bool(colors::SETTING).unwrap_or(true),
            tabs: HashMap::new(),
            worker: Worker::new(Arc::new(move |out| later(host, |a| a.worker_says(out)))),
            window: None,
            ids: 0,
            announced: Vec::new(),
            longest: Duration::ZERO,
            typing: Duration::ZERO,
            checks: 0,
            applying: Duration::ZERO,
            refuse_next: false,
            painting: Duration::ZERO,
        })
    }

    pub fn id(&mut self) -> u64 {
        self.ids += 1;
        self.ids
    }

    fn event(&mut self, event: Event<'_>) -> Result<()> {
        let clock = Instant::now();
        let done = self.react(event);
        self.typing += clock.elapsed();
        done
    }

    fn react(&mut self, event: Event<'_>) -> Result<()> {
        match event {
            Event::DocAttached(doc) => {
                let state = doc.state()?;
                let tab = Tab {
                    doc,
                    is_awake: false,
                    own: false,
                    tsv: false,
                    choice: Choice::decode(&state),
                    columns: None,
                    colors: colors::decode(&state),
                    painted: None,
                    colored: 0,
                    is_stale: true,
                    whole: None,
                    part: None,
                    work: None,
                    note: None,
                    status: String::new(),
                    toolbar: None,
                    known: Vec::new(),
                    at: None,
                    panel: table::create_panel(self.host, doc),
                    table: None,
                    widths: Widths::default(),
                };
                self.tabs.insert(doc.handle(), tab);
                if self.host.active_doc()? == Some(doc) {
                    self.wake(doc.handle())?;
                }
            }
            Event::DocDetached(doc) => {
                let key = doc.handle();
                self.leave_cell(key);
                self.worker.stop(key);
                self.window.take_if(|w| w.key == key);
                self.tabs.remove(&key);
            }
            Event::ActiveDocChanged(Some(doc)) | Event::Scroll(doc) => {
                self.wake(doc.handle())?;
                self.paint(doc.handle(), Why::Scroll);
            }
            // "Save As" may have given the file another extension.
            Event::DidSave(doc) => self.look_at_name(doc.handle())?,
            Event::TextChanged { doc, rev, range, text } => {
                self.text_changed(doc, rev, range, utf16(text.as_bytes()) as u32)?;
            }
            // The session is written after this.
            Event::AppWillTerminate => self.leave_cells(),
            Event::SelectionChanged(doc) => {
                let key = doc.handle();
                self.wake(key)?;
                if let Some(tab) = self.tabs.get_mut(&key) {
                    tab.note.take_if(|n| n.1.elapsed() > NOTE);
                }
                self.show_status(key)?;
            }
            Event::PanelVisibility { doc, panel, visible } => self.panel_turned(doc.handle(), panel, visible)?,
            Event::PanelDestroyed { doc, panel } => self.panel_destroyed(doc.handle(), panel),
            Event::SettingsChanged { key } if key.is_empty() || [SETTING, colors::SETTING].contains(&key) => {
                let on = self.host.setting_bool(colors::SETTING).unwrap_or(true);
                if std::mem::replace(&mut self.color_columns, on) != on {
                    for key in self.own_tabs() {
                        self.paint(key, Why::Change);
                    }
                }
                let on = self.host.setting_bool(SETTING).unwrap_or(true);
                if std::mem::replace(&mut self.check_typing, on) != on {
                    for key in self.own_tabs() {
                        self.typing_check_switched(key)?;
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn text_changed(&mut self, doc: Doc, rev: u64, range: Range16, added: u32) -> Result<()> {
        self.wake(doc.handle())?;
        self.edited(doc.handle(), rev, range, added)?;
        // Drawn together with the edit.
        self.paint(doc.handle(), Why::Edit);
        Ok(())
    }

    fn own_tabs(&self) -> Vec<Key> {
        self.tabs.iter().filter(|t| t.1.own).map(|t| *t.0).collect()
    }

    fn command(&mut self, id: &str, doc: Option<Doc>) -> Result<()> {
        if self.testing && id.starts_with("test-") {
            return testing::command(self, id, doc);
        }
        let Some(key) = doc.map(|d| d.handle()).filter(|k| self.tabs.contains_key(k)) else { return Ok(()) };
        self.wake(key)?;
        // A command is about the text with what was typed.
        if !self.finish_cell(key) {
            return Ok(());
        }
        match id {
            "table" => self.switch_table(key),
            "table-part" => self.show_part(key),
            "wider" | "narrower" => self.widen(key, id == "wider"),
            "check" => self.check(key),
            "next" => self.go(key, true),
            "previous" => self.go(key, false),
            "convert" => self.ask(key),
            "colors" => self.switch_colors(key),
            "header" if self.choose_for_part(key, None) => self.show_toolbar(key),
            "header" => {
                let choice = self.tabs[&key].choice;
                self.choose(key, Choice { header: !choice.header, ..choice })
            }
            "stop" => self.stop(key),
            _ => {
                let n = id
                    .strip_prefix("delimiter")
                    .and_then(|n| n.get(1..)?.parse::<usize>().ok())
                    .ok_or(Error::NOT_FOUND)?;
                let delimiter = n.checked_sub(1).map(|n| Delimiter::ALL[n.min(3)]);
                if self.choose_for_part(key, Some(delimiter)) {
                    return self.show_toolbar(key);
                }
                let choice = self.tabs[&key].choice;
                self.choose(key, Choice { delimiter, ..choice })
            }
        }
    }

    // ---- Tabs ----------------------------------------------------------------------------------------------

    /// The tab is on the screen, so its file is read anyway. Nothing is asked about a tab in the background: znotes would
    /// have to read it from the disk.
    ///
    /// The name is looked at every time: znotes does not tell when a file is renamed in the tree of folders.
    pub fn wake(&mut self, key: Key) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        tab.is_awake = true;
        self.look_at_name(key)?;
        self.table_if_needed(key);
        Ok(())
    }

    fn look_at_name(&mut self, key: Key) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.is_awake) else { return Ok(()) };
        let path = tab.doc.info()?.path.unwrap_or_default().to_lowercase();
        let tsv = path.ends_with(".tsv");
        let own = tsv || path.ends_with(".csv");
        if (own, tsv) == (tab.own, tab.tsv) {
            return Ok(());
        }
        (tab.own, tab.tsv) = (own, tsv);
        if own {
            self.start(key, PAUSE, false, None, None);
        } else {
            (tab.work, tab.whole, tab.part) = (None, None, None);
            tab.doc.clear_decorations(LAYER)?;
            self.worker.stop(key);
            self.paint(key, Why::Change);
        }
        self.show_toolbar(key)?;
        self.show_status(key)
    }

    fn edited(&mut self, key: Key, rev: u64, range: Range16, added: u32) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        if let Some(c) = &mut tab.columns {
            c.text_changed(range.start);
        }
        for issues in [&mut tab.whole, &mut tab.part].into_iter().flatten() {
            issues.edited(range.start, range.len, added);
        }
        let own = tab.own;
        tab.is_stale = true;
        let stays = tab.table.as_mut().is_none_or(|t| t.edited(rev, range, added));
        // What the table shows, and does it need the text again?
        let table = tab.table.as_ref().filter(|_| stays).map(|t| (t.range(), t.is_fresh));
        if own {
            // The next check is of the whole text.
            tab.part = None;
        }
        let work = tab.work.take();
        if !stays {
            self.close_part_later(key);
        }
        if let Some((part, false)) = table {
            self.start(key, table::PAUSE, false, part, None);
        } else if own || matches!(table, Some((None, _))) {
            self.start(key, PAUSE, false, None, None);
        } else {
            self.worker.stop(key);
            self.recall_later(key)?;
        }
        if work.as_ref().is_some_and(|w| w.percent.is_some()) {
            self.show_toolbar(key)?;
        }
        if let Some(w) = work.filter(|w| w.asked) {
            let text =
                if matches!(w.kind, Kind::Convert { .. }) { &strings::CHANGED_DURING } else { &strings::CHANGED };
            self.tell(key, &text.get(self.host))?;
        }
        Ok(())
    }

    /// A tab that is not checked by itself reads its text only when it can be one that is known.
    fn recall_later(&mut self, key: Key) -> Result<()> {
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| !t.known.is_empty()) else { return Ok(()) };
        let length = tab.doc.info()?.length;
        if tab.known.iter().all(|k| k.0.length != length) {
            return Ok(());
        }
        tab.work = Some(Work::new(id, Kind::Recall, false, None));
        let task = Task {
            after: PAUSE,
            reading: Reading::By(None),
            header: false,
            start: 0,
            end: None,
            inside: false,
            job: Job::Stamp,
            keep: false,
        };
        self.worker.start(key, id, task);
        Ok(())
    }

    /// The text is one that is known: what was chosen for it comes back. True: the choice is another one now.
    fn recall(&mut self, key: Key, stamp: Stamp) -> Result<bool> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(false) };
        let Some(i) = tab.known.iter().position(|k| k.0 == stamp).filter(|i| tab.at != Some(*i)) else {
            return Ok(false);
        };
        // What was chosen in the text that is left stays with it.
        if let Some(left) = tab.at.and_then(|at| tab.known.get_mut(at)) {
            left.1 = tab.choice;
        }
        tab.at = Some(i);
        let choice = tab.known[i].1;
        if choice == tab.choice {
            return Ok(false);
        }
        tab.choice = choice;
        tab.save()?;
        Ok(true)
    }

    fn typing_check_switched(&mut self, key: Key) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        if self.check_typing {
            self.start(key, Duration::ZERO, false, None, None);
            return Ok(());
        }
        (tab.whole, tab.part) = (None, None);
        tab.doc.clear_decorations(LAYER)?;
        self.show_status(key)
    }

    fn choose(&mut self, key: Key, choice: Choice) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        tab.choice = choice;
        tab.is_stale = true;
        tab.save()?;
        if tab.own {
            tab.part = None;
            self.start(key, Duration::ZERO, false, None, None);
            self.choice_changed(key);
            return self.show_toolbar(key);
        }
        if tab.table.is_some() {
            self.choice_changed(key);
            return self.show_toolbar(key);
        }
        // There are no buttons to show the choice.
        let delimiter = choice.delimiter.map_or(&strings::AUTO, |d| d.title()).get(self.host);
        let mut text = strings::DELIMITER_IS.with(self.host, &[&delimiter]);
        if choice.header {
            text = text + ". " + &strings::HEADER.get(self.host);
        }
        self.tell(key, &text)
    }

    // ---- Checks --------------------------------------------------------------------------------------------

    fn check(&mut self, key: Key) -> Result<()> {
        if self.is_converting(key) {
            self.stop(key)?;
        }
        // What the table shows, or what is selected in the text.
        let part = match self.tabs[&key].table.as_ref().map(Table::range) {
            Some(shown) => shown,
            None => match self.selected_part(key)? {
                Ok(part) => part,
                Err(()) => return self.tell(key, &strings::SEVERAL.get(self.host)),
            },
        };
        self.start(key, Duration::ZERO, true, part, None);
        Ok(())
    }

    /// The selected part of the text; `None`: nothing is selected, or all of it. `Err`: there are several.
    pub fn selected_part(&self, key: Key) -> Result<std::result::Result<Option<Range16>, ()>> {
        let doc = self.tabs[&key].doc;
        let mut ranges = doc.selection()?.ranges;
        ranges.retain(|r| !r.is_empty());
        Ok(match &*ranges {
            [] => Ok(None),
            [one] => Ok(Some(*one).filter(|r| doc.info().is_ok_and(|i| r.len < i.length))),
            _ => Err(()),
        })
    }

    /// From the window with the result: the same text with another delimiter.
    pub fn check_again(&mut self, key: Key, part: Option<Range16>, rev: u64, chosen: Option<Delimiter>) {
        let is_same = self.tabs.get(&key).and_then(|t| t.doc.info().ok()).is_some_and(|i| i.rev == rev);
        if is_same {
            let shown = self.tabs.get_mut(&key).and_then(|t| t.table.as_mut()?.part.as_mut());
            if let Some(shown) = shown.filter(|p| Some(p.range) == part) {
                shown.delimiter = chosen;
            }
            self.start(key, Duration::ZERO, true, part, chosen);
        }
    }

    /// Instead of the work that is being done for the tab.
    pub fn start(&mut self, key: Key, after: Duration, asked: bool, part: Option<Range16>, chosen: Option<Delimiter>) {
        // A check that comes by itself, or for a table, waits: the change of the delimiter brings one with it.
        if !asked && self.is_converting(key) {
            return;
        }
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let table = tab.table.as_ref().filter(|t| t.range() == part);
        let shown = table.and_then(|t| t.part.as_ref());
        let chosen = chosen.or(shown.and_then(|p| p.delimiter));
        let inside = tab.own && part.is_some();
        // A part of a CSV file is read as the file, any other part has a delimiter of its own.
        let of_tab = tab.choice.delimiter.filter(|_| tab.own || part.is_none());
        let reading = match (chosen.or(of_tab), &tab.columns) {
            (Some(d), _) => Reading::By(Some(d)),
            (None, Some(c)) if inside && !tab.is_stale => Reading::By(c.delimiter),
            _ => Reading::Detect { tsv: tab.tsv, in_whole: inside },
        };
        // The user may say about a part in a table that it has a header.
        let (header, inside) = match shown.and_then(|p| p.header) {
            Some(header) => (header, false),
            None => (tab.choice.header, inside),
        };
        let start = part.map_or(0, |p| p.start);
        let keep = table.is_some();
        tab.work = Some(Work { keep, chosen, ..Work::new(id, Kind::Check, asked, part) });
        let job = Job::Check { stamp: part.is_none() && !tab.known.is_empty() };
        let task = Task { after, reading, header, start, end: None, inside, job, keep };
        self.worker.start(key, id, task);
    }

    fn is_converting(&self, key: Key) -> bool {
        let work = self.tabs.get(&key).and_then(|t| t.work.as_ref());
        work.is_some_and(|w| matches!(w.kind, Kind::Convert { .. }))
    }

    /// The table has stopped the check of the file.
    pub fn check_if_needed(&mut self, key: Key) {
        if self.tabs.get(&key).is_some_and(|t| t.own && t.is_awake && t.is_stale && t.work.is_none()) {
            self.start(key, PAUSE, false, None, None);
        }
    }

    fn stop(&mut self, key: Key) -> Result<()> {
        self.worker.stop(key);
        let Some(work) = self.tabs.get_mut(&key).and_then(|t| t.work.take()) else { return Ok(()) };
        let is_change = matches!(work.kind, Kind::Convert { .. });
        // A table without its text, or with an old one, is not left on the screen. A change of the delimiter that has
        // come instead of its reading is another matter: the reading begins again.
        let is_closed = !is_change && self.close_stale_table(key)?;
        self.show_toolbar(key)?;
        let text = match is_change {
            true => &strings::CHANGE_STOPPED,
            false if is_closed && !work.asked => &strings::READING_STOPPED,
            false => &strings::STOPPED,
        };
        self.tell(key, &text.get(self.host))?;
        if is_change {
            self.resume(key);
        }
        Ok(())
    }

    /// There will be no text for the table. False: it needs none.
    fn close_stale_table(&mut self, key: Key) -> Result<bool> {
        let is_stale = self.tabs.get(&key).and_then(|t| t.table.as_ref()).is_some_and(|t| !t.is_fresh);
        if is_stale {
            self.show_text(key, false)?;
            // The user has stopped the reading of this text: it does not begin again before an edit.
            self.worker.stop(key);
            self.tabs.entry(key).and_modify(|t| t.work = None);
        }
        Ok(is_stale)
    }

    /// A change of the delimiter that has changed nothing has come instead of a check or of the reading for a table.
    fn resume(&mut self, key: Key) {
        self.table_if_needed(key);
        self.check_if_needed(key);
    }

    fn worker_says(&mut self, out: Out) {
        let (Out::Read { key, .. } | Out::Progress { key, .. } | Out::Done { key, .. }) = out;
        let done = match out {
            Out::Read { key, job, at } => self.give(key, job, at),
            Out::Progress { key, job, percent } => self.progress(key, job, percent),
            Out::Done { key, job, done } => self.done(key, job, done),
        };
        if let Err(e) = done {
            self.host.log(LogLevel::Warn, &format!("a check has ended: {e}"));
            self.worker.stop(key);
            if let Some(tab) = self.tabs.get_mut(&key) {
                tab.work = None;
            }
            let _ = self.close_stale_table(key);
            // The tab may be gone: there is nobody to tell then.
            let _ = self.show_toolbar(key).and_then(|()| self.show_status(key));
        }
    }

    /// The work with this number, if nothing has come instead of it.
    fn work(&mut self, key: Key, job: u64) -> Option<(Doc, &mut Work)> {
        let tab = self.tabs.get_mut(&key)?;
        Some((tab.doc, tab.work.as_mut().filter(|w| w.id == job)?))
    }

    /// The next piece of the text for the worker. Between the pieces the main thread is free.
    fn give(&mut self, key: Key, job: u64, at: u32) -> Result<()> {
        let clock = Instant::now();
        let Some((doc, work)) = self.work(key, job) else { return Ok(()) };
        let info = doc.info()?;
        if *work.rev.get_or_insert(info.rev) != info.rev {
            // The event about the edit is on its way and starts the work again.
            return Ok(());
        }
        // A change of the delimiter takes the whole text: it tells which text it was.
        let total = work.part.filter(|_| work.kind == Kind::Check).map_or(info.length, |p| p.end());
        if total > LARGEST * 1_000_000 {
            let (asked, kind) = (work.asked || work.keep, work.kind);
            self.worker.stop(key);
            self.tabs.entry(key).and_modify(|t| {
                (t.work, t.columns, t.whole, t.part) = (None, None, None, None);
            });
            doc.clear_decorations(LAYER)?;
            self.paint(key, Why::Change);
            let is_closed = self.close_stale_table(key)?;
            let largest = LARGEST.to_string();
            let text = match kind {
                Kind::Convert { .. } => strings::TOO_LARGE_TO_CHANGE.get(self.host).into_owned(),
                _ if is_closed => strings::TABLE_TOO_LARGE.with(self.host, &[&largest]),
                _ => strings::TOO_LARGE.with(self.host, &[&largest]),
            };
            // VoiceOver says it only when it was asked for.
            return if asked { self.tell(key, &text) } else { self.note(key, &text) };
        }
        let (piece, length) = colors::read(doc, Range16::new(at, (total - at).min(PIECE)))?;
        self.worker.give(key, job, piece, at + length, total);
        self.longest = self.longest.max(clock.elapsed());
        Ok(())
    }

    fn progress(&mut self, key: Key, job: u64, percent: u8) -> Result<()> {
        let Some((_, work)) = self.work(key, job) else { return Ok(()) };
        if work.percent.replace(percent).is_none() {
            self.show_toolbar(key)?;
        }
        self.show_status(key)
    }

    fn done(&mut self, key: Key, job: u64, done: Option<Done>) -> Result<()> {
        let clock = Instant::now();
        let Some((doc, work)) = self.work(key, job) else { return Ok(()) };
        if work.rev != Some(doc.info()?.rev) {
            return Ok(());
        }
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let Some(work) = tab.work.take() else { return Ok(()) };
        match done {
            Some(Done::Checked(report, stamp, table)) => {
                if stamp.map(|s| self.recall(key, s)).transpose()?.unwrap_or(false) {
                    // It was read by another delimiter.
                    self.start(key, Duration::ZERO, work.asked, work.part, work.chosen);
                    return Ok(());
                }
                self.checked(key, doc, &work, (*report, table), clock)
            }
            Some(Done::Stamped(stamp)) => self.recall(key, stamp).map(drop),
            Some(Done::Converted(change)) => self.converted(key, doc, &work, *change),
            Some(Done::Refused(error)) => self.refused(key, doc, &error),
            Some(Done::TooLarge) => {
                self.resume(key);
                self.show_toolbar(key)?;
                self.tell(key, &strings::TOO_LARGE_TO_CHANGE.get(self.host))
            }
            None => {
                let is_change = matches!(work.kind, Kind::Convert { .. });
                if is_change {
                    self.resume(key);
                }
                let is_closed = !is_change && self.close_stale_table(key)?;
                self.show_toolbar(key)?;
                let text = match is_change {
                    true => &strings::CHANGE_FAILED,
                    false if is_closed && !work.asked => &strings::TABLE_FAILED,
                    false => &strings::FAILED,
                };
                self.tell(key, &text.get(self.host))
            }
        }
    }

    fn checked(
        &mut self,
        key: Key,
        doc: Doc,
        work: &Work,
        (report, table): (Report, Option<Box<Data>>),
        clock: Instant,
    ) -> Result<()> {
        let check_typing = self.check_typing;
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        self.checks += 1;
        let (columns, issues, summary) = doc::split(report);
        let own = tab.own;
        if work.part.is_some() {
            // Reading for a table is not a check.
            if work.asked {
                tab.part = Some(issues);
            }
        } else {
            (tab.columns, tab.is_stale) = (Some(columns), false);
            if work.asked {
                tab.part = None;
            }
            if work.asked || (own && check_typing) {
                tab.whole = Some(issues);
            }
            if own && check_typing {
                let marks = tab.whole.as_ref().map(|i| doc::marks(&i.findings)).unwrap_or_default();
                doc.set_decorations(work.rev.unwrap_or(0), LAYER, &marks)?;
            }
        }
        let is_stale = tab.is_stale;
        if work.part.is_none() {
            self.paint(key, Why::Change);
        }
        if own && is_stale {
            // The check of a part has come instead of that of the whole text.
            self.start(key, PAUSE, false, None, None);
        }
        // The table may be another one by now.
        let is_shown = tab_shows(self.tabs.get(&key), work.part);
        if let Some(table) = table.filter(|_| is_shown) {
            self.table_ready(key, *table)?;
        }
        self.table_if_needed(key);
        self.show_toolbar(key)?;
        self.longest = self.longest.max(clock.elapsed());
        if work.asked {
            return self.show(key, doc, work, &summary);
        }
        self.show_status(key)
    }

    // ---- The change of the delimiter -----------------------------------------------------------------------

    /// The window that asks which delimiter the text has and which one it is to have.
    fn ask(&mut self, key: Key) -> Result<()> {
        if self.is_converting(key) {
            return Ok(());
        }
        let Some(tab) = self.tabs.get(&key) else { return Ok(()) };
        let info = tab.doc.info()?;
        // What the table shows, or what is selected in the text.
        let part = match tab.table.as_ref().map(Table::range) {
            Some(shown) => shown,
            None => match self.selected_part(key)? {
                Ok(part) => part,
                Err(()) => return self.tell(key, &strings::SEVERAL_TO_CHANGE.get(self.host)),
            },
        };
        let from = self.reading(key, part)?;
        self.show_question(key, part, info.rev, from);
        Ok(())
    }

    /// The delimiter the text or its part is read by now.
    pub fn reading(&self, key: Key, part: Option<Range16>) -> Result<Option<Delimiter>> {
        let tab = &self.tabs[&key];
        // The table of a part may read it in its own way.
        let shown = tab.table.as_ref().filter(|t| part.is_some() && t.range() == part);
        if let Some(t) = shown {
            let chosen = t.part.as_ref().and_then(|p| p.delimiter);
            if let Some(d) = chosen.map(Some).or_else(|| t.data().map(|d| d.delimiter)) {
                return Ok(d);
            }
        }
        if let Some(d) = tab.choice.delimiter.filter(|_| tab.own || part.is_none()) {
            return Ok(Some(d));
        }
        // A part of a CSV file is read as the file, any other part has a delimiter of its own.
        let alone = part.filter(|_| !tab.own);
        if let Some(c) = tab.columns.as_ref().filter(|_| !tab.is_stale && alone.is_none()) {
            return Ok(c.delimiter);
        }
        let (start, length) = match alone {
            Some(r) => (r.start, r.len),
            None => (0, tab.doc.info()?.length),
        };
        colors::detect_head(tab.doc, start, length, tab.tsv)
    }

    /// The answer of the window. `rev`: of the text it was asked about.
    pub fn convert(&mut self, key: Key, part: Option<Range16>, rev: u64, from: Option<Delimiter>, to: Delimiter) {
        if let Err(e) = self.start_convert(key, part, rev, from, to) {
            self.host.log(LogLevel::Warn, &format!("a delimiter is not changed: {e}"));
        }
    }

    fn start_convert(
        &mut self,
        key: Key,
        part: Option<Range16>,
        rev: u64,
        from: Option<Delimiter>,
        to: Delimiter,
    ) -> Result<()> {
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        if tab.doc.info()?.rev != rev {
            return self.tell(key, &strings::CHANGED_DURING.get(self.host));
        }
        let cursor = tab.doc.selection()?.ranges.first().map_or(0, |r| r.start);
        // A tab that was never on the screen has nothing visible.
        let top = tab.doc.visible_range().map_or(0, |r| r.start);
        tab.work = Some(Work { rev: Some(rev), ..Work::new(id, Kind::Convert { from, to }, true, part) });
        let task = Task {
            after: Duration::ZERO,
            reading: Reading::By(from),
            header: false,
            start: part.map_or(0, |p| p.start),
            end: part.map(|p| p.end()),
            inside: false,
            job: Job::Convert { to, tsv: tab.tsv, marks: [cursor, top] },
            keep: false,
        };
        self.worker.start(key, id, task);
        Ok(())
    }

    /// The new text goes into the document at once, and one undo takes all of it back.
    fn converted(&mut self, key: Key, doc: Doc, work: &Work, change: Change) -> Result<()> {
        let (Some(rev), Kind::Convert { from, to }) = (work.rev, work.kind) else { return Ok(()) };
        let is_same = change.edits.is_empty();
        if change.is_absent || (is_same && from.is_none()) {
            // The text does not have what it was to be changed from: it is read as before.
            self.resume(key);
            self.show_toolbar(key)?;
            return self.tell(key, &strings::NOT_IN_TEXT.get(self.host));
        }
        // The delimiter the whole text is read by, before the edit.
        let before = self.reading(key, None)?;
        let edits: Vec<Edit> =
            change.edits.into_iter().map(|(at, len, text)| Edit::new(Range16::new(at, len), text)).collect();
        let clock = Instant::now();
        // znotes refuses an edit of another revision.
        let rev = if std::mem::take(&mut self.refuse_next) { rev.wrapping_add(1) } else { rev };
        if let Err(e) = doc.apply_edits(rev, &edits, &strings::UNDO_NAME.get(self.host)) {
            self.resume(key);
            self.show_toolbar(key)?;
            self.host.log(LogLevel::Warn, &format!("a delimiter is not changed: {e}"));
            return self.tell(key, &strings::CHANGE_FAILED.get(self.host));
        }
        // znotes has put the break of the tab in the place of line feeds: the plugin is not told which one it is.
        let has_other_breaks = doc.info()?.length != change.after.length;
        let [cursor, top] = change.marks;
        match work.part {
            // The part stays selected.
            Some(p) => doc.set_selection(&[Range16::new(p.start, change.end - p.start)])?,
            None => doc.set_selection(&[Range16::new(cursor, 0)])?,
        }
        // Not possible in a tab that was never on the screen.
        let _ = doc.scroll_to(top, false);
        self.applying = clock.elapsed();
        if let Some(tab) = self.tabs.get_mut(&key) {
            let old = tab.choice;
            let delimiter = match work.part {
                // The file is read as it was, so that is chosen now.
                Some(_) if tab.own => old.delimiter.or(before),
                Some(_) => old.delimiter,
                // It stays found by itself when that gives the new one.
                None if old.delimiter.is_none() && change.is_detected => None,
                None => Some(to),
            };
            tab.choice = Choice { delimiter, ..old };
            tab.save()?;
            (tab.columns, tab.part, tab.is_stale) = (None, None, true);
            if change.before != change.after {
                tab.remember(change.before, old);
                tab.at = Some(tab.remember(change.after, tab.choice));
            }
        }
        self.paint(key, Why::Change);
        if is_same {
            // No edit comes that would read the text again.
            self.resume(key);
        }
        self.show_toolbar(key)?;
        let text = if has_other_breaks {
            strings::BREAKS_CHANGED.get(self.host).into_owned()
        } else if is_same {
            strings::NOTHING_TO_CHANGE.get(self.host).into_owned()
        } else {
            strings::REPLACED.with(self.host, &[&change.replaced.to_string(), &change.quoted.to_string()])
        };
        self.tell(key, &text)
    }

    /// The text has an error: it is shown, and nothing is changed.
    fn refused(&mut self, key: Key, doc: Doc, error: &Finding) -> Result<()> {
        // The error is shown in the text.
        self.show_text(key, false)?;
        doc.set_selection(&[Range16::new(error.at, 0)])?;
        self.resume(key);
        self.show_toolbar(key)?;
        let why = doc::describe(self.host, error);
        let text = format!("{}. {why}", strings::NOT_CHANGED.get(self.host));
        self.tell(key, &text)?;
        if self.host.active_doc()? == Some(doc) {
            self.show_refusal(key, &why);
        }
        Ok(())
    }

    /// The result the user has asked for: the cursor goes to the first issue, a window tells the rest.
    fn show(&mut self, key: Key, doc: Doc, work: &Work, report: &Summary) -> Result<()> {
        if let Some(tab) = self.tabs.get_mut(&key) {
            tab.note = None;
        }
        if let Some(f) = &report.first {
            self.show_text(key, false)?;
            doc.set_selection(&[Range16::new(f.at, 0)])?;
        }
        self.show_status(key)?;
        let own = self.tabs.get(&key).is_some_and(|t| t.own);
        let shown = Shown {
            key,
            report,
            part: work.part,
            rev: work.rev.unwrap_or(0),
            choose: !own || work.part.is_some(),
            chosen: work.chosen,
        };
        // The user may be in another tab by now.
        if self.host.active_doc()? == Some(doc) && self.show_result(shown) {
            return Ok(());
        }
        self.tell(key, &doc::heading(self.host, report))
    }

    /// To the next or the previous issue.
    fn go(&mut self, key: Key, forward: bool) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let doc = tab.doc;
        // A part without issues says nothing about the rest of the file.
        let part = tab.part.as_mut().filter(|p| !p.findings.is_empty() || (!tab.own && tab.whole.is_none()));
        let Some(issues) = part.or(tab.whole.as_mut()) else {
            // Nothing is known yet: the check goes to the first one itself.
            if tab.part.is_some() {
                self.start(key, Duration::ZERO, true, None, None);
                return Ok(());
            }
            return self.check(key);
        };
        let ranges = doc.selection()?.ranges;
        let cursor = ranges.first().map_or(0, |r| r.start);
        let Some(finding) = issues.go(cursor, forward).cloned() else {
            return self.tell(key, &strings::GOOD.get(self.host));
        };
        tab.note = None;
        self.show_text(key, false)?;
        doc.set_selection(&[Range16::new(finding.at, 0)])?;
        self.say(&doc::describe(self.host, &finding));
        self.show_status(key)
    }

    // ---- What is shown -------------------------------------------------------------------------------------

    pub fn say(&mut self, text: &str) {
        announce(text);
        if self.testing {
            self.announced.push(text.to_string());
        }
    }

    /// A message for the user, also for VoiceOver.
    pub fn tell(&mut self, key: Key, text: &str) -> Result<()> {
        self.say(text);
        self.note(key, text)
    }

    fn note(&mut self, key: Key, text: &str) -> Result<()> {
        if let Some(tab) = self.tabs.get_mut(&key) {
            tab.note = Some((text.to_string(), Instant::now()));
        }
        self.show_status(key)
    }

    pub fn show_status(&mut self, key: Key) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.is_awake) else { return Ok(()) };
        let host = self.host;
        let mut parts = Vec::new();
        if let Some((work, percent)) = tab.work.as_ref().and_then(|w| Some((w, w.percent?))) {
            let text = match work.kind {
                Kind::Convert { .. } => &strings::CHANGING,
                _ if work.keep && !work.asked => &strings::READING,
                _ => &strings::CHECKING,
            };
            parts.push(text.with(host, &[&percent.to_string()]));
        }
        parts.extend(tab.note.iter().map(|n| n.0.clone()));
        if let Some(table) = &tab.table {
            // The cursor is not seen: the current cell is in its place.
            if let Some(((cell, unit), data)) = table.current().zip(table.data()) {
                let here = [&tab.part, &tab.whole].into_iter().flatten().find_map(|i| i.under(unit));
                parts.extend(here.map(|f| doc::describe(host, f)));
                parts.push(table::place(host, &data, cell));
            }
        } else if tab.own || tab.part.is_some() || tab.whole.is_some() {
            let cursor = tab.doc.selection()?.ranges.first().map_or(0, |r| r.start);
            // The status bar may be too narrow for both: the issue under the cursor comes before the column.
            let here = [&tab.part, &tab.whole].into_iter().flatten().find_map(|i| i.under(cursor));
            parts.extend(here.map(|f| doc::describe(host, f)));
            if let Some(column) = tab.column(cursor).filter(|_| tab.own) {
                let name = tab.columns.as_ref().filter(|_| tab.choice.header).and_then(|c| c.name(column));
                parts.push(doc::describe_column(host, column, name));
            }
            let all = tab.whole.as_ref().filter(|_| tab.own && self.check_typing && here.is_none());
            parts.extend(all.and_then(Issues::most_important).map(|f| doc::describe(host, f)));
        }
        let status = doc::status(&parts);
        // It is the same after most of the keys.
        if status == tab.status {
            return Ok(());
        }
        tab.doc.set_status(&status)?;
        tab.status = status;
        Ok(())
    }

    pub fn show_toolbar(&mut self, key: Key) -> Result<()> {
        let host = self.host;
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let choice = tab.table.as_ref().map_or(tab.choice, |t| t.choice(tab.choice));
        let found = match &tab.table {
            Some(t) if t.part.is_some() => t.data().map(|d| d.delimiter),
            _ => tab.columns.as_ref().map(|c| c.delimiter),
        };
        let auto = auto_title(host, found.filter(|_| choice.delimiter.is_none()));
        let is_long = tab.work.as_ref().is_some_and(|w| w.percent.is_some());
        let is_table = tab.table.is_some();
        let now = (auto, choice, is_long, is_table);
        if !tab.own && !is_long && !is_table {
            return if tab.toolbar.take().is_some() { host.set_toolbar(Some(tab.doc), &[]) } else { Ok(()) };
        }
        if tab.toolbar.as_ref() == Some(&now) {
            return Ok(());
        }
        let text = |t: &strings::Text| t.get(host);
        let [table, stop, delimiter, header, check, next, previous] = [
            text(&strings::SHOW_TABLE),
            text(&strings::STOP),
            text(&strings::DELIMITER),
            text(&strings::HEADER),
            text(&strings::CHECK),
            text(&strings::NEXT),
            text(&strings::PREVIOUS),
        ];
        let titles = Delimiter::ALL.map(|d| text(d.title()));
        let mut items = vec![];
        if is_long {
            items.push(ToolbarItem::button("stop", &stop, "stop").symbol("stop.circle"));
        }
        if tab.own || is_table {
            let options = [&*now.0].into_iter().chain(titles.iter().map(|t| &**t)).collect();
            let chosen = choice.delimiter.and_then(|d| Delimiter::ALL.iter().position(|x| *x == d));
            items.extend([
                ToolbarItem::toggle("table", &table, "table", is_table).symbol("tablecells"),
                ToolbarItem::dropdown("delimiter", &delimiter, "delimiter", options)
                    .selected(chosen.map_or(0, |i| i as u16 + 1)),
                ToolbarItem::toggle("header", &header, "header", choice.header)
                    .symbol("rectangle.topthird.inset.filled"),
                ToolbarItem::separator("line"),
                ToolbarItem::button("check", &check, "check").symbol("checkmark.circle"),
                ToolbarItem::button("previous", &previous, "previous").symbol("chevron.up"),
                ToolbarItem::button("next", &next, "next").symbol("chevron.down"),
            ]);
        }
        host.set_toolbar(Some(tab.doc), &items)?;
        tab.toolbar = Some(now);
        Ok(())
    }

    /// Tests.
    pub fn state(&self, key: Key) -> Option<(bool, usize, Option<&Columns>)> {
        let tab = self.tabs.get(&key)?;
        let issues = tab.part.as_ref().or(tab.whole.as_ref());
        Some((tab.work.is_some(), issues.map_or(0, |i| i.findings.len()), tab.columns.as_ref()))
    }
}

impl Work {
    fn new(id: u64, kind: Kind, asked: bool, part: Option<Range16>) -> Work {
        Work { id, kind, asked, keep: false, part, chosen: None, rev: None, percent: None }
    }
}

fn tab_shows(tab: Option<&Tab>, part: Option<Range16>) -> bool {
    tab.and_then(|t| t.table.as_ref()).is_some_and(|t| t.range() == part)
}

impl Tab {
    /// What was chosen goes into the session.
    pub fn save(&self) -> Result<()> {
        self.doc.set_state((self.choice.encode() + colors::encode(self.colors)).as_bytes())
    }

    /// The place of the text in `known`.
    fn remember(&mut self, stamp: Stamp, choice: Choice) -> usize {
        if let Some(i) = self.known.iter().position(|k| k.0 == stamp) {
            self.known[i].1 = choice;
            return i;
        }
        if self.known.len() == REMEMBERED {
            self.known.remove(0);
        }
        self.known.push((stamp, choice));
        self.known.len() - 1
    }

    /// The column of the cursor, from 1. The text is read from the start of the record, so it is right also before the next
    /// check. `None`: nothing is known yet, or the record is too long.
    fn column(&self, cursor: u32) -> Option<u32> {
        let columns = self.columns.as_ref()?;
        let start = columns.record_before(cursor)?;
        let length = cursor - start;
        if length > LONGEST_RECORD {
            return None;
        }
        let text = self.doc.text_range(Range16::new(start, length)).ok()?;
        Some(last_column(&text, columns.delimiter))
    }
}
