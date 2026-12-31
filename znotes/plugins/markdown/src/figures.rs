//! What is done with a diagram that is drawn: the large window, a copy of the picture, a PNG or an SVG file.
//!
//! The page and the large window send the text of the diagram, not the picture they show: a picture for copying is drawn
//! on its own, in the light theme when the diagram has no colors of its own.

use crate::app::{later, App};
use crate::diagram::{self, Answer, Place};
use crate::diagram_load::{Pixels, Source, Trouble};
use crate::diagram_sheet::{bitmap, Event, List, Shot};
use crate::diagram_view::LargeView;
use crate::diagram_wire::{Backing, Drawing, Language, Part, Spot, View, MOST_PIXELS};
use crate::plantuml_lines::split;
use crate::strings::{self, Text};
use crate::view::{document_window, guarded};
use crate::views::{self, Holder};
use block2::RcBlock;
use objc2::rc::{autoreleasepool, Retained};
use objc2::MainThreadMarker;
use objc2_app_kit::*;
use objc2_foundation::*;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;
use znotes_plugin::*;

/// The generation of a `Place` that is not on a page.
pub const NO_PAGE: u64 = 0;
/// Pixels in a point of a copied or saved picture.
const SHARP: f64 = 2.0;
const WHITE: [u8; 4] = [255, 255, 255, 255];
const BLACK: [u8; 4] = [30, 30, 30, 255];

/// What can be done with a diagram, in the order of its buttons and menus.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Act {
    In,
    Out,
    Fit,
    Open,
    Copy,
    Save,
    SaveSvg,
}

impl Act {
    pub const ALL: [Act; 7] = [Act::In, Act::Out, Act::Fit, Act::Open, Act::Copy, Act::Save, Act::SaveSvg];

    /// In page.js, and after `diagram-` in the names of commands.
    pub fn name(self) -> &'static str {
        ["in", "out", "fit", "open", "copy", "save", "svg"][self as usize]
    }

    /// Of a button.
    pub fn title(self) -> &'static Text {
        match self {
            Act::In => &strings::BIGGER,
            Act::Out => &strings::SMALLER,
            Act::Fit => &strings::FIT,
            Act::Open => &strings::OPEN_LARGE,
            Act::Copy => &strings::COPY_PICTURE,
            Act::Save => &strings::SAVE_PNG,
            Act::SaveSvg => &strings::SAVE_SVG,
        }
    }

    pub fn command(id: &str) -> Option<Act> {
        let name = id.strip_prefix("diagram-")?;
        Act::ALL.into_iter().find(|a| a.name() == name)
    }
}

pub fn register(host: Host) -> Result<()> {
    let titles = [
        &strings::DIAGRAM_BIGGER,
        &strings::DIAGRAM_SMALLER,
        &strings::DIAGRAM_FIT,
        &strings::DIAGRAM_OPEN,
        &strings::DIAGRAM_COPY,
        &strings::DIAGRAM_SAVE,
        &strings::DIAGRAM_SAVE_SVG,
    ];
    for (act, title) in Act::ALL.into_iter().zip(titles) {
        host.register_command(&Command::titled(&format!("diagram-{}", act.name()), &title.get(host)))?;
    }
    // Opens the list of the views of a diagram, so that the keyboard can choose one.
    host.register_command(&Command::titled("diagram-view", &strings::CHOOSE_VIEW.get(host)))?;
    Ok(())
}

/// Where a diagram stands in its tab: a click in the large window goes there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Origin {
    /// On the page, which knows where.
    Page,
    /// In the formatted text: the number of its widget.
    Text(u64),
    /// In a file of its own that an image shows: its code is not in the document.
    Image,
}

/// A picture that is wanted.
#[derive(Clone)]
pub struct Wanted {
    /// The tab it is from.
    pub tab: u64,
    /// `Open`, `Copy`, `Save` or `SaveSvg`.
    pub act: Act,
    pub source: Source,
    pub from: Origin,
    /// `Choices::block`, if the diagram may have a list of views.
    pub block: Option<u64>,
    /// Asked for by the large window: its answers go there too.
    pub large: bool,
    /// The large window draws itself anew, not asked by the user: it stays where it is, open or closed.
    pub quiet: bool,
}

/// A PNG or an SVG that is ready.
struct Picture {
    data: Vec<u8>,
    /// Less sharp than it should be: the diagram is too large.
    smaller: bool,
    /// For the file, without what stands after the dot.
    name: String,
}

