import AppKit
import ZNotesCore

extension MenuBuilder {
    static func transformsMenu() -> NSMenuItem {
        let title = L("Преобразования", "Transformations")
        let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        for transform in TextTransform.allCases {
            let item = menu.addItem(
                withTitle: transform.title, action: #selector(ZTextView.transformText(_:)), keyEquivalent: "")
            item.representedObject = transform
        }
        root.submenu = menu
        return root
    }
}

extension TextTransform {
    fileprivate var title: String {
        func encode(_ format: String) -> String { L("Закодировать \(format)", "Encode \(format)") }
        func decode(_ format: String) -> String { L("Декодировать \(format)", "Decode \(format)") }
        switch self {
        case .encodeBase64: return encode("Base64")
        case .decodeBase64: return decode("Base64")
        case .encodeURL: return encode("URL")
        case .decodeURL: return decode("URL")
        case .encodeUnicode: return encode("\\uXXXX")
        case .decodeUnicode: return decode("\\uXXXX")
        }
    }

    fileprivate static func message(_ error: Error) -> String {
        switch error as? Failure {
        case .base64: return L("Некорректный Base64.", "Invalid Base64.")
        case .url: return L("Некорректная запись %XX или UTF-8.", "Invalid %XX escape or UTF-8.")
        case .unicode: return L("Ошибка в \\uXXXX или суррогатной паре.", "Invalid \\uXXXX escape or surrogate pair.")
        case .utf8: return L("Результат не является текстом UTF-8.", "The result is not UTF-8 text.")
        case nil: return error.localizedDescription
        }
    }
}

extension ZTextView {
    @objc func transformText(_ sender: NSMenuItem) {
        guard let transform = sender.representedObject as? TextTransform,
            let editor = delegate as? EditorController
        else { return }
        transformSelection(transform, runner: .shared(for: editor.document))
    }

    @discardableResult
    func transformSelection(_ transform: TextTransform, runner: TextCommandRunner) -> Task<Void, Never> {
        if isRefusedInCell(#selector(transformText(_:))) { return Task {} }
        let ranges = commandRanges()
        if ranges.isEmpty { return Task {} }
        return runner.run(
            ranges: ranges, actionName: transform.title,
            work: { try transform.apply($0) }, failure: TextTransform.message)
    }

    /// What a command on text works on: the selections or the rows of the block, without one the whole document.
    /// Empty when the document is, or when there is a block of no width.
    func commandRanges() -> [NSRange] {
        var ranges: [NSRange]
        if let block {
            let editor = BlockEditor(text: text, lines: lineIndex, columns: Columns(tabWidth: options.tabWidth))
            ranges = editor.segments(block).map(\.range)
        } else {
            ranges = MultiCursor.normalize([selectedRange()] + extraRanges)
        }
        ranges.removeAll { $0.length == 0 }
        if ranges.isEmpty, text.length > 0, block?.width ?? 0 == 0 { ranges = [NSRange(location: 0, length: text.length)] }
        return ranges
    }
}
