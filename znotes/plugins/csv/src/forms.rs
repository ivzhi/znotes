//! The window with the result of "Check CSV": a sheet of the document's window.
//!
//! No classes of Objective-C are defined here: macOS never forgets one, and an updated plugin would meet the class of the
//! version before.

use crate::app::{later, App};
use crate::doc::{heading, summary, title, Summary};
use crate::parse::Delimiter;
use crate::strings;
use crate::worker::Key;
use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{MainThreadMarker, MainThreadOnly};
use objc2_app_kit::*;
use objc2_foundation::*;
use std::panic::{catch_unwind, AssertUnwindSafe};
use znotes_plugin::*;

/// A window on the screen. It goes away with this value.
pub struct Window {
    pub id: u64,
    pub key: Key,
    alert: Retained<NSAlert>,
    kind: Kind,
}

/// `part` and `rev`: what was checked or asked about, and the revision of the text.
enum Kind {
    /// The result of a check. `delimiters`: another one to check with. Not in a CSV file that was checked whole: there it is
    /// in the toolbar.
    Result { part: Option<Range16>, rev: u64, delimiters: Option<Retained<NSPopUpButton>> },
    /// Which delimiter the text has and which one it is to have. `none`: the first item of `from` is "one column".
    Question { part: Option<Range16>, rev: u64, none: bool, from: Retained<NSPopUpButton>, to: Retained<NSPopUpButton> },
    /// Why a delimiter is not changed.
    Refusal,
}

impl Drop for Window {
    fn drop(&mut self) {
        let sheet = self.alert.window();
        if let Some(parent) = sheet.sheetParent() {
            parent.endSheet(&sheet);
        }
    }
}

fn document_window(mtm: MainThreadMarker) -> Option<Retained<NSWindow>> {
    let app = NSApplication::sharedApplication(mtm);
    let first = || app.orderedWindows().iter().find(|w| w.isVisible() && w.canBecomeMainWindow() && !w.isSheet());
    app.mainWindow().or_else(first)
}

/// `chosen`: the delimiter that was asked for in such a window before, `None`: any.
fn popup(host: Host, chosen: Option<Delimiter>, mtm: MainThreadMarker) -> Retained<NSPopUpButton> {
    let popup = NSPopUpButton::initWithFrame_pullsDown(NSPopUpButton::alloc(mtm), NSRect::ZERO, false);
    // Through the menu: `addItemWithTitle` removes an item with the same title.
    let titles = [&strings::AUTO].into_iter().chain(Delimiter::ALL.iter().map(|d| d.title()));
    for t in titles {
        popup.addItemWithTitle(&NSString::from_str(&t.get(host)));
    }
    let index = chosen.and_then(|d| Delimiter::ALL.iter().position(|x| *x == d)).map_or(0, |i| i + 1);
    popup.selectItemAtIndex(index as isize);
    popup.setAccessibilityLabel(Some(&NSString::from_str(&strings::DELIMITER.get(host))));
    popup.sizeToFit();
    popup
}

fn list(
    host: Host,
    titles: &[&strings::Text],
    chosen: usize,
    label: &str,
    mtm: MainThreadMarker,
) -> Retained<NSPopUpButton> {
    let popup = NSPopUpButton::initWithFrame_pullsDown(NSPopUpButton::alloc(mtm), NSRect::ZERO, false);
    for t in titles {
        popup.addItemWithTitle(&NSString::from_str(&t.get(host)));
    }
    popup.selectItemAtIndex(chosen as isize);
    popup.setAccessibilityLabel(Some(&NSString::from_str(label)));
    popup.sizeToFit();
    popup
}

/// Two lists under each other with their names.
fn form(rows: [(&str, &NSPopUpButton); 2], mtm: MainThreadMarker) -> Retained<NSView> {
    let labels = rows.map(|r| NSTextField::labelWithString(&NSString::from_str(r.0), mtm));
    let left = labels.iter().map(|l| l.fittingSize().width).fold(0.0, f64::max);
    let right = rows.iter().map(|r| r.1.frame().size.width).fold(0.0, f64::max);
    let row = rows[0].1.frame().size.height + 8.0;
    let size = NSSize::new(left + 8.0 + right, row * 2.0);
    let view = NSView::initWithFrame(NSView::alloc(mtm), NSRect::new(NSPoint::ZERO, size));
    for (i, ((_, popup), label)) in rows.iter().zip(&labels).enumerate() {
        // The first row is the upper one.
        let y = row * (1 - i) as f64 + 4.0;
        let (text, height) = (label.fittingSize(), popup.frame().size.height);
        label.setFrame(NSRect::new(NSPoint::new(left - text.width, y + (height - text.height) / 2.0), text));
        popup.setFrame(NSRect::new(NSPoint::new(left + 8.0, y), NSSize::new(right, height)));
        view.addSubview(label);
        view.addSubview(popup);
    }
    view
}