#[derive(Default)]
pub struct Figures {
    /// Waiting for the drawing.
    wanted: HashMap<u32, Wanted>,
    last: u32,
    pub large: Option<LargeView>,
    /// What the large window shows.
    shown: Option<Wanted>,
    /// Tests: where "Save PNG…" and "Save SVG…" write without asking.
    pub save_to: Option<PathBuf>,
}

impl App {
    /// `<act> <dark: 0 or 1> <holder> <language> [folder of the file of a picture]`, and the text from the next line on;
    /// or `none`, or `unready`: the diagram has no picture.
    pub fn figure_asked(&mut self, tab: u64, message: &str) -> Option<()> {
        let missing = match message {
            "none" => Some(&strings::NO_DIAGRAM),
            "unready" => Some(&strings::NO_PICTURE),
            _ => None,
        };
        if let Some(text) = missing {
            self.tell(tab, text.get(self.host).into_owned());
            return Some(());
        }
        let (head, text) = message.split_once('\n')?;
        let mut head = head.split(' ');
        let act = Act::command(&format!("diagram-{}", head.next()?))?;
        let dark = head.next()? == "1";
        let holder = head.next()?.parse().ok()?;
        let language = diagram::language(head.next()?)?;
        // A copy of a diagram without colors of its own is light.
        let base = head.next().map(|b| PathBuf::from(crate::files::decode(b)));
        let from = if base.is_some() { Origin::Image } else { Origin::Page };
        let includes = self.access_from(tab, language, text, base);
        let views = self.tabs.get_mut(&tab).filter(|_| language == Language::Structurizr).map(|t| &mut t.views);
        let block = views.and_then(|v| v.block(Holder::Page(holder)));
        let chosen = block.and_then(|b| self.tabs.get(&tab).map(|t| (t.views.view(b), t.views.key(b))));
        let (view, key) = chosen.unwrap_or_default();
        let source = Source { language, dark: dark && act == Act::Open, text: text.into(), includes, view, key };
        self.want(Wanted { tab, act, source, from, block, large: false, quiet: false });
        Some(())
    }

    /// A command of the menu: the page knows which diagram it is for.
    pub fn figure_command(&mut self, tab: u64, act: Act) {
        let Some(t) = self.tabs.get(&tab) else { return };
        if t.look.is_some() {
            return self.text_command(tab, act);
        }
        let page = t.view.as_ref().filter(|v| v.has_web() && t.loaded && t.on_screen);
        let Some(page) = page else {
            return self.tell(tab, strings::NO_DIAGRAM.get(self.host).into_owned());
        };
        let cursor = t.doc.selection().ok().and_then(|s| s.ranges.last().map(|r| r.start));
        let at = cursor.and_then(|c| t.page_place(c)).unwrap_or_else(|| "null".into());
        let keyboard = page.has_keyboard();
        page.call(0, &format!("zn.command('{}', {at}, {keyboard})", act.name()));
    }

    /// `<section> <line in it>` of the fence of a diagram that was clicked, and `<line of its code>`, from 1: the cursor
    /// goes there.
    pub fn go_to_diagram(&mut self, tab: u64, message: &str) -> Option<()> {
        let mut numbers = message.split(' ');
        let (section, line) = (numbers.next()?, numbers.next()?.parse::<u32>().ok()?);
        let of_code = numbers.next()?.parse::<u32>().ok()?.checked_sub(1)?;
        let t = self.tabs.get(&tab)?;
        // In a document the code starts under the fence; the file of a diagram has none.
        let fence = u32::from(t.diagram.is_none());
        let line = line.checked_add(fence)?.checked_add(of_code)?;
        let start = t.line_start(section.parse().ok()?, line)?;
        let at = self.go_to_code(t.doc, start);
        if let Err(e) = t.doc.scroll_to(at, false) {
            self.host.log(LogLevel::Warn, &format!("the source does not follow: {e}"));
        }
        if let Some(c) = t.panel.view() {
            crate::view::focus_text(&c);
        }
        Some(())
    }

    /// `start`: of the first line of the code. Returns where the cursor is.
    pub fn go_to_code(&self, doc: Doc, start: u32) -> u32 {
        let length = doc.info().map_or(0, |i| i.length);
        // A range that cuts a character gives no text: the start of the line then.
        let rest = doc.text_range(Range16::new(start, length.saturating_sub(start).min(256))).unwrap_or_default();
        let at = start + code_column(&rest);
        self.put_cursor(doc, at);
        at
    }

