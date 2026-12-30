//! Where shapes of an SVG are: rectangles around them, in the points of the picture. Only as exact as a click is.

use roxmltree::Node;

/// Left, top, width, height.
pub type Area = [f64; 4];

/// On each side of a line: it is hard to hit.
const NEAR: f64 = 4.0;
/// A slanted line is cut into parts of this length, or into so many parts.
const STEP: f64 = 12.0;
const MOST_STEPS: f64 = 32.0;
/// Points of a curve, and of a whole path.
const CURVE: usize = 8;
const MOST_POINTS: usize = 4000;
/// `hides` of a circle: the square inside of it.
const ROUND: f64 = 0.7;

// ---- Moves ---------------------------------------------------------------------------------------------------

/// `x' = a x + c y + e`, `y' = b x + d y + f`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Matrix([f64; 6]);

impl Matrix {
    pub const ONE: Matrix = Matrix([1.0, 0.0, 0.0, 1.0, 0.0, 0.0]);

    /// `inner` is applied first.
    pub fn then(self, inner: Matrix) -> Matrix {
        let (Matrix([a, b, c, d, e, f]), Matrix(i)) = (self, inner);
        let both = |x: f64, y: f64| (a * x + c * y, b * x + d * y);
        let (one, two, three) = (both(i[0], i[1]), both(i[2], i[3]), both(i[4], i[5]));
        Matrix([one.0, one.1, two.0, two.1, three.0 + e, three.1 + f])
    }

    fn point(self, (x, y): (f64, f64)) -> (f64, f64) {
        let Matrix([a, b, c, d, e, f]) = self;
        (a * x + c * y + e, b * x + d * y + f)
    }

    /// The rectangle around a moved one.
    pub fn area(self, [x, y, w, h]: Area) -> Area {
        around([(x, y), (x + w, y), (x, y + h), (x + w, y + h)].map(|p| self.point(p)))
    }

    /// How much of each side of `area` belongs to the turned rectangle: 1 if it is not turned.
    pub fn share(self, whole: Area) -> f64 {
        let Matrix([a, b, c, d, _, _]) = self;
        let moved = self.area(whole);
        let share = (whole[2] * whole[3] * (a * d - b * c)).abs() / (moved[2] * moved[3]);
        share.clamp(0.0, 1.0)
    }

    /// The attribute `transform`. `None`: it is not understood.
    pub fn parse(text: &str) -> Option<Matrix> {
        let (mut out, mut rest) = (Matrix::ONE, text.trim());
        while !rest.is_empty() {
            let (name, after) = rest.split_once('(')?;
            let (inside, after) = after.split_once(')')?;
            rest = after.trim_start_matches([' ', ',', '\n', '\t']);
            let n = numbers(inside);
            let at = |i: usize| n.get(i).copied();
            let turn = |degrees: f64| {
                let (sin, cos) = degrees.to_radians().sin_cos();
                Matrix([cos, sin, -sin, cos, 0.0, 0.0])
            };
            let shift = |x: f64, y: f64| Matrix([1.0, 0.0, 0.0, 1.0, x, y]);
            let own = match name.trim() {
                "translate" => shift(at(0)?, at(1).unwrap_or(0.0)),
                "scale" => Matrix([at(0)?, 0.0, 0.0, at(1).or(at(0))?, 0.0, 0.0]),
                "rotate" => {
                    let (x, y) = (at(1).unwrap_or(0.0), at(2).unwrap_or(0.0));
                    shift(x, y).then(turn(at(0)?)).then(shift(-x, -y))
                }
                "skewX" => Matrix([1.0, 0.0, at(0)?.to_radians().tan(), 1.0, 0.0, 0.0]),
                "skewY" => Matrix([1.0, at(0)?.to_radians().tan(), 0.0, 1.0, 0.0, 0.0]),
                "matrix" => Matrix(n.get(..6)?.try_into().ok()?),
                _ => return None,
            };
            out = out.then(own);
        }
        Some(out)
    }

    /// Of a `viewBox` that is shown in this size.
    pub fn of_box(view: &str, size: (f64, f64)) -> Option<Matrix> {
        let [x, y, w, h] = numbers(view)[..] else { return None };
        if w <= 0.0 || h <= 0.0 {
            return None;
        }
        // As a whole, in the middle.
        let scale = (size.0 / w).min(size.1 / h);
        let (left, top) = ((size.0 - w * scale) / 2.0, (size.1 - h * scale) / 2.0);
        Some(Matrix([scale, 0.0, 0.0, scale, left - x * scale, top - y * scale]))
    }

