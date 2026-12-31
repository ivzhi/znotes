//! The grammar. Every line is a statement of the block it stands in, and there is a stack of blocks instead of recursion.

use super::model::{At, Deployed, Element, Group, Implied, Kind, Model, Named, Relation};
use super::styles::{self, Dash, Look, Scheme, Styles};
use super::*;
use crate::diagram_wire::{ViewKind, LARGEST_FILES, MOST_LINKS, MOST_VIEWS};
use crate::structurizr_lines::{lines, words, Line, Values, DEEPEST_INCLUDE, LONGEST_PATH};
use crate::structurizr_text::is_remark;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Direction {
    #[default]
    Down,
    Up,
    Right,
    Left,
}

/// `include` or `exclude`. What it means is found out when the view is drawn.
#[derive(Debug)]
pub struct Pick {
    pub line: u32,
    pub is_in: bool,
    pub what: Vec<String>,
}

/// Of `dynamic`. What it means is found out when the view is drawn.
#[derive(Debug)]
pub enum Step {
    /// `{` of steps that are parallel to what comes after them, and its `}`.
    Start,
    End,
    Is {
        line: u32,
        words: Vec<String>,
    },
}

/// What `filtered` takes from another view.
#[derive(Debug)]
pub struct Filter {
    /// In `Work::views`. That one is not in the list.
    pub base: usize,
    /// Do those with the tags stay, or do they go?
    pub is_in: bool,
    pub tags: Vec<Rc<str>>,
}

#[derive(Debug)]
pub struct View {
    pub kind: ViewKind,
    /// 0: Structurizr makes it itself.
    pub line: u32,
    pub key: String,
    pub title: String,
    pub description: String,
    /// What it is about: an element, an environment, and the words of the author.
    pub subject: Option<usize>,
    pub environment: Option<usize>,
    pub words: Vec<String>,
    pub direction: Direction,
    /// Of `autoLayout`: between ranks, and between elements of one rank.
    pub ranks: Option<u16>,
    pub gaps: Option<u16>,
    pub is_first: bool,
    pub is_made: bool,
    pub picks: Vec<Pick>,
    pub steps: Vec<Step>,
    pub filter: Option<Filter>,
    /// It is in the list, but it cannot be drawn.
    pub trouble: Option<Wrong>,
}

/// A file that is included: its text goes in the place of the line that includes it.
#[derive(Debug)]
struct Included {
    file: u32,
    /// The line of the text of the diagram that includes it, by itself or through other files.
    top: u32,
    /// Before its lines.
    start: u32,
}

/// Every line has a number, also those of files: they go on after those of the text, for each time a file is included.
#[derive(Debug, Default)]
pub struct Places {
    /// By `start`.
    all: Vec<Included>,
    last: u32,
}

impl Places {
    fn of(&self, number: u32) -> Option<&Included> {
        self.all.partition_point(|i| i.start < number).checked_sub(1).map(|i| &self.all[i])
    }

    /// The line of the text of the diagram, for a click.
    pub fn top(&self, number: u32) -> u32 {
        self.of(number).map_or(number, |i| i.top)
    }

    /// With the file and the line in it.
    pub fn put(&self, failure: Failure) -> Failure {
        match self.of(failure.line) {
            Some(i) => Failure { line: failure.line - i.start, file: i.file, top: i.top, ..failure },
            None => failure,
        }
    }

    /// More lines, after all others.
    fn add(&mut self, text: &str) -> u32 {
        let start = self.last;
        self.last += text.split('\n').count() as u32;
        start
    }
}

/// All that a text says. Its lines are numbers in `places`.
#[derive(Default)]
pub struct Work {
    pub places: Places,
    pub model: Model,
    pub views: Vec<View>,
    pub styles: Styles,
    /// Lines of what is not done: commands that are not run, looks that znotes does not have, colors that are none.
    pub not_run: Vec<(u32, String)>,
    pub no_style: Vec<(u32, String)>,
    pub no_color: Vec<(u32, String)>,
    pub no_number: Vec<(u32, String)>,
    /// What the author calls kinds of elements, by the names that Structurizr has for them.
    pub terms: HashMap<&'static str, Rc<str>>,
}

impl Work {
    /// A command that is not run may have made it.
    pub fn not_found<T>(&self, id: &str) -> Result<T> {
        match self.not_run.last() {
            Some((line, command)) => wrong(Says::NotFoundAfter, &[id, command, &self.places.top(*line).to_string()]),
            None => wrong(Says::NotFound, &[id]),
        }
    }
}

/// What a block is.
#[derive(Debug, Clone, PartialEq)]
enum Place {
    Workspace,
    Model,
    Element(usize),
    /// The second is for `-/>`: the relationship that is not there. New ones say the same if they say nothing.
    Environment(usize, Option<usize>),
    /// Of a relationship: where its tags are in `Model::tags`.
    Relation(usize),
    Views,
    View(usize),
    /// Steps in a dynamic view that are parallel to others.
    Parallel(usize),
    Step,
    Styles(Scheme),
    /// Of relationships? The tag.
    Style(bool, Scheme, Rc<str>),
    Terminology,
    /// Of the model or of something else.
    Properties(bool),
    /// Nothing in it matters.
    Skipped,
    /// Code in another language, up to a line with nothing but `}`.
    Code,
    Remark,
}

#[derive(Debug, Clone)]
struct Block {
    place: Place,
    group: Option<usize>,
    line: u32,
}

#[derive(Default)]
struct Parser {
    work: Work,
    values: Values,
    blocks: Vec<Block>,
    /// Blocks that may be there only once.
    seen: HashSet<&'static str>,
    keys: HashSet<String>,
    /// Of all dynamic views, and of the last one.
    steps: usize,
    steps_here: usize,
    line: u32,
    /// The line ends with `{`, and nothing has taken it yet.
    opens: bool,
    /// What the last line includes.
    include: Option<String>,
}

/// A text that is being read. Those it is included in are under it.
struct Reading {
    file: u32,
    start: u32,
    lines: std::vec::IntoIter<Line>,
    /// Files that the last line includes, the first one at the end.
    next: Vec<u32>,
}

