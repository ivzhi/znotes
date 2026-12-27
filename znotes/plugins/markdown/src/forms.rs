//! Windows of the toolbox: a link, an image, the size of a new table, and the question where an image of a new document is. They are sheets of the
//! document's window.
//!
//! AppKit calls the handlers directly, past the host: they only put the answer into the main queue.

use crate::app::{folder_of, later, App};
use crate::edits::{self, Button, Page, TooHard};
use crate::strings::{self, Text};
use crate::tab::quote;
use crate::table;
use crate::toolbox::{apply, read, undo_name};
use crate::view::guarded;
use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol, ProtocolObject};
use objc2::{define_class, msg_send, sel, DefinedClass, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::path::{Path, PathBuf};
use znotes_plugin::*;

const WIDTH: f64 = 340.0;
const FIELD: f64 = 22.0;
const LABEL: f64 = 17.0;
const GAP: f64 = 10.0;

struct Ivars {
    host: Host,
    form: u64,
    ok: Retained<NSButton>,
    /// The size of a table.
    numbers: bool,
    text: Retained<NSTextField>,
    url: Retained<NSTextField>,
}

define_class!(
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "ZNMarkdownForm"]
    #[ivars = Ivars]
    struct Handler;

    unsafe impl NSObjectProtocol for Handler {}

    impl Handler {
        #[unsafe(method(choose:))]
        fn choose(&self, _sender: Option<&AnyObject>) {
            let form = self.ivars().form;
            guarded(self.ivars().host, || {
                later(self.ivars().host, move |a| a.choose_file(form));
            });
        }
    }

    unsafe impl NSControlTextEditingDelegate for Handler {
        #[unsafe(method(controlTextDidChange:))]
        fn changed(&self, _: &NSNotification) {
            guarded(self.ivars().host, || self.check());
        }
    }

    unsafe impl NSTextFieldDelegate for Handler {}
);

impl Handler {
    /// There is nothing to insert without an address, and a table has at least one cell under its header.
    fn check(&self) {
        let Ivars { ok, numbers, text, url, .. } = self.ivars();
        let [text, url] = [text, url].map(|f| f.stringValue().to_string());
        ok.setEnabled(if *numbers { size(&text).is_some() && size(&url).is_some() } else { !url.trim().is_empty() });
    }
}

/// A number of columns or rows.
fn size(text: &str) -> Option<usize> {
    text.trim().parse().ok().filter(|n| table::NEW_SIZE.contains(n))
}

/// A sheet on the screen. It goes away with this value.
struct Sheet {
    alert: Retained<NSAlert>,
    /// `None`: only in tests without a window.
    window: Option<Retained<NSWindow>>,
}

impl Sheet {
    /// The first button answers to Return, "Cancel" to Esc.
    fn new(host: Host, mtm: MainThreadMarker, title: &Text, buttons: &[&Text]) -> Sheet {
        let alert = NSAlert::new(mtm);
        alert.setMessageText(&NSString::from_str(&title.get(host)));
        for b in buttons {
            let button = alert.addButtonWithTitle(&NSString::from_str(&b.get(host)));
            if b.en == strings::CANCEL.en {
                button.setKeyEquivalent(ns_string!("\u{1b}"));
            }
        }
        Sheet { alert, window: None }
    }

    fn button(&self, n: usize) -> Option<Retained<NSButton>> {
        self.alert.buttons().iter().nth(n)
    }

    fn show(&mut self, host: Host, id: u64, window: Option<Retained<NSWindow>>) {
        if let Some(w) = &window {
            let done = RcBlock::new(move |response: NSModalResponse| {
                let button = usize::try_from(response - NSAlertFirstButtonReturn).ok();
                guarded(host, || {
                    later(host, move |a| a.form_answered(id, button));
                });
            });
            self.alert.beginSheetModalForWindow_completionHandler(w, Some(&done));
        }
        self.window = window;
    }
}