    /// Of an `<svg>` inside of another one.
    pub fn of_inner(node: Node) -> Matrix {
        let number = |name| length(node, name).unwrap_or(0.0);
        let place = Matrix([1.0, 0.0, 0.0, 1.0, number("x"), number("y")]);
        let size = (number("width"), number("height"));
        let own = node.attribute("viewBox").filter(|_| size.0 > 0.0 && size.1 > 0.0);
        own.and_then(|b| Matrix::of_box(b, size)).map_or(place, |b| place.then(b))
    }
}

fn numbers(text: &str) -> Vec<f64> {
    text.split([' ', ',', '\n', '\t', '\r']).filter(|n| !n.is_empty()).filter_map(number).collect()
}

fn number(text: &str) -> Option<f64> {
    text.trim_end_matches("px").parse().ok().filter(|n: &f64| n.abs() < 1e7)
}

fn length(node: Node, name: &str) -> Option<f64> {
    node.attribute(name).and_then(|v| number(v.trim()))
}

fn around(points: impl IntoIterator<Item = (f64, f64)>) -> Area {
    let far = (f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY);
    let (left, top, right, bottom) =
        points.into_iter().fold(far, |(l, t, r, b), (x, y)| (l.min(x), t.min(y), r.max(x), b.max(y)));
    [left, top, right - left, bottom - top]
}

// ---- Shapes --------------------------------------------------------------------------------------------------

/// What a text has from the elements around it.
#[derive(Debug, Clone, Copy)]
pub struct Style {
    font: f64,
    /// How much of a text is to the left of its place.
    before: f64,
    is_bold: bool,
}

impl Default for Style {
    fn default() -> Style {
        Style { font: 16.0, before: 0.0, is_bold: false }
    }
}

impl Style {
    pub fn read(&mut self, node: Node) {
        self.font = length(node, "font-size").unwrap_or(self.font);
        self.before = match node.attribute("text-anchor") {
            Some("middle") => 0.5,
            Some("end") => 1.0,
            Some("start") => 0.0,
            _ => self.before,
        };
        self.is_bold = node.attribute("font-weight").map_or(self.is_bold, |w| matches!(w, "bold" | "600" | "700"));
    }
}

type Points = Vec<(f64, f64)>;

pub enum Shape {
    /// What is inside belongs to it. The number: `hides`.
    Whole(Area, f64),
    /// Only the lines themselves. What a closed one has inside belongs to it.
    Lines(Vec<Points>),
    Text(Area),
}

impl Shape {
    /// `None`: it is not a shape, and may have some inside.
    pub fn of(node: Node, style: &Style, is_filled: bool) -> Option<Shape> {
        let n = |name| length(node, name).unwrap_or(0.0);
        Some(match node.tag_name().name() {
            "rect" | "image" => Shape::Whole([n("x"), n("y"), n("width"), n("height")], 1.0),
            "circle" => Shape::Whole([n("cx") - n("r"), n("cy") - n("r"), 2.0 * n("r"), 2.0 * n("r")], ROUND),
            "ellipse" => Shape::Whole([n("cx") - n("rx"), n("cy") - n("ry"), 2.0 * n("rx"), 2.0 * n("ry")], ROUND),
            "line" => Shape::Lines(vec![vec![(n("x1"), n("y1")), (n("x2"), n("y2"))]]),
            "polygon" => Shape::path(vec![pairs(node.attribute("points").unwrap_or(""))], true),
            "polyline" => Shape::path(vec![pairs(node.attribute("points").unwrap_or(""))], is_filled),
            "path" => Shape::path(points(node.attribute("d").unwrap_or("")), is_filled),
            "text" => Shape::Text(text(node, style)),
            "use" => Shape::Lines(Vec::new()),
            _ => return None,
        })
    }

    fn path(parts: Vec<Points>, is_filled: bool) -> Shape {
        if !is_filled {
            return Shape::Lines(parts);
        }
        let area = around(parts.iter().flatten().copied());
        let share = parts.iter().map(|p| inside(p)).fold(0.0, f64::max) / (area[2] * area[3]);
        // A diamond and a triangle have a half of their rectangle.
        let hides = match share {
            0.9.. => 1.0,
            0.7.. => ROUND,
            0.45.. => 0.5,
            _ => 0.0,
        };
        Shape::Whole(area, hides)
    }

