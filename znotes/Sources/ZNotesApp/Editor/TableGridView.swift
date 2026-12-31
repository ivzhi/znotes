import AppKit
import ZNotesCore
import ZNotesPlugins

/// A table shown as a grid. It draws the cells from the source of the document and keeps nothing of its own: the cell with
/// the cursor is a `TableCellEditor` on top of it, which works on the same source.
///
/// Its coordinates are those of the whole table. A long table has a view only for the part around the screen.
final class TableGridView: NSView {
    /// How cells look. One for all the tables of a tab.
    struct Style {
        var styler: DecorationStyler
        var font: NSFont
        var color: NSColor
        var background: NSColor
    }

    /// The cell with the cursor: its source is shown, not the text without markup.
    struct Active: Equatable {
        var cell: Int
        /// In the document.
        var shown: NSRange
        /// The text of the cell together with what an input method has not finished.
        var composed: NSAttributedString?
    }

    /// One cell as it is drawn.
    private struct Look {
        var source = ""
        var marks: [Decoration] = []
        var isMade = false
        var isActive = false
        var alignment = TableGrid.Alignment.none
        var text = NSAttributedString()
        /// Without wrapping.
        var width: CGFloat = 0
        /// The longest word. Measured when the table does not fit.
        var word: CGFloat?
        var isOneLine = true
        /// Each is the same for all its widths. All that were needed so far: when a row gets one more line, the scroll bar may
        /// go and come back, and the table is measured in two rooms in turn.
        var heights: [(widths: ClosedRange<CGFloat>, height: CGFloat)] = []
    }

    /// Around the text of a cell, in whole points: the text stands on them.
    private var padding: NSSize {
        NSSize(width: (PageLook.cellPadding.width * font.pointSize).rounded(), height: (PageLook.cellPadding.height * font.pointSize).rounded())
    }
    private var font: NSFont = .systemFont(ofSize: 13)
    private static let line: CGFloat = 1, narrowest: CGFloat = 24
    /// A higher table gets a view only for a part of it.
    private static let tallest: CGFloat = 4_000

    let id: DecorationStore.WidgetID
    private(set) var grid: TableGrid
    /// Of the table in the document.
    private(set) var start = 0
    private(set) var active: Active?
    private var looks: [Look] = []
    /// Left and top edges of the columns and rows, and the end of the last one.
    private var columns: [CGFloat] = [0], rows: [CGFloat] = [0]
    private var room: CGFloat = 0
    private var isMeasured = false
    private weak var owner: EditorDecorations?
    /// The whole table is selected.
    var isTaken = false {
        didSet { if isTaken != oldValue { needsDisplay = true } }
    }

    /// Cells whose look was made so far (tests: a key makes only one).
    private(set) var cellsMade = 0
    /// Times the height of a cell was not known for a width (tests).
    private(set) var heightsMeasured = 0

    init(id: DecorationStore.WidgetID, grid: TableGrid, owner: EditorDecorations) {
        self.id = id
        self.grid = grid
        self.owner = owner
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.table)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    // MARK: Content

