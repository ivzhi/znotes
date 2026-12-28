import AppKit
import SwiftTerm

/// The terminal delegate of `ZConsoleView`. It decides what programs in the terminal may do with the clipboard and
/// passes everything else to the view, links too (`ZConsoleView.requestOpenLink`). It is a separate object because SwiftTerm's clipboard methods of
/// `LocalProcessTerminalView` cannot be overridden.
///
/// When updating SwiftTerm, check `TerminalViewDelegate` for new methods: one with a default implementation would not
/// reach the view unless it is forwarded here.
final class ConsoleViewDelegate: TerminalViewDelegate {
    private weak var view: ZConsoleView?

    init(view: ZConsoleView) { self.view = view }

    /// Programs cannot read the clipboard: nothing is sent back, not even an empty answer.
    func clipboardRead(source: TerminalView) -> Data? { nil }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let view, view.allowClipboardWrite, let text = String(data: content, encoding: .utf8) else { return }
        view.pasteboard.clearContents()
        view.pasteboard.setString(text, forType: .string)
    }

    // MARK: Forwarded to the view

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { view?.sizeChanged(source: source, newCols: newCols, newRows: newRows) }
    func setTerminalTitle(source: TerminalView, title: String) { view?.setTerminalTitle(source: source, title: title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) { view?.hostCurrentDirectoryUpdate(source: source, directory: directory) }
    func send(source: TerminalView, data: ArraySlice<UInt8>) { view?.send(source: source, data: data) }
    func scrolled(source: TerminalView, position: Double) { view?.scrolled(source: source, position: position) }
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) { view?.requestOpenLink(source: source, link: link, params: params) }
    func bell(source: TerminalView) { view?.bell(source: source) }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) { view?.iTermContent(source: source, content: content) }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { view?.rangeChanged(source: source, startY: startY, endY: endY) }
}

/// Text preparation for pasting into the terminal.
enum ConsolePaste {
    /// Removes the bracketed paste markers, then every control character except tab and the line breaks
    /// (C0, DEL and C1). In this order a marker put together by the first step still loses its ESC in the second.
    static func clean(_ text: String) -> String {
        let unmarked = text
            .replacingOccurrences(of: "\u{1b}[200~", with: "", options: .literal)
            .replacingOccurrences(of: "\u{1b}[201~", with: "", options: .literal)
        var result = String.UnicodeScalarView()
        result.append(contentsOf: unmarked.unicodeScalars.filter { c in
            switch c.value {
            case 0x09, 0x0A, 0x0D: return true
            case 0x00...0x1F, 0x7F...0x9F: return false
            default: return true
            }
        })
        return String(result)
    }
}
