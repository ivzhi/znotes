//! Diagrams of the formatted text: when they are drawn, what they show and how much place they take.
//!
//! A diagram is drawn only when it is on the screen, from the text that is there at the moment. What it has shown stays
//! until the next answer.

use crate::address::Address;
use crate::app::{later, App};
use crate::diagram::{self, Answer, Place};
use crate::diagram_block::{self, BlockView, Event, Look as Parts};
use crate::diagram_load::{Pixels, Source, Trouble};
use crate::diagram_sheet::{self as sheet, List, Shot, Zoom, LARGEST_ZOOM, SMALLEST_ZOOM, STEP};
use crate::diagram_wire::{Language, View};
use crate::figures::{self, Act, Origin, Wanted};
use crate::image_view::Area;
use crate::includes::{Needs, Problem};
use crate::strings;
use crate::views::{self, Holder};
use crate::wysiwyg::{cursor, selected, touches, Look};
use objc2::rc::autoreleasepool;
use std::collections::HashSet;
use std::rc::Rc;
use std::sync::Arc;
use std::time::{Duration, Instant};
use znotes_plugin::*;

/// The generation of a `Place` in the text: pages count theirs from one.
pub const IN_TEXT: u64 = u64::MAX;

/// A diagram under the code that is being edited is drawn after such a pause in typing, and at least so often while it goes
/// on. The rest of the second a reader waits for it is for the drawing.
const PAUSE: Duration = Duration::from_millis(250);
const LONGEST_WAIT: Duration = Duration::from_secs(1);

/// The code has changed since the diagram was asked for.
struct Typed {
    text: Arc<str>,
    first: Instant,
    last: Instant,
}

impl Typed {
    /// How long to wait yet with this text; `None`: it is time to draw it.
    fn wait(typed: &mut Option<Typed>, text: &Arc<str>, now: Instant) -> Option<Duration> {
        let t = typed.get_or_insert_with(|| Typed { text: text.clone(), first: now, last: now });
        if t.text != *text {
            (t.text, t.last) = (text.clone(), now);
        }
        let due = (t.last + PAUSE).min(t.first + LONGEST_WAIT);
        due.checked_duration_since(now).filter(|w| !w.is_zero())
    }
}

pub struct TextDiagram {
    pub view: BlockView,
    /// Of a `Place`: numbers of widgets start anew with each `Look`.
    holder: u32,
    language: Language,
    /// The text of the block as it was when the view has been told last.
    text: Arc<str>,
    /// The code is shown above the view.
    open: bool,
    typed: Option<Typed>,
    /// The last request, answered or not. `None`: it has to be asked for again.
    asked: Option<Source>,
    /// Requests without an answer, the oldest first.
    turns: Vec<(u32, Source)>,
    /// What the picture is of, and its number.
    good: Option<(Source, u64)>,
    /// The request that it answers.
    good_turn: u32,
    /// With the number of the request; 0: there are no pixels.
    bad: Option<(u32, Trouble)>,
    /// The view that `bad` is about: `Source::view` of its request.
    wanted: Option<u64>,
    /// No pixels for this picture: not again by itself.
    stuck: bool,
    /// `None`: the whole diagram is seen.
    zoom: Option<f64>,
    size: (f32, f32),
    /// When it was on the screen last. Those seen together have the same number.
    seen: u64,
}

impl TextDiagram {
    /// Nothing is on its way.
    fn is_answered(&self) -> bool {
        self.turns.is_empty() && self.asked.is_some() && !self.view.sheet.is_asked()
    }

    /// The views of the text, or those of the older picture while the text has an error.
    fn list(&self, host: Host) -> (List, bool) {
        let bad = self.bad.as_ref().map(|b| (views::of_trouble(&b.1), self.wanted));
        let now = bad.filter(|b| !b.0.is_empty());
        let good = self.view.sheet.drawing().zip(self.good.as_ref()).map(|(d, g)| (&d.views[..], g.0.view));
        let enabled = now.is_some() || self.bad.is_none();
        let (all, view) = now.or(good).unwrap_or((&[], None));
        (figures::list_of(host, all, view), enabled)
    }