pub struct Shown<'a> {
    pub key: Key,
    pub report: &'a Summary,
    pub part: Option<Range16>,
    pub rev: u64,
    pub choose: bool,
    pub chosen: Option<Delimiter>,
}

impl App {
    fn open(&mut self, key: Key, id: u64, alert: Retained<NSAlert>, window: &NSWindow, kind: Kind) {
        let host = self.host;
        let done = RcBlock::new(move |response: NSModalResponse| {
            // The block is called by AppKit: a panic must not get there.
            let _ = catch_unwind(AssertUnwindSafe(|| {
                later(host, move |a| a.window_answered(id, response));
            }));
        });
        alert.beginSheetModalForWindow_completionHandler(window, Some(&done));
        self.window = Some(Window { id, key, alert, kind });
    }

    /// False: there is no window for it, or another sheet is open.
    pub fn show_result(&mut self, shown: Shown) -> bool {
        let Shown { key, report, part, rev, choose, chosen } = shown;
        let Some((mtm, window)) = free_window() else { return false };
        let host = self.host;
        let alert = NSAlert::new(mtm);
        alert.setMessageText(&NSString::from_str(&heading(host, report)));
        alert.setInformativeText(&NSString::from_str(&summary(host, report, part.is_some())));
        alert.addButtonWithTitle(&NSString::from_str(&strings::DONE.get(host)));
        let delimiters = choose.then(|| {
            // Esc closes the window: the only button of a sheet does it itself, one of two does not.
            let again = alert.addButtonWithTitle(&NSString::from_str(&strings::AGAIN.get(host)));
            again.setKeyEquivalent(ns_string!("r"));
            again.setKeyEquivalentModifierMask(NSEventModifierFlags::Command);
            let popup = popup(host, chosen, mtm);
            alert.setAccessoryView(Some(&popup));
            alert.layout();
            popup
        });
        let id = self.id();
        self.open(key, id, alert, &window, Kind::Result { part, rev, delimiters });
        true
    }

    /// `from`: the delimiter the text is read by.
    pub fn show_question(&mut self, key: Key, part: Option<Range16>, rev: u64, from: Option<Delimiter>) {
        let Some((mtm, window)) = free_window() else { return };
        let host = self.host;
        let alert = NSAlert::new(mtm);
        alert.setMessageText(&NSString::from_str(&strings::CONVERT_TITLE.get(host)));
        if part.is_some() {
            alert.setInformativeText(&NSString::from_str(&strings::SELECTED.get(host)));
        }
        alert.addButtonWithTitle(&NSString::from_str(&strings::CHANGE.get(host)));
        let cancel = alert.addButtonWithTitle(&NSString::from_str(&strings::CANCEL.get(host)));
        cancel.setKeyEquivalent(ns_string!("\u{1b}"));
        let titles: Vec<&strings::Text> = Delimiter::ALL.iter().map(|d| d.title()).collect();
        let index = |d: Delimiter| Delimiter::ALL.iter().position(|x| *x == d).unwrap_or(0);
        let none = from.is_none();
        let mut sources = titles.clone();
        if none {
            sources.insert(0, &strings::ONE_COLUMN);
        }
        let [from_label, to_label] = [&strings::FROM, &strings::TO].map(|t| t.get(host));
        let source = list(host, &sources, from.map_or(0, index), &from_label, mtm);
        // Another one than the text has.
        let other = if from == Some(Delimiter::Comma) { Delimiter::Semicolon } else { Delimiter::Comma };
        let target = list(host, &titles, index(other), &to_label, mtm);
        alert.setAccessoryView(Some(&form([(&from_label, &source), (&to_label, &target)], mtm)));
        alert.layout();
        // The keys work in the list of the new delimiter at once.
        alert.window().setInitialFirstResponder(Some(&target));
        // SAFETY: the lists live as long as the window.
        unsafe {
            source.setNextKeyView(Some(&target));
            target.setNextKeyView(Some(&source));
        }
        let id = self.id();
        self.open(key, id, alert, &window, Kind::Question { part, rev, none, from: source, to: target });
    }