    /// How much of its rectangle, around the middle, hides what is under it if it has a color: a part of each side.
    pub fn hides(&self) -> f64 {
        match self {
            Shape::Whole(_, hides) => *hides,
            Shape::Lines(_) => 0.0,
            // Its width is not exact.
            Shape::Text(_) => 0.9,
        }
    }

    pub fn areas(self) -> Vec<Area> {
        let mut out = match self {
            Shape::Whole(area, _) | Shape::Text(area) => vec![area],
            Shape::Lines(parts) => {
                let step = STEP.max(parts.iter().map(|p| length_of(p)).sum::<f64>() / MOST_STEPS);
                parts
                    .iter()
                    .flat_map(|p| if is_closed(p) { vec![around(p.iter().copied())] } else { cut(p, step) })
                    .collect()
            }
        };
        out.retain(|a| a.iter().all(|n| n.is_finite()));
        out
    }
}

fn is_closed(points: &[(f64, f64)]) -> bool {
    let ends = points.first().zip(points.last());
    ends.is_some_and(|(a, b)| (a.0 - b.0).hypot(a.1 - b.1) < 1.0) && points.len() > 2
}

fn length_of(points: &[(f64, f64)]) -> f64 {
    points.windows(2).map(|p| (p[1].0 - p[0].0).hypot(p[1].1 - p[0].1)).sum()
}

/// How large it is inside.
fn inside(points: &[(f64, f64)]) -> f64 {
    let next = points.iter().cycle().skip(1);
    points.iter().zip(next).map(|(a, b)| a.0 * b.1 - b.0 * a.1).sum::<f64>().abs() / 2.0
}

/// Rectangles along a line.
fn cut(points: &[(f64, f64)], step: f64) -> Vec<Area> {
    let mut out: Vec<Area> = Vec::new();
    let mut add = |points: &[(f64, f64)]| {
        let [x, y, w, h] = around(points.iter().copied());
        out.push([x - NEAR, y - NEAR, w + 2.0 * NEAR, h + 2.0 * NEAR]);
    };
    // Points that are close to each other go together, a long part of a line is cut.
    let mut last: Vec<(f64, f64)> = Vec::new();
    for pair in points.windows(2) {
        let (from, to) = (pair[0], pair[1]);
        let (dx, dy) = (to.0 - from.0, to.1 - from.1);
        let is_straight = dx.abs() < 1.0 || dy.abs() < 1.0;
        if dx.hypot(dy) <= step {
            if last.is_empty() {
                last.push(from);
            }
            last.push(to);
            let [_, _, w, h] = around(last.iter().copied());
            if w.hypot(h) >= step {
                add(&last);
                last.clear();
            }
            continue;
        }
        if !last.is_empty() {
            add(&last);
            last.clear();
        }
        let parts = if is_straight { 1.0 } else { (dx.hypot(dy) / step).ceil() };
        let at = |i: f64| (from.0 + dx * i / parts, from.1 + dy * i / parts);
        (0..parts as usize).for_each(|i| add(&[at(i as f64), at(i as f64 + 1.0)]));
    }
    if !last.is_empty() {
        add(&last);
    }
    out
}

fn pairs(text: &str) -> Vec<(f64, f64)> {
    numbers(text).chunks_exact(2).take(MOST_POINTS).map(|p| (p[0], p[1])).collect()
}