impl Drop for Sheet {
    fn drop(&mut self) {
        let sheet = self.alert.window();
        if let Some(w) = self.window.as_ref().filter(|_| sheet.sheetParent().is_some()) {
            w.endSheet(&sheet);
        }
    }
}

struct Fields {
    text: Retained<NSTextField>,
    url: Retained<NSTextField>,
    /// Text fields and buttons do not keep it.
    handler: Retained<Handler>,
}

impl Fields {
    fn values(&self) -> (String, String) {
        (self.text.stringValue().to_string(), self.url.stringValue().to_string())
    }
}

/// What the user wants in the document.
#[derive(Clone)]
struct Wanted {
    button: Button,
    /// The place in the document when the window was opened.
    was: edits::Form,
    text: String,
    url: String,
}

/// The window that is open now.
pub struct Window {
    id: u64,
    key: u64,
    sheet: Sheet,
    wanted: Wanted,
    fields: Option<Fields>,
    /// The chosen file and the address made of it. In a document without a folder the question about it follows.
    file: Option<(PathBuf, String)>,
}

/// An image that waits until its document has a folder.
pub struct Saving {
    key: u64,
    wanted: Wanted,
    file: PathBuf,
}

const LINK_BUTTONS: [&Text; 3] = [&strings::INSERT, &strings::CANCEL, &strings::REMOVE_LINK];
const QUESTION_BUTTONS: [&Text; 3] = [&strings::SAVE_DOCUMENT, &strings::INSERT_FULL_PATH, &strings::CANCEL];

fn document_window(mtm: MainThreadMarker) -> Option<Retained<NSWindow>> {
    let app = NSApplication::sharedApplication(mtm);
    let first = || app.orderedWindows().iter().find(|w| w.isVisible() && w.canBecomeMainWindow() && !w.isSheet());
    app.keyWindow().or_else(|| app.mainWindow()).or_else(first)
}

fn label(text: &str, y: f64, mtm: MainThreadMarker) -> Retained<NSTextField> {
    let l = NSTextField::labelWithString(&NSString::from_str(text), mtm);
    l.setFont(Some(&NSFont::systemFontOfSize(NSFont::smallSystemFontSize())));
    l.setFrame(NSRect::new(NSPoint::new(0.0, y), NSSize::new(WIDTH, LABEL)));
    l
}

fn field(name: &str, value: &str, y: f64, width: f64, mtm: MainThreadMarker) -> Retained<NSTextField> {
    let f = NSTextField::textFieldWithString(&NSString::from_str(value), mtm);
    f.setFrame(NSRect::new(NSPoint::new(0.0, y), NSSize::new(width, FIELD)));
    f.setUsesSingleLineMode(true);
    f.setAccessibilityLabel(Some(&NSString::from_str(name)));
    f
}

