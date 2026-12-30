//! Diagrams of the page: which blocks of code they are, what is drawn already, and what the page is told.

use crate::diagram_load::{Drawer, Pictured, Source, Trouble};
use crate::diagram_wire::{Backing, Drawing, Fault, Language, Part, Spot, LARGEST_TEXT, MERMAID, PLANTUML};
use crate::includes::{visible, Problem};
use crate::strings::{self, Text};
use crate::tab::quote;
use std::collections::HashMap;
use std::fmt::Write;
use std::sync::Arc;
use znotes_plugin::Host;

/// Pictures kept, in bytes. More of them, and those that were not needed for the longest time are drawn again.
const KEPT: usize = 32 << 20;
/// Of an answer besides the SVG, about.
const OVERHEAD: usize = 1 << 10;

/// The language of a block of code, by the first word after the fence.
pub fn language(name: &str) -> Option<Language> {
    let is = |names: &[&str]| names.iter().any(|n| n.eq_ignore_ascii_case(name));
    match () {
        () if is(&["mermaid"]) => Some(Language::Mermaid),
        () if is(&["plantuml", "puml", "c4plantuml", "uml"]) => Some(Language::PlantUml),
        () => None,
    }
}

pub fn engine(language: Language) -> String {
    match language {
        Language::Mermaid => format!("Mermaid {MERMAID}"),
        Language::PlantUml => format!("PlantUML {PLANTUML}"),
    }
}

/// A place on a page that waits for a picture.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Place {
    pub tab: u64,
    /// The web view: numbers of holders start anew with each.
    pub generation: u64,
    pub holder: u32,
    /// Which request of the holder it is.
    pub turn: u32,
    /// Of the diagram there.
    pub language: Language,
}

/// A picture with its number, the one in its address.
pub type Figure = (u64, Arc<Drawing>);
pub type Answer = Result<Figure, Trouble>;

struct Known {
    answer: Answer,
    used: u64,
}

impl Known {
    /// With the text of its block, which may be long when the answer is only an error.
    fn size(&self, source: &Source) -> usize {
        OVERHEAD
            + source.text.len()
            + self.answer.as_ref().map_or(0, |f| f.1.svg.len() + f.1.spots.len() * size_of::<Spot>())
    }
}

pub struct Diagrams {
    drawer: Drawer,
    known: HashMap<Source, Known>,
    /// Being drawn, or waiting for it: by the number of the job.
    asked: HashMap<u64, (Source, Vec<Place>)>,
    /// Numbers of jobs and pictures, and the clock of `Known::used`.
    last: u64,
}

impl Diagrams {
    pub fn new(drawer: Drawer) -> Diagrams {
        Diagrams { drawer, known: HashMap::new(), asked: HashMap::new(), last: 0 }
    }

    fn next(&mut self) -> u64 {
        self.last += 1;
        self.last
    }

    /// `None`: the answer comes later, through `drawn`.
    pub fn ask(&mut self, place: Place, source: Source) -> Option<Answer> {
        // What the same place wanted before is not needed any more. A picture that is being drawn already will do for a
        // while: somebody who types must see something.
        let same = |p: &Place| (p.tab, p.generation, p.holder) == (place.tab, place.generation, place.holder);
        let drawer = &self.drawer;
        self.asked.retain(|job, (_, places)| !(places.iter().all(same) && drawer.forget(*job)));
        let now = self.next();
        if let Some(known) = self.known.get_mut(&source) {
            known.used = now;
            return Some(known.answer.clone());
        }
        if source.text.len() > LARGEST_TEXT {
            let failure = crate::diagram_wire::Failure::new(Fault::Limit, 0, "");
            return Some(Err(Trouble::Failed(failure)));
        }
        if let Some((_, places)) = self.asked.values_mut().find(|a| a.0 == source) {
            places.push(place);
            return None;
        }
        self.asked.insert(now, (source.clone(), vec![place]));
        self.drawer.draw(now, source);
        None
    }

    /// The drawer has finished a job: who waits for it.
    pub fn drawn(&mut self, job: u64, result: Result<Drawing, Trouble>) -> (Vec<Place>, Answer) {
        let used = self.next();
        let answer = result.map(|d| (used, Arc::new(d)));
        let Some((source, places)) = self.asked.remove(&job) else { return (Vec::new(), answer) };
        // A program that did not start may do it the next time. All the rest would be the same again.
        if !matches!(answer, Err(Trouble::NoProcess(_))) {
            self.known.insert(source, Known { answer: answer.clone(), used });
            self.make_room();
        }
        (places, answer)
    }