    fn tell(&mut self, host: Host) {
        let views = self.list(host);
        let captions = self.view.sheet.drawing().map(|d| diagram::captions(host, d)).unwrap_or_default();
        let offers = self.view.sheet.drawing().filter(|_| self.bad.is_none()).map(|d| diagram::offers(host, d));
        self.view.tell(Parts {
            trouble: self.bad.as_ref().map(|b| diagram::explain(host, &b.1)),
            turn: self.bad.as_ref().map_or(self.good_turn, |b| b.0),
            engine: diagram::engine(self.language),
            code: (!self.open).then_some(&*self.text),
            captions,
            offers: offers.unwrap_or_default(),
            views,
        });
    }

    /// `true`: the block takes another place.
    pub fn layout(&mut self, area: Area, font: f64) -> bool {
        let size = self.view.layout(area, font, self.zoom);
        std::mem::replace(&mut self.size, size) != size
    }

    /// Takes the answer to a request. `false`: it is too old.
    fn answered(&mut self, host: Host, turn: u32, answer: &Answer) -> bool {
        let Some(i) = self.turns.iter().position(|t| t.0 == turn) else { return false };
        // An older picture is better than nothing, an older error is not.
        if answer.is_err() && i + 1 < self.turns.len() {
            return false;
        }
        let source = self.turns.drain(..=i).next_back().map(|t| t.1);
        self.stuck = false;
        match (answer, source) {
            (Ok((number, drawing)), Some(source)) => {
                if self.is_another_view(&drawing.views, source.view) {
                    // Its pixels and zoom are not for this one.
                    self.view.sheet.clear();
                    self.zoom = None;
                }
                if self.good.as_ref().is_none_or(|g| g.1 != *number) || self.view.sheet.drawing().is_none() {
                    self.view.draw(drawing.clone(), &diagram::label(host, drawing));
                }
                (self.good, self.good_turn, self.bad) = (Some((source, *number)), turn, None);
            }
            (Err(trouble), source) => {
                let view = source.and_then(|s| s.view);
                if self.is_another_view(views::of_trouble(trouble), view) {
                    // The picture of one view is not an old one of another.
                    self.view.sheet.clear();
                    (self.good, self.zoom) = (None, None);
                }
                (self.bad, self.wanted) = (Some((turn, trouble.clone())), view);
            }
            _ => {}
        }
        self.tell(host);
        true
    }

    /// Whether an answer with these views, asked for `view`, is about another view than the picture there.
    fn is_another_view(&self, all: &[View], view: Option<u64>) -> bool {
        let Some((drawing, (source, _))) = self.view.sheet.drawing().zip(self.good.as_ref()) else { return false };
        let id = |all: &[View], view| all.get(views::shown(all, view)).map(|v| v.id);
        // A text with an error may have no list: the view is the same then.
        !all.is_empty() && id(&drawing.views, source.view) != id(all, view)
    }

    fn zoom(&mut self, to: Zoom, area: Area) {
        let Some(size) = self.view.sheet.drawing().map(|d| d.size) else { return };
        self.zoom = zoomed(self.zoom, to, diagram_block::whole(size, area));
        self.stuck = false;
    }
}

/// The next zoom of a diagram that is seen whole at `fit`. `None`: it is seen whole.
fn zoomed(now: Option<f64>, to: Zoom, fit: f64) -> Option<f64> {
    let now = now.unwrap_or(fit);
    let next = match to {
        Zoom::In => now * STEP,
        Zoom::Out => now / STEP,
        Zoom::By(times) => now * times,
        Zoom::Fit => return None,
    };
    let least = if fit < 1.0 { fit } else { SMALLEST_ZOOM };
    let next = next.clamp(least, LARGEST_ZOOM);
    ((next - fit).abs() >= 0.001).then_some(next)
}

impl Look {
    pub fn size_of_diagram(&self, id: u64, text: &str) -> (f32, f32) {
        match self.diagrams.get(&id) {
            Some(d) => d.size,
            None if self.open.contains(&id) => diagram_block::empty_size(self.area_of(id)),
            None => diagram_block::code_size(text, self.area_of(id), self.font),
        }
    }

