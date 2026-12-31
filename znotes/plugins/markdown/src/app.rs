//! The plugin: tabs, their modes, events of the host.

use crate::alert::Alert;
use crate::diagram::{self, Diagrams};
use crate::diagram_load::{Drawer, Source, Trouble};
use crate::diagram_wire::{self, Drawing, Language, LARGEST_FILE};
use crate::dsl_blocks::{Fences, PAUSE};
use crate::figures::{self, Figures};
use crate::image_load::{self, Decoder, Downloads, Loaded, Rules};
use crate::images::{Image, Reader, LARGEST};
use crate::modes::{self, Mode, Opening};
use crate::picture::{self, IN_PICTURE};
use crate::read;
use crate::strings;
use crate::structurizr_text::{is_structurizr, LOOKED_AT};
use crate::sync::{Place, Seen, SourceText, Stand, Step, Sync};
use crate::tab::{quote, DslFile, Fail, Reading, Tab, Waiting, WATCH};
use crate::templates::LastLanguage;
use crate::text_diagrams::IN_TEXT;
use crate::toolbox::{self, Buttons};
use crate::view::{self, Msg, View};
use crate::views::Holder;
use crate::worker::{Goal, Out, Worker};
use crate::wysiwyg::Look;
use crate::{forms, links, parse, templates, testing};
use objc2::rc::Retained;
use objc2_app_kit::NSView;
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ffi::c_void;
use std::path::{Path, PathBuf};
use std::ptr::NonNull;
use std::rc::{Rc, Weak};
use std::sync::Arc;
use std::time::{Duration, Instant};
use znotes_plugin::*;

/// Web views kept for tabs that are not on the screen now, and those that are. Others are made again when needed.
const LIVE_PAGES: usize = 4;
/// How long a message above the text stays.
const NOTE: Duration = Duration::from_secs(4);
/// A call whose answer nobody waits for.
const NO_ANSWER: u64 = 0;

const PANEL_ID: &str = "preview";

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

pub struct Markdown(Rc<RefCell<App>>);

impl Plugin for Markdown {
    fn init(host: Host) -> Result<Self> {
        let app = Rc::new(RefCell::new(App::new(host)?));
        APPS.with_borrow_mut(|a| a.insert(host.raw().1, Rc::downgrade(&app)));
        Ok(Markdown(app))
    }

    fn on_event(&mut self, _host: Host, event: Event<'_>) -> Result<()> {
        self.0.borrow_mut().event(event)
    }

    fn on_command(&mut self, _host: Host, id: &str, doc: Option<Doc>) -> Result<()> {
        self.0.borrow_mut().command(id, doc)
    }

    fn create_widget_view(&mut self, _host: Host, doc: Doc, id: u64) -> Option<WidgetView> {
        self.0.borrow_mut().make_view(doc, id)
    }

    fn will_release_widget_view(&mut self, _host: Host, view: NonNull<c_void>) {
        self.0.borrow_mut().drop_view(view.as_ptr());
    }

    fn deinit(&mut self, host: Host) {
        APPS.with_borrow_mut(|a| a.remove(&host.raw().1));
    }
}

pub struct App {
    pub host: Host,
    pub testing: bool,
    pub last: modes::LastChosen,
    /// The language of the last template of a diagram.
    pub last_diagram: LastLanguage,
    render_left: bool,
    /// Both sides of the split scroll together.
    synced: bool,
    pub font: f64,
    /// Margins of the text, left and right.
    margin: f64,
    column: Column,
    /// Tabs the user has already seen, with or without the plugin.
    pub seen: HashSet<u64>,
    pub tabs: HashMap<u64, Tab>,
    pub worker: Worker,
    images: Reader,
    /// Images of the formatted text.
    pub files: Reader,
    pub downloads: Downloads,
    /// Files from the web that diagrams include.
    pub texts: Downloads,
    pub decoder: Decoder,
    pub diagrams: Diagrams,
    /// What is done with diagrams that are drawn: the large window, copies and files.
    pub figures: Figures,
    /// Images that are diagrams and are being drawn.
    pub pictures: picture::Jobs,
    /// The journal has been told that images cannot be decoded.
    pub told: bool,
    /// A file that is being opened by a link, and the heading to show in it.
    pub goal: Option<(PathBuf, String)>,
    /// The window of a link or an image.
    pub form: Option<forms::Window>,
    pub saving: Option<forms::Saving>,
    pub ids: u64,
    /// Tests: what would have been opened in other programs, and how many times a text was read.
    pub opened: Vec<String>,
    pub reads: u32,
    /// Tests: files for the answers of `test-eval`.
    pub evals: HashMap<u64, String>,
    /// Tests: images that have been read, kept from the pages as if the disk were slow.
    pub held: Option<Vec<(u64, u64, Option<Image>)>>,
    /// Tests: second clicks that found the next question.
    pub second_clicks: usize,
    /// Tests: the web, by address, and what has been asked for there.
    pub web: HashMap<String, Box<dyn Fn() -> Loaded>>,
    pub requests: Vec<String>,
    /// `HIDDEN_IMAGES`; tests set another one: how many pixels a picture has depends on the screen.
    pub hidden_room: usize,
}

impl App {
    fn new(host: Host) -> Result<App> {
        let data_dir: Option<PathBuf> = host.setting_string("host.data_dir").ok().map(Into::into);
        for (id, title, shortcut) in [
            ("mode-source", &strings::SOURCE, None),
            ("mode-split", &strings::SPLIT, None),
            ("mode-wysiwyg", &strings::WYSIWYG, None),
            ("mode-next", &strings::NEXT_MODE, Some("shift+cmd+m")),
            ("refresh", &strings::REFRESH_PREVIEW, None),
            ("stop", &strings::STOP_PREVIEW, None),
            ("load-images", &strings::LOAD_IMAGES, None),
            ("open-link", &strings::OPEN_LINK, None),
            ("focus-render", &strings::GO_TO_PREVIEW, None),
        ] {
            host.register_command(&Command { shortcut, ..Command::titled(id, &title.get(host)) })?;
        }
        figures::register(host)?;
        toolbox::register(host)?;
        Ok(App {
            host,
            testing: std::env::var_os("ZNOTES_TEST_SCRIPT").is_some(),
            last: modes::LastChosen::load(data_dir.clone()),
            last_diagram: LastLanguage::load(data_dir),
            render_left: host.setting_bool("render_left").unwrap_or(false),
            synced: host.setting_bool("sync_scroll").unwrap_or(true),
            font: font_size(host),
            margin: text_margin(host),
            column: Column::new(host),
            seen: HashSet::new(),
            tabs: HashMap::new(),
            worker: Worker::new(Arc::new(move |out| later(host, |a| a.worker_says(out)))),
            images: Reader::new(Arc::new(move |key, task, image| later(host, move |a| a.image_read(key, task, image)))),
            files: Reader::new(Arc::new(move |key, task, image| {
                later(host, move |a| a.image_came(key, task, image.map(|i| i.1)))
            })),
            downloads: Downloads::new(
                Rules { largest: LARGEST as usize, follow: true },
                Arc::new(move |task, loaded| {
                    let data = if let Loaded::Data(d) = loaded { Some(d) } else { None };
                    later(host, move |a| a.downloaded(task, data))
                }),
            ),
            texts: Downloads::new(
                Rules { largest: LARGEST_FILE, follow: false },
                Arc::new(move |task, loaded| later(host, move |a| a.include_downloaded(task, loaded))),
            ),
            decoder: Decoder::new(
                image_load::program(),
                Arc::new(move |task, p| later(host, move |a| a.image_decoded(task, p))),
            ),
            diagrams: Diagrams::new(Drawer::new(
                image_load::program().with_file_name(diagram_wire::PROGRAM),
                Arc::new(move |job, drawn| later(host, move |a| a.diagram_drawn(job, drawn))),
            )),
            figures: Figures::default(),
            pictures: picture::Jobs::default(),
            told: false,
            goal: None,
            form: None,
            saving: None,
            ids: 0,
            opened: Vec::new(),
            reads: 0,
            evals: HashMap::new(),
            held: None,
            second_clicks: 0,
            web: HashMap::new(),
            requests: Vec::new(),
            hidden_room: crate::wysiwyg::HIDDEN_IMAGES,
        })
    }

