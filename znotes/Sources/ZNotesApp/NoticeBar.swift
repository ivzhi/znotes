import AppKit
import ZNotesCore

/// A file that is not at its place any more, for the message about it.
struct MissingFile: Equatable {
    /// The tab.
    let id: UUID
    let name: String
    let path: String
    /// False: znotes has not read the file, so there is nothing to save in its place.
    let textIsInTab: Bool

    static func message(gone files: [String]) -> String {
        let names = files.prefix(UnsavedFiles.listLimit).joined(separator: ", ")
        let more = files.count - UnsavedFiles.listLimit
        return more > 0
            ? L("Файлы удалены или переименованы: \(names) и ещё \(more).", "Files deleted or renamed: \(names) and \(more) more.")
            : files.count > 1
            ? L("Файлы удалены или переименованы: \(names).", "Files deleted or renamed: \(names).")
            : L("Файл удалён или переименован: \(names).", "File deleted or renamed: \(names).")
    }

    static func message(_ files: [MissingFile]) -> String {
        let what = message(gone: files.map(\.name))
        if files.allSatisfy(\.textIsInTab) {
            return what + " " + (files.count > 1 ? L("Текст остался во вкладках.", "The text is still in the tabs.")
                                                 : L("Текст остался во вкладке.", "The text is still in the tab."))
        }
        if files.contains(where: \.textIsInTab) { return what }
        return what + " " + L("Несохранённых правок не было.", "There were no unsaved changes.")
    }
}

/// Messages that need no answer: a strip between the text and the status bar. It never takes the focus, and the text
/// above it does not move.
final class NoticeBar: NSView {
    /// Files listed until the user closes the bar or the files are back.
    var missing: [MissingFile] = [] { didSet { if missing != oldValue { refresh() } } }
    /// Any other message; a new one takes its place.
    var message: String? { didSet { if message != oldValue { refresh() } } }
    /// Shown with a button that opens settings.json, until the file can be read or the user closes the bar.
    var settingsAreUnreadable = false { didSet { if settingsAreUnreadable != oldValue { refresh() } } }
    /// The height may be another one now.
    var onChange: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onClose: (() -> Void)?

    let closeButton = NSButton()
    let openSettingsButton = NSButton()
    /// Drawn, not an image view: that one reads out an English name of the symbol.
    private static let icon = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .regular).applying(.init(paletteColors: [.white, .systemOrange])))
    private let label = NSTextField(wrappingLabelWithString: "")
    private static let maxLines = 4

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        label.font = .systemFont(ofSize: 12)
        label.isSelectable = false // a click must not take the focus from the text
        label.maximumNumberOfLines = Self.maxLines
        label.cell?.truncatesLastVisibleLine = true
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "")
        closeButton.imagePosition = .imageOnly
        closeButton.isBordered = false
        closeButton.refusesFirstResponder = true
        closeButton.toolTip = L("Закрыть сообщение", "Close the message")
        closeButton.setAccessibilityLabel(L("Закрыть сообщение", "Close the message"))
        closeButton.target = self
        closeButton.action = #selector(close(_:))
        openSettingsButton.title = L("Открыть settings.json", "Open settings.json")
        openSettingsButton.bezelStyle = .rounded
        openSettingsButton.controlSize = .small
        openSettingsButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        openSettingsButton.refusesFirstResponder = true
        openSettingsButton.target = self
        openSettingsButton.action = #selector(openSettings(_:))
        openSettingsButton.isHidden = true
        [label, openSettingsButton, closeButton].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }

    var text: String { label.stringValue }

    @objc func close(_ sender: Any?) {
        missing = []
        message = nil
        settingsAreUnreadable = false
        onClose?()
    }

    @objc private func openSettings(_ sender: Any?) { onOpenSettings?() }

    private func refresh() {
        // The list of files may be long and is cut at the end; the other message says where the user's text went.
        // Short: a tall strip covers the replace bar of the smallest window. The settings window says more.
        let settings = settingsAreUnreadable ? L("Не удалось прочитать settings.json.", "Cannot read settings.json.") : nil
        openSettingsButton.isHidden = !settingsAreUnreadable
        let lines = [settings, message, missing.isEmpty ? nil : MissingFile.message(missing)].compactMap { $0 }
        let text = lines.joined(separator: "\n")
        guard text != label.stringValue || toolTip != details else { return }
        label.stringValue = text
        toolTip = details
        needsLayout = true
        onChange?()
        if !text.isEmpty {
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    /// Files with the same name differ by their folders.
    private var details: String? { missing.isEmpty ? nil : missing.map(\.path).joined(separator: "\n") }

    private static let left: CGFloat = 32, padding: CGFloat = 6
    /// Room for the buttons.
    private var right: CGFloat { 32 + (settingsAreUnreadable ? openSettingsButton.fittingSize.width + 8 : 0) }

    /// 0: nothing to say.
    func height(forWidth width: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        return labelHeight(width) + 2 * Self.padding
    }

    private func labelHeight(_ width: CGFloat) -> CGFloat {
        let room = NSRect(x: 0, y: 0, width: max(50, width - Self.left - right), height: 10_000)
        return (label.cell?.cellSize(forBounds: room).height ?? 0).rounded(.up)
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let w = bounds.width
        label.frame = NSRect(x: Self.left, y: Self.padding, width: max(50, w - Self.left - right), height: labelHeight(w))
        closeButton.frame = NSRect(x: w - 26, y: Self.padding - 1, width: 18, height: 18)
        let size = openSettingsButton.fittingSize
        openSettingsButton.frame = NSRect(x: w - 32 - size.width, y: Self.padding + 8 - size.height / 2, width: size.width, height: size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.systemOrange.withAlphaComponent(0.12).setFill()
        bounds.fill(using: .sourceOver)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill(using: .sourceOver)
        if let icon = Self.icon {
            let size = icon.size
            icon.draw(in: NSRect(x: 18 - size.width / 2, y: Self.padding + 8 - size.height / 2, width: size.width, height: size.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
}

extension MissingFile {
    init(_ doc: Document, textIsInTab: Bool) {
        self.init(id: doc.id, name: doc.displayName, path: doc.fileURL?.path ?? "", textIsInTab: textIsInTab)
    }
}
