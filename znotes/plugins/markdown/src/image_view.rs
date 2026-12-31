//! An image in the formatted text, or the frame instead of it: with its text and path, a note, or the button that loads
//! images from the web. An image that is a diagram has its menu, and a line about it under the picture if there is one.

use crate::diagram_block::height_of;
use crate::diagram_sheet::List;
use crate::figures::Act;
use crate::includes::Needs;
use crate::question::Question;
use crate::strings;
use crate::view::guarded;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObject, NSObjectProtocol};
use objc2::{define_class, msg_send, sel, ClassType, DefinedClass, MainThreadMarker, MainThreadOnly, Message};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::cell::{Cell, OnceCell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;
use std::time::Instant;
use znotes_plugin::Host;

/// Height of a frame in points.
pub const FRAME: f32 = 44.0;
/// Height of the line under a picture.
pub const CAPTION: f32 = 18.0;
/// znotes makes no view higher than this.
const HIGHEST: f32 = 10_000.0;

/// The button of a frame. It carries what the frame shows: a press allows that and nothing else.
#[derive(Clone, PartialEq)]
pub struct Button {
    pub title: String,
    pub allows: Allows,
}

#[derive(Clone, PartialEq)]
pub enum Allows {
    /// All images of the tab from the web.
    Images,
    /// `what`: `files` or `web`, see `App::grant`.
    Include { needs: Needs, what: &'static str },
}

/// Around the row of a frame, and between its text and its button.
const SIDE: f64 = 10.0;
const EDGE: f64 = 2.0;
const GAP: f64 = 8.0;

thread_local! {
    /// Tests: how many frames have been measured.
    pub static MEASURED: Cell<u32> = const { Cell::new(0) };
}

/// The narrowest column with a letter in every line. For a narrower one AppKit tells the height of a text that has no
/// place at all, which is less.
const LETTER: u32 = 5;

/// The narrowest column with a place for any sign, however wide.
const READABLE: f64 = 20.0;
/// How long a frame has to be too small for its question before it says so, in seconds.
const SETTLED: f64 = 0.2;

/// What a frame takes from its width for all but its note. `None`: not on the main thread, nothing can be measured.
fn beside_note(title: &str) -> Option<f64> {
    let button = NSButton::new(MainThreadMarker::new()?);
    button.setTitle(&NSString::from_str(title));
    small(&button);
    // One point more than that: the layout may round.
    Some(2.0 * SIDE + GAP + button.fittingSize().width.ceil() + 1.0)
}

/// How high a frame has to be to show all of the note in a column of this width. `None`: as above.
fn height_of_frame(note: &str, column: u32) -> Option<f32> {
    let mtm = MainThreadMarker::new()?;
    MEASURED.with(|m| m.set(m.get() + 1));
    let label = label_of_frame(mtm);
    set_lines(&label, true);
    label.setStringValue(&NSString::from_str(note));
    Some((height_of(&label, column.max(LETTER).into()) + 2.0 * EDGE).max(FRAME.into()) as f32)
}

/// The question of a frame, common for all images that ask the same.
pub struct Asked {
    /// The text and the title of the button.
    pub says: (String, String),
    /// What a frame says instead when it has no button: why, and the text.
    without_button: String,
    /// What a frame takes from its width for all but the text, once it is known.
    beside: Cell<Option<f64>>,
    /// Heights of its frames, by the width of the text in points and whether there is a button next to it: measured once
    /// for all of them.
    heights: RefCell<HashMap<(u32, bool), f32>>,
}

impl Asked {
    /// `reason`: why a frame has no button, when it has none.
    pub fn new(says: (String, String), reason: &str) -> Asked {
        let without_button = format!("{reason}\n{}", says.0);
        Asked { says, without_button, beside: Cell::default(), heights: RefCell::default() }
    }

    /// Lets the heights go: the widths are others now.
    pub fn forget_heights(&self) {
        self.heights.borrow_mut().clear();
    }

    /// Whether a frame of this size shows all of the text, next to the button.
    fn is_seen(&self, size: NSSize, in_block: bool) -> bool {
        let Some(room) = self.beside().map(|beside| size.width - beside) else { return false };
        room >= READABLE && self.height_in(column_of(room, in_block), true).is_some_and(|h| f64::from(h) <= size.height)
    }

    /// How high a frame has to be in this place: for the text next to the button, or without one if there is no place for
    /// a text there, or if with it the frame would be higher than it can be. The scroller counts as shown: a frame
    /// without a button is lower, and with the place of a scroller that is not needed any more it would have a button
    /// again, and the scroller, and so on without end.
    pub fn height(&self, area: &Area, in_block: bool) -> Option<f32> {
        let beside = self.beside()?;
        if area.width - area.scroller - beside >= READABLE {
            let height = self.height_in(column_of(area.width - beside, in_block), true)?;
            if height <= HIGHEST {
                return Some(height);
            }
        }
        // One point more, as in `beside_note`.
        self.height_in(column_of(area.width - 2.0 * SIDE - 1.0, in_block), false)
    }

    fn beside(&self) -> Option<f64> {
        let beside = self.beside.get().or_else(|| beside_note(&self.says.1))?;
        self.beside.set(Some(beside));
        Some(beside)
    }

    fn height_in(&self, column: u32, has_button: bool) -> Option<f32> {
        let known = self.heights.borrow().get(&(column, has_button)).copied();
        known.or_else(|| {
            let note = if has_button { &self.says.0 } else { &self.without_button };
            let height = height_of_frame(note, column)?;
            self.heights.borrow_mut().insert((column, has_button), height);
            Some(height)
        })
    }
}

/// The width the text of a frame is measured for. Not more than it has: all of it is seen then. In lists and quotes,
/// which have many widths, up to an eighth less, so that there are few of them. A wider frame never gets less.
fn column_of(room: f64, in_block: bool) -> u32 {
    // A frame without a place for its text is as high as one with the narrowest.
    let room = (room as u32).max(LETTER);
    let step = if in_block { (1 << room.ilog2() >> 3).clamp(1, 32) } else { 1 };
    room / step * step
}

fn label_of_frame(mtm: MainThreadMarker) -> Retained<NSTextField> {
    let label = NSTextField::labelWithString(ns_string!(""), mtm);
    label.setFont(Some(&NSFont::systemFontOfSize(NSFont::smallSystemFontSize())));
    label
}

/// `whole`: as many lines as the text needs.
fn set_lines(label: &NSTextField, whole: bool) {
    let (breaks, lines) = match whole {
        true => (NSLineBreakMode::ByCharWrapping, 0),
        false => (NSLineBreakMode::ByTruncatingMiddle, 2),
    };
    label.setLineBreakMode(breaks);
    label.setMaximumNumberOfLines(lines);
}

fn small(button: &NSButton) {
    button.setBezelStyle(NSBezelStyle::Push);
    button.setControlSize(NSControlSize::Small);
    button.setFont(Some(&NSFont::systemFontOfSize(NSFont::smallSystemFontSize())));
}

#[derive(Clone)]
pub struct Asks {
    pub asked: Rc<Asked>,
    pub allows: Allows,
    /// In a list or a quote, see `column_of`.
    pub in_block: bool,
}

impl PartialEq for Asks {
    fn eq(&self, other: &Asks) -> bool {
        Rc::ptr_eq(&self.asked, &other.asked) && self.allows == other.allows && self.in_block == other.in_block
    }
}

/// What stands in place of an image.
#[derive(Clone, PartialEq)]
pub enum Shown {
    Image(Retained<NSImage>),
    Frame {
        note: String,
        button: Option<Button>,
    },
    /// A frame all the text of which has to be seen: it goes on to as many lines as it needs. Without a place for them
    /// there is no button.
    Question(Asks),
    /// An empty place: the image was here and comes again.
    Nothing,
}

struct Ivars {
    host: Host,
    load: Rc<dyn Fn(Allows)>,
    /// What the button allows now.
    allows: RefCell<Option<Allows>>,
    /// What the frame says next to its button.
    question: RefCell<Question<String>>,
    moved: Rc<dyn Fn()>,
    act: Rc<dyn Fn(Act)>,
    view: Rc<dyn Fn(u64)>,
    /// `View::id` of the items of the list of views.
    views: RefCell<Vec<u64>>,
    framed: Cell<bool>,
    parts: OnceCell<Parts>,
    /// The question of the frame.
    asks: RefCell<Option<Asks>>,
    /// There is no place for all of it.
    is_short: Cell<bool>,
}

/// What a frame is made of.
struct Parts {
    row: Retained<NSStackView>,
    label: Retained<NSTextField>,
    button: Retained<NSButton>,
}

define_class!(
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[name = "ZNMarkdownImage"]
    #[ivars = Ivars]
    struct Root;

    unsafe impl NSObjectProtocol for Root {}

    impl Root {
        #[unsafe(method(load:))]
        fn load(&self, _sender: Option<&AnyObject>) {
            guarded(self.ivars().host, || {
                if !self.shows_question() || !self.ivars().question.borrow().takes_answers(Instant::now()) {
                    return;
                }
                let allows = self.ivars().allows.borrow().clone();
                if let Some(allows) = allows {
                    (self.ivars().load)(allows);
                }
            });
        }

        #[unsafe(method(picture:))]
        fn picture(&self, sender: &NSMenuItem) {
            if let Some(act) = Act::ALL.get(sender.tag().unsigned_abs()) {
                guarded(self.ivars().host, || (self.ivars().act)(*act));
            }
        }

        #[unsafe(method(view:))]
        fn view(&self, sender: &NSMenuItem) {
            let id = self.ivars().views.borrow().get(sender.tag().unsigned_abs()).copied();
            if let Some(id) = id {
                guarded(self.ivars().host, || (self.ivars().view)(id));
            }
        }

        /// The first time it is shown, and when the theme changes.
        #[unsafe(method(viewDidChangeEffectiveAppearance))]
        fn appearance(&self) {
            guarded(self.ivars().host, || (self.ivars().moved)());
        }

        /// Only the button is for the mouse, and the menu of a diagram. A click elsewhere is one on the text: it puts the
        /// cursor there.
        #[unsafe(method_id(hitTest:))]
        fn hit_test(&self, point: NSPoint) -> Option<Retained<NSView>> {
            let hit: Option<Retained<NSView>> = unsafe { msg_send![super(self), hitTest: point] };
            let button = self.ivars().parts.get().map(|p| &p.button);
            let me: &NSView = self;
            let menu = me.menu().is_some() && asks_for_a_menu(self.mtm());
            hit.and_then(|v| match button.is_some_and(|b| v.isDescendantOf(b)) {
                true => Some(v),
                false => menu.then(|| me.retain()),
            })
        }

        /// There may be a place for the question now, or none any more.
        #[unsafe(method(setFrameSize:))]
        fn set_frame_size(&self, size: NSSize) {
            let _: () = unsafe { msg_send![super(self), setFrameSize: size] };
            guarded(self.ivars().host, || self.look_at_place());
        }

        #[unsafe(method(placeIsSettled))]
        fn place_is_settled(&self) {
            guarded(self.ivars().host, || self.write_question(!self.shows_question()));
        }

        /// znotes hides a view that is not on the screen.
        #[unsafe(method(viewDidUnhide))]
        fn unhidden(&self) {
            let _: () = unsafe { msg_send![super(self), viewDidUnhide] };
            guarded(self.ivars().host, || (self.ivars().moved)());
        }

        #[unsafe(method(viewDidHide))]
        fn hidden(&self) {
            let _: () = unsafe { msg_send![super(self), viewDidHide] };
            guarded(self.ivars().host, || (self.ivars().moved)());
        }

        /// The first time, and when its tab is shown or left.
        #[unsafe(method(viewDidMoveToWindow))]
        fn window_changed(&self) {
            let _: () = unsafe { msg_send![super(self), viewDidMoveToWindow] };
            guarded(self.ivars().host, || (self.ivars().moved)());
        }

        #[unsafe(method(drawRect:))]
        fn draw(&self, _dirty: NSRect) {
            if self.ivars().framed.get() {
                let b = self.bounds();
                let r = NSRect::new(
                    NSPoint::new(b.origin.x + 0.5, b.origin.y + 0.5),
                    NSSize::new((b.size.width - 1.0).max(0.0), (b.size.height - 1.0).max(0.0)),
                );
                NSColor::separatorColor().setStroke();
                NSBezierPath::bezierPathWithRoundedRect_xRadius_yRadius(r, 5.0, 5.0).stroke();
            }
        }
    }
);

impl Root {
    /// `false`: the frame has a question and no place for all of it.
    fn shows_question(&self) -> bool {
        let asks = self.ivars().asks.borrow();
        asks.as_ref().is_none_or(|a| a.asked.is_seen(self.bounds().size, a.in_block))
    }

    /// Shows the question as soon as there is a place for it. A frame gets its height a moment after its width: until
    /// then the button only does nothing, or the text would flicker while a window is resized.
    fn look_at_place(&self) {
        let settled = sel!(placeIsSettled);
        // SAFETY: the method takes nothing, and the run loop keeps the view until the call.
        unsafe {
            let _: () = msg_send![NSObject::class(), cancelPreviousPerformRequestsWithTarget: self, selector: settled, object: None::<&AnyObject>];
        }
        match (self.shows_question(), self.ivars().is_short.get()) {
            (true, true) => self.write_question(false),
            (false, false) => unsafe {
                let modes = NSArray::from_slice(&[NSRunLoopCommonModes]);
                let _: () = msg_send![self, performSelector: settled, withObject: None::<&AnyObject>, afterDelay: SETTLED, inModes: &*modes];
            },
            _ => {}
        }
    }

    /// Puts the question into the frame with its button, or without it and with the reason above.
    fn write_question(&self, is_short: bool) {
        let Some(Asks { asked, .. }) = self.ivars().asks.borrow().clone() else { return };
        let Some(Parts { row, label, button }) = self.ivars().parts.get() else { return };
        self.ivars().is_short.set(is_short);
        let text = if is_short { &asked.without_button } else { &asked.says.0 };
        let text = NSString::from_str(text);
        label.setStringValue(&text);
        label.setToolTip(Some(&text));
        button.setHidden(is_short);
        self.start_at_top(row, label, is_short);
    }

    /// `true`: the text may be cut at its end, and only there.
    fn start_at_top(&self, row: &NSStackView, label: &NSTextField, top: bool) {
        let (place, priority) = if top { (NSLayoutAttribute::Top, 100.0) } else { (NSLayoutAttribute::CenterY, 750.0) };
        row.setAlignment(place);
        label.setContentCompressionResistancePriority_forOrientation(priority, NSLayoutConstraintOrientation::Vertical);
    }
}

pub struct ImageView {
    root: Retained<Root>,
    image: Retained<NSImageView>,
    row: Retained<NSStackView>,
    label: Retained<NSTextField>,
    button: Retained<NSButton>,
    shown: Option<(String, Shown)>,
    caption: Retained<NSTextField>,
    /// What is under the picture now, and in the menu.
    about: (String, Vec<(Act, String)>, List),
}

impl ImageView {
    /// `load`: the button was pressed. `act`: an item of the menu of a diagram; `view`: one of its views. `moved`: the view
    /// may have come to the screen or left it; it is called in the middle of a layout, and nothing may be changed then.
    pub fn new(
        host: Host,
        load: Rc<dyn Fn(Allows)>,
        act: Rc<dyn Fn(Act)>,
        view: Rc<dyn Fn(u64)>,
        moved: Rc<dyn Fn()>,
    ) -> Option<ImageView> {
        let mtm = MainThreadMarker::new()?;
        let ivars = Ivars {
            host,
            load,
            allows: RefCell::default(),
            question: RefCell::default(),
            moved,
            act,
            view,
            views: RefCell::default(),
            framed: Cell::new(false),
            parts: OnceCell::new(),
            asks: RefCell::default(),
            is_short: Cell::new(false),
        };
        let root: Retained<Root> = unsafe { msg_send![super(Root::alloc(mtm).set_ivars(ivars)), init] };

        let label = label_of_frame(mtm);
        label.setTextColor(Some(&NSColor::secondaryLabelColor()));
        set_lines(&label, false);
        let across = NSLayoutConstraintOrientation::Horizontal;
        // Below that of the row: with the same one a long note may go on past the edge, and the button with it.
        label.setContentCompressionResistancePriority_forOrientation(100.0, across);

        let target: &AnyObject = &root;
        let button = unsafe {
            let title = NSString::from_str(&strings::LOAD.get(host));
            NSButton::buttonWithTitle_target_action(&title, Some(target), Some(sel!(load:)), mtm)
        };
        small(&button);

        let row = NSStackView::new(mtm);
        row.setSpacing(GAP);
        row.setEdgeInsets(NSEdgeInsets { top: EDGE, left: SIDE, bottom: EDGE, right: SIDE });
        for p in [across, NSLayoutConstraintOrientation::Vertical] {
            // The place can be narrower than the button.
            row.setClippingResistancePriority_forOrientation(200.0, p);
        }
        row.addArrangedSubview(&label);
        row.addArrangedSubview(&button);

        fill(&root, &row);
        _ = root.ivars().parts.set(Parts { row: row.clone(), label: label.clone(), button: button.clone() });
        let image = picture(&root);
        let caption = NSTextField::labelWithString(ns_string!(""), mtm);
        caption.setFont(Some(&NSFont::systemFontOfSize(NSFont::smallSystemFontSize())));
        caption.setTextColor(Some(&NSColor::secondaryLabelColor()));
        caption.setLineBreakMode(NSLineBreakMode::ByTruncatingTail);
        caption.setContentCompressionResistancePriority_forOrientation(200.0, across);
        caption.setHidden(true);
        caption.setFrame(NSRect::new(NSPoint::ZERO, NSSize::new(root.bounds().size.width, CAPTION.into())));
        caption.setAutoresizingMask(NSAutoresizingMaskOptions::ViewWidthSizable);
        root.addSubview(&caption);
        Some(ImageView { root, image, row, label, button, shown: None, caption, about: Default::default() })
    }

    /// The line under the picture, empty for none, and the menu of a diagram. `views`: those to choose from.
    pub fn about(&mut self, caption: &str, menu: Vec<(Act, String)>, views: List) {
        if self.about.0 == caption && self.about.1 == menu && self.about.2 == views {
            return;
        }
        let mtm = self.root.mtm();
        let items = (!menu.is_empty()).then(|| NSMenu::new(mtm));
        let target: &AnyObject = &self.root;
        for (act, title) in &menu {
            // SAFETY: the view takes this action and keeps the menu, which does not outlive it.
            let item = unsafe {
                let item = NSMenuItem::initWithTitle_action_keyEquivalent(
                    NSMenuItem::alloc(mtm),
                    &NSString::from_str(title),
                    Some(sel!(picture:)),
                    ns_string!(""),
                );
                item.setTarget(Some(target));
                item
            };
            item.setTag(*act as isize);
            if let Some(items) = &items {
                items.addItem(&item);
            }
        }
        if let Some(items) = items.as_ref().filter(|_| !views.ids.is_empty()) {
            let list = NSMenu::new(mtm);
            for (i, label) in views.labels.iter().enumerate() {
                let item = NSMenuItem::new(mtm);
                item.setTitle(&NSString::from_str(label));
                // SAFETY: as above.
                unsafe {
                    item.setAction(Some(sel!(view:)));
                    item.setTarget(Some(target));
                }
                item.setTag(i as isize);
                item.setState(if i == views.shown { NSControlStateValueOn } else { NSControlStateValueOff });
                list.addItem(&item);
            }
            let title = NSString::from_str(&strings::CHOOSE_VIEW.get(self.root.ivars().host));
            let item = NSMenuItem::new(mtm);
            item.setTitle(&title);
            item.setSubmenu(Some(&list));
            items.insertItem_atIndex(&item, 0);
            items.insertItem_atIndex(&NSMenuItem::separatorItem(mtm), 1);
        }
        *self.root.ivars().views.borrow_mut() = views.ids.clone();
        unsafe { self.root.setMenu(items.as_deref()) };
        let text = NSString::from_str(caption);
        self.caption.setStringValue(&text);
        self.caption.setToolTip(Some(&text));
        self.about = (caption.to_string(), menu, views);
        self.place_picture();
    }

    /// The picture is above the line under it.
    fn place_picture(&self) {
        let under = !self.about.0.is_empty() && !self.root.ivars().framed.get();
        self.caption.setHidden(!under);
        let mut frame = self.root.bounds();
        if under {
            frame.origin.y += f64::from(CAPTION);
            frame.size.height = (frame.size.height - f64::from(CAPTION)).max(0.0);
        }
        self.image.setFrame(frame);
    }

    /// `name`: the text of the image, or its path when there is none.
    pub fn show(&mut self, name: &str, what: Shown) {
        if self.shown.as_ref().is_some_and(|s| s.0 == name && s.1 == what) {
            return;
        }
        let text = NSString::from_str(name);
        match &what {
            Shown::Image(image) => {
                self.image.setImage(Some(image));
                self.image.setAccessibilityLabel(Some(&text));
            }
            Shown::Nothing => {
                self.clear();
                self.image.setAccessibilityLabel(Some(&text));
            }
            Shown::Frame { note, button } => {
                self.clear();
                if button.is_some() {
                    self.root.ivars().question.borrow_mut().show(note.clone(), Instant::now());
                }
                let note = NSString::from_str(note);
                set_lines(&self.label, false);
                self.root.start_at_top(&self.row, &self.label, false);
                self.label.setStringValue(&note);
                self.label.setToolTip(Some(&note));
                self.button.setHidden(button.is_none());
                let load = strings::LOAD.get(self.root.ivars().host);
                self.name_button(button.as_ref().map_or(&*load, |b| &b.title), name);
            }
            Shown::Question(Asks { asked, .. }) => {
                self.clear();
                self.root.ivars().question.borrow_mut().show(asked.says.0.clone(), Instant::now());
                set_lines(&self.label, true);
                self.name_button(&asked.says.1, name);
            }
        }
        let (allows, asks) = match &what {
            Shown::Frame { button: Some(b), .. } => (Some(b.allows.clone()), None),
            Shown::Question(asks) => (Some(asks.allows.clone()), Some(asks.clone())),
            _ => (None, None),
        };
        *self.root.ivars().allows.borrow_mut() = allows;
        *self.root.ivars().asks.borrow_mut() = asks;
        self.root.write_question(false);
        self.root.look_at_place();
        let framed = matches!(what, Shown::Frame { .. } | Shown::Question(_));
        self.image.setHidden(framed);
        self.row.setHidden(!framed);
        self.root.ivars().framed.set(framed);
        self.place_picture();
        self.root.setNeedsDisplay(true);
        self.shown = Some((name.to_string(), what));
    }

    fn name_button(&self, title: &str, name: &str) {
        self.button.setTitle(&NSString::from_str(title));
        self.button.setAccessibilityLabel(Some(&NSString::from_str(&format!("{title}: {name}"))));
    }

    /// Lets the pixels go. A view keeps a copy of them in its layer until it is drawn again, and one in a tab that is not
    /// shown is never drawn: only a new view has none.
    fn clear(&mut self) {
        if self.image.image().is_some() {
            self.image.removeFromSuperview();
            self.image = picture(&self.root);
        }
    }

    pub fn shown(&self) -> Option<&Shown> {
        self.shown.as_ref().map(|s| &s.1)
    }

    pub fn view(&self) -> Retained<NSView> {
        let view: &NSView = &self.root;
        view.retain()
    }

    pub fn is(&self, view: *const std::ffi::c_void) -> bool {
        std::ptr::addr_eq(Retained::as_ptr(&self.root), view)
    }

    /// On the screen, as far as znotes tells: it hides the others.
    pub fn is_visible(&self) -> bool {
        self.root.window().is_some() && !self.root.isHiddenOrHasHiddenAncestor()
    }

    /// Size of the view on the screen.
    pub fn size(&self) -> (f64, f64) {
        let s = self.root.frame().size;
        (s.width, s.height)
    }

    /// Tests: the line under the picture and the titles of the menu.
    pub fn texts(&self) -> (&str, Vec<&str>) {
        (&self.about.0, self.about.1.iter().map(|m| m.1.as_str()).collect())
    }

    /// Tests: the views in the menu, the shown one marked.
    pub fn views(&self) -> Vec<String> {
        let list = &self.about.2;
        list.labels.iter().enumerate().map(|(i, l)| if i == list.shown { format!("*{l}") } else { l.clone() }).collect()
    }

    /// Tests: takes an item of the list of views in the menu.
    pub fn take_view(&self, number: usize) {
        let list = self.root.menu().and_then(|m| m.itemAtIndex(0)).and_then(|i| i.submenu());
        if let Some(list) = list {
            list.performActionForItemAtIndex(number as isize);
        }
    }

    /// Tests: what a frame says, and whether it has a button.
    pub fn frame(&self) -> Option<(String, bool)> {
        let framed = self.root.ivars().framed.get();
        framed.then(|| (self.label.stringValue().to_string(), !self.button.isHidden()))
    }

    /// Tests: a frame has to show all of its question, or why it does not, and there is no place for that.
    pub fn is_cut(&self) -> bool {
        let Some(Shown::Question(_)) = self.shown() else { return false };
        self.root.layoutSubtreeIfNeeded();
        let must = label_of_frame(self.root.mtm());
        set_lines(&must, true);
        let reason = strings::LONG_LIST.get(self.root.ivars().host);
        let text = match self.root.ivars().is_short.get() {
            true => NSString::from_str(&reason),
            false => self.label.stringValue(),
        };
        must.setStringValue(&text);
        let (place, all) = (self.label.frame(), self.root.bounds());
        let top = place.origin.y + place.size.height;
        let inside = place.origin.x >= 0.0
            && place.origin.y >= 0.0
            && place.origin.x + place.size.width <= all.size.width
            && top <= all.size.height;
        let at_top = !self.root.ivars().is_short.get() || top >= all.size.height - EDGE - 1.0;
        let has_room = place.size.width >= READABLE;
        !inside || !at_top || !has_room || height_of(&must, place.size.width) > place.size.height.ceil()
    }

    /// Tests: as if the button were pressed.
    pub fn press(&self) {
        unsafe { self.button.performClick(None) };
    }
}

/// Is the click being handled one for a menu?
fn asks_for_a_menu(mtm: MainThreadMarker) -> bool {
    NSApplication::sharedApplication(mtm).currentEvent().is_some_and(|e| {
        let control =
            e.r#type() == NSEventType::LeftMouseDown && e.modifierFlags().contains(NSEventModifierFlags::Control);
        control || e.r#type() == NSEventType::RightMouseDown
    })
}

/// The view for the pixels, with none yet.
fn picture(root: &Root) -> Retained<NSImageView> {
    let image = NSImageView::new(root.mtm());
    image.setImageScaling(NSImageScaling::ScaleProportionallyUpOrDown);
    image.setImageAlignment(NSImageAlignment::AlignTopLeft);
    image.setAnimates(false);
    fill(root, &image);
    image
}

/// Puts a view into the whole place.
fn fill(root: &Root, view: &NSView) {
    view.setTranslatesAutoresizingMaskIntoConstraints(true);
    view.setFrame(root.bounds());
    view.setAutoresizingMask(
        NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
    );
    root.addSubview(view);
}

/// The place for images.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Area {
    /// Of the text with its widest blocks.
    pub width: f64,
    /// Of ordinary text: the same, or that of its column.
    pub column: f64,
    pub height: f64,
    pub scale: f64,
    /// What the scroller will take from the width when there is one: 0 if it is there or lies above the text.
    pub scroller: f64,
}

impl Area {
    /// The text a widget stands in: width and height of its visible part, and pixels in a point. `None`: not there yet.
    pub fn around(widget: &NSView) -> Option<Area> {
        // SAFETY: called on the main thread, the view is retained at once.
        let text = unsafe { widget.superview() }?.downcast::<NSTextView>().ok()?;
        let scroll = text.enclosingScrollView()?;
        let clip = scroll.contentView();
        let (size, insets) = (clip.bounds().size, clip.contentInsets());
        let padding = unsafe { text.textContainer() }.map_or(0.0, |c| c.lineFragmentPadding());
        let around = 2.0 * (text.textContainerInset().width + padding);
        let scale = text.window().map_or(2.0, |w| w.backingScaleFactor());
        let (width, height) =
            (size.width - insets.left - insets.right - around, size.height - insets.top - insets.bottom);
        // Text in a column (`Doc::set_text_column`) has it between equal indents of its paragraphs.
        let indent = text.defaultParagraphStyle().map_or(0.0, |s| s.headIndent());
        let container = unsafe { text.textContainer() }.map_or(0.0, |c| c.size().width);
        let column = if indent > 0.0 { (container - 2.0 * indent).clamp(1.0, width.max(1.0)) } else { width };
        let style = scroll.scrollerStyle();
        let is_hidden = scroll.verticalScroller().is_some_and(|s| s.isHidden());
        let scroller = match style == NSScrollerStyle::Legacy && is_hidden {
            true => NSScroller::scrollerWidthForControlSize_scrollerStyle(NSControlSize::Regular, style, widget.mtm()),
            false => 0.0,
        };
        (width >= 1.0 && height >= 1.0).then_some(Area { width, column, height, scale, scroller })
    }

    /// For what has to stay in the column, less what is around the text there.
    pub fn of_column(&self, around: f64) -> Self {
        let width = (self.column - around).max(1.0);
        Area { width, column: width, ..*self }
    }

    /// Not wider than the text, not higher than its visible part, not larger than the image itself.
    pub fn fit(&self, (width, height): (f64, f64)) -> (f32, f32) {
        let scale = (self.width / width).min(self.height / height).min(1.0);
        ((width * scale).floor().max(1.0) as f32, (height * scale).floor().max(1.0) as f32)
    }

    /// How many pixels wide and high an image of any size can be.
    pub fn pixels(&self) -> (u32, u32) {
        ((self.width * self.scale).ceil() as u32, (self.height * self.scale).ceil() as u32)
    }

    /// An image of this size, made of so many pixels, would be blurred here.
    pub fn needs_more(&self, size: (f64, f64), pixels: (u32, u32)) -> bool {
        let (width, height) = self.fit(size);
        f64::from(width) * self.scale > f64::from(pixels.0) || f64::from(height) * self.scale > f64::from(pixels.1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn frames_in_blocks_are_measured_for_few_columns() {
        let mut columns = HashSet::new();
        let mut last = 0;
        for room in -200..2000 {
            let column = column_of(room.into(), true);
            let has = room.max(LETTER as i32) as u32;
            assert!(column <= has && column >= has - has / 8, "{room}: {column}");
            assert!(column >= last, "{room}: a wider one gets less");
            assert_eq!(column_of(room.into(), false), has);
            last = column;
            // What nested frames can have in a window as wide as a small screen.
            if room < 1000 {
                columns.insert(column);
            }
        }
        assert!(columns.len() <= 70, "{}", columns.len());
    }

    #[test]
    fn images_fit_the_text() {
        let area = Area { width: 400.0, column: 200.0, height: 300.0, scale: 2.0, scroller: 0.0 };
        for (size, want) in [
            ((40.0, 30.0), (40.0, 30.0)),
            ((800.0, 100.0), (400.0, 50.0)),
            ((400.0, 3000.0), (40.0, 300.0)),
            ((8000.0, 1.0), (400.0, 1.0)),
        ] {
            assert_eq!(area.fit(size), want, "{size:?}");
        }
        assert_eq!(area.pixels(), (800, 600));
        assert_eq!(area.of_column(0.0).fit((800.0, 100.0)), (200.0, 25.0));
        assert_eq!(area.of_column(40.0).fit((800.0, 100.0)), (160.0, 20.0));
        for (size, pixels, want) in [
            ((400.0, 3000.0), (80, 600), false),
            ((400.0, 3000.0), (79, 600), true),
            ((400.0, 3000.0), (80, 599), true),
            ((8000.0, 1.0), (800, 2), false),
        ] {
            assert_eq!(area.needs_more(size, pixels), want, "{size:?} {pixels:?}");
        }
    }
}
