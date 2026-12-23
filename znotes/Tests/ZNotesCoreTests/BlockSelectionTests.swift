import XCTest
@testable import ZNotesCore

final class BlockSelectionTests: XCTestCase {
    private func editor(_ text: String, tab: Int = 4) -> (NSMutableString, BlockEditor) {
        let s = NSMutableString(string: text)
        return (s, BlockEditor(text: s, lines: LineIndex(s), columns: Columns(tabWidth: tab)))
    }

    private func apply(_ s: NSMutableString, _ edits: [TextEdit]) -> String {
        edits.apply(to: s)
        return s as String
    }

    func testTypingIntoZeroWidthBlockInsertsOnEveryLine() {
        let (s, e) = editor("alpha\nbeta\ngamma")
        let r = e.type("X", into: BlockSelection(lines: 0...2, column: 2))
        XCTAssertEqual(apply(s, r.edits), "alXpha\nbeXta\ngaXmma")
        XCTAssertEqual(r.selection, BlockSelection(lines: 0...2, column: 3))
    }

    func testTypingReplacesBlockContentsOnEveryLine() {
        let (s, e) = editor("abcdef\nabcdef\nabcdef")
        let r = e.type("--", into: BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 2, headColumn: 4))
        XCTAssertEqual(apply(s, r.edits), "a--ef\na--ef\na--ef")
        XCTAssertEqual(r.selection, BlockSelection(lines: 0...2, column: 3))
    }

    func testVirtualSpacesPadShortLines() {
        let (s, e) = editor("long line\nab\n\nlong line")
        let r = e.type("|", into: BlockSelection(lines: 0...3, column: 5))
        XCTAssertEqual(apply(s, r.edits), "long |line\nab   |\n     |\nlong |line")
    }

    func testBlockAcrossShortLineReplacesOnlyExistingText() {
        let (s, e) = editor("0123456789\n012\n0123456789")
        let r = e.type("#", into: BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 2, headColumn: 6))
        XCTAssertEqual(apply(s, r.edits), "01#6789\n01#\n01#6789")
    }

    func testCopyBlock() {
        let (_, e) = editor("0123456789\n01\n0123456789")
        let b = BlockSelection(anchorLine: 2, anchorColumn: 6, headLine: 0, headColumn: 2) // reversed corners
        XCTAssertEqual(e.copyText(b), "2345\n\n2345")
    }

    func testCopyBlockCountsTabsAsColumns() {
        let (_, e) = editor("\tabc\n....abc", tab: 4)
        XCTAssertEqual(e.copyText(BlockSelection(anchorLine: 0, anchorColumn: 4, headLine: 1, headColumn: 6)), "ab\nab")
    }

    func testPasteNLinesIntoNLineBlockPutsEachLineInItsRow() {
        let (s, e) = editor("a=;\nbb=;\nccc=;")
        // zero-width block at column 5 (past the end of the first two lines)
        let r = e.paste("1\n22\n333", into: BlockSelection(lines: 0...2, column: 5))
        XCTAssertEqual(apply(s, r.edits), "a=;  1\nbb=; 22\nccc=;333")
    }

    func testPasteNLinesReplacesBlockSelection() {
        let (s, e) = editor("x[aa]x\nx[bb]x\nx[cc]x")
        let r = e.paste("1\n2\n3\n", into: BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 2, headColumn: 4))
        XCTAssertEqual(apply(s, r.edits), "x[1]x\nx[2]x\nx[3]x")
    }

    func testPasteSingleLineGoesIntoEveryRow() {
        let (s, e) = editor("a\nb\nc")
        let r = e.paste("+", into: BlockSelection(lines: 0...2, column: 0))
        XCTAssertEqual(apply(s, r.edits), "+a\n+b\n+c")
    }

    func testPasteMoreLinesThanBlockExtendsDownAndAppendsLines() {
        let (s, e) = editor("aa\nbb")
        let r = e.paste("1\n2\n3", into: BlockSelection(lines: 0...0, column: 1))
        XCTAssertEqual(apply(s, r.edits), "a1a\nb2b\n 3")
        XCTAssertEqual(r.selection.lines, 0...2)
    }

    func testPasteMoreLinesThanWideBlockKeepsUnselectedTextBelow() {
        let (s, e) = editor("abcd\nefgh\nijkl")
        // Block "bc" on line 0 only; lines below were not selected and must not lose "fg" / "jk".
        let r = e.paste("X\nY\nZ", into: BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 0, headColumn: 3))
        XCTAssertEqual(apply(s, r.edits), "aXd\neYfgh\niZjkl")
        XCTAssertEqual(r.selection, BlockSelection(lines: 0...2, column: 2))
    }

    func testPasteMoreLinesThanWideBlockPadsShortLinesAndAppends() {
        let (s, e) = editor("abcd\nefgh\ni")
        let r = e.paste("1\n2\n3\n4", into: BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 1, headColumn: 4))
        XCTAssertEqual(apply(s, r.edits), "ab1\nef2\ni 3\n  4")
        XCTAssertEqual(r.selection.lines, 0...3)
    }

    func testDeleteBackwardInZeroWidthBlock() {
        let (s, e) = editor("abc\nabc\na")
        let r = e.deleteBackward(BlockSelection(lines: 0...2, column: 2))
        // The third line is shorter: the caret sits in virtual space there, nothing to delete.
        XCTAssertEqual(apply(s, r.edits), "ac\nac\na")
        XCTAssertEqual(r.selection, BlockSelection(lines: 0...2, column: 1))
    }

    func testDeleteBlockContents() {
        let (s, e) = editor("abcd\nabcd")
        let r = e.deleteForward(BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 1, headColumn: 3))
        XCTAssertEqual(apply(s, r.edits), "ad\nad")
        XCTAssertEqual(r.selection, BlockSelection(lines: 0...1, column: 1))
    }

    func testDeleteForwardInZeroWidthBlock() {
        let (s, e) = editor("abc\nabc")
        let r = e.deleteForward(BlockSelection(lines: 0...1, column: 0))
        XCTAssertEqual(apply(s, r.edits), "bc\nbc")
    }

    func testMultiCursorTyping() {
        let s = NSMutableString(string: "a b c")
        let r = MultiCursor.type("X", ranges: [NSRange(location: 4, length: 0), NSRange(location: 0, length: 1)])
        r.edits.apply(to: s)
        XCTAssertEqual(s as String, "X b Xc")
        XCTAssertEqual(r.carets, [1, 5])
    }

    func testMultiCursorDeleteBackward() {
        let s = NSMutableString(string: "ab cd")
        let r = MultiCursor.deleteBackward(ranges: [NSRange(location: 2, length: 0), NSRange(location: 5, length: 0)], in: s)
        r.edits.apply(to: s)
        XCTAssertEqual(s as String, "a c")
        XCTAssertEqual(r.carets, [1, 3])
    }

    func testColumnsSnapInsideTab() {
        let s: NSString = "\tx"
        let c = Columns(tabWidth: 4)
        XCTAssertEqual(c.column(of: 1, lineStart: 0, in: s), 4)
        XCTAssertEqual(c.location(forColumn: 2, lineStart: 0, lineEnd: 2, in: s).location, 0)
        XCTAssertEqual(c.location(forColumn: 7, lineStart: 0, lineEnd: 2, in: s).virtual, 2)
    }
}
