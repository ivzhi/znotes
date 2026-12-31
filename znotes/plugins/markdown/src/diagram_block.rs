//! A diagram in the formatted text: its picture with buttons, or the code until there is one, and what is wrong above it.
//!
//! As in view.rs, AppKit calls the handlers directly: they only put an `Event` into the main queue.

use crate::diagram::{Explained, Need};
use crate::diagram_sheet::{self as sheet, action, List, Sheet, ViewList};
use crate::diagram_wire::Drawing;
use crate::figures::Act;
use crate::image_view::Area;
use crate::question::Question;
use crate::strings;
use crate::view::guarded;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol};
use objc2::{define_class, msg_send, sel, AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly, Message};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;
use std::time::Instant;
use znotes_plugin::Host;

/// Around the texts of the box with an error.
const INSET: f64 = 8.0;
const GAP: f64 = 4.0;
/// Of a button on the diagram, and of all of them with what is around.
const TOOL: NSSize = NSSize::new(26.0, 20.0);
const TOOLS: NSSize = NSSize::new(TOOL.width * Act::ALL.len() as f64 + 4.0, TOOL.height + 4.0);
/// Of a picture that is not of the text any more.
const OLD: f64 = 0.6;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Event {
    Sheet(sheet::Event),
    /// The view may have come to the screen or left it.
    Moved,
    /// The code is wanted: a click at this point of the window.
    Click(NSPoint),
    /// A click on the line of the error, from 1.
    Line(u32),
    /// The button of `Explained::needs` with this number. `turn`: of the answer that stood there.
    Allow {
        turn: u32,
        number: usize,
    },
}

pub type Emit = Rc<dyn Fn(Event)>;

struct Ivars {
    host: Host,
    emit: Emit,
    tools: RefCell<Option<Retained<NSView>>>,
    /// `Look::turn` of what stands there.
    turn: Cell<u32>,
    /// All that can be allowed there: the buttons move when a part of it goes.
    question: RefCell<Question<Vec<Need>>>,
}

define_class!(
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[name = "ZNMarkdownDiagramBlock"]
    #[ivars = Ivars]
    struct Root;

    unsafe impl NSObjectProtocol for Root {}

    impl Root {
        #[unsafe(method(isFlipped))]
        fn flipped(&self) -> bool {
            true
        }

        /// Everything but the buttons, the picture and the texts to select is one place to click.
        #[unsafe(method_id(hitTest:))]
        fn hit_test(&self, point: NSPoint) -> Option<Retained<NSView>> {
            let hit: Option<Retained<NSView>> = unsafe { msg_send![super(self), hitTest: point] };
            hit.map(|v| {
                let own = v.downcast_ref::<NSTextField>().is_some_and(|t| !t.isSelectable());
                let me: &NSView = self;
                if own { me.retain() } else { v }
            })
        }

        #[unsafe(method(mouseDown:))]
        fn mouse_down(&self, event: &NSEvent) {
            let keys = NSEventModifierFlags::Shift | NSEventModifierFlags::Command | NSEventModifierFlags::Option;
            // A selection up to here, or one more cursor.
            match unsafe { self.superview() }.filter(|_| event.modifierFlags().intersects(keys)) {
                Some(text) => text.mouseDown(event),
                None => self.send(Event::Click(event.locationInWindow())),
            }
        }

        #[unsafe(method(resetCursorRects))]
        fn cursors(&self) {
            self.addCursorRect_cursor(self.bounds(), &NSCursor::pointingHandCursor());
        }

        #[unsafe(method(mouseEntered:))]
        fn entered(&self, _event: &NSEvent) {
            self.show_tools(true);
        }

        #[unsafe(method(mouseExited:))]
        fn exited(&self, _event: &NSEvent) {
            self.show_tools(false);
        }

        #[unsafe(method(allow:))]
        fn allow(&self, sender: Option<&NSButton>) {
            let is_read = self.ivars().question.borrow().takes_answers(Instant::now());
            if let Some(button) = sender.filter(|_| is_read) {
                button.setEnabled(false);
                self.send(Event::Allow { turn: self.ivars().turn.get(), number: button.tag().unsigned_abs() });
            }
        }

        #[unsafe(method(goToLine:))]
        fn go_to_line(&self, sender: Option<&NSButton>) {
            if let Some(line) = sender.and_then(|b| u32::try_from(b.tag()).ok()) {
                self.send(Event::Line(line));
            }
        }

        /// znotes hides a view that is not on the screen.
        #[unsafe(method(viewDidUnhide))]
        fn unhidden(&self) {
            let _: () = unsafe { msg_send![super(self), viewDidUnhide] };
            self.send(Event::Moved);
        }

        #[unsafe(method(viewDidHide))]
        fn hidden(&self) {
            let _: () = unsafe { msg_send![super(self), viewDidHide] };
            self.show_tools(false);
            self.send(Event::Moved);
        }

        /// The first time, and when its tab is shown or left.
        #[unsafe(method(viewDidMoveToWindow))]
        fn window_changed(&self) {
            let _: () = unsafe { msg_send![super(self), viewDidMoveToWindow] };
            self.send(Event::Moved);
        }
    }
);

