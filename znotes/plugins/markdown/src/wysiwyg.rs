//! The formatted text of a tab in the WYSIWYG mode: parsing after every change, the layer of decorations, and images.
//!
//! znotes draws the layer and shows the source of the cursor's line by itself. While a new text is being parsed it moves
//! the old layer along with the text, so nothing blinks.

use crate::app::App;
use crate::bytes::Bytes;
use crate::decorate::{self, Block, Style, What, Widget};
use crate::diagram_load::{Source, Trouble as DiagramTrouble};
use crate::diagram_sheet::{is_app_dark, List};
use crate::diagram_wire::Language;
use crate::figures::Act;
use crate::html::view_blocks;
use crate::identity::{Identity, Kind};
use crate::image_load::{address, Address, Picture, Trouble};
use crate::image_view::{Allows, Area, Asked, Asks, Button, ImageView, Shown, CAPTION, FRAME};
use crate::includes::{Needs, Problem};
use crate::look;
use crate::modes::Mode;
use crate::picture::{self, IN_PICTURE};
use crate::strings;
use crate::text_diagrams::{TextDiagram, IN_TEXT};
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::ffi::c_void;
use std::panic::AssertUnwindSafe;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;
use std::time::{Duration, Instant};
use znotes_plugin::sys::*;
use znotes_plugin::*;

const LAYER: u32 = 0;
/// Longer texts (UTF-16 units), and those the last parse of which took longer, are parsed in the background.
const SHORT: u32 = 300_000;
const QUICK: Duration = Duration::from_millis(4);
/// Before a view is in the text its width is not known.
const SOME_AREA: Area = Area { width: 600.0, column: 600.0, height: 400.0, scale: 2.0, scroller: 0.0 };
/// Images that are read, downloaded or decoded at once, in all tabs together: from the disk and from the web.
const LOCAL_AT_ONCE: usize = 2;
const WEB_AT_ONCE: usize = 4;
/// Memory for images that are not on the screen, in all tabs together. Those seen last stay.
pub const HIDDEN_IMAGES: usize = 128 << 20;
/// Files from the web kept to decode them again, in all tabs together. The rest is not kept.
const KEPT_FILES: usize = 100 << 20;
/// Text above or below the line, in znotes that cannot move it there.
const SCRIPT: f32 = 0.7;
/// Numbers of emoji. They are counted apart: an emoji can be inside a table, and objects of `Identity` do not overlap.
const EMOJI: u64 = 1 << 63;

/// State of an image, common for all its places in the document.
enum Load {
    Waiting,
    /// From the web, and the reader has not allowed that.
    Blocked,
    /// A relative path in a tab without a file.
    NoFolder,
    Failed,
    /// A diagram that cannot be drawn, or not yet.
    Undrawn(DiagramTrouble),
    Ready(Picture),
    /// It was ready, but has not been on the screen for long: only its size in points is left.
    Unloaded((f64, f64)),
}

struct Loaded {
    load: Load,
    web: bool,
    /// Of its reading, download or decoding; 0: nothing is going on.
    task: u64,
    /// The file, only from the web: a larger window needs more pixels, and an unloaded image all of them. A local one is
    /// read again.
    data: Option<Arc<Bytes>>,
    /// The place it was decoded for last, in pixels.
    place: (u32, u32),
    /// When it was on the screen last. Those seen together have the same number.
    seen: u64,
    /// What the pixels of a diagram have been made of last.
    diagram: Option<Source>,
    /// The views of its text: the last answer has said them.
    views: List,
    /// Another view has been chosen for it.
    outdated: bool,
    /// What its frame asks for.
    question: Option<Rc<Asked>>,
}

impl Loaded {
    fn new(load: Load, web: bool) -> Loaded {
        Loaded {
            load,
            web,
            task: 0,
            data: None,
            place: (0, 0),
            seen: 0,
            diagram: None,
            views: List::default(),
            outdated: false,
            question: None,
        }
    }

    /// The theme is another one than the diagram was drawn for.
    fn is_of_another_theme(&self) -> bool {
        self.diagram.as_ref().is_some_and(|s| s.dark != is_app_dark())
    }

    /// There is something to do for it, once it is on the screen.
    fn is_wanted(&self, area: Area) -> bool {
        self.task == 0
            && match &self.load {
                _ if self.outdated => true,
                Load::Waiting | Load::Unloaded(_) => true,
                Load::Ready(p) => {
                    let sharper = !p.whole
                        && (!self.web || self.data.is_some())
                        && self.place != area.pixels()
                        && area.needs_more(p.size, p.pixels);
                    sharper || self.is_of_another_theme()
                }
                Load::Blocked | Load::NoFolder | Load::Failed | Load::Undrawn(_) => false,
            }
    }
}

/// Quotes and list items around a place: their ends, and what they take from the width of the text.
#[derive(Default)]
struct Around(Vec<(u32, f64)>);

impl Around {
    /// One after another in the order of the text.
    fn enter(&mut self, range: Range16, taken: f64) {
        if taken > 0.0 {
            self.0.retain(|a| a.0 > range.start);
            self.0.push((range.end(), taken));
        }
    }

    fn at(&self, place: u32) -> f64 {
        self.0.iter().filter(|a| a.0 > place).map(|a| a.1).sum()
    }
}

/// Something with pixels that is not on the screen.
#[derive(PartialEq, Eq, PartialOrd, Ord)]
enum Hidden {
    Image(String),
    Diagram(u64),
}