    /// Takes the table as it is in the text now. `changed`: only cells in these ranges can look different; nil: all.
    /// `isRestyled`: the font or the colors are others. `cuts` returns where the chains in a range of the document are
    /// divided, `marks` its decorations.
    func update(_ new: TableGrid, start: Int, active: Active?, changed: [NSRange]?, isRestyled: Bool = false, text: NSString, style: Style,
                cuts: (NSRange) -> [Int], marks: (NSRange) -> [Decoration]) {
        let sameShape = new.cells.count == looks.count && new.alignments == grid.alignments
        let oldActive = self.active
        if new.columns != grid.columns || new.rows != grid.rows { cells = nil }
        if font != style.font {
            font = style.font
            isMeasured = false
        }
        grid = new
        self.start = start
        self.active = active
        var stale: [Int]
        if let changed, sameShape, !isRestyled {
            var set = IndexSet(changed.flatMap(cells(touching:)))
            for i in [oldActive?.cell, active?.cell] { if let i, grid.cells.indices.contains(i) { set.insert(i) } }
            stale = Array(set)
        } else {
            stale = Array(grid.cells.indices)
            looks = Array((looks + Array(repeating: Look(), count: max(0, stale.count - looks.count))).prefix(stale.count))
        }
        // Many cells: all their decorations at once.
        var found: [Int: [Decoration]] = [:]
        if stale.count > 20, let first = grid.cells.first, let last = grid.cells.last {
            for d in marks(NSRange(location: start + first.place.location, length: NSMaxRange(last.place) - first.place.location)) {
                for i in cells(touching: d.range) { found[i, default: []].append(d) }
            }
        }
        for i in stale {
            let isActive = active?.cell == i
            let range = isActive ? active!.shown : NSRange(location: start + grid.cells[i].range.location, length: grid.cells[i].range.length)
            guard NSMaxRange(range) <= text.length else { continue }
            var own = range.length == 0 ? [] : stale.count > 20 ? found[i] ?? [] : marks(range)
            for k in own.indices {
                own[k].id = 0
                own[k].range.location -= range.location
            }
            let source = text.substring(with: range), alignment = grid.alignments[i % grid.columns]
            let old = looks[i]
            if old.isMade, !isRestyled, old.source == source, old.marks == own, old.isActive == isActive, old.alignment == alignment,
               !isActive || active?.composed == nil && oldActive?.composed == nil { continue }
            looks[i] = make(source, own, cuts: cuts(range).map { $0 - range.location }, isActive: isActive, isHeader: i < grid.columns, alignment, style)
            if isActive, let composed = active?.composed { looks[i] = measured(looks[i], composed) }
            cellsMade += 1
            isMeasured = false
            setNeedsDisplay(rect(of: i))
        }
        if !sameShape { isMeasured = false }
        if !isMeasured, room > 0 { measure() }
    }

