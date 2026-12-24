//! One tab: its mode, and the page in its panel.
//!
//! The way of a change: read the text → parse it on the worker → compare with `page`, the list of sections the web view
//! has now → send the differences in portions, each after the answer to the previous one. `page` changes only when the
//! web view has answered, so a new text can replace the one being shown at any moment.

use crate::diff::{diff, portions, Splice};
use crate::html::Section;
use crate::modes::Mode;
use crate::strings::{self as s, Text};
use crate::view::{Strip, View};
use std::collections::VecDeque;
use std::fmt::Write;
use std::time::{Duration, Instant};
use znotes_plugin::*;

/// One call to the web view.
const PORTION_SECTIONS: usize = 1000;
const PORTION_BYTES: usize = 512 * 1024;
/// After this time the rest of a huge document is not shown.
const LONGEST_SHOW: Duration = Duration::from_secs(30);

/// Why there is no page.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Fail {
    Crashed,
    Hung,
    /// The parser panicked. The next change of the text tries again.
    Parser,
}

/// The text being read.
pub struct Reading {
    pub rev: u64,
    pub total: u32,
    pub at: u32,
    pub text: String,
}

/// A source line and how far below the top edge of the panel it starts.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Place {
    pub line: u32,
    pub top: f64,
}

/// A call the web view has not answered yet.
pub struct Waiting {
    pub id: u64,
    /// The tab left the screen meanwhile: the time does not count.
    pub hidden: bool,
}

pub struct Tab {
    pub doc: Doc,
    /// `None`: not known before the tab is active, looks like the source.
    pub mode: Option<Mode>,
    pub panel: Panel,
    pub toolbar: Option<(Mode, bool)>,
    pub big: bool,
    pub on_screen: bool,
    /// Grows with every showing: the page shown longest ago goes first.
    pub shown: u64,

    pub view: Option<View>,
    /// Messages of older web views are not for this one.
    pub generation: u64,
    pub loaded: bool,
    pub fail: Option<Fail>,
    /// The page is older than the text.
    pub stale: bool,

    /// Text being read or parsed; 0: none.
    pub job: u64,
    pub again: bool,
    pub reading: Option<Reading>,
    pub started: Instant,
    /// Only a part of the text was read.
    pub cut: bool,
    pub partial: bool,

    next: Option<Vec<Section>>,
    sections: Vec<Section>,
    queue: VecDeque<Vec<Splice>>,
    sent: Vec<Splice>,
    pub waiting: Option<Waiting>,
    /// Hash and first line of every section of the page.
    page: Vec<(u64, u32)>,
    pub place: Place,
    /// Where to scroll a new page.
    restore: Option<Place>,
}

impl Tab {
    pub fn new(doc: Doc, panel: Panel) -> Tab {
        Tab {
            doc,
            mode: None,
            panel,
            toolbar: None,
            big: false,
            on_screen: false,
            shown: 0,
            view: None,
            generation: 0,
            loaded: false,
            fail: None,
            stale: true,
            job: 0,
            again: false,
            reading: None,
            started: Instant::now(),
            cut: false,
            partial: false,
            next: None,
            sections: Vec::new(),
            queue: VecDeque::new(),
            sent: Vec::new(),
            waiting: None,
            page: Vec::new(),
            place: Place { line: 0, top: 0.0 },
            restore: None,
        }
    }

    pub fn sections(&self) -> usize {
        self.page.len()
    }

    pub fn busy(&self) -> bool {
        self.job != 0 || self.waiting.is_some() || self.next.is_some() || !self.queue.is_empty()
    }

    /// Drops the web view and everything about its page.
    pub fn close_page(&mut self) {
        if let Some(v) = &mut self.view {
            v.close_page();
        }
        self.generation += 1;
        self.loaded = false;
        self.stop();
        self.waiting = None;
        self.page.clear();
        self.partial = false;
        self.restore = Some(self.place);
        self.stale = true;
    }

    /// Forgets what is not on the page yet.
    pub fn stop(&mut self) {
        self.partial = self.busy();
        self.stale |= self.job != 0;
        self.job = 0;
        self.again = false;
        self.reading = None;
        self.next = None;
        self.queue.clear();
    }

    /// The parsed text. It replaces the one being shown.
    pub fn show(&mut self, sections: Vec<Section>) -> Option<String> {
        self.next = Some(sections);
        self.next_call()
    }

    /// The web view has answered.
    pub fn answered(&mut self) {
        self.waiting = None;
        for splice in std::mem::take(&mut self.sent) {
            let new = self.sections[splice.insert].iter().map(|s| (s.hash, s.line));
            self.page.splice(splice.at..splice.at + splice.remove, new);
        }
    }

