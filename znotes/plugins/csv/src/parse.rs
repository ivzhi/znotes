//! Reads CSV: one pass over the bytes of the text. Nothing here knows about znotes.
//!
//! The rules are those of RFC 4180, and a text that breaks them is still read to its end: what is wrong with a field is
//! told in [`Flaw`]. All offsets are bytes of the UTF-8 text. Everything that matters to CSV is ASCII, so an offset the
//! reader gives never splits a character.

use std::borrow::Cow;

/// What stands between the fields of a record.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Delimiter {
    Comma,
    Semicolon,
    Tab,
    Pipe,
}

impl Delimiter {
    /// In the order of the list in the toolbar.
    pub const ALL: [Delimiter; 4] = [Delimiter::Comma, Delimiter::Semicolon, Delimiter::Tab, Delimiter::Pipe];

    pub fn byte(self) -> u8 {
        match self {
            Delimiter::Comma => b',',
            Delimiter::Semicolon => b';',
            Delimiter::Tab => b'\t',
            Delimiter::Pipe => b'|',
        }
    }

    pub fn from_byte(byte: u8) -> Option<Delimiter> {
        Self::ALL.into_iter().find(|d| d.byte() == byte)
    }
}

/// UTF-8 never has this byte: a text without a delimiter is one column.
const NO_DELIMITER: u8 = 0xff;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Break {
    CrLf,
    Lf,
    Cr,
}

impl Break {
    pub const ALL: [Break; 3] = [Break::CrLf, Break::Lf, Break::Cr];

    pub fn len(self) -> usize {
        if self == Break::CrLf {
            2
        } else {
            1
        }
    }

    pub fn text(self) -> &'static str {
        match self {
            Break::CrLf => "\r\n",
            Break::Lf => "\n",
            Break::Cr => "\r",
        }
    }
}

/// What is wrong with a field, and the byte where it is seen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Flaw {
    /// The opening quote has no closing one: the field goes on to the end of the text.
    Unclosed(usize),
    /// Characters between the closing quote and the delimiter.
    AfterQuote(usize),
    /// A quote inside a field without quotes.
    Quote(usize),
    /// The same, but only spaces are before the quote.
    SpaceBeforeQuote(usize),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Field {
    /// With the quotes.
    pub start: usize,
    pub end: usize,
    pub quoted: bool,
    pub flaw: Option<Flaw>,
}

impl Field {
    pub fn is_empty(&self) -> bool {
        self.start == self.end
    }

    /// Without the outer quotes, `""` as `"`.
    pub fn value<'a>(&self, text: &'a str) -> Cow<'a, str> {
        let raw = &text[self.start..self.end];
        if !self.quoted {
            return Cow::Borrowed(raw);
        }
        let (inside, rest) = match self.flaw {
            Some(Flaw::Unclosed(_)) => (&raw[1..], ""),
            Some(Flaw::AfterQuote(at)) => (&raw[1..at - self.start - 1], &text[at..self.end]),
            _ => (&raw[1..raw.len() - 1], ""),
        };
        if rest.is_empty() && !inside.contains('"') {
            return Cow::Borrowed(inside);
        }
        Cow::Owned(inside.replace("\"\"", "\"") + rest)
    }
}

/// What ends a field.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum End {
    Delimiter,
    Break(Break),
    Text,
}

/// The first line `sep=X`, which Excel writes and understands. It is not a record.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SepLine {
    pub delimiter: Delimiter,
    /// Where the records begin.
    pub end: usize,
}

pub fn sep_line(text: &str) -> Option<SepLine> {
    let bytes = text.as_bytes();
    if !bytes.get(..4)?.eq_ignore_ascii_case(b"sep=") {
        return None;
    }
    let delimiter = Delimiter::from_byte(*bytes.get(4)?)?;
    match bytes.get(5) {
        None => Some(SepLine { delimiter, end: 5 }),
        Some(_) => line_break(bytes, 5).map(|b| SepLine { delimiter, end: 5 + b.len() }),
    }
}

/// The line break at this very place.
pub fn line_break(bytes: &[u8], at: usize) -> Option<Break> {
    match bytes.get(at)? {
        b'\n' => Some(Break::Lf),
        b'\r' if bytes.get(at + 1) == Some(&b'\n') => Some(Break::CrLf),
        b'\r' => Some(Break::Cr),
        _ => None,
    }
}

/// Reads field after field.
pub struct Reader<'a> {
    bytes: &'a [u8],
    pub at: usize,
    delimiter: u8,
}

impl<'a> Reader<'a> {
    /// `at`: the start of a record. `delimiter: None`: every line is one field.
    pub fn new(text: &'a str, at: usize, delimiter: Option<Delimiter>) -> Self {
        Reader { bytes: text.as_bytes(), at, delimiter: delimiter.map_or(NO_DELIMITER, Delimiter::byte) }
    }

    /// No record starts here.
    pub fn is_done(&self) -> bool {
        self.at >= self.bytes.len()
    }

    /// A record has at least one field: after `End::Break` ask `is_done` first.
    pub fn field(&mut self) -> (Field, End) {
        let start = self.at;
        let mut field = Field { start, end: start, quoted: false, flaw: None };
        if self.bytes.get(start) == Some(&b'"') {
            field.quoted = true;
            let Some(after) = self.closing_quote(start + 1) else {
                self.at = self.bytes.len();
                field.end = self.at;
                field.flaw = Some(Flaw::Unclosed(start));
                return (field, End::Text);
            };
            // Quotes after the closing one mean nothing any more: the field is broken already.
            self.at = after;
            while self.bytes.get(self.at).is_some_and(|b| !self.ends_field(*b)) {
                self.at += 1;
            }
            if self.at > after {
                field.flaw = Some(Flaw::AfterQuote(after));
            }
        } else {
            while let Some(&b) = self.bytes.get(self.at) {
                if self.ends_field(b) {
                    break;
                }
                if b == b'"' && field.flaw.is_none() {
                    let blank = self.bytes[start..self.at].iter().all(|b| matches!(b, b' ' | b'\t'));
                    field.flaw = Some(if blank { Flaw::SpaceBeforeQuote(self.at) } else { Flaw::Quote(self.at) });
                }
                self.at += 1;
            }
        }
        field.end = self.at;
        (field, self.end())
    }

