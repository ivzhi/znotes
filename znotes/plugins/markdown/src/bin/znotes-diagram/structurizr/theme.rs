//! A theme of Structurizr: JSON with styles of elements and of relationships. Only they are taken. The names of icons in
//! it are only names: what they mean the plugin decides (styling.rs).
//!
//! Anybody may have written it, so it is read once from the start to the end, without recursion, and nothing of it is kept
//! but what a style has.

use super::styles::{self, Look, Scheme};
use crate::diagram_wire::MOST_ICON_NAMES;
use std::collections::HashSet;

/// Levels of `{ }` and `[ ]`.
const DEEPEST: usize = 64;

#[derive(Debug, Default, PartialEq)]
pub struct Style {
    pub of_relations: bool,
    pub tag: String,
    pub scheme: Scheme,
    pub look: Look,
    pub icon: Option<String>,
}

#[derive(Clone, Copy, PartialEq)]
enum Expected {
    /// A value, or the end of a list that is empty.
    First,
    Value,
    /// A name of a field, or the end of an object that is empty.
    FirstName,
    Name,
    /// `,` or the end.
    Next,
}

/// Where a value stands, if it matters: in the lists of styles, and in a style.
#[derive(Clone, Copy, PartialEq)]
enum Level {
    Top,
    /// Of relationships?
    List(bool),
    Style,
    Other,
}

struct Open {
    is_object: bool,
    level: Level,
    /// Of the field that is being read.
    name: String,
}

/// Instead of the name of an icon after the first `MOST_ICON_NAMES`: nobody asks for those. A theme has no such name.
pub const ONE_TOO_MANY: &str = "";

/// `None`: it is no JSON, or not an object.
pub fn read(text: &str) -> Option<Vec<Style>> {
    let mut from = Reader { text: text.trim_start_matches('\u{feff}'), at: 0 };
    let mut out = Vec::new();
    let mut style = Style::default();
    let mut names = HashSet::new();
    let mut open: Vec<Open> = Vec::new();
    let mut expected = Expected::Value;
    loop {
        let sign = from.sign()?;
        let is_end = matches!(expected, Expected::First | Expected::FirstName | Expected::Next)
            && open.last().is_some_and(|o| sign == if o.is_object { b'}' } else { b']' });
        if is_end {
            from.at += 1;
            if open.pop()?.level == Level::Style {
                if let Some(icon) = style.icon.as_mut().filter(|i| !names.contains(*i)) {
                    if names.len() < MOST_ICON_NAMES {
                        names.insert(icon.clone());
                    } else {
                        *icon = ONE_TOO_MANY.into();
                    }
                }
                out.push(std::mem::take(&mut style));
            }
            if open.is_empty() {
                return from.is_empty().then_some(out);
            }
            expected = Expected::Next;
            continue;
        }
        match expected {
            Expected::Next => {
                from.take(b',')?;
                expected = if open.last()?.is_object { Expected::Name } else { Expected::Value };
            }
            Expected::Name | Expected::FirstName => {
                open.last_mut()?.name = from.string()?;
                from.sign()?;
                from.take(b':')?;
                expected = Expected::Value;
            }
            Expected::Value | Expected::First if sign == b'{' || sign == b'[' => {
                let is_object = sign == b'{';
                let level = match (open.last(), is_object) {
                    (None, true) => Level::Top,
                    // Nothing else is a theme.
                    (None, false) => return None,
                    (Some(Open { level: Level::Top, name, .. }), false) if name == "elements" => Level::List(false),
                    (Some(Open { level: Level::Top, name, .. }), false) if name == "relationships" => Level::List(true),
                    (Some(Open { level: Level::List(of_relations), .. }), true) => {
                        style = Style { of_relations: *of_relations, ..Style::default() };
                        Level::Style
                    }
                    _ => Level::Other,
                };
                if open.len() >= DEEPEST {
                    return None;
                }
                from.at += 1;
                open.push(Open { is_object, level, name: String::new() });
                expected = if is_object { Expected::FirstName } else { Expected::First };
            }
            Expected::Value | Expected::First => {
                let value = if sign == b'"' { from.string()? } else { from.word()?.to_string() };
                match open.last()? {
                    Open { level: Level::Style, name, .. } if value != "null" => style.set(name, value),
                    _ => {}
                }
                expected = Expected::Next;
            }
        }
    }
}

