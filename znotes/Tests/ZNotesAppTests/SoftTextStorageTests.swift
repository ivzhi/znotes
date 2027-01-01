import AppKit
import CSoftText
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The table of paragraph boundaries inside very long lines, checked against plain strings.
final class SoftTextStorageTests: XCTestCase {
    private func storage(_ text: String) -> ZSoftTextStorage {
        let s = ZSoftTextStorage()
        s.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
        return s
    }

    private func raw(_ s: ZSoftTextStorage) -> NSString { s.rawText as! NSString }

    /// Characters of more than one code point that can go on without end, and a row of flags.
    private static let chains = ["devanagari": "क्", "accents": "\u{301}", "jamo": "\u{1100}", "joined emoji": "👨\u{200d}",
                                 "skin tones": "\u{1F3FD}", "flags": "🇷🇺"]

    private static func chain(_ unit: String, _ length: Int) -> String {
        let n = unit.utf16.count
        return (n == 1 ? "a" : "") + String(repeating: unit, count: (length - (n == 1 ? 1 : 0)) / n)
    }

    /// Rows of marks that have no letter of their own, and what else is divided like them.
    private static let marks = ["devanagari": "\u{94d}\u{200c}", "bengali": "\u{9cd}\u{200c}", "tamil": "\u{bcd}\u{200c}",
                                "malayalam": "\u{d4d}\u{200c}", "nukta": "\u{93c}\u{200c}", "two": "\u{94d}\u{94d}\u{200c}",
                                "spaces": "\u{94d}\u{200c} ", "tibetan": "\u{f3e}\u{200c}", "tibetan vowel": "\u{f71}\u{200c}",
                                "lines": "\u{2028}\u{94d}", "nine": "\u{915}" + String(repeating: "\u{94d}", count: 9) + "\u{200c}",
                                "vowels": "\u{995}\u{9bf}\u{200d}", "hyphens": "\u{ad}\u{640}\u{200c}",
                                "letters": "\u{93c}\u{916}", "selectors": "\u{94d}\u{fe0f}", "pairs": "\u{110c2}\u{200c}"]

    private static func row(_ unit: String, _ length: Int) -> String { String(repeating: unit, count: length / unit.utf16.count) }

    private static let markUnits = Set(marks.values.joined().utf16).subtracting(" \u{2028}\u{915}\u{916}\u{995}\u{640}".utf16)
    private static let separators = Set("\u{2028}\u{2029}\u{85}".utf16)

    /// Whether 500 units of the line have many of such marks or separate lines, counted with a margin.
    private func hasRow(_ text: NSString, _ line: NSRange) -> Bool {
        var units = [unichar](repeating: 0, count: line.length)
        text.getCharacters(&units, range: line)
        let weights = units.indices.map { i in
            Self.separators.contains(units[i]) ? 4 : !Self.markUnits.contains(units[i]) ? 0 : i > 0 && Self.separators.contains(units[i - 1]) ? 16 : 4
        }
        var sum = 0
        for i in weights.indices {
            sum += weights[i] - (i >= 500 ? weights[i - 500] : 0)
            if sum >= 62 { return true }
        }
        return false
    }

    /// UTF-16 units of the long characters.
    private static let chainUnits = Set(chains.values.joined().utf16).union(markUnits)

    /// Whether what is before `i` is a very long character: nearly all of 495 units are of those above. Nearly, because the
    /// system joins a letter to the virama before it.
    private func isAfterChain(_ text: NSString, _ i: Int) -> Bool {
        i >= 495 && (i - 495..<i).filter { Self.chainUnits.contains(text.character(at: $0)) }.count >= 485
    }

    private func hasChain(_ text: NSString, _ line: NSRange) -> Bool {
        var units = [unichar](repeating: 0, count: line.length)
        text.getCharacters(&units, range: line)
        var count = 0
        for i in units.indices {
            if Self.chainUnits.contains(units[i]) { count += 1 }
            if i >= 495, Self.chainUnits.contains(units[i - 495]) { count -= 1 }
            if count >= 485 { return true }
        }
        return false
    }

    /// The longest composed character or row of flags in `r` alone.
    private func longestChain(_ text: NSString, _ r: NSRange) -> Int {
        let piece = text.substring(with: r) as NSString
        var longest = 0, flags = 0, i = 0
        while i < piece.length {
            let c = piece.rangeOfComposedCharacterSequence(at: i)
            let isFlag = c.length == 4 && piece.character(at: i) == 0xD83C && (0xDDE6...0xDDFF).contains(piece.character(at: i + 1))
            flags = isFlag ? flags + 4 : 0
            longest = max(longest, NSMaxRange(c) - i, flags)
            i = NSMaxRange(c)
        }
        return longest
    }

