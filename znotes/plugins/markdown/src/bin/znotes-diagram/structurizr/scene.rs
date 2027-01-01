//! A view as assets/structurizr-glue.js takes it: JSON with boxes, elements in them and relationships. Their names there are
//! their numbers. Texts and colors are only drawn: the layout knows sizes.

use super::model::Kind;
use super::parse::{Direction, View, Work};
use super::select::Content;
use super::styles::{Color, Dash, Look, Shape, Side};
use super::*;
use std::collections::HashMap;
use std::fmt::Write;
use std::rc::Rc;

/// A frame around elements: a system, a container, a deployment node or a group.
struct Frame {
    outer: Option<usize>,
    line: u32,
    url: Option<Rc<str>>,
    name: String,
    about: String,
    look: Look,
    is_group: bool,
    depth: usize,
}

struct Frames<'a> {
    work: &'a Work,
    dark: bool,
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
        let (mut name, mut technology, mut look) = (its.name.to_string(), "", Look::default());
        if its.kind == Kind::Node {
            technology = &its.technology;
            look = self.work.styles.look(false, self.dark, its.tags.iter());
            if let Some(count) = its.deployed.as_ref().map(|d| &*d.count).filter(|c| *c != "1") {
                name = format!("{name} x{count}");
            }
        }
        let about = about(self.work, its.kind, technology);
        let (line, url) = (its.line, its.url.clone());
        let frame =
            self.add(Frame { outer, line, url, name, about, look, is_group: false, depth: self.depth(outer) })?;
        self.of_elements.insert(element, frame);
        Ok(frame)
    }

    /// What an element stands in: groups in the one it is a part of. This is as deep
    /// as the model: at most `DEEPEST` levels.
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
                        let (outer, about, look) = (around, String::new(), Look::default());
                        let frame =
                            self.add(Frame { outer, line, url: None, name, about, look, is_group: true, depth })?;
                        self.of_groups.insert(key, frame);
                        frame
                    }
                });
            }
        }
        Ok(around)
    }
}

/// `[Container: Java]`, as Structurizr writes it, with the word of the author for the kind.
fn about(work: &Work, kind: Kind, technology: &str) -> String {
    match kind.tag().map(|k| work.terms.get(k).map_or(k, |term| &**term)) {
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

fn address(url: Option<&Rc<str>>, out: &mut String) {
    if let Some(url) = url {
        field("url", url, out);
    }
}

fn color(name: &str, color: Option<Color>, out: &mut String) {
    if let Some([r, g, b]) = color {
        let _ = write!(out, ",\"{name}\":\"#{r:02x}{g:02x}{b:02x}\"");
    }
}

fn number(name: &str, number: Option<u16>, out: &mut String) {
    if let Some(n) = number {
        let _ = write!(out, ",\"{name}\":{n}");
    }
}

/// How much icons may take in one picture, in bytes of their addresses, and how many times they may be there:
/// svg_clean.rs counts their pixels.
const LARGEST_ICONS: usize = 2 << 20;
const MOST_SHOWN: usize = 1500;

/// Icons of a scene: each one is there once, with numbers from 0.
struct Icons<'a> {
    work: &'a Work,
    files: &'a Files<'a>,
    /// By their numbers in `Styling::icons`. `None`: there is no place for it.
    numbers: HashMap<u32, Option<usize>>,
    all: Vec<(String, u32, u32)>,
    size: usize,
    shown: usize,
    wanted: Vec<u32>,
    is_without: bool,
}

impl Icons<'_> {
    fn put(&mut self, look: &Look, out: &mut String) {
        let Some(icon) = look.icon else { return };
        let (by, name) = &self.work.icons[icon as usize];
        let (styling, to) = (self.files.styling, self.files.icons.get(&(*by, &**name)));
        match (to, by) {
            // Why it is not there, the plugin says.
            (Some(0), _) => {}
            (Some(to), _) => {
                let all = &mut self.all;
                let number = *self.numbers.entry(*to).or_insert_with(|| {
                    let icon = &styling.icons[*to as usize - 1];
                    all.push((crate::render::png_of(icon)?, icon.width, icon.height));
                    Some(all.len() - 1)
                });
                let size = number.map_or(0, |n| self.all[n].0.len());
                match number {
                    Some(n) if self.size + size <= LARGEST_ICONS && self.shown < MOST_SHOWN => {
                        (self.size, self.shown) = (self.size + size, self.shown + 1);
                        let side = match look.side {
                            Some(Side::Top) => "top",
                            Some(Side::Left) => "left",
                            Some(Side::Bottom) | None => "bottom",
                        };
                        let _ = write!(out, ",\"icon\":{n},\"side\":\"{side}\"");
                    }
                    _ => self.is_without = true,
                }
            }
            (None, By::Theme(_)) if &**name == super::theme::ONE_TOO_MANY => self.is_without = true,
            (None, By::Theme(_)) if self.wanted.contains(&icon) => {}
            (None, By::Theme(_)) if self.wanted.len() < MOST_ICONS => self.wanted.push(icon),
            _ => self.is_without = true,
        }
    }

    fn wanted(&self) -> Vec<(u32, Arc<str>)> {
        let of = |i: &u32| match &self.work.icons[*i as usize] {
            (By::Theme(theme), name) => Some((*theme, name.to_string().into())),
            _ => None,
        };
        self.wanted.iter().filter_map(of).collect()
    }
}

