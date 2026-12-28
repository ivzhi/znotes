//! The window that shows one diagram large. Only the part of it that is on the screen has pixels, at the zoom of the
//! moment: a huge diagram does not take its whole memory.
//!
//! As in view.rs, AppKit calls the handlers directly: they only put an `Event` into the main queue, or draw what is there.

use crate::diagram_wire::{Backing, Drawing, Part, MOST_PIXELS};
use crate::figures::Act;
use crate::raster::Raster;
use crate::view::{document_window, guarded};
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Bool, NSObjectProtocol, ProtocolObject, Sel};
use objc2::{define_class, msg_send, sel, AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly, Message};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;
use znotes_plugin::Host;

const LARGEST_ZOOM: f64 = 4.0;
const SMALLEST_ZOOM: f64 = 0.25;
const STEP: f64 = 1.25;
/// Around the visible part, in points of the screen: a short scroll shows nothing empty.
const AROUND: f64 = 128.0;
/// Of an arrow key.
const LINE: f64 = 40.0;
const BAR: f64 = 36.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Zoom {
    In,
    Out,
    Fit,
    /// Times as much: a pinch on the trackpad.
    By(f64),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Event {
    /// Scrolled, or the window has another size.
    Moved,
    Zoom(Zoom),
    /// The colors of the system have changed.
    Theme,
    /// Copy or save.
    Act(Act),
    Closed,
}

pub type Emit = Rc<dyn Fn(Event)>;

/// What a key does with Command.
fn shortcut(key: &str) -> Option<Option<Event>> {
    match key {
        "=" | "+" => Some(Some(Event::Zoom(Zoom::In))),
        "-" => Some(Some(Event::Zoom(Zoom::Out))),
        "0" => Some(Some(Event::Zoom(Zoom::Fit))),
        "c" => Some(Some(Event::Act(Act::Copy))),
        "s" => Some(Some(Event::Act(Act::Save))),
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

struct Ivars {
    host: Host,
    emit: Emit,
    /// The pixels there are, and where they stand.
    tile: RefCell<Option<(Retained<NSImage>, NSRect)>>,
    /// Where the diagram stands, and what is behind it.
    picture: Cell<NSRect>,
    back: Cell<[u8; 4]>,
}

define_class!(
    /// The scrolled view with the diagram. Also the target of the buttons and the delegate of the window.
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[name = "ZNMarkdownDiagram"]
    #[ivars = Ivars]
    struct Canvas;

    unsafe impl NSObjectProtocol for Canvas {}

    unsafe impl NSWindowDelegate for Canvas {
        #[unsafe(method(windowWillClose:))]
        fn closing(&self, _: &NSNotification) {
            self.send(Event::Closed);
        }
    }

    impl Canvas {
        #[unsafe(method(isFlipped))]
        fn flipped(&self) -> bool {
            true
        }

        #[unsafe(method(acceptsFirstResponder))]
        fn accepts(&self) -> bool {
            true
        }

        #[unsafe(method(drawRect:))]
        fn draw(&self, dirty: NSRect) {
            let [r, g, b, _] = self.ivars().back.get().map(|c| f64::from(c) / 255.0);
            NSColor::colorWithSRGBRed_green_blue_alpha(r, g, b, 1.0).setFill();
            NSRectFill(dirty);
            if let Some((image, place)) = &*self.ivars().tile.borrow() {
                // SAFETY: no hints.
                unsafe {
                    image.drawInRect_fromRect_operation_fraction_respectFlipped_hints(
                        *place,
                        NSRect::ZERO,
                        NSCompositingOperation::SourceOver,
                        1.0,
                        true,
                        None,
                    )
                };
            }
        }

        #[unsafe(method(keyDown:))]
        fn key_down(&self, event: &NSEvent) {
            // The arrows of the keyboard, as AppKit names them.
            let by = match event.characters().and_then(|k| k.to_string().chars().next()) {
                Some('\u{f700}') => (0.0, -LINE),
                Some('\u{f701}') => (0.0, LINE),
                Some('\u{f702}') => (-LINE, 0.0),
                Some('\u{f703}') => (LINE, 0.0),
                _ => return unsafe { msg_send![super(self), keyDown: event] },
            };
            let visible = self.visibleRect();
            self.scrollPoint(NSPoint::new(visible.origin.x + by.0, visible.origin.y + by.1));
        }

        #[unsafe(method(magnifyWithEvent:))]
        fn magnify(&self, event: &NSEvent) {
            self.send(Event::Zoom(Zoom::By(1.0 + event.magnification())));
        }

        #[unsafe(method(viewDidChangeEffectiveAppearance))]
        fn appearance(&self) {
            self.send(Event::Theme);
        }

        #[unsafe(method(viewDidChangeBackingProperties))]
        fn backing(&self) {
            self.send(Event::Moved);
        }

        #[unsafe(method(moved:))]
        fn moved(&self, _: &NSNotification) {
            self.send(Event::Moved);
        }

        #[unsafe(method(bigger:))]
        fn bigger(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Zoom(Zoom::In));
        }

        #[unsafe(method(smaller:))]
        fn smaller(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Zoom(Zoom::Out));
        }

        #[unsafe(method(fit:))]
        fn fit(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Zoom(Zoom::Fit));
        }

        #[unsafe(method(copyPicture:))]
        fn copy_picture(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Act(Act::Copy));
        }

        #[unsafe(method(savePicture:))]
        fn save_picture(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Act(Act::Save));
        }
    }
);

