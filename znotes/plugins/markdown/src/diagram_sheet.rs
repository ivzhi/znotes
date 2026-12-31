//! A diagram that can be zoomed and scrolled, in the large window and in the text. Only the part of it that is on the
//! screen has pixels, at the zoom of the moment: a huge diagram does not take its whole memory.
//!
//! As in view.rs, AppKit calls the handlers directly: they only put an `Event` into the main queue.

use crate::diagram_load::Pixels;
use crate::diagram_map;
use crate::diagram_wire::{Backing, Drawing, Part, Spot, MOST_PIXELS};
use crate::figures::Act;
use crate::strings;
use crate::tab::quote;
use crate::view::guarded;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol, Sel};
use objc2::{define_class, msg_send, sel, AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly, Message};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::cell::RefCell;
use std::rc::Rc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use znotes_plugin::Host;

/// Of requests for pixels, in all sheets together: an answer to one that is gone is for nobody.
static SERIAL: AtomicU64 = AtomicU64::new(0);

pub const LARGEST_ZOOM: f64 = 4.0;
pub const SMALLEST_ZOOM: f64 = 0.25;
pub const STEP: f64 = 1.25;
/// Around the visible part, in points of the screen: a short scroll shows nothing empty.
const AROUND: f64 = 128.0;
/// Of an arrow key.
const LINE: f64 = 40.0;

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
    /// Open, copy or save.
    Act(Act),
    /// The key that opens the list of views in the large window.
    List,
    /// One was taken from a list of views: see `ViewList`.
    View {
        turn: isize,
        number: usize,
    },
    /// A click in the large window, at a point of it.
    Click(NSPoint),
    /// The item of the menu for a link: see `Sheet::link`.
    Link,
    Closed,
}

pub type Emit = Rc<dyn Fn(Event)>;

pub struct Ivars {
    host: Host,
    emit: Emit,
    /// The keyboard stays in the text, and a click goes there.
    in_text: bool,
    /// What stands there, and where: for the menu, which has to know at once.
    place: RefCell<Option<Place>>,
    /// The link under the mouse when the menu was opened, and its items there.
    link: RefCell<Option<Arc<str>>>,
    items: RefCell<Vec<Retained<NSMenuItem>>>,
}

struct Place {
    drawing: Arc<Drawing>,
    /// In the canvas.
    origin: NSPoint,
    zoom: f64,
}

define_class!(
    /// The scrolled view with the diagram. Also the target of the buttons and menus, and the delegate of the large window.
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[name = "ZNMarkdownDiagram"]
    #[ivars = Ivars]
    pub struct Canvas;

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
            !self.ivars().in_text
        }

        /// The view with the pixels takes no clicks.
        #[unsafe(method_id(hitTest:))]
        fn hit_test(&self, point: NSPoint) -> Option<Retained<NSView>> {
            let hit: Option<Retained<NSView>> = unsafe { msg_send![super(self), hitTest: point] };
            hit.map(|_| {
                let me: &NSView = self;
                me.retain()
            })
        }

        #[unsafe(method(mouseDown:))]
        fn mouse_down(&self, event: &NSEvent) {
            if self.ivars().in_text {
                return unsafe { msg_send![super(self), mouseDown: event] };
            }
            self.send(Event::Click(event.locationInWindow()));
        }

        #[unsafe(method_id(menuForEvent:))]
        fn menu(&self, event: &NSEvent) -> Option<Retained<NSMenu>> {
            guarded(self.ivars().host, || {
                let link = self.spot(event.locationInWindow()).and_then(|s| s.link);
                for item in &*self.ivars().items.borrow() {
                    item.setHidden(link.is_none());
                    item.setToolTip(link.as_deref().map(NSString::from_str).as_deref());
                }
                *self.ivars().link.borrow_mut() = link;
            });
            unsafe { msg_send![super(self), menuForEvent: event] }
        }

        #[unsafe(method(chooseView:))]
        fn choose_view(&self, sender: Option<&NSPopUpButton>) {
            let taken = |p: &NSPopUpButton| Some((p.tag(), usize::try_from(p.indexOfSelectedItem()).ok()?));
            if let Some((turn, number)) = sender.and_then(taken) {
                self.send(Event::View { turn, number });
            }
        }

        #[unsafe(method(openLink:))]
        fn open_link(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Link);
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

        #[unsafe(method(openLarge:))]
        fn open_large(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Act(Act::Open));
        }

        #[unsafe(method(copyPicture:))]
        fn copy_picture(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Act(Act::Copy));
        }

        #[unsafe(method(savePicture:))]
        fn save_picture(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Act(Act::Save));
        }

        #[unsafe(method(saveVector:))]
        fn save_vector(&self, _sender: Option<&AnyObject>) {
            self.send(Event::Act(Act::SaveSvg));
        }
    }
);

