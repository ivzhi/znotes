import AppKit
import ZNotesCore

/// Why something was not done, ready to be shown.
struct RefusalReason: Error {
    let text: String
}

/// The text of a tab with unsaved changes at the moment of the command, and how ⌘S would write it.
struct TabText {
    let text: String
    let encoding: TextEncoding
    let hasBOM: Bool
    let lineEnding: LineEnding

    init(_ doc: Document) { (text, encoding, hasBOM, lineEnding) = (doc.text, doc.encoding, doc.hasBOM, doc.lineEnding) }

    func data() throws -> Data {
        do { return try TextCodec.encode(text, encoding: encoding, hasBOM: hasBOM, lineEnding: lineEnding, preservingLineEndings: true) } catch {
            throw RefusalReason(text: SaveFailure.unencodable(encoding, TextCodec.firstUnencodable(in: text, as: encoding)).reason)
        }
    }
}

/// One file on its way to another folder, or a copy of it.
struct FileJob {
    let from: String
    let to: String
    let isCopy: Bool
    /// For a copy: instead of what is on the disk.
    var text: TabText?
    /// The file that has the name goes to the Trash.
    var replaces = false
    /// The system would not just rename it, though the disk looks the same.
    var needsCopy = false
}

enum JobResult {
    case done
    case stopped
    /// The name belongs to another file, or to a folder.
    case taken
    case failed(String)
}

/// Files that go to another folder. On one disk a file is renamed, as in `rename`. Otherwise:
///
/// 1. In the background: `moves.json`, then the copy under a temporary name next to the new place, whole and on the disk.
/// 2. If another file has the name: its tabs let it go, and the session with them is written.
/// 3. In one step on the main thread: the old file is the copied one → the replaced file goes to the Trash → the copy gets
///    its name → the old file is deleted → the tabs get the new path. What fails is undone.
/// 4. In the background: the session, then `moves.json` goes.
extension FileRelocator {
    fileprivate final class Run {
        let job: FileJob
        let entry: RenamedEntry
        let id: UUID
        let temporary: String?
        let control: CopyControl
        let attempt: Int
        let done: (JobResult) -> Void
        var versions: FileCopy.Versions?
        /// Tabs of the file that is being replaced.
        var released: [Document.Attachment]?

        init(_ job: FileJob, _ entry: RenamedEntry, _ record: MoveRecord, _ control: CopyControl, _ attempt: Int, _ done: @escaping (JobResult) -> Void) {
            (self.job, self.entry, self.control, self.attempt, self.done) = (job, entry, control, attempt, done)
            (id, temporary) = (record.id, record.temporary)
        }
    }

    /// The file may be saved while it is copied: then it is copied again, but not forever.
    private static let attempts = 3

    func transfer(_ job: FileJob, _ control: CopyControl, attempt: Int = 1, done: @escaping (JobResult) -> Void) {
        guard !isBusy else {
            waiting.append { [weak self] in self?.transfer(job, control, attempt: attempt, done: done) }
            return
        }
        if control.isStopped { return done(.stopped) }
        guard let entry = RenamedEntry(job.from, to: job.to) else { return done(.failed(Self.reason(.gone, ""))) }
        if let obstacle = obstacle(job, entry) { return done(obstacle) }
        isBusy = true
        let isCopied = job.isCopy || job.needsCopy || !entry.staysOnDisk
        isCopying = isCopied
        let record = MoveRecord(entry, followers: job.isCopy ? [] : app.followers(of: entry),
                                temporary: isCopied ? FileCopy.temporaryPath(for: job.to) : nil, isCopy: job.isCopy, replaces: job.replaces)
        let run = Run(job, entry, record, control, attempt, done)
        app.sessionQueue.async { [journal, weak self] in
            let result = Result { try journal.begin(record, fullSync: !job.isCopy) }
            DispatchQueue.main.async {
                guard let self, !self.app.isSessionClosed else { return } // the next launch cleans up
                switch result {
                case .success: if isCopied { self.copy(run) } else { self.commit(run) }
                case .failure(let error):
                    if error is MoveJournal.Unfinished { self.app.flushSession() }
                    self.end(run, .failed(Self.journalReason(error)))
                }
            }
        }
    }

