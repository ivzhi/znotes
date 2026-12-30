//! Makes an SVG safe to show. The program that draws (`znotes-diagram`) works on the text of anybody, so its answer is
//! taken for the work of an enemy: here a new SVG is written from what is known to be harmless, and the rest is left out.
//!
//! What stays cannot run code, load anything or refer to anything outside of the file.

use roxmltree::{Document, Node, ParsingOptions};
use std::collections::HashMap;
use std::fmt::Write;

const SVG: &str = "http://www.w3.org/2000/svg";
const XLINK: &str = "http://www.w3.org/1999/xlink";
const XML: &str = "http://www.w3.org/XML/1998/namespace";

/// In bytes, before and after.
const LARGEST: usize = crate::diagram_wire::LARGEST_SVG;
const MOST_ELEMENTS: usize = 100_000;
const MOST_ATTRIBUTES: usize = 64;
const DEEPEST: usize = 256;
/// Elements drawn, when everything that refers to another element is counted with it.
const MOST_DRAWN: u64 = 500_000;
/// `<use>` of something with a `<use>` in it, and so on; masks, markers and the like too.
const LONGEST_CHAIN: usize = 6;
/// Of one image in the SVG, and of all of them, in pixels.
const LARGEST_SIDE: u32 = 8192;
const MOST_PIXELS: u64 = 32_000_000;

/// Elements that stay. Others are left out with everything inside, except `<a>`: its contents stay.
const ELEMENTS: [&str; 22] = [
    "svg",
    "g",
    "defs",
    "symbol",
    "use",
    "path",
    "rect",
    "circle",
    "ellipse",
    "line",
    "polyline",
    "polygon",
    "text",
    "tspan",
    "linearGradient",
    "radialGradient",
    "stop",
    "pattern",
    "marker",
    "clipPath",
    "mask",
    "image",
];
/// Their text is for screen readers.
const NOTES: [&str; 2] = ["title", "desc"];

/// What an attribute may have in it.
#[derive(Clone, Copy, PartialEq)]
enum Kind {
    /// Numbers, words, colors, moves.
    Plain,
    /// `Plain`, or a gradient or a pattern of this file.
    Paint,
    /// Something in this file, or `none`.
    Local,
    Shadow,
    /// Names of fonts.
    Words,
    Name,
    /// Any text: nothing reads it but people.
    Text,
}

/// Attributes that are properties of CSS too: they may come in `style`.
const PROPERTIES: [(&str, Kind); 43] = [
    ("alignment-baseline", Kind::Plain),
    ("baseline-shift", Kind::Plain),
    ("clip-path", Kind::Local),
    ("clip-rule", Kind::Plain),
    ("color", Kind::Plain),
    ("direction", Kind::Plain),
    ("display", Kind::Plain),
    ("dominant-baseline", Kind::Plain),
    ("fill", Kind::Paint),
    ("fill-opacity", Kind::Plain),
    ("fill-rule", Kind::Plain),
    ("filter", Kind::Shadow),
    ("font-family", Kind::Words),
    ("font-size", Kind::Plain),
    ("font-stretch", Kind::Plain),
    ("font-style", Kind::Plain),
    ("font-variant", Kind::Plain),
    ("font-weight", Kind::Plain),
    ("image-rendering", Kind::Plain),
    ("letter-spacing", Kind::Plain),
    ("marker-end", Kind::Local),
    ("marker-mid", Kind::Local),
    ("marker-start", Kind::Local),
    ("mask", Kind::Local),
    ("mix-blend-mode", Kind::Plain),
    ("opacity", Kind::Plain),
    ("overflow", Kind::Plain),
    ("paint-order", Kind::Plain),
    ("shape-rendering", Kind::Plain),
    ("stop-color", Kind::Plain),
    ("stop-opacity", Kind::Plain),
    ("stroke", Kind::Paint),
    ("stroke-dasharray", Kind::Plain),
    ("stroke-dashoffset", Kind::Plain),
    ("stroke-linecap", Kind::Plain),
    ("stroke-linejoin", Kind::Plain),
    ("stroke-miterlimit", Kind::Plain),
    ("stroke-opacity", Kind::Plain),
    ("stroke-width", Kind::Plain),
    ("text-anchor", Kind::Plain),
    ("text-decoration", Kind::Plain),
    ("visibility", Kind::Plain),
    ("word-spacing", Kind::Plain),
];
/// Attributes that are not.
const ATTRIBUTES: [(&str, Kind); 50] = [
    ("aria-label", Kind::Text),
    ("aria-roledescription", Kind::Text),
    ("clipPathUnits", Kind::Plain),
    ("cx", Kind::Plain),
    ("cy", Kind::Plain),
    ("d", Kind::Plain),
    // Where in the text of the diagram the element comes from.
    ("data-ast", Kind::Text),
    ("data-id", Kind::Text),
    ("dx", Kind::Plain),
    ("dy", Kind::Plain),
    ("fr", Kind::Plain),
    ("fx", Kind::Plain),
    ("fy", Kind::Plain),
    ("gradientTransform", Kind::Plain),
    ("gradientUnits", Kind::Plain),
    ("height", Kind::Plain),
    ("id", Kind::Name),
    ("lengthAdjust", Kind::Plain),
    ("markerHeight", Kind::Plain),
    ("markerUnits", Kind::Plain),
    ("markerWidth", Kind::Plain),
    ("maskContentUnits", Kind::Plain),
    ("maskUnits", Kind::Plain),
    ("offset", Kind::Plain),
    ("orient", Kind::Plain),
    ("pathLength", Kind::Plain),
    ("patternContentUnits", Kind::Plain),
    ("patternTransform", Kind::Plain),
    ("patternUnits", Kind::Plain),
    ("points", Kind::Plain),
    ("preserveAspectRatio", Kind::Plain),
    ("r", Kind::Plain),
    ("refX", Kind::Plain),
    ("refY", Kind::Plain),
    ("role", Kind::Plain),
    ("rotate", Kind::Plain),
    ("rx", Kind::Plain),
    ("ry", Kind::Plain),
    ("spreadMethod", Kind::Plain),
    ("textLength", Kind::Plain),
    ("transform", Kind::Plain),
    ("transform-origin", Kind::Plain),
    ("viewBox", Kind::Plain),
    ("width", Kind::Plain),
    ("x", Kind::Plain),
    ("x1", Kind::Plain),
    ("x2", Kind::Plain),
    ("y", Kind::Plain),
    ("y1", Kind::Plain),
    ("y2", Kind::Plain),
];
/// `Kind::Plain` may have these calls in it.
const CALLS: [&str; 11] =
    ["translate", "scale", "rotate", "skewX", "skewY", "matrix", "rgb", "rgba", "hsl", "hsla", "oklch"];

