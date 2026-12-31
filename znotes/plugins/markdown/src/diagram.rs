//! Diagrams of the page: which blocks of code they are, what is drawn already, and what the page is told.

use crate::address::Address;
use crate::diagram_load::{Drawer, Pictured, Source, Trouble};
use crate::diagram_wire::{
    Backing, Drawing, Failure, Fault, Language, Part, Spot, View, ViewKind, LARGEST_TEXT, MERMAID, PLANTUML,
};
use crate::includes::{visible, Needs, Problem};
use crate::strings::{self, Text};
use crate::structurizr_says::{Says, NEXT};
use crate::tab::quote;
use crate::views;
use std::collections::HashMap;
use std::fmt::Write;
use std::sync::Arc;
use znotes_plugin::Host;

/// Pictures kept, in bytes. More of them, and those that were not needed for the longest time are drawn again.
const KEPT: usize = 32 << 20;
/// Of an answer besides the SVG, about.
const OVERHEAD: usize = 1 << 10;

/// The version of the language that `znotes-diagram` reads.
const STRUCTURIZR: &str = "5.0.3";

/// The language of a block of code, by the first word after the fence.
pub fn language(name: &str) -> Option<Language> {
    let is = |names: &[&str]| names.iter().any(|n| n.eq_ignore_ascii_case(name));
    match () {
        () if is(&["mermaid"]) => Some(Language::Mermaid),
        () if is(&["plantuml", "puml", "c4plantuml", "uml"]) => Some(Language::PlantUml),
        () if is(&["structurizr", "structurizr-dsl"]) => Some(Language::Structurizr),
        () => None,
    }
}

pub fn engine(language: Language) -> String {
    match language {
        Language::Mermaid => format!("Mermaid {MERMAID}"),
        Language::PlantUml => format!("PlantUML {PLANTUML}"),
        Language::Structurizr => format!("Structurizr DSL {STRUCTURIZR}"),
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
        let of_trouble = |trouble: &Trouble| if let Trouble::Failed(f) = trouble { f.message.len() } else { 0 };
        let own = match &self.answer {
            Ok((_, drawing)) => drawing.svg.len() + drawing.spots.len() * size_of::<Spot>(),
            Err(Trouble::At(_, trouble)) => of_trouble(trouble),
            Err(trouble) => of_trouble(trouble),
        };
        OVERHEAD + source.text.len() + own + views::of(&self.answer).iter().map(View::size).sum::<usize>()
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
            let failure = Failure::new(Fault::Limit, 0, "");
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

/// The same for the views of Structurizr, also in the list above the picture.
fn kind_of_view(kind: ViewKind) -> &'static Text {
    match kind {
        ViewKind::Landscape => &strings::VIEW_LANDSCAPE,
        ViewKind::Context => &strings::VIEW_CONTEXT,
        ViewKind::Container => &strings::VIEW_CONTAINERS,
        ViewKind::Component => &strings::VIEW_COMPONENTS,
        ViewKind::Dynamic => &strings::VIEW_DYNAMIC,
        ViewKind::Deployment => &strings::VIEW_DEPLOYMENT,
        ViewKind::Filtered => &strings::VIEW_FILTERED,
        ViewKind::Custom => &strings::VIEW_CUSTOM,
        ViewKind::Image => &strings::VIEW_IMAGE,
    }
}

/// A view in a list or a menu: its kind, name and key, as text.
pub fn view_label(host: Host, view: &View) -> String {
    let mut out = kind_of_view(view.kind).get(host).into_owned();
    if !view.name.is_empty() {
        let _ = write!(out, ": {}", visible(&view.name));
    }
    if !view.key.is_empty() {
        let _ = write!(out, " ({})", visible(&view.key));
    }
    if view.made {
        let _ = write!(out, " — {}", strings::VIEW_MADE.get(host));
    }
    out
}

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
    /// `files`, `web` or `icons`: see `App::grant`.
    pub what: &'static str,
    pub text: String,
    pub button: String,
    pub list: Vec<String>,
}

/// What can be allowed under a picture that is drawn without its theme or icons.
pub fn offers(host: Host, d: &Drawing) -> Vec<Need> {
    asks(host, &d.lacks.needs, &strings::STYLE_FILES, &strings::WEB_STYLES)
}