    /// Notes which diagrams have the cursor and so stand under their code. `true`: some take another place now.
    pub fn open_diagrams(&mut self, host: Host, cursor: &[Range16]) -> bool {
        if !self.below {
            return false;
        }
        let open: HashSet<u64> = self.drawn().filter(|d| touches(d.1, cursor)).map(|d| d.0).collect();
        let changed: Vec<u64> = self.open.symmetric_difference(&open).copied().collect();
        self.open = open;
        let font = self.font;
        let mut moved = false;
        for id in changed {
            let area = self.area_of(id);
            let Some(d) = self.diagrams.get_mut(&id) else {
                moved = true;
                continue;
            };
            d.open = self.open.contains(&id);
            // A picture is the same in both places.
            if d.view.sheet.drawing().is_none() {
                d.tell(host);
                moved |= d.layout(area, font);
            }
        }
        moved
    }

    /// There is another place for them, or another font.
    pub fn fit_diagrams(&mut self) {
        self.note_around();
        let mut diagrams = std::mem::take(&mut self.diagrams);
        for (id, d) in &mut diagrams {
            d.layout(self.area_of(*id), self.font);
        }
        self.diagrams = diagrams;
    }

    /// Notes what is on the screen now. Returns how much memory the other diagrams take.
    pub fn note_diagrams(&mut self, now: u64) -> usize {
        self.diagrams.values_mut().filter(|d| d.view.is_visible()).for_each(|d| d.seen = now);
        self.hidden_diagrams(now).map(|h| h.2).sum()
    }

    /// Diagrams that are not on the screen `now`: when they were there, their numbers and bytes.
    pub fn hidden_diagrams(&self, now: u64) -> impl Iterator<Item = (u64, u64, usize)> + use<'_> {
        let hidden = self.diagrams.iter().filter(move |(_, d)| d.seen != now);
        hidden.map(|(id, d)| (d.seen, *id, d.view.sheet.bytes())).filter(|h| h.2 > 0)
    }

    /// Lets the pixels go. The place stays.
    pub fn unload_diagram(&mut self, id: u64) {
        if let Some(d) = self.diagrams.get_mut(&id) {
            d.view.sheet.unload();
        }
    }

    /// Whether a diagram with this `Place::holder` is still there.
    pub fn has_holder(&self, holder: u32) -> bool {
        self.diagrams.values().any(|d| d.holder == holder)
    }

    /// Tests: how many have a picture of their text, sharp if it is on the screen.
    pub fn drawn_diagrams(&self) -> usize {
        let is_drawn = |d: &&TextDiagram| {
            let sheet = &d.view.sheet;
            d.good.is_some() && d.is_answered() && !(d.view.is_visible() && sheet.bytes() == 0)
        };
        self.diagrams.values().filter(is_drawn).count()
    }

    /// Tests: the first diagram with an error, or with something to allow under its picture.
    fn asks(&self) -> Option<u64> {
        let asks =
            |d: &TextDiagram| d.bad.is_some() || d.view.sheet.drawing().is_some_and(|d| !d.lacks.needs.is_empty());
        self.drawn().map(|d| d.0).find(|id| self.diagrams.get(id).is_some_and(asks))
    }

    /// Tests: what that one says, if it has a button.
    pub fn question_of_diagram(&self) -> Option<String> {
        let d = self.diagrams.get(&self.asks()?)?;
        let texts = d.view.texts();
        texts.iter().any(|t| t.starts_with('[')).then(|| texts.join("\n"))
    }

    /// Tests: every diagram that has been on the screen, as JSON.
    pub fn diagram_state(&self) -> String {
        let mut out = Vec::new();
        for (id, ..) in self.drawn() {
            let Some(d) = self.diagrams.get(&id) else { continue };
            let ((width, height), label) = d.view.place();
            let quoted = |text: &str| {
                let mut out = String::new();
                crate::tab::quote(text, &mut out);
                out
            };
            let texts: Vec<String> = d.view.texts().iter().map(|t| quoted(t)).collect();
            let (list, top) = (d.view.views.state(), d.view.picture_top());
            out.push(format!(
                "{{\"id\":{id},\"visible\":{},\"picture\":{},\"ready\":{},\"label\":{},\"of\":{},\"texts\":[{}],\"frame\":[{width},{height}],\"bytes\":{},\"top\":{top},{list},{}}}",
                d.view.is_visible(),
                d.good.is_some(),
                d.is_answered(),
                quoted(&label),
                quoted(d.good.as_ref().map_or("", |g| &g.0.text)),
                texts.join(","),
                d.view.sheet.bytes(),
                d.view.sheet.state(),
            ));
        }
        out.join(",")
    }
}