/// A new SVG of this size in points. `None`: it is no SVG, or there is too much of it.
#[allow(dead_code)] // the plugin needs more
pub fn clean(svg: &str, size: (f64, f64)) -> Option<String> {
    clean_and(svg, size, |_| ()).map(|c| c.0)
}

/// `see` is given the SVG as it was, if there is not too much of it.
pub fn clean_and<T>(svg: &str, size: (f64, f64), see: impl FnOnce(Node) -> T) -> Option<(String, T)> {
    let body = outline(svg)?;
    let options = ParsingOptions { allow_dtd: false, nodes_limit: 4 * MOST_ELEMENTS as u32, ..Default::default() };
    let document = Document::parse_with_options(body, options).ok()?;
    let root = document.root_element();
    if !root.has_tag_name((SVG, "svg")) || !is_box(root.attribute("viewBox")?) {
        return None;
    }
    let mut out = Out { svg: String::with_capacity(svg.len()), ..Out::default() };
    // Without recursion: the depth is up to the one who wrote it.
    let mut open: Vec<(Node, Option<Node>, bool)> = Vec::new();
    out.open(root, Some(size))?;
    open.push((root, root.first_child(), true));
    while let Some((element, next, named)) = open.last_mut() {
        let (element, named) = (*element, *named);
        let Some(node) = *next else {
            if named {
                out.close(element.tag_name().name());
            }
            open.pop();
            continue;
        };
        *next = node.next_sibling();
        if out.svg.len() > LARGEST {
            return None;
        }
        let name = node.tag_name().name();
        if node.is_text() {
            // The nearest element that stays.
            let inside = open.iter().rev().find(|o| o.2).map_or("", |o| o.0.tag_name().name());
            if TEXTS.contains(&inside) {
                escape(node.text().unwrap_or(""), &mut out.svg);
            }
        } else if node.tag_name().namespace() != Some(SVG) {
            // Not an element, or not of SVG.
        } else if name == "a" {
            open.push((node, node.first_child(), false));
        } else if NOTES.contains(&name) {
            let text: String = node.children().filter(Node::is_text).filter_map(|n| n.text()).collect();
            let _ = write!(out.svg, "<{name}>");
            escape(&text, &mut out.svg);
            let _ = write!(out.svg, "</{name}>");
        } else if ELEMENTS.contains(&name) {
            out.open(node, None)?;
            open.push((node, node.first_child(), true));
        }
    }
    let svg = out.is_small().then_some(out.svg).filter(|s| s.len() <= LARGEST)?;
    Some((svg, see(root)))
}