/// Points of the parts of a path: the corners, and some of the curves. Between two parts nothing is drawn.
fn points(d: &str) -> Vec<Points> {
    let mut all = Vec::new();
    let mut out = Points::new();
    // In `all`.
    let mut before = 0;
    let (mut at, mut start, mut hand) = ((0.0, 0.0), (0.0, 0.0), None);
    let mut rest = d;
    'all: while let Some(i) = rest.find(|c: char| c.is_ascii_alphabetic()) {
        let command = rest.as_bytes()[i];
        rest = &rest[i + 1..];
        // `1e-5` is a number.
        let end = rest.find(|c: char| c.is_ascii_alphabetic() && c != 'e').unwrap_or(rest.len());
        let arc = command.eq_ignore_ascii_case(&b'a');
        let numbers = path_numbers(&rest[..end], arc);
        rest = &rest[end..];
        let relative = command.is_ascii_lowercase();
        let count = match command.to_ascii_uppercase() {
            b'M' | b'L' | b'T' => 2,
            b'H' | b'V' => 1,
            b'C' => 6,
            b'S' | b'Q' => 4,
            b'A' => 7,
            b'Z' => {
                at = start;
                out.push(at);
                before += out.len();
                all.push(std::mem::take(&mut out));
                hand = None;
                continue;
            }
            _ => break,
        };
        for (i, n) in numbers.chunks_exact(count).enumerate() {
            if before + out.len() >= MOST_POINTS {
                break 'all;
            }
            if command.eq_ignore_ascii_case(&b'M') && i == 0 {
                before += out.len();
                all.push(std::mem::take(&mut out));
            } else if out.is_empty() {
                // After `Z` a part may start without a move.
                out.push(at);
            }
            let from = if relative { at } else { (0.0, 0.0) };
            let p = |i: usize| (n[i] + from.0, n[i + 1] + from.1);
            let mirror =
                |hand: Option<(f64, f64)>| hand.map_or(at, |h: (f64, f64)| (2.0 * at.0 - h.0, 2.0 * at.1 - h.1));
            let mut next = None;
            let to = match command.to_ascii_uppercase() {
                b'M' => {
                    if i == 0 {
                        start = p(0);
                    }
                    p(0)
                }
                b'L' => p(0),
                b'H' => (n[0] + from.0, at.1),
                b'V' => (at.0, n[0] + from.1),
                b'C' | b'S' => {
                    let is_short = count == 4;
                    let (one, two, to) = if is_short { (mirror(hand), p(0), p(2)) } else { (p(0), p(2), p(4)) };
                    next = Some(two);
                    curve(&mut out, |t| {
                        let u = 1.0 - t;
                        let mix = |a: f64, b: f64, c: f64, d: f64| {
                            u * u * u * a + 3.0 * u * u * t * b + 3.0 * u * t * t * c + t * t * t * d
                        };
                        (mix(at.0, one.0, two.0, to.0), mix(at.1, one.1, two.1, to.1))
                    });
                    to
                }
                b'Q' | b'T' => {
                    let is_short = count == 2;
                    let (one, to) = if is_short { (mirror(hand), p(0)) } else { (p(0), p(2)) };
                    next = Some(one);
                    curve(&mut out, |t| {
                        let u = 1.0 - t;
                        let mix = |a: f64, b: f64, c: f64| u * u * a + 2.0 * u * t * b + t * t * c;
                        (mix(at.0, one.0, to.0), mix(at.1, one.1, to.1))
                    });
                    to
                }
                _ => {
                    let to = p(5);
                    arc_points(&mut out, at, (n[0].abs(), n[1].abs()), n[2], (n[3] != 0.0, n[4] != 0.0), to);
                    to
                }
            };
            hand = next;
            at = to;
            out.push(at);
        }
    }
    all.push(out);
    // A move alone draws nothing.
    all.retain(|p| p.len() > 1);
    all
}

fn curve(out: &mut Vec<(f64, f64)>, at: impl Fn(f64) -> (f64, f64)) {
    out.extend((1..CURVE).map(|i| at(i as f64 / CURVE as f64)));
}

/// As in the appendix of the standard: from the two ends to the centre.
fn arc_points(
    out: &mut Vec<(f64, f64)>,
    from: (f64, f64),
    (mut rx, mut ry): (f64, f64),
    turned: f64,
    (large, sweep): (bool, bool),
    to: (f64, f64),
) {
    if rx < 1e-9 || ry < 1e-9 || from == to {
        return;
    }
    let (sin, cos) = turned.to_radians().sin_cos();
    let half = ((from.0 - to.0) / 2.0, (from.1 - to.1) / 2.0);
    let (x, y) = (cos * half.0 + sin * half.1, cos * half.1 - sin * half.0);
    let over = (x / rx).powi(2) + (y / ry).powi(2);
    if over > 1.0 {
        (rx, ry) = (rx * over.sqrt(), ry * over.sqrt());
    }
    let square = (rx * y).powi(2) + (ry * x).powi(2);
    let mut k = (((rx * ry).powi(2) - square) / square).max(0.0).sqrt();
    if large == sweep {
        k = -k;
    }
    let (cx, cy) = (k * rx * y / ry, -k * ry * x / rx);
    let (first, last) = (((y - cy) / ry).atan2((x - cx) / rx), ((-y - cy) / ry).atan2((-x - cx) / rx));
    let mut angle = last - first;
    if sweep && angle < 0.0 {
        angle += std::f64::consts::TAU;
    } else if !sweep && angle > 0.0 {
        angle -= std::f64::consts::TAU;
    }
    let middle = ((from.0 + to.0) / 2.0, (from.1 + to.1) / 2.0);
    curve(out, |t| {
        let (s, c) = (first + angle * t).sin_cos();
        let (x, y) = (rx * c + cx, ry * s + cy);
        (cos * x - sin * y + middle.0, sin * x + cos * y + middle.1)
    });
}