/// The texts, one in another. There may be few of them but they may be included many times.
struct Texts<'a> {
    files: &'a Files<'a>,
    open: Vec<Reading>,
    times: usize,
    size: usize,
}

impl Texts<'_> {
    fn open(&mut self, file: u32, text: &str, places: &mut Places) -> std::result::Result<(), Failure> {
        let start = places.add(text);
        let lines = lines(text).map_err(|line| Wrong { says: Says::TextNotClosed, values: vec![] }.at(start + line))?;
        self.open.push(Reading { file, start, lines: lines.into_iter(), next: Vec::new() });
        Ok(())
    }

    /// The line `number` of the last text includes this.
    fn include(&mut self, path: String, number: u32) -> std::result::Result<(), Failure> {
        let from = self.open.last().map_or(0, |r| r.file);
        let Some(all) = self.files.links.get(&(from, &*path)) else {
            return Err(Failure::new(Fault::Asked, number, path));
        };
        if self.open.iter().any(|r| r.file > 0 && all.contains(&r.file)) {
            return Err(Failure::new(Fault::Circle, number, path));
        }
        if self.open.len() > DEEPEST_INCLUDE {
            return Err(Wrong { says: Says::TooDeep, values: vec![DEEPEST_INCLUDE.to_string()] }.at(number));
        }
        self.times += all.len();
        self.size += all.iter().map(|f| self.files.texts[*f as usize - 1].len()).sum::<usize>();
        if self.times > MOST_LINKS || self.size > LARGEST_FILES {
            return Err(Wrong { says: Says::TooManyIncludes, values: vec![MOST_LINKS.to_string()] }.at(number));
        }
        if let Some(last) = self.open.last_mut() {
            last.next = all.iter().rev().copied().collect();
        }
        Ok(())
    }
}

pub fn parse(text: &str, files: &Files) -> std::result::Result<Work, Failure> {
    let mut parser = Parser::default();
    match parser.all(text, files) {
        Ok(()) => Ok(parser.work),
        Err(failure) => Err(parser.work.places.put(failure)),
    }
}

impl Parser {
    fn all(&mut self, text: &str, files: &Files) -> std::result::Result<(), Failure> {
        let mut texts = Texts { files, open: Vec::new(), times: 0, size: 0 };
        texts.open(0, text, &mut self.work.places)?;
        while let Some(reading) = texts.open.last_mut() {
            if let Some(file) = reading.next.pop() {
                let places = &mut self.work.places;
                let top = places.top(self.line);
                places.all.push(Included { file, top, start: places.last });
                texts.open(file, &files.texts[file as usize - 1], places)?;
            } else if let Some(line) = reading.lines.next() {
                self.line = reading.start + line.number;
                self.read(line).map_err(|w| w.at(self.line))?;
                if let Some(path) = self.include.take() {
                    texts.include(path, self.line)?;
                }
            } else {
                texts.open.pop();
            }
        }
        self.finish()
    }

    fn finish(&mut self) -> std::result::Result<(), Failure> {
        if let Some(open) = self.blocks.last() {
            return Err(Wrong { says: Says::NotClosed, values: vec![] }.at(open.line));
        }
        if !self.seen.contains("workspace") {
            return Err(Wrong { says: Says::NoWorkspace, values: vec![] }.at(1));
        }
        views::find_subjects(&mut self.work);
        if self.work.views.is_empty() {
            views::make(&mut self.work).map_err(|w| w.at(0))?;
        }
        Ok(())
    }
}

fn short(text: &str) -> Result<Rc<str>> {
    if text.len() > LONGEST_NAME {
        wrong(Says::TooLongText, &[])
    } else {
        Ok(text.into())
    }
}

fn long(text: &str) -> Result<Rc<str>> {
    if text.len() > LONGEST_DESCRIPTION {
        wrong(Says::TooLongText, &[])
    } else {
        Ok(text.into())
    }
}

fn tags(text: &str) -> impl Iterator<Item = Result<Rc<str>>> + '_ {
    text.split(',').map(str::trim).filter(|t| !t.is_empty()).map(short)
}

/// Words after the first one: at least `least` and not more than `most`.
fn check(words: &[String], least: usize, most: usize, grammar: &str) -> Result<()> {
    if words.len() <= least {
        wrong(Says::Expected, &[grammar])
    } else if words.len() > most + 1 {
        wrong(Says::TooManyWords, &[grammar])
    } else {
        Ok(())
    }
}

fn has_technology(kind: Kind) -> bool {
    matches!(kind, Kind::Container | Kind::Component | Kind::Node | Kind::Infrastructure)
}

/// How many instances of a node there are: `4`, `1..4`, `2..N`, `1..*`.
fn count(text: &str) -> Result<Rc<str>> {
    let number = |t: &str| t.parse::<u32>().ok().filter(|_| t.bytes().all(|b| b.is_ascii_digit()));
    let is_good = match text.split_once("..") {
        None => number(text).is_some_and(|n| n > 0),
        Some((least, "N" | "*")) => least.bytes().all(|b| b.is_ascii_digit()),
        Some((least, most)) => number(least).zip(number(most)).is_some_and(|(least, most)| least <= most),
    };
    if is_good {
        short(text)
    } else {
        wrong(Says::WrongValue, &[text])
    }
}

fn word(words: &[String], i: usize) -> &str {
    words.get(i).map_or("", String::as_str)
}

