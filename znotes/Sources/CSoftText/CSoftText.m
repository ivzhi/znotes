#import "CSoftText.h"

/// How far back from its usual place a boundary may move so that it does not cut a word.
enum { kSnapBack = 200 };
/// A chain: this many characters before a place and the one at it are a single composed character, or a row of flags.
/// Paragraphs have boundaries inside chains, too. Where many of this many characters are detached marks (`look`), they have
/// them between the characters.
enum { kChain = 500 };
/// Distance of boundaries in a chain (flags of 4 units and letters with a virama stay whole), and of the places of a short
/// line where one is looked for.
enum { kChainPiece = 124, kProbe = 250 };
static const NSUInteger kLong = ZSoftLongLine, kPiece = ZSoftPiece, kMaxPiece = ZSoftMaxPiece;

#pragma mark - Characters

static BOOL isSpace(unichar c) {
    if (c < 0x80) return c == ' ' || (c >= '\t' && c <= '\r');
    return CFCharacterSetIsCharacterMember(CFCharacterSetGetPredefined(kCFCharacterSetWhitespaceAndNewline), c);
}

static BOOL isPunctuation(unichar c) {
    if (c < 0x80) return ispunct(c) != 0;
    return CFCharacterSetIsCharacterMember(CFCharacterSetGetPredefined(kCFCharacterSetPunctuation), c);
}

static BOOL isWordCharacter(unichar c) { return c == '_' || !(c < 0x21 || isSpace(c) || isPunctuation(c)); }

/// How good the place between `before` and `after` is for a boundary: 2 after a space or punctuation, 1 after
/// punctuation that may be a part of a word ("don't", "3.14", "snake_case"), 0 elsewhere.
static int breakQuality(unichar previous, unichar before, unichar after) {
    if (isSpace(before)) return 2;
    if (!isPunctuation(before)) return 0;
    if (before == '_') return 1;
    BOOL joins = before == '\'' || before == '.' || before == ',' || before == ':' || before == ';' || before == 0x2019;
    return joins && isWordCharacter(previous) && isWordCharacter(after) ? 1 : 2;
}

/// Whether `i` is between the CR and the LF of one line break.
static BOOL insideCRLF(NSString *s, NSUInteger i) {
    return i > 0 && i < s.length && [s characterAtIndex:i] == '\n' && [s characterAtIndex:i - 1] == '\r';
}

/// The last character of the first or last line break that ends in [a, b), or NSNotFound: a "\n", or a "\r" that
/// no "\n" follows.
static NSUInteger findNewline(NSString *s, NSUInteger a, NSUInteger b, BOOL backwards) {
    enum { size = 4096 };
    unichar buffer[size];
    while (a < b) {
        NSUInteger n = MIN((NSUInteger)size, b - a), start = backwards ? b - n : a;
        [s getCharacters:buffer range:NSMakeRange(start, n)];
        if (backwards) {
            for (NSUInteger k = n; k > 0; k--) {
                unichar c = buffer[k - 1];
                if (c > '\r') continue; // one comparison for nearly every character: this loop is hot
                if (c == '\n' || (c == '\r' && !insideCRLF(s, start + k))) return start + k - 1;
            }
            b = start;
        } else {
            for (NSUInteger k = 0; k < n; k++) {
                unichar c = buffer[k];
                if (c > '\r') continue; // one comparison for nearly every character: this loop is hot
                if (c == '\n' || (c == '\r' && !insideCRLF(s, start + k + 1))) return start + k;
            }
            a += n;
        }
    }
    return NSNotFound;
}

/// What a character means to the marks after it.
enum {
    kBase,   // a mark joins it
    kMark,
    kBreak,  // space, punctuation, digit: a mark after it is detached
    kJoiner, // ZWNJ and other invisible characters: the same, but the row of letters goes on
    kLine,   // separates lines and does not end a paragraph
    kNothing // changes nothing: marks that cost the system no time, parts of emoji
};

/// Marks of Latin, Greek, Cyrillic, Hebrew, Arabic, Syriac, N'Ko, Thai and mathematics are laid out fast wherever they are.
static BOOL isSimpleMark(UTF32Char c) { return c < 0x816 || (c >= 0xE00 && c < 0xE80) || (c >= 0x20D0 && c < 0x20DE); }

static int kindOfLongCharacter(UTF32Char c) {
    if ((c >= 0x1F3FB && c <= 0x1F3FF) || c >= 0xE0000) return kNothing; // skin tones, tags, variation selectors
    if (CFCharacterSetIsLongCharacterMember(CFCharacterSetGetPredefined(kCFCharacterSetNonBase), c)) return kMark;
    return CFCharacterSetIsLongCharacterMember(CFCharacterSetGetPredefined(kCFCharacterSetControl), c) ? kJoiner : kBase;
}

/// Kinds of the characters up to U+FFFF.
static const uint8_t *kinds(void) {
    static uint8_t *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = calloc(0x10000, 1);
        if (!table) abort();
        CFCharacterSetRef marks = CFCharacterSetGetPredefined(kCFCharacterSetNonBase);
        CFCharacterSetRef letters = CFCharacterSetGetPredefined(kCFCharacterSetLetter);
        CFCharacterSetRef controls = CFCharacterSetGetPredefined(kCFCharacterSetControl);
        for (UTF32Char c = 0; c < 0x10000; c++) {
            if (c == 0x0C || c == 0x85 || c == 0x2028 || c == 0x2029) table[c] = kLine;
            else if (c >= 0xD800 && c < 0xE000) table[c] = kBase;
            else if (c == 0x34F) table[c] = kJoiner; // invisible, though it is called a mark
            else if ((c >= 0xFE00 && c <= 0xFE0F) || c == 0x20E3) table[c] = kNothing;
            else if (CFCharacterSetIsCharacterMember(marks, (UniChar)c)) table[c] = isSimpleMark(c) ? kNothing : kMark;
            else if (CFCharacterSetIsCharacterMember(letters, (UniChar)c) || c == 0x25CC) table[c] = kBase; // U+25CC: for a mark alone
            else table[c] = c >= 0xAD && CFCharacterSetIsCharacterMember(controls, (UniChar)c) ? kJoiner : kBreak;
        }
    });
    return table;
}

