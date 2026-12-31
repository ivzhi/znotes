//! What is in a view: `include` and `exclude` in their order, by the rules of Structurizr.

use super::expression::{is_expression, Finder, For};
use super::model::{At, Kind, Model};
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
    let model = work.model_of(view);
    let mut content = Selection {
        work,
        model,
        view,
        has: vec![false; model.elements.len()],
        relates: vec![false; model.relations.len()],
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

/// A relationship needs both of its ends. Those that `-/>` has taken away later are not in earlier views either.
fn keep_related(work: &Work, content: &mut Content) {
    let mut has = vec![false; work.model.elements.len()];
    content.elements.iter().for_each(|e| has[*e] = true);
    let stays = |r: &model::Relation| has[r.from] && has[r.to] && !r.is_gone;
    content.relations.retain(|r| stays(&work.model.relations[*r]));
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

struct Selection<'a> {
    work: &'a Work,
    model: &'a Model,
    view: &'a View,
    has: Vec<bool>,
    relates: Vec<bool>,
    content: Content,
}

impl Selection<'_> {
    fn kind(&self, element: usize) -> Kind {
        self.model.elements[element].kind
    }

    fn parent(&self, element: usize) -> Option<usize> {
        self.model.elements[element].parent
    }

    /// Neither what it is in nor what is in it stands in the view.
    fn is_free(&self, element: usize) -> bool {
        let model = self.model;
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
        let is_around = subject.is_some_and(|s| self.model.around(s).any(|e| e == element));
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
        let model = self.model;
        for r in model.out[element].iter().chain(&model.into[element]) {
            self.relate(*r);
        }
        true
    }

    /// Of the same environment, and not a system together with what is in it.
    fn may_be_deployed(&self, element: usize) -> bool {
        let model = self.model;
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
            for node in self.model.around(element).skip(1) {
                self.add(node);
            }
        }
    }

    /// `false`: there is nothing in it. Nodes are at most `DEEPEST` levels deep.
    fn add_node(&mut self, node: usize) -> bool {
        let model = self.model;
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
            (Some(environment), Kind::System | Kind::Container) => self.model.instances(element, environment),
            _ => vec![element],
        }
    }

    fn relate(&mut self, relation: usize) {
        let its = &self.model.relations[relation];
        if self.has[its.from] && self.has[its.to] && !std::mem::replace(&mut self.relates[relation], true) {
            self.content.relations.push(relation);
        }
    }

    fn remove(&mut self, element: usize) -> Result<()> {
        if self.view.kind == ViewKind::Context && self.view.subject == Some(element) {
            return wrong(Says::IsTheSubject, &[&self.model.elements[element].name]);
        }
        if std::mem::replace(&mut self.has[element], false) {
            self.content.elements.retain(|e| *e != element);
            let relations = &self.model.relations;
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
        (0..self.model.elements.len()).filter(is_it).collect()
    }

    /// The element, and those of the kind that are related to it.
    fn add_near(&mut self, element: usize, kind: Kind) {
        if !self.add(element) {
            return;
        }
        let model = self.model;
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
                let model = self.model;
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
            let relations = &self.model.relations;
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
        let asks = if is_deployment { For::Deployment } else { For::Static };
        let finder = Finder { work: self.work, model: self.model, at: At::Top, asks };
        // In a deployment view `element!=*` and the like may still be a system: `deployed` below.
        let found = if is_name && what != "*" { finder.named(what)? } else { finder.all(what)? };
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
        let relations = &self.model.relations;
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
            all.extend(&self.model.children[e]);
            self.remove(e)?;
        }
        Ok(())
    }
}
