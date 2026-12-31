//! The table on the screen: an `NSTableView` with cells (a table with views makes one for every column, thousands of them),
//! numbers of records on the left, a strip with a message above.
//!
//! AppKit calls the methods of the classes directly, past the host. A panic there would end znotes, so every method catches
//! it, and none of them touches the state of the plugin: they only put a `Msg` into the main queue. The classes have no names
//! of their own: objc2 adds the version of the plugin, and an updated plugin does not meet the class of the version before.

use super::block::{Block, Move};
use super::cell::Target;
use super::data::{whole, Cell, Data, Shown, Sign};
use super::editor::Editing;
use super::soft;
use crate::strings;
use block2::RcBlock;
use objc2::rc::{Retained, Weak};
use objc2::runtime::{AnyObject, NSObjectProtocol, ProtocolObject, Sel};
use objc2::{define_class, msg_send, sel, AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::cell::{Cell as Slot, RefCell};
use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr::NonNull;
use std::rc::Rc;
use std::time::{Duration, Instant};
use znotes_plugin::Host;

const ROW: f64 = 18.0;
const STRIP: f64 = 30.0;
/// Widths of a column: what the content may take by itself, and what the user may set.
const NARROWEST: f64 = 36.0;
const WIDEST: f64 = 320.0;
const LIMIT: f64 = 4000.0;
/// Room in a cell and in a title that is not the text.
const PADDING: f64 = 14.0;
/// By one press of a key.
const WIDER: f64 = 24.0;
/// Columns are added in turns no longer than this.
const TURN: Duration = Duration::from_millis(40);
/// After a new width of a column AppKit places all of them anew. If more of them have to change, they are added again.
const MOST_CHANGES: usize = 50;
/// Bytes that ⌘C takes.
const CLIPBOARD: usize = 20 << 20;
/// Characters in the window with the whole value.
const LONGEST: usize = 200_000;
/// Characters of a value in a tooltip.
const TIP: usize = 1000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Msg {
    /// Another cell is the current one.
    Moved,
    /// To the text of the current cell.
    Open,
    /// To the error the table ends before.
    Error,
    /// The rest of the columns has to be added.
    Columns,
    /// The chosen cells are too much for the clipboard.
    TooMuch,
    /// The value is too long to be changed in its cell.
    TooLong,
    /// Fields that were left can be taken away.
    Closed,
}

pub type Emit = Rc<dyn Fn(Msg)>;
/// Writes the open cell into the text, now. False: it could not, and the cell is still open.
pub type Write = Rc<dyn Fn() -> bool>;
/// Widths the user has set, by column.
pub type Widths = Rc<RefCell<HashMap<usize, f64>>>;

/// What to show after new data.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Place {
    /// The same cell, the table is not scrolled.
    Same,
    /// The cell with this place of the document.
    At(u32),
}

pub struct Shared {
    pub host: Host,
    pub emit: Emit,
    pub write: Write,
    data: RefCell<Option<Rc<Data>>>,
    pub block: Slot<Option<Block>>,
    /// The data are those of the text as it is now.
    pub fresh: Slot<bool>,
    pub grid: RefCell<Weak<Grid>>,
    pub editing: RefCell<Option<Editing>>,
    /// A cell is to be opened when the text has been read, and these keys were pressed since.
    pub waiting: RefCell<Option<Vec<Retained<NSEvent>>>>,
    /// The open field is losing the keys right now.
    pub leaving: Slot<bool>,
    pub closed: RefCell<Vec<Retained<NSBox>>>,
    widths: Widths,
    /// Widths change without the user.
    quiet: Slot<bool>,
    /// Columns are being added: the table is laid out once, after all of them.
    adding: Slot<bool>,
    popover: RefCell<Option<Retained<NSPopover>>>,
    pub font: Retained<NSFont>,
    style: Retained<NSParagraphStyle>,
}

impl Shared {
    pub fn data(&self) -> Option<Rc<Data>> {
        self.data.borrow().clone()
    }

    /// A panic in `f` disables the plugin and goes no further.
    pub fn guarded<T: Default>(&self, f: impl FnOnce() -> T) -> T {
        catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|p| {
            let text = p.downcast_ref::<&str>().map(|s| s.to_string()).or_else(|| p.downcast_ref::<String>().cloned());
            let message = format!("panic in the table: {}", text.unwrap_or_default());
            // Later: disabling drops the views, and this method belongs to one of them.
            let _ = self.host.post_to_main(move |h| h.report_error(&message));
            T::default()
        })
    }

    fn cell_text(&self, cell: Cell) -> Retained<AnyObject> {
        let shown = self.data().and_then(|d| d.shown(cell)).unwrap_or_default();
        if shown.signs.is_empty() {
            return ns_string(&shown.text).into();
        }
        let text = with_signs(&shown, &self.font);
        let all = NSRange::new(0, text.length());
        // SAFETY: the value of this attribute is a paragraph style, the range is that of the text.
        unsafe { text.addAttribute_value_range(NSParagraphStyleAttributeName, &self.style, all) };
        text.into()
    }
}

/// The same characters, all of them: `from_str` takes away U+FEFF at the start.
pub fn ns_string(text: &str) -> Retained<NSString> {
    if !text.starts_with('\u{feff}') {
        return NSString::from_str(text);
    }
    let units: Vec<u16> = text.encode_utf16().collect();
    let start = NonNull::from(units.as_slice()).cast();
    // SAFETY: the units are copied, and there are as many of them as it is told.
    unsafe { NSString::initWithCharacters_length(NSString::alloc(), start, units.len()) }
}

/// Signs do not look like the text around them.
fn with_signs(shown: &Shown, font: &NSFont) -> Retained<NSMutableAttributedString> {
    let text = NSMutableAttributedString::initWithString(NSMutableAttributedString::alloc(), &ns_string(&shown.text));
    let all = NSRange::new(0, text.length());
    // SAFETY: the values fit the attributes, the ranges are in the text.
    unsafe {
        text.addAttribute_value_range(NSFontAttributeName, font, all);
        text.addAttribute_value_range(NSForegroundColorAttributeName, &NSColor::controlTextColor(), all);
        for (at, sign) in shown.signs.iter().filter(|s| s.0 < all.length) {
            let range = NSRange::new(*at, 1);
            let color = match sign {
                Sign::Space => NSColor::secondaryLabelColor(),
                Sign::Bad => NSColor::systemRedColor(),
            };
            text.addAttribute_value_range(NSForegroundColorAttributeName, &color, range);
            if *sign == Sign::Bad {
                let back = NSColor::systemRedColor().colorWithAlphaComponent(0.2);
                text.addAttribute_value_range(NSBackgroundColorAttributeName, &back, range);
            }
        }
    }
    text
}

fn index_of(column: Option<&NSTableColumn>) -> Option<usize> {
    usize::try_from(column?.identifier().integerValue()).ok()
}

