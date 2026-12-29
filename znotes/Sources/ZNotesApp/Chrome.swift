import AppKit
import ZNotesCore

/// A stationary pointer can arm the delay only once per title entry.
struct MenuHover {
    static let delay: TimeInterval = 0.25
    private var title: Int?
    private(set) var deadline: TimeInterval?
    private var tracking = false
    private var protectedClicks: ClosedRange<TimeInterval>?

    mutating func beginPopup(fromHover: Bool, at now: TimeInterval, interval: TimeInterval) {
        protectedClicks = fromHover ? now...(now + interval) : nil
    }

    mutating func shouldReopen(clickAt time: TimeInterval?, onTitle: Bool, selected: Bool, switching: Bool) -> Bool {
        defer { protectedClicks = nil }
        guard onTitle, !selected, !switching, let time else { return false }
        return protectedClicks?.contains(time) == true
    }

    mutating func move(to index: Int?, at now: TimeInterval) -> Int? {
        if title != index {
            title = index
            deadline = index != nil && !tracking ? now + Self.delay : nil
            if tracking { return index }
        }
        guard let deadline, now >= deadline else { return nil }
        open(at: index)
        return index
    }

    mutating func open(at pointer: Int?) {
        tracking = true
        title = pointer
        deadline = nil
    }

    mutating func close(at pointer: Int?) {
        tracking = false
        title = pointer
        deadline = nil
    }
}

/// Menu strip inside the window, under the title bar (Windows / Notepad++ style).
final class InWindowMenuBar: NSView {
    let menus: [NSMenu]
    private var buttons: [NSButton] = []
    static let height: CGFloat = 24

    init(menus: [NSMenu]) {
        self.menus = menus
        super.init(frame: .zero)
        for (i, m) in menus.enumerated() {
            let b = NSButton(title: m.title, target: self, action: #selector(clicked(_:)))
            b.isBordered = false
            b.font = .systemFont(ofSize: 13)
            b.tag = i
            b.setButtonType(.momentaryChange)
            b.sizeToFit()
            b.setAccessibilityRole(.menuBarItem)
            addSubview(b)
            buttons.append(b)
        }
        setAccessibilityRole(.menuBar)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved],
                owner: self, userInfo: nil))
        NotificationCenter.default.addObserver(
            self, selector: #selector(resignedKey(_:)), name: NSWindow.didResignKeyNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        var x: CGFloat = 8
        for b in buttons {
            let w = b.intrinsicContentSize.width + 14
            b.frame = NSRect(x: x, y: 2, width: w, height: bounds.height - 4)
            x += w
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    private var hover = MenuHover()
    private var pending: Timer?
    private var current: Int?
    private var next: Int?

    private var pointerTitle: Int? {
        guard let window else { return nil }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return buttons.firstIndex { $0.frame.contains(point) }
    }

    private var canHover: Bool {
        NSApp.isActive && window?.isKeyWindow == true && window?.attachedSheet == nil
            && NSApp.modalWindow == nil && NSEvent.pressedMouseButtons == 0
    }

    override func mouseEntered(with event: NSEvent) { updateHover() }
    override func mouseMoved(with event: NSEvent) { updateHover() }
    override func mouseExited(with event: NSEvent) { updateHover() }

    private func updateHover() {
        guard current == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard canHover else {
            cancelDelay()
            return
        }
        let previous = hover.deadline
        if let index = hover.move(to: pointerTitle, at: now) {
            show(index, fromHover: true)
        } else if previous != hover.deadline || pending == nil {
            pending?.invalidate()
            pending = nil
            guard let deadline = hover.deadline else { return }
            pending = Timer.scheduledTimer(withTimeInterval: deadline - now, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.pending = nil
                    self?.updateHover()
                }
            }
        }
    }

    @objc private func resignedKey(_ notification: Notification) {
        if notification.object as? NSWindow === window, current == nil { cancelDelay() }
    }

    private func cancelDelay() {
        pending?.invalidate()
        pending = nil
        hover.close(at: pointerTitle)
    }

    @objc private func clicked(_ sender: NSButton) { open(menuAt: sender.tag) }

    /// Opens a menu for a button click or keyboard shortcut (F10, ⌃⌥+letter).
    func open(menuAt index: Int) {
        guard menus.indices.contains(index), current == nil else { return }
        show(index, fromHover: false)
    }

    // NSMenu runs a nested tracking loop and takes over mouse events from the view.
    private func trackPointer() {
        guard let current, canHover,
            let index = hover.move(to: pointerTitle, at: ProcessInfo.processInfo.systemUptime),
            index != current
        else { return }
        next = index
        menus[current].cancelTrackingWithoutAnimation()
    }

    private func show(_ index: Int, fromHover: Bool) {
        pending?.invalidate()
        pending = nil
        hover.open(at: pointerTitle)
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackPointer() }
        }
        RunLoop.main.add(timer, forMode: .eventTracking)
        next = index
        var openedByHover = fromHover
        while let active = next {
            current = active
            next = nil
            let button = buttons[active]
            button.highlight(true)
            let anchor = NSPoint(x: button.frame.minX, y: button.frame.maxY + 2)
            let started = ProcessInfo.processInfo.systemUptime
            hover.beginPopup(fromHover: openedByHover, at: started, interval: NSEvent.doubleClickInterval)
            let selected = menus[active].popUp(positioning: nil, at: anchor, in: self)
            button.highlight(false)
            openedByHover = next != nil

            // AppKit can replace currentEvent during dismissal, even after mouse-up.
            let ended = ProcessInfo.processInfo.systemUptime
            let elapsed = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
            let clickTime = ended - elapsed
            if hover.shouldReopen(
                clickAt: clickTime >= started ? clickTime : nil, onTitle: pointerTitle == active,
                selected: selected, switching: next != nil)
            {
                // Consume only a title press reposted by this popup, never a later click.
                if let down = NSApp.nextEvent(
                    matching: .leftMouseDown, until: nil, inMode: .eventTracking, dequeue: false),
                    down.window === window, (started...ended).contains(down.timestamp),
                    button.frame.contains(convert(down.locationInWindow, from: nil))
                {
                    _ = NSApp.nextEvent(matching: .leftMouseDown, until: nil, inMode: .eventTracking, dequeue: true)
                }
                next = active
            }
        }
        timer.invalidate()
        current = nil
        cancelDelay()
    }

    /// Whether the focus is where the shortcuts of this plugin (its id) work.
    var mayTakeKeys: ((String) -> Bool)?

    /// Key equivalents of the in-window menus take precedence over the system menu bar.
    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        for m in menus {
            if m.identifier == MenuBuilder.pluginsMenuID {
                // A menu for every plugin, named after it.
                for sub in m.items.compactMap(\.submenu) where sub.identifier.map({ mayTakeKeys?($0.rawValue) ?? true }) ?? true {
                    if sub.performKeyEquivalent(with: event) { return true }
                }
            } else if m.performKeyEquivalent(with: event) {
                return true
            }
        }
        return false
    }
}

