//! Reading a long document in chunks, so that the main thread is never busy for long.

use znotes_plugin::{Error, Range16, Result};

/// UTF-16 units in one chunk, and how much of a document is read at all.
pub const CHUNK: u32 = 1_000_000;
pub const LIMIT: u32 = 10_000_000;

/// The chunk that starts at `from` in a text of `total` units, and where the next one starts.
pub fn chunk(from: u32, size: u32, total: u32, read: impl Fn(Range16) -> Result<String>) -> Result<(String, u32)> {
    let end = from.saturating_add(size).min(total);
    match read(Range16::new(from, end - from)) {
        // The host does not cut a surrogate pair in two: take the whole character.
        Err(Error::OUT_OF_RANGE) if end < total => Ok((read(Range16::new(from, end + 1 - from))?, end + 1)),
        text => Ok((text?, end)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_emoji_on_the_joint() {
        let text = "abc😀def😀";
        let units: Vec<u16> = text.encode_utf16().collect();
        let read = |r: Range16| {
            String::from_utf16(&units[r.start as usize..r.end() as usize]).map_err(|_| Error::OUT_OF_RANGE)
        };
        for size in 1..=units.len() as u32 {
            let (mut got, mut at) = (String::new(), 0);
            while at < units.len() as u32 {
                let (part, next) = chunk(at, size, units.len() as u32, read).unwrap();
                assert!(next > at);
                got += &part;
                at = next;
            }
            assert_eq!(got, text, "chunks of {size}");
        }
        assert_eq!(chunk(0, 4, units.len() as u32, read).unwrap(), ("abc😀".into(), 5));
    }

    #[test]
    fn other_errors_are_not_repeated() {
        assert_eq!(chunk(0, 4, 10, |_| Err(Error::STALE)), Err(Error::STALE));
    }
}
