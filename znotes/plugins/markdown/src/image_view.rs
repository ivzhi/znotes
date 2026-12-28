//! An image in the formatted text, or the frame instead of it: with its text and path, a note, or the button that loads
//! images from the web.

use crate::strings;
use crate::view::guarded;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol};
use objc2::{define_class, msg_send, sel, DefinedClass, MainThreadMarker, MainThreadOnly, Message};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use znotes_plugin::Host;

/// Height of a frame in points.
pub const FRAME: f32 = 44.0;

/// What stands in place of an image.
#[derive(Clone, PartialEq)]
pub enum Shown {
    Image(Retained<NSImage>),
    Frame {
        note: String,
        button: bool,
    },
    /// An empty place: the image was here and comes again.
    Nothing,
}

struct Ivars {
    host: Host,
    load: Rc<dyn Fn()>,
    moved: Rc<dyn Fn()>,
    framed: Cell<bool>,
    button: RefCell<Option<Retained<NSButton>>>,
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
            guarded(self.ivars().host, || (self.ivars().load)());
        }

        /// Only the button is for the mouse. A click elsewhere is one on the text: it puts the cursor there.
        #[unsafe(method_id(hitTest:))]
        fn hit_test(&self, point: NSPoint) -> Option<Retained<NSView>> {
            let hit: Option<Retained<NSView>> = unsafe { msg_send![super(self), hitTest: point] };
            let button = self.ivars().button.borrow();
            hit.filter(|v| button.as_ref().is_some_and(|b| v.isDescendantOf(b)))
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

pub struct ImageView {
    root: Retained<Root>,
    image: Retained<NSImageView>,
    row: Retained<NSStackView>,
    label: Retained<NSTextField>,
    button: Retained<NSButton>,
    shown: Option<(String, Shown)>,
}

impl ImageView {
    /// `load`: the button was pressed. `moved`: the view may have come to the screen or left it; it is called in the
    /// middle of a layout, and nothing may be changed then.
    pub fn new(host: Host, load: Rc<dyn Fn()>, moved: Rc<dyn Fn()>) -> Option<ImageView> {
        let mtm = MainThreadMarker::new()?;
        let ivars = Ivars { host, load, moved, framed: Cell::new(false), button: RefCell::default() };
        let root: Retained<Root> = unsafe { msg_send![super(Root::alloc(mtm).set_ivars(ivars)), init] };
        let small = NSFont::systemFontOfSize(NSFont::smallSystemFontSize());

        let label = NSTextField::labelWithString(ns_string!(""), mtm);
        label.setFont(Some(&small));
        label.setTextColor(Some(&NSColor::secondaryLabelColor()));
        label.setLineBreakMode(NSLineBreakMode::ByTruncatingMiddle);
        label.setMaximumNumberOfLines(2);
        let across = NSLayoutConstraintOrientation::Horizontal;
        label.setContentCompressionResistancePriority_forOrientation(200.0, across);

        let target: &AnyObject = &root;
        let button = unsafe {
            let title = NSString::from_str(&strings::LOAD.get(host));
            NSButton::buttonWithTitle_target_action(&title, Some(target), Some(sel!(load:)), mtm)
        };
        button.setControlSize(NSControlSize::Small);
        button.setFont(Some(&small));
        *root.ivars().button.borrow_mut() = Some(button.clone());

        let row = NSStackView::new(mtm);
        row.setSpacing(8.0);
        row.setEdgeInsets(NSEdgeInsets { top: 2.0, left: 10.0, bottom: 2.0, right: 10.0 });
        for p in [across, NSLayoutConstraintOrientation::Vertical] {
            // The place can be narrower than the button.
            row.setClippingResistancePriority_forOrientation(200.0, p);
        }
        row.addArrangedSubview(&label);
        row.addArrangedSubview(&button);

        fill(&root, &row);
        let image = picture(&root);
        Some(ImageView { root, image, row, label, button, shown: None })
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
                let note = NSString::from_str(note);
                self.label.setStringValue(&note);
                self.label.setToolTip(Some(&note));
                self.button.setHidden(!button);
                let load = strings::LOAD.get(self.root.ivars().host);
                self.button.setAccessibilityLabel(Some(&NSString::from_str(&format!("{load}: {name}"))));
            }
        }
        let framed = matches!(what, Shown::Frame { .. });
        self.image.setHidden(framed);
        self.row.setHidden(!framed);
        self.root.ivars().framed.set(framed);
        self.root.setNeedsDisplay(true);
        self.shown = Some((name.to_string(), what));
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

    /// Tests: as if the button were pressed.
    pub fn press(&self) {
        unsafe { self.button.performClick(None) };
    }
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
}

impl Area {
    /// The text a widget stands in: width and height of its visible part, and pixels in a point. `None`: not there yet.
    pub fn around(widget: &NSView) -> Option<Area> {
        // SAFETY: called on the main thread, the view is retained at once.
        let text = unsafe { widget.superview() }?.downcast::<NSTextView>().ok()?;
        let clip = text.enclosingScrollView()?.contentView();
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
        (width >= 1.0 && height >= 1.0).then_some(Area { width, column, height, scale })
    }

    /// For an image that has to stay in the column.
    pub fn of_column(&self) -> Self {
        Area { width: self.column, ..*self }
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

    #[test]
    fn images_fit_the_text() {
        let area = Area { width: 400.0, column: 200.0, height: 300.0, scale: 2.0 };
        for (size, want) in [
            ((40.0, 30.0), (40.0, 30.0)),
            ((800.0, 100.0), (400.0, 50.0)),
            ((400.0, 3000.0), (40.0, 300.0)),
            ((8000.0, 1.0), (400.0, 1.0)),
        ] {
            assert_eq!(area.fit(size), want, "{size:?}");
        }
        assert_eq!(area.pixels(), (800, 600));
        assert_eq!(area.of_column().fit((800.0, 100.0)), (200.0, 25.0));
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
