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

/// The result on the screen. It goes away with this value.
pub struct Window {
    pub id: u64,
    pub key: Key,
    /// What was checked, and the revision of the text.
    pub part: Option<Range16>,
    pub rev: u64,
    alert: Retained<NSAlert>,
    /// Another delimiter to check with. Not in a CSV file that was checked whole: there it is in the toolbar.
    delimiters: Option<Retained<NSPopUpButton>>,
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

pub struct Shown<'a> {
    pub key: Key,
    pub report: &'a Summary,
    pub part: Option<Range16>,
    pub rev: u64,
    pub choose: bool,
    pub chosen: Option<Delimiter>,
}

impl App {
    /// False: there is no window for it, or another sheet is open.
    pub fn show_result(&mut self, shown: Shown) -> bool {
        let Shown { key, report, part, rev, choose, chosen } = shown;
        let Some(mtm) = MainThreadMarker::new() else { return false };
        let Some(window) = document_window(mtm).filter(|w| w.attachedSheet().is_none()) else { return false };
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
        let done = RcBlock::new(move |response: NSModalResponse| {
            // The block is called by AppKit: a panic must not get there.
            let _ = catch_unwind(AssertUnwindSafe(|| {
                let again = response == NSAlertSecondButtonReturn;
                later(host, move |a| a.result_answered(id, again));
            }));
        });
        alert.beginSheetModalForWindow_completionHandler(&window, Some(&done));
        self.window = Some(Window { id, key, part, rev, alert, delimiters });
        true
    }

    fn result_answered(&mut self, id: u64, again: bool) {
        let Some(w) = self.window.take_if(|w| w.id == id) else { return };
        if let Some(popup) = w.delimiters.as_ref().filter(|_| again) {
            let chosen = usize::try_from(popup.indexOfSelectedItem() - 1).ok().and_then(|i| Delimiter::ALL.get(i));
            self.check_again(w.key, w.part, w.rev, chosen.copied());
        }
    }

    // ---- Tests ---------------------------------------------------------------------------------------------

    /// Texts of the open window.
    pub fn result_texts(&self) -> Vec<String> {
        let Some(w) = &self.window else { return vec![] };
        let mut texts = vec![w.alert.messageText().to_string(), w.alert.informativeText().to_string()];
        texts.extend(w.delimiters.iter().filter_map(|p| p.titleOfSelectedItem()).map(|t| t.to_string()));
        texts.extend(w.alert.buttons().iter().map(|b| b.title().to_string()));
        texts
    }

    /// `delimiter`: the number in the list to check again with; `None`: "Done".
    pub fn press_result(&mut self, delimiter: Option<isize>) {
        let Some(w) = &self.window else { return };
        if let (Some(n), Some(popup)) = (delimiter, &w.delimiters) {
            popup.selectItemAtIndex(n);
        }
        if let Some(b) = w.alert.buttons().iter().nth(usize::from(delimiter.is_some())) {
            // SAFETY: called on the main thread.
            unsafe { b.performClick(None) };
        }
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