/// `of_files`, `of_web`: what stands before the lists.
fn asks(host: Host, needs: &Needs, of_files: &'static Text, of_web: &'static Text) -> Vec<Need> {
    let files = needs.files.iter().map(|f| visible(&f.to_string_lossy()));
    let files = files.chain(needs.folders.iter().map(|f| visible(&f.join("").to_string_lossy()))).collect();
    let addresses = |all: &mut dyn Iterator<Item = &Address>| all.map(|a| visible(a.as_str())).collect();
    let web = addresses(&mut needs.addresses.iter().chain(needs.icons.difference(&needs.addresses)));
    let all: [(_, _, _, Vec<String>); 3] = [
        ("files", of_files, &strings::ALLOW, files),
        ("web", of_web, &strings::LOAD, web),
        ("icons", &strings::THEME_ICONS, &strings::LOAD, addresses(&mut needs.of_themes.iter())),
    ];
    let needs = all.into_iter().filter(|n| !n.3.is_empty()).map(|(what, text, button, list)| Need {
        what,
        text: text.get(host).into_owned(),
        button: button.get(host).into_owned(),
        list,
    });
    needs.collect()
}

pub fn explain(host: Host, trouble: &Trouble) -> Explained {
    if let Trouble::Include(Problem::Needs(needs)) = trouble {
        let files = if needs.picture { &strings::PICTURE_OUTSIDE } else { &strings::OTHER_FILES };
        let needs = asks(host, needs, files, &strings::WEB_FILES);
        return Explained { reason: String::new(), line: 0, at: String::new(), needs };
    }
    let reason = reason(host, trouble);
    match trouble {
        Trouble::Failed(f) if f.line > 0 => {
            let at = strings::DIAGRAM_LINE.with(host, &f.line.to_string());
            // A line of an included file is not in the text.
            let line = if f.file == 0 { f.line } else { 0 };
            Explained { reason: format!("{at}: {reason}"), line, at, needs: Vec::new() }
        }
        Trouble::At(spot, _) => {
            let at = strings::DIAGRAM_LINE.with(host, &spot.line.to_string());
            let file = spot.file.as_ref().map(|(name, line)| format!("{}:{line}: ", visible(name)));
            let reason = format!("{at}: {}{reason}", file.unwrap_or_default());
            Explained { reason, line: spot.line, at, needs: Vec::new() }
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
    out.extend(d.warnings.iter().filter_map(|w| said(host, &w.code, &w.text)));
    out.extend(d.lacks.problems.iter().map(|p| included(host, p)));
    out
}

/// JavaScript that gives a holder its answer. Texts from a document or from the engine go as strings, and page.js puts
/// them on the page as text. `view`: the one that the user has chosen there.
pub fn call(host: Host, place: Place, answer: &Answer, view: Option<u64>) -> String {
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
            js.push_str("], offers: ");
            put_needs(&offers(host, d), &mut js);
            map(&d.spots, &mut js);
        }
        Err(trouble) => {
            let Explained { reason, line, at, needs } = explain(host, trouble);
            add("error", &reason);
            add("at", &at);
            add("old", &strings::OLD_DIAGRAM.get(host));
            let _ = write!(js, ", line: {line}, needs: ");
            put_needs(&needs, &mut js);
        }
    }
    let views = views::of(answer);
    let _ = write!(js, ", view: {}, views: [", views::shown(views, view));
    // There is nothing to choose from one.
    for view in views.iter().filter(|_| views.len() > 1) {
        quote(&view_label(host, view), &mut js);
        js.push(',');
    }
    js.push_str("] })");
    js
}

fn put_needs(needs: &[Need], js: &mut String) {
    js.push('[');
    for Need { what, text, button, list } in needs {
        let _ = write!(js, "{{ what: '{what}', text: ");
        quote(text, js);
        js.push_str(", button: ");
        quote(button, js);
        js.push_str(", list: [");
        for one in list {
            quote(one, js);
            js.push(',');
        }
        js.push_str("] }, ");
    }
    js.push(']');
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
    // Mermaid has other names than Structurizr.
    let of_view = || ViewKind::ALL.into_iter().find(|k| k.name() == d.kind).map(kind_of_view);
    let kind = match KINDS.iter().find(|k| k.0 == d.kind).map(|k| k.1).or_else(of_view) {
        Some(name) => name.get(host).into_owned(),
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
        Trouble::Failed(f) if !f.code.is_empty() => {
            return said(host, &f.code, &f.message).unwrap_or_else(|| strings::ENGINE_FAILED.get(host).into_owned());
        }
        Trouble::Failed(f) => match f.fault {
            Fault::Text if !f.message.is_empty() => return f.message.clone(),
            Fault::Text | Fault::Engine => &strings::ENGINE_FAILED,
            Fault::Kind => &strings::UNKNOWN_DIAGRAM,
            Fault::Limit => &strings::LARGE_DIAGRAM,
            Fault::Missing | Fault::Asked | Fault::Circle => return strings::NOT_LOADED.with(host, &f.message),
        },
        Trouble::Include(problem) => return included(host, problem),
        Trouble::OfView(_, trouble) | Trouble::At(_, trouble) => return reason(host, trouble),
        Trouble::TooLong => &strings::SLOW_DIAGRAM,
        Trouble::BadLink => &strings::BAD_DIAGRAM_ADDRESS,
        Trouble::NotStructurizr => &strings::NOT_STRUCTURIZR,
        Trouble::NoProcess(_) => &strings::NO_DIAGRAM_PROGRAM,
        Trouble::NoAnswer => &strings::NO_DIAGRAM_ANSWER,
    };
    text.get(host).into_owned()
}

