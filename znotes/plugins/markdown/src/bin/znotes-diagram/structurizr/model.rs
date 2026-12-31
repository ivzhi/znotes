//! People, systems and what is between them.

use super::*;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Kind {
    /// `element` of the language: whatever the author means.
    Custom,
    Person,
    System,
    Container,
    Component,
    /// `deploymentNode`: it is drawn as a frame around what runs on it.
    Node,
    Infrastructure,
    SystemInstance,
    ContainerInstance,
}

impl Kind {
    pub fn is_static(self) -> bool {
        !matches!(self, Kind::Node | Kind::Infrastructure) && !self.is_instance()
    }

    pub fn is_instance(self) -> bool {
        matches!(self, Kind::SystemInstance | Kind::ContainerInstance)
    }

    /// Does Structurizr let one of this kind be related to one of the other?
    pub fn may_use(self, other: Kind) -> bool {
        match (self, other) {
            (Kind::Custom, _) | (_, Kind::Custom) => true,
            (Kind::Node, _) => matches!(other, Kind::Node | Kind::Infrastructure),
            (Kind::Infrastructure, _) => !other.is_static(),
            _ if self.is_instance() => other == Kind::Infrastructure,
            _ => other.is_static(),
        }
    }

    pub fn has_technology(self) -> bool {
        matches!(self, Kind::Container | Kind::Component | Kind::Node | Kind::Infrastructure)
    }

    pub fn tag(self) -> Option<&'static str> {
        match self {
            Kind::Custom => None,
            Kind::Person => Some("Person"),
            Kind::System => Some("Software System"),
            Kind::Container => Some("Container"),
            Kind::Component => Some("Component"),
            Kind::Node => Some("Deployment Node"),
            Kind::Infrastructure => Some("Infrastructure Node"),
            Kind::SystemInstance => Some("Software System Instance"),
            Kind::ContainerInstance => Some("Container Instance"),
        }
    }

    /// In a canonical name.
    fn canonical(self) -> &'static str {
        match self {
            Kind::Custom => "Custom",
            Kind::Person => "Person",
            Kind::System => "SoftwareSystem",
            Kind::Container => "Container",
            Kind::Component => "Component",
            Kind::Node => "DeploymentNode",
            Kind::Infrastructure => "InfrastructureNode",
            Kind::SystemInstance => "SoftwareSystemInstance",
            Kind::ContainerInstance => "ContainerInstance",
        }
    }
}

/// Names and values. Of those with the same name the last one counts.
pub type Properties = Vec<(Rc<str>, Rc<str>)>;

fn has(properties: &Properties, name: &str, value: &str) -> bool {
    properties.iter().rfind(|p| *p.0 == *name).is_some_and(|p| *p.1 == *value)
}

#[derive(Debug, Clone)]
pub struct Element {
    pub kind: Kind,
    pub name: Rc<str>,
    pub description: Rc<str>,
    pub technology: Rc<str>,
    /// Its own ones come after those of its kind.
    pub tags: Vec<Rc<str>>,
    pub properties: Properties,
    pub parent: Option<usize>,
    pub group: Option<usize>,
    /// Where a click leads, if the plugin finds the address in the text of the diagram too.
    pub url: Option<Rc<str>>,
    /// `!element` may put it into another group later. An expression with a group means those that were made there.
    pub first_group: Option<usize>,
    /// Where it is declared.
    pub line: u32,
    /// In full, in small letters.
    pub id: Option<Rc<str>>,
    /// If it belongs to a deployment environment.
    pub deployed: Option<Deployed>,
}

impl Element {
    pub fn has(&self, name: &str, value: &str) -> bool {
        has(&self.properties, name, value)
    }
}

#[derive(Debug, Clone)]
pub struct Deployed {
    pub environment: usize,
    /// How many of a node there are, as the author says it.
    pub count: Rc<str>,
    /// What an instance is one of, and its number on its node.
    pub of: Option<usize>,
    pub number: usize,
    /// Deployment groups of an instance, by numbers: a bit for each.
    groups: Vec<u64>,
}

impl Deployed {
    pub fn new(environment: usize) -> Deployed {
        Deployed { environment, count: "1".into(), of: None, number: 0, groups: Vec::new() }
    }

    /// Those without a group are together too.
    fn is_with(&self, other: &Deployed) -> bool {
        self.groups.iter().zip(&other.groups).any(|(a, b)| a & b != 0)
    }
}

#[derive(Debug, Clone)]
pub struct Environment {
    pub name: Rc<str>,
    id: Option<Rc<str>>,
    /// In the order they came in.
    instances: Vec<usize>,
}