/// The color under a cell that is not in the file.
fn absent() -> Retained<NSColor> {
    NSColor::disabledControlTextColor().colorWithAlphaComponent(0.18)
}

define_class!(
    /// Gives the table its values, and takes what happens to it.
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[ivars = Rc<Shared>]
    struct Source;

    impl Source {
        /// The numbers of records follow the table.
        #[unsafe(method(scrolled:))]
        fn scrolled(&self, note: &NSNotification) {
            self.ivars().guarded(|| {
                let clip = note.object().and_then(|o| o.downcast::<NSView>().ok());
                // SAFETY: the parent of a view on the main thread.
                let scroll = clip.and_then(|c| unsafe { c.superview() }).and_then(|v| v.downcast::<NSScrollView>().ok());
                if let Some(ruler) = scroll.and_then(|s| s.verticalRulerView()) {
                    ruler.setNeedsDisplay(true);
                }
            });
        }

        /// Keys that waited for the text: not from the middle of the work of the plugin.
        #[unsafe(method(replay:))]
        fn replay(&self, _nothing: Option<&AnyObject>) {
            self.ivars().guarded(|| {
                let grid = self.ivars().grid.borrow().load();
                if let Some(grid) = grid {
                    grid.replay();
                }
            });
        }

        /// "Save", "Close Tab" or "Quit" is about to run.
        #[unsafe(method(menu:))]
        fn menu(&self, note: &NSNotification) {
            self.ivars().guarded(|| {
                let item = note.userInfo().and_then(|i| i.objectForKey(ns_string!("MenuItem")));
                let item = item.and_then(|i| i.downcast::<NSMenuItem>().ok());
                self.ivars().menu_acts(item.and_then(|i| i.action()));
            });
        }

        #[unsafe(method(error:))]
        fn error(&self, _sender: Option<&AnyObject>) {
            self.ivars().guarded(|| (self.ivars().emit)(Msg::Error));
        }
    }

    unsafe impl NSObjectProtocol for Source {}

    unsafe impl NSTableViewDataSource for Source {
        #[unsafe(method(numberOfRowsInTableView:))]
        fn rows(&self, _table: &NSTableView) -> isize {
            self.ivars().guarded(|| self.ivars().data().map_or(0, |d| d.rows()) as isize)
        }

        #[unsafe(method_id(tableView:objectValueForTableColumn:row:))]
        fn value(&self, _table: &NSTableView, column: Option<&NSTableColumn>, row: isize) -> Option<Retained<AnyObject>> {
            self.ivars().guarded(|| Some(self.ivars().cell_text((row as usize, index_of(column)?))))
        }
    }

    unsafe impl NSControlTextEditingDelegate for Source {}

    unsafe impl NSTableViewDelegate for Source {
        #[unsafe(method(tableView:willDisplayCell:forTableColumn:row:))]
        fn will_display(&self, _table: &NSTableView, cell: &AnyObject, column: Option<&NSTableColumn>, row: isize) {
            self.ivars().guarded(|| {
                let (Some(cell), Some(column)) = (cell.downcast_ref::<NSTextFieldCell>(), index_of(column)) else { return };
                let shown = self.ivars().data().and_then(|d| d.shown((row as usize, column)));
                cell.setDrawsBackground(shown.is_none());
                if shown.is_none() {
                    cell.setBackgroundColor(Some(&absent()));
                }
                // One cell draws the whole column, so the words of the cell before are taken away.
                let words = nothing(self.ivars().host, shown.as_ref()).map(|w| ns_string(&w));
                cell.setAccessibilityLabel(words.as_deref());
            });
        }

        #[unsafe(method(tableView:shouldSelectRow:))]
        fn should_select(&self, _table: &NSTableView, _row: isize) -> bool {
            false
        }

        #[unsafe(method(tableView:shouldEditTableColumn:row:))]
        fn should_edit(&self, _table: &NSTableView, _column: Option<&NSTableColumn>, _row: isize) -> bool {
            false
        }

        /// A value of several lines shows them.
        #[unsafe(method_id(tableView:toolTipForCell:rect:tableColumn:row:mouseLocation:))]
        fn tip(&self, _table: &NSTableView, _cell: &NSCell, _rect: NSRectPointer, column: Option<&NSTableColumn>, row: isize, _at: NSPoint) -> Retained<NSString> {
            let text = self.ivars().guarded(|| {
                let (data, cell) = (self.ivars().data()?, (row as usize, index_of(column)?));
                data.shown(cell).filter(|s| !s.signs.is_empty())?;
                Some(whole(&data.value(cell)?.chars().take(TIP).collect::<String>()).text)
            });
            ns_string(&text.unwrap_or_default())
        }

        /// A double click on the edge of a title.
        #[unsafe(method(tableView:sizeToFitWidthOfColumn:))]
        fn fit(&self, table: &NSTableView, column: isize) -> f64 {
            let width = self.ivars().guarded(|| {
                let (data, column) = (self.ivars().data()?, usize::try_from(column).ok()?);
                let rows = table.rowsInRect(table.visibleRect());
                let seen = (rows.location..rows.location + rows.length).filter_map(|r| data.shown((r, column)));
                let widest = seen.map(|s| text_width(&s.text, &self.ivars().font)).fold(0.0, f64::max);
                Some(widest.max(own_width(&data, column, &self.ivars().font)).min(LIMIT))
            });
            width.unwrap_or(NARROWEST)
        }

        #[unsafe(method(tableViewColumnDidResize:))]
        fn resized(&self, note: &NSNotification) {
            let shared = self.ivars();
            shared.guarded(|| {
                if shared.quiet.get() {
                    return;
                }
                let column = note.userInfo().and_then(|i| i.objectForKey(ns_string!("NSTableColumn")));
                let column = column.and_then(|c| c.downcast::<NSTableColumn>().ok());
                if let (Some(c), Some(i)) = (&column, index_of(column.as_deref())) {
                    shared.widths.borrow_mut().insert(i, c.width());
                }
                let grid = shared.grid.borrow().load();
                if let Some(grid) = grid {
                    grid.place_editor();
                }
            });
        }
    }
);

impl Source {
    fn new(mtm: MainThreadMarker, shared: Rc<Shared>) -> Retained<Self> {
        let this = Self::alloc(mtm).set_ivars(shared);
        unsafe { msg_send![super(this), init] }
    }
}