impl Root {
    fn send(&self, event: Event) {
        guarded(self.ivars().host, || (self.ivars().emit)(event));
    }

    /// Not hidden: VoiceOver finds the buttons at any time.
    fn show_tools(&self, on: bool) {
        if let Some(tools) = &*self.ivars().tools.borrow() {
            tools.setAlphaValue(if on { 1.0 } else { 0.0 });
        }
    }
}

/// What stands in the block.
pub struct Look<'a> {
    pub trouble: Option<Explained>,
    /// Number of the request that `trouble`, or `offers`, answers.
    pub turn: u32,
    pub engine: String,
    /// While there is no picture. `None`: the code stands above the block.
    pub code: Option<&'a str>,
    pub captions: Vec<String>,
    /// What the picture is drawn without and can be allowed. It stands under the picture.
    pub offers: Vec<Need>,
    /// The views of the text, and whether one can be taken.
    pub views: (List, bool),
}

pub struct BlockView {
    root: Retained<Root>,
    pub sheet: Sheet,
    pub views: ViewList,
    tools: Retained<NSBox>,
    frame: Retained<NSBox>,
    /// What the box with the error has, from the top.
    trouble: Vec<Retained<NSView>>,
    code: Retained<NSTextField>,
    lines: usize,
    captions: Vec<Retained<NSTextField>>,
    /// Under the captions, from the top.
    offers: Vec<Retained<NSView>>,
}

