//! Colors of the columns in the text: only of the visible part and a little around it.

use crate::app::{App, Tab, PIECE};
use crate::check::utf16;
use crate::delimiter::{detect, floor};
use crate::doc::Columns;
use crate::parse::{Delimiter, End, Reader};
use crate::strings;
use crate::worker::Key;
use std::time::Instant;
use znotes_plugin::sys::{ZN_COLOR_IMPORTANT, ZN_COLOR_LINK, ZN_COLOR_NONE, ZN_COLOR_SECONDARY};
use znotes_plugin::*;

/// Under the marks of issues.
pub const LAYER: u32 = 0;
pub const SETTING: &str = "color_columns";
/// The next column after the last color has the first one again. "None" is the color of the text. Blue and purple are not
/// neighbors, and there is no green: on white it is too pale for letters.
const COLORS: [ColorToken; 4] = [ZN_COLOR_NONE, ZN_COLOR_LINK, ZN_COLOR_SECONDARY, ZN_COLOR_IMPORTANT];
/// Bytes from the start of a record that have colors. To color what is behind them all of them would have to be read.
const LONGEST_RECORD: usize = 65_536;
/// Columns that have colors. Without line wrapping all of a record is "visible", and thousands of columns on every line would
/// make each scroll wait.
const MOST_COLUMNS: usize = 300;
/// Characters above and below the visible part, at most: a small scroll needs no new colors.
const MARGIN: u32 = 2_000;
/// Lines of a visible part that is longer than this are too long to have colors, or there are very many columns.
const LONGEST_PART: u32 = 256_000;

/// What the user has chosen for the tab with the command. `None`: as in the settings.
pub fn decode(state: &[u8]) -> Option<bool> {
    std::str::from_utf8(state).ok()?.lines().find_map(|l| l.strip_prefix("colors=")).map(|v| v != "no")
}

pub fn encode(chosen: Option<bool>) -> &'static str {
    match chosen {
        None => "",
        Some(true) => "colors=yes\n",
        Some(false) => "colors=no\n",
    }
}

/// `text` begins with a record at the UTF-16 offset `start`. Fields that end before `from` are left out.
fn colors(text: &str, start: u32, from: u32, delimiter: Option<Delimiter>) -> Vec<Decoration> {
    let mut out = Vec::new();
    let mut reader = Reader::new(text, 0, delimiter);
    let (mut record, mut column) = (0, 0);
    // The byte `at` is the UTF-16 offset `unit`.
    let (mut at, mut unit) = (0, start);
    while !reader.is_done() {
        let (field, end) = reader.field();
        let last = field.end.min(floor(text, record + LONGEST_RECORD));
        let color = COLORS[column % COLORS.len()];
        if color != ZN_COLOR_NONE && column < MOST_COLUMNS && field.start < last {
            unit += utf16(&text.as_bytes()[at..field.start]) as u32;
            let length = utf16(&text.as_bytes()[field.start..last]) as u32;
            if unit + length > from {
                let kind = DecorationKind::Style { flags: 0, font_scale: 0.0, fg: color, bg: ZN_COLOR_NONE };
                out.push(Decoration { id: out.len() as u64, range: Range16::new(unit, length), kind });
            }
            (at, unit) = (last, unit + length);
        }
        column += 1;
        if end != End::Delimiter {
            (record, column) = (reader.at, 0);
        }
    }
    out
}

/// Where to read from to color the text from `from` to `to`: the start of a record.
fn start(columns: &Columns, from: u32, to: u32) -> Option<u32> {
    let near = |s: &u32| from.saturating_sub(*s) as usize <= LONGEST_RECORD;
    // The part begins far inside a record, or before the first one: the next record may be in the part.
    columns.record_before(from).filter(near).or_else(|| columns.record_after(from).filter(|s| *s < to))
}