define_class!(
    #[unsafe(super(NSTableView))]
    #[thread_kind = MainThreadOnly]
    #[ivars = Rc<Shared>]
    pub struct Grid;

    impl Grid {
        #[unsafe(method(acceptsFirstResponder))]
        fn accepts_first_responder(&self) -> bool {
            true
        }

        #[unsafe(method(becomeFirstResponder))]
        fn become_first_responder(&self) -> bool {
            self.redraw();
            unsafe { msg_send![super(self), becomeFirstResponder] }
        }

        #[unsafe(method(resignFirstResponder))]
        fn resign_first_responder(&self) -> bool {
            self.redraw();
            unsafe { msg_send![super(self), resignFirstResponder] }
        }

        #[unsafe(method(drawRect:))]
        fn draw(&self, dirty: NSRect) {
            let _: () = unsafe { msg_send![super(self), drawRect: dirty] };
            self.ivars().guarded(|| self.draw_block());
        }

        /// Every second record has another background. AppKit would go through all the records of the table for that, not only
        /// those on the screen: seconds for millions of them.
        #[unsafe(method(drawRow:clipRect:))]
        fn draw_row(&self, row: isize, clip: NSRect) {
            self.ivars().guarded(|| {
                if row % 2 == 1 {
                    if let Some(color) = NSColor::alternatingContentBackgroundColors().iter().nth(1) {
                        color.setFill();
                        NSBezierPath::fillRect(crossing(self.rectOfRow(row), clip));
                    }
                }
            });
            unsafe { msg_send![super(self), drawRow: row, clipRect: clip] }
        }

        /// AppKit does this after every column that is added, and it takes the longer, the more columns there are.
        #[unsafe(method(tile))]
        fn tile(&self) {
            if !self.ivars().adding.get() {
                let _: () = unsafe { msg_send![super(self), tile] };
            }
        }

        #[unsafe(method(keyDown:))]
        fn key_down(&self, event: &NSEvent) {
            // Nothing else is done with a key: typing changes nothing while no cell is open.
            self.ivars().guarded(|| self.key(event));
        }

        #[unsafe(method(mouseDown:))]
        fn mouse_down(&self, event: &NSEvent) {
            self.ivars().guarded(|| self.mouse(event, event.modifierFlags().contains(NSEventModifierFlags::Shift)));
        }

        #[unsafe(method(mouseDragged:))]
        fn mouse_dragged(&self, event: &NSEvent) {
            self.ivars().guarded(|| {
                self.autoscroll(event);
                self.mouse(event, true);
            });
        }

        #[unsafe(method(copy:))]
        fn copy(&self, _sender: Option<&AnyObject>) {
            self.ivars().guarded(|| self.copy_block());
        }

        #[unsafe(method(selectAll:))]
        fn select_all(&self, _sender: Option<&AnyObject>) {
            self.ivars().guarded(|| {
                let Some((rows, columns)) = self.size() else { return };
                self.choose(Block { anchor: (rows - 1, columns - 1), head: (0, 0) }, false);
            });
        }

        #[unsafe(method(validateUserInterfaceItem:))]
        fn validate(&self, item: &AnyObject) -> bool {
            let action: Option<Sel> = unsafe { msg_send![item, action] };
            if action == Some(sel!(copy:)) || action == Some(sel!(selectAll:)) {
                return self.ivars().block.get().is_some().into();
            }
            unsafe { msg_send![super(self), validateUserInterfaceItem: item] }
        }
    }
);

impl Grid {
    fn new(mtm: MainThreadMarker, shared: Rc<Shared>) -> Retained<Self> {
        let this = Self::alloc(mtm).set_ivars(shared);
        let frame = NSRect::new(NSPoint::ZERO, NSSize::new(400.0, 300.0));
        unsafe { msg_send![super(this), initWithFrame: frame] }
    }

    pub fn shared(&self) -> &Rc<Shared> {
        self.ivars()
    }

    pub fn redraw(&self) {
        let view: &NSView = self;
        view.setNeedsDisplay(true);
    }

    /// Rows and columns. `None`: there are no cells.
    pub fn size(&self) -> Option<(usize, usize)> {
        let data = self.ivars().data()?;
        Some((data.rows(), data.columns)).filter(|(r, c)| *r > 0 && *c > 0)
    }

    fn rect_of(&self, block: &Block) -> NSRect {
        let last = self.numberOfColumns() - 1;
        let rect = |(row, column): Cell| self.frameOfCellAtColumn_row((column as isize).min(last), row as isize);
        union(rect(block.anchor), rect(block.head))
    }

    /// ⌘↩ on a cell.
    fn opens_text(&self, event: &NSEvent) -> bool {
        let flags = event.modifierFlags();
        let others = NSEventModifierFlags::Shift | NSEventModifierFlags::Option | NSEventModifierFlags::Control;
        let key = event.charactersIgnoringModifiers().map(|c| c.to_string());
        let is_here = self.window().is_some_and(|w| w.windowNumber() == event.windowNumber()) && self.has_focus();
        let is_ours = is_here
            && flags.contains(NSEventModifierFlags::Command)
            && !flags.intersects(others)
            && matches!(key.as_deref(), Some("\r" | "\u{3}"));
        if is_ours {
            self.key(event);
        }
        is_ours
    }

    fn has_focus(&self) -> bool {
        self.window().and_then(|w| w.firstResponder()).is_some_and(|r| std::ptr::addr_eq(&*r, self))
    }

    fn draw_block(&self) {
        let Some(block) = self.ivars().block.get().filter(|_| self.numberOfColumns() > 0) else { return };
        let color = if self.has_focus() { NSColor::controlAccentColor() } else { NSColor::secondaryLabelColor() };
        color.colorWithAlphaComponent(0.22).setFill();
        NSBezierPath::fillRect(self.rect_of(&block));
        let ring = NSBezierPath::bezierPathWithRect(inset(self.rect_of(&Block::one(block.head)), 1.0));
        ring.setLineWidth(2.0);
        color.setStroke();
        ring.stroke();
    }

    pub fn choose(&self, block: Block, scroll: bool) {
        let old = self.ivars().block.replace(Some(block));
        if old == Some(block) {
            return;
        }
        for b in old.iter().chain([&block]) {
            self.setNeedsDisplayInRect(inset(self.rect_of(b), -2.0));
        }
        self.close_popover();
        if scroll {
            self.reveal(block.head);
        }
        (self.ivars().emit)(Msg::Moved);
    }

    pub fn reveal(&self, (row, column): Cell) {
        if (column as isize) < self.numberOfColumns() {
            self.scrollRowToVisible(row as isize);
            self.scrollColumnToVisible(column as isize);
        }
    }

    fn mouse(&self, event: &NSEvent, extend: bool) {
        let Some((rows, columns)) = self.size() else { return };
        self.ivars().waiting.take();
        if let Some(w) = self.window() {
            w.makeFirstResponder(Some(self));
        }
        let at = self.convertPoint_fromView(event.locationInWindow(), None);
        let (row, column) = (self.rowAtPoint(at), self.columnAtPoint(at));
        if !extend && (row < 0 || column < 0) {
            return;
        }
        // Outside of the cells a drag goes to the nearest one.
        let row = usize::try_from(row).unwrap_or(if at.y < 0.0 { 0 } else { rows - 1 });
        let column = usize::try_from(column).unwrap_or(if at.x < 0.0 { 0 } else { columns - 1 });
        let cell = (row.min(rows - 1), column.min(columns - 1));
        let anchor = self.ivars().block.get().filter(|_| extend).map_or(cell, |b| b.anchor);
        if self.ivars().editing.borrow().is_some() {
            // It could not be written: it stays where it is, with the keys.
            return self.return_to_editor();
        }
        self.choose(Block { anchor, head: cell }, extend);
        if !extend && event.clickCount() == 2 {
            self.edit();
        }
    }