/// Scripts of India have blocks of 128 characters, and their marks do not join letters of another block.
static BOOL isIndic(unichar c) { return c >= 0x900 && c < 0xE00; }

/// The mark that joins two letters; in real texts a ZWNJ or ZWJ is often after it, and that is laid out fast.
static BOOL isVirama(unichar c) { return isIndic(c) && ((c & 0x7F) == 0x4D || c == 0xDCA); }

typedef struct {
    /// Among the kChain characters before the place, in its line, are many detached marks or separate lines.
    BOOL isCrowded;
    /// Around the place, in the same line, is a detached mark, or a ZWNJ, ZWJ or variation selector after another mark
    /// than a virama: the layout of a long row of letters next to it is slow.
    BOOL slowsRow;
} Look;

/// Looks at `n` characters, `before` of which are before the place; `startsLine`: a line starts with them. A mark is
/// detached when it has no letter to join: the system shows it with a dotted circle and lays out the whole paragraph again.
static Look look(const unichar *c, NSUInteger n, NSUInteger before, BOOL startsLine) {
    enum { most = 4, line = 4, joined = 4, afterLineBreak = 16 }; // marks that a letter has in real texts; weights
    Look result = {NO, NO};
    BOOL isSimple = YES;
    for (NSUInteger i = 0; i < n; i++) isSimple &= (c[i] < 0x816) & (c[i] != 0x0C) & (c[i] != 0x85);
    if (isSimple) return result; // most texts
    const uint8_t *table = kinds();
    NSUInteger weight = 0, marks = 0; // marks in a row
    BOOL isLoose = startsLine, isAfterLine = NO, isAfterJoiner = NO;
    unichar base = 0, mark = 0; // the last ones; 0: not known yet
    for (NSUInteger i = 0; i < n; i++) {
        unichar u = c[i];
        if (u == '\n' || u == '\r') {
            if (i >= before) break;
            weight = 0;
            result.slowsRow = NO;
        }
        NSUInteger at = i;
        int kind = table[u];
        if (CFStringIsSurrogateHighCharacter(u) && i + 1 < n && CFStringIsSurrogateLowCharacter(c[i + 1])) {
            kind = kindOfLongCharacter(CFStringGetLongCharacterForSurrogatePair(u, c[++i]));
        }
        BOOL isSelector = u >= 0xFE00 && u <= 0xFE0F;
        if (isSelector && marks) kind = kJoiner; // after a mark it has nothing to select
        NSUInteger adds = 0;
        switch (kind) {
            case kNothing: continue;
            case kMark:
                if (isAfterLine) adds = afterLineBreak;
                else if (isLoose || marks >= most || (isIndic(u) && base && base != 0x25CC && u >> 7 != base >> 7)) adds = 1;
                if (adds) result.slowsRow = YES;
                isAfterLine = isAfterJoiner = NO;
                marks++;
                mark = u;
                break;
            case kJoiner:
                // U+200B divides words where no spaces are written, and a word of Burmese often ends in two or three marks.
                if (marks > (u == 0x200B ? most : 1) && !isLoose) adds = MIN(marks, (NSUInteger)most);
                else if (isAfterJoiner && (u == 0xAD || u == 0x34F)) adds = joined; // these two are slow after another one
                if (marks && !isVirama(mark) && (u == 0x200C || u == 0x200D || isSelector)) result.slowsRow = YES;
                marks = 0;
                isLoose = isAfterJoiner = YES;
                break;
            default:
                if (kind == kLine) adds = line;
                marks = 0;
                isLoose = kind != kBase;
                isAfterJoiner = NO;
                isAfterLine = kind == kLine;
                base = u;
        }
        if (at < before) weight += adds;
    }
    result.isCrowded = weight * 8 >= kChain;
    return result;
}

/// Whether these are letters with many marks and nothing between them where the system could divide the layout.
static BOOL isUnbroken(const unichar *c, NSUInteger n) {
    const uint8_t *table = kinds();
    NSUInteger marks = 0;
    for (NSUInteger i = 0; i < n; i++) {
        int kind = table[c[i]];
        if ((c[i] < 0x300 && c[i] != 0xAD) || kind == kBreak || kind == kLine) return NO;
        marks += kind == kMark || kind == kJoiner;
    }
    return marks * 8 >= n;
}

#pragma mark - Boundary list

typedef struct { NSUInteger *items; NSUInteger count, capacity; } Offsets;

static void reserve(Offsets *o, NSUInteger capacity) {
    if (capacity <= o->capacity) return;
    o->capacity = capacity + capacity / 2 + 16;
    o->items = reallocf(o->items, o->capacity * sizeof(NSUInteger));
    if (!o->items) abort();
}

/// Appends keeping the order strictly ascending.
static void append(Offsets *o, NSUInteger value) {
    if (o->count && o->items[o->count - 1] >= value) return;
    reserve(o, o->count + 1);
    o->items[o->count++] = value;
}

