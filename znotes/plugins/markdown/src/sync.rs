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
        let Some(i) = self.starts.partition_point(|s| *s <= offset).checked_sub(1) else { return 0.0 };
        let (start, end) = self.bounds(i);
        i as f64 + if end > start { f64::from(offset - start) / f64::from(end - start) } else { 0.0 }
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

/// Lines of the text that was parsed, and what has been changed since. All changes together are one replacement: that is
/// exact outside of it, and the next update of the page comes soon.
#[derive(Debug, Default)]
pub struct SourceText {
    pub lines: Lines,
    /// Changes up to this revision are in `lines`.
    pub rev: u64,
    /// Start of the replacement, its end in the parsed text and its end now.
    changed: Option<(u32, u32, u32)>,
    /// Some change put more or less units than it took: places inside the replacement are a guess.
    shifted: bool,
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
        self.shifted |= range.len != length;
        let (start, old, now) = self.changed.unwrap_or((range.start, range.start, range.start));
        let end = now.max(range.end());
        self.changed = Some((start.min(range.start), old + (end - now), end - range.len + length));
    }

    pub fn line(&self, offset: u32) -> f64 {
        self.lines.line(match self.changed {
            Some((start, old, now)) if offset >= now && offset > start => offset - now + old,
            Some((start, old, _)) if offset > start => offset.min(old),
            _ => offset,
        })
    }

    /// Offset of the `unit`-th unit of a parsed line in the text as it is now. `None`: changed since, or no such place.
    pub fn exact(&self, line: u32, unit: u32) -> Option<u32> {
        let start = *self.lines.starts.get(line as usize)?;
        let offset = start.checked_add(unit).filter(|o| *o < self.lines.length)?;
        match self.changed {
            Some((start, old, _)) if self.shifted && offset >= start && offset < old => None,
            // An insertion right before it moves it.
            Some((_, old, now)) if offset >= old => Some(offset - old + now),
            _ => Some(offset),
        }
    }

    /// The same place in a newer text: a line of this one as a line of `new`. Both know all changes up to now.
    pub fn line_in(&self, new: &SourceText, line: f64) -> f64 {
        let start = self.lines.offset(line.floor());
        let now = match self.changed {
            // An insertion right before it moves it.
            Some((_, old, now)) if start >= old => start - old + now,
            _ => self.offset(line.floor()),
        };
        new.line(now).floor() + line.fract()
    }

    pub fn offset(&self, line: f64) -> u32 {
        let offset = self.lines.offset(line);
        match self.changed {
            Some((start, old, now)) if offset >= old && offset > start => offset - old + now,
            Some((start, _, now)) if offset > start => offset.min(now),
            _ => offset,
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
        assert_eq!(s.changed, None);
        edit(&mut s, 6, 6, 1, "three");
        edit(&mut s, 7, 12, 2, "");
        edit(&mut s, 8, 4, 0, "x\ny\n");
        let now: String = text.iter().collect();
        assert_eq!(now, "0\n1\nx\ny\n2\nthree\n5\n6\n7\n8\n9\n");
        for digit in ["0", "1", "5", "6", "9"] {
            let offset = now.find(digit).unwrap() as u32;
            let line: f64 = digit.parse().unwrap();
            assert_eq!(s.exact(line as u32, 0), Some(offset), "{digit}");
            assert_eq!((s.line(offset), s.offset(line)), (line, offset), "{digit}");
        }
        assert_eq!([2, 3, 4, 99].map(|line| s.exact(line, 0)), [None; 4], "changed, or not there");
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
        assert_eq!([0, 1, 2].map(|line| s.exact(line, 3)), [None, None, None]);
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