    #[allow(non_upper_case_globals)] // the names of AppKit
    fn key(&self, event: &NSEvent) {
        let flags = event.modifierFlags();
        let has = |f| flags.contains(f);
        let (command, option) = (has(NSEventModifierFlags::Command), has(NSEventModifierFlags::Option));
        let key = event.charactersIgnoringModifiers().and_then(|c| c.to_string().chars().next()).unwrap_or('\0');
        let key = key as u32;
        if key != 27 {
            if let Some(keys) = self.ivars().waiting.borrow_mut().as_mut() {
                return keys.push(event.copy());
            }
        }
        let page = (self.visibleRect().size.height / self.rectOfRow(0).size.height.max(1.0)) as isize - 2;
        let page = page.max(1);
        const TAB: u32 = 9;
        const BACK_TAB: u32 = 25;
        match key {
            13 | 3 if self.ivars().block.get().is_none() => return,
            13 | 3 if command => return (self.ivars().emit)(Msg::Open),
            13 | 3 if !option => {
                self.edit();
                return;
            }
            32 if !command => return self.toggle_popover(),
            27 => {
                self.ivars().waiting.take();
                return self.close_popover();
            }
            TAB | BACK_TAB => {
                if let Some(w) = self.window() {
                    if key == TAB {
                        w.selectNextKeyView(None)
                    } else {
                        w.selectPreviousKeyView(None)
                    }
                }
                return;
            }
            NSLeftArrowFunctionKey if option => return self.widen(-WIDER),
            NSRightArrowFunctionKey if option => return self.widen(WIDER),
            _ => {}
        }
        if let Some(text) = self.popover_text() {
            // A long value is read by pages.
            // SAFETY: actions of a text view.
            unsafe {
                match key {
                    NSPageDownFunctionKey => return text.scrollPageDown(None),
                    NSPageUpFunctionKey => return text.scrollPageUp(None),
                    _ => {}
                }
            }
        }
        let to = match key {
            NSUpArrowFunctionKey if command => Move::FirstRow,
            NSDownArrowFunctionKey if command => Move::LastRow,
            NSLeftArrowFunctionKey if command => Move::FirstColumn,
            NSRightArrowFunctionKey if command => Move::LastColumn,
            NSUpArrowFunctionKey => Move::Up,
            NSDownArrowFunctionKey => Move::Down,
            NSLeftArrowFunctionKey => Move::Left,
            NSRightArrowFunctionKey => Move::Right,
            NSPageUpFunctionKey => Move::Page(-page),
            NSPageDownFunctionKey => Move::Page(page),
            NSHomeFunctionKey => Move::FirstRow,
            NSEndFunctionKey => Move::LastRow,
            _ => return,
        };
        self.go(to, has(NSEventModifierFlags::Shift));
    }

    fn widen(&self, by: f64) {
        let Some(column) = self.ivars().block.get().map(|b| b.head.1) else { return };
        if let Some(c) = self.tableColumns().iter().nth(column) {
            // The notification about it remembers the width.
            c.setWidth((c.width() + by).clamp(NARROWEST, LIMIT));
            self.scrollColumnToVisible(column as isize);
        }
    }

    fn copy_block(&self) {
        let (Some(data), Some(block)) = (self.ivars().data(), self.ivars().block.get()) else { return };
        let Some(text) = data.tsv(block.rows(), block.columns(), CLIPBOARD) else {
            return (self.ivars().emit)(Msg::TooMuch);
        };
        copy(&text);
        // SAFETY: a constant of AppKit.
        let kind = unsafe { NSPasteboardTypeTabularText };
        NSPasteboard::generalPasteboard().setString_forType(&ns_string(&text), kind);
    }

    // ---- The whole value -----------------------------------------------------------------------------------

    fn popover_text(&self) -> Option<Retained<NSTextView>> {
        let popover = self.ivars().popover.borrow().clone().filter(|p| p.isShown())?;
        let scroll = popover.contentViewController()?.view().downcast::<NSScrollView>().ok()?;
        scroll.documentView()?.downcast::<NSTextView>().ok()
    }

    pub fn close_popover(&self) {
        let popover = self.ivars().popover.borrow_mut().take();
        if let Some(p) = popover {
            p.close();
        }
    }

    fn toggle_popover(&self) {
        if self.popover_text().is_some() {
            return self.close_popover();
        }
        let shared = self.ivars();
        let (Some(data), Some(block)) = (shared.data(), shared.block.get()) else { return };
        let Some(value) = data.value(block.head).filter(|v| !v.is_empty()) else { return };
        let mtm = self.mtm();
        let mut shown = whole(&value);
        if let Some((end, _)) = shown.text.char_indices().nth(LONGEST) {
            shown.text.truncate(end);
            let units = shown.text.encode_utf16().count();
            shown.signs.retain(|s| s.0 < units);
            shown.text += &format!("…\n\n{}", strings::FIRST_CHARACTERS.with(shared.host, &[&LONGEST.to_string()]));
        }
        let text = with_signs(&shown, &NSFont::systemFontOfSize(13.0));
        let room = NSSize::new(440.0, 1_000_000.0);
        let storage = soft::storage();
        storage.setAttributedString(&text);
        // A long text is not measured, and one in pieces neither: it takes all the room there is.
        let size = if shown.text.len() > 20_000 || soft::is_divided(&storage) {
            NSSize::new(440.0, 300.0)
        } else {
            text.boundingRectWithSize_options(room, NSStringDrawingOptions::UsesLineFragmentOrigin).size
        };
        let size = NSSize::new((size.width + 32.0).clamp(120.0, 480.0), (size.height + 18.0).clamp(34.0, 300.0));
        let scroll = NSTextView::scrollableTextView(mtm);
        scroll.setFrame(NSRect::new(NSPoint::ZERO, size));
        scroll.setDrawsBackground(false);
        let Some(view) = scroll.documentView().and_then(|v| v.downcast::<NSTextView>().ok()) else { return };
        view.setEditable(false);
        // A text that can be selected takes the keys, and the arrows would not go on to the next cell.
        view.setSelectable(false);
        view.setDrawsBackground(false);
        view.setTextContainerInset(NSSize::new(6.0, 8.0));
        let content = view.textLayoutManager().and_then(|l| l.textContentManager());
        let Some(content) = content.and_then(|c| c.downcast::<NSTextContentStorage>().ok()) else { return };
        content.setTextStorage(Some(&storage));
        let controller = NSViewController::new(mtm);
        controller.setView(&scroll);
        let popover = NSPopover::new(mtm);
        popover.setContentViewController(Some(&controller));
        popover.setContentSize(size);
        popover.setBehavior(NSPopoverBehavior::Transient);
        popover.setAnimates(false);
        self.reveal(block.head);
        popover.showRelativeToRect_ofView_preferredEdge(self.rect_of(&Block::one(block.head)), self, NSRectEdge::MaxY);
        *shared.popover.borrow_mut() = Some(popover);
        crate::forms::announce(&value.chars().take(TIP).collect::<String>());
    }
}