impl Style {
    /// What znotes does not know, and values that are none, are left out.
    fn set(&mut self, name: &str, value: String) {
        let (of_relations, look) = (self.of_relations, &mut self.look);
        let flag = || match &*value.to_ascii_lowercase() {
            "true" => Some(true),
            "false" => Some(false),
            _ => None,
        };
        let low = name.to_ascii_lowercase();
        if let Some((field, least, most)) = styles::numbered(look, of_relations, &low) {
            *field = styles::number(&value, least, most).0.or(*field);
            return;
        }
        match (of_relations, &*low) {
            (_, "tag") => self.tag = value.trim().into(),
            (_, "colorscheme") => {
                self.scheme = match &*value.to_ascii_lowercase() {
                    "light" => Scheme::Light,
                    "dark" => Scheme::Dark,
                    _ => Scheme::Any,
                }
            }
            (_, "color" | "colour") => look.color = styles::color(&value),
            (true, "style") | (false, "border") => look.dash = styles::dash(&value),
            // `style` says more, and it may have come before.
            (true, "dashed") => look.dash = look.dash.or(flag().map(styles::dashed)),
            (false, "background") => look.background = styles::color(&value),
            (false, "stroke") => look.stroke = styles::color(&value),
            (false, "shape") => look.shape = styles::shape(&value),
            (false, "iconposition") => look.side = styles::side(&value),
            (false, "metadata") => look.metadata = flag(),
            (false, "description") => look.description = flag(),
            (false, "icon") => self.icon = Some(value).filter(|v| !v.is_empty()),
            _ => {}
        }
    }
}

struct Reader<'a> {
    text: &'a str,
    at: usize,
}

impl<'a> Reader<'a> {
    fn skip(&mut self) {
        let rest = &self.text.as_bytes()[self.at..];
        self.at += rest.iter().take_while(|b| matches!(b, b' ' | b'\t' | b'\n' | b'\r')).count();
    }

    /// The next byte that means something.
    fn sign(&mut self) -> Option<u8> {
        self.skip();
        self.text.as_bytes().get(self.at).copied()
    }

    fn is_empty(&mut self) -> bool {
        self.sign().is_none()
    }

    fn take(&mut self, sign: u8) -> Option<()> {
        let is_there = self.text.as_bytes().get(self.at) == Some(&sign);
        self.at += usize::from(is_there);
        is_there.then_some(())
    }

    /// A number, `true`, `false` or `null`.
    fn word(&mut self) -> Option<&'a str> {
        let rest = &self.text[self.at..];
        let good = |b: &u8| b.is_ascii_alphanumeric() || b"+-.".contains(b);
        let word = &rest[..rest.bytes().take_while(|b| good(b)).count()];
        let is_number = word.starts_with(|c: char| c == '-' || c.is_ascii_digit()) && word.parse::<f64>().is_ok();
        self.at += word.len();
        (is_number || ["true", "false", "null"].contains(&word)).then_some(word)
    }

    fn string(&mut self) -> Option<String> {
        self.take(b'"')?;
        let mut out = String::new();
        loop {
            let rest = &self.text[self.at..];
            let plain = rest.bytes().position(|b| b == b'"' || b == b'\\' || b < b' ')?;
            out.push_str(&rest[..plain]);
            self.at += plain + 1;
            match rest.as_bytes()[plain] {
                b'"' => return Some(out),
                b'\\' => out.push(self.escaped()?),
                _ => return None,
            }
        }
    }

    /// After `\`.
    fn escaped(&mut self) -> Option<char> {
        let sign = *self.text.as_bytes().get(self.at)?;
        self.at += 1;
        Some(match sign {
            b'"' | b'\\' | b'/' => sign.into(),
            b'b' => '\u{8}',
            b'f' => '\u{c}',
            b'n' => '\n',
            b'r' => '\r',
            b't' => '\t',
            b'u' => {
                let first = self.unit()?;
                let is_pair = (0xd800..0xdc00).contains(&first) && self.text[self.at..].starts_with("\\u");
                if is_pair {
                    let start = self.at;
                    self.at += 2;
                    let second = self.unit()?;
                    if (0xdc00..0xe000).contains(&second) {
                        return char::from_u32(0x10000 + ((first - 0xd800) << 10) + (second - 0xdc00));
                    }
                    self.at = start;
                }
                char::from_u32(first).unwrap_or(char::REPLACEMENT_CHARACTER)
            }
            _ => return None,
        })
    }

    fn unit(&mut self) -> Option<u32> {
        let digits = self.text.get(self.at..self.at + 4).filter(|d| d.bytes().all(|b| b.is_ascii_hexdigit()))?;
        self.at += 4;
        u32::from_str_radix(digits, 16).ok()
    }
}
