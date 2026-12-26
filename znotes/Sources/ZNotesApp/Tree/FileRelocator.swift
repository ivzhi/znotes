import AppKit
import ZNotesCore

/// The only place where znotes changes the path of a file on the disk. Tabs follow the file with their edits, cursor and undo.
/// Files going to another folder: `FileRelocator+Transfer.swift`.
///
/// 1. In the background: `moves.json` says what is about to be renamed.
/// 2. In one step on the main thread, where files are saved and compared with the disk too: the checks, the renaming, the
///    new path of every tab. Nothing can come in between.
/// 3. In the background: the session with the new paths, then `moves.json` goes.
final class FileRelocator {
    unowned let app: AppController
    let journal: MoveJournal
    /// One at a time: the journal has room for one.
    var waiting: [() -> Void] = []
    var isBusy = false
    /// A file is being copied, which may take long.
    var isCopying = false
    let copyQueue = DispatchQueue(label: "znotes.copy", qos: .userInitiated)
    /// For tests: `moves.json` is written, nothing is renamed yet.
    var willRename: () -> Void = {}
    /// Puts a file into the Trash and tells where it is there. Tests have a trash of their own.
    var trash: (URL) throws -> URL = { url in
        if let folder = TestHooks.trash { return try TestHooks.moveToTrash(url, folder) }
        var place: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &place)
        return place as URL? ?? url
    }

    init(app: AppController) {
        self.app = app
        journal = MoveJournal(directory: AppPaths.sessionDirectory)
    }

    /// Gives a file or folder another name in its folder. `done` gets the reason when it did not work; then nothing has changed.
    func rename(_ path: String, to name: String, done: @escaping (String?) -> Void) {
        if name == FilePath.name(path) { return done(nil) }
        if let problem = Self.problem(with: name) { return done(problem) }
        if isCopying { return done(L("Сейчас копируется файл. Попробуйте, когда он скопируется.", "A file is being copied. Try again when it is done.")) }
        guard !isBusy else {
            waiting.append { [weak self] in self?.rename(path, to: name, done: done) }
            return
        }
        guard let entry = RenamedEntry(path, newName: name) else { return done(Self.reason(.gone, name)) }
        if let refusal = refusal(entry) { return done(refusal) }
        isBusy = true
        let finish = { [weak self] (reason: String?) in
            done(reason)
            guard let self else { return }
            self.isBusy = false
            // One that is refused at once starts nothing: then the next one.
            while !self.isBusy, !self.waiting.isEmpty { self.waiting.removeFirst()() }
        }
        let record = MoveRecord(entry, followers: app.followers(of: entry))
        app.sessionQueue.async { [journal, weak self] in
            let result = Result { try journal.begin(record) }
            DispatchQueue.main.async {
                guard let self, !self.app.isSessionClosed else { return } // the record stays, the next launch looks at the disk
                switch result {
                case .success: finish(self.commit(entry, record.id))
                case .failure(let error):
                    // The session with the last renaming is not on the disk: try to write it again.
                    if error is MoveJournal.Unfinished { self.app.flushSession() }
                    finish(Self.journalReason(error))
                }
            }
        }
    }

    private func commit(_ entry: RenamedEntry, _ id: UUID) -> String? {
        willRename()
        TestHooks.reached("journal")
        // The user and other programs may have done something in the meantime.
        var reason: String?
        if RenamedEntry(entry.from, newName: FilePath.name(entry.to))?.isSame(as: entry) != true {
            reason = L("Файл или папку только что изменила другая программа. Попробуйте ещё раз.",
                       "Another application has just changed this file or folder. Try again.")
        } else { reason = refusal(entry) }
        if reason == nil {
            let followers = app.followers(of: entry)
            do {
                try entry.rename { TestHooks.reached("reserved") }
                TestHooks.reached("renamed")
                app.follow(entry, followers.newPaths())
            } catch { reason = Self.reason(error, FilePath.name(entry.to)) }
        }
        if reason == nil, app.writesSession {
            app.unwrittenMove = id
            app.flushSession()
        } else {
            app.sessionQueue.async { [journal] in journal.finish(id) }
        }
        return reason
    }

    // MARK: Refusals

    /// `ignoringName`: whether the new name is free is somebody else's question.
    func refusal(_ entry: RenamedEntry, ignoringName: Bool = false) -> String? {
        // Otherwise the next session would start from nothing and lose the unsaved texts.
        let session = AppPaths.sessionDirectory.path
        if Follower(session, entry) != nil || FilePath.real(session).map({ FilePath.isInside(FilePath.real(FilePath.parent(entry.from)).map {
            FilePath.join($0, FilePath.name(entry.from)) } ?? entry.from, $0) }) == true {
            return L("Здесь znotes хранит вкладки и несохранённый текст.", "znotes keeps your tabs and unsaved text here.")
        }
        let open = app.allDocuments.filter { $0.follows(entry) && $0.fileURL.flatMap { Follower($0.path, entry) } != nil }
        if entry.isFolder, !open.isEmpty { return Self.openFilesReason(open) }
        if let doc = open.first(where: app.isAsking) {
            return L("Сначала ответьте на вопрос о файле «\(doc.displayName)».", "First answer the question about the file “\(doc.displayName)”.")
        }
        if NSApp.modalWindow != nil { return L("Сначала ответьте на открытый вопрос.", "First answer the open question.") }
        return !ignoringName && entry.isTaken ? Self.reason(.taken, FilePath.name(entry.to)) : nil
    }

    private static func openFilesReason(_ docs: [Document]) -> String {
        var seen = Set<URL?>()
        let files = docs.filter { seen.insert($0.fileURL).inserted }.map(\.displayName)
        let names = files.prefix(UnsavedFiles.listLimit).joined(separator: ", "), more = files.count - UnsavedFiles.listLimit
        return more > 0
            ? L("В папке есть открытые файлы: \(names) и ещё \(more). Сначала закройте их вкладки.",
                "The folder has open files: \(names) and \(more) more. Close their tabs first.")
            : L("В папке есть открытые файлы: \(names). Сначала закройте их вкладки.",
                "The folder has open files: \(names). Close their tabs first.")
    }

    // MARK: Reasons

    static func problem(with name: String) -> String? {
        if name.isEmpty { return L("Введите имя.", "Enter a name.") }
        if name == "." || name == ".." { return L("Имя «\(name)» занято системой.", "The name “\(name)” belongs to the system.") }
        if name.contains("/") { return L("В имени не может быть «/».", "A name cannot contain “/”.") }
        if name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            return L("В имени не может быть перевода строки и других управляющих символов.",
                     "A name cannot contain line breaks and other control characters.")
        }
        return nil
    }

    static func reason(_ failure: RenameFailure, _ name: String) -> String {
        switch failure {
        case .taken: L("Имя «\(name)» уже занято.", "The name “\(name)” is already taken.")
        case .gone: L("Здесь больше нет этого файла или папки.", "This file or folder is no longer here.")
        case .noAccess: L("Нет прав, чтобы переименовать.", "You do not have permission to rename this.")
        case .readOnly: L("Диск доступен только для чтения.", "The disk is read-only.")
        case .nameTooLong: L("Имя слишком длинное.", "The name is too long.")
        case .badName: L("Этот диск не принимает такое имя.", "This disk does not accept such a name.")
        case .failed(let code): String(cString: strerror(code))
        }
    }

    static func journalReason(_ error: Error) -> String {
        if error is MoveJournal.Unfinished {
            return L("Сессия ещё не записана на диск. Попробуйте ещё раз.", "The session is not on the disk yet. Try again.")
        }
        return L("Не удалось записать сессию: \(error.localizedDescription)", "Cannot write the session: \(error.localizedDescription)")
    }
}

extension Document {
    /// The file of the tab was deleted: another one that is at its place now is not the file of the tab.
    func follows(_ entry: RenamedEntry) -> Bool { fileURL != nil && (vanished == nil || entry.isFolder) }
}