define_class!(
    /// The titles of the columns.
    #[unsafe(super(NSTableHeaderView))]
    #[thread_kind = MainThreadOnly]
    #[ivars = Rc<Shared>]
    struct Titles;

    impl Titles {
        #[allow(deprecated)] // the newer cursors need macOS 15
        /// The cursor over the edges of the titles that are on the screen. AppKit looks for them among all the columns,
        /// after every scroll: 0.4 s for 5000.
        #[unsafe(method(resetCursorRects))]
        #[allow(deprecated)] // the newer cursors need macOS 15
        fn reset_cursor_rects(&self) {
            self.ivars().guarded(|| {
                let (Some(table), seen) = (self.tableView(), self.visibleRect()) else { return };
                let columns = table.columnIndexesInRect(NSRect::new(
                    NSPoint::new(seen.origin.x, 0.0),
                    NSSize::new(seen.size.width, 1.0),
                ));
                let mut column = columns.firstIndex();
                while column != NSNotFound as usize {
                    let title = self.headerRectOfColumn(column as isize);
                    let edge = NSPoint::new(title.origin.x + title.size.width - 4.0, title.origin.y);
                    let edge = crossing(NSRect::new(edge, NSSize::new(7.0, title.size.height)), seen);
                    self.addCursorRect_cursor(edge, &NSCursor::resizeLeftRightCursor());
                    column = columns.indexGreaterThanIndex(column);
                }
            });
        }
    }
);

define_class!(
    /// Numbers of records. They stay when the table is scrolled to the side.
    #[unsafe(super(NSRulerView))]
    #[thread_kind = MainThreadOnly]
    #[ivars = Rc<Shared>]
    struct Numbers;

    impl Numbers {
        #[unsafe(method(drawRect:))]
        fn draw(&self, _dirty: NSRect) {
            self.ivars().guarded(|| self.draw_numbers());
        }

        #[unsafe(method(isFlipped))]
        fn is_flipped(&self) -> bool {
            true
        }
    }
);

impl Numbers {
    fn draw_numbers(&self) {
        let bounds = self.bounds();
        NSColor::controlBackgroundColor().setFill();
        NSBezierPath::fillRect(bounds);
        NSColor::separatorColor().setFill();
        NSBezierPath::fillRect(NSRect::new(
            NSPoint::new(bounds.size.width - 1.0, 0.0),
            NSSize::new(1.0, bounds.size.height),
        ));
        let (Some(data), Some(table)) = (self.ivars().data(), self.clientView()) else { return };
        let Ok(table) = table.downcast::<NSTableView>() else { return };
        let rows = table.rowsInRect(table.visibleRect());
        let current = self.ivars().block.get().map(|b| b.rows());
        // The records go under the titles.
        let top = table.headerView().map_or(0.0, |h| {
            let titles = self.convertRect_fromView(h.bounds(), Some(&h));
            titles.origin.y + titles.size.height
        });
        NSBezierPath::clipRect(crossing(bounds, NSRect::new(NSPoint::new(0.0, top), bounds.size)));
        for row in rows.location..rows.location + rows.length {
            let place = self.convertRect_fromView(table.rectOfRow(row as isize), Some(&table));
            let color = match current.as_ref().is_some_and(|c| c.contains(&row)) {
                true => NSColor::controlTextColor(),
                false => NSColor::secondaryLabelColor(),
            };
            let text = NSMutableAttributedString::initWithString(
                NSMutableAttributedString::alloc(),
                &ns_string(&data.record(row).to_string()),
            );
            let all = NSRange::new(0, text.length());
            // SAFETY: the values fit the attributes.
            unsafe {
                text.addAttribute_value_range(NSFontAttributeName, &number_font(), all);
                text.addAttribute_value_range(NSForegroundColorAttributeName, &color, all);
            }
            let size = text.size();
            text.drawAtPoint(NSPoint::new(
                bounds.size.width - size.width - 6.0,
                place.origin.y + (place.size.height - size.height) / 2.0,
            ));
        }
    }
}

pub fn copy(text: &str) {
    let board = NSPasteboard::generalPasteboard();
    board.clearContents();
    // SAFETY: a constant of AppKit.
    board.setString_forType(&ns_string(text), unsafe { NSPasteboardTypeString });
}

fn number_font() -> Retained<NSFont> {
    // SAFETY: a constant of AppKit.
    NSFont::monospacedDigitSystemFontOfSize_weight(NSFont::smallSystemFontSize(), unsafe { NSFontWeightRegular })
}

fn union(a: NSRect, b: NSRect) -> NSRect {
    let (x, y) = (a.origin.x.min(b.origin.x), a.origin.y.min(b.origin.y));
    let right = (a.origin.x + a.size.width).max(b.origin.x + b.size.width);
    let bottom = (a.origin.y + a.size.height).max(b.origin.y + b.size.height);
    NSRect::new(NSPoint::new(x, y), NSSize::new(right - x, bottom - y))
}

fn crossing(a: NSRect, b: NSRect) -> NSRect {
    let (x, y) = (a.origin.x.max(b.origin.x), a.origin.y.max(b.origin.y));
    let right = (a.origin.x + a.size.width).min(b.origin.x + b.size.width);
    let bottom = (a.origin.y + a.size.height).min(b.origin.y + b.size.height);
    NSRect::new(NSPoint::new(x, y), NSSize::new((right - x).max(0.0), (bottom - y).max(0.0)))
}

fn inset(r: NSRect, by: f64) -> NSRect {
    NSRect::new(
        NSPoint::new(r.origin.x + by, r.origin.y + by),
        NSSize::new((r.size.width - 2.0 * by).max(0.0), (r.size.height - 2.0 * by).max(0.0)),
    )
}

pub fn text_width(text: &str, font: &NSFont) -> f64 {
    // SAFETY: the value of this attribute is a font.
    let attributes = unsafe { NSDictionary::from_slices(&[NSFontAttributeName], &[font as &AnyObject]) };
    // SAFETY: as above.
    let size = unsafe { ns_string(text).sizeWithAttributes(Some(&attributes)) };
    size.width.ceil() + PADDING
}

/// By the title and the longest of the values that were looked at.
fn own_width(data: &Data, column: usize, font: &NSFont) -> f64 {
    let title = data.title(column).chars().take(80).collect::<String>();
    text_width(data.sample(column), font).max(text_width(&title, font)).max(NARROWEST)
}