impl BlockView {
    pub fn new(host: Host, emit: Emit) -> Option<BlockView> {
        let mtm = MainThreadMarker::new()?;
        let ivars = Ivars {
            host,
            emit: emit.clone(),
            tools: RefCell::default(),
            turn: Cell::default(),
            question: RefCell::default(),
        };
        let root: Retained<Root> = unsafe { msg_send![super(Root::alloc(mtm).set_ivars(ivars)), init] };
        root.setClipsToBounds(true);
        root.setAccessibilityElement(true);
        // SAFETY: a constant of AppKit.
        root.setAccessibilityRole(Some(unsafe { NSAccessibilityGroupRole }));
        let sheet = Sheet::new(host, Rc::new(move |e| emit(Event::Sheet(e))), true, mtm);
        let target: &AnyObject = sheet.canvas();

        let menu = NSMenu::new(mtm);
        // SAFETY: the canvas takes this action and lives as long as the block.
        let open = unsafe {
            let title = NSString::from_str(&strings::OPEN_LINK.get(host));
            let item = NSMenuItem::initWithTitle_action_keyEquivalent(
                NSMenuItem::alloc(mtm),
                &title,
                Some(sel!(openLink:)),
                ns_string!(""),
            );
            item.setTarget(Some(target));
            item
        };
        let items = vec![open, NSMenuItem::separatorItem(mtm)];
        for item in &items {
            item.setHidden(true);
            menu.addItem(item);
        }
        sheet.set_link_items(items);
        let tools = NSBox::new(mtm);
        tools.setBoxType(NSBoxType::Custom);
        tools.setTitlePosition(NSTitlePosition::NoTitle);
        tools.setCornerRadius(5.0);
        tools.setBorderColor(&NSColor::separatorColor());
        tools.setFillColor(&NSColor::windowBackgroundColor());
        tools.setContentViewMargins(NSSize::new(1.0, 1.0));
        tools.setFrameSize(TOOLS);
        tools.setAlphaValue(0.0);
        let row = NSView::new(mtm);
        tools.setContentView(Some(&row));
        for (i, (act, sign)) in Act::ALL.into_iter().zip(["+", "−", "↔", "⤢", "⧉", "↓", "⤓"]).enumerate() {
            let title = NSString::from_str(&act.title().get(host));
            // SAFETY: the canvas takes these actions and lives as long as the block.
            let (button, item) = unsafe {
                let button = NSButton::buttonWithTitle_target_action(
                    &NSString::from_str(sign),
                    Some(target),
                    Some(action(act)),
                    mtm,
                );
                let item = NSMenuItem::initWithTitle_action_keyEquivalent(
                    NSMenuItem::alloc(mtm),
                    &title,
                    Some(action(act)),
                    ns_string!(""),
                );
                item.setTarget(Some(target));
                (button, item)
            };
            button.setBordered(false);
            button.setToolTip(Some(&title));
            button.setAccessibilityLabel(Some(&title));
            button.setFrame(NSRect::new(NSPoint::new(TOOL.width * i as f64, 0.0), TOOL));
            row.addSubview(&button);
            menu.addItem(&item);
        }
        // SAFETY: the items of the menu live as long as it does.
        unsafe { sheet.canvas().setMenu(Some(&menu)) };

        let frame = NSBox::new(mtm);
        frame.setBoxType(NSBoxType::Custom);
        frame.setTitlePosition(NSTitlePosition::NoTitle);
        frame.setCornerRadius(4.0);
        frame.setBorderColor(&NSColor::separatorColor());
        let code = NSTextField::labelWithString(ns_string!(""), mtm);
        code.setLineBreakMode(NSLineBreakMode::ByClipping);
        code.setMaximumNumberOfLines(0);
        // As znotes shows code.
        code.setDrawsBackground(true);
        code.setBackgroundColor(Some(&NSColor::labelColor().colorWithAlphaComponent(0.07)));
        let picture: &NSView = sheet.view();
        let views = ViewList::new(host, sheet.canvas());
        for view in [views.view(), &frame, &code, picture, &tools] as [&NSView; 5] {
            root.addSubview(view);
        }
        let over: &NSView = &tools;
        *root.ivars().tools.borrow_mut() = Some(over.retain());
        // SAFETY: the owner is the view itself.
        let area = unsafe {
            NSTrackingArea::initWithRect_options_owner_userInfo(
                NSTrackingArea::alloc(),
                NSRect::ZERO,
                NSTrackingAreaOptions::MouseEnteredAndExited
                    | NSTrackingAreaOptions::ActiveInKeyWindow
                    | NSTrackingAreaOptions::InVisibleRect,
                Some(&root),
                None,
            )
        };
        root.addTrackingArea(&area);
        Some(BlockView {
            root,
            sheet,
            views,
            tools,
            frame,
            trouble: Vec::new(),
            code,
            lines: 0,
            captions: Vec::new(),
            offers: Vec::new(),
        })
    }

    /// A drawing that is not the one there.
    pub fn draw(&mut self, drawing: Arc<Drawing>, label: &str) {
        self.sheet.show(drawing, label, true);
        self.root.setAccessibilityLabel(Some(&NSString::from_str(label)));
    }

