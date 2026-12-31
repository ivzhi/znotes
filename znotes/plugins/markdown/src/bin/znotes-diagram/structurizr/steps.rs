//! What is in a dynamic view: relationships in the order in which they work.

use super::model::{At, Kind, Named};
use super::parse::{self, View, Work};
use super::select::Content;
use super::*;
use std::rc::Rc;

/// One relationship of the model at work.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Step {
    pub relation: usize,
    /// Its number, or what the author says instead.
    pub order: String,
    /// Empty: that of the relationship.
    pub description: String,
    /// If it has one of its own.
    pub url: Option<Rc<str>>,
    /// It goes from the end of the relationship to its start.
    pub is_response: bool,
}

/// Numbers of steps, one for each `{` around.
#[derive(Default)]
struct Counter {
    number: usize,
    has_counted: bool,
    has_steps: bool,
}

pub fn content(work: &Work, view: &View) -> std::result::Result<Content, Failure> {
    let mut content = Content::default();
    let mut has = vec![false; work.model_of(view).elements.len()];
    let mut counters = vec![Counter::default()];
    for step in &view.steps {
        match step {
            parse::Step::Start => {
                let number = counters.last().map_or(0, |c| c.number);
                counters.push(Counter { number, ..Counter::default() });
            }
            parse::Step::End => {
                let inner = counters.pop().unwrap_or_default();
                // Steps after parallel ones have the same numbers. Nothing but `{ }` in it: it holds them together, and
                // those after it go on.
                if let (Some(outer), false) = (counters.last_mut(), inner.has_steps) {
                    outer.number = inner.number + usize::from(!inner.has_counted);
                    outer.has_counted |= !inner.has_counted;
                }
            }
            parse::Step::Is { line, words, url } => {
                let mut step = read(work, view, &mut content, &mut has, words).map_err(|w| w.at(*line))?;
                step.url = url.clone();
                if let Some(counter) = counters.last_mut() {
                    counter.number += 1;
                    (counter.has_counted, counter.has_steps) = (true, true);
                    if step.order.is_empty() {
                        step.order = counter.number.to_string();
                    }
                }
                content.steps.push(step);
            }
        }
    }
    // The same one, said twice.
    let mut seen = std::collections::HashSet::new();
    content.steps.retain(|s| seen.insert((s.relation, s.order.clone(), s.description.clone())));
    Ok(content)
}

/// `[order:] a -> b [description] [technology]` or `[order:] relationship [description]`.
fn read(work: &Work, view: &View, content: &mut Content, has: &mut [bool], words: &[String]) -> Result<Step> {
    const OF_ELEMENTS: &str = "[order:] <identifier> -> <identifier> [description] [technology]";
    const OF_RELATION: &str = "[order:] <identifier> [description]";
    let model = work.model_of(view);
    let (order, words) = match words[0].strip_suffix(':') {
        Some(order) => (order, &words[1..]),
        None => ("", words),
    };
    let word = |i: usize| words.get(i).map_or("", String::as_str);
    let is_by_elements = word(1) == "->";
    let (grammar, least, most) = if is_by_elements { (OF_ELEMENTS, 3, 5) } else { (OF_RELATION, 1, 2) };
    if words.len() < least {
        return wrong(Says::Expected, &[grammar]);
    }
    if words.len() > most {
        return wrong(Says::TooManyWords, &[grammar]);
    }
    if order.len() > LONGEST_NAME || word(least).len() > LONGEST_DESCRIPTION {
        return wrong(Says::TooLongText, &[]);
    }
    let (relation, ends, is_response) = if is_by_elements {
        let find = |id: &str| match model.find(id, At::Top) {
            Some(Named::Element(e)) if model.elements[e].kind.is_static() => Ok(e),
            Some(Named::Element(_)) => wrong(Says::NotInThisView, &[id]),
            _ => work.not_found(id),
        };
        let (from, to) = (find(word(0))?, find(word(2))?);
        let (description, technology) = (word(3), word(4));
        let pick = |all: &[usize], is_answer: bool| {
            if !technology.is_empty() {
                return all.iter().rfind(|r| *model.relations[**r].technology == *technology).copied();
            }
            let same = all.iter().find(|r| !is_answer && *model.relations[**r].description == *description);
            same.or(all.first()).copied()
        };
        let there = pick(model.between(from, to), false).map(|r| (r, false));
        let Some((r, is_response)) = there.or_else(|| pick(model.between(to, from), true).map(|r| (r, true))) else {
            return wrong(Says::NotRelated, &[word(0), word(2)]);
        };
        (r, [from, to], is_response)
    } else {
        let Some(Named::Relation(r)) = model.find(word(0), At::Top) else { return work.not_found(word(0)) };
        (r, [model.relations[r].from, model.relations[r].to], false)
    };
    // Both are looked at before one of them is there.
    for e in ends {
        if !may_add(work, view, content, e) {
            return wrong(Says::NotInThisView, &[&model.elements[e].name]);
        }
    }
    for e in ends {
        if !std::mem::replace(&mut has[e], true) {
            content.elements.push(e);
        }
    }
    Ok(Step { relation, order: order.into(), description: word(least).into(), url: None, is_response })
}

fn may_add(work: &Work, view: &View, content: &Content, element: usize) -> bool {
    let model = work.model_of(view);
    let kind = model.elements[element].kind;
    let of_subject = view.subject.map(|s| model.elements[s].kind);
    match (kind, of_subject) {
        (Kind::Custom | Kind::Person, _) => true,
        (Kind::System, None) => true,
        (_, None) | (Kind::Component, Some(Kind::System)) => false,
        _ if !kind.is_static() => false,
        _ => {
            let is_around = view.subject.is_some_and(|s| model.around(s).any(|e| e == element));
            let is_near = |e: &usize| model.is_inside(*e, element) || model.is_inside(element, *e);
            !is_around && !content.elements.iter().any(is_near)
        }
    }
}