/// What the tab has while it is in this mode.
pub struct Look {
    /// Revision of the text of `marks`; 0: nothing has been parsed.
    pub rev: u64,
    marks: Vec<decorate::Decoration>,
    /// Numbers of the widgets among `marks`, in their order.
    ids: Vec<u64>,
    pub identity: Identity,
    /// The text that is being parsed in the background.
    pub job: u64,
    took: Duration,
    /// Tests: how many times the text was parsed at once and in the background.
    pub parsed: (u32, u32),
    images: HashMap<String, Loaded>,
    views: HashMap<u64, ImageView>,
    /// Diagrams that have been on the screen, by the numbers of their widgets.
    pub diagrams: HashMap<u64, TextDiagram>,
    /// Of those in lists and quotes, and of images there: what the lists and the quotes take from the width of the text.
    around: HashMap<u64, f64>,
    /// Those with the cursor: they stand under their code.
    pub open: HashSet<u64>,
    /// znotes can keep a widget under its source (`decorations.widget.below`). An older one hides it there.
    pub below: bool,
    /// The number of the timer for diagrams that are being typed; 0: there is none.
    pub timer: u64,
    pub area: Area,
    /// Size of the font of the text.
    pub font: f64,
    /// Tables shown as the source until the cursor leaves them.
    sources: HashSet<u64>,
    /// Known since the first parsing: the question reads the tab from the disk.
    folder: Option<PathBuf>,
    /// znotes can put text above and below the line. An older one shows it only smaller.
    scripts: bool,
    /// znotes takes the room of blocks and lines from the plugin (`decorations.layout`).
    layouts: bool,
    /// znotes puts marks of lists to the left of their text (`decorations.layout.hang`). An older one shows the source.
    hangs: bool,
    /// znotes colors blocks of code (`decorations.syntax`). In an older one they have one color.
    syntax: bool,
    /// Names of alerts, in the order of `Alert::ALL`. `None`: znotes cannot show a text in place of the source or has no
    /// colors for them. They look like quotes there.
    alerts: Option<[Cow<'static, str>; 5]>,
    /// znotes can show a text in place of the source. An older one shows `:name:` of an emoji.
    texts: bool,
    emoji: Identity,
}

impl Look {
    pub fn new(font: f64, scripts: bool, texts: bool, alerts: Option<[Cow<'static, str>; 5]>) -> Look {
        Look {
            rev: 0,
            marks: Vec::new(),
            ids: Vec::new(),
            identity: Identity::default(),
            job: 0,
            took: Duration::ZERO,
            parsed: (0, 0),
            images: HashMap::new(),
            views: HashMap::new(),
            diagrams: HashMap::new(),
            around: HashMap::new(),
            open: HashSet::new(),
            below: false,
            timer: 0,
            area: SOME_AREA,
            font,
            sources: HashSet::new(),
            folder: None,
            scripts,
            layouts: false,
            hangs: false,
            syntax: false,
            alerts,
            texts,
            emoji: Identity::default(),
        }
    }

    pub fn with_layouts(mut self, layouts: bool, hangs: bool) -> Look {
        self.layouts = layouts;
        self.hangs = layouts && hangs && self.texts;
        self
    }

    pub fn with_syntax(mut self, syntax: bool) -> Look {
        self.syntax = syntax;
        self
    }

    pub fn with_below(mut self, below: bool) -> Look {
        self.below = below;
        self
    }

    /// znotes has the decorations of this text.
    pub fn is_of(&self, rev: u64) -> bool {
        self.job == 0 && self.rev == rev
    }

    /// The user changed the text.
    pub fn edited(&mut self, rev: u64, range: Range16, length: u32) {
        if rev > self.rev {
            self.identity.edited(range, length);
            self.emoji.edited(range, length);
        }
    }

    /// `selection`: a table that comes out of an edit of its part stays the source while the cursor is in it.
    /// Returns what goes on for images that are not in the text any more.
    fn take(&mut self, rev: u64, marks: Vec<decorate::Decoration>, selection: &[Range16]) -> Vec<u64> {
        let widgets = marks.iter().filter_map(|m| match &m.what {
            What::Widget(w) => Some((m.range, kind(w))),
            _ => None,
        });
        let (emoji, widgets): (Vec<_>, Vec<_>) = widgets.partition(|w| w.1 == Kind::Emoji);
        let last = self.identity.last();
        let made = |(range, kind): &(Range16, Kind)| {
            self.rev != 0 && *kind == Kind::Table && !self.identity.is_new(*range) && touches(*range, selection)
        };
        let made: Vec<bool> = widgets.iter().map(made).collect();
        let mut others = self.identity.assign(widgets).into_iter();
        let mut emoji = self.emoji.assign(emoji).into_iter();
        // In the order of the widgets among `marks`.
        let ids = marks.iter().filter_map(|m| match &m.what {
            What::Widget(Widget::Emoji(_)) => emoji.next().map(|id| EMOJI | id),
            What::Widget(_) => others.next(),
            _ => None,
        });
        self.ids = ids.collect();
        self.sources.retain(|id| self.ids.contains(id));
        self.sources.extend(self.ids.iter().zip(made).filter(|(id, made)| *made && **id > last).map(|i| i.0));
        self.diagrams.retain(|id, _| self.ids.contains(id));
        self.marks = marks;
        self.rev = rev;
        // A block may have got into a list or out of it.
        let old = std::mem::take(&mut self.around);
        self.note_around();
        let mut diagrams = std::mem::take(&mut self.diagrams);
        for (id, d) in diagrams.iter_mut().filter(|(id, _)| old.get(id) != self.around.get(id)) {
            d.layout(self.area_of(*id), self.font);
        }
        self.diagrams = diagrams;
        let used: HashSet<String> = self.pictures().map(|p| p.1.to_string()).collect();
        let mut tasks = Vec::new();
        self.images.retain(|url, i| {
            let keep = used.contains(url);
            if !keep && i.task != 0 {
                tasks.push(i.task);
            }
            keep
        });
        tasks
    }

    /// Number, the lines of the code, language and text of every diagram.
    pub fn drawn(&self) -> impl Iterator<Item = (u64, Range16, Language, &Arc<str>)> {
        let widgets = self.marks.iter().filter(|m| matches!(m.what, What::Widget(_)));
        widgets.zip(&self.ids).filter_map(|(m, id)| match &m.what {
            What::Widget(Widget::Diagram { language, text }) => {
                Some((*id, m.reveal.unwrap_or(m.range), *language, text))
            }
            _ => None,
        })
    }

    pub fn has_diagrams(&self) -> bool {
        !self.open.is_empty() || self.drawn().next().is_some()
    }

    /// Number, address and text of every image.
    fn pictures(&self) -> impl Iterator<Item = (u64, &str, &str)> {
        let widgets = self.marks.iter().filter_map(|m| match &m.what {
            What::Widget(w) => Some(w),
            _ => None,
        });
        widgets.zip(&self.ids).filter_map(|(w, id)| match w {
            Widget::Image { url, alt, .. } => Some((*id, url.as_str(), alt.as_str())),
            _ => None,
        })
    }

    /// The cursor has moved. `true`: a table is a grid again.
    fn left(&mut self, selection: &[Range16]) -> bool {
        let count = self.sources.len();
        let identity = &self.identity;
        self.sources.retain(|id| identity.find(*id).is_some_and(|t| touches(t.0, selection)));
        self.sources.len() < count
    }

    /// The table with the selection is shown as the source. `false`: there is none, or it is already.
    fn open_table(&mut self, selection: &[Range16]) -> bool {
        let widgets = self.marks.iter().filter(|m| matches!(m.what, What::Widget(_))).zip(&self.ids);
        let mut tables = widgets.filter(|(m, _)| matches!(m.what, What::Widget(Widget::Table(_))));
        let found = tables.find(|(m, _)| touches(m.range, selection)).map(|t| *t.1);
        found.is_some_and(|id| self.sources.insert(id))
    }

    /// What a quote or a list item takes from the width of the text in it.
    fn taken(&self, what: &What) -> f64 {
        match what {
            What::Block(Block::Quote | Block::Alert(_)) if self.layouts => look::around_quote(self.font),
            What::Hang(h) if self.hangs => f64::from(h.indent) * self.font,
            _ => 0.0,
        }
    }

    /// Notes how much place the diagrams and images in lists and quotes have.
    pub fn note_around(&mut self) {
        let mut around = Around::default();
        let mut ids = self.ids.iter();
        let mut found = HashMap::new();
        for m in &self.marks {
            around.enter(m.range, self.taken(&m.what));
            let What::Widget(widget) = &m.what else { continue };
            if let (Some(id), Widget::Diagram { .. } | Widget::Image { .. }, false) = (ids.next(), widget, m.wide) {
                found.insert(*id, around.at(m.range.start));
            }
        }
        self.around = found;
    }

    /// The place for this diagram.
    pub fn area_of(&self, id: u64) -> Area {
        self.around.get(&id).map_or(self.area, |around| self.area.of_column(*around))
    }

    fn layer(&self) -> Vec<Decoration> {
        let mut ids = self.ids.iter();
        // The end of the last table that is shown as the source.
        let mut source = 0;
        let mut around = Around::default();
        self.marks
            .iter()
            .filter_map(|m| {
                around.enter(m.range, self.taken(&m.what));
                if m.range.start < source {
                    match m.what {
                        What::Hide => return None,
                        What::Widget(Widget::Emoji(_)) => {
                            ids.next();
                            return None;
                        }
                        _ => {}
                    }
                }
                let reveal = m.reveal.map_or(Reveal::OnCaretLine, Reveal::Inside);
                let (id, kind) = match &m.what {
                    What::HideAlert | What::Style(Style::AlertTitle(_)) if self.alerts.is_none() => return None,
                    What::Lines(_) | What::Style(Style::Quote | Style::AlertInQuote) if !self.layouts => return None,
                    What::Hang(_) | What::HideMarker if !self.hangs => return None,
                    What::Hang(h) => (0, laid(block(ZN_COLOR_NONE, ZN_COLOR_NONE), look::hang(*h))),
                    What::Lines(l) => (0, laid(block(ZN_COLOR_NONE, ZN_COLOR_NONE), look::lines(*l, self.font as f32))),
                    What::Style(s) => (0, style(*s, self.scripts, self.layouts)),
                    What::Syntax(s) => {
                        let mono = style(Style::Mono, self.scripts, self.layouts);
                        let code = || Syntax { code: s.code, language: s.language.clone().into() };
                        (0, if self.syntax { DecorationKind::Syntax(Box::new(mono), code()) } else { mono })
                    }
                    What::Block(b) => {
                        let (bg, bar, layout) = match b {
                            Block::Alert(a) if self.alerts.is_some() => (ZN_COLOR_NONE, a.color(), look::quote()),
                            Block::Quote | Block::Alert(_) => (ZN_COLOR_NONE, ZN_COLOR_QUOTE_BAR, look::quote()),
                            Block::Code => (ZN_COLOR_CODE_BG, ZN_COLOR_NONE, look::code()),
                        };
                        (0, if self.layouts { laid(block(bg, bar), layout) } else { block(bg, bar) })
                    }
                    What::Hide | What::HideAlert | What::HideMarker => (0, DecorationKind::Hide { reveal }),
                    What::Widget(Widget::Table(table)) => {
                        let id = ids.next().copied().unwrap_or_default();
                        if self.sources.contains(&id) {
                            source = m.range.end();
                            return None;
                        }
                        let widget = WidgetKind::Table(table.clone());
                        (id, DecorationKind::Widget { widget, reveal: Reveal::Never, width: 0.0, height: 0.0 })
                    }
                    What::Widget(Widget::Alert(a)) => {
                        let id = ids.next().copied().unwrap_or_default();
                        let text = self.alerts.as_ref()?[*a as usize].clone();
                        let widget = WidgetKind::Text { text, flags: alert_title(self.layouts), fg: a.color() };
                        (id, DecorationKind::Widget { widget, reveal, width: 0.0, height: 0.0 })
                    }
                    What::Widget(Widget::Bullet(level)) => {
                        let id = ids.next().copied().unwrap_or_default();
                        if !self.hangs {
                            return None;
                        }
                        let text = look::BULLETS[usize::from(*level).min(look::BULLETS.len() - 1)];
                        let widget = WidgetKind::Text { text: text.into(), flags: 0, fg: ZN_COLOR_NONE };
                        (id, DecorationKind::Widget { widget, reveal, width: 0.0, height: 0.0 })
                    }
                    What::Widget(Widget::Emoji(emoji)) => {
                        let id = ids.next().copied().unwrap_or_default();
                        if !self.texts {
                            return None;
                        }
                        let widget = WidgetKind::Text { text: emoji.clone().into(), flags: 0, fg: ZN_COLOR_NONE };
                        (id, DecorationKind::Widget { widget, reveal, width: 0.0, height: 0.0 })
                    }
                    What::Widget(w) => {
                        let id = ids.next().copied().unwrap_or_default();
                        let (widget, (width, height)) = match w {
                            Widget::CheckBox { checked } => (WidgetKind::Checkbox { checked: *checked }, (0.0, 0.0)),
                            Widget::Rule => (WidgetKind::Rule, (0.0, 0.0)),
                            Widget::Image { url, .. } => {
                                (WidgetKind::Custom, self.size(url, m.wide, around.at(m.range.start)))
                            }
                            Widget::Diagram { text, .. } => {
                                let widget = if self.below { WidgetKind::CustomBelow } else { WidgetKind::Custom };
                                (widget, self.size_of_diagram(id, text))
                            }
                            Widget::Table(_) | Widget::Alert(_) | Widget::Emoji(_) | Widget::Bullet(_) => {
                                unreachable!("above")
                            }
                        };
                        (id, DecorationKind::Widget { widget, reveal, width, height })
                    }
                };
                let kind = if m.wide { DecorationKind::Wide(Box::new(kind)) } else { kind };
                Some(Decoration { id, range: m.range, kind })
            })
            .collect()
    }

    /// `around`: what the quotes and list items around it take from its width.
    fn size(&self, url: &str, wide: bool, around: f64) -> (f32, f32) {
        let area = if wide { self.area } else { self.area.of_column(around) };
        let under = if picture::kind(url) == Some(picture::Kind::Encoded) { CAPTION } else { 0.0 };
        let picture = |size| {
            let (width, height) = area.fit(size);
            (width, height + under)
        };
        match self.images.get(url).map(|i| &i.load) {
            Some(Load::Ready(p)) => picture(p.size),
            Some(Load::Unloaded(size)) => picture(*size),
            // All that is asked for is seen.
            Some(Load::Undrawn(DiagramTrouble::Include(Problem::Needs(n)))) => {
                let question = self.images.get(url).and_then(|i| i.question.as_ref());
                let height = question.and_then(|q| q.height(&area, around > 0.0));
                let guess = || {
                    let in_line = (area.width / 8.0).max(20.0) as usize;
                    let lines = |l: usize| l.div_ceil(in_line);
                    // Addresses are asked for after files and folders.
                    let disk = || n.files.iter().chain(&n.folders);
                    let lines: usize = match disk().next() {
                        None => n.addresses.iter().map(|a| lines(a.as_str().len())).sum(),
                        Some(_) => disk().map(|f| lines(f.as_os_str().len())).sum(),
                    };
                    FRAME + 16.0 * lines as f32
                };
                // Without a width it would be as wide as the spaces before it leave, less than was measured.
                (area.width as f32, height.unwrap_or_else(guess))
            }
            Some(Load::Blocked) if picture::sends_text(url).is_some() => (0.0, FRAME + 16.0),
            _ => (0.0, FRAME),
        }
    }

    /// Notes what the frames ask: `size` measures that.
    fn note_questions(&mut self, host: Host) {
        let mut asked: HashMap<(String, String), Rc<Asked>> = HashMap::new();
        for old in self.images.values_mut().filter_map(|i| i.question.take()) {
            asked.insert(old.says.clone(), old);
        }
        let reason = strings::LONG_LIST.get(host);
        for image in self.images.values_mut() {
            let Load::Undrawn(trouble @ DiagramTrouble::Include(Problem::Needs(_))) = &image.load else { continue };
            let (note, Some(button)) = picture::explain(host, trouble) else { continue };
            let says = (note, button.title);
            image.question =
                Some(asked.entry(says.clone()).or_insert_with(|| Rc::new(Asked::new(says, &reason))).clone());
        }
    }

    fn show(&mut self, host: Host) {
        let mut views = std::mem::take(&mut self.views);
        for (id, url, alt) in self.pictures() {
            let Some(view) = views.get_mut(&id) else { continue };
            let image = self.images.get(url);
            let what = match image.map(|i| &i.load) {
                Some(Load::Ready(p)) => Shown::Image(p.image.clone()),
                Some(Load::Unloaded(_)) => Shown::Nothing,
                Some(Load::Undrawn(trouble)) => {
                    let (reason, button) = picture::explain(host, trouble);
                    match (button, image.and_then(|i| i.question.as_ref())) {
                        // Another question is noted first.
                        (Some(b), Some(asked)) if asked.says.0 == reason && asked.says.1 == b.title => {
                            let in_block = self.around.get(&id).is_some_and(|around| *around > 0.0);
                            Shown::Question(Asks { asked: asked.clone(), allows: b.allows, in_block })
                        }
                        (Some(_), _) => Shown::Frame { note: reason, button: None },
                        (None, _) => Shown::Frame { note: format!("{reason}\n{url}"), button: None },
                    }
                }
                load => {
                    let blocked = matches!(load, Some(Load::Blocked));
                    let sends = blocked.then(|| picture::sends_text(url)).flatten();
                    let note = match load {
                        Some(Load::NoFolder) => strings::SAVE_TO_SEE.get(host).into_owned(),
                        _ if sends.is_some() => {
                            format!("{}\n{url}", strings::SENDS_TEXT.with(host, sends.unwrap_or_default()))
                        }
                        _ if alt.is_empty() => url.to_string(),
                        _ => format!("{alt}\n{url}"),
                    };
                    let button =
                        blocked.then(|| Button { title: strings::LOAD.get(host).into_owned(), allows: Allows::Images });
                    Shown::Frame { note, button }
                }
            };
            let name = if alt.is_empty() { url } else { alt };
            view.show(name, what);
            match picture::kind(url) {
                Some(kind) => {
                    let note = kind == picture::Kind::Encoded;
                    let note = if note { strings::DRAWN_HERE.get(host) } else { "".into() };
                    // There is no zoom in place: the large window has it.
                    let acts = Act::ALL.into_iter().filter(|a| !matches!(a, Act::In | Act::Out | Act::Fit));
                    let views = self.images.get(url).map(|i| i.views.clone()).unwrap_or_default();
                    view.about(&note, acts.map(|a| (a, a.title().get(host).into_owned())).collect(), views);
                }
                None => view.about("", Vec::new(), List::default()),
            }
        }
        self.views = views;
    }

    fn task(&mut self, task: u64) -> Option<&mut Loaded> {
        self.images.values_mut().find(|i| i.task == task)
    }

    /// Addresses of what is on the screen and has something to do, in the order of the text.
    fn wanted(&self) -> Vec<String> {
        if !self.images.values().any(|i| i.is_wanted(self.area)) {
            return Vec::new();
        }
        let mut seen = HashSet::new();
        self.pictures()
            .filter(|(id, url, _)| {
                self.images.get(*url).is_some_and(|i| i.is_wanted(self.area))
                    && self.views.get(id).is_some_and(ImageView::is_visible)
                    && seen.insert(*url)
            })
            .map(|p| p.1.to_string())
            .collect()
    }

    /// Notes what is on the screen now. Returns how much memory the other images take.
    fn note_seen(&mut self, now: u64) -> usize {
        let on_screen = |(id, _, _): &(u64, &str, &str)| self.views.get(id).is_some_and(ImageView::is_visible);
        let seen: HashSet<String> = self.pictures().filter(on_screen).map(|p| p.1.to_string()).collect();
        for url in seen {
            self.images.entry(url).and_modify(|i| i.seen = now);
        }
        self.hidden(now).map(|h| h.2).sum()
    }

    /// Ready images that are not on the screen `now`: when they were there, their addresses and bytes.
    fn hidden(&self, now: u64) -> impl Iterator<Item = (u64, &str, usize)> {
        self.images.iter().filter(move |(_, i)| i.seen != now).filter_map(|(url, i)| match &i.load {
            Load::Ready(p) => Some((i.seen, url.as_str(), p.bytes())),
            _ => None,
        })
    }

    /// Leaves the place of an image and lets its pixels go.
    fn unload(&mut self, url: &str) {
        if let Some(image) = self.images.get_mut(url) {
            if let Load::Ready(p) = &image.load {
                image.load = Load::Unloaded(p.size);
            }
        }
    }

    /// Takes the place for images and diagrams from the window. `true`: it is another one.
    pub fn measure(&mut self) -> bool {
        let mut views = self.views.values().map(ImageView::view).chain(self.diagrams.values().map(|d| d.view.view()));
        let area = views.find_map(|v| Area::around(&v)).unwrap_or(self.area);
        let old = std::mem::replace(&mut self.area, area);
        let changed = old != area;
        if (old.width, old.column) != (area.width, area.column) {
            // Heights for the old widths are of no use: they would pile up while a window is resized.
            for asked in self.images.values().filter_map(|i| i.question.as_ref()) {
                asked.forget_heights();
            }
        }
        if changed {
            self.fit_diagrams();
        }
        changed
    }

    /// Tests: what every image is made of.
    pub fn pixels(&self) -> Vec<(&str, (u32, u32))> {
        let of = |(url, i): (_, &Loaded)| match &i.load {
            Load::Ready(p) => Some((url, p.pixels)),
            _ => None,
        };
        self.images.iter().map(|(url, i)| (url.as_str(), i)).filter_map(of).collect()
    }

    /// Tests: what every image on the screen is, and its size.
    pub fn state(&self) -> Vec<(String, String)> {
        let of = |id, url: &str| {
            let view: &ImageView = self.views.get(&id)?;
            let what = match (view.shown()?, self.images.get(url).map(|i| &i.load)) {
                (Shown::Image(_), _) => "image".to_string(),
                (_, Some(Load::Waiting)) => "waiting".to_string(),
                (Shown::Nothing, _) => "unloaded".to_string(),
                (Shown::Frame { .. } | Shown::Question(_), _) => {
                    let (note, has_button) = view.frame()?;
                    format!("frame{} {note}", if has_button { "+" } else { "" })
                }
            };
            let (caption, menu) = view.texts();
            let about = if menu.is_empty() { String::new() } else { format!(" [{}] {caption}", menu.join(", ")) };
            let cut = if view.is_cut() { " cut" } else { "" };
            Some((url.to_string(), format!("{what} {:?}{about}{cut}", view.size())))
        };
        self.pictures().filter_map(|(id, url, _)| of(id, url)).collect()
    }

    /// Tests: the button of the first frame that has one, or of the one of this image.
    pub fn press(&self, url: Option<&str>) {
        let views = self.pictures().filter(|p| url.is_none_or(|u| u == p.1)).filter_map(|p| self.views.get(&p.0));
        let mut asking = views.filter(|v| v.frame().is_some_and(|f| f.1));
        if let Some(view) = asking.next() {
            view.press();
        }
    }

    /// Tests: what the frame of this image says next to its button.
    pub fn question(&self, url: &str) -> Option<String> {
        let view = self.pictures().find(|p| p.1 == url).and_then(|p| self.views.get(&p.0))?;
        view.frame().filter(|f| f.1).map(|f| f.0)
    }

    /// Tests: this image asks for something else from now on.
    pub fn ask_instead(&mut self, url: &str, needs: Needs) {
        if let Some(image) = self.images.get_mut(url) {
            image.load = Load::Undrawn(DiagramTrouble::Include(Problem::Needs(Box::new(needs))));
        }
    }
}

/// Images that are diagrams: what is done with them is in picture.rs.
impl Look {
    /// Is this the number of a task of an image that is still there?
    pub fn waits_for(&self, task: u64) -> bool {
        self.images.values().any(|i| i.task == task)
    }

