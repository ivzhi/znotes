import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// What znotes draws itself the way the Markdown page does: the numbers of `page.css`, colors, code in a line.
final class PageLookTests: DecorationTestCase {
    private static let css: String = {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return (try? String(contentsOf: package.appendingPathComponent("plugins/markdown/assets/page.css"), encoding: .utf8)) ?? ""
    }()

    /// The value of a property in the n-th rule with exactly this selector.
    private func css(_ selector: String, _ property: String, _ n: Int = 0, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let bodies = Self.css.components(separatedBy: "}").compactMap { rule -> String? in
            guard let brace = rule.range(of: "{", options: .backwards) else { return nil }
            let name = rule[..<brace.lowerBound].components(separatedBy: "*/").last!.components(separatedBy: "{").last!
            return name.trimmingCharacters(in: .whitespacesAndNewlines) == selector ? String(rule[brace.upperBound...]) : nil
        }
        let values = bodies.compactMap { body in
            body.components(separatedBy: ";").map { $0.components(separatedBy: ":") }
                .first { $0[0].trimmingCharacters(in: .whitespacesAndNewlines) == property }?.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
        }
        return try XCTUnwrap(values.indices.contains(n) ? values[n] : nil, "\(property) of \(selector)", file: file, line: line)
    }

    private func numbers(_ selector: String, _ property: String) throws -> [Double] {
        try css(selector, property).components(separatedBy: " ").map { try XCTUnwrap(Double($0.replacingOccurrences(of: "em", with: "").replacingOccurrences(of: "px", with: "")), $0) }
    }

    func testThePageHasTheSameNumbers() throws {
        XCTAssertTrue(try css("body", "font").contains("/\(PageLook.line) "))
        XCTAssertEqual(try numbers("th, td", "padding"), [PageLook.cellPadding.height, PageLook.cellPadding.width])
        XCTAssertEqual(try css("th, td", "border"), "1px solid var(--line)")
        XCTAssertEqual(try css("th", "font-weight"), "600")
        XCTAssertEqual(try css("th", "background"), "var(--soft)")
        XCTAssertEqual(try numbers("code", "padding"), [PageLook.codePadding.height, PageLook.codePadding.width])
        XCTAssertEqual(try numbers("code", "border-radius"), [PageLook.codeRadius])
        XCTAssertEqual(try css("code", "background"), "var(--soft)")
        XCTAssertEqual(try css("mark", "background"), "var(--mark)")
        for (n, page) in [PageLook.light, PageLook.dark].enumerated() {
            for (name, color) in [("--back", page.back), ("--soft", page.soft), ("--line", page.line), ("--mark", page.mark)] {
                XCTAssertEqual(HexColor(try css(":root", name, n)), color, "\(name) \(n)")
            }
        }
    }

    // MARK: Colors

    private let keys: [(name: String, key: KeyPath<PageLook.Colors, HexColor>)] = [("soft", \.soft), ("line", \.line), ("mark", \.mark)]

    /// `color` over the background, in channels from 0 to 255.
    private func over(_ background: HexColor, _ color: NSColor) throws -> [Double] {
        let c = try XCTUnwrap(color.usingColorSpace(.sRGB))
        let opacity = Double(c.alphaComponent)
        // Step by step: in one expression it takes the compiler too long.
        func channel(_ top: CGFloat, _ bottom: Double) -> Double {
            let own: Double = Double(top) * 255 * opacity
            let under: Double = bottom * (1 - opacity)
            return own + under
        }
        let under: [Double] = hexChannels(background)
        return [channel(c.redComponent, under[0]), channel(c.greenComponent, under[1]), channel(c.blueComponent, under[2])]
    }

    private func hex(_ c: [Double]) -> HexColor {
        var rgb: UInt32 = 0
        for channel in c { rgb = rgb << 8 | UInt32(channel.rounded()) }
        return HexColor(rgb: rgb)
    }

    func testOnWhiteTheColorsAreThoseOfThePage() throws {
        for (name, key) in keys {
            let drawn = try over(PageLook.light.back, PageLook.color(key, on: PageLook.light.back)), page = hexChannels(PageLook.light[keyPath: key])
            for (a, b) in zip(drawn, page) { XCTAssertEqual(a, b, accuracy: 1, name) }
        }
    }

    private func hexChannels(_ c: HexColor) -> [Double] { [c.red, c.green, c.blue].map(Double.init) }