impl Canvas {
    fn send(&self, event: Event) {
        guarded(self.ivars().host, || (self.ivars().emit)(event));
    }

    /// What the diagram has at a point of the window, if that is seen.
    fn spot(&self, at: NSPoint) -> Option<Spot> {
        let place = self.ivars().place.borrow();
        let Place { drawing, origin, zoom } = place.as_ref()?;
        let p = self.convertPoint_fromView(at, None);
        let seen = self.visibleRect();
        let is_seen = p.x >= seen.origin.x
            && p.y >= seen.origin.y
            && p.x <= seen.origin.x + seen.size.width
            && p.y <= seen.origin.y + seen.size.height;
        if !is_seen || self.isHiddenOrHasHiddenAncestor() {
            return None;
        }
        diagram_map::spot(&drawing.spots, (p.x - origin.x) / zoom, (p.y - origin.y) / zoom).cloned()
    }
}

struct Wheel {
    /// In the text the wheel scrolls the document, and only sideways the diagram.
    in_text: bool,
}

define_class!(
    #[unsafe(super(NSScrollView))]
    #[thread_kind = MainThreadOnly]
    #[name = "ZNMarkdownDiagramScroll"]
    #[ivars = Wheel]
    struct Scroll;

    impl Scroll {
        #[unsafe(method(scrollWheel:))]
        fn wheel(&self, event: &NSEvent) {
            let sideways = event.scrollingDeltaX().abs() > event.scrollingDeltaY().abs() && self.hasHorizontalScroller();
            match unsafe { self.nextResponder() }.filter(|_| self.ivars().in_text && !sideways) {
                Some(next) => next.scrollWheel(event),
                None => unsafe { msg_send![super(self), scrollWheel: event] },
            }
        }
    }
);

/// A part that has been asked for or is shown: in points of the diagram, with pixels in a point.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Tile {
    area: [f64; 4],
    scale: f64,
}

pub struct Sheet {
    scroll: Retained<Scroll>,
    canvas: Retained<Canvas>,
    pixels: Retained<NSImageView>,
    in_text: bool,
    drawing: Option<Arc<Drawing>>,
    /// Where the diagram stands in the canvas, and what is behind it.
    picture: NSRect,
    back: [u8; 4],
    zoom: f64,
    /// The zoom follows the size of the place.
    pub fitted: bool,
    shown: Option<(Tile, (u32, u32))>,
    asked: Option<(u64, Tile)>,
}

impl Sheet {
    pub fn new(host: Host, emit: Emit, in_text: bool, mtm: MainThreadMarker) -> Sheet {
        let (place, link, items) = Default::default();
        let ivars = Ivars { host, emit, in_text, place, link, items };
        let canvas: Retained<Canvas> = unsafe { msg_send![super(Canvas::alloc(mtm).set_ivars(ivars)), init] };
        canvas.setAccessibilityElement(true);
        // SAFETY: a constant of AppKit.
        canvas.setAccessibilityRole(Some(unsafe { NSAccessibilityImageRole }));
        let scroll: Retained<Scroll> =
            unsafe { msg_send![super(Scroll::alloc(mtm).set_ivars(Wheel { in_text })), init] };
        scroll.setHasVerticalScroller(!in_text);
        scroll.setHasHorizontalScroller(!in_text);
        scroll.setAutohidesScrollers(true);
        scroll.setDocumentView(Some(&canvas));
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
        let pixels = view_of_pixels(&canvas);
        Sheet {
            scroll,
            canvas,
            pixels,
            in_text,
            drawing: None,
            picture: NSRect::ZERO,
            back: [255; 4],
            zoom: 1.0,
            fitted: true,
            shown: None,
            asked: None,
        }
    }

