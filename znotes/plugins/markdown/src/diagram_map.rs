//! Which part of a picture of a diagram is from which line of its text, and which part is a link.
//!
//! It is read from the SVG of the engine before svg_clean.rs takes it apart. That SVG is taken for the work of an enemy:
//! it only says where a line or a link is. A line outside of the text is no line, and a link is one only if the plugin
//! has found it in the text itself (include_scan.rs): what a diagram includes must not get into an address.

use crate::diagram_wire::{Language, Spot, LARGEST_SIDE};
use crate::plantuml_lines::{split, Lines};
use crate::shapes::{Area, Matrix, Shape};
use crate::{include_scan, links};
use roxmltree::Node;
use std::collections::HashSet;
use std::sync::Arc;

const SVG: &str = "http://www.w3.org/2000/svg";
const XLINK: &str = "http://www.w3.org/1999/xlink";

const MOST_SPOTS: usize = 20_000;
/// Different ones in one picture.
const MOST_LINKS: usize = 64;
/// Texts and shapes of PlantUML that do not say where they are from.
const MOST_LOOSE: usize = 3000;
/// A spot inside one of so many last ones with the same line says nothing new.
const LOOK_BACK: usize = 8;
/// What is not drawn where it stands.
const APART: [&str; 11] =
    ["defs", "symbol", "marker", "clipPath", "mask", "pattern", "filter", "style", "script", "title", "desc"];

/// The part of the picture under a point: the smallest one, for a small thing stands on a large one.
pub fn spot(spots: &[Spot], x: f64, y: f64) -> Option<&Spot> {
    let (x, y) = (x as f32, y as f32);
    let inside = |s: &&Spot| {
        let [left, top, width, height] = s.area;
        x >= left && y >= top && x <= left + width && y <= top + height
    };
    let size = |s: &Spot| s.area[2] * s.area[3];
    // Of equal ones the last, which is drawn over the others.
    spots.iter().filter(inside).reduce(|a, b| if size(b) <= size(a) { b } else { a })
}

/// `size`: of the picture, in points. `text`: of its block.
pub fn spots<'a>(root: Node<'a, '_>, size: (f64, f64), language: Language, text: &'a str) -> Vec<Spot> {
    let lines = match language {
        Language::Mermaid => None,
        Language::PlantUml => Some(Lines::new(root, text)),
    };
    let count = split(text).count() as u32;
    let mut map =
        Map { size, language, text, count, lines, known: None, links: HashSet::new(), spots: vec![], loose: vec![] };
    let start = State {
        matrix: root.attribute("viewBox").and_then(|b| Matrix::of_box(b, size)).unwrap_or(Matrix::ONE),
        line: 0,
        link: None,
        is_filled: true,
        shape: Default::default(),
    };
    map.walk(root, &start, 0);
    map.settle();
    map.spots
}

/// What an element has from those around it.
#[derive(Clone)]
struct State {
    matrix: Matrix,
    line: u32,
    link: Option<Arc<str>>,
    is_filled: bool,
    shape: crate::shapes::Style,
}

/// Something of PlantUML without a line.
struct Loose {
    spot: Spot,
    /// Number of the diagram in the block.
    part: usize,
    /// `None`: a shape.
    text: Option<String>,
}

struct Map<'a> {
    size: (f64, f64),
    language: Language,
    text: &'a str,
    count: u32,
    lines: Option<Lines<'a>>,
    /// Links that are in the text; looked for when the first one comes.
    known: Option<HashSet<String>>,
    links: HashSet<Arc<str>>,
    spots: Vec<Spot>,
    loose: Vec<Loose>,
}