    pub fn id(&mut self) -> u64 {
        self.ids += 1;
        self.ids
    }

    fn event(&mut self, event: Event<'_>) -> Result<()> {
        match event {
            Event::DocAttached(doc) => self.attach(doc)?,
            Event::DocDetached(doc) => {
                self.worker.forget(doc.handle());
                self.forget_images(doc.handle());
                self.diagrams.forget_tab(doc.handle());
                self.forget_figures(doc.handle());
                self.forget_includes(doc.handle());
                self.forget_form(doc.handle());
                self.tabs.remove(&doc.handle());
                self.next_images();
            }
            Event::ActiveDocChanged(doc) => {
                if let Some(doc) = doc {
                    self.shown(doc)?;
                    self.set_toolbar(doc.handle())?;
                }
                self.look_at_screen();
                self.reach_goal();
            }
            // "Save As" may have moved the document to another folder.
            Event::DidSave(doc) => {
                self.measure(doc.handle());
                self.set_up_page(doc.handle(), false);
                self.folder_changed(doc.handle());
            }
            Event::TextChanged { doc, rev, range, text } => {
                if let Some(tab) = self.tabs.get_mut(&doc.handle()) {
                    tab.edited(rev, range, utf16_len(text));
                }
                self.text_changed(doc, range)?;
            }
            Event::Scroll(doc) => {
                // The active tab of another window: `ActiveDocChanged` comes for one window only.
                if !self.seen.contains(&doc.handle()) {
                    self.shown(doc)?;
                }
                self.source_moved(doc.handle());
                self.fit_images(doc.handle());
            }
            Event::Widget { doc, id, action, .. } => self.widget_used(doc, id, action),
            Event::SelectionChanged(doc) => self.selected(doc)?,
            Event::HostCommandDone { doc, command, done } if command == HostCommand::SaveFile.name() => {
                self.saved(doc, done)?;
            }
            Event::PanelVisibility { doc, panel, visible } => {
                let taken = !visible
                    && self.tabs.get(&doc.handle()).is_some_and(|t| t.panel == panel && t.mode == Some(Mode::Split))
                    // Old news when the panel has been shown again since.
                    && !panel.view().is_some_and(|v| view::on_screen(&v));
                if taken {
                    // Closed with the divider, or another plugin needed the place. Not a choice for other tabs.
                    self.set_mode(doc.handle(), Mode::Source)?;
                }
                self.look_at_screen();
            }
            Event::PanelResized { .. } => self.look_at_screen(),
            Event::SettingsChanged { key } => {
                if key.is_empty() || key == "render_left" {
                    self.render_left = self.host.setting_bool("render_left").unwrap_or(false);
                    self.look_at_screen();
                }
                if key.is_empty() || key == "sync_scroll" {
                    let synced = self.host.setting_bool("sync_scroll").unwrap_or(true);
                    if std::mem::replace(&mut self.synced, synced) != synced {
                        for key in self.tabs.keys().copied().collect::<Vec<_>>() {
                            self.tabs.entry(key).and_modify(|t| t.sync = Sync::new());
                            self.source_moved(key);
                        }
                    }
                }
                let is_column = matches!(key, "host.text_column_unit" | "host.text_column");
                if key.is_empty() || is_column || matches!(key, "host.editor_font_size" | "host.text_margin") {
                    self.font = font_size(self.host);
                    self.margin = text_margin(self.host);
                    self.column = Column::new(self.host);
                    let js = self.size_call();
                    for v in self.tabs.values().filter(|t| t.loaded).filter_map(|t| t.view.as_ref()) {
                        v.call(NO_ANSWER, &js);
                    }
                }
                if is_column || matches!(key, "host.editor_font_size" | "host.text_margin") {
                    for key in self.tabs.keys().copied().collect::<Vec<_>>() {
                        self.set_font(key);
                        self.fit_images(key);
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn command(&mut self, id: &str, doc: Option<Doc>) -> Result<()> {
        if self.testing && id.starts_with("test-") {
            return testing::command(self, id, doc);
        }
        let ours = |key: &u64| self.tabs.get(key).is_some_and(|t| !t.is_foreign());
        let Some(key) = doc.map(|d| d.handle()).filter(ours) else { return Ok(()) };
        // None of the rules of Markdown apply to the file of a diagram.
        let changes_text = toolbox::button(id).is_some()
            || toolbox::table_action(id).is_some()
            || id.starts_with(templates::COMMAND)
            || id == "open-link";
        if changes_text && self.tabs[&key].diagram.is_some() {
            return Ok(());
        }
        match id {
            "mode-source" => self.choose(key, Mode::Source),
            "mode-split" => self.choose(key, Mode::Split),
            "mode-wysiwyg" => self.choose(key, Mode::Wysiwyg),
            "mode-next" => {
                let tab = &self.tabs[&key];
                self.choose(key, tab.mode.unwrap_or(Mode::Source).next(tab.big, tab.diagram.is_some()))
            }
            "refresh" => {
                self.refresh(key);
                Ok(())
            }
            "stop" => {
                self.stop(key);
                Ok(())
            }
            "load-images" => {
                self.load_images(key);
                Ok(())
            }
            "open-link" => {
                self.open_link(key);
                Ok(())
            }
            "focus-render" => {
                if let Some(v) = &self.tabs[&key].view {
                    v.focus_page();
                }
                Ok(())
            }
            "diagram-view" => {
                self.list_command(key);
                Ok(())
            }
            _ if figures::Act::command(id).is_some() => {
                if let Some(act) = figures::Act::command(id) {
                    if !self.picture_command(key, act) {
                        self.figure_command(key, act);
                    }
                }
                Ok(())
            }
            _ => match toolbox::button(id) {
                Some(button) => self.press(key, button),
                None if id.starts_with(templates::COMMAND) => {
                    let template = templates::find(id, self.last_diagram.language).ok_or(Error::NOT_FOUND)?;
                    self.insert_diagram(key, template)
                }
                None => {
                    let action = toolbox::table_action(id).ok_or(Error::NOT_FOUND)?;
                    self.press_table(key, action)
                }
            },
        }
    }

    // ---- Modes ---------------------------------------------------------------------------------------------

    /// Nothing here reads the text or even its length: the tab may not have been read from the disk yet.
    fn attach(&mut self, doc: Doc) -> Result<()> {
        let title = strings::PREVIEW.get(self.host);
        let edge = if self.render_left { Edge::Left } else { Edge::Right };
        // Shown at once if the session remembers it.
        let panel = doc.create_panel(&PanelDesc::split(PANEL_ID, &title).edge(edge))?;
        let mut tab = Tab::new(doc, panel);
        let was_active = self.seen.contains(&doc.handle());
        if !was_active {
            let saved = modes::decode(&doc.state()?);
            tab.mode = saved.or((self.last.mode == Mode::Source).then_some(Mode::Source));
            tab.assumed = saved.is_none();
        }
        let mode = tab.mode;
        self.tabs.insert(doc.handle(), tab);
        match mode {
            None if was_active => self.decide(doc, true),
            None => {
                panel.set_visible(false)?;
                self.set_toolbar(doc.handle())
            }
            Some(m) => self.set_mode(doc.handle(), m),
        }
    }

    /// The tab is read from the disk by now: its name and length are known.
    fn decide(&mut self, doc: Doc, was_active: bool) -> Result<()> {
        let info = doc.info()?;
        let diagram = modes::diagram_file(info.path.as_deref());
        if self.look_at_dsl(doc.handle(), diagram, info.length) == DslFile::Foreign {
            return self.leave(doc.handle());
        }
        let mut assumed = false;
        if let Some(tab) = self.tabs.get_mut(&doc.handle()) {
            assumed = std::mem::replace(&mut tab.assumed, false);
            tab.diagram = diagram;
        }
        let mode = modes::opening_mode(Opening {
            was_active,
            markdown_name: modes::is_markdown(info.path.as_deref()),
            diagram_name: diagram.is_some(),
            // A mode that was only assumed has been written by the plugin itself, nobody has chosen it.
            saved: if assumed { None } else { modes::decode(&doc.state()?) },
            big: info.length > modes::BIG,
            last_chosen: self.last.mode,
        });
        self.set_mode(doc.handle(), mode)
    }

    /// What the text of a file `.dsl` is. It is read only when that is not known. `named`: what the name of the file says.
    fn look_at_dsl(&mut self, key: u64, named: Option<Language>, length: u32) -> DslFile {
        let Some(tab) = self.tabs.get_mut(&key) else { return DslFile::Unasked };
        if named != Some(Language::Structurizr) {
            tab.dsl_file = DslFile::Unasked;
        } else if tab.dsl_file == DslFile::Unasked {
            tab.dsl_file = if is_dsl(tab.doc, length) { DslFile::Structurizr } else { DslFile::Foreign };
        }
        tab.dsl_file
    }

    /// The text is not for this plugin, so the tab looks and works as one without it. If it becomes one of Structurizr,
    /// `text_changed` finds that out.
    fn leave(&mut self, key: u64) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let (doc, panel) = (tab.doc, tab.panel);
        let formatted = tab.look.is_some();
        (tab.mode, tab.diagram, tab.assumed) = (None, None, false);
        (tab.note, tab.note_above) = (None, None);
        if tab.view.is_some() {
            tab.close_page();
            tab.view = None;
        }
        self.undecorate(key);
        panel.set_visible(false)?;
        if formatted {
            if let Err(e) = doc.set_text_column(false) {
                self.host.log(LogLevel::Warn, &format!("the column of text: {e}"));
            }
        }
        if !doc.state()?.is_empty() {
            doc.set_state(&[])?;
        }
        self.set_toolbar(key)?;
        self.look_at_screen();
        Ok(())
    }

    /// Typing has stopped, or the timer was too early.
    fn dsl_waited(&mut self, key: u64, tag: u64) -> bool {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.dsl.timer == tag) else { return false };
        tab.dsl.timer = 0;
        if tab.dsl.rest().is_some() {
            self.wait_for_pause(key);
        } else if tab.is_foreign() {
            if let Err(e) = self.look_at_foreign(key) {
                self.host.log(LogLevel::Warn, &format!("the diagram is not shown: {e}"));
            }
        } else if tab.look.is_some() {
            self.decorate_again(key);
        } else {
            tab.stale = true;
            if !tab.big && may_retry(tab.fail) {
                self.update(key);
            }
        }
        true
    }

    fn wait_for_pause(&mut self, key: u64) {
        let tag = self.id();
        // One timer at a time: when it is over, the rest of the wait is counted anew.
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.dsl.timer == 0) else { return };
        tab.dsl.timer = tag;
        self.worker.call_later(key, tag, tab.dsl.rest().unwrap_or_default().min(PAUSE));
    }

    /// The text of a tab that the plugin has left may be one of Structurizr now.
    fn look_at_foreign(&mut self, key: u64) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let length = tab.doc.info()?.length;
        if !is_dsl(tab.doc, length) {
            return Ok(());
        }
        (tab.dsl_file, tab.diagram) = (DslFile::Structurizr, Some(Language::Structurizr));
        tab.big = length > modes::BIG;
        tab.stale = true;
        let mode = if tab.big { Mode::Source } else { Mode::Split };
        self.set_mode(key, mode)
    }

    /// The parser has said which blocks `dsl` of this text are diagrams.
    pub fn fences_found(&mut self, key: u64, rev: u64, fences: Fences) {
        // Of an older text: the answer for the new one follows.
        let is_now = |t: &&mut Tab| t.doc.info().is_ok_and(|i| i.rev == rev);
        let Some(tab) = self.tabs.get_mut(&key).filter(is_now) else { return };
        let wait = fences.wait;
        tab.dsl.found(fences);
        if wait {
            self.wait_for_pause(key);
        }
    }

    /// The user's choice: files opened later start with it.
    fn choose(&mut self, key: u64, mode: Mode) -> Result<()> {
        let diagram = self.tabs[&key].diagram.is_some();
        if !mode.allows(self.tabs[&key].big, diagram) {
            return Ok(()); // for a big document the reason is next to the buttons
        }
        self.seen.insert(key); // also in a window that was not the active one when the plugin started
                               // The file of a diagram has its own start, and what is chosen there does not say how documents are wanted.
        if !diagram && self.last.mode != mode {
            if let Err(e) = self.last.set(mode) {
                self.host.log(LogLevel::Warn, &format!("the last mode is not saved: {e}"));
            }
        }
        let tab = &self.tabs[&key];
        if tab.mode == Some(mode) {
            // In a narrow window the panel may be off the screen for lack of room: the click brings it back.
            return if mode == Mode::Split { tab.panel.set_visible(true) } else { Ok(()) };
        }
        self.set_mode(key, mode)
    }

    fn set_mode(&mut self, key: u64, mode: Mode) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        let (doc, panel) = (tab.doc, tab.panel);
        tab.mode = Some(mode);
        doc.set_state(&modes::encode(mode))?;
        // The text gets another width. The host keeps its first line; the caret's line is better if it is in sight.
        let in_sight = |at: u32| doc.visible_range().is_ok_and(|v| v.start <= at && at <= v.end());
        let caret = || doc.selection().ok().and_then(|s| s.ranges.last().map(Range16::end));
        let caret = if self.seen.contains(&key) { caret().filter(|c| in_sight(*c)) } else { None };
        panel.set_visible(mode == Mode::Split)?;
        // Formatted text may stand in a column. An older znotes has none.
        if let Err(e) = doc.set_text_column(mode == Mode::Wysiwyg) {
            if e != Error::UNSUPPORTED {
                self.host.log(LogLevel::Warn, &format!("the column of text: {e}"));
            }
        }
        if mode == Mode::Wysiwyg {
            let host = self.host;
            let texts = host.has_capability("decorations.widget.text");
            let alerts = texts && host.has_capability("decorations.color.alerts");
            let alerts = alerts.then(|| Alert::ALL.map(|a| a.label().get(host)));
            let look = Look::new(self.font, host.has_capability("decorations.style.script"), texts, alerts);
            let look = look.with_layouts(
                host.has_capability("decorations.layout"),
                host.has_capability("decorations.layout.hang"),
            );
            tab.look = Some(
                look.with_syntax(host.has_capability("decorations.syntax"))
                    .with_below(host.has_capability("decorations.widget.below")),
            );
            // A tab restored from the session may not have been read from the disk yet, and any question about its text
            // reads it: its turn comes when it is shown.
            if self.seen.contains(&key) {
                self.decorate(key);
            }
        } else {
            self.undecorate(key);
        }
        if let Some(c) = caret.filter(|c| !in_sight(*c)) {
            doc.scroll_to(c, true)?;
        }
        self.look_at_buttons(key);
        self.set_toolbar(key)?;
        self.look_at_screen();
        Ok(())
    }