    private func copy(_ run: Run) {
        let job = run.job, temporary = run.temporary!, control = run.control
        if TestHooks.isActive { control.onProgress = { TestHooks.reached("copying") } }
        copyQueue.async { [weak self] in
            let result = Result<FileCopy.Versions?, Error> {
                guard let text = job.text else {
                    return try FileCopy.copy(job.from, to: temporary, fullSync: !job.isCopy, control: control)
                }
                try FileCopy.write(text.data(), attributesOf: job.from, to: temporary)
                return nil
            }
            DispatchQueue.main.async {
                guard let self, !self.app.isSessionClosed else { return }
                switch result {
                case .failure(CopyFailure.stopped): self.cancel(run, .stopped)
                case .failure(let error): self.cancel(run, .failed(Self.copyReason(error)))
                case .success(let versions):
                    run.versions = versions
                    guard let versions, !job.isCopy else { return self.commit(run) }
                    self.app.sessionQueue.async { [journal = self.journal] in
                        let written = Result { try journal.copied(run.id, versions) }
                        DispatchQueue.main.async {
                            guard !self.app.isSessionClosed else { return }
                            if case .failure(let error) = written { return self.cancel(run, .failed(Self.journalReason(error))) }
                            self.commit(run)
                        }
                    }
                }
            }
        }
    }

    // MARK: The step on the main thread

    private func commit(_ run: Run) {
        let job = run.job, entry = run.entry
        willRename()
        TestHooks.reached(run.temporary == nil ? "journal" : "copied")
        if run.control.isStopped { return cancel(run, .stopped) }
        if !job.isCopy {
            // Saved in the meantime, by ⌘S or by another program: from the beginning.
            let isSame = RenamedEntry(entry.from, to: entry.to)?.isSame(as: entry) == true
                && (run.versions == nil || run.versions?.source == FileFingerprint.of(URL(fileURLWithPath: entry.from)))
            guard isSame else {
                guard run.attempt < Self.attempts else { return cancel(run, .failed(Self.copyReason(CopyFailure.changing))) }
                return cancel(run, then: { [weak self] in self?.transfer(job, run.control, attempt: run.attempt + 1, done: run.done) })
            }
        }
        if let obstacle = obstacle(job, entry) { return cancel(run, obstacle) }
        let isReplacing = job.replaces && FileCopy.isTaken(entry.to)
        if isReplacing, let old = RenamedEntry(entry.to, to: entry.to) {
            let docs = app.documents(of: old)
            if run.released == nil {
                switch app.releaseFile(of: docs) {
                case .failure(let reason): return cancel(run, .failed(reason.text))
                case .success(let released): run.released = released
                }
                if !docs.isEmpty, app.writesSession {
                    return app.flushSession { written in
                        TestHooks.reached("released")
                        DispatchQueue.main.async { [weak self] in
                            guard let self, !self.app.isSessionClosed else { return }
                            if written { self.commit(run) } else { self.cancel(run, .failed(Self.sessionReason)) }
                        }
                    }
                }
            } else if !docs.isEmpty { return cancel(run, .failed(Self.changedReason)) } // opened again just now
        }
        place(run, isReplacing: isReplacing)
    }

    private func place(_ run: Run, isReplacing: Bool) {
        let job = run.job, entry = run.entry, followers = job.isCopy ? [] : app.followers(of: entry)
        var trashed: URL?
        func undo(_ result: JobResult, retry: (() -> Void)? = nil) {
            let then = retry ?? { run.done(result) }
            guard let trashed else { return cancel(run, then: then) }
            do { try FileCopy.place(trashed.path, at: entry.to) } catch {
                // The texts of its tabs are in the session.
                run.released = nil
                let reason = if case .failed(let text) = result { text } else { Self.changedReason }
                return cancel(run, .failed(reason + " " + L("Прежний файл остался в Корзине.", "The replaced file is still in the Trash.")))
            }
            cancel(run, then: then)
        }
        if isReplacing {
            do { trashed = try trash(URL(fileURLWithPath: entry.to)) } catch {
                return cancel(run, .failed(L("Прежний файл не удалось убрать в Корзину, поэтому он не заменён: \(error.localizedDescription)",
                                             "The file with this name was not replaced: it cannot be moved to the Trash. \(error.localizedDescription)")))
            }
            TestHooks.reached("trashed")
        }
        do {
            guard let temporary = run.temporary else {
                try entry.rename { TestHooks.reached("reserved") }
                return finish(run, followers)
            }
            try FileCopy.place(temporary, at: entry.to) { TestHooks.reached("reserved") }
        } catch {
            switch error {
            case .taken: undo(.taken)
            case .failed(EXDEV) where run.temporary == nil:
                var copied = job
                copied.needsCopy = true
                undo(.taken, retry: { [weak self] in self?.transfer(copied, run.control, done: run.done) })
            default: undo(.failed(Self.writeReason(error)))
            }
            return
        }
        guard !job.isCopy else { return finish(run, followers) }
        TestHooks.reached("placed")
        AtomicFile.syncDirectory(URL(fileURLWithPath: FilePath.parent(entry.to)))
        guard unlink(entry.from) == 0 else {
            let code = errno
            unlink(entry.to)
            return undo(.failed(L("Файл нельзя удалить со старого места: \(String(cString: strerror(code)))",
                                  "The file cannot be deleted from its old place: \(String(cString: strerror(code)))")))
        }
        finish(run, followers)
    }