    pub fn put_cursor(&self, doc: Doc, at: u32) {
        if let Err(e) = doc.set_selection(&[Range16::new(at, 0)]) {
            self.host.log(LogLevel::Warn, &format!("the cursor does not move: {e}"));
        }
    }

    pub fn want(&mut self, wanted: Wanted) {
        let figures = &mut self.figures;
        figures.last = figures.last.wrapping_add(1);
        let id = figures.last;
        // The newest wish of a window is the only one, but what the user asked for is not lost to a redraw.
        if wanted.act == Act::Open {
            if wanted.quiet && figures.wanted.values().any(|w| w.act == Act::Open && !w.quiet) {
                return;
            }
            figures.wanted.retain(|_, w| w.act != Act::Open);
        }
        let place =
            Place { tab: wanted.tab, generation: NO_PAGE, holder: id, turn: 0, language: wanted.source.language };
        let source = wanted.source.clone();
        figures.wanted.insert(id, wanted);
        if let Some(answer) = self.diagrams.ask(place, source) {
            self.figure_drawn(id, &answer);
        }
    }

    /// The drawing a `want` waits for.
    pub fn figure_drawn(&mut self, id: u32, answer: &Answer) {
        let Some(wanted) = self.figures.wanted.remove(&id) else { return };
        let drawing = match answer {
            Ok((_, drawing)) => drawing.clone(),
            Err(trouble) if wanted.act == Act::Open && self.large_shows(&wanted) => {
                return self.large_fails(wanted, trouble)
            }
            Err(trouble) => return self.say(wanted.tab, wanted.large, diagram::reason(self.host, trouble)),
        };
        match wanted.act {
            Act::Open => self.open_large(&wanted, drawing),
            Act::SaveSvg => {
                let name = self.file_name(wanted.tab, &drawing.title);
                match svg_file(&drawing) {
                    Some(svg) => self.save(wanted, Picture { data: svg.into(), smaller: false, name }),
                    None => self.say(wanted.tab, wanted.large, strings::NO_DIAGRAM_ANSWER.get(self.host).into_owned()),
                }
            }
            _ => self.picture(wanted, drawing),
        }
    }

    /// Makes a PNG, and then does with it what was wanted.
    fn picture(&mut self, wanted: Wanted, drawing: Arc<Drawing>) {
        let (part, smaller) = export_part(&drawing);
        let points = drawing.size;
        let name = self.file_name(wanted.tab, &drawing.title);
        let (host, language) = (self.host, wanted.source.language);
        let done = Box::new(move |pixels: std::result::Result<Pixels, Trouble>| {
            // Here, in the background: a large picture takes a while to pack.
            let data = pixels.map(|p| autoreleasepool(|_| png(&p, points)));
            later(host, move |a| match data {
                Ok(Some(data)) => a.pictured(wanted, Picture { data, smaller, name }),
                Ok(None) => a.say(wanted.tab, wanted.large, strings::NOT_COPIED.get(a.host).into_owned()),
                Err(trouble) => a.say(wanted.tab, wanted.large, diagram::reason(a.host, &trouble)),
            });
        });
        self.diagrams.raster(language, part, done);
    }

    fn pictured(&mut self, wanted: Wanted, png: Picture) {
        if wanted.act == Act::Save {
            return self.save(wanted, png);
        }
        let text = if !Self::copy(&png.data) {
            &strings::NOT_COPIED
        } else if png.smaller {
            &strings::COPIED_SMALLER
        } else {
            &strings::COPIED
        };
        self.say(wanted.tab, wanted.large, text.get(self.host).into_owned());
    }

    fn copy(png: &[u8]) -> bool {
        let board = NSPasteboard::generalPasteboard();
        board.clearContents();
        // SAFETY: a constant of AppKit.
        board.setData_forType(Some(&NSData::with_bytes(png)), unsafe { NSPasteboardTypePNG })
    }

