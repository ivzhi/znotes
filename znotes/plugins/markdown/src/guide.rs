//! Every element of the Markdown Guide (Basic and Extended Syntax, markdownguide.org) and alerts of GitHub: what the page
//! has for it and how WYSIWYG shows it. The examples are our own.
//!
//! `tests/guide.txt`: an element is its name after `@@`, its source, and the results after `@> html`, `@> look` (the text as
//! it is seen with the cursor elsewhere) and `@> styles`. `UPDATE_REFERENCE=1 cargo test guide` writes the results anew:
//! read the difference.

use crate::decorate::tests::{seen, styled};
use crate::html::render;
use std::fmt::Write as _;

/// What is not supported yet: the element, its source, and what the page has for it now. Whoever adds one moves it to
/// `tests/guide.txt`.
const UNSUPPORTED: [(&str, &str, &str); 10] = [
    ("Footnote", "Текст[^1].\n\n[^1]: Сноска.", ">^1</a>"),
    ("Heading id", "### Итог {#total}", "{#total}"),
    ("Emoji by name", "Поход :tent:", ":tent:"),
    ("Subscript", "H~2~O", "<del>2</del>"),
    ("Superscript", "x^2^", "^2^"),
    ("Alert: note", "> [!NOTE]\n> Текст", "[!NOTE]"),
    ("Alert: tip", "> [!TIP]\n> Текст", "[!TIP]"),
    ("Alert: important", "> [!IMPORTANT]\n> Текст", "[!IMPORTANT]"),
    ("Alert: warning", "> [!WARNING]\n> Текст", "[!WARNING]"),
    ("Alert: caution", "> [!CAUTION]\n> Текст", "[!CAUTION]"),
];

fn page(text: &str) -> String {
    render(text).into_iter().map(|s| s.html).collect()
}

#[test]
fn every_element() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/guide.txt");
    let known = std::fs::read_to_string(path).unwrap();
    let mut got = String::new();
    for element in known.strip_prefix("@@ ").unwrap().split("\n@@ ") {
        let (name, rest) = element.split_once('\n').unwrap();
        let source = rest.split("\n@> ").next().unwrap().trim_end_matches('\n');
        let look = seen(source);
        assert_eq!(seen(&source.replace('\n', "\r\n")), look.replace('\n', "\r\n"), "{name}");
        let _ = write!(got, "@@ {name}\n{source}\n@> html\n{}@> look\n{look}\n@> styles\n", page(source));
        for (what, text) in styled(source) {
            let _ = writeln!(got, "{what:?} {text:?}");
        }
    }
    if std::env::var_os("UPDATE_REFERENCE").is_some() {
        std::fs::write(path, &got).unwrap();
    } else {
        assert_eq!(got, known);
    }
}

#[test]
fn not_supported_yet() {
    for (name, source, now) in UNSUPPORTED {
        let html = page(source);
        assert!(html.contains(now), "{name} has changed. If it works now, move it to tests/guide.txt: {html}");
    }
}
