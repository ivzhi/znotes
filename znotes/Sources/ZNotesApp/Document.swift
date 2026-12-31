import AppKit
import ZNotesCore
import ZNotesPlugins

/// One tab's document. Text lives in the editor once it is created; before that in `pendingText`.
final class Document {
    let id: UUID
    var fileURL: URL? {
        didSet {
            notifyChange()
            if oldValue?.path != fileURL?.path {
                NotificationCenter.default.post(name: .znOpenFilesChanged, object: nil)
                Self.onPathChange?(self)
                editor?.languageChanged()
            }
        }
    }
    var untitledNumber: Int?
    /// Name of a tab that lost its file to another one put in its place: it is saved where the user says.
    var suggestedName: String?
    var encoding: TextEncoding
    var hasBOM: Bool
    /// The kind of break for new lines of this tab. The breaks in the text stay as they are.
    private(set) var lineEnding: LineEnding { didSet { editor?.textView.lineEnding = lineEnding } }
    /// The user chose `lineEnding`; otherwise it follows the file when that is read again.
    private(set) var lineEndingChosen = false
    /// The tab differs from its file. Setting false: the file has now exactly what the tab has. Setting true: what the
    /// file has is not known, so no edit makes the tab unchanged again until it is saved or read.
    var isDirty: Bool {
        get { differsFromFile }
        set {
            saved = newValue ? nil : savedNow()
            differsFromFile = newValue
        }
    }
    private var differsFromFile: Bool {
        didSet {
            guard oldValue != differsFromFile else { return }
            notifyChange()
            NotificationCenter.default.post(name: .znOpenFilesChanged, object: nil)
        }
    }
    /// What ⌘S wrote or the file was read as. Nil when it is not known, and in a tab without a file.
    private var saved: SavedContent?
    /// Version on disk this document is based on.
    var fingerprint: FileFingerprint? { didSet { if fingerprint != nil { vanished = nil } } }
    /// The file is gone from its place: the version it had. Not in the session.
    private(set) var vanished: FileFingerprint?
    /// Bumped on every text change; the session writer compares it with what it already persisted.
    private(set) var contentVersion = 0
    /// Text revision as plugins see it (`rev` in the ABI): +1 on every text change, with or without an editor.
    private(set) var revision: UInt64 = 1
    /// Receives every text change for plugins (TEXT_CHANGED); set by the plugin host.
    nonisolated(unsafe) static var onPluginTextChange: ((Document, NSRange, String) -> Void)?
    /// The tab got another file ("Save As"); set by the plugin host.
    nonisolated(unsafe) static var onPathChange: ((Document) -> Void)?
    /// Reads a tab's file that has not been loaded yet (`needsLoadFromDisk`); set by the plugin host.
    nonisolated(unsafe) static var diskLoader: ((Document) -> Void)?
    /// Saves a tab for a plugin (`file.save`), see `pluginSave`; set by the plugin host.
    nonisolated(unsafe) static var saver: ((Document, @escaping (Bool) -> Void) -> Bool)?
    /// Makes the views of the widgets and hears of clicks on them; set by the plugin host.
    nonisolated(unsafe) static weak var widgetHost: PluginRuntime?
    /// Decorations that came before the editor.
    private var earlyDecorations: [DecorationStore.LayerID: [Decoration]] = [:]
    /// The editor has been put on screen once (restored selection and scroll are applied then).
    var wasShown = false
    private var initialLoad = false
    let undoManager = EditorUndoManager()

    /// "Monospaced Font" of the source; kept in the session, never changes the text.
    var monospaced = true { didSet { if oldValue != monospaced { fontChoiceChanged() } } }
    /// The same while a plugin shows formatted text here (`hasTextColumn`).
    var formattedMonospaced = false { didSet { if oldValue != formattedMonospaced { fontChoiceChanged() } } }
    /// Which of the two fonts the tab is shown in now: every mode has a choice of its own.
    var showsMonospaced: Bool {
        get { hasTextColumn ? formattedMonospaced : monospaced }
        set { if hasTextColumn { formattedMonospaced = newValue } else { monospaced = newValue } }
    }

    private func fontChoiceChanged() {
        editor?.fontChoiceChanged()
        notifyChange()
    }