    /// Everything but the picture. `layout` has to follow.
    pub fn tell(&mut self, look: Look<'_>) {
        let host = self.root.ivars().host;
        let mtm = self.root.mtm();
        let small = NSFont::smallSystemFontSize();
        self.root.ivars().turn.set(look.turn);
        self.trouble.drain(..).for_each(|v| v.removeFromSuperview());
        self.captions.drain(..).for_each(|v| v.removeFromSuperview());
        self.offers.drain(..).for_each(|v| v.removeFromSuperview());
        let (list, enabled) = look.views;
        self.views.fill(list, enabled);
        let has_picture = self.sheet.drawing().is_some();
        let is_wrong = look.trouble.is_some();
        self.frame.setHidden(!is_wrong);
        let label = |text: &str, font: &NSFont, color: &NSColor| {
            let l = NSTextField::wrappingLabelWithString(&NSString::from_str(text), mtm);
            l.setFont(Some(font));
            l.setTextColor(Some(color));
            l.setSelectable(true);
            self.root.addSubview(&l);
            l
        };
        let (plain, dim) = (NSColor::labelColor(), NSColor::secondaryLabelColor());
        let ask = |needs: &[Need], to: &mut Vec<Retained<NSView>>| {
            if !needs.is_empty() {
                self.root.ivars().question.borrow_mut().show(needs.to_vec(), Instant::now());
            }
            for (i, need) in needs.iter().enumerate() {
                to.push(Retained::into_super(Retained::into_super(label(
                    &need.text,
                    &NSFont::systemFontOfSize(small),
                    &plain,
                ))));
                // SAFETY: a constant of AppKit.
                let mono = NSFont::monospacedSystemFontOfSize_weight(small, unsafe { NSFontWeightRegular });
                to.push(Retained::into_super(Retained::into_super(label(&need.list.join("\n"), &mono, &plain))));
                let target: &AnyObject = &self.root;
                // SAFETY: the root takes this action and lives as long as the button.
                let button = unsafe {
                    NSButton::buttonWithTitle_target_action(
                        &NSString::from_str(&need.button),
                        Some(target),
                        Some(sel!(allow:)),
                        mtm,
                    )
                };
                button.setControlSize(NSControlSize::Small);
                button.setFont(Some(&NSFont::systemFontOfSize(small)));
                button.setTag(i as isize);
                button.setAccessibilityLabel(Some(&NSString::from_str(&format!("{}: {}", need.button, need.text))));
                self.root.addSubview(&button);
                to.push(Retained::into_super(Retained::into_super(button)));
            }
        };
        if let Some(trouble) = look.trouble {
            let mut add = |view: &NSView| self.trouble.push(view.retain());
            if has_picture {
                add(&label(&strings::OLD_DIAGRAM.get(host), &NSFont::boldSystemFontOfSize(small), &plain));
            }
            if !trouble.reason.is_empty() {
                let text = label(&trouble.reason, &NSFont::systemFontOfSize(small), &plain);
                if trouble.line > 0 {
                    link_line(&self.root, &text, &trouble.at, trouble.line);
                }
                add(&text);
            }
            ask(&trouble.needs, &mut self.trouble);
            let mut add = |view: &NSView| self.trouble.push(view.retain());
            add(&label(&look.engine, &NSFont::systemFontOfSize(small), &dim));
        }
        for text in &look.captions {
            self.captions.push(label(text, &NSFont::systemFontOfSize(small), &dim));
        }
        ask(&look.offers, &mut self.offers);
        self.sheet.view().setHidden(!has_picture);
        self.sheet.view().setAlphaValue(if is_wrong { OLD } else { 1.0 });
        self.sheet.canvas().setToolTip(Some(&NSString::from_str(&look.engine)));
        self.tools.setHidden(!has_picture);
        let code = look.code.filter(|_| !has_picture).map(|c| c.trim_end_matches('\n'));
        self.code.setHidden(code.is_none());
        self.lines = code.map_or(0, lines);
        if let Some(code) = code {
            self.code.setStringValue(&NSString::from_str(code));
        }
        if !has_picture {
            self.root.setAccessibilityLabel(Some(&NSString::from_str(&strings::DIAGRAM.get(host))));
        }
    }

