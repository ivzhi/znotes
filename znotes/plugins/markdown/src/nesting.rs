//! Keeps the HTML of a section from being nested too deep, whoever wrote it: this plugin or the author of the document.
//!
//! WebKit keeps 512 levels of elements and puts deeper ones side by side. But the list of open tags behind them has no
//! limit, and on macOS 15 nearly every block tag looks through all of it: 50 000 nested `<div>` take longer than a page
//! may be silent. Tags below the limit are left out here, their text is not. Anything else stays byte for byte.
//!
//! What is open is counted as a browser does it (HTML Standard, "tree construction"), as far as the depth depends on it:
//! a thousand `<li>` or `<p>` without closing tags are one below another, not one inside another. One thing is not
//! counted: formatting (`<b>`, `<a>`) that was not closed and that a browser opens again in the next block.

use std::collections::HashMap;

/// With `<html>` and `<body>` these are the 512 levels of WebKit.
pub const DEEPEST: usize = 510;

/// `html` without the tags that would be deeper than `deepest`.
pub fn limit(html: String, deepest: usize) -> String {
    // Nearly every section ends here.
    if html.bytes().filter(|c| *c == b'<').count() <= deepest {
        return html;
    }
    let mut out = String::new();
    // Everything before it is in `out` already.
    let mut from = 0;
    let mut open = Open::default();
    // Tags left out and not closed yet. All of them are inside the last open element.
    let mut left_out: HashMap<String, usize> = HashMap::new();
    let mut at = 0;
    while let Some(tag) = next_tag(&html, at) {
        at = tag.end;
        let keep = if tag.closing {
            match left_out.get_mut(&tag.name) {
                Some(n) => {
                    *n -= 1;
                    if *n == 0 {
                        left_out.remove(&tag.name);
                    }
                    false
                }
                None => {
                    if open.close(&tag.name) {
                        left_out.clear();
                    }
                    true
                }
            }
        } else {
            let foreign = open.foreign();
            if !foreign && RAW_TEXT.contains(&tag.name.as_str()) {
                at = raw_text_end(&html, at, &tag.name);
                continue;
            }
            if !foreign && tag.name == "plaintext" {
                break;
            }
            let nests = if left_out.is_empty() { open.before(&tag) } else { open.may_nest(&tag) };
            if !nests {
                true
            } else if left_out.is_empty() && open.0.len() < deepest {
                open.push(tag.name);
                true
            } else {
                *left_out.entry(tag.name).or_default() += 1;
                false
            }
        };
        if !keep {
            out.push_str(&html[from..tag.start]);
            from = tag.end;
        }
    }
    if from == 0 {
        return html;
    }
    out.push_str(&html[from..]);
    out
}

// ---- Tags --------------------------------------------------------------------------------------------------

struct Tag {
    start: usize,
    end: usize,
    /// In lower case.
    name: String,
    closing: bool,
    /// Ends with `/>`.
    slash: bool,
    /// Has an attribute of `<font>`.
    styled: bool,
}

impl Tag {
    /// Nothing can be inside. In HTML `/>` means that only for `<svg/>` and `<math/>`.
    fn empty(&self) -> bool {
        VOID.contains(&self.name.as_str()) || self.slash && matches!(self.name.as_str(), "svg" | "math")
    }

    fn ends_foreign(&self) -> bool {
        ENDS_FOREIGN.contains(&self.name.as_str()) || self.name == "font" && self.styled
    }
}

/// The first tag that starts at `at` or later. Comments are skipped. A tag without an end is not a tag.
fn next_tag(html: &str, mut at: usize) -> Option<Tag> {
    let b = html.as_bytes();
    loop {
        let start = at + html[at..].find('<')?;
        let rest = &html[start + 1..];
        let closing = rest.starts_with('/');
        let name = start + 1 + closing as usize;
        if !b.get(name).is_some_and(u8::is_ascii_alphabetic) {
            at = if rest.starts_with("!--") {
                // Ends with `-->` or `--!>`; `<!-->` and `<!--->` are whole comments.
                let ends = |p: usize| rest[1..p].ends_with("--") || p > 5 && rest[1..p].ends_with("--!");
                start + 2 + rest.match_indices('>').find(|(p, _)| ends(*p))?.0
            } else if closing || rest.starts_with(['!', '?']) {
                name + html[name..].find('>')? + 1
            } else {
                start + 1
            };
            continue;
        }
        let ends_name = |c: &u8| c.is_ascii_whitespace() || matches!(c, b'/' | b'>');
        let mut i = name + b[name..].iter().position(ends_name)?;
        let name = html[name..i].to_ascii_lowercase();
        // A quote means something only at the start of a value.
        let mut value = false;
        loop {
            match *b.get(i)? {
                b'>' => break,
                q @ (b'"' | b'\'') if value => {
                    i += 1 + b[i + 1..].iter().position(|c| *c == q)?;
                    value = false;
                }
                b'=' => value = true,
                c if c.is_ascii_whitespace() => {}
                // The rest of a value without quotes: `=` and quotes in it are plain characters.
                _ if value => {
                    i += b[i..].iter().position(|c| c.is_ascii_whitespace() || *c == b'>')?;
                    value = false;
                    continue;
                }
                _ => {}
            }
            i += 1;
        }
        let styled = name == "font" && {
            let attributes = html[start..i].to_ascii_lowercase();
            ["color", "face", "size"].iter().any(|a| attributes.contains(a))
        };
        return Some(Tag { start, end: i + 1, name, closing, slash: b[i - 1] == b'/', styled });
    }
}