/// Bottom status line: caret position, selection, encoding, line endings.
final class StatusBarView: NSView {
    static let height: CGFloat = 22
    private let position = NSTextField(labelWithString: "")
    /// What plugins say about the tab.
    let pluginStatus = NSTextField(labelWithString: "")
    let encodingButton = NSPopUpButton(frame: .zero, pullsDown: true)
    let lineEndingButton = NSPopUpButton(frame: .zero, pullsDown: true)
    let indentButton = NSPopUpButton(frame: .zero, pullsDown: true)
    let languageButton = NSPopUpButton(frame: .zero, pullsDown: true)
    /// Right edge belongs to the terminal stage: shows or hides the console.
    let consoleButton = NSButton(title: L("Терминал", "Terminal"), target: nil, action: #selector(ZNotesActions.toggleConsole(_:)))

    override init(frame: NSRect) {
        super.init(frame: frame)
        position.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        position.textColor = .secondaryLabelColor
        pluginStatus.font = .systemFont(ofSize: 11)
        pluginStatus.textColor = .secondaryLabelColor
        pluginStatus.lineBreakMode = .byTruncatingTail
        pluginStatus.isHidden = true
        addSubview(position)
        addSubview(pluginStatus)
        for b in [encodingButton, lineEndingButton, indentButton, languageButton] {
            b.isBordered = false
            b.font = .systemFont(ofSize: 11)
            (b.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
            addSubview(b)
        }
        consoleButton.isBordered = false
        consoleButton.font = .systemFont(ofSize: 11)
        consoleButton.toolTip = L("Показать или скрыть терминал (⌃`)", "Show or hide the terminal (⌃`)")
        addSubview(consoleButton)
        encodingButton.toolTip = L("Кодировка", "Encoding")
        lineEndingButton.toolTip = L("Переводы строк", "Line endings")
        indentButton.toolTip = L("Отступ в этой вкладке", "Indentation of this tab")
        indentButton.setAccessibilityLabel(L("Отступ", "Indentation"))
        languageButton.toolTip = L("Язык этой вкладки", "Language of this tab")
        languageButton.setAccessibilityLabel(L("Язык", "Language"))
        position.lineBreakMode = .byTruncatingTail
        position.allowsExpansionToolTips = true // the whole text when a narrow window cuts it off
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let leW: CGFloat = 60, encW: CGFloat = 130
        let conW: CGFloat = 70
        consoleButton.frame = NSRect(x: bounds.width - conW - 6, y: 1, width: conW, height: h - 2)
        lineEndingButton.frame = NSRect(x: bounds.width - conW - leW - 10, y: 1, width: leW, height: h - 2)
        encodingButton.frame = NSRect(x: bounds.width - conW - leW - encW - 14, y: 1, width: encW, height: h - 2)
        let indW: CGFloat = 96
        indentButton.frame = NSRect(x: encodingButton.frame.minX - indW - 4, y: 1, width: indW, height: h - 2)
        let langW: CGFloat = 150
        languageButton.frame = NSRect(x: indentButton.frame.minX - langW - 4, y: 1, width: langW, height: h - 2)
        // In a narrow window the caret position is more important than the language.
        languageButton.isHidden = languageButton.frame.minX < 140
        let right = languageButton.isHidden ? indentButton.frame.minX : languageButton.frame.minX
        let y = (h - 15) / 2, room = max(0, right - 14)
        guard !pluginStatus.isHidden else {
            position.frame = NSRect(x: 10, y: y, width: min(700, room), height: 15)
            return
        }
        // The caret position is short; only with a long message after it the two share the room.
        let gap: CGFloat = 12, wanted = pluginStatus.fittingSize.width.rounded(.up)
        let positionWidth = min(position.fittingSize.width.rounded(.up), max(room - gap - wanted, room / 2))
        position.frame = NSRect(x: 10, y: y, width: positionWidth, height: 15)
        pluginStatus.frame = NSRect(x: 10 + positionWidth + gap, y: y, width: max(0, min(wanted, room - positionWidth - gap)), height: 15)
    }

    private func showPluginStatus(_ text: String) {
        // The caret position before it changes its width, too.
        if !text.isEmpty { needsLayout = true }
        guard pluginStatus.stringValue != text else { return }
        pluginStatus.stringValue = text
        pluginStatus.toolTip = text.isEmpty ? nil : text // the whole of it, also when it is cut off
        pluginStatus.isHidden = text.isEmpty
        needsLayout = true
    }

    func update(line: Int, column: Int, selected: Int, document: Document?) {
        var s = selected > 0
            ? L("Стр \(line), кол \(column)  (выделено \(selected))", "Ln \(line), Col \(column)  (\(selected) selected)")
            : L("Стр \(line), кол \(column)", "Ln \(line), Col \(column)")
        if let error = document?.editor?.jsonDiagnostics.error { s += "  · " + error.message }
        if document?.editor?.caretLineHasNoColors == true { s += L("  · длинная строка без подсветки", "  · long line, no highlighting") }
        position.stringValue = s
        showPluginStatus(document.flatMap { PluginHost.shared?.runtime.status(for: $0) } ?? "")
        guard let doc = document else { return }
        let language = doc.language?.name ?? LanguageMenu.plainTitle
        // The menus have the same items every time, and checkmarks are set when a menu opens. This runs on every key, so a
        // menu is made again only together with its title.
        if languageButton.title != language {
            let menu = NSMenu()
            LanguageMenu.items().forEach(menu.addItem)
            setPullDownTitle(languageButton, language, menu: menu)
        }
        let enc = doc.encoding.displayName + (doc.hasBOM && doc.encoding.bom != nil ? " BOM" : "")
        if encodingButton.title != enc { setPullDownTitle(encodingButton, enc, menu: encodingMenu()) }
        let indent = (doc.editor?.indent ?? .spaces(4)).statusTitle
        if indentButton.title != indent {
            let menu = NSMenu()
            IndentMenu.items().forEach(menu.addItem)
            setPullDownTitle(indentButton, indent, menu: menu)
        }
        // The kind for new lines; a star: the text also has breaks of another kind.
        let lines = doc.editor?.lineIndex
        let le = doc.lineEnding.displayName + (lines?.hasBreaks(otherThan: doc.lineEnding) == true ? "*" : "")
        if lineEndingButton.title != le { setPullDownTitle(lineEndingButton, le, menu: lineEndingMenu()) }
        lineEndingButton.toolTip = Self.lineEndingTip(doc.lineEnding, lines)
    }

    /// How new lines are made and what the text has.
    private static func lineEndingTip(_ ending: LineEnding, _ lines: LineIndex?) -> String {
        let new = L("Переводы строк. Новые строки: \(ending.displayName).", "Line endings. New lines: \(ending.displayName).")
        guard let lines else { return new }
        let kinds = LineEnding.allCases.filter { lines.count(of: $0) > 0 }.map { "\($0.displayName) — \(lines.count(of: $0))" }
        guard !kinds.isEmpty else { return new + " " + L("В тексте переводов строк нет.", "The text has no line breaks.") }
        let list = kinds.joined(separator: ", ")
        return new + " " + L("В тексте: \(list).", "In the text: \(list).")
    }

    private func setPullDownTitle(_ b: NSPopUpButton, _ title: String, menu: NSMenu) {
        let head = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        menu.insertItem(head, at: 0)
        b.menu = menu
        b.setTitle(title)
    }

    private func encodingMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(sectionHeader(L("Перечитать в кодировке", "Reopen with Encoding")))
        for (i, e) in TextEncoding.allCases.enumerated() {
            m.addItem(withTitle: e.displayName, action: #selector(ZNotesActions.reinterpretEncoding(_:)), keyEquivalent: "").tag = i
        }
        m.addItem(.separator())
        m.addItem(sectionHeader(L("Сохранять в кодировке", "Save with Encoding")))
        for (i, e) in TextEncoding.allCases.enumerated() {
            m.addItem(withTitle: e.displayName, action: #selector(ZNotesActions.convertEncoding(_:)), keyEquivalent: "").tag = i
        }
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: L("Метка BOM", "Byte Order Mark"), action: #selector(ZNotesActions.toggleBOM(_:)), keyEquivalent: ""))
        return m
    }

    private func lineEndingMenu() -> NSMenu {
        let m = NSMenu()
        for (i, e) in LineEnding.allCases.enumerated() {
            m.addItem(withTitle: e.displayName, action: #selector(ZNotesActions.setLineEnding(_:)), keyEquivalent: "").tag = i
        }
        m.addItem(.separator())
        for (i, e) in LineEnding.allCases.enumerated() {
            m.addItem(withTitle: MenuBuilder.convertLineEndingsTitle(e), action: #selector(ZNotesActions.convertLineEndings(_:)), keyEquivalent: "").tag = i
        }
        return m
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }
}

/// Window that routes key equivalents to the in-window menu first and handles ⌃Tab / F10 / ⌃`.
/// Which key goes where is decided by `KeyRoute`, the same way for `sendEvent` and `performKeyEquivalent`.
final class MainWindow: NSWindow {
    weak var menuBar: InWindowMenuBar?

    private func route(for event: NSEvent) -> (KeyRoute.Route, KeyModifiers) {
        let f = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var m: KeyModifiers = []
        if f.contains(.shift) { m.insert(.shift) }
        if f.contains(.control) { m.insert(.control) }
        if f.contains(.option) { m.insert(.option) }
        if f.contains(.command) { m.insert(.command) }
        if f.contains(.function) || f.contains(.numericPad) { m.insert(.function) }
        let inTerminal = firstResponder is ConsoleFocusMarker
        return (KeyRoute.route(keyCode: event.keyCode, modifiers: m, focusInTerminal: inTerminal), m)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let (r, mods) = route(for: event)
        if r != .passThrough, perform(r) { return true }
        if KeyRoute.menuMayHandleEquivalent(keyCode: event.keyCode, modifiers: mods, focusInTerminal: firstResponder is ConsoleFocusMarker),
           let menuBar, menuBar.handleKeyEquivalent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            let (r, _) = route(for: event)
            if r != .passThrough, perform(r) { return }
        }
        super.sendEvent(event)
    }

    private func perform(_ route: KeyRoute.Route) -> Bool {
        switch route {
        case .togglePanel: return NSApp.sendAction(#selector(ZNotesActions.toggleConsole(_:)), to: nil, from: self)
        case .newConsoleTab: return NSApp.sendAction(#selector(ZNotesActions.newConsoleTab(_:)), to: nil, from: self)
        case .closeConsoleTab: return NSApp.sendAction(#selector(ZNotesActions.closeConsoleTab(_:)), to: nil, from: self)
        case .nextDocumentTab: return NSApp.sendAction(#selector(ZNotesActions.selectNextTab(_:)), to: nil, from: self)
        case .previousDocumentTab: return NSApp.sendAction(#selector(ZNotesActions.selectPreviousTab(_:)), to: nil, from: self)
        case .openMenu(let i): menuBar?.open(menuAt: i); return true
        case .passThrough: return false
        }
    }
}
