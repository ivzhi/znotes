import XCTest
@testable import ZNotesCore

/// A text as a list of characters and whole line breaks: the model the line endings are checked against.
private enum Unit: Equatable {
    case character(unichar)
    case lineBreak(LineEnding)
}

private func units(_ s: String) -> [Unit] {
    let u = Array(s.utf16)
    var out: [Unit] = []
    var i = 0
    while i < u.count {
        if u[i] == 13, i + 1 < u.count, u[i + 1] == 10 {
            out.append(.lineBreak(.crlf))
            i += 2
            continue
        }
        out.append(u[i] == 10 ? .lineBreak(.lf) : u[i] == 13 ? .lineBreak(.cr) : .character(u[i]))
        i += 1
    }
    return out
}

private func string(_ units: [Unit]) -> String {
    units.map { unit -> String in
        switch unit {
        case .character(let c): return String(decoding: [c], as: UTF16.self)
        case .lineBreak(let kind): return kind.sequence
        }
    }.joined()
}

/// FR-29 on the model: in every run of breaks where a lone CR stands before a lone LF, the lone LFs go first.
private func ordered(_ text: [Unit]) -> [Unit] {
    var out = text
    var i = 0
    while i < out.count {
        var j = i
        while j < out.count, case .lineBreak = out[j] { j += 1 }
        if j > i {
            if (i..<j - 1).contains(where: { out[$0] == .lineBreak(.cr) && out[$0 + 1] == .lineBreak(.lf) }) {
                let lone = (i..<j).filter { out[$0] != .lineBreak(.crlf) }
                let feeds = lone.filter { out[$0] == .lineBreak(.lf) }.count
                for (k, place) in lone.enumerated() { out[place] = .lineBreak(k < feeds ? .lf : .cr) }
            }
            i = j
        } else {
            i += 1
        }
    }
    return out
}

private func applied(_ edits: [TextEdit], to text: String) -> String {
    let s = NSMutableString(string: text)
    edits.apply(to: s)
    return s as String
}

/// What the editor will do with an action: the rule, then the edits.
private func act(_ edits: [TextEdit], on text: String) -> String {
    applied(LineBreakRule.adjust(edits, in: text as NSString), to: text)
}

private func operations(_ text: String, _ lineEnding: LineEnding) -> LineOperations {
    LineOperations(text: text as NSString, lines: LineIndex(text as NSString), lineEnding: lineEnding)
}

private func autoIndent(_ text: String, _ lineEnding: LineEnding, language: SyntaxLanguage? = nil) -> AutoIndent {
    AutoIndent(text: text as NSString, lines: LineIndex(text as NSString), style: .spaces(2), tabWidth: 4,
               language: language, lineEnding: lineEnding)
}

/// Enter at `location`: the text and the line (from 0) and column of the caret.
private func enter(_ text: String, _ location: Int, _ lineEnding: LineEnding) -> (String, Int, Int, Int) {
    let insertion = autoIndent(text, lineEnding).newline(replacing: NSRange(location: location, length: 0))
    let out = act([insertion.edit], on: text)
    let caret = location + insertion.caretOffset
    let index = LineIndex(out as NSString)
    let line = index.line(at: caret)
    return (out, index.lineCount, line, caret - index.start(ofLine: line))
}

final class LineEndingIndexTests: XCTestCase {
    func testEveryKindEndsALine() {
        let index = LineIndex("a\r\nbb\nc\rd\r\r\n")
        XCTAssertEqual(index.starts, [0, 3, 6, 8, 10, 12])
        XCTAssertEqual((0..<index.lineCount).map { index.contentEnd(ofLine: $0) }, [1, 5, 7, 9, 10, 12])
        XCTAssertEqual((0..<index.lineCount).map { index.ending(ofLine: $0) }, [.crlf, .lf, .cr, .cr, .crlf, nil])
        XCTAssertEqual(LineEnding.allCases.map { index.count(of: $0) }, [1, 2, 2])
        XCTAssertEqual(index.line(at: 2), 0, "between CR and LF")
        let s = "a\r\nb\r" as NSString
        XCTAssertEqual((0...5).map { s.startsLine(at: $0) }, [true, false, false, true, false, true])
    }

