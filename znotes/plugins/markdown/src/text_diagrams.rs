//! Diagrams of the formatted text: when they are drawn, what they show and how much place they take.
//!
//! A diagram is drawn only when it is on the screen, from the text that is there at the moment. What it has shown stays
//! until the next answer.

use crate::address::Address;
use crate::app::{later, App};
use crate::diagram::{self, Answer, Place};
use crate::diagram_block::{self, BlockView, Event, Look as Parts};
use crate::diagram_load::{Pixels, Source, Trouble};
use crate::diagram_sheet::{self as sheet, Shot, Zoom, LARGEST_ZOOM, SMALLEST_ZOOM, STEP};
use crate::diagram_wire::Language;
use crate::figures::{Act, Wanted};
use crate::image_view::Area;
use crate::includes::{Needs, Problem};
use crate::strings;
use crate::wysiwyg::{selected, touches, Look};
use objc2::rc::autoreleasepool;
use std::rc::Rc;
use std::sync::Arc;
use znotes_plugin::*;

/// The generation of a `Place` in the text: pages count theirs from one.
pub const IN_TEXT: u64 = u64::MAX;

pub struct TextDiagram {
    pub view: BlockView,
    /// Of a `Place`: numbers of widgets start anew with each `Look`.
    holder: u32,
    language: Language,
    /// The text of the block as it was when the view has been told last.
    text: Arc<str>,
    /// The last request, answered or not. `None`: it has to be asked for again.
    asked: Option<Source>,
    /// Requests without an answer, the oldest first.
    turns: Vec<(u32, Source)>,
    /// What the picture is of, and its number.
    good: Option<(Source, u64)>,
    /// With the number of the request; 0: there are no pixels.
    bad: Option<(u32, Trouble)>,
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

    fn tell(&mut self, host: Host) {
        let captions = self.view.sheet.drawing().map(|d| diagram::captions(host, d)).unwrap_or_default();
        self.view.tell(Parts {
            trouble: self.bad.as_ref().map(|b| diagram::explain(host, &b.1)),
            turn: self.bad.as_ref().map_or(0, |b| b.0),
            engine: diagram::engine(self.language),
            code: &self.text,
            captions,
        });
    }