    /// Asks where, in a sheet of the window the request came from.
    fn save(&mut self, wanted: Wanted, picture: Picture) {
        let kind = if wanted.act == Act::SaveSvg { "svg" } else { "png" };
        if let Some(path) = self.figures.save_to.clone() {
            return self.write_picture(&wanted, &picture.data, picture.smaller, &path);
        }
        let Some(mtm) = MainThreadMarker::new() else { return };
        let panel = NSSavePanel::savePanel(mtm);
        #[allow(deprecated)] // the new way needs another library for one word
        panel.setAllowedFileTypes(Some(&NSArray::from_retained_slice(&[NSString::from_str(kind)])));
        panel.setNameFieldStringValue(&NSString::from_str(&format!("{}.{kind}", picture.name)));
        if let Some(folder) = self.tabs.get(&wanted.tab).and_then(|t| crate::app::folder_of(t.doc)) {
            panel.setDirectoryURL(folder.to_str().map(|f| NSURL::fileURLWithPath(&NSString::from_str(f))).as_deref());
        }
        let large = self.figures.large.as_ref().filter(|_| wanted.large).map(LargeView::window);
        let window = large.or_else(|| document_window(mtm));
        let (host, shown, data, smaller) = (self.host, panel.clone(), picture.data, picture.smaller);
        let done = RcBlock::new(move |response: NSModalResponse| {
            guarded(host, || {
                let path = shown.URL().and_then(|u| u.path()).filter(|_| response == NSModalResponseOK);
                if let Some(path) = path {
                    let (wanted, data, path) = (wanted.clone(), data.clone(), PathBuf::from(path.to_string()));
                    later(host, move |a| a.write_picture(&wanted, &data, smaller, &path));
                }
            });
        });
        match window {
            Some(w) => panel.beginSheetModalForWindow_completionHandler(&w, &done),
            None => panel.beginWithCompletionHandler(&done),
        }
    }

    fn write_picture(&mut self, wanted: &Wanted, data: &[u8], smaller: bool, path: &Path) {
        let text = match std::fs::write(path, data) {
            Err(e) => strings::NOT_WRITTEN.with(self.host, &e.to_string()),
            Ok(()) if smaller => strings::SAVED_SMALLER.get(self.host).into_owned(),
            Ok(()) => strings::SAVED.get(self.host).into_owned(),
        };
        self.say(wanted.tab, wanted.large, text);
    }

    fn file_name(&self, tab: u64, title: &str) -> String {
        let path = self.tabs.get(&tab).and_then(|t| t.doc.info().ok()?.path);
        let stem = path.as_deref().and_then(|p| Path::new(p).file_stem()?.to_str());
        let name = [Some(title), stem].into_iter().flatten().map(clean_name).find(|n| !n.is_empty());
        name.unwrap_or_else(|| strings::DIAGRAM.get(self.host).into_owned())
    }

    /// A message of an action: on the page, and in the large window if the action was there.
    fn say(&mut self, tab: u64, large: bool, text: String) {
        if let Some(view) = self.figures.large.as_ref().filter(|_| large) {
            return view.say(&text);
        }
        self.tell(tab, text);
    }

    // ---- The large window ------------------------------------------------------------------------------------

    fn open_large(&mut self, wanted: &Wanted, drawing: Arc<Drawing>) {
        // The user asks for the window.
        let front = !wanted.quiet;
        if !front && !self.figures.large.as_ref().is_some_and(LargeView::is_open) {
            return;
        }
        if self.figures.large.is_none() {
            let host = self.host;
            let emit = Rc::new(move |event| {
                later(host, move |a| a.large_says(event));
            });
            self.figures.large = LargeView::new(host, emit);
        }
        let host = self.host;
        let label = diagram::label(host, &drawing);
        let list = list_of(host, &drawing.views, wanted.source.view);
        // The same text and view again: the theme has changed, the place and the zoom stay.
        let again = self.figures.shown.as_ref().is_some_and(|s| {
            let its = |w: &Wanted| (w.tab, w.source.text.clone(), w.source.view, w.source.key.clone());
            its(s) == its(wanted)
        });
        let Some(view) = &mut self.figures.large else { return };
        self.figures.shown = Some(wanted.clone());
        view.list(list);
        view.show(drawing, &label, again, front);
        self.large_draws();
    }

    /// Whether the large window has the block of this request.
    fn large_shows(&self, wanted: &Wanted) -> bool {
        let shown = self.figures.shown.as_ref().filter(|_| self.figures.large.is_some());
        wanted.block.is_some() && shown.is_some_and(|s| (s.tab, s.block) == (wanted.tab, wanted.block))
    }

