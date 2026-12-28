//! Addresses a diagram may include. The user sees an address before anything is asked for it, so there is one way to
//! write each, all of it can be seen, and it is exactly what the request goes to.

use objc2_foundation::{NSString, NSURL};
use std::fmt;

/// In characters, all of them ASCII.
const LONGEST: usize = 200;

/// `https`, a host with a name, a path.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Address(String);

impl Address {
    /// One that stands in a text, as it is there: it may have a query and a port.
    pub fn written(text: &str) -> Option<Address> {
        parse(text, true)
    }

    /// One that the engine has put together, or that a server has answered with.
    pub fn built(text: &str) -> Option<Address> {
        parse(text, false)
    }

    /// What a path in the text of this address means. It never leads to a file of the user.
    pub fn join(&self, path: &str) -> Option<Address> {
        if has_scheme(path) {
            return Address::written(path);
        }
        if path.starts_with("//") {
            return Address::written(&format!("https:{path}"));
        }
        let start = self.0.find('?').map_or(&*self.0, |q| &self.0[..q]);
        // The host always has a path after it.
        let host = start["https://".len()..].find('/').map_or(start.len(), |i| i + "https://".len());
        let folder = if path.starts_with('/') { host } else { start.rfind('/').map_or(host, |i| i + 1) };
        Address::written(&format!("{}{path}", &start[..folder]))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for Address {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// `https:/…`, `file:/…` and the like. `10:30.puml` is a file.
pub fn has_scheme(path: &str) -> bool {
    path.split_once(":/").is_some_and(|(scheme, _)| {
        scheme.starts_with(|c: char| c.is_ascii_alphabetic())
            && scheme.chars().all(|c| c.is_ascii_alphanumeric() || "+.-".contains(c))
    })
}

/// C4-PlantUML on GitHub in any branch: znotes has a copy, and the engine is given that (assets/plantuml-glue.js).
pub fn is_c4(path: &str) -> bool {
    let low = path.to_ascii_lowercase();
    let Some(rest) = low.strip_prefix("https://").or_else(|| low.strip_prefix("http://")) else { return false };
    let homes = [
        "raw.githubusercontent.com/plantuml-stdlib/c4-plantuml/",
        "github.com/plantuml-stdlib/c4-plantuml/raw/",
        "github.com/plantuml-stdlib/c4-plantuml/blob/",
    ];
    let Some(rest) = homes.iter().find_map(|h| rest.strip_prefix(h)) else { return false };
    let Some((branch, file)) = rest.strip_suffix("?raw=true").unwrap_or(rest).rsplit_once('/') else { return false };
    let known = ["c4", "c4_component", "c4_container", "c4_context", "c4_deployment", "c4_dynamic", "c4_sequence"];
    let plain = crate::files::decode(branch).replace('\\', "/");
    !branch.is_empty()
        && !branch.contains(|c: char| c.is_whitespace() || "?#\\".contains(c))
        && !plain.split('/').any(|p| p == "." || p == "..")
        && file.strip_suffix(".puml").is_some_and(|f| known.contains(&f))
}

fn parse(text: &str, written: bool) -> Option<Address> {
    let start = text.get(.."https://".len()).filter(|s| s.eq_ignore_ascii_case("https://"))?;
    let rest = &text[start.len()..];
    // Neither a part of a page, nor what a program may read in its own way.
    if rest.contains(|c: char| c <= ' ' || c == '\u{7f}' || "\\\"<>^`{|}[]#".contains(c)) {
        return None;
    }
    let (rest, query) = rest.split_once('?').map_or((rest, None), |(r, q)| (r, Some(q)));
    let (host, path) = rest.split_once('/').unwrap_or((rest, ""));
    let (host, port) = host.split_once(':').map_or((host, None), |(h, p)| (h, Some(p)));
    if !written && (query.is_some() || port.is_some()) {
        return None;
    }
    let mut out = format!("https://{}", name(host)?);
    if let Some(port) = port {
        let port = port.parse::<u16>().ok().filter(|p| *p > 0 && !port.starts_with('+'))?;
        if port != 443 {
            out += &format!(":{port}");
        }
    }
    let path = ascii(path)?;
    let mut parts: Vec<&str> = Vec::new();
    let all: Vec<&str> = path.split('/').collect();
    for (i, part) in all.iter().enumerate() {
        let dots = part.to_ascii_lowercase().replace("%2e", ".");
        match dots.as_str() {
            "." => {}
            ".." => _ = parts.pop(),
            _ => parts.push(part),
        }
        if i + 1 == all.len() && (dots == "." || dots == "..") {
            parts.push("");
        }
    }
    out += "/";
    out += &parts.join("/");
    if let Some(query) = query {
        out += "?";
        out += &ascii(query)?;
    }
    if out.len() > LONGEST {
        return None;
    }
    // macOS reads it in the same way.
    let read = NSURL::URLWithString(&NSString::from_str(&out))?;
    let same = read.absoluteString().is_some_and(|s| s.to_string() == out)
        && read.host().is_some_and(|h| out["https://".len()..].starts_with(&h.to_string()));
    same.then_some(Address(out))
}

/// Of a server, in ASCII: letters of other alphabets as `xn--`. Not a number and not this machine.
fn name(host: &str) -> Option<String> {
    if host.is_empty() || host.contains(['@', '%']) {
        return None;
    }
    let host = if host.is_ascii() {
        host.to_ascii_lowercase()
    } else {
        let url = NSURL::URLWithString(&NSString::from_str(&format!("https://{host}/")))?.absoluteString()?.to_string();
        url.strip_prefix("https://")?.strip_suffix('/')?.to_ascii_lowercase()
    };
    let good = |label: &str| {
        (1..=63).contains(&label.len())
            && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            && !label.starts_with('-')
            && !label.ends_with('-')
    };
    let labels: Vec<&str> = host.split('.').collect();
    let last = labels.last()?;
    // `127.1`, `0x7f.1`: the last part of a name starts with a letter, that of a number does not.
    let fine = labels.len() >= 2
        && labels.iter().all(|l| good(l))
        && last.starts_with(|c: char| c.is_ascii_alphabetic())
        && !["local", "localhost"].contains(last);
    fine.then_some(host)
}

/// Other letters as `%D1%85`. A percent sign that means nothing is a mistake.
fn ascii(text: &str) -> Option<String> {
    let mut out = String::with_capacity(text.len());
    let bytes = text.as_bytes();
    for (i, b) in bytes.iter().enumerate() {
        if *b == b'%' && !bytes.get(i + 1..i + 3).is_some_and(|d| d.iter().all(u8::is_ascii_hexdigit)) {
            return None;
        }
        if b.is_ascii() {
            out.push(char::from(*b));
        } else {
            out += &format!("%{b:02X}");
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(text: &str) -> Option<String> {
        Address::written(text).map(|a| a.0)
    }

    #[test]
    fn one_way_to_write_an_address() {
        for (text, want) in [
            ("https://a.b/x.puml", "https://a.b/x.puml"),
            ("HTTPS://A.B/X.puml", "https://a.b/X.puml"),
            ("https://a.b", "https://a.b/"),
            ("https://a.b:443/x", "https://a.b/x"),
            ("https://a.b:8443/x", "https://a.b:8443/x"),
            ("https://a.b/x.puml?raw=true", "https://a.b/x.puml?raw=true"),
            ("https://a.b/x?u=/../y", "https://a.b/x?u=/../y"),
            ("https://a.b/x/../y/./z", "https://a.b/y/z"),
            ("https://a.b/../../y", "https://a.b/y"),
            ("https://a.b/x/%2e%2E/y", "https://a.b/y"),
            ("https://a.b/x/..", "https://a.b/"),
            ("https://a.b/схема%20.puml", "https://a.b/%D1%81%D1%85%D0%B5%D0%BC%D0%B0%20.puml"),
            ("https://пример.рф/x", "https://xn--e1afmkfd.xn--p1ai/x"),
        ] {
            assert_eq!(read(text).as_deref(), Some(want), "{text}");
        }
        let long = |n: usize| format!("https://a.b/{}", "x".repeat(n - 12));
        assert!(read(&long(200)).is_some() && read(&long(201)).is_none());
    }

    #[test]
    fn what_is_not_loaded() {
        for text in [
            "",
            "a.puml",
            "http://a.b/x",
            "file:///etc/hosts",
            "ftp://a.b/x",
            "https:/a.b/x",
            "https:a.b/x",
            "https:///x",
            "https://localhost/x",
            "https://a.localhost/x",
            "https://intranet/x",
            "https://127.0.0.1/x",
            "https://127.1/x",
            "https://0x7f.0.0.1/x",
            "https://0x7f.1/x",
            "https://0177.0.0.0x1/x",
            "https://2130706433/x",
            "https://１２７.０.０.１/x",
            "https://ｌｏｃａｌｈｏｓｔ/x",
            "https://[::1]/x",
            "https://[::ffff:127.0.0.1]/x",
            "https://a.b./x",
            "https://localhost./x",
            "https://.a.b/x",
            "https://a..b/x",
            "https://-a.b/x",
            "https://user@a.b/x",
            "https://user:word@a.b/x",
            "https://a.b:word@c.d/x",
            "https://a.b%2Fc.d/x",
            "https://a.b/x#part",
            "https://a.b\\@c.d/x",
            "https://a.b/x y",
            "https://a.b/x\ny",
            "https://a.b/\u{202e}/%zz",
            "https://a.b/%",
            "https://a.b:0/x",
            "https://a.b:99999/x",
            "https://a.b:/x",
            "https://a.b:+1/x",
        ] {
            assert_eq!(read(text), None, "{text}");
        }
        // Machines of this network.
        for end in ["local", "LOCAL"] {
            assert_eq!(read(&format!("https://printer.{end}/x")), None, "{end}");
        }
        for text in ["https://a.b/x?y", "https://a.b/x?", "https://a.b:8443/x"] {
            assert!(Address::written(text).is_some() && Address::built(text).is_none(), "{text}");
        }
        assert!(Address::built("https://a.b/x").is_some());
    }

    #[test]
    fn paths_in_a_loaded_file() {
        let base = Address::written("https://a.b:8443/x/y.puml?z=/1/2").unwrap();
        for (path, want) in [
            ("c.puml", Some("https://a.b:8443/x/c.puml")),
            ("../c.puml", Some("https://a.b:8443/c.puml")),
            ("../../../etc/hosts", Some("https://a.b:8443/etc/hosts")),
            ("/etc/hosts", Some("https://a.b:8443/etc/hosts")),
            ("~/x", Some("https://a.b:8443/x/~/x")),
            ("//c.d/x", Some("https://c.d/x")),
            ("https://c.d/x?raw=true", Some("https://c.d/x?raw=true")),
            ("file:///etc/hosts", None),
            ("http://c.d/x", None),
            ("//localhost/x", None),
        ] {
            assert_eq!(base.join(path).as_ref().map(Address::as_str), want, "{path}");
        }
        assert_eq!(Address::written("https://a.b").unwrap().join("c").unwrap().as_str(), "https://a.b/c");
    }

    /// The same as `HOME` of plantuml-glue.js; tests/diagram_program.rs checks that one.
    #[test]
    fn c4_is_not_asked_for() {
        let home = "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML";
        for path in
            ["master/C4_Container.puml", "release/1-0/C4.puml", "feature/a+b/C4_Context.puml", "v2%2F1/c4_dynamic.PUML"]
        {
            assert!(is_c4(&format!("{home}/{path}")), "{path}");
        }
        assert!(is_c4("https://github.com/plantuml-stdlib/C4-PlantUML/blob/master/C4_Container.puml?raw=true"));
        for path in [
            "C4_Container.puml",
            "master/C4_Other.puml",
            "../x/C4.puml",
            "%2e%2e/x/C4.puml",
            "..%2f..%5Cx/C4.puml",
            "master/C4.puml?x",
        ] {
            assert!(!is_c4(&format!("{home}/{path}")), "{path}");
        }
        for start in ["https://raw.githubusercontent.com.evil.example", "https://e.com/raw.githubusercontent.com"] {
            assert!(!is_c4(&format!("{start}/plantuml-stdlib/C4-PlantUML/master/C4.puml")));
        }
    }
}
