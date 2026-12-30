//! The grammar. Every line is a statement of the block it stands in, and there is a stack of blocks instead of recursion.

use super::lines::{is_remark, lines, words, Line, Values};
use super::model::{Element, Group, Implied, Kind, Model, Named, Relation};
use super::styles::{self, Dash, Look, Styles};
use super::*;
use crate::diagram_wire::{ViewKind, MOST_VIEWS};
use std::collections::HashSet;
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

#[derive(Debug)]
pub struct View {
    pub kind: ViewKind,
    /// 0: Structurizr makes it itself.
    pub line: u32,
    pub key: String,
    pub title: String,
    pub description: String,
    /// What it is about: an element, and the words of the author.
    pub subject: Option<usize>,
    pub words: String,
    pub direction: Direction,
    pub is_first: bool,
    pub is_made: bool,
    pub picks: Vec<Pick>,
    /// It is in the list, but it cannot be drawn.
    pub trouble: Option<Wrong>,
}

/// All that a text says.
#[derive(Default)]
pub struct Work {
    pub model: Model,
    pub views: Vec<View>,
    pub styles: Styles,
    /// Lines of what is not done: commands that are not run, looks that znotes does not have, colors that are none.
    pub not_run: Vec<(u32, String)>,
    pub no_style: Vec<(u32, String)>,
    pub no_color: Vec<(u32, String)>,
}