/// Two fields one under the other, and "Choose…" for the file of an image. For a table: the numbers of columns and rows.
fn fields(
    host: Host,
    id: u64,
    button: Button,
    was: &edits::Form,
    sheet: &Sheet,
    mtm: MainThreadMarker,
) -> Option<Fields> {
    let (image, numbers) = (button == Button::Image, button == Button::Table);
    let (first, second) = match button {
        Button::Image => (strings::DESCRIPTION, strings::FILE_OR_ADDRESS),
        Button::Table => (strings::COLUMNS, strings::ROWS),
        _ => (strings::LINK_TEXT, strings::ADDRESS),
    };
    let (first, second) = (first.get(host), second.get(host));
    let root = NSView::new(mtm);
    let choose = image.then(|| {
        // SAFETY: the target is set below.
        let b = unsafe {
            let title = NSString::from_str(&strings::CHOOSE.get(host));
            NSButton::buttonWithTitle_target_action(&title, None, Some(sel!(choose:)), mtm)
        };
        b.sizeToFit();
        b
    });
    let taken = choose.as_ref().map_or(0.0, |b| b.frame().size.width + 6.0);
    let text = field(&first, &was.text, FIELD + LABEL + GAP, WIDTH, mtm);
    let url = field(&second, &was.url, 0.0, WIDTH - taken, mtm);
    for v in [&label(&first, 2.0 * FIELD + LABEL + GAP, mtm), &text, &label(&second, FIELD, mtm), &url] {
        root.addSubview(v);
    }
    root.setFrameSize(NSSize::new(WIDTH, 2.0 * (FIELD + LABEL) + GAP));

    let ivars = Ivars { host, form: id, ok: sheet.button(0)?, numbers, text: text.clone(), url: url.clone() };
    // SAFETY: a plain `init` of NSObject.
    let handler: Retained<Handler> = unsafe { msg_send![super(Handler::alloc(mtm).set_ivars(ivars)), init] };
    // SAFETY: `Fields` keeps the handler as long as the views are used.
    unsafe {
        for f in [&text, &url] {
            f.setDelegate(Some(ProtocolObject::from_ref(&*handler)));
        }
        if let Some(b) = &choose {
            b.setTarget(Some(&handler));
            let height = b.frame().size.height;
            b.setFrameOrigin(NSPoint::new(WIDTH - taken + 6.0, (FIELD - height) / 2.0));
            root.addSubview(b);
        }
        text.setNextKeyView(Some(&url));
        url.setNextKeyView(Some(choose.as_ref().map_or(&***text, |b| &***b)));
        if let Some(b) = &choose {
            b.setNextKeyView(Some(&text));
        }
    }
    handler.check();
    sheet.alert.setAccessoryView(Some(&root));
    sheet.alert.layout();
    // The selected text is there already: what is missing is the address.
    let start = if numbers || was.text.is_empty() && !image { &text } else { &url };
    sheet.alert.window().setInitialFirstResponder(Some(start));
    Some(Fields { text, url, handler })
}

impl App {
    /// The window of a link, an image or a new table. In the document nothing changes before the answer.
    pub fn open_form(&mut self, key: u64, button: Button) -> Result<()> {
        let Some(doc) = self.tabs.get(&key).map(|t| t.doc) else { return Ok(()) };
        let (text, _, selection) = read(doc)?;
        let was = match Page::new(&text, &selection).form(button) {
            Ok(Some(form)) => form,
            Ok(None) => return Ok(()),
            Err(TooHard) => {
                self.tell_too_hard(key);
                return Ok(());
            }
        };
        let mtm = MainThreadMarker::new().ok_or(Error::PLUGIN)?;
        let window = document_window(mtm);
        if self.form.is_some() || window.as_ref().is_some_and(|w| w.attachedSheet().is_some()) {
            return Ok(());
        }
        if window.is_none() && !self.testing {
            return Ok(());
        }
        let id = self.id();
        let title = match button {
            Button::Link => &strings::LINK,
            Button::Table => &strings::TABLE,
            _ => &strings::IMAGE,
        };
        let mut buttons = LINK_BUTTONS[..if was.removable { 3 } else { 2 }].to_vec();
        if was.existing {
            buttons[0] = &strings::DONE;
        }
        let mut sheet = Sheet::new(self.host, mtm, title, &buttons);
        let fields = fields(self.host, id, button, &was, &sheet, mtm);
        sheet.show(self.host, id, window);
        let wanted = Wanted { button, was, text: String::new(), url: String::new() };
        // An image that waits for the end of saving gives way to the new one.
        self.saving = None;
        self.form = Some(Window { id, key, sheet, wanted, fields, file: None });
        Ok(())
    }

