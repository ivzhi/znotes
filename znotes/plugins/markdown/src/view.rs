//! What is inside the panel: a strip with a message and buttons, and under it the `WKWebView` with the page.
//!
//! AppKit and WebKit call `Bridge` directly, past the host. A panic there would end znotes, so every handler catches
//! it, and none of them touches the plugin's state: they only put a `Msg` into the main queue.

use crate::figures::Act;
use crate::files::decode;
use crate::strings::{self, Text};
use block2::{DynBlock, RcBlock};
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol, ProtocolObject};
use objc2::{define_class, msg_send, sel, AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly, Message};
use objc2_app_kit::*;
use objc2_foundation::*;
use objc2_web_kit::*;
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use znotes_plugin::Host;

#[derive(Debug)]
pub enum Msg {
    Loaded,
    /// The web process ended.
    Dead,
    /// A call returned: its value, or the error as text.
    Returned {
        call: u64,
        result: Result<String, String>,
    },
    Script(String),
    /// The page asks for a local image, with its path as in the document.
    Image {
        task: u64,
        path: String,
    },
    /// The page shows a picture of a diagram, by the number `App` has given it.
    Diagram {
        task: u64,
        number: u64,
    },
    /// An item of the menu of a diagram, by its number on the page.
    FigureMenu {
        act: Act,
        holder: u32,
    },
    Refresh,
    Stop,
}

pub type Emit = Rc<dyn Fn(Msg)>;

/// Tests: the next handler panics.
pub static PANIC_NEXT: AtomicBool = AtomicBool::new(false);

/// Numbers of image tasks are never used twice, by any web view: an image read for a page that is gone must not get into
/// the next one.
static LAST_TASK: AtomicU64 = AtomicU64::new(0);

const SCHEME: &str = "znotes-md";
const PAGE: &str = "znotes-md://page/";
/// Then a number that changes when the file has to be read again, `?`, and the path.
const IMAGE: &str = "znotes-md://page/image/";
/// Then the number of the picture.
const DIAGRAM: &str = "znotes-md://page/diagram/";

type Task = ProtocolObject<dyn WKURLSchemeTask>;

struct Ivars {
    host: Host,
    emit: Emit,
    /// Images from the web are allowed.
    web_images: bool,
    /// Images being read. A task WebKit has stopped must not be answered: that is an Objective-C exception.
    tasks: RefCell<HashMap<u64, Retained<Task>>>,
    /// The diagram under the menu that is about to open.
    menu: Cell<Option<u32>>,
}

impl Ivars {
    fn guarded(&self, f: impl FnOnce()) {
        guarded(self.host, f);
    }

    fn send(&self, m: Msg) {
        self.guarded(|| (self.emit)(m));
    }
}

/// A handler of a view. A panic in it disables the plugin and goes no further.
pub fn guarded(host: Host, f: impl FnOnce()) {
    let run = || {
        assert!(!PANIC_NEXT.swap(false, Ordering::Relaxed), "asked for by a test");
        f()
    };
    if let Err(p) = catch_unwind(AssertUnwindSafe(run)) {
        let text = p.downcast_ref::<&str>().map(|s| s.to_string()).or_else(|| p.downcast_ref::<String>().cloned());
        let message = format!("panic in the preview: {}", text.unwrap_or_default());
        // Later: disabling drops the views, and this handler belongs to one of them.
        let _ = host.post_to_main(move |h| h.report_error(&message));
    }
}