    /// Cells of the rows are in the order of the text.
    private func cells(touching range: NSRange) -> [Int] {
        let from = range.location - start, to = NSMaxRange(range) - start
        var low = 0, high = grid.cells.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(grid.cells[middle].place) < from { low = middle + 1 } else { high = middle }
        }
        var out: [Int] = []
        while low < grid.cells.count, grid.cells[low].place.location <= to {
            out.append(low)
            low += 1
        }
        return out
    }

    private func make(_ source: String, _ marks: [Decoration], cuts: [Int], isActive: Bool, isHeader: Bool, _ alignment: TableGrid.Alignment, _ style: Style) -> Look {
        var look = Look(source: source, marks: marks, isMade: true, isActive: isActive, alignment: alignment)
        let paragraph = NSMutableParagraphStyle()
        switch alignment {
        case .center: paragraph.alignment = .center
        case .right: paragraph.alignment = .right
        default: paragraph.alignment = .left
        }
        let s = NSMutableAttributedString(string: source, attributes: [.font: style.font, .foregroundColor: style.color, .paragraphStyle: paragraph])
        for k in stride(from: 0, to: cuts.count, by: 2) {
            s.addAttribute(.pieceInCell, value: true, range: NSRange(location: cuts[k], length: (k + 1 < cuts.count ? cuts[k + 1] : s.length) - cuts[k]))
        }
        style.styler.applyToCell(marks, isHeader: isHeader, showsSource: isActive, to: s)
        look = measured(look, s)
        return look
    }

    private func measured(_ look: Look, _ text: NSAttributedString) -> Look {
        var look = look
        look.text = text
        look.word = nil
        look.heights = []
        let s = text.string as NSString
        look.isOneLine = s.rangeOfCharacter(from: .newlines).location == NSNotFound
        look.width = 0
        s.enumerateSubstrings(in: NSRange(location: 0, length: s.length), options: [.byParagraphs, .substringNotRequired]) { _, r, _, _ in
            look.width = max(look.width, Self.width(text.attributedSubstring(from: r)))
        }
        return look
    }

    /// With a place for the cursor after the last letter.
    private static func width(_ s: NSAttributedString) -> CGFloat {
        s.length == 0 ? 0 : ceil(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(s), nil, nil, nil)) + 2
    }

    private static func longestWord(of text: NSAttributedString) -> CGFloat {
        let s = text.string as NSString
        var widest: CGFloat = 0, from = 0
        for i in 0...s.length where i == s.length || [0x20, 0x09, 0x0A].contains(s.character(at: i)) {
            if i > from { widest = max(widest, width(text.attributedSubstring(from: NSRange(location: from, length: i - from)))) }
            from = i + 1
        }
        return widest
    }

    // MARK: Sizes

    /// The size of the grid in this much room.
    func size(in room: CGFloat) -> NSSize {
        if room != self.room || !isMeasured {
            self.room = room
            measure()
        }
        return NSSize(width: columns[columns.count - 1] + Self.line, height: rows[rows.count - 1] + Self.line)
    }

    /// As it was asked for last.
    var currentSize: NSSize { room > 0 ? size(in: room) : .zero }

    private func measure() {
        isMeasured = true
        let oldColumns = columns, oldRows = rows, count = grid.columns
        let edges = CGFloat(count) * (2 * padding.width + Self.line) + Self.line, free = max(0, room - edges)
        var widths = [CGFloat](repeating: Self.narrowest, count: count)
        for (i, look) in looks.enumerated() { widths[i % count] = max(widths[i % count], look.width) }
        if widths.reduce(0, +) > free {
            // Steps: a letter typed into the widest cell does not move the lines of all the others.
            let wanted = widths.map { min(ceil($0 / 32) * 32, max(free, Self.narrowest)) }
            var least = [CGFloat](repeating: Self.narrowest, count: count)
            for i in looks.indices {
                let word: CGFloat
                if let known = looks[i].word { word = known } else {
                    word = Self.longestWord(of: looks[i].text)
                    looks[i].word = word
                }
                least[i % count] = max(least[i % count], word)
            }
            let most = least.reduce(0, +)
            if most >= free {
                widths = least.map { max(8, floor($0 * free / most)) }
            } else {
                let extra = zip(wanted, least).map { max(0, $0 - $1) }, all = extra.reduce(0, +)
                widths = zip(least, extra).map { all > 0 ? floor($0 + $1 * min(1, (free - most) / all)) : $0 }
            }
        }
        columns = [0]
        for w in widths { columns.append(columns[columns.count - 1] + w + 2 * padding.width + Self.line) }
        rows = [0]
        for row in 0..<grid.rows {
            var height: CGFloat = 0
            for column in 0..<count { height = max(height, self.height(of: row * count + column, width: widths[column])) }
            // Of the exact numbers: the paddings around the text are rounded.
            let row = (height + 2 * PageLook.cellPadding.height * font.pointSize + Self.line).rounded()
            rows.append(rows[rows.count - 1] + max(row, height.rounded(.up) + padding.height + Self.line))
        }
        if columns != oldColumns { needsDisplay = true }
        else if rows != oldRows {
            let same = zip(rows, oldRows).prefix { $0 == $1 }.last?.0 ?? 0
            setNeedsDisplay(NSRect(x: 0, y: same, width: bounds.width, height: max(0, bounds.maxY - same)))
        }
    }

    private func height(of i: Int, width: CGFloat) -> CGFloat {
        if let known = looks[i].heights.first(where: { $0.widths.contains(width) }) { return known.height }
        heightsMeasured += 1
        let (height, least, hasHighRows) = CellTypesetter.shared.height(of: looks[i].text, font: font, width: width, isOneLine: looks[i].isOneLine && looks[i].width <= width)
        let widths = min(least, width)...width
        // Every letter typed in one column may move the others by a point or two. Between two widths with as many lines there
        // are as many, but only without letters higher than a row: with them a wider cell may be the higher one.
        if !hasHighRows, let k = looks[i].heights.firstIndex(where: { $0.height == height }) {
            let known = looks[i].heights[k].widths
            looks[i].heights[k].widths = min(known.lowerBound, widths.lowerBound)...max(known.upperBound, widths.upperBound)
        } else {
            looks[i].heights.append((widths, height))
        }
        return height
    }

    // MARK: Places

    /// Of the cell between the lines.
    func rect(of i: Int) -> NSRect {
        let row = i / grid.columns, column = i % grid.columns
        guard row + 1 < rows.count, column + 1 < columns.count else { return .zero }
        return NSRect(x: columns[column] + Self.line, y: rows[row] + Self.line,
                      width: columns[column + 1] - columns[column] - Self.line, height: rows[row + 1] - rows[row] - Self.line)
    }

    /// Of the text in the cell.
    func textRect(of i: Int) -> NSRect {
        let r = rect(of: i)
        return NSRect(x: r.minX + padding.width, y: r.minY + padding.height,
                      width: max(0, r.width - 2 * padding.width), height: max(0, r.height - padding.height))
    }

    /// The place of the first line of text in a row.
    func firstLine(ofRow row: Int) -> NSRect {
        var r = textRect(of: row * grid.columns)
        r.size.height = PageLook.lineHeight(font)
        return r
    }

    /// The nearest cell.
    func cell(at p: NSPoint) -> Int {
        func index(_ edges: [CGFloat], _ x: CGFloat) -> Int { max(0, min(edges.count - 2, (edges.firstIndex { $0 > x } ?? edges.count) - 1)) }
        return index(rows, p.y) * grid.columns + index(columns, p.x)
    }

    var headerHeight: CGFloat { rows.count > 1 ? rows[1] : bounds.height }

    /// Puts the view where the table is, or where the part of it around the screen is.
    func place(at frame: NSRect, visible: NSRect) {
        var part = NSRect(origin: .zero, size: frame.size)
        if frame.height > Self.tallest {
            let screen = visible.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let shown = NSRect(x: 0, y: bounds.minY, width: frame.width, height: bounds.height)
            if self.frame.width == frame.width, bounds.height > 0, shown.minY <= max(0, screen.minY), shown.maxY >= min(frame.height, screen.maxY) {
                part = shown
            } else {
                part = part.intersection(screen.insetBy(dx: -screen.width, dy: -1_000))
                part.origin.x = 0
                part.size.width = frame.width
            }
            part.size.height = min(part.height, frame.height - part.minY)
        }
        let place = part.offsetBy(dx: frame.minX, dy: frame.minY)
        if self.frame != place { self.frame = place }
        if bounds.origin != part.origin {
            setBoundsOrigin(part.origin)
            needsDisplay = true
        }
    }

    // MARK: Drawing

    override func draw(_ dirty: NSRect) {
        guard let owner else { return }
        let style = owner.cellStyle, all = NSRect(x: 0, y: 0, width: columns[columns.count - 1] + Self.line, height: rows[rows.count - 1] + Self.line)
        style.background.setFill()
        dirty.fill()
        if isTaken {
            owner.selectionColor.setFill()
            all.intersection(dirty).fill()
        }
        Theme.color(token: Decoration.Color.codeBackground.rawValue)?.setFill()
        NSRect(x: 0, y: 0, width: all.width, height: headerHeight).intersection(dirty).fill(using: .sourceOver)
        // All at once: the color is transparent, and the places where two of them cross would be darker.
        let lines = NSBezierPath()
        for y in rows where y + Self.line > dirty.minY && y < dirty.maxY { lines.appendRect(NSRect(x: 0, y: y, width: all.width, height: Self.line)) }
        for x in columns where x + Self.line > dirty.minX && x < dirty.maxX {
            let line = NSRect(x: x, y: 0, width: Self.line, height: all.height).intersection(dirty)
            if !line.isEmpty { lines.appendRect(line) }
        }
        Theme.color(token: Decoration.Color.quoteBar.rawValue)?.setFill()
        lines.fill()
        guard looks.count == grid.cells.count, rows.count == grid.rows + 1 else { return }
        let first = max(0, (rows.firstIndex { $0 > dirty.minY } ?? rows.count) - 1)
        for row in first..<grid.rows {
            if rows[row] >= dirty.maxY { break }
            for column in 0..<grid.columns {
                let i = row * grid.columns + column, r = textRect(of: i)
                // The active one is drawn by its editor.
                guard i != active?.cell, looks[i].text.length > 0, rect(of: i).intersects(dirty) else { continue }
                CellTypesetter.shared.draw(looks[i].text, font: font, in: r)
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: Mouse

    override func resetCursorRects() { addCursorRect(visibleRect, cursor: .iBeam) }

    override func mouseDown(with event: NSEvent) { owner?.press(event, in: self) }

    override func menu(for event: NSEvent) -> NSMenu? { owner?.menu(for: event, in: self) }

    // MARK: Accessibility

    private var cells: [CellElement]?

    /// VoiceOver reads the text without markup.
    func shownText(of i: Int) -> String {
        guard looks.indices.contains(i) else { return "" }
        let text = looks[i].text, whole = NSRange(location: 0, length: text.length)
        var out = ""
        text.enumerateAttribute(.codeEdge, in: whole) { value, r, _ in if value == nil { out += (text.string as NSString).substring(with: r) } }
        return out
    }

    func attributedText(of i: Int) -> NSAttributedString { looks.indices.contains(i) ? looks[i].text : NSAttributedString() }

    static func name(row: Int, column: Int) -> String {
        row == 0 ? L("Заголовок, колонка \(column + 1)", "Header, column \(column + 1)")
            : L("Строка \(row + 1), колонка \(column + 1)", "Row \(row + 1), column \(column + 1)")
    }

    override func accessibilityLabel() -> String? {
        L("Таблица, строк: \(grid.rows), колонок: \(grid.columns)", "Table, rows: \(grid.rows), columns: \(grid.columns)")
    }

    override func accessibilityRowCount() -> Int { grid.rows }
    override func accessibilityColumnCount() -> Int { grid.columns }

    override func accessibilityChildren() -> [Any]? {
        if cells == nil { cells = grid.cells.indices.map { CellElement(index: $0, in: self) } }
        return cells!.map { element -> Any in
            if element.index == active?.cell, let editor = owner?.cellEditor, editor.superview === self { return editor }
            return element
        }
    }

    override func accessibilityCell(forColumn column: Int, row: Int) -> Any? {
        guard (0..<grid.columns).contains(column), (0..<grid.rows).contains(row) else { return nil }
        return accessibilityChildren()?[row * grid.columns + column]
    }

    fileprivate func activate(_ i: Int) { owner?.enter(i, of: self) }

    private final class CellElement: NSAccessibilityElement {
        let index: Int
        private weak var view: TableGridView?

        init(index: Int, in view: TableGridView) {
            self.index = index
            self.view = view
            super.init()
            setAccessibilityRole(.cell)
        }

        override func accessibilityParent() -> Any? { view }
        override func accessibilityLabel() -> String? { view.map { TableGridView.name(row: index / $0.grid.columns, column: index % $0.grid.columns) } }
        override func accessibilityValue() -> Any? { view?.shownText(of: index) }
        override func accessibilityRowIndexRange() -> NSRange { NSRange(location: index / (view?.grid.columns ?? 1), length: 1) }
        override func accessibilityColumnIndexRange() -> NSRange { NSRange(location: index % (view?.grid.columns ?? 1), length: 1) }
        override func accessibilityPerformPress() -> Bool {
            view?.activate(index)
            return view != nil
        }
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityFrame() -> NSRect {
            guard let view, let window = view.window else { return .zero }
            return window.convertToScreen(view.convert(view.rect(of: index), to: nil))
        }
    }
}

/// Measures and draws the cells the same way the editor of a cell lays its text out.
private final class CellTypesetter {
    nonisolated(unsafe) static let shared = CellTypesetter()

    private let storage = NSTextStorage(), manager = CellLayoutManager(), container = NSTextContainer()
    private var heights: [NSFont: CGFloat] = [:]

    init() {
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
    }

    private func naturalHeight(_ font: NSFont) -> CGFloat {
        if let known = heights[font] { return known }
        let height = manager.defaultLineHeight(for: font)
        if heights.count > 200 { heights = [:] }
        heights[font] = height
        return height
    }

    private func lay(_ s: NSAttributedString, font: NSFont, width: CGFloat) {
        manager.font = font
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        storage.setAttributedString(s)
        manager.ensureLayout(for: container)
    }

    /// `font`: of the table. `least`: down to this width the height is the same. `hasHighRows`: some row is higher than usual.
    func height(of s: NSAttributedString, font: NSFont, width: CGFloat, isOneLine: Bool) -> (height: CGFloat, least: CGFloat, hasHighRows: Bool) {
        manager.font = font
        let line = manager.lineHeight
        guard s.length > 0 else { return (line, 0, false) }
        // Known without a layout, which takes long for a large table: the fonts are not higher than that of the table.
        if isOneLine, !s.string.utf16.contains(where: { $0 >= 0x2000 }) {
            let most = naturalHeight(font)
            var fits = true
            s.enumerateAttributes(in: NSRange(location: 0, length: s.length), options: .longestEffectiveRangeNotRequired) { attributes, _, stop in
                guard attributes[.baselineOffset] == nil, let own = attributes[.font] as? NSFont, own === font || naturalHeight(own) <= most else {
                    fits = false
                    stop.pointee = true
                    return
                }
            }
            if fits { return (line, width, false) }
        }
        lay(s, font: font, width: width)
        let used = manager.usedRect(for: container)
        // By the rows and not by the height of the cell: several high rows may be together as high as some more of the usual ones.
        var hasHighRows = false
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { row, _, _, _, stop in
            guard row.height > line else { return }
            hasHighRows = true
            stop.pointee = true
        }
        return (max(line, used.height), used.width.rounded(.up), hasHighRows)
    }

    func draw(_ s: NSAttributedString, font: NSFont, in r: NSRect) {
        lay(s, font: font, width: r.width)
        let glyphs = manager.glyphRange(for: container)
        manager.drawBackground(forGlyphRange: glyphs, at: r.origin)
        manager.drawGlyphs(forGlyphRange: glyphs, at: r.origin)
    }
}
