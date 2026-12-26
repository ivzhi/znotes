import AppKit
import ZNotesCore

/// Files cut or copied in a tree.
struct FileClipboard: Equatable {
    private(set) var paths: [String]
    let isCut: Bool

    init(paths: [String] = [], isCut: Bool = false) { (self.paths, self.isCut) = (paths, isCut) }

    var cut: Set<String> { isCut ? Set(paths) : [] }

    /// They were renamed, or the folder they are in.
    mutating func follow(_ moved: [String: String]) { paths = paths.map { moved[$0] ?? $0 } }
}

/// One "Paste": files go to the folder one after another. What fails does not stop the others and is named at the end.
final class FileTransfer {
    enum Answer { case replace, rename, skip }

    struct Question {
        let name: String
        let folder: String
        /// The name the file gets with `rename`.
        let freeName: String
        /// Nil: the file that has the name can be replaced.
        let whyNotReplaced: String?
        /// There are more files after this one.
        let isAboutMore: Bool
    }

    struct Failure: Equatable {
        let name: String
        let reason: String
    }

    private unowned let app: AppController
    private let files: [String]
    private let folder: String
    let isCopy: Bool
    private weak var wc: MainWindowController?
    let control = CopyControl()
    private(set) var failures: [Failure] = []
    private var done: () -> Void = {}
    /// The unsaved texts at the moment of the command.
    private var texts: [String: TabText] = [:]
    private var index = 0
    private var answerForAll: Answer?
    /// What this command has brought to the folder: "Replace" for all is not about these.
    private var placed = Set<String>()
    private var panel: TransferPanel?
    private var timer: Timer?
    private var started = Date()
    private var isAsking = false
    /// A short command shows no panel.
    static let panelDelay: TimeInterval = 0.7

    init(app: AppController, files: [String], to folder: String, isCopy: Bool, in wc: MainWindowController) {
        (self.app, self.files, self.folder, self.isCopy, self.wc) = (app, files, folder, isCopy, wc)
    }

    func start(done: @escaping () -> Void) {
        self.done = done
        if isCopy { for path in files { texts[path] = unsavedText(of: path) } }
        started = Date()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.showProgress() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        next()
    }

    /// What is done stays, the rest is not touched.
    func stop() { control.stop() }

    /// Two tabs may show the file: the one in the window of the command first, and the one on the screen before all.
    private func unsavedText(of path: String) -> TabText? {
        var st = stat()
        // A link is copied itself.
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, let entry = RenamedEntry(path, to: path) else { return nil }
        let open = Set(app.allDocuments.map(\.id)) // a tab of a closed window does not count
        let changed = app.documents(of: entry).filter { open.contains($0.id) && $0.isDirty && !$0.needsLoadFromDisk }
        let doc = changed.first { $0 === wc?.activeDocument } ?? changed.first { wc?.index(of: $0) != nil } ?? changed.first
        return doc.map(TabText.init)
    }

    // MARK: One file after another

    private func next() {
        guard index < files.count, !control.isStopped else { return finish() }
        let from = files[index], name = FilePath.name(from)
        guard let entry = RenamedEntry(from, to: from) else { return fail(FileRelocator.reason(.gone, name)) }
        guard !entry.isFolder else { return fail(L("Папки не переносятся и не копируются.", "Folders are not moved or copied.")) }
        if FileCopy.isSameFolder(FilePath.parent(from), folder) {
            guard isCopy else { return goOn() } // it is there already
            return send(from, as: FileCopy.freeName(for: name, in: folder) { stem in
                L("\(stem) копия", "\(stem) copy", note: "name of a copy of a file in the same folder, without the extension")
            })
        }
        send(from, as: name)
    }

    private func goOn() {
        index += 1
        DispatchQueue.main.async { [weak self] in self?.next() } // any number of files
    }

    private func fail(_ reason: String) {
        failures.append(Failure(name: FilePath.name(files[index]), reason: reason))
        goOn()
    }

    private func send(_ from: String, as name: String, replaces: Bool = false) {
        let to = FilePath.join(folder, name)
        let job = FileJob(from: from, to: to, isCopy: isCopy, text: texts[from], replaces: replaces)
        app.relocator.transfer(job, control) { [weak self] result in
            guard let self else { return }
            switch result {
            case .done:
                self.placed.insert(Self.anyCase(to))
                self.goOn()
            case .stopped: self.finish()
            case .failed(let reason): self.fail(reason)
            case .taken: self.nameIsTaken(from, to)
            }
        }
    }