/// Where the closing tag of `<script>` and the like starts. What is before it is not HTML.
fn raw_text_end(html: &str, mut at: usize, name: &str) -> usize {
    while let Some(p) = html[at..].find("</") {
        at += p;
        let rest = &html.as_bytes()[at + 2..];
        if rest.len() > name.len()
            && rest[..name.len()].eq_ignore_ascii_case(name.as_bytes())
            && (rest[name.len()].is_ascii_whitespace() || matches!(rest[name.len()], b'/' | b'>'))
        {
            return at;
        }
        at += 2;
    }
    html.len()
}

// ---- Open elements -----------------------------------------------------------------------------------------

const RAW_TEXT: [&str; 8] = ["iframe", "noembed", "noframes", "script", "style", "textarea", "title", "xmp"];
/// Without content, or without meaning inside `<body>`.
const VOID: [&str; 24] = [
    "area", "base", "basefont", "bgsound", "body", "br", "col", "embed", "frame", "frameset", "head", "hr", "html",
    "image", "img", "input", "keygen", "link", "meta", "param", "source", "track", "wbr", "command",
];
/// "Formatting": closed even if a block inside is still open.
const FORMATTING: [&str; 14] =
    ["a", "b", "big", "code", "em", "font", "i", "nobr", "s", "small", "strike", "strong", "tt", "u"];
/// These close an open paragraph.
const BLOCKS: [&str; 39] = [
    "address",
    "article",
    "aside",
    "blockquote",
    "center",
    "dd",
    "details",
    "dialog",
    "dir",
    "div",
    "dl",
    "dt",
    "fieldset",
    "figcaption",
    "figure",
    "footer",
    "form",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "header",
    "hgroup",
    "hr",
    "li",
    "listing",
    "main",
    "menu",
    "nav",
    "ol",
    "p",
    "pre",
    "search",
    "section",
    "summary",
    "ul",
    "xmp",
];
/// With `BLOCKS`: elements that the closing tag of a `<span>` cannot get through.
const SPECIAL: [&str; 16] = [
    "applet", "button", "caption", "colgroup", "marquee", "noscript", "object", "select", "table", "tbody", "td",
    "template", "tfoot", "th", "thead", "tr",
];
/// Closing tags inside do not close anything outside.
const SCOPES: [&str; 8] = ["applet", "caption", "marquee", "object", "table", "td", "template", "th"];
/// Elements of SVG and MathML with HTML inside.
const HTML_INSIDE: [&str; 9] = ["annotation-xml", "desc", "foreignobject", "mi", "mn", "mo", "ms", "mtext", "title"];
/// HTML that ends SVG or MathML around it.
const ENDS_FOREIGN: [&str; 44] = [
    "b",
    "big",
    "blockquote",
    "body",
    "br",
    "center",
    "code",
    "dd",
    "div",
    "dl",
    "dt",
    "em",
    "embed",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "head",
    "hr",
    "i",
    "img",
    "li",
    "listing",
    "menu",
    "meta",
    "nobr",
    "ol",
    "p",
    "pre",
    "ruby",
    "s",
    "small",
    "span",
    "strike",
    "strong",
    "sub",
    "sup",
    "table",
    "tt",
    "u",
    "ul",
    "var",
];
const HEADINGS: [&str; 6] = ["h1", "h2", "h3", "h4", "h5", "h6"];
const TABLE_PARTS: [&str; 9] = ["caption", "colgroup", "table", "tbody", "td", "tfoot", "th", "thead", "tr"];

struct Element {
    name: String,
    special: bool,
    scope: bool,
    /// What is inside is SVG or MathML.
    foreign: bool,
}

/// Open elements, the outermost first.
#[derive(Default)]
struct Open(Vec<Element>);

impl Open {
    fn push(&mut self, name: String) {
        let n = name.as_str();
        let inside = self.foreign();
        let html_inside = inside && HTML_INSIDE.contains(&n);
        self.0.push(Element {
            special: html_inside || !inside && (BLOCKS.contains(&n) || SPECIAL.contains(&n)),
            scope: html_inside || !inside && SCOPES.contains(&n),
            foreign: matches!(n, "svg" | "math") || inside && !html_inside,
            name,
        });
    }

