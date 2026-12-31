//! Structurizr DSL: the text becomes a model and a list of views, and one view becomes a scene that
//! assets/structurizr-glue.js draws. The language is that of Structurizr 5.0.3; what it means there is compared in
//! tests/structurizr.
//!
//! The text may be written by anybody. So it is read without recursion, everything that grows is counted before it is
//! made, and nothing is taken from outside: no files but those that the plugin gives, no variables of the environment.

mod expression;
mod model;
mod parse;
mod scene;
mod select;
mod steps;
mod styles;
#[cfg(test)]
mod tests;
mod views;

use crate::diagram_wire::{Failure, Fault, Link, Views, Warning};
use crate::structurizr_lines::{wrong, Result, Wrong};
use crate::structurizr_says::{Says, NEXT};
use std::collections::HashMap;
use std::sync::Arc;

/// Levels of `{ }`, of groups and of boxes in a picture.
const DEEPEST: usize = 64;
const MOST_ELEMENTS: usize = 2_000;
/// With the implied ones.
const MOST_RELATIONS: usize = 10_000;
/// Of a dynamic view, and of all of them.
const MOST_STEPS: usize = 2_000;
const MOST_STEPS_OF_ALL: usize = 10_000;
/// Of a name, a technology, a tag, a key; of a description. In bytes, with the values of constants in them.
const LONGEST_NAME: usize = 1 << 10;
const LONGEST_DESCRIPTION: usize = 4 << 10;
/// Tags, properties and elements that `!elements`, `!relationships` and archetypes hand out: one line may do it for all.
const MOST_CHANGES: usize = 1_000_000;
/// So many lines are named in a warning.
const MOST_LINES: usize = 10;
/// Of `autoLayout`.
const MOST_DISTANCE: u16 = 1000;

/// What the text includes, with numbers from 1 as in `Link`.
#[derive(Default)]
pub struct Files<'a> {
    texts: &'a [Arc<str>],
    /// By the file and the path in it. A folder has several.
    links: HashMap<(u32, &'a str), Vec<u32>>,
}

impl<'a> Files<'a> {
    pub fn new(texts: &'a [Arc<str>], all: &'a [Link]) -> Files<'a> {
        let mut links: HashMap<_, Vec<u32>> = HashMap::new();
        all.iter().for_each(|l| links.entry((l.from, &*l.path)).or_default().push(l.to));
        Files { texts, links }
    }
}

fn too_many<T>(says: Says, most: usize) -> Result<T> {
    wrong(says, &[&most.to_string()])
}

impl Wrong {
    fn at(&self, line: u32) -> Failure {
        let fault = match self.says {
            Says::TooDeep
            | Says::TooManyElements
            | Says::TooManyRelations
            | Says::TooManyViews
            | Says::TooManySteps
            | Says::TooManyChanges
            | Says::TooLongText
            | Says::TooManyIncludes
            | Says::TooLongValues => Fault::Limit,
            Says::NoSuchView => Fault::Kind,
            _ => Fault::Text,
        };
        Failure { code: self.says.code().into(), ..Failure::new(fault, line, values(&self.values)) }
    }
}

fn values(all: &[String]) -> String {
    // Of a long value only its start says something.
    let short = |v: &String| crate::diagram_wire::cut(v, 200).replace(NEXT, " ");
    all.iter().map(short).collect::<Vec<_>>().join(&NEXT.to_string())
}

/// A view of a text, ready to be drawn.
pub struct Drawn {
    /// See scene.rs.
    pub scene: String,
    pub kind: &'static str,
    pub title: String,
    pub warnings: Vec<Warning>,
    pub views: Views,
}

/// `dark`: the theme of the app. `view`: see `Request::Draw`. `tell` gets the list of views before anything that may take long.
pub fn read(
    text: &str,
    files: &Files,
    dark: bool,
    view: Option<u64>,
    tell: impl FnOnce(&Views),
) -> std::result::Result<Drawn, Failure> {
    let work = parse::parse(text, files)?;
    // Not all views of the text are in the list.
    let (views, places) = views::list(&work);
    tell(&views);
    let failed = |failure: Failure| Failure { views: views.clone(), ..work.places.put(failure) };
    if work.model.elements.is_empty() {
        return Err(failed(Wrong { says: Says::Nothing, values: Vec::new() }.at(0)));
    }
    let known = view.and_then(|id| views.iter().position(|v| v.id == id));
    let Some(at) = known.or_else(|| views.iter().position(|v| v.first)) else {
        return Err(failed(Wrong { says: Says::Nothing, values: Vec::new() }.at(0)));
    };
    let its = &work.views[places[at]];
    let content = select::content(&work, its).map_err(failed)?;
    let scene = scene::scene(&work, its, &content, dark).map_err(failed)?;
    let warnings = [
        (Says::Incomplete, &work.not_run),
        (Says::NoStyle, &work.no_style),
        (Says::NoColor, &work.no_color),
        (Says::NoNumber, &work.no_number),
    ];
    let warnings = warnings.into_iter().filter(|w| !w.1.is_empty()).map(|(says, lines)| {
        let mut lines: Vec<u32> = lines.iter().map(|l| work.places.top(l.0)).collect();
        lines.dedup();
        let more = if lines.len() > MOST_LINES { ", …" } else { "" };
        let named: Vec<String> = lines.iter().take(MOST_LINES).map(u32::to_string).collect();
        Warning { code: says.code().into(), text: named.join(", ") + more }
    });
    let warnings = warnings.collect();
    Ok(Drawn { scene, kind: its.kind.name(), title: views[at].name.clone(), warnings, views })
}