    /// JavaScript of the next portion; `None`: nothing to send now.
    pub fn next_call(&mut self) -> Option<String> {
        if !self.loaded || self.waiting.is_some() {
            return None;
        }
        if let Some(sections) = self.next.take() {
            let hashes = |s: &[Section]| s.iter().map(|s| s.hash).collect::<Vec<_>>();
            let page: Vec<u64> = self.page.iter().map(|p| p.0).collect();
            let splices = diff(&page, &hashes(&sections));
            self.queue = portions(splices, PORTION_SECTIONS, PORTION_BYTES, |i| sections[i].html.len());
            self.sections = sections;
            self.partial = self.cut;
        }
        if !self.queue.is_empty() && self.started.elapsed() > LONGEST_SHOW {
            self.queue.clear();
            self.partial = true;
        }
        let Some(portion) = self.queue.pop_front() else {
            if self.page.len() == self.sections.len() {
                // Sections that stayed may have moved.
                self.page.iter_mut().zip(&self.sections).for_each(|(p, s)| p.1 = s.line);
            }
            return None;
        };
        let js = patch(&portion, &self.sections);
        self.sent = portion;
        Some(js)
    }

    /// JavaScript that scrolls a new page to its old place, as soon as that place is there.
    pub fn restore_call(&mut self) -> Option<String> {
        let p = self.restore?;
        let i = self.page.partition_point(|s| s.1 <= p.line).checked_sub(1)?;
        if i + 1 == self.page.len() && !self.queue.is_empty() {
            return None;
        }
        self.restore = None;
        Some(format!("zn.go({i}, {}, {})", p.line - self.page[i].1, p.top))
    }

    /// `scroll <section> <line in it> <top>` from the page.
    pub fn scrolled(&mut self, message: &str) {
        let mut parts = message.split(' ').map(|p| p.parse::<f64>().unwrap_or(0.0));
        let mut next = || parts.next().filter(|n| n.is_finite()).unwrap_or(0.0);
        let (section, line, top) = (next() as usize, next() as u32, next());
        if self.restore.is_none() {
            let first = self.page.get(section).map_or(0, |s| s.1);
            self.place = Place { line: first.saturating_add(line), top };
        }
    }

    pub fn strip(&self, text: impl Fn(&Text) -> &'static str) -> Strip {
        let refresh = |t: &Text| Strip { text: text(t).into(), refresh: true, stop: false };
        if let Some(f) = self.fail {
            return refresh(match f {
                Fail::Crashed => &s::CRASHED,
                Fail::Hung => &s::HUNG,
                Fail::Parser => &s::FAILED,
            });
        }
        if self.busy() && (self.big || self.started.elapsed() > Duration::from_secs(1)) {
            let done = self.sent.last().filter(|_| self.waiting.is_some()).map_or(0, |s| s.insert.end);
            let percent = done * 100 / self.sections.len().max(1);
            return Strip { text: format!("{} {percent} %", text(&s::WORKING)), refresh: false, stop: true };
        }
        match (self.partial, self.big) {
            (true, _) => refresh(&s::PARTIAL),
            (_, true) => refresh(&s::BIG),
            _ => Strip::default(),
        }
    }
}

fn patch(portion: &[Splice], sections: &[Section]) -> String {
    let mut js = String::from("zn.patch([");
    for p in portion {
        let _ = write!(js, "[{},{},[", p.at, p.remove);
        for s in &sections[p.insert.clone()] {
            quote(&s.html, &mut js);
            js.push(',');
        }
        js.push_str("]],");
    }
    js.push_str("])");
    js
}

/// A string literal of JavaScript (and JSON).
pub fn quote(s: &str, out: &mut String) {
    out.push('"');
    let mut from = 0;
    for (i, c) in s.bytes().enumerate() {
        if c >= 0x20 && c != b'"' && c != b'\\' {
            continue;
        }
        out.push_str(&s[from..i]);
        let _ = write!(out, "\\u{c:04x}");
        from = i + 1;
    }
    out.push_str(&s[from..]);
    out.push('"');
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quoting() {
        let mut s = String::new();
        quote("a\"b\\c\n\u{1}ё😀\u{2028}", &mut s);
        assert_eq!(s, "\"a\\u0022b\\u005cc\\u000a\\u0001ё😀\u{2028}\"");
    }

    #[test]
    fn a_patch_is_a_call() {
        let section = |h: &str| Section { html: h.into(), hash: 0, line: 0 };
        let js = patch(&[Splice { at: 1, remove: 2, insert: 0..2 }], &[section("a"), section("<b>")]);
        assert_eq!(js, "zn.patch([[1,2,[\"a\",\"<b>\",]],])");
    }
}