    /// `false`: nobody waits for these pixels.
    pub fn picture_ready(&mut self, task: u64, picture: Picture, source: Source) -> bool {
        let Some(image) = self.task(task) else { return false };
        (image.task, image.load, image.diagram) = (0, Load::Ready(picture), Some(source));
        true
    }

    pub fn picture_failed(&mut self, task: u64, trouble: DiagramTrouble) -> bool {
        let Some(image) = self.task(task) else { return false };
        (image.task, image.load, image.diagram) = (0, Load::Undrawn(trouble), None);
        true
    }

    /// Those that waited for a permission are wanted again. Those with files in them may be there without their theme or
    /// icons: they stay until the next picture.
    pub fn retry_pictures(&mut self) -> bool {
        let has_files = |i: &&mut Loaded| i.diagram.as_ref().is_some_and(|d| d.includes.is_some());
        let drawn = self.images.values_mut().filter(has_files).map(|i| i.outdated = true).count();
        let waits = |i: &&mut Loaded| match &i.load {
            Load::Undrawn(DiagramTrouble::At(_, trouble)) => matches!(**trouble, DiagramTrouble::Include(_)),
            Load::Undrawn(trouble) => matches!(trouble, DiagramTrouble::Include(_)),
            _ => false,
        };
        self.images.values_mut().filter(waits).map(|i| i.load = Load::Waiting).count() + drawn > 0
    }