pub struct View {
    host: Host,
    mtm: MainThreadMarker,
    shared: Rc<Shared>,
    root: Retained<NSView>,
    scroll: Retained<NSScrollView>,
    grid: Retained<Grid>,
    numbers: Retained<Numbers>,
    source: Retained<Source>,
    strip: Retained<NSStackView>,
    message: Retained<NSTextField>,
    /// Sees ⌘↩ before the window does.
    keys: Option<Retained<AnyObject>>,
    /// The current cell is shown when all the columns are there.
    reveal: bool,
    /// The place in the table before its columns were replaced.
    scrolled: Option<NSPoint>,
}

impl View {
    pub fn new(host: Host, container: &NSView, emit: Emit, write: Write, widths: Widths) -> Option<View> {
        let mtm = MainThreadMarker::new()?;
        let style = NSMutableParagraphStyle::new();
        style.setLineBreakMode(NSLineBreakMode::ByTruncatingTail);
        let shared = Rc::new(Shared {
            host,
            emit,
            write,
            data: RefCell::default(),
            block: Slot::default(),
            fresh: Slot::default(),
            grid: RefCell::default(),
            editing: RefCell::default(),
            waiting: RefCell::default(),
            leaving: Slot::default(),
            closed: RefCell::default(),
            widths,
            quiet: Slot::default(),
            adding: Slot::default(),
            popover: RefCell::default(),
            font: NSFont::systemFontOfSize(NSFont::systemFontSize()),
            style: Retained::into_super(style),
        });
        let source = Source::new(mtm, shared.clone());
        let grid = Grid::new(mtm, shared.clone());
        *shared.grid.borrow_mut() = Weak::from_retained(&grid);
        grid.setStyle(NSTableViewStyle::Plain);
        grid.setRowHeight(ROW);
        grid.setIntercellSpacing(NSSize::new(1.0, 1.0));
        grid.setGridStyleMask(NSTableViewGridLineStyle::SolidVerticalGridLineMask);
        grid.setSelectionHighlightStyle(NSTableViewSelectionHighlightStyle::None);
        grid.setColumnAutoresizingStyle(NSTableViewColumnAutoresizingStyle::NoColumnAutoresizing);
        grid.setAllowsColumnReordering(false);
        grid.setAllowsColumnSelection(false);
        grid.setAllowsTypeSelect(false);
        grid.setFocusRingType(NSFocusRingType::None);
        grid.setAccessibilityLabel(Some(&ns_string(&strings::TABLE_NAME.get(host))));
        let titles = Titles::alloc(mtm).set_ivars(shared.clone());
        let frame = grid.headerView().map_or(NSRect::ZERO, |h| h.frame());
        // SAFETY: the initializer of a view.
        let titles: Retained<Titles> = unsafe { msg_send![super(titles), initWithFrame: frame] };
        grid.setHeaderView(Some(&titles));
        // SAFETY: both are weak or cleared in `drop`, and `source` lives as long as the view.
        unsafe {
            grid.setDataSource(Some(ProtocolObject::from_ref(&*source)));
            grid.setDelegate(Some(ProtocolObject::from_ref(&*source)));
        }

        let size = container.bounds().size;
        let scroll = NSScrollView::new(mtm);
        scroll.setFrame(NSRect::new(NSPoint::ZERO, size));
        scroll.setHasVerticalScroller(true);
        scroll.setHasHorizontalScroller(true);
        scroll.setAutohidesScrollers(true);
        scroll.setBorderType(NSBorderType::NoBorder);
        scroll.setDocumentView(Some(&grid));
        let all = NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable;
        scroll.setAutoresizingMask(all);
        let numbers = Numbers::alloc(mtm).set_ivars(shared.clone());
        // SAFETY: the initializer of a ruler.
        let numbers: Retained<Numbers> = unsafe {
            msg_send![super(numbers), initWithScrollView: &*scroll, orientation: NSRulerOrientation::VerticalRuler]
        };
        numbers.setClientView(Some(&grid));
        numbers.setReservedThicknessForMarkers(0.0);
        numbers.setReservedThicknessForAccessoryView(0.0);
        numbers.setClipsToBounds(true);
        numbers.setAccessibilityElement(false);
        scroll.setVerticalRulerView(Some(&numbers));
        scroll.setHasVerticalRuler(true);
        scroll.setRulersVisible(true);
        let clip = scroll.contentView();
        clip.setPostsBoundsChangedNotifications(true);
        // SAFETY: the observer has these methods and is removed in `drop`.
        unsafe {
            NSNotificationCenter::defaultCenter().addObserver_selector_name_object(
                &source,
                sel!(menu:),
                Some(NSMenuWillSendActionNotification),
                None,
            );
            NSNotificationCenter::defaultCenter().addObserver_selector_name_object(
                &source,
                sel!(scrolled:),
                Some(NSViewBoundsDidChangeNotification),
                Some(&clip),
            );
        }

        // The menus of znotes come before the views, and one of them has ⌘↩: while it is off there, it still takes the key.
        let table = Weak::from_retained(&grid);
        let seen = RcBlock::new(move |event: NonNull<NSEvent>| -> *mut NSEvent {
            // SAFETY: AppKit gives an event that lives for the call.
            let is_done = table.load().is_some_and(|g| g.shared().guarded(|| g.opens_text(unsafe { event.as_ref() })));
            if is_done {
                std::ptr::null_mut()
            } else {
                event.as_ptr()
            }
        });
        // SAFETY: the block gives back the event it got, or nothing.
        let keys = unsafe { NSEvent::addLocalMonitorForEventsMatchingMask_handler(NSEventMask::KeyDown, &seen) };

        let small = NSFont::systemFontOfSize(NSFont::smallSystemFontSize());
        let message = NSTextField::labelWithString(ns_string!(""), mtm);
        message.setFont(Some(&small));
        message.setLineBreakMode(NSLineBreakMode::ByTruncatingTail);
        message
            .setContentCompressionResistancePriority_forOrientation(200.0, NSLayoutConstraintOrientation::Horizontal);
        let target: &AnyObject = &source;
        let title = ns_string(&strings::GO_TO_ERROR.get(host));
        // SAFETY: the target has this action and lives as long as the button.
        let button = unsafe { NSButton::buttonWithTitle_target_action(&title, Some(target), Some(sel!(error:)), mtm) };
        button.setControlSize(NSControlSize::Small);
        button.setFont(Some(&small));
        let strip = NSStackView::new(mtm);
        strip.setSpacing(8.0);
        strip.setEdgeInsets(NSEdgeInsets { top: 0.0, left: 10.0, bottom: 0.0, right: 10.0 });
        strip.setClippingResistancePriority_forOrientation(200.0, NSLayoutConstraintOrientation::Horizontal);
        strip.addArrangedSubview(&message);
        strip.addArrangedSubview(&button);
        strip.setTranslatesAutoresizingMaskIntoConstraints(true);
        strip.setAutoresizingMask(
            NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewMinYMargin,
        );
        strip.setHidden(true);

        let root = NSView::initWithFrame(NSView::alloc(mtm), NSRect::new(NSPoint::ZERO, size));
        root.setAutoresizingMask(all);
        // The table first: znotes gives the keys to the first view that takes them.
        root.addSubview(&scroll);
        root.addSubview(&strip);
        container.addSubview(&root);
        Some(View {
            host,
            mtm,
            shared,
            root,
            scroll,
            grid,
            numbers,
            source,
            strip,
            message,
            keys,
            reveal: false,
            scrolled: None,
        })
    }