/// Index of the first item greater than `value`.
static NSUInteger firstAfter(const Offsets *o, NSUInteger value) {
    NSUInteger lo = 0, hi = o->count;
    while (lo < hi) {
        NSUInteger mid = (lo + hi) / 2;
        if (o->items[mid] <= value) lo = mid + 1; else hi = mid;
    }
    return lo;
}

static void replaceItems(Offsets *o, NSUInteger from, NSUInteger to, const Offsets *with) {
    NSUInteger count = o->count - (to - from) + with->count;
    reserve(o, count);
    if (o->count > to) memmove(o->items + from + with->count, o->items + to, (o->count - to) * sizeof(NSUInteger));
    if (with->count) memcpy(o->items + from, with->items, with->count * sizeof(NSUInteger));
    o->count = count;
}

#pragma mark - String

/// The storage's characters plus paragraph boundaries inside long lines.
@interface ZSoftString : NSString {
@public
    NSTextStorage *text;
    Offsets soft;
}
- (BOOL)needsBoundaryAt:(NSUInteger)p;
@end

@implementation ZSoftString

- (void)dealloc { free(soft.items); }

/// The live characters. (`mutableString` would do, but it is a slower proxy.)
#define raw (text.string)

- (NSUInteger)length { return raw.length; }
- (unichar)characterAtIndex:(NSUInteger)i { return [raw characterAtIndex:i]; }
- (void)getCharacters:(unichar *)buffer range:(NSRange)r { [raw getCharacters:buffer range:r]; }
- (NSString *)substringWithRange:(NSRange)r { return [raw substringWithRange:r]; }
/// Looks only inside the piece at `i`: a chain may go through many of them.
- (NSRange)rangeOfComposedCharacterSequenceAtIndex:(NSUInteger)i {
    if (!soft.count || i >= raw.length) return [raw rangeOfComposedCharacterSequenceAtIndex:i];
    NSUInteger k = firstAfter(&soft, i), from = k ? soft.items[k - 1] : 0, to = k < soft.count ? soft.items[k] : raw.length;
    // Without boundaries nearby these are short lines, and there is no long chain in them.
    if (i - from > kMaxPiece) from = i - kMaxPiece;
    if (to - i > kMaxPiece) to = i + kMaxPiece;
    NSRange r = [[raw substringWithRange:NSMakeRange(from, to - from)] rangeOfComposedCharacterSequenceAtIndex:i - from];
    r.location += from;
    return r;
}
- (NSRange)rangeOfString:(NSString *)s options:(NSStringCompareOptions)o range:(NSRange)r locale:(NSLocale *)l {
    return [raw rangeOfString:s options:o range:r locale:l];
}
- (NSRange)rangeOfCharacterFromSet:(NSCharacterSet *)set options:(NSStringCompareOptions)o range:(NSRange)r {
    return [raw rangeOfCharacterFromSet:set options:o range:r];
}
- (id)copyWithZone:(NSZone *)zone { return [raw copyWithZone:zone]; }
- (id)mutableCopyWithZone:(NSZone *)zone { return [raw mutableCopyWithZone:zone]; }

- (void)getParagraphStart:(NSUInteger *)start end:(NSUInteger *)end contentsEnd:(NSUInteger *)contentsEnd forRange:(NSRange)r {
    NSUInteger length = raw.length;
    if (NSMaxRange(r) > length) {
        [NSException raise:NSRangeException format:@"%@ out of bounds; string length %lu", NSStringFromRange(r), length];
    }
    if (start) {
        NSUInteger i = firstAfter(&soft, r.location), from = i ? soft.items[i - 1] : 0;
        NSUInteger newline = findNewline(raw, from, r.location, YES);
        *start = newline == NSNotFound ? from : newline + 1;
    }
    if (end || contentsEnd) {
        NSUInteger last = r.length ? NSMaxRange(r) - 1 : r.location;
        NSUInteger i = firstAfter(&soft, last), to = i < soft.count ? soft.items[i] : length;
        NSUInteger newline = findNewline(raw, last, to, NO);
        if (contentsEnd) {
            // The contents stop before the whole break, also before both halves of a CRLF.
            *contentsEnd = newline == NSNotFound ? to : insideCRLF(raw, newline) ? newline - 1 : newline;
        }
        if (end) *end = newline == NSNotFound ? to : newline + 1;
    }
}

- (void)getLineStart:(NSUInteger *)start end:(NSUInteger *)end contentsEnd:(NSUInteger *)contentsEnd forRange:(NSRange)r {
    [self getParagraphStart:start end:end contentsEnd:contentsEnd forRange:r];
}

- (NSRange)paragraphRangeForRange:(NSRange)r {
    NSUInteger start = 0, end = 0;
    [self getParagraphStart:&start end:&end contentsEnd:NULL forRange:r];
    return NSMakeRange(start, end - start);
}

- (NSRange)lineRangeForRange:(NSRange)r { return [self paragraphRangeForRange:r]; }