impl Map<'_> {
    /// svg_clean.rs has limited the depth.
    fn walk(&mut self, node: Node, outer: &State, part: usize) {
        let name = node.tag_name().name();
        if node.tag_name().namespace() != Some(SVG) || APART.contains(&name) || self.spots.len() >= MOST_SPOTS {
            return;
        }
        let part = self.lines.as_ref().and_then(|l| l.part(node)).unwrap_or(part);
        let mut state = outer.clone();
        let line = match &self.lines {
            Some(lines) => lines.of(node, part),
            None => node.attribute("data-line").and_then(|l| l.parse().ok()).filter(|l| *l <= self.count),
        };
        state.line = line.filter(|l| *l > 0).unwrap_or(outer.line);
        if name == "a" {
            let href = node.attributes().find(|a| a.name() == "href" && matches!(a.namespace(), None | Some(XLINK)));
            state.link = href.and_then(|a| self.link(a.value()));
        }
        if let Some(moved) = node.attribute("transform") {
            let Some(own) = Matrix::parse(moved) else { return };
            state.matrix = state.matrix.then(own);
        }
        if let Some(fill) = node.attribute("fill") {
            // PlantUML writes colors that are not seen as `#00000000`.
            state.is_filled = fill != "none" && !(fill.len() == 9 && fill.ends_with("00"));
        }
        state.shape.read(node);
        if name == "svg" && node.parent_element().is_some() {
            state.matrix = state.matrix.then(Matrix::of_inner(node));
        }
        if let Some(shape) = Shape::of(node, &state.shape, state.is_filled) {
            let words = matches!(shape, Shape::Text(..)).then(|| crate::shapes::words(node));
            for area in shape.areas() {
                self.add(state.matrix.area(area), &state, part, words.as_deref());
            }
            return;
        }
        for child in node.children().filter(Node::is_element) {
            self.walk(child, &state, part);
        }
    }

    fn add(&mut self, area: Area, state: &State, part: usize, words: Option<&str>) {
        let Some(area) = within(area, self.size) else { return };
        let spot = Spot { area, line: state.line, link: state.link.clone() };
        if state.line == 0 && self.lines.is_some() {
            if self.loose.len() < MOST_LOOSE {
                self.loose.push(Loose { spot, part, text: words.map(str::to_string) });
            }
        } else if state.line > 0 || state.link.is_some() {
            self.push(spot);
        }
    }

    fn push(&mut self, spot: Spot) {
        let is_known = |s: &Spot| s.line == spot.line && s.link == spot.link && covers(s.area, spot.area);
        if self.spots.len() < MOST_SPOTS && !self.spots.iter().rev().take(LOOK_BACK).any(is_known) {
            self.spots.push(spot);
        }
    }

    /// The same text as in the block. The address of the engine itself is not used any further.
    fn link(&mut self, href: &str) -> Option<Arc<str>> {
        let (text, language) = (self.text, self.language);
        let known = self.known.get_or_insert_with(|| include_scan::links(text, language));
        let link: Arc<str> = known.get(href).filter(|l| links::is_active(l))?.as_str().into();
        if !self.links.contains(&link) {
            if self.links.len() >= MOST_LINKS {
                return None;
            }
            self.links.insert(link.clone());
        }
        Some(link)
    }

    /// Activities, notes, tables and the like do not say where they are from: their words do.
    fn settle(&mut self) {
        let mut loose = std::mem::take(&mut self.loose);
        let Some(lines) = &self.lines else { return };
        let texts: Vec<(usize, &str)> = loose.iter().filter_map(|l| Some((l.part, l.text.as_deref()?))).collect();
        let mut found = lines.with_words(&texts).into_iter();
        let found: Vec<u32> =
            loose.iter().map(|l| if l.text.is_some() { found.next().unwrap_or(0) } else { 0 }).collect();
        for (i, line) in found.into_iter().enumerate().filter(|f| f.1 > 0) {
            let [x, y, width, height] = loose[i].spot.area;
            let (x, y, part) = (x + width / 2.0, y + height / 2.0, loose[i].part);
            let around = |l: &&mut Loose| {
                let [left, top, w, h] = l.spot.area;
                l.text.is_none() && l.part == part && x > left && x < left + w && y > top && y < top + h
            };
            let size = |l: &Loose| l.spot.area[2] * l.spot.area[3];
            let shape = loose.iter_mut().filter(around).min_by(|a, b| size(a).total_cmp(&size(b)));
            // The first words of a shape say what it is.
            if let Some(shape) = shape.filter(|s| s.spot.line == 0) {
                shape.spot.line = line;
            }
            loose[i].spot.line = line;
        }
        for l in loose {
            if l.spot.line > 0 || l.spot.link.is_some() {
                self.push(l.spot);
            }
        }
    }
}

/// The part of an area that is in the picture.
fn within([x, y, width, height]: Area, size: (f64, f64)) -> Option<[f32; 4]> {
    let side = |from: f64, length: f64, most: f64| {
        let most = most.clamp(0.0, LARGEST_SIDE);
        let (start, end) = (from.clamp(0.0, most), (from + length).clamp(0.0, most));
        (end > start).then_some((start as f32, (end - start) as f32))
    };
    let ((x, width), (y, height)) = (side(x, width, size.0)?, side(y, height, size.1)?);
    Some([x, y, width, height])
}