/// The text of a range; without its last unit when the range ends in the middle of a pair of surrogates.
pub fn read(doc: Doc, range: Range16) -> Result<(String, u32)> {
    match doc.text_range(range) {
        Err(Error::OUT_OF_RANGE) if range.len > 1 => {
            Ok((doc.text_range(Range16::new(range.start, range.len - 1))?, range.len - 1))
        }
        other => Ok((other?, range.len)),
    }
}

/// The delimiter of the text from `start` on. Only its beginning is looked at, without the last line when that one is cut.
pub fn detect_head(doc: Doc, start: u32, length: u32, tsv: bool) -> Result<Option<Delimiter>> {
    let (mut head, piece) = read(doc, Range16::new(start, length.min(PIECE)))?;
    if piece < length {
        if let Some(end) = head.rfind(['\n', '\r']) {
            head.truncate(end + 1);
        }
    }
    Ok(detect(&head, tsv))
}

/// What has happened to the text on the screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Why {
    /// Nothing is done when the visible part has colors already.
    Scroll,
    /// Only the visible part gets colors, so that the key does not wait.
    Edit,
    /// The columns or the choice are other ones.
    Change,
}

impl Tab {
    fn has_colors(&self, setting: bool) -> bool {
        self.own && self.colors.unwrap_or(setting)
    }

    fn paint(&mut self, setting: bool, why: Why) -> Result<()> {
        let Some(columns) = self.columns.as_ref().filter(|_| self.has_colors(setting)) else {
            if self.painted.take().is_some() {
                self.doc.clear_decorations(LAYER)?;
            }
            return Ok(());
        };
        let info = self.doc.info()?;
        // Right after an edit it may be as before.
        let seen = self.doc.visible_range()?;
        let (from, to) = (seen.start.min(info.length), seen.end().min(info.length));
        if from == to {
            // Nothing is seen of a text that is empty or under a table. When it is seen again, only a scroll comes: colors
            // that are out of date must not be there then.
            if why != Why::Scroll && self.painted.take().is_some() {
                self.doc.clear_decorations(LAYER)?;
            }
            return Ok(());
        }
        if why == Why::Scroll && self.painted.is_some_and(|p| p.start <= from && to <= p.end()) {
            return Ok(());
        }
        let margin = if why == Why::Edit { 0 } else { (to - from).min(MARGIN) };
        let from = from.saturating_sub(margin);
        let to = to.saturating_add(margin).min(info.length).min(from + LONGEST_PART);
        let mut colored = Vec::new();
        if let Some(start) = start(columns, from, to) {
            let (text, _) = read(self.doc, Range16::new(start, to - start))?;
            colored = colors(&text, start, from, columns.delimiter);
        }
        self.doc.set_decorations(info.rev, LAYER, &colored)?;
        self.painted = Some(Range16::new(from, to - from));
        self.colored = colored.len();
        Ok(())
    }
}

impl App {
    /// The colors of what is seen now. An error is not one of the event: the text may be another one already, and the event
    /// about it is on its way.
    pub fn paint(&mut self, key: Key, why: Why) {
        let clock = Instant::now();
        let setting = self.color_columns;
        if let Some(Err(e)) = self.tabs.get_mut(&key).map(|t| t.paint(setting, why)) {
            self.host.log(LogLevel::Debug, &format!("no colors: {e}"));
        }
        self.painting = self.painting.max(clock.elapsed());
    }