define_class!(
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "ZNMarkdownBridge"]
    #[ivars = Ivars]
    struct Bridge;

    impl Bridge {
        #[unsafe(method(refresh:))]
        fn refresh(&self, _sender: Option<&AnyObject>) {
            self.ivars().send(Msg::Refresh);
        }

        #[unsafe(method(figure:))]
        fn figure(&self, sender: &NSMenuItem) {
            let tag = sender.tag() as u64;
            let (act, holder) = (Act::ALL.get((tag >> 32) as usize), tag as u32);
            if let Some(act) = act {
                self.ivars().send(Msg::FigureMenu { act: *act, holder });
            }
        }

        #[unsafe(method(stop:))]
        fn stop(&self, _sender: Option<&AnyObject>) {
            self.ivars().send(Msg::Stop);
        }
    }

    unsafe impl NSObjectProtocol for Bridge {}

    unsafe impl WKScriptMessageHandler for Bridge {
        #[unsafe(method(userContentController:didReceiveScriptMessage:))]
        fn script_message(&self, _controller: &WKUserContentController, message: &WKScriptMessage) {
            if let Ok(text) = unsafe { message.body() }.downcast::<NSString>() {
                let text = text.to_string();
                // Not through the main queue: the menu opens right after this message.
                match text.strip_prefix("context ") {
                    Some(holder) => self.ivars().menu.set(holder.parse().ok()),
                    None => self.ivars().send(Msg::Script(text)),
                }
            }
        }
    }

    unsafe impl WKNavigationDelegate for Bridge {
        /// Only the page itself is ever loaded, and once: links are messages of the script.
        #[unsafe(method(webView:decidePolicyForNavigationAction:decisionHandler:))]
        fn decide(&self, web: &WKWebView, action: &WKNavigationAction, decide: &DynBlock<dyn Fn(WKNavigationActionPolicy)>) {
            let mut allow = false;
            self.ivars().guarded(|| {
                let url = unsafe { action.request() }.URL().and_then(|u| u.absoluteString());
                allow = url.is_some_and(|u| u.to_string() == PAGE)
                    && unsafe { action.navigationType() } == WKNavigationType::Other
                    && unsafe { web.backForwardList().currentItem() }.is_none();
            });
            decide.call((if allow { WKNavigationActionPolicy::Allow } else { WKNavigationActionPolicy::Cancel },));
        }

        #[unsafe(method(webView:didFinishNavigation:))]
        fn finished(&self, _web: &WKWebView, _navigation: Option<&WKNavigation>) {
            self.ivars().send(Msg::Loaded);
        }

        #[unsafe(method(webViewWebContentProcessDidTerminate:))]
        fn dead(&self, _web: &WKWebView) {
            self.ivars().send(Msg::Dead);
        }
    }

    unsafe impl WKURLSchemeHandler for Bridge {
        /// The page is answered at once, an image when it has been read.
        #[unsafe(method(webView:startURLSchemeTask:))]
        fn start(&self, _web: &WKWebView, task: &Task) {
            self.ivars().guarded(|| {
                let url = unsafe { task.request() }.URL().and_then(|u| u.absoluteString()).map(|u| u.to_string());
                let url = url.unwrap_or_default();
                if let Some((_, path)) = url.strip_prefix(IMAGE).and_then(|u| u.split_once('?')) {
                    let id = LAST_TASK.fetch_add(1, Ordering::Relaxed) + 1;
                    self.ivars().tasks.borrow_mut().insert(id, task.retain());
                    (self.ivars().emit)(Msg::Image { task: id, path: decode(path) });
                    return;
                }
                if let Some(number) = url.strip_prefix(DIAGRAM).and_then(|n| n.parse().ok()) {
                    let id = LAST_TASK.fetch_add(1, Ordering::Relaxed) + 1;
                    self.ivars().tasks.borrow_mut().insert(id, task.retain());
                    (self.ivars().emit)(Msg::Diagram { task: id, number });
                    return;
                }
                match url.as_str() {
                    PAGE => {
                        let web = if self.ivars().web_images { " http: https:" } else { "" };
                        let page = include_str!("../assets/page.html").replace("{web}", web);
                        answer(task, "text/html", page.as_bytes());
                    }
                    "znotes-md://page/page.css" => answer(task, "text/css", include_bytes!("../assets/page.css")),
                    _ => answer(task, "text/plain", b""),
                }
            });
        }

        #[unsafe(method(webView:stopURLSchemeTask:))]
        fn stop_task(&self, _web: &WKWebView, task: &Task) {
            self.ivars().guarded(|| self.ivars().tasks.borrow_mut().retain(|_, t| !std::ptr::eq(&**t, task)));
        }
    }
);

/// Only for a task that WebKit has not stopped.
fn answer(task: &Task, mime: &str, data: &[u8]) {
    unsafe {
        let Some(url) = task.request().URL() else { return };
        let response = NSURLResponse::initWithURL_MIMEType_expectedContentLength_textEncodingName(
            NSURLResponse::alloc(),
            &url,
            Some(&NSString::from_str(mime)),
            data.len() as isize,
            Some(ns_string!("utf-8")),
        );
        task.didReceiveResponse(&response);
        task.didReceiveData(&NSData::with_bytes(data));
        task.didFinish();
    }
}