    /// The list for the menu of an image: also when the picture of the view cannot be drawn.
    pub fn picture_views(&mut self, task: u64, list: List) {
        if let Some(image) = self.task(task) {
            image.views = list;
        }
    }

    pub fn url_of(&self, id: u64) -> Option<&str> {
        self.pictures().find(|p| p.0 == id).map(|p| p.1)
    }

    pub fn url_of_task(&self, task: u64) -> Option<&str> {
        self.images.iter().find(|i| i.1.task == task).map(|i| i.0.as_str())
    }

    /// Images of these addresses are drawn again. What they show stays until then.
    pub fn redraw_pictures(&mut self, mut is_one: impl FnMut(&str) -> bool) -> bool {
        let images = self.images.iter_mut();
        let ours = images.filter(|(url, _)| picture::kind(url) == Some(picture::Kind::File(Language::Structurizr)));
        ours.filter(|(url, _)| is_one(url)).map(|(_, i)| i.outdated = true).count() > 0
    }

    /// Tests: the views in the menu of every image that has them.
    pub fn views_of_pictures(&self) -> Vec<(String, Vec<String>)> {
        let of = |(id, url, _): (u64, &str, &str)| Some((url.to_string(), self.views.get(&id)?.views()));
        self.pictures().filter_map(of).filter(|v| !v.1.is_empty()).collect()
    }

    /// Tests: takes a view from the menu of the first image that has them.
    pub fn take_view_of_picture(&self, number: usize) {
        let mut views = self.pictures().filter_map(|p| self.views.get(&p.0));
        if let Some(view) = views.find(|v| !v.views().is_empty()) {
            view.take_view(number);
        }
    }

    fn image_of(&self, id: u64) -> Option<&Loaded> {
        self.pictures().find(|p| p.0 == id).and_then(|p| self.images.get(p.1))
    }

    /// What the picture of this widget is a drawing of.
    pub fn source_of_picture(&self, id: u64) -> Option<Source> {
        self.image_of(id)?.diagram.clone()
    }