impl Parser {
    fn read(&mut self, line: Line) -> Result<()> {
        let text = line.text.trim();
        let place = self.blocks.last().map(|b| b.place.clone());
        if text.is_empty() && line.block.is_none() || is_remark(text) {
            return Ok(());
        }
        match place {
            Some(Place::Code) => {
                if text == "}" {
                    self.blocks.pop();
                }
                return Ok(());
            }
            Some(Place::Remark) => {
                if text.ends_with("*/") {
                    self.blocks.pop();
                }
                return Ok(());
            }
            _ => {}
        }
        if text.starts_with("/*") {
            return if text.ends_with("*/") { Ok(()) } else { self.open(Place::Remark) };
        }
        let mut words = words(text);
        words.extend(line.block);
        if words[0] == "}" {
            self.blocks.pop();
            if let Some(Place::Parallel(v)) = place {
                self.work.views[v].steps.push(Step::End);
            }
            return if place.is_none() { wrong(Says::Unexpected, &["}"]) } else { Ok(()) };
        }
        self.opens = words.last().is_some_and(|w| w == "{");
        if self.opens {
            words.pop();
        }
        // It may stand in any block, and what it brings may close the block.
        let first = if words.len() >= 3 && words[1] == "=" { 2 } else { 0 };
        if words.get(first).is_some_and(|w| w.eq_ignore_ascii_case("!include")) {
            return self.included(words.split_off(first));
        }
        if place == Some(Place::Skipped) {
            return self.may_open(Place::Skipped);
        }
        if words.is_empty() {
            return match place {
                Some(Place::View(v) | Place::Parallel(v)) if self.work.views[v].kind == ViewKind::Dynamic => {
                    self.open(Place::Parallel(v))?;
                    self.work.views[v].steps.push(Step::Start);
                    Ok(())
                }
                Some(Place::View(v)) if !select::is_drawn(self.work.views[v].kind) => self.open(Place::Skipped),
                _ => wrong(Says::Unexpected, &["{"]),
            };
        }
        let mut words = words.into_iter().map(|w| self.values.put(w)).collect::<Result<Vec<_>>>()?;
        let mut id = None;
        if words.len() >= 3 && words[1] == "=" {
            id = words.drain(..2).next();
        }
        self.statement(place, id, &words)?;
        if std::mem::take(&mut self.opens) {
            return wrong(Says::Unexpected, &["{"]);
        }
        Ok(())
    }

    fn included(&mut self, words: Vec<String>) -> Result<()> {
        if self.opens {
            return wrong(Says::Unexpected, &["{"]);
        }
        check(&words, 1, 1, "!include <file|directory|url>")?;
        let path = self.values.put(words.into_iter().nth(1).unwrap_or_default())?;
        if path.len() > LONGEST_PATH {
            return wrong(Says::TooLongText, &[]);
        }
        self.include = Some(path);
        Ok(())
    }

    /// Goes into a block.
    fn open(&mut self, place: Place) -> Result<()> {
        self.open_with(place, None)
    }

    fn open_with(&mut self, place: Place, group: Option<usize>) -> Result<()> {
        if self.blocks.len() >= DEEPEST {
            return too_many(Says::TooDeep, DEEPEST);
        }
        self.opens = false;
        self.blocks.push(Block { place, group, line: self.line });
        Ok(())
    }

    /// If the line has `{`.
    fn may_open(&mut self, place: Place) -> Result<()> {
        if self.opens {
            self.open(place)
        } else {
            Ok(())
        }
    }

    fn must_open(&mut self, place: Place, grammar: &str) -> Result<()> {
        if self.opens {
            self.open(place)
        } else {
            wrong(Says::Expected, &[grammar])
        }
    }

    fn once(&mut self, word: &'static str) -> Result<()> {
        if self.seen.insert(word) {
            Ok(())
        } else {
            wrong(Says::Twice, &[word])
        }
    }

    fn statement(&mut self, place: Option<Place>, id: Option<String>, words: &[String]) -> Result<()> {
        if let Some(Place::Properties(of_model)) = place {
            if of_model && words[0] == "structurizr.groupSeparator" {
                self.work.model.separator = short(word(words, 1))?.to_string();
            }
            return self.may_open(Place::Skipped);
        }
        let first = words[0].to_ascii_lowercase();
        if first.starts_with('!') && self.command(place.as_ref(), &first, words)? {
            return Ok(());
        }
        let Some(place) = place else { return self.workspace(&first, words) };
        // A group in an element is not the element.
        let is_group = matches!(place, Place::Element(_)) && self.blocks.last().is_some_and(|b| b.group.is_some());
        match (&place, first.as_str()) {
            (Place::Environment(..), "properties") => return wrong(Says::Unexpected, &[&words[0]]),
            (_, "properties" | "perspectives" | "url") if is_group => {
                return wrong(Says::Unexpected, &[&words[0]]);
            }
            (_, "properties") => return self.may_open(Place::Properties(place == Place::Model)),
            (Place::Relation(_) | Place::Element(_), "perspectives" | "url")
            | (Place::Step, "url")
            | (Place::Views, "branding")
            | (Place::Workspace, "configuration")
            | (Place::View(_), "animation") => return self.may_open(Place::Skipped),
            _ => {}
        }
        match place {
            Place::Workspace => match first.as_str() {
                "name" | "description" => Ok(()),
                "model" => {
                    self.once("model")?;
                    self.must_open(Place::Model, "model {")
                }
                "views" => {
                    self.once("views")?;
                    self.must_open(Place::Views, "views {")
                }
                _ => wrong(Says::Unexpected, &[&words[0]]),
            },
            Place::Model => self.in_model(id, &first, words, At::Top),
            Place::Element(e) => self.in_model(id, &first, words, At::Element(e)),
            Place::Environment(e, _) if word(words, 1) == "-/>" => self.without(words, e),
            Place::Environment(e, _) => self.in_model(id, &first, words, At::Environment(e)),
            Place::Relation(t) => {
                if first != "tags" && first != "tag" {
                    return wrong(Says::Unexpected, &[&words[0]]);
                }
                check(words, 1, usize::MAX - 1, "tags <tags>")?;
                for tag in words[1..].iter().flat_map(|w| tags(w)) {
                    self.work.model.tags[t].push(tag?);
                }
                Ok(())
            }
            Place::Views => self.in_views(&first, words),
            Place::View(v) | Place::Parallel(v) => self.in_view(v, &first, words),
            Place::Step => wrong(Says::Unexpected, &[&words[0]]),
            Place::Styles(scheme) => match first.as_str() {
                "element" | "relationship" => {
                    let grammar = format!("{} <tag> {{", words[0]);
                    check(words, 1, 1, &grammar)?;
                    self.must_open(Place::Style(first == "relationship", scheme, short(&words[1])?), &grammar)
                }
                "light" if scheme == Scheme::Any => self.must_open(Place::Styles(Scheme::Light), "light {"),
                "dark" if scheme == Scheme::Any => self.must_open(Place::Styles(Scheme::Dark), "dark {"),
                "theme" | "themes" => self.no_style(words),
                _ => wrong(Says::Unexpected, &[&words[0]]),
            },
            Place::Style(of_relations, scheme, tag) => self.in_style(of_relations, scheme, tag, &first, words),
            Place::Terminology => self.term(&first, words),
            _ => Ok(()),
        }
    }