impl App {
    fn text_diagram(&mut self, key: u64, id: u64) -> Option<&mut TextDiagram> {
        self.tabs.get_mut(&key)?.look.as_mut()?.diagrams.get_mut(&id)
    }

    /// A diagram came on the screen for the first time.
    pub fn make_diagram(&mut self, key: u64, id: u64) -> Option<WidgetView> {
        let host = self.host;
        let holder = self.id() as u32;
        let look = self.tabs.get_mut(&key)?.look.as_mut()?;
        let (_, _, language, text) = look.drawn().find(|d| d.0 == id)?;
        let text = text.clone();
        let emit = Rc::new(move |event| {
            later(host, move |a| a.diagram_says(key, id, event));
        });
        let mut d = TextDiagram {
            view: BlockView::new(host, emit)?,
            holder,
            language,
            text,
            open: look.open.contains(&id),
            typed: None,
            asked: None,
            turns: Vec::new(),
            good: None,
            good_turn: 0,
            bad: None,
            wanted: None,
            stuck: false,
            zoom: None,
            size: (0.0, 0.0),
            seen: 0,
        };
        d.tell(host);
        d.layout(look.area_of(id), look.font);
        let view = d.view.view();
        look.diagrams.insert(id, d);
        // In the middle of a layout nothing may be changed: the view says itself when it is in the window.
        Some(view.into())
    }

    fn diagram_says(&mut self, key: u64, id: u64, event: Event) {
        match event {
            // Also the memory of images: the diagram may have left the screen.
            Event::Moved => self.next_images(),
            Event::Sheet(sheet::Event::Moved | sheet::Event::Theme) => self.next_diagrams(),
            Event::Sheet(sheet::Event::Zoom(zoom)) => self.zoom_diagram(key, id, zoom),
            Event::Sheet(sheet::Event::Act(act)) => {
                let good = self.text_diagram(key, id).and_then(|d| d.good.as_ref());
                if let Some(source) = good.map(|g| g.0.clone()) {
                    self.want_diagram(key, act, source, id);
                }
            }
            Event::Sheet(sheet::Event::Link) => {
                if let Some(link) = self.text_diagram(key, id).and_then(|d| d.view.sheet.link()) {
                    self.follow(key, &link);
                }
            }
            Event::Sheet(sheet::Event::View { turn, number }) => self.view_of_text(key, id, turn, number),
            // Only of the large window.
            Event::Sheet(sheet::Event::Click(_) | sheet::Event::List) => {}
            Event::Sheet(sheet::Event::Closed) => {}
            Event::Click(at) => {
                let look = self.tabs.get(&key).and_then(|t| t.look.as_ref());
                let line = look.and_then(|look| {
                    let (_, _, _, text) = look.drawn().find(|d| d.0 == id)?;
                    let d = look.diagrams.get(&id)?;
                    // Lines of an older picture are not those of the code.
                    d.good.as_ref().filter(|g| g.0.text == *text)?;
                    Some(d.view.sheet.spot(at)?.line)
                });
                let line = line.unwrap_or(0);
                self.open_code(key, id, line);
            }
            Event::Line(line) => self.open_code(key, id, line),
            // It is about what stood there, and nothing else: another answer may have come after the click.
            Event::Allow { turn, number } => {
                let host = self.host;
                let allowed = self.text_diagram(key, id).and_then(|d| match &d.bad {
                    Some((of, trouble @ Trouble::Include(Problem::Needs(needs)))) if *of == turn => {
                        Some(((**needs).clone(), diagram::explain(host, trouble).needs))
                    }
                    None if d.good_turn == turn => {
                        d.view.sheet.drawing().map(|d| (d.lacks.needs.clone(), diagram::offers(host, d)))
                    }
                    _ => None,
                });
                if let Some((needs, asked)) = allowed {
                    if let Some(need) = asked.get(number) {
                        self.grant(key, needs, need.what);
                    }
                }
            }
        }
    }