    pub fn view(&self) -> &NSScrollView {
        &self.scroll
    }

    pub fn canvas(&self) -> &Canvas {
        &self.canvas
    }

    pub fn drawing(&self) -> Option<&Arc<Drawing>> {
        self.drawing.as_ref()
    }

    /// What the diagram has at a point of the window.
    pub fn spot(&self, at: NSPoint) -> Option<Spot> {
        self.canvas.spot(at)
    }

    /// Of the menu that was opened last.
    pub fn link(&self) -> Option<Arc<str>> {
        self.canvas.ivars().link.borrow().clone()
    }

    /// Items of the menu that are there only for a link.
    pub fn set_link_items(&self, items: Vec<Retained<NSMenuItem>>) {
        *self.canvas.ivars().items.borrow_mut() = items;
    }

    /// Tests: a point of the window, by its place in what is seen: 0 is at the left or the top, 1 at the other end.
    pub fn window_point(&self, x: f64, y: f64) -> NSPoint {
        let clip = self.scroll.contentView();
        let room = clip.bounds();
        let at = NSPoint::new(room.origin.x + x * room.size.width, room.origin.y + y * room.size.height);
        clip.convertPoint_toView(at, None)
    }

    /// No diagram any more.
    pub fn clear(&mut self) {
        self.drawing = None;
        self.asked = None;
        self.unload();
        *self.canvas.ivars().place.borrow_mut() = None;
        self.picture = NSRect::ZERO;
        self.canvas.setFrameSize(NSSize::ZERO);
    }

    /// `keep`: the old pixels stay until the new ones come.
    pub fn show(&mut self, drawing: Arc<Drawing>, label: &str, keep: bool) {
        self.canvas.setAccessibilityLabel(Some(&NSString::from_str(label)));
        let dark = match drawing.backing {
            Backing::App => is_dark(&self.canvas),
            Backing::Light => false,
            Backing::Dark => true,
        };
        // The text has the background of the app itself, and the selection is seen through.
        let clear = self.in_text && drawing.backing == Backing::App;
        self.back = match (clear, dark) {
            (true, _) => [0; 4],
            (false, true) => [30, 30, 30, 255],
            (false, false) => [255; 4],
        };
        self.scroll.setDrawsBackground(!clear);
        let [r, g, b, _] = self.back.map(|c| f64::from(c) / 255.0);
        self.scroll.setBackgroundColor(&NSColor::colorWithSRGBRed_green_blue_alpha(r, g, b, 1.0));
        self.drawing = Some(drawing);
        self.asked = None;
        if keep {
            self.shown = None;
        } else {
            self.unload();
        }
        self.moved();
    }

    /// Lets the pixels go. A view keeps a copy of them in its layer until it is drawn again, and one in a tab that is not
    /// shown is never drawn: only a new view has none.
    pub fn unload(&mut self) {
        self.shown = None;
        if self.pixels.image().is_some() {
            self.pixels.removeFromSuperview();
            self.pixels = view_of_pixels(&self.canvas);
        }
    }

    /// Memory of the pixels, with the copy that the view has.
    pub fn bytes(&self) -> usize {
        self.shown.map_or(0, |(_, (w, h))| w as usize * h as usize * 4 * 2)
    }

    pub fn is_asked(&self) -> bool {
        self.asked.is_some()
    }

    pub fn zoom(&mut self, to: Zoom) {
        let fit = self.fit();
        let next = match to {
            Zoom::In => self.zoom * STEP,
            Zoom::Out => self.zoom / STEP,
            Zoom::Fit => fit,
            Zoom::By(times) => self.zoom * times,
        };
        self.fitted = to == Zoom::Fit;
        self.place(next.clamp(fit.min(SMALLEST_ZOOM), LARGEST_ZOOM));
    }