    /// Backgrounds of the schemes and some a user may choose, in either theme.
    func testTheContrastIsTheSameOnEveryBackground() throws {
        let some = [0xFFFFFF, 0xFDF6E3, 0xF0F0F0, 0x2E3440, 0x242933, 0x1E1E1E, 0x000000, 0x102030, 0x004010].map { HexColor(rgb: $0) }
        XCTAssertEqual(PageLook.color(\.mark, on: HexColor(rgb: 0xFFE680)).alphaComponent, 0.5, "yellow on yellow")
        for background in some {
            let page = background.isLight ? PageLook.light : PageLook.dark
            for (name, key) in keys {
                let color = PageLook.color(key, on: background)
                XCTAssertLessThanOrEqual(color.alphaComponent, 0.5, "the selection is seen under it")
                let got = hex(try over(background, color)).contrast(with: background), wanted = page[keyPath: key].contrast(with: page.back)
                XCTAssertEqual(got, wanted, accuracy: 0.05 * wanted, "\(name) on \(background.string)")
            }
        }
    }

    func testTokensFollowTheBackgroundOfTheSettings() throws {
        make("a")
        defer { Theme.setBackgrounds(AppSettings().colors) }
        func shown(_ appearance: NSAppearance.Name) throws -> HexColor {
            var c: NSColor?
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance { c = Theme.color(token: Decoration.Color.codeBackground.rawValue)?.usingColorSpace(.sRGB) }
            return hex(try over(HexColor(rgb: 0xFFFFFF), try XCTUnwrap(c)))
        }
        XCTAssertEqual(try shown(.aqua), PageLook.light.soft)
        let dark = try shown(.darkAqua)
        var s = AppSettings()
        s.colors.light.editorBackground = HexColor(rgb: 0x102030)
        editor.apply(settings: s)
        XCTAssertNotEqual(try shown(.aqua), PageLook.light.soft)
        XCTAssertEqual(try shown(.darkAqua), dark)
    }

    /// Not only what is drawn later follows the background. Pictures would not show it: they draw everything. A paragraph without colors is not drawn again.
    func testParagraphsAreDrawnAgainOnAnotherBackground() throws {
        defer { Theme.setBackgrounds(AppSettings().colors) }
        var s = AppSettings()
        s.highlightCurrentLine = false
        make("`nn` a\nmark\nplain\nx", settings: s)
        select(tv.text.length)
        var mark = Decoration(.style, range("mark"))
        mark.background = Decoration.Color.highlight.rawValue
        set(code() + [mark])
        func fragment(_ part: String) throws -> InvisiblesLayoutFragment {
            let tlm = try XCTUnwrap(tv.textLayoutManager), at = try XCTUnwrap(tlm.location(tlm.documentRange.location, offsetBy: range(part).location))
            return try XCTUnwrap(tlm.textLayoutFragment(for: at) as? InvisiblesLayoutFragment)
        }
        /// macOS 15 does not draw in `displayIfNeeded` a window that was never shown.
        func waitUntil(_ isDrawn: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            repeat {
                window.displayIfNeeded()
                CATransaction.flush()
                settle()
            } while !isDrawn() && Date() < deadline
        }
        let all = try ["nn", "mark", "plain"].map(fragment)
        waitUntil { all.allSatisfy { $0.drawings > 0 } }
        XCTAssertTrue(all.allSatisfy { $0.drawings > 0 })
        let plain = all[2].drawings, layouts = InvisiblesLayoutFragment.layouts
        for background in [0x102030, 0xFDF6E3, 0xFFFFFF].map({ HexColor(rgb: $0) }) {
            let before = all.map(\.drawings)
            s.colors.light.editorBackground = background
            editor.apply(settings: s)
            waitUntil { all[0].drawings > before[0] && all[1].drawings > before[1] }
            XCTAssertGreaterThan(all[0].drawings, before[0], "code, \(background.string)")
            XCTAssertGreaterThan(all[1].drawings, before[1], "a highlight, \(background.string)")
        }
        XCTAssertEqual(all[2].drawings, plain)
        XCTAssertEqual(InvisiblesLayoutFragment.layouts, layouts)
    }

    // MARK: Code in a line

    /// Code from the first to the last mark, the marks are hidden outside of the line with the caret.
    private func code(_ n: Int = 0) -> [Decoration] {
        let open = range("`", 2 * n).location, close = NSMaxRange(range("`", 2 * n + 1))
        var style = Decoration(.style, NSRange(location: open, length: close - open))
        style.styleFlags = Decoration.Styles.mono.rawValue
        style.fontScale = 0.92
        style.background = Decoration.Color.codeBackground.rawValue
        return [style] + [open, close - 1].map { Decoration(.hide, NSRange(location: $0, length: 1), reveal: .onItsLines) }
    }

