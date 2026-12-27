//! Which place of the page belongs to which place of the source, and which side leads.
//!
//! Places are source lines with a fraction, as they were in the text the page was made from. page.js turns them into
//! points of the page, `SourceText` into offsets of the text as it is now.

use znotes_plugin::Range16;

/// A place at the upper edge. The ends are special: the sides have different heights, and both must reach them.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Place {
    Top,
    Line(f64),
    End,
}

/// Where lines start, in UTF-16 units. Line breaks are those of the parser: `\n`, `\r\n` and `\r`.
#[derive(Debug, Default, PartialEq)]
pub struct Lines {
    starts: Vec<u32>,
    length: u32,
}

impl Lines {
    pub fn new(text: &str) -> Lines {
        let (mut starts, mut at) = (vec![0], 0);
        let mut chars = text.chars().peekable();
        while let Some(c) = chars.next() {
            at += c.len_utf16() as u32;
            if c == '\n' || (c == '\r' && chars.peek() != Some(&'\n')) {
                starts.push(at);
            }
        }
        Lines { starts, length: at }
    }

    /// The fraction is the part of the line before `offset`: a long line takes many lines of the screen.
    fn line(&self, offset: u32) -> f64 {
        let offset = offset.min(self.length);
        let Some(i) = self.index(offset) else { return 0.0 };
        let (start, end) = self.bounds(i);
        i as f64 + if end > start { f64::from(offset - start) / f64::from(end - start) } else { 0.0 }
    }

    fn index(&self, offset: u32) -> Option<usize> {
        self.starts.partition_point(|s| *s <= offset).checked_sub(1)
    }

    fn offset(&self, line: f64) -> u32 {
        let i = line.max(0.0) as usize;
        if i >= self.starts.len() {
            return self.length;
        }
        let (start, end) = self.bounds(i);
        start + (f64::from(end - start) * line.max(0.0).fract()) as u32
    }

    fn bounds(&self, i: usize) -> (u32, u32) {
        (self.starts[i], self.starts.get(i + 1).copied().unwrap_or(self.length))
    }
}

/// One replacement: start and end in the parsed text, and in the text as it is now.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Change {
    old: (u32, u32),
    now: (u32, u32),
    /// Some edit in it put more or less units than it took: places inside are a guess.
    shifted: bool,
}

/// More separate changes than this become one. The page of a tab that is not on the screen is not updated.
const MOST_CHANGES: usize = 64;

/// Lines of the text that was parsed, and what has been changed since. Places outside of the changes are exact.
#[derive(Debug, Default)]
pub struct SourceText {
    pub lines: Lines,
    /// Changes up to this revision are in `lines`.
    pub rev: u64,
    /// In the order of the text. They do not touch each other.
    changes: Vec<Change>,
}

impl SourceText {
    pub fn at(rev: u64) -> SourceText {
        SourceText { rev, ..SourceText::default() }
    }

    /// `range` of the text got replaced by `length` units.
    pub fn edited(&mut self, rev: u64, range: Range16, length: u32) {
        if rev <= self.rev {
            return; // the event was still on its way when the text was read
        }
        // The changes it touches become one with it.
        let from = self.changes.partition_point(|c| c.now.1 < range.start);
        let to = self.changes.partition_point(|c| c.now.0 <= range.end());
        let touched = &self.changes[from..to];
        let start = touched.first().map_or(range.start, |c| c.now.0.min(range.start));
        let end = touched.last().map_or(range.end(), |c| c.now.1.max(range.end()));
        // The text between two changes has moved as a whole.
        let parsed = |offset: u32, before: usize| match self.changes[..before].last() {
            Some(c) => offset - c.now.1 + c.old.1,
            None => offset,
        };
        let change = Change {
            old: (parsed(start, from), parsed(end, to)),
            now: (start, end - range.len + length),
            shifted: range.len != length || touched.iter().any(|c| c.shifted),
        };
        for c in &mut self.changes[to..] {
            c.now = (c.now.0 - range.len + length, c.now.1 - range.len + length);
        }
        self.changes.splice(from..to, [change]);
        if self.changes.len() > MOST_CHANGES {
            let (first, last) = (self.changes[0], self.changes[MOST_CHANGES]);
            let all = Change { old: (first.old.0, last.old.1), now: (first.now.0, last.now.1), shifted: true };
            self.changes = vec![all];
        }
    }