    /// Boundaries ascend and leave no piece over 4 000 characters. They start a composed character or divide a very long one,
    /// and only lines that are long or have such a character or a row of marks have them.
    private func check(_ s: ZSoftTextStorage, _ note: String, lines: LineIndex? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let text = raw(s).copy() as! NSString
        let bounds = s.boundaries.map(\.intValue)
        for (a, b) in zip(bounds, bounds.dropFirst()) where a >= b {
            return XCTFail("\(note): not ascending \(a) \(b)", file: file, line: line)
        }
        let index = lines ?? LineIndex(text)
        var i = 0
        for l in 0..<index.lineCount {
            let r = index.contentRange(ofLine: l)
            var from = r.location
            let mayHaveBoundaries = i < bounds.count && bounds[i] <= NSMaxRange(r) && (r.length > ZSoftLongLine || hasChain(text, r) || hasRow(text, r))
            while i < bounds.count, bounds[i] <= NSMaxRange(r) {
                let b = bounds[i]
                guard mayHaveBoundaries else {
                    return XCTFail("\(note): boundary \(b) in a line of \(r.length)", file: file, line: line)
                }
                guard b > r.location else { return XCTFail("\(note): boundary at a line start", file: file, line: line) }
                // A part of the text: the system goes back to the start of a character, however long it is.
                let near = max(r.location, b - 2_000), part = text.substring(with: NSRange(location: near, length: min(b + 2, text.length) - near)) as NSString
                if part.rangeOfComposedCharacterSequence(at: b - near).location != b - near {
                    XCTAssertTrue(isAfterChain(text, b), "\(note): cuts a character at \(b)", file: file, line: line)
                }
                XCTAssertFalse(UTF16.isTrailSurrogate(text.character(at: b)) && UTF16.isLeadSurrogate(text.character(at: b - 1)),
                               "\(note): cuts a pair", file: file, line: line)
                XCTAssertLessThanOrEqual(b - from, ZSoftMaxPiece, "\(note): long piece", file: file, line: line)
                from = b
                i += 1
            }
            if r.length > ZSoftLongLine {
                XCTAssertLessThanOrEqual(NSMaxRange(r) + 1 - from, ZSoftMaxPiece + 1, "\(note): long last piece", file: file, line: line)
            }
        }
        XCTAssertEqual(i, bounds.count, "\(note): boundaries past the end", file: file, line: line)
    }

    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (state >> 33) ^ (state << 31)
        }
    }

    private static let alphabet = ["a", "b", "word", " ", ", ", ".", "_", "\"", "ж", "слово ", "😀", "👨‍👩‍👧", "🇷🇺", "e\u{301}", "\u{301}",
                                   "漢字", "。", "\u{2028}", "\u{2029}", "\u{85}", "\t", "עברית", "\u{200d}"]

    private static func text(_ length: Int, newlines: Int, _ rng: inout Random) -> String {
        var out = ""
        var n = 0
        while n < length {
            let piece = newlines > 0 && Int.random(in: 0..<newlines, using: &rng) == 0 ? "\n" : alphabet.randomElement(using: &rng)!
            out += piece
            n += piece.utf16.count
        }
        return out
    }

    // MARK: Random edits

    /// ⌘Z and an edit scroll to the selection, and for that AppKit lays out a very long line: most of the time of the test
    /// below went there. It is about the text and the boundaries, so this one view does not scroll. `ZTextView` is final and
    /// its `scrollRangeToVisible` is called directly: what is replaced is the method of AppKit that it ends in, in a
    /// subclass made at run time. If AppKit renames that method, the test only gets slow again.
    private static func stopScrolling(_ view: NSTextView) {
        let name = "ZNotesTestsViewThatDoesNotScroll"
        var made: AnyClass? = NSClassFromString(name)
        if made == nil, let subclass = objc_allocateClassPair(type(of: view), name, 0) {
            let nothing: @convention(block) (AnyObject, NSRange, Bool) -> Void = { _, _, _ in }
            class_addMethod(subclass, NSSelectorFromString("_scrollRangeToVisible:forceCenter:"), imp_implementationWithBlock(nothing), "v@:{_NSRange=QQ}B")
            objc_registerClassPair(subclass)
            made = subclass
        }
        object_setClass(view, made!)
    }

    /// The same edits go to the editor (with undo) and to a plain string.
    func testRandomEditsMatchPlainString() {
        for seed in 1...3 as ClosedRange<UInt64> {
            var rng = Random(state: seed)
            let doc = Document(text: Self.text(30_000, newlines: 0, &rng) + "\nshort\n" + Self.text(9_000, newlines: 0, &rng))
            doc.undoManager.groupsByEvent = false
            let tv = doc.makeEditorIfNeeded(settings: AppSettings()).textView
            Self.stopScrolling(tv)
            let storage = tv.textStorage as! ZSoftTextStorage
            let model = NSMutableString(string: tv.string)
            var history: [NSString] = []
            for step in 0..<220 {
                let length = model.length
                let note = "seed \(seed), step \(step)"
                func near(_ p: Int) -> Int { max(0, min(length, p + Int.random(in: -3...3, using: &rng))) }
                var at = Int.random(in: 0...length, using: &rng)
                if step % 3 == 0, let b = storage.boundaries.randomElement(using: &rng) { at = near(b.intValue) }
                var count = 0
                var insert = ""
                switch Int.random(in: 0..<18, using: &rng) {
                case 0...4: insert = Self.text(1, newlines: 30, &rng)
                case 5, 6: count = min(1, length - at)
                case 7: insert = "\n" // splits a line
                case 8: // joins two lines
                    let r = model.range(of: "\n", options: [], range: NSRange(location: at, length: length - at))
                    if r.location != NSNotFound { at = r.location; count = 1 }
                case 9: insert = Self.text(Int.random(in: 1...6_000, using: &rng), newlines: 0, &rng)
                case 10: insert = Self.text(Int.random(in: 1...6_000, using: &rng), newlines: 300, &rng)
                case 11: count = min(length - at, Int.random(in: 0...8_000, using: &rng))
                case 12:
                    count = min(length - at, Int.random(in: 0...300, using: &rng))
                    insert = Self.text(300, newlines: 200, &rng)
                case 13: insert = Self.chain(Self.chains.sorted { $0.key < $1.key }.randomElement(using: &rng)!.value, Int.random(in: 300...3_000, using: &rng))
                case 14: insert = Self.row(Self.marks.sorted { $0.key < $1.key }.randomElement(using: &rng)!.value, Int.random(in: 30...3_000, using: &rng))
                case 15: insert = Self.row("नमस्ते", Int.random(in: 300...3_000, using: &rng)) + (Bool.random(using: &rng) ? " \u{94d}" : "")
                default:
                    if !history.isEmpty {
                        doc.undoManager.undo()
                        model.setString(history.removeLast() as String)
                        XCTAssertTrue(raw(storage).isEqual(model), note)
                        check(storage, note + " undo")
                        if step % 2 == 0 {
                            let undone = model.copy() as! NSString
                            doc.undoManager.redo()
                            check(storage, note + " redo")
                            history.append(undone)
                            model.setString(tv.string)
                        }
                    }
                    continue
                }
                if step == 110 { insert = String(repeating: Self.text(20_000, newlines: 0, &rng), count: 50) }
                let r = NSRange(location: at, length: count)
                if count == 0, insert.isEmpty { continue }
                history.append(model.copy() as! NSString)
                tv.apply([TextEdit(r, insert)])
                model.replaceCharacters(in: r, with: insert)
                XCTAssertTrue(raw(storage).isEqual(model), note)
                let lines = LineIndex(model)
                XCTAssertTrue(tv.lineIndex.starts == lines.starts, note)
                check(storage, note, lines: lines)
                if step == 111 { doc.undoManager.undo(); doc.undoManager.undo(); history.removeLast(); model.setString(history.removeLast() as String); check(storage, note) }
            }
        }
    }

    // MARK: Very long characters

    /// In one long line, in many lines that are not long and in one such line.
    func testLongCharactersAreInManyPieces() {
        for (name, unit) in Self.chains {
            let line = Self.chain(unit, 9_998)
            for text in [Self.chain(unit, 30_000), line, "word\n" + Array(repeating: line, count: 3).joined(separator: "\r\n") + "\nword"] {
                let s = storage(text), string = raw(s), note = "\(name), \(string.length)"
                check(s, note)
                XCTAssertGreaterThan(s.boundaries.count, string.length / 1_000, note)
                let edges = [0] + s.boundaries.map(\.intValue) + [string.length]
                let index = LineIndex(string)
                for (a, b) in zip(edges, edges.dropFirst()) where index.line(at: a) == index.line(at: b) {
                    XCTAssertLessThanOrEqual(longestChain(string, NSRange(location: a, length: b - a)), 1_000, note)
                }
                guard name == "flags" else { continue }
                for b in s.boundaries.map(\.intValue) {
                    XCTAssertEqual((b - index.start(ofLine: index.line(at: b))) % 4, 0, "\(note): a flag is whole")
                }
            }
        }
    }

    /// Whatever is before it in the line.
    func testLongCharacterAfterOtherText() {
        for (name, unit) in Self.chains {
            for before in [1, 2, 499, 500, 1_999, 3_000] {
                for length in [1_100, 6_000] {
                    let s = storage("a\n" + String(repeating: "x", count: before) + " " + Self.chain(unit, length) + " end\nb")
                    let note = "\(name), \(before) before \(length)"
                    check(s, note)
                    let string = raw(s), edges = [2] + s.boundaries.map(\.intValue) + [string.length - 2]
                    XCTAssertGreaterThan(edges.count, 2, note)
                    for (a, b) in zip(edges, edges.dropFirst()) {
                        XCTAssertLessThanOrEqual(longestChain(string, NSRange(location: a, length: b - a)), 1_000, note)
                    }
                }
            }
        }
    }

    /// A character with a letter or a new base in every place where the storage could look.
    func testLongCharactersOfUnequalParts() {
        let parts = [String(repeating: "क्", count: 249) + "e\u{94d}", "👨" + String(repeating: "\u{fe0f}", count: 497) + "\u{200d}",
                     "👨" + String(repeating: "\u{fe0f}", count: 997) + "\u{200d}", "क" + String(repeating: "\u{301}", count: 498) + "\u{94d}"]
        for (i, part) in parts.enumerated() {
            for length in [9_998, 30_000] {
                let s = storage(String(repeating: part, count: length / part.utf16.count))
                let edges = [0] + s.boundaries.map(\.intValue) + [s.length]
                for (a, b) in zip(edges, edges.dropFirst()) {
                    XCTAssertLessThanOrEqual(longestChain(raw(s), NSRange(location: a, length: b - a)), 1_000, "part \(i), \(length)")
                }
            }
        }
    }

    /// Characters of real texts leave a line that is not long whole.
    func testShortLinesWithOrdinaryCharactersStayWhole() {
        let accents = "e" + String(repeating: "\u{301}", count: 40)
        let scotland = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}"
        for unit in ["слово ", "漢字", "नमस्ते", "क्षि", "한국어", "\u{1112}\u{1161}\u{11ab}", "😀", "👨‍👩‍👧", "👍🏽", accents, scotland, "עברית", "a"] {
            let line = String(repeating: unit, count: 9_990 / unit.utf16.count)
            XCTAssertEqual(storage(line + "\n" + line).boundaries, [], unit)
        }
        let flags = String(repeating: "🇷🇺", count: 100)
        XCTAssertEqual(storage(String(repeating: flags + " ", count: 20)).boundaries, [], "100 flags in a row")
    }

    /// Shows the first screen of the text as the editor does and types in it; the best of three times.
    private func secondsToShow(_ text: String) -> Double {
        (0..<3).map { _ in
            autoreleasepool {
                let content = ZSoftContentStorage(), storage = ZSoftTextStorage(), layout = NSTextLayoutManager()
                content.textStorage = storage
                content.addTextLayoutManager(layout)
                layout.textContainer = NSTextContainer(size: NSSize(width: 780, height: 1e7))
                let screen = CGRect(x: 0, y: 0, width: 800, height: 600), start = ProcessInfo.processInfo.systemUptime
                storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
                storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), range: NSRange(location: 0, length: storage.length))
                layout.ensureLayout(for: screen)
                storage.replaceCharacters(in: NSRange(location: 50, length: 0), with: "x")
                layout.ensureLayout(for: screen)
                return ProcessInfo.processInfo.systemUptime - start
            }
        }.min()!
    }

    /// Rows of marks are in small pieces in a line of any length.
    func testRowsOfMarksAreInManyPieces() {
        for (name, unit) in Self.marks {
            let line = Self.row(unit, 9_999)
            for text in [line, Array(repeating: line, count: 30).joined(separator: "\n"), Self.row(unit, 100_000)] {
                let s = storage(text), string = raw(s), note = "\(name), \(string.length)"
                check(s, note)
                let edges = [0] + s.boundaries.map(\.intValue) + [string.length]
                if name != "letters" { // those join the letters before them, except the first one
                    XCTAssertLessThanOrEqual(zip(edges, edges.dropFirst()).map { $1 - $0 }.max()!, 1_000, note)
                }
                XCTAssertLessThan(secondsToShow(text), 1, note)
            }
        }
    }

    /// Lines of less than 500 characters too, when nearly all of them are such marks; the lines around them stay whole.
    func testARowOfMarksInAShortLine() {
        let words = String(repeating: "नमस्ते दुनिया ", count: 30)
        let s = storage(words + "\n" + Self.row("\u{94d}\u{200c}", 480) + "\n" + words)
        check(s, "short")
        XCTAssertGreaterThan(s.boundaries.count, 0)
        let start = words.utf16.count + 1
        XCTAssertEqual(s.boundaries.map(\.intValue).filter { $0 <= start || $0 > start + 480 }, [])
    }

    /// One mark without a letter next to a long row without spaces: the line is divided near it, and only there.
    func testAMarkNextToALongRow() {
        let unit = "\u{916}\u{93c}"
        for before in [0, 500, 1_000, 3_000, 5_000, 8_000, 9_500] {
            let text = Self.row(unit, before) + " \u{93c}" + Self.row(unit, 9_900 - before), s = storage("a\n" + text + "\nb")
            check(s, "after \(before)")
            let all = s.boundaries.map(\.intValue), small = zip(all, all.dropFirst()).filter { $1 - $0 < 1_700 }
            XCTAssertGreaterThan(small.count, 0, "after \(before)")
            XCTAssertEqual(small.filter { min(abs($0.0 - before - 4), abs($0.1 - before - 4)) > 1_000 }.map(\.0), [], "after \(before)")
            XCTAssertLessThan(secondsToShow(text), 1, "after \(before)")
        }
    }

    /// Ordinary sentences, with joiners and marks as they are written.
    private static let sentences = [
        "hindi": "यह हिन्दी का एक लम्बा वाक्य है जिसमें क्‍षमा और श्री‌राम शब्द हैं। ", "bengali": "এটি বাংলা ভাষার বাক্য, র‌্যাব এবং উদ্‌যাপন হয়। ",
        "tamil": "இது தமிழ் மொழியில் ஒரு வாக்கியம். ", "malayalam": "മലയാളം ഭാഷയിൽ അവന്‍ എന്‍റെ വാക്യം. ", "kannada": "ಕನ್ನಡ ಭಾಷೆಯ ರ‍್ಯಾಂಕ್ ವಾಕ್ಯ. ",
        "sinhala": "සිංහල ශ්‍රී ලංකා ප්‍රකාශ වාක්‍යය. ", "persian": "این کتاب‌ها را می‌خواهم و نمی‌دانم. ", "arabic": "هَذَا نَصٌّ عَرَبِيٌّ مُشَكَّلٌ. ",
        "hebrew": "בְּרֵאשִׁ֖ית בָּרָ֣א אֱלֹהִ֑ים אֵ֥ת הַשָּׁמַ֖יִם׃ ", "tibetan": "བོད་སྐད་ཀྱི་ཚིག་གྲུབ་འདི་ཡིན། ཨོཾ་མ་ཎི་པདྨེ་ཧཱུྃ། ",
        "thai": "ภาษาไทยเป็นภาษาที่ไม่มีช่องว่างระหว่างคำ น้ำ ผู้ใหญ่ ", "khmer": "ភាសាខ្មែរ​មាន​ស្រៈ​ច្រើន និង​ព្យញ្ជនៈ ", "burmese": "မြန်မာဘာသာ စကားသည် ကျွန်တော် ဖြစ်သည်။ ",
        "burmese, divided words": "မြန်မာ\u{200b}နိုင်ငံ\u{200b}၏\u{200b}မြို့\u{200b}များ\u{200b}တွင်\u{200b}လူ\u{200b}များ\u{200b}သည်\u{200b}သူ\u{200b}တို့\u{200b}၏\u{200b}ရိုးရာ\u{200b}ပွဲတော်\u{200b}များ\u{200b}ကို\u{200b}နှစ်စဉ်\u{200b}ကျင်းပ\u{200b}ကြ\u{200b}သည်။ ",
        "russian": "Это обычный текст, слово. ", "code": "let value = [1, 2].map { $0 + 1 }; ", "cjk": "漢字と仮名。한국어 문장. ",
        "emoji": "😀 👨‍👩‍👧 🇷🇺 👍🏽 ❤️ 1️⃣ 🏳️‍🌈 ", "mathematics": "x̄ + ∑⃗ = ℝ ", "stacked": "h̷̢̛̗e̶̪̿l̷̰̾o̸̫͐ ",
    ]

    func testOrdinaryTextsAreDividedOnlyWhenLong() {
        for (name, sentence) in Self.sentences {
            let line = Self.row(sentence, 9_990)
            let s = storage(line + "\n" + line)
            XCTAssertEqual(s.boundaries, [], name)
            s.replaceCharacters(in: NSRange(location: line.utf16.count, length: 1), with: "") // one long line
            check(s, name)
            let edges = [0] + s.boundaries.map(\.intValue)
            XCTAssertGreaterThan(edges.count, 8, name)
            for (a, b) in zip(edges, edges.dropFirst()) { XCTAssertTrue((1_790...2_000).contains(b - a), "\(name): \(b - a) at \(a)") }
        }
        // Without spaces as well.
        for unit in ["नमस्ते", "क्‍ष", "สวัสดี", "בְּרֵ", "خ‌و"] { XCTAssertEqual(storage(Self.row(unit, 9_990)).boundaries, [], unit) }
    }

    /// The boundaries of a row of marks come and go with it.
    func testARowOfMarksIsTypedAndDeleted() {
        let words = Self.row(Self.sentences["hindi"]!, 3_000), row = Self.row("\u{94d}\u{200c}", 2_000)
        let s = storage(words + "\n" + words), at = 1_500
        for _ in 0..<3 {
            s.replaceCharacters(in: NSRange(location: at, length: 0), with: row)
            check(s, "typed")
            XCTAssertGreaterThan(s.boundaries.count, 10)
            s.replaceCharacters(in: NSRange(location: at, length: row.utf16.count), with: "")
            XCTAssertEqual(s.boundaries, [])
        }
        // A mark at the start of a row without spaces, then a letter for it.
        let t = storage("\u{93c}" + Self.row("\u{916}\u{93c}", 9_000))
        XCTAssertGreaterThan(t.boundaries.count, 0)
        t.replaceCharacters(in: NSRange(location: 0, length: 0), with: "\u{916}")
        check(t, "a letter")
        XCTAssertEqual(t.boundaries, [])
    }

    /// Both ways: a line gets boundaries when a character in it becomes very long and loses them again.
    func testCharacterCrossingTheLimitBothWays() {
        let s = storage("first\n" + Self.chain("क्", 400) + "\nlast")
        XCTAssertEqual(s.boundaries, [])
        s.replaceCharacters(in: NSRange(location: 6, length: 0), with: Self.chain("क्", 800))
        XCTAssertGreaterThan(s.boundaries.count, 0)
        XCTAssertTrue(s.dividesLine(NSRange(location: 6, length: 1_200)))
        XCTAssertFalse(s.dividesLine(NSRange(location: 0, length: 5)))
        XCTAssertFalse(s.dividesLine(NSRange(location: 1_207, length: 4)))
        check(s, "longer")
        s.replaceCharacters(in: NSRange(location: 6, length: 800), with: "")
        XCTAssertEqual(s.boundaries, [])
    }

    /// What a table cell asks for: the boundaries strictly inside of its range, and none where there is no chain.
    func testBoundariesInsideARange() {
        let words = String(repeating: "word ", count: 900), chain = Self.chain("क्", 2_000)
        let s = storage(words + chain), all = s.boundaries.map(\.intValue)
        let cell = NSRange(location: words.utf16.count, length: s.length - words.utf16.count)
        XCTAssertEqual(s.boundaries(inside: cell).map(\.intValue), all.filter { $0 > cell.location && $0 < NSMaxRange(cell) })
        XCTAssertGreaterThan(s.boundaries(inside: cell).count, 0)
        XCTAssertGreaterThan(all.filter { $0 < words.utf16.count }.count, 0, "the words are divided, too")
        XCTAssertEqual(s.boundaries(inside: NSRange(location: 0, length: words.utf16.count)), [])
        XCTAssertEqual(s.boundaries(inside: NSRange(location: 0, length: 0)), [])
    }

    /// The time to load grows as the length.
    func testLoadingTimeOfFlags() {
        func seconds(_ length: Int) -> Double {
            let text = Self.chain("🇷🇺", length)
            return (0..<3).map { _ in
                let start = ProcessInfo.processInfo.systemUptime
                XCTAssertGreaterThan(storage(text).boundaries.count, length / 1_000)
                return ProcessInfo.processInfo.systemUptime - start
            }.min()!
        }
        XCTAssertLessThan(seconds(4_000_000), 8 * seconds(1_000_000))
    }

    /// A composed character is looked for inside one piece, also in a line of a single one.
    func testComposedCharacterStaysInItsPiece() {
        let s = storage(Self.chain("क्", 50_000)), string = object(s)
        let edges = [0] + s.boundaries.map(\.intValue) + [string.length]
        for (a, b) in zip(edges, edges.dropFirst()) {
            XCTAssertEqual(string.rangeOfComposedCharacterSequence(at: (a + b) / 2), NSRange(location: a, length: b - a))
        }
        var rng = Random(state: 5)
        let mixed = storage(Self.text(20_000, newlines: 0, &rng)), plain = raw(mixed).copy() as! NSString
        for i in 0..<plain.length {
            XCTAssertEqual(object(mixed).rangeOfComposedCharacterSequence(at: i), plain.rangeOfComposedCharacterSequence(at: i))
        }
    }

    func testCrossingTheLimitBothWays() {
        let s = storage("first\n" + String(repeating: "abcd ", count: 2_000) + "\nlast")
        XCTAssertEqual(s.boundaries.count, 0, "10 000 characters are not a long line yet")
        s.replaceCharacters(in: NSRange(location: 50, length: 0), with: "x")
        XCTAssertGreaterThan(s.boundaries.count, 3)
        check(s, "over")
        s.replaceCharacters(in: NSRange(location: 9_000, length: 1), with: "")
        XCTAssertEqual(s.boundaries.count, 0)
        // Exactly the limit is left, and the edit is at an end of the line: its other end is as far as it can be.
        for cut in [6, 6 + 10_000] {
            let s = storage("first\n" + String(repeating: "abcd ", count: 2_000) + "x\nlast")
            XCTAssertGreaterThan(s.boundaries.count, 3)
            s.replaceCharacters(in: NSRange(location: cut, length: 1), with: "")
            XCTAssertEqual(s.boundaries.count, 0, "cut at \(cut)")
            s.replaceCharacters(in: NSRange(location: cut, length: 0), with: "x")
            XCTAssertGreaterThan(s.boundaries.count, 3, "typed at \(cut)")
            check(s, "typed at \(cut)")
        }
    }

    func testTypingKeepsOtherBoundariesInPlace() {
        let s = storage(String(repeating: "word ", count: 20_000))
        let before = s.boundaries.map(\.intValue)
        for i in 0..<500 { s.replaceCharacters(in: NSRange(location: 50_100 + i, length: 0), with: "x") }
        let after = s.boundaries.map(\.intValue)
        XCTAssertEqual(before.filter { $0 <= 50_000 }, after.filter { $0 <= 50_000 })
        XCTAssertEqual(before.filter { $0 > 53_000 }.map { $0 + 500 }, after.filter { $0 > 53_500 })
        check(s, "typed")
    }

    // MARK: String methods

    /// Without long lines paragraphs are those of a plain string.
    func testParagraphsOfShortLinesMatchNSString() {
        for text in ["", "a", "\n", "a\n", "\n\na\nbc\n\n", "one\ntwo\nthree"] {
            let s = object(storage(text)), plain = text as NSString
            for loc in 0...plain.length {
                for len in 0...(plain.length - loc) {
                    let r = NSRange(location: loc, length: len)
                    XCTAssertEqual(s.paragraphRange(for: r), plain.paragraphRange(for: r), "\(text.debugDescription) \(r)")
                    for options in [NSString.EnumerationOptions.byParagraphs, .byLines, .byWords, .byComposedCharacterSequences] {
                        for reverse in [false, true] {
                            var a: [String] = [], b: [String] = []
                            // The space around a word counts as its own only within the paragraph.
                            let words = options == .byWords
                            let o = reverse ? options.union(.reverse) : options
                            s.enumerateSubstrings(in: r, options: o) { t, x, y, _ in a.append("\(t ?? "nil") \(x) \(words ? x : y)") }
                            plain.enumerateSubstrings(in: r, options: o) { t, x, y, _ in b.append("\(t ?? "nil") \(x) \(words ? x : y)") }
                            XCTAssertEqual(a, b, "\(text.debugDescription) \(r) \(o.rawValue)")
                        }
                    }
                }
            }
        }
    }

    /// Every way to ask for paragraphs of a long line gives the same pieces.
    func testPiecesAreTheSameInEveryMethod() {
        var rng = Random(state: 9)
        let s = storage("a\n" + Self.text(60_000, newlines: 0, &rng) + "\nb\n")
        let string = object(s)
        var byRange: [NSRange] = [], byParagraphs: [NSRange] = [], reversed: [NSRange] = []
        var pos = 0
        while pos < string.length {
            let r = string.paragraphRange(for: NSRange(location: pos, length: 0))
            byRange.append(r)
            pos = NSMaxRange(r)
        }
        let all = NSRange(location: 0, length: string.length)
        string.enumerateSubstrings(in: all, options: [.byParagraphs, .substringNotRequired]) { _, _, r, _ in byParagraphs.append(r) }
        string.enumerateSubstrings(in: all, options: [.byParagraphs, .reverse]) { _, _, r, _ in reversed.append(r) }
        XCTAssertEqual(byRange, byParagraphs)
        XCTAssertEqual(byRange, reversed.reversed())
        XCTAssertGreaterThan(byRange.count, 15)
        XCTAssertEqual(string.lineRange(for: NSRange(location: 0, length: string.length)), all)
    }

    private func object(_ s: ZSoftTextStorage) -> NSString { s.softString }

    // MARK: TextKit

    /// Fails when a new macOS looks for paragraph ends some other way: the window would freeze again.
    func testTextKitGetsLongLineInPieces() {
        let content = NSTextContentStorage()
        content.textStorage = storage(String(repeating: "0123456789", count: 10_000))
        var lengths: [Int] = []
        content.enumerateTextElements(from: nil, options: []) { element in
            if let p = element as? NSTextParagraph { lengths.append(p.attributedString.length) }
            return true
        }
        XCTAssertGreaterThanOrEqual(lengths.count, 40)
        XCTAssertLessThanOrEqual(lengths.max() ?? .max, 4_000)
        XCTAssertEqual(lengths.reduce(0, +), 100_000)
    }

    func testMissingFontsAreSubstituted() {
        let s = storage("a漢😀")
        s.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), range: NSRange(location: 0, length: 4))
        XCTAssertEqual((s.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)?.fontName, ".AppleColorEmojiUI")
    }

    /// Attributes after random edits are the same as in NSMutableAttributedString.
    func testAttributesMatchTheSystemOnes() {
        var random = TestRandom()
        let key = NSAttributedString.Key("k"), other = NSAttributedString.Key("o")
        for _ in 0..<20 {
            let mine = ZSoftTextStorage(), model = NSMutableAttributedString()
            for step in 0..<150 {
                let a = Int.random(in: 0...mine.length, using: &random), b = Int.random(in: 0...mine.length, using: &random)
                let r = NSRange(location: min(a, b), length: min(abs(a - b), 12))
                let value = Int.random(in: 0..<3, using: &random)
                let text = String(repeating: "ab\n", count: Int.random(in: 0...3, using: &random))
                let op = Int.random(in: 0..<7, using: &random)
                for s in [mine, model] as [NSMutableAttributedString] {
                    switch op {
                    case 0, 1: s.replaceCharacters(in: r, with: text)
                    case 2:
                        let new = NSMutableAttributedString(string: text + "xy", attributes: [key: value])
                        new.addAttribute(other, value: 1, range: NSRange(location: 1, length: 1))
                        s.replaceCharacters(in: r, with: new)
                    case 3: s.setAttributes([key: value], range: r)
                    case 4: s.addAttributes([other: value], range: r)
                    case 5: s.addAttribute(key, value: value, range: r)
                    default: s.removeAttribute(other, range: r)
                    }
                }
                XCTAssertEqual(mine.string, model.string)
                var at = 0
                while at < model.length {
                    var m = NSRange(), n = NSRange()
                    let expected = model.attributes(at: at, longestEffectiveRange: &m, in: NSRange(location: 0, length: model.length))
                    // Attributes of our own only: fonts are added by the system's fixing.
                    let got = mine.attributes(at: at, longestEffectiveRange: &n, in: NSRange(location: 0, length: mine.length))
                    guard got[key] as? Int == expected[key] as? Int, got[other] as? Int == expected[other] as? Int, m == n else {
                        return XCTFail("step \(step), operation \(op) in \(r), at \(at): \(got) \(n), expected \(expected) \(m)")
                    }
                    at = NSMaxRange(m)
                }
                let part = mine.attributedSubstring(from: NSRange(location: 0, length: mine.length))
                XCTAssertEqual(part.string, model.string)
                if part.length > 0 { XCTAssertEqual(part.attribute(key, at: part.length - 1, effectiveRange: nil) as? Int, model.attribute(key, at: part.length - 1, effectiveRange: nil) as? Int) }
            }
        }
    }
}

private extension ZSoftTextStorage {
    /// `string` as an object: Swift would copy it into a `String`.
    var softString: NSString { value(forKey: "string") as! NSString }
}