impl Bridge {
    fn new(mtm: MainThreadMarker, host: Host, emit: Emit, web_images: bool) -> Retained<Self> {
        let ivars = Ivars { host, emit, web_images, tasks: RefCell::default(), menu: Cell::default() };
        let this = Self::alloc(mtm).set_ivars(ivars);
        unsafe { msg_send![super(this), init] }
    }
}

impl Bridge {
    /// Instead of what WebKit offers for an image: the actions of a diagram.
    fn fill_menu(&self, menu: &NSMenu) {
        let Some(holder) = self.ivars().menu.take() else { return };
        menu.removeAllItems();
        for (number, act) in Act::ALL.iter().enumerate() {
            let title = NSString::from_str(&act.title().get(self.ivars().host));
            // SAFETY: `figure:` takes the item, and the target lives as long as the web view.
            let item = unsafe {
                let item = NSMenuItem::initWithTitle_action_keyEquivalent(
                    NSMenuItem::alloc(self.mtm()),
                    &title,
                    Some(sel!(figure:)),
                    ns_string!(""),
                );
                item.setTarget(Some(self));
                item
            };
            item.setTag(((number as u64) << 32 | u64::from(holder)) as isize);
            menu.addItem(&item);
        }
    }
}

define_class!(
    /// The web view with menus of its own for diagrams.
    #[unsafe(super(WKWebView))]
    #[thread_kind = MainThreadOnly]
    // The name says what it is: the focus and the tools of macOS show it.
    #[name = "ZNMarkdownWKWebView"]
    #[ivars = Retained<Bridge>]
    struct PageView;

    impl PageView {
        #[unsafe(method(willOpenMenu:withEvent:))]
        fn will_open_menu(&self, menu: &NSMenu, event: &NSEvent) {
            let _: () = unsafe { msg_send![super(self), willOpenMenu: menu, withEvent: event] };
            let bridge = self.ivars();
            bridge.ivars().guarded(|| bridge.fill_menu(menu));
        }
    }
);

/// The message above the page and the buttons next to it.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Strip {
    pub text: String,
    pub refresh: bool,
    pub stop: bool,
}

struct Web {
    web: Retained<WKWebView>,
    world: Retained<WKContentWorld>,
    bridge: Retained<Bridge>,
}

pub struct View {
    host: Host,
    mtm: MainThreadMarker,
    root: Retained<NSStackView>,
    strip: Retained<NSStackView>,
    label: Retained<NSTextField>,
    refresh: Retained<NSButton>,
    stop: Retained<NSButton>,
    /// Target of the buttons, which do not retain it.
    _bridge: Retained<Bridge>,
    web: Option<Web>,
    /// The page that was closed had the keyboard: the next one gets it.
    refocus: bool,
    shown: Strip,
}

impl View {
    pub fn new(host: Host, container: &NSView, emit: Emit) -> Option<View> {
        let mtm = MainThreadMarker::new()?;
        let bridge = Bridge::new(mtm, host, emit, false);
        let small = NSFont::systemFontOfSize(NSFont::smallSystemFontSize());
        let button = |title: &Text, action| {
            let target: &AnyObject = &bridge;
            let b = unsafe {
                NSButton::buttonWithTitle_target_action(
                    &NSString::from_str(&title.get(host)),
                    Some(target),
                    Some(action),
                    mtm,
                )
            };
            b.setControlSize(NSControlSize::Small);
            b.setFont(Some(&small));
            b.setHidden(true);
            b
        };
        let (refresh, stop) = (button(&strings::REFRESH, sel!(refresh:)), button(&strings::STOP, sel!(stop:)));
        let label = NSTextField::wrappingLabelWithString(ns_string!(""), mtm);
        label.setFont(Some(&small));
        label.setTextColor(Some(&NSColor::secondaryLabelColor()));
        label.setSelectable(false);
        let across = NSLayoutConstraintOrientation::Horizontal;
        label.setContentCompressionResistancePriority_forOrientation(200.0, across);
        label.setContentHuggingPriority_forOrientation(200.0, across);

        let strip = NSStackView::new(mtm);
        strip.setSpacing(8.0);
        strip.setEdgeInsets(NSEdgeInsets { top: 5.0, left: 10.0, bottom: 5.0, right: 10.0 });
        // A narrow panel cuts the strip instead of breaking the layout.
        strip.setClippingResistancePriority_forOrientation(200.0, across);
        for v in [&**label as &NSView, &***refresh, &***stop] {
            strip.addArrangedSubview(v);
        }
        strip.setHidden(true);

        let root = NSStackView::new(mtm);
        root.setOrientation(NSUserInterfaceLayoutOrientation::Vertical);
        root.setSpacing(0.0);
        root.setTranslatesAutoresizingMaskIntoConstraints(true);
        root.setAutoresizingMask(
            NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
        );
        root.addArrangedSubview(&strip);
        fill_width(&strip, &root);
        let shown = Strip::default();
        let view =
            View { host, mtm, root, strip, label, refresh, stop, _bridge: bridge, web: None, refocus: false, shown };
        view.move_to(container);
        Some(view)
    }