    // MARK: The name is taken

    private static func anyCase(_ path: String) -> String { path.folding(options: .caseInsensitive, locale: nil) }

    private func nameIsTaken(_ from: String, _ to: String) {
        let name = FilePath.name(to), whyNot = whyNotReplaced(to)
        let freeName = FileCopy.freeName(for: name, in: folder)
        let act = { [weak self] (answer: Answer) in
            guard let self else { return }
            switch answer {
            // The name may have been taken since: then there is another question.
            case .rename: self.send(from, as: FileCopy.freeName(for: name, in: self.folder))
            case .replace: self.send(from, as: name, replaces: true)
            case .skip: self.goOn()
            }
        }
        if let answer = answerForAll, answer != .replace || whyNot == nil && !placed.contains(Self.anyCase(to)) { return act(answer) }
        isAsking = true
        panel?.orderOut(nil)
        ask(Question(name: name, folder: FilePath.name(folder), freeName: freeName, whyNotReplaced: whyNot,
                     isAboutMore: index + 1 < files.count)) { [weak self] answer, isForAll in
            guard let self else { return }
            if isForAll { self.answerForAll = answer }
            Self.afterSheet(of: self.wc) { [weak self] in
                guard let self else { return }
                self.isAsking = false
                act(answer)
            }
        }
    }

    private func whyNotReplaced(_ to: String) -> String? {
        if RenamedEntry(to, to: to)?.isFolder == true {
            return L("Это имя занято папкой, а папку заменить нельзя.", "A folder has this name, and folders cannot be replaced.")
        }
        guard FileCopy.mayHaveTrash(folder) else {
            return L("На этом диске нет Корзины, поэтому прежний файл заменить нельзя.", "This disk has no Trash, so the file with this name cannot be replaced.")
        }
        return nil
    }

    /// Tests answer without a window.
    static var answer: ((Question) -> (Answer, Bool))?

    private func ask(_ question: Question, _ done: @escaping (Answer, Bool) -> Void) {
        if let answer = Self.answer {
            let (what, isForAll) = answer(question)
            return DispatchQueue.main.async { done(what, isForAll) }
        }
        let alert = TransferQuestion.alert(question)
        present("fileNameTaken", alert) { response in
            let answer: Answer = switch response {
            case .alertFirstButtonReturn: .rename
            case .alertThirdButtonReturn: .replace
            default: .skip
            }
            done(answer, alert.suppressionButton?.state == .on)
        }
    }

    private func present(_ id: String, _ alert: NSAlert, _ done: @escaping (NSApplication.ModalResponse) -> Void = { _ in }) {
        let window = wc?.window.flatMap { $0.isVisible ? $0 : nil } ?? app.keyWindowController?.window
        if let window { Alerts.presentSheet(id: id, alert, for: window, completion: done) } else { done(Alerts.present(id: id, alert)) }
    }

    /// A sheet that is still closing looks like an open question about the files of its window.
    static func afterSheet(of wc: MainWindowController?, _ then: @escaping () -> Void) {
        guard wc?.window?.attachedSheet != nil else { return then() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak wc] in afterSheet(of: wc, then) }
    }

    // MARK: Progress and the end

    private func showProgress() {
        guard !isAsking, index < files.count, Date().timeIntervalSince(started) > Self.panelDelay else { return }
        let from = files[index]
        if panel == nil {
            panel = TransferPanel(isCopy: isCopy)
            panel?.onStop = { [weak self] in self?.stop() }
        }
        var st = stat()
        let size = stat(from, &st) == 0 ? Double(st.st_size) : 0
        let part = size > 0 ? min(1, Double(control.copiedBytes) / size) : 0
        panel?.show(FilePath.name(from), number: index + 1, of: files.count, progress: (Double(index) + part) / Double(files.count))
        if panel?.isVisible == false { panel?.show(over: wc?.window) }
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        panel?.close()
        panel = nil
        done()
        if !failures.isEmpty { present("transferFailed", TransferReport.alert(failures, isCopy: isCopy)) }
    }
}