impl Work {
    /// A command that is not run may have made it.
    pub fn not_found<T>(&self, id: &str) -> Result<T> {
        match self.not_run.last() {
            Some((line, command)) => wrong(Says::NotFoundAfter, &[id, command, &line.to_string()]),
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
    Relation(usize),
    Views,
    View(usize),
    Styles,
    /// Of relationships? The tag.
    Style(bool, Rc<str>),
    /// Of the model or of something else.
    Properties(bool),
    /// `deploymentEnvironment`, with everything in it: znotes does not draw it yet.
    Environment,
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
    /// Names from what is not drawn yet.
    hidden: HashSet<String>,
    line: u32,
    /// The line ends with `{`, and nothing has taken it yet.
    opens: bool,
}

pub fn parse(text: &str) -> std::result::Result<Work, Failure> {
    let mut parser = Parser::default();
    let lines = lines(text).map_err(|line| Wrong { says: Says::TextNotClosed, values: vec![] }.at(line))?;
    for line in lines {
        parser.line = line.number;
        parser.read(line).map_err(|w| w.at(parser.line))?;
    }
    if let Some(open) = parser.blocks.last() {
        return Err(Wrong { says: Says::NotClosed, values: vec![] }.at(open.line));
    }
    if !parser.seen.contains("workspace") {
        return Err(Wrong { says: Says::NoWorkspace, values: vec![] }.at(1));
    }
    let mut work = parser.work;
    views::find_subjects(&mut work);
    if work.views.is_empty() {
        views::make(&mut work).map_err(|w| w.at(0))?;
    }
    Ok(work)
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
            return if place.is_none() { wrong(Says::Unexpected, &["}"]) } else { Ok(()) };
        }
        self.opens = words.last().is_some_and(|w| w == "{");
        if self.opens {
            words.pop();
        }
        if matches!(place, Some(Place::Skipped | Place::Environment)) {
            let place = place.unwrap_or(Place::Skipped);
            if place == Place::Environment && word(&words, 1) == "=" {
                self.hidden.insert(words[0].to_lowercase());
            }
            return if self.opens { self.open(place) } else { Ok(()) };
        }
        let is_view = |p: &Place| matches!(p, Place::View(v) if !select::is_drawn(self.work.views[*v].kind));
        if words.is_empty() {
            // A sequence in a view that is not drawn.
            let is_known = place.as_ref().is_some_and(is_view);
            return if is_known { self.open(Place::Skipped) } else { wrong(Says::Unexpected, &["{"]) };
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
            (_, "properties" | "perspectives" | "url") if is_group => {
                return wrong(Says::Unexpected, &[&words[0]]);
            }
            (_, "properties") => return self.may_open(Place::Properties(place == Place::Model)),
            (Place::Relation(_) | Place::Element(_), "perspectives" | "url")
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
            Place::Model => self.in_model(id, &first, words, None),
            Place::Element(e) => self.in_model(id, &first, words, Some(e)),
            Place::Relation(r) => {
                if first != "tags" && first != "tag" {
                    return wrong(Says::Unexpected, &[&words[0]]);
                }
                check(words, 1, usize::MAX - 1, "tags <tags>")?;
                for tag in words[1..].iter().flat_map(|w| tags(w)) {
                    self.work.model.relations[r].tags.push(tag?);
                }
                Ok(())
            }
            Place::Views => self.in_views(&first, words),
            Place::View(v) => self.in_view(v, &first, words),
            Place::Styles => match first.as_str() {
                "element" | "relationship" => {
                    let grammar = format!("{} <tag> {{", words[0]);
                    check(words, 1, 1, &grammar)?;
                    self.must_open(Place::Style(first == "relationship", short(&words[1])?), &grammar)
                }
                "light" | "dark" => self.no_style(words),
                "theme" | "themes" => self.no_style(words),
                _ => wrong(Says::Unexpected, &[&words[0]]),
            },
            Place::Style(of_relations, tag) => self.in_style(of_relations, tag, &first, words),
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
            "!include" | "!elements" | "!relationships" => return wrong(Says::NotSupported, &[&words[0]]),
            "!element" | "!relationship" if matches!(place, Some(Place::Model | Place::Element(_))) => {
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

    /// `inside`: the element that the statement stands in.
    fn in_model(&mut self, id: Option<String>, first: &str, words: &[String], inside: Option<usize>) -> Result<()> {
        if word(words, 1) == "->" && words.len() > 2 {
            return self.relation(id, &words[0], &words[2], &words[3..], inside);
        }
        if first == "->" && inside.is_some() {
            check(words, 1, 4, "-> <identifier> [description] [technology] [tags]")?;
            return self.relation(id, "this", &words[1], &words[2..], inside);
        }
        if [word(words, 0), word(words, 1)].iter().any(|w| w.len() > 4 && w.starts_with("--") && w.ends_with("->")) {
            return wrong(Says::NotSupported, &["archetypes"]);
        }
        let group = self.blocks.last().and_then(|b| b.group);
        let kind = inside.map(|e| self.work.model.elements[e].kind);
        let made = match (first, kind) {
            ("person", None) => Some(Kind::Person),
            ("softwaresystem", None) => Some(Kind::System),
            ("element", None) => Some(Kind::Custom),
            ("container", Some(Kind::System)) => Some(Kind::Container),
            ("component", Some(Kind::Container)) => Some(Kind::Component),
            _ => None,
        };
        if let Some(kind) = made {
            let e = self.element(kind, words, inside, group)?;
            if let Some(id) = id {
                self.work.model.name(&id, Named::Element(e))?;
            }
            return self.may_open(Place::Element(e));
        }
        match (first, inside) {
            ("!element" | "!relationship", _) => self.known(first, words, inside),
            ("group", Some(e)) if kind == Some(Kind::Component) => {
                check(words, 1, 1, "group <name>")?;
                let outer = self.work.model.elements[e].group;
                let group = self.group(&words[1], outer)?;
                self.work.model.elements[e].group = Some(group);
                Ok(())
            }
            ("group", _) if matches!(kind, None | Some(Kind::System | Kind::Container)) => {
                check(words, 1, 1, "group <name> {")?;
                if !self.opens {
                    return wrong(Says::Expected, &["group <name> {"]);
                }
                let new = self.group(&words[1], group)?;
                if let Some(id) = id {
                    self.work.model.name(&id, Named::Group(new))?;
                }
                self.open_with(inside.map_or(Place::Model, Place::Element), Some(new))
            }
            ("deploymentenvironment", None) => {
                self.hidden.extend(id.map(|i| i.to_lowercase()));
                self.may_open(Place::Environment)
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
            ("technology", Some(e)) if group.is_none() && matches!(kind, Some(Kind::Container | Kind::Component)) => {
                check(words, 1, 1, "technology <technology>")?;
                self.work.model.elements[e].technology = short(&words[1])?;
                Ok(())
            }
            ("archetypes", _) => wrong(Says::NotSupported, &[&words[0]]),
            ("enterprise", _) => wrong(Says::Removed, &[&words[0], "group"]),
            _ => wrong(Says::Unexpected, &[&words[0]]),
        }
    }

    fn element(&mut self, kind: Kind, words: &[String], parent: Option<usize>, group: Option<usize>) -> Result<usize> {
        // Where the description, the technology and the tags are.
        let (grammar, at) = match kind {
            Kind::Person => ("person <name> [description] [tags]", [2, 0, 3]),
            Kind::System => ("softwareSystem <name> [description] [tags]", [2, 0, 3]),
            Kind::Container => ("container <name> [description] [technology] [tags]", [2, 3, 4]),
            Kind::Component => ("component <name> [description] [technology] [tags]", [2, 3, 4]),
            Kind::Custom => ("element <name> [metadata] [description] [tags]", [3, 2, 4]),
        };
        check(words, 1, at[2], grammar)?;
        let name = short(&words[1])?;
        if name.trim().is_empty() {
            return wrong(Says::Expected, &[grammar]);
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
        })
    }

    fn group(&mut self, name: &str, outer: Option<usize>) -> Result<usize> {
        if outer.is_some() && self.work.model.separator.is_empty() {
            return wrong(Says::NoGroupSeparator, &[]);
        }
        let (name, line) = (short(name)?, self.line);
        self.work.model.add_group(Group { name, outer, line })
    }

    /// `rest`: the description, the technology and the tags.
    fn relation(
        &mut self,
        id: Option<String>,
        from: &str,
        to: &str,
        rest: &[String],
        inside: Option<usize>,
    ) -> Result<()> {
        if rest.len() > 3 {
            return wrong(Says::TooManyWords, &["<identifier> -> <identifier> [description] [technology] [tags]"]);
        }
        if [from, to].iter().any(|i| self.is_hidden(i)) {
            return self.may_open(Place::Skipped);
        }
        let find = |id: &str| match self.work.model.find(id, inside) {
            Some(Named::Element(e)) => Ok(e),
            None if id.eq_ignore_ascii_case("this") && inside.is_some() => Ok(inside.unwrap_or_default()),
            _ => self.work.not_found(id),
        };
        let (from, to) = (find(from)?, find(to)?);
        let tags = [short("Relationship")].into_iter().chain(tags(word(rest, 2))).collect::<Result<_>>()?;
        let (description, technology) = (long(word(rest, 0))?, short(word(rest, 1))?);
        let relation = Relation { from, to, description, technology, tags, implied_by: None, line: self.line };
        let r = self.work.model.relate(relation)?;
        if let Some(id) = id {
            self.work.model.name(&id, Named::Relation(r))?;
        }
        self.may_open(Place::Relation(r))
    }

    /// Of something in `deploymentEnvironment`.
    fn is_hidden(&self, id: &str) -> bool {
        let id = id.to_lowercase();
        self.hidden.contains(id.rsplit('.').next().unwrap_or("")) && self.work.model.find(&id, None).is_none()
    }

    /// `!element` and `!relationship`: more about something that is declared already.
    fn known(&mut self, first: &str, words: &[String], inside: Option<usize>) -> Result<()> {
        check(words, 1, 1, &format!("{first} <identifier>"))?;
        let id = &words[1];
        let model = &self.work.model;
        let found = model.find(id, inside).or_else(|| model.find_canonical(id).map(Named::Element));
        match (first, found) {
            ("!element", Some(Named::Element(e))) => {
                let group = self.blocks.last().and_then(|b| b.group);
                if group.is_some() && self.work.model.elements[e].kind != Kind::Custom {
                    self.work.model.elements[e].group = group;
                }
                self.may_open(Place::Element(e))
            }
            ("!relationship", Some(Named::Relation(r))) => self.may_open(Place::Relation(r)),
            _ if self.is_hidden(id) || id.starts_with("Deployment") || id.starts_with("InfrastructureNode://") => {
                self.may_open(Place::Skipped)
            }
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
            "styles" => return self.must_open(Place::Styles, "styles {"),
            "theme" | "themes" | "terminology" => return self.no_style(words),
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
        let subject = short(&words[1..key].join(" "))?.to_string();
        self.work.views.push(View {
            kind,
            line: self.line,
            key: its_key,
            title: short(title)?.to_string(),
            description: long(word(words, key + after.max(1)))?.to_string(),
            subject: None,
            words: subject,
            direction: Direction::Down,
            is_first: false,
            is_made: false,
            picks: Vec::new(),
            trouble: None,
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
            "autolayout" => {
                // The distances say nothing to this layout.
                check(words, 0, 3, "autoLayout [tb|bt|lr|rl] [rankSeparation] [nodeSeparation]")?;
                view.direction = match word(words, 1).to_ascii_lowercase().as_str() {
                    "" | "tb" => Direction::Down,
                    "bt" => Direction::Up,
                    "lr" => Direction::Right,
                    "rl" => Direction::Left,
                    _ => return wrong(Says::WrongValue, &[&words[1]]),
                };
            }
            "include" | "exclude" => {
                check(words, 1, usize::MAX - 1, &format!("{first} <identifier|expression>"))?;
                view.picks.push(Pick { line, is_in: first == "include", what: words[1..].to_vec() });
            }
            _ => return wrong(Says::Unexpected, &[&words[0]]),
        }
        Ok(())
    }

    fn in_style(&mut self, of_relations: bool, tag: Rc<str>, first: &str, words: &[String]) -> Result<()> {
        const OF_ELEMENTS: [&str; 10] = [
            "icon",
            "iconposition",
            "width",
            "height",
            "strokewidth",
            "fontsize",
            "border",
            "opacity",
            "metadata",
            "description",
        ];
        const OF_RELATIONS: [&str; 7] = ["thickness", "routing", "jump", "fontsize", "width", "position", "opacity"];
        let value = word(words, 1);
        let color = styles::color(value);
        let look = match first {
            "color" | "colour" => Look { color, ..Look::default() },
            "background" if !of_relations => Look { background: color, ..Look::default() },
            "stroke" if !of_relations => Look { stroke: color, ..Look::default() },
            "shape" if !of_relations => {
                check(words, 1, 1, "shape <shape>")?;
                match styles::shape(value) {
                    Ok(Some(shape)) => Look { shape: Some(shape), ..Look::default() },
                    Ok(None) => return self.no_style(words),
                    Err(()) => return wrong(Says::WrongValue, &[value]),
                }
            }
            "style" | "dashed" if of_relations => {
                check(words, 1, 1, "style <solid|dashed|dotted>")?;
                let dash = match (first, value.to_ascii_lowercase().as_str()) {
                    ("style", "solid") | ("dashed", "false") => Dash::Solid,
                    ("style", "dashed") | ("dashed", "true") => Dash::Dashed,
                    ("style", "dotted") => Dash::Dotted,
                    _ => return wrong(Says::WrongValue, &[value]),
                };
                Look { dash: Some(dash), ..Look::default() }
            }
            f if (if of_relations { &OF_RELATIONS[..] } else { &OF_ELEMENTS }).contains(&f) => {
                return self.no_style(words);
            }
            _ => return wrong(Says::Unexpected, &[&words[0]]),
        };
        if look == Look::default() {
            check(words, 1, 1, &format!("{} <#rrggbb|color name>", words[0]))?;
            self.work.no_color.push((self.line, value.into()));
        }
        // Structurizr takes the look of the frame of a group from here too. An element may have such a tag as well.
        if !of_relations && (&*tag == "Group" || tag.starts_with("Group:")) {
            self.no_style(words)?;
        }
        self.work.styles.add(of_relations, tag, look);
        Ok(())
    }
}
