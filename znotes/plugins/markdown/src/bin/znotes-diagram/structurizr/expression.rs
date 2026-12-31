//! What an expression means: `element.tag==A && element.technology==B`, `->a->`, `a -> b` and the others, by the rules of
//! Structurizr. Some of the rules are odd: of `x && y && z` only the first two count, and `&&` is looked for before `||`.

use super::model::{At, Kind, Model, Named};
use super::parse::Work;
use super::*;

/// Elements and relationships that an expression names.
#[derive(Debug, Default)]
pub struct Found {
    pub elements: Vec<usize>,
    pub relations: Vec<usize>,
}

/// Who asks. It decides which types there are, and what a system is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum For {
    /// `!elements` and `!relationships`.
    Model,
    Static,
    /// A system or a container is its instances there.
    Deployment,
}

pub struct Finder<'a> {
    pub work: &'a Work,
    /// The one of `work`, or one that it was before.
    pub model: &'a Model,
    /// Where the names stand.
    pub at: At,
    pub asks: For,
}

/// Those znotes does not know are here too: otherwise they would be taken for names.
pub fn is_expression(text: &str) -> bool {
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

/// `[name]==value`, without the first `[`.
fn property(text: &str) -> Option<(&str, &str)> {
    let name = text.split_once(']')?.0;
    text.contains("]==").then(|| Some((name, text.split_once("==")?.1)))?
}

impl Finder<'_> {
    /// An expression, with `&&` or `||` in it or without them.
    pub fn all(&self, text: &str) -> Result<Found> {
        self.both(text, 0)
    }

    fn both(&self, text: &str, depth: usize) -> Result<Found> {
        // One may have another one in it, but not without end.
        if depth >= DEEPEST {
            return too_many(Says::TooDeep, DEEPEST);
        }
        let sign = if text.contains(" && ") { " && " } else { " || " };
        let mut parts = text.split(sign);
        let first = parts.next().unwrap_or_default();
        let Some(second) = parts.next() else { return self.one(first, false, depth) };
        if second.trim().is_empty() {
            return wrong(Says::Unexpected, &[sign.trim()]);
        }
        let (mut first, second) = (self.one(first, false, depth)?, self.one(second, false, depth)?);
        let model = self.model;
        let of = |all: &[usize], count: usize| {
            let mut mask = vec![false; count];
            all.iter().for_each(|i| mask[*i] = true);
            mask
        };
        let lists = [
            (&mut first.elements, second.elements, model.elements.len()),
            (&mut first.relations, second.relations, model.relations.len()),
        ];
        for (first, second, count) in lists {
            if sign == " && " {
                let is_there = of(&second, count);
                first.retain(|i| is_there[*i]);
            } else {
                let is_there = of(first, count);
                first.extend(second.into_iter().filter(|i| !is_there[*i]));
            }
        }
        Ok(first)
    }

    /// `is_named`: it stands after `element==` or the like, so if it is a name, it has to be a known one.
    fn one(&self, text: &str, is_named: bool, depth: usize) -> Result<Found> {
        let model = self.model;
        let what = text.trim();
        if depth >= DEEPEST {
            return too_many(Says::TooDeep, DEEPEST);
        }
        if what == "*" {
            return self.elements(|_| true);
        }
        if let Some(rest) = after(what, "element==") {
            return self.one(rest, true, depth + 1);
        }
        if let Some(rest) = after(what, "element!=") {
            let is_it = self.mask(&self.one(rest, true, depth + 1)?.elements);
            return self.elements(|e| !is_it[e]);
        }
        if let Some(rest) = after(what, "relationship==") {
            return self.one(if rest == "*" { "*->*" } else { rest }, true, depth + 1);
        }
        if what.starts_with("->") || what.ends_with("->") {
            return self.near(what, depth);
        }
        if what.contains("->") {
            let mut ends = what.split("->");
            let mut end = || self.end(ends.next().unwrap_or_default(), depth);
            let (from, to) = (end()?, end()?);
            return self.relations(|r| from[model.relations[r].from] && to[model.relations[r].to]);
        }
        if let Some(id) = after(what, "element.parent==") {
            let Some(Named::Element(parent)) = model.find(id.trim(), self.at) else { return self.work.not_found(id) };
            return self.elements(|e| model.elements[e].parent == Some(parent));
        }
        if let Some(name) = after(what, "element.type==") {
            let kind = self.kind(name)?;
            return self.elements(|e| model.elements[e].kind == kind);
        }
        let has_all = |e: usize, tags: &str| {
            tags.split(',').map(str::trim).all(|t| model.tags_of_element(e).any(|own| **own == *t))
        };
        if let Some(tags) = after(what, "element.tag==") {
            return self.elements(|e| has_all(e, tags));
        }
        if let Some(tags) = after(what, "element.tag!=") {
            return self.elements(|e| !has_all(e, tags));
        }
        if let Some(name) = after(what, "element.technology==") {
            return self.elements(|e| self.technology(e).is_some_and(|t| t == name));
        }
        if let Some(name) = after(what, "element.technology!=") {
            return self.elements(|e| self.technology(e).is_some_and(|t| t != name));
        }
        if let Some((name, value)) = after(what, "element.properties[").and_then(property) {
            // An instance has those of its original too.
            let has = |e: usize| model.elements[e].has(name, value);
            return self.elements(|e| has(e) || model.of(e).is_some_and(has));
        }
        // One that follows from another has the tags and the properties of that one.
        let other = |r: usize| model.relations[r].implied_by;
        let has_all = |r: usize, tags: &str| {
            let own = |tag: &str, r: usize| model.own_tags(r).iter().any(|t| **t == *tag);
            tags.split(',').map(str::trim).all(|t| own(t, r) || other(r).is_some_and(|r| own(t, r)))
        };
        if let Some(tags) = after(what, "relationship.tag==") {
            return self.relations(|r| has_all(r, tags));
        }
        if let Some(tags) = after(what, "relationship.tag!=") {
            return self.relations(|r| !has_all(r, tags));
        }
        if let Some((name, value)) = after(what, "relationship.properties[").and_then(property) {
            let has = |r: usize| model.said_of(r).is_some_and(|s| s.has(name, value));
            return self.relations(|r| has(r) || other(r).is_some_and(has));
        }
        if let Some(rest) = after(what, "relationship.source==") {
            let from = self.end(rest, depth)?;
            return self.relations(|r| from[model.relations[r].from]);
        }
        if let Some(rest) = after(what, "relationship.destination==") {
            let to = self.end(rest, depth)?;
            return self.relations(|r| to[model.relations[r].to]);
        }
        if is_expression(what) {
            return wrong(Says::NoExpression, &[text]);
        }
        if is_named {
            return self.named(what);
        }
        // Structurizr says nothing about one that is not there or has no instances, and does not take relationships.
        let own = match model.find(what, self.at) {
            Some(Named::Element(e)) => vec![e],
            Some(Named::Group(g)) => self.group(g),
            _ => Vec::new(),
        };
        Ok(Found { elements: self.deployed(own), relations: Vec::new() })
    }

    /// An element, what is in a group, or a relationship with those that follow from it.
    pub fn named(&self, id: &str) -> Result<Found> {
        let model = self.model;
        let own = match model.find(id, self.at) {
            Some(Named::Element(e)) => vec![e],
            Some(Named::Group(g)) => self.group(g),
            Some(Named::Relation(r)) => return self.relations(|x| x == r || model.relations[x].implied_by == Some(r)),
            _ => return self.work.not_found(id),
        };
        let has_some = !own.is_empty();
        let elements = self.deployed(own);
        match (elements.is_empty(), has_some) {
            (true, true) => wrong(Says::NoInstances, &[id]),
            (true, false) => wrong(Says::NothingFound, &[id]),
            _ => Ok(Found { elements, relations: Vec::new() }),
        }
    }

    fn group(&self, group: usize) -> Vec<usize> {
        let model = self.model;
        // Structurizr does not count elements of its own kinds to a group here.
        let is_in = |e: &usize| model.elements[*e].kind != Kind::Custom && model.is_made_in_group(*e, group);
        (0..model.elements.len()).filter(is_in).collect()
    }

    /// In a deployment view, instances in place of systems and containers: those in all environments.
    fn deployed(&self, elements: Vec<usize>) -> Vec<usize> {
        if self.asks != For::Deployment {
            return elements;
        }
        let model = self.model;
        let is_original = |e: &usize| matches!(model.elements[*e].kind, Kind::System | Kind::Container);
        let (originals, mut others): (Vec<_>, Vec<_>) = elements.into_iter().partition(is_original);
        let is_it = self.mask(&originals);
        others.extend((0..model.elements.len()).filter(|e| model.of(*e).is_some_and(|of| is_it[of])));
        others
    }

    /// `->a`, `a->`, `->a->`: the element with those it is related to.
    fn near(&self, what: &str, depth: usize) -> Result<Found> {
        let model = self.model;
        let (before, behind) = (what.strip_prefix("->"), what.strip_suffix("->"));
        let middle = before.unwrap_or(what);
        let middle = middle.strip_suffix("->").unwrap_or(middle).trim();
        if middle.is_empty() {
            return wrong(Says::Unexpected, &["->"]);
        }
        let own = if middle == "*" || is_expression(middle) {
            self.both(middle, depth + 1)?.elements
        } else {
            let found = self.named(middle)?;
            if !found.relations.is_empty() {
                return self.work.not_found(middle);
            }
            found.elements
        };
        if own.is_empty() {
            return wrong(Says::NothingFound, &[middle]);
        }
        let mut elements = own.clone();
        let fits = |e: &usize| {
            let kind = model.elements[*e].kind;
            self.asks != For::Deployment || kind == Kind::Custom || !kind.is_static()
        };
        for e in own {
            if before.is_some() {
                elements.extend(model.into[e].iter().map(|r| model.relations[*r].from).filter(fits));
            }
            if behind.is_some() {
                elements.extend(model.out[e].iter().map(|r| model.relations[*r].to).filter(fits));
            }
        }
        let mut seen = vec![false; model.elements.len()];
        elements.retain(|e| !std::mem::replace(&mut seen[*e], true));
        Ok(Found { elements, relations: Vec::new() })
    }

    /// Elements at one end of a relationship. A system is not its instances here: a relationship between instances follows
    /// from that of the originals.
    fn end(&self, text: &str, depth: usize) -> Result<Vec<bool>> {
        let model = self.model;
        let text = text.trim();
        if text == "*" || is_expression(text) {
            return Ok(self.mask(&self.both(text, depth + 1)?.elements));
        }
        match model.find(text, self.at) {
            Some(Named::Element(e)) => Ok(self.mask(&[e])),
            Some(Named::Group(g)) => Ok(self.mask(&self.group(g))),
            _ => self.work.not_found(text),
        }
    }

    fn kind(&self, name: &str) -> Result<Kind> {
        let (is_static, is_deployed) = (self.asks != For::Deployment, self.asks != For::Static);
        Ok(match name.trim().to_ascii_lowercase().as_str() {
            "custom" => Kind::Custom,
            "softwaresystem" => Kind::System,
            "container" => Kind::Container,
            "person" if is_static => Kind::Person,
            "component" if is_static => Kind::Component,
            "deploymentnode" if is_deployed => Kind::Node,
            "infrastructurenode" if is_deployed => Kind::Infrastructure,
            "softwaresysteminstance" if is_deployed => Kind::SystemInstance,
            "containerinstance" if is_deployed => Kind::ContainerInstance,
            _ => return wrong(Says::WrongValue, &[name]),
        })
    }

    /// `None`: elements of this kind have none.
    fn technology(&self, element: usize) -> Option<&str> {
        let its = &self.model.elements[element];
        match its.kind {
            Kind::ContainerInstance => self.technology(its.deployed.as_ref()?.of?),
            kind => kind.has_technology().then_some(&*its.technology),
        }
    }

    fn elements(&self, is_it: impl Fn(usize) -> bool) -> Result<Found> {
        let elements = (0..self.model.elements.len()).filter(|e| is_it(*e)).collect();
        Ok(Found { elements, relations: Vec::new() })
    }

    fn relations(&self, is_it: impl Fn(usize) -> bool) -> Result<Found> {
        let is_there = |r: &usize| !self.model.relations[*r].is_gone && is_it(*r);
        let relations = (0..self.model.relations.len()).filter(is_there).collect();
        Ok(Found { elements: Vec::new(), relations })
    }

    fn mask(&self, elements: &[usize]) -> Vec<bool> {
        let mut mask = vec![false; self.model.elements.len()];
        elements.iter().for_each(|e| mask[*e] = true);
        mask
    }
}