/// Goes piece by piece whatever the range, so every caller sees the same paragraphs. The inherited method would look
/// for the ends of the real ones, i.e. through the whole file. The enclosing range of a word stays inside its paragraph.
- (void)enumerateSubstringsInRange:(NSRange)range options:(NSStringEnumerationOptions)options
                        usingBlock:(void (NS_NOESCAPE ^)(NSString *, NSRange, NSRange, BOOL *))block {
    NSStringEnumerationOptions unit = options & 0xFF;
    BOOL paragraphs = unit == NSStringEnumerationByParagraphs || unit == NSStringEnumerationByLines;
    BOOL reverse = (options & NSStringEnumerationReverse) != 0;
    BOOL wantsText = !(options & NSStringEnumerationSubstringNotRequired);
    NSUInteger from = range.location, to = NSMaxRange(range);
    __block BOOL stop = NO;
    while (from < to && !stop) {
        @autoreleasepool {
            NSUInteger start = 0, end = 0, contentsEnd = 0;
            [self getParagraphStart:&start end:&end contentsEnd:&contentsEnd forRange:NSMakeRange(reverse ? to - 1 : from, 0)];
            NSUInteger a = MAX(start, from), b = MIN(end, to);
            if (paragraphs) {
                NSRange content = NSMakeRange(a, MAX(a, MIN(contentsEnd, to)) - a);
                block(wantsText ? [raw substringWithRange:content] : nil, content, NSMakeRange(a, b - a), &stop);
            } else {
                NSString *piece = [raw substringWithRange:NSMakeRange(start, end - start)];
                [piece enumerateSubstringsInRange:NSMakeRange(a - start, b - a) options:options
                                       usingBlock:^(NSString *s, NSRange r, NSRange enclosing, BOOL *stopPiece) {
                    r.location += start;
                    enclosing.location += start;
                    block(s, r, enclosing, &stop);
                    *stopPiece = stop;
                }];
            }
            if (reverse) to = a; else from = b;
        }
    }
}

#pragma mark Boundaries

static BOOL isFlagHalf(unichar high, unichar low) { return high == 0xD83C && low >= 0xDDE6 && low <= 0xDDFF; }

/// Whether `i` is inside a surrogate pair or a CRLF: no boundary can be there.
- (BOOL)tearsAt:(NSUInteger)i {
    if (i == 0 || i >= raw.length) return NO;
    if (insideCRLF(raw, i)) return YES;
    return CFStringIsSurrogateLowCharacter([raw characterAtIndex:i]) && CFStringIsSurrogateHighCharacter([raw characterAtIndex:i - 1]);
}

- (Look)lookAt:(NSUInteger)p {
    unichar c[kChain + kProbe];
    NSUInteger from = p > kChain ? p - kChain : 0, n = MIN(p + kProbe, raw.length) - from;
    [raw getCharacters:c range:NSMakeRange(from, n)];
    unichar previous = from ? [raw characterAtIndex:from - 1] : '\n';
    return look(c, n, p - from, previous == '\n' || previous == '\r');
}

/// Whether a paragraph needs a boundary at `p` or near it: in a chain, among detached marks (`isCrowded`), and in a long row
/// of letters without spaces next to what slows its layout (`slowsRow`): one detached mark is enough.
- (BOOL)needsBoundaryAt:(NSUInteger)p {
    if (p == 0 || p >= raw.length) return NO;
    Look found = [self lookAt:p];
    if (found.isCrowded || [self isChainAt:p]) return YES;
    if (!found.slowsRow) return NO;
    unichar c[2 * kChain];
    for (int after = 0; after < 2; after++) {
        if (after ? raw.length - p < 2 * kChain : p < 2 * kChain) continue;
        [raw getCharacters:c range:NSMakeRange(after ? p : p - 2 * kChain, 2 * kChain)];
        if (isUnbroken(c, 2 * kChain)) return YES;
    }
    return NO;
}

/// Whether there is a chain before `p` that goes on at `p`.
- (BOOL)isChainAt:(NSUInteger)p {
    if (p < kChain || p >= raw.length) return NO;
    // Two characters before U+0300 are never one, except a CRLF. One may be: the system joins any letter to a virama.
    if ([raw characterAtIndex:p] < 0x300 && [raw characterAtIndex:p - 1] < 0x300) return NO;
    // Twice the length: how the first characters of `c` combine may depend on what is before them. If that is so for
    // kChain of them, they are a chain themselves, and it is found at one of the places before `p`.
    unichar c[2 * kChain + 2]; // with the second half of a pair at `p`
    NSUInteger from = p > 2 * kChain ? p - 2 * kChain : 0, at = p - from, n = MIN(at + 2, raw.length - from);
    [raw getCharacters:c range:NSMakeRange(from, n)];
    // The system takes flags two by two, so a row of them is many characters, but it looks for the start of the row.
    NSUInteger row = CFStringIsSurrogateLowCharacter(c[at]) ? at - 1 : at;
    if (row + 1 < n && isFlagHalf(c[row], c[row + 1])) {
        while (row >= 2 && row + kChain > at && isFlagHalf(c[row - 2], c[row - 1])) row -= 2;
        if (row + kChain <= at) return YES;
    }
    NSString *near = [[NSString alloc] initWithCharactersNoCopy:c length:n freeWhenDone:NO];
    return [near rangeOfComposedCharacterSequenceAtIndex:at].location + kChain <= at;
}

/// Start of the composed character at `i`, or a place inside it when it starts more than a piece before `i`.
- (NSUInteger)startOfCharacterAt:(NSUInteger)i {
    NSUInteger from = i > kPiece ? i - kPiece : 0;
    NSString *near = [raw substringWithRange:NSMakeRange(from, MIN(i + 2, raw.length) - from)];
    return from + [near rangeOfComposedCharacterSequenceAtIndex:i - from].location;
}

/// Whether a boundary at `i` is between characters or divides a chain.
- (BOOL)mayStayAt:(NSUInteger)i {
    if (i == 0 || i >= raw.length) return YES;
    if ([self tearsAt:i]) return NO;
    return [self startOfCharacterAt:i] == i || [self isChainAt:i];
}