    fn choose_file(&mut self, form: u64) {
        let host = self.host;
        let Some(w) = self.form.as_ref().filter(|w| w.id == form) else { return };
        let Some(mtm) = MainThreadMarker::new() else { return };
        let panel = NSOpenPanel::openPanel(mtm);
        // The newer property takes objects of a framework the plugin does not link.
        #[allow(deprecated)]
        panel.setAllowedFileTypes(Some(&NSArray::from_slice(&[ns_string!("public.image")])));
        if let Some(folder) = self.tabs.get(&w.key).and_then(|t| folder_of(t.doc)) {
            let folder = NSString::from_str(&folder.to_string_lossy());
            panel.setDirectoryURL(Some(&NSURL::fileURLWithPath_isDirectory(&folder, true)));
        }
        let chosen = panel.clone();
        let done = RcBlock::new(move |response: NSModalResponse| {
            let path = (response == NSModalResponseOK).then(|| chosen.URL().and_then(|u| u.path())).flatten();
            guarded(host, || {
                if let Some(path) = path.map(|p| PathBuf::from(p.to_string())) {
                    later(host, move |a| a.file_chosen(form, path));
                }
            });
        });
        panel.beginSheetModalForWindow_completionHandler(&w.sheet.alert.window(), &done);
    }

    fn file_chosen(&mut self, form: u64, file: PathBuf) {
        let Some(w) = self.form.as_mut().filter(|w| w.id == form) else { return };
        let (Some(fields), Some(tab)) = (&w.fields, self.tabs.get(&w.key)) else { return };
        let address = edits::address(&file, folder_of(tab.doc).as_deref());
        fields.url.setStringValue(&NSString::from_str(&address));
        fields.handler.check();
        w.file = Some((file, address));
    }

    /// `button`: its number; `None`: the window was closed in another way.
    pub fn form_answered(&mut self, form: u64, button: Option<usize>) {
        let Some(w) = self.form.take_if(|w| w.id == form) else { return };
        let done = match (&w.fields, button) {
            (Some(fields), Some(0)) => {
                let (text, url) = fields.values();
                let wanted = Wanted { text, url, ..w.wanted.clone() };
                let folder = self.tabs.get(&w.key).and_then(|t| folder_of(t.doc));
                match w.file.clone().filter(|f| f.1 == wanted.url && folder.is_none()) {
                    Some(file) => self.ask_about_file(w.key, wanted, file),
                    None => self.insert(w.key, &wanted),
                }
            }
            (Some(_), Some(2)) => self.remove_link(w.key, &w.wanted),
            (None, Some(0)) => self.save_and_insert(&w),
            (None, Some(1)) => self.insert(w.key, &w.wanted),
            _ => Ok(()),
        };
        if let Err(e) = done {
            self.host.log(LogLevel::Warn, &format!("nothing is inserted: {e}"));
        }
    }

    /// The document has no folder, so there is no short path to the image.
    fn ask_about_file(&mut self, key: u64, wanted: Wanted, file: (PathBuf, String)) -> Result<()> {
        let mtm = MainThreadMarker::new().ok_or(Error::PLUGIN)?;
        let id = self.id();
        let mut sheet = Sheet::new(self.host, mtm, &strings::NOT_SAVED, &QUESTION_BUTTONS);
        sheet.alert.setInformativeText(&NSString::from_str(&strings::NOT_SAVED_MORE.get(self.host)));
        sheet.show(self.host, id, document_window(mtm));
        self.form = Some(Window { id, key, sheet, wanted, fields: None, file: Some(file) });
        Ok(())
    }

    fn save_and_insert(&mut self, w: &Window) -> Result<()> {
        let (Some(tab), Some((file, _))) = (self.tabs.get(&w.key), &w.file) else { return Ok(()) };
        tab.doc.run_host_command(tab.doc.info()?.rev, HostCommand::SaveFile, None)?;
        self.saving = Some(Saving { key: w.key, wanted: w.wanted.clone(), file: file.clone() });
        Ok(())
    }

    /// The user has saved the document, or has not: then the image is forgotten.
    pub fn saved(&mut self, doc: Doc, done: bool) -> Result<()> {
        let Some(s) = self.saving.take_if(|s| s.key == doc.handle()) else { return Ok(()) };
        match folder_of(doc) {
            Some(folder) if done => {
                let url = edits::address(&s.file, Some(&folder));
                self.insert(s.key, &Wanted { url, ..s.wanted })
            }
            _ => Ok(()),
        }
    }