    /// The user sees the tab, so it has been read from the disk.
    fn shown(&mut self, doc: Doc) -> Result<()> {
        self.seen.insert(doc.handle());
        if self.tabs.get(&doc.handle()).is_some_and(Tab::is_foreign) {
            return Ok(());
        }
        if self.tabs.get(&doc.handle()).is_some_and(|t| t.mode.is_none()) {
            self.decide(doc, false)?;
        } else if self.tabs.get(&doc.handle()).is_some_and(|t| t.assumed) {
            // The name is known only now.
            if modes::diagram_file(doc.info()?.path.as_deref()).is_some() {
                self.decide(doc, false)?;
            }
            self.tabs.entry(doc.handle()).and_modify(|t| t.assumed = false);
        }
        self.measure(doc.handle());
        self.look_again(doc.handle());
        self.look_at_buttons(doc.handle());
        Ok(())
    }

    /// The text may not have been formatted yet, or has changed since.
    fn look_again(&mut self, key: u64) {
        let Some(tab) = self.tabs.get(&key) else { return };
        let old = |l: &Look| tab.doc.info().is_ok_and(|i| i.rev != l.rev || l.rev == 0);
        if tab.look.as_ref().is_some_and(old) {
            self.decorate(key);
        }
    }

    pub fn set_toolbar(&mut self, key: u64) -> Result<()> {
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        if tab.is_foreign() {
            return if tab.toolbar.take().is_some() { self.host.set_toolbar(Some(tab.doc), &[]) } else { Ok(()) };
        }
        let mode = tab.mode.unwrap_or(Mode::Source);
        let buttons = (mode == Mode::Wysiwyg).then_some(tab.toolbox.shown);
        let diagram = tab.diagram.is_some();
        let language = (!diagram).then_some(self.last_diagram.language);
        let now = (mode, tab.big, tab.note_above.as_ref().map(|n| n.1.clone()), buttons, language);
        if tab.toolbar.as_ref() == Some(&now) {
            return Ok(());
        }
        let now = tab.toolbar.insert(now).clone();
        let [source, split, wysiwyg, big] =
            [strings::SOURCE, strings::SPLIT, strings::WYSIWYG, strings::BIG_SHORT].map(|t| t.get(self.host));
        let mut items = vec![
            ToolbarItem::toggle("source", &source, "mode-source", now.0 == Mode::Source),
            ToolbarItem::toggle("split", &split, "mode-split", now.0 == Mode::Split),
            ToolbarItem {
                disabled: tab.big || diagram,
                ..ToolbarItem::toggle("wysiwyg", &wysiwyg, "mode-wysiwyg", now.0 == Mode::Wysiwyg)
            },
        ];
        if tab.big {
            items.push(ToolbarItem { disabled: true, ..ToolbarItem::button("big", &big, "") });
        }
        if let Some(note) = &now.2 {
            items.push(ToolbarItem { disabled: true, ..ToolbarItem::button("note", note, "") });
        }
        let titles = now.3.map(|b| (b, Buttons::titles(self.host)));
        if let Some((buttons, titles)) = &titles {
            items.extend(buttons.items(titles));
        }
        // In every mode, and the last: in a narrow window the other buttons stay where they were.
        // Its templates are blocks of Markdown.
        let diagrams = now.4.map(|language| toolbox::DiagramTitles::new(self.host, language));
        if let Some(diagrams) = &diagrams {
            items.extend(diagrams.items());
        }
        self.host.set_toolbar(Some(tab.doc), &items)
    }