impl Canvas {
    fn send(&self, event: Event) {
        guarded(self.ivars().host, || (self.ivars().emit)(event));
    }
}

/// A part that has been asked for or is shown: in points of the diagram, with pixels in a point.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Tile {
    area: [f64; 4],
    scale: f64,
}

pub struct LargeView {
    window: Retained<Window>,
    scroll: Retained<NSScrollView>,
    canvas: Retained<Canvas>,
    percent: Retained<NSTextField>,
    note: Retained<NSTextField>,
    drawing: Option<Arc<Drawing>>,
    zoom: f64,
    /// The zoom follows the size of the window.
    fitted: bool,
    shown: Option<Tile>,
    asked: Option<(u64, Tile)>,
    /// Of requests; the pixels of an older picture are not for this one.
    serial: u64,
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

        let ivars =
            Ivars { host, emit, tile: RefCell::default(), picture: Cell::new(NSRect::ZERO), back: Cell::new([255; 4]) };
        let canvas: Retained<Canvas> = unsafe { msg_send![super(Canvas::alloc(mtm).set_ivars(ivars)), init] };
        canvas.setAccessibilityElement(true);
        // SAFETY: a constant of AppKit.
        canvas.setAccessibilityRole(Some(unsafe { NSAccessibilityImageRole }));

        let content = NSView::new(mtm);
        content.setFrame(NSRect::new(NSPoint::ZERO, size));
        window.setContentView(Some(&content));
        let scroll = NSScrollView::new(mtm);
        scroll.setFrame(NSRect::new(NSPoint::ZERO, NSSize::new(size.width, size.height - BAR)));
        scroll.setAutoresizingMask(
            NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
        );
        scroll.setHasVerticalScroller(true);
        scroll.setHasHorizontalScroller(true);
        scroll.setAutohidesScrollers(true);
        scroll.setDocumentView(Some(&canvas));
        content.addSubview(&scroll);

        let bar = NSStackView::new(mtm);
        bar.setSpacing(8.0);
        bar.setEdgeInsets(NSEdgeInsets { top: 0.0, left: 10.0, bottom: 0.0, right: 10.0 });
        bar.setFrame(NSRect::new(NSPoint::new(0.0, size.height - BAR), NSSize::new(size.width, BAR)));
        bar.setAutoresizingMask(
            NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewMinYMargin,
        );
        let button = |act: Act, action: Sel| {
            let target: &AnyObject = &canvas;
            let title = NSString::from_str(&act.title().get(host));
            // SAFETY: the canvas takes these actions and lives as long as the window.
            let b = unsafe { NSButton::buttonWithTitle_target_action(&title, Some(target), Some(action), mtm) };
            b.setControlSize(NSControlSize::Small);
            bar.addArrangedSubview(&b);
        };
        button(Act::Out, sel!(smaller:));
        button(Act::In, sel!(bigger:));
        button(Act::Fit, sel!(fit:));
        button(Act::Copy, sel!(copyPicture:));
        button(Act::Save, sel!(savePicture:));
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

