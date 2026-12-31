//! The list of views of a text.

use super::model::{At, Kind, Named};
use super::parse::{Direction, View, Work};
use super::*;
use crate::diagram_wire::{self as wire, cut, ViewKind, LARGEST_VIEW_KEY, LARGEST_VIEW_NAME, MOST_VIEWS};
use std::collections::HashMap;

/// What the views are about. It is looked for when the whole model is known: a view about nothing stays in the list, and
/// says why it cannot be drawn. Those before `first` know it.
pub fn find_subjects(work: &mut Work, first: usize) {
    for v in first..work.views.len() {
        let subject = subject(work, &work.views[v]);
        let environment = environment(work, &work.views[v]);
        // It looks like the one it is taken from, and has its words if it has none of its own.
        let base = work.views[v].filter.as_ref().map(|f| &work.views[f.base]);
        let taken = base.map(|b| ((b.direction, b.ranks, b.gaps), b.title.clone(), b.description.clone()));
        let view = &mut work.views[v];
        if let Some((layout, title, description)) = taken {
            (view.direction, view.ranks, view.gaps) = layout;
            for (own, taken) in [(&mut view.title, title), (&mut view.description, description)] {
                if own.is_empty() {
                    *own = taken;
                }
            }
        }
        match (subject, environment) {
            (Ok(subject), Ok(environment)) => (view.subject, view.environment) = (subject, environment),
            (Err(wrong), _) | (_, Err(wrong)) => view.trouble = Some(wrong),
        }
    }
}

fn subject(work: &Work, view: &View) -> Result<Option<usize>> {
    let (kinds, says): (&[Kind], _) = match view.kind {
        ViewKind::Context | ViewKind::Container | ViewKind::Deployment => (&[Kind::System], Says::NotASystem),
        ViewKind::Component => (&[Kind::Container], Says::NotAContainer),
        ViewKind::Dynamic => (&[Kind::System, Kind::Container], Says::NotASystemOrContainer),
        _ => return Ok(None),
    };
    let word = &view.words[0];
    if word == "*" && matches!(view.kind, ViewKind::Deployment | ViewKind::Dynamic) {
        return Ok(None);
    }
    match work.model.find(word, At::Top) {
        Some(Named::Element(e)) if kinds.contains(&work.model.elements[e].kind) => Ok(Some(e)),
        Some(_) => wrong(says, &[word]),
        None => work.not_found(word),
    }
}

/// By its identifier or its name. Something has to be in it.
fn environment(work: &Work, view: &View) -> Result<Option<usize>> {
    let (ViewKind::Deployment, Some(word)) = (view.kind, view.words.get(1)) else { return Ok(None) };
    let model = &work.model;
    let found = match model.find(word, At::Top) {
        Some(Named::Environment(e)) => Some(e),
        _ => model.environment(word),
    };
    let has_some = |e: &usize| (0..model.elements.len()).any(|n| model.environment_of(n) == Some(*e));
    found.filter(has_some).map_or_else(|| work.not_found(word), |e| Ok(Some(e)))
}

/// The views that Structurizr makes when the text has none.
pub fn make(work: &mut Work) -> Result<()> {
    let model = &work.model;
    let mut all = vec![(ViewKind::Landscape, None, None)];
    let by_name = |kind: Kind, parent: Option<usize>| {
        let is_it = |e: &usize| model.elements[*e].kind == kind && model.elements[*e].parent == parent;
        let mut found: Vec<usize> = (0..model.elements.len()).filter(is_it).collect();
        found.sort_by_key(|e| &model.elements[*e].name);
        found
    };
    'all: for system in by_name(Kind::System, None) {
        all.push((ViewKind::Context, Some(system), None));
        let containers = by_name(Kind::Container, Some(system));
        if !containers.is_empty() {
            all.push((ViewKind::Container, Some(system), None));
        }
        for container in containers {
            let has_some = |e: &model::Element| e.parent == Some(container);
            if model.elements.iter().any(has_some) {
                all.push((ViewKind::Component, Some(container), None));
            }
            if all.len() > MOST_VIEWS {
                break 'all;
            }
        }
    }
    let mut environments: Vec<usize> = (0..model.environments.len()).collect();
    environments.sort_by_key(|e| &model.environments[*e].name);
    for environment in environments {
        let there = (0..model.elements.len()).filter(|e| model.environment_of(*e) == Some(environment));
        let mut systems: Vec<Option<usize>> = Vec::new();
        for e in there.clone() {
            if let Some(system) = model.of(e).and_then(|of| model.around(of).last()) {
                systems.push(Some(system));
            }
        }
        systems.sort_by_key(|s| s.map(|s| (&model.elements[s].name, s)));
        systems.dedup();
        if systems.is_empty() && there.clone().any(|e| model.elements[e].kind == Kind::Infrastructure) {
            systems.push(None);
        }
        all.extend(systems.into_iter().map(|s| (ViewKind::Deployment, s, Some(environment))));
        if all.len() > MOST_VIEWS {
            break;
        }
    }
    if all.len() > MOST_VIEWS {
        return too_many(Says::TooManyViews, MOST_VIEWS);
    }
    work.views =
        all.into_iter().map(|(kind, subject, environment)| View { environment, ..made(kind, subject) }).collect();
    Ok(())
}