    /// Indent the user chose for this tab (status bar, menu, session); nil follows the file and the default.
    var indentOverride: IndentStyle? { didSet { if oldValue != indentOverride { notifyChange() } } }
    /// Style found in the file when it was opened; nil when it showed none.
    private var detectedIndent: IndentStyle?
    private var needsIndentDetection = true

    /// Language the user chose for this tab (status bar, menu, session); nil follows the extension of the file.
    var languageOverride: LanguageChoice? {
        didSet {
            guard oldValue != languageOverride else { return }
            editor?.languageChanged()
            notifyChange()
        }
    }
    /// Language in effect; nil for plain text.
    var language: SyntaxLanguage? {
        guard let languageOverride else { return SyntaxLanguage.forExtension(fileURL?.pathExtension ?? suggestedName.map { ($0 as NSString).pathExtension } ?? "") }
        return languageOverride.language
    }

    /// Selection and scroll to apply when the editor is first created (restored session).
    var restoredSelection = NSRange(location: 0, length: 0)
    var restoredScrollY: Double = 0
    /// The same place by its line; nil in a session of an older version and in a file opened just now.
    var restoredTop: ScrollAnchor?
    /// `restoredSelection` comes from a version that turned all breaks into LF: it is moved once the file is read.
    var restoredSelectionCountsLF = false
    /// The file on disk has not been read yet (tab restored from the session): the tab must not be saved over it.
    var needsLoadFromDisk = false { didSet { if needsLoadFromDisk { saved = nil } } }
    /// Reading it failed: tried again when the file changes or the tab is shown, without repeating the message.
    var loadFailed = false
    /// Dirty file tab restored from the session: compare with disk when first shown.
    var needsDiskCheckOnShow = false

    private var pendingText: String
    private(set) var editor: EditorController?
    var onChange: ((Document) -> Void)?
    /// The text was changed by an edit: typing, undo, a command. Not by reading the file.
    var onUserEdit: ((Document) -> Void)?

    init(id: UUID = UUID(), text: String = "", fileURL: URL? = nil, untitledNumber: Int? = nil,
         encoding: TextEncoding = .utf8, hasBOM: Bool = false, lineEnding: LineEnding = .lf, lineEndingChosen: Bool = false, isDirty: Bool = false) {
        self.id = id
        self.pendingText = text
        self.fileURL = fileURL
        self.untitledNumber = untitledNumber
        self.encoding = encoding
        self.hasBOM = hasBOM
        self.lineEnding = lineEnding
        self.lineEndingChosen = lineEndingChosen
        differsFromFile = isDirty
        saved = isDirty ? nil : savedNow()
    }

    var isUntitled: Bool { fileURL == nil }

    var displayName: String {
        if let name = fileURL?.lastPathComponent ?? suggestedName { return name }
        let number = untitledNumber ?? 1
        return L("Без имени \(number)", "Untitled \(number)")
    }

    var text: String {
        get { editor?.textView.string ?? pendingText }
        set {
            if let editor {
                editor.replaceAllText(newValue) // the editor reports the change (textEdited)
            } else {
                let old = NSRange(location: 0, length: (pendingText as NSString).length)
                saved?.edits.willReplace(old, withLength: (newValue as NSString).length, in: pendingText as NSString)
                pendingText = newValue
                // The first read of the file is not a change: nobody has seen the text before it.
                if !initialLoad { textEdited(old, newValue) }
            }
            contentVersion += 1
        }
    }

    /// The tab is marked as unsaved. An untitled one is when it has text: an empty one has nothing to save, even after edits.
    var showsUnsaved: Bool {
        isUntitled ? hasText : isDirty
    }

    /// Not `text`: this runs on every typed character, and that one may copy the whole text.
    var hasText: Bool { (editor?.textView.textStorage?.length ?? (pendingText as NSString).length) > 0 }

    /// Closing the tab asks whether to save it. Not `showsUnsaved` alone: an untitled tab opened with a text nobody edited is not asked about.
    var asksToSaveOnClose: Bool { isDirty && showsUnsaved }

    var isEmptyUntitled: Bool { isUntitled && !isDirty && text.isEmpty }

