//! UTF-8 byte offsets ↔ UTF-16 offsets (what the ABI uses).

/// Converts byte offsets of one text snapshot (e.g. from a Markdown parser) into UTF-16 offsets and back.
///
/// Built in one pass over the text; each lookup is a binary search over the non-ASCII characters only,
/// so pure ASCII text costs nothing.
#[derive(Debug, Clone)]
pub struct TextIndex {
    len8: usize,
    len16: u32,
    /// For every non-ASCII char: (byte offset, utf16 offset) at its start, and the same after it.
    marks: Vec<(usize, u32)>,
}

impl TextIndex {
    pub fn new(text: &str) -> Self {
        let mut marks = Vec::new();
        let mut u16pos: u32 = 0;
        for (b, ch) in text.char_indices() {
            let n = ch.len_utf16() as u32;
            if !ch.is_ascii() {
                marks.push((b, u16pos));
                marks.push((b + ch.len_utf8(), u16pos + n));
            }
            u16pos += n;
        }
        TextIndex { len8: text.len(), len16: u16pos, marks }
    }

    /// Length of the text in UTF-16 units.
    pub fn len_utf16(&self) -> u32 {
        self.len16
    }

    /// UTF-16 offset of a byte offset. A byte offset inside a character maps to that character's start.
    pub fn to_utf16(&self, byte: usize) -> u32 {
        let byte = byte.min(self.len8);
        match self.marks.binary_search_by(|m| m.0.cmp(&byte)) {
            Ok(i) => {
                // Two marks can share a byte offset (end of one char, start of the next): same utf16 value.
                self.marks[i].1
            }
            Err(0) => byte as u32,
            Err(i) => {
                let (b, u) = self.marks[i - 1];
                if i % 2 == 1 {
                    // Inside a non-ASCII char: clamp to its start.
                    u
                } else {
                    u + (byte - b) as u32
                }
            }
        }
    }

    /// Byte offset of a UTF-16 offset. An offset inside a surrogate pair maps to the character's start.
    pub fn to_utf8(&self, u16off: u32) -> usize {
        let u16off = u16off.min(self.len16);
        match self.marks.binary_search_by(|m| m.1.cmp(&u16off)) {
            Ok(i) => self.marks[i].0,
            Err(0) => u16off as usize,
            Err(i) => {
                let (b, u) = self.marks[i - 1];
                if i % 2 == 1 {
                    b
                } else {
                    b + (u16off - u) as usize
                }
            }
        }
    }

    /// A byte range as a UTF-16 range.
    pub fn range16(&self, bytes: core::ops::Range<usize>) -> crate::Range16 {
        let s = self.to_utf16(bytes.start);
        let e = self.to_utf16(bytes.end.max(bytes.start));
        crate::Range16 { start: s, len: e - s }
    }
}

/// Length of a string in UTF-16 units.
pub fn utf16_len(s: &str) -> u32 {
    s.chars().map(|c| c.len_utf16() as u32).sum()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ascii_is_identity() {
        let t = TextIndex::new("hello");
        assert_eq!(t.to_utf16(3), 3);
        assert_eq!(t.to_utf8(3), 3);
        assert_eq!(t.len_utf16(), 5);
    }

    #[test]
    fn mixed_text() {
        // "a" 1B/1u, "я" 2B/1u, "😀" 4B/2u, "b" 1B/1u
        let s = "aя😀b";
        let t = TextIndex::new(s);
        let pairs = [(0, 0), (1, 1), (3, 2), (7, 4), (8, 5)];
        for (b, u) in pairs {
            assert_eq!(t.to_utf16(b), u, "byte {b}");
            assert_eq!(t.to_utf8(u), b, "utf16 {u}");
        }
        assert_eq!(t.to_utf16(2), 1, "inside я → its start");
        assert_eq!(t.to_utf8(3), 3, "inside the surrogate pair → the emoji's start");
        assert_eq!(t.len_utf16(), utf16_len(s));
        assert_eq!(t.range16(1..7), crate::Range16 { start: 1, len: 3 });
    }

    #[test]
    fn matches_std_everywhere() {
        let s = "Привет, мир! 👋🏽 ok\nтаб\tend";
        let t = TextIndex::new(s);
        for (b, _) in s.char_indices().chain(core::iter::once((s.len(), ' '))) {
            let u = utf16_len(&s[..b]);
            assert_eq!(t.to_utf16(b), u);
            assert_eq!(t.to_utf8(u), b);
        }
    }
}