    /// `true`: the block takes another place.
    fn layout(&mut self, area: Area, font: f64) -> bool {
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
                if self.good.as_ref().is_none_or(|g| g.1 != *number) {
                    self.view.draw(drawing.clone(), &diagram::label(host, drawing));
                }
                (self.good, self.bad) = (Some((source, *number)), None);
            }
            (Err(trouble), _) => self.bad = Some((turn, trouble.clone())),
            _ => {}
        }
        self.tell(host);
        true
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
            None => diagram_block::code_size(text, self.area, self.font),
        }
    }

    /// There is another place for them, or another font.
    pub fn fit_diagrams(&mut self) {
        let (area, font) = (self.area, self.font);
        for d in self.diagrams.values_mut() {
            d.layout(area, font);
        }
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

    /// Tests: what the first diagram with an error says, if it has a button.
    pub fn question_of_diagram(&self) -> Option<String> {
        let d = self.drawn().filter_map(|d| self.diagrams.get(&d.0)).find(|d| d.bad.is_some())?;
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
            out.push(format!(
                "{{\"id\":{id},\"visible\":{},\"picture\":{},\"ready\":{},\"label\":{},\"of\":{},\"texts\":[{}],\"frame\":[{width},{height}],\"bytes\":{},{}}}",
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
            asked: None,
            turns: Vec::new(),
            good: None,
            bad: None,
            stuck: false,
            zoom: None,
            size: (0.0, 0.0),
            seen: 0,
        };
        d.tell(host);
        d.layout(look.area, look.font);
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
                    self.want_diagram(key, act, source);
                }
            }
            Event::Sheet(sheet::Event::Closed) => {}
            Event::Click => self.open_code(key, id),
            // It is about what stood there, and nothing else: another answer may have come after the click.
            Event::Allow { turn, number } => {
                let bad = self.text_diagram(key, id).and_then(|d| d.bad.clone());
                let trouble = bad.filter(|b| b.0 == turn).map(|b| b.1);
                if let Some(Trouble::Include(Problem::Needs(needs))) = trouble {
                    let explained = diagram::explain(self.host, &Trouble::Include(Problem::Needs(needs.clone())));
                    if let Some(need) = explained.needs.get(number) {
                        self.grant(key, needs, need.what);
                    }
                }
            }
        }
    }

    /// A click: the cursor goes to the first line of the code, and znotes shows it.
    fn open_code(&mut self, key: u64, id: u64) {
        let Some(tab) = self.tabs.get(&key) else { return };
        let Some(look) = &tab.look else { return };
        let Some((range, _)) = look.identity.find(id) else { return };
        let Ok(source) = tab.doc.text_range(range) else { return };
        let Some(end) = source.find(['\r', '\n']) else { return };
        let eol = if source[end..].starts_with("\r\n") { 2 } else { 1 };
        // At the top first: that is what stays in its place when the code comes instead of the picture.
        self.put_cursor(tab.doc, range.start);
        self.go_to_code(tab.doc, range.start + utf16_len(&source[..end + eol]));
        if let Some(d) = look.diagrams.get(&id) {
            d.view.focus_text();
        }
    }

    fn zoom_diagram(&mut self, key: u64, id: u64, zoom: Zoom) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let (area, font) = (look.area, look.font);
        let Some(d) = look.diagrams.get_mut(&id) else { return };
        d.zoom(zoom, area);
        if d.layout(area, font) {
            self.send_layer(key);
        }
        self.next_diagrams();
    }

    fn want_diagram(&mut self, tab: u64, act: Act, source: Source) {
        // A copy of a diagram without colors of its own is light.
        let source = Source { dark: source.dark && act == Act::Open, ..source };
        self.want(Wanted { tab, act, source, large: false, quiet: false });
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
                let source = self.source_of(key, language, text);
                return self.want_diagram(key, act, source);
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
        let includes = if language == Language::PlantUml { self.access(key, &text) } else { None };
        let look = self.tabs.get(&key).and_then(|t| t.look.as_ref());
        let view = look.and_then(|l| l.diagrams.values().next()).map(|d| &d.view);
        let dark = view.map_or_else(sheet::is_app_dark, BlockView::is_dark);
        Source { language, dark, text, includes }
    }

    /// Asks for pictures and pixels of the diagrams on the screen, if they are not there.
    pub fn next_diagrams(&mut self) {
        let looks = self.tabs.iter().filter_map(|(key, t)| Some((*key, t.look.as_ref()?)));
        let on_screen = looks.flat_map(|(key, l)| {
            let visible = l.drawn().filter(|d| l.diagrams.get(&d.0).is_some_and(|d| d.view.is_visible()));
            visible.map(move |(id, _, language, text)| (key, id, language, text.clone()))
        });
        let host = self.host;
        let mut moved = Vec::new();
        for (key, id, language, text) in on_screen.collect::<Vec<_>>() {
            if self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()).is_some_and(Look::measure) {
                moved.push(key);
            }
            let source = self.source_of(key, language, text);
            let turn = self.id() as u32;
            let Some(d) = self.text_diagram(key, id) else { continue };
            if d.asked.as_ref() != Some(&source) {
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
        for key in moved {
            self.send_layer(key);
        }
    }

    fn lay_diagram_out(&mut self, key: u64, id: u64) {
        let Some(look) = self.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) else { return };
        let (area, font) = (look.area, look.font);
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

    /// Tests: a button of the first diagram with an error. `before`: an answer that asks for this address is on its way
    /// when the button is pressed.
    pub fn press_diagram(&mut self, key: u64, number: usize, before: Option<&str>) -> Option<()> {
        let (host, turn) = (self.host, self.id() as u32);
        let look = self.tabs.get_mut(&key)?.look.as_mut()?;
        let id = look.drawn().map(|d| d.0).find(|id| look.diagrams.get(id).is_some_and(|d| d.bad.is_some()))?;
        let d = look.diagrams.get_mut(&id)?;
        if let Some(address) = before {
            let needs = Needs { addresses: [Address::written(address)?].into(), ..Needs::default() };
            d.turns.push((turn, d.asked.clone()?));
            let place = Place { tab: key, generation: IN_TEXT, holder: d.holder, turn, language: d.language };
            let answer = Err(Trouble::Include(Problem::Needs(needs)));
            later(host, move |a| a.text_diagram_drawn(place, &answer));
        }
        d.view.press(number);
        Some(())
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
