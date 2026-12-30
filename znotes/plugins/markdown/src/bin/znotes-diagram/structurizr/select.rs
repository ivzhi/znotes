//! What is in a view: `include` and `exclude` in their order, by the rules of Structurizr.

use super::model::{At, Kind, Named};
use super::parse::{Filter, View, Work};
use super::steps::{self, Step};
use super::*;
use crate::diagram_wire::ViewKind;

/// In the order they came in.
#[derive(Debug, Default)]
pub struct Content {
    pub elements: Vec<usize>,
    pub relations: Vec<usize>,
    /// Of a dynamic view, instead of `relations`.
    pub steps: Vec<Step>,
}

pub fn is_drawn(kind: ViewKind) -> bool {
    !matches!(kind, ViewKind::Custom | ViewKind::Image)
}

pub fn content(work: &Work, view: &View) -> std::result::Result<Content, Failure> {
    let at_view = |says: Says, values: &[&str]| {
        Err(Wrong { says, values: values.iter().map(|v| v.to_string()).collect() }.at(view.line))
    };
    if let Some(trouble) = &view.trouble {
        return Err(trouble.at(view.line));
    }
    let mut content = match (&view.filter, view.kind) {
        (_, ViewKind::Custom | ViewKind::Image) => return at_view(Says::NoSuchView, &[view.kind.name()]),
        // That one is not filtered itself.
        (Some(filter), _) => filtered(work, filter, content(work, &work.views[filter.base])?),
        (_, ViewKind::Dynamic) => steps::content(work, view)?,
        _ => selected(work, view)?,
    };
    drop_empty_nodes(work, &mut content);
    if content.elements.is_empty() {
        return at_view(Says::EmptyView, &[]);
    }
    Ok(content)
}

fn selected(work: &Work, view: &View) -> std::result::Result<Content, Failure> {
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
    Ok(content.content)
}

fn filtered(work: &Work, filter: &Filter, mut content: Content) -> Content {
    let model = &work.model;
    let is_one = |tag: &std::rc::Rc<str>| filter.tags.contains(tag);
    // Nodes stay as long as there is something in them.
    let stays = |e: usize| model.elements[e].kind == Kind::Node || model.tags_of_element(e).any(is_one) == filter.is_in;
    content.elements.retain(|e| stays(*e));
    content.relations.retain(|r| model.tags_of_relation(*r).any(is_one) == filter.is_in);
    keep_related(work, &mut content);
    content
}

/// A relationship needs both of its ends.
fn keep_related(work: &Work, content: &mut Content) {
    let mut has = vec![false; work.model.elements.len()];
    content.elements.iter().for_each(|e| has[*e] = true);
    content.relations.retain(|r| has[work.model.relations[*r].from] && has[work.model.relations[*r].to]);
}

