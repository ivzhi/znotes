#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/// A line with more characters than this is long: it is laid out in pieces and gets no syntax colors.
static const NSInteger ZSoftLongLine = 10000;
/// Usual and largest length of a piece of a long line.
static const NSInteger ZSoftPiece = 2000;
static const NSInteger ZSoftMaxPiece = 4000;

/// Text storage that keeps TextKit fast when a line is very long.
///
/// TextKit lays out a paragraph as a whole, so a 50 MB file made of one line used to freeze the window. `string` has
/// exactly the characters of the text, but inside long lines it reports paragraph boundaries every couple of thousand
/// characters. The boundaries live in a table next to the text: the clipboard, search, undo and files never see them.
/// A paragraph ends at LF, CR or CRLF (as in `LineIndex`); U+2028, U+2029 and U+0085 do not end it.
///
/// It is Objective-C because `string` of a Swift subclass would copy the text into a Swift `String` on every call.
@interface ZSoftTextStorage : NSTextStorage

/// The live text (an NSString) without the boundaries: its lines are the real ones. For reading only; edit through the
/// storage. Typed `id` because Swift turns an `NSString *` property into a `String`, copying the text on every call.
@property (readonly) id rawText;

/// What the current edit did to the characters. `editedRange` may be larger: it also covers moved boundaries.
@property (readonly) NSRange editedCharacterRange;

/// Called before every change of the characters, while `rawText` still has the old ones: the range and the length of the
/// replacement.
@property (nonatomic, copy, nullable) void (^willReplaceCharacters)(NSRange range, NSInteger length);

/// Boundaries inside long lines, ascending (tests).
@property (readonly) NSArray<NSNumber *> *boundaries;

@end

/// NSTextView implements this method of NSTextCheckingClient, but its header does not say so. Declared here to be
/// overridden in Swift.
@interface NSTextView (ZTextCheckingClient)
- (nullable NSAttributedString *)annotatedSubstringForProposedRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange;
@end

NS_ASSUME_NONNULL_END