    pub fn move_to(&self, container: &NSView) {
        self.root.removeFromSuperview();
        self.root.setFrame(container.bounds());
        container.addSubview(&self.root);
    }

    pub fn set_strip(&mut self, s: Strip) {
        if self.shown == s {
            return;
        }
        let text = NSString::from_str(&s.text);
        self.label.setStringValue(&text);
        self.label.setToolTip(Some(&text));
        self.refresh.setHidden(!s.refresh);
        self.stop.setHidden(!s.stop);
        self.strip.setHidden(s.text.is_empty());
        self.shown = s;
    }

    pub fn strip(&self) -> &Strip {
        &self.shown
    }

    pub fn has_web(&self) -> bool {
        self.web.is_some()
    }

    /// Starts the web view. It stays hidden until `show_page`: an empty white page must not flash.
    pub fn open_page(&mut self, title: &str, web_images: bool, emit: Emit) {
        self.close_page();
        let mtm = self.mtm;
        let bridge = Bridge::new(mtm, self.host, emit, web_images);
        let script = concat!(include_str!("../assets/highlight.min.js"), "\n", include_str!("../assets/page.js"));
        let web = unsafe {
            let world = WKContentWorld::worldWithName(ns_string!("znotes"), mtm);
            let config = WKWebViewConfiguration::new(mtm);
            config.setWebsiteDataStore(&WKWebsiteDataStore::nonPersistentDataStore(mtm));
            config.defaultWebpagePreferences().setAllowsContentJavaScript(false);
            config.setSuppressesIncrementalRendering(true);
            config.setURLSchemeHandler_forURLScheme(
                Some(ProtocolObject::from_ref(&*bridge)),
                &NSString::from_str(SCHEME),
            );
            let preferences = config.preferences();
            preferences.setTabFocusesLinks(true);
            preferences.setFraudulentWebsiteWarningEnabled(false); // it would ask a server
                                                                   // A page of a covered window answers too; otherwise it would look hung.
            preferences.setInactiveSchedulingPolicy(WKInactiveSchedulingPolicy::None);
            let content = config.userContentController();
            content.addScriptMessageHandler_contentWorld_name(
                ProtocolObject::from_ref(&*bridge),
                &world,
                ns_string!("zn"),
            );
            content.addUserScript(&WKUserScript::initWithSource_injectionTime_forMainFrameOnly_inContentWorld(
                WKUserScript::alloc(mtm),
                &NSString::from_str(script),
                WKUserScriptInjectionTime::AtDocumentEnd,
                true,
                &world,
            ));
            let web = PageView::alloc(mtm).set_ivars(bridge.clone());
            let web: Retained<PageView> =
                msg_send![super(web), initWithFrame: self.root.bounds(), configuration: &*config];
            let web: Retained<WKWebView> = web.into_super();
            web.setAllowsLinkPreview(false);
            web.setNavigationDelegate(Some(ProtocolObject::from_ref(&*bridge)));
            web.setAccessibilityLabel(Some(&NSString::from_str(title)));
            web.setHidden(true);
            if let Some(url) = NSURL::URLWithString(&NSString::from_str(PAGE)) {
                web.loadRequest(&NSURLRequest::requestWithURL(&url));
            }
            Web { web, world, bridge }
        };
        self.root.addArrangedSubview(&web.web);
        fill_width(&web.web, &self.root);
        self.web = Some(web);
    }