    fn text_changed(&mut self, doc: Doc, range: Range16) -> Result<()> {
        let key = doc.handle();
        if self.tabs.get(&key).is_some_and(Tab::is_foreign) {
            // Not a look at the text for every key: the file may be large.
            if range.start < LOOKED_AT as u32 {
                self.wait_for_pause(key);
            }
            return Ok(());
        }
        self.measure(key);
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        tab.stale = true;
        if tab.on_screen && !tab.big {
            self.worker.touch(key);
        }
        self.decorate(key);
        self.look_at_buttons(key);
        self.set_toolbar(key)
    }

    /// Is the document big, and is it the file of a diagram? Only for tabs that are read already.
    fn measure(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let tab_doc = tab.doc;
        let Ok(info) = tab_doc.info() else { return };
        let (big, diagram) = (info.length > modes::BIG, modes::diagram_file(info.path.as_deref()));
        let was_foreign = tab.is_foreign();
        let is_foreign = self.look_at_dsl(key, diagram, info.length) == DslFile::Foreign;
        if was_foreign || is_foreign {
            // The mode depends on it, and so do the buttons.
            self.tabs.entry(key).and_modify(|t| t.big = big);
            let done = match (was_foreign, is_foreign) {
                (true, true) => Ok(()),
                // "Save As" with another name.
                (true, false) => self.decide(tab_doc, true),
                (false, _) => self.leave(key),
            };
            if let Err(e) = done {
                self.host.log(LogLevel::Warn, &format!("the mode does not change: {e}"));
            }
            return;
        }
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        // "Save As" may give the file another kind.
        let renamed = std::mem::replace(&mut tab.diagram, diagram) != diagram;
        if tab.big != big || renamed {
            tab.big = big;
            tab.stale |= renamed;
            let mode = tab.mode.unwrap_or(Mode::Source);
            self.set_strip(key);
            // Not the user's choice: other files still open in the mode chosen last.
            if !mode.allows(big, diagram.is_some()) {
                if let Err(e) = self.set_mode(key, Mode::Source) {
                    self.host.log(LogLevel::Warn, &format!("the mode does not change: {e}"));
                }
            } else if renamed {
                if let Err(e) = self.set_toolbar(key) {
                    self.host.log(LogLevel::Warn, &format!("no buttons: {e}"));
                }
                if !big && mode == Mode::Split {
                    self.update(key);
                }
            }
        }
    }

    // ---- The panel -----------------------------------------------------------------------------------------

    fn container(&self, key: u64) -> Option<Retained<NSView>> {
        let tab = self.tabs.get(&key)?;
        (tab.mode == Some(Mode::Split)).then(|| tab.panel.view()).flatten().filter(|c| view::on_screen(c))
    }

    /// Something may have come to the screen or left it. A switch between windows sends no event of its own, so all
    /// tabs are looked at.
    fn look_at_screen(&mut self) {
        for key in self.tabs.keys().copied().collect::<Vec<_>>() {
            let container = self.container(key);
            let id = self.id();
            let Some(tab) = self.tabs.get_mut(&key) else { continue };
            let came = container.is_some() && !tab.on_screen;
            tab.on_screen = container.is_some();
            match container {
                None => {
                    if let Some(w) = &mut tab.waiting {
                        w.hidden = true;
                    }
                }
                Some(c) => {
                    let c = self.fix_edge(key, &c).unwrap_or(c);
                    if came {
                        self.came(key, &c, id);
                    }
                }
            }
        }
        self.drop_old_pages();
    }

