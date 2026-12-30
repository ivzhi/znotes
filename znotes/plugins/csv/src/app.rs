//! The plugin: tabs, commands, events of the host.

use crate::check::{utf16, Finding, Report};
use crate::delimiter::detect;
use crate::doc::{self, Choice, Columns, Issues, Summary};
use crate::forms::{announce, auto_title, Shown, Window};
use crate::parse::{last_column, Delimiter};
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    Check,
    /// Which text is this: after an edit in a tab that is not checked by itself.
    Recall,
    /// To this delimiter.
    Convert(Delimiter),
}

/// Work that is being done for a tab.
struct Work {
    id: u64,
    kind: Kind,
    /// By a command: the user waits for the result.
    asked: bool,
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
    doc: Doc,
    /// The tab has been on the screen, so its file is read.
    is_awake: bool,
    /// A `.csv` or a `.tsv`: it is checked by itself and has marks and buttons.
    own: bool,
    tsv: bool,
    choice: Choice,
    columns: Option<Columns>,
    /// The last check of the whole text is out of date, or there was none.
    is_stale: bool,
    /// Of the whole text.
    whole: Option<Issues>,
    /// Of the part that was checked last.
    part: Option<Issues>,
    work: Option<Work>,
    note: Option<(String, Instant)>,
    /// What the status bar shows now.
    status: String,
    /// What the toolbar shows now.
    toolbar: Option<(String, Choice, bool)>,
    /// What was chosen for the texts before and after a change of the delimiter: undo and redo bring it back.
    known: Vec<(Stamp, Choice)>,
    /// The one of `known` that the text was last.
    at: Option<usize>,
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
    /// Tests: the time of the edit that changes a delimiter.
    pub applying: Duration,
}

