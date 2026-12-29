//! Panels next to the text of a tab or in its place (docs/plugins/api.md, "Панели").

use crate::{sys, zstr, Doc, Error, Host, Result};
use core::ffi::c_void;
use core::ptr::NonNull;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PanelKind {
    /// A narrow side panel.
    Side = 0,
    /// Shares the width with the text: half by default.
    Split = 1,
    /// In place of the text; `edge` and `size` mean nothing. An older znotes answers [`Error::UNSUPPORTED`]; ask
    /// `has_capability("panels.cover")`.
    Cover = 2,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Edge {
    Right = 0,
    Left = 1,
}

/// What [`Doc::create_panel`] creates.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PanelDesc<'a> {
    pub kind: PanelKind,
    pub edge: Edge,
    /// Width in points; 0 = the host's default.
    pub size: f64,
    /// Stable id inside the plugin: the session finds the panel by it.
    pub id: &'a str,
    pub title: &'a str,
}

impl<'a> PanelDesc<'a> {
    pub fn side(id: &'a str, title: &'a str) -> Self {
        PanelDesc { kind: PanelKind::Side, edge: Edge::Right, size: 0.0, id, title }
    }
    pub fn split(id: &'a str, title: &'a str) -> Self {
        PanelDesc { kind: PanelKind::Split, ..Self::side(id, title) }
    }
    pub fn cover(id: &'a str, title: &'a str) -> Self {
        PanelDesc { kind: PanelKind::Cover, ..Self::side(id, title) }
    }
    pub fn edge(mut self, edge: Edge) -> Self {
        self.edge = edge;
        self
    }
    pub fn size(mut self, points: f64) -> Self {
        self.size = points;
        self
    }
}

/// A panel of one tab. The handle becomes stale ([`Error::STALE`]) when the panel is destroyed, the tab closes or the
/// plugin is detached from it.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct Panel {
    host: Host,
    handle: sys::ZnPanel,
}

impl core::fmt::Debug for Panel {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        write!(f, "Panel({})", self.handle)
    }
}

impl Doc {
    /// Creates a hidden panel; if the session remembers a visible panel with this id, it is shown with the edge and
    /// width the user left. [`Error::CONFLICT`]: the tab already has a live panel with this id.
    pub fn create_panel(&self, desc: &PanelDesc<'_>) -> Result<Panel> {
        if desc.kind == PanelKind::Cover && !self.host.has_capability("panels.cover") {
            return Err(Error::UNSUPPORTED);
        }
        let d = sys::ZnPanelDesc {
            struct_size: core::mem::size_of::<sys::ZnPanelDesc>() as u32,
            kind: desc.kind as u32,
            edge: desc.edge as u32,
            reserved: 0,
            size: desc.size,
            id: zstr(desc.id),
            title: zstr(desc.title),
        };
        let mut handle: sys::ZnPanel = 0;
        Error::check(call!(self.host.api, panel_create(self.host.me, self.handle, &d, &mut handle)))?;
        Ok(Panel { host: self.host, handle })
    }
}

impl Panel {
    pub(crate) fn new(host: Host, handle: sys::ZnPanel) -> Self {
        Panel { host, handle }
    }

    pub fn handle(&self) -> sys::ZnPanel {
        self.handle
    }

    /// Shows or hides the panel. Showing hides the panel that was visible in its place: next to the text, or
    /// over it ([`PanelKind::Cover`]).
    pub fn set_visible(&self, visible: bool) -> Result<()> {
        Error::check(call!(self.host.api, panel_set_visible(self.host.me, self.handle, visible)))
    }

    /// Removes the panel and what the session remembers about it (not from `deinit`: there the session keeps it).
    pub fn destroy(&self) -> Result<()> {
        Error::check(call!(self.host.api, panel_destroy(self.host.me, self.handle)))
    }

    /// The container `NSView*`, owned by the host: add and remove subviews, never release it. `None` when the handle
    /// is stale or off the main thread. With the `appkit` feature, `view()` returns a typed `NSView`.
    pub fn native_view(&self) -> Option<NonNull<c_void>> {
        let f = self.host.api.panel_native_view?;
        // SAFETY: host functions follow the ABI contract documented in znotes_plugin.h.
        NonNull::new(unsafe { f(self.host.me, self.handle) })
    }
}

/// The crates behind [`Panel::view`], so that a plugin uses the same versions.
#[cfg(feature = "appkit")]
pub mod appkit {
    pub use objc2;
    pub use objc2_app_kit;

    use objc2::rc::Retained;
    use objc2_app_kit::NSView;

    impl From<Retained<NSView>> for crate::WidgetView {
        fn from(view: Retained<NSView>) -> Self {
            // SAFETY: `into_raw` gives a live view and the reference that znotes takes over.
            unsafe { crate::WidgetView::from_raw(super::NonNull::new_unchecked(Retained::into_raw(view).cast())) }
        }
    }

    impl super::Panel {
        /// The container view. Its owner is the host: drop your reference on [`crate::Event::PanelDestroyed`].
        pub fn view(&self) -> Option<Retained<NSView>> {
            let p = self.native_view()?;
            // SAFETY: the host returns a live NSView, and only on the main thread.
            unsafe { Retained::retain(p.as_ptr().cast::<NSView>()) }
        }
    }
}