/// What `znotes-diagram` has to say about a text of Structurizr. `None`: znotes has no such text.
fn said(host: Host, code: &str, values: &str) -> Option<String> {
    let says = Says::ALL.iter().find(|s| s.code() == code)?;
    Some(fill(&text_of(*says).get(host), values))
}

/// A value may have `{}` in it: nothing is put there.
fn fill(text: &str, values: &str) -> String {
    let mut values = values.split(NEXT);
    let mut parts = text.split("{}");
    let mut out = parts.next().unwrap_or_default().to_string();
    for part in parts {
        out += &visible(values.next().unwrap_or_default());
        out += part;
    }
    out
}

fn text_of(says: Says) -> &'static Text {
    match says {
        Says::NoWorkspace => &strings::DSL_NO_WORKSPACE,
        Says::Unexpected => &strings::DSL_UNEXPECTED,
        Says::Expected => &strings::DSL_EXPECTED,
        Says::TooManyWords => &strings::DSL_TOO_MANY_WORDS,
        Says::Twice => &strings::DSL_TWICE,
        Says::NotClosed => &strings::DSL_NOT_CLOSED,
        Says::TextNotClosed => &strings::DSL_TEXT_NOT_CLOSED,
        Says::Exists => &strings::DSL_EXISTS,
        Says::NotFound => &strings::DSL_NOT_FOUND,
        Says::NotFoundAfter => &strings::DSL_NOT_FOUND_AFTER,
        Says::NoInstances => &strings::DSL_NO_INSTANCES,
        Says::NothingFound => &strings::DSL_NOTHING_FOUND,
        Says::WrongName => &strings::DSL_WRONG_NAME,
        Says::WrongKey => &strings::DSL_WRONG_KEY,
        Says::WrongValue => &strings::DSL_WRONG_VALUE,
        Says::RelationExists => &strings::DSL_RELATION_EXISTS,
        Says::ParentAndChild => &strings::DSL_PARENT_AND_CHILD,
        Says::NotPermitted => &strings::DSL_NOT_PERMITTED,
        Says::NotRelated => &strings::DSL_NOT_RELATED,
        Says::NoGroupSeparator => &strings::DSL_NO_GROUP_SEPARATOR,
        Says::NotSupported => &strings::DSL_NOT_SUPPORTED,
        Says::Removed => &strings::DSL_REMOVED,
        Says::NotASystem => &strings::DSL_NOT_A_SYSTEM,
        Says::NotAContainer => &strings::DSL_NOT_A_CONTAINER,
        Says::NotASystemOrContainer => &strings::DSL_NOT_A_SYSTEM_OR_CONTAINER,
        Says::NotABase => &strings::DSL_NOT_A_BASE,
        Says::NotInThisView => &strings::DSL_NOT_IN_THIS_VIEW,
        Says::IsTheSubject => &strings::DSL_IS_THE_SUBJECT,
        Says::NoExpression => &strings::DSL_NO_EXPRESSION,
        Says::NoSuchView => &strings::DSL_NO_SUCH_VIEW,
        Says::NoSuchKey => &strings::DSL_NO_SUCH_KEY,
        Says::NoKeys => &strings::DSL_NO_KEYS,
        Says::EmptyView => &strings::DSL_EMPTY_VIEW,
        Says::Nothing => &strings::DSL_NOTHING,
        Says::TooDeep => &strings::DSL_TOO_DEEP,
        Says::TooManyElements => &strings::DSL_TOO_MANY_ELEMENTS,
        Says::TooManyRelations => &strings::DSL_TOO_MANY_RELATIONS,
        Says::TooManyViews => &strings::DSL_TOO_MANY_VIEWS,
        Says::TooManySteps => &strings::DSL_TOO_MANY_STEPS,
        Says::TooManyChanges => &strings::DSL_TOO_MANY_CHANGES,
        Says::TooLongText => &strings::DSL_TOO_LONG_TEXT,
        Says::TooLongValues => &strings::DSL_TOO_LONG_VALUES,
        Says::TooManyIncludes => &strings::DSL_TOO_MANY_INCLUDES,
        Says::Incomplete => &strings::DSL_INCOMPLETE,
        Says::NoStyle => &strings::DSL_NO_STYLE,
        Says::NoColor => &strings::DSL_NO_COLOR,
        Says::NoNumber => &strings::DSL_NO_NUMBER,
        Says::Foreign => &strings::DSL_FOREIGN,
        Says::NoIcons => &strings::NO_ICON,
        Says::BadTheme => &strings::DSL_BAD_THEME,
    }
}