const TEXTS: [&str; 2] = ["text", "tspan"];

/// Counts tags and attributes before anything is made of them: an XML parser needs quadratic time for some. Gives the
/// text without what stands before the first element.
fn outline(svg: &str) -> Option<&str> {
    if svg.len() > LARGEST {
        return None;
    }
    let svg = svg.strip_prefix('\u{feff}').unwrap_or(svg);
    let b = svg.as_bytes();
    let (mut at, mut elements, mut depth, mut spaces, mut first) = (0, 0, 0usize, 0, None);
    while let Some(tag) = svg[at..].find('<').map(|i| at + i) {
        let rest = &svg[tag..];
        if let Some((start, end)) = [("<!--", "-->"), ("<?", "?>")].iter().find(|c| rest.starts_with(c.0)) {
            at = tag + start.len() + rest[start.len()..].find(end)? + end.len();
            continue;
        }
        if rest.starts_with("<!") {
            return None; // a DTD, CDATA
        }
        first.get_or_insert(tag);
        elements += 1;
        let (mut quote, mut attributes, mut end) = (0, 0, tag + 1);
        loop {
            match *b.get(end)? {
                c if quote != 0 => quote = if c == quote { 0 } else { quote },
                c @ (b'"' | b'\'') => quote = c,
                b'=' => attributes += 1,
                b'>' => break,
                _ => {}
            }
            end += 1;
        }
        spaces += svg[tag..end].matches("xmlns").count();
        if rest.starts_with("</") {
            depth = depth.checked_sub(1)?;
        } else if b[end - 1] != b'/' {
            depth += 1;
        }
        if elements > 2 * MOST_ELEMENTS || attributes > MOST_ATTRIBUTES || depth > DEEPEST || spaces > 64 {
            return None;
        }
        at = end;
    }
    Some(&svg[first?..])
}

#[derive(Default)]
struct Out {
    svg: String,
    elements: usize,
    pixels: u64,
    /// Elements with a name: the first and the one after the last inside, by the order of their start.
    names: HashMap<String, (usize, usize)>,
    /// Names of elements that are still open.
    open: Vec<Option<String>>,
    /// What refers to what: the number of the element, and the name.
    links: Vec<(usize, String)>,
}

impl Out {
    fn close(&mut self, name: &str) {
        let _ = write!(self.svg, "</{name}>");
        if let Some(place) = self.open.pop().flatten().and_then(|n| self.names.get_mut(&n)) {
            place.1 = self.elements;
        }
    }

    /// `size`: only for the first element. `None`: too much of something.
    fn open(&mut self, node: Node, size: Option<(f64, f64)>) -> Option<()> {
        let name = node.tag_name().name();
        let number = self.elements;
        self.elements += 1;
        if self.elements > MOST_ELEMENTS {
            return None;
        }
        let _ = write!(self.svg, "<{name}");
        if let Some((width, height)) = size {
            let _ = write!(self.svg, " xmlns=\"{SVG}\" width=\"{width}\" height=\"{height}\"");
        }
        let mut id = None;
        // The first `href` counts: a file may have an old and a new one.
        let mut href = None;
        for a in node.attributes() {
            let value = a.value();
            match (a.namespace(), a.name()) {
                (None | Some(XLINK), "href") => href = href.or(Some(value)),
                (Some(XML), "space") if value == "preserve" => self.svg.push_str(" xml:space=\"preserve\""),
                (None, "style") => self.style(value, number),
                (None, "width" | "height") if size.is_some() => {}
                (None, name) => {
                    let known = |t: &[(&str, Kind)]| t.iter().find(|a| a.0 == name).map(|a| a.1);
                    let Some(kind) = known(&ATTRIBUTES).or_else(|| known(&PROPERTIES)) else { continue };
                    let Some(value) = self.value(kind, value, number) else { continue };
                    if kind == Kind::Name {
                        if self.names.contains_key(&value) {
                            continue;
                        }
                        self.names.insert(value.clone(), (number, number + 1));
                        id = Some(value.clone());
                    }
                    self.attribute(name, &value);
                }
                _ => {}
            }
        }
        if let Some(href) = href {
            self.href(name, href.trim(), number)?;
        }
        self.svg.push('>');
        self.open.push(id);
        Some(())
    }

    fn attribute(&mut self, name: &str, value: &str) {
        let _ = write!(self.svg, " {name}=\"");
        escape(value, &mut self.svg);
        self.svg.push('"');
    }