    fn ends_field(&self, b: u8) -> bool {
        b == self.delimiter || b == b'\n' || b == b'\r'
    }

    /// The place after the quote that closes the field.
    fn closing_quote(&self, mut at: usize) -> Option<usize> {
        loop {
            at += self.bytes[at..].iter().position(|b| *b == b'"')? + 1;
            if self.bytes.get(at) != Some(&b'"') {
                return Some(at);
            }
            at += 1;
        }
    }

    fn end(&mut self) -> End {
        let end = match self.bytes.get(self.at) {
            None => return End::Text,
            Some(b) if *b == self.delimiter => End::Delimiter,
            Some(_) => match line_break(self.bytes, self.at) {
                Some(b) => End::Break(b),
                None => return End::Text,
            },
        };
        self.at += if let End::Break(b) = end { b.len() } else { 1 };
        end
    }
}

/// How many fields the last record of the text has. With the text from the start of a record to the cursor it is the
/// column of the cursor.
pub fn last_column(text: &str, delimiter: Option<Delimiter>) -> u32 {
    let mut reader = Reader::new(text, 0, delimiter);
    let mut column = 1;
    loop {
        match reader.field().1 {
            End::Delimiter => column += 1,
            End::Break(_) => column = 1,
            End::Text => return column,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fields(text: &str, delimiter: Delimiter) -> Vec<Vec<String>> {
        let mut reader = Reader::new(text, 0, Some(delimiter));
        let (mut records, mut record) = (vec![], vec![]);
        while !reader.is_done() || !record.is_empty() {
            let (field, end) = reader.field();
            record.push(field.value(text).into_owned());
            if end != End::Delimiter {
                records.push(std::mem::take(&mut record));
            }
        }
        records
    }

    fn flaw(text: &str) -> Option<Flaw> {
        Reader::new(text, 0, Some(Delimiter::Comma)).field().0.flaw
    }

    #[test]
    fn quoted_fields_keep_delimiters_and_breaks() {
        let text = "a,\"b,c\"\r\n\"d\ne\",\"f\"\"g\"\n,\n";
        assert_eq!(fields(text, Delimiter::Comma), [["a", "b,c"], ["d\ne", "f\"g"], ["", ""]]);
        assert_eq!(fields("1,5;я\r2;😀", Delimiter::Semicolon), [["1,5", "я"], ["2", "😀"]]);
        assert_eq!(fields("a\t\"b\"", Delimiter::Tab), [["a", "b"]]);
        assert_eq!(fields("a,", Delimiter::Comma), [["a", ""]]);
        assert_eq!(fields("\"\"", Delimiter::Comma), [[""]]);
        assert!(fields("", Delimiter::Comma).is_empty());
    }

    #[test]
    fn a_broken_field_is_read_to_its_end() {
        assert_eq!(flaw("\"a\"x,b"), Some(Flaw::AfterQuote(3)));
        assert_eq!(fields("\"a\"\"b\"x\"y\",c", Delimiter::Comma), [["a\"bx\"y\"", "c"]]);
        assert_eq!(flaw("\"a,b\nc"), Some(Flaw::Unclosed(0)));
        assert_eq!(fields("\"a,b\nc", Delimiter::Comma), [["a,b\nc"]]);
        assert_eq!(flaw("a\"b\"c"), Some(Flaw::Quote(1)));
        assert_eq!(flaw("  \"b\""), Some(Flaw::SpaceBeforeQuote(2)));
        assert_eq!(flaw("\"a\"\r\n"), None);
        assert_eq!(flaw("\""), Some(Flaw::Unclosed(0)));
        assert_eq!(fields("\"", Delimiter::Comma), [[""]]);
    }

    #[test]
    fn without_a_delimiter_a_line_is_a_field() {
        let text = "a,b;c\n\"d\"";
        let mut reader = Reader::new(text, 0, None);
        let (field, end) = reader.field();
        assert_eq!((field.end, end), (5, End::Break(Break::Lf)));
        assert_eq!(reader.field().0.value(text), "d");
    }

    #[test]
    fn the_line_of_excel() {
        let sep = |delimiter, end| Some(SepLine { delimiter, end });
        assert_eq!(sep_line("sep=|\r\na|b"), sep(Delimiter::Pipe, 7));
        assert_eq!(sep_line("SEP=\t\n"), sep(Delimiter::Tab, 6));
        assert_eq!(sep_line("sep=;"), sep(Delimiter::Semicolon, 5));
        for text in ["sep=", "sep=:\na", "sep=;;\n", "sep=;a", "se", "", "яя"] {
            assert_eq!(sep_line(text), None, "{text}");
        }
    }

    #[test]
    fn the_column_of_the_cursor() {
        let column = |text| last_column(text, Some(Delimiter::Semicolon));
        assert_eq!(
            ["", "a", "a;", "a;b", "\"a;b", "\"a;\";", "a;b\n", "a;b\nc;d;"].map(column),
            [1, 1, 2, 2, 1, 2, 1, 3]
        );
    }
}