    /// The reader of the formatted text has taken a view from the list of a diagram.
    fn view_of_text(&mut self, key: u64, id: u64, turn: isize, number: usize) {
        let Some(d) = self.text_diagram(key, id) else { return };
        let (holder, view) = (Holder::Text(d.holder), d.view.views.view_at(turn, number));
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let Some((view, block)) = view.zip(tab.views.block(holder)) else { return };
        tab.views.set(block, view);
        self.view_chosen(key, block, Some(holder));
    }

    /// The command that opens the list of views: of the diagram with the cursor, or of the first one on the screen that
    /// has a list.
    pub fn text_list(&mut self, key: u64) {
        let Some(tab) = self.tabs.get(&key) else { return };
        let Some(look) = &tab.look else { return };
        let cursor = selected(tab.doc);
        let at_cursor = look.drawn().find(|d| touches(d.1, &cursor)).and_then(|d| look.diagrams.get(&d.0));
        let has_list = |d: &&TextDiagram| d.view.is_visible() && !d.view.views.view().isHidden();
        let first = || look.drawn().filter_map(|d| look.diagrams.get(&d.0)).find(has_list);
        match at_cursor.filter(has_list).or_else(first) {
            Some(d) => d.view.views.open(self.testing),
            None => self.tell(key, strings::NO_DIAGRAM.get(self.host).into_owned()),
        }
    }

    /// Tests: takes an item of the list of views of the first diagram that has one.
    pub fn take_view(&mut self, key: u64, number: usize) -> Option<()> {
        let look = self.tabs.get(&key)?.look.as_ref()?;
        let mut all = look.drawn().filter_map(|d| look.diagrams.get(&d.0));
        let d = all.find(|d| !d.view.views.view().isHidden())?;
        d.view.views.take(number);
        Some(())
    }

    /// The cursor has moved: a diagram may stand under its code now, or in place of it again.
    pub fn look_at_diagrams(&mut self, key: u64) {
        let host = self.host;
        let Some(tab) = self.tabs.get_mut(&key) else { return };
        let doc = tab.doc;
        let Some(look) = tab.look.as_mut().filter(|l| l.has_diagrams()) else { return };
        let moved = look.open_diagrams(host, &cursor(doc));
        // Nothing to wait for after the cursor has left the code.
        let is_left = look.diagrams.values().any(|d| !d.open && d.typed.is_some());
        if moved {
            self.send_layer(key);
        }
        if is_left {
            self.next_diagrams();
        }
    }

    /// A click: the cursor goes to this line of the code, and znotes shows it. Lines are from 1; without one it is the first.
    pub fn open_code(&mut self, key: u64, id: u64, line: u32) {
        let Some(tab) = self.tabs.get(&key) else { return };
        let Some(look) = &tab.look else { return };
        let Some((range, _)) = look.identity.find(id) else { return };
        let Ok(source) = tab.doc.text_range(range) else { return };
        let Some(end) = source.find(['\r', '\n']) else { return };
        let eol = |end: usize| if source[end..].starts_with("\r\n") { 2 } else { 1 };
        let first = end + eol(end);
        // The last line is the closing fence.
        let mut starts = vec![first];
        while let Some(end) = source[starts[starts.len() - 1]..].find(['\r', '\n']) {
            let end = end + starts[starts.len() - 1];
            starts.push(end + eol(end));
        }
        let count = look.drawn().find(|d| d.0 == id).map_or(0, |d| crate::plantuml_lines::split(d.3).count());
        let start = (line as usize).checked_sub(1).filter(|l| *l < count).and_then(|l| starts.get(l)).copied();
        let start = start.unwrap_or(first);
        if !look.open.contains(&id) {
            // At the top first: that is what stays in its place when the code comes instead of the picture.
            self.put_cursor(tab.doc, range.start);
        }
        self.go_to_code(tab.doc, range.start + utf16_len(&source[..start]));
        if let Some(d) = look.diagrams.get(&id) {
            d.view.focus_text();
        }
    }