    /// In the text: the place has been made for this zoom. `None`: for the whole diagram.
    pub fn set_zoom(&mut self, zoom: Option<f64>) {
        self.fitted = zoom.is_none();
        for (has, set) in [
            (self.scroll.hasHorizontalScroller(), NSScrollView::setHasHorizontalScroller as fn(&NSScrollView, bool)),
            (self.scroll.hasVerticalScroller(), NSScrollView::setHasVerticalScroller),
        ] {
            if has == self.fitted {
                set(&self.scroll, !self.fitted);
            }
        }
        self.place(zoom.unwrap_or_else(|| self.fit()));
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
        let (old, room) = (self.picture, clip.bounds());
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
        *self.canvas.ivars().place.borrow_mut() = Some(Place { drawing: d.clone(), origin, zoom });
        let picture = NSRect::new(origin, size);
        if picture != old || self.canvas.frame().size != all {
            self.picture = picture;
            self.canvas.setFrameSize(all);
            // Stretched until the sharp pixels come.
            self.pixels.setFrame(self.shown.map_or(picture, |(t, _)| stand(picture, zoom, t.area)));
            if changed && old.size.width > 0.0 {
                let at = |c: f64, from: f64, length: f64, most: f64| (from + c * zoom - length / 2.0).clamp(0.0, most);
                self.canvas.scrollPoint(NSPoint::new(
                    at(centre.0, origin.x, room.size.width, all.width - room.size.width),
                    at(centre.1, origin.y, room.size.height, all.height - room.size.height),
                ));
            }
        }
    }

    /// The part of the diagram on the screen, in its points, with `around` points of the screen more.
    fn visible(&self, around: f64) -> Option<[f64; 4]> {
        let d = self.drawing.as_ref()?;
        let (picture, seen) = (self.picture, self.scroll.contentView().bounds());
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
        let backing = self.canvas.window()?.backingScaleFactor();
        let scale = self.zoom * backing;
        let seen = self.visible(0.0)?;
        if self.shown.is_some_and(|(t, _)| t.scale == scale && covers(t.area, seen)) {
            return None;
        }
        let area = self.visible(AROUND)?;
        let d = self.drawing.as_ref()?;
        let part = Part { svg: d.svg.clone(), scale, area, background: self.back };
        part.pixels()?;
        let serial = SERIAL.fetch_add(1, Ordering::Relaxed) + 1;
        self.asked = Some((serial, Tile { area, scale }));
        Some((serial, part))
    }

    /// The pixels of a request, or `None` if there are none. `false`: nobody waits for them any more.
    pub fn tile(&mut self, serial: u64, pixels: Option<Shot>) -> bool {
        let Some((_, tile)) = self.asked.filter(|a| a.0 == serial) else { return false };
        self.asked = None;
        let Some(pixels) = pixels else { return true };
        self.pixels.setImage(Some(&pixels.image));
        self.pixels.setFrame(stand(self.picture, self.zoom, tile.area));
        self.shown = Some((tile, pixels.size));
        true
    }

    /// Tests: zoom, sizes and pixels, as JSON.
    pub fn state(&self) -> String {
        let size = self.drawing.as_ref().map_or((0.0, 0.0), |d| d.size);
        let ([x, y, w, h], (wide, high)) = self.shown.map_or(([0.0; 4], (0, 0)), |(t, pixels)| (t.area, pixels));
        let room = self.scroll.contentView().bounds();
        format!(
            "\"zoom\":{:.4},\"size\":[{},{}],\"area\":[{x},{y},{w},{h}],\"pixels\":[{wide},{high}],\"room\":[{},{}],\"scrolled\":[{},{}],\"back\":{},\"waiting\":{}",
            self.zoom,
            size.0,
            size.1,
            room.size.width,
            room.size.height,
            room.origin.x,
            room.origin.y,
            self.back[0],
            self.asked.is_some(),
        )
    }

