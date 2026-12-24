//! What a click on a link does.

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    /// Open in the default program.
    Open(String),
    Nothing,
}

pub fn action(href: &str) -> Action {
    // As a browser reads it: no spaces around, no line breaks and tabs inside.
    let url: String =
        href.trim_matches(|c: char| c <= ' ').chars().filter(|c| !matches!(c, '\t' | '\n' | '\r')).collect();
    let scheme = url.split_once(':').map(|s| s.0.to_ascii_lowercase());
    match scheme.as_deref() {
        Some("http" | "https" | "mailto") => Action::Open(url),
        _ => Action::Nothing, // files and headings do not open yet
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_web_and_mail_open() {
        for url in ["http://a.b", "https://a.b/?q=1#x", "HTTPS://A.B", "mailto:a@b.c"] {
            assert_eq!(action(url), Action::Open(url.into()));
        }
        assert_eq!(action(" ht\ntps://a.b "), Action::Open("https://a.b".into()));
        for url in [
            "javascript:alert(1)",
            " java\nscript:alert(1)",
            "data:text/html,x",
            "file:///Applications/Calculator.app",
            "x-apple:y",
            "a.md",
            "#top",
            "",
            "//host/x",
        ] {
            assert_eq!(action(url), Action::Nothing, "{url}");
        }
    }
}