    /// `false`: it is not one of those that may stand anywhere.
    fn command(&mut self, place: Option<&Place>, first: &str, words: &[String]) -> Result<bool> {
        match first {
            "!const" | "!var" => {
                check(words, 2, 2, &format!("{first} <name> <value>"))?;
                self.values.set(&words[1], words[2].clone(), first == "!var")?;
            }
            "!constant" => return wrong(Says::Removed, &[&words[0], "!const"]),
            "!ref" | "!extend" => return wrong(Says::Removed, &[&words[0], "!element"]),
            "!script" | "!plugin" | "!components" => {
                self.work.not_run.push((self.line, words[0].clone()));
                self.may_open(if first == "!components" { Place::Skipped } else { Place::Code })?;
            }
            "!docs" | "!adrs" | "!decisions" => self.may_open(Place::Skipped)?,
            "!identifiers" => {
                check(words, 1, 1, "!identifiers <flat|hierarchical>")?;
                self.work.model.is_hierarchical = match words[1].to_ascii_lowercase().as_str() {
                    "flat" => false,
                    "hierarchical" => true,
                    _ => return wrong(Says::WrongValue, &[&words[1]]),
                };
            }
            "!impliedrelationships" => {
                check(words, 1, 1, "!impliedRelationships <true|false>")?;
                let class = words[1].strip_prefix("com.structurizr.model.").unwrap_or(&words[1]);
                self.work.model.implied = match class {
                    "DefaultImpliedRelationshipsStrategy" => Implied::Never,
                    "CreateImpliedRelationshipsUnlessAnyRelationshipExistsStrategy" => Implied::UnlessAny,
                    "CreateImpliedRelationshipsUnlessSameRelationshipExistsStrategy" => Implied::UnlessSame,
                    c if c.eq_ignore_ascii_case("false") => Implied::Never,
                    c if c.eq_ignore_ascii_case("true") => Implied::UnlessAny,
                    // A class of the author.
                    c if c.contains('.') => return wrong(Says::NotSupported, &[c]),
                    c => return wrong(Says::WrongValue, &[c]),
                };
            }
            "!elements" | "!relationships" => return wrong(Says::NotSupported, &[&words[0]]),
            "!element" | "!relationship"
                if matches!(place, Some(Place::Model | Place::Element(_) | Place::Environment(..))) =>
            {
                return Ok(false)
            }
            _ => return wrong(Says::Unexpected, &[&words[0]]),
        }
        Ok(true)
    }

    fn workspace(&mut self, first: &str, words: &[String]) -> Result<()> {
        const GRAMMAR: &str = "workspace [name] [description] {";
        if first != "workspace" {
            let is_after = self.seen.contains("workspace");
            return if is_after { wrong(Says::Unexpected, &[&words[0]]) } else { wrong(Says::NoWorkspace, &[]) };
        }
        self.once("workspace")?;
        if word(words, 1) == "extends" {
            return wrong(Says::NotSupported, &["extends"]);
        }
        check(words, 0, 2, GRAMMAR)?;
        self.must_open(Place::Workspace, GRAMMAR)
    }

    // ---- The model ---------------------------------------------------------------------------------------------

