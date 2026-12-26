//! Modes of a tab: which one it opens in, how it is remembered.

use std::path::{Path, PathBuf};

/// Longer documents (UTF-16 units) open as source, their preview is updated only by hand, and there is no WYSIWYG.
pub const BIG: u32 = 2_000_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Source = 0,
    Split = 1,
    /// The text itself, formatted.
    Wysiwyg = 2,
}

impl Mode {
    const ALL: [Mode; 3] = [Mode::Source, Mode::Split, Mode::Wysiwyg];

    /// Whether a document can be shown in this mode.
    pub fn allows(self, big: bool) -> bool {
        !(big && self == Mode::Wysiwyg)
    }

    pub fn next(self, big: bool) -> Mode {
        let mut after = Mode::ALL.into_iter().cycle().skip_while(|m| *m != self).skip(1);
        after.find(|m| m.allows(big)).unwrap_or(Mode::Source)
    }

    pub fn name(self) -> &'static str {
        match self {
            Mode::Source => "source",
            Mode::Split => "split",
            Mode::Wysiwyg => "wysiwyg",
        }
    }
}

/// Bytes of the tab's state in the session: format version, mode.
const VERSION: u8 = 1;

pub fn encode(mode: Mode) -> Vec<u8> {
    vec![VERSION, mode as u8]
}

/// `None`: nothing saved, or saved by a version that knows more.
pub fn decode(state: &[u8]) -> Option<Mode> {
    match state {
        [VERSION, m, ..] => Mode::ALL.into_iter().find(|x| *x as u8 == *m),
        _ => None,
    }
}

/// What is known about a tab the plugin got attached to.
#[derive(Debug, Clone, Copy)]
pub struct Opening {
    /// The user saw this tab before without the plugin.
    pub was_active: bool,
    pub markdown_name: bool,
    pub saved: Option<Mode>,
    pub big: bool,
    pub last_chosen: Mode,
}

pub fn opening_mode(o: Opening) -> Mode {
    if o.was_active && o.markdown_name {
        return Mode::Source; // "Save As": the view must not change in the middle of the work
    }
    match o.saved {
        Some(m) if m.allows(o.big) => m,
        Some(_) => Mode::Source,
        None if o.big => Mode::Source,
        None => o.last_chosen,
    }
}

pub fn is_markdown(path: Option<&str>) -> bool {
    let ext = path.and_then(|p| Path::new(p).extension()).and_then(|e| e.to_str()).unwrap_or("");
    ext.eq_ignore_ascii_case("md") || ext.eq_ignore_ascii_case("markdown")
}

/// The mode the user chose last in any tab. Kept in a file: it outlives the tabs.
pub struct LastChosen {
    file: Option<PathBuf>,
    pub mode: Mode,
}

impl LastChosen {
    pub fn load(data_dir: Option<PathBuf>) -> Self {
        let file = data_dir.map(|d| d.join("last-mode"));
        let text = file.as_ref().and_then(|f| std::fs::read_to_string(f).ok()).unwrap_or_default();
        let mode = Mode::ALL.into_iter().find(|m| m.name() == text.trim()).unwrap_or(Mode::Source);
        LastChosen { file, mode }
    }

    pub fn set(&mut self, mode: Mode) -> std::io::Result<()> {
        self.mode = mode;
        let Some(file) = &self.file else { return Ok(()) };
        let tmp = file.with_extension("tmp");
        std::fs::write(&tmp, mode.name())?;
        std::fs::rename(&tmp, file)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Mode::{Source, Split, Wysiwyg};

    #[test]
    fn opening() {
        // was_active, *.md, saved, big → mode when the last chosen one is Split
        let table = [
            (false, true, None, false, Split),            // a file is opened
            (false, true, Some(Source), false, Source),   // restored
            (false, true, Some(Split), true, Split),      // restored, big: the preview waits for the button
            (false, true, Some(Wysiwyg), false, Wysiwyg), // restored
            (false, true, Some(Wysiwyg), true, Source),   // restored, but it has grown
            (false, true, None, true, Source),            // a big file is opened
            (true, true, None, false, Source),            // saved as .md
            (true, true, Some(Split), false, Source),     // .md → .txt → .md
            (true, false, None, false, Split),            // turned on by hand
            (true, false, Some(Source), false, Source),   // turned on by hand again
            (true, false, None, true, Source),
        ];
        for (was_active, markdown_name, saved, big, want) in table {
            let o = Opening { was_active, markdown_name, saved, big, last_chosen: Split };
            assert_eq!(opening_mode(o), want, "{o:?}");
        }
        let first = Opening { was_active: false, markdown_name: true, saved: None, big: false, last_chosen: Source };
        assert_eq!(opening_mode(first), Source);
    }

    #[test]
    fn state() {
        for m in Mode::ALL {
            assert_eq!(decode(&encode(m)), Some(m));
        }
        for unknown in [&[][..], &[1], &[1, 3], &[2, 1]] {
            assert_eq!(decode(unknown), None);
        }
        assert_eq!(Mode::ALL.map(|m| m.next(false)), [Split, Wysiwyg, Source]);
        assert_eq!(Mode::ALL.map(|m| m.next(true)), [Split, Source, Source], "no WYSIWYG for a big document");
    }

    #[test]
    fn names() {
        for (path, want) in
            [("/a/README.MD", true), ("b.markdown", true), ("c.txt", false), ("md", false), ("/x.md/y", false)]
        {
            assert_eq!(is_markdown(Some(path)), want, "{path}");
        }
        assert!(!is_markdown(None));
    }

    #[test]
    fn last_chosen_survives() {
        let dir = std::env::temp_dir().join(format!("znotes-md-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        assert_eq!(LastChosen::load(Some(dir.clone())).mode, Source);
        LastChosen::load(Some(dir.clone())).set(Split).unwrap();
        assert_eq!(LastChosen::load(Some(dir.clone())).mode, Split);
        LastChosen::load(Some(dir.clone())).set(Wysiwyg).unwrap();
        assert_eq!(LastChosen::load(Some(dir.clone())).mode, Wysiwyg);
        std::fs::write(dir.join("last-mode"), "of a later version").unwrap();
        assert_eq!(LastChosen::load(Some(dir.clone())).mode, Source);
        std::fs::remove_dir_all(dir).unwrap();
        LastChosen::load(None).set(Split).unwrap();
    }
}