    /// Everything has worked.
    private func finish(_ run: Run, _ followers: [Follower]) {
        TestHooks.reached("renamed")
        let entry = run.entry
        if run.job.isCopy {
            app.reloadTrees([FilePath.parent(entry.to)])
            app.sessionQueue.async { [journal] in journal.finish(run.id) }
        } else {
            let versions = run.versions.flatMap { v in FileFingerprint.of(URL(fileURLWithPath: entry.to)).map { (old: v.source, new: $0) } }
            app.follow(entry, followers.newPaths(), versions: versions)
            if app.writesSession {
                app.unwrittenMove = run.id
                app.flushSession()
            } else { app.sessionQueue.async { [journal] in journal.finish(run.id) } }
        }
        end(run, .done)
    }

    /// Nothing has changed on the disk, or it was undone.
    private func cancel(_ run: Run, _ result: JobResult) { cancel(run, then: { run.done(result) }) }

    private func cancel(_ run: Run, then: @escaping () -> Void) {
        if let temporary = run.temporary { unlink(temporary) }
        if let released = run.released { app.takeBack(released) }
        app.sessionQueue.async { [journal] in journal.finish(run.id) }
        end(then)
    }

    private func end(_ run: Run, _ result: JobResult) { end { run.done(result) } }

    private func end(_ then: () -> Void) {
        (isBusy, isCopying) = (false, false)
        then()
        // One that is refused at once starts nothing: then the next one.
        while !isBusy, !waiting.isEmpty { waiting.removeFirst()() }
    }

    // MARK: Obstacles

    private func obstacle(_ job: FileJob, _ entry: RenamedEntry) -> JobResult? {
        let folder = FilePath.parent(entry.to)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
            return .failed(L("Папки, куда вставляется файл, больше нет.", "The folder to paste into is gone."))
        }
        // The session has its own files there.
        if let real = FilePath.real(folder), let session = FilePath.real(AppPaths.sessionDirectory.path), real == session || FilePath.isInside(real, session) {
            return .failed(L("Здесь znotes хранит вкладки и несохранённый текст.", "znotes keeps your tabs and unsaved text here."))
        }
        if !job.isCopy, let refusal = refusal(entry, ignoringName: true) { return .failed(refusal) }
        guard let old = RenamedEntry(entry.to, to: entry.to) else { return FileCopy.isTaken(entry.to) ? .taken : nil }
        guard job.replaces, !old.isFolder else { return .taken }
        if let doc = app.documents(of: old).first(where: app.isAsking) {
            return .failed(L("Сначала ответьте на вопрос о файле «\(doc.displayName)».", "First answer the question about the file “\(doc.displayName)”."))
        }
        return nil
    }

    // MARK: Reasons

    private static var changedReason: String {
        L("Файл или папку только что изменила другая программа. Попробуйте ещё раз.", "Another application has just changed this file or folder. Try again.")
    }

    private static var sessionReason: String {
        L("Сессия ещё не записана на диск. Попробуйте ещё раз.", "The session is not on the disk yet. Try again.")
    }

    private static func copyReason(_ error: Error) -> String {
        if let reason = error as? RefusalReason { return reason.text }
        guard let failure = error as? CopyFailure else { return error.localizedDescription }
        switch failure {
        case .stopped: return ""
        case .changing: return L("Файл всё время меняется. Попробуйте, когда другая программа допишет его.",
                                 "The file keeps changing. Try again when the other application has finished writing it.")
        case .notAFile: return AppController.NotAFile().errorDescription ?? ""
        case .diskFull: return L("На диске не хватает места.", "There is not enough room on the disk.")
        case .tooBig: return L("Файл слишком большой для этого диска.", "The file is too large for this disk.")
        case .read(.noAccess): return L("Нет прав, чтобы прочитать файл.", "You do not have permission to read the file.")
        case .read(let failure): return reason(failure, "")
        case .write(let failure): return writeReason(failure)
        }
    }

    private static func writeReason(_ failure: RenameFailure) -> String {
        if failure == .noAccess { return L("Нет прав, чтобы перенести файл в эту папку.", "You do not have permission to put the file into this folder.") }
        return reason(failure, "")
    }
}