/// Where a boundary goes when it is due at `p`, not inside a long character: after the nearest space or punctuation not more
/// than 200 characters back, otherwise between characters. Always greater than `floor`.
- (NSUInteger)placeNear:(NSUInteger)p after:(NSUInteger)floor {
    NSUInteger lowest = MAX(floor + 1, p > kSnapBack ? p - kSnapBack : 1);
    NSUInteger from = lowest > 1 ? lowest - 2 : 0;
    unichar c[kSnapBack + 3];
    [raw getCharacters:c range:NSMakeRange(from, p + 1 - from)];
    NSUInteger second = 0;
    for (NSUInteger q = p; q >= lowest; q--) {
        int quality = breakQuality(q > 1 ? c[q - 2 - from] : ' ', c[q - 1 - from], c[q - from]);
        if (quality == 0 || (quality == 1 && second)) continue;
        NSUInteger start = [self startOfCharacterAt:q];
        if (start < q) { // go on from the start of the character
            if (start < lowest) break;
            q = start + 1;
            continue;
        }
        if (quality == 2) return q;
        second = q;
    }
    if (second) return second;
    NSUInteger start = [self startOfCharacterAt:p], earlier;
    // Asked at an accent after joined emoji, the system stops at the last emoji, and asked there it goes on.
    while (start > floor && (earlier = [self startOfCharacterAt:start]) < start) start = earlier;
    if (start > floor) return start;
    return [self tearsAt:p] && p - 1 > floor ? p - 1 : p;
}

/// The first boundary that is needed between `x`, where a line or a piece starts, and `y`; `y` when none is.
- (NSUInteger)nextAfter:(NSUInteger)x before:(NSUInteger)y {
    BOOL isLong = y - x > kMaxPiece;
    for (NSUInteger p = x + kChainPiece; isLong ? p <= x + kPiece : p < y; p += kChainPiece) {
        if (![self needsBoundaryAt:p]) continue;
        if (![self isChainAt:p]) {
            NSUInteger place = [self placeNear:p after:x];
            if ([self mayStayAt:place]) return place;
            continue; // inside a character that is not that long
        }
        if ([self tearsAt:p]) p--;
        // Flags stay whole: they are pairs of pairs from the start of the row or of the piece.
        NSUInteger row = p;
        while (row >= x + 2 && isFlagHalf([raw characterAtIndex:row - 2], [raw characterAtIndex:row - 1])) row -= 2;
        return (p - row) % 4 ? p - 2 : p;
    }
    return isLong ? [self placeNear:x + kPiece after:x] : y;
}

/// Boundaries for the piece [start, end) of a line. Places from `kept` stay, too long gaps and chains are divided.
- (void)divideFrom:(NSUInteger)start to:(NSUInteger)end keeping:(const Offsets *)kept into:(Offsets *)out {
    NSUInteger i = firstAfter(kept, start), x = start;
    while (x < end) {
        BOOL isKept = i < kept->count && kept->items[i] < end;
        NSUInteger y = isKept ? kept->items[i] : end;
        if (isKept) {
            NSUInteger next = i + 1 < kept->count && kept->items[i + 1] < end ? kept->items[i + 1] : end;
            i++;
            // Both neighbors became small: join them, unless a chain would have to be divided again.
            if (next - x <= kPiece && [self nextAfter:x before:next] == next) continue;
        }
        for (;;) {
            NSUInteger next = [self nextAfter:x before:y];
            if (next >= y) break;
            x = next;
            append(out, x);
        }
        if (isKept) append(out, y);
        x = y;
    }
}

/// Divides those of the short lines [from, to) that have a chain.
- (void)divideShortLinesFrom:(NSUInteger)from to:(NSUInteger)to keeping:(const Offsets *)kept into:(Offsets *)out {
    for (NSUInteger p = from + kProbe; p < to; p += kProbe) {
        if (![self needsBoundaryAt:p]) continue;
        NSUInteger before = findNewline(raw, from, p, YES), after = findNewline(raw, p, to, NO);
        NSUInteger end = after == NSNotFound ? to : after + 1;
        [self divideFrom:before == NSNotFound ? from : before + 1 to:end keeping:kept into:out];
        from = p = end;
    }
}

