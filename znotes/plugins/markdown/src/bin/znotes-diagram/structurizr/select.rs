//! What is in a view: `include` and `exclude` in their order, by the rules of Structurizr.

use super::model::{Kind, Named};
use super::parse::{View, Work};
use super::*;
use crate::diagram_wire::ViewKind;

/// In the order they came in.
#[derive(Debug, Default)]
pub struct Content {
    pub elements: Vec<usize>,
    pub relations: Vec<usize>,
}

pub fn is_drawn(kind: ViewKind) -> bool {
    matches!(kind, ViewKind::Landscape | ViewKind::Context | ViewKind::Container | ViewKind::Component)
}

pub fn content(work: &Work, view: &View) -> std::result::Result<Content, Failure> {
    let at_view = |says: Says, values: &[&str]| {
        Err(Wrong { says, values: values.iter().map(|v| v.to_string()).collect() }.at(view.line))
    };
    if let Some(trouble) = &view.trouble {
        return Err(trouble.at(view.line));
    }
    match view.kind {
        ViewKind::Custom | ViewKind::Image => return at_view(Says::NoSuchView, &[view.kind.name()]),
        kind if !is_drawn(kind) => return at_view(Says::NoViewYet, &[kind.name()]),
        _ => {}
    }
    let mut content = Selection {
        work,
        view,
        has: vec![false; work.model.elements.len()],
        relates: vec![false; work.model.relations.len()],
        content: Content::default(),
    };
    if view.kind == ViewKind::Context {
        view.subject.into_iter().for_each(|s| _ = content.add(s));
    }
    for pick in &view.picks {
        for what in &pick.what {
            content.pick(what, pick.is_in).map_err(|w| w.at(pick.line))?;
        }
    }
    let content = content.content;
    if content.elements.is_empty() {
        return at_view(Says::EmptyView, &[]);
    }
    Ok(content)
}

/// Elements and relationships that an expression names.
#[derive(Default)]
struct Found {
    elements: Vec<usize>,
    relations: Vec<usize>,
}

struct Selection<'a> {
    work: &'a Work,
    view: &'a View,
    has: Vec<bool>,
    relates: Vec<bool>,
    content: Content,
}

/// Those znotes does not know are here too: otherwise they would be taken for names.
fn is_expression(text: &str) -> bool {
    const STARTS: [&str; 16] = [
        "element==",
        "element!=",
        "element.type==",
        "element.tag==",
        "element.tag!=",
        "element.technology==",
        "element.technology!=",
        "element.properties[",
        "element.parent==",
        "element.group==",
        "relationship==",
        "relationship.tag==",
        "relationship.tag!=",
        "relationship.properties[",
        "relationship.source==",
        "relationship.destination==",
    ];
    text.contains("->") || STARTS.iter().any(|s| after(text, s).is_some())
}

/// What stands after this start, whatever letters it is written in.
fn after<'a>(text: &'a str, start: &str) -> Option<&'a str> {
    let head = text.get(..start.len())?;
    head.eq_ignore_ascii_case(start).then(|| &text[start.len()..])
}

