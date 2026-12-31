//! The text storage of the editor of znotes for the text views of the table: TextKit gets a very long line, and a very long
//! character, in pieces. The text stays the same. The code is `Sources/CSoftText`, see `soft.m` and `build.rs`.

use objc2::rc::Retained;
use objc2_app_kit::{NSTextContentStorage, NSTextStorage, NSTextStorageObserving};

extern "C-unwind" {
    fn znotes_csv_soft_storage() -> *mut NSTextStorage;
    fn znotes_csv_soft_content() -> *mut NSTextContentStorage;
    fn znotes_csv_soft_is_divided(storage: &NSTextStorage) -> objc2::runtime::Bool;
}

/// Empty.
pub fn storage() -> Retained<NSTextStorage> {
    // SAFETY: a new object, which is ours to release.
    unsafe { Retained::from_raw(znotes_csv_soft_storage()) }.expect("a new object")
}

/// For a text that is changed: with another one the caret would jump over the pieces next to the edit.
pub fn content() -> Retained<NSTextContentStorage> {
    // SAFETY: as above.
    let content = unsafe { Retained::from_raw(znotes_csv_soft_content()) }.expect("a new object");
    content.setTextStorage(Some(&storage()));
    content
}

/// Some line of it is in pieces. AppKit measures such a text past the storage, which may take long: do not measure it.
pub fn is_divided(storage: &NSTextStorage) -> bool {
    // SAFETY: the storage is only read.
    unsafe { znotes_csv_soft_is_divided(storage) }.as_bool()
}