    fn in_model(&mut self, id: Option<String>, first: &str, words: &[String], at: At) -> Result<()> {
        if word(words, 1) == "->" && words.len() > 2 {
            return self.relation(id, [&words[0], &words[2]], &words[3..], at);
        }
        let inside = if let At::Element(e) = at { Some(e) } else { None };
        if first == "->" && inside.is_some() {
            check(words, 1, 4, "-> <identifier> [description] [technology] [tags]")?;
            return self.relation(id, ["", &words[1]], &words[2..], at);
        }
        if [word(words, 0), word(words, 1)].iter().any(|w| w.len() > 4 && w.starts_with("--") && w.ends_with("->")) {
            return wrong(Says::NotSupported, &["archetypes"]);
        }
        let group = self.blocks.last().and_then(|b| b.group);
        let kind = inside.map(|e| self.work.model.elements[e].kind);
        let made = match (first, at, kind) {
            ("person", At::Top, _) => Some(Kind::Person),
            ("softwaresystem", At::Top, _) => Some(Kind::System),
            ("element", At::Top, _) => Some(Kind::Custom),
            ("container", _, Some(Kind::System)) => Some(Kind::Container),
            ("component", _, Some(Kind::Container)) => Some(Kind::Component),
            ("deploymentnode", At::Environment(_), _) | ("deploymentnode", _, Some(Kind::Node)) => Some(Kind::Node),
            ("infrastructurenode", _, Some(Kind::Node)) => Some(Kind::Infrastructure),
            _ => None,
        };
        let is_instance = matches!(first, "instanceof" | "softwaresysteminstance" | "containerinstance");
        let made = match (made, inside) {
            (Some(kind), _) => Some(self.element(kind, words, at, group)?),
            (None, Some(node)) if is_instance && kind == Some(Kind::Node) => {
                Some(self.instance(first, words, node, group)?)
            }
            _ => None,
        };
        if let Some(e) = made {
            if let Some(id) = id {
                self.work.model.name(&id, Named::Element(e))?;
            }
            return self.may_open(Place::Element(e));
        }
        match (first, inside) {
            ("!element" | "!relationship", _) => self.known(first, words, at),
            ("group", Some(e)) if kind == Some(Kind::Component) => {
                check(words, 1, 1, "group <name>")?;
                let outer = self.work.model.elements[e].group;
                let group = self.group(&words[1], outer)?;
                self.work.model.elements[e].group = Some(group);
                Ok(())
            }
            ("group", _) if matches!(kind, None | Some(Kind::System | Kind::Container | Kind::Node)) => {
                check(words, 1, 1, "group <name> {")?;
                if !self.opens {
                    return wrong(Says::Expected, &["group <name> {"]);
                }
                let new = self.group(&words[1], group)?;
                if let Some(id) = id {
                    self.work.model.name(&id, Named::Group(new))?;
                }
                let place = match at {
                    At::Top => Place::Model,
                    At::Element(e) => Place::Element(e),
                    At::Environment(e) => Place::Environment(e, None),
                };
                self.open_with(place, Some(new))
            }
            ("deploymentenvironment", None) if at == At::Top => {
                check(words, 1, 1, "deploymentEnvironment <name> {")?;
                let e = self.work.model.add_environment(short(&words[1])?)?;
                if let Some(id) = id {
                    self.work.model.name(&id, Named::Environment(e))?;
                }
                self.may_open(Place::Environment(e, None))
            }
            ("deploymentgroup", None) => {
                let At::Environment(e) = at else { return wrong(Says::Unexpected, &[&words[0]]) };
                check(words, 1, 1, "deploymentGroup <name>")?;
                let group = self.work.model.add_deployment_group(e, short(&words[1])?)?;
                if let Some(id) = id {
                    self.work.model.name(&id, Named::DeploymentGroup(group))?;
                }
                Ok(())
            }
            ("instances", Some(e)) if group.is_none() && kind == Some(Kind::Node) => {
                check(words, 1, 1, "instances <number|range>")?;
                let count = count(&words[1])?;
                self.work.model.elements[e].deployed.iter_mut().for_each(|d| d.count = count.clone());
                Ok(())
            }
            // Nobody sees it in a picture.
            ("healthcheck", _) if kind.is_some_and(Kind::is_instance) => {
                check(words, 2, 4, "healthCheck <name> <url> [interval] [timeout]")
            }
            // Of a group they say nothing.
            ("tags" | "tag", Some(e)) if group.is_none() => {
                check(words, 1, usize::MAX - 1, "tags <tags>")?;
                for tag in words[1..].iter().flat_map(|w| tags(w)) {
                    self.work.model.elements[e].tags.push(tag?);
                }
                Ok(())
            }
            ("description", Some(e)) if group.is_none() => {
                check(words, 1, 1, "description <description>")?;
                self.work.model.elements[e].description = long(&words[1])?;
                Ok(())
            }
            ("technology", Some(e)) if group.is_none() && kind.is_some_and(has_technology) => {
                check(words, 1, 1, "technology <technology>")?;
                self.work.model.elements[e].technology = short(&words[1])?;
                Ok(())
            }
            ("archetypes", _) => wrong(Says::NotSupported, &[&words[0]]),
            ("enterprise", _) => wrong(Says::Removed, &[&words[0], "group"]),
            _ => wrong(Says::Unexpected, &[&words[0]]),
        }
    }

    /// Not an instance.
    fn element(&mut self, kind: Kind, words: &[String], place: At, group: Option<usize>) -> Result<usize> {
        const NODE: &str = "deploymentNode <name> [description] [technology] [tags] [instances] {";
        // Where the description, the technology and the tags are.
        let (grammar, at) = match kind {
            Kind::Person => ("person <name> [description] [tags]", [2, 0, 3]),
            Kind::System => ("softwareSystem <name> [description] [tags]", [2, 0, 3]),
            Kind::Container => ("container <name> [description] [technology] [tags]", [2, 3, 4]),
            Kind::Component => ("component <name> [description] [technology] [tags]", [2, 3, 4]),
            Kind::Infrastructure => ("infrastructureNode <name> [description] [technology] [tags]", [2, 3, 4]),
            Kind::Node => (NODE, [2, 3, 4]),
            _ => ("element <name> [metadata] [description] [tags]", [3, 2, 4]),
        };
        check(words, 1, if kind == Kind::Node { 5 } else { at[2] }, grammar)?;
        let name = short(&words[1])?;
        if name.trim().is_empty() {
            return wrong(Says::Expected, &[grammar]);
        }
        let model = &self.work.model;
        let (parent, environment) = match place {
            At::Top => (None, None),
            At::Environment(e) => (None, Some(e)),
            At::Element(e) => (Some(e), model.environment_of(e)),
        };
        // `!element` may open a node again and again.
        if parent.is_some_and(|p| model.around(p).nth(DEEPEST - 1).is_some()) {
            return too_many(Says::TooDeep, DEEPEST);
        }
        let mut deployed = environment.map(Deployed::new);
        if let (Some(deployed), true) = (&mut deployed, words.len() > 5) {
            deployed.count = count(&words[5])?;
        }
        let own = tags(word(words, at[2]));
        let tags = ["Element"].into_iter().chain(kind.tag()).map(short).chain(own).collect::<Result<_>>()?;
        self.work.model.add(Element {
            kind,
            name,
            description: long(word(words, at[0]))?,
            technology: short(if at[1] > 0 { word(words, at[1]) } else { "" })?,
            tags,
            parent,
            group,
            line: self.line,
            id: None,
            deployed,
        })
    }

