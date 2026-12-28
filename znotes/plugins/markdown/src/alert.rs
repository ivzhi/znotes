//! Alerts of GitHub: a quote that starts with `[!NOTE]` or one of four other names.

use crate::strings::{self, Text};
use comrak::nodes::AlertType;
use znotes_plugin::sys::{ZN_COLOR_ERROR, ZN_COLOR_IMPORTANT, ZN_COLOR_LINK, ZN_COLOR_SUCCESS, ZN_COLOR_WARNING};
use znotes_plugin::ColorToken;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Alert {
    Note,
    Tip,
    Important,
    Warning,
    Caution,
}

impl Alert {
    pub const ALL: [Alert; 5] = [Alert::Note, Alert::Tip, Alert::Important, Alert::Warning, Alert::Caution];

    pub fn new(kind: AlertType) -> Alert {
        match kind {
            AlertType::Tip => Alert::Tip,
            AlertType::Important => Alert::Important,
            AlertType::Warning => Alert::Warning,
            AlertType::Caution => Alert::Caution,
            _ => Alert::Note,
        }
    }

    /// Of `data-alert` in the page, which knows only these.
    pub fn name(self) -> &'static str {
        match self {
            Alert::Note => "note",
            Alert::Tip => "tip",
            Alert::Important => "important",
            Alert::Warning => "warning",
            Alert::Caution => "caution",
        }
    }

    pub fn label(self) -> &'static Text {
        match self {
            Alert::Note => &strings::ALERT_NOTE,
            Alert::Tip => &strings::ALERT_TIP,
            Alert::Important => &strings::ALERT_IMPORTANT,
            Alert::Warning => &strings::ALERT_WARNING,
            Alert::Caution => &strings::ALERT_CAUTION,
        }
    }

    pub fn color(self) -> ColorToken {
        match self {
            Alert::Note => ZN_COLOR_LINK,
            Alert::Tip => ZN_COLOR_SUCCESS,
            Alert::Important => ZN_COLOR_IMPORTANT,
            Alert::Warning => ZN_COLOR_WARNING,
            Alert::Caution => ZN_COLOR_ERROR,
        }
    }

    /// How long `[!NOTE]` is at the start of a text. `None`: it is not there.
    pub fn mark(self, text: &str) -> Option<usize> {
        let name = self.name();
        let mark = text.get(..name.len() + 3)?;
        let inside = mark.strip_prefix("[!")?.strip_suffix(']')?;
        inside.eq_ignore_ascii_case(name).then_some(mark.len())
    }
}