    fn zoom_diagram(&mut self, key: u64, id: u64, zoom: Zoom) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let (area, font) = (look.area_of(id), look.font);
        let Some(d) = look.diagrams.get_mut(&id) else { return };
        d.zoom(zoom, area);
        if d.layout(area, font) {
            self.send_layer(key);
        }
        self.next_diagrams();
    }

    fn want_diagram(&mut self, tab: u64, act: Act, source: Source, id: u64) {
        // A copy of a diagram without colors of its own is light.
        let source = Source { dark: source.dark && act == Act::Open, ..source };
        let holder = self.text_diagram(tab, id).filter(|d| d.language == Language::Structurizr).map(|d| d.holder);
        let block = holder.and_then(|h| self.tabs.get_mut(&tab)?.views.block(Holder::Text(h)));
        self.want(Wanted { tab, act, source, from: Origin::Text(id), block, large: false, quiet: false });
    }

    /// A command of the menu: for the diagram with the cursor, or for the first one on the screen.
    pub fn text_command(&mut self, key: u64, act: Act) {
        let Some(tab) = self.tabs.get(&key) else { return };
        let Some(look) = &tab.look else { return };
        let cursor = selected(tab.doc);
        let at_cursor = look.drawn().find(|d| touches(d.1, &cursor));
        let has_picture = |id: &u64| look.diagrams.get(id).is_some_and(|d| d.good.is_some() && d.view.is_visible());
        let chosen = at_cursor.or_else(|| look.drawn().find(|d| has_picture(&d.0)));
        let Some((id, _, language, text)) = chosen else {
            return self.tell(key, strings::NO_DIAGRAM.get(self.host).into_owned());
        };
        let text = text.clone();
        let zoom = match act {
            Act::In => Zoom::In,
            Act::Out => Zoom::Out,
            Act::Fit => Zoom::Fit,
            Act::Open | Act::Copy | Act::Save | Act::SaveSvg => {
                let mut source = self.source_of(key, language, text);
                // The diagram is there when it is on the screen, and has asked for its view then.
                if let Some(holder) = self.text_diagram(key, id).map(|d| d.holder) {
                    source.view = self.tabs.get(&key).and_then(|t| t.views.chosen(Holder::Text(holder)));
                }
                return self.want_diagram(key, act, source, id);
            }
        };
        if self.text_diagram(key, id).is_some_and(|d| d.good.is_some()) {
            self.zoom_diagram(key, id, zoom);
        } else {
            self.tell(key, strings::NO_PICTURE.get(self.host).into_owned());
        }
    }

    /// What a diagram with this text is drawn from now.
    fn source_of(&mut self, key: u64, language: Language, text: Arc<str>) -> Source {
        let includes = self.access(key, language, &text);
        let look = self.tabs.get(&key).and_then(|t| t.look.as_ref());
        let view = look.and_then(|l| l.diagrams.values().next()).map(|d| &d.view);
        let dark = view.map_or_else(sheet::is_app_dark, BlockView::is_dark);
        Source { language, dark, text, includes, view: None, key: None }
    }

    /// The view that is chosen for a block of the formatted text.
    fn view_in_text(&mut self, key: u64, id: u64) -> Option<u64> {
        let tab = self.tabs.get_mut(&key)?;
        let look = tab.look.as_ref()?;
        let (_, _, _, text) = look.drawn().find(|d| d.0 == id)?;
        let before = look.drawn().take_while(|d| d.0 != id);
        let nth = before.filter(|d| d.2 == Language::Structurizr && d.3 == text).count();
        let holder = look.diagrams.get(&id)?.holder;
        tab.views.of(Holder::Text(holder), text, u32::try_from(nth).ok())
    }

    /// Asks for pictures and pixels of the diagrams on the screen, if they are not there.
    pub fn next_diagrams(&mut self) {
        let looks = self.tabs.iter().filter_map(|(key, t)| Some((*key, t.look.as_ref()?)));
        let on_screen = looks.flat_map(|(key, l)| {
            let visible = l.drawn().filter(|d| l.diagrams.get(&d.0).is_some_and(|d| d.view.is_visible()));
            visible.map(move |(id, _, language, text)| (key, id, language, text.clone()))
        });
        let host = self.host;
        let now = Instant::now();
        let mut moved = Vec::new();
        // The tabs with something typed in a diagram, and how long to wait there.
        let mut waits: Vec<(u64, Duration)> = Vec::new();
        for (key, id, language, text) in on_screen.collect::<Vec<_>>() {
            if self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()).is_some_and(Look::measure) {
                moved.push(key);
            }
            let mut source = self.source_of(key, language, text);
            if language == Language::Structurizr {
                source.view = self.view_in_text(key, id);
            }
            let turn = self.id() as u32;
            let Some(d) = self.text_diagram(key, id) else { continue };
            let is_typed = d.open && d.asked.as_ref().is_some_and(|a| a.text != source.text);
            if !is_typed {
                d.typed = None;
            }
            let wait = if is_typed { Typed::wait(&mut d.typed, &source.text, now) } else { None };
            if let Some(wait) = wait {
                waits.push((key, wait));
            } else if d.asked.as_ref() != Some(&source) {
                d.typed = None;
                d.asked = Some(source.clone());
                d.turns.push((turn, source.clone()));
                let is_new = d.text != source.text;
                d.text = source.text.clone();
                let place = Place { tab: key, generation: IN_TEXT, holder: d.holder, turn, language };
                if is_new && d.good.is_none() {
                    d.tell(host);
                    self.lay_diagram_out(key, id);
                }
                if let Some(answer) = self.diagrams.ask(place, source) {
                    self.text_diagram_drawn(place, &answer);
                }
            }
            self.pixels_of(key, id);
        }
        for (key, wait) in waits {
            let tag = self.id();
            let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { continue };
            // One timer at a time: when it is over, the rest of the wait is counted anew.
            if look.timer == 0 {
                look.timer = tag;
                self.worker.call_later(key, tag, wait);
            }
        }
        for key in moved {
            self.send_layer(key);
        }
    }

    /// `false`: the timer `tag` is not of the diagrams of this tab.
    pub fn diagrams_waited(&mut self, key: u64, tag: u64) -> bool {
        let look = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut());
        let Some(look) = look.filter(|l| l.timer == tag) else { return false };
        look.timer = 0;
        self.next_diagrams();
        true
    }

    fn lay_diagram_out(&mut self, key: u64, id: u64) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let (area, font) = (look.area_of(id), look.font);
        if look.diagrams.get_mut(&id).is_some_and(|d| d.layout(area, font)) {
            self.send_layer(key);
        }
    }

    /// The answer to a request of `next_diagrams`.
    pub fn text_diagram_drawn(&mut self, place: Place, answer: &Answer) {
        let host = self.host;
        let look = self.tabs.get_mut(&place.tab).and_then(|t| t.look.as_mut());
        let found = look.and_then(|l| l.diagrams.iter_mut().find(|d| d.1.holder == place.holder));
        let Some((&id, d)) = found else { return };
        if d.answered(host, place.turn, answer) {
            self.lay_diagram_out(place.tab, id);
            self.pixels_of(place.tab, id);
        }
    }

    fn pixels_of(&mut self, key: u64, id: u64) {
        let host = self.host;
        let Some(d) = self.text_diagram(key, id).filter(|d| !d.stuck && d.view.is_visible()) else { return };
        let language = d.language;
        let Some((serial, part)) = d.view.sheet.next_part() else { return };
        let done = Box::new(move |pixels: std::result::Result<Pixels, Trouble>| {
            let shot = pixels.map(|p| autoreleasepool(|_| Shot::new(&p)));
            later(host, move |a| a.text_pixels(key, id, serial, shot));
        });
        self.diagrams.raster(language, part, done);
    }

    fn text_pixels(&mut self, key: u64, id: u64, serial: u64, shot: std::result::Result<Option<Shot>, Trouble>) {
        let host = self.host;
        let Some(d) = self.text_diagram(key, id) else { return };
        let (shot, trouble) = match shot {
            Ok(shot) => (shot, None),
            Err(trouble) => (None, Some(trouble)),
        };
        let failed = shot.is_none();
        if !d.view.sheet.tile(serial, shot) {
            return;
        }
        if failed {
            d.stuck = true;
            d.bad = Some((0, trouble.unwrap_or(Trouble::NoAnswer)));
            d.tell(host);
            self.lay_diagram_out(key, id);
        }
        // It may have been scrolled or have left the screen meanwhile.
        self.next_images();
    }

    /// Tests: a button of the diagram that `asks`. `before`: an answer that asks for this address is on its way
    /// when the button is pressed.
    pub fn press_diagram(&mut self, key: u64, number: usize, before: Option<&str>) -> Option<()> {
        let (host, turn) = (self.host, self.id() as u32);
        let look = self.tabs.get_mut(&key)?.look.as_mut()?;
        let id = look.asks()?;
        let d = look.diagrams.get_mut(&id)?;
        if let Some(address) = before {
            let needs = Needs { addresses: [Address::written(address)?].into(), ..Needs::default() };
            d.turns.push((turn, d.asked.clone()?));
            let place = Place { tab: key, generation: IN_TEXT, holder: d.holder, turn, language: d.language };
            let answer = Err(Trouble::Include(Problem::Needs(Box::new(needs))));
            later(host, move |a| a.text_diagram_drawn(place, &answer));
        }
        d.view.press(number);
        Some(())
    }

    /// Tests, for the first diagram in the text: `click <x> <y>`, `menu <x> <y>`, `link <x> <y>` for the first item of the
    /// menu, `line` for the line of an error. Places are as in `Sheet::window_point`. The answer: what the menu has.
    pub fn mouse_in_diagram(&mut self, key: u64, what: &str) -> Option<Vec<String>> {
        let look = self.tabs.get(&key)?.look.as_ref()?;
        let d = look.drawn().find_map(|d| look.diagrams.get(&d.0))?;
        let mut words = what.split(' ');
        let what = words.next()?;
        if what == "line" {
            return d.view.click(d.view.line_point()?).map(|()| vec![]);
        }
        let at = d.view.sheet.window_point(words.next()?.parse().ok()?, words.next()?.parse().ok()?);
        match what {
            "click" => d.view.click(at).map(|()| vec![]),
            _ => d.view.menu(at, what == "link"),
        }
    }

    /// The user wants to try again.
    pub fn try_diagrams(&mut self, key: u64) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        for d in look.diagrams.values_mut().filter(|d| d.bad.is_some()) {
            d.asked = None;
        }
        self.next_diagrams();
    }

    /// The size of the font of the text has changed.
    pub fn set_font(&mut self, key: u64) {
        let font = self.font;
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        if std::mem::replace(&mut look.font, font) != font {
            look.fit_diagrams();
            self.send_layer(key);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn typing_is_drawn_after_a_pause_but_not_too_late() {
        let (start, ms) = (Instant::now(), Duration::from_millis);
        let mut typed = None;
        let mut wait = |text: &str, at: u64| Typed::wait(&mut typed, &text.into(), start + ms(at));
        assert_eq!(wait("a", 0), Some(ms(250)));
        assert_eq!(wait("a", 200), Some(ms(50)), "nothing was typed");
        assert_eq!(wait("ab", 200), Some(ms(250)));
        assert_eq!(wait("ab", 450), None);
        for at in (200..1000).step_by(200) {
            assert!(wait(&"a".repeat(at as usize), at).is_some(), "{at}");
        }
        assert_eq!(wait("abc", 900), Some(ms(100)), "the last wait is shorter");
        assert_eq!(wait("abcd", 1000), None, "typing goes on");
    }

    #[test]
    fn zoom_goes_by_steps_and_back_to_the_whole() {
        assert_eq!(zoomed(None, Zoom::In, 0.8), Some(1.0));
        assert_eq!(zoomed(Some(1.0), Zoom::Out, 0.8), None);
        assert_eq!(zoomed(Some(3.9), Zoom::In, 0.8), Some(LARGEST_ZOOM));
        assert_eq!(zoomed(None, Zoom::Out, 0.8), None, "not smaller than the whole");
        assert_eq!(zoomed(None, Zoom::Out, 1.0), Some(0.8));
        assert_eq!(zoomed(Some(0.26), Zoom::Out, 1.0), Some(SMALLEST_ZOOM));
        assert_eq!(zoomed(Some(2.0), Zoom::Fit, 0.5), None);
        assert_eq!(zoomed(Some(2.0), Zoom::By(1.5), 0.5), Some(3.0));
    }
}
