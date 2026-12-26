//! The formatted text of a tab in the WYSIWYG mode: parsing after every change, the layer of decorations, and images.
//!
//! znotes draws the layer and shows the source of the cursor's line by itself. While a new text is being parsed it moves
//! the old layer along with the text, so nothing blinks.

use crate::app::App;
use crate::decorate::{self, Block, Style, What, Widget};
use crate::identity::{Identity, Kind};
use crate::image_load::{address, Address, Picture};
use crate::image_view::{Area, ImageView, Shown, FRAME};
use crate::modes::Mode;
use crate::strings;
use std::collections::{HashMap, HashSet};
use std::ffi::c_void;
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
const SOME_AREA: Area = Area { width: 600.0, height: 400.0, scale: 2.0 };
/// Every level of headings has its size.
const HEADINGS: [f32; 6] = [1.7, 1.45, 1.3, 1.2, 1.1, 1.0];

/// State of an image, common for all its places in the document.
enum Load {
    Waiting,
    /// From the web, and the reader has not allowed that.
    Blocked,
    /// A relative path in a tab without a file.
    NoFolder,
    Failed,
    Ready(Picture),
}

struct Loaded {
    load: Load,
    /// Of its reading, download or decoding.
    task: u64,
    /// The file: a wider window needs more pixels.
    data: Option<Arc<Vec<u8>>>,
    /// Width it was decoded for.
    pixels: u32,
}

/// What the tab has while it is in this mode.
pub struct Look {
    /// Revision of the text of `marks`; 0: nothing has been parsed.
    pub rev: u64,
    marks: Vec<decorate::Decoration>,
    /// Numbers of the widgets among `marks`, in their order.
    ids: Vec<u64>,
    identity: Identity,
    /// The text that is being parsed in the background.
    pub job: u64,
    took: Duration,
    /// Tests: how many times the text was parsed at once and in the background.
    pub parsed: (u32, u32),
    images: HashMap<String, Loaded>,
    views: HashMap<u64, ImageView>,
    area: Area,
    /// Known since the first parsing: the question reads the tab from the disk.
    folder: Option<PathBuf>,
}

impl Look {
    pub fn new() -> Look {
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
            area: SOME_AREA,
            folder: None,
        }
    }

    /// The user changed the text.
    pub fn edited(&mut self, rev: u64, range: Range16, length: u32) {
        if rev > self.rev {
            self.identity.edited(range, length);
        }
    }

    fn take(&mut self, rev: u64, marks: Vec<decorate::Decoration>) {
        let widgets = marks.iter().filter_map(|m| match &m.what {
            What::Widget(w) => Some((m.range, kind(w))),
            _ => None,
        });
        self.ids = self.identity.assign(widgets.collect());
        self.marks = marks;
        self.rev = rev;
        let used: HashSet<String> = self.pictures().map(|p| p.1.to_string()).collect();
        self.images.retain(|url, _| used.contains(url));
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

    fn layer(&self) -> Vec<Decoration> {
        let mut ids = self.ids.iter();
        self.marks
            .iter()
            .map(|m| {
                let reveal = m.reveal.map_or(Reveal::OnCaretLine, Reveal::Inside);
                let (id, kind) = match &m.what {
                    What::Style(s) => (0, style(*s)),
                    What::Block(Block::Quote) => (0, block(ZN_COLOR_NONE, ZN_COLOR_QUOTE_BAR)),
                    What::Block(Block::Code) => (0, block(ZN_COLOR_CODE_BG, ZN_COLOR_NONE)),
                    What::Hide => (0, DecorationKind::Hide { reveal }),
                    What::Widget(w) => {
                        let (widget, (width, height)) = match w {
                            Widget::CheckBox { checked } => (WidgetKind::Checkbox { checked: *checked }, (0.0, 0.0)),
                            Widget::Rule => (WidgetKind::Rule, (0.0, 0.0)),
                            Widget::Image { url, .. } => (WidgetKind::Custom, self.size(url)),
                        };
                        let id = ids.next().copied().unwrap_or_default();
                        (id, DecorationKind::Widget { widget, reveal, width, height })
                    }
                };
                Decoration { id, range: m.range, kind }
            })
            .collect()
    }

    fn size(&self, url: &str) -> (f32, f32) {
        match self.images.get(url).map(|i| &i.load) {
            Some(Load::Ready(p)) => self.area.fit(p.size),
            _ => (0.0, FRAME),
        }
    }

    fn show(&mut self, host: Host) {
        let mut views = std::mem::take(&mut self.views);
        for (id, url, alt) in self.pictures() {
            let Some(view) = views.get_mut(&id) else { continue };
            let what = match self.images.get(url).map(|i| &i.load) {
                Some(Load::Ready(p)) => Shown::Image(p.image.clone()),
                load => {
                    let note = match load {
                        Some(Load::NoFolder) => strings::SAVE_TO_SEE.get(host).into_owned(),
                        _ if alt.is_empty() => url.to_string(),
                        _ => format!("{alt}\n{url}"),
                    };
                    Shown::Frame { note, button: matches!(load, Some(Load::Blocked)) }
                }
            };
            view.show(if alt.is_empty() { url } else { alt }, what);
        }
        self.views = views;
    }

    fn task(&mut self, task: u64) -> Option<(&String, &mut Loaded)> {
        self.images.iter_mut().find(|i| i.1.task == task)
    }

    /// Tests: what every image on the screen is, and its size.
    pub fn state(&self) -> Vec<(String, String)> {
        let of = |id, url: &str| {
            let view: &ImageView = self.views.get(&id)?;
            let what = match (view.shown()?, self.images.get(url).map(|i| &i.load)) {
                (Shown::Image(_), _) => "image".to_string(),
                (_, Some(Load::Waiting)) => "waiting".to_string(),
                (Shown::Frame { note, button }, _) => format!("frame{} {note}", if *button { "+" } else { "" }),
            };
            Some((url.to_string(), format!("{what} {:?}", view.size())))
        };
        self.pictures().filter_map(|(id, url, _)| of(id, url)).collect()
    }

    pub fn press(&self) {
        self.views
            .values()
            .filter(|v| matches!(v.shown(), Some(Shown::Frame { button: true, .. })))
            .take(1)
            .for_each(ImageView::press);
    }
}

