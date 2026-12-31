//! The field in which a cell is changed: a text view over the table, at the place of the cell.
//!
//! What was typed is written at once, not through the main queue: "Save", "Close Tab" and "Quit" come right after. znotes does
//! not tell a plugin about them before they happen, so the field ends itself: on a command of a menu it does not have, on a
//! click outside, when the keys go elsewhere, and when it leaves the window.

use super::block::{Block, Move};
use super::cell::{with_breaks, Target};
use super::soft;
use super::view::{ns_string, text_width, Grid, Msg, Shared};
use crate::parse::Break;
use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol, Sel};
use objc2::{define_class, msg_send, sel, AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::ptr::NonNull;
use std::rc::Rc;

/// UTF-16 units of a value that can be changed in its cell.
pub const LONGEST: usize = 1_000_000;
/// A longer text is not measured, and one in pieces neither: it takes all the room there is.
const MEASURED: usize = 20_000;
/// The field is not wider than this, if its column is not.
const WIDEST: f64 = 480.0;
const BORDER: f64 = 2.0;

/// The cell that is open.
pub struct Editing {
    pub target: Target,
    text: Retained<CellText>,
    frame: Retained<NSBox>,
    /// Sees the clicks outside.
    monitor: Option<Retained<AnyObject>>,
    /// The text of its record was changed by somebody else: there is no place to write to.
    pub is_lost: bool,
}

pub struct Ivars {
    shared: Rc<Shared>,
    line_break: Break,
    /// ⌘Z in the field is about the field only.
    undo: Retained<NSUndoManager>,
    name: Retained<NSString>,
    /// Nobody else keeps it. See `CellText::content`.
    _content: Retained<NSTextContentStorage>,
}

define_class!(
    #[unsafe(super(NSTextView))]
    #[thread_kind = MainThreadOnly]
    #[ivars = Ivars]
    pub struct CellText;

    impl CellText {
        #[unsafe(method_id(undoManager))]
        fn undo_manager(&self) -> Option<Retained<NSUndoManager>> {
            Some(self.ivars().undo.clone())
        }

        #[unsafe(method(undo:))]
        fn undo(&self, _sender: Option<&AnyObject>) {
            self.ivars().shared.guarded(|| self.ivars().undo.undo());
        }

        #[unsafe(method(redo:))]
        fn redo(&self, _sender: Option<&AnyObject>) {
            self.ivars().shared.guarded(|| self.ivars().undo.redo());
        }

        #[unsafe(method(validateUserInterfaceItem:))]
        fn validate(&self, item: &AnyObject) -> bool {
            let action: Option<Sel> = unsafe { msg_send![item, action] };
            if action == Some(sel!(undo:)) {
                return self.ivars().undo.canUndo().into();
            }
            if action == Some(sel!(redo:)) {
                return self.ivars().undo.canRedo().into();
            }
            unsafe { msg_send![super(self), validateUserInterfaceItem: item] }
        }

        #[unsafe(method(keyDown:))]
        fn key_down(&self, event: &NSEvent) {
            let is_done = self.ivars().shared.guarded(|| {
                let flags = event.modifierFlags();
                let key = event.charactersIgnoringModifiers().and_then(|c| c.to_string().chars().next());
                if !matches!(key, Some('\r' | '\u{3}')) || self.is_composing() {
                    return false;
                }
                let is_break = flags.intersects(NSEventModifierFlags::Shift | NSEventModifierFlags::Option);
                if is_break && !flags.contains(NSEventModifierFlags::Command) {
                    self.put(self.ivars().line_break.text());
                }
                is_break
            });
            if !is_done {
                let _: () = unsafe { msg_send![super(self), keyDown: event] };
            }
        }

        #[unsafe(method(doCommandBySelector:))]
        fn do_command(&self, command: Sel) {
            let is_done = self.ivars().shared.guarded(|| {
                if command == sel!(insertNewline:) {
                    self.finish(Some(Move::Down));
                } else if command == sel!(insertTab:) {
                    self.finish(Some(Move::Right));
                } else if command == sel!(insertBacktab:) {
                    self.finish(Some(Move::Left));
                } else if command == sel!(insertLineBreak:) || command == sel!(insertNewlineIgnoringFieldEditor:) {
                    self.put(self.ivars().line_break.text());
                } else if command == sel!(cancelOperation:) || command == sel!(complete:) {
                    // Esc.
                    self.ivars().shared.with_grid(|g| g.close_editor());
                } else {
                    return false;
                }
                true
            });
            if !is_done {
                let _: () = unsafe { msg_send![super(self), doCommandBySelector: command] };
            }
        }

        /// Typed, dictated, put in by an input method.
        #[unsafe(method(insertText:replacementRange:))]
        fn insert(&self, text: &AnyObject, range: NSRange) {
            let changed = self.ivars().shared.guarded(|| {
                let plain = text.downcast_ref::<NSAttributedString>().map(|t| t.string());
                let plain = plain.or_else(|| text.downcast_ref::<NSString>().map(|t| t.copy()))?.to_string();
                plain.contains(['\r', '\n']).then(|| ns_string(&with_breaks(&plain, self.ivars().line_break)))
            });
            let text: &AnyObject = changed.as_deref().map_or(text, |t| t);
            let _: () = unsafe { msg_send![super(self), insertText: text, replacementRange: range] };
        }

        #[unsafe(method(paste:))]
        fn paste(&self, _sender: Option<&AnyObject>) {
            self.ivars().shared.guarded(|| self.paste_from(&NSPasteboard::generalPasteboard()));
        }

        #[unsafe(method(pasteAsPlainText:))]
        fn paste_plain(&self, _sender: Option<&AnyObject>) {
            self.ivars().shared.guarded(|| self.paste_from(&NSPasteboard::generalPasteboard()));
        }

        #[unsafe(method(pasteAsRichText:))]
        fn paste_rich(&self, _sender: Option<&AnyObject>) {
            self.ivars().shared.guarded(|| self.paste_from(&NSPasteboard::generalPasteboard()));
        }

        /// From a service of macOS.
        #[unsafe(method(readSelectionFromPasteboard:type:))]
        fn read_selection(&self, board: &NSPasteboard, _kind: &NSString) -> bool {
            self.ivars().shared.guarded(|| self.paste_from(board))
        }

        /// Files dropped on the window open as tabs.
        #[unsafe(method(updateDragTypeRegistration))]
        fn update_drag_types(&self) {
            self.unregisterDraggedTypes();
        }

        #[unsafe(method(didChangeText))]
        fn changed(&self) {
            let _: () = unsafe { msg_send![super(self), didChangeText] };
            self.ivars().shared.guarded(|| self.ivars().shared.with_grid(|g| g.place_editor()));
        }

        #[unsafe(method(resignFirstResponder))]
        fn resign_first_responder(&self) -> bool {
            self.leave();
            unsafe { msg_send![super(self), resignFirstResponder] }
        }

        #[unsafe(method(viewWillMoveToWindow:))]
        fn will_move(&self, window: Option<&NSWindow>) {
            if window.is_none() {
                self.leave();
            }
            let _: () = unsafe { msg_send![super(self), viewWillMoveToWindow: window] };
        }

        #[unsafe(method_id(accessibilityLabel))]
        fn label(&self) -> Option<Retained<NSString>> {
            Some(self.ivars().name.clone())
        }
    }
);

impl CellText {
    fn new(mtm: MainThreadMarker, shared: Rc<Shared>, line_break: Break, value: &str, name: &str) -> Retained<Self> {
        let font = shared.font.clone();
        let (undo, name) = (NSUndoManager::new(mtm), ns_string(name));
        // TextKit 2: only it takes a long line in pieces. Asked for its `layoutManager`, the view would go over to TextKit 1.
        let content = soft::content();
        let layout = NSTextLayoutManager::new();
        content.addTextLayoutManager(&layout);
        let container = NSTextContainer::initWithSize(NSTextContainer::alloc(), NSSize::new(100.0, 10_000_000.0));
        container.setWidthTracksTextView(true);
        container.setLineFragmentPadding(2.0);
        layout.setTextContainer(Some(&container));
        let this = Self::alloc(mtm).set_ivars(Ivars { shared, line_break, undo, name, _content: content });
        let frame = NSRect::new(NSPoint::ZERO, NSSize::new(100.0, 18.0));
        // SAFETY: an initializer of a text view.
        let this: Retained<Self> = unsafe { msg_send![super(this), initWithFrame: frame, textContainer: &*container] };
        this.setRichText(false);
        this.setImportsGraphics(false);
        this.setUsesFindBar(false);
        this.setAllowsUndo(true);
        // The value is what is typed.
        this.setAutomaticQuoteSubstitutionEnabled(false);
        this.setAutomaticDashSubstitutionEnabled(false);
        this.setAutomaticTextReplacementEnabled(false);
        this.setAutomaticSpellingCorrectionEnabled(false);
        this.setAutomaticLinkDetectionEnabled(false);
        this.setAutomaticDataDetectionEnabled(false);
        this.setAutomaticTextCompletionEnabled(false);
        this.setContinuousSpellCheckingEnabled(false);
        this.setGrammarCheckingEnabled(false);
        this.setSmartInsertDeleteEnabled(false);
        this.setDrawsBackground(false);
        this.setTextColor(Some(&NSColor::controlTextColor()));
        this.setFont(Some(&font));
        this.setTextContainerInset(NSSize::new(0.0, 0.0));
        this.setMinSize(NSSize::ZERO);
        this.setMaxSize(NSSize::new(10_000_000.0, 10_000_000.0));
        this.setVerticallyResizable(true);
        this.setHorizontallyResizable(false);
        this.setAutoresizingMask(NSAutoresizingMaskOptions::ViewWidthSizable);
        this.setString(&ns_string(value));
        this.setSelectedRange(NSRange::new(this.length(), 0));
        this
    }

    /// An input method has not finished its text.
    fn is_composing(&self) -> bool {
        NSTextInputClient::hasMarkedText(self as &NSTextView)
    }

    fn length(&self) -> usize {
        self.storage().map_or(0, |s| s.length())
    }

    /// Asked of the text view and not of `ivars`. When the same version of the plugin was installed once more, the class and
    /// its methods are those of the library before, and only they know where `ivars` are. This is called from outside of them.
    fn content(&self) -> Option<Retained<NSTextContentStorage>> {
        self.textLayoutManager()?.textContentManager()?.downcast().ok()
    }

    fn storage(&self) -> Option<Retained<NSTextStorage>> {
        self.content()?.textStorage()
    }

    /// Of the whole text at its width now.
    fn height(&self) -> Option<f64> {
        let layout = self.textLayoutManager()?;
        layout.ensureLayoutForRange(&self.content()?.documentRange());
        let used = layout.usageBoundsForTextContainer();
        Some(used.origin.y + used.size.height)
    }

    /// In the place of the selection, as if it was typed.
    fn put(&self, text: &str) {
        let anywhere = NSRange::new(NSNotFound as usize, 0);
        let _: () = unsafe { msg_send![self, insertText: &*ns_string(text), replacementRange: anywhere] };
    }

    /// All of it goes into this cell, with its tabs and lines.
    fn paste_from(&self, board: &NSPasteboard) -> bool {
        // SAFETY: a constant of AppKit.
        let text = board.stringForType(unsafe { NSPasteboardTypeString });
        if let Some(text) = &text {
            self.put(&text.to_string());
        }
        text.is_some()
    }

    fn finish(&self, to: Option<Move>) {
        let shared = &self.ivars().shared;
        if (shared.write)() {
            if let Some(to) = to {
                shared.with_grid(|g| g.go(to, false));
            }
        }
    }

    /// The window is in the middle of giving the keys to another view: the field goes away after that.
    fn leave(&self) {
        let shared = &self.ivars().shared;
        shared.guarded(|| {
            if shared.editing.borrow().is_some() {
                let before = shared.leaving.replace(true);
                (shared.write)();
                shared.leaving.set(before);
            }
        });
    }
}

impl Shared {
    fn with_grid(&self, f: impl FnOnce(&Grid)) {
        let grid = self.grid.borrow().load();
        if let Some(grid) = grid {
            f(&grid);
        }
    }

    /// The open cell and the text in it, with what an input method has not finished.
    pub fn typed(&self) -> Option<(Target, String, bool)> {
        let text = self.editing.borrow().as_ref()?.text.clone();
        if text.is_composing() {
            if let Some(input) = text.inputContext() {
                input.discardMarkedText();
            }
            NSTextInputClient::unmarkText(&**text);
        }
        let editing = self.editing.borrow();
        let editing = editing.as_ref()?;
        Some((editing.target.clone(), text.string().to_string(), editing.is_lost))
    }

    /// Tests.
    pub fn open_text(&self) -> Option<String> {
        self.editing.borrow().as_ref().map(|e| e.text.string().to_string())
    }

    /// A command of a menu is about to run. The field knows what to do with its own ones, the others see the text of the file.
    pub fn menu_acts(&self, action: Option<Sel>) {
        let text = self.editing.borrow().as_ref().map(|e| e.text.clone());
        if text.is_some_and(|t| action.is_none_or(|a| !t.respondsToSelector(a))) {
            (self.write)();
        }
    }

    fn clicked(&self, event: &NSEvent) {
        let is_outside = self.editing.borrow().as_ref().is_some_and(|e| {
            let is_here = e.frame.window().is_some_and(|w| w.windowNumber() == event.windowNumber());
            let at = e.frame.convertPoint_fromView(event.locationInWindow(), None);
            is_here && !NSPointInRect(at, e.frame.bounds())
        });
        if is_outside {
            (self.write)();
        }
    }
}

impl Grid {
    /// Opens the current cell. False: another one could not be written, so it is still open and has the keys again.
    pub fn edit(&self) -> bool {
        let shared = self.shared();
        if shared.editing.borrow().is_some() && !(shared.write)() {
            self.return_to_editor();
            return false;
        }
        self.open_cell();
        true
    }

    /// The keys go to the cell that is open.
    pub fn return_to_editor(&self) {
        let open = self.shared().editing.borrow().as_ref().map(|e| (e.text.clone(), e.target.cell));
        let Some((text, cell)) = open else { return };
        self.reveal(cell);
        if let Some(w) = self.window() {
            w.makeFirstResponder(Some(&text));
        }
    }

    fn open_cell(&self) {
        let shared = self.shared();
        let Some(cell) = shared.block.get().map(|b| b.head) else { return };
        if !shared.fresh.get() {
            // The text is being read. What is typed until then waits, too.
            *shared.waiting.borrow_mut() = Some(vec![]);
            return;
        }
        let Some(data) = shared.data() else { return };
        let Some(target) = data.target(cell) else { return };
        if target.value.len() > LONGEST && target.value.encode_utf16().count() > LONGEST {
            return (shared.emit)(Msg::TooLong);
        }
        self.close_popover();
        self.reveal(cell);
        let mtm = self.mtm();
        let name = super::view::place(shared.host, &data, cell);
        let text = CellText::new(mtm, shared.clone(), data.line_break, &target.value, &name);
        let scroll = NSScrollView::new(mtm);
        scroll.setBorderType(NSBorderType::NoBorder);
        scroll.setDrawsBackground(false);
        scroll.setHasVerticalScroller(true);
        scroll.setAutohidesScrollers(true);
        scroll.setDocumentView(Some(&text));
        let frame = NSBox::new(mtm);
        frame.setBoxType(NSBoxType::Custom);
        frame.setTitlePosition(NSTitlePosition::NoTitle);
        frame.setBorderWidth(BORDER);
        frame.setBorderColor(&NSColor::controlAccentColor());
        frame.setFillColor(&NSColor::textBackgroundColor());
        frame.setContentViewMargins(NSSize::ZERO);
        frame.setContentView(Some(&scroll));
        let weak = Rc::downgrade(shared);
        let seen = RcBlock::new(move |event: NonNull<NSEvent>| -> *mut NSEvent {
            if let Some(shared) = weak.upgrade() {
                // SAFETY: AppKit gives an event that lives for the call.
                shared.guarded(|| shared.clicked(unsafe { event.as_ref() }));
            }
            event.as_ptr()
        });
        let clicks = NSEventMask::LeftMouseDown | NSEventMask::RightMouseDown | NSEventMask::OtherMouseDown;
        // SAFETY: the block gives back the event it got.
        let monitor = unsafe { NSEvent::addLocalMonitorForEventsMatchingMask_handler(clicks, &seen) };
        let editing = Editing { target, text: text.clone(), frame: frame.clone(), monitor, is_lost: false };
        let old = shared.editing.replace(Some(editing));
        debug_assert!(old.is_none());
        self.addSubview(&frame);
        self.place_editor();
        if let Some(w) = self.window() {
            w.makeFirstResponder(Some(&text));
        }
    }

    /// The field is as large as its text needs, over the cell and what is behind it.
    pub fn place_editor(&self) {
        let open = self.shared().editing.borrow().as_ref().map(|e| (e.text.clone(), e.frame.clone(), e.target.cell));
        let Some((text, frame, (row, column))) = open else { return };
        if column as isize >= self.numberOfColumns() || row as isize >= self.numberOfRows() {
            return;
        }
        let cell = self.frameOfCellAtColumn_row(column as isize, row as isize);
        let seen = self.visibleRect();
        let (right, bottom) = (seen.origin.x + seen.size.width, seen.origin.y + seen.size.height);
        let least = NSSize::new(cell.size.width + 2.0, cell.size.height + 2.0 * BORDER);
        let is_long = text.length() > MEASURED || text.storage().is_some_and(|s| soft::is_divided(&s));
        let most = (right - cell.origin.x).min(WIDEST).max(least.width);
        let width = match is_long {
            true => most,
            false => {
                (text_width(&text.string().to_string(), &self.shared().font) + 2.0 * BORDER).clamp(least.width, most)
            }
        };
        let highest = (seen.size.height * 0.7).max(least.height);
        let mut place = NSRect::new(
            NSPoint::new(cell.origin.x - 1.0, cell.origin.y - BORDER),
            NSSize::new(width, if is_long { highest } else { frame.frame().size.height.max(least.height) }),
        );
        frame.setFrame(place);
        // The box gives its content the right width only now. Later, the whole text would be laid out once more.
        frame.layoutSubtreeIfNeeded();
        if !is_long {
            if let Some(used) = text.height() {
                place.size.height = (used + 2.0 * BORDER).ceil().clamp(least.height, highest);
            }
        }
        let is_seen = cell.origin.y >= seen.origin.y && cell.origin.y < bottom;
        if is_seen {
            // Over the first row are the titles.
            place.origin.y = place.origin.y.max(seen.origin.y);
        }
        if is_seen && place.origin.y + place.size.height > bottom {
            place.origin.y = (bottom - place.size.height).max(seen.origin.y);
        }
        frame.setFrame(place);
        frame.layoutSubtreeIfNeeded();
        text.scrollRangeToVisible(NSText::selectedRange(&text));
    }

    /// The field goes away, whatever is in it. The keys go back to the table.
    pub fn close_editor(&self) {
        let shared = self.shared();
        let editing = shared.editing.borrow_mut().take();
        let Some(editing) = editing else { return };
        if let Some(monitor) = &editing.monitor {
            // SAFETY: it came from `addLocalMonitorForEvents`.
            unsafe { NSEvent::removeMonitor(monitor) };
        }
        self.redraw();
        if shared.leaving.get() {
            editing.frame.setAlphaValue(0.0);
            shared.closed.borrow_mut().push(editing.frame);
            return (shared.emit)(Msg::Closed);
        }
        if let Some(w) = self.window() {
            if w.firstResponder().is_some_and(|r| std::ptr::addr_eq(&*r, &*editing.text)) {
                w.makeFirstResponder(Some(self));
            }
        }
        editing.frame.removeFromSuperview();
    }

    /// The text has been read: what was typed meanwhile goes on.
    pub fn replay(&self) {
        let Some(keys) = self.shared().waiting.borrow_mut().take() else { return };
        if !self.edit() {
            // They are not for the cell that is open.
            return;
        }
        for key in keys {
            if let Some(to) = self.window().and_then(|w| w.firstResponder()) {
                to.keyDown(&key);
            }
        }
    }

    pub fn go(&self, to: Move, extend: bool) {
        let (Some((rows, columns)), Some(block)) = (self.size(), self.shared().block.get()) else { return };
        self.choose(Block::go(block, to, extend, rows, columns), true);
    }
}