    /// Random edits anywhere, also between CR and LF: the updated index equals the model.
    func testRandomEdits() {
        var random = SystemRandomNumberGenerator()
        let pieces = ["", "x", "\n", "\r", "\r\n", "a\rb", "\r\r\n\n", "\nz\r"]
        for _ in 0..<200 {
            let s = NSMutableString(string: "one\r\ntwo\nthree\r\rfour")
            let index = LineIndex(s)
            for _ in 0..<100 {
                let location = Int.random(in: 0...s.length, using: &random)
                let length = Int.random(in: 0...min(4, s.length - location), using: &random)
                let piece = pieces.randomElement(using: &random)!
                s.replaceCharacters(in: NSRange(location: location, length: length), with: piece)
                let inserted = (piece as NSString).length
                index.update(s, editedRange: NSRange(location: location, length: inserted), changeInLength: inserted - length)

                var starts = [0], offset = 0, kinds: [LineEnding] = []
                for unit in units(s as String) {
                    guard case .lineBreak(let kind) = unit else { offset += 1; continue }
                    offset += kind.sequence.utf16.count
                    starts.append(offset)
                    kinds.append(kind)
                }
                let note = (s as String).debugDescription
                XCTAssertEqual(index.starts, starts, note)
                XCTAssertEqual((0..<index.lineCount - 1).compactMap { index.ending(ofLine: $0) }, kinds, note)
                for kind in LineEnding.allCases {
                    XCTAssertEqual(index.count(of: kind), kinds.filter { $0 == kind }.count, note)
                }
                guard index.starts == starts else { return }
            }
        }
    }

    /// A break at every place of the 64 K pieces the text is read in.
    func testBreaksAcrossReadingChunks() {
        for padding in (1 << 16) - 3...(1 << 16) + 1 {
            let index = LineIndex((String(repeating: "x", count: padding) + "\r\n\ry") as NSString)
            XCTAssertEqual(index.starts, [0, padding + 2, padding + 3], "\(padding)")
            XCTAssertEqual(index.count(of: .crlf), 1, "\(padding)")
        }
    }
}

final class LineBreakRuleTests: XCTestCase {
    /// AC-23: Enter with CR at the end of a line that ends with LF.
    func testEnterBeforeALineFeed() {
        let r = enter("abc\ndef", 3, .cr)
        XCTAssertEqual(r.0, "abc\n\rdef")
        XCTAssertEqual([r.1, r.2, r.3], [3, 1, 0])
    }

    /// AC-24: the whole run of lone breaks is put in order.
    func testEnterInARunOfBreaks() {
        let first = enter("abc\n\ndef", 3, .cr)
        XCTAssertEqual(first.0, "abc\n\n\rdef")
        XCTAssertEqual([first.1, first.2, first.3], [4, 1, 0])
        let second = enter("a\r\rb", 3, .lf)
        XCTAssertEqual(second.0, "a\n\r\rb")
        XCTAssertEqual([second.1, second.2, second.3], [4, 3, 0])
    }

    /// AC-9: lines keep their breaks when moved and copied.
    func testLineCommandsKeepBreaks() {
        let text = "a\r\nb\nc"
        let up = operations(text, .cr).moveUp(NSRange(location: 5, length: 0))!
        XCTAssertEqual(act([up.edit], on: text), "a\r\nc\nb")
        XCTAssertEqual(up.selection, NSRange(location: 3, length: 0))
        let copy = operations(text, .cr).duplicate(NSRange(location: 0, length: 0))
        XCTAssertEqual(act([copy.edit], on: text), "a\r\na\r\nb\nc")
        XCTAssertEqual(copy.selection, NSRange(location: 3, length: 0))
    }

    /// AC-25: moving lines meets an empty line with another break.
    func testMovedLineBeforeAnEmptyOne() {
        let text = "a\rb\n\nc"
        let up = operations(text, .lf).moveUp(NSRange(location: 2, length: 0))!
        XCTAssertEqual(act([up.edit], on: text), "b\na\n\rc")
        XCTAssertEqual(LineIndex("b\na\n\rc").lineCount, 4)
    }

    /// AC-31: the last line goes together with the whole break before it.
    func testDeletingTheLastLine() {
        for (text, out) in [("a\nb\r\nc", "a\nb"), ("a\rb\nc", "a\rb"), ("a\r\nb", "a")] {
            let r = operations(text, .lf).delete(NSRange(location: (text as NSString).length, length: 0))
            XCTAssertEqual(act([r.edit], on: text), out, text.debugDescription)
        }
    }