fn included(host: Host, problem: &Problem) -> String {
    let (text, name) = match problem {
        Problem::Needs(needs) if needs.files.is_empty() && needs.folders.is_empty() => (&strings::WEB_FILES, ""),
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
        Problem::OwnFolder(name) => (&strings::OWN_FOLDER, &**name),
        Problem::LinkInFolder(name) => (&strings::LINK_IN_FOLDER, &**name),
        Problem::LargeFolder(name) => (&strings::LARGE_FOLDER, &**name),
        Problem::DiskFromWeb(name) => (&strings::DISK_FROM_WEB, &**name),
        Problem::BadIcon(name) => (&strings::BAD_ICON, &**name),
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
        Source { language: Language::Mermaid, dark: false, text: text.into(), includes: None, view: None, key: None }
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
            views: Default::default(),
            spots: vec![],
            wanted: vec![],
            lacks: Default::default(),
        }
    }

    #[test]
    fn languages() {
        assert!(["mermaid", "Mermaid"].iter().all(|n| language(n) == Some(Language::Mermaid)));
        assert!(["plantuml", "PlantUML", "puml", "c4plantuml", "UML"]
            .iter()
            .all(|n| language(n) == Some(Language::PlantUml)));
        assert!(["structurizr", "Structurizr-DSL"].iter().all(|n| language(n) == Some(Language::Structurizr)));
        assert!(["", "mermaid2", "js", "umlx", "c4", "dsl", "structurizr-json"].iter().all(|n| language(n).is_none()));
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
        // Another theme is another picture, and so is another view.
        assert!(d.ask(place(3, 1, 2), Source { dark: true, ..source("a") }).is_none());
        assert!(d.ask(place(4, 1, 1), Source { view: Some(1), ..source("a") }).is_none());
        assert!(d.ask(place(5, 1, 1), Source { view: Some(2), ..source("a") }).is_none());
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
    fn lists_of_views_make_room_too() {
        let (mut d, _rx) = diagrams();
        let one = |id: u64| View {
            id,
            kind: ViewKind::Container,
            name: "Ж".repeat(80),
            key: "k".repeat(80),
            made: false,
            first: id == 0,
        };
        let views = || -> crate::diagram_wire::Views { (0..500).map(one).collect() };
        // 300 blocks: a list of each is as long as it may be, and every other one has an error.
        for i in 0..300 {
            assert!(d.ask(place(1, i, 1), source(&i.to_string())).is_none());
            let job = *d.asked.keys().next().unwrap();
            let answer = match i % 3 {
                0 => Err(Trouble::OfView(views(), Box::new(Trouble::TooLong))),
                1 => Ok(Drawing { views: views(), ..drawing(1) }),
                _ => Err(Trouble::Failed(Failure { views: views(), ..Failure::new(Fault::Text, 1, "x") })),
            };
            let _ = d.drawn(job, answer);
            let names = |k: &Known| views::of(&k.answer).len() * (size_of::<View>() + 240);
            assert!(d.known.values().map(names).sum::<usize>() <= KEPT);
        }
        assert!(d.known.len() < 300);
    }

    #[test]
    fn values_are_put_once() {
        assert_eq!(fill("a {} b {} c", "{}\u{1f}x"), "a {} b x c");
        assert_eq!(fill("a {} b {}", "1"), "a 1 b ");
        assert_eq!(fill("no", "1\u{1f}2"), "no");
        assert_eq!(fill("{}", "a\u{202e}b\n<i>"), "a\\u{202e}b\\u{a}<i>");
        for says in Says::ALL {
            let text = text_of(*says);
            assert!(!text.en.is_empty(), "{says:?}");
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