#[derive(Debug, Clone)]
pub struct Relation {
    pub from: usize,
    pub to: usize,
    pub description: Rc<str>,
    pub technology: Rc<str>,
    /// See `Model::said`. One that the author has not written has none.
    pub said: Option<usize>,
    /// The one that it follows from: it is implied by that one, or it is the same between instances.
    pub implied_by: Option<usize>,
    /// Of the one that the author has written.
    pub line: u32,
    /// `-/>` has taken it away.
    pub is_gone: bool,
}

/// Tags and properties of relationships.
#[derive(Debug, Clone, Default)]
pub struct Said {
    pub tags: Vec<Rc<str>>,
    pub properties: Properties,
    /// As that of an element.
    pub url: Option<Rc<str>>,
    /// It is of several relationships that one line has made.
    pub is_shared: bool,
}

impl Said {
    pub fn has(&self, name: &str, value: &str) -> bool {
        has(&self.properties, name, value)
    }
}

/// Elements that stand together. The same name in the same place is the same group for the picture.
#[derive(Debug, Clone)]
pub struct Group {
    pub name: Rc<str>,
    pub outer: Option<usize>,
    pub line: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Named {
    Element(usize),
    Relation(usize),
    Group(usize),
    Environment(usize),
    /// `Model::deployment_groups`.
    DeploymentGroup(usize),
}

/// Where a name stands: with hierarchical names it says what is meant.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum At {
    Top,
    Element(usize),
    Environment(usize),
}

/// When a relationship of two elements says that those around them are related too.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Implied {
    Never,
    /// If they are not related yet.
    #[default]
    UnlessAny,
    /// If they do not have the same relationship.
    UnlessSame,
}

/// The element and the environment around a name.
type Place = (Kind, Option<usize>, Option<usize>, Rc<str>);

#[derive(Debug, Default, Clone)]
pub struct Model {
    pub elements: Vec<Element>,
    pub relations: Vec<Relation>,
    pub groups: Vec<Group>,
    pub environments: Vec<Environment>,
    /// The environment and the number: groups with the same name are the same one.
    pub deployment_groups: Vec<(usize, usize)>,
    /// Those of one line share it.
    pub said: Vec<Said>,
    pub names: HashMap<Rc<str>, Named>,
    /// Names of elements have those of their parents before them.
    pub is_hierarchical: bool,
    pub implied: Implied,
    /// `structurizr.groupSeparator`.
    pub separator: String,
    /// Relationships from an element and to it.
    pub out: Vec<Vec<usize>>,
    pub into: Vec<Vec<usize>>,
    /// What is right inside of an element.
    pub children: Vec<Vec<usize>>,
    group_numbers: HashMap<Rc<str>, usize>,
    pairs: HashMap<(usize, usize), Vec<usize>>,
    taken: HashSet<Place>,
}

pub fn check_name(id: &str) -> Result<()> {
    let is_good = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == '-';
    if id.is_empty() || id.starts_with('-') || !id.chars().all(is_good) {
        wrong(Says::WrongName, &[id])
    } else {
        Ok(())
    }
}

impl Model {
    pub fn add(&mut self, element: Element) -> Result<usize> {
        if self.elements.len() >= MOST_ELEMENTS {
            return too_many(Says::TooManyElements, MOST_ELEMENTS);
        }
        // Many instances of the same may stand on one node. All the others have names of their own there.
        let kind = if element.kind == Kind::Infrastructure { Kind::Node } else { element.kind };
        let environment = element.deployed.as_ref().map(|d| d.environment);
        let place = (kind, element.parent, environment, element.name.clone());
        if !kind.is_instance() && !self.taken.insert(place) {
            return wrong(Says::Exists, &[&element.name]);
        }
        let number = self.elements.len();
        if let Some(parent) = element.parent {
            self.children[parent].push(number);
        }
        self.elements.push(element);
        self.out.push(Vec::new());
        self.into.push(Vec::new());
        self.children.push(Vec::new());
        Ok(number)
    }

    /// One of these that stands there already, not in an environment.
    pub fn declared(&self, kind: Kind, parent: Option<usize>, name: &Rc<str>) -> Option<usize> {
        if !self.taken.contains(&(kind, parent, None, name.clone())) {
            return None;
        }
        self.elements.iter().position(|e| e.kind == kind && e.parent == parent && e.name == *name)
    }