    fn make_room(&mut self) {
        let mut size: usize = self.known.iter().map(|(s, k)| k.size(s)).sum();
        if size <= KEPT {
            return;
        }
        let mut old: Vec<(u64, Source)> = self.known.iter().map(|(s, k)| (k.used, s.clone())).collect();
        old.sort_unstable_by_key(|o| o.0);
        // The newest stays in any case.
        old.pop();
        for (_, source) in old {
            if size <= KEPT / 2 {
                break;
            }
            size -= self.known.remove(&source).map_or(0, |k| k.size(&source));
        }
    }

    /// Pixels of a picture, by the processes that draw.
    pub fn raster(&self, language: Language, part: Part, done: Pictured) {
        self.drawer.raster(language, part, done);
    }

    pub fn svg(&self, number: u64) -> Option<Arc<Drawing>> {
        self.known.values().filter_map(|k| k.answer.as_ref().ok()).find(|f| f.0 == number).map(|f| f.1.clone())
    }

    /// Places of this generation are gone, but for the holders that `stays` knows. What only they wanted is not drawn.
    pub fn forget_places(&mut self, tab: u64, generation: u64, stays: impl Fn(u32) -> bool) {
        let drawer = &self.drawer;
        self.asked.retain(|job, (_, places)| {
            places.retain(|p| (p.tab, p.generation) != (tab, generation) || stays(p.holder));
            !places.is_empty() || !drawer.forget(*job)
        });
    }

    /// The tab is closed.
    pub fn forget_tab(&mut self, tab: u64) {
        let drawer = &self.drawer;
        self.asked.retain(|job, (_, places)| {
            places.retain(|p| p.tab != tab);
            !places.is_empty() || !drawer.forget(*job)
        });
        self.forget_includes(tab);
    }

    /// What a tab may include has changed.
    pub fn forget_includes(&mut self, tab: u64) {
        self.known.retain(|s, _| s.includes.as_ref().is_none_or(|a| a.tab != tab));
    }

    /// The user wants to try again.
    pub fn forget_troubles(&mut self) {
        self.known.retain(|_, k| k.answer.is_ok());
    }
}

// ---- What the page is told -----------------------------------------------------------------------------------

/// Names of the engine for the kinds people use most.
const KINDS: [(&str, &Text); 12] = [
    ("sequence", &strings::SEQUENCE_DIAGRAM),
    ("flowchart-v2", &strings::FLOWCHART),
    ("classDiagram", &strings::CLASS_DIAGRAM),
    ("stateDiagram", &strings::STATE_DIAGRAM),
    ("er", &strings::ER_DIAGRAM),
    ("c4", &strings::C4_DIAGRAM),
    ("gantt", &strings::GANTT_CHART),
    ("pie", &strings::PIE_CHART),
    ("mindmap", &strings::MIND_MAP),
    ("timeline", &strings::TIMELINE),
    ("journey", &strings::USER_JOURNEY),
    ("gitGraph", &strings::GIT_GRAPH),
];

/// Of all warnings of the engine only these say that the picture is not what the author meant.
const WARNINGS: [(&str, &Text); 4] = [
    ("ELK_NOT_INSTALLED", &strings::NO_ELK),
    ("ICON_NOT_RENDERED", &strings::NO_ICON),
    ("MATH_NOT_RENDERED", &strings::NO_MATH),
    ("LAYOUT_UNKNOWN", &strings::NO_LAYOUT),
];

/// Why there is no picture, in the words for the user.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Explained {
    /// Empty when something has to be allowed.
    pub reason: String,
    /// The line of the text it is about, from 1, and how `reason` starts with it: that is a link. 0: there is none.
    pub line: u32,
    pub at: String,
    pub needs: Vec<Need>,
}

/// What the user can allow, with the button for that.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Need {
    /// `files` or `web`.
    pub what: &'static str,
    pub text: String,
    pub button: String,
    pub list: Vec<String>,
}

