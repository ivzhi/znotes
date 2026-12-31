// The text storage of the editor of znotes, built into the plugin. `build.rs` gives its classes names of this version of the
// plugin: they are neither those of the app nor those of another version that is still in memory.
#import "CSoftText.m"

// Functions and not a search by name: they are always those of this very library.
NSTextStorage *znotes_csv_soft_storage(void) NS_RETURNS_RETAINED { return [ZSoftTextStorage new]; }
NSTextContentStorage *znotes_csv_soft_content(void) NS_RETURNS_RETAINED { return [ZSoftContentStorage new]; }

// Not by the class: the storage may be of another copy of this library, when the same version was installed once more.
BOOL znotes_csv_soft_is_divided(NSTextStorage *storage) {
    return [storage respondsToSelector:@selector(boundaries)] && ((ZSoftTextStorage *)storage).boundaries.count > 0;
}