impl App {
    fn new(host: Host) -> Result<App> {
        for (id, title) in [
            ("check", &strings::CHECK),
            ("next", &strings::NEXT),
            ("previous", &strings::PREVIOUS),
            ("convert", &strings::CONVERT),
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
            applying: Duration::ZERO,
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
                    known: Vec::new(),
                    at: None,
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
            "check" => self.check(key),
            "next" => self.go(key, true),
            "previous" => self.go(key, false),
            "convert" => self.ask(key),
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
                let choice = self.tabs[&key].choice;
                self.choose(key, Choice { delimiter: n.checked_sub(1).map(|n| Delimiter::ALL[n.min(3)]), ..choice })
            }
        }
    }

    // ---- Tabs ----------------------------------------------------------------------------------------------

    /// The tab is on the screen, so its file is read anyway. Nothing is asked about a tab in the background: znotes would
    /// have to read it from the disk.
    ///
    /// The name is looked at every time: znotes does not tell when a file is renamed in the tree of folders.
    fn wake(&mut self, key: Key) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        tab.is_awake = true;
        self.look_at_name(key)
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
        if own {
            // The next check is of the whole text.
            tab.part = None;
        }
        let work = tab.work.take();
        if own {
            self.start(key, PAUSE, false, None, None);
        } else {
            self.worker.stop(key);
            self.recall_later(key)?;
        }
        if work.as_ref().is_some_and(|w| w.percent.is_some()) {
            self.show_toolbar(key)?;
        }
        if let Some(w) = work.filter(|w| w.asked) {
            let text = if matches!(w.kind, Kind::Convert(_)) { &strings::CHANGED_DURING } else { &strings::CHANGED };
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
        tab.doc.set_state(choice.encode().as_bytes())?;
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
        tab.doc.set_state(choice.encode().as_bytes())?;
        if tab.own {
            tab.part = None;
            self.start(key, Duration::ZERO, false, None, None);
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
        let doc = self.tabs[&key].doc;
        let mut ranges = doc.selection()?.ranges;
        ranges.retain(|r| !r.is_empty());
        let part = match &*ranges {
            [] => None,
            [one] => Some(*one).filter(|r| doc.info().is_ok_and(|i| r.len < i.length)),
            _ => return self.tell(key, &strings::SEVERAL.get(self.host)),
        };
        self.start(key, Duration::ZERO, true, part, None);
        Ok(())
    }

    /// From the window with the result: the same text with another delimiter.
    pub fn check_again(&mut self, key: Key, part: Option<Range16>, rev: u64, chosen: Option<Delimiter>) {
        let is_same = self.tabs.get(&key).and_then(|t| t.doc.info().ok()).is_some_and(|i| i.rev == rev);
        if is_same {
            self.start(key, Duration::ZERO, true, part, chosen);
        }
    }

    /// Instead of the work that is being done for the tab.
    fn start(&mut self, key: Key, after: Duration, asked: bool, part: Option<Range16>, chosen: Option<Delimiter>) {
        // A check that comes by itself waits: the change of the delimiter brings one with it.
        if !asked && self.is_converting(key) {
            return;
        }
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let inside = tab.own && part.is_some();
        // A part of a CSV file is read as the file, any other part has a delimiter of its own.
        let of_tab = tab.choice.delimiter.filter(|_| tab.own || part.is_none());
        let reading = match (chosen.or(of_tab), &tab.columns) {
            (Some(d), _) => Reading::By(Some(d)),
            (None, Some(c)) if inside && !tab.is_stale => Reading::By(c.delimiter),
            _ => Reading::Detect { tsv: tab.tsv, in_whole: inside },
        };
        let start = part.map_or(0, |p| p.start);
        tab.work = Some(Work { chosen, ..Work::new(id, Kind::Check, asked, part) });
        let job = Job::Check { stamp: part.is_none() && !tab.known.is_empty() };
        self.worker.start(key, id, Task { after, reading, header: tab.choice.header, start, end: None, inside, job });
    }

    fn is_converting(&self, key: Key) -> bool {
        let work = self.tabs.get(&key).and_then(|t| t.work.as_ref());
        work.is_some_and(|w| matches!(w.kind, Kind::Convert(_)))
    }

    fn stop(&mut self, key: Key) -> Result<()> {
        self.worker.stop(key);
        if let Some(work) = self.tabs.get_mut(&key).and_then(|t| t.work.take()) {
            self.show_toolbar(key)?;
            let text = if matches!(work.kind, Kind::Convert(_)) { &strings::CHANGE_STOPPED } else { &strings::STOPPED };
            self.tell(key, &text.get(self.host))?;
            if matches!(work.kind, Kind::Convert(_)) {
                self.resume(key);
            }
        }
        Ok(())
    }

    /// A change of the delimiter that has changed nothing has come instead of the check that waited.
    fn resume(&mut self, key: Key) {
        if self.tabs.get(&key).is_some_and(|t| t.own && t.is_stale) {
            self.start(key, PAUSE, false, None, None);
        }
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
            let (asked, kind) = (work.asked, work.kind);
            self.worker.stop(key);
            self.tabs.entry(key).and_modify(|t| {
                (t.work, t.columns, t.whole, t.part) = (None, None, None, None);
            });
            doc.clear_decorations(LAYER)?;
            let text = match kind {
                Kind::Convert(_) => strings::TOO_LARGE_TO_CHANGE.get(self.host).into_owned(),
                _ => strings::TOO_LARGE.with(self.host, &[&LARGEST.to_string()]),
            };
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

    fn done(&mut self, key: Key, job: u64, done: Option<Done>) -> Result<()> {
        let clock = Instant::now();
        let Some((doc, work)) = self.work(key, job) else { return Ok(()) };
        if work.rev != Some(doc.info()?.rev) {
            return Ok(());
        }
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let Some(work) = tab.work.take() else { return Ok(()) };
        match done {
            Some(Done::Checked(report, stamp)) => {
                if stamp.map(|s| self.recall(key, s)).transpose()?.unwrap_or(false) {
                    // It was read by another delimiter.
                    self.start(key, Duration::ZERO, work.asked, work.part, work.chosen);
                    return Ok(());
                }
                self.checked(key, doc, &work, *report, clock)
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
                let is_change = matches!(work.kind, Kind::Convert(_));
                if is_change {
                    self.resume(key);
                }
                self.show_toolbar(key)?;
                let text = if is_change { &strings::CHANGE_FAILED } else { &strings::FAILED };
                self.tell(key, &text.get(self.host))
            }
        }
    }

    fn checked(&mut self, key: Key, doc: Doc, work: &Work, report: Report, clock: Instant) -> Result<()> {
        let check_typing = self.check_typing;
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        self.checks += 1;
        let (columns, issues, summary) = doc::split(report);
        let own = tab.own;
        if work.part.is_some() {
            tab.part = Some(issues);
        } else {
            (tab.columns, tab.is_stale) = (Some(columns), false);
            if work.asked {
                tab.part = None;
            }
            if work.asked || check_typing {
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
        let doc = tab.doc;
        let mut ranges = doc.selection()?.ranges;
        ranges.retain(|r| !r.is_empty());
        let info = doc.info()?;
        let part = match &*ranges {
            [] => None,
            [one] => Some(*one).filter(|r| r.len < info.length),
            _ => return self.tell(key, &strings::SEVERAL_TO_CHANGE.get(self.host)),
        };
        let from = self.reading(key, part)?;
        self.show_question(key, part, info.rev, from);
        Ok(())
    }

    /// The delimiter the text or its part is read by now.
    fn reading(&self, key: Key, part: Option<Range16>) -> Result<Option<Delimiter>> {
        let tab = &self.tabs[&key];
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
        // Only the beginning is looked at, without its last line when that one is cut.
        let mut piece = length.min(PIECE);
        let mut head = match tab.doc.text_range(Range16::new(start, piece)) {
            // In the middle of a pair of surrogates.
            Err(Error::OUT_OF_RANGE) if piece > 1 => {
                piece -= 1;
                tab.doc.text_range(Range16::new(start, piece))?
            }
            other => other?,
        };
        if piece < length {
            if let Some(end) = head.rfind(['\n', '\r']) {
                head.truncate(end + 1);
            }
        }
        Ok(detect(&head, tab.tsv))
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
        tab.work = Some(Work { rev: Some(rev), ..Work::new(id, Kind::Convert(to), true, part) });
        let task = Task {
            after: Duration::ZERO,
            reading: Reading::By(from),
            header: false,
            start: part.map_or(0, |p| p.start),
            end: part.map(|p| p.end()),
            inside: false,
            job: Job::Convert { to, tsv: tab.tsv, marks: [cursor, top] },
        };
        self.worker.start(key, id, task);
        Ok(())
    }

    /// The new text goes into the document at once, and one undo takes all of it back.
    fn converted(&mut self, key: Key, doc: Doc, work: &Work, change: Change) -> Result<()> {
        let (Some(rev), Kind::Convert(to)) = (work.rev, work.kind) else { return Ok(()) };
        // The delimiter the whole text is read by, before the edit.
        let before = self.reading(key, None)?;
        let is_same = change.edits.is_empty();
        let edits: Vec<Edit> =
            change.edits.into_iter().map(|(at, len, text)| Edit::new(Range16::new(at, len), text)).collect();
        let clock = Instant::now();
        if let Err(e) = doc.apply_edits(rev, &edits, &strings::UNDO_NAME.get(self.host)) {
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
            tab.doc.set_state(tab.choice.encode().as_bytes())?;
            (tab.columns, tab.part, tab.is_stale) = (None, None, true);
            if change.before != change.after {
                tab.remember(change.before, old);
                tab.at = Some(tab.remember(change.after, tab.choice));
            }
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
        doc.set_selection(&[Range16::new(finding.at, 0)])?;
        self.say(&doc::describe(self.host, &finding));
        self.show_status(key)
    }

    // ---- What is shown -------------------------------------------------------------------------------------

    fn say(&mut self, text: &str) {
        announce(text);
        if self.testing {
            self.announced.push(text.to_string());
        }
    }

    /// A message for the user, also for VoiceOver.
    fn tell(&mut self, key: Key, text: &str) -> Result<()> {
        self.say(text);
        self.note(key, text)
    }

    fn note(&mut self, key: Key, text: &str) -> Result<()> {
        if let Some(tab) = self.tabs.get_mut(&key) {
            tab.note = Some((text.to_string(), Instant::now()));
        }
        self.show_status(key)
    }

    fn show_status(&mut self, key: Key) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.is_awake) else { return Ok(()) };
        let host = self.host;
        let mut parts = Vec::new();
        if let Some((percent, kind)) = tab.work.as_ref().and_then(|w| Some((w.percent?, w.kind))) {
            let text = if matches!(kind, Kind::Convert(_)) { &strings::CHANGING } else { &strings::CHECKING };
            parts.push(text.with(host, &[&percent.to_string()]));
        }
        parts.extend(tab.note.iter().map(|n| n.0.clone()));
        if tab.own || tab.part.is_some() || tab.whole.is_some() {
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

    fn show_toolbar(&mut self, key: Key) -> Result<()> {
        let host = self.host;
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let auto =
            auto_title(host, tab.columns.as_ref().map(|c| c.delimiter).filter(|_| tab.choice.delimiter.is_none()));
        let is_long = tab.work.as_ref().is_some_and(|w| w.percent.is_some());
        let now = (auto, tab.choice, is_long);
        if !tab.own && !is_long {
            return if tab.toolbar.take().is_some() { host.set_toolbar(Some(tab.doc), &[]) } else { Ok(()) };
        }
        if tab.toolbar.as_ref() == Some(&now) {
            return Ok(());
        }
        let text = |t: &strings::Text| t.get(host);
        let [stop, delimiter, header, check, next, previous] = [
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
        if tab.own {
            let options = [&*now.0].into_iter().chain(titles.iter().map(|t| &**t)).collect();
            let chosen = tab.choice.delimiter.and_then(|d| Delimiter::ALL.iter().position(|x| *x == d));
            items.extend([
                ToolbarItem::dropdown("delimiter", &delimiter, "delimiter", options)
                    .selected(chosen.map_or(0, |i| i as u16 + 1)),
                ToolbarItem::toggle("header", &header, "header", tab.choice.header)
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
        Work { id, kind, asked, part, chosen: None, rev: None, percent: None }
    }
}

impl Tab {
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