/// Of an element or a frame.
fn looks(look: &Look, out: &mut String) {
    color("back", look.background, out);
    color("fore", look.color, out);
    color("edge", look.stroke, out);
    if let Some(dash) = look.dash {
        field("border", dash_name(dash), out);
    }
    let numbers = [
        ("wide", look.width),
        ("high", look.height),
        ("stroke", look.stroke_width),
        ("size", look.font_size),
        ("alpha", look.opacity),
    ];
    numbers.into_iter().for_each(|(name, n)| number(name, n, out));
}

fn dash_name(dash: Dash) -> &'static str {
    match dash {
        Dash::Solid => "solid",
        Dash::Dashed => "dashed",
        Dash::Dotted => "dotted",
    }
}

/// What stands at the end of a line.
#[derive(Clone, Copy)]
enum End {
    Element(usize),
    Frame(usize),
}

/// Such a relationship may have a look of its own.
const RESPONSE: &str = "Relationship/Response";

pub struct Scene {
    /// JSON.
    pub text: String,
    /// See `Drawing::wanted`.
    pub wanted: Vec<(u32, Arc<str>)>,
    /// Some icons are not in it: there are too many of them.
    pub is_without: bool,
}

pub fn scene(
    work: &Work,
    view: &View,
    content: &Content,
    dark: bool,
    files: &Files,
) -> std::result::Result<Scene, Failure> {
    let model = &work.model;
    // In the order of the text: a new relationship does not move everything else.
    let mut elements = content.elements.clone();
    elements.sort_unstable();
    let mut relations = content.relations.clone();
    relations.sort_unstable();

    let mut frames = Frames { work, dark, all: Vec::new(), of_elements: HashMap::new(), of_groups: HashMap::new() };
    let mut out = String::from("{\"nodes\":[");
    let mut icons = Icons {
        work,
        files,
        numbers: HashMap::new(),
        all: Vec::new(),
        size: 0,
        shown: 0,
        wanted: Vec::new(),
        is_without: false,
    };
    let mut ends = HashMap::new();
    let mut n = 0;
    for e in elements {
        let its = &model.elements[e];
        if its.kind == Kind::Node {
            ends.insert(e, End::Frame(frames.of(e)?));
            continue;
        }
        ends.insert(e, End::Element(n));
        let around = frames.around(e)?.map_or(-1, |f| f as i64);
        let look = work.styles.look(false, dark, model.tags_of_element(e));
        let shape = match look.shape {
            None if its.kind == Kind::Person => Shape::Person,
            None => Shape::Box,
            Some(shape) => shape,
        };
        // An instance looks like what it is one of.
        let whole = model.of(e).map_or(its, |of| &model.elements[of]);
        let text = if its.description.is_empty() { &whole.description } else { &its.description };
        let comma = if n > 0 { "," } else { "" };
        let _ = write!(
            out,
            "{comma}{{\"in\":{around},\"line\":{},\"shape\":\"{}\"",
            work.places.top(its.line),
            shape.name()
        );
        field("name", &its.name, &mut out);
        let kind = about(work, whole.kind, &whole.technology);
        field("about", if look.metadata == Some(false) { "" } else { &kind }, &mut out);
        field("text", if look.description == Some(false) { "" } else { text }, &mut out);
        address(model.url_of_element(e), &mut out);
        looks(&look, &mut out);
        icons.put(&look, &mut out);
        out.push('}');
        n += 1;
    }
    out.push_str("],\"frames\":[");
    for (n, frame) in frames.all.iter().enumerate() {
        let comma = if n > 0 { "," } else { "" };
        let outer = frame.outer.map_or(-1, |f| f as i64);
        let _ = write!(
            out,
            "{comma}{{\"in\":{outer},\"line\":{},\"group\":{}",
            work.places.top(frame.line),
            frame.is_group
        );
        field("name", &frame.name, &mut out);
        field("about", if frame.look.metadata == Some(false) { "" } else { &frame.about }, &mut out);
        address(frame.url.as_ref(), &mut out);
        looks(&frame.look, &mut out);
        icons.put(&frame.look, &mut out);
        out.push('}');
    }
    out.push_str("],\"relations\":[");
    let steps = content.steps.iter().map(|s| (s.relation, Some(s)));
    for (n, (r, step)) in relations.into_iter().map(|r| (r, None)).chain(steps).enumerate() {
        let its = &model.relations[r];
        let is_response = step.is_some_and(|s| s.is_response);
        let response = is_response.then(|| RESPONSE.into());
        let look = work.styles.look(true, dark, model.tags_of_relation(r).chain(&response));
        // As in Structurizr.
        let dash = dash_name(look.dash.unwrap_or(Dash::Dashed));
        let comma = if n > 0 { "," } else { "" };
        let _ =
            write!(out, "{comma}{{\"line\":{},\"dash\":\"{dash}\",\"back\":{is_response}", work.places.top(its.line));
        // The other one of the two is -1.
        for (name, frame, end) in [("from", "tail", its.from), ("to", "head", its.to)] {
            let (element, number) = match ends[&end] {
                End::Element(n) => (n as i64, -1),
                End::Frame(n) => (-1, n as i64),
            };
            let _ = write!(out, ",\"{name}\":{element},\"{frame}\":{number}");
        }
        let text = match step {
            None => its.description.to_string(),
            Some(step) => {
                let text = if step.description.is_empty() { &its.description } else { &*step.description };
                if text.is_empty() {
                    step.order.clone()
                } else {
                    format!("{}: {text}", step.order)
                }
            }
        };
        field("text", &text, &mut out);
        let technology = if its.technology.is_empty() { String::new() } else { format!("[{}]", its.technology) };
        field("about", &technology, &mut out);
        address(step.and_then(|s| s.url.as_ref()).or_else(|| model.url_of_relation(r)), &mut out);
        color("fore", look.color, &mut out);
        let numbers = [
            ("thick", look.thickness),
            ("size", look.font_size),
            ("alpha", look.opacity),
            ("wide", look.width),
            ("at", look.position),
        ];
        numbers.into_iter().for_each(|(name, n)| number(name, n, &mut out));
        out.push('}');
    }
    let direction = match view.direction {
        Direction::Down => "TB",
        Direction::Up => "BT",
        Direction::Right => "LR",
        Direction::Left => "RL",
    };
    let _ = write!(out, "],\"direction\":\"{direction}\"");
    number("ranks", view.ranks, &mut out);
    number("gaps", view.gaps, &mut out);
    field("title", &view.title, &mut out);
    field("text", &view.description, &mut out);
    out.push_str(",\"icons\":[");
    for (n, (address, width, height)) in icons.all.iter().enumerate() {
        let comma = if n > 0 { "," } else { "" };
        let _ = write!(out, "{comma}{{\"w\":{width},\"h\":{height}");
        field("address", address, &mut out);
        out.push('}');
    }
    out.push_str("]}");
    Ok(Scene { text: out, wanted: icons.wanted(), is_without: icons.is_without })
}
