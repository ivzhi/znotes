//! Decorations of the example: `TODO` stands out, `**bold**` is bold and shows its `**` only on the line of the cursor.
//! The text does not change: a search, Undo and what is saved do not know about it.

use znotes_plugin::*;

const LAYER: u32 = 0;

/// Called for a new document and after every change of the text: a layer is replaced as a whole. znotes draws it together
/// with the key that caused it.
pub fn decorate(doc: Doc) -> Result<()> {
    let (text, rev) = doc.text()?;
    match doc.set_decorations(rev, LAYER, &marks(&text)) {
        // An older znotes draws no decorations; the rest of the plugin works there, too.
        Err(Error::UNSUPPORTED) => Ok(()),
        other => other,
    }
}

fn marks(text: &str) -> Vec<Decoration> {
    let index = TextIndex::new(text);
    let mut out = Vec::new();
    let mut add = |start: usize, len: usize, kind: DecorationKind| {
        // Only widgets need ids of their own.
        out.push(Decoration { id: 0, range: index.range16(start..start + len), kind });
    };
    let mut start = 0;
    for line in text.split_inclusive('\n') {
        for (at, word) in line.match_indices("TODO") {
            let is_part = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric() || c == '_');
            if is_part(line[..at].chars().next_back()) || is_part(line[at + word.len()..].chars().next()) {
                continue;
            }
            let kind = DecorationKind::Style {
                flags: sys::ZN_STYLE_BOLD,
                font_scale: 0.0,
                fg: sys::ZN_COLOR_WARNING,
                bg: sys::ZN_COLOR_HIGHLIGHT,
            };
            add(start + at, word.len(), kind);
        }
        let stars: Vec<usize> = line.match_indices("**").map(|(at, _)| start + at).collect();
        for pair in stars.chunks_exact(2) {
            let (open, close) = (pair[0], pair[1]);
            if close == open + 2 {
                continue; // nothing between them
            }
            let bold = DecorationKind::Style {
                flags: sys::ZN_STYLE_BOLD,
                font_scale: 0.0,
                fg: sys::ZN_COLOR_NONE,
                bg: sys::ZN_COLOR_NONE,
            };
            add(open, 2, DecorationKind::Hide { reveal: Reveal::OnCaretLine });
            add(open + 2, close - open - 2, bold);
            add(close, 2, DecorationKind::Hide { reveal: Reveal::OnCaretLine });
        }
        start += line.len();
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(text: &str) -> Vec<(u32, u32, bool)> {
        marks(text)
            .iter()
            .map(|d| (d.range.start, d.range.len, matches!(d.kind, DecorationKind::Hide { .. })))
            .collect()
    }

    #[test]
    fn todo_is_a_whole_word() {
        assert_eq!(found("ф TODO: x\nTODOS xTODO\nTODO"), [(2, 4, false), (22, 4, false)]);
    }

    #[test]
    fn pairs_of_stars_on_one_line() {
        assert_eq!(found("😀 **a** **\n****"), [(3, 2, true), (5, 1, false), (6, 2, true)]);
    }
}
