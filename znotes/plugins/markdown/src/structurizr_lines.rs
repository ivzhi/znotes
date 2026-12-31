//! From a text of Structurizr to words: lines that go on, blocks of text, quotes, `${names}`. The file is a part of the
//! program that draws and of the plugin, which looks for addresses in the text (structurizr_scan.rs): both read it alike.

use crate::structurizr_says::Says;
use crate::structurizr_text::is_remark;
use std::collections::HashMap;

/// What is wrong, without its line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Wrong {
    pub says: Says,
    pub values: Vec<String>,
}

pub type Result<T> = std::result::Result<T, Wrong>;

pub fn wrong<T>(says: Says, values: &[&str]) -> Result<T> {
    Err(Wrong { says, values: values.iter().map(|v| v.to_string()).collect() })
}

/// After `workspace`, in just these letters.
pub const EXTENDS_WORD: &str = "extends";

/// Of what `!include` and `extends` name, in bytes: macOS opens no longer paths, and addresses are shorter.
pub const LONGEST_PATH: usize = 1024;
/// How deep files may include and extend each other.
pub const DEEPEST_INCLUDE: usize = 16;

/// Of a value and of a word with values in it, in bytes.
const LONGEST_VALUE: usize = 64 << 10;
/// All values that are put into a text.
const MOST_VALUES: usize = 4 << 20;

/// A line, together with those it goes on in.
#[derive(Debug, PartialEq)]
pub struct Line {
    /// Where it starts, from 1.
    pub number: u32,
    pub text: String,
    /// What stands between `"""` and `"""` after it.
    pub block: Option<String>,
}

/// The number is that of a block of text without an end.
pub fn lines(text: &str) -> std::result::Result<Vec<Line>, u32> {
    const MARK: &str = "\"\"\"";
    let mut out = Vec::new();
    let mut line = Line { number: 0, text: String::new(), block: None };
    // The first line of a block says how far all of them are moved.
    let mut block: Option<Vec<&str>> = None;
    let mut goes_on = false;
    for (n, its) in text.trim_start_matches('\u{feff}').split('\n').enumerate() {
        let its = its.strip_suffix('\r').unwrap_or(its);
        if let Some(body) = &mut block {
            if !its.ends_with(MARK) {
                body.push(its);
                continue;
            }
            let edge = body.first().map_or(0, |l| l.len() - l.trim_start().len());
            let moved: Vec<&str> = body.iter().map(|l| l.get(edge..).unwrap_or("")).collect();
            line.block = Some(moved.join("\n"));
            block = None;
            out.push(std::mem::replace(&mut line, Line { number: 0, text: String::new(), block: None }));
            continue;
        }
        if !goes_on {
            line = Line { number: n as u32 + 1, text: String::new(), block: None };
        }
        let more = if goes_on { its.trim_start() } else { its };
        goes_on = false;
        if is_remark(its) {
            line.text.push_str(more);
        } else if let Some(start) = more.strip_suffix('\\') {
            line.text.push_str(start);
            goes_on = true;
            continue;
        } else if let Some(start) = more.strip_suffix(MARK) {
            line.text.push_str(start);
            block = Some(Vec::new());
            continue;
        } else {
            line.text.push_str(more);
        }
        out.push(std::mem::replace(&mut line, Line { number: 0, text: String::new(), block: None }));
    }
    if block.is_some() {
        return Err(line.number);
    }
    if goes_on {
        out.push(line);
    }
    Ok(out)
}

/// Words of a line. One in quotes may have spaces in it, `\"` and `\n`.
pub fn words(line: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut word = String::new();
    let (mut is_open, mut is_quoted) = (false, false);
    let mut rest = line.trim().chars().peekable();
    while let Some(c) = rest.next() {
        if !is_open {
            is_quoted = c == '"';
            is_open = is_quoted || !c.is_whitespace();
            if !is_open || is_quoted {
                continue;
            }
        }
        match c {
            '\\' if rest.peek() == Some(&'"') => {
                word.push('"');
                rest.next();
            }
            '\\' if rest.peek() == Some(&'n') => {
                word.push('\n');
                rest.next();
            }
            _ if (is_quoted && c == '"') || (!is_quoted && c.is_whitespace()) => {
                out.push(std::mem::take(&mut word));
                is_open = false;
            }
            _ => word.push(c),
        }
    }
    if is_open {
        out.push(word);
    }
    out
}