    /// Offset in the parsed text. Where something was deleted: the end of it.
    fn parsed(&self, offset: u32) -> u32 {
        match self.changes[..self.changes.partition_point(|c| c.now.0 <= offset)].last() {
            Some(c) if offset >= c.now.1 => offset - c.now.1 + c.old.1,
            Some(c) => (offset - c.now.0 + c.old.0).min(c.old.1),
            None => offset,
        }
    }

    pub fn line(&self, offset: u32) -> f64 {
        self.lines.line(self.parsed(offset))
    }

    /// The last change that starts at this offset of the parsed text or before it.
    fn change_at(&self, offset: u32) -> Option<&Change> {
        self.changes[..self.changes.partition_point(|c| c.old.0 <= offset)].last()
    }

    /// Offset of the `unit`-th unit of a parsed line in the text as it is now. `None`: changed since, or no such place.
    pub fn exact(&self, line: u32, unit: u32) -> Option<u32> {
        let start = *self.lines.starts.get(line as usize)?;
        let offset = start.checked_add(unit).filter(|o| *o < self.lines.length)?;
        match self.change_at(offset) {
            // An insertion right before it moves it.
            Some(c) if offset >= c.old.1 => Some(offset - c.old.1 + c.now.1),
            Some(c) => (!c.shifted).then(|| offset - c.old.0 + c.now.0),
            None => Some(offset),
        }
    }

    /// The same place in a newer text: a line of this one as a line of `new`. Both know all changes up to now.
    pub fn line_in(&self, new: &SourceText, line: f64) -> f64 {
        let start = self.lines.offset(line.floor());
        let now = match self.change_at(start) {
            // An insertion right before it moves it.
            Some(c) if start >= c.old.1 => start - c.old.1 + c.now.1,
            Some(c) => {
                // "Replace All" is one change from the first match to the last one. With as many lines as before they
                // are taken for the same lines: what exactly has changed in them is not known.
                let old = [c.old.0, c.old.1].map(|o| self.lines.index(o).unwrap_or(0));
                let now = [c.now.0, c.now.1].map(|o| new.lines.index(new.parsed(o)).unwrap_or(0));
                if old[1] - old[0] == now[1].saturating_sub(now[0]) {
                    return line - old[0] as f64 + now[0] as f64;
                }
                self.offset(line.floor())
            }
            None => start,
        };
        new.line(now).floor() + line.fract()
    }

    pub fn offset(&self, line: f64) -> u32 {
        let offset = self.lines.offset(line);
        match self.changes[..self.changes.partition_point(|c| c.old.0 < offset)].last() {
            Some(c) if offset >= c.old.1 => offset - c.old.1 + c.now.1,
            Some(c) => (offset - c.old.0 + c.now.0).min(c.now.1),
            None => offset,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Side {
    Source,
    Page,
}

/// The visible part of the source: offset of its first line, and whether it reaches the end of the text.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Seen {
    pub start: u32,
    pub end: bool,
}

impl Seen {
    pub fn new(visible: Range16, length: u32) -> Seen {
        Seen { start: visible.start, end: visible.end() >= length }
    }
}

/// Where the text stands in its view: scroll position, and what breaks its lines (size of the view, size of the font).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Stand {
    pub y: f64,
    pub layout: (f64, f64, f64),
}

/// What has to move.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Step {
    /// The page to the source.
    Page,
    /// The source to the page.
    Source,
    /// The source to the line it had at the top.
    Back(u32),
}

/// Corrections of the source in a row. The editor may insist on its own.
const MOST_REPAIRS: u32 = 4;

/// The side the user scrolled last leads, the other one follows it.
#[derive(Debug)]
pub struct Sync {
    pub leader: Side,
    /// The page has not followed the source yet.
    pub owed: bool,
    seen: Option<Seen>,
    /// When `seen` was noted.
    stand: Stand,
    repairs: u32,
}