    /// The command: for this tab, whatever the settings say.
    pub fn switch_colors(&mut self, key: Key) -> Result<()> {
        let setting = self.color_columns;
        let Some(tab) = self.tabs.get_mut(&key) else { return Ok(()) };
        if !tab.own {
            return self.tell(key, &strings::COLORS_ONLY_CSV.get(self.host));
        }
        let on = !tab.has_colors(setting);
        tab.colors = Some(on).filter(|on| *on != setting);
        tab.save()?;
        self.paint(key, Why::Change);
        let text = if on { &strings::COLORS_ON } else { &strings::COLORS_OFF };
        self.tell(key, &text.get(self.host))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::check::check;
    use crate::doc::split;

    const D: Option<Delimiter> = Some(Delimiter::Semicolon);

    /// The colored pieces with the numbers of their colors.
    fn pieces(text: &str, start: u32, from: u32) -> Vec<(String, usize)> {
        let units: Vec<u16> = text.encode_utf16().collect();
        let piece = |d: Decoration| {
            let DecorationKind::Style { fg, .. } = d.kind else { panic!() };
            let r = (d.range.start - start) as usize..(d.range.end() - start) as usize;
            (String::from_utf16(&units[r]).unwrap(), COLORS.iter().position(|c| *c == fg).unwrap())
        };
        colors(text, start, from, D).into_iter().map(piece).collect()
    }

    fn columns(text: &str) -> Columns {
        split(check(text, 0..text.len(), D, true, &mut |_| true).unwrap()).0
    }

    #[test]
    fn columns_have_colors_in_turn() {
        let want = |list: &[(&str, usize)]| list.iter().map(|(t, c)| (t.to_string(), *c)).collect::<Vec<_>>();
        assert_eq!(pieces("a;b;c;d;e;f\r\n1;;3", 0, 0), want(&[("b", 1), ("c", 2), ("d", 3), ("f", 1), ("3", 2)]));
        assert_eq!(pieces("я;\"😀;\n\"\"x\"\nid;😀", 7, 0), want(&[("\"😀;\n\"\"x\"", 1), ("😀", 1)]));
        assert_eq!(pieces("a;b\nc;d", 0, 3), want(&[("d", 1)]), "what is above is left out");
        assert_eq!(pieces("a;\"b\nc;d", 0, 0), want(&[("\"b\nc;d", 1)]), "the text ends inside a field");
        assert!(pieces("", 0, 0).is_empty());
        assert!(colors("a;b", 0, 0, None).is_empty(), "one column");
        assert_eq!(pieces(&"a;".repeat(1000), 0, 0).len(), MOST_COLUMNS / 4 * 3);
    }

    /// The same place has the same color wherever the visible part begins, or none if it is too far in its record.
    #[test]
    fn a_scroll_changes_no_color() {
        let long = format!("x;\"{}\";z", "яb\n;".repeat(30_000));
        let text = format!("a;b;c\n1;\"q\nw;\n\";3\n{long}\n4;5;6\n");
        let (columns, all) = (columns(&text), colors(&text, 0, 0, D));
        let units: Vec<u16> = text.encode_utf16().collect();
        let end = units.len() as u32;
        let color = |list: &[Decoration], at: u32| {
            list.iter().find(|d| d.range.start <= at && at < d.range.end()).map(|d| d.kind.clone())
        };
        for from in (0..40).chain((40..end - 40).step_by(9_973)).chain(end - 40..end) {
            let to = (from + 60).min(end);
            let part = start(&columns, from, to).map_or(vec![], |s| {
                let text = String::from_utf16(&units[s as usize..to as usize]).unwrap();
                colors(&text, s, from, D)
            });
            for at in from..to {
                assert_eq!(color(&part, at), color(&all, at), "{at} from {from}");
            }
        }
    }

    #[test]
    fn after_an_edit_the_reading_begins_before_it() {
        let mut c = columns("a;b\n1;2\n3;4\n");
        assert_eq!([0, 5, 9].map(|from| start(&c, from, 12)), [0, 4, 8].map(Some));
        c.text_changed(6);
        assert_eq!(start(&c, 9, 12), Some(4));
        let mut c = columns("sep=;\na;b\n");
        assert_eq!((start(&c, 0, 10), start(&c, 0, 5)), (Some(6), None), "not a record");
        c.text_changed(2);
        assert_eq!(start(&c, 0, 10), None);
    }

    #[test]
    fn the_choice_is_kept() {
        for chosen in [None, Some(true), Some(false)] {
            assert_eq!(decode(format!("delimiter=tab\n{}", encode(chosen)).as_bytes()), chosen);
        }
    }
}