    /// Index of the last element with one of the names, unless something from `stop` is met earlier.
    fn find(&self, names: &[&str], stop: impl Fn(&Element) -> bool) -> Option<usize> {
        for (i, e) in self.0.iter().enumerate().rev() {
            if names.contains(&e.name.as_str()) {
                return Some(i);
            }
            if stop(e) {
                break;
            }
        }
        None
    }

    fn close_from(&mut self, at: Option<usize>) -> bool {
        self.0.truncate(at.unwrap_or(usize::MAX));
        at.is_some()
    }

    fn close_last(&mut self, names: &[&str]) {
        while self.0.last().is_some_and(|e| names.contains(&e.name.as_str())) {
            self.0.pop();
        }
    }

    fn foreign(&self) -> bool {
        self.0.last().is_some_and(|e| e.foreign)
    }

    /// Something can be inside this element, if it opens here.
    fn may_nest(&self, tag: &Tag) -> bool {
        if self.foreign() && !tag.ends_foreign() {
            !tag.slash
        } else {
            !tag.empty()
        }
    }

    /// Closes what an opening tag closes by itself. `false`: nothing can be inside this element.
    fn before(&mut self, tag: &Tag) -> bool {
        let name = tag.name.as_str();
        if self.foreign() {
            if !tag.ends_foreign() {
                return self.may_nest(tag);
            }
            // HTML ends the picture.
            while self.foreign() {
                self.0.pop();
            }
        }
        let item = |e: &Element| e.special && !matches!(e.name.as_str(), "address" | "div" | "p");
        match name {
            "li" => {
                self.close_from(self.find(&["li"], item));
            }
            "dd" | "dt" => {
                self.close_from(self.find(&["dd", "dt"], item));
            }
            "a" | "nobr" => {
                self.close_formatting(name);
            }
            "button" | "select" => {
                self.close_from(self.find(&[name], |e| e.scope));
            }
            // A form inside an open one is skipped.
            "form" if self.find(&["form"], |_| false).is_some() => return false,
            "option" => self.close_last(&["option"]),
            "optgroup" => self.close_last(&["option", "optgroup"]),
            "rb" | "rp" | "rt" | "rtc" if self.find(&["ruby"], |e| e.scope).is_some() => {
                self.close_last(&["rb", "rp", "rt"]);
            }
            // Between the cells of another table: ends that one.
            "table" => {
                self.close_from(
                    self.find(&["table"], |e| matches!(e.name.as_str(), "caption" | "td" | "template" | "th")),
                );
            }
            _ if TABLE_PARTS.contains(&name) => {
                // Without a table these tags mean nothing.
                let Some(table) = self.find(&["table"], |e| e.name == "template") else { return false };
                let parents: &[&str] = match name {
                    "td" | "th" => &["tr", "tbody", "thead", "tfoot"],
                    "tr" => &["tbody", "thead", "tfoot"],
                    _ => &[],
                };
                let parent = self.find(parents, |e| e.name == "table").unwrap_or(table);
                self.0.truncate(parent + 1);
            }
            _ => {}
        }
        if BLOCKS.contains(&name) {
            self.close_from(self.find(&["p"], |e| e.scope || e.name == "button"));
        }
        if HEADINGS.contains(&name) {
            self.close_last(&HEADINGS);
        }
        !tag.empty()
    }

    /// A closing tag. `true` if it has closed an element with everything inside.
    fn close(&mut self, name: &str) -> bool {
        let at = match name {
            _ if FORMATTING.contains(&name) => return self.close_formatting(name),
            // What was opened in the form and not closed stays open.
            "form" => {
                if self.find(&["form"], |e| e.scope).is_some() {
                    self.close_last(&["dd", "dt", "li", "optgroup", "option", "p", "rb", "rp", "rt", "rtc"]);
                }
                if let Some(form) = self.find(&["form"], |e| e.scope) {
                    self.0.remove(form);
                }
                return false;
            }
            "li" => self.find(&["li"], |e| e.scope || matches!(e.name.as_str(), "ol" | "ul")),
            "p" => self.find(&["p"], |e| e.scope || e.name == "button"),
            _ if HEADINGS.contains(&name) => self.find(&HEADINGS, |e| e.scope),
            _ if TABLE_PARTS.contains(&name) => self.find(&[name], |e| matches!(e.name.as_str(), "table" | "template")),
            _ if BLOCKS.contains(&name) || SPECIAL.contains(&name) => self.find(&[name], |e| e.scope),
            _ => self.find(&[name], |e| e.special),
        };
        self.close_from(at)
    }