impl Sync {
    pub fn new() -> Sync {
        Sync { leader: Side::Source, owed: true, seen: None, stand: Stand::default(), repairs: 0 }
    }

    /// Something happened to the visible part of the source.
    pub fn source_is_at(&mut self, seen: Seen, stand: Stand) -> Option<Step> {
        if self.seen == Some(seen) {
            self.stand.layout = stand.layout;
            // `y` stays as it was when this line came to the top: slow scrolling adds up.
            return None; // moved by the plugin, or did not move at all
        }
        let old = self.seen.replace(seen);
        let before = std::mem::replace(&mut self.stand, stand);
        // Until the text above is laid out, its height is an estimate. When TextKit corrects it (after a change of the
        // width, a big edit, in a tab shown again), other lines come to the same scroll position.
        let slipped = (stand.y - before.y).abs() < 0.5;
        if let Some(old) = old {
            if slipped && old.start == seen.start {
                self.owed |= self.leader == Side::Source;
                return (self.leader == Side::Source).then_some(Step::Page); // only the end came or went
            }
            let resized = stand.layout != before.layout;
            if slipped || (self.leader == Side::Page && resized) {
                self.repairs = if resized { 0 } else { self.repairs + 1 };
                let gives_up = self.repairs > MOST_REPAIRS;
                self.owed |= gives_up && self.leader == Side::Source;
                return match (self.leader, gives_up) {
                    (Side::Page, false) => Some(Step::Source),
                    (Side::Page, true) => None,
                    (Side::Source, false) => Some(Step::Back(old.start)),
                    (Side::Source, true) => Some(Step::Page),
                };
            }
        }
        self.repairs = 0;
        self.leader = Side::Source;
        self.owed = true;
        Some(Step::Page)
    }

    /// The plugin itself scrolled the source, and it is here now.
    pub fn source_put(&mut self, seen: Seen, stand: Stand) {
        self.seen = Some(seen);
        self.stand = stand;
    }

    pub fn page_scrolled(&mut self) {
        self.leader = Side::Page;
        self.owed = false;
        self.repairs = 0;
    }

    /// The first visible line moves together with the text above it.
    pub fn edited(&mut self, range: Range16, length: u32) {
        let Some(seen) = &mut self.seen else { return };
        if range.start >= seen.start {
            return;
        }
        if range.end() <= seen.start {
            seen.start = seen.start - range.len + length;
        } else {
            self.seen = None; // it is gone: any line may be the first one now
        }
    }

    /// Place of the source for the page.
    pub fn source_place(&self, text: &SourceText) -> Option<Place> {
        let seen = self.seen?;
        Some(match seen {
            Seen { start: 0, .. } => Place::Top,
            Seen { end: true, .. } => Place::End,
            _ => Place::Line(text.line(seen.start)),
        })
    }

