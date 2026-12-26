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
    var encoding: TextEncoding
    var hasBOM: Bool
    /// The kind of break for new lines of this tab. The breaks in the text stay as they are.
    private(set) var lineEnding: LineEnding { didSet { editor?.textView.lineEnding = lineEnding } }
    /// The user chose `lineEnding`; otherwise it follows the file when that is read again.
    private(set) var lineEndingChosen = false
    var isDirty: Bool {
        didSet {
            guard oldValue != isDirty else { return }
            notifyChange()
            NotificationCenter.default.post(name: .znOpenFilesChanged, object: nil)
        }
    }
    /// Version on disk this document is based on.
    var fingerprint: FileFingerprint? { didSet { if fingerprint != nil { vanished = nil } } }
    /// The file is gone from its place: what it was. Not in the session.
    private(set) var vanished: VanishedFile?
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

    /// Which of the two fonts the tab is shown in ("Monospaced Font"); kept in the session, never changes the text.
    var monospaced = true {
        didSet {
            guard oldValue != monospaced else { return }
            editor?.fontChoiceChanged()
            notifyChange()
        }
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
        guard let languageOverride else { return SyntaxLanguage.forExtension(fileURL?.pathExtension ?? "") }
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
    var needsLoadFromDisk = false
    /// Reading it failed: tried again when the file changes or the tab is shown, without repeating the message.
    var loadFailed = false
    /// Dirty file tab restored from the session: compare with disk when first shown.
    var needsDiskCheckOnShow = false

    private var pendingText: String
    private(set) var editor: EditorController?
    var onChange: ((Document) -> Void)?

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
        self.isDirty = isDirty
    }

    var isUntitled: Bool { fileURL == nil }

    var displayName: String {
        if let url = fileURL { return url.lastPathComponent }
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
    }

    /// Every change of the characters: range before the edit and the inserted text.
    private func textEdited(_ range: NSRange, _ text: String) {
        revision += 1
        earlyDecorations = [:] // made for the text before
        Self.onPluginTextChange?(self, range, text)
    }

    /// Called by the editor on every user edit.
    func textDidChange() {
        contentVersion += 1
        isDirty = true
        notifyChange()
    }

    func notifyChange() { onChange?(self) }

    /// New lines get this break from now on. Neither the text nor `isDirty` changes.
    func chooseLineEnding(_ ending: LineEnding) {
        lineEnding = ending
        lineEndingChosen = true
    }

    /// Another tab takes over the choice of this one.
    func copyLineEnding(from other: Document) { (lineEnding, lineEndingChosen) = (other.lineEnding, other.lineEndingChosen) }

    struct VanishedFile {
        let version: FileFingerprint
        fileprivate let hadEdits: Bool
        fileprivate let state: SavedState
    }

    /// What ⌘S would write: the text and its encoding.
    fileprivate struct SavedState: Equatable {
        var contentVersion: Int, encoding: TextEncoding, hasBOM: Bool
    }

    private var savedState: SavedState {
        SavedState(contentVersion: contentVersion, encoding: encoding, hasBOM: hasBOM)
    }

    /// The file was deleted or moved away: only the tab has the text now.
    func fileVanished() {
        guard let version = fingerprint else { return }
        let file = VanishedFile(version: version, hadEdits: isDirty, state: savedState)
        fingerprint = nil
        vanished = file
        isDirty = true
    }

    /// The tab is based on the same version of the file as before it vanished; without edits it is saved again.
    func fileReturned() {
        guard let file = vanished else { return }
        fingerprint = file.version
        isDirty = file.hadEdits || file.state != savedState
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
