//! The plugin: tabs, commands, events of the host.

use crate::check::{utf16, Report};
use crate::doc::{self, Choice, Columns, Issues, Summary};
use crate::forms::{announce, auto_title, Shown, Window};
use crate::parse::{last_column, Delimiter};
use crate::table::{self, data::Data, Table, Widths};
use crate::worker::{Key, Out, Reading, Task, Worker};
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
const PIECE: u32 = 256_000;
/// A larger text is not checked, in millions of characters.
const LARGEST: u32 = 200;
/// The most text read to find the column of the cursor.
const LONGEST_RECORD: u32 = 65_536;
/// A message stays in the status bar at least this long: the cursor often moves right after it comes.
const NOTE: Duration = Duration::from_secs(2);
/// What the plugin needs from znotes.
const NEEDS: [&str; 3] = ["panels.cover", "status", "commands.any_tab"];
const LAYER: u32 = 0;
const SETTING: &str = "check_typing";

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
        self.0.as_ref().map_or(Ok(()), |a| a.borrow_mut().event(event))
    }

    fn on_command(&mut self, _host: Host, id: &str, doc: Option<Doc>) -> Result<()> {
        self.0.as_ref().map_or(Ok(()), |a| a.borrow_mut().command(id, doc))
    }

    fn deinit(&mut self, host: Host) {
        APPS.with_borrow_mut(|a| a.remove(&host.raw().1));
    }
}