/// Brings the table up to date after `r` was replaced with `n` characters. Looks only at the text around the edit.
/// Returns the range whose division into paragraphs changed (length 0: nowhere, boundaries only shifted).
- (NSRange)didReplace:(NSRange)r withLength:(NSUInteger)n {
    NSInteger delta = (NSInteger)n - (NSInteger)r.length;
    NSUInteger length = raw.length, oldEnd = NSMaxRange(r), newEnd = r.location + n;

    // Boundaries near the edit: soft[near..<far]. An edit up to 200 characters before a boundary can change its place.
    NSUInteger near = r.location ? firstAfter(&soft, r.location - 1) : 0;
    NSUInteger far = firstAfter(&soft, oldEnd + kSnapBack);
    Offsets moved = {0}, kept = {0}, fresh = {0};
    BOOL changed = NO;
    // The part to examine: up to the ends of the line, or, when they are farther than a long line, two pieces away.
    // Two characters more: a line of exactly kLong characters has its line breaks right outside of that distance.
    NSUInteger reach = kLong + 2;
    NSUInteger limit = r.location > reach ? r.location - reach : 0;
    // Only these can be inside that part.
    for (NSUInteger i = MIN(firstAfter(&soft, limit), near > 16 ? near - 16 : 0); i < near; i++) append(&kept, soft.items[i]);
    for (NSUInteger i = near; i < far; i++) {
        NSUInteger b = soft.items[i];
        if (b > r.location && b < oldEnd) { changed = YES; continue; }
        b = b >= oldEnd && b > r.location ? b + delta : b;
        append(&moved, b);
        if (b > 0 && b < length && [self mayStayAt:b]
            && ([self isChainAt:b] || [self placeNear:b after:b > kSnapBack ? b - kSnapBack - 1 : 0] == b)) append(&kept, b);
    }
    // A flag or a combining character typed before a boundary can change how the following characters combine, and an edit
    // inside a chain ends it: the boundaries up to the last one that has to go.
    NSUInteger checked = far;
    for (NSUInteger i = far; i < soft.count; i++) {
        NSUInteger b = soft.items[i] + delta;
        if (![self mayStayAt:b]) checked = i + 1;
        else if (b > newEnd + 2 * kChain) break;
    }
    for (; far < checked; far++) {
        NSUInteger b = soft.items[far] + delta;
        append(&moved, b);
        if ([self mayStayAt:b]) append(&kept, b);
    }

    NSUInteger newline = findNewline(raw, limit, r.location, YES);
    NSUInteger start;
    BOOL startsLine = YES;
    if (newline != NSNotFound) start = newline + 1;
    else if (limit == 0) start = 0;
    else if (near >= 2 && soft.items[near - 2] > limit) { start = soft.items[near - 2]; startsLine = NO; }
    else {
        newline = findNewline(raw, 0, limit, YES);
        start = newline == NSNotFound ? 0 : newline + 1;
    }
    limit = length - newEnd > reach ? newEnd + reach : length;
    newline = findNewline(raw, newEnd, limit, NO);
    NSUInteger end;
    BOOL endsLine = YES;
    if (newline != NSNotFound) end = newline + 1;
    else if (limit == length) end = length;
    else if (far + 1 < soft.count && soft.items[far + 1] + delta < limit) { end = soft.items[far + 1] + delta; endsLine = NO; }
    else {
        newline = findNewline(raw, limit, length, NO);
        end = newline == NSNotFound ? length : newline + 1;
    }

    // Boundaries after that part are in the next lines, which did not change: they only move. Dropped here, they would
    // be missing with no word to TextKit, which joins wrong paragraphs at some later edit.
    while (end < length && moved.count && moved.items[moved.count - 1] > end) {
        moved.count--;
        far--;
    }

    NSUInteger first = firstAfter(&soft, start); // <= near: nothing before the edit moved
    if (first > near) first = near;
    NSUInteger last = far;
    while (last < soft.count && soft.items[last] + delta < end) {
        append(&kept, soft.items[last] + delta);
        append(&moved, soft.items[last] + delta);
        last++;
    }

    // Divide the long lines of that part. The last line break among the next kLong characters skips all short lines before it
    // at once, with one look for a chain every kProbe characters: looking at every line would slow down opening an
    // ordinary file.
    NSUInteger from = start;
    if (!startsLine) {
        newline = findNewline(raw, start, end, NO);
        from = newline == NSNotFound ? end : newline + 1;
        [self divideFrom:start to:from keeping:&kept into:&fresh];
    }
    while (from < end) {
        BOOL isLong = end - from > kLong;
        // The break after kLong characters ends one character later when it is a CRLF.
        NSUInteger shortest = from + kLong + 1;
        if (isLong && shortest < end && insideCRLF(raw, shortest)) shortest++;
        newline = findNewline(raw, from, isLong ? shortest : end, YES);
        if (newline != NSNotFound) {
            [self divideShortLinesFrom:from to:newline + 1 keeping:&kept into:&fresh];
            from = newline + 1;
            continue;
        }
        if (isLong) newline = findNewline(raw, from + kLong + 1, end, NO);
        NSUInteger to = newline == NSNotFound ? end : newline + 1;
        if (isLong || !endsLine) [self divideFrom:from to:to keeping:&kept into:&fresh];
        else [self divideShortLinesFrom:from to:to keeping:&kept into:&fresh];
        from = to;
    }

    // Where the division differs from the old one (soft[first..<near] followed by `moved`).
    NSUInteger before = near - first, oldCount = before + moved.count, head = 0, tail = 0;
#define OLD(k) ((k) < before ? soft.items[first + (k)] : moved.items[(k) - before])
    while (head < oldCount && head < fresh.count && OLD(head) == fresh.items[head]) head++;
    while (tail < oldCount - head && tail < fresh.count - head
           && OLD(oldCount - 1 - tail) == fresh.items[fresh.count - 1 - tail]) tail++;
    NSRange result = NSMakeRange(r.location, 0);
    if (changed || head + tail < oldCount || head + tail < fresh.count) {
        NSUInteger a = head ? fresh.items[head - 1] : start, b = tail ? fresh.items[fresh.count - tail] : end;
        // Pieces cut by the edit itself are inside, too.
        if (changed) { a = MIN(a, r.location); b = MAX(b, newEnd); }
        result = NSMakeRange(a, b - a);
    }
#undef OLD

    replaceItems(&soft, first, last, &fresh);
    if (delta) for (NSUInteger i = first + fresh.count; i < soft.count; i++) soft.items[i] += delta;
    free(moved.items);
    free(kept.items);
    free(fresh.items);
    return result;
}

@end

#undef raw

#pragma mark - Storage

@implementation ZSoftTextStorage {
    // Holds only the characters. The string of an NSMutableAttributedString is one block of memory, and every edit
    // would move half of a big file; a text storage keeps it in chunks. Its attributes are not used: asked for them,
    // it looks up fonts for the whole text at once.
    NSTextStorage *_characters;
    // Runs of equal attributes: where they start (the first at 0) and what they have. None when the text is empty.
    Offsets _starts;
    NSMutableArray<NSDictionary<NSAttributedStringKey, id> *> *_attributes;
    ZSoftString *_string;
    BOOL _fixing;
    BOOL _hasEditedCharacters;
    NSRange _editedCharacterRange;
    BOOL _endingEditing;
    /// The edit is processed, and TextKit is dropping the layout of what it replaced (see `endEditing`).
    BOOL _droppingLayout;
}