    fn came(&mut self, key: u64, container: &NSView, shown: u64) {
        let (host, emit) = (self.host, self.emit(key, 0));
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        tab.shown = shown;
        if tab.view.is_none() {
            tab.view = View::new(host, container, emit);
        }
        self.measure(key);
        if let Err(e) = self.set_toolbar(key) {
            self.host.log(LogLevel::Warn, &format!("no buttons: {e}"));
        }
        let tab = &self.tabs[&key];
        if tab.stale && !tab.big && tab.fail.is_none() {
            self.update(key);
        }
        self.set_strip(key);
        self.source_moved(key); // while it was not on the screen
        self.refresh_views(key, None); // chosen while it was not
    }

    /// The side is fixed when a panel is made: after a change of the setting the panel is replaced.
    fn fix_edge(&mut self, key: u64, container: &NSView) -> Option<Retained<NSView>> {
        let (left, width, whole) = view::geometry(container)?;
        if left == self.render_left {
            return None;
        }
        let title = strings::PREVIEW.get(self.host);
        let tab = self.tabs.get_mut(&key)?;
        // `destroy` forgets the width. Half stays "half", also when the window changes its size.
        let size = if (width - whole / 2.0).abs() < 4.0 { 0.0 } else { width };
        let edge = if self.render_left { Edge::Left } else { Edge::Right };
        tab.panel.destroy().ok()?;
        match tab.doc.create_panel(&PanelDesc::split(PANEL_ID, &title).edge(edge).size(size)) {
            Ok(p) => tab.panel = p,
            Err(e) => {
                self.host.log(LogLevel::Error, &format!("the panel was not made again: {e}"));
                return None;
            }
        }
        let new = tab.panel.view()?;
        if let Some(v) = &tab.view {
            v.move_to(&new);
        }
        let _ = tab.panel.set_visible(true);
        Some(new)
    }

    fn drop_old_pages(&mut self) {
        let mut pages: Vec<(bool, u64, u64)> = self
            .tabs
            .iter()
            .filter(|(_, t)| t.view.as_ref().is_some_and(View::has_web))
            .map(|(k, t)| (t.on_screen, t.shown, *k))
            .collect();
        pages.sort_unstable_by(|a, b| b.cmp(a));
        for (on_screen, _, key) in pages.into_iter().skip(LIVE_PAGES) {
            if let (false, Some(tab)) = (on_screen, self.tabs.get_mut(&key)) {
                tab.close_page();
                tab.view = None;
            }
        }
    }

    pub fn set_strip(&mut self, key: u64) {
        let host = self.host;
        if let Some(tab) = self.tabs.get_mut(&key) {
            let strip = tab.strip(|t| t.get(host).into_owned());
            if let Some(v) = &mut tab.view {
                v.set_strip(strip);
            }
        }
    }

    // ---- Scrolling -----------------------------------------------------------------------------------------

