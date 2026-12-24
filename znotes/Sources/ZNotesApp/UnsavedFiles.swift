import AppKit
import ZNotesCore

extension Document {
    /// Changes that are not in the tab's file yet. Text without a file is only in the session, where it stays.
    var hasUnsavedFile: Bool { isDirty && fileURL != nil }
}

/// Why a file was not written. Nothing is overwritten or converted without a question: that is what ⌘S asks.
enum SaveFailure {
    case changedOnDisk
    /// There is a file, but the tab does not know which version of it the text was made from.
    case unknownVersion
    case unencodable(TextEncoding, UnencodableCharacter?)
    case failed(Error)

    var reason: String {
        switch self {
        case .changedOnDisk:
            return L("файл изменён на диске другой программой", "the file was changed on disk by another application")
        case .unknownVersion:
            return L("на диске есть файл, которого znotes не читал", "there is a file on disk that znotes has not read")
        case .unencodable(let encoding, let place):
            return place?.message(for: encoding)
                ?? L("в тексте есть символы, которых нет в \(encoding.displayName)", "the text has characters that \(encoding.displayName) cannot represent")
        case .failed(let error):
            return error.localizedDescription
        }
    }
}

/// The question about changed files, the same when a window is closed and on ⌘Q.
enum UnsavedFiles {
    /// Longer lists do not fit on the screen.
    private static let listLimit = 10

    static func question(_ docs: [Document]) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L("Сохранить изменения в открытых файлах?", "Save changes to open files?")
        let names = docs.prefix(listLimit).map(\.displayName).joined(separator: ", ")
        let more = docs.count - listLimit
        alert.informativeText = more > 0
            ? L("Изменены: \(names) и ещё \(more). Если не сохранить, файлы останутся прежними, а правки — во вкладках.",
                "Changed: \(names) and \(more) more. If you don't save, the files stay as they are and your edits stay in the tabs.")
            : L("Изменены: \(names). Если не сохранить, файлы останутся прежними, а правки — во вкладках.",
                "Changed: \(names). If you don't save, the files stay as they are and your edits stay in the tabs.")
        alert.addButton(withTitle: L("Сохранить", "Save"))
        alert.addButton(withTitle: L("Отмена", "Cancel")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: L("Не сохранять", "Don't Save"))
        return alert
    }

    static func report(_ failures: [(doc: Document, failure: SaveFailure)], title: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.alertStyle = .warning
        var lines = failures.prefix(listLimit).map { "\($0.doc.displayName): \($0.failure.reason)" }
        if failures.count > listLimit { lines.append(L("И ещё файлов: \(failures.count - listLimit)", "More files: \(failures.count - listLimit)")) }
        lines.append(L("Ваши правки остались во вкладках. Сохраните эти файлы по ⌘S или выберите «Не сохранять».",
                       "Your edits are still in the tabs. Save these files with ⌘S or choose “Don't Save”."))
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "OK")
        return alert
    }
}