        window.setDelegate(Some(ProtocolObject::from_ref(&*canvas)));
        let clip = scroll.contentView();
        clip.setPostsBoundsChangedNotifications(true);
        clip.setPostsFrameChangedNotifications(true);
        let centre = NSNotificationCenter::defaultCenter();
        // SAFETY: `moved:` takes a notification; the observer is removed before the canvas goes.
        unsafe {
            for name in [NSViewBoundsDidChangeNotification, NSViewFrameDidChangeNotification] {
                centre.addObserver_selector_name_object(&canvas, sel!(moved:), Some(name), Some(&clip));
            }
        }
        window.makeFirstResponder(Some(&canvas));
        Some(LargeView {
            window,
            scroll,
            canvas,
            percent,
            note,
            drawing: None,
            zoom: 1.0,
            fitted: true,
            shown: None,
            asked: None,
            serial: 0,
            raised: 0,
        })
    }

    /// `again`: the same diagram drawn anew, its place and zoom stay.
    /// `front`: the window comes forward and takes the keyboard.
    pub fn show(&mut self, drawing: Arc<Drawing>, label: &str, again: bool, front: bool) {
        let title = NSString::from_str(label);
        self.window.setTitle(&title);
        self.canvas.setAccessibilityLabel(Some(&title));
        self.note.setStringValue(ns_string!(""));
        let dark = match drawing.backing {
            Backing::App => self.is_dark(),
            Backing::Light => false,
            Backing::Dark => true,
        };
        self.canvas.ivars().back.set(if dark { [30, 30, 30, 255] } else { [255; 4] });
        self.drawing = Some(drawing);
        self.serial += 1;
        self.shown = None;
        self.asked = None;
        self.canvas.ivars().tile.replace(None);
        self.fitted |= !again;
        if front {
            self.raised += 1;
            self.window.makeKeyAndOrderFront(None);
        }
        self.moved();
    }

    pub fn window(&self) -> Retained<NSWindow> {
        let window: &NSWindow = &self.window;
        window.retain()
    }

    pub fn is_open(&self) -> bool {
        self.window.isVisible()
    }

    pub fn is_dark(&self) -> bool {
        // SAFETY: constants of AppKit.
        let names = unsafe { [NSAppearanceNameAqua, NSAppearanceNameDarkAqua] };
        let names = NSArray::from_slice(&names);
        let best = self.canvas.effectiveAppearance().bestMatchFromAppearancesWithNames(&names);
        best.is_some_and(|b| b.to_string().contains("Dark"))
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
        let fit = self.fit();
        let next = match to {
            Zoom::In => self.zoom * STEP,
            Zoom::Out => self.zoom / STEP,
            Zoom::Fit => fit,
            Zoom::By(times) => self.zoom * times,
        };
        let next = next.clamp(fit.min(SMALLEST_ZOOM), LARGEST_ZOOM);
        self.fitted = to == Zoom::Fit;
        self.place(next);
    }

    /// Scrolled or resized.
    pub fn moved(&mut self) {
        let zoom = if self.fitted { self.fit() } else { self.zoom };
        self.place(zoom);
    }

    /// The zoom that shows everything, not above the size of the diagram.
    fn fit(&self) -> f64 {
        let Some(d) = &self.drawing else { return 1.0 };
        let room = self.scroll.frame().size;
        (room.width / d.size.0).min(room.height / d.size.1).clamp(1e-4, 1.0)
    }

    /// Lays the diagram out at this zoom: in the middle if it is smaller than the window. The middle of the window stays.
    fn place(&mut self, zoom: f64) {
        let Some(d) = &self.drawing else { return };
        let clip = self.scroll.contentView();
        let (old, room) = (self.canvas.ivars().picture.get(), clip.bounds());
        let changed = zoom != self.zoom;
        let middle = |start: f64, length: f64, from: f64| (start + length / 2.0 - from) / self.zoom;
        let centre = (
            middle(room.origin.x, room.size.width, old.origin.x),
            middle(room.origin.y, room.size.height, old.origin.y),
        );
        self.zoom = zoom;
        let size = NSSize::new(d.size.0 * zoom, d.size.1 * zoom);
        let all = NSSize::new(size.width.max(room.size.width), size.height.max(room.size.height));
        let origin = NSPoint::new((all.width - size.width) / 2.0, (all.height - size.height) / 2.0);
        let picture = NSRect::new(origin, size);
        if picture != old || self.canvas.frame().size != all {
            self.canvas.ivars().picture.set(picture);
            self.canvas.setFrameSize(all);
            if let Some((_, at)) = &mut *self.canvas.ivars().tile.borrow_mut() {
                // Stretched until the sharp pixels come.
                if let Some(t) = self.shown {
                    *at = stand(picture, zoom, t.area);
                }
            }
            if changed && old.size.width > 0.0 {
                let at = |c: f64, from: f64, length: f64, most: f64| (from + c * zoom - length / 2.0).clamp(0.0, most);
                self.canvas.scrollPoint(NSPoint::new(
                    at(centre.0, origin.x, room.size.width, all.width - room.size.width),
                    at(centre.1, origin.y, room.size.height, all.height - room.size.height),
                ));
            }
            self.canvas.setNeedsDisplay(true);
        }
        self.percent.setStringValue(&NSString::from_str(&format!("{} %", (zoom * 100.0).round())));
    }

    /// The part of the diagram on the screen, in its points, with `around` points of the screen more.
    fn visible(&self, around: f64) -> Option<[f64; 4]> {
        let d = self.drawing.as_ref()?;
        let (picture, seen) = (self.canvas.ivars().picture.get(), self.scroll.contentView().bounds());
        let side = |from: f64, length: f64, start: f64, most: f64| {
            let first = ((from - around - start) / self.zoom).clamp(0.0, most);
            let last = ((from + length + around - start) / self.zoom).clamp(0.0, most);
            (first, last - first)
        };
        let x = side(seen.origin.x, seen.size.width, picture.origin.x, d.size.0);
        let y = side(seen.origin.y, seen.size.height, picture.origin.y, d.size.1);
        (x.1 > 0.0 && y.1 > 0.0).then_some([x.0, y.0, x.1, y.1])
    }

    /// What has to be drawn now; `None`: the pixels are there, or some are on their way.
    pub fn next_part(&mut self) -> Option<(u64, Part)> {
        if self.asked.is_some() {
            return None;
        }
        let backing = self.window.backingScaleFactor();
        let scale = self.zoom * backing;
        let seen = self.visible(0.0)?;
        if self.shown.is_some_and(|t| t.scale == scale && covers(t.area, seen)) {
            return None;
        }
        let area = self.visible(AROUND)?;
        let d = self.drawing.as_ref()?;
        let [r, g, b, a] = self.canvas.ivars().back.get();
        let part = Part { svg: d.svg.clone(), scale, area, background: [r, g, b, a] };
        part.pixels()?;
        self.serial += 1;
        self.asked = Some((self.serial, Tile { area, scale }));
        Some((self.serial, part))
    }

    /// The pixels of a request, or `None` if there are none.
    pub fn tile(&mut self, serial: u64, pixels: Option<Retained<NSBitmapImageRep>>) {
        let Some((_, tile)) = self.asked.filter(|a| a.0 == serial) else { return };
        self.asked = None;
        let Some(pixels) = pixels else { return };
        let size = NSSize::new(tile.area[2] * self.zoom, tile.area[3] * self.zoom);
        let image = NSImage::initWithSize(NSImage::alloc(), size);
        image.addRepresentation(&pixels);
        let place = stand(self.canvas.ivars().picture.get(), self.zoom, tile.area);
        self.canvas.ivars().tile.replace(Some((image, place)));
        self.shown = Some(tile);
        self.canvas.setNeedsDisplay(true);
    }

    /// Tests: zoom, sizes and pixels, as JSON.
    pub fn state(&self) -> String {
        let size = self.drawing.as_ref().map_or((0.0, 0.0), |d| d.size);
        let shown = self.shown.map_or([0.0; 4], |t| t.area);
        let pixels = self
            .canvas
            .ivars()
            .tile
            .borrow()
            .as_ref()
            .and_then(|t| t.0.representations().firstObject().map(|r| (r.pixelsWide(), r.pixelsHigh())));
        let (wide, high) = pixels.unwrap_or_default();
        let room = self.scroll.contentView().bounds();
        format!(
            "\"open\":{},\"zoom\":{:.4},\"size\":[{},{}],\"area\":[{},{},{},{}],\"pixels\":[{wide},{high}],\"room\":[{},{}],\"scrolled\":[{},{}],\"back\":{},\"waiting\":{},\"raised\":{}",
            self.is_open(),
            self.zoom,
            size.0,
            size.1,
            shown[0],
            shown[1],
            shown[2],
            shown[3],
            room.size.width,
            room.size.height,
            room.origin.x,
            room.origin.y,
            self.canvas.ivars().back.get()[0],
            self.asked.is_some(),
            self.raised,
        )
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
        // SAFETY: the canvas observes only its own notifications.
        unsafe { NSNotificationCenter::defaultCenter().removeObserver(&self.canvas) };
        self.window.setDelegate(None);
        self.window.close();
    }
}

