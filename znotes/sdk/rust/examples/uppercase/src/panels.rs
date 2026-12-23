//! Panels of the example: a word counter in a side panel, and a split with the visible text in upper case that
//! follows the scrolling of the editor.

use objc2::rc::Retained;
use objc2::MainThreadMarker;
use objc2_app_kit::{NSAutoresizingMaskOptions, NSTextField, NSView};
use objc2_foundation::{NSPoint, NSRect, NSSize, NSString};
use std::collections::HashMap;
use znotes_plugin::*;

#[derive(Clone, Copy, PartialEq)]
enum Content {
    Words,
    Preview,
}

/// Command id, titles (ru, en), content and edge.
const COMMANDS: [(&str, &str, &str, Content, Edge); 4] = [
    ("words-right", "Счётчик слов справа", "Word Count on the Right", Content::Words, Edge::Right),
    ("words-left", "Счётчик слов слева", "Word Count on the Left", Content::Words, Edge::Left),
    ("split-right", "Сплит справа", "Split on the Right", Content::Preview, Edge::Right),
    ("split-left", "Сплит слева", "Split on the Left", Content::Preview, Edge::Left),
];

struct View {
    panel: Panel,
    content: Content,
    /// `None` until this run chose an edge: the session may have restored another one.
    edge: Option<Edge>,
    visible: bool,
    /// Created when the panel is shown for the first time.
    label: Option<Retained<NSTextField>>,
}

#[derive(Default)]
pub struct Panels {
    views: HashMap<Doc, Vec<View>>,
}

impl Panels {
    pub fn register(host: Host) -> Result<()> {
        for (id, ru, en, _, _) in COMMANDS {
            host.register_command(&Command::new(id, ru, en))?;
        }
        Ok(())
    }

    /// Both panels exist in every tab from the start (hidden, no views yet), so the session can restore them.
    pub fn attach(&mut self, doc: Doc) -> Result<()> {
        let views = [Content::Words, Content::Preview]
            .into_iter()
            .map(|c| {
                Ok(View { panel: create(doc, c, Edge::Right)?, content: c, edge: None, visible: false, label: None })
            })
            .collect::<Result<Vec<_>>>()?;
        self.views.insert(doc, views);
        Ok(())
    }

    pub fn detach(&mut self, doc: Doc) {
        self.views.remove(&doc);
    }

    /// A menu command: shows the panel at the edge, or hides it if it is there already.
    pub fn run(&mut self, id: &str, doc: Doc) -> Result<()> {
        let Some((_, _, _, content, edge)) = COMMANDS.into_iter().find(|c| c.0 == id) else {
            return Err(Error::NOT_FOUND);
        };
        let views = self.views.get_mut(&doc).ok_or(Error::PLUGIN)?;
        let view = views.iter_mut().find(|v| v.content == content).ok_or(Error::PLUGIN)?;
        if view.visible && view.edge == Some(edge) {
            return view.panel.set_visible(false);
        }
        if view.edge != Some(edge) {
            // The edge is fixed at creation: replace the panel.
            view.panel.destroy()?;
            *view = View { panel: create(doc, content, edge)?, content, edge: Some(edge), visible: false, label: None };
        }
        view.panel.set_visible(true)
    }

    pub fn visibility(&mut self, doc: Doc, panel: Panel, visible: bool) -> Result<()> {
        if let Some(v) = self.views.get_mut(&doc).and_then(|l| l.iter_mut().find(|v| v.panel == panel)) {
            v.visible = visible;
        }
        self.refresh(doc, true)
    }

    /// Updates the visible panel. `text_changed`: otherwise only the scroll position changed.
    pub fn refresh(&mut self, doc: Doc, text_changed: bool) -> Result<()> {
        let Some(v) = self.views.get_mut(&doc).and_then(|l| l.iter_mut().find(|v| v.visible)) else {
            return Ok(());
        };
        let text = match v.content {
            Content::Words if !text_changed => return Ok(()),
            Content::Words => format!("Слов: {}", doc.text()?.0.split_whitespace().count()),
            Content::Preview => doc.text_range(doc.visible_range()?)?.to_uppercase(),
        };
        if v.label.is_none() {
            v.label = v.panel.view().and_then(|container| make_label(&container));
        }
        if let Some(label) = &v.label {
            label.setStringValue(&NSString::from_str(&text));
        }
        Ok(())
    }
}

fn create(doc: Doc, content: Content, edge: Edge) -> Result<Panel> {
    let desc = match content {
        Content::Words => PanelDesc::side("words", "Счётчик слов"),
        Content::Preview => PanelDesc::split("preview", "Верхний регистр"),
    };
    doc.create_panel(&desc.edge(edge))
}

/// A wrapping label that fills the container.
fn make_label(container: &NSView) -> Option<Retained<NSTextField>> {
    let mtm = MainThreadMarker::new()?;
    let label = NSTextField::wrappingLabelWithString(&NSString::from_str(""), mtm);
    let size = container.bounds().size;
    label.setFrame(NSRect::new(
        NSPoint::new(8.0, 8.0),
        NSSize::new((size.width - 16.0).max(0.0), (size.height - 16.0).max(0.0)),
    ));
    label.setAutoresizingMask(
        NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
    );
    container.addSubview(&label);
    Some(label)
}
