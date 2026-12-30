//! A view as assets/structurizr-glue.js takes it: JSON with boxes, elements in them and relationships. Their names there are
//! their numbers. Texts and colors are only drawn: the layout knows sizes.

use super::model::Kind;
use super::parse::{Direction, View, Work};
use super::select::Content;
use super::styles::{Color, Dash, Shape};
use super::*;
use std::collections::HashMap;
use std::fmt::Write;

/// A frame around elements: a system, a container or a group.
struct Frame {
    outer: Option<usize>,
    line: u32,
    name: String,
    about: String,
    depth: usize,
}

struct Frames<'a> {
    work: &'a Work,
    all: Vec<Frame>,
    of_elements: HashMap<usize, usize>,
    /// By what is around it and its name.
    of_groups: HashMap<(Option<usize>, String), usize>,
}

impl Frames<'_> {
    fn add(&mut self, frame: Frame) -> std::result::Result<usize, Failure> {
        if frame.depth > DEEPEST {
            return Err(Wrong { says: Says::TooDeep, values: vec![DEEPEST.to_string()] }.at(frame.line));
        }
        self.all.push(frame);
        Ok(self.all.len() - 1)
    }

    fn depth(&self, outer: Option<usize>) -> usize {
        outer.map_or(1, |o| self.all[o].depth + 1)
    }

    /// Of the element itself.
    fn of(&mut self, element: usize) -> std::result::Result<usize, Failure> {
        if let Some(known) = self.of_elements.get(&element) {
            return Ok(*known);
        }
        let outer = self.around(element)?;
        let its = &self.work.model.elements[element];
        let (line, name, about) = (its.line, its.name.to_string(), about(its.kind, ""));
        let frame = self.add(Frame { outer, line, name, about, depth: self.depth(outer) })?;
        self.of_elements.insert(element, frame);
        Ok(frame)
    }

    /// What an element stands in: groups in the one it is a part of. The model is three levels deep, and so is this.
    fn around(&mut self, element: usize) -> std::result::Result<Option<usize>, Failure> {
        let its = &self.work.model.elements[element];
        let mut around = its.parent.map(|p| self.of(p)).transpose()?;
        let model = &self.work.model;
        let mut groups: Vec<usize> = std::iter::successors(its.group, |g| model.groups[*g].outer).collect();
        groups.reverse();
        for group in groups.into_iter().map(|g| &model.groups[g]) {
            let whole = || vec![&*group.name];
            let names = if model.separator.is_empty() { whole() } else { group.name.split(&model.separator).collect() };
            for name in names {
                let key = (around, name.to_string());
                let known = self.of_groups.get(&key).copied();
                around = Some(match known {
                    Some(known) => known,
                    None => {
                        let (line, name, depth) = (group.line, name.to_string(), self.depth(around));
                        let frame = self.add(Frame { outer: around, line, name, about: String::new(), depth })?;
                        self.of_groups.insert(key, frame);
                        frame
                    }
                });
            }
        }
        Ok(around)
    }
}

/// `[Container: Java]`, as Structurizr writes it.
fn about(kind: Kind, technology: &str) -> String {
    match kind.tag() {
        Some(kind) if technology.is_empty() => format!("[{kind}]"),
        Some(kind) => format!("[{kind}: {technology}]"),
        None if technology.is_empty() => String::new(),
        None => format!("[{technology}]"),
    }
}

/// Characters that SVG cannot have become spaces.
fn quote(text: &str, out: &mut String) {
    out.push('"');
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\u{2028}' | '\u{2029}' => out.push_str("\\n"),
            '\u{fffe}' | '\u{ffff}' => out.push(' '),
            c if c.is_control() => out.push(' '),
            c => out.push(c),
        }
    }
    out.push('"');
}

fn field(name: &str, text: &str, out: &mut String) {
    let _ = write!(out, ",\"{name}\":");
    quote(text, out);
}

fn color(name: &str, color: Option<Color>, out: &mut String) {
    if let Some([r, g, b]) = color {
        let _ = write!(out, ",\"{name}\":\"#{r:02x}{g:02x}{b:02x}\"");
    }
}

pub fn scene(work: &Work, view: &View, content: &Content) -> std::result::Result<String, Failure> {
    let model = &work.model;
    // In the order of the text: a new relationship does not move everything else.
    let mut elements = content.elements.clone();
    elements.sort_unstable();
    let mut relations = content.relations.clone();
    relations.sort_unstable();

    let mut frames = Frames { work, all: Vec::new(), of_elements: HashMap::new(), of_groups: HashMap::new() };
    let mut out = String::from("{\"nodes\":[");
    let mut numbers = HashMap::new();
    for (n, e) in elements.iter().enumerate() {
        numbers.insert(*e, n);
        let its = &model.elements[*e];
        let around = frames.around(*e)?.map_or(-1, |f| f as i64);
        let look = work.styles.look(false, its.tags.iter());
        let shape = match look.shape {
            None if its.kind == Kind::Person => Shape::Person,
            None => Shape::Box,
            Some(shape) => shape,
        };
        let comma = if n > 0 { "," } else { "" };
        let _ = write!(out, "{comma}{{\"in\":{around},\"line\":{},\"shape\":\"{}\"", its.line, shape_name(shape));
        field("name", &its.name, &mut out);
        field("about", &about(its.kind, &its.technology), &mut out);
        field("text", &its.description, &mut out);
        color("back", look.background, &mut out);
        color("fore", look.color, &mut out);
        color("edge", look.stroke, &mut out);
        out.push('}');
    }
    out.push_str("],\"frames\":[");
    for (n, frame) in frames.all.iter().enumerate() {
        let comma = if n > 0 { "," } else { "" };
        let outer = frame.outer.map_or(-1, |f| f as i64);
        let _ = write!(out, "{comma}{{\"in\":{outer},\"line\":{},\"group\":{}", frame.line, frame.about.is_empty());
        field("name", &frame.name, &mut out);
        field("about", &frame.about, &mut out);
        out.push('}');
    }
    out.push_str("],\"relations\":[");
    for (n, r) in relations.iter().enumerate() {
        let its = &model.relations[*r];
        let of_other = its.implied_by.into_iter().flat_map(|r| &model.relations[r].tags);
        let look = work.styles.look(true, of_other.chain(&its.tags));
        let dash = match look.dash {
            Some(Dash::Solid) => "solid",
            Some(Dash::Dotted) => "dotted",
            // As in Structurizr.
            Some(Dash::Dashed) | None => "dashed",
        };
        let comma = if n > 0 { "," } else { "" };
        let (from, to) = (numbers[&its.from], numbers[&its.to]);
        let _ = write!(out, "{comma}{{\"from\":{from},\"to\":{to},\"line\":{},\"dash\":\"{dash}\"", its.line);
        field("text", &its.description, &mut out);
        let technology = if its.technology.is_empty() { String::new() } else { format!("[{}]", its.technology) };
        field("about", &technology, &mut out);
        color("fore", look.color, &mut out);
        out.push('}');
    }
    let direction = match view.direction {
        Direction::Down => "TB",
        Direction::Up => "BT",
        Direction::Right => "LR",
        Direction::Left => "RL",
    };
    let _ = write!(out, "],\"direction\":\"{direction}\"");
    field("title", &view.title, &mut out);
    field("text", &view.description, &mut out);
    out.push('}');
    Ok(out)
}

fn shape_name(shape: Shape) -> &'static str {
    match shape {
        Shape::Box => "box",
        Shape::Person => "person",
        Shape::Cylinder => "cylinder",
        Shape::Pipe => "pipe",
    }
}