/// Numbers may stand without anything between them: `1-2.5.5`. The two flags of an arc are one digit each.
fn path_numbers(text: &str, arc: bool) -> Vec<f64> {
    let b = text.as_bytes();
    let (mut out, mut i) = (Vec::new(), 0);
    while i < b.len() {
        if !(b[i].is_ascii_digit() || matches!(b[i], b'-' | b'+' | b'.')) {
            i += 1;
            continue;
        }
        let start = i;
        if arc && matches!(out.len() % 7, 3 | 4) {
            i += 1;
        } else {
            let (mut dot, mut power) = (false, false);
            while i < b.len() {
                let is_sign = matches!(b[i], b'-' | b'+');
                let good = b[i].is_ascii_digit()
                    || (is_sign && (i == start || matches!(b[i - 1], b'e' | b'E')))
                    || (b[i] == b'.' && !dot && !power)
                    || (matches!(b[i], b'e' | b'E') && !power && i > start);
                if !good {
                    break;
                }
                dot |= b[i] == b'.';
                power |= matches!(b[i], b'e' | b'E');
                i += 1;
            }
        }
        match number(&text[start..i]) {
            Some(n) => out.push(n),
            None => return out,
        }
    }
    out
}

// ---- Texts ---------------------------------------------------------------------------------------------------

/// The words of a text, with plain spaces.
pub fn words(node: Node) -> String {
    let all: String = node.descendants().filter(Node::is_text).filter_map(|n| n.text()).collect();
    all.replace('\u{a0}', " ").trim().to_string()
}

fn text(node: Node, style: &Style) -> Area {
    let mut lines: Vec<Area> = Vec::new();
    let place = |name| length(node, name).unwrap_or(0.0);
    let mut at = (place("x") + place("dx"), place("y") + place("dy"));
    let mut style = *style;
    // Words of one line with different looks, and lines, which start with a place of their own.
    for child in node.children() {
        let part = if child.is_element() {
            style.read(child);
            if let Some(x) = length(child, "x") {
                at.0 = x;
            }
            at.1 = length(child, "y").unwrap_or(at.1);
            // `1.2em`, or points.
            let down = child.attribute("dy").and_then(|v| match v.strip_suffix("em") {
                Some(n) => number(n).map(|n| n * style.font),
                None => number(v),
            });
            at.1 += down.unwrap_or(0.0);
            child.descendants().filter(Node::is_text).filter_map(|n| n.text()).collect()
        } else {
            child.text().unwrap_or("").to_string()
        };
        let width = width(&part, &style);
        if width > 0.0 {
            lines.push([at.0 - width * style.before, at.1 - style.font * 0.9, width, style.font * 1.2]);
            at.0 += width * (1.0 - style.before);
        }
    }
    around(lines.iter().flat_map(|[x, y, w, h]| [(*x, *y), (x + w, y + h)]))
}

