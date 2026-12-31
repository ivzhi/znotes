//! The window that shows one diagram large.
//!
//! As in view.rs, AppKit calls the handlers directly: they only put an `Event` into the main queue, or close the window.

use crate::diagram_block::mouse;
use crate::diagram_sheet::{action, is_dark, Emit, Event, List, Sheet, Shot, ViewList, Zoom};
use crate::diagram_wire::{Drawing, Part, Spot};
use crate::figures::Act;
use crate::strings;
use crate::view::{document_window, guarded};
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Bool, ProtocolObject};
use objc2::{define_class, msg_send, DefinedClass, MainThreadMarker, MainThreadOnly, Message};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::sync::Arc;
use znotes_plugin::Host;

const BAR: f64 = 36.0;

/// What a key does with Command.
fn shortcut(key: &str) -> Option<Option<Event>> {
    match key {
        "=" | "+" => Some(Some(Event::Zoom(Zoom::In))),
        "-" => Some(Some(Event::Zoom(Zoom::Out))),
        "0" => Some(Some(Event::Zoom(Zoom::Fit))),
        "c" => Some(Some(Event::Act(Act::Copy))),
        "s" => Some(Some(Event::Act(Act::Save))),
        "l" => Some(Some(Event::List)),
        // Closes this window, not the tab behind it.
        "w" => Some(None),
        _ => None,
    }
}

struct Keys {
    host: Host,
    emit: Emit,
}

define_class!(
    /// The window. Its keys come before those of the menu of the app.
    #[unsafe(super(NSPanel))]
    #[thread_kind = MainThreadOnly]
    #[name = "ZNMarkdownDiagramWindow"]
    #[ivars = Keys]
    struct Window;

    impl Window {
        #[unsafe(method(performKeyEquivalent:))]
        fn key_equivalent(&self, event: &NSEvent) -> Bool {
            let flags = event.modifierFlags();
            let others = NSEventModifierFlags::Control | NSEventModifierFlags::Option;
            if flags.contains(NSEventModifierFlags::Command) && !flags.intersects(others) {
                let key = event.characters().map(|k| k.to_string().to_lowercase()).unwrap_or_default();
                if let Some(what) = shortcut(&key) {
                    guarded(self.ivars().host, || match what {
                        Some(e) => (self.ivars().emit)(e),
                        None => self.close(),
                    });
                    return Bool::YES;
                }
            }
            unsafe { msg_send![super(self), performKeyEquivalent: event] }
        }

        /// Esc.
        #[unsafe(method(cancelOperation:))]
        fn cancel(&self, _sender: Option<&AnyObject>) {
            self.close();
        }
    }
);

pub struct LargeView {
    window: Retained<Window>,
    sheet: Sheet,
    views: ViewList,
    percent: Retained<NSTextField>,
    note: Retained<NSTextField>,
    /// How many times the window has come forward, for tests.
    raised: u32,
}