    fn href(&mut self, element: &str, value: &str, number: usize) -> Option<()> {
        match element {
            "use" | "pattern" | "linearGradient" | "radialGradient" => {
                if let Some(name) = value.strip_prefix('#').filter(|n| is_name(n)) {
                    self.links.push((number, name.into()));
                    self.attribute("href", value);
                }
            }
            "image" => {
                if let Some((width, height)) = png(value) {
                    self.pixels += u64::from(width) * u64::from(height);
                    if width > LARGEST_SIDE || height > LARGEST_SIDE || self.pixels > MOST_PIXELS {
                        return None;
                    }
                    self.attribute("href", value);
                }
            }
            _ => {}
        }
        Some(())
    }

    fn style(&mut self, style: &str, number: usize) {
        let mut good = String::new();
        for part in style.split(';') {
            let Some((name, value)) = part.split_once(':') else { continue };
            let name = name.trim();
            let Some((_, kind)) = PROPERTIES.iter().find(|p| p.0 == name) else { continue };
            let value = value.trim();
            let value = value.strip_suffix("!important").unwrap_or(value);
            if let Some(value) = self.value(*kind, value, number) {
                let _ = write!(good, "{name}:{value};");
            }
        }
        if !good.is_empty() {
            self.attribute("style", &good);
        }
    }

    /// The value, if it is harmless.
    fn value(&mut self, kind: Kind, value: &str, number: usize) -> Option<String> {
        let value = value.trim();
        let good = match kind {
            Kind::Plain => is_plain(value),
            Kind::Paint | Kind::Local => match local(value) {
                Some(name) => {
                    self.links.push((number, name.into()));
                    return Some(format!("url(#{name})"));
                }
                None if kind == Kind::Paint => is_plain(value),
                None => value == "none",
            },
            Kind::Shadow => return shadow(value),
            Kind::Words => {
                value.chars().all(|c| c.is_alphanumeric() || " ,-_.'\"".contains(c)) && quotes_are_closed(value)
            }
            Kind::Name => is_name(value),
            Kind::Text => !value.chars().any(char::is_control),
        };
        good.then(|| value.into())
    }

    /// Nothing refers to itself, chains are short, and what is drawn many times is counted as many times.
    fn is_small(&self) -> bool {
        Costs { out: self, known: HashMap::new(), steps: 0 }.of((0, self.elements), 0).is_some()
    }
}

struct Costs<'a> {
    out: &'a Out,
    /// A chain is cut by its length, so a cost is known only together with the depth it is found at.
    known: HashMap<(usize, &'a str), u64>,
    steps: u64,
}

impl<'a> Costs<'a> {
    /// Elements in a part of the file with all they refer to. `None`: too many, or the chain is too long.
    fn of(&mut self, (from, to): (usize, usize), depth: usize) -> Option<u64> {
        if depth > LONGEST_CHAIN {
            return None;
        }
        let out = self.out;
        let mut sum = (to - from) as u64;
        let first = out.links.partition_point(|l| l.0 < from);
        for (_, name) in out.links[first..].iter().take_while(|l| l.0 < to) {
            self.steps += 1;
            let Some(place) = out.names.get(name) else { continue };
            let key = (depth, name.as_str());
            let more = match self.known.get(&key) {
                Some(c) => *c,
                None => {
                    let c = self.of(*place, depth + 1)?;
                    self.known.insert(key, c);
                    c
                }
            };
            sum += more;
            if sum > MOST_DRAWN || self.steps > 4 * MOST_DRAWN {
                return None;
            }
        }
        Some(sum)
    }
}

/// No quotes, colons, slashes and backslashes: no addresses, and no names written in another way.
fn is_plain(value: &str) -> bool {
    let good = |c: char| c.is_ascii_alphanumeric() || " \t\r\n.,+-%#()".contains(c) || c == '/';
    if !value.chars().all(good) || value.contains("//") {
        return false;
    }
    value.match_indices('(').all(|(i, _)| {
        let before = value[..i].rfind(|c: char| !c.is_ascii_alphanumeric()).map_or(0, |i| i + 1);
        CALLS.contains(&&value[before..i])
    })
}

fn is_name(name: &str) -> bool {
    let good = |c: char| c.is_alphanumeric() || "-_.:".contains(c);
    !name.is_empty() && name.len() <= 1024 && name.chars().all(good)
}