    /// Puts everything in its place and returns the size of the block. `zoom`: `None`, the whole diagram is seen.
    pub fn layout(&mut self, area: Area, font: f64, zoom: Option<f64>) -> (f32, f32) {
        let place = |view: &NSView, x: f64, y: f64, w: f64, h: f64| {
            view.setFrame(NSRect::new(NSPoint::new(x, y), NSSize::new(w.max(0.0), h.max(0.0))));
        };
        let picture = self.sheet.drawing().map(|d| fit(d.size, area, zoom));
        let has_texts = !self.trouble.is_empty() || !self.captions.is_empty() || !self.offers.is_empty();
        // The buttons are on the picture.
        let small = TOOLS.width + 2.0 * GAP;
        let least = if has_texts || picture.is_none() { area.column } else { small };
        let popup = self.views.view();
        let list = (!popup.isHidden()).then(|| popup.fittingSize());
        let width = picture.map_or(0.0, |p| p.0).max(least).max(list.map_or(0.0, |l| l.width)).min(area.width);
        let mut y = 0.0;
        if let Some(size) = list {
            place(popup, 0.0, 0.0, size.width.min(width), size.height);
            y = size.height + GAP;
        }
        if !self.trouble.is_empty() {
            let top = y;
            y += INSET;
            for view in &self.trouble {
                let (w, h) = size_of(view, width - 2.0 * INSET);
                place(view, INSET, y, w, h);
                y += h + GAP;
            }
            y += INSET - GAP;
            place(&self.frame, 0.0, top, width, y - top);
            y += GAP;
        }
        match picture {
            Some((w, h)) => {
                let w = w.max(small).min(width);
                place(self.sheet.view(), 0.0, y, w, h);
                self.sheet.set_zoom(zoom);
                place(&self.tools, (w - TOOLS.width - GAP).max(0.0), y + GAP, TOOLS.width, TOOLS.height);
                y += h;
            }
            None => {
                // SAFETY: a constant of AppKit.
                let mono = NSFont::monospacedSystemFontOfSize_weight(font, unsafe { NSFontWeightRegular });
                self.code.setFont(Some(&mono));
                // SAFETY: on the main thread, the view is retained at once.
                let text = unsafe { self.root.superview() }.and_then(|v| v.downcast::<NSTextView>().ok());
                if let Some(color) = text.and_then(|t| t.textColor()) {
                    self.code.setTextColor(Some(&color));
                }
                let h = code_height(self.lines, font);
                place(&self.code, 0.0, y, width, h);
                y += h;
            }
        }
        for text in &self.captions {
            let h = height_of(text, width);
            place(text, 0.0, y + GAP, width, h);
            y += GAP + h;
        }
        for view in &self.offers {
            let (w, h) = size_of(view, width);
            place(view, 0.0, y + GAP, w, h);
            y += GAP + h;
        }
        (width.ceil() as f32, y.ceil().max(1.0) as f32)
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

    pub fn is_dark(&self) -> bool {
        sheet::is_dark(&self.root)
    }

    /// Gives the keyboard to the text around.
    pub fn focus_text(&self) {
        // SAFETY: on the main thread, the view is retained at once.
        if let (Some(text), Some(window)) = (unsafe { self.root.superview() }, self.root.window()) {
            window.makeFirstResponder(Some(&text));
        }
    }

    /// Tests: what is written there, from the top.
    pub fn texts(&self) -> Vec<String> {
        let of = |view: &Retained<NSView>| match (view.downcast_ref::<NSTextField>(), view.downcast_ref::<NSButton>()) {
            (Some(t), _) => Some(t.stringValue().to_string()),
            (_, Some(b)) => Some(format!("[{}]", b.title())),
            _ => None,
        };
        let mut out: Vec<String> = self.trouble.iter().filter_map(of).collect();
        if !self.code.isHidden() {
            out.push(format!("code: {}", self.code.stringValue()));
        }
        out.extend(self.captions.iter().map(|c| c.stringValue().to_string()));
        out.extend(self.offers.iter().filter_map(of));
        out
    }

    /// Tests: how far from the top of the block the picture starts, 0 without one.
    pub fn picture_top(&self) -> f64 {
        self.sheet.drawing().map_or(0.0, |_| self.sheet.view().frame().origin.y)
    }

    /// Tests: size, label and frame of the picture, as the view has them.
    pub fn place(&self) -> ((f64, f64), String) {
        let size = self.root.frame().size;
        let label = self.root.accessibilityLabel().map(|l| l.to_string()).unwrap_or_default();
        ((size.width, size.height), label)
    }

    /// Tests: a click of the mouse at a point of the window, with all that decides who gets it.
    pub fn click(&self, at: NSPoint) -> Option<()> {
        let window = self.root.window()?;
        let content = window.contentView()?;
        // SAFETY: on the main thread, the view is retained at once.
        let hit = content.hitTest(unsafe { content.superview() }?.convertPoint_fromView(at, None))?;
        if let Some(button) = hit.downcast_ref::<NSButton>() {
            // SAFETY: a plain call.
            unsafe { button.performClick(None) };
            return Some(());
        }
        hit.mouseDown(&*mouse(&window, NSEventType::LeftMouseDown, at)?);
        Some(())
    }

    /// Tests: a point of the window on the line of the error.
    pub fn line_point(&self) -> Option<NSPoint> {
        let mut texts = self.trouble.iter().filter_map(|v| v.downcast_ref::<NSTextField>());
        let button = texts.find_map(|t| t.subviews().iter().find_map(|v| v.downcast::<NSButton>().ok()))?;
        let size = button.bounds().size;
        Some(button.convertPoint_toView(NSPoint::new(size.width / 2.0, size.height / 2.0), None))
    }

    /// Tests: the menu there, without what is hidden. `press`: the first item is chosen.
    pub fn menu(&self, at: NSPoint, press: bool) -> Option<Vec<String>> {
        let window = self.root.window()?;
        let menu = self.sheet.canvas().menuForEvent(&*mouse(&window, NSEventType::RightMouseDown, at)?)?;
        let shown: Vec<_> = menu.itemArray().iter().filter(|i| !i.isHidden() && !i.isSeparatorItem()).collect();
        if press {
            menu.performActionForItemAtIndex(menu.indexOfItem(shown.first()?));
        }
        Some(shown.iter().map(|i| i.title().to_string()).collect())
    }

    /// Tests: as if a button of the error were pressed.
    pub fn press(&self, number: usize) {
        let buttons = self.trouble.iter().chain(&self.offers).filter_map(|v| v.downcast_ref::<NSButton>());
        if let Some(button) = buttons.into_iter().nth(number) {
            // SAFETY: a plain call.
            unsafe { button.performClick(None) };
        }
    }
}

/// Of a text or a button in a column.
fn size_of(view: &NSView, width: f64) -> (f64, f64) {
    match view.downcast_ref::<NSTextField>() {
        Some(text) => (width, height_of(text, width)),
        None => {
            let size = view.fittingSize();
            (size.width, size.height)
        }
    }
}

/// The text starts with `at`, the number of a line: that is a link to it. A button is there for the mouse and for
/// VoiceOver, on the words of the text, which can be selected with the rest from its end.
fn link_line(root: &Root, text: &NSTextField, at: &str, line: u32) {
    let all = text.stringValue();
    let link = NSRange::new(0, NSString::from_str(at).length().min(all.length()));
    let Some(font) = text.font() else { return };
    let attributed = NSMutableAttributedString::from_nsstring(&all);
    // SAFETY: constants of AppKit with values of their types, for ranges of this text.
    let size = unsafe {
        let whole = NSRange::new(0, all.length());
        attributed.addAttribute_value_range(NSFontAttributeName, &font, whole);
        attributed.addAttribute_value_range(NSForegroundColorAttributeName, &NSColor::labelColor(), whole);
        attributed.addAttribute_value_range(NSForegroundColorAttributeName, &NSColor::linkColor(), link);
        attributed.attributedSubstringFromRange(link).size()
    };
    text.setAttributedStringValue(&attributed);
    let target: &AnyObject = root;
    // SAFETY: the root takes this action and lives as long as the button.
    let button = unsafe {
        let title = NSString::from_str(at);
        NSButton::buttonWithTitle_target_action(&title, Some(target), Some(sel!(goToLine:)), root.mtm())
    };
    button.setTransparent(true);
    button.setTag(line as isize);
    // A label has two points before its text.
    button.setFrame(NSRect::new(NSPoint::ZERO, NSSize::new(size.width + 4.0, size.height + 2.0)));
    text.addSubview(&button);
}

/// Tests: an event of the mouse.
pub fn mouse(window: &NSWindow, kind: NSEventType, at: NSPoint) -> Option<Retained<NSEvent>> {
    NSEvent::mouseEventWithType_location_modifierFlags_timestamp_windowNumber_context_eventNumber_clickCount_pressure(
        kind,
        at,
        NSEventModifierFlags::empty(),
        0.0,
        window.windowNumber(),
        None,
        0,
        1,
        1.0,
    )
}

fn lines(text: &str) -> usize {
    text.split('\n').count()
}

/// Of a block that has nothing to show under its code yet: the picture will come there.
pub fn empty_size(area: Area) -> (f32, f32) {
    (area.column.ceil() as f32, 1.0)
}

/// Of a block that has no picture yet, before it has been on the screen.
pub fn code_size(text: &str, area: Area, font: f64) -> (f32, f32) {
    let height = code_height(lines(text.trim_end_matches('\n')), font);
    (area.column.ceil() as f32, height.ceil() as f32)
}

/// The font of code has lines of about this height.
fn code_height(lines: usize, font: f64) -> f64 {
    (font * 1.2).ceil() * lines as f64
}

pub fn height_of(text: &NSTextField, width: f64) -> f64 {
    let room = NSRect::new(NSPoint::ZERO, NSSize::new(width.max(1.0), 1e6));
    text.cell().map_or(0.0, |c| c.cellSizeForBounds(room).height.ceil())
}

/// The place for a diagram: not wider than the text, not higher than its visible part.
pub fn fit(size: (f64, f64), area: Area, zoom: Option<f64>) -> (f64, f64) {
    let zoom = zoom.unwrap_or_else(|| whole(size, area));
    ((size.0 * zoom).ceil().min(area.width), (size.1 * zoom).ceil().min(area.height))
}

/// The zoom that shows a whole diagram.
pub fn whole(size: (f64, f64), area: Area) -> f64 {
    (area.width / size.0).min(area.height / size.1).min(1.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_diagram_fits_the_window() {
        let area = Area { width: 400.0, column: 200.0, height: 300.0, scale: 2.0, scroller: 0.0 };
        for (size, zoom, want) in [
            ((40.0, 30.0), None, (40.0, 30.0)),
            ((800.0, 100.0), None, (400.0, 50.0)),
            ((400.0, 3000.0), None, (40.0, 300.0)),
            ((100.0, 50.0), Some(2.0), (200.0, 100.0)),
            ((800.0, 1000.0), Some(4.0), (400.0, 300.0)),
        ] {
            assert_eq!(fit(size, area, zoom), want, "{size:?} {zoom:?}");
        }
    }

    #[test]
    fn code_takes_as_much_as_its_lines() {
        let area = Area { width: 400.0, column: 200.0, height: 300.0, scale: 2.0, scroller: 0.0 };
        assert_eq!(code_size("a\nb\n", area, 13.0), (200.0, 32.0));
        assert_eq!(code_size("a", area, 10.0), (200.0, 12.0));
    }
}