pub fn explain(host: Host, trouble: &Trouble) -> Explained {
    if let Trouble::Include(Problem::Needs(needs)) = trouble {
        let files = needs.files.iter().map(|f| visible(&f.to_string_lossy())).collect();
        let addresses = needs.addresses.iter().map(|a| visible(&a.to_string())).collect();
        let all: [(_, _, _, Vec<String>); 2] = [
            (
                "files",
                if needs.picture { &strings::PICTURE_OUTSIDE } else { &strings::OTHER_FILES },
                &strings::ALLOW,
                files,
            ),
            ("web", &strings::WEB_FILES, &strings::LOAD, addresses),
        ];
        let needs = all.into_iter().filter(|n| !n.3.is_empty()).map(|(what, text, button, list)| Need {
            what,
            text: text.get(host).into_owned(),
            button: button.get(host).into_owned(),
            list,
        });
        return Explained { reason: String::new(), line: 0, at: String::new(), needs: needs.collect() };
    }
    let reason = reason(host, trouble);
    match trouble {
        Trouble::Failed(f) if f.line > 0 => {
            let at = strings::DIAGRAM_LINE.with(host, &f.line.to_string());
            // A line of an included file is not in the text.
            let line = if f.file == 0 { f.line } else { 0 };
            Explained { reason: format!("{at}: {reason}"), line, at, needs: Vec::new() }
        }
        _ => Explained { reason, line: 0, at: String::new(), needs: Vec::new() },
    }
}

/// What stands under a picture.
pub fn captions(host: Host, d: &Drawing) -> Vec<String> {
    let mut out = Vec::new();
    if d.shown.1 > d.shown.0 {
        let shown = strings::SHOWN_OF.with(host, &d.shown.0.to_string());
        out.push(shown.replacen("{}", &d.shown.1.to_string(), 1));
    }
    let warnings = WARNINGS.iter().filter(|w| d.warnings.iter().any(|d| d.code == w.0));
    out.extend(warnings.map(|w| w.1.get(host).into_owned()));
    out
}

/// JavaScript that gives a holder its answer. Texts from a document or from the engine go as strings, and page.js puts
/// them on the page as text.
pub fn call(host: Host, place: Place, answer: &Answer) -> String {
    let mut js = format!("zn.drawn({}, {}, {{ engine: ", place.holder, place.turn);
    quote(&engine(place.language), &mut js);
    let mut add = |name: &str, text: &str| {
        let _ = write!(js, ", {name}: ");
        quote(text, &mut js);
    };
    match answer {
        Ok((number, d)) => {
            add("label", &label(host, d));
            let back = match d.backing {
                Backing::App => "",
                Backing::Light => "light",
                Backing::Dark => "dark",
            };
            add("back", back);
            let _ = write!(js, ", number: {number}, width: {}, height: {}, captions: [", d.size.0, d.size.1);
            for text in captions(host, d) {
                quote(&text, &mut js);
                js.push(',');
            }
            js.push(']');
            map(&d.spots, &mut js);
        }
        Err(trouble) => {
            let Explained { reason, line, at, needs } = explain(host, trouble);
            add("error", &reason);
            add("at", &at);
            add("old", &strings::OLD_DIAGRAM.get(host));
            let _ = write!(js, ", line: {line}, needs: [");
            for Need { what, text, button, list } in needs {
                let _ = write!(js, "{{ what: '{what}', text: ");
                quote(&text, &mut js);
                js.push_str(", button: ");
                quote(&button, &mut js);
                js.push_str(", list: [");
                for one in list {
                    quote(&one, &mut js);
                    js.push(',');
                }
                js.push_str("] }, ");
            }
            js.push(']');
        }
    }
    js.push_str(" })");
    js
}

/// `spots` and `links`, as `partAt` of page.js takes them.
fn map(spots: &[Spot], js: &mut String) {
    let mut links: Vec<&str> = Vec::new();
    js.push_str(", spots: [");
    for Spot { area: [x, y, w, h], line, link, hides } in spots {
        let link = link.as_deref().map(|l| {
            // As few as `MOST_LINKS` of diagram_map.rs.
            links.iter().position(|known| *known == l).unwrap_or_else(|| {
                links.push(l);
                links.len() - 1
            })
        });
        let link = link.map_or(-1, |l| l as i64);
        let _ = write!(js, "[{x:.1},{y:.1},{w:.1},{h:.1},{line},{link},{hides:.2}],");
    }
    js.push_str("], links: [");
    for link in links {
        quote(link, js);
        js.push(',');
    }
    js.push(']');
}

