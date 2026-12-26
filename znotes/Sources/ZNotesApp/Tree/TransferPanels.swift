import AppKit
import ZNotesCore

/// "The folder already has a file with this name".
enum TransferQuestion {
    /// The first button is what loses nothing, Esc skips the file, "Replace" is not there when it is impossible.
    static func alert(_ q: FileTransfer.Question) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L("В папке «\(q.folder)» уже есть «\(q.name)»", "“\(q.folder)” already has “\(q.name)”")
        alert.informativeText = [
            L("«Переименовать» даст новому файлу имя «\(q.freeName)».", "“Rename” names the new file “\(q.freeName)”."),
            q.whyNotReplaced ?? L("«Заменить» уберёт прежний файл в Корзину. Если он открыт, его текст останется во вкладке.",
                                  "“Replace” moves the old file to the Trash. If it is open, its text stays in the tab."),
        ].joined(separator: "\n")
        alert.addButton(withTitle: L("Переименовать", "Rename"))
        alert.addButton(withTitle: L("Пропустить", "Skip")).keyEquivalent = "\u{1b}"
        if q.whyNotReplaced == nil { alert.addButton(withTitle: L("Заменить", "Replace")) }
        if q.isAboutMore {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = L("Применить ко всем остальным", "Apply to all the others", note: "checkbox: the answer is also for the other files with taken names")
        }
        return alert
    }
}

/// What was not moved or copied, and why.
enum TransferReport {
    static func alert(_ failures: [FileTransfer.Failure], isCopy: Bool) -> NSAlert {
        let alert = NSAlert(), n = failures.count
        alert.alertStyle = .warning
        alert.messageText = isCopy
            ? LPlural(n, ru: [.one: "Не скопирован \(n) файл", .few: "Не скопированы \(n) файла", .many: "Не скопированы \(n) файлов"],
                      en: [.one: "\(n) file was not copied", .other: "\(n) files were not copied"])
            : LPlural(n, ru: [.one: "Не перенесён \(n) файл", .few: "Не перенесены \(n) файла", .many: "Не перенесены \(n) файлов"],
                      en: [.one: "\(n) file was not moved", .other: "\(n) files were not moved"])
        let list = failures.map { "\($0.name): \($0.reason)" }.joined(separator: "\n")
        if n <= UnsavedFiles.listLimit { alert.informativeText = list } else { alert.accessoryView = scrolling(list) }
        alert.addButton(withTitle: "OK")
        return alert
    }

    /// A long list does not fit on the screen.
    private static func scrolling(_ text: String) -> NSView {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 360, height: 220)
        scroll.borderType = .bezelBorder
        if let view = scroll.documentView as? NSTextView {
            view.string = text
            view.isEditable = false
            view.font = .systemFont(ofSize: 11)
            view.textContainerInset = NSSize(width: 4, height: 6)
        }
        return scroll
    }
}

/// How far the pasting is, with a button to stop it. It never takes the keyboard from the text.
final class TransferPanel: NSPanel {
    var onStop: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let button = NSButton()
    private static let size = NSSize(width: 360, height: 92)

    init(isCopy: Bool) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.titled, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: true)
        title = isCopy ? L("Копирование файлов", "Copying Files") : L("Перенос файлов", "Moving Files")
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        label.allowsExpansionToolTips = true
        bar.isIndeterminate = false
        (bar.minValue, bar.maxValue) = (0, 1)
        bar.setAccessibilityLabel(title)
        button.title = L("Остановить", "Stop")
        button.bezelStyle = .rounded
        button.refusesFirstResponder = true
        button.target = self
        button.action = #selector(stopClicked(_:))
        button.sizeToFit()
        let width = Self.size.width, right = width - 16 - button.frame.width
        label.frame = NSRect(x: 16, y: 58, width: width - 32, height: 18)
        button.frame.origin = NSPoint(x: right, y: 14)
        bar.frame = NSRect(x: 16, y: 18, width: right - 28, height: 20)
        [label, bar, button].forEach { contentView?.addSubview($0) }
    }

    override var canBecomeMain: Bool { false }

    func show(_ name: String, number: Int, of count: Int, progress: Double) {
        label.stringValue = count > 1 ? L("\(number) из \(count): \(name)", "\(number) of \(count): \(name)") : name
        bar.doubleValue = progress
    }

    func show(over window: NSWindow?) {
        if let f = window?.frame { setFrameOrigin(NSPoint(x: f.midX - frame.width / 2, y: f.midY - frame.height / 2)) } else { center() }
        orderFront(nil)
    }

    /// The file that is being copied is dropped at once.
    @objc private func stopClicked(_ sender: Any?) {
        button.isEnabled = false
        onStop?()
    }

    /// For the check of the texts of all windows.
    static let sample: TransferPanel = {
        let panel = TransferPanel(isCopy: true)
        panel.show("a.txt", number: 2, of: 10, progress: 0.3)
        return panel
    }()
}
