//! Which delimiter a text has. Nothing is asked from the user.

use crate::parse::{sep_line, Delimiter, End, Reader};

/// Records that are looked at.
const RECORDS: usize = 100;
/// A quote without its pair would take the rest of the text into one record: no more bytes than these.
const BYTES: usize = 4 << 20;
/// Of several that fit equally well, the first one wins.
const ORDER: [Delimiter; 4] = [Delimiter::Tab, Delimiter::Semicolon, Delimiter::Pipe, Delimiter::Comma];

/// `None`: one column. `tsv`: the name of the file says that it has tabs.
pub fn detect(text: &str, tsv: bool) -> Option<Delimiter> {
    if let Some(line) = sep_line(text) {
        return Some(line.delimiter);
    }
    if text.is_empty() {
        return Some(if tsv { Delimiter::Tab } else { Delimiter::Comma });
    }
    let head = &text[..floor(text, BYTES)];
    let is_cut = head.len() < text.len();
    if tsv && sizes(head, false, Delimiter::Tab, 1).first().is_some_and(|n| *n > 1) {
        return Some(Delimiter::Tab);
    }
    let mut best = None;
    for delimiter in ORDER {
        let sizes = sizes(head, is_cut, delimiter, RECORDS);
        let same = |n: u32| sizes.iter().filter(|s| **s == n).count();
        let fit = sizes.iter().filter(|n| **n > 1).map(|n| same(*n)).max().unwrap_or(0);
        // Shares of different numbers of records are compared: `fit / all`, without fractions.
        if fit > 0 && best.is_none_or(|(_, b_fit, b_all)| fit * b_all > b_fit * sizes.len()) {
            best = Some((delimiter, fit, sizes.len()));
        }
    }
    best.map(|b| b.0)
}

/// Numbers of fields in the first records. Empty lines say nothing about the delimiter.
fn sizes(text: &str, is_cut: bool, delimiter: Delimiter, records: usize) -> Vec<u32> {
    let mut reader = Reader::new(text, 0, Some(delimiter));
    let mut sizes = Vec::with_capacity(records);
    while sizes.len() < records && !reader.is_done() {
        let (mut n, start) = (1, reader.at);
        let end = loop {
            match reader.field() {
                (_, End::Delimiter) => n += 1,
                (field, end) => break (field.end, end),
            }
        };
        // The end of the last record may be behind the cut.
        if end.0 > start && !(is_cut && end.1 == End::Text && !sizes.is_empty()) {
            sizes.push(n);
        }
    }
    sizes
}

/// The last place not after `at` that does not split a character.
pub fn floor(text: &str, at: usize) -> usize {
    let mut at = at.min(text.len());
    while !text.is_char_boundary(at) {
        at -= 1;
    }
    at
}

#[cfg(test)]
mod tests {
    use super::*;
    use Delimiter::*;

    #[test]
    fn the_one_that_gives_equal_records() {
        // A decimal comma gives two equal columns, too: the order decides.
        assert_eq!(detect("Иванов;1,5\nПетров;2,5\n", false), Some(Semicolon));
        assert_eq!(detect("a,b\nc,d\ne;f,g\n", false), Some(Comma));
        assert_eq!(detect("a|b\n\nc|d\n", false), Some(Pipe));
        assert_eq!(detect("\"a;b;c\",d\n\"e;f\",g\n", false), Some(Comma));
        assert_eq!(detect("a\tb,c\nd\te\n", false), Some(Tab));
        // Three of four records against two of four.
        assert_eq!(detect("a,b;c\nd,e;f\ng,h\ni\n", false), Some(Comma));
    }

    #[test]
    fn a_line_and_a_name_say_it() {
        assert_eq!(detect("sep=|\na,b|c\n", false), Some(Pipe));
        assert_eq!(detect("sep=;\n", true), Some(Semicolon));
        assert_eq!(detect("a,b\tc,d\n", true), Some(Tab));
        assert_eq!(detect("a,b,c\nd,e,f\n", true), Some(Comma));
        assert_eq!(detect("a,b,c\nd,e\tf\ng,h,i\n", true), Some(Comma), "no tab in the first record");
    }

    #[test]
    fn nothing_to_choose_from() {
        assert_eq!(detect("", false), Some(Comma));
        assert_eq!(detect("", true), Some(Tab));
        assert_eq!(detect("a\nb\n", false), None);
        assert_eq!(detect("\n\n", false), None);
    }

    #[test]
    fn only_the_beginning_is_read() {
        let text = "a;b\n".repeat(RECORDS) + &"c,d\n".repeat(1000);
        assert_eq!(detect(&text, false), Some(Semicolon));
        // The unclosed quote has the rest of a large text in it.
        let text = "a;b\nc;\"d\n".to_string() + &"я,я\n".repeat(BYTES / 5);
        assert!(text.len() > BYTES);
        assert_eq!(detect(&text, false), Some(Semicolon));
    }
}