    /// What the large window has to show now is not drawn: the list stays, with the reason.
    fn large_fails(&mut self, wanted: Wanted, trouble: &Trouble) {
        let host = self.host;
        let list = list_of(host, views::of_trouble(trouble), wanted.source.view);
        let reason = diagram::reason(host, trouble);
        let another = self.figures.shown.as_ref().is_some_and(|s| s.source.view != wanted.source.view);
        let Some(view) = &mut self.figures.large else { return };
        if another {
            // The picture of one view is not an old one of another.
            view.clear(list.labels.get(list.shown).map_or("", |l| l));
            view.list(list);
            self.figures.shown = Some(wanted);
        }
        view.say(&reason);
    }

    /// The view of a block has been chosen somewhere.
    pub fn large_follows(&mut self, tab: u64, block: u64) {
        let view = self.tabs.get(&tab).and_then(|t| t.views.view(block));
        let shown = self.figures.shown.as_ref().filter(|s| (s.tab, s.block) == (tab, Some(block)));
        let Some(shown) = shown.filter(|s| s.source.view != view) else { return };
        let source = Source { view, ..shown.source.clone() };
        self.want(Wanted { source, act: Act::Open, large: true, quiet: true, ..shown.clone() });
    }

    fn large_says(&mut self, event: Event) {
        let Some(view) = &mut self.figures.large else { return };
        match event {
            Event::Moved => view.moved(),
            Event::Zoom(zoom) => view.zoom(zoom),
            // Unless it has been opened again meanwhile.
            Event::Closed if view.is_open() => {}
            Event::Closed => {
                self.figures.large = None;
                self.figures.shown = None;
                return;
            }
            Event::Theme => {
                let dark = view.is_dark();
                if let Some(shown) = self.figures.shown.clone().filter(|s| s.source.dark != dark) {
                    let source = Source { dark, ..shown.source.clone() };
                    self.want(Wanted { source, act: Act::Open, large: true, quiet: true, ..shown });
                }
            }
            Event::Act(act) => {
                if let Some(shown) = self.figures.shown.clone() {
                    let source = Source { dark: false, ..shown.source.clone() };
                    self.want(Wanted { source, act, large: true, quiet: false, ..shown });
                }
            }
            Event::List => view.open_list(self.testing),
            Event::View { turn, number } => {
                let chosen = view.view_at(turn, number);
                let shown = self.figures.shown.as_ref().and_then(|s| Some((s.tab, s.block?)));
                let Some((chosen, (tab, block))) = chosen.zip(shown) else { return };
                let Some(t) = self.tabs.get_mut(&tab) else { return };
                t.views.set(block, chosen);
                return self.view_chosen(tab, block, None);
            }
            // It has no menu of its own.
            Event::Link => {}
            Event::Click(at) => {
                let spot = view.spot(at);
                return self.large_clicked(spot);
            }
        }
        self.large_draws();
    }

    /// A click on a link opens it, any other one goes to the code in the document.
    fn large_clicked(&mut self, spot: Option<Spot>) {
        let shown = self.figures.shown.clone().filter(|s| s.from != Origin::Image);
        let Some(Wanted { tab, source, from, .. }) = shown else { return };
        let (line, link) = spot.map_or((0, None), |s| (s.line, s.link));
        if let Some(link) = link {
            return self.follow(tab, &link);
        }
        let Some(t) = self.tabs.get(&tab) else { return };
        let text = &source.text;
        if let Some(look) = &t.look {
            // Numbers of widgets start anew with each `Look`: the text has to be the same.
            let same = || look.drawn().filter(|d| d.3 == text).map(|d| d.0);
            let id = same().find(|id| from == Origin::Text(*id)).or_else(|| same().next());
            let Some(id) = id else { return };
            self.open_code(tab, id, line);
        } else if let Some(page) = t.view.as_ref().filter(|v| v.has_web() && t.loaded && t.on_screen) {
            let mut js = String::from("zn.source(");
            crate::tab::quote(text, &mut js);
            page.call(0, &format!("{js}, {line})"));
        } else {
            // Only the source is shown: nothing has read it. A block with something before each line is not found.
            let Ok((all, _)) = t.doc.text() else { return };
            let Some(start) = all.find(&**text) else { return };
            let before = split(text).take(line.saturating_sub(1) as usize);
            let rest = before.fold(&all[start..], |rest, l| {
                let rest = &rest[l.len()..];
                rest.strip_prefix("\r\n").or_else(|| rest.strip_prefix(['\r', '\n'])).unwrap_or(rest)
            });
            let at = self.go_to_code(t.doc, utf16_len(&all[..all.len() - rest.len()]));
            if let Err(e) = t.doc.scroll_to(at, false) {
                self.host.log(LogLevel::Warn, &format!("the source does not follow: {e}"));
            }
        }
        self.show_document(tab);
    }