fn is_box(value: &str) -> bool {
    let numbers: Vec<Option<f64>> = value
        .split([' ', ',', '\t', '\n'])
        .filter(|n| !n.is_empty())
        .map(|n| n.parse().ok().filter(|n: &f64| n.abs() <= 1e6))
        .collect();
    matches!(numbers[..], [Some(_), Some(_), Some(w), Some(h)] if w > 0.0 && h > 0.0)
}

fn quotes_are_closed(value: &str) -> bool {
    value.matches('"').count() % 2 == 0 && value.matches('\'').count() % 2 == 0
}

/// The name in `url(#name)`.
fn local(value: &str) -> Option<&str> {
    let inner = value.strip_prefix("url(")?.strip_suffix(')')?.trim();
    let inner = ['"', '\''].iter().find_map(|q| inner.strip_prefix(*q)?.strip_suffix(*q)).unwrap_or(inner);
    inner.strip_prefix('#').filter(|n| is_name(n))
}

/// Up to four `drop-shadow(<x> <y> <blur> <color>)`, none of them large.
fn shadow(value: &str) -> Option<String> {
    let mut out = String::new();
    let mut rest = value;
    for _ in 0..4 {
        let inner = rest.strip_prefix("drop-shadow(")?;
        // The color may be a call.
        let mut depth = 1;
        let end = inner.char_indices().find(|(_, c)| {
            depth += i32::from(*c == '(') - i32::from(*c == ')');
            depth == 0
        })?;
        let (shadow, after) = (&inner[..end.0], inner[end.0 + 1..].trim_start());
        let mut parts = shadow.splitn(4, ' ');
        for _ in 0..3 {
            let length = parts.next()?;
            let n: f64 = length.strip_suffix("px").unwrap_or(length).parse().ok()?;
            (n.abs() <= 100.0).then_some(())?;
        }
        let color = parts.next()?;
        // A slash stands before the alpha.
        is_plain(color).then_some(())?;
        let _ = write!(out, "{}drop-shadow({shadow})", if out.is_empty() { "" } else { " " });
        if after.is_empty() {
            return Some(out);
        }
        rest = after;
    }
    None
}