    /// The source may show other lines now.
    fn source_moved(&mut self, key: u64) {
        if !self.synced {
            return;
        }
        let Some((seen, stand)) = self.source_now(key) else { return };
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.on_screen) else { return };
        match tab.sync.source_is_at(seen, stand) {
            Some(Step::Page) => self.move_page(key),
            Some(Step::Source) => self.move_source(key),
            Some(Step::Back(offset)) => {
                self.put_source(key, offset);
                self.move_page(key);
            }
            None => {}
        }
    }

    /// `None`: not on the screen, or not laid out yet.
    fn source_now(&self, key: u64) -> Option<(Seen, Stand)> {
        let container = self.container(key)?;
        let doc = self.tabs.get(&key)?.doc;
        let (visible, length) = (doc.visible_range().ok()?, doc.info().ok()?.length);
        if visible.len == 0 && visible.start == 0 && length > 0 {
            return None;
        }
        let (y, width, height) = view::text_stand(&container)?;
        Some((Seen::new(visible, length), Stand { y, layout: (width, height, self.font) }))
    }

    fn move_page(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        for js in [tab.place_call(self.synced), tab.reveal_call()].into_iter().flatten() {
            if let Some(v) = &tab.view {
                v.call(NO_ANSWER, &js);
            }
        }
    }

    fn move_source(&mut self, key: u64) {
        let Some(tab) = self.tabs.get(&key).filter(|t| self.synced && t.on_screen) else { return };
        let Ok(length) = tab.doc.info().map(|i| i.length) else { return };
        let offset = match tab.place {
            Place::Top => 0,
            Place::Line(line) => tab.text.offset(line).min(length),
            Place::End => length,
        };
        self.put_source(key, offset);
    }

    fn put_source(&mut self, key: u64, offset: u32) {
        let Some(tab) = self.tabs.get(&key) else { return };
        if let Err(e) = tab.doc.scroll_to(offset, false) {
            self.host.log(LogLevel::Warn, &format!("the source does not follow: {e}"));
        }
        // It may stand elsewhere: the end of the text does not go up to the top.
        if let (Some((seen, stand)), Some(tab)) = (self.source_now(key), self.tabs.get_mut(&key)) {
            tab.sync.source_put(seen, stand);
        }
    }

    /// Found or selected text must be visible in the page too.
    fn selected(&mut self, doc: Doc) -> Result<()> {
        let key = doc.handle();
        if self.tabs.get(&key).is_some_and(Tab::is_foreign) {
            return Ok(());
        }
        self.look_at_tables(key);
        self.look_at_diagrams(key);
        self.look_at_buttons(key);
        if !self.tabs.get(&key).is_some_and(|t| t.on_screen) {
            return Ok(());
        }
        let range = doc.selection()?.ranges.last().copied().filter(|r| r.len > 0);
        if range.is_none() {
            // What was selected before must not come up later, when its part of the page is ready.
            self.tabs.entry(key).and_modify(|t| t.reveal = None);
            return Ok(());
        }
        // The search has scrolled the source already, its event comes later.
        self.source_moved(key);
        self.tabs.entry(key).and_modify(|t| {
            t.reveal = range;
            t.reveal_at_top = false;
        });
        self.move_page(key);
        Ok(())
    }

    // ---- The page ------------------------------------------------------------------------------------------

    fn size_call(&self) -> String {
        format!("zn.sizes({}, {}, {})", self.font, self.margin, self.column.js())
    }

    fn emit(&self, key: u64, generation: u64) -> view::Emit {
        let host = self.host;
        Rc::new(move |msg| {
            later(host, move |a| a.view_says(key, generation, msg));
        })
    }

    pub fn refresh(&mut self, key: u64) {
        self.reload_images(key, false);
        self.diagrams.forget_troubles();
        self.refresh_includes(key);
        self.try_diagrams(key);
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.on_screen) else { return };
        tab.fail = None;
        self.set_up_page(key, true);
        self.update(key);
        self.set_strip(key);
    }

    /// Tells the page where images come from. `again`: files may have changed on the disk.
    fn set_up_page(&mut self, key: u64, again: bool) {
        let host = self.host;
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.loaded) else { return };
        let folder = folder_of(tab.doc);
        if !again && folder == tab.folder {
            return;
        }
        tab.folder = folder;
        tab.images += 1;
        let mut js =
            format!("zn.setup({{ folder: {}, web: {}, version: {}, ", tab.folder.is_some(), tab.web_images, tab.images);
        // The names of the buttons of diagrams have `act_` before them: "save" is taken.
        let acts = figures::Act::ALL.map(|a| (format!("act_{}", a.name()), a.title()));
        let alerts = Alert::ALL.map(|a| (format!("alert_{}", a.name()), a.label()));
        for (name, text) in [
            ("load", &strings::LOAD),
            ("save", &strings::SAVE_TO_SEE),
            ("back", &strings::BACK_TO_TEXT),
            ("view", &strings::CHOOSE_VIEW),
        ]
        .into_iter()
        .chain(acts.iter().chain(&alerts).map(|a| (a.0.as_str(), a.1)))
        {
            js += name;
            js += ": ";
            quote(&text.get(host), &mut js);
            js += ", ";
        }
        js += "sends: ";
        quote(&strings::SENDS_TEXT.get(host), &mut js);
        js += " })";
        if let Some(v) = &tab.view {
            v.call(NO_ANSWER, &js);
        }
    }

    /// Images from the web are allowed in this tab from now on. The page is made again: its policy forbids them.
    pub fn load_images(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| !t.web_images) else { return };
        tab.web_images = true;
        let formatted = tab.look.is_some();
        if tab.view.as_ref().is_some_and(View::has_web) {
            tab.close_page();
            if !formatted {
                self.update(key);
                self.set_strip(key);
            }
        }
        if formatted {
            self.reload_images(key, true);
        }
    }

    pub fn image_read(&mut self, key: u64, task: u64, image: Option<Image>) {
        if let Some(held) = &mut self.held {
            held.push((key, task, image));
        } else if let Some(v) = self.tabs.get(&key).and_then(|t| t.view.as_ref()) {
            v.answer_image(task, image.as_ref().map(|i| (i.0, &i.1[..])));
        }
    }

    // ---- Diagrams ------------------------------------------------------------------------------------------

    /// `<holder> <turn> <dark: 0 or 1> <language>`, and the text from the next line on.
    fn draw_diagram(&mut self, tab: u64, generation: u64, message: &str) -> Option<()> {
        let (head, text) = message.split_once('\n')?;
        let mut head = head.split(' ');
        let mut number = || head.next()?.parse::<u32>().ok();
        let (holder, turn, dark) = (number()?, number()?, number()? == 1);
        // Which of the diagrams with this text it is; -1: the page does not know now.
        let nth = head.next()?.parse::<i64>().ok()?;
        let language = diagram::language(head.next()?)?;
        let place = diagram::Place { tab, generation, holder, turn, language };
        // The file of a picture: its relative paths start in its folder.
        let base = head.next().map(|b| PathBuf::from(crate::files::decode(b)));
        let includes = self.access_from(tab, language, text, base);
        // Only a text of Structurizr has several views.
        let views = self.tabs.get_mut(&tab).filter(|_| language == Language::Structurizr).map(|t| &mut t.views);
        let (view, key) = views.map_or((None, None), |views| {
            let at = Holder::Page(holder);
            (views.of(at, text, u32::try_from(nth).ok()), views.key_at(at))
        });
        let source = Source { language, dark, text: text.into(), includes, view, key };
        if let Some(answer) = self.diagrams.ask(place, source) {
            self.tell_diagram(place, &answer);
        }
        Some(())
    }

    fn diagram_drawn(&mut self, job: u64, drawn: std::result::Result<Drawing, Trouble>) {
        let (places, answer) = self.diagrams.drawn(job, drawn);
        if let Err(Trouble::NoProcess(e)) = &answer {
            self.host.log(LogLevel::Error, &format!("diagrams cannot be drawn: {e}"));
        }
        for place in places {
            self.tell_diagram(place, &answer);
        }
    }

    pub fn tell_diagram(&mut self, place: diagram::Place, answer: &diagram::Answer) {
        // Not for a page: no page has this generation.
        if place.generation == figures::NO_PAGE {
            return self.figure_drawn(place.holder, answer);
        }
        if place.generation == IN_PICTURE {
            return self.picture_drawn(place.holder, answer);
        }
        if place.generation == IN_TEXT {
            return self.text_diagram_drawn(place, answer);
        }
        self.offer(place, answer);
        self.offer_views(place, answer);
        let tab = self.tabs.get(&place.tab).filter(|t| t.generation == place.generation);
        if let Some((v, t)) = tab.and_then(|t| Some((t.view.as_ref()?, t))) {
            v.call(NO_ANSWER, &diagram::call(self.host, place, answer, t.views.chosen(Holder::Page(place.holder))));
        }
    }

    /// A short message: on the page, or above the text if the tab shows only that.
    pub fn tell(&mut self, key: u64, text: String) {
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        // The page of a big document is made only by hand: until then a message would not be seen there.
        if tab.mode == Some(Mode::Split) && tab.fail.is_none() && (tab.loaded || !tab.big) {
            tab.note = Some(text);
            self.pass_note(key);
        } else {
            tab.note_above = Some((id, text));
            self.worker.call_later(key, id, NOTE);
            if let Err(e) = self.set_toolbar(key) {
                self.host.log(LogLevel::Warn, &format!("no message: {e}"));
            }
        }
    }

    fn pass_note(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.loaded) else { return };
        if let (Some(note), Some(v)) = (tab.note.take(), &tab.view) {
            let mut js = String::from("zn.say(");
            quote(&note, &mut js);
            v.call(NO_ANSWER, &(js + ")"));
        }
    }

    // ---- Links and check boxes -----------------------------------------------------------------------------

    pub fn follow(&mut self, key: u64, href: &str) {
        let Some(folder) = self.tabs.get(&key).map(|t| folder_of(t.doc)) else { return };
        let host = self.host;
        self.goal = None;
        match links::action(href, folder.as_deref()) {
            links::Action::Open(url) if self.testing => self.opened.push(url),
            links::Action::Open(url) => view::open_link(&url),
            links::Action::Reveal(path) if self.testing => self.opened.push(format!("reveal {}", path.display())),
            links::Action::Reveal(path) => view::reveal(&path),
            links::Action::Heading(name) => self.search(key, name),
            links::Action::Tab(path, part) => {
                self.goal = part.map(|p| (path.clone(), p));
                // Outside of this call: the host tells the plugin about the new tab.
                let opened = host.post_to_main(move |host| {
                    view::open_file(&path);
                    later(host, App::opened_goal);
                });
                if let Err(e) = opened {
                    host.log(LogLevel::Warn, &format!("the file is not opened: {e}"));
                }
            }
            links::Action::Missing(path) => self.tell(key, strings::NO_FILE.with(host, &path)),
            links::Action::SaveFirst => self.tell(key, strings::SAVE_TO_OPEN.get(host).into_owned()),
            links::Action::Nothing => {}
        }
    }

    /// The app has tried to open the file of a link. If it could not, the heading is forgotten: the file may be opened
    /// later in another way.
    fn opened_goal(&mut self) {
        if self.goal_doc().is_none() {
            self.goal = None;
        }
        self.reach_goal();
    }

    /// The file a link opens, if it is on the screen already.
    fn goal_doc(&self) -> Option<Doc> {
        let (path, _) = self.goal.as_ref()?;
        let doc = self.host.active_doc().ok()??;
        let same = |open: &str| match (Path::new(open).canonicalize(), path.canonicalize()) {
            (Ok(a), Ok(b)) => a == b,
            _ => false,
        };
        doc.info().is_ok_and(|i| i.path.is_some_and(|p| same(&p))).then_some(doc)
    }

    fn reach_goal(&mut self) {
        let Some(key) = self.goal_doc().map(|d| d.handle()).filter(|k| self.tabs.contains_key(k)) else { return };
        if let Some((_, name)) = self.goal.take() {
            self.search(key, name);
        }
    }

    /// The link at the cursor.
    fn open_link(&mut self, key: u64) {
        let id = self.id();
        let Some(tab) = self.tabs.get(&key) else { return };
        let read = || {
            let at = tab.doc.selection()?.ranges.last().map_or(0, |r| r.start);
            let length = tab.doc.info()?.length;
            Ok((read::chunk(0, read::LIMIT, length, |range| tab.doc.text_range(range))?.0, at))
        };
        match read() {
            Ok((text, at)) => self.worker.find(key, id, text, Goal::Link(at)),
            Err(e) => {
                let e: Error = e;
                self.host.log(LogLevel::Warn, &format!("the text cannot be read: {e}"));
            }
        }
    }

    /// Looks for a heading in the text as it is now: the page may be older, or not there at all.
    fn search(&mut self, key: u64, name: String) {
        if name.is_empty() {
            return self.go_to(key, 0);
        }
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let doc = tab.doc;
        let text = || {
            let info = doc.info()?;
            Ok((read::chunk(0, read::LIMIT, info.length, |range| doc.text_range(range))?.0, info.rev))
        };
        match text() {
            Ok((text, rev)) => {
                tab.search = Some((id, rev, name.clone()));
                self.worker.find(key, id, text, Goal::Heading(name));
            }
            Err(e) => {
                let e: Error = e;
                self.host.log(LogLevel::Warn, &format!("the text cannot be read: {e}"));
            }
        }
    }

    fn found(&mut self, key: u64, job: u64, at: Option<u32>) {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.search.as_ref().is_some_and(|s| s.0 == job)) else {
            return;
        };
        let Some((_, rev, name)) = tab.search.take() else { return };
        if tab.doc.info().is_ok_and(|i| i.rev != rev) {
            return self.search(key, name);
        }
        match at {
            Some(at) => self.go_to(key, at),
            None if name.eq_ignore_ascii_case("top") => self.go_to(key, 0),
            None => self.tell(key, strings::NO_HEADING.with(self.host, &name)),
        }
    }

    /// Brings both sides to a place of the text.
    fn go_to(&mut self, key: u64, offset: u32) {
        let Some(tab) = self.tabs.get(&key) else { return };
        if let Err(e) = tab.doc.scroll_to(offset, false) {
            self.host.log(LogLevel::Warn, &format!("the source does not scroll: {e}"));
        }
        self.source_moved(key);
        // The source may have been there already, or its end does not let it go so far; or the sides are not together.
        let synced = self.synced;
        self.tabs.entry(key).and_modify(|t| {
            t.reveal = Some(Range16::new(offset, 0));
            t.reveal_at_top = !synced;
        });
        self.move_page(key);
    }

    /// A click on a check box: `<it was on> <section> <line in it> <place on the line>`. If the text is not what the reader
    /// saw, nothing changes.
    fn check(&mut self, key: u64, message: &str) -> Option<()> {
        let mut numbers = message.split(' ').map(|n| n.parse::<u32>().ok());
        let mut next = || numbers.next().flatten();
        let (done, section, line, unit) = (next()? == 1, next()? as usize, next()?, next()?);
        let tab = self.tabs.get(&key)?;
        let (start, at) = tab.check_box(section, line, unit)?;
        let rev = tab.doc.info().ok()?.rev;
        let before = tab.doc.text_range(Range16::new(start, at + 2 - start)).ok()?;
        let mark = parse::toggled(&before, done)?;
        let edit = Edit::new(Range16::new(at, 1), mark);
        match tab.doc.apply_edits(rev, &[edit], &strings::CHECK.get(self.host)) {
            Ok(()) | Err(Error::STALE_REV) => {}
            Err(e) => self.host.log(LogLevel::Warn, &format!("the check box does not change: {e}")),
        }
        Some(())
    }

    pub fn stop(&mut self, key: u64) {
        if let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.busy() && t.fail.is_none()) {
            tab.stop();
            self.set_strip(key);
        }
    }

    /// Brings the page up to date with the text.
    fn update(&mut self, key: u64) {
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.on_screen) else { return };
        if tab.job != 0 {
            tab.again = true;
            return;
        }
        if !tab.view.as_ref().is_some_and(View::has_web) {
            self.open_page(key);
        }
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        tab.job = id;
        tab.stale = false;
        tab.started = Instant::now();
        tab.reading = None;
        self.reads += 1;
        self.read(key, id);
    }

    fn open_page(&mut self, key: u64) {
        let title = strings::PREVIEW.get(self.host);
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        tab.close_page();
        let emit = self.emit(key, self.tabs[&key].generation);
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        if let Some(v) = &mut tab.view {
            v.open_page(&title, tab.web_images, emit);
            tab.waiting = Some(Waiting::new(id, false));
            self.worker.call_later(key, id, WATCH);
        }
        self.drop_old_pages();
    }

    /// One chunk of the text; the next one in another turn of the main loop.
    fn read(&mut self, key: u64, job: u64) {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.job == job) else { return };
        let doc = tab.doc;
        let mut step = || -> Result<Option<String>> {
            let info = doc.info()?;
            let r = match &mut tab.reading {
                Some(r) if r.rev == info.rev => r,
                other => other.insert(Reading { rev: info.rev, total: info.length, at: 0, text: String::new() }),
            };
            let size = read::CHUNK.min(read::LIMIT.saturating_sub(r.at));
            let (text, at) = read::chunk(r.at, size, r.total, |range| doc.text_range(range))?;
            r.at = at;
            r.text += &text;
            tab.cut = r.at >= read::LIMIT && r.at < r.total;
            Ok((r.at >= r.total || tab.cut).then(|| std::mem::take(&mut r.text)))
        };
        match step() {
            Ok(None) => {
                later(self.host, move |a| a.read(key, job));
            }
            Ok(Some(text)) => {
                tab.parsed = tab.reading.take().map_or(0, |r| r.rev);
                tab.ahead = SourceText::at(tab.parsed);
                self.worker.parse(key, job, text, tab.diagram, tab.dsl.fences());
            }
            Err(e) => {
                tab.stop();
                self.host.log(LogLevel::Warn, &format!("the text cannot be read: {e}"));
            }
        }
    }

    fn worker_says(&mut self, out: Out) {
        match out {
            Out::Due(key) => {
                if self.tabs.get(&key).is_some_and(|t| t.stale && !t.big && may_retry(t.fail)) {
                    self.update(key);
                }
            }
            Out::Rendered { key, job, page, blocks, fences } => {
                let Some(rev) = self.tabs.get(&key).filter(|t| t.job == job).map(|t| t.parsed) else { return };
                if page.is_some() {
                    self.fences_found(key, rev, fences);
                }
                let Some(tab) = self.tabs.get_mut(&key) else { return };
                tab.job = 0;
                // Before the page asks for them.
                if let Some(blocks) = blocks {
                    tab.views.sync(&blocks);
                }
                match page {
                    Some((sections, lines)) => {
                        tab.fail = None;
                        let js = tab.show(sections, lines);
                        self.send(key, js);
                        self.refresh_views(key, None);
                    }
                    None => tab.fail = Some(Fail::Parser),
                }
                if self.tabs.get_mut(&key).is_some_and(|t| std::mem::take(&mut t.again)) {
                    self.update(key);
                }
                self.set_strip(key);
            }
            Out::Heading { key, job, at } => self.found(key, job, at),
            Out::Link { key, href: Some(href) } => self.follow(key, &href),
            Out::Link { key, href: None } => self.tell(key, strings::NO_LINK.get(self.host).into_owned()),
            Out::Decorated { key, job, rev, look, blocks, fences, took } => {
                if look.is_some() {
                    self.fences_found(key, rev, fences);
                }
                self.decorated(key, job, rev, look, &blocks, took);
            }
            Out::Buttons { key, buttons } => self.buttons_found(key, buttons),
            Out::Later { key, tag } => {
                if self.diagrams_waited(key, tag) || self.dsl_waited(key, tag) {
                    return;
                }
                let Some(tab) = self.tabs.get_mut(&key) else { return };
                if tab.note_above.as_ref().is_some_and(|n| n.0 == tag) {
                    tab.note_above = None;
                    let _ = self.set_toolbar(key);
                    return;
                }
                let on_screen = tab.on_screen;
                let Some(w) = tab.waiting.as_mut().filter(|w| w.id == tag) else { return };
                if w.watch(on_screen) {
                    self.lost_page(key, Fail::Hung);
                } else {
                    self.worker.call_later(key, tag, WATCH);
                }
            }
        }
    }

    /// Sends a portion and starts the watch.
    pub fn send(&mut self, key: u64, js: Option<String>) {
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let (Some(js), Some(v)) = (js, &tab.view) else {
            self.move_page(key);
            self.page_ready(key);
            return;
        };
        v.call(id, &js);
        tab.waiting = Some(Waiting::new(id, !tab.on_screen));
        self.worker.call_later(key, id, WATCH);
    }

    /// There is something to see, even if it is an empty document.
    fn page_ready(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.loaded && t.waiting.is_none() && t.job == 0) else {
            return;
        };
        if let Some(v) = &mut tab.view {
            v.show_page();
        }
    }

    fn lost_page(&mut self, key: u64, fail: Fail) {
        if let Some(tab) = self.tabs.get_mut(&key) {
            tab.close_page();
            tab.fail = Some(fail);
            self.set_strip(key);
        }
    }

    fn view_says(&mut self, key: u64, generation: u64, msg: Msg) {
        let msg = match msg {
            Msg::Refresh => return self.refresh(key),
            Msg::Stop => return self.stop(key),
            // Also from a page that is gone: a test waits for the answer.
            Msg::Returned { call, result } if self.evals.contains_key(&call) => {
                if let Some(file) = self.evals.remove(&call) {
                    let _ = testing::write(&file, &result.unwrap_or_else(|e| format!("error: {e}")));
                }
                return;
            }
            msg => msg,
        };
        let sizes = self.size_call();
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.generation == generation) else { return };
        match msg {
            Msg::Loaded => {
                tab.loaded = true;
                tab.waiting = None;
                if let Some(v) = &tab.view {
                    v.call(NO_ANSWER, &sizes);
                }
                self.set_up_page(key, true);
                self.pass_note(key);
                let Some(tab) = self.tabs.get_mut(&key) else { return };
                let js = tab.next_call();
                self.send(key, js);
            }
            Msg::Image { task, path } => {
                let folder = tab.folder.clone();
                self.images.read(key, task, path, folder);
            }
            Msg::Diagram { task, number } => {
                let picture = self.diagrams.svg(number);
                if let Some(v) = &tab.view {
                    v.answer_image(task, picture.as_ref().map(|d| ("image/svg+xml", d.svg.as_bytes())));
                }
            }
            Msg::Dead => self.lost_page(key, Fail::Crashed),
            Msg::Returned { call, result } => {
                if tab.waiting.as_ref().is_none_or(|w| w.id != call) {
                    return;
                }
                let place = match result {
                    Ok(place) => place,
                    Err(e) => {
                        self.host.log(LogLevel::Error, &format!("the preview failed: {e}"));
                        return self.lost_page(key, Fail::Crashed);
                    }
                };
                if tab.answered(&place) {
                    self.move_source(key);
                }
                self.move_page(key);
                let Some(tab) = self.tabs.get_mut(&key) else { return };
                if let Some(v) = &mut tab.view {
                    v.show_page();
                }
                let js = tab.next_call();
                self.send(key, js);
                self.set_strip(key);
            }
            Msg::Script(m) => match m.split_once(' ') {
                Some(("scroll", m)) => {
                    let Some((who, place)) = m.split_once(' ') else { return };
                    if tab.page_says(place, who == "user") {
                        self.move_source(key);
                    }
                }
                Some(("link", href)) => self.follow(key, href),
                Some(("check", m)) => {
                    self.check(key, m);
                }
                Some(("picture", m)) => {
                    self.picture_asked(key, generation, m);
                }
                Some(("diagram", m)) => {
                    self.draw_diagram(key, generation, m);
                }
                Some(("figure", m)) => {
                    self.figure_asked(key, m);
                }
                Some(("source", m)) => {
                    self.go_to_diagram(key, m);
                }
                Some(("view", m)) => {
                    self.view_of_page(key, m);
                }
                Some(("include", m)) => {
                    self.allow(key, m);
                }
                _ if m == "load" => self.load_images(key),
                _ if m == "escape" => {
                    if let Some(c) = self.container(key) {
                        view::focus_text(&c);
                    }
                }
                _ => {}
            },
            Msg::FigureMenu { act, holder } => {
                if let Some(v) = &tab.view {
                    v.call(NO_ANSWER, &format!("zn.act('{}', {holder})", act.name()));
                }
            }
            Msg::Refresh | Msg::Stop => {}
        }
    }
}

