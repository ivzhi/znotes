//! One tab: its mode, and the page in its panel.
//!
//! The way of a change: read the text → parse it on the worker → compare with `page`, the list of sections the web view
//! has now → send the differences in portions, each after the answer to the previous one. `page` changes only when the
//! web view has answered, so a new text can replace the one being shown at any moment.

use crate::allow::Includes;
use crate::diagram_wire::Language;
use crate::diff::{diff, portions, Splice};
use crate::dsl_blocks::Dsl;
use crate::html::Section;
use crate::modes::Mode;
use crate::strings::{self as s, Text};
use crate::sync::{Lines, Place, Side, SourceText, Sync};
use crate::toolbox::{Buttons, Toolbox};
use crate::view::{Strip, View};
use crate::views::Choices;
use crate::wysiwyg::Look;
use std::collections::VecDeque;
use std::fmt::Write;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};
use znotes_plugin::*;

/// One call to the web view.
const PORTION_SECTIONS: usize = 1000;
const PORTION_BYTES: usize = 512 * 1024;
/// After this time the rest of a huge document is not shown.
const LONGEST_SHOW: Duration = Duration::from_secs(30);

/// The time given to the web view is counted in parts, each started by the main thread. While znotes itself stands still
/// (macOS can hold its drawing for many seconds), the page cannot load or answer: all of that is one part at most.
pub const WATCH: Duration = Duration::from_secs(1);
/// After so many parts without an answer the web view is closed.
const HUNG: u32 = 10;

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

/// A call the web view has not answered yet.
pub struct Waiting {
    pub id: u64,
    /// The tab left the screen meanwhile: the time does not count.
    pub hidden: bool,
    /// How many times `WATCH` has passed.
    silent: u32,
}

impl Waiting {
    pub fn new(id: u64, hidden: bool) -> Waiting {
        Waiting { id, hidden, silent: 0 }
    }

    /// `WATCH` has passed, and the main thread has got to it. `true`: the page has been silent for too long.
    pub fn watch(&mut self, on_screen: bool) -> bool {
        self.silent = if on_screen && !self.hidden { self.silent + 1 } else { 0 };
        self.hidden = !on_screen;
        self.silent >= HUNG
    }
}

/// What the toolbar shows: the mode, whether the document is big, a message, the state of the buttons and the language
/// that is the first in the list of diagrams. `None`: there is no list.
type ToolbarNow = (Mode, bool, Option<String>, Option<Buttons>, Option<Language>);

/// The name `.dsl` belongs to many languages.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DslFile {
    /// The text has not been looked at, or the file has another name.
    Unasked,
    /// Not Structurizr: for the user the tab is one without the plugin.
    Foreign,
    /// Until the tab is closed, even if the text has an error at its start now.
    Structurizr,
}

pub struct Tab {
    pub doc: Doc,
    /// `None`: not known before the tab is active, looks like the source.
    pub mode: Option<Mode>,
    pub panel: Panel,
    /// Mode, whether the document is big, the message, and the toolbox if it is there.
    pub toolbar: Option<ToolbarNow>,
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

    /// The revision of the text parsed last.
    pub parsed: u64,
    /// The text that is being parsed. Its lines are not known yet.
    pub ahead: SourceText,
    next: Option<(Vec<Section>, SourceText)>,
    sections: Vec<Section>,
    queue: VecDeque<Vec<Splice>>,
    sent: Vec<Splice>,
    pub waiting: Option<Waiting>,
    /// Hash of every section of the page and its first line in `text`.
    page: Vec<(u64, u32)>,
    /// The page has sections of two texts: some lines are wrong until the last portion.
    mixed: bool,
    /// The first portion takes away sections that come back only with the next ones. The page is shorter until then, so its
    /// place has to be remembered.
    shrinks: bool,
    /// The text of the page.
    pub text: SourceText,
    pub sync: Sync,
    /// What the page shows at its top.
    pub place: Place,
    /// How many times the page has answered that it was patched.
    patches: u32,
    /// What the page said about its place, and whether the user scrolled it, before the answer that belongs to it.
    early: Option<(String, bool)>,
    /// Where to scroll a new page.
    restore: Option<Place>,
    /// Text the page has to show: selected, or the heading a link leads to.
    pub reveal: Option<Range16>,
    /// It has to be at the top, not just visible.
    pub reveal_at_top: bool,