    /// Brings the tab forward, over the large window.
    fn show_document(&self, tab: u64) {
        let Some(doc) = self.tabs.get(&tab).map(|t| t.doc) else { return };
        if let Some(window) = MainThreadMarker::new().and_then(document_window) {
            window.makeKeyAndOrderFront(None);
        }
        let is_active = self.host.active_doc().is_ok_and(|d| d.is_some_and(|d| d.handle() == doc.handle()));
        let path = doc.info().ok().and_then(|i| i.path).filter(|_| !is_active);
        if let Some(path) = path {
            // Outside of this call: the host tells the plugin about the tab.
            let shown = self.host.post_to_main(move |_| crate::view::open_file(Path::new(&path)));
            if let Err(e) = shown {
                self.host.log(LogLevel::Warn, &format!("the tab is not shown: {e}"));
            }
        }
    }

    /// Asks for the pixels of what is on the screen, if they are not there.
    fn large_draws(&mut self) {
        let Some(shown) = &self.figures.shown else { return };
        let language: Language = shown.source.language;
        let Some((serial, part)) = self.figures.large.as_mut().and_then(LargeView::next_part) else { return };
        let host = self.host;
        let done = Box::new(move |pixels: std::result::Result<Pixels, Trouble>| {
            let shot = pixels.map(|p| autoreleasepool(|_| Shot::new(&p)));
            later(host, move |a| a.large_drawn(serial, shot));
        });
        self.diagrams.raster(language, part, done);
    }

    fn large_drawn(&mut self, serial: u64, shot: std::result::Result<Option<Shot>, Trouble>) {
        let Some(view) = &mut self.figures.large else { return };
        match shot {
            Ok(shot) => {
                view.tile(serial, shot);
                self.large_draws();
            }
            // Not again by itself: the next change of the view tries once more.
            Err(trouble) => {
                view.tile(serial, None);
                view.say(&diagram::reason(self.host, &trouble));
            }
        }
    }

    pub fn forget_figures(&mut self, tab: u64) {
        self.figures.wanted.retain(|_, w| w.tab != tab);
        if self.figures.shown.as_ref().is_some_and(|s| s.tab == tab) {
            self.figures.large = None;
            self.figures.shown = None;
        }
    }
}

/// The labels of the views of a text, their numbers, and the one that is shown.
pub fn list_of(host: Host, all: &[View], wanted: Option<u64>) -> List {
    List {
        labels: all.iter().map(|v| diagram::view_label(host, v)).collect(),
        ids: all.iter().map(|v| v.id).collect(),
        shown: views::shown(all, wanted),
    }
}

/// The whole diagram as sharp as a copy is, or as sharp as the limit of a picture allows.
fn export_part(d: &Drawing) -> (Part, bool) {
    let (width, height) = d.size;
    let scale = SHARP.min((MOST_PIXELS / (width * height)).sqrt());
    let mut part = Part { svg: d.svg.clone(), scale, area: [0.0, 0.0, width, height], background: background(d) };
    // Sides are whole pixels: rounding may go over the limit.
    while part.pixels().is_none() && part.scale > 1e-6 {
        part.scale *= 0.99;
    }
    let smaller = part.scale < SHARP;
    (part, smaller)
}

/// The SVG that svg_clean.rs has made, with the background of a copy: other programs would show their own behind it.
/// `None`: it does not start as that file does.
fn svg_file(d: &Drawing) -> Option<String> {
    let end = d.svg.find('>')?;
    let (head, rest) = d.svg.split_at(end + 1);
    let area = head.strip_prefix("<svg ")?.split_once(" viewBox=\"")?.1.split_once('"')?.0;
    let mut numbers = area.split([' ', ',']).filter(|n| !n.is_empty()).map(|n| n.parse::<f64>().ok());
    let mut number = || numbers.next().flatten();
    let (x, y, width, height) = (number()?, number()?, number()?, number()?);
    let [r, g, b, _] = background(d);
    let under =
        format!("<rect x=\"{x}\" y=\"{y}\" width=\"{width}\" height=\"{height}\" fill=\"#{r:02x}{g:02x}{b:02x}\"/>");
    Some([head, &under, rest].concat())
}