    pub fn add_environment(&mut self, name: Rc<str>) -> Result<usize> {
        if self.environments.len() >= MOST_ELEMENTS {
            return too_many(Says::TooManyElements, MOST_ELEMENTS);
        }
        if self.environment(&name).is_some() {
            return wrong(Says::Exists, &[&name]);
        }
        self.environments.push(Environment { name, id: None, instances: Vec::new() });
        Ok(self.environments.len() - 1)
    }

    pub fn environment(&self, name: &str) -> Option<usize> {
        self.environments.iter().position(|e| *e.name == *name)
    }

    pub fn add_deployment_group(&mut self, environment: usize, name: Rc<str>) -> Result<usize> {
        if self.deployment_groups.len() >= MOST_ELEMENTS {
            return too_many(Says::TooManyElements, MOST_ELEMENTS);
        }
        // The first one is that of instances without a group: it has a name too.
        let next = self.group_numbers.len() + 1;
        let number = if &*name == "Default" { 0 } else { *self.group_numbers.entry(name).or_insert(next) };
        self.deployment_groups.push((environment, number));
        Ok(self.deployment_groups.len() - 1)
    }

    /// Puts an instance on a node, and relates it to the other ones as the originals are related.
    pub fn add_instance(&mut self, of: usize, node: usize, groups: &[usize], mut element: Element) -> Result<usize> {
        let environment = self.environment_of(node).unwrap_or_default();
        let mut deployed = Deployed { of: Some(of), ..Deployed::new(environment) };
        for number in groups.iter().map(|g| self.deployment_groups[*g].1).chain(groups.is_empty().then_some(0)) {
            if deployed.groups.len() <= number / 64 {
                deployed.groups.resize(number / 64 + 1, 0);
            }
            deployed.groups[number / 64] |= 1 << (number % 64);
        }
        let others = self.environments[environment].instances.clone();
        let of_this = |e: &&usize| self.elements[**e].parent == Some(node) && self.of(**e) == Some(of);
        deployed.number = others.iter().filter(of_this).count() + 1;
        let near =
            others.into_iter().filter(|o| self.elements[*o].deployed.as_ref().is_some_and(|o| o.is_with(&deployed)));
        let near: Vec<usize> = near.collect();
        element.deployed = Some(deployed);
        let new = self.add(element)?;
        self.environments[environment].instances.push(new);
        for other in near {
            let its = self.of(other).unwrap_or_default();
            self.relate_as((of, its), (new, other))?;
            self.relate_as((its, of), (other, new))?;
        }
        Ok(new)
    }

    fn relate_as(&mut self, originals: (usize, usize), (from, to): (usize, usize)) -> Result<()> {
        for r in self.between(originals.0, originals.1).to_vec() {
            let Relation { description, technology, line, .. } = &self.relations[r];
            let (description, technology, line) = (description.clone(), technology.clone(), *line);
            let implied_by = Some(r);
            self.push(Relation { from, to, description, technology, said: None, implied_by, line, is_gone: false })?;
        }
        Ok(())
    }

    pub fn environment_of(&self, element: usize) -> Option<usize> {
        self.elements[element].deployed.as_ref().map(|d| d.environment)
    }

    /// What this one is an instance of.
    pub fn of(&self, element: usize) -> Option<usize> {
        self.elements[element].deployed.as_ref()?.of
    }

    pub fn instances(&self, of: usize, environment: usize) -> Vec<usize> {
        let all = self.environments[environment].instances.iter().copied();
        all.filter(|i| self.of(*i) == Some(of)).collect()
    }

    /// An instance has those of its original too, and they come first.
    pub fn tags_of_element(&self, element: usize) -> impl Iterator<Item = &Rc<str>> {
        let all = [self.of(element), Some(element)];
        all.into_iter().flatten().flat_map(|e| &self.elements[e].tags)
    }

    /// With those of the relationships that it follows from: one between instances may follow from an implied one.
    pub fn tags_of_relation(&self, relation: usize) -> impl Iterator<Item = &Rc<str>> {
        let before = |r: Option<usize>| r.and_then(|r| self.relations[r].implied_by);
        let outer = before(Some(relation));
        let all = [before(outer), outer, Some(relation)];
        all.into_iter().flatten().flat_map(|r| self.own_tags(r))
    }

    /// An instance has the one of its original, unless it has its own.
    pub fn url_of_element(&self, element: usize) -> Option<&Rc<str>> {
        let of = |e: usize| self.elements[e].url.as_ref();
        of(element).or_else(|| of(self.of(element)?))
    }

    /// Of the relationship that the author has written: this one, or the one that it follows from.
    pub fn url_of_relation(&self, relation: usize) -> Option<&Rc<str>> {
        let mut all = std::iter::successors(Some(relation), |r| self.relations[*r].implied_by);
        all.find_map(|r| self.said_of(r)?.url.as_ref())
    }

