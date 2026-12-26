import Foundation
import ZNotesCore
import ZNotesPluginABI

/// A command of znotes a plugin can run (`run_host_command`).
public enum PluginHostCommand: Equatable, Sendable {
    case list(ListCommand)
    case saveFile

    static let saveFileID = "file.save"

    public init?(id: String) {
        switch id {
        case "list.checklist": self = .list(.toggle(.checklist))
        case "list.bulleted": self = .list(.toggle(.bulleted))
        case "list.numbered": self = .list(.toggle(.numbered))
        case "list.toggle_done": self = .list(.toggleDone)
        case Self.saveFileID: self = .saveFile
        default: return nil
        }
    }
}

extension PluginRuntime {
    func runHostCommand(_ inst: PluginInstance, _ doc: PluginDocument, baseRev: UInt64, id: ZnStr, target: UnsafePointer<ZnRange>?) -> ZnStatus {
        guard !inst.stopping else { return ZnStatus(ZN_ERR_STALE) }
        guard let id = string(id) else { return ZnStatus(ZN_ERR_INVALID_UTF8) }
        guard let command = PluginHostCommand(id: id) else { return ZnStatus(ZN_ERR_NOT_FOUND) }
        var range: NSRange?
        if let target {
            let t = CrashGuard.pluginMemory { target.pointee }
            guard baseRev == doc.pluginRevision else { return ZnStatus(ZN_ERR_STALE_REV) }
            let r = NSRange(location: Int(t.start), length: Int(t.len))
            guard Self.validRange(r, in: doc.pluginText) else { return ZnStatus(ZN_ERR_OUT_OF_RANGE) }
            range = r
        }
        switch command {
        case .list(let list):
            doc.pluginRunListCommand(list, target: range)
            return ZnStatus(ZN_OK)
        case .saveFile:
            // The tab can be closed while the user chooses a place: the event still has its handle.
            let h = handle(for: doc)
            var isOver = false
            let isAccepted = doc.pluginSave { [weak self] saved in
                guard !isOver else { return }
                isOver = true
                self?.send(ZN_EV_HOST_COMMAND_DONE, docHandle: h, to: [inst], { $0.value = saved ? 1 : 0 }, key: id)
            }
            return ZnStatus(isAccepted ? ZN_OK : ZN_ERR_STALE)
        }
    }
}