    /// The image that is a diagram and has the cursor.
    pub fn diagram_picture_at(&self, selection: &[Range16]) -> Option<u64> {
        let widgets = self.marks.iter().filter(|m| matches!(m.what, What::Widget(_))).zip(&self.ids);
        let mut diagrams = widgets.filter(|(m, _)| match &m.what {
            What::Widget(Widget::Image { url, .. }) => picture::kind(url).is_some(),
            _ => false,
        });
        diagrams.find(|(m, _)| touches(m.range, selection)).map(|d| *d.1)
    }
}

fn kind(w: &Widget) -> Kind {
    match w {
        Widget::CheckBox { .. } => Kind::CheckBox,
        Widget::Bullet(_) => Kind::Bullet,
        Widget::Rule => Kind::Rule,
        Widget::Alert(_) => Kind::Alert,
        Widget::Emoji(_) => Kind::Emoji,
        Widget::Image { url, .. } => Kind::Image(url.clone()),
        Widget::Table(_) => Kind::Table,
        Widget::Diagram { language, .. } => Kind::Diagram(*language),
    }
}

/// A cursor at the end of a table is in it.
pub fn touches(table: Range16, selection: &[Range16]) -> bool {
    selection.iter().any(|s| s.start <= table.end() && table.start <= s.end())
}

fn block(bg: ColorToken, bar: ColorToken) -> DecorationKind {
    DecorationKind::Block { bg, bar }
}

fn laid(block: DecorationKind, layout: Layout) -> DecorationKind {
    DecorationKind::Laid(Box::new(block), layout)
}

/// The weight of the name of an alert.
fn alert_title(layouts: bool) -> u32 {
    if layouts {
        ZN_STYLE_SEMIBOLD
    } else {
        ZN_STYLE_BOLD
    }
}

fn style(s: Style, scripts: bool, layouts: bool) -> DecorationKind {
    let (flags, font_scale, fg, bg) = match s {
        Style::Bold => (ZN_STYLE_BOLD, 0.0, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Italic => (ZN_STYLE_ITALIC, 0.0, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Strike => (ZN_STYLE_STRIKE, 0.0, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Highlight => (0, 0.0, ZN_COLOR_NONE, ZN_COLOR_HIGHLIGHT),
        // Without the capability only the size is left of them.
        Style::Superscript | Style::Subscript if !scripts => (0, SCRIPT, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Superscript => (ZN_STYLE_SUPERSCRIPT, 0.0, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Subscript => (ZN_STYLE_SUBSCRIPT, 0.0, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Code => (ZN_STYLE_MONO, if layouts { look::CODE } else { 0.0 }, ZN_COLOR_NONE, ZN_COLOR_CODE_BG),
        Style::Mono => (ZN_STYLE_MONO, if layouts { look::CODE } else { 0.0 }, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Link => (0, 0.0, ZN_COLOR_LINK, ZN_COLOR_NONE),
        Style::AlertTitle(a) => (alert_title(layouts), 0.0, a.color(), ZN_COLOR_NONE),
        Style::Marker => (0, 0.0, ZN_COLOR_SECONDARY, ZN_COLOR_NONE),
        Style::Quote => (0, 0.0, ZN_COLOR_SECONDARY, ZN_COLOR_NONE),
        Style::AlertInQuote => (0, 0.0, ZN_COLOR_TEXT, ZN_COLOR_NONE),
        Style::Heading(level) if !layouts => {
            (ZN_STYLE_BOLD, look::OLD_HEADINGS[look::heading(level)], ZN_COLOR_NONE, ZN_COLOR_NONE)
        }
        Style::Heading(level) => {
            let color = if level >= 6 { ZN_COLOR_SECONDARY } else { ZN_COLOR_NONE };
            (ZN_STYLE_SEMIBOLD, look::HEADINGS[look::heading(level)], color, ZN_COLOR_NONE)
        }
    };
    DecorationKind::Style { flags, font_scale, fg, bg }
}

/// The command of znotes keeps the selection, but knows fewer kinds of items than the parser (not `1. [ ]`, not one in a
/// quote) and changes nothing then. An edit works for all, but may move the selection: it is put back.
fn toggle(doc: Doc, rev: u64, range: Range16, name: &str) -> Result<()> {
    doc.run_host_command(rev, HostCommand::ToggleDone, Some(range))?;
    if doc.info()?.rev != rev {
        return Ok(());
    }
    let mark = Range16::new(range.start + 1, 1);
    let edit = Edit::new(mark, if doc.text_range(mark)? == " " { "x" } else { " " });
    let (selection, visible) = (doc.selection()?, doc.visible_range()?);
    doc.apply_edits(rev, &[edit], name)?;
    if doc.selection()? != selection {
        // A block comes back as a selection in each of its lines: a plugin cannot set a block.
        doc.set_selection(&selection.ranges)?;
    }
    if doc.visible_range()?.start != visible.start {
        doc.scroll_to(visible.start, false)?;
    }
    Ok(())
}

/// What is selected now.
pub fn selected(doc: Doc) -> Vec<Range16> {
    doc.selection().map(|s| s.ranges).unwrap_or_default()
}

/// Where znotes shows the source: at both ends of an ordinary selection, and everywhere in a block or in several ones.
pub fn cursor(doc: Doc) -> Vec<Range16> {
    let Ok(selection) = doc.selection() else { return Vec::new() };
    if selection.kind != SelectionKind::Linear {
        return selection.ranges;
    }
    let ends = selection.ranges.iter().flat_map(|r| [Range16::new(r.start, 0), Range16::new(r.end(), 0)]);
    ends.collect()
}

impl App {
    // ---- The text ------------------------------------------------------------------------------------------

    /// Formats the text as it is now, at once if that is quick.
    pub fn decorate(&mut self, key: u64) {
        let id = self.id();
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.mode == Some(Mode::Wysiwyg) && !t.big) else { return };
        let (doc, Some(look)) = (tab.doc, &mut tab.look) else { return };
        if look.rev == 0 {
            look.folder = crate::app::folder_of(doc);
        }
        if look.job != 0 {
            return; // its answer will be for an old text, and then this one is taken
        }
        let read = doc.info().and_then(|i| Ok((tab.source(i.rev)?, i.length, i.rev)));
        let (text, length, rev) = match read {
            Ok(t) => t,
            Err(e) => {
                self.host.log(LogLevel::Warn, &format!("the text cannot be read: {e}"));
                return;
            }
        };
        let Some(look) = &mut tab.look else { return };
        if length > SHORT || look.took >= QUICK || self.worker.is_slow() {
            look.job = id;
            look.parsed.1 += 1;
            self.worker.decorate(key, id, rev, text, tab.dsl.fences());
            return;
        }
        look.parsed.0 += 1;
        let start = Instant::now();
        let mut fences = tab.dsl.fences();
        let marks = AssertUnwindSafe(|| decorate::decorations_with(&text, &mut fences));
        let marks = std::panic::catch_unwind(marks).ok();
        look.took = start.elapsed();
        let blocks = AssertUnwindSafe(|| view_blocks(&text, &mut fences));
        let blocks = std::panic::catch_unwind(blocks).unwrap_or_default();
        self.fences_found(key, rev, fences);
        self.take_marks(key, rev, marks, &blocks);
    }

    /// The same text again: it is read in another way now.
    pub fn decorate_again(&mut self, key: u64) {
        if let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) {
            // The answer that is on its way does not know.
            look.job = 0;
        }
        self.decorate(key);
    }

    /// The worker has parsed a text.
    pub fn decorated(
        &mut self,
        key: u64,
        job: u64,
        rev: u64,
        marks: Option<Vec<decorate::Decoration>>,
        blocks: &[String],
        took: Duration,
    ) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let Some(look) = tab.look.as_mut().filter(|l| l.job == job) else { return };
        look.job = 0;
        look.took = took;
        if tab.doc.info().is_ok_and(|i| i.rev == rev) {
            self.take_marks(key, rev, marks, blocks);
        } else {
            self.decorate(key);
        }
    }

    /// `None`: the parser panicked. The source is shown then.
    fn take_marks(&mut self, key: u64, rev: u64, marks: Option<Vec<decorate::Decoration>>, blocks: &[String]) {
        if marks.is_none() {
            self.host.log(LogLevel::Error, "the text cannot be formatted: the parser panicked");
        }
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let doc = tab.doc;
        if let Some(look) = &mut tab.look {
            // Before the diagrams ask for their views.
            tab.views.sync(blocks);
            let tasks = look.take(rev, marks.unwrap_or_default(), &selected(doc));
            self.diagrams.forget_places(key, IN_TEXT, |holder| look.has_holder(holder));
            self.forget_tasks(tasks);
            let host = self.host;
            if let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()).filter(|l| l.has_diagrams()) {
                look.open_diagrams(host, &cursor(doc));
            }
            self.send_layer(key);
            self.want_images(key);
        }
    }

    pub fn send_layer(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let (doc, Some(look)) = (tab.doc, &mut tab.look) else { return };
        look.note_questions(self.host);
        match doc.set_decorations(look.rev, LAYER, &look.layer()) {
            // A newer text is on its way.
            Ok(()) | Err(Error::STALE_REV) => {}
            Err(e) => self.host.log(LogLevel::Warn, &format!("the text is not formatted: {e}")),
        }
        look.show(self.host);
    }

    /// The cursor may have left a table that is shown as the source.
    pub fn look_at_tables(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let doc = tab.doc;
        if tab.look.as_mut().is_some_and(|l| !l.sources.is_empty() && l.left(&selected(doc))) {
            self.send_layer(key);
        }
    }

    /// "Show Table Source", until the cursor leaves the table.
    pub fn show_table_source(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let doc = tab.doc;
        if tab.look.as_mut().is_some_and(|l| l.open_table(&selected(doc))) {
            self.send_layer(key);
        }
    }

    /// The tab goes to another mode.
    pub fn undecorate(&mut self, key: u64) {
        self.forget_images(key);
        self.diagrams.forget_places(key, IN_TEXT, |_| false);
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.look.is_some()) else { return };
        tab.look = None;
        tab.views.close_text();
        tab.forget_source();
        if let Err(e) = tab.doc.clear_decorations(LAYER) {
            self.host.log(LogLevel::Warn, &format!("the text stays formatted: {e}"));
        }
        self.next_images();
    }

    /// A click on a check box changes one character: the selection and the scroll position stay. `action`: for a table.
    pub fn widget_used(&mut self, doc: Doc, id: u64, action: f64) {
        let Some(look) = self.tabs.get(&doc.handle()).and_then(|t| t.look.as_ref()) else { return };
        let range = match look.identity.find(id) {
            Some((range, Kind::CheckBox)) => range,
            Some((_, Kind::Table)) => return self.table_used(doc, action),
            _ => return,
        };
        // The answer to every change is a new layer, so an older one means that the text has changed again.
        match toggle(doc, look.rev, range, &strings::CHECK.get(self.host)) {
            Ok(()) | Err(Error::STALE_REV) => {}
            Err(e) => self.host.log(LogLevel::Warn, &format!("the check box does not change: {e}")),
        }
    }

    // ---- Images --------------------------------------------------------------------------------------------

    /// All images of a tab. `next_images` has to follow: others may have been waiting for their places.
    pub fn forget_images(&mut self, key: u64) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let tasks = look.images.drain().map(|i| i.1.task).filter(|t| *t != 0).collect();
        self.forget_tasks(tasks);
    }

    fn forget_tasks(&mut self, tasks: Vec<u64>) {
        for task in tasks {
            self.downloads.forget(task);
            self.decoder.forget(task);
            if let Some((key, holder)) = self.pictures.forget(task) {
                self.diagrams.forget_places(key, IN_PICTURE, |h| h != holder);
            }
        }
    }

    /// An image or a diagram came on the screen for the first time.
    pub fn make_view(&mut self, doc: Doc, id: u64) -> Option<WidgetView> {
        let key = doc.handle();
        let host = self.host;
        let look = self.tabs.get_mut(&key)?.look.as_mut()?;
        if look.drawn().any(|d| d.0 == id) {
            return self.make_diagram(key, id);
        }
        look.pictures().find(|p| p.0 == id)?;
        let load = Rc::new(move |allows| {
            crate::app::later(host, move |a| a.picture_button(key, allows));
        });
        let act = Rc::new(move |act| {
            crate::app::later(host, move |a| a.picture_act(key, id, act));
        });
        let chosen = Rc::new(move |view| {
            crate::app::later(host, move |a| a.picture_view(key, id, view));
        });
        let moved = Rc::new(move || {
            crate::app::later(host, App::next_images);
        });
        let view = ImageView::new(host, load, act, chosen, moved)?;
        let given = view.view();
        look.views.insert(id, view);
        self.want_images(key);
        Some(given.into())
    }

    pub fn drop_view(&mut self, view: *const c_void) {
        for (key, tab) in &mut self.tabs {
            let Some(look) = &mut tab.look else { continue };
            look.views.retain(|_, v| !v.is(view));
            let count = look.diagrams.len();
            look.diagrams.retain(|_, d| !d.view.is(view));
            if look.diagrams.len() < count {
                self.diagrams.forget_places(*key, IN_TEXT, |holder| look.has_holder(holder));
            }
        }
    }

    /// Finds out what images are, now that they have views.
    fn want_images(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let web = tab.web_images;
        let Some(look) = &mut tab.look else { return };
        let missing: HashSet<String> = look
            .pictures()
            .filter(|(id, url, _)| look.views.contains_key(id) && !look.images.contains_key(*url))
            .map(|p| p.1.to_string())
            .collect();
        for url in missing {
            let of = address(&url);
            // plantuml.com is never asked: the text is in the address.
            let drawn_here = picture::kind(&url) == Some(picture::Kind::Encoded);
            let of = if drawn_here { Address::Local } else { of };
            let load = match of {
                _ if drawn_here => Load::Waiting,
                Address::Web if !web => Load::Blocked,
                Address::Local if look.folder.is_none() && !url.trim().starts_with('/') => Load::NoFolder,
                Address::Web | Address::Local => Load::Waiting,
                Address::Other => Load::Failed,
            };
            look.images.insert(url, Loaded::new(load, of == Address::Web));
        }
        look.show(self.host);
        self.next_images();
    }

    /// Images and diagrams that are not on the screen take only so much memory.
    fn unload_images(&mut self) {
        self.ids += 1;
        let now = self.ids;
        let looks = self.tabs.values_mut().filter_map(|t| t.look.as_mut());
        let mut bytes: usize = looks.map(|l| l.note_seen(now) + l.note_diagrams(now)).sum();
        if bytes <= self.hidden_room {
            return;
        }
        let looks = self.tabs.iter().filter_map(|(key, t)| Some((*key, t.look.as_ref()?)));
        let mut hidden: Vec<(u64, u64, Hidden, usize)> = looks
            .flat_map(|(key, l)| {
                let images = l.hidden(now).map(|(seen, url, bytes)| (seen, Hidden::Image(url.to_string()), bytes));
                let diagrams = l.hidden_diagrams(now).map(|(seen, id, bytes)| (seen, Hidden::Diagram(id), bytes));
                images.chain(diagrams).map(move |(seen, what, bytes)| (seen, key, what, bytes))
            })
            .collect();
        hidden.sort_unstable();
        let mut changed = HashSet::new();
        for (_, key, what, size) in hidden {
            if bytes <= self.hidden_room {
                break;
            }
            if let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) {
                bytes -= size;
                match what {
                    Hidden::Image(url) => {
                        look.unload(&url);
                        changed.insert(key);
                    }
                    Hidden::Diagram(id) => look.unload_diagram(id),
                }
            }
        }
        for key in changed {
            if let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) {
                look.show(self.host);
            }
        }
    }