    pub fn forget_form(&mut self, key: u64) {
        self.form.take_if(|w| w.key == key);
        self.saving.take_if(|s| s.key == key);
    }

    fn insert(&mut self, key: u64, w: &Wanted) -> Result<()> {
        self.change(key, w, &undo_name(self.host, w.button), |page, text, selection| match w.button {
            Button::Table => {
                Ok(size(&w.text).zip(size(&w.url)).and_then(|(c, r)| table::insert(text, selection, c, r)))
            }
            _ => page.insert(w.button, &w.text, &w.url),
        })
    }

    fn remove_link(&mut self, key: u64, w: &Wanted) -> Result<()> {
        self.change(key, w, &strings::REMOVE_LINK.get(self.host), |page, _, _| page.unlink())
    }

    fn change(
        &mut self,
        key: u64,
        w: &Wanted,
        name: &str,
        f: impl FnOnce(&Page, &str, &[Range16]) -> core::result::Result<Option<edits::Change>, TooHard>,
    ) -> Result<()> {
        let Some(doc) = self.tabs.get(&key).map(|t| t.doc) else { return Ok(()) };
        // It may have grown while the window was open.
        if self.refuses_big(key, doc)? {
            return Ok(());
        }
        let (text, rev, selection) = read(doc)?;
        let page = Page::new(&text, &selection);
        // Another program may have changed the file meanwhile.
        let same = page.form(w.button).map(|form| form.as_ref() == Some(&w.was));
        if same == Ok(false) {
            self.host.log(LogLevel::Warn, "nothing is inserted: the text has changed");
            return Ok(());
        }
        match same.and_then(|_| f(&page, &text, &selection)) {
            Ok(change) => change.map_or(Ok(()), |c| apply(doc, rev, c, name)),
            Err(TooHard) => {
                self.tell_too_hard(key);
                Ok(())
            }
        }
    }
}

// ---- Tests -------------------------------------------------------------------------------------------------

impl App {
    /// What the open window shows, as JSON.
    pub fn form_state(&self) -> String {
        let Some(w) = &self.form else { return "{\"open\":false}".into() };
        let mut out = format!("{{\"open\":true,\"sheet\":{},\"title\":", w.sheet.window.is_some());
        quote(&w.sheet.alert.messageText().to_string(), &mut out);
        out.push_str(",\"buttons\":[");
        for (i, b) in w.sheet.alert.buttons().iter().enumerate() {
            out.push_str(if i > 0 { "," } else { "" });
            quote(&format!("{}{}", if b.isEnabled() { "" } else { "-" }, b.title()), &mut out);
        }
        out.push(']');
        if let Some(f) = &w.fields {
            let (text, url) = f.values();
            for (name, value) in [("text", &text), ("url", &url)] {
                out.push_str(&format!(",\"{name}\":"));
                quote(value, &mut out);
            }
        }
        out + "}"
    }

    /// `<text>\n<address>`, as if typed.
    pub fn fill_form(&mut self, values: &str) {
        if let (Some(f), Some((text, url))) =
            (self.form.as_ref().and_then(|w| w.fields.as_ref()), values.split_once('\n'))
        {
            f.text.setStringValue(&NSString::from_str(text));
            f.url.setStringValue(&NSString::from_str(url));
            f.handler.check();
        }
    }

    pub fn choose_in_form(&mut self, file: &Path) {
        if let Some(id) = self.form.as_ref().map(|w| w.id) {
            self.file_chosen(id, file.to_path_buf());
        }
    }

    pub fn press_in_form(&mut self, button: usize) {
        let Some(w) = &self.form else { return };
        let Some(b) = w.sheet.button(button).filter(|b| b.isEnabled()) else { return };
        if w.sheet.window.is_some() {
            // SAFETY: called on the main thread.
            unsafe { b.performClick(None) };
        } else {
            self.form_answered(w.id, Some(button));
        }
    }
}