    /// `instanceOf` and its older words.
    fn instance(&mut self, first: &str, words: &[String], node: usize, group: Option<usize>) -> Result<usize> {
        check(words, 1, 3, &format!("{} <identifier> [deploymentGroups] [tags]", words[0]))?;
        let (id, model) = (&words[1], &self.work.model);
        let kind_of = |n: Named| if let Named::Element(e) = n { Some(model.elements[e].kind) } else { None };
        let wanted = match first {
            "softwaresysteminstance" => Some((Kind::System, Says::NotASystem)),
            "containerinstance" => Some((Kind::Container, Says::NotAContainer)),
            _ => None,
        };
        let known = model.find(id, At::Element(node));
        let fits = |n| wanted.is_none_or(|w| kind_of(n) == Some(w.0));
        let (of, kind) = match (model.find_one(id, At::Element(node), fits), known) {
            (None, None) => return self.work.not_found(id),
            (Some(Named::Element(e)), _) if model.elements[e].kind == Kind::System => (e, Kind::SystemInstance),
            (Some(Named::Element(e)), _) if model.elements[e].kind == Kind::Container => (e, Kind::ContainerInstance),
            _ => return wrong(wanted.map_or(Says::NotASystemOrContainer, |w| w.1), &[id]),
        };
        // Structurizr says nothing about a group that is not there.
        let environment = model.environment_of(node).map_or(At::Top, At::Environment);
        let is_group = |n| matches!(n, Named::DeploymentGroup(_));
        let find = |id: &str| {
            let near = model.find_one(id, At::Element(node), is_group);
            near.or_else(|| model.find_one(id, environment, is_group))
        };
        let groups = word(words, 2).split(',').filter_map(|g| find(g.trim()));
        let groups: Vec<usize> =
            groups.filter_map(|g| if let Named::DeploymentGroup(g) = g { Some(g) } else { None }).collect();
        let tags = kind.tag().into_iter().map(short).chain(tags(word(words, 3))).collect::<Result<_>>()?;
        let element = Element {
            kind,
            name: model.elements[of].name.clone(),
            description: "".into(),
            technology: "".into(),
            tags,
            parent: Some(node),
            group,
            line: self.line,
            id: None,
            deployed: None,
        };
        self.work.model.add_instance(of, node, &groups, element)
    }

    fn group(&mut self, name: &str, outer: Option<usize>) -> Result<usize> {
        if outer.is_some() && self.work.model.separator.is_empty() {
            return wrong(Says::NoGroupSeparator, &[]);
        }
        let (name, line) = (short(name)?, self.line);
        self.work.model.add_group(Group { name, outer, line })
    }

    /// `rest`: the description, the technology and the tags. `ends`: the first one is empty if it is where this stands.
    fn relation(&mut self, id: Option<String>, ends: [&str; 2], rest: &[String], at: At) -> Result<()> {
        if rest.len() > 3 {
            return wrong(Says::TooManyWords, &["<identifier> -> <identifier> [description] [technology] [tags]"]);
        }
        let model = &self.work.model;
        let find = |id: &str| match (model.find(id, at), at) {
            (_, At::Element(e)) if id.is_empty() => Ok(e),
            (Some(Named::Element(e)), _) => Ok(e),
            (None, At::Element(e)) if id.eq_ignore_ascii_case("this") => Ok(e),
            _ => self.work.not_found(id),
        };
        let (from, to) = (find(ends[0])?, find(ends[1])?);
        let kind = |e: usize| model.elements[e].kind;
        // In an environment a system means its instances there.
        let (is_all_from, is_all_to) = match at {
            At::Environment(_) => (true, true),
            At::Element(e) if kind(e) == Kind::Node => (!ends[0].is_empty(), !ends[0].is_empty()),
            At::Element(e) if kind(e) == Kind::Infrastructure => (false, ends[0].is_empty()),
            _ => (false, false),
        };
        let environment = match at {
            At::Environment(e) => Some(e),
            At::Element(e) => model.environment_of(e),
            At::Top => None,
        };
        let all = |e: usize, is_all: bool| match environment {
            Some(environment) if is_all && matches!(kind(e), Kind::System | Kind::Container) => {
                model.instances(e, environment)
            }
            _ => vec![e],
        };
        let (from, to) = (all(from, is_all_from), all(to, is_all_to));
        let gone = match self.blocks.last().map(|b| &b.place) {
            Some(Place::Environment(_, gone)) => gone.map(|r| &model.relations[r]),
            _ => None,
        };
        let said = |i: usize| rest.get(i).map(String::as_str);
        let description = long(said(0).or(gone.map(|g| &*g.description)).unwrap_or(""))?;
        let technology = short(said(1).or(gone.map(|g| &*g.technology)).unwrap_or(""))?;
        let its = [short("Relationship")].into_iter().chain(tags(word(rest, 2))).collect::<Result<_>>()?;
        self.work.model.tags.push(its);
        let tags = self.work.model.tags.len() - 1;
        let mut made = None;
        for (from, to) in from.iter().flat_map(|f| to.iter().map(|t| (*f, *t))) {
            let (description, technology, line) = (description.clone(), technology.clone(), self.line);
            let (tags, implied_by, is_gone) = (Some(tags), None, false);
            let relation = Relation { from, to, description, technology, tags, implied_by, line, is_gone };
            made = Some(self.work.model.relate(relation)?);
        }
        if let (Some(id), Some(r), true) = (id, made, from.len() * to.len() == 1) {
            self.work.model.name(&id, Named::Relation(r))?;
        }
        self.may_open(Place::Relation(tags))
    }

    /// `a -/> b {`: instances in this environment are not related as the originals are.
    fn without(&mut self, words: &[String], environment: usize) -> Result<()> {
        const GRAMMAR: &str = "<identifier> -/> <identifier> [description] {";
        check(words, 2, 3, GRAMMAR)?;
        let model = &self.work.model;
        let all = |id: &str| match model.find(id, At::Environment(environment)) {
            Some(Named::Element(e)) => match model.elements[e].kind {
                Kind::System | Kind::Container => Ok(model.instances(e, environment)),
                kind if kind.is_instance() => Ok(vec![e]),
                _ => wrong(Says::NotASystemOrContainer, &[id]),
            },
            _ => self.work.not_found(id),
        };
        let (from, to) = (all(&words[0])?, all(&words[2])?);
        let mut is_to = vec![false; model.elements.len()];
        to.iter().for_each(|e| is_to[*e] = true);
        let goes = |r: &&usize| {
            let its = &model.relations[**r];
            let is_it = words.get(3).is_none_or(|d| **d == *its.description);
            is_to[its.to] && its.implied_by.is_some() && is_it
        };
        let go: Vec<usize> = from.iter().flat_map(|e| &model.out[*e]).filter(goes).copied().collect();
        if go.is_empty() {
            return wrong(Says::NotRelated, &[&words[0], &words[2]]);
        }
        go.iter().for_each(|r| self.work.model.take_away(*r));
        self.must_open(Place::Environment(environment, go.into_iter().min()), GRAMMAR)
    }