/// The kind and the title, for VoiceOver.
pub fn label(host: Host, d: &Drawing) -> String {
    let kind = match KINDS.iter().find(|k| k.0 == d.kind) {
        Some((_, name)) => name.get(host).into_owned(),
        None => strings::OTHER_DIAGRAM.with(host, &d.kind),
    };
    if d.title.is_empty() {
        kind
    } else {
        format!("{kind}: {}", d.title)
    }
}

pub fn reason(host: Host, trouble: &Trouble) -> String {
    let text = match trouble {
        Trouble::Failed(f) => match f.fault {
            Fault::Text if !f.message.is_empty() => return f.message.clone(),
            Fault::Text | Fault::Engine => &strings::ENGINE_FAILED,
            Fault::Kind => &strings::UNKNOWN_DIAGRAM,
            Fault::Limit => &strings::LARGE_DIAGRAM,
            Fault::Missing | Fault::Asked | Fault::Circle => return strings::NOT_LOADED.with(host, &f.message),
        },
        Trouble::Include(problem) => return included(host, problem),
        Trouble::TooLong => &strings::SLOW_DIAGRAM,
        Trouble::BadLink => &strings::BAD_DIAGRAM_ADDRESS,
        Trouble::NoProcess(_) => &strings::NO_DIAGRAM_PROGRAM,
        Trouble::NoAnswer => &strings::NO_DIAGRAM_ANSWER,
    };
    text.get(host).into_owned()
}