fn made(kind: ViewKind, subject: Option<usize>) -> View {
    View {
        kind,
        line: 0,
        key: String::new(),
        title: String::new(),
        description: String::new(),
        subject,
        environment: None,
        words: Vec::new(),
        direction: Direction::Down,
        ranks: None,
        gaps: None,
        is_first: false,
        is_made: true,
        picks: vec![parse::Pick { line: 0, is_in: true, what: vec!["*".into()] }],
        steps: Vec::new(),
        filter: None,
        trouble: None,
        model: None,
    }
}

/// In the order of the text, and where each of them is in `Work::views`. Those that others are taken from are not here.
pub fn list(work: &Work) -> (Views, Vec<usize>) {
    let mut is_base = vec![false; work.views.len()];
    work.views.iter().filter_map(|v| v.filter.as_ref()).for_each(|f| is_base[f.base] = true);
    let places: Vec<usize> = (0..work.views.len()).filter(|v| !is_base[*v]).collect();
    let first = places.iter().position(|v| work.views[*v].is_first).unwrap_or(0);
    // How many views without a key say the same about themselves.
    let mut same: HashMap<String, u32> = HashMap::new();
    let one = |(i, v): (usize, &View)| {
        let name = name(work, v);
        let own = if v.key.is_empty() {
            let own = format!("{}\0{}\0{}\0{name}", v.kind.name(), v.is_made, v.words.join(" "));
            let number = same.entry(own.clone()).or_default();
            *number += 1;
            format!("{own}\0{number}")
        } else {
            format!("key\0{}", v.key)
        };
        wire::View {
            id: number(&own),
            kind: v.kind,
            name: cut(&name, LARGEST_VIEW_NAME).into(),
            key: cut(&v.key, LARGEST_VIEW_KEY).into(),
            made: v.is_made,
            first: i == first,
        }
    };
    let all = places.iter().map(|v| &work.views[*v]).enumerate().map(one).collect();
    (all, places)
}

/// By its key, also one that others are taken from. `Err`: the keys there are.
pub fn by_key(work: &Work, key: &str) -> std::result::Result<usize, Vec<String>> {
    let found = work.views.iter().position(|v| !v.key.is_empty() && v.key == key);
    found.ok_or_else(|| work.views.iter().map(|v| v.key.clone()).filter(|k| !k.is_empty()).collect())
}

/// The title, or what the view is about.
pub fn name(work: &Work, view: &View) -> String {
    let model = &work.model;
    if !view.title.is_empty() {
        return view.title.clone();
    }
    // That one is not a filtered one itself.
    if let Some(filter) = &view.filter {
        return name(work, &work.views[filter.base]);
    }
    if let Some(environment) = view.environment {
        let environment = &model.environments[environment].name;
        return view
            .subject
            .map_or_else(|| environment.to_string(), |s| format!("{} - {environment}", model.path(s, " - ")));
    }
    match view.subject {
        Some(e) => model.path(e, " - "),
        None if view.words.first().is_some_and(|w| w == "*") => String::new(),
        None => view.words.join(" "),
    }
}

/// FNV-1a: the same in every process.
fn number(text: &str) -> u64 {
    text.bytes().fold(0xcbf2_9ce4_8422_2325, |n, b| (n ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3))
}
