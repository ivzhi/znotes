// Test plugin written with ZNotesPluginKit, built as a real dylib (`swift build --product ZNTestPluginSwift`).
// Commands: "upper" (uppercase every selection range, one undo step), "nothing" (handled failure), "panel" (a side
// panel on the left with a label showing the visible range, then scrolls the text to its end).

import AppKit
import ZNotesPluginKit

final class SwiftFixture: ZNotesPlugin {
    let host: ZNotesHost
    var events = 0

    init(host: ZNotesHost) throws {
        self.host = host
        try host.registerCommand(id: "upper", titleRu: "В верхний регистр (Swift)", titleEn: "Uppercase (Swift)",
                                 shortcut: "ctrl+option+cmd+s")
        try host.registerCommand(id: "nothing", titleRu: "Ничего")
        try host.registerCommand(id: "panel", title: host.text(["ru": "Панель", "en": "Panel", "es": "Panel lateral"]))
        try host.setToolbar([.init(id: "upper-button", title: host.text(["ru": "АА", "en": "AA", "es": "AA (es)"]), symbol: "textformat", command: "upper")])
    }

    func onCommand(_ id: String, doc: ZNotesDoc?) throws {
        guard let doc else { throw ZNotesError.plugin }
        switch id {
        case "upper":
            let rev = try doc.info().revision
            let edits = try doc.selectionRanges().filter { $0.length > 0 }.map { ($0, try doc.text($0).uppercased()) }
            if edits.isEmpty { throw ZNotesError.plugin }
            try doc.applyEdits(edits, baseRevision: rev, undoName: "В верхний регистр")
        case "panel":
            let panel = try doc.createPanel(id: "side", title: "Swift", kind: ZN_PANEL_SIDE, edge: ZN_EDGE_LEFT, size: 180)
            let r = try doc.visibleRange()
            panel.view?.addSubview(NSTextField(labelWithString: "\(r.start)+\(r.length)"))
            try panel.setVisible(true)
            try doc.scroll(to: r.start + r.length)
        case "revision2":
            // Not registered, the tests run it by name: the calls of draft revision 2 through the kit.
            try host.setToolbarItemState(id: "upper-button", selected: 2)
            let range = ZNotesRange(start: 0, length: 1)
            let decoration = ZNotesDecoration(id: 1, range: range,
                                              kind: .widget(.checkbox(checked: true), reveal: .inside(range), height: 20))
            let calls: [() throws -> Void] = [
                { try doc.setDecorations([decoration], layer: 0, revision: 1) },
                { try doc.runHostCommand(.toggleDone, baseRevision: 1, target: range) },
                { try doc.runHostCommand(.saveFile, baseRevision: 1) },
            ]
            for call in calls {
                do {
                    try call()
                    throw ZNotesError.plugin
                } catch let error as ZNotesError where error == .unsupported {}
            }
        case "nothing":
            throw ZNotesError.plugin
        default:
            throw ZNotesError.notFound
        }
    }

    func onEvent(_ event: ZNotesEvent) throws { events += 1 }
}

@_cdecl("znotes_plugin_abi_version")
public func abiVersion() -> UInt32 { ZNotesPluginKit.abiVersion }

@_cdecl("znotes_plugin_abi_draft_revision")
public func abiDraftRevision() -> UInt32 { ZNotesPluginKit.abiDraftRevision }

@_cdecl("znotes_plugin_entry_v1")
public func entry(_ host: UnsafePointer<ZnHostApiV1>?, _ out: UnsafeMutablePointer<ZnPluginApiV1>?) -> ZnStatus {
    ZNotesPluginKit.entry(SwiftFixture.self, host, out)
}