    pub fn own_tags(&self, relation: usize) -> &[Rc<str>] {
        self.said_of(relation).map_or(&[], |s| &s.tags)
    }

    pub fn said_of(&self, relation: usize) -> Option<&Said> {
        self.relations[relation].said.map(|s| &self.said[s])
    }

    /// Where to say something about this relationship and no other one.
    pub fn say_of(&mut self, relation: usize) -> usize {
        let its = self.relations[relation].said;
        if let Some(said) = its.filter(|s| !self.said[*s].is_shared) {
            return said;
        }
        let own = its.map_or_else(Said::default, |s| Said { is_shared: false, ..self.said[s].clone() });
        self.said.push(own);
        self.relations[relation].said = Some(self.said.len() - 1);
        self.said.len() - 1
    }

    pub fn add_group(&mut self, group: Group) -> Result<usize> {
        if self.groups.len() >= MOST_ELEMENTS {
            return too_many(Says::TooManyElements, MOST_ELEMENTS);
        }
        self.groups.push(group);
        Ok(self.groups.len() - 1)
    }

    /// An element and all those around it, from the inside. As many as levels of `{ }`.
    pub fn around(&self, element: usize) -> impl Iterator<Item = usize> + '_ {
        std::iter::successors(Some(element), |e| self.elements[*e].parent)
    }

    pub fn is_inside(&self, element: usize, outer: usize) -> bool {
        self.around(element).skip(1).any(|e| e == outer)
    }

    pub fn is_made_in_group(&self, element: usize, group: usize) -> bool {
        // As many as levels of `{ }`, and `group` of a component adds one each time: `add_group` limits them.
        std::iter::successors(self.elements[element].first_group, |g| self.groups[*g].outer).any(|g| g == group)
    }

    pub fn are_related(&self, from: usize, to: usize) -> bool {
        !self.between(from, to).is_empty()
    }

    /// In the order of the text.
    pub fn between(&self, from: usize, to: usize) -> &[usize] {
        self.pairs.get(&(from, to)).map_or(&[], Vec::as_slice)
    }

    pub fn relate(&mut self, relation: Relation) -> Result<usize> {
        let (from, to) = (relation.from, relation.to);
        let ends = [&self.elements[from], &self.elements[to]];
        if !ends[0].kind.may_use(ends[1].kind) {
            return wrong(Says::NotPermitted, &ends.map(|e| &*e.name));
        }
        if self.is_inside(from, to) || self.is_inside(to, from) {
            return wrong(Says::ParentAndChild, &[]);
        }
        if self.has(from, to, &relation.description) {
            return wrong(Says::RelationExists, &[&self.elements[from].name, &self.elements[to].name]);
        }
        let number = self.push(relation)?;
        let is_deployed = [from, to].iter().any(|e| !self.elements[*e].kind.is_static());
        if self.implied == Implied::Never || is_deployed {
            return Ok(number);
        }
        let (sources, targets): (Vec<_>, Vec<_>) = (self.around(from).collect(), self.around(to).collect());
        for (from, to) in sources.iter().flat_map(|f| targets.iter().map(|t| (*f, *t))) {
            let Relation { description, technology, line, .. } = &self.relations[number];
            let is_there = match self.implied {
                Implied::UnlessSame => self.has(from, to, description),
                _ => self.are_related(from, to),
            };
            if from == to || is_there || self.is_inside(from, to) || self.is_inside(to, from) {
                continue;
            }
            let (description, technology, line) = (description.clone(), technology.clone(), *line);
            let implied_by = Some(number);
            self.push(Relation { from, to, description, technology, said: None, implied_by, line, is_gone: false })?;
        }
        Ok(number)
    }

    fn has(&self, from: usize, to: usize, description: &str) -> bool {
        self.between(from, to).iter().any(|r| *self.relations[*r].description == *description)
    }

    fn push(&mut self, relation: Relation) -> Result<usize> {
        if self.relations.len() >= MOST_RELATIONS {
            return too_many(Says::TooManyRelations, MOST_RELATIONS);
        }
        let number = self.relations.len();
        self.pairs.entry((relation.from, relation.to)).or_default().push(number);
        self.out[relation.from].push(number);
        self.into[relation.to].push(number);
        self.relations.push(relation);
        Ok(number)
    }

    /// Its number stays, so that those of others do not change.
    pub fn take_away(&mut self, relation: usize) {
        let its = &mut self.relations[relation];
        its.is_gone = true;
        let (from, to) = (its.from, its.to);
        let pair = self.pairs.entry((from, to)).or_default();
        for list in [pair, &mut self.out[from], &mut self.into[to]] {
            list.retain(|r| *r != relation);
        }
    }

    /// The name of an element has that of its parent before it, if names are hierarchical.
    pub fn name(&mut self, id: &str, what: Named) -> Result<()> {
        check_name(id)?;
        let mut full = id.to_ascii_lowercase();
        // Root nodes and deployment groups stand in their environment.
        let outer = match what {
            Named::Element(e) => match self.elements[e].parent {
                Some(parent) => At::Element(parent),
                None => self.environment_of(e).map_or(At::Top, At::Environment),
            },
            Named::DeploymentGroup(g) => At::Environment(self.deployment_groups[g].0),
            _ => At::Top,
        };
        if let Some(outer) = self.prefix(outer).filter(|_| self.is_hierarchical) {
            full = format!("{outer}.{full}");
        }
        if full.len() > LONGEST_DESCRIPTION {
            return wrong(Says::TooLongText, &[]);
        }
        let full: Rc<str> = full.into();
        // An element of the workspace that this one extends may be declared again.
        if self.names.get(&full) == Some(&what) {
            return Ok(());
        }
        let has_another = matches!(what, Named::Element(e) if self.elements[e].id.is_some());
        if self.names.contains_key(&full) || has_another {
            return wrong(Says::Exists, &[id]);
        }
        match what {
            Named::Element(e) => self.elements[e].id = Some(full.clone()),
            Named::Environment(e) => self.environments[e].id = Some(full.clone()),
            _ => {}
        }
        self.names.insert(full, what);
        Ok(())
    }

    /// What stands before names there. Something without a name of its own cannot be named from outside.
    fn prefix(&self, at: At) -> Option<String> {
        match at {
            At::Top => None,
            At::Element(e) => Some(self.elements[e].id.as_ref().map_or_else(|| format!("?{e}"), |i| i.to_string())),
            At::Environment(e) => {
                Some(self.environments[e].id.as_ref().map_or_else(|| format!("?e{e}"), |i| i.to_string()))
            }
        }
    }

    pub fn find(&self, id: &str, at: At) -> Option<Named> {
        self.find_one(id, at, |_| true)
    }

    /// The nearest one that fits.
    pub fn find_one(&self, id: &str, at: At, fits: impl Fn(Named) -> bool) -> Option<Named> {
        let id = id.to_lowercase();
        let inside = if let At::Element(e) = at { Some(e) } else { None };
        let environment = Some(at).filter(|a| matches!(a, At::Environment(_)));
        let around = inside.into_iter().flat_map(|e| self.around(e)).map(At::Element).chain(environment);
        let around = around.filter(|_| self.is_hierarchical).filter_map(|a| self.prefix(a));
        let near = around.filter_map(|outer| self.names.get(&*format!("{outer}.{id}")));
        near.chain(self.names.get(&*id)).copied().find(|n| fits(*n))
    }

    /// By `Container://System.Container`, `DeploymentNode://Environment/Node` and the like.
    pub fn find_canonical(&self, name: &str) -> Option<usize> {
        let (kind, path) = name.split_once("://")?;
        let is_it = |e: &usize| {
            let element = &self.elements[*e];
            element.kind.canonical() == kind
                && match &element.deployed {
                    Some(deployed) => self.is_at(*e, deployed, path) == Some(true),
                    None => path.ends_with(&*element.name) && self.path(*e, ".") == path,
                }
        };
        (0..self.elements.len()).find(is_it)
    }

    /// Of nodes from the inside, as far as they are the same.
    fn is_at(&self, element: usize, deployed: &Deployed, path: &str) -> Option<bool> {
        let plain = |name: &str| name.replace(['.', '/'], "");
        let mut rest = path;
        for e in self.around(element) {
            if let Some(of) = self.of(e) {
                rest = rest.strip_suffix(&format!("[{}]", deployed.number))?;
                let mut names: Vec<String> = self.around(of).map(|o| plain(&self.elements[o].name)).collect();
                names.reverse();
                rest = rest.strip_suffix(&names.join("."))?;
            } else {
                rest = rest.strip_suffix(&plain(&self.elements[e].name))?;
            }
            rest = rest.strip_suffix('/')?;
        }
        Some(rest == plain(&self.environments[deployed.environment].name))
    }

    /// Names from the outside.
    pub fn path(&self, element: usize, between: &str) -> String {
        let mut names: Vec<&str> = self.around(element).map(|e| &*self.elements[e].name).collect();
        names.reverse();
        names.join(between)
    }
}