    /// `message`: about the error the table ends before.
    pub fn set_data(&mut self, data: Data, place: Place, message: Option<&str>) {
        let clock = Instant::now();
        let data = Rc::new(data);
        self.grid.close_popover();
        self.set_message(message);
        let digits = data.record(data.rows()).max(100).to_string();
        self.numbers.setRuleThickness(text_width(&digits, &number_font()).ceil());
        let block = match place {
            Place::At(unit) => data.cell_at(unit).map(Block::one),
            Place::Same => {
                let old = self.shared.block.get().unwrap_or(Block::one((0, 0)));
                old.within(data.rows(), data.columns)
            }
        };
        // The open cell stays open, wherever its record is now.
        let block = self.follow_record(&data).map(Block::one).or(block);
        let is_same_place = place == Place::Same;
        let old = self.shared.data.replace(Some(data.clone()));
        self.shared.block.set(block);
        self.shared.fresh.set(true);
        self.reveal = !is_same_place;
        self.shared.quiet.set(true);
        let stay = (self.grid.numberOfColumns() as usize).min(data.columns);
        // The user looks at the same table: only what cannot be read any more gets another width.
        let is_other = |i: &usize| !is_same_place || old.as_ref().is_none_or(|o| o.title(*i) != data.title(*i));
        let others = (0..stay).filter(is_other).collect::<Vec<_>>();
        let is_new = others.len() > MOST_CHANGES;
        if is_new {
            self.scrolled = self.scrolled.or(Some(self.scroll.contentView().bounds().origin));
        }
        // From the end: the columns that stay keep their places.
        self.shared.adding.set(true);
        let columns = self.grid.tableColumns();
        for column in columns.iter().skip(if is_new { 0 } else { stay }).collect::<Vec<_>>().iter().rev() {
            self.grid.removeTableColumn(column);
        }
        self.shared.adding.set(false);
        if !is_new {
            for i in others {
                let column = columns.objectAtIndex(i);
                self.set_title(&column, &data, i);
                column.setWidth(self.width(&data, i));
            }
        }
        self.shared.quiet.set(false);
        self.grid.reloadData();
        self.numbers.setNeedsDisplay(true);
        // Thousands of columns take a turn to go away.
        if clock.elapsed() > TURN && self.grid.numberOfColumns() < data.columns as isize {
            return (self.shared.emit)(Msg::Columns);
        }
        self.add_columns();
    }

    fn width(&self, data: &Data, column: usize) -> f64 {
        let own = || own_width(data, column, &self.shared.font).min(WIDEST);
        self.shared.widths.borrow().get(&column).copied().unwrap_or_else(own)
    }

    fn set_title(&self, column: &NSTableColumn, data: &Data, i: usize) {
        let title = data.title(i);
        column.setTitle(&ns_string(&title));
        let tip = crate::doc::describe_column(self.host, i as u32 + 1, data.name(i).as_deref());
        column.setHeaderToolTip(Some(&ns_string(&tip)));
    }

    /// Adds the columns that are not there yet, as many as fit into a turn of the main thread.
    pub fn add_columns(&mut self) {
        let Some(data) = self.shared.data() else { return };
        let clock = Instant::now();
        self.shared.quiet.set(true);
        self.shared.adding.set(true);
        let mut n = self.grid.numberOfColumns() as usize;
        while n < data.columns && clock.elapsed() < TURN {
            let id = ns_string(&n.to_string());
            let column = NSTableColumn::initWithIdentifier(NSTableColumn::alloc(self.mtm), &id);
            column.setMinWidth(NARROWEST);
            column.setMaxWidth(LIMIT);
            column.setWidth(self.width(&data, n));
            column.setEditable(false);
            self.set_title(&column, &data, n);
            // SAFETY: the default cell of a column is a text field cell.
            if let Ok(cell) = column.dataCell().downcast::<NSTextFieldCell>() {
                cell.setFont(Some(&self.shared.font));
                cell.setLineBreakMode(NSLineBreakMode::ByTruncatingTail);
            }
            self.grid.addTableColumn(&column);
            n += 1;
        }
        self.shared.adding.set(false);
        NSTableView::tile(&self.grid);
        self.shared.quiet.set(false);
        if n < data.columns {
            return (self.shared.emit)(Msg::Columns);
        }
        if let Some(at) = self.scrolled.take() {
            self.grid.scrollPoint(self.grid.convertPoint_fromView(at, Some(&self.scroll.contentView())));
        }
        if std::mem::take(&mut self.reveal) {
            if let Some(block) = self.shared.block.get() {
                self.grid.reveal(block.head);
            }
        }
        self.grid.redraw();
        self.grid.place_editor();
        if self.shared.waiting.borrow().is_some() {
            // SAFETY: the source has this method.
            unsafe { self.source.performSelector_withObject_afterDelay(sel!(replay:), None, 0.0) };
        }
    }

    fn follow_record(&self, data: &Data) -> Option<Cell> {
        let mut editing = self.shared.editing.borrow_mut();
        let target = &mut editing.as_mut()?.target;
        let row = data.cell_at(target.record.start)?.0;
        target.cell = (row, target.cell.1.min(data.columns - 1));
        Some(target.cell)
    }

    // ---- The open cell -------------------------------------------------------------------------------------

    /// The open cell, the text in it, and whether its place in the document is lost.
    pub fn typed(&self) -> Option<(Target, String, bool)> {
        self.shared.typed()
    }

    pub fn close_editor(&self) {
        self.grid.close_editor();
    }

    pub fn remove_closed(&self) {
        for frame in self.shared.closed.take() {
            frame.removeFromSuperview();
        }
    }

    /// Another text is coming.
    pub fn set_stale(&self) {
        self.shared.fresh.set(false);
    }

    /// Somebody else has changed the document: the open cell may have lost its place.
    pub fn text_changed(&self, start: u32, removed: u32, added: u32) {
        if let Some(e) = self.shared.editing.borrow_mut().as_mut() {
            e.is_lost = e.is_lost || !e.target.follow(start, removed, added);
        }
    }

