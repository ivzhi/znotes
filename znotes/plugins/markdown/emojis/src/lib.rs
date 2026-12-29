//! Emoji by their names on GitHub. Takes the place of the crate `emojis` (`[patch.crates-io]` of the plugin), which also
//! has groups, versions and skin tones of every emoji: 470 KB that nobody here reads.

/// A name, a space and the emoji in every line, in the order of names. Written by scripts/vendor-emoji.sh.
static TABLE: &str = include_str!("emoji.txt");

/// The emoji with this name, without colons: `tent`.
pub fn get_by_shortcode(name: &str) -> Option<&'static str> {
    let mut rest = TABLE;
    while !rest.is_empty() {
        // The line in the middle. A line break is one byte, so the cuts are between characters.
        let middle = rest.len() / 2;
        let start = rest.as_bytes()[..middle].iter().rposition(|&b| b == b'\n').map_or(0, |i| i + 1);
        let end = start + rest[start..].find('\n')?;
        let (found, emoji) = rest[start..end].split_once(' ')?;
        match name.cmp(found) {
            std::cmp::Ordering::Equal => return Some(emoji),
            std::cmp::Ordering::Less => rest = &rest[..start],
            std::cmp::Ordering::Greater => rest = &rest[end + 1..],
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_name_is_found() {
        let lines: Vec<_> = TABLE.lines().map(|line| line.split_once(' ').unwrap()).collect();
        assert_eq!(lines.len(), 1913);
        assert!(lines.windows(2).all(|pair| pair[0].0 < pair[1].0), "the names are not in order");
        for (name, emoji) in lines {
            assert_eq!(get_by_shortcode(name), Some(emoji), "{name}");
        }
    }

    #[test]
    fn other_names_are_not() {
        for name in ["", " ", "\n", "0", "tent ", "Tent", "ten", "tents", "zzzz", "эмодзи", "⛺"] {
            assert_eq!(get_by_shortcode(name), None, "{name:?}");
        }
        assert_eq!(get_by_shortcode("tent"), Some("⛺"));
        assert_eq!(get_by_shortcode("+1"), Some("👍"));
    }
}
