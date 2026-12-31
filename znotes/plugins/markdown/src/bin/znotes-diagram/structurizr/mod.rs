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
mod theme;
mod views;

use crate::diagram_wire::{
    By, Failure, Fault, Link, Styling, Views, Warning, LARGEST_VIEW_NAME, MOST_ICONS, MOST_WARNINGS,
};
use crate::structurizr_lines::{wrong, Result, Wrong};
use crate::structurizr_says::{Says, NEXT};
use scene::Scene;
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

/// What the text includes, and its themes and icons, with numbers from 1 as in `Link`.
pub struct Files<'a> {
    texts: &'a [Arc<str>],
    /// By the file and the path in it. A folder has several.
    links: HashMap<(u32, &'a str), Vec<u32>>,
    styling: &'a Styling,
    themes: HashMap<(u32, &'a str), u32>,
    icons: HashMap<(By, &'a str), u32>,
}

impl<'a> Files<'a> {
    pub fn new(texts: &'a [Arc<str>], all: &'a [Link], styling: &'a Styling) -> Files<'a> {
        let mut links: HashMap<_, Vec<u32>> = HashMap::new();
        all.iter().for_each(|l| links.entry((l.from, &*l.path)).or_default().push(l.to));
        let themes = styling.named.iter().map(|l| ((l.from, &*l.path), l.to)).collect();
        let icons = styling.shown.iter().map(|l| ((l.by, &*l.name), l.to)).collect();
        Files { texts, links, styling, themes, icons }
    }
}

#[cfg(test)]
impl Default for Files<'_> {
    fn default() -> Self {
        static NONE: Styling = Styling { themes: vec![], named: vec![], icons: vec![], shown: vec![] };
        Files::new(&[], &[], &NONE)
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
    /// See `Drawing::wanted`.
    pub wanted: Vec<(u32, Arc<str>)>,
}

/// Every icon that a theme names, each one once. What is no theme has none.
pub fn icons(theme: &str) -> Vec<Arc<str>> {
    let mut seen = std::collections::HashSet::new();
    let all = theme::read(theme).unwrap_or_default().into_iter().filter_map(|s| s.icon);
    all.filter(|i| i != theme::ONE_TOO_MANY && seen.insert(i.clone())).map(Into::into).collect()
}

/// See `Request::Draw`.
#[derive(Clone, Copy, Default)]
pub struct Which<'a> {
    pub view: Option<u64>,
    pub key: Option<&'a str>,
}

/// Of the keys that a message names, in bytes. It is shorter than `LARGEST_NOTE`.
const MOST_KEYS: usize = 3 << 10;

fn no_such_key(key: &str, all: &[String]) -> Failure {
    if all.is_empty() {
        return Wrong { says: Says::NoKeys, values: vec![key.into()] }.at(0);
    }
    let mut failure = Wrong { says: Says::NoSuchKey, values: vec![key.into()] }.at(0);
    let (mut named, mut between) = (String::new(), "");
    for one in all {
        named += between;
        between = ", ";
        if named.len() + one.len() > MOST_KEYS {
            named.push('…');
            break;
        }
        named += one;
    }
    failure.message = format!("{}{NEXT}{named}", failure.message);
    failure
}

/// `dark`: the theme of the app. `tell` gets the list of views before anything that may take long.
pub fn read(
    text: &str,
    files: &Files,
    dark: bool,
    which: Which,
    tell: impl FnOnce(&Views),
) -> std::result::Result<Drawn, Failure> {
    let work = parse::parse(text, files)?;
    let (views, its) = match which.key {
        Some(key) => {
            let its = views::by_key(&work, key).map_err(|all| no_such_key(key, &all))?;
            (Views::default(), Some(its))
        }
        None => {
            // Not all views of the text are in the list.
            let (views, places) = views::list(&work);
            tell(&views);
            let known = which.view.and_then(|id| views.iter().position(|v| v.id == id));
            let its = known.or_else(|| views.iter().position(|v| v.first)).map(|at| places[at]);
            (views, its)
        }
    };
    let failed = |failure: Failure| Failure { views: views.clone(), ..work.places.put(failure) };
    let Some(its) = its.filter(|_| !work.model.elements.is_empty()) else {
        return Err(failed(Wrong { says: Says::Nothing, values: Vec::new() }.at(0)));
    };
    let its = &work.views[its];
    let content = select::content(&work, its).map_err(failed)?;
    let Scene { text: scene, wanted, is_without } = scene::scene(&work, its, &content, dark, files).map_err(failed)?;
    let warnings = [
        (Says::Incomplete, &work.not_run),
        (Says::NoStyle, &work.no_style),
        (Says::NoColor, &work.no_color),
        (Says::NoNumber, &work.no_number),
        (Says::Foreign, &work.foreign),
    ];
    let warnings = warnings.into_iter().filter(|w| !w.1.is_empty()).map(|(says, lines)| {
        let mut lines: Vec<u32> = lines.iter().map(|l| work.places.top(l.0)).collect();
        lines.dedup();
        let more = if lines.len() > MOST_LINES { ", …" } else { "" };
        let named: Vec<String> = lines.iter().take(MOST_LINES).map(u32::to_string).collect();
        Warning { code: says.code().into(), text: named.join(", ") + more }
    });
    let of_themes = work
        .bad_themes
        .iter()
        .map(|name| Warning { code: Says::BadTheme.code().into(), text: values(std::slice::from_ref(name)) });
    let of_icons = is_without.then(|| Warning { code: Says::NoIcons.code().into(), text: String::new() });
    let warnings = warnings.chain(of_icons).chain(of_themes).take(MOST_WARNINGS).collect();
    let title = crate::diagram_wire::cut(&views::name(&work, its), LARGEST_VIEW_NAME).into();
    Ok(Drawn { scene, kind: its.kind.name(), title, warnings, views, wanted })
}