fn background(d: &Drawing) -> [u8; 4] {
    if d.backing == Backing::Dark {
        BLACK
    } else {
        WHITE
    }
}

/// A PNG that other programs show as large as the diagram, `points`, and as sharp as it is.
fn png(pixels: &Pixels, points: (f64, f64)) -> Option<Vec<u8>> {
    let bitmap: Retained<NSBitmapImageRep> = bitmap(pixels)?;
    bitmap.setSize(NSSize::new(points.0, points.1));
    // SAFETY: no properties, so none of a wrong type.
    let data = unsafe { bitmap.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new()) };
    data.map(|d| d.to_vec())
}

/// Of a file: without what a name cannot have.
fn clean_name(name: &str) -> String {
    let kept: String =
        name.chars().filter(|c| !c.is_control()).map(|c| if "/:\\".contains(c) { '-' } else { c }).take(80).collect();
    kept.trim().trim_start_matches('.').to_string()
}

/// In UTF-16 units: where the code of a line starts, after indentation and the marks of quotes around the block.
fn code_column(line: &str) -> u32 {
    line.chars().take_while(|c| matches!(c, ' ' | '\t' | '>')).count() as u32
}

#[cfg(test)]
mod tests {
    use super::*;

    fn drawing(size: (f64, f64), backing: Backing) -> Drawing {
        let (kind, title) = (String::new(), String::new());
        Drawing {
            svg: "<svg/>".into(),
            size,
            backing,
            shown: (1, 1),
            kind,
            title,
            warnings: vec![],
            views: Default::default(),
            spots: vec![],
            wanted: vec![],
            lacks: Default::default(),
        }
    }

    #[test]
    fn a_copy_is_twice_as_sharp_and_has_a_background() {
        let (part, smaller) = export_part(&drawing((100.0, 50.5), Backing::App));
        assert_eq!((part.pixels(), part.background, smaller), (Some((200, 101)), WHITE, false));
        assert_eq!(export_part(&drawing((10.0, 10.0), Backing::Light)).0.background, WHITE);
        assert_eq!(export_part(&drawing((10.0, 10.0), Backing::Dark)).0.background, BLACK);
    }

    #[test]
    fn a_large_copy_is_within_the_limit() {
        for size in [(8000.0, 4000.0), (100_000.0, 100_000.0), (100_000.0, 1000.0), (4000.5, 2000.5)] {
            let (part, smaller) = export_part(&drawing(size, Backing::App));
            let (width, height) = part.pixels().unwrap();
            assert!(smaller && f64::from(width) * f64::from(height) <= MOST_PIXELS, "{size:?}");
            assert!(f64::from(width) * f64::from(height) > MOST_PIXELS / 2.0, "{size:?}");
        }
    }

    #[test]
    fn a_file_has_a_background_under_everything() {
        let file = |svg: &str, backing| svg_file(&Drawing { svg: svg.into(), ..drawing((10.0, 20.0), backing) });
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"20\" viewBox=\"-5 0,10 20.5\"><g></g></svg>";
        let with = |color| {
            let under = format!("><rect x=\"-5\" y=\"0\" width=\"10\" height=\"20.5\" fill=\"{color}\"/><g>");
            Some(svg.replacen("><g>", &under, 1))
        };
        assert_eq!(file(svg, Backing::App), with("#ffffff"));
        assert_eq!(file(svg, Backing::Light), with("#ffffff"));
        assert_eq!(file(svg, Backing::Dark), with("#1e1e1e"));
        assert_eq!(file("<svg/>", Backing::App), None);
    }

    #[test]
    fn names_of_files() {
        assert_eq!(clean_name(" ..a/b:c\\d\n "), "a-b-c-d");
        assert_eq!(clean_name(" / "), "-");
        assert_eq!(clean_name("..."), "");
    }

    #[test]
    fn the_cursor_goes_to_the_code() {
        assert_eq!(code_column("graph TD\n"), 0);
        assert_eq!(code_column("  > >   A-->B\n"), 8);
        assert_eq!(code_column("\n  x"), 0);
    }

    #[test]
    fn commands() {
        assert!(Act::ALL.into_iter().all(|a| Act::command(&format!("diagram-{}", a.name())) == Some(a)));
        assert_eq!(Act::command("diagram-none"), None);
    }
}