    /// Lets go what has left the screen and starts to load what is on it, as much as may be loaded at once. A file is
    /// read only now: those that wait take no memory.
    pub fn next_images(&mut self) {
        self.unload_images();
        let mut free = [LOCAL_AT_ONCE, WEB_AT_ONCE];
        for (url, i) in self.tabs.values().filter_map(|t| t.look.as_ref()).flat_map(|l| l.images.iter()) {
            // A diagram is drawn by the processes of its own, which have their queue.
            if i.task != 0 && picture::kind(url).is_none() {
                let free = &mut free[usize::from(i.web)];
                *free = free.saturating_sub(1);
            }
        }
        let (mut moved, mut drawn) = (Vec::new(), Vec::new());
        for (key, tab) in &mut self.tabs {
            let Some(look) = &mut tab.look else { continue };
            if look.wanted().is_empty() {
                continue;
            }
            if look.measure() {
                moved.push(*key);
            }
            for url in look.wanted() {
                let Some(image) = look.images.get_mut(&url) else { continue };
                if picture::kind(&url).is_some() {
                    self.ids += 1;
                    (image.task, image.place, image.outdated) = (self.ids, look.area.pixels(), false);
                    drawn.push((*key, image.task, url));
                    continue;
                }
                let free = &mut free[usize::from(image.web)];
                if *free == 0 {
                    continue;
                }
                self.ids += 1;
                (image.task, image.place) = (self.ids, look.area.pixels());
                match &image.data {
                    Some(data) => self.decoder.decode(*key, image.task, data.clone(), image.place),
                    None if !image.web => {
                        self.files.read(*key, image.task, url.trim().to_string(), look.folder.clone());
                    }
                    None => self.downloads.load(*key, image.task, &url),
                }
                *free -= 1;
            }
        }
        for key in moved {
            self.send_layer(key);
        }
        for (key, task, url) in drawn {
            self.read_picture(key, task, &url);
        }
        self.next_diagrams();
    }

    /// `web`: only those that were waiting for the permission. Otherwise all: the files may have changed.
    pub fn reload_images(&mut self, key: u64, web: bool) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let folder = crate::app::folder_of(tab.doc);
        let Some(look) = &mut tab.look else { return };
        look.folder = folder;
        if web {
            look.images.retain(|_, i| !matches!(i.load, Load::Blocked));
        } else {
            self.forget_images(key);
        }
        self.want_images(key);
        self.send_layer(key);
    }

    /// "Save As" may have moved the document to another folder.
    pub fn folder_changed(&mut self, key: u64) {
        let Some(tab) = self.tabs.get(&key) else { return };
        if tab.look.as_ref().is_some_and(|l| l.folder != crate::app::folder_of(tab.doc)) {
            self.reload_images(key, false);
        }
    }

    pub fn downloaded(&mut self, task: u64, data: Option<Bytes>) {
        if let Some(key) = self.downloads.finished(task) {
            self.image_came(key, task, data);
        }
    }