    func testNothingToDo() {
        let edits = [TextEdit(NSRange(location: 1, length: 0), "\n"), TextEdit(NSRange(location: 3, length: 1), "x")]
        XCTAssertEqual(LineBreakRule.adjust(edits, in: "a\nb\nc"), edits)
        XCTAssertEqual(LineBreakRule.adjust(edits, in: "a\r\nb\r\nc"), edits)
    }

    func testSeveralEditsInOneRunBecomeOne() {
        // Two carets type CR around one of the line feeds of a run.
        let edits = [TextEdit(NSRange(location: 1, length: 0), "\r"), TextEdit(NSRange(location: 2, length: 0), "\r")]
        let out = LineBreakRule.adjust(edits, in: "a\n\nb")
        XCTAssertEqual(out, [TextEdit(NSRange(location: 1, length: 2), "\n\n\r\r")])
    }

    /// Random actions of several edits against the model: the text, the kinds, the lines and the carets.
    func testAgainstTheModel() {
        var random = SystemRandomNumberGenerator()
        let parts = ["\n", "\r", "\r\n", "x"]
        func text(_ most: Int) -> String {
            (0..<Int.random(in: 0...most, using: &random)).map { _ in parts.randomElement(using: &random)! }.joined()
        }
        var reordered = 0
        for _ in 0..<60_000 {
            let source = text(10)
            let model = units(source)
            var offsets = [0]
            for unit in model {
                if case .lineBreak(.crlf) = unit { offsets.append(offsets.last! + 2) } else { offsets.append(offsets.last! + 1) }
            }
            // Non-overlapping edits between whole characters.
            var edits: [TextEdit] = [], literal: [Unit] = [], carets: [(offset: Int, line: Int)] = []
            var from = 0, offset = 0
            let cuts = (0..<2 * Int.random(in: 1...3, using: &random))
                .map { _ in Int.random(in: 0...model.count, using: &random) }.sorted()
            for k in stride(from: 0, to: cuts.count, by: 2) {
                let a = cuts[k], b = cuts[k + 1], replacement = text(3)
                if a < from || (a == b && replacement.isEmpty) || offsets[a] == edits.last?.range.location { continue }
                edits.append(TextEdit(NSRange(location: offsets[a], length: offsets[b] - offsets[a]), replacement))
                literal += model[from..<a]
                literal += units(replacement)
                offset += offsets[a] - offsets[from] + replacement.utf16.count
                let line = literal.filter { if case .lineBreak = $0 { return true } else { return false } }.count
                carets.append((offset, line))
                from = b
            }
            literal += model[from...]
            if edits.isEmpty { continue }

            let adjusted = LineBreakRule.adjust(edits.shuffled(), in: source as NSString)
            let out = applied(adjusted, to: source)
            let want = ordered(literal)
            let note = "\(source.debugDescription) \(edits) -> \(out.debugDescription)"
            guard out == string(want), units(out) == want else { return XCTFail("want \(string(want).debugDescription) " + note) }
            let index = LineIndex(out as NSString)
            for caret in carets where index.line(at: caret.offset) != caret.line { return XCTFail("caret \(caret) " + note) }
            if want != literal { reordered += 1 }
        }
        XCTAssertGreaterThan(reordered, 1_000)
    }
}

final class LineEndingEditingTests: XCTestCase {
    private func run(_ text: String, _ result: LineOperations.Result?) -> String? {
        result.map { act([$0.edit], on: text) }
    }

    func testMovingAndCopyingTheLastLine() {
        let text = "a\r\nb"
        let ops = operations(text, .cr)
        XCTAssertEqual(run(text, ops.moveUp(NSRange(location: 3, length: 0))), "b\r\na")
        XCTAssertEqual(run(text, ops.moveDown(NSRange(location: 0, length: 0))), "b\r\na")
        XCTAssertEqual(ops.moveDown(NSRange(location: 0, length: 0))?.selection, NSRange(location: 3, length: 0))
        XCTAssertEqual(run(text, ops.duplicate(NSRange(location: 3, length: 0))), "a\r\nb\rb")
        XCTAssertEqual(ops.duplicate(NSRange(location: 3, length: 0)).selection, NSRange(location: 5, length: 0))
    }

    func testMovingInTheMiddle() {
        let text = "a\rbb\r\nccc\nd"
        let down = operations(text, .lf).moveDown(NSRange(location: 0, length: 0))!
        XCTAssertEqual(run(text, down), "bb\r\na\rccc\nd")
        XCTAssertEqual(down.selection, NSRange(location: 4, length: 0))
        let up = operations(text, .lf).moveUp(NSRange(location: 6, length: 0))!
        XCTAssertEqual(run(text, up), "a\rccc\nbb\r\nd")
        XCTAssertEqual(up.selection, NSRange(location: 2, length: 0))
    }

