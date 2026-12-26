//! Example plugin: "Plugins › Uppercase › В верхний регистр" and a toolbar button.
//! Uppercases every range of the selection (multi and block selections included) as one Undo step.
//! Also shows panels next to the text (`panels.rs`): a word counter and a split, on either side. And decorates the text
//! (`marks.rs`): `TODO` stands out, `**bold**` shows its `**` only on the line of the cursor.
//!
//! No shortcut by default. The user can set one in the plugin manager (setting `shortcut`, e.g.
//! `ctrl+option+cmd+u`); it applies right away. A shortcut taken by znotes or another plugin is dropped
//! (the manager shows the conflict); a malformed one is ignored with a warning in the log.

mod marks;
mod panels;

use panels::Panels;
use std::borrow::Cow;
use znotes_plugin::*;

struct Uppercase {
    panels: Panels,
}

const COMMAND: &str = "upper";

/// In the language of the interface: any languages, not only the two of `Command::new`.
fn title(host: Host) -> Cow<'static, str> {
    host.text(&[("en", "Uppercase"), ("ru", "В верхний регистр"), ("es", "Mayúsculas")])
}

fn register(host: Host) -> Result<()> {
    let shortcut = host.setting_string("shortcut").unwrap_or_default();
    let shortcut = shortcut.trim();
    let title = title(host);
    let cmd = Command::titled(COMMAND, &title);
    if shortcut.is_empty() {
        return host.register_command(&cmd);
    }
    match host.register_command(&cmd.shortcut(shortcut)) {
        Err(Error::INVALID_ARG) => {
            host.log(LogLevel::Warn, &format!("shortcut \"{shortcut}\" is not valid; the command has no shortcut"));
            host.register_command(&cmd)
        }
        other => other,
    }
}

impl Plugin for Uppercase {
    fn init(host: Host) -> Result<Self> {
        register(host)?;
        Panels::register(host)?;
        host.set_toolbar(
            None,
            &[ToolbarItem::button("upper-button", &title(host), COMMAND).symbol("textformat.size.larger")],
        )?;
        Ok(Uppercase { panels: Panels::default() })
    }

    fn on_event(&mut self, host: Host, event: Event<'_>) -> Result<()> {
        match event {
            Event::DocAttached(doc) => {
                marks::decorate(doc)?;
                self.panels.attach(doc)
            }
            Event::DocDetached(doc) => {
                self.panels.detach(doc);
                Ok(())
            }
            Event::PanelVisibility { doc, panel, visible } => self.panels.visibility(doc, panel, visible),
            Event::TextChanged { doc, .. } => {
                marks::decorate(doc)?;
                self.panels.refresh(doc, true)
            }
            // A new width wraps the text anew: other lines are visible.
            Event::Scroll(doc) | Event::PanelResized { doc, .. } => self.panels.refresh(doc, false),
            Event::SettingsChanged { key } if key.is_empty() || key == "shortcut" => {
                match host.unregister_command(COMMAND) {
                    Ok(()) | Err(Error::NOT_FOUND) => {}
                    Err(e) => return Err(e),
                }
                register(host)
            }
            _ => Ok(()),
        }
    }

    fn on_command(&mut self, host: Host, id: &str, doc: Option<Doc>) -> Result<()> {
        match (id, doc) {
            (COMMAND, Some(doc)) => uppercase(doc, &title(host)),
            (_, Some(doc)) => self.panels.run(id, doc),
            _ => Err(Error::PLUGIN),
        }
    }
}

fn uppercase(doc: Doc, undo_name: &str) -> Result<()> {
    // The text cannot change between reading and applying (both run on the main thread inside this call),
    // but retrying on STALE_REV is the pattern for code that reads in one call and edits in another.
    for _ in 0..2 {
        let rev = doc.info()?.rev;
        let sel = doc.selection()?;
        let mut edits = Vec::new();
        for r in sel.ranges.iter().filter(|r| !r.is_empty()) {
            let text = doc.text_range(*r)?;
            let upper = text.to_uppercase();
            if upper != text {
                edits.push(Edit::new(*r, upper));
            }
        }
        if edits.is_empty() {
            return Err(Error::PLUGIN); // nothing to do
        }
        match doc.apply_edits(rev, &edits, undo_name) {
            Err(Error::STALE_REV) => continue,
            other => return other,
        }
    }
    Err(Error::STALE_REV)
}

znotes_plugin!(Uppercase);