impl LargeView {
    pub fn new(host: Host, emit: Emit) -> Option<LargeView> {
        let mtm = MainThreadMarker::new()?;
        let parent = document_window(mtm).map(|w| w.frame());
        let parent = parent.unwrap_or_else(|| NSRect::new(NSPoint::new(100.0, 100.0), NSSize::new(1000.0, 700.0)));
        let size = NSSize::new((parent.size.width * 0.85).max(520.0), (parent.size.height * 0.85).max(360.0));
        let origin = NSPoint::new(
            parent.origin.x + (parent.size.width - size.width) / 2.0,
            parent.origin.y + (parent.size.height - size.height) / 2.0,
        );
        let style = NSWindowStyleMask::Titled | NSWindowStyleMask::Closable | NSWindowStyleMask::Resizable;
        let window = Window::alloc(mtm).set_ivars(Keys { host, emit: emit.clone() });
        let window: Retained<Window> = unsafe {
            msg_send![super(window), initWithContentRect: NSRect::new(origin, size), styleMask: style,
                backing: NSBackingStoreType::Buffered, defer: false]
        };
        // SAFETY: the window is owned here, closing must not free it.
        unsafe { window.setReleasedWhenClosed(false) };
        window.setHidesOnDeactivate(false);
        window.setRestorable(false);
        window.setMinSize(NSSize::new(520.0, 240.0));

        let sheet = Sheet::new(host, emit, false, mtm);
        let content = NSView::new(mtm);
        content.setFrame(NSRect::new(NSPoint::ZERO, size));
        window.setContentView(Some(&content));
        let scroll = sheet.view();
        scroll.setFrame(NSRect::new(NSPoint::ZERO, NSSize::new(size.width, size.height - BAR)));
        scroll.setAutoresizingMask(
            NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
        );
        content.addSubview(scroll);

        let bar = NSStackView::new(mtm);
        bar.setSpacing(8.0);
        bar.setEdgeInsets(NSEdgeInsets { top: 0.0, left: 10.0, bottom: 0.0, right: 10.0 });
        bar.setFrame(NSRect::new(NSPoint::new(0.0, size.height - BAR), NSSize::new(size.width, BAR)));
        bar.setAutoresizingMask(
            NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewMinYMargin,
        );
        let views = ViewList::new(host, sheet.canvas());
        let popup = views.view();
        popup.setToolTip(Some(&NSString::from_str(&format!("{} (⌘L)", strings::CHOOSE_VIEW.get(host)))));
        // A long name must not push the buttons out of the window.
        popup.setContentCompressionResistancePriority_forOrientation(200.0, NSLayoutConstraintOrientation::Horizontal);
        bar.addArrangedSubview(popup);
        for act in [Act::Out, Act::In, Act::Fit, Act::Copy, Act::Save, Act::SaveSvg] {
            let target: &AnyObject = sheet.canvas();
            let title = NSString::from_str(&act.title().get(host));
            // SAFETY: the canvas takes these actions and lives as long as the window.
            let b = unsafe { NSButton::buttonWithTitle_target_action(&title, Some(target), Some(action(act)), mtm) };
            b.setControlSize(NSControlSize::Small);
            bar.addArrangedSubview(&b);
        }
        let text = || {
            let label = NSTextField::labelWithString(ns_string!(""), mtm);
            label.setFont(Some(&NSFont::systemFontOfSize(NSFont::smallSystemFontSize())));
            label.setTextColor(Some(&NSColor::secondaryLabelColor()));
            label.setContentCompressionResistancePriority_forOrientation(
                200.0,
                NSLayoutConstraintOrientation::Horizontal,
            );
            label.setLineBreakMode(NSLineBreakMode::ByTruncatingTail);
            bar.addArrangedSubview(&label);
            label
        };
        let (percent, note) = (text(), text());
        content.addSubview(&bar);

        window.setDelegate(Some(ProtocolObject::from_ref(sheet.canvas())));
        window.makeFirstResponder(Some(sheet.canvas()));
        Some(LargeView { window, sheet, views, percent, note, raised: 0 })
    }

    /// `again`: the same diagram drawn anew, its place and zoom stay.
    /// `front`: the window comes forward and takes the keyboard.
    pub fn show(&mut self, drawing: Arc<Drawing>, label: &str, again: bool, front: bool) {
        let title = NSString::from_str(label);
        self.window.setTitle(&title);
        self.note.setStringValue(ns_string!(""));
        self.sheet.fitted |= !again;
        self.sheet.show(drawing, label, false);
        if front {
            self.raised += 1;
            self.window.makeKeyAndOrderFront(None);
        }
        self.moved();
    }

    /// The views of the text, above the diagram.
    pub fn list(&mut self, list: List) {
        self.views.fill(list, true);
    }

    /// Nothing is drawn of what is chosen now.
    pub fn clear(&mut self, title: &str) {
        self.window.setTitle(&NSString::from_str(title));
        self.sheet.clear();
        self.percent.setStringValue(ns_string!(""));
    }

    pub fn open_list(&self, test: bool) {
        self.views.open(test);
    }