    pub fn show_refusal(&mut self, key: Key, why: &str) {
        let Some((mtm, window)) = free_window() else { return };
        let host = self.host;
        let alert = NSAlert::new(mtm);
        alert.setMessageText(&NSString::from_str(&strings::NOT_CHANGED.get(host)));
        alert.setInformativeText(&NSString::from_str(why));
        alert.addButtonWithTitle(&NSString::from_str(&strings::DONE.get(host)));
        let id = self.id();
        self.open(key, id, alert, &window, Kind::Refusal);
    }

    fn window_answered(&mut self, id: u64, response: NSModalResponse) {
        let Some(w) = self.window.take_if(|w| w.id == id) else { return };
        let at = |popup: &NSPopUpButton, skip: isize| {
            usize::try_from(popup.indexOfSelectedItem() - skip).ok().and_then(|i| Delimiter::ALL.get(i).copied())
        };
        match &w.kind {
            Kind::Result { part, rev, delimiters: Some(popup) } if response == NSAlertSecondButtonReturn => {
                self.check_again(w.key, *part, *rev, at(popup, 1));
            }
            Kind::Question { part, rev, none, from, to } if response == NSAlertFirstButtonReturn => {
                if let Some(to) = at(to, 0) {
                    self.convert(w.key, *part, *rev, at(from, isize::from(*none)), to);
                }
            }
            _ => {}
        }
    }

    // ---- Tests ---------------------------------------------------------------------------------------------

    /// Texts of the open window.
    pub fn result_texts(&self) -> Vec<String> {
        let Some(w) = &self.window else { return vec![] };
        let mut texts = vec![w.alert.messageText().to_string(), w.alert.informativeText().to_string()];
        let lists = match &w.kind {
            Kind::Result { delimiters, .. } => delimiters.iter().collect(),
            Kind::Question { from, to, .. } => vec![from, to],
            Kind::Refusal => vec![],
        };
        texts.extend(lists.into_iter().filter_map(|p| p.titleOfSelectedItem()).map(|t| t.to_string()));
        texts.extend(w.alert.buttons().iter().map(|b| b.title().to_string()));
        texts
    }

    /// `delimiter`: the number in the list to check again with; `None`: the first button.
    pub fn press_result(&mut self, delimiter: Option<isize>) {
        let Some(w) = &self.window else { return };
        if let (Some(n), Kind::Result { delimiters: Some(popup), .. }) = (delimiter, &w.kind) {
            popup.selectItemAtIndex(n);
        }
        press(&w.alert, usize::from(delimiter.is_some()));
    }

    /// The numbers in the two lists of the question.
    pub fn press_question(&mut self, from: isize, to: isize) {
        let Some(Window { kind: Kind::Question { from: a, to: b, .. }, alert, .. }) = &self.window else { return };
        a.selectItemAtIndex(from);
        b.selectItemAtIndex(to);
        press(alert, 0);
    }
}

/// The window of the document, if a sheet can be put on it.
fn free_window() -> Option<(MainThreadMarker, Retained<NSWindow>)> {
    let mtm = MainThreadMarker::new()?;
    Some((mtm, document_window(mtm).filter(|w| w.attachedSheet().is_none())?))
}

fn press(alert: &NSAlert, button: usize) {
    if let Some(b) = alert.buttons().iter().nth(button) {
        // SAFETY: called on the main thread.
        unsafe { b.performClick(None) };
    }
}

/// VoiceOver reads the text.
pub fn announce(text: &str) {
    let Some(mtm) = MainThreadMarker::new() else { return };
    let app = NSApplication::sharedApplication(mtm);
    // SAFETY: constants of AppKit, a string and a number.
    unsafe {
        let info = NSDictionary::from_retained_objects(
            &[NSAccessibilityAnnouncementKey, NSAccessibilityPriorityKey],
            &[
                Retained::<AnyObject>::from(NSString::from_str(text)),
                Retained::<AnyObject>::from(NSNumber::new_isize(NSAccessibilityPriorityLevel::High.0)),
            ],
        );
        NSAccessibilityPostNotificationWithUserInfo(
            &app,
            NSAccessibilityAnnouncementRequestedNotification,
            Some(&info),
        );
    }
}

/// The title of the first item of the list in the toolbar: the delimiter that was found.
pub fn auto_title(host: Host, found: Option<Option<Delimiter>>) -> String {
    match found {
        Some(d) => strings::AUTO_IS.with(host, &[&title(d).get(host)]),
        None => strings::AUTO.with(host, &[]),
    }
}