/// A workspace that Structurizr has written itself: znotes extends only texts of the language.
pub fn is_json_name(path: &str) -> bool {
    path.len() >= 5 && path.as_bytes()[path.len() - 5..].eq_ignore_ascii_case(b".json")
}

fn is_of_name(c: char) -> bool {
    c.is_ascii_alphanumeric() || "-_.".contains(c)
}

/// `!const` and `!var`. Nothing else has a value: variables of the environment are not looked at.
#[derive(Default)]
pub struct Values {
    /// The second: may it change?
    known: HashMap<String, (String, bool)>,
    /// Those that may change.
    vars: Vec<String>,
    /// How many bytes they have been put into words.
    put: usize,
}

impl Values {
    pub fn set(&mut self, name: &str, value: String, may_change: bool) -> Result<()> {
        if name.is_empty() || !name.chars().all(is_of_name) {
            return wrong(Says::WrongName, &[name]);
        }
        if value.len() > LONGEST_VALUE {
            return wrong(Says::TooLongValues, &[]);
        }
        if self.known.get(name).is_some_and(|old| !(may_change && old.1)) {
            return wrong(Says::Exists, &[name]);
        }
        if self.known.insert(name.into(), (value, may_change)).is_none() && may_change {
            self.vars.push(name.into());
        }
        Ok(())
    }

    /// As if nothing had been given. What has been put into words still counts.
    pub fn clear(&mut self) {
        self.known.clear();
        self.vars.clear();
    }

    /// Nobody knows any more what it is.
    pub fn forget(&mut self, name: &str) {
        self.known.remove(name);
    }

    /// The same for all that may change.
    pub fn forget_vars(&mut self) {
        for name in self.vars.drain(..) {
            self.known.remove(&name);
        }
    }

    /// Has every name in the word a value?
    pub fn has_all(&self, word: &str) -> bool {
        word.match_indices("${").all(|(at, _)| name(&word[at..]).is_none_or(|(name, _)| self.known.contains_key(name)))
    }

    /// The word with values in the place of their names. A name in a value stays: it has been replaced where the value was
    /// given. So does a name that nobody has declared.
    pub fn put(&mut self, word: String) -> Result<String> {
        if !word.contains("${") {
            return Ok(word);
        }
        // The length is known before anything is put together.
        let length = parts(&word, &self.known).try_fold(0, |sum: usize, p| sum.checked_add(p.len()));
        let length = length.filter(|l| *l <= LONGEST_VALUE.max(word.len()) && self.put + l <= MOST_VALUES);
        let Some(length) = length else { return wrong(Says::TooLongValues, &[]) };
        self.put += length;
        let mut out = String::with_capacity(length);
        parts(&word, &self.known).for_each(|p| out.push_str(p));
        Ok(out)
    }
}

/// The name in `${name}` at the start of a text, and what comes after it.
fn name(text: &str) -> Option<(&str, &str)> {
    let start = text.strip_prefix("${")?;
    let end = start.find(|c| !is_of_name(c)).unwrap_or(start.len());
    Some((&start[..end], start[end..].strip_prefix('}')?)).filter(|(name, _)| !name.is_empty())
}

fn parts<'a>(word: &'a str, known: &'a HashMap<String, (String, bool)>) -> impl Iterator<Item = &'a str> {
    let mut rest = word;
    std::iter::from_fn(move || {
        if rest.is_empty() {
            return None;
        }
        if let Some((value, after)) = name(rest).and_then(|(name, after)| Some((&known.get(name)?.0, after))) {
            rest = after;
            return Some(value.as_str());
        }
        // Up to the next name, at least one character.
        let first = rest.chars().next().map_or(1, char::len_utf8);
        let end = rest[first..].find("${").map_or(rest.len(), |i| i + first);
        let part;
        (part, rest) = rest.split_at(end);
        Some(part)
    })
}
