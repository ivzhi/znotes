//! What a click on a link does.

use crate::files::{self, Found};
use crate::modes::is_markdown;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    /// Open in the default program.
    Open(String),
    /// Scroll this document to a heading; an empty name is its top.
    Heading(String),
    /// Open a Markdown file in a tab, at a heading if there is one.
    Tab(PathBuf, Option<String>),
    /// Show in the Finder. Never opened: it could be a program.
    Reveal(PathBuf),
    Missing(String),
    /// A relative path in a tab without a file.
    SaveFirst,
    Nothing,
}

/// `folder`: the one with the document.
pub fn action(href: &str, folder: Option<&Path>) -> Action {
    // As a browser reads it: no spaces around, no line breaks and tabs inside.
    let url: String =
        href.trim_matches(|c: char| c <= ' ').chars().filter(|c| !matches!(c, '\t' | '\n' | '\r')).collect();
    let scheme = url.split(['/', '?', '#']).next().and_then(|s| s.split_once(':')).map(|s| s.0.to_ascii_lowercase());
    match scheme.as_deref() {
        Some("http" | "https" | "mailto") => return Action::Open(url),
        Some(_) => return Action::Nothing,
        None if url.is_empty() || url.starts_with("//") => return Action::Nothing,
        None => {}
    }
    if let Some(name) = url.strip_prefix('#') {
        return Action::Heading(files::decode(name));
    }
    match files::find(&url, folder) {
        Found::File(path) if path.is_file() && is_markdown(path.to_str()) => {
            let part = url.split_once('#').map(|u| files::decode(u.1)).filter(|p| !p.is_empty());
            Action::Tab(path, part)
        }
        Found::File(path) => Action::Reveal(path),
        Found::Missing => Action::Missing(files::decode(&url)),
        Found::NoFolder => Action::SaveFirst,
    }
}

/// May a link in a picture of a diagram be clicked? Nobody sees its address before, so it has to be plain: a browser
/// would forgive spaces around it and signs that are not seen.
pub fn is_active(href: &str) -> bool {
    let is_plain = href.trim() == href && !href.contains(|c: char| c.is_control());
    is_plain && action(href, None) != Action::Nothing
}

#[cfg(test)]
mod tests {
    #[test]
    fn links_of_diagrams() {
        for good in
            ["https://a.b/?x=1#y", "HTTP://a.b:80", "mailto:a@b.c", "docs/a b.md", "../x.md", "#head", "a.md?b:c"]
        {
            assert!(is_active(good), "{good}");
        }
        for bad in [
            "",
            " https://a.b",
            "https://a.b\n",
            "java\tscript:alert(1)",
            "javascript:alert(1)",
            "JavaScript:x",
            "java script:x",
            "file:///etc/hosts",
            "data:text/html,x",
            "//a.b/x",
            "x-apple:y",
            "https\u{0}://a.b",
            " javascript:x",
            "\u{85}https://a.b",
        ] {
            assert!(!is_active(bad), "{bad:?}");
        }
    }

    use super::*;
    use crate::files::tests::Folder;

    #[test]
    fn only_web_and_mail_open() {
        for url in ["http://a.b", "https://a.b/?q=1#x", "HTTPS://A.B", "mailto:a@b.c"] {
            assert_eq!(action(url, None), Action::Open(url.into()));
        }
        assert_eq!(action(" ht\ntps://a.b ", None), Action::Open("https://a.b".into()));
        for url in [
            "javascript:alert(1)",
            " java\nscript:alert(1)",
            "data:text/html,x",
            "file:///Applications/Calculator.app",
            "x-apple:y",
            "",
            "//host/x",
        ] {
            assert_eq!(action(url, Some(Path::new("/"))), Action::Nothing, "{url}");
        }
    }

    /// AC-S8, the rows of FR-S15 about files and headings.
    #[test]
    fn files_and_headings() {
        let root = Folder::new("links");
        let (a, b) = (root.file("другой файл.md"), root.file("B.MARKDOWN"));
        let (txt, colon) = (root.file("a.txt"), root.file("10:30.txt"));
        root.file("Tool.app/Contents/x");
        root.file("folder.md/x");
        let go = |href: &str| action(href, Some(&root.0));
        let part = |s: &str| Some(s.to_string());
        assert_eq!(go("#Часть-1"), Action::Heading("Часть-1".into()));
        assert_eq!(go("#%D0%B0"), Action::Heading("а".into()));
        assert_eq!(go("#"), Action::Heading(String::new()));
        assert_eq!(go("другой%20файл.md"), Action::Tab(a.clone(), None));
        assert_eq!(go("./другой файл.md#%D0%B0"), Action::Tab(root.0.join("./другой файл.md"), part("а")));
        assert_eq!(go("B.MARKDOWN?x#y"), Action::Tab(b, part("y")));
        assert_eq!(go(a.to_str().unwrap()), Action::Tab(a.clone(), None));
        assert_eq!(go("a.txt#x"), Action::Reveal(txt));
        assert_eq!(go("./10:30.txt"), Action::Reveal(root.0.join("./10:30.txt")));
        assert!(colon.exists());
        assert_eq!(go("Tool.app"), Action::Reveal(root.0.join("Tool.app")));
        assert_eq!(go("folder.md"), Action::Reveal(root.0.join("folder.md")));
        assert_eq!(go("no%20file.md#x"), Action::Missing("no file.md#x".into()));
        assert_eq!(action("a.md", None), Action::SaveFirst);
        assert_eq!(action("#x", None), Action::Heading("x".into()));
        assert_eq!(action(a.to_str().unwrap(), None), Action::Tab(a, None));
    }
}
