import AppKit
import ZNotesCore

extension Notification.Name {
    /// Another set of open files, another path of one, or it was saved or changed. Not on every typed character.
    static let znOpenFilesChanged = Notification.Name("znotes.openFilesChanged")
}

/// The files open in all windows, by their real paths, as the trees need them.
final class OpenFiles {
    /// Real path → has unsaved changes.
    private(set) var files: [String: Bool] = [:]
    var onChange: (() -> Void)?

    /// Asking for a real path may take long on a slow disk: once per file, in the background.
    private var realPaths: [String: String] = [:]
    private let queue = DispatchQueue(label: "znotes.open-files", qos: .userInitiated, attributes: .concurrent)
    private var wanted: [(path: String, unsaved: Bool)] = []
    private var asked = Set<String>()

    func update(_ open: [(path: String, unsaved: Bool)]) {
        wanted = open
        let paths = Set(open.map(\.path))
        realPaths = realPaths.filter { paths.contains($0.key) }
        for path in paths where realPaths[path] == nil && asked.insert(path).inserted {
            queue.async { [weak self] in
                let real = Self.realPath(path)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.asked.remove(path)
                    self.realPaths[path] = real
                    self.publish()
                }
            }
        }
        publish()
    }

    /// The file of a tab has another path. Its real one is found at once: the tree must not show the file as closed for a moment.
    func moved(to path: String) { realPaths[path] = Self.realPath(path) }

    /// A deleted file has no real path; the folder it was in has.
    static func realPath(_ path: String) -> String {
        FilePath.real(path) ?? FilePath.real(FilePath.parent(path)).map { FilePath.join($0, FilePath.name(path)) } ?? path
    }

    private func publish() {
        var now: [String: Bool] = [:]
        for file in wanted {
            guard let real = realPaths[file.path] else { continue }
            now[real] = file.unsaved || now[real] == true
        }
        guard now != files else { return }
        files = now
        onChange?()
    }
}