impl Selection<'_> {
    fn kind(&self, element: usize) -> Kind {
        self.work.model.elements[element].kind
    }

    fn parent(&self, element: usize) -> Option<usize> {
        self.work.model.elements[element].parent
    }

    /// Neither what it is in nor what is in it stands in the view.
    fn is_free(&self, element: usize) -> bool {
        let model = &self.work.model;
        !self.content.elements.iter().any(|e| model.is_inside(*e, element) || model.is_inside(element, *e))
    }

    /// May elements of this kind be in such a view?
    fn is_for(&self, kind: Kind) -> bool {
        match kind {
            Kind::Custom | Kind::Person | Kind::System => true,
            Kind::Container => matches!(self.view.kind, ViewKind::Container | ViewKind::Component),
            Kind::Component => self.view.kind == ViewKind::Component,
        }
    }

    /// With its relationships to all that is there already. `false`: it cannot be in this view.
    fn add(&mut self, element: usize) -> bool {
        let kind = self.kind(element);
        let subject = self.view.subject;
        let is_around = subject.is_some_and(|s| self.work.model.around(s).any(|e| e == element));
        let may = match (self.view.kind, kind) {
            (_, Kind::Custom | Kind::Person) => true,
            (ViewKind::Landscape | ViewKind::Context, _) => kind == Kind::System,
            _ => self.is_for(kind) && !is_around && self.is_free(element),
        };
        if !may {
            return false;
        }
        if !std::mem::replace(&mut self.has[element], true) {
            self.content.elements.push(element);
        }
        let work = self.work;
        for r in work.model.out[element].iter().chain(&work.model.into[element]) {
            self.relate(*r);
        }
        true
    }

    fn relate(&mut self, relation: usize) {
        let its = &self.work.model.relations[relation];
        if self.has[its.from] && self.has[its.to] && !std::mem::replace(&mut self.relates[relation], true) {
            self.content.relations.push(relation);
        }
    }

    fn remove(&mut self, element: usize) -> Result<()> {
        if self.view.kind == ViewKind::Context && self.view.subject == Some(element) {
            return wrong(Says::IsTheSubject, &[&self.work.model.elements[element].name]);
        }
        if std::mem::replace(&mut self.has[element], false) {
            self.content.elements.retain(|e| *e != element);
            let relations = &self.work.model.relations;
            self.keep_relations(|r| relations[r].from != element && relations[r].to != element);
        }
        Ok(())
    }

    fn keep_relations(&mut self, stays: impl Fn(usize) -> bool) {
        let relates = &mut self.relates;
        self.content.relations.retain(|r| {
            relates[*r] = stays(*r);
            relates[*r]
        });
    }

    fn all(&self, kind: Kind, parent: Option<usize>) -> Vec<usize> {
        let is_it = |e: &usize| self.kind(*e) == kind && self.parent(*e) == parent;
        (0..self.work.model.elements.len()).filter(is_it).collect()
    }

    /// The element, and those of the kind that are related to it.
    fn add_near(&mut self, element: usize, kind: Kind) {
        if !self.add(element) {
            return;
        }
        let model = &self.work.model;
        let near = model.out[element].iter().map(|r| model.relations[*r].to);
        for e in near.chain(model.into[element].iter().map(|r| model.relations[*r].from)) {
            if self.kind(e) == kind {
                self.add(e);
            }
        }
    }

    /// `*` is what such a view mostly shows. With `*?` only relationships of its subject stay.
    fn add_usual(&mut self, all_relations: bool) {
        let subject = self.view.subject;
        let core = match self.view.kind {
            ViewKind::Context => subject.into_iter().collect(),
            ViewKind::Container => self.all(Kind::Container, subject),
            ViewKind::Component => self.all(Kind::Component, subject),
            _ => {
                for e in self.all(Kind::System, None).into_iter().chain(self.all(Kind::Person, None)) {
                    self.add(e);
                }
                for e in self.content.elements.clone() {
                    self.add_near(e, Kind::Custom);
                }
                return;
            }
        };
        for e in &core {
            self.add(*e);
            if self.view.kind == ViewKind::Component {
                let model = &self.work.model;
                for c in self.all(Kind::Container, subject.and_then(|s| self.parent(s))) {
                    if model.are_related(c, *e) || model.are_related(*e, c) {
                        self.add(c);
                    }
                }
            }
            for kind in [Kind::Custom, Kind::Person, Kind::System] {
                self.add_near(*e, kind);
            }
        }
        if !all_relations {
            let mut is_core = vec![false; self.has.len()];
            core.iter().for_each(|e| is_core[*e] = true);
            let relations = &self.work.model.relations;
            self.keep_relations(|r| is_core[relations[r].from] || is_core[relations[r].to]);
        }
    }

    fn pick(&mut self, what: &str, is_in: bool) -> Result<()> {
        if is_in && (what == "*" || what == "element==*") {
            self.add_usual(true);
            return Ok(());
        }
        if is_in && what == "*?" {
            self.add_usual(false);
            return Ok(());
        }
        let is_name = !is_expression(what);
        let found = self.find(what)?;
        for e in found.elements {
            if !is_in {
                self.remove(e)?;
            } else if !self.add(e) && is_name && !self.is_for(self.kind(e)) {
                return wrong(Says::NotInThisView, &[what]);
            }
        }
        if is_in {
            found.relations.into_iter().for_each(|r| self.relate(r));
        } else if !found.relations.is_empty() {
            let mut goes = vec![false; self.relates.len()];
            found.relations.iter().for_each(|r| goes[*r] = true);
            self.keep_relations(|r| !goes[r]);
        }
        Ok(())
    }

    fn elements(&self, is_it: impl Fn(usize) -> bool) -> Result<Found> {
        let elements = (0..self.work.model.elements.len()).filter(|e| is_it(*e)).collect();
        Ok(Found { elements, relations: Vec::new() })
    }

    fn relations(&self, is_it: impl Fn(usize) -> bool) -> Result<Found> {
        let relations = (0..self.work.model.relations.len()).filter(|r| is_it(*r)).collect();
        Ok(Found { elements: Vec::new(), relations })
    }

    /// `whole`: for a name, with what is in the group or implied by the relationship.
    fn named(&self, id: &str) -> Result<Found> {
        let model = &self.work.model;
        match model.find(id, None) {
            Some(Named::Element(e)) => Ok(Found { elements: vec![e], relations: Vec::new() }),
            // Structurizr does not count elements of its own kinds to a group here.
            Some(Named::Group(g)) => self.elements(|e| self.kind(e) != Kind::Custom && model.is_in_group(e, g)),
            Some(Named::Relation(r)) => self.relations(|x| x == r || model.relations[x].implied_by == Some(r)),
            None => self.work.not_found(id),
        }
    }

    /// An expression may have another one in it, but not without end: these signs are taken off before the rest is read.
    fn find(&self, text: &str) -> Result<Found> {
        let model = &self.work.model;
        let mut what = text.trim();
        // It says the same as what stands after it.
        for _ in 0..DEEPEST {
            match after(what, "element==").or_else(|| after(what, "relationship==")) {
                Some("*") => what = if after(what, "element==").is_some() { "*" } else { "*->*" },
                Some(rest) => what = rest.trim(),
                None => break,
            }
        }
        let no = || wrong(Says::NoExpression, &[text]);
        // Names, tags and types have neither of these.
        if what.contains("&&") || what.contains("||") {
            return no();
        }
        if what == "*" {
            return self.elements(|_| true);
        }
        if let Some(rest) = after(what, "element!=") {
            let is_not = self.mask(self.side(rest, text)?.unwrap_or_else(|| (0..model.elements.len()).collect()));
            return self.elements(|e| !is_not[e]);
        }
        if let Some(rest) = after(what, "relationship.source==") {
            let from = self.side(rest, text)?.map(|s| self.mask(s));
            return self.relations(|r| from.as_ref().is_none_or(|f| f[model.relations[r].from]));
        }
        if let Some(rest) = after(what, "relationship.destination==") {
            let to = self.side(rest, text)?.map(|s| self.mask(s));
            return self.relations(|r| to.as_ref().is_none_or(|t| t[model.relations[r].to]));
        }
        if what.contains("->") {
            return self.arrow(what, text);
        }
        if let Some(rest) = after(what, "relationship.tag==") {
            return self.relations(|r| self.has_tags(r, rest));
        }
        if let Some(rest) = after(what, "relationship.tag!=") {
            return self.relations(|r| !self.has_tags(r, rest));
        }
        if is_expression(what) {
            return match self.about(what)? {
                Some(is_it) => self.elements(|e| is_it[e]),
                None => no(),
            };
        }
        self.named(what)
    }

    /// `a -> b`, and `->a`, `a->`, `->a->`: the element with those it is related to.
    fn arrow(&self, what: &str, text: &str) -> Result<Found> {
        let model = &self.work.model;
        let (before, behind) = (what.strip_prefix("->"), what.strip_suffix("->"));
        if before.is_none() && behind.is_none() {
            let (from, to) = what.split_once("->").unwrap_or((what, ""));
            let (from, to) = (self.side(from, text)?, self.side(to, text)?);
            let (from, to) = (from.map(|s| self.mask(s)), to.map(|s| self.mask(s)));
            let fits = |mask: &Option<Vec<bool>>, e: usize| mask.as_ref().is_none_or(|m| m[e]);
            return self.relations(|r| fits(&from, model.relations[r].from) && fits(&to, model.relations[r].to));
        }
        let middle = what.strip_prefix("->").unwrap_or(what);
        let middle = middle.strip_suffix("->").unwrap_or(middle).trim();
        if middle.is_empty() {
            return wrong(Says::Unexpected, &["->"]);
        }
        let Some(own) = self.side(middle, text)? else { return self.elements(|_| true) };
        let mut elements = own.clone();
        for e in own {
            if before.is_some() {
                elements.extend(model.into[e].iter().map(|r| model.relations[*r].from));
            }
            if behind.is_some() {
                elements.extend(model.out[e].iter().map(|r| model.relations[*r].to));
            }
        }
        let mut seen = vec![false; model.elements.len()];
        elements.retain(|e| !std::mem::replace(&mut seen[*e], true));
        Ok(Found { elements, relations: Vec::new() })
    }

    /// Elements at one end of a relationship: a name or a simple expression. `None`: any.
    fn side(&self, text: &str, whole: &str) -> Result<Option<Vec<usize>>> {
        let mut text = text.trim();
        for _ in 0..DEEPEST {
            text = after(text, "element==").map_or(text, str::trim);
        }
        if text == "*" {
            return Ok(None);
        }
        if is_expression(text) {
            return match self.about(text)? {
                Some(is_it) => Ok(Some((0..is_it.len()).filter(|e| is_it[*e]).collect())),
                None => wrong(Says::NoExpression, &[whole]),
            };
        }
        let found = self.named(text)?;
        if found.relations.is_empty() {
            Ok(Some(found.elements))
        } else {
            self.work.not_found(text)
        }
    }

    fn mask(&self, elements: Vec<usize>) -> Vec<bool> {
        let mut mask = vec![false; self.work.model.elements.len()];
        elements.into_iter().for_each(|e| mask[e] = true);
        mask
    }

    /// A condition for an element: its type, its tags, its parent. `None`: another one.
    fn about(&self, text: &str) -> Result<Option<Vec<bool>>> {
        let model = &self.work.model;
        let elements = |is_it: &dyn Fn(usize) -> bool| Ok(Some((0..model.elements.len()).map(is_it).collect()));
        let has_all = |e: usize, wanted: &str| {
            let own = &model.elements[e].tags;
            wanted.split(',').map(str::trim).all(|t| own.iter().any(|o| **o == *t))
        };
        if let Some(name) = after(text, "element.type==") {
            let kind = match name.trim().to_ascii_lowercase().as_str() {
                "custom" => Kind::Custom,
                "person" => Kind::Person,
                "softwaresystem" => Kind::System,
                "container" => Kind::Container,
                "component" => Kind::Component,
                _ => return wrong(Says::WrongValue, &[name]),
            };
            return elements(&|e| self.kind(e) == kind);
        }
        if let Some(wanted) = after(text, "element.tag==") {
            return elements(&|e| has_all(e, wanted));
        }
        if let Some(wanted) = after(text, "element.tag!=") {
            return elements(&|e| !has_all(e, wanted));
        }
        if let Some(id) = after(text, "element.parent==") {
            let Some(Named::Element(parent)) = model.find(id.trim(), None) else { return self.work.not_found(id) };
            return elements(&|e| self.parent(e) == Some(parent));
        }
        Ok(None)
    }

    /// An implied relationship has the tags of the one that implies it.
    fn has_tags(&self, relation: usize, wanted: &str) -> bool {
        let its = &self.work.model.relations[relation];
        let of_other = its.implied_by.into_iter().flat_map(|r| &self.work.model.relations[r].tags);
        let own: Vec<_> = its.tags.iter().chain(of_other).collect();
        wanted.split(',').map(str::trim).all(|t| own.iter().any(|o| ***o == *t))
    }
}