- (instancetype)init {
    if ((self = [super init])) {
        _characters = [NSTextStorage new];
        // Never ended: after an edit it would look for the ends of the paragraph, i.e. through a whole long line.
        [_characters beginEditing];
        _attributes = [NSMutableArray new];
        _string = [ZSoftString new];
        _string->text = _characters;
    }
    return self;
}

- (void)dealloc { free(_starts.items); }

- (NSString *)string { return _string; }
- (id)rawText { return _characters.string; }
- (NSUInteger)length { return _characters.length; }

- (NSArray<NSNumber *> *)boundaries {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:_string->soft.count];
    for (NSUInteger i = 0; i < _string->soft.count; i++) [out addObject:@(_string->soft.items[i])];
    return out;
}

- (NSArray<NSNumber *> *)boundariesInside:(NSRange)range {
    NSMutableArray *out = [NSMutableArray array];
    // A long line has boundaries in ordinary text, too: without a chain they are not asked for.
    NSUInteger p = range.location + kProbe;
    while (p < NSMaxRange(range) && ![_string needsBoundaryAt:p]) p += kProbe;
    if (p >= NSMaxRange(range)) return out;
    for (NSUInteger i = firstAfter(&_string->soft, range.location); i < _string->soft.count && _string->soft.items[i] < NSMaxRange(range); i++) [out addObject:@(_string->soft.items[i])];
    return out;
}

- (BOOL)dividesLine:(NSRange)line {
    NSUInteger i = firstAfter(&_string->soft, line.location);
    return i < _string->soft.count && _string->soft.items[i] <= NSMaxRange(line);
}

- (void)checkRange:(NSRange)r {
    if (r.location <= self.length && r.length <= self.length - r.location) return;
    [NSException raise:NSRangeException format:@"%@ out of bounds; text length %lu", NSStringFromRange(r), self.length];
}

#pragma mark Attribute runs

/// Index of the run that starts at `p`, dividing a run if there is none; the number of runs at the end of the text.
- (NSUInteger)runStartingAt:(NSUInteger)p {
    if (p >= self.length) return _starts.count;
    NSUInteger i = firstAfter(&_starts, p);
    if (_starts.items[i - 1] == p) return i - 1;
    Offsets start = {&p, 1, 1};
    replaceItems(&_starts, i, i, &start);
    [_attributes insertObject:_attributes[i - 1] atIndex:i];
    return i;
}

/// Joins runs [a, b] with the ones before them where the attributes are equal.
- (void)joinRunsFrom:(NSUInteger)a to:(NSUInteger)b {
    Offsets none = {0};
    for (NSUInteger i = MIN(b + 1, _starts.count); i-- > MAX(a, (NSUInteger)1);) {
        if (_attributes[i] != _attributes[i - 1] && ![_attributes[i] isEqual:_attributes[i - 1]]) continue;
        replaceItems(&_starts, i, i + 1, &none);
        [_attributes removeObjectAtIndex:i];
    }
}

- (void)changeAttributesIn:(NSRange)r
                        by:(NSDictionary<NSAttributedStringKey, id> *(NS_NOESCAPE ^)(NSDictionary<NSAttributedStringKey, id> *))change {
    [self checkRange:r];
    if (r.length == 0) return;
    NSUInteger a = [self runStartingAt:r.location], b = [self runStartingAt:NSMaxRange(r)];
    for (NSUInteger i = a; i < b; i++) _attributes[i] = change(_attributes[i]);
    [self joinRunsFrom:a to:b];
}

/// Before the characters in `r` are replaced with `n` others. The new ones get the attributes of the first replaced
/// character, or of the one before an insertion, as in NSMutableAttributedString.
- (void)moveRunsReplacing:(NSRange)r withLength:(NSUInteger)n {
    NSUInteger donor = r.length || r.location == 0 ? r.location : r.location - 1;
    NSDictionary *inherited = _starts.count ? _attributes[firstAfter(&_starts, donor) - 1] : @{};
    NSUInteger a = [self runStartingAt:r.location], b = [self runStartingAt:NSMaxRange(r)];
    NSUInteger location = r.location;
    Offsets start = {&location, n ? 1 : 0, 1};
    replaceItems(&_starts, a, b, &start);
    [_attributes replaceObjectsInRange:NSMakeRange(a, b - a) withObjectsFromArray:n ? @[inherited] : @[]];
    for (NSUInteger i = a + start.count; i < _starts.count; i++) _starts.items[i] += n - r.length;
    [self joinRunsFrom:a to:a + 1];
}

#pragma mark Attributes

// Fonts for characters missing in the editor's font are looked up when the text is first shown: doing it for a whole
// file at once takes seconds.
- (BOOL)fixesAttributesLazily { return YES; }

- (void)fixAttributesForReading:(NSRange)r {
    if (_fixing || r.length == 0) return;
    _fixing = YES;
    [self ensureAttributesAreFixedInRange:r];
    _fixing = NO;
}

- (NSDictionary<NSAttributedStringKey, id> *)attributesAtIndex:(NSUInteger)i effectiveRange:(NSRangePointer)r {
    [self checkRange:NSMakeRange(i, 1)];
    [self fixAttributesForReading:NSMakeRange(i, 1)];
    NSUInteger next = firstAfter(&_starts, i), start = _starts.items[next - 1];
    if (r) *r = NSMakeRange(start, (next < _starts.count ? _starts.items[next] : self.length) - start);
    return _attributes[next - 1];
}