    /// The cell has this text in the document now. False: the table does not know that cell, it has to be read again.
    pub fn replace(&self, target: &Target, new: &str) -> bool {
        let Some(data) = self.shared.data.take() else { return false };
        let data = match Rc::try_unwrap(data) {
            Ok(mut data) if data.target(target.cell).as_ref() == Some(target) => {
                data.replace(target, new);
                Ok(data)
            }
            Ok(data) => Err(Rc::new(data)),
            Err(data) => Err(data),
        };
        let is_done = data.is_ok();
        *self.shared.data.borrow_mut() = Some(data.map_or_else(|d| d, Rc::new));
        self.grid.redraw();
        self.numbers.setNeedsDisplay(true);
        is_done
    }

    fn set_message(&self, text: Option<&str>) {
        let size = self.root.bounds().size;
        let strip = if text.is_some() { STRIP } else { 0.0 };
        self.strip.setHidden(text.is_none());
        self.strip.setFrame(NSRect::new(NSPoint::new(0.0, size.height - STRIP), NSSize::new(size.width, STRIP)));
        self.scroll.setFrame(NSRect::new(NSPoint::ZERO, NSSize::new(size.width, (size.height - strip).max(0.0))));
        let text = ns_string(text.unwrap_or(""));
        self.message.setStringValue(&text);
        self.message.setToolTip(Some(&text));
        self.grid.place_editor();
    }

    pub fn data(&self) -> Option<Rc<Data>> {
        self.shared.data()
    }

    pub fn current(&self) -> Option<Cell> {
        self.shared.block.get().map(|b| b.head)
    }

    /// Tests: what is on the screen, as fields of JSON.
    pub fn state(&self) -> String {
        let rows = self.grid.rowsInRect(self.grid.visibleRect());
        let columns = self.grid.columnIndexesInRect(self.grid.visibleRect());
        let list = |v: Vec<String>| format!("[{}]", v.join(","));
        let widths = self.grid.tableColumns().iter().take(20).map(|c| c.width().to_string()).collect();
        let current = self
            .shared
            .block
            .get()
            .map(|b| [b.anchor.0, b.anchor.1, b.head.0, b.head.1].map(|n| n.to_string()).to_vec());
        let mut out = format!(
            "\"rows\":{},\"columns\":{},\"seenRows\":[{},{}],\"seenColumns\":[{},{}],\"widths\":{},\"block\":{}",
            self.grid.numberOfRows(),
            self.grid.numberOfColumns(),
            rows.location,
            rows.length,
            columns.firstIndex() as isize,
            columns.lastIndex() as isize,
            list(widths),
            list(current.unwrap_or_default()),
        );
        let titles = self.grid.tableColumns().iter().take(20).map(|c| c.title().to_string()).collect::<Vec<_>>();
        let message = if self.strip.isHidden() { vec![] } else { vec![self.message.stringValue().to_string()] };
        let open = self.shared.open_text();
        let whole = self.grid.popover_text().map(|t| t.string().to_string());
        for (name, texts) in [
            ("titles", titles),
            ("message", message),
            ("whole", whole.into_iter().collect()),
            ("open", open.into_iter().collect()),
        ] {
            out += &format!(",\"{name}\":");
            crate::testing::list(&texts, &mut out);
        }
        out
    }

    pub fn widen(&self, wider: bool) {
        self.grid.widen(if wider { WIDER } else { -WIDER });
    }
}

impl Drop for View {
    fn drop(&mut self) {
        self.grid.close_popover();
        self.grid.close_editor();
        // They hold what is shared, and it holds them.
        self.shared.closed.take();
        if let Some(keys) = &self.keys {
            // SAFETY: it came from `addLocalMonitorForEvents`.
            unsafe { NSEvent::removeMonitor(keys) };
        }
        // SAFETY: the table and the center forget the source before it goes away.
        unsafe {
            NSNotificationCenter::defaultCenter().removeObserver(&self.source);
            self.grid.setDataSource(None);
            self.grid.setDelegate(None);
        }
        self.root.removeFromSuperview();
    }
}

/// VoiceOver: what is in the cell and where it is.
pub fn describe(host: Host, data: &Data, cell: Cell) -> String {
    let shown = data.shown(cell);
    let value = nothing(host, shown.as_ref()).unwrap_or_else(|| shown.unwrap_or_default().text);
    format!("{value}. {}", place(host, data, cell))
}

/// The words for a cell with nothing to read: an empty one and one that is not in the file.
fn nothing(host: Host, shown: Option<&Shown>) -> Option<String> {
    match shown {
        None => Some(strings::NO_CELL.get(host).into_owned()),
        Some(s) if s.text.is_empty() => Some(strings::EMPTY_CELL.get(host).into_owned()),
        Some(_) => None,
    }
}

/// "Record 5, column 2, name".
pub fn place(host: Host, data: &Data, (row, column): Cell) -> String {
    let (record, number) = (data.record(row).to_string(), (column + 1).to_string());
    match data.name(column) {
        Some(name) => strings::CELL_NAMED.with(host, &[&record, &number, &crate::doc::short(&name)]),
        None => strings::CELL.with(host, &[&record, &number]),
    }
}

#[cfg(test)]
mod tests {
    use super::super::data::one_line;
    use super::*;

    /// Every text of up to four of these characters: AppKit has the same one, and only the signs have the colors of signs.
    #[test]
    fn signs_are_at_their_places() {
        const CHARS: [char; 8] = ['\u{feff}', 'x', '\n', '\t', '\0', '\u{fffd}', '😀', 'я'];
        let mut values = vec![String::new()];
        let mut last = 0;
        for _ in 0..4 {
            let next: Vec<String> =
                values[last..].iter().flat_map(|v| CHARS.iter().map(move |c| format!("{v}{c}"))).collect();
            last = values.len();
            values.extend(next);
        }
        assert_eq!(values.len(), 1 + 8 + 64 + 512 + 4096);
        let font = NSFont::systemFontOfSize(13.0);
        let (plain, space, bad) =
            (NSColor::controlTextColor(), NSColor::secondaryLabelColor(), NSColor::systemRedColor());
        for value in &values {
            for shown in [one_line(value), whole(value)] {
                let text = with_signs(&shown, &font);
                let units: Vec<u16> = shown.text.encode_utf16().collect();
                assert_eq!(text.string().to_string(), shown.text, "{value:?}");
                assert_eq!(text.length(), units.len(), "{value:?}");
                for (i, unit) in units.iter().enumerate() {
                    assert_eq!(text.string().characterAtIndex(i), *unit, "{value:?} at {i}");
                    let want = match char::from_u32(*unit as u32) {
                        Some('⏎' | '⇥') => &space,
                        Some('␀' | '\u{fffd}') => &bad,
                        _ => &plain,
                    };
                    // SAFETY: the place is in the text, and nothing is written through the null pointer.
                    let color = unsafe {
                        text.attribute_atIndex_effectiveRange(NSForegroundColorAttributeName, i, std::ptr::null_mut())
                    };
                    let color = color.and_then(|c| c.downcast::<NSColor>().ok());
                    assert_eq!(color.as_ref(), Some(want), "{value:?} at {i}");
                }
            }
        }
    }
}
