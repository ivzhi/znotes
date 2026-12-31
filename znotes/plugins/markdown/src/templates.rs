//! Diagrams to start from: what the button "Diagram" and its commands insert. The text of a template is in
//! `assets/templates`, a label in it is `%NAME%`. No AppKit here.

use crate::diagram_wire::Language;
use crate::strings::{self, Text};
use std::path::PathBuf;

pub struct Template {
    pub language: Language,
    /// The name of the kind in the command.
    kind: &'static str,
    /// With the language in the place of `{}`.
    pub title: &'static Text,
    text: &'static str,
}

impl Template {
    pub fn command(&self) -> String {
        format!("{COMMAND}-{}-{}", self.language.name(), self.kind)
    }

    /// The labels in the text.
    #[cfg(test)]
    pub fn labels(&self) -> impl Iterator<Item = &'static Text> {
        let names = self.text.split('%').skip(1).step_by(2);
        names.map(|name| LABELS.iter().find(|l| l.0 == name).unwrap_or_else(|| panic!("no label {name}")).1)
    }

    /// Without the fences and the last line break. `label`: a text in the language of the interface.
    pub fn text(&self, label: impl Fn(&Text) -> String) -> String {
        let mut out = String::with_capacity(self.text.len() * 2);
        for (n, part) in self.text.trim_end().split('%').enumerate() {
            match LABELS.iter().find(|l| n % 2 == 1 && l.0 == part) {
                Some((_, text)) => out.push_str(&plain(&label(text))),
                None => out.push_str(part),
            }
        }
        out
    }
}

/// A translation comes from a file anybody may write: it must not end the label, or the line it is in. In Structurizr DSL
/// `\"` is a quote, `{` at the end of a line opens a block, and `${…}` is a value.
fn plain(label: &str) -> String {
    let safe = |c: char| match c {
        '"' => '”',
        ';' => ',',
        '\\' => '/',
        '{' => '(',
        '}' => ')',
        '#' | '`' | '%' => ' ',
        c if c.is_control() => ' ',
        c => c,
    };
    label.chars().map(safe).collect()
}

/// The list on the toolbar. A choice runs `diagram:<number in it>`, a command of the menu is `diagram-<language>-<kind>`.
pub const COMMAND: &str = "diagram";

macro_rules! templates {
    ($($language:ident $name:literal $kind:literal $end:literal $title:ident;)*) => {
        pub const ALL: [Template; 16] = [$(Template {
            language: Language::$language,
            kind: $kind,
            title: &strings::$title,
            text: include_str!(concat!("../assets/templates/", $name, "-", $kind, $end)),
        }),*];
    };
}

templates! {
    PlantUml "plantuml" "sequence" ".puml" NEW_SEQUENCE;
    PlantUml "plantuml" "c4-context" ".puml" NEW_C4_CONTEXT;
    PlantUml "plantuml" "c4-container" ".puml" NEW_C4_CONTAINER;
    PlantUml "plantuml" "activity" ".puml" NEW_ACTIVITY;
    PlantUml "plantuml" "class" ".puml" NEW_CLASS;
    PlantUml "plantuml" "state" ".puml" NEW_STATE;
    PlantUml "plantuml" "er" ".puml" NEW_ER;
    Mermaid "mermaid" "sequence" ".mmd" NEW_SEQUENCE;
    Mermaid "mermaid" "c4-context" ".mmd" NEW_C4_CONTEXT;
    Mermaid "mermaid" "c4-container" ".mmd" NEW_C4_CONTAINER;
    Mermaid "mermaid" "flowchart" ".mmd" NEW_FLOWCHART;
    Mermaid "mermaid" "class" ".mmd" NEW_CLASS;
    Mermaid "mermaid" "state" ".mmd" NEW_STATE;
    Mermaid "mermaid" "er" ".mmd" NEW_ER;
    Structurizr "structurizr" "c4-context" ".dsl" NEW_C4_CONTEXT;
    Structurizr "structurizr" "c4-container" ".dsl" NEW_C4_CONTAINER;
}

const LABELS: [(&str, &Text); 23] = [
    ("CUSTOMER", &strings::CUSTOMER),
    ("SHOP", &strings::SHOP),
    ("WEBSITE", &strings::WEBSITE),
    ("DATABASE", &strings::DATABASE),
    ("PAYMENTS", &strings::PAYMENTS),
    ("ORDER", &strings::ORDER),
    ("PRODUCT", &strings::PRODUCT),
    ("PLACES_ORDER", &strings::PLACES_ORDER),
    ("SAVES_ORDER", &strings::SAVES_ORDER),
    ("ORDER_NUMBER", &strings::ORDER_NUMBER),
    ("TAKES_PAYMENT", &strings::TAKES_PAYMENT),
    ("CHECK_STOCK", &strings::CHECK_STOCK),
    ("IN_STOCK", &strings::IN_STOCK),
    ("YES", &strings::YES),
    ("NO", &strings::NO),
    ("SHIP", &strings::SHIP),
    ("REFUND", &strings::REFUND),
    ("PLACES", &strings::PLACES),
    ("CONTAINS", &strings::CONTAINS),
    ("NEW", &strings::NEW),
    ("PAID", &strings::PAID),
    ("SHIPPED", &strings::SHIPPED),
    ("CANCELLED", &strings::CANCELLED),
];