    /// The left and right edges of what is drawn around the n-th code, in the coordinates of the text view.
    private func box(_ n: Int = 0, row: Int = 0, file: StaticString = #filePath, line: UInt = #line) throws -> (left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) {
        let picture = Picture(tv), rows = tv.drawnRows
        let r = try XCTUnwrap(rows.indices.contains(row) ? rows[row] : nil, file: file, line: line), back = picture.color(tv.visibleRect.maxX - 2, r.maxY - 1)
        let inside = tv.caretRect(at: range("`", 2 * n).location + 1)!.minX + 1
        func isBack(_ x: CGFloat, _ y: CGFloat) -> Bool { picture.color(x, y) == back }
        // Under the letters there is only the background.
        let y = r.minY + tv.font!.ascender + 1.5
        var left = inside, right = inside, top = y, bottom = y
        while !isBack(left - 0.5, y), left > 0 { left -= 0.5 }
        while !isBack(right + 0.5, y), right < tv.bounds.maxX { right += 0.5 }
        while !isBack(inside, top - 0.5), top > r.minY - 20 { top -= 0.5 }
        while !isBack(inside, bottom + 0.5), bottom < r.maxY + 20 { bottom += 0.5 }
        return (left, right, top, bottom)
    }

    /// The paddings are beside the letters, not over them: at the start of a line, in a word and at its end.
    func testPaddingsOfCode() throws {
        for size in [9.0, 13, 24] {
            var s = AppSettings()
            (s.fontSize, s.highlightCurrentLine) = (size, false)
            // With lines between them: in a small font the backgrounds of two rows touch.
            make("`nn` a\n\na`nn`a\n\na `nn`\nx", settings: s)
            select(tv.text.length)
            set((0..<3).flatMap(code))
            let pad = 0.35 * 0.92 * size
            for n in 0..<3 {
                let open = range("`", 2 * n).location, first = try XCTUnwrap(tv.caretRect(at: open)).minX + pad, last = try XCTUnwrap(tv.caretRect(at: open + 3)).minX
                let look = try XCTUnwrap(paragraph(at: open)?.look?.backgrounds.first), drawn = try XCTUnwrap(look.code)
                XCTAssertEqual(drawn.font.pointSize, 0.92 * size, accuracy: 0.01)
                XCTAssertEqual(look.range, NSRange(location: open + 1 - paragraph(at: open)!.start, length: 2))
                XCTAssertTrue(drawn.padsStart && drawn.padsEnd && drawn.starts && drawn.ends)
                let edges = try box(n, row: 2 * n), letter = ("a" as NSString).size(withAttributes: [.font: tv.font!]).width
                XCTAssertEqual(edges.left, first - pad, accuracy: 1.5, "\(n), \(size)")
                XCTAssertEqual(edges.right, last + pad, accuracy: 1.5, "\(n), \(size)")
                // The text around starts after them.
                if n == 1 { XCTAssertEqual(try XCTUnwrap(tv.caretRect(at: open + 5)).minX - letter, last + pad, accuracy: 0.6, "\(size)") }
                XCTAssertEqual(last - first, 2 * ("n" as NSString).size(withAttributes: [.font: drawn.font]).width, accuracy: 0.6, "\(n), \(size)")
            }
        }
    }

    /// The marks are seen in the line with the caret, and take the place of the paddings; no row moves.
    func testCodeWithTheCaret() throws {
        make("a `nn` b\nx")
        select(9)
        set(code())
        let y = y(ofLine: 1)
        XCTAssertNotNil(attribute(.kern, at: 2, as: CGFloat.self))
        select(4)
        XCTAssertNil(attribute(.kern, at: 2, as: CGFloat.self))
        let look = try XCTUnwrap(paragraph(at: 0)?.look?.backgrounds.first)
        XCTAssertEqual(look.range, NSRange(location: 2, length: 4))
        XCTAssertEqual([look.code?.padsStart, look.code?.padsEnd, look.code?.starts], [false, false, true])
        XCTAssertEqual(self.y(ofLine: 1), y, accuracy: 0.5)
    }

    /// Code over two lines has its paddings at its own ends only.
    func testCodeOverTwoLines() throws {
        make("a `nn\nnn` b\nx")
        select(tv.text.length)
        set(code())
        let first = try XCTUnwrap(paragraph(at: 0)?.look?.backgrounds.first?.code), second = try XCTUnwrap(paragraph(at: 6)?.look?.backgrounds.first?.code)
        XCTAssertEqual([first.padsStart, first.starts, first.padsEnd, first.ends], [true, true, false, false])
        XCTAssertEqual([second.padsStart, second.starts, second.padsEnd, second.ends], [false, false, true, true])
    }

    /// In a heading the background is higher than the row, and is not cut.
    func testCodeInAHeadingIsNotCut() throws {
        make("a\n`nn`\n\nx")
        select(tv.text.length)
        var heading = Decoration(.style, range("`nn`")), block = Decoration(.block, range("`nn`")), layout = Decoration.Layout()
        heading.fontScale = 2
        layout.lineHeight = 2.5
        block.layout = layout
        set([heading, block] + code())
        let edges = try box(row: 1), font = try XCTUnwrap(paragraph(at: 2)?.look?.backgrounds.first?.code).font
        XCTAssertEqual(edges.bottom - edges.top, font.ascender - font.descender + 0.3 * font.pointSize, accuracy: 2)
    }
}