fn included(host: Host, problem: &Problem) -> String {
    let (text, name) = match problem {
        Problem::Needs(needs) if needs.files.is_empty() => (&strings::WEB_FILES, ""),
        Problem::Needs(needs) if needs.picture => (&strings::PICTURE_OUTSIDE, ""),
        Problem::Needs(_) => (&strings::OTHER_FILES, ""),
        Problem::NotSaved => (&strings::SAVE_TO_INCLUDE, ""),
        Problem::NoFile(name) => (&strings::NO_FILE, &**name),
        Problem::NotAFile(name) => (&strings::NOT_A_FILE, &**name),
        Problem::Closed(name) => (&strings::CLOSED_FILE, &**name),
        Problem::TooLarge(name) => (&strings::LARGE_FILE, &**name),
        Problem::TooMuch(name) => (&strings::MANY_FILES, &**name),
        Problem::BadAddress(address) => (&strings::BAD_ADDRESS, &**address),
        Problem::BuiltAddress(address) => (&strings::BUILT_ADDRESS, &**address),
        Problem::BuiltPath(path) => (&strings::BUILT_PATH, &**path),
        Problem::NotLoaded(address) => (&strings::NO_ANSWER_FROM, &**address),
        Problem::Circle(name) => (&strings::CIRCLE, &**name),
        Problem::Nonsense => (&strings::NO_DIAGRAM_ANSWER, ""),
    };
    text.with(host, &visible(name))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::{channel, Receiver};
    use std::sync::Mutex;

    /// Nothing is drawn: the program is not there, and answers are given by hand.
    fn diagrams() -> (Diagrams, Receiver<u64>) {
        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        let done = Arc::new(move |job, _: Result<Drawing, Trouble>| tx.lock().unwrap().send(job).is_ok());
        (Diagrams::new(Drawer::new("/no/such/program".into(), done)), rx)
    }

    fn source(text: &str) -> Source {
        Source { language: Language::Mermaid, dark: false, text: text.into(), includes: None }
    }

    fn place(tab: u64, holder: u32, turn: u32) -> Place {
        Place { tab, generation: 1, holder, turn, language: Language::Mermaid }
    }

    fn drawing(size: usize) -> Drawing {
        let (kind, title) = (String::new(), String::new());
        let svg = "x".repeat(size);
        Drawing {
            svg,
            size: (1.0, 1.0),
            backing: Backing::App,
            shown: (1, 1),
            kind,
            title,
            warnings: vec![],
            spots: vec![],
        }
    }

    #[test]
    fn languages() {
        assert!(["mermaid", "Mermaid"].iter().all(|n| language(n) == Some(Language::Mermaid)));
        assert!(["plantuml", "PlantUML", "puml", "c4plantuml", "UML"]
            .iter()
            .all(|n| language(n) == Some(Language::PlantUml)));
        assert!(["", "mermaid2", "js", "umlx", "c4"].iter().all(|n| language(n).is_none()));
    }

    #[test]
    fn the_same_diagram_is_drawn_once() {
        let (mut d, _rx) = diagrams();
        assert!(d.ask(place(1, 1, 1), source("a")).is_none() && d.ask(place(2, 1, 1), source("a")).is_none());
        let job = *d.asked.keys().next().unwrap();
        assert_eq!(d.asked.len(), 1);
        let (places, answer) = d.drawn(job, Ok(drawing(3)));
        assert_eq!(places, [place(1, 1, 1), place(2, 1, 1)]);
        let number = answer.unwrap().0;
        assert_eq!(d.ask(place(3, 1, 1), source("a")).unwrap().unwrap().0, number);
        assert_eq!(d.svg(number).unwrap().svg, "xxx");
        assert!(d.svg(number + 1).is_none());
        // Another theme is another picture.
        assert!(d.ask(place(3, 1, 2), Source { dark: true, ..source("a") }).is_none());
    }

    #[test]
    fn a_place_that_is_gone_gets_nothing() {
        let (mut d, _rx) = diagrams();
        assert!(d.ask(place(1, 1, 1), source("a")).is_none() && d.ask(place(1, 2, 2), source("a")).is_none());
        assert!(d.ask(place(2, 1, 3), source("a")).is_none());
        d.forget_places(1, 1, |holder| holder == 2);
        let job = *d.asked.keys().next().unwrap();
        assert_eq!(d.asked[&job].1, [place(1, 2, 2), place(2, 1, 3)]);
        d.forget_places(1, 1, |_| false);
        assert_eq!(d.drawn(job, Ok(drawing(1))).0, [place(2, 1, 3)]);
    }

    #[test]
    fn troubles_are_remembered_until_the_user_asks_again() {
        let (mut d, _rx) = diagrams();
        let mut trouble = |trouble: Trouble| {
            d.forget_troubles();
            assert!(d.ask(place(1, 1, 1), source("a")).is_none());
            let job = *d.asked.keys().max().unwrap();
            assert_eq!(d.drawn(job, Err(trouble)).0, [place(1, 1, 1)]);
            d.known.contains_key(&source("a"))
        };
        assert!(trouble(Trouble::TooLong) && trouble(Trouble::NoAnswer));
        assert!(!trouble(Trouble::NoProcess("x".into())), "the next time it may start");
        let long = source(&"a".repeat(LARGEST_TEXT + 1));
        assert!(matches!(d.ask(place(1, 1, 1), long), Some(Err(Trouble::Failed(f))) if f.fault == Fault::Limit));
    }

    #[test]
    fn old_pictures_make_room() {
        let (mut d, _rx) = diagrams();
        let mut numbers = Vec::new();
        for i in 0..5 {
            assert!(d.ask(place(1, i, 1), source(&i.to_string())).is_none());
            let job = *d.asked.keys().next().unwrap();
            numbers.push(d.drawn(job, Ok(drawing(KEPT / 4 - 2 * OVERHEAD))).1.unwrap().0);
            // The first is used all the time.
            assert!(d.ask(place(2, 0, i), source("0")).unwrap().is_ok());
        }
        let size: usize = d.known.iter().map(|(s, k)| k.size(s)).sum();
        assert!(size <= KEPT && d.svg(numbers[0]).is_some() && d.svg(numbers[4]).is_some());
        assert!(d.svg(numbers[1]).is_none());
    }

    #[test]
    fn texts_with_errors_make_room_too() {
        let (mut d, _rx) = diagrams();
        let long = "a".repeat(LARGEST_TEXT - 10);
        for i in 0..KEPT / LARGEST_TEXT * 2 {
            assert!(d.ask(place(1, 1, i as u32), source(&format!("{i}{long}"))).is_none());
            let job = *d.asked.keys().next().unwrap();
            let _ = d.drawn(job, Err(Trouble::TooLong));
            assert!(d.known.keys().map(|s| s.text.len()).sum::<usize>() <= KEPT);
        }
    }

    #[test]
    fn a_closed_tab_waits_for_nothing() {
        let (mut d, _rx) = diagrams();
        assert!(d.ask(place(1, 1, 1), source("a")).is_none() && d.ask(place(2, 1, 1), source("a")).is_none());
        d.forget_tab(1);
        assert_eq!(d.asked.values().next().unwrap().1, [place(2, 1, 1)]);
        assert_eq!(d.drawn(99, Ok(drawing(1))).0, []);
    }
}