    /// The page grew or shrank below its visible part, and the source still shows the end.
    pub fn at_end(&self) -> bool {
        self.leader == Side::Source && self.seen.is_some_and(|s| s.end && s.start > 0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stand(y: f64) -> Stand {
        Stand { y, layout: (400.0, 600.0, 13.0) }
    }

    fn narrow(y: f64) -> Stand {
        Stand { y, layout: (300.0, 600.0, 13.0) }
    }

    #[test]
    fn lines_and_offsets() {
        let l = Lines::new("аб\r\n\r😀😀\nлиния");
        assert_eq!(l.starts, [0, 4, 5, 10]);
        for (offset, line) in [(0, 0.0), (2, 0.5), (4, 1.0), (5, 2.0), (10, 3.0), (15, 3.0 + 5.0 / 5.0), (99, 4.0)] {
            assert_eq!(l.line(offset), line, "{offset}");
        }
        for offset in 0..15 {
            assert!(offset - l.offset(l.line(offset)) <= 1, "{offset}");
        }
        assert_eq!((l.offset(-1.0), l.offset(4.0), l.offset(1e12)), (0, 15, 15));
        assert_eq!(Lines::default().line(5), 0.0);
        assert_eq!(Lines::default().offset(5.0), 0);
        assert_eq!(Lines::new("").offset(0.5), 0);
    }

    /// Before the next update of the page, places outside of the changes stay exact.
    #[test]
    fn changes_since_the_page_was_made() {
        let mut text: Vec<char> = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n".chars().collect();
        let mut s = SourceText { lines: Lines::new(&text.iter().collect::<String>()), rev: 5, ..SourceText::default() };
        let mut edit = |s: &mut SourceText, rev, start: u32, len: u32, new: &str| {
            text.splice(start as usize..(start + len) as usize, new.chars());
            s.edited(rev, Range16::new(start, len), new.len() as u32);
        };
        s.edited(5, Range16::new(0, 3), 100); // known already
        assert_eq!(s.changes, []);
        edit(&mut s, 6, 6, 1, "three");
        edit(&mut s, 7, 12, 2, "");
        edit(&mut s, 8, 4, 0, "x\ny\n");
        let now: String = text.iter().collect();
        assert_eq!(now, "0\n1\nx\ny\n2\nthree\n5\n6\n7\n8\n9\n");
        for digit in ["0", "1", "2", "5", "6", "9"] {
            let offset = now.find(digit).unwrap() as u32;
            let line: f64 = digit.parse().unwrap();
            assert_eq!(s.exact(line as u32, 0), Some(offset), "{digit}");
            assert_eq!(s.line(offset), line, "{digit}");
            if digit != "2" {
                assert_eq!(s.offset(line), offset, "{digit}"); // the insertion is right before it
            }
        }
        assert_eq!([3, 4, 99].map(|line| s.exact(line, 0)), [None; 3], "changed, or not there");
        for offset in 4..16 {
            assert!((2.0..=5.0).contains(&s.line(offset)), "{offset}");
        }
    }

    /// Several check boxes before the page is updated: their lines stay where they are.
    #[test]
    fn replacements_of_the_same_length_move_nothing() {
        let mut s = SourceText { lines: Lines::new("- [ ] a\n- [ ] b\n- [ ] c\n"), ..SourceText::default() };
        s.edited(1, Range16::new(3, 1), 1);
        s.edited(2, Range16::new(19, 1), 1);
        assert_eq!([0, 1, 2].map(|line| s.exact(line, 3)), [Some(3), Some(11), Some(19)]);
        s.edited(3, Range16::new(0, 0), 2);
        assert_eq!([0, 1, 2].map(|line| s.exact(line, 3)), [Some(5), Some(13), Some(21)]);
        s.edited(4, Range16::new(4, 10), 11);
        assert_eq!([0, 1, 2].map(|line| s.exact(line, 3)), [None, None, Some(22)]);
    }

    #[test]
    fn an_insertion_moves_what_follows() {
        let mut s = SourceText { lines: Lines::new("a\nb\n"), ..SourceText::default() };
        s.edited(1, Range16::new(0, 0), 3);
        assert_eq!((s.offset(0.0), s.offset(1.0), s.line(5)), (0, 5, 1.0));
    }

    /// The page gets a new text, and the reader stays at the same line.
    #[test]
    fn a_line_in_a_newer_text() {
        let text = |text: &str, rev| SourceText { lines: Lines::new(text), rev, ..SourceText::default() };
        let mut old = text("a\nb\nc\nd\n", 1);
        assert_eq!(old.line_in(&text("a\nb\nc\nd\n", 1), 2.25), 2.25);
        old.edited(2, Range16::new(2, 0), 4);
        let mut new = text("a\nx\ny\nb\nc\nd\n", 2);
        assert_eq!([0.5, 1.0, 2.25, 3.0].map(|l| old.line_in(&new, l)), [0.5, 3.0, 4.25, 5.0]);
        // Changed again while the new text was being parsed.
        old.edited(3, Range16::new(0, 2), 0);
        new.edited(3, Range16::new(0, 2), 0);
        assert_eq!([2.25, 3.0].map(|l| old.line_in(&new, l)), [4.25, 5.0]);
    }

    /// `text` with `edits` (range, replacement) as the page knows it before the update, and the new text.
    fn change(text: &str, edits: &[(Range16, &str)]) -> (SourceText, SourceText) {
        let mut old = SourceText { lines: Lines::new(text), ..SourceText::default() };
        let mut now = text.to_string();
        for (rev, (range, new)) in (1..).zip(edits) {
            now.replace_range(range.start as usize..range.end() as usize, new);
            old.edited(rev, *range, new.len() as u32);
        }
        let rev = edits.len() as u64;
        (old, SourceText { lines: Lines::new(&now), rev, ..SourceText::default() })
    }

    /// "Replace All" is one edit from the first match to the last one.
    #[test]
    fn replace_all_keeps_the_lines() {
        let text: String = (0..100).map(|i| format!("- {i} of the many\n")).collect();
        let (first, last) = (text.find("the many").unwrap(), text.rfind("the many").unwrap() + 8);
        for to in ["the very very many", "x"] {
            let new = text[first..last].replace("the many", to);
            let range = Range16::new(first as u32, (last - first) as u32);
            let (mut old, mut new) = change(&text, &[(range, &new)]);
            for i in 0..100 {
                assert_eq!(old.line_in(&new, f64::from(i) + 0.25), f64::from(i) + 0.25, "{to} {i}");
            }
            // Changed again while the new text was being parsed.
            for s in [&mut old, &mut new] {
                s.edited(2, Range16::new(0, 0), 2);
            }
            assert_eq!([1.0, 50.25, 99.0].map(|l| old.line_in(&new, l)), [1.0, 50.25, 99.0], "{to}");
        }
    }

    /// Edits on both sides of the reader before the page is updated.
    #[test]
    fn edits_above_and_below() {
        let text: String = (0..100).map(|i| format!("{i:03}\n")).collect();
        let insert = |line: u32| (Range16::new(line * 4, 0), "new\n");
        let delete = |line: u32| (Range16::new(line * 4, 4), "");
        for (edits, by) in [
            ([insert(10), insert(90)], 1.0),
            ([insert(90), insert(10)], 1.0),
            ([delete(10), insert(90)], -1.0), // as many lines as before, but not the same
            ([insert(90), delete(10)], -1.0),
        ] {
            let (old, new) = change(&text, &edits);
            assert_eq!([5.0, 50.25].map(|l| old.line_in(&new, l)), [5.0, 50.25 + by], "{edits:?}");
        }
    }

    /// Compared with a text where every unit knows where it came from.
    #[test]
    fn many_changes() {
        let mut random = 1u32;
        let mut next = |below: u32| {
            random = random.wrapping_mul(1_103_515_245).wrapping_add(12345);
            (random >> 16) % below
        };
        let lines = Lines::new(&"a\n".repeat(500));
        for count in [1, 5, 40, 300] {
            let mut s = SourceText { lines: Lines::new(&"a\n".repeat(500)), ..SourceText::default() };
            let mut units: Vec<Option<u32>> = (0..1000).map(Some).collect();
            for rev in 1..=count {
                let (start, length) = (next(units.len() as u32 - 5), next(5));
                let range = Range16::new(start, next(5));
                units.splice(range.start as usize..range.end() as usize, (0..length).map(|_| None));
                s.edited(rev, range, length);
                assert!(s.changes.len() <= MOST_CHANGES);
                assert!(s.changes.windows(2).all(|c| c[0].now.1 < c[1].now.0 && c[0].old.1 < c[1].old.0));
            }
            for (now, old) in (0..).zip(&units) {
                let inside = s.changes.iter().any(|c| (c.now.0..c.now.1).contains(&now));
                assert!(inside || old.is_some());
                if let Some(old) = old.filter(|_| !inside) {
                    assert_eq!(s.exact(old / 2, old % 2), Some(now));
                    assert!(s.line(now) == lines.line(old) || s.changes.iter().any(|c| c.now == (now, now)));
                }
            }
        }
    }

    fn at(start: u32) -> Seen {
        Seen { start, end: false }
    }

    #[test]
    fn the_side_the_user_scrolls_leads() {
        let mut s = Sync::new();
        assert_eq!(s.source_is_at(at(10), stand(100.0)), Some(Step::Page), "the first look");
        assert_eq!(s.source_is_at(at(10), stand(105.0)), None);
        s.page_scrolled();
        s.source_put(at(50), stand(500.0));
        assert_eq!(s.source_is_at(at(50), stand(500.0)), None, "its own echo");
        assert_eq!(s.leader, Side::Page);
        assert_eq!(s.source_is_at(at(55), narrow(400.0)), Some(Step::Source), "a narrower text");
        assert_eq!(s.leader, Side::Page);
        for width in 0..50 {
            let stand = Stand { y: 400.0, layout: (f64::from(width), 600.0, 13.0) };
            assert_eq!(s.source_is_at(at(100 + width), stand), Some(Step::Source), "the divider is dragged");
        }
        s.source_put(at(50), narrow(700.0));
        assert_eq!(s.source_is_at(at(60), narrow(800.0)), Some(Step::Page), "the user");
        assert_eq!(s.leader, Side::Source);
        assert_eq!(s.source_is_at(at(70), stand(700.0)), Some(Step::Page), "the source leads after a resize too");
    }

    #[test]
    fn corrected_heights_are_not_a_scroll() {
        let mut s = Sync::new();
        s.source_is_at(at(100), stand(1000.4));
        assert_eq!(s.source_is_at(at(90), stand(1000.0)), Some(Step::Back(100)));
        s.source_put(at(100), stand(1100.0));
        s.page_scrolled();
        assert_eq!(s.source_is_at(at(90), stand(1100.0)), Some(Step::Source));
        assert_eq!(s.leader, Side::Page);
        // The editor insists: not forever.
        let steps = (0..10).filter(|_| {
            s.source_put(at(100), stand(1100.0));
            s.source_is_at(at(90), stand(1100.0)).is_some()
        });
        assert_eq!(steps.count(), MOST_REPAIRS as usize - 1);
        assert_eq!(s.source_is_at(at(200), stand(2000.0)), Some(Step::Page), "the user still counts");
    }

    #[test]
    fn the_end_comes_without_a_scroll() {
        let mut s = Sync::new();
        s.source_is_at(at(100), stand(1000.0));
        s.owed = false;
        assert_eq!(s.source_is_at(Seen { start: 100, end: true }, stand(1000.0)), Some(Step::Page));
        assert!(s.owed);
        s.page_scrolled();
        assert_eq!(s.source_is_at(at(100), stand(1000.0)), None, "the page leads");
    }

    #[test]
    fn an_edit_is_not_a_scroll() {
        let mut s = Sync::new();
        s.source_is_at(at(100), stand(1000.0));
        s.page_scrolled();
        s.edited(Range16::new(10, 5), 8);
        s.edited(Range16::new(200, 5), 8);
        s.edited(Range16::new(103, 0), 8);
        assert_eq!(s.source_is_at(at(103), stand(1020.0)), None);
        assert_eq!(s.leader, Side::Page);
        s.edited(Range16::new(100, 50), 0);
        assert_eq!(s.source_is_at(at(90), stand(1020.0)), Some(Step::Page), "the first line was deleted");
    }

    #[test]
    fn both_ends_meet() {
        let text = SourceText { lines: Lines::new("a\nb\nc\nd"), ..SourceText::default() };
        let place = |start, end| {
            let mut s = Sync::new();
            s.source_is_at(Seen { start, end }, stand(0.0));
            s.source_place(&text).unwrap()
        };
        assert_eq!(place(0, false), Place::Top);
        assert_eq!(place(0, true), Place::Top, "all of it is visible");
        assert_eq!(place(4, false), Place::Line(2.0));
        assert_eq!(place(4, true), Place::End);
        assert_eq!(Seen::new(Range16::new(2, 5), 7), Seen { start: 2, end: true });
    }
}
