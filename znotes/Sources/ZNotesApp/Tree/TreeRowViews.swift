import AppKit
import ZNotesCore

// The views of the rows have names for Objective-C, without a dot. When the outline first moves a view of a class, AppKit looks
// for a class "_NSViewAnimator_" + its name, and for a name with a dot Swift goes through the types of all loaded libraries:
// 80 – 600 ms of the main thread on a slow Mac when a folder is expanded for the first time.

/// A file or a folder: icon and name. An open file is bold, one with unsaved changes has the stroke of a marker behind
/// the name; VoiceOver hears both.
@objc(ZNTreeEntryView) final class TreeEntryView: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("entry")
    private let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    let marker = MarkerView()
    /// Values of the columns, as many as `columns`.
    private(set) var values: [NSTextField] = []
    var columns: [TreeColumn] = [] {
        didSet {
            guard oldValue != columns else { return }
            showValues()
            needsLayout = true
        }
    }
    /// How the dates in the columns are written.
    var dates = TreeDateFormat.system {
        didSet {
            guard oldValue != dates else { return }
            showValues()
            needsLayout = true
        }
    }
    /// The field for a new name, over the name.
    var editor: NSTextField? {
        didSet {
            oldValue?.removeFromSuperview()
            if let editor { addSubview(editor) }
            label.isHidden = editor != nil
            marker.isHidden = !isMarked || editor != nil
            setAccessibilityElement(editor == nil)
            needsLayout = true
        }
    }
    /// The file has unsaved changes. The marker itself is hidden under the field.
    private var isMarked = false
    private var entry: FileEntry?
    /// The tooltip without the values of the columns.
    private var nameTip = ""
    /// "open", "not saved", "link": what is not the name.
    private(set) var stateWords: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id
        marker.isHidden = true
        label.lineBreakMode = .byTruncatingMiddle
        label.allowsExpansionToolTips = false // the row has its own
        icon.imageScaling = .scaleNone
        [marker, icon, label].forEach(addSubview)
        textField = label
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func accessibilityChildren() -> [Any]? { editor.map { [$0] } ?? [] }

    override func prepareForReuse() {
        super.prepareForReuse()
        if editor != nil { editor = nil }
    }

    func show(_ entry: FileEntry, path: String, state: TreeModel.OpenState, isCut: Bool = false) {
        // Pale, as in Finder. The name on the marker stays easy to read.
        icon.alphaValue = isCut ? 0.4 : 1
        label.alphaValue = isCut && state != .unsaved ? 0.5 : 1
        icon.image = Self.icon(entry)
        label.stringValue = entry.name
        label.font = state == .closed ? .systemFont(ofSize: 12) : .boldSystemFont(ofSize: 12)
        isMarked = state == .unsaved
        marker.isHidden = !isMarked || editor != nil
        marker.seed = path
        var words: [String] = []
        if state != .closed { words.append(L("открыт", "open", note: "state of a file in the folder tree, read by VoiceOver")) }
        if state == .unsaved { words.append(L("не сохранено", "not saved", note: "state of a file in the folder tree, read by VoiceOver")) }
        if entry.isLink { words.append(L("ссылка", "link", note: "a symbolic link in the folder tree, read by VoiceOver")) }
        if isCut { words.append(L("вырезан", "cut", note: "state of a file in the folder tree, read by VoiceOver")) }
        stateWords = words
        let text = ([entry.name] + words).joined(separator: ", ")
        setAccessibilityLabel(text)
        setAccessibilityValue(text)
        var tip = entry.name
        if let target = entry.linkTarget { tip += " → " + target }
        if !words.isEmpty { tip += "\n" + words.joined(separator: ", ") }
        nameTip = tip
        self.entry = entry
        showValues()
        needsLayout = true
    }

    override var backgroundStyle: NSView.BackgroundStyle { didSet { color() } }

    private func color() {
        icon.contentTintColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
        // A fixed color: the one of the marker does not change with the selection.
        label.textColor = isMarked ? MarkerView.textColor : .labelColor
        for value in values { value.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor }
    }

    private func showValues() {
        while values.count < columns.count {
            let field = NSTextField(labelWithString: "")
            field.font = TreeColumns.font
            field.alignment = .right
            field.lineBreakMode = .byClipping
            addSubview(field)
            values.append(field)
        }
        while values.count > columns.count { values.removeLast().removeFromSuperview() }
        var spoken: [String] = []
        if let entry {
            for (column, field) in zip(columns, values) {
                field.stringValue = TreeColumns.text(column, entry, dates)
                if !field.stringValue.isEmpty { spoken.append(TreeColumns.title(column) + ": " + TreeColumns.fullText(column, entry)) }
            }
        }
        setAccessibilityHelp(spoken.joined(separator: ", "))
        toolTip = spoken.isEmpty ? nameTip : nameTip + "\n\n" + spoken.joined(separator: "\n")
        color()
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        icon.frame = NSRect(x: 0, y: (h - 16) / 2, width: 18, height: 16)
        // Not `intrinsicContentSize`: it leaves out the margins of the cell, and the name would be cut.
        let size = label.cell?.cellSize ?? .zero, x: CGFloat = 21
        let room = max(0, bounds.width - x - 5 - TreeColumns.width(columns, dates))
        label.frame = NSRect(x: x, y: ((h - size.height) / 2).rounded(), width: min(size.width.rounded(.up) + 1, room), height: size.height)
        marker.frame = NSRect(x: x - 2, y: 1, width: label.frame.width + 5, height: h - 2)
        editor?.frame = NSRect(x: x - 3, y: 1, width: max(20, bounds.width - x), height: h - 2)
        var right = bounds.width - 5
        for (column, field) in zip(columns, values).reversed() {
            let width = TreeColumns.width(column, dates), height = field.intrinsicContentSize.height
            field.frame = NSRect(x: right - width, y: ((h - height) / 2).rounded(), width: width, height: height)
            right -= width
        }
    }

    // MARK: Icons

    private static let icons: [String: NSImage] = {
        var result: [String: NSImage] = [:]
        for (key, symbol) in [("folder", "folder"), ("file", "doc.text"), ("other", "questionmark.square.dashed")] {
            for link in [false, true] { result[key + (link ? "→" : "")] = image(symbol, link: link) }
        }
        return result
    }()

    private static func icon(_ e: FileEntry) -> NSImage? {
        let kind = switch e.kind { case .folder: "folder"; case .file: "file"; case .other: "other" }
        return icons[kind + (e.isLink ? "→" : "")]
    }

    /// A link has an arrow in the corner, as in Finder.
    private static func image(_ symbol: String, link: Bool) -> NSImage {
        func symbolImage(_ name: String, _ size: CGFloat, _ weight: NSFont.Weight) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
        }
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { rect in
            if let base = symbolImage(symbol, 12, .regular) {
                base.draw(in: NSRect(x: rect.midX - base.size.width / 2, y: rect.midY - base.size.height / 2, width: base.size.width, height: base.size.height))
            }
            if link, let arrow = symbolImage("arrow.up.right", 7, .black) {
                let badge = NSRect(x: 0, y: 0, width: 9, height: 9)
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: badge.insetBy(dx: -1, dy: -1)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                arrow.draw(in: NSRect(x: badge.midX - arrow.size.width / 2, y: badge.midY - arrow.size.height / 2, width: arrow.size.width, height: arrow.size.height))
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// "‹ › Files, 1 of 3" under the files of a big folder.
@objc(ZNTreePagerView) final class TreePagerView: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("pager")
    let previous = NSButton(), next = NSButton()
    let label = NSTextField(labelWithString: "")
    /// -1 or 1.
    var onTurn: ((Int) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id
        for (button, symbol, title) in [(previous, "chevron.left", L("Предыдущая страница", "Previous page")),
                                        (next, "chevron.right", L("Следующая страница", "Next page"))] {
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            button.refusesFirstResponder = true
            button.target = self
            button.action = #selector(clicked(_:))
            button.toolTip = title
            button.setAccessibilityLabel(title)
            addSubview(button)
        }
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.allowsExpansionToolTips = true
        addSubview(label)
        textField = label
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ section: TreeModel.Section, page: Int, pages: Int) {
        label.stringValue = switch section {
        case .folders: L("Папки: \(page + 1) из \(pages)", "Folders: \(page + 1) of \(pages)", note: "page of a long list")
        case .files: L("Файлы: \(page + 1) из \(pages)", "Files: \(page + 1) of \(pages)", note: "page of a long list")
        }
        previous.isEnabled = page > 0
        next.isEnabled = page + 1 < pages
    }

    override func layout() {
        super.layout()
        previous.frame = NSRect(x: 0, y: 0, width: 20, height: bounds.height)
        next.frame = NSRect(x: 20, y: 0, width: 20, height: bounds.height)
        let h = label.intrinsicContentSize.height
        label.frame = NSRect(x: 42, y: ((bounds.height - h) / 2).rounded(), width: max(0, bounds.width - 46), height: h)
    }

    @objc private func clicked(_ sender: NSButton) { onTurn?(sender === next ? 1 : -1) }
}

/// "No access" and the like instead of the contents of a folder.
@objc(ZNTreeMessageView) final class TreeMessageView: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("message")
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id
        label.font = NSFontManager.shared.convert(.systemFont(ofSize: 12), toHaveTrait: .italicFontMask)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.allowsExpansionToolTips = true
        addSubview(label)
        textField = label
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ message: TreeModel.Message) { label.stringValue = Self.text(message) }

    static func text(_ message: TreeModel.Message) -> String {
        switch message {
        case .loading: L("Папка читается…", "Reading the folder…")
        case .failure(.noAccess): L("Нет доступа", "No access")
        case .failure(.missing): L("Папки больше нет", "The folder is gone")
        case .failure(.failed): L("Не удалось прочитать папку", "Cannot read the folder")
        }
    }

    override func layout() {
        super.layout()
        let h = label.intrinsicContentSize.height
        label.frame = NSRect(x: 4, y: ((bounds.height - h) / 2).rounded(), width: max(0, bounds.width - 8), height: h)
    }
}