/// Where a part of the diagram stands in the canvas.
fn stand(picture: NSRect, zoom: f64, area: [f64; 4]) -> NSRect {
    NSRect::new(
        NSPoint::new(picture.origin.x + area[0] * zoom, picture.origin.y + area[1] * zoom),
        NSSize::new(area[2] * zoom, area[3] * zoom),
    )
}

fn covers(all: [f64; 4], part: [f64; 4]) -> bool {
    let inside = |i: usize| part[i] >= all[i] - 0.5 && part[i] + part[i + 2] <= all[i] + all[i + 2] + 0.5;
    inside(0) && inside(1)
}

/// The pixels of `znotes-diagram` as AppKit takes them: sRGB, colors multiplied by alpha.
pub fn bitmap(raster: &Raster) -> Option<Retained<NSBitmapImageRep>> {
    let row = raster.width as usize * 4;
    let fits =
        f64::from(raster.width) * f64::from(raster.height) <= MOST_PIXELS && raster.pixels.len() == raster.length();
    if !fits {
        return None;
    }
    // SAFETY: with no planes given the bitmap has its own memory, of the size of `pixels`.
    unsafe {
        let bitmap = NSBitmapImageRep::initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel(
            NSBitmapImageRep::alloc(), std::ptr::null_mut(), raster.width as isize, raster.height as isize, 8, 4, true, false, NSDeviceRGBColorSpace, row as isize, 32,
        )?;
        let bitmap = bitmap.bitmapImageRepByRetaggingWithColorSpace(&NSColorSpace::sRGBColorSpace())?;
        let to = bitmap.bitmapData();
        if to.is_null() || bitmap.bytesPerRow() != row as isize {
            return None;
        }
        std::ptr::copy_nonoverlapping(raster.pixels.as_ptr(), to, raster.pixels.len());
        Some(bitmap)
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

    #[test]
    fn a_tile_covers_what_is_seen() {
        assert!(covers([0.0, 0.0, 100.0, 100.0], [10.0, 0.0, 90.0, 100.0]));
        assert!(!covers([0.0, 0.0, 100.0, 100.0], [10.0, 0.0, 91.0, 100.0]));
        assert!(!covers([5.0, 0.0, 100.0, 100.0], [0.0, 0.0, 50.0, 50.0]));
    }
}