    pub fn show_page(&mut self) {
        let Some(w) = &self.web else { return };
        w.web.setHidden(false);
        if std::mem::take(&mut self.refocus) {
            // Unless the user has gone elsewhere meanwhile.
            let nobody = w.web.window().is_some_and(|w| {
                w.firstResponder().is_none_or(|r| std::ptr::addr_eq(&*r as *const NSResponder, &*w as *const NSWindow))
            });
            if nobody {
                self.focus_page();
            }
        }
    }

    /// `None`: there is nothing to show.
    pub fn answer_image(&self, task: u64, image: Option<(&str, &[u8])>) {
        let Some(task) = self.web.as_ref().and_then(|w| w.bridge.ivars().tasks.borrow_mut().remove(&task)) else {
            return;
        };
        let (mime, data) = image.unwrap_or(("image/png", &[]));
        answer(&task, mime, data);
    }

    pub fn close_page(&mut self) {
        self.refocus |= self.has_keyboard();
        let Some(w) = self.web.take() else { return };
        w.bridge.ivars().tasks.borrow_mut().clear();
        unsafe {
            w.web.setNavigationDelegate(None);
            w.web.configuration().userContentController().removeAllScriptMessageHandlers();
        }
        w.web.removeFromSuperview();
    }

    /// Runs JavaScript in the script's world; the answer comes as `Msg::Returned`.
    pub fn call(&self, call: u64, body: &str) {
        let Some(w) = &self.web else { return };
        let bridge = w.bridge.clone();
        let done = RcBlock::new(move |value: *mut AnyObject, error: *mut NSError| {
            // SAFETY: WebKit passes live objects or nil.
            let (value, error) = unsafe { (value.as_ref(), error.as_ref()) };
            let result = match error {
                // The description of a JavaScript error only says that there was one.
                Some(e) => Err(format!("{:?}", e.userInfo())),
                None => Ok(value.and_then(|v| v.downcast_ref::<NSString>()).map(|s| s.to_string()).unwrap_or_default()),
            };
            bridge.ivars().send(Msg::Returned { call, result });
        });
        unsafe {
            w.web.callAsyncJavaScript_arguments_inFrame_inContentWorld_completionHandler(
                &NSString::from_str(body),
                None,
                None,
                &w.world,
                Some(&done),
            )
        }
    }

    /// The page, or a part of it, is the first responder of its window.
    pub fn has_keyboard(&self) -> bool {
        let Some(w) = &self.web else { return false };
        let focused = w.web.window().and_then(|w| w.firstResponder());
        let focused = focused.as_ref().and_then(|r| r.downcast_ref::<NSView>());
        focused.is_some_and(|v| v.isDescendantOf(&w.web))
    }

    pub fn focus_page(&self) {
        if let Some((w, window)) = self.web.as_ref().and_then(|w| Some((w, w.web.window()?))) {
            window.makeFirstResponder(Some(&w.web));
        }
    }

    /// Tests: what happens when the web process crashes.
    pub fn kill_page(&self) {
        if let Some(w) = &self.web {
            extern "C" {
                fn kill(pid: i32, signal: i32) -> i32;
            }
            // SAFETY: WebKit has had this private property since macOS 10.10.
            let pid: i32 = unsafe { msg_send![&*w.web, _webProcessIdentifier] };
            if pid > 1 {
                unsafe { kill(pid, 9) };
            }
        }
    }

    /// Tests: a picture of the page. The app's own snapshots do not have it: the page is drawn by another process.
    pub fn picture(&self, file: String) {
        let Some(w) = &self.web else { return };
        let done = RcBlock::new(move |image: *mut NSImage, _error: *mut NSError| {
            // SAFETY: WebKit passes a live image or nil.
            if let Some(tiff) = unsafe { image.as_ref() }.and_then(|i| i.TIFFRepresentation()) {
                let _ = std::fs::write(&file, tiff.to_vec());
            }
        });
        unsafe { w.web.takeSnapshotWithConfiguration_completionHandler(None, &done) };
    }