pub fn folder_of(doc: Doc) -> Option<PathBuf> {
    let path = PathBuf::from(doc.info().ok()?.path?);
    path.parent().map(Path::to_path_buf)
}

/// Is a file `.dsl` of this length one of Structurizr? Only its start is read.
fn is_dsl(doc: Doc, length: u32) -> bool {
    let start = read::chunk(0, LOOKED_AT as u32, length, |range| doc.text_range(range));
    start.is_ok_and(|s| is_structurizr(&s.0))
}

/// After a crash or a hang only the button starts the page again: the text that caused it is still there.
fn may_retry(fail: Option<Fail>) -> bool {
    matches!(fail, None | Some(Fail::Parser))
}

fn text_margin(host: Host) -> f64 {
    host.setting_double("host.text_margin").ok().filter(|m| (0.0..=400.0).contains(m)).unwrap_or(0.0)
}

/// The width of formatted text in the settings of znotes.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Column {
    /// Not limited, or an older znotes.
    None,
    Characters(f64),
    Percent(f64),
}

impl Column {
    fn new(host: Host) -> Self {
        let unit = host.setting_string("host.text_column_unit").unwrap_or_default();
        Self::of(&unit, host.setting_double("host.text_column").unwrap_or(0.0))
    }

    fn of(unit: &str, width: f64) -> Self {
        match unit {
            "characters" if (1.0..=1000.0).contains(&width) => Column::Characters(width),
            "percent" if (1.0..=100.0).contains(&width) => Column::Percent(width),
            _ => Column::None,
        }
    }

    /// The last arguments of `zn.sizes`.
    fn js(self) -> String {
        match self {
            Column::None => "'none', 0".into(),
            Column::Characters(n) => format!("'characters', {n}"),
            Column::Percent(n) => format!("'percent', {n}"),
        }
    }
}

fn font_size(host: Host) -> f64 {
    host.setting_double("host.editor_font_size").ok().filter(|s| (1.0..1000.0).contains(s)).unwrap_or(13.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_column_of_the_settings() {
        assert_eq!(Column::of("characters", 80.0).js(), "'characters', 80");
        assert_eq!(Column::of("percent", 60.0).js(), "'percent', 60");
        for (unit, width) in
            [("none", 0.0), ("percent", 101.0), ("characters", 0.0), ("characters", f64::NAN), ("lines", 5.0)]
        {
            assert_eq!(Column::of(unit, width).js(), "'none', 0");
        }
    }
}