    /// In percent.
    pub fn percent(&self) -> f64 {
        (self.zoom * 100.0).round()
    }
}

impl Drop for Sheet {
    fn drop(&mut self) {
        // SAFETY: the canvas observes only its own notifications.
        unsafe { NSNotificationCenter::defaultCenter().removeObserver(&self.canvas) };
    }
}

/// The view for the pixels, with none yet.
fn view_of_pixels(canvas: &Canvas) -> Retained<NSImageView> {
    let view = NSImageView::new(canvas.mtm());
    view.setImageScaling(NSImageScaling::ScaleAxesIndependently);
    view.setAnimates(false);
    view.setAccessibilityElement(false);
    canvas.addSubview(&view);
    view
}

pub fn is_dark(view: &NSView) -> bool {
    dark(&view.effectiveAppearance())
}

/// Where there is no view yet.
pub fn is_app_dark() -> bool {
    MainThreadMarker::new().is_some_and(|mtm| dark(&NSApplication::sharedApplication(mtm).effectiveAppearance()))
}

fn dark(appearance: &NSAppearance) -> bool {
    // SAFETY: constants of AppKit.
    let names = unsafe { [NSAppearanceNameAqua, NSAppearanceNameDarkAqua] };
    let names = NSArray::from_slice(&names);
    let best = appearance.bestMatchFromAppearancesWithNames(&names);
    best.is_some_and(|b| b.to_string().contains("Dark"))
}

/// What the canvas does for a button or an item of a menu.
pub fn action(act: Act) -> Sel {
    match act {
        Act::In => sel!(bigger:),
        Act::Out => sel!(smaller:),
        Act::Fit => sel!(fit:),
        Act::Open => sel!(openLarge:),
        Act::Copy => sel!(copyPicture:),
        Act::Save => sel!(savePicture:),
        Act::SaveSvg => sel!(saveVector:),
    }
}

/// The views of a text as a list shows them.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct List {
    pub labels: Vec<String>,
    /// `View::id` of each.
    pub ids: Vec<u64>,
    pub shown: usize,
}

/// The list of views above a diagram. It is hidden while there is nothing to choose.
pub struct ViewList {
    popup: Retained<NSPopUpButton>,
    labels: Vec<String>,
    ids: Vec<u64>,
    /// Of the list that stands there.
    turn: isize,
}

impl ViewList {
    /// `canvas` hears what is chosen, and has to live as long as the list.
    pub fn new(host: Host, canvas: &Canvas) -> ViewList {
        let popup = NSPopUpButton::new(canvas.mtm());
        popup.setControlSize(NSControlSize::Small);
        popup.setFont(Some(&NSFont::systemFontOfSize(NSFont::smallSystemFontSize())));
        let target: &AnyObject = canvas;
        // SAFETY: the canvas takes this action.
        unsafe {
            popup.setTarget(Some(target));
            popup.setAction(Some(sel!(chooseView:)));
        }
        popup.setAccessibilityLabel(Some(&NSString::from_str(&strings::CHOOSE_VIEW.get(host))));
        popup.setHidden(true);
        ViewList { popup, labels: Vec::new(), ids: Vec::new(), turn: 0 }
    }

    pub fn view(&self) -> &NSPopUpButton {
        &self.popup
    }

    /// `enabled`: `false` for the list of an older text.
    pub fn fill(&mut self, list: List, enabled: bool) {
        let List { labels, ids, shown } = list;
        let mtm = self.popup.mtm();
        if (&labels, &ids) != (&self.labels, &self.ids) {
            self.popup.removeAllItems();
            let Some(menu) = self.popup.menu() else { return };
            for label in &labels {
                // `addItemWithTitle:` of the button would take away an item with the same title.
                // SAFETY: no action of its own.
                let item = unsafe {
                    NSMenuItem::initWithTitle_action_keyEquivalent(
                        NSMenuItem::alloc(mtm),
                        &NSString::from_str(label),
                        None,
                        ns_string!(""),
                    )
                };
                menu.addItem(&item);
            }
            (self.labels, self.ids) = (labels, ids);
            self.turn += 1;
            self.popup.setTag(self.turn);
        }
        if !self.ids.is_empty() {
            self.popup.selectItemAtIndex(shown as isize);
        }
        self.popup.setEnabled(enabled);
        // There is nothing to choose from one.
        self.popup.setHidden(self.ids.len() < 2);
    }