    fn close_formatting(&mut self, name: &str) -> bool {
        let Some(at) = self.find(&[name], |e| e.scope) else { return false };
        if self.0[at..].iter().any(|e| e.special) {
            self.0.remove(at);
            return false;
        }
        self.close_from(Some(at))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cut(html: &str, deepest: usize) -> String {
        limit(html.into(), deepest)
    }

    #[track_caller]
    fn stays(html: &str, deepest: usize) {
        assert_eq!(cut(html, deepest), html);
    }

    #[test]
    fn tags_below_the_limit_go_in_pairs() {
        assert_eq!(
            cut("<div>1<div a='>'>2<DIV>3<br><i>4</i></div>5</div>6</div>7", 2),
            "<div>1<div a='>'>23<br>45</div>6</div>7"
        );
        // Without closing tags; what comes after the outer element is not deep any more.
        assert_eq!(cut("<ul><li><div><b>x</ul><p><b>y</b></p>", 2), "<ul><li>x</ul><p><b>y</b></p>");
    }

    #[test]
    fn unclosed_tags_side_by_side_are_not_deep() {
        stays(&("<ul>".to_owned() + &"<li>a<p>b<p>c".repeat(100) + "</ul>"), 3);
        stays(&("<dl>".to_owned() + &"<dt>a<dd>b".repeat(100)), 2);
        stays(&("<table>".to_owned() + &"<tbody><tr><th>a<td><b>b</b>".repeat(100)), 5);
        stays(&"<h1>a<h2>b</h2><a name=x>".repeat(100), 2);
        stays(&"<select><option>a<option>b</select><ruby>a<rp>(<rt>b<rp>)</ruby>".repeat(100), 2);
        stays(&"<br><img src=a><hr><input></br></p><td>".repeat(100), 1);
        stays(&"<svg><path d=''/><g/></svg>".repeat(100), 2);
        stays(&"<form>a<br>".repeat(100), 1);
        stays(&"<form><p>a</form>".repeat(100), 2);
    }

    /// `<svg/>` is closed at once: what follows is HTML, not a picture.
    #[test]
    fn empty_pictures_have_nothing_inside() {
        for name in ["svg", "math"] {
            let rows = format!("<tr><td><{name} class=\"icon\"/><td>name");
            stays(&("<table>".to_owned() + &rows.repeat(300) + "</table>"), DEEPEST);
            stays(&format!("<div><{name}/>{}<a href=x>y</a></div>", "x<wbr>".repeat(600)), DEEPEST);
            // Also where tags are left out already.
            assert_eq!(cut(&format!("<p><b><{name}/>x</b></p>"), 1), format!("<p><{name}/>x</p>"));
        }
    }

    #[test]
    fn tables_inside_tables_are_deep() {
        assert_eq!(cut("<table><tr><td><table><tr><td>x</table>y</table>", 3), "<table><tr><td>xy</table>");
    }

    /// In a browser one more element stays open after each of these.
    #[test]
    fn closing_tags_that_close_nothing_do_not_make_room() {
        for piece in [
            "<b><div></b>",
            "<span><div></span>",
            "<div></span>",
            "<table><td></div>",
            "<svg><div/>",
            "<form><div></form>",
            "<svg><wbr>",
        ] {
            let html = cut(&piece.repeat(1000), 10);
            let opened = (html.matches('<').count()).saturating_sub(2 * html.matches("</").count());
            assert!(opened <= 20, "{piece}: {opened}");
        }
    }

    #[test]
    fn only_tags_count() {
        let text = "<!-- <div> --><!--><!---><!--!><div>--!><script>'<div>'</scripts></SCRIPT ><style><div></style><a title=it's>x</a>\
                    <a b='<div>' c=\"<div>\">x</a> 1 < 2 <!div><?div></ div><textarea><div></textarea>";
        stays(&text.repeat(3), 1);
        for unfinished in ["<", "</", "<!--", "<!", "<div", "<div a=\"", "<div a='>", "<div a=", "<script><div>", "é<é"]
        {
            stays(unfinished, 0);
        }
    }

    #[test]
    fn many_tags_are_fast() {
        let start = crate::clock::thread_time();
        for (open, close) in [("<div>", "</div>"), ("<b>", "</b>"), ("<table><td>", "</table>")] {
            let html = open.repeat(50_000) + "x" + &close.repeat(50_000);
            assert!(cut(&html, DEEPEST).len() < html.len() / 50);
        }
        for flat in ["<!--x-->", "<!--x--!>", "<br>", "<li>", "<title></title>", "<a b=''>"] {
            stays(&flat.repeat(50_000), DEEPEST);
        }
        let took = crate::clock::thread_time() - start;
        assert!(took.as_secs() < 10, "{took:?}");
    }
}