fn covers(all: [f32; 4], part: [f32; 4]) -> bool {
    (0..2).all(|i| part[i] >= all[i] && part[i] + part[i + 2] <= all[i] + all[i + 2])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn map(language: Language, inside: &str, text: &str) -> Vec<Spot> {
        let file = format!("<svg xmlns=\"{SVG}\" xmlns:x=\"{XLINK}\" viewBox=\"-10 0 200 100\">{inside}</svg>");
        spots(roxmltree::Document::parse(&file).unwrap().root_element(), (100.0, 50.0), language, text)
    }

    #[track_caller]
    fn check(language: Language, inside: &str, text: &str, want: &[([f32; 4], u32, Option<&str>)]) {
        let got = map(language, inside, text);
        let got: Vec<_> = got.iter().map(|s| (s.area, s.line, s.link.as_deref())).collect();
        assert_eq!(got, want, "{inside}");
    }

    #[test]
    fn places_in_the_picture() {
        let rect = r#"<rect x="0" y="0" width="20" height="10"/>"#;
        let line = |inside: &str| format!(r#"<g data-line="2">{inside}</g>"#);
        let is = |inside: String, area| check(Language::Mermaid, &inside, "a\nb", &[(area, 2, None)]);
        is(line(rect), [5.0, 0.0, 10.0, 5.0]);
        is(line(&format!(r#"<g transform="translate(10 20)">{rect}</g>"#)), [10.0, 10.0, 10.0, 5.0]);
        is(
            line(&format!(r#"<svg x="10" y="20" width="40" height="20" viewBox="0 0 20 10">{rect}</svg>"#)),
            [10.0, 10.0, 20.0, 10.0],
        );
        // Only what is seen.
        is(line(r#"<rect x="-50" y="80" width="1000" height="1000"/>"#), [0.0, 40.0, 100.0, 10.0]);
        // What says nothing new.
        is(line(&format!("{rect}{rect}<circle cx=\"10\" cy=\"5\" r=\"2\"/>")), [5.0, 0.0, 10.0, 5.0]);
        for nothing in [
            rect.to_string(),
            line(&format!("<defs>{rect}</defs><marker>{rect}</marker>")),
            line(r#"<g transform="what(1)"><rect width="9" height="9"/></g>"#),
            line(r#"<rect x="500" width="9" height="9"/>"#),
            format!(r#"<g data-line="3">{rect}</g>"#),
        ] {
            check(Language::Mermaid, &nothing, "a\nb", &[]);
        }
    }

    #[test]
    fn links() {
        let link = |href: &str| format!(r#"<a x:href="{href}"><rect x="-10" width="20" height="10"/></a>"#);
        let text = "class A [[docs/x.md]]\nclass B [[data:x]]";
        check(Language::PlantUml, &link("docs/x.md"), text, &[([0.0, 0.0, 10.0, 5.0], 0, Some("docs/x.md"))]);
        for bad in ["docs/x", "docs/x.md ", "data:x", "https://a.b"] {
            check(Language::PlantUml, &link(bad), text, &[]);
        }
    }

    /// The words of an activity are looked for, and the shape around them is of the same line.
    #[test]
    fn words_without_a_line() {
        let inside = r#"<rect x="-10" width="100" height="40"/><text x="0" y="20" font-size="10">Do it</text>
            <rect x="100" width="50" height="40"/><text x="110" y="20" font-size="10">Other</text>"#;
        let got = map(Language::PlantUml, inside, "start\n:Do it;\nstop");
        assert_eq!(got.iter().map(|s| s.line).collect::<Vec<_>>(), [2]);
        assert_eq!(got[0].area, [0.0, 0.0, 50.0, 20.0]);
    }

    #[test]
    fn the_smallest_one() {
        let one = |area, line| Spot { area, line, link: None };
        let all = [one([0.0, 0.0, 10.0, 10.0], 1), one([2.0, 2.0, 2.0, 2.0], 2), one([2.0, 2.0, 2.0, 2.0], 3)];
        let line = |x, y| spot(&all, x, y).map(|s| s.line);
        assert_eq!(
            [line(3.0, 3.0), line(9.0, 9.0), line(0.0, 10.0), line(10.5, 1.0)],
            [Some(3), Some(1), Some(1), None]
        );
    }
}
