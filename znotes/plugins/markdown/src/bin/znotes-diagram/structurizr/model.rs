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
}

impl Kind {
    pub fn tag(self) -> Option<&'static str> {
        match self {
            Kind::Custom => None,
            Kind::Person => Some("Person"),
            Kind::System => Some("Software System"),
            Kind::Container => Some("Container"),
            Kind::Component => Some("Component"),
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
        }
    }
}

#[derive(Debug)]
pub struct Element {
    pub kind: Kind,
    pub name: Rc<str>,
    pub description: Rc<str>,
    pub technology: Rc<str>,
    /// Its own ones come after those of its kind.
    pub tags: Vec<Rc<str>>,
    pub parent: Option<usize>,
    pub group: Option<usize>,
    /// Where it is declared.
    pub line: u32,
    /// In full, in small letters.
    pub id: Option<Rc<str>>,
}

#[derive(Debug)]
pub struct Relation {
    pub from: usize,
    pub to: usize,
    pub description: Rc<str>,
    pub technology: Rc<str>,
    pub tags: Vec<Rc<str>>,
    /// The one that the author has written, if this one is implied by it.
    pub implied_by: Option<usize>,
    pub line: u32,
}

/// Elements that stand together. The same name in the same place is the same group for the picture.
#[derive(Debug)]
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

#[derive(Default)]
pub struct Model {
    pub elements: Vec<Element>,
    pub relations: Vec<Relation>,
    pub groups: Vec<Group>,
    pub names: HashMap<Rc<str>, Named>,
    /// Names of elements have those of their parents before them.
    pub is_hierarchical: bool,
    pub implied: Implied,
    /// `structurizr.groupSeparator`.
    pub separator: String,
    /// Relationships from an element and to it.
    pub out: Vec<Vec<usize>>,
    pub into: Vec<Vec<usize>>,
    pairs: HashMap<(usize, usize), Vec<usize>>,
    taken: HashSet<(Kind, Option<usize>, Rc<str>)>,
}

impl Model {
    pub fn add(&mut self, element: Element) -> Result<usize> {
        if self.elements.len() >= MOST_ELEMENTS {
            return too_many(Says::TooManyElements, MOST_ELEMENTS);
        }
        if !self.taken.insert((element.kind, element.parent, element.name.clone())) {
            return wrong(Says::Exists, &[&element.name]);
        }
        self.elements.push(element);
        self.out.push(Vec::new());
        self.into.push(Vec::new());
        Ok(self.elements.len() - 1)
    }

    pub fn add_group(&mut self, group: Group) -> Result<usize> {
        if self.groups.len() >= MOST_ELEMENTS {
            return too_many(Says::TooManyElements, MOST_ELEMENTS);
        }
        self.groups.push(group);
        Ok(self.groups.len() - 1)
    }

    /// An element and all those around it, from the inside. As deep as the model: a component is the third.
    pub fn around(&self, element: usize) -> impl Iterator<Item = usize> + '_ {
        std::iter::successors(Some(element), |e| self.elements[*e].parent)
    }

    pub fn is_inside(&self, element: usize, outer: usize) -> bool {
        self.around(element).skip(1).any(|e| e == outer)
    }

    pub fn is_in_group(&self, element: usize, group: usize) -> bool {
        // As many as levels of `{ }`, and `group` of a component adds one each time: `add_group` limits them.
        std::iter::successors(self.elements[element].group, |g| self.groups[*g].outer).any(|g| g == group)
    }

    pub fn are_related(&self, from: usize, to: usize) -> bool {
        self.pairs.contains_key(&(from, to))
    }

    pub fn relate(&mut self, relation: Relation) -> Result<usize> {
        let (from, to) = (relation.from, relation.to);
        if self.is_inside(from, to) || self.is_inside(to, from) {
            return wrong(Says::ParentAndChild, &[]);
        }
        if self.has(from, to, &relation.description) {
            return wrong(Says::RelationExists, &[&self.elements[from].name, &self.elements[to].name]);
        }
        let number = self.push(relation)?;
        if self.implied == Implied::Never {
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
            self.push(Relation { from, to, description, technology, tags: Vec::new(), implied_by, line })?;
        }
        Ok(number)
    }

    fn has(&self, from: usize, to: usize, description: &str) -> bool {
        let all = self.pairs.get(&(from, to));
        all.is_some_and(|all| all.iter().any(|r| *self.relations[*r].description == *description))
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

    /// The name of an element has that of its parent before it, if names are hierarchical.
    pub fn name(&mut self, id: &str, what: Named) -> Result<()> {
        let is_good = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == '-';
        if id.is_empty() || id.starts_with('-') || !id.chars().all(is_good) {
            return wrong(Says::WrongName, &[id]);
        }
        let mut full = id.to_ascii_lowercase();
        if let (Named::Element(e), true) = (what, self.is_hierarchical) {
            if let Some(parent) = self.elements[e].parent {
                // A child of an element without a name cannot be named from outside.
                full = match &self.elements[parent].id {
                    Some(outer) => format!("{outer}.{full}"),
                    None => format!("?{parent}.{full}"),
                };
            }
        }
        if full.len() > LONGEST_DESCRIPTION {
            return wrong(Says::TooLongText, &[]);
        }
        let full: Rc<str> = full.into();
        if self.names.contains_key(&full) {
            return wrong(Says::Exists, &[id]);
        }
        if let Named::Element(e) = what {
            self.elements[e].id = Some(full.clone());
        }
        self.names.insert(full, what);
        Ok(())
    }

    /// What a name means inside of an element.
    pub fn find(&self, id: &str, inside: Option<usize>) -> Option<Named> {
        let id = id.to_lowercase();
        let around = inside.filter(|_| self.is_hierarchical).into_iter().flat_map(|e| self.around(e));
        let near = around.filter_map(|e| match &self.elements[e].id {
            Some(outer) => self.names.get(&*format!("{outer}.{id}")),
            None => self.names.get(&*format!("?{e}.{id}")),
        });
        near.chain(self.names.get(&*id)).next().copied()
    }

    /// By `Container://System.Container` and the like.
    pub fn find_canonical(&self, name: &str) -> Option<usize> {
        let (kind, path) = name.split_once("://")?;
        let is_it = |e: &usize| {
            let element = &self.elements[*e];
            element.kind.canonical() == kind && path.ends_with(&*element.name) && self.path(*e, ".") == path
        };
        (0..self.elements.len()).find(is_it)
    }

    /// Names from the outside.
    pub fn path(&self, element: usize, between: &str) -> String {
        let mut names: Vec<&str> = self.around(element).map(|e| &*self.elements[e].name).collect();
        names.reverse();
        names.join(between)
    }
}
