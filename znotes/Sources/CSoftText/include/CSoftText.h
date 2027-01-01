#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/// A line with more characters than this is long: it is laid out in pieces. Lines in pieces get no decorations and no
/// syntax colors of their paragraphs (`dividesLine:`).
static const NSInteger ZSoftLongLine = 10000;
/// Usual and largest length of a piece of a long line.
static const NSInteger ZSoftPiece = 2000;
static const NSInteger ZSoftMaxPiece = 4000;

/// Text storage that keeps TextKit fast when a line is very long.
///
/// TextKit lays out a paragraph as a whole, so a 50 MB file made of one line used to freeze the window. `string` has
/// exactly the characters of the text, but inside long lines it reports paragraph boundaries every couple of thousand
/// characters. A composed character of more than about 750 characters (or a row of flags) gets boundaries inside, in a
/// line of any length; one of 500 to 750 may stay whole in a line that is not long. So do rows of dozens of marks without
/// letters of their own or of line separators, and a row of 1000 letters with marks and no spaces next to such a mark. The
/// boundaries live in a table next to the text: the clipboard, search, undo and files never see them.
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

/// Whether the line with this range (without its break) has boundaries inside: always when it is long.
- (BOOL)dividesLine:(NSRange)line;

/// Those of them strictly inside of `range`, ascending; none when only the length of the line needs them.
- (NSArray<NSNumber *> *)boundariesInside:(NSRange)range;

/// Boundaries inside lines, ascending (tests).
@property (readonly) NSArray<NSNumber *> *boundaries;

@end

/// Tells TextKit exactly which characters an edit replaced. The edited range of `ZSoftTextStorage` also covers the moved
/// boundaries of a very long line, and TextKit puts the caret at the end of the edited range: thousands of characters away.
@interface ZSoftContentStorage : NSTextContentStorage
@end

/// NSTextView implements this method of NSTextCheckingClient, but its header does not say so. Declared here to be
/// overridden in Swift.
@interface NSTextView (ZTextCheckingClient)
- (nullable NSAttributedString *)annotatedSubstringForProposedRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange;
@end

NS_ASSUME_NONNULL_END
