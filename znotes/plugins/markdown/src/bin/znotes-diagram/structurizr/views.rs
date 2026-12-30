//! The list of views of a text.

use super::model::{Kind, Model, Named};
use super::parse::{Direction, View, Work};
use super::*;
use crate::diagram_wire::{self as wire, cut, ViewKind, LARGEST_VIEW_KEY, LARGEST_VIEW_NAME, MOST_VIEWS};
use std::collections::HashMap;

/// What the views are about. It is looked for when the whole model is known: a view about nothing stays in the list, and
/// says why it cannot be drawn.
pub fn find_subjects(work: &mut Work) {
    for v in 0..work.views.len() {
        let view = &work.views[v];
        let wanted = match view.kind {
            ViewKind::Context | ViewKind::Container => (Kind::System, Says::NotASystem),
            ViewKind::Component => (Kind::Container, Says::NotAContainer),
            _ => continue,
        };
        let found = match work.model.find(&view.words, None) {
            Some(Named::Element(e)) if work.model.elements[e].kind == wanted.0 => Ok(e),
            Some(_) => wrong(wanted.1, &[&view.words]),
            None => work.not_found(&view.words),
        };
        let view = &mut work.views[v];
        match found {
            Ok(e) => view.subject = Some(e),
            Err(wrong) => view.trouble = Some(wrong),
        }
    }
}

/// The views that Structurizr makes when the text has none.
pub fn make(work: &mut Work) -> Result<()> {
    let model = &work.model;
    let mut all = vec![(ViewKind::Landscape, None)];
    let by_name = |kind: Kind, parent: Option<usize>| {
        let is_it = |e: &usize| model.elements[*e].kind == kind && model.elements[*e].parent == parent;
        let mut found: Vec<usize> = (0..model.elements.len()).filter(is_it).collect();
        found.sort_by_key(|e| &model.elements[*e].name);
        found
    };
    'all: for system in by_name(Kind::System, None) {
        all.push((ViewKind::Context, Some(system)));
        let containers = by_name(Kind::Container, Some(system));
        if !containers.is_empty() {
            all.push((ViewKind::Container, Some(system)));
        }
        for container in containers {
            let has_some = |e: &model::Element| e.parent == Some(container);
            if model.elements.iter().any(has_some) {
                all.push((ViewKind::Component, Some(container)));
            }
            if all.len() > MOST_VIEWS {
                break 'all;
            }
        }
    }
    if all.len() > MOST_VIEWS {
        return too_many(Says::TooManyViews, MOST_VIEWS);
    }
    work.views = all.into_iter().map(|(kind, subject)| made(kind, subject)).collect();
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
        words: String::new(),
        direction: Direction::Down,
        is_first: false,
        is_made: true,
        picks: vec![parse::Pick { line: 0, is_in: true, what: vec!["*".into()] }],
        trouble: None,
    }
}

/// In the order of the text.
pub fn list(work: &Work) -> Views {
    let first = work.views.iter().position(|v| v.is_first).unwrap_or(0);
    // How many views without a key say the same about themselves.
    let mut same: HashMap<String, u32> = HashMap::new();
    let one = |(i, v): (usize, &View)| {
        let name = name(&work.model, v);
        let own = if v.key.is_empty() {
            let own = format!("{}\0{}\0{}\0{name}", v.kind.name(), v.is_made, v.words);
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
    work.views.iter().enumerate().map(one).collect()
}

/// The title, or what the view is about.
fn name(model: &Model, view: &View) -> String {
    if !view.title.is_empty() {
        return view.title.clone();
    }
    match view.subject {
        Some(e) => model.path(e, " - "),
        None if view.words == "*" => String::new(),
        None => view.words.clone(),
    }
}

/// FNV-1a: the same in every process.
fn number(text: &str) -> u64 {
    text.bytes().fold(0xcbf2_9ce4_8422_2325, |n, b| (n ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3))
}