    pub fn press(&self, stop: bool) {
        let button = if stop { &self.stop } else { &self.refresh };
        unsafe { button.performClick(None) };
    }
}

impl Drop for View {
    fn drop(&mut self) {
        self.close_page();
        self.root.removeFromSuperview();
    }
}

fn fill_width(view: &NSView, root: &NSView) {
    view.widthAnchor().constraintEqualToAnchor(&root.widthAnchor()).setActive(true);
}

/// The panel is on the screen: only then the page is made and updated.
pub fn on_screen(container: &NSView) -> bool {
    container.window().is_some() && !container.isHiddenOrHasHiddenAncestor()
}

/// The place of the panel among its neighbours: the split view of the host and the direct child of it with the panel.
fn neighbours(container: &NSView) -> Option<(Retained<NSView>, Retained<NSView>)> {
    // SAFETY: called on the main thread, views are retained at once.
    let side = unsafe { container.superview() }?;
    let split = unsafe { side.superview() }?;
    Some((side, split))
}

/// `true` when the panel is on the left, its width and the width it shares with the text.
pub fn geometry(container: &NSView) -> Option<(bool, f64, f64)> {
    let (side, split) = neighbours(container)?;
    Some((side.frame().origin.x < 1.0, side.frame().size.width, split.bounds().size.width))
}

/// The text next to the panel.
fn text_view(container: &NSView) -> Option<Retained<NSTextView>> {
    fn find(v: &NSView) -> Option<Retained<NSTextView>> {
        if let Some(t) = v.downcast_ref::<NSTextView>() {
            return Some(t.retain());
        }
        v.subviews().iter().find_map(|v| find(&v))
    }
    let (side, split) = neighbours(container)?;
    let text = split.subviews().iter().filter(|v| **v != *side).find_map(|v| find(&v));
    text
}

/// Scroll position of the text, width of its lines (with the line numbers) and height of its visible part.
pub fn text_stand(container: &NSView) -> Option<(f64, f64, f64)> {
    let text = text_view(container)?;
    let visible = text.enclosingScrollView()?.contentView().bounds();
    let padding = unsafe { text.textContainer() }.map_or(0.0, |c| c.lineFragmentPadding());
    let width = visible.size.width - 2.0 * (text.textContainerInset().width + padding);
    Some((visible.origin.y, width, visible.size.height))
}

/// Gives the keyboard back to the text next to the panel.
pub fn focus_text(container: &NSView) {
    if let (Some(text), Some(window)) = (text_view(container), container.window()) {
        window.makeFirstResponder(Some(&text));
    }
}

pub fn open_link(url: &str) {
    if let Some(url) = NSURL::URLWithString(&NSString::from_str(url)) {
        NSWorkspace::sharedWorkspace().openURL(&url);
    }
}

/// Opens a file in a tab of znotes. The host calls the plugin while it does that: not to be called from inside of it.
pub fn open_file(path: &Path) {
    let Some(mtm) = MainThreadMarker::new() else { return };
    let app = NSApplication::sharedApplication(mtm);
    if let (Some(delegate), Some(path)) = (app.delegate(), path.to_str()) {
        if delegate.respondsToSelector(sel!(application:openURLs:)) {
            let url = NSURL::fileURLWithPath(&NSString::from_str(path));
            delegate.application_openURLs(&app, &NSArray::from_retained_slice(&[url]));
        }
    }
}

/// The window a sheet of the document belongs to.
pub fn document_window(mtm: MainThreadMarker) -> Option<Retained<NSWindow>> {
    let app = NSApplication::sharedApplication(mtm);
    let first = || app.orderedWindows().iter().find(|w| w.isVisible() && w.canBecomeMainWindow() && !w.isSheet());
    app.mainWindow().or_else(first)
}

/// Shows a file or a folder in the Finder.
pub fn reveal(path: &Path) {
    if let Some(path) = path.to_str() {
        let url = NSURL::fileURLWithPath(&NSString::from_str(path));
        NSWorkspace::sharedWorkspace().activateFileViewerSelectingURLs(&NSArray::from_retained_slice(&[url]));
    }
}