    func testIndentAndOutdentKeepBreaks() {
        let text = "a\r\nb\rc\n\nd"
        let all = NSRange(location: 0, length: (text as NSString).length)
        XCTAssertEqual(run(text, operations(text, .lf).indent(all, unit: "  ")), "  a\r\n  b\r  c\n\n  d")
        let indented = "\ta\r\n\tb\r\tc"
        let whole = NSRange(location: 0, length: (indented as NSString).length)
        XCTAssertEqual(run(indented, operations(indented, .lf).outdent(whole, tabWidth: 4)), "a\r\nb\rc")
        // A line left empty brings a CR and a LF together.
        let blank = "\ta\r\t\n\tb"
        let out = operations(blank, .lf).outdent(NSRange(location: 0, length: 7), tabWidth: 4)
        XCTAssertEqual(run(blank, out), "a\n\rb")
    }

    func testChangeCaseKeepsBreaks() {
        let text = "a\r\nb\rc"
        for mode in [CaseChange.upper, .invert, .title] {
            let out = run(text, operations(text, .lf).changeCase(NSRange(location: 0, length: 6), to: mode))
            XCTAssertEqual(out, "A\r\nB\rC")
        }
    }

    func testBlockRows() {
        let text = "ab\r\ncd\ref" as NSString
        let editor = BlockEditor(text: text, lines: LineIndex(text), columns: Columns(tabWidth: 4), lineEnding: .cr)
        let block = BlockSelection(anchorLine: 0, anchorColumn: 0, headLine: 2, headColumn: 1)
        XCTAssertEqual(editor.copyText(block), "a\rc\re")
        XCTAssertEqual(applied(editor.paste("1\r\n2\r3", into: block).edits, to: text as String), "1b\r\n2d\r3f")
        let bottom = BlockSelection(lines: 2...2, column: 0)
        XCTAssertEqual(applied(editor.paste("1\n2\n3", into: bottom).edits, to: text as String), "ab\r\ncd\r1ef\r2\r3")
    }

    func testDeletingAtSeveralCaretsTakesCRLFWhole() {
        let text = "a\r\nb\r\nc"
        let back = MultiCursor.deleteBackward(ranges: [NSRange(location: 3, length: 0), NSRange(location: 6, length: 0)],
                                              in: text as NSString)
        XCTAssertEqual(applied(back.edits, to: text), "abc")
        XCTAssertEqual(back.carets, [1, 2])
        let forward = MultiCursor.deleteForward(ranges: [NSRange(location: 1, length: 0), NSRange(location: 4, length: 0)],
                                                in: text as NSString)
        XCTAssertEqual(applied(forward.edits, to: text), "abc")
    }

    func testEnterInsertsTheGivenBreak() {
        let language = SyntaxLanguage.withID("swift")
        let insertion = autoIndent("f {}", .crlf, language: language).newline(replacing: NSRange(location: 3, length: 0))
        XCTAssertEqual(insertion.edit.replacement, "\r\n  \r\n")
        XCTAssertEqual(insertion.caretOffset, 4)
        XCTAssertEqual(enter("  a\r  b", 3, .cr).0, "  a\r  \r  b")
    }

    func testIndentDetectionWithCRAndCRLF() {
        for br in ["\r", "\r\n"] {
            let text = ["a {", "  b {", "    c", "  }", "}"].joined(separator: br) as NSString
            XCTAssertEqual(IndentStyle.detect(in: text, defaultStyle: .spaces(4)), .spaces(2), br.debugDescription)
        }
        // A CRLF is one of the lines looked at, not two.
        XCTAssertEqual(IndentStyle.detect(in: "a\r\n\tb", defaultStyle: .spaces(4), maxLines: 2), .tabs)
    }

    func testSearchWindowDoesNotCutCRLF() {
        let s = "one\r\ntwo\rthree\r\nfour" as NSString
        func slice(_ location: Int, _ length: Int) -> String {
            TextSearch.slice(s, NSRange(location: location, length: length)).0
        }
        XCTAssertEqual(slice(6, 1), "two")
        XCTAssertEqual(slice(10, 2), "three")
        XCTAssertEqual(slice(4, 2), "one\r\ntwo", "starts between CR and LF")
        XCTAssertEqual(slice(0, 4), "one\r\n", "ends between CR and LF")
    }
}
