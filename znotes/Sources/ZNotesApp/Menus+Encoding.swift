import AppKit
import ZNotesCore

extension MenuBuilder {
    static func fixEncodingMenuItem() -> NSMenuItem {
        NSMenuItem(
            title: L("Исправить кодировку текста…", "Fix Text Encoding…"),
            action: #selector(ZTextView.fixTextEncoding(_:)), keyEquivalent: "")
    }
}

extension ZTextView {
    @objc func fixTextEncoding(_ sender: Any?) {
        if isRefusedInCell(#selector(fixTextEncoding(_:))) { return }
        guard let editor = delegate as? EditorController, let window,
            let session = MojibakeSession(document: editor.document, view: self)
        else { return }
        MojibakePanel.present(session, in: window)
    }
}