    func makeEditorIfNeeded(settings: AppSettings) -> EditorController {
        if let editor { return editor }
        let e = EditorController(document: self, text: pendingText, settings: settings)
        pendingText = ""
        editor = e
        undoManager.textView = e.textView
        // Wherever the editor is created (shown tab or a plugin edit in a background tab), changes reach plugins.
        e.willReplaceText = { [weak self, unowned e] range, length in
            self?.saved?.edits.willReplace(range, withLength: length, in: e.textView.text)
        }
        e.onTextEdited = { [weak self] range, text in self?.textEdited(range, text) }
        for (layer, decorations) in earlyDecorations { try? e.decorations.set(decorations, layer: layer, revision: revision) }
        earlyDecorations = [:]
        return e
    }

    // MARK: Decorations of plugins

    /// A tab that was not shown has no editor: it takes the layers when it is made.
    func pluginSetDecorations(_ decorations: [Decoration], layer: DecorationStore.LayerID, revision: UInt64) throws {
        guard revision == self.revision else { throw DecorationStore.Refusal.stale }
        guard let editor else {
            earlyDecorations[layer] = decorations
            return
        }
        try editor.decorations.set(decorations, layer: layer, revision: revision)
    }

    func pluginClearDecorations(_ layer: DecorationStore.LayerID) {
        earlyDecorations[layer] = nil
        editor?.decorations.clear(layer)
    }

    func pluginRemoveDecorations(of plugin: String) {
        earlyDecorations = earlyDecorations.filter { $0.key.plugin != plugin }
        editor?.decorations.removeLayers(of: plugin)
        setTextColumn(false, plugin: plugin)
    }

    /// Plugins that show formatted text here: it has its own choice of the font (`showsMonospaced`) and may stand in a column
    /// (`limitMarkdownWidth` of the settings).
    private var columnPlugins: Set<String> = []
    var hasTextColumn: Bool { !columnPlugins.isEmpty }

    func setTextColumn(_ on: Bool, plugin: String) {
        let had = hasTextColumn
        if on { columnPlugins.insert(plugin) } else { columnPlugins.remove(plugin) }
        if hasTextColumn != had { editor?.textColumnChanged() }
    }

    /// The width of Markdown means something here: a file the built-in plugin formats, or one it was switched on for.
    var isMarkdown: Bool { hasTextColumn || ["md", "markdown"].contains(fileURL?.pathExtension.lowercased() ?? "") }

    /// Every change of the characters: range before the edit and the inserted text.
    private func textEdited(_ range: NSRange, _ text: String) {
        revision += 1
        earlyDecorations = [:] // made for the text before
        Self.onPluginTextChange?(self, range, text)
    }

    /// Called by the editor on every user edit.
    func textDidChange() {
        contentVersion += 1
        compareWithSaved()
        notifyChange()
        onUserEdit?(self)
    }

    func notifyChange() { onChange?(self) }

    /// New lines get this break from now on. Neither the text nor `isDirty` changes.
    func chooseLineEnding(_ ending: LineEnding) {
        lineEnding = ending
        lineEndingChosen = true
    }

    /// Another tab takes over the choice of this one.
    func copyLineEnding(from other: Document) { (lineEnding, lineEndingChosen) = (other.lineEnding, other.lineEndingChosen) }

    /// What ⌘S would write: the text and its encoding.
    fileprivate struct SavedContent {
        var encoding: TextEncoding, hasBOM: Bool
        var edits = UnsavedEdits()
    }

    private func savedNow() -> SavedContent? {
        isUntitled || needsLoadFromDisk ? nil : SavedContent(encoding: encoding, hasBOM: hasBOM)
    }

    /// After every change of the text, the encoding or the BOM.
    private func compareWithSaved() {
        differsFromFile = vanished != nil || !hasSavedContent()
    }

    private func hasSavedContent() -> Bool {
        guard saved?.encoding == encoding, saved?.hasBOM == hasBOM else { return false }
        return saved?.edits.isUndone(in: editor?.textView.text ?? pendingText as NSString) ?? false
    }

    /// The text will be saved in another encoding. Back in the encoding of the file, it gets the BOM of the file.
    func convert(to encoding: TextEncoding) {
        self.encoding = encoding
        if let saved, saved.encoding == encoding { hasBOM = saved.hasBOM }
        else if encoding.bom == nil { hasBOM = false }
        else if encoding == .utf16LE || encoding == .utf16BE { hasBOM = true }
        compareWithSaved()
    }