    pub fn view_at(&self, turn: isize, number: usize) -> Option<u64> {
        self.views.view_at(turn, number)
    }

    /// Tests: as if the user took this item of the list.
    pub fn take_view(&self, number: usize) {
        self.views.take(number);
    }

    pub fn window(&self) -> Retained<NSWindow> {
        let window: &NSWindow = &self.window;
        window.retain()
    }

    pub fn is_open(&self) -> bool {
        self.window.isVisible()
    }

    pub fn is_dark(&self) -> bool {
        is_dark(self.sheet.canvas())
    }

    pub fn say(&self, text: &str) {
        self.note.setStringValue(&NSString::from_str(text));
        // SAFETY: VoiceOver reads the message; a constant of AppKit and a string.
        unsafe {
            let info = NSDictionary::from_retained_objects(
                &[NSAccessibilityAnnouncementKey],
                &[Retained::<AnyObject>::from(NSString::from_str(text))],
            );
            NSAccessibilityPostNotificationWithUserInfo(
                &self.window,
                NSAccessibilityAnnouncementRequestedNotification,
                Some(&info),
            );
        }
    }

    pub fn zoom(&mut self, to: Zoom) {
        self.sheet.zoom(to);
        self.tell_zoom();
    }

    /// Scrolled or resized.
    pub fn moved(&mut self) {
        self.sheet.moved();
        self.tell_zoom();
    }

    fn tell_zoom(&self) {
        self.percent.setStringValue(&NSString::from_str(&format!("{} %", self.sheet.percent())));
    }

    /// What has to be drawn now; `None`: the pixels are there, or some are on their way.
    pub fn next_part(&mut self) -> Option<(u64, Part)> {
        self.sheet.next_part()
    }

    /// What the diagram has at a point of the window.
    pub fn spot(&self, at: NSPoint) -> Option<Spot> {
        self.sheet.spot(at)
    }

    /// Tests: a click. The place is as in `Sheet::window_point`.
    pub fn click(&self, x: f64, y: f64) {
        let at = self.sheet.window_point(x, y);
        if let Some(event) = mouse(&self.window, NSEventType::LeftMouseDown, at) {
            self.sheet.canvas().mouseDown(&event);
        }
    }

    /// The pixels of a request, or `None` if there are none.
    pub fn tile(&mut self, serial: u64, pixels: Option<Shot>) {
        self.sheet.tile(serial, pixels);
    }

    /// Tests: zoom, sizes and pixels, as JSON.
    pub fn state(&self) -> String {
        let views = self.views.state();
        format!("\"open\":{},{},\"raised\":{},{views}", self.is_open(), self.sheet.state(), self.raised)
    }

    pub fn title(&self) -> String {
        self.window.title().to_string()
    }

    /// Tests: a key as the keyboard sends it.
    pub fn key(&self, key: &str) {
        let (characters, flags, code) = match key.strip_prefix("cmd ") {
            Some(k) => (k, NSEventModifierFlags::Command, 0),
            None => ("\u{1b}", NSEventModifierFlags::empty(), 53),
        };
        let characters = NSString::from_str(characters);
        let event = NSEvent::keyEventWithType_location_modifierFlags_timestamp_windowNumber_context_characters_charactersIgnoringModifiers_isARepeat_keyCode(
            NSEventType::KeyDown, NSPoint::ZERO, flags, 0.0, self.window.windowNumber(), None, &characters, &characters, false, code,
        );
        let Some(event) = event else { return };
        if code == 53 {
            self.window.sendEvent(&event);
        } else {
            self.window.performKeyEquivalent(&event);
        }
    }
}

impl Drop for LargeView {
    fn drop(&mut self) {
        self.window.setDelegate(None);
        self.window.close();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys() {
        assert_eq!(shortcut("="), Some(Some(Event::Zoom(Zoom::In))));
        assert_eq!(shortcut("0"), Some(Some(Event::Zoom(Zoom::Fit))));
        assert_eq!(shortcut("w"), Some(None));
        assert_eq!(shortcut("q"), None);
    }
}
