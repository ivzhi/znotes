import AppKit
import ZNotesCore

/// "The file cannot be read as UTF-16 LE": it can still be opened in an encoding the user chooses.
struct EncodingQuestion {
    let alert = NSAlert()
    private let popUp = NSPopUpButton()
    private let encodings: [TextEncoding]

    var chosen: TextEncoding { encodings[max(0, popUp.indexOfSelectedItem)] }

    /// `encodings` can read the file and are not empty.
    init(message: String, encodings: [TextEncoding], preferred: TextEncoding) {
        self.encodings = encodings
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = L("Выберите другую кодировку, чтобы открыть файл. Сам файл не изменится.",
                                  "Choose another encoding to open the file. The file itself will not change.")
        for encoding in encodings { popUp.addItem(withTitle: encoding.displayName) }
        // The 8-bit encodings read any file; UTF-16 that happens to fit would mostly give hieroglyphs.
        popUp.selectItem(at: encodings.firstIndex { $0 == preferred && $0.isSingleByte } ?? encodings.firstIndex(where: \.isSingleByte) ?? 0)
        popUp.setAccessibilityLabel(L("Кодировка", "Encoding"))
        popUp.sizeToFit()
        alert.accessoryView = popUp
        alert.addButton(withTitle: L("Открыть", "Open"))
        alert.addButton(withTitle: L("Отмена", "Cancel")).keyEquivalent = "\u{1b}"
    }
}

extension AppController {
    static func cannotOpen(_ url: URL, _ error: Error) -> String {
        L("Не удалось открыть \(url.lastPathComponent): \(error.localizedDescription)",
          "Cannot open \(url.lastPathComponent): \(error.localizedDescription)")
    }

    /// "Cancel" opens nothing.
    func askEncoding(of url: URL, after error: Error, in wc: MainWindowController?) {
        let encodings: [TextEncoding]
        do { encodings = TextCodec.encodings(thatRead: try Self.contents(of: url)) } catch {
            return showError(Self.cannotOpen(url, error), in: wc)
        }
        let question = EncodingQuestion(message: Self.cannotOpen(url, error), encodings: encodings, preferred: settings.defaultEncoding)
        let answered = { [weak self, weak wc] (response: NSApplication.ModalResponse) in
            if response == .alertFirstButtonReturn { self?.open([url], in: wc, encoding: question.chosen) }
        }
        if let window = wc?.window, window.isVisible {
            Alerts.presentSheet(id: "chooseEncoding", question.alert, for: window, completion: answered)
        } else {
            answered(Alerts.present(id: "chooseEncoding", question.alert))
        }
    }
}
