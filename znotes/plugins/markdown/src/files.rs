//! Files a document points to: its images and links.

use std::path::{Path, PathBuf};

/// Where a relative path of the document leads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Found {
    File(PathBuf),
    Missing,
    /// The tab has no file yet, so the path has nothing to start from.
    NoFolder,
}

/// The existing file or folder a path of the document means. `folder`: the one with the document.
pub fn find(path: &str, folder: Option<&Path>) -> Found {
    if folder.is_none() && !path.starts_with('/') {
        return Found::NoFolder;
    }
    let folder = folder.unwrap_or(Path::new("/"));
    let found = spellings(path).into_iter().map(|p| folder.join(p)).find(|p| p.exists());
    found.map_or(Found::Missing, Found::File)
}

/// A path is written as in a URL, but a file may really be called `100%.png` or `a#b.png`.
fn spellings(path: &str) -> Vec<String> {
    let bare = path.split(['?', '#']).next().unwrap_or("");
    let mut out = Vec::new();
    for p in [decode(bare), decode(path), path.to_string()] {
        if !p.is_empty() && !out.contains(&p) {
            out.push(p);
        }
    }
    out
}

/// `%20` and the like. What is not UTF-8 after that stays as written.
pub fn decode(s: &str) -> String {
    let digit = |b: Option<&u8>| b.and_then(|b| char::from(*b).to_digit(16)).map(|d| d as u8);
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        match (b[i], digit(b.get(i + 1)), digit(b.get(i + 2))) {
            (b'%', Some(high), Some(low)) => {
                out.push(high << 4 | low);
                i += 3;
            }
            (c, ..) => {
                out.push(c);
                i += 1;
            }
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| s.to_string())
}

#[cfg(test)]
pub mod tests {
    use super::*;

    /// A folder that goes away with the value.
    pub struct Folder(pub PathBuf);

    impl Folder {
        pub fn new(name: &str) -> Folder {
            let path = std::env::temp_dir().join(format!("znotes-markdown-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(&path).unwrap();
            Folder(path)
        }

        pub fn file(&self, name: &str) -> PathBuf {
            let path = self.0.join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, "x").unwrap();
            path
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// AC-S4, FR-S12.
    #[test]
    fn paths_of_a_document() {
        let root = Folder::new("paths");
        for f in
            ["Мои заметки/img/a.png", "b c.jpg", "Мои заметки/схема.svg", "Мои заметки/100%.png", "Мои заметки/a#b.png"]
        {
            root.file(f);
        }
        let folder = root.0.join("Мои заметки");
        let absolute = root.0.join("b c.jpg");
        for path in [
            "img/a.png",
            "./img/a.png",
            "img/a.png?raw=true",
            "img/a.png#x",
            "../b%20c.jpg",
            "../b c.jpg",
            "схема.svg",
            "%D1%81%D1%85%D0%B5%D0%BC%D0%B0.svg",
            "100%.png",
            "100%25.png",
            "a#b.png",
            "a%23b.png",
            "img",
            absolute.to_str().unwrap(),
        ] {
            assert!(matches!(find(path, Some(&folder)), Found::File(p) if p.exists()), "{path}");
        }
        for path in ["", "?", "none.png", "img/a.png/", "a\0b", "%00", "%FF.png", "%", "%2"] {
            assert_eq!(find(path, Some(&folder)), Found::Missing, "{path:?}");
        }
        assert_eq!(find("img/a.png", None), Found::NoFolder);
        assert_eq!(find(absolute.to_str().unwrap(), None), Found::File(absolute));
        assert_eq!(find("/no/such/file", None), Found::Missing);
    }
}