- (NSAttributedString *)attributedSubstringFromRange:(NSRange)r {
    if (_droppingLayout) { // a removed paragraph: what is left of its range
        r.location = MIN(r.location, self.length);
        r.length = MIN(r.length, self.length - r.location);
    }
    [self checkRange:r];
    [self fixAttributesForReading:r];
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] initWithString:[_string substringWithRange:r]];
    for (NSUInteger p = r.location; p < NSMaxRange(r);) {
        NSUInteger next = firstAfter(&_starts, p);
        NSUInteger end = next < _starts.count ? MIN(_starts.items[next], NSMaxRange(r)) : NSMaxRange(r);
        [out setAttributes:_attributes[next - 1] range:NSMakeRange(p - r.location, end - p)];
        p = end;
    }
    return out;
}

/// Fixing happens while the text is read; it is not an edit.
- (void)attributesChangedIn:(NSRange)r {
    if (!_fixing) [self edited:NSTextStorageEditedAttributes range:r changeInLength:0];
}

- (void)setAttributes:(NSDictionary<NSAttributedStringKey, id> *)attributes range:(NSRange)r {
    NSDictionary *new = [attributes copy] ?: @{};
    [self changeAttributesIn:r by:^(NSDictionary *old) { return new; }];
    [self attributesChangedIn:r];
}

- (void)addAttributes:(NSDictionary<NSAttributedStringKey, id> *)attributes range:(NSRange)r {
    [self changeAttributesIn:r by:^(NSDictionary *old) {
        NSMutableDictionary *new = [old mutableCopy];
        [new addEntriesFromDictionary:attributes];
        return (NSDictionary *)[new copy];
    }];
    [self attributesChangedIn:r];
}

- (void)addAttribute:(NSAttributedStringKey)name value:(id)value range:(NSRange)r {
    [self addAttributes:@{name: value} range:r];
}

- (void)removeAttribute:(NSAttributedStringKey)name range:(NSRange)r {
    [self changeAttributesIn:r by:^(NSDictionary *old) {
        if (!old[name]) return old;
        NSMutableDictionary *new = [old mutableCopy];
        [new removeObjectForKey:name];
        return (NSDictionary *)[new copy];
    }];
    [self attributesChangedIn:r];
}

#pragma mark Characters

- (void)replaceCharactersInRange:(NSRange)r withString:(NSString *)s {
    [self checkRange:r];
    NSUInteger n = s.length;
    if (_willReplaceCharacters) _willReplaceCharacters(r, (NSInteger)n);
    [self moveRunsReplacing:r withLength:n];
    [_characters replaceCharactersInRange:r withString:s];
    [self charactersChangedIn:r length:n];
}

- (void)replaceCharactersInRange:(NSRange)r withAttributedString:(NSAttributedString *)s {
    [self checkRange:r];
    NSUInteger n = s.length;
    if (_willReplaceCharacters) _willReplaceCharacters(r, (NSInteger)n);
    [self moveRunsReplacing:r withLength:n];
    [_characters replaceCharactersInRange:r withString:s.string];
    [s enumerateAttributesInRange:NSMakeRange(0, n) options:0 usingBlock:^(NSDictionary *attributes, NSRange part, BOOL *stop) {
        [self changeAttributesIn:NSMakeRange(r.location + part.location, part.length) by:^(NSDictionary *old) { return attributes; }];
    }];
    [self charactersChangedIn:r length:n];
}

- (void)charactersChangedIn:(NSRange)r length:(NSUInteger)n {
    NSInteger delta = (NSInteger)n - (NSInteger)r.length;
    if (_hasEditedCharacters) {
        NSUInteger start = MIN(_editedCharacterRange.location, r.location);
        NSUInteger end = MAX(NSMaxRange(_editedCharacterRange), NSMaxRange(r)) + delta;
        _editedCharacterRange = NSMakeRange(start, end - start);
    } else {
        _editedCharacterRange = NSMakeRange(r.location, n);
        _hasEditedCharacters = YES;
    }
    NSRange divided = [_string didReplace:r withLength:n];
    [self beginEditing];
    [self edited:NSTextStorageEditedCharacters range:r changeInLength:delta];
    if (divided.length) [self edited:NSTextStorageEditedAttributes range:divided changeInLength:0];
    [self endEditing];
}

- (NSRange)editedCharacterRange { return _editedCharacterRange; }

- (void)processEditing {
    [super processEditing];
    _hasEditedCharacters = NO;
    _droppingLayout = _endingEditing;
}

/// After the edit is processed, TextKit drops the layout of the removed paragraphs, and to find their attachments it
/// asks for their text. A paragraph that has moved since its last layout does not remember its text, so TextKit reads it
/// here, where it no longer is: past the end when it was the last one. NSTextStorage itself raises an exception then,
/// too. Any other reading out of bounds is still an error. TextKit calls this method again inside of it when it fixes
/// attributes: the flags of the outer call stay.
- (void)endEditing {
    BOOL ending = _endingEditing, dropping = _droppingLayout;
    _endingEditing = YES;
    [super endEditing];
    _endingEditing = ending;
    _droppingLayout = dropping;
}

@end

#pragma mark - Content storage

@implementation ZSoftContentStorage

- (void)processEditingForTextStorage:(NSTextStorage *)storage edited:(NSTextStorageEditActions)mask range:(NSRange)range
                      changeInLength:(NSInteger)delta invalidatedRange:(NSRange)invalidated {
    NSRange exact = range;
    if ((mask & NSTextStorageEditedCharacters) && [storage isKindOfClass:ZSoftTextStorage.class]) {
        exact = ((ZSoftTextStorage *)storage).editedCharacterRange;
    }
    [super processEditingForTextStorage:storage edited:mask range:exact changeInLength:delta
                       invalidatedRange:NSUnionRange(range, invalidated)];
}

@end