    /// `!element` and `!relationship`: more about something that is declared already.
    fn known(&mut self, first: &str, words: &[String], at: At) -> Result<()> {
        check(words, 1, 1, &format!("{first} <identifier>"))?;
        let id = &words[1];
        let model = &self.work.model;
        let found = model.find(id, at).or_else(|| model.find_canonical(id).map(Named::Element));
        match (first, found) {
            ("!element", Some(Named::Element(e))) => {
                let group = self.blocks.last().and_then(|b| b.group);
                let its = &mut self.work.model.elements[e];
                if group.is_some() && its.kind.is_static() && its.kind != Kind::Custom {
                    its.group = group;
                }
                self.may_open(Place::Element(e))
            }
            ("!element", Some(Named::Environment(e))) => self.may_open(Place::Environment(e, None)),
            ("!relationship", Some(Named::Relation(r))) => match model.relations[r].tags {
                Some(tags) => self.may_open(Place::Relation(tags)),
                None => Ok(()),
            },
            _ => self.work.not_found(id),
        }
    }

    // ---- Views -------------------------------------------------------------------------------------------------

    fn no_style(&mut self, words: &[String]) -> Result<()> {
        self.work.no_style.push((self.line, words[0].clone()));
        self.may_open(Place::Skipped)
    }