fn kind(w: &Widget) -> Kind {
    match w {
        Widget::CheckBox { .. } => Kind::CheckBox,
        Widget::Rule => Kind::Rule,
        Widget::Image { url, .. } => Kind::Image(url.clone()),
    }
}

fn block(bg: ColorToken, bar: ColorToken) -> DecorationKind {
    DecorationKind::Block { bg, bar }
}

fn style(s: Style) -> DecorationKind {
    let (flags, font_scale, fg, bg) = match s {
        Style::Bold => (ZN_STYLE_BOLD, 0.0, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Italic => (ZN_STYLE_ITALIC, 0.0, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Strike => (ZN_STYLE_STRIKE, 0.0, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Code => (ZN_STYLE_MONO, 0.0, ZN_COLOR_NONE, ZN_COLOR_CODE_BG),
        Style::Mono => (ZN_STYLE_MONO, 0.0, ZN_COLOR_NONE, ZN_COLOR_NONE),
        Style::Link => (0, 0.0, ZN_COLOR_LINK, ZN_COLOR_NONE),
        Style::Heading(level) => {
            (ZN_STYLE_BOLD, HEADINGS[usize::from(level.clamp(1, 6)) - 1], ZN_COLOR_NONE, ZN_COLOR_NONE)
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
        let read = || {
            let info = doc.info()?;
            Ok((doc.text_range(Range16::new(0, info.length))?, info.length, info.rev))
        };
        let (text, length, rev) = match read() {
            Ok(t) => t,
            Err(e) => {
                let e: Error = e;
                self.host.log(LogLevel::Warn, &format!("the text cannot be read: {e}"));
                return;
            }
        };
        if length > SHORT || look.took >= QUICK || self.worker.is_slow() {
            look.job = id;
            look.parsed.1 += 1;
            self.worker.decorate(key, id, rev, text);
            return;
        }
        look.parsed.0 += 1;
        let start = Instant::now();
        let marks = std::panic::catch_unwind(|| decorate::decorations(&text)).ok();
        look.took = start.elapsed();
        self.take_marks(key, rev, marks);
    }

    /// The worker has parsed a text.
    pub fn decorated(
        &mut self,
        key: u64,
        job: u64,
        rev: u64,
        marks: Option<Vec<decorate::Decoration>>,
        took: Duration,
    ) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let Some(look) = tab.look.as_mut().filter(|l| l.job == job) else { return };
        look.job = 0;
        look.took = took;
        if tab.doc.info().is_ok_and(|i| i.rev == rev) {
            self.take_marks(key, rev, marks);
        } else {
            self.decorate(key);
        }
    }

    /// `None`: the parser panicked. The source is shown then.
    fn take_marks(&mut self, key: u64, rev: u64, marks: Option<Vec<decorate::Decoration>>) {
        if marks.is_none() {
            self.host.log(LogLevel::Error, "the text cannot be formatted: the parser panicked");
        }
        if let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) {
            look.take(rev, marks.unwrap_or_default());
            self.send_layer(key);
            self.want_images(key);
        }
    }

    fn send_layer(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let (doc, Some(look)) = (tab.doc, &mut tab.look) else { return };
        match doc.set_decorations(look.rev, LAYER, &look.layer()) {
            // A newer text is on its way.
            Ok(()) | Err(Error::STALE_REV) => {}
            Err(e) => self.host.log(LogLevel::Warn, &format!("the text is not formatted: {e}")),
        }
        look.show(self.host);
    }

    /// The tab goes to another mode.
    pub fn undecorate(&mut self, key: u64) {
        let Some(tab) = self.tabs.get_mut(&key).filter(|t| t.look.is_some()) else { return };
        tab.look = None;
        if let Err(e) = tab.doc.clear_decorations(LAYER) {
            self.host.log(LogLevel::Warn, &format!("the text stays formatted: {e}"));
        }
        self.forget_images(key);
    }

    /// A click on a check box changes one character: the selection and the scroll position stay.
    pub fn widget_used(&mut self, doc: Doc, id: u64) {
        let Some(look) = self.tabs.get(&doc.handle()).and_then(|t| t.look.as_ref()) else { return };
        let Some((range, Kind::CheckBox)) = look.identity.find(id) else { return };
        // The answer to every change is a new layer, so an older one means that the text has changed again.
        match toggle(doc, look.rev, range, &strings::CHECK.get(self.host)) {
            Ok(()) | Err(Error::STALE_REV) => {}
            Err(e) => self.host.log(LogLevel::Warn, &format!("the check box does not change: {e}")),
        }
    }

    // ---- Images --------------------------------------------------------------------------------------------

    pub fn forget_images(&mut self, key: u64) {
        self.downloads.forget(key);
        for (key, task) in self.decoder.forget(key) {
            self.worker.call_later(key, task, crate::image_load::DECODE_TIME);
        }
    }

    /// An image came on the screen: only now it is read.
    pub fn make_view(&mut self, doc: Doc, id: u64) -> Option<WidgetView> {
        let key = doc.handle();
        let host = self.host;
        let look = self.tabs.get_mut(&key)?.look.as_mut()?;
        look.pictures().find(|p| p.0 == id)?;
        let load = Rc::new(move || {
            crate::app::later(host, move |a| a.load_images(key));
        });
        let view = ImageView::new(host, load)?;
        let given = view.view();
        look.views.insert(id, view);
        self.want_images(key);
        Some(given.into())
    }

    pub fn drop_view(&mut self, view: *const c_void) {
        for look in self.tabs.values_mut().filter_map(|t| t.look.as_mut()) {
            look.views.retain(|_, v| !v.is(view));
        }
    }

    /// Starts to load what is on the screen and is not there yet.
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
            self.ids += 1;
            let task = self.ids;
            let load = match address(&url) {
                Address::Web if !web => Load::Blocked,
                Address::Web if self.downloads.load(key, task, &url) => Load::Waiting,
                Address::Local if look.folder.is_none() && !url.trim().starts_with('/') => Load::NoFolder,
                Address::Local => {
                    self.files.read(key, task, url.trim().to_string(), look.folder.clone());
                    Load::Waiting
                }
                Address::Web | Address::Other => Load::Failed,
            };
            look.images.insert(url, Loaded { load, task, data: None, pixels: 0 });
        }
        look.show(self.host);
    }

    /// `web`: only those that were waiting for the permission. Otherwise all: the files may have changed.
    pub fn reload_images(&mut self, key: u64, web: bool) {
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let folder = crate::app::folder_of(tab.doc);
        let Some(look) = &mut tab.look else { return };
        look.folder = folder;
        look.images.retain(|_, i| web && !matches!(i.load, Load::Blocked));
        if !web {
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

    pub fn downloaded(&mut self, id: usize, data: Option<Vec<u8>>) {
        if let Some((key, task)) = self.downloads.finished(id) {
            self.image_came(key, task, data);
        }
    }

    /// The file of an image has been read.
    pub fn image_came(&mut self, key: u64, task: u64, data: Option<Vec<u8>>) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let area = look.views.values().find_map(ImageView::area).unwrap_or(look.area);
        look.area = area;
        let Some((_, image)) = look.task(task) else { return };
        match data {
            Some(data) => {
                let data = Arc::new(data);
                image.data = Some(data.clone());
                image.pixels = area.pixels();
                self.start_decoding(key, task, data, area.pixels());
            }
            None => {
                image.load = Load::Failed;
                look.show(self.host);
            }
        }
    }

    fn start_decoding(&mut self, key: u64, task: u64, data: Arc<Vec<u8>>, pixels: u32) {
        for (key, task) in self.decoder.decode(key, task, data, pixels) {
            self.worker.call_later(key, task, crate::image_load::DECODE_TIME);
        }
    }

    /// `None`: it cannot be decoded, or not in time.
    pub fn image_decoded(&mut self, task: u64, picture: Option<Picture>) {
        let (key, started) = self.decoder.finished(task);
        for (key, task) in started {
            self.worker.call_later(key, task, crate::image_load::DECODE_TIME);
        }
        let Some(key) = key else { return };
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let Some((_, image)) = look.task(task) else { return };
        match picture {
            Some(p) => {
                if p.whole {
                    image.data = None;
                }
                image.load = Load::Ready(p);
            }
            // The one for a narrower window stays.
            None if matches!(image.load, Load::Ready(_)) => return,
            None => image.load = Load::Failed,
        }
        self.sharpen(key); // the window may have become wider meanwhile
        self.send_layer(key);
    }

    /// The window may have got another size.
    pub fn fit_images(&mut self, key: u64) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let Some(area) = look.views.values().find_map(ImageView::area).filter(|a| *a != look.area) else { return };
        look.area = area;
        self.sharpen(key);
        self.send_layer(key);
    }

    /// Images decoded for a narrower window are decoded again.
    fn sharpen(&mut self, key: u64) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let area = look.area;
        let mut again = Vec::new();
        for image in look.images.values_mut().filter(|i| matches!(i.load, Load::Ready(_)) && i.pixels < area.pixels()) {
            if let Some(data) = &image.data {
                self.ids += 1;
                (image.task, image.pixels) = (self.ids, area.pixels());
                again.push((image.task, data.clone()));
            }
        }
        for (task, data) in again {
            self.start_decoding(key, task, data, area.pixels());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn look(text: &str) -> Look {
        let mut look = Look::new();
        look.take(1, decorate::decorations(text));
        look
    }

    /// FR-W4: headings of six levels differ, and every construction has its look.
    #[test]
    fn a_layer_has_all_constructions() {
        let text = "# a\n\n**b** *c* ~~d~~ `e` [f](g)\n\n> q\n\n```\nh\n```\n\n- [x] i\n\n---\n\n![j](k)\n";
        let layer = look(text).layer();
        let styles: Vec<u32> = layer
            .iter()
            .filter_map(|d| match d.kind {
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
            .filter_map(|d| match d.kind {
                DecorationKind::Widget { widget, reveal, height, .. } => {
                    assert_eq!(reveal, Reveal::OnCaretLine);
                    Some((d.id, widget, height))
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
        let blocks = layer.iter().filter(|d| matches!(d.kind, DecorationKind::Block { .. })).count();
        assert_eq!(blocks, 2);
        // The whole block of code shows its fences together.
        let inside = layer.iter().filter(|d| matches!(d.kind, DecorationKind::Hide { reveal: Reveal::Inside(_) }));
        assert_eq!(inside.count(), 2);
        assert!(HEADINGS.windows(2).all(|w| w[0] > w[1]));
    }

    #[test]
    fn widgets_keep_their_numbers_while_the_text_changes() {
        let mut look = look("- [ ] a\n\n![x](y)\n");
        assert_eq!(look.ids, [1, 2]);
        look.edited(2, Range16::new(0, 0), 5);
        look.take(2, decorate::decorations("abc\n\n- [ ] a\n\n![x](y)\n"));
        assert_eq!(look.ids, [1, 2]);
        look.edited(2, Range16::new(0, 0), 5);
        assert_eq!(look.identity.find(1).unwrap().0.start, 7, "the event of an edit that is already in the text");
    }

    #[test]
    fn only_images_of_the_text_are_kept() {
        let mut l = look("![x](a)\n\n![x](b)\n\n![y](a)\n");
        assert_eq!(l.pictures().map(|p| p.1).collect::<Vec<_>>(), ["a", "b", "a"]);
        for url in ["a", "b"] {
            l.images.insert(url.into(), Loaded { load: Load::Failed, task: 0, data: None, pixels: 0 });
        }
        l.take(2, decorate::decorations("![x](b)\n"));
        assert_eq!(l.images.keys().collect::<Vec<_>>(), ["b"]);
    }
}