    /// The file of an image has been read.
    pub fn image_came(&mut self, key: u64, task: u64, data: Option<Bytes>) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        if look.measure() {
            self.send_layer(key);
        }
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let place = look.area.pixels();
        let Some(image) = look.task(task) else { return };
        if let Some(data) = data {
            let data = Arc::new(data);
            image.data = image.web.then(|| data.clone());
            image.place = place;
            self.decoder.decode(key, task, data, place);
            return;
        }
        image.task = 0;
        // The one for a smaller window stays: its file is gone.
        if !matches!(image.load, Load::Ready(_)) {
            image.load = Load::Failed;
        }
        look.show(self.host);
        self.next_images();
    }

    /// The process that decoded an image is gone.
    pub fn image_decoded(&mut self, task: u64, picture: std::result::Result<Picture, Trouble>) {
        if let Err(Trouble::NoProcess(why)) = &picture {
            if !std::mem::replace(&mut self.told, true) {
                self.host.log(LogLevel::Error, &format!("images cannot be decoded: {why}"));
            }
        }
        let Some(key) = self.decoder.finished(task) else { return };
        let looks = self.tabs.values().filter_map(|t| t.look.as_ref());
        // Without those on their way: they are asked when they come.
        let ready = looks.flat_map(|l| l.images.values()).filter(|i| i.task == 0 || i.task == task);
        let kept: usize = ready.filter_map(|i| i.data.as_ref()).map(|d| d.len()).sum();
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let Some(image) = look.task(task) else { return };
        image.task = 0;
        match picture {
            Ok(p) => {
                if kept > KEPT_FILES {
                    image.data = None;
                }
                image.load = Load::Ready(p);
            }
            // The one for a smaller window stays.
            Err(_) if matches!(image.load, Load::Ready(_)) => {}
            Err(_) => (image.load, image.data) = (Load::Failed, None),
        }
        self.send_layer(key);
        self.next_images(); // also this one again: the window may have become larger meanwhile
    }

    /// The window may have got another size.
    pub fn fit_images(&mut self, key: u64) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        if look.measure() {
            self.send_layer(key);
            self.next_images();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::alert::Alert;
    use crate::diagram_load::Spot;

    fn look(text: &str) -> Look {
        let mut look = Look::new(13.0, true, true, Some(Alert::ALL.map(|a| a.label().en.into())));
        look.take(1, decorate::decorations(text), &[]);
        look
    }

    /// Without the mark of a wide block.
    fn plain(kind: &DecorationKind) -> &DecorationKind {
        match kind {
            DecorationKind::Wide(kind) => kind,
            kind => kind,
        }
    }

    /// An older znotes does not know the flags: there the text is only smaller.
    #[test]
    fn scripts_with_and_without_the_capability() {
        let mut look = look("x^2^ H~2~O");
        let styles = |look: &Look| -> Vec<(u32, f32)> {
            let of = |d: &Decoration| match d.kind {
                DecorationKind::Style { flags, font_scale, .. } => Some((flags, font_scale)),
                _ => None,
            };
            look.layer().iter().filter_map(of).collect()
        };
        assert_eq!(styles(&look), [(ZN_STYLE_SUPERSCRIPT, 0.0), (ZN_STYLE_SUBSCRIPT, 0.0)]);
        look.scripts = false;
        assert_eq!(styles(&look), [(0, SCRIPT); 2]);
    }

    /// An older znotes gets the same layer as before: no room of blocks and lines, and the old sizes.
    #[test]
    fn layouts_with_and_without_the_capability() {
        let text = "# a\n###### b\n> c\n>\n> > [!TIP]\n> > d\n\n```\ne\n```\n\n---\n";
        let old = look(text);
        let new = look(text).with_layouts(true, true);
        let laid = |l: &Look| -> Vec<Layout> {
            let of = |d: Decoration| match plain(&d.kind) {
                DecorationKind::Laid(_, layout) => Some(*layout),
                _ => None,
            };
            l.layer().into_iter().filter_map(of).collect()
        };
        let styles = |l: &Look| -> Vec<(u32, f32, ColorToken)> {
            let of = |d: Decoration| match d.kind {
                DecorationKind::Style { flags, font_scale, fg, .. } => Some((flags, font_scale, fg)),
                _ => None,
            };
            l.layer().into_iter().filter_map(of).collect()
        };
        assert_eq!(laid(&old), []);
        let none = ZN_COLOR_NONE;
        assert_eq!(styles(&old), [(ZN_STYLE_BOLD, 1.7, none), (ZN_STYLE_BOLD, 1.0, none), (ZN_STYLE_MONO, 0.0, none)]);
        let want = [
            (ZN_STYLE_SEMIBOLD, 2.0, none),
            (ZN_STYLE_SEMIBOLD, 0.85, ZN_COLOR_SECONDARY),
            (0, 0.0, ZN_COLOR_SECONDARY),
            (0, 0.0, ZN_COLOR_TEXT),
            (ZN_STYLE_MONO, 0.92, none),
        ];
        assert_eq!(styles(&new), want);
        let laid = laid(&new);
        assert_eq!(laid.iter().filter(|l| l.pad_x == look::QUOTE_PAD).count(), 2);
        assert_eq!(laid.iter().filter(|l| **l == look::code()).count(), 1);
        assert_eq!(laid.iter().filter(|l| l.rule != none).count(), 1, "only under the first heading");
        assert_eq!(laid.iter().filter(|l| l.empty_height == look::GAP).count(), 3);
        // The rest is the same.
        let count =
            |l: &Look| l.layer().iter().filter(|d| matches!(plain(&d.kind), DecorationKind::Hide { .. })).count();
        assert_eq!(count(&old), count(&new));
    }

    /// An older znotes gets a quote with its source.
    #[test]
    fn alerts_with_and_without_the_capabilities() {
        let text = "> [!TIP]\n> a\n\n> [!warning] b\n\n---";
        let mut look = look(text);
        let label = |text: &'static str, a: Alert| DecorationKind::Widget {
            widget: WidgetKind::Text { text: text.into(), flags: ZN_STYLE_BOLD, fg: a.color() },
            reveal: Reveal::OnCaretLine,
            width: 0.0,
            height: 0.0,
        };
        let hide = DecorationKind::Hide { reveal: Reveal::OnCaretLine };
        let rule =
            DecorationKind::Widget { widget: WidgetKind::Rule, reveal: Reveal::OnCaretLine, width: 0.0, height: 0.0 };
        let title =
            DecorationKind::Style { flags: ZN_STYLE_BOLD, font_scale: 0.0, fg: ZN_COLOR_WARNING, bg: ZN_COLOR_NONE };
        let kinds = |look: &Look| look.layer().into_iter().map(|d| (d.id, d.kind)).collect::<Vec<_>>();
        let want = [
            (0, block(ZN_COLOR_NONE, ZN_COLOR_SUCCESS)),
            (0, hide.clone()),
            (1, label("Tip", Alert::Tip)),
            (0, hide.clone()),
            (0, block(ZN_COLOR_NONE, ZN_COLOR_WARNING)),
            (0, hide.clone()),
            (0, hide.clone()),
            (0, title),
            (2, rule.clone()),
        ];
        assert_eq!(kinds(&look), want);
        // The weight of the page.
        look.layouts = true;
        let of_name = |d: Decoration| match d.kind {
            DecorationKind::Widget { widget: WidgetKind::Text { flags, .. }, .. } => Some(flags),
            DecorationKind::Style { flags, fg: ZN_COLOR_WARNING, .. } => Some(flags),
            _ => None,
        };
        let names: Vec<u32> = look.layer().into_iter().filter_map(of_name).collect();
        assert_eq!(names, [ZN_STYLE_SEMIBOLD; 2]);
        look.layouts = false;
        look.alerts = None;
        let quote = block(ZN_COLOR_NONE, ZN_COLOR_QUOTE_BAR);
        let want = [(0, quote.clone()), (0, hide.clone()), (0, hide.clone()), (0, quote), (0, hide.clone()), (2, rule)];
        assert_eq!(kinds(&look), want);
        for (i, a) in Alert::ALL.into_iter().enumerate() {
            assert_eq!(a as usize, i, "the labels are taken by it");
        }
    }

    /// Code in a line is as small as in a block; an older znotes gets it in the size of the text.
    #[test]
    fn code_in_a_line() {
        let scale = |l: Look| {
            let of = |d: Decoration| match d.kind {
                DecorationKind::Style { font_scale, bg: ZN_COLOR_CODE_BG, .. } => Some(font_scale),
                _ => None,
            };
            l.layer().into_iter().find_map(of)
        };
        assert_eq!(scale(look("a `b`")), Some(0.0));
        assert_eq!(scale(look("a `b`").with_layouts(true, true)), Some(look::CODE));
    }

    /// An older znotes gets the same block in one color.
    #[test]
    fn code_with_a_language() {
        let text = "```js\na\n```\n\n```\nb\n```";
        let styles = |l: Look| -> Vec<DecorationKind> {
            let is_text = |k: &DecorationKind| matches!(k, DecorationKind::Style { .. } | DecorationKind::Syntax(..));
            l.layer().into_iter().map(|d| d.kind).filter(is_text).collect()
        };
        let mono = style(Style::Mono, true, true);
        assert_eq!(styles(look(text).with_layouts(true, true)), [mono.clone(), mono.clone()]);
        let code = Syntax { code: Range16::new(6, 1), language: "js".into() };
        let colored = DecorationKind::Syntax(Box::new(mono.clone()), code);
        assert_eq!(styles(look(text).with_layouts(true, true).with_syntax(true)), [colored, mono]);
    }

    /// FR-W4: headings of six levels differ, and every construction has its look.
    #[test]
    fn a_layer_has_all_constructions() {
        let text = "# a\n\n**b** *c* ~~d~~ `e` [f](g)\n\n> q\n\n```\nh\n```\n\n- [x] i\n\n---\n\n![j](k)\n";
        let layer = look(text).layer();
        let styles: Vec<u32> = layer
            .iter()
            .filter_map(|d| match *plain(&d.kind) {
                DecorationKind::Style { flags, .. } => Some(flags),
                _ => None,
            })
            .collect();
        assert_eq!(
            styles,
            [ZN_STYLE_BOLD, ZN_STYLE_BOLD, ZN_STYLE_ITALIC, ZN_STYLE_STRIKE, ZN_STYLE_MONO, 0, ZN_STYLE_MONO]
        );
        let widgets: Vec<(u64, WidgetKind, f32)> = layer
            .iter()
            .filter_map(|d| match *plain(&d.kind) {
                DecorationKind::Widget { ref widget, reveal, height, .. } => {
                    assert_eq!(reveal, Reveal::OnCaretLine);
                    Some((d.id, widget.clone(), height))
                }
                _ => None,
            })
            .collect();
        let want = [
            (1, WidgetKind::Checkbox { checked: true }, 0.0),
            (2, WidgetKind::Rule, 0.0),
            (3, WidgetKind::Custom, FRAME),
        ];
        assert_eq!(widgets, want);
        let blocks = layer.iter().filter(|d| matches!(plain(&d.kind), DecorationKind::Block { .. })).count();
        assert_eq!(blocks, 2);
        // The code and the image.
        assert_eq!(layer.iter().filter(|d| matches!(d.kind, DecorationKind::Wide(_))).count(), 2);
        // The whole block of code shows its fences together.
        let inside =
            layer.iter().filter(|d| matches!(plain(&d.kind), DecorationKind::Hide { reveal: Reveal::Inside(_) }));
        assert_eq!(inside.count(), 2);
        assert!(look::OLD_HEADINGS.windows(2).all(|w| w[0] > w[1]));
    }

    /// Diagrams in lists and quotes have less place, and not the wide one. A block that gets into a quote has it, too.
    #[test]
    fn diagrams_have_the_place_of_their_text() {
        let area = Area { width: 900.0, column: 500.0, height: 300.0, scale: 2.0, scroller: 0.0 };
        let block = "```mermaid\na\n```\n";
        let quoted = block.lines().map(|l| format!("> {l}\n")).collect::<String>();
        let inside = block.lines().map(|l| format!("> > {l}\n")).collect::<String>();
        let item = format!("- x\n\n  {}", block.trim_end().replace('\n', "\n  "));
        let text = format!("{block}\n{quoted}\n{inside}\n{item}\n");
        let mut look = Look::new(10.0, true, true, None).with_layouts(true, true);
        look.area = area;
        look.take(1, decorate::decorations(&text), &[]);
        let widths = |l: &Look| -> Vec<(f64, f64)> {
            l.drawn().map(|d| l.area_of(d.0)).map(|a| (a.width.round(), a.column.round())).collect()
        };
        assert_eq!(widths(&look), [(900.0, 500.0), (477.0, 477.0), (454.0, 454.0), (482.0, 482.0)]);
        look.font = 20.0;
        look.fit_diagrams();
        assert_eq!(widths(&look)[1], (457.0, 457.0));
        look.take(2, decorate::decorations(&quoted), &[]);
        assert_eq!(widths(&look), [(457.0, 457.0)]);
        look.take(3, decorate::decorations(block), &[]);
        assert_eq!(widths(&look), [(900.0, 500.0)]);
    }

    #[test]
    fn widgets_keep_their_numbers_while_the_text_changes() {
        let mut look = look("- [ ] a\n\n![x](y)\n");
        assert_eq!(look.ids, [1, 2]);
        look.edited(2, Range16::new(0, 0), 5);
        look.take(2, decorate::decorations("abc\n\n- [ ] a\n\n![x](y)\n"), &[]);
        assert_eq!(look.ids, [1, 2]);
        look.edited(2, Range16::new(0, 0), 5);
        assert_eq!(look.identity.find(1).unwrap().0.start, 7, "the event of an edit that is already in the text");
    }

    /// A diagram keeps its number while its text changes. Before it has been on the screen it takes as much as its code.
    #[test]
    fn a_diagram_in_the_layer() {
        let text = |code: &str| format!("```mermaid\n{code}\n```\n");
        let mut look = look(&text("a\nb"));
        let widget = |l: &Look| {
            let d = l.layer().swap_remove(0);
            let DecorationKind::Wide(kind) = d.kind else { panic!("{d:?}") };
            let DecorationKind::Widget { widget: WidgetKind::Custom, reveal, width, height } = *kind else { panic!() };
            assert_eq!(reveal, Reveal::Inside(d.range));
            (d.id, width, height)
        };
        assert_eq!(widget(&look), (1, 600.0, 32.0));
        look.edited(2, Range16::new(12, 0), 2);
        look.take(2, decorate::decorations(&text("a\nb\nc")), &[]);
        assert_eq!(widget(&look), (1, 600.0, 48.0));
        look.take(3, decorate::decorations(&text("a").replace("mermaid", "puml")), &[]);
        assert_eq!(widget(&look).0, 2, "another language is another diagram");
    }

    /// `true` for every table that is a grid.
    fn grids(l: &Look) -> Vec<bool> {
        let shown = l.layer();
        let id = |m: &decorate::Decoration| match &m.what {
            What::Widget(Widget::Table(_)) => Some(shown.iter().any(|d| {
                d.range == m.range
                    && matches!(plain(&d.kind), DecorationKind::Widget { widget: WidgetKind::Table(_), .. })
            })),
            _ => None,
        };
        l.marks.iter().filter_map(id).collect()
    }

    /// Item 8 of the plan: a grid or the source.
    #[test]
    fn a_grid_or_the_source() {
        const TABLE: &str = "|**a**|\n|-|\n|1|\n";
        let cursor = |at| [Range16::new(at, 0)];
        let edited = |l: &mut Look, rev, range, length, text: &str, at| {
            l.edited(rev, range, length);
            l.take(rev, decorate::decorations(text), &cursor(at));
        };
        // An opened file, wherever the cursor is.
        let mut l = Look::new(13.0, true, true, None);
        l.take(1, decorate::decorations(TABLE), &cursor(2));
        assert_eq!(grids(&l), [true]);

        // A pasted table, before and after another one.
        let two = format!("{TABLE}\n{TABLE}");
        let length = utf16_len(TABLE);
        edited(&mut l, 2, Range16::new(length, 0), length + 1, &two, length + 3);
        assert_eq!(grids(&l), [true, true]);

        // One more row, typed or not, does not change anything.
        edited(&mut l, 3, Range16::new(0, 0), 0, &two.replacen("|1|", "|1|\n|2|", 1), 15);
        assert_eq!(grids(&l), [true, true]);

        // The delimiter row becomes right: the source until the cursor leaves it. Nothing is hidden in it.
        let mut l = Look::new(13.0, true, true, None);
        l.take(1, decorate::decorations("|**a**|\n|*|\n|1|\n"), &cursor(10));
        assert_eq!(grids(&l), [] as [bool; 0]);
        edited(&mut l, 2, Range16::new(9, 1), 1, TABLE, 10);
        assert_eq!(grids(&l), [false]);
        assert!(!l.layer().iter().any(|d| matches!(plain(&d.kind), DecorationKind::Hide { .. })));
        assert!(!l.left(&cursor(15)), "the end of the table");
        assert!(l.left(&cursor(16)) && !l.left(&cursor(16)));
        assert_eq!(grids(&l), [true]);

        // The cursor is somewhere else.
        let mut l = Look::new(13.0, true, true, None);
        l.take(1, decorate::decorations("```\n|a|\n|-|\n"), &cursor(1));
        edited(&mut l, 2, Range16::new(0, 4), 0, "\n|a|\n|-|\n", 0);
        assert_eq!(grids(&l), [true]);

        // The command opens only its own table, also after an edit in it.
        let mut l = Look::new(13.0, true, true, None);
        l.take(1, decorate::decorations(&two), &cursor(2));
        assert!(
            l.open_table(&cursor(length + 3)) && !l.open_table(&cursor(length + 3)) && !l.open_table(&cursor(length))
        );
        assert_eq!(grids(&l), [true, false]);
        edited(&mut l, 2, Range16::new(length + 2, 0), 1, &format!("{TABLE}\n|x{}", &TABLE[1..]), length + 3);
        assert_eq!(grids(&l), [true, false]);
        assert!(l.left(&cursor(0)));
        assert_eq!(grids(&l), [true, true]);
    }

    /// znotes that cannot put marks to the left of the text gets the source of them, and the other widgets keep their numbers.
    #[test]
    fn marks_with_and_without_the_capability() {
        let text = "- a\n- [ ] b\n\nc\n: d\n\n---\n";
        let widgets = |l: &Look| -> Vec<(u64, String)> {
            let of = |d: &Decoration| match plain(&d.kind) {
                DecorationKind::Widget { widget: WidgetKind::Text { text, .. }, .. } => Some((d.id, text.to_string())),
                DecorationKind::Widget { widget: WidgetKind::Checkbox { .. }, .. } => Some((d.id, "☐".into())),
                DecorationKind::Widget { widget: WidgetKind::Rule, .. } => Some((d.id, "―".into())),
                _ => None,
            };
            l.layer().iter().filter_map(of).collect()
        };
        let hides = |l: &Look| -> Vec<Range16> {
            let of = |d: &Decoration| matches!(d.kind, DecorationKind::Hide { .. }).then_some(d.range);
            l.layer().iter().filter_map(of).collect()
        };
        let hung = |l: &Look| -> Vec<(f32, u32)> {
            let of = |d: &Decoration| match plain(&d.kind) {
                DecorationKind::Laid(_, l) if l.hang > 0 || l.indent > 0.0 => Some((l.indent, l.hang)),
                _ => None,
            };
            l.layer().iter().filter_map(of).collect()
        };
        let new = look(text).with_layouts(true, true);
        assert_eq!(widgets(&new), [(1, "•".into()), (2, "☐".into()), (3, "―".to_string())]);
        assert_eq!(hides(&new), [Range16::new(4, 2), Range16::new(15, 2)]);
        assert_eq!(hung(&new), [(1.8, 2), (1.8, 6), (1.8, 2)]);
        for old in [look(text).with_layouts(true, false), look(text)] {
            assert_eq!(widgets(&old), [(2, "☐".into()), (3, "―".to_string())]);
            assert_eq!((hides(&old), hung(&old)), (vec![], vec![]));
        }
    }

    /// Emoji are numbered apart from tables and other objects, which may be around them.
    #[test]
    fn emoji_are_texts() {
        let text = ":cat:\n\n|:tent:|\n|-|\n";
        let shown = |l: &Look| {
            let of = |d: &Decoration| match plain(&d.kind) {
                DecorationKind::Widget { widget: WidgetKind::Text { text, .. }, .. } => Some((d.id, text.to_string())),
                DecorationKind::Widget { widget: WidgetKind::Table(_), .. } => Some((d.id, "table".into())),
                _ => None,
            };
            l.layer().iter().filter_map(of).collect::<Vec<_>>()
        };
        let all = |ids: [u64; 3]| [(ids[0], "🐱".into()), (ids[1], "table".into()), (ids[2], "⛺".to_string())];
        let mut l = Look::new(13.0, true, true, None);
        l.take(1, decorate::decorations(text), &[]);
        assert_eq!(shown(&l), all([EMOJI | 1, 1, EMOJI | 2]));
        // A text above: the same objects.
        l.edited(2, Range16::new(0, 0), 2);
        l.take(2, decorate::decorations(&format!("a\n{text}")), &[]);
        assert_eq!(shown(&l), all([EMOJI | 1, 1, EMOJI | 2]));
        // The source of a table has its emoji as they are written.
        assert!(l.open_table(&[Range16::new(12, 0)]));
        assert_eq!(shown(&l), [(EMOJI | 1, "🐱".to_string())]);

        // znotes cannot show a text in place of the source.
        let mut l = Look::new(13.0, true, false, None);
        l.take(1, decorate::decorations(text), &[]);
        assert_eq!(shown(&l), [(1, "table".to_string())]);
    }

    /// An unloaded image leaves its place as it was, and is wanted again.
    #[test]
    fn an_unloaded_image_keeps_its_place() {
        let mut l = look("![x](a)\n\n![x](b)\n\n![x](c)\n");
        for (url, seen) in [("a", 2), ("b", 1), ("c", 3)] {
            let picture = Picture {
                image: objc2_app_kit::NSImage::new(),
                size: (1200.0, 300.0),
                pixels: (1200, 300),
                whole: true,
            };
            let image = Loaded { seen, ..Loaded::new(Load::Ready(picture), false) };
            assert!(!image.is_wanted(l.area));
            l.images.insert(url.into(), image);
        }
        let mut hidden: Vec<_> = l.hidden(3).collect();
        hidden.sort_unstable();
        assert_eq!(hidden, [(1, "b", 2_880_000), (2, "a", 2_880_000)], "the one seen first goes first");
        let before = l.layer();
        l.unload("b");
        assert_eq!(l.layer(), before);
        assert_eq!(l.size("b", true, 0.0), (600.0, 150.0));
        assert!(l.images["b"].is_wanted(l.area) && !l.images["a"].is_wanted(l.area));
        assert_eq!(l.hidden(3).count(), 1);
    }

    /// The height of a frame that asks for files, folders or addresses, before its text is measured.
    #[test]
    fn a_question_has_a_height_at_once() {
        let mut l = look("![x](a)\n");
        let folders = |all: &[&str]| all.iter().map(PathBuf::from).collect();
        let files = Needs { files: folders(&["/f"]), ..Needs::default() };
        let one = Needs { folders: folders(&["/a"]), ..Needs::default() };
        let both = Needs { files: folders(&["/f"]), folders: folders(&["/a", "/b"]), ..Needs::default() };
        for (needs, lines) in [(files, 1.0), (one, 1.0), (both, 3.0)] {
            let load = Load::Undrawn(DiagramTrouble::Include(Problem::Needs(Box::new(needs))));
            l.images.insert("a".into(), Loaded::new(load, false));
            assert_eq!(l.size("a", true, 0.0).1, FRAME + 16.0 * lines);
        }
    }

    /// After a permission all images are drawn again that could not include something, wherever that was said to be.
    #[test]
    fn images_that_include_something_are_tried_again() {
        let include = || DiagramTrouble::Include(Problem::NotLoaded("https://a.b/x".into()));
        let at = |trouble| DiagramTrouble::At(Spot { line: 2, file: None }, Box::new(trouble));
        for (trouble, want) in [
            (include(), true),
            (at(include()), true),
            (at(DiagramTrouble::NotStructurizr), false),
            (DiagramTrouble::NotStructurizr, false),
        ] {
            let mut l = look("![x](a)\n");
            l.images.insert("a".into(), Loaded::new(Load::Undrawn(trouble), false));
            assert_eq!(l.retry_pictures(), want);
            assert_eq!(l.images["a"].is_wanted(l.area), want);
        }
    }

    #[test]
    fn images_with_files_are_drawn_again_after_a_permission() {
        for includes in [None, Some(Default::default())] {
            let mut l = look("![x](a.dsl)\n");
            let want = includes.is_some();
            let mut image = Loaded::new(Load::Failed, false);
            let text = "workspace {}".into();
            image.diagram =
                Some(Source { language: Language::Structurizr, dark: false, text, includes, view: None, key: None });
            l.images.insert("a.dsl".into(), image);
            assert_eq!((l.retry_pictures(), l.images["a.dsl"].outdated), (want, want));
        }
    }

    #[test]
    fn only_images_of_the_text_are_kept() {
        let mut l = look("![x](a)\n\n![x](b)\n\n![y](a)\n");
        assert_eq!(l.pictures().map(|p| p.1).collect::<Vec<_>>(), ["a", "b", "a"]);
        for url in ["a", "b"] {
            l.images.insert(url.into(), Loaded::new(Load::Failed, false));
        }
        l.take(2, decorate::decorations("![x](b)\n"), &[]);
        assert_eq!(l.images.keys().collect::<Vec<_>>(), ["b"]);
    }
}