    func toggleBOM() {
        hasBOM.toggle()
        compareWithSaved()
    }

    /// The file was deleted or moved away: only the tab has the text now.
    func fileVanished() {
        guard let version = fingerprint else { return }
        fingerprint = nil
        vanished = version
        compareWithSaved()
    }

    /// The tab is based on the same version of the file as before it vanished; without edits it is saved again.
    func fileReturned() {
        guard let version = vanished else { return }
        fingerprint = version
        compareWithSaved()
    }

    // MARK: Another file takes the place of the file

    /// What the tab needs to get its file back.
    struct Attachment {
        let doc: Document
        let url: URL
        fileprivate let fingerprint: FileFingerprint?
        fileprivate let saved: SavedContent?
        fileprivate let needsLoad: Bool
        fileprivate let version: Int
    }

    /// The tab keeps its text and its name, unsaved and without a file.
    func releaseFile() -> Attachment? {
        guard let url = fileURL else { return nil }
        let attachment = Attachment(doc: self, url: url, fingerprint: fingerprint, saved: saved, needsLoad: needsLoadFromDisk, version: contentVersion)
        suggestedName = url.lastPathComponent // first: the language follows the name
        fingerprint = nil
        needsLoadFromDisk = false
        needsDiskCheckOnShow = false
        isDirty = true
        fileURL = nil
        return attachment
    }

    /// The file is still there.
    func takeBack(_ a: Attachment) {
        guard fileURL == nil else { return } // saved somewhere in the meantime
        fileURL = a.url
        suggestedName = nil
        fingerprint = a.fingerprint
        needsLoadFromDisk = a.needsLoad
        guard let saved = a.saved, contentVersion == a.version else { return isDirty = true }
        self.saved = saved
        compareWithSaved()
    }

    /// The editor's view state once it is on screen; before that, the restored one (also when a plugin edit
    /// created the editor in a background tab).
    var selection: NSRange { wasShown ? editor?.textView.selectedRange() ?? restoredSelection : restoredSelection }
    var scrollY: Double {
        wasShown ? editor.map { Double($0.scrollView.contentView.bounds.origin.y) } ?? restoredScrollY : restoredScrollY
    }

    var top: ScrollAnchor? { wasShown ? editor?.topAnchor() ?? restoredTop : restoredTop }

    /// The tab leaves the screen with its window or alone. Selection and scroll are kept as after a restart: the editor may
    /// get another size, or another text from the disk, before it is shown again.
    func keepViewState() {
        if wasShown { restoredSelectionCountsLF = false }
        (restoredSelection, restoredScrollY, restoredTop) = (selection, scrollY, top)
        wasShown = false
    }

    /// Indent in effect: the user's choice, else what the file shows, else the default from the settings.
    func effectiveIndent(settings: AppSettings, text: NSString) -> IndentStyle {
        if needsIndentDetection {
            needsIndentDetection = false
            detectedIndent = IndentStyle.detect(in: text, defaultStyle: settings.defaultIndent)
        }
        return indentOverride ?? detectedIndent ?? settings.defaultIndent
    }

    /// `initialLoad`: the first read of the tab's file (`needsLoadFromDisk`), not a change for plugins.
    func apply(_ decoded: DecodedText, initialLoad: Bool = false) {
        self.initialLoad = initialLoad
        defer { self.initialLoad = false }
        needsLoadFromDisk = false
        saved = nil // the caller says when the tab is the same as the file; until then the old text is not worth keeping
        needsIndentDetection = true
        encoding = decoded.encoding
        hasBOM = decoded.hasBOM
        if !lineEndingChosen { lineEnding = decoded.lineEnding }
        if restoredSelectionCountsLF {
            restoredSelectionCountsLF = false
            let moved = TextCodec.selection([restoredSelection.location, restoredSelection.length], fromLFTo: decoded.text)
            restoredSelection = NSRange(location: moved[0], length: moved[1])
        }
        text = decoded.text
        editor?.refreshIndent()
    }
}

/// Undo and redo change the text at old offsets, so unfinished input is accepted first (`finishComposition`).
final class EditorUndoManager: UndoManager {
    weak var textView: ZTextView?

    override func undo() {
        textView?.finishComposition()
        super.undo()
    }

    override func redo() {
        textView?.finishComposition()
        super.redo()
    }
}