/// The templates as the list shows them: those of the language chosen last are the first.
pub fn list(first: Language) -> impl Iterator<Item = &'static Template> {
    let of = move |wanted: bool| ALL.iter().filter(move |t| (t.language == first) == wanted);
    of(true).chain(of(false))
}

/// The template of a command.
pub fn find(command: &str, first: Language) -> Option<&'static Template> {
    match command.strip_prefix(COMMAND)?.strip_prefix(':') {
        Some(n) => list(first).nth(n.parse().ok()?),
        None => ALL.iter().find(|t| t.command() == command),
    }
}

/// The name of a language as people write it.
pub fn name(language: Language) -> &'static str {
    match language {
        Language::Mermaid => "Mermaid",
        Language::PlantUml => "PlantUML",
        Language::Structurizr => "Structurizr",
    }
}

/// The language of the last inserted template. Kept in a file, as the last mode.
pub struct LastLanguage {
    file: Option<PathBuf>,
    pub language: Language,
}

impl LastLanguage {
    pub fn load(data_dir: Option<PathBuf>) -> Self {
        let file = data_dir.map(|d| d.join("last-diagram"));
        let text = file.as_ref().and_then(|f| std::fs::read_to_string(f).ok()).unwrap_or_default();
        let language = Language::ALL.into_iter().find(|l| l.name() == text.trim()).unwrap_or(Language::PlantUml);
        LastLanguage { file, language }
    }

    pub fn set(&mut self, language: Language) -> std::io::Result<()> {
        self.language = language;
        let Some(file) = &self.file else { return Ok(()) };
        let tmp = file.with_extension("tmp");
        std::fs::write(&tmp, language.name())?;
        std::fs::rename(&tmp, file)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commands() {
        for (n, t) in ALL.iter().enumerate() {
            assert_eq!(find(&t.command(), Language::Mermaid).map(Template::command), Some(t.command()));
            assert_eq!(find(&format!("diagram:{n}"), Language::PlantUml).map(Template::command), Some(t.command()));
        }
        for (first, order) in [
            (Language::PlantUml, [0..7, 7..14, 14..16]),
            (Language::Mermaid, [7..14, 0..7, 14..16]),
            (Language::Structurizr, [14..16, 0..7, 7..14]),
        ] {
            for (n, at) in order.into_iter().flatten().enumerate() {
                let found = find(&format!("diagram:{n}"), first).unwrap();
                assert_eq!(found.command(), ALL[at].command(), "{first:?} is the first");
            }
        }
        for id in [
            "diagram",
            "diagram:",
            "diagram:16",
            "diagram:-1",
            "diagram-mermaid",
            "diagram-mermaid-activity",
            "diagram-structurizr-class",
            "table:0",
        ] {
            assert!(find(id, Language::Mermaid).is_none(), "{id}");
        }
    }

    #[test]
    fn labels() {
        for t in &ALL {
            assert_eq!(t.text.matches('%').count() % 2, 0);
            assert!(t.labels().count() > 2, "{}", t.command());
            let text = t.text(|l| l.ru.into());
            assert!(!text.contains(['%', '\r', '`']) && !text.ends_with('\n'), "{text}");
            assert_eq!(t.text(|_| "a\"\n;%`#b".into()).lines().count(), text.lines().count(), "{}", t.command());
        }
        for (name, _) in LABELS {
            assert!(ALL.iter().any(|t| t.text.contains(&format!("%{name}%"))), "{name} is not used");
        }
        assert_eq!(plain("“a” \"b\";\r\n"), "“a” ”b”,  ");
        assert_eq!(plain("${a}\\n\\"), "$(a)/n/");
    }

    #[test]
    fn last_language_survives() {
        let dir = std::env::temp_dir().join(format!("znotes-diagram-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let load = || LastLanguage::load(Some(dir.clone()));
        assert_eq!(load().language, Language::PlantUml);
        for language in Language::ALL {
            load().set(language).unwrap();
            assert_eq!(load().language, language);
        }
        std::fs::write(dir.join("last-diagram"), "of a later version").unwrap();
        assert_eq!(load().language, Language::PlantUml);
        std::fs::remove_dir_all(dir).unwrap();
        LastLanguage::load(None).set(Language::Mermaid).unwrap();
    }
}