/// Width and height of a PNG in a `data:` address, from its header.
fn png(address: &str) -> Option<(u32, u32)> {
    let data = address.strip_prefix("data:image/png;base64,")?;
    let digit = |c: u8| match c {
        b'A'..=b'Z' => Some(c - b'A'),
        b'a'..=b'z' => Some(c - b'a' + 26),
        b'0'..=b'9' => Some(c - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    };
    if !data.trim_end_matches('=').bytes().all(|c| digit(c).is_some()) {
        return None;
    }
    let mut head = Vec::new();
    for four in data.as_bytes().chunks_exact(4).take(8) {
        let n = four.iter().try_fold(0u32, |n, c| Some(n << 6 | u32::from(digit(*c)?)))?;
        head.extend(&n.to_be_bytes()[1..]);
    }
    let number = |at: usize| head.get(at..at + 4)?.try_into().ok().map(u32::from_be_bytes);
    head.starts_with(b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR").then_some(())?;
    Some((number(16)?, number(20)?)).filter(|s| s.0 > 0 && s.1 > 0)
}

/// Characters that XML does not allow are left out.
fn escape(text: &str, out: &mut String) {
    for c in text.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\t' | '\n' | '\r' => {
                let _ = write!(out, "&#{};", c as u32);
            }
            '\u{fffe}' | '\u{ffff}' => {}
            c if c.is_control() => {}
            c => out.push(c),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PNG: &str = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";

    fn file(inside: &str) -> String {
        format!(r#"<svg xmlns="{SVG}" xmlns:xlink="{XLINK}" xmlns:x="{SVG}" viewBox="0 0 10 20">{inside}</svg>"#)
    }

    /// What is left of the inside.
    fn left(inside: &str) -> String {
        let clean = clean(&file(inside), (10.0, 20.5)).unwrap_or_else(|| panic!("nothing left: {inside}"));
        let head = r#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="20.5" viewBox="0 0 10 20">"#;
        clean.strip_prefix(head).and_then(|c| c.strip_suffix("</svg>")).expect(&clean).to_string()
    }

    /// Nothing in it but what is known, whatever it was made of. Written apart from the code above.
    fn assert_harmless(svg: &str) {
        let document = Document::parse(svg).unwrap_or_else(|e| panic!("{e}: {svg}"));
        for n in document.descendants().filter(Node::is_element) {
            assert_eq!(n.tag_name().namespace(), Some(SVG));
            let name = n.tag_name().name();
            assert!(ELEMENTS.contains(&name) || NOTES.contains(&name), "{name}");
            for a in n.attributes() {
                let (name, value) = (a.name(), a.value().to_lowercase());
                assert!(!name.starts_with("on") && a.namespace() != Some(XLINK), "{name}");
                if ["data-ast", "data-id", "aria-label", "aria-roledescription"].contains(&name) {
                    continue;
                }
                let png = name == "href" && value.starts_with("data:image/png;base64,");
                assert!(name != "href" || png || value.starts_with('#'), "{value}");
                assert!(
                    png || !["//", "\\", "data:", "javascript:", "@import"].iter().any(|w| value.contains(w)),
                    "{value}"
                );
                assert!(value.matches("url(").count() == value.matches("url(#").count(), "{value}");
            }
        }
        assert!(!svg.contains("<!") && !svg.contains("<?"));
    }

    #[test]
    fn diagrams_stay_as_they_are() {
        let kept = r##"<g data-ast="n:A" id="a.b-1" transform="translate(-1.5,2) rotate(3)"><path d="M-1,2L3,4Z" fill="#fff" stroke="rgb(1 2 3 / 0.5)" filter="drop-shadow(4px 4px 0 rgb(0 0 0 / 0.06))"></path><text font-family="Arimo, Arial, &quot;Liberation Sans&quot;, sans-serif" dominant-baseline="central">a &lt; b &amp; <tspan font-weight="bold">я</tspan></text></g>"##;
        assert_eq!(left(kept), kept);
        assert_eq!(left("<title>T &amp; t</title><rect></rect>"), "<title>T &amp; t</title><rect></rect>");
        assert_eq!(left(r#"<x:rect x="1"/>"#), r#"<rect x="1"></rect>"#);
        assert_eq!(left("<!-- note --><?php x ?><g/>"), "<g></g>");
        // Spaces between elements are nothing, spaces in a text are something.
        assert_eq!(
            left("<g>\n <text xml:space=\"preserve\">a  b</text>\n</g> x"),
            "<g><text xml:space=\"preserve\">a  b</text></g>"
        );
    }

    #[test]
    fn links_are_only_text() {
        let text = left(
            r#"<a href="https://example.com" xlink:href="javascript:alert(1)"><text>go <a href="x">there</a></text></a>"#,
        );
        assert_eq!(text, "<text>go there</text>");
    }

    #[test]
    fn code_and_foreign_content_are_left_out() {
        for bad in [
            "<script>alert(1)</script>",
            "<x:script>alert(1)</x:script>",
            r#"<script href="https://example.com/a.js"/>"#,
            "<style>* { fill: url(https://example.com) }</style>",
            r#"<foreignObject><div xmlns="http://www.w3.org/1999/xhtml">x</div></foreignObject>"#,
            r#"<iframe xmlns="http://www.w3.org/1999/xhtml" src="https://example.com"/>"#,
            r#"<animate attributeName="href" to="javascript:alert(1)"/>"#,
            r#"<set attributeName="onload" to="alert(1)"/>"#,
            r#"<filter id="f"><feImage href="https://example.com/a.png"/></filter>"#,
            r#"<switch><g/></switch>"#,
        ] {
            assert_eq!(left(bad), "", "{bad}");
        }
        for (bad, good) in [
            (r#"<g onload="alert(1)" ONCLICK="x" class="a" tabindex="0"/>"#, "<g></g>"),
            (r#"<title>a<script>b</script></title>"#, "<title>a</title>"),
        ] {
            assert_eq!(left(bad), good);
        }
    }

    #[test]
    fn nothing_from_outside() {
        for address in [
            "https://example.com/a.png",
            "//example.com/a.png",
            "file:///etc/hosts",
            "a.png",
            "javascript:alert(1)",
            " JaVaScRiPt:alert(1)",
            "https://example.com/a.svg#a",
            "data:text/html,<b>".replace('<', "&lt;").as_str(),
            "data:image/svg+xml,x",
            "#a b",
            "#\"".replace('"', "&quot;").as_str(),
            // Called a PNG: an SVG in base64, one that is too short, one that is not base64.
            "data:image/png;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciPjwvc3ZnPg==",
            "data:image/png;base64,iVBORw0KGgo=",
            "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAf!!!!",
        ] {
            for name in ["use", "image", "pattern", "linearGradient", "radialGradient"] {
                for attribute in ["href", "xlink:href"] {
                    let bad = format!(r#"<{name} {attribute}="{address}"/>"#);
                    assert_eq!(left(&bad), format!("<{name}></{name}>"), "{bad}");
                }
            }
        }
        assert_eq!(left(r##"<use xlink:href="#a"/>"##), r##"<use href="#a"></use>"##);
        assert_eq!(left(&format!(r#"<image href="{PNG}"/>"#)), format!(r#"<image href="{PNG}"></image>"#));
        for value in [
            "url(https://example.com/a.svg#a)",
            "url(//example.com)",
            "url('data:image/svg+xml,x')",
            "url(#a) url(b)",
            "u\\72l(https://example.com)",
            "image-set('a.png')",
            "var(--a)",
            "url(#a",
            "image(a)",
            "URL(#a)",
            "url(/**/#a)",
        ] {
            for name in ["fill", "stroke", "filter", "mask", "clip-path", "marker-end", "cursor", "d", "transform"] {
                let (plain, style) = (format!(r#"<g {name}="{value}"/>"#), format!(r#"<g style="{name}: {value}"/>"#));
                assert_eq!((left(&plain), left(&style)), ("<g></g>".into(), "<g></g>".into()), "{plain}");
            }
        }
        for good in ["fill", "stroke", "mask", "clip-path", "marker-end"] {
            assert_eq!(left(&format!(r#"<g {good}="url('#a')"/>"#)), format!(r#"<g {good}="url(#a)"></g>"#));
        }
    }

    #[test]
    fn styles_are_read_one_by_one() {
        let style = r#"<g style="fill: red !important; background: url(https://example.com); stroke:url(#s);max-width:3px; --a:b; behavior:url(x); mix-blend-mode:multiply"/>"#;
        assert_eq!(left(style), r#"<g style="fill:red;stroke:url(#s);mix-blend-mode:multiply;"></g>"#);
        assert_eq!(left(r#"<g font-family="a&lt;/style>&lt;script>"/>"#), "<g></g>");
        assert_eq!(left(r#"<g style="font-family:'a;fill:red'"/>"#), "<g></g>");
    }

    #[test]
    fn shadows() {
        for good in ["drop-shadow(1px 2px 0 #000)", "drop-shadow(0 0 3px rgb(0 0 0 / 0.1)) drop-shadow(1 1 1 red)"] {
            assert_eq!(left(&format!(r#"<g filter="{good}"/>"#)), format!(r#"<g filter="{good}"></g>"#));
        }
        let five = "drop-shadow(1 1 1 red) ".repeat(5);
        for bad in [
            "blur(3px)",
            "drop-shadow(1px 2px 5000px #000)",
            "drop-shadow(1px)",
            "drop-shadow(NaN 1 1 red)",
            &five,
            "url(#f)",
        ] {
            assert_eq!(left(&format!(r#"<g filter="{bad}"/>"#)), "<g></g>", "{bad}");
        }
    }

    #[test]
    fn what_is_no_svg_at_all() {
        let entity =
            r#"<!DOCTYPE svg [<!ENTITY a SYSTEM "file:///etc/hosts">]>"#.to_string() + &file("<text>&a;</text>");
        let wide = file(&format!("<g {}/>", (0..100).map(|i| format!("a{i}=\"\" ")).collect::<String>()));
        // The parser and the count before it must see the same tags.
        let hidden = file(&format!("<!--> <g a=' --> <g {}/> <!-- '/> -->", "a=\"\" ".repeat(100)));
        let deep = file(&("<g>".repeat(300) + &"</g>".repeat(300)));
        let many = file(&"<g/>".repeat(MOST_ELEMENTS + 1));
        let spaces = file(&(0..100).map(|i| format!("<g xmlns:n{i}=\"a\"/>")).collect::<String>());
        let long = file(&format!("<text>{}</text>", "a".repeat(LARGEST)));
        let grows = file(&format!("<text>{}</text>", ">".repeat(LARGEST - 1000)));
        let big = "iVBORw0KGgoAAAANSUhEUgABAAAAAQAACAYAAAAfFcSJ";
        for bad in [
            "",
            "x",
            "<svg/>",
            "<html/>",
            &file("<g>"),
            &file("&nbsp;"),
            &file("<![CDATA[x]]>"),
            &entity,
            &wide,
            &hidden,
            &deep,
            &many,
            &spaces,
            &long,
            &grows,
            &format!(r#"<svg xmlns="{SVG}"/>"#),
            &format!(r#"<svg xmlns="{SVG}" viewBox="0 0 0 1"/>"#),
            &format!(r#"<svg xmlns="{SVG}" viewBox="0 0 1e9 1"/>"#),
            &format!(r#"<svg xmlns="{XLINK}" viewBox="0 0 1 1"/>"#),
            &file(&format!(r#"<image href="data:image/png;base64,{big}"/>"#)),
            "\0<\0s\0v\0g\0/\0>",
        ] {
            assert_eq!(clean(bad, (1.0, 1.0)), None, "{}", &bad[..bad.len().min(300)]);
        }
        // The declaration goes away with what it says.
        let utf16 =
            r#"<?xml version="1.0" encoding="UTF-16"?><?xml-stylesheet href="https://example.com/a.css"?>"#.to_string();
        assert!(clean(&(utf16 + &file("<g/>")), (1.0, 1.0)).is_some_and(|s| s.starts_with("<svg ") && !s.contains('?')));
    }

    #[test]
    fn chains_of_references() {
        let chain = |length: usize, times: usize| {
            let mut out = String::from("<g id=\"n0\"><rect/></g>");
            for i in 1..=length {
                let uses = format!("<use href=\"#n{}\"/>", i - 1).repeat(times);
                let _ = write!(out, "<g id=\"n{i}\">{uses}</g>");
            }
            clean(&file(&out), (1.0, 1.0)).is_some()
        };
        assert!(chain(5, 2));
        assert!(!chain(20, 1) && !chain(20, 2) && !chain(5, 30));
        let own = r##"<g id="a"><use href="#a"/></g>"##;
        let both = r##"<pattern id="a"><g fill="url(#b)"/></pattern><pattern id="b"><g fill="url(#a)"/></pattern>"##;
        assert!([own, both].iter().all(|s| clean(&file(s), (1.0, 1.0)).is_none()));
        // Quick, though every name stands in many others.
        let nested: String = (0..250).map(|i| format!("<g id=\"d{i}\">")).collect::<String>()
            + &r##"<use href="#x"/><use href="#d3"/>"##.repeat(20_000)
            + &"</g>".repeat(250);
        let took = crate::clock::took(|| assert!(clean(&file(&nested), (1.0, 1.0)).is_none()));
        assert!(took.as_secs() < 5, "{took:?}");
    }

    /// Pieces of good and bad files put together at random, with random changes.
    #[test]
    fn whatever_comes_in() {
        let pieces = [
            "<g>",
            "</g>",
            "<text>",
            "</text>",
            "<a href=\"https://e.com\">",
            "</a>",
            "<x:script>",
            "</x:script>",
            "<style>",
            "</style>",
            "<rect fill=\"url(#a)\"/>",
            "<rect fill=\"url(https://e.com)\"/>",
            "<use href=\"#a\"/>",
            "<use href=\"https://e.com#a\"/>",
            "<image href=\"data:image/svg+xml,x\"/>",
            "<g id=\"a\" onclick=\"x\">",
            "<g style=\"fill:url(//e.com);stroke:red\">",
            "javascript:",
            "<!--",
            "-->",
            "&lt;",
            "&#60;",
            "&amp;",
            "\"",
            "'",
            "<",
            ">",
            "/>",
            "=",
            " href=",
            " xlink:href=\"//e.com\"",
            "url(",
            "\\",
            "я",
            "😀",
            "<foreignObject>",
            "</foreignObject>",
            "<title>",
            "</title>",
            "<g xmlns=\"http://www.w3.org/1999/xhtml\">",
            "<?x",
            "?>",
            "]]>",
        ];
        let mut seed = 7u64;
        let mut random = |n: usize| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            (seed % n as u64) as usize
        };
        let mut good = 0;
        for _ in 0..60_000 {
            // Tags close more often than chance would have it.
            let (mut inside, mut open) = (String::new(), Vec::new());
            for _ in 0..random(8) {
                let piece = pieces[random(pieces.len())];
                inside += piece;
                if piece.starts_with('<') && piece.ends_with('>') && !piece.ends_with("/>") && !piece.starts_with("</")
                {
                    open.push(piece[1..].split([' ', '>']).next().unwrap());
                }
                if random(3) == 0 {
                    if let Some(name) = open.pop() {
                        let _ = write!(inside, "</{name}>");
                    }
                }
            }
            open.iter().rev().for_each(|name| inside += &format!("</{name}>"));
            if random(4) == 0 && !inside.is_empty() {
                let mut bytes = inside.into_bytes();
                let at = random(bytes.len());
                bytes[at] = random(256) as u8;
                inside = String::from_utf8_lossy(&bytes).into_owned();
            }
            if let Some(svg) = clean(&file(&inside), (1.0, 1.0)) {
                assert_harmless(&svg);
                assert_eq!(clean(&svg, (1.0, 1.0)).as_deref(), Some(&*svg), "nothing more to take away");
                good += 1;
            }
        }
        assert!(good > 5_000, "{good}");
    }
}