    /// The reader allowed images from the web. Never saved: the next time the tab is opened it asks again.
    pub web_images: bool,
    /// The file is one of a diagram, in this language: its name says so.
    pub diagram: Option<Language>,
    /// What the text of a file `.dsl` is.
    pub dsl_file: DslFile,
    /// Blocks `dsl`, and when the text was typed in.
    pub dsl: Dsl,
    /// The mode was taken for granted before the name of the file was known.
    pub assumed: bool,
    /// What diagrams may include.
    pub includes: Includes,
    /// Which views of diagrams the user has chosen.
    pub views: Choices,
    /// The folder paths start from, as the page knows it.
    pub folder: Option<PathBuf>,
    /// Grows when images have to be read from the disk again.
    pub images: u64,
    /// The heading being looked for: number of the search, revision of the text, name.
    pub search: Option<(u64, u64, String)>,
    /// The formatted text of the WYSIWYG mode.
    pub look: Option<Look>,
    pub toolbox: Toolbox,
    /// The text in the WYSIWYG mode with its revision: more than one part of the plugin needs it after every change.
    source: Option<(u64, Arc<String>)>,
    /// A message for the page that is not loaded yet.
    pub note: Option<String>,
    /// A message above the text, when there is no page.
    pub note_above: Option<(u64, String)>,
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
            parsed: 0,
            ahead: SourceText::default(),
            next: None,
            sections: Vec::new(),
            queue: VecDeque::new(),
            sent: Vec::new(),
            waiting: None,
            page: Vec::new(),
            mixed: false,
            shrinks: false,
            text: SourceText::default(),
            sync: Sync::new(),
            place: Place::Top,
            patches: 0,
            early: None,
            restore: None,
            reveal: None,
            reveal_at_top: false,
            web_images: false,
            diagram: None,
            dsl_file: DslFile::Unasked,
            dsl: Dsl::default(),
            assumed: false,
            includes: Includes::default(),
            views: Choices::default(),
            folder: None,
            images: 0,
            search: None,
            look: None,
            toolbox: Toolbox::new(),
            source: None,
            note: None,
            note_above: None,
        }
    }

    /// The text of this revision, the current one.
    pub fn source(&mut self, rev: u64) -> Result<Arc<String>> {
        if let Some((_, text)) = self.source.as_ref().filter(|s| s.0 == rev) {
            return Ok(text.clone());
        }
        let text = Arc::new(self.doc.text_range(Range16::new(0, self.doc.info()?.length))?);
        self.source = Some((rev, text.clone()));
        Ok(text)
    }

    /// The WYSIWYG mode is over.
    pub fn forget_source(&mut self) {
        self.source = None;
        self.toolbox.shown = Buttons::UNKNOWN;
        self.toolbox.asked = None;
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
        self.includes.close_page();
        self.views.close_page();
        self.stop();
        self.waiting = None;
        self.patches = 0;
        self.early = None;
        self.page.clear();
        self.mixed = false;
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
    pub fn show(&mut self, sections: Vec<Section>, lines: Lines) -> Option<String> {
        let mut text = std::mem::take(&mut self.ahead);
        text.lines = lines;
        self.next = Some((sections, text));
        self.next_call()
    }

    /// The web view has answered, and this is its place. `true`: the user has scrolled it since.
    pub fn answered(&mut self, place: &str) -> bool {
        self.waiting = None;
        self.patches += 1;
        for splice in std::mem::take(&mut self.sent) {
            let new = self.sections[splice.insert].iter().map(|s| (s.hash, s.line));
            self.page.splice(splice.at..splice.at + splice.remove, new);
        }
        // Not earlier: until this answer the reader could scroll the whole page.
        if std::mem::take(&mut self.shrinks) && self.restore.is_none() {
            self.restore = Some(self.place);
        }
        if self.next.is_none() && self.queue.is_empty() {
            self.complete();
        }
        self.page_is_at(place, false);
        let Some((place, by_user)) = self.early.take() else { return false };
        self.page_is_at(&place, by_user);
        by_user
    }

    /// A message of the page about its place: `<patches> <place>`. `true`: the user has scrolled it.
    pub fn page_says(&mut self, message: &str, by_user: bool) -> bool {
        let Some((patches, place)) = message.split_once(' ') else { return false };
        if patches.parse().is_ok_and(|n: u32| n > self.patches) {
            // Its sections are not in `page` yet.
            let by_user = by_user || self.early.as_ref().is_some_and(|e| e.1);
            self.early = Some((place.into(), by_user));
            return false;
        }
        self.page_is_at(place, by_user);
        by_user
    }

    fn complete(&mut self) {
        if self.page.len() == self.sections.len() {
            // Sections that stayed may have moved.
            self.page.iter_mut().zip(&self.sections).for_each(|(p, s)| p.1 = s.line);
            self.mixed = false;
        }
    }

    /// JavaScript of the next portion; `None`: nothing to send now.
    pub fn next_call(&mut self) -> Option<String> {
        if !self.loaded || self.waiting.is_some() {
            return None;
        }
        if let Some((sections, text)) = self.next.take() {
            let hashes = |s: &[Section]| s.iter().map(|s| s.hash).collect::<Vec<_>>();
            let page: Vec<u64> = self.page.iter().map(|p| p.0).collect();
            let splices = diff(&page, &hashes(&sections));
            self.queue = portions(splices, PORTION_SECTIONS, PORTION_BYTES, |i| sections[i].html.len());
            self.sections = sections;
            let old = std::mem::replace(&mut self.text, text);
            self.page.iter_mut().for_each(|p| p.1 = old.line_in(&self.text, f64::from(p.1)) as u32);
            for place in [Some(&mut self.place), self.restore.as_mut()].into_iter().flatten() {
                if let Place::Line(line) = place {
                    *line = old.line_in(&self.text, *line);
                }
            }
            self.mixed = !self.page.is_empty();
            self.shrinks = self.mixed && self.queue.len() > 1;
            self.partial = self.cut;
        }
        if !self.queue.is_empty() && self.started.elapsed() > LONGEST_SHOW {
            self.queue.clear();
            self.partial = true;
        }
        let Some(portion) = self.queue.pop_front() else {
            self.complete();
            return None;
        };
        let js = patch(&portion, &self.sections);
        self.sent = portion;
        Some(js)
    }

    /// The plugin has nothing to do with this text.
    pub fn is_foreign(&self) -> bool {
        self.dsl_file == DslFile::Foreign
    }

    /// The user changed the text.
    pub fn edited(&mut self, rev: u64, range: Range16, length: u32) {
        for text in
            [Some(&mut self.text), Some(&mut self.ahead), self.next.as_mut().map(|n| &mut n.1)].into_iter().flatten()
        {
            text.edited(rev, range, length);
        }
        self.sync.edited(range, length);
        self.dsl.edited(range, length);
        if let Some(look) = &mut self.look {
            look.edited(rev, range, length);
        }
        self.reveal = None;
    }

    /// JavaScript that scrolls the page to its place: next to the source, or where it was before it was made again.
    /// `None`: nothing to do, or that part of the page is not there yet.
    pub fn place_call(&mut self, synced: bool) -> Option<String> {
        let follows = synced && self.sync.leader == Side::Source && (self.sync.owed || self.sync.at_end());
        let place = if follows { self.sync.source_place(&self.text)? } else { self.restore? };
        let to = self.on_page(place)?;
        self.restore = None;
        // Once more after the update that is on its way.
        self.sync.owed &= !follows || self.stale || self.busy();
        Some(format!("zn.go({to})"))
    }

    /// JavaScript that brings the selected text to the visible part of the page.
    pub fn reveal_call(&mut self) -> Option<String> {
        let r = self.reveal?;
        let [from, to] = [r.start, r.end().max(r.start + 1) - 1].map(|o| self.on_page(Place::Line(self.text.line(o))));
        let js = if self.reveal_at_top { format!("zn.go({})", from?) } else { format!("zn.show({}, {})", from?, to?) };
        self.reveal = None;
        Some(js)
    }

    /// A place as page.js takes it: section and line in it.
    fn on_page(&self, place: Place) -> Option<String> {
        let more = self.next.is_some() || !self.queue.is_empty();
        if !self.loaded || self.waiting.is_some() || self.page.is_empty() || (more && self.mixed) {
            return None;
        }
        match place {
            Place::Top => Some("'top'".into()),
            Place::End => (!more).then(|| "'end'".into()),
            Place::Line(line) => {
                let i = self.page.partition_point(|s| f64::from(s.1) <= line).saturating_sub(1);
                let whole = i + 1 < self.page.len() || !more;
                whole.then(|| format!("[{i}, {}]", (line - f64::from(self.page[i].1)).max(0.0)))
            }
        }
    }

    /// Where a line of a section starts in the text. `None`: the text has changed there.
    pub fn line_start(&self, section: usize, line: u32) -> Option<u32> {
        if self.mixed {
            return None;
        }
        self.text.exact(self.page.get(section)?.1.checked_add(line)?, 0)
    }

    /// Where page.js has the line of an offset, as it takes places.
    pub fn page_place(&self, offset: u32) -> Option<String> {
        self.on_page(Place::Line(self.text.line(offset))).filter(|p| p.starts_with('['))
    }

    /// Where in the text the character of a check box is: section of the page, line in it, place on the line. The start of
    /// the line and the character. `None`: the text has changed there.
    pub fn check_box(&self, section: usize, line: u32, unit: u32) -> Option<(u32, u32)> {
        if self.mixed {
            return None;
        }
        let line = self.page.get(section)?.1.checked_add(line)?;
        let (start, at) = (self.text.exact(line, 0)?, self.text.exact(line, unit)?);
        (at.checked_sub(start) == Some(unit)).then_some((start, at))
    }

    /// The page says what it has at its top: `top`, `end` or `<section> <line in it>`.
    fn page_is_at(&mut self, place: &str, by_user: bool) {
        if by_user {
            self.restore = None;
            self.reveal = None;
            self.sync.page_scrolled();
        }
        if self.restore.is_some() {
            return;
        }
        self.place = match place.split_once(' ') {
            None if place == "top" => Place::Top,
            None if place == "end" => Place::End,
            Some((section, line)) => {
                let first = section.parse().ok().and_then(|s: usize| self.page.get(s)).map_or(0, |s| s.1);
                Place::Line(f64::from(first) + line.parse().ok().filter(|l: &f64| l.is_finite()).unwrap_or(0.0))
            }
            None => return,
        };
    }

    pub fn strip(&self, text: impl Fn(&Text) -> String) -> Strip {
        let refresh = |t: &Text| Strip { text: text(t), refresh: true, stop: false };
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
    let mut js = String::from("return zn.patch([");
    for p in portion {
        let _ = write!(js, "[{},{},[", p.at, p.remove);
        for s in &sections[p.insert.clone()] {
            js.push('[');
            quote(&s.html, &mut js);
            let _ = write!(js, ",{}],", s.lines);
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
    fn a_page_is_hung_after_ten_seconds_on_the_screen() {
        let parts = |w: &mut Waiting| (1..100).find(|_| w.watch(true));
        assert_eq!(parts(&mut Waiting::new(1, false)), Some(10));
        // The part in which it came to the screen does not count.
        assert_eq!(parts(&mut Waiting::new(1, true)), Some(11));
        let mut w = Waiting::new(1, false);
        assert!((0..9).all(|_| !w.watch(true)));
        assert!((0..100).all(|_| !w.watch(false)), "not on the screen");
        assert_eq!(parts(&mut w), Some(11), "from the start");
    }

    #[test]
    fn a_patch_is_a_call() {
        let section = |h: &str| Section { html: h.into(), hash: 0, line: 0, lines: 3 };
        let js = patch(&[Splice { at: 1, remove: 2, insert: 0..2 }], &[section("a"), section("<b>")]);
        assert_eq!(js, "return zn.patch([[1,2,[[\"a\",3],[\"<b>\",3],]],])");
    }
}