/// Work that is being done for a tab.
pub struct Work {
    id: u64,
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
    tsv: bool,
    pub choice: Choice,
    columns: Option<Columns>,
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
            tabs: HashMap::new(),
            worker: Worker::new(Arc::new(move |out| later(host, |a| a.worker_says(out)))),
            window: None,
            ids: 0,
            announced: Vec::new(),
            longest: Duration::ZERO,
            typing: Duration::ZERO,
            checks: 0,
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
                let tab = Tab {
                    doc,
                    is_awake: false,
                    own: false,
                    tsv: false,
                    choice: Choice::decode(&doc.state()?),
                    columns: None,
                    is_stale: true,
                    whole: None,
                    part: None,
                    work: None,
                    note: None,
                    status: String::new(),
                    toolbar: None,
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
                self.worker.stop(key);
                self.window.take_if(|w| w.key == key);
                self.tabs.remove(&key);
            }
            Event::ActiveDocChanged(Some(doc)) | Event::Scroll(doc) => self.wake(doc.handle())?,
            // "Save As" may have given the file another extension.
            Event::DidSave(doc) => self.look_at_name(doc.handle())?,
            Event::TextChanged { doc, range, text, .. } => {
                self.wake(doc.handle())?;
                self.edited(doc.handle(), range, utf16(text.as_bytes()) as u32)?;
            }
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
            Event::SettingsChanged { key } if key.is_empty() || key == SETTING => {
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

    fn own_tabs(&self) -> Vec<Key> {
        self.tabs.iter().filter(|t| t.1.own).map(|t| *t.0).collect()
    }

    fn command(&mut self, id: &str, doc: Option<Doc>) -> Result<()> {
        if self.testing && id.starts_with("test-") {
            return testing::command(self, id, doc);
        }
        let Some(key) = doc.map(|d| d.handle()).filter(|k| self.tabs.contains_key(k)) else { return Ok(()) };
        self.wake(key)?;
        match id {
            "table" => self.switch_table(key),
            "table-part" => self.show_part(key),
            "wider" | "narrower" => self.widen(key, id == "wider"),
            "check" => self.check(key),
            "next" => self.go(key, true),
            "previous" => self.go(key, false),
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
        }
        self.show_toolbar(key)?;
        self.show_status(key)
    }

    fn edited(&mut self, key: Key, range: Range16, added: u32) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        if let Some(c) = &mut tab.columns {
            c.text_changed(range.start);
        }
        for issues in [&mut tab.whole, &mut tab.part].into_iter().flatten() {
            issues.edited(range.start, range.len, added);
        }
        let own = tab.own;
        tab.is_stale = true;
        if let Some(table) = &mut tab.table {
            table.edited();
        }
        let table = tab.table.as_ref().map(|t| t.part.is_some());
        if own {
            // The next check is of the whole text.
            tab.part = None;
        }
        let work = tab.work.take();
        if table == Some(true) {
            self.close_part_later(key);
        }
        if table == Some(false) {
            self.start(key, table::PAUSE, false, None, None);
        } else if own {
            self.start(key, PAUSE, false, None, None);
        } else {
            self.worker.stop(key);
        }
        if work.as_ref().is_some_and(|w| w.percent.is_some()) {
            self.show_toolbar(key)?;
        }
        if work.is_some_and(|w| w.asked) {
            self.tell(key, &strings::CHANGED.get(self.host))?;
        }
        Ok(())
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
        tab.doc.set_state(choice.encode().as_bytes())?;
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
        tab.work = Some(Work { id, asked, keep, part, chosen, rev: None, percent: None });
        self.worker.start(key, id, Task { after, reading, header, start, inside, keep });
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
        // A table without its text, or with an old one, is not left on the screen.
        let is_closed = self.close_stale_table(key)?;
        self.show_toolbar(key)?;
        let text = if is_closed && !work.asked { &strings::READING_STOPPED } else { &strings::STOPPED };
        self.tell(key, &text.get(self.host))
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

    fn worker_says(&mut self, out: Out) {
        let (Out::Read { key, .. } | Out::Progress { key, .. } | Out::Done { key, .. }) = out;
        let done = match out {
            Out::Read { key, job, at } => self.give(key, job, at),
            Out::Progress { key, job, percent } => self.progress(key, job, percent),
            Out::Done { key, job, report, table } => self.done(key, job, report, table),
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
        let total = work.part.map_or(info.length, |p| p.end());
        if total > LARGEST * 1_000_000 {
            let asked = work.asked || work.keep;
            self.worker.stop(key);
            self.tabs.entry(key).and_modify(|t| {
                (t.work, t.columns, t.whole, t.part) = (None, None, None, None);
            });
            doc.clear_decorations(LAYER)?;
            let is_closed = self.close_stale_table(key)?;
            let text = if is_closed { &strings::TABLE_TOO_LARGE } else { &strings::TOO_LARGE };
            let text = text.with(self.host, &[&LARGEST.to_string()]);
            // VoiceOver says it only when it was asked for.
            return if asked { self.tell(key, &text) } else { self.note(key, &text) };
        }
        let mut length = (total - at).min(PIECE);
        let piece = match doc.text_range(Range16::new(at, length)) {
            // In the middle of a pair of surrogates.
            Err(Error::OUT_OF_RANGE) if length > 1 => {
                length -= 1;
                doc.text_range(Range16::new(at, length))?
            }
            other => other?,
        };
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

    fn done(&mut self, key: Key, job: u64, report: Option<Box<Report>>, table: Option<Box<Data>>) -> Result<()> {
        let clock = Instant::now();
        let Some((doc, work)) = self.work(key, job) else { return Ok(()) };
        if work.rev != Some(doc.info()?.rev) {
            return Ok(());
        }
        let check_typing = self.check_typing;
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let Some(work) = tab.work.take() else { return Ok(()) };
        let Some(report) = report else {
            let is_closed = self.close_stale_table(key)?;
            self.show_toolbar(key)?;
            let text = if is_closed && !work.asked { &strings::TABLE_FAILED } else { &strings::FAILED };
            return self.tell(key, &text.get(self.host));
        };
        self.checks += 1;
        let (columns, issues, summary) = doc::split(*report);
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
        if own && tab.is_stale {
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
            return self.show(key, doc, &work, &summary);
        }
        self.show_status(key)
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
            let text = if work.keep && !work.asked { strings::READING } else { strings::CHECKING };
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

fn tab_shows(tab: Option<&Tab>, part: Option<Range16>) -> bool {
    tab.and_then(|t| t.table.as_ref()).is_some_and(|t| t.range() == part)
}

impl Tab {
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