    /// The view of an item, if the list is still the one of `turn`.
    pub fn view_at(&self, turn: isize, number: usize) -> Option<u64> {
        self.ids.get(number).copied().filter(|_| turn == self.turn)
    }

    /// Takes the keyboard and opens the list, as a click would. `test`: only takes the keyboard, a menu would not let
    /// the test go on.
    pub fn open(&self, test: bool) {
        if self.popup.isHidden() || !self.popup.isEnabled() {
            return;
        }
        if let Some(window) = self.popup.window() {
            window.makeFirstResponder(Some(&self.popup));
        }
        if !test {
            // Not now: the menu runs until it is closed.
            // SAFETY: the button takes `performClick:` with no sender.
            unsafe { self.popup.performSelector_withObject_afterDelay(sel!(performClick:), None, 0.0) };
        }
    }

    /// Tests: as if the user took this item.
    pub fn take(&self, number: usize) {
        self.popup.selectItemAtIndex(number as isize);
        // SAFETY: the action and the target of the button itself.
        unsafe { self.popup.sendAction_to(self.popup.action(), self.popup.target().as_deref()) };
    }

    /// Tests: what is there, as fields of JSON.
    pub fn state(&self) -> String {
        let mut out = String::from("\"views\":[");
        let titles = self.popup.itemTitles();
        for (i, title) in titles.iter().enumerate().filter(|_| !self.popup.isHidden()) {
            out.push_str(if i == 0 { "" } else { "," });
            quote(&title.to_string(), &mut out);
        }
        let first = self.popup.window().and_then(|w| w.firstResponder());
        let keyboard = first.is_some_and(|r| std::ptr::addr_eq(Retained::as_ptr(&r), Retained::as_ptr(&self.popup)));
        let number = self.popup.indexOfSelectedItem();
        out += &format!("],\"view\":{number},\"enabled\":{},\"keyboard\":{keyboard},\"list\":", self.popup.isEnabled());
        quote(&NSAccessibility::accessibilityLabel(&*self.popup).map(|l| l.to_string()).unwrap_or_default(), &mut out);
        out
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
pub fn bitmap(pixels: &Pixels) -> Option<Retained<NSBitmapImageRep>> {
    let Pixels { raster, data } = pixels;
    let row = raster.width as usize * 4;
    let fits = f64::from(raster.width) * f64::from(raster.height) <= MOST_PIXELS && data.len() == raster.length();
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
        std::ptr::copy_nonoverlapping(data.as_ptr(), to, data.len());
        Some(bitmap)
    }
}

/// Pixels ready for the screen.
pub struct Shot {
    image: Retained<NSImage>,
    size: (u32, u32),
}

// SAFETY: made on one thread and then only read: nothing changes an image after it has left its thread.
unsafe impl Send for Shot {}

impl Shot {
    /// In the background: copying takes a while.
    pub fn new(pixels: &Pixels) -> Option<Shot> {
        let bitmap = bitmap(pixels)?;
        let size = (pixels.raster.width, pixels.raster.height);
        let image = NSImage::initWithSize(NSImage::alloc(), NSSize::new(f64::from(size.0), f64::from(size.1)));
        image.addRepresentation(&bitmap);
        Some(Shot { image, size })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_tile_covers_what_is_seen() {
        assert!(covers([0.0, 0.0, 100.0, 100.0], [10.0, 0.0, 90.0, 100.0]));
        assert!(!covers([0.0, 0.0, 100.0, 100.0], [10.0, 0.0, 91.0, 100.0]));
        assert!(!covers([5.0, 0.0, 100.0, 100.0], [0.0, 0.0, 50.0, 50.0]));
    }
}