/// About: nothing measures texts here.
fn width(text: &str, style: &Style) -> f64 {
    let ems: f64 = text
        .chars()
        .map(|c| match c {
            'i' | 'j' | 'l' | '\'' | '|' | '.' | ',' | ':' | ';' | '!' | 'I' => 0.25,
            'f' | 't' | 'r' | ' ' | '\u{a0}' | '(' | ')' | '[' | ']' | '-' | '/' | '\\' | '"' => 0.32,
            'm' | 'w' | 'M' | 'W' | '@' | '%' | 'ж' | 'ш' | 'щ' | 'ю' | 'ы' | 'Ж' | 'Ш' | 'Щ' | 'Ю' => 0.83,
            '\u{2e80}'.. => 1.0,
            c if c.is_uppercase() => 0.7,
            _ => 0.55,
        })
        .sum();
    ems * style.font * if style.is_bold { 1.07 } else { 1.0 }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn close(a: Area, b: Area) -> bool {
        a.iter().zip(b).all(|(a, b)| (a - b).abs() < 0.6)
    }

    #[track_caller]
    fn check(inside: &str, want: &[Area]) {
        let file = format!("<svg xmlns=\"http://www.w3.org/2000/svg\">{inside}</svg>");
        let document = roxmltree::Document::parse(&file).unwrap();
        let node = document.root_element().first_element_child().unwrap();
        let is_filled = node.attribute("fill") != Some("none");
        let mut style = Style::default();
        style.read(node);
        let got = Shape::of(node, &style, is_filled).unwrap().areas();
        assert!(got.len() == want.len() && got.iter().zip(want).all(|(a, b)| close(*a, *b)), "{inside}: {got:?}");
    }

    #[test]
    fn moves() {
        let at = |text: &str| Matrix::parse(text).map(|m| m.area([1.0, 2.0, 10.0, 20.0]));
        let is = |text: &str, want: Area| assert!(at(text).is_some_and(|a| close(a, want)), "{text}: {:?}", at(text));
        is("", [1.0, 2.0, 10.0, 20.0]);
        is("translate(5)", [6.0, 2.0, 10.0, 20.0]);
        is("translate(5, -2) scale(2)", [7.0, 2.0, 20.0, 40.0]);
        is("scale(2 1),translate(5 0)", [12.0, 2.0, 20.0, 20.0]);
        is("rotate(90)", [-22.0, 1.0, 20.0, 10.0]);
        is("rotate(180 6 12)", [1.0, 2.0, 10.0, 20.0]);
        is("matrix(1 0 0 1 3 4)", [4.0, 6.0, 10.0, 20.0]);
        assert!(["x(1)", "scale", "translate()", "matrix(1 2)"].iter().all(|t| at(t).is_none()));
        let shown = Matrix::of_box("0 -50 200 400", (100.0, 200.0)).unwrap().area([0.0, -50.0, 200.0, 400.0]);
        assert!(close(shown, [0.0, 0.0, 100.0, 200.0]));
        assert!(Matrix::of_box("0 0 0 1", (1.0, 1.0)).is_none() && Matrix::of_box("0 0", (1.0, 1.0)).is_none());
    }

    #[test]
    fn whole_shapes() {
        check(r#"<rect x="1" y="2" width="3" height="4"/>"#, &[[1.0, 2.0, 3.0, 4.0]]);
        check(r#"<circle cx="10" cy="10" r="5"/>"#, &[[5.0, 5.0, 10.0, 10.0]]);
        check(r#"<ellipse cx="10" cy="10" rx="5" ry="2"/>"#, &[[5.0, 8.0, 10.0, 4.0]]);
        check(r#"<polygon points="0,0 10,5 0,20"/>"#, &[[0.0, 0.0, 10.0, 20.0]]);
        check(r#"<path fill="none" d="M0,0h10v20H0z"/>"#, &[[0.0, 0.0, 10.0, 20.0]]);
        check(r#"<path d="M0 0L10 10"/>"#, &[[0.0, 0.0, 10.0, 10.0]]);
        // Two halves of a circle.
        check(r#"<path d="M10,0A10,10 0 0 1 -10,0A10,10 0 0 1 10,0"/>"#, &[[-10.0, -10.0, 20.0, 20.0]]);
        check(r#"<path d="M0 0a5 5 0 1110 0z"/>"#, &[[0.0, -5.0, 10.0, 5.0]]);
        check(r#"<path d="M0,0C0,10 10,10 10,0"/>"#, &[[0.0, 0.0, 10.0, 7.5]]);
        check(r#"<path d="M0,0Q5,10 10,0T20,0"/>"#, &[[0.0, -5.0, 20.0, 10.0]]);
        check(r#"<path d="M0-1.5.5 1e1"/>"#, &[[0.0, -1.5, 0.5, 11.5]]);
    }

    #[test]
    fn lines_are_narrow() {
        check(r#"<line x1="0" y1="10" x2="100" y2="10"/>"#, &[[-4.0, 6.0, 108.0, 8.0]]);
        check(r#"<path fill="none" d="M0,0L0,50L40,50"/>"#, &[[-4.0, -4.0, 8.0, 58.0], [-4.0, 46.0, 48.0, 8.0]]);
        let slanted = Shape::Lines(vec![vec![(0.0, 0.0), (1000.0, 1000.0)]]).areas();
        assert!(slanted.len() == 32 && slanted.iter().all(|a| a[2] < 45.0), "{slanted:?}");
        let curved = points("M0,0C0,100 100,100 100,0");
        assert!(Shape::path(curved, false).areas().iter().all(|a| a[2] * a[3] < 1600.0));
        assert!(Shape::Lines(vec![vec![(f64::NAN, 0.0), (1.0, 1.0)]]).areas().is_empty());
    }

    /// The pen goes up between the parts: nothing is drawn there. A table of Mermaid is one path.
    #[test]
    fn parts_of_a_path() {
        let lines = [[-4.0, -4.0, 108.0, 8.0], [-4.0, 46.0, 108.0, 8.0]];
        check(r#"<path fill="none" d="M0,0L100,0M0,50L100,50"/>"#, &lines);
        check(r#"<path fill="none" d="M0,0h100m-100,50h100"/>"#, &lines);
        let table = r#"<path fill="none" d="M0,0L100,0L100,50L0,50ZM0,25L100,25M50,0L50,50"/>"#;
        check(table, &[[0.0, 0.0, 100.0, 50.0], [-4.0, 21.0, 108.0, 8.0], [46.0, -4.0, 8.0, 58.0]]);
        // After `Z` the pen is where the part began.
        check(r#"<path fill="none" d="M10,10h20v20zh50"/>"#, &[[10.0, 10.0, 20.0, 20.0], [6.0, 6.0, 58.0, 8.0]]);
        check(r#"<path fill="none" d="M5,5M9,9"/>"#, &[]);
        check(r#"<path d="M0,0h10v10zM50,50h10v10z"/>"#, &[[0.0, 0.0, 60.0, 60.0]]);
    }

    #[test]
    fn what_hides() {
        let is = |inside: &str, want: f64| {
            let file = format!("<svg xmlns=\"http://www.w3.org/2000/svg\">{inside}</svg>");
            let document = roxmltree::Document::parse(&file).unwrap();
            let node = document.root_element().first_element_child().unwrap();
            assert_eq!(Shape::of(node, &Style::default(), true).unwrap().hides(), want, "{inside}");
        };
        is(r#"<rect width="9" height="9"/>"#, 1.0);
        is(r#"<circle r="5"/>"#, ROUND);
        is(r#"<path d="M10,0A10,10 0 0 1 -10,0A10,10 0 0 1 10,0"/>"#, ROUND);
        // A note with a corner.
        is(r#"<path d="M0,0V30H100V10L90,0Z"/>"#, 1.0);
        is(r#"<polygon points="10,0 20,10 10,20 0,10"/>"#, 0.5);
        is(r#"<path d="M0,0L100,100L98,100Z"/>"#, 0.0);
        is(r#"<line x2="9" y2="9"/>"#, 0.0);
        is(r#"<polygon points=""/>"#, 0.0);
    }

    #[test]
    fn texts() {
        check(r#"<text x="10" y="20" font-size="10">aaaa</text>"#, &[[10.0, 11.0, 22.0, 12.0]]);
        check(r#"<text x="10" y="20" font-size="10px" text-anchor="middle">aaaa</text>"#, &[[-1.0, 11.0, 22.0, 12.0]]);
        let two = r#"<text y="20" font-size="10"><tspan x="5">aa</tspan><tspan x="5" dy="1em">aaaa</tspan></text>"#;
        check(two, &[[5.0, 11.0, 22.0, 22.0]]);
        check(r#"<text x="1"></text>"#, &[]);
    }

    /// Whatever is written there, it is quick and nothing panics.
    #[test]
    fn nonsense() {
        for d in ["", "M", "Mx", "M1", "L1,2", "A1 1 1", "M0 0A0 0 0 0 0 1 1", "é1,2", "M1e999 1", "M0 0 X 1 1", "M--1"]
        {
            points(d);
        }
        let count = |d: &str| points(&d.repeat(100_000)).iter().map(Vec::len).sum::<usize>();
        for d in ["L1 1 ", "C1 1 2 2 3 3 ", "M1 1L2 2", "M1 1L2 2z", "zL1 1"] {
            assert!((MOST_POINTS / 2..=MOST_POINTS + CURVE).contains(&count(d)), "{d}: {}", count(d));
        }
    }
}