/// Structurizr does not draw nodes in which nothing is.
fn drop_empty_nodes(work: &Work, content: &mut Content) {
    let model = &work.model;
    let is_node = |e: usize| model.elements[e].kind == Kind::Node;
    let mut is_full = vec![false; model.elements.len()];
    for e in content.elements.iter().filter(|e| !is_node(**e)) {
        model.around(*e).for_each(|e| is_full[e] = true);
    }
    content.elements.retain(|e| is_full[*e]);
    keep_related(work, content);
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
            _ => false,
        }
    }

    /// With its relationships to all that is there already. `false`: it cannot be in this view.
    fn add(&mut self, element: usize) -> bool {
        let kind = self.kind(element);
        let subject = self.view.subject;
        let is_around = subject.is_some_and(|s| self.work.model.around(s).any(|e| e == element));
        let may = match (self.view.kind, kind) {
            (ViewKind::Deployment, _) => self.may_be_deployed(element),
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

    /// Of the same environment, and not a system together with what is in it.
    fn may_be_deployed(&self, element: usize) -> bool {
        let model = &self.work.model;
        let kind = self.kind(element);
        if kind == Kind::Custom || self.has[element] {
            return true;
        }
        let system = |e: usize| model.of(e).and_then(|of| model.around(of).last());
        let its = system(element);
        let other = if kind == Kind::SystemInstance { Kind::ContainerInstance } else { Kind::SystemInstance };
        let is_other = |e: &usize| self.kind(*e) == other && system(*e) == its;
        let is_subject = kind == Kind::SystemInstance && self.view.subject.is_some() && its == self.view.subject;
        model.environment_of(element) == self.view.environment
            && !is_subject
            && (its.is_none() || !self.content.elements.iter().any(is_other))
    }

    /// With the nodes around it, and a node with what is in it.
    fn add_deployed(&mut self, element: usize) {
        let is_in = if self.kind(element) == Kind::Node { self.add_node(element) } else { self.add(element) };
        if is_in {
            for node in self.work.model.around(element).skip(1) {
                self.add(node);
            }
        }
    }

    /// `false`: there is nothing in it. Nodes are at most `DEEPEST` levels deep.
    fn add_node(&mut self, node: usize) -> bool {
        let work = self.work;
        let model = &work.model;
        if model.environment_of(node) != self.view.environment {
            return false;
        }
        let children =
            |kind: Kind| model.children[node].iter().copied().filter(move |c| model.elements[*c].kind == kind);
        let mut has_some = false;
        for instance in children(Kind::SystemInstance) {
            has_some |= self.add(instance);
        }
        for instance in children(Kind::ContainerInstance) {
            let system = model.of(instance).and_then(|c| self.parent(c));
            if self.view.subject.is_none() || system == self.view.subject {
                has_some |= self.add(instance);
            }
        }
        for infrastructure in children(Kind::Infrastructure) {
            has_some |= self.add(infrastructure);
        }
        for inner in children(Kind::Node) {
            has_some |= self.add_node(inner);
        }
        if has_some {
            self.add(node);
        }
        has_some
    }

    /// In a deployment view a system or a container is its instances.
    fn deployed(&self, element: usize) -> Vec<usize> {
        match (self.view.environment, self.kind(element)) {
            (Some(environment), Kind::System | Kind::Container) => self.work.model.instances(element, environment),
            _ => vec![element],
        }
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
            ViewKind::Deployment => {
                for node in self.all(Kind::Node, None) {
                    self.add_node(node);
                }
                for e in self.content.elements.clone() {
                    self.add_near(e, Kind::Custom);
                }
                return;
            }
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
        let is_deployment = self.view.kind == ViewKind::Deployment;
        if is_in && what == "*?" && !is_deployment {
            self.add_usual(false);
            return Ok(());
        }
        let is_name = !is_expression(what);
        let found = self.find(what)?;
        for e in found.elements {
            if is_deployment {
                if is_in && is_name && matches!(self.kind(e), Kind::Person | Kind::Component) {
                    return wrong(Says::NotInThisView, &[what]);
                }
                for e in self.deployed(e) {
                    if is_in {
                        self.add_deployed(e);
                    } else {
                        self.remove_deployed(e)?;
                    }
                }
            } else if !is_in {
                self.remove(e)?;
            } else if !self.add(e) && is_name && !self.is_for(self.kind(e)) {
                return wrong(Says::NotInThisView, &[what]);
            }
        }
        if found.relations.is_empty() {
            return Ok(());
        }
        let relations = &self.work.model.relations;
        let mut is_it = vec![false; relations.len()];
        found.relations.iter().for_each(|r| is_it[*r] = true);
        // One between systems is those between their instances.
        let is_it = |r: usize| is_it[r] || is_deployment && relations[r].implied_by.is_some_and(|r| is_it[r]);
        if is_in {
            (0..relations.len()).filter(|r| is_it(*r) && !relations[*r].is_gone).for_each(|r| self.relate(r));
        } else {
            self.keep_relations(|r| !is_it(r));
        }
        Ok(())
    }

    fn remove_deployed(&mut self, element: usize) -> Result<()> {
        let mut all = vec![element];
        while let Some(e) = all.pop() {
            all.extend(&self.work.model.children[e]);
            self.remove(e)?;
        }
        Ok(())
    }

    fn elements(&self, is_it: impl Fn(usize) -> bool) -> Result<Found> {
        let elements = (0..self.work.model.elements.len()).filter(|e| is_it(*e)).collect();
        Ok(Found { elements, relations: Vec::new() })
    }

    fn relations(&self, is_it: impl Fn(usize) -> bool) -> Result<Found> {
        let is_there = |r: &usize| !self.work.model.relations[*r].is_gone && is_it(*r);
        let relations = (0..self.work.model.relations.len()).filter(is_there).collect();
        Ok(Found { elements: Vec::new(), relations })
    }

    /// `whole`: for a name, with what is in the group or implied by the relationship.
    fn named(&self, id: &str) -> Result<Found> {
        let model = &self.work.model;
        match model.find(id, At::Top) {
            Some(Named::Element(e)) => Ok(Found { elements: vec![e], relations: Vec::new() }),
            // Structurizr does not count elements of its own kinds to a group here.
            Some(Named::Group(g)) => self.elements(|e| self.kind(e) != Kind::Custom && model.is_in_group(e, g)),
            Some(Named::Relation(r)) => self.relations(|x| x == r || model.relations[x].implied_by == Some(r)),
            _ => self.work.not_found(id),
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
        self.named_here(what)
    }

    /// In a deployment view Structurizr does not know a system or a container without instances. Those in another
    /// environment are enough for it, though the view does not have them.
    fn named_here(&self, id: &str) -> Result<Found> {
        let found = self.named(id)?;
        let model = &self.work.model;
        let is_nowhere = |e: &usize| {
            matches!(self.kind(*e), Kind::System | Kind::Container)
                && !(0..model.elements.len()).any(|i| model.of(i) == Some(*e))
        };
        let is_deployment = self.view.kind == ViewKind::Deployment;
        if is_deployment && !found.elements.is_empty() && found.elements.iter().all(is_nowhere) {
            return self.work.not_found(id);
        }
        Ok(found)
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
        if middle != "*" && !is_expression(middle) {
            self.named_here(middle)?;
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
        if self.view.kind == ViewKind::Deployment {
            elements.retain(|e| !self.kind(*e).is_static() || self.kind(*e) == Kind::Custom);
        }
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
            if self.view.kind != ViewKind::Deployment {
                return Ok(Some(found.elements));
            }
            Ok(Some(found.elements.into_iter().flat_map(|e| self.deployed(e)).collect()))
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
            wanted.split(',').map(str::trim).all(|t| model.tags_of_element(e).any(|o| **o == *t))
        };
        if let Some(name) = after(text, "element.type==") {
            let is_deployment = self.view.kind == ViewKind::Deployment;
            let kind = match name.trim().to_ascii_lowercase().as_str() {
                "custom" => Kind::Custom,
                "softwaresystem" => Kind::System,
                "container" => Kind::Container,
                "person" if !is_deployment => Kind::Person,
                "component" if !is_deployment => Kind::Component,
                "deploymentnode" if is_deployment => Kind::Node,
                "infrastructurenode" if is_deployment => Kind::Infrastructure,
                "softwaresysteminstance" if is_deployment => Kind::SystemInstance,
                "containerinstance" if is_deployment => Kind::ContainerInstance,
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
            let Some(Named::Element(parent)) = model.find(id.trim(), At::Top) else { return self.work.not_found(id) };
            return elements(&|e| self.parent(e) == Some(parent));
        }
        Ok(None)
    }

    /// One that follows from another has the tags of that one.
    fn has_tags(&self, relation: usize, wanted: &str) -> bool {
        let model = &self.work.model;
        let of_other = model.relations[relation].implied_by.into_iter().flat_map(|r| model.own_tags(r));
        let own: Vec<_> = model.own_tags(relation).iter().chain(of_other).collect();
        wanted.split(',').map(str::trim).all(|t| own.iter().any(|o| ***o == *t))
    }
}