    fn in_views(&mut self, first: &str, words: &[String]) -> Result<()> {
        // Where the key is, and how many words come before it.
        let (kind, key, grammar) = match first {
            "styles" => return self.must_open(Place::Styles(Scheme::Any), "styles {"),
            "terminology" => return self.must_open(Place::Terminology, "terminology {"),
            "theme" | "themes" => return self.no_style(words),
            "systemlandscape" => (ViewKind::Landscape, 1, "systemLandscape [key] [description] {"),
            "systemcontext" => {
                (ViewKind::Context, 2, "systemContext <software system identifier> [key] [description] {")
            }
            "container" => (ViewKind::Container, 2, "container <software system identifier> [key] [description] {"),
            "component" => (ViewKind::Component, 2, "component <container identifier> [key] [description] {"),
            "dynamic" => (ViewKind::Dynamic, 2, "dynamic <*|identifier> [key] [description] {"),
            "deployment" => (
                ViewKind::Deployment,
                3,
                "deployment <*|software system identifier> <environment> [key] [description] {",
            ),
            "filtered" => (ViewKind::Filtered, 4, "filtered <baseKey> <include|exclude> <tags> [key] [description]"),
            "custom" => (ViewKind::Custom, 1, "custom [key] [title] [description] {"),
            "image" => (ViewKind::Image, 2, "image <*|identifier> [key] {"),
            _ => return wrong(Says::Unexpected, &[&words[0]]),
        };
        let after = match kind {
            ViewKind::Custom => 2,
            ViewKind::Image => 0,
            _ => 1,
        };
        check(words, key - 1, key + after, grammar)?;
        let title = if kind == ViewKind::Custom { word(words, 2) } else { "" };
        let its_key = short(word(words, key))?.to_string();
        if !its_key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-') {
            return wrong(Says::WrongKey, &[&its_key]);
        }
        if !its_key.is_empty() && !self.keys.insert(its_key.clone()) {
            return wrong(Says::Exists, &[&its_key]);
        }
        if self.work.views.len() >= MOST_VIEWS {
            return too_many(Says::TooManyViews, MOST_VIEWS);
        }
        let about = words[1..key].iter().map(|w| Ok(short(w)?.to_string())).collect::<Result<Vec<_>>>()?;
        let (mut filter, mut trouble) = (None, None);
        if kind == ViewKind::Filtered {
            let is_in = match about[1].to_ascii_lowercase().as_str() {
                "include" => true,
                "exclude" => false,
                _ => return wrong(Says::WrongValue, &[&about[1]]),
            };
            let can_be = |v: &View| v.kind != ViewKind::Dynamic && v.kind != kind && select::is_drawn(v.kind);
            match self.work.views.iter().position(|v| !v.key.is_empty() && v.key == about[0] && can_be(v)) {
                Some(base) => filter = Some(Filter { base, is_in, tags: tags(&about[2]).collect::<Result<_>>()? }),
                None => trouble = Some(Wrong { says: Says::NotABase, values: vec![about[0].clone()] }),
            }
        }
        self.steps_here = 0;
        self.work.views.push(View {
            kind,
            line: self.line,
            key: its_key,
            title: short(title)?.to_string(),
            description: long(word(words, key + after.max(1)))?.to_string(),
            subject: None,
            environment: None,
            words: about,
            direction: Direction::Down,
            ranks: None,
            gaps: None,
            is_first: false,
            is_made: false,
            picks: Vec::new(),
            steps: Vec::new(),
            filter,
            trouble,
        });
        self.may_open(Place::View(self.work.views.len() - 1))
    }

    fn in_view(&mut self, v: usize, first: &str, words: &[String]) -> Result<()> {
        let line = self.line;
        let view = &mut self.work.views[v];
        match first {
            "title" => {
                check(words, 1, 1, "title <title>")?;
                view.title = short(&words[1])?.to_string();
            }
            "description" => {
                check(words, 1, 1, "description <description>")?;
                view.description = long(&words[1])?.to_string();
            }
            "default" => {
                // The last one, as in Structurizr.
                self.work.views.iter_mut().for_each(|v| v.is_first = false);
                self.work.views[v].is_first = true;
            }
            _ if !select::is_drawn(view.kind) => return self.may_open(Place::Skipped),
            _ if view.kind == ViewKind::Filtered => return wrong(Says::Unexpected, &[&words[0]]),
            "autolayout" => {
                check(words, 0, 3, "autoLayout [tb|bt|lr|rl] [rankSeparation] [nodeSeparation]")?;
                view.direction = match word(words, 1).to_ascii_lowercase().as_str() {
                    "" | "tb" => Direction::Down,
                    "bt" => Direction::Up,
                    "lr" => Direction::Right,
                    "rl" => Direction::Left,
                    _ => return wrong(Says::WrongValue, &[&words[1]]),
                };
                let distance = |i: usize| words.get(i).map_or((None, false), |w| styles::number(w, 0, MOST_DISTANCE));
                let ((ranks, is_bad), (gaps, is_bad_too)) = (distance(2), distance(3));
                (view.ranks, view.gaps) = (ranks, gaps);
                if is_bad || is_bad_too {
                    self.work.no_number.push((line, words[0].clone()));
                }
            }
            _ if view.kind == ViewKind::Dynamic => {
                if self.steps_here >= MOST_STEPS {
                    return too_many(Says::TooManySteps, MOST_STEPS);
                }
                if self.steps >= MOST_STEPS_OF_ALL {
                    return too_many(Says::TooManySteps, MOST_STEPS_OF_ALL);
                }
                self.steps += 1;
                self.steps_here += 1;
                view.steps.push(Step::Is { line, words: words.to_vec() });
                return self.may_open(Place::Step);
            }
            "include" | "exclude" => {
                check(words, 1, usize::MAX - 1, &format!("{first} <identifier|expression>"))?;
                view.picks.push(Pick { line, is_in: first == "include", what: words[1..].to_vec() });
            }
            _ => return wrong(Says::Unexpected, &[&words[0]]),
        }
        Ok(())
    }

    fn term(&mut self, first: &str, words: &[String]) -> Result<()> {
        let kind = match first {
            "person" => Kind::Person,
            "softwaresystem" => Kind::System,
            "container" => Kind::Container,
            "component" => Kind::Component,
            "deploymentnode" => Kind::Node,
            "infrastructurenode" => Kind::Infrastructure,
            // No picture says what kind of thing a line is, and the brackets around kinds stay square.
            "relationship" | "metadata" => return self.no_style(words),
            _ => return wrong(Says::Unexpected, &[&words[0]]),
        };
        check(words, 1, 1, &format!("{} <term>", words[0]))?;
        if let (Some(tag), false) = (kind.tag(), words[1].is_empty()) {
            self.work.terms.insert(tag, short(&words[1])?);
        }
        Ok(())
    }

    fn in_style(
        &mut self,
        of_relations: bool,
        scheme: Scheme,
        tag: Rc<str>,
        first: &str,
        words: &[String],
    ) -> Result<()> {
        // There are no icons yet, and the layout chooses the way of a line itself.
        const OF_ELEMENTS: [&str; 2] = ["icon", "iconposition"];
        const OF_RELATIONS: [&str; 2] = ["routing", "jump"];
        let value = word(words, 1);
        let mut look = Look::default();
        let numbered = match (of_relations, first) {
            (false, "width") => Some((&mut look.width, 50, 2000)),
            (false, "height") => Some((&mut look.height, 50, 2000)),
            (false, "strokewidth") => Some((&mut look.stroke_width, 1, 10)),
            (true, "width") => Some((&mut look.width, 50, 1000)),
            (true, "thickness") => Some((&mut look.thickness, 1, 10)),
            (true, "position") => Some((&mut look.position, 0, 100)),
            (_, "fontsize") => Some((&mut look.font_size, 8, 72)),
            (_, "opacity") => Some((&mut look.opacity, 0, 100)),
            _ => None,
        };
        if let Some((field, least, most)) = numbered {
            check(words, 1, 1, &format!("{} <number>", words[0]))?;
            let (number, is_bad) = styles::number(value, least, most);
            *field = number;
            if is_bad {
                self.work.no_number.push((self.line, words[0].clone()));
            }
        } else {
            match first {
                "color" | "colour" => look.color = styles::color(value),
                "background" if !of_relations => look.background = styles::color(value),
                "stroke" if !of_relations => look.stroke = styles::color(value),
                "shape" if !of_relations => {
                    check(words, 1, 1, "shape <shape>")?;
                    let Some(shape) = styles::shape(value) else { return wrong(Says::WrongValue, &[value]) };
                    look.shape = Some(shape);
                }
                "style" | "dashed" if of_relations => {
                    check(words, 1, 1, "style <solid|dashed|dotted>")?;
                    look.dash = Some(match (first, value.to_ascii_lowercase().as_str()) {
                        ("style", "solid") | ("dashed", "false") => Dash::Solid,
                        ("style", "dashed") | ("dashed", "true") => Dash::Dashed,
                        ("style", "dotted") => Dash::Dotted,
                        _ => return wrong(Says::WrongValue, &[value]),
                    });
                }
                "border" if !of_relations => {
                    check(words, 1, 1, "border <solid|dashed|dotted>")?;
                    look.dash = Some(match value.to_ascii_lowercase().as_str() {
                        "solid" => Dash::Solid,
                        "dashed" => Dash::Dashed,
                        "dotted" => Dash::Dotted,
                        _ => return wrong(Says::WrongValue, &[value]),
                    });
                }
                "metadata" | "description" if !of_relations => {
                    check(words, 1, 1, &format!("{} <true|false>", words[0]))?;
                    let is_shown = match value.to_ascii_lowercase().as_str() {
                        "true" => true,
                        "false" => false,
                        _ => return wrong(Says::WrongValue, &[value]),
                    };
                    *if first == "metadata" { &mut look.metadata } else { &mut look.description } = Some(is_shown);
                }
                f if (if of_relations { OF_RELATIONS } else { OF_ELEMENTS }).contains(&f) => {
                    return self.no_style(words);
                }
                _ => return wrong(Says::Unexpected, &[&words[0]]),
            }
            if look == Look::default() {
                check(words, 1, 1, &format!("{} <#rrggbb|color name>", words[0]))?;
                self.work.no_color.push((self.line, value.into()));
            }
        }
        // Structurizr takes the look of the frame of a group from here too. An element may have such a tag as well.
        if !of_relations && (&*tag == "Group" || tag.starts_with("Group:")) {
            self.no_style(words)?;
        }
        self.work.styles.add(of_relations, scheme, tag, look);
        Ok(())
    }
}
