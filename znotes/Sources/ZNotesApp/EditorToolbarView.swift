import AppKit
import ZNotesCore

/// One command of the button bar. Every command is also a menu command: the bar asks the same receiver the menu would.
struct ToolbarCommand: Equatable {
    let id: String
    let action: Selector
    let symbol: String
    let title: String
    /// Group index; groups are separated by a divider and move into the overflow menu as a whole.
    let group: Int
    /// A toggle shows whether it is on.
    let isToggle: Bool
    /// Where the command acts, shown in the tooltip when it is not obvious.
    let scope: String?

    static let all: [ToolbarCommand] = [
        ToolbarCommand(id: "tree", action: Selector(("toggleTree:")), symbol: "sidebar.left",
                       title: L("Дерево папок", "Folder Tree"), group: 0, isToggle: true, scope: nil),
        ToolbarCommand(id: "monospaced", action: Selector(("toggleMonospacedFont:")),
                       symbol: "chevron.left.forwardslash.chevron.right",
                       title: L("Моноширинный шрифт", "Monospaced Font"), group: 0, isToggle: true,
                       scope: L("в этой вкладке", "this tab", note: "where a button applies, shown in its tooltip")),
        ToolbarCommand(id: "wrap", action: Selector(("toggleWrapLines:")), symbol: "arrow.turn.down.left",
                       title: L("Перенос строк", "Wrap Lines"), group: 0, isToggle: true,
                       scope: L("во всех вкладках", "all tabs", note: "where a button applies, shown in its tooltip")),
        ToolbarCommand(id: "invisibles", action: Selector(("toggleInvisibles:")), symbol: "paragraphsign",
                       title: L("Непечатные символы", "Show Invisibles"), group: 0, isToggle: true,
                       scope: L("во всех вкладках", "all tabs", note: "where a button applies, shown in its tooltip")),
        ToolbarCommand(id: "undo", action: Selector(("undo:")), symbol: "arrow.uturn.backward",
                       title: L("Отменить", "Undo"), group: 1, isToggle: false, scope: nil),
        ToolbarCommand(id: "redo", action: Selector(("redo:")), symbol: "arrow.uturn.forward",
                       title: L("Повторить", "Redo"), group: 1, isToggle: false, scope: nil),
        ToolbarCommand(id: "copy", action: Selector(("copy:")), symbol: "doc.on.doc",
                       title: L("Копировать", "Copy"), group: 2, isToggle: false, scope: nil),
        ToolbarCommand(id: "cut", action: Selector(("cut:")), symbol: "scissors",
                       title: L("Вырезать", "Cut"), group: 2, isToggle: false, scope: nil),
        ToolbarCommand(id: "paste", action: Selector(("paste:")), symbol: "doc.on.clipboard",
                       title: L("Вставить", "Paste"), group: 2, isToggle: false, scope: nil),
        ToolbarCommand(id: "zoomIn", action: Selector(("zoomIn:")), symbol: "textformat.size.larger",
                       title: L("Крупнее", "Zoom In"), group: 3, isToggle: false, scope: L("во всех вкладках", "all tabs", note: "where a button applies, shown in its tooltip")),
        ToolbarCommand(id: "zoomOut", action: Selector(("zoomOut:")), symbol: "textformat.size.smaller",
                       title: L("Мельче", "Zoom Out"), group: 3, isToggle: false, scope: L("во всех вкладках", "all tabs", note: "where a button applies, shown in its tooltip")),
        ToolbarCommand(id: "checklist", action: Selector(("toggleChecklist:")), symbol: "checklist",
                       title: L("Чеклист", "Checklist"), group: 4, isToggle: false, scope: nil),
        ToolbarCommand(id: "bulleted", action: Selector(("toggleBulletedList:")), symbol: "list.bullet",
                       title: L("Маркированный список", "Bulleted List"), group: 4, isToggle: false, scope: nil),
        ToolbarCommand(id: "numbered", action: Selector(("toggleNumberedList:")), symbol: "list.number",
                       title: L("Нумерованный список", "Numbered List"), group: 4, isToggle: false, scope: nil),
        ToolbarCommand(id: "datecalc", action: Selector(("showDateCalculator:")), symbol: "calendar",
                       title: L("Калькулятор дат", "Date Calculator"), group: 5, isToggle: false, scope: nil),
        // The asterisk of `.*`, the best-known regular expression.
        ToolbarCommand(id: "regex", action: Selector(("showRegexEditor:")), symbol: "asterisk",
                       title: L("Редактор регулярных выражений", "Regular Expression Editor"), group: 5, isToggle: false,
                       scope: nil),
    ]
}

/// A button that never takes keyboard focus and shows "on" with a background and an outline, not only a tint.
final class ToolbarButton: NSButton {
    override var acceptsFirstResponder: Bool { false }
    /// How many times it was asked to draw itself again. Tests check that typing does not ask the buttons; when they are
    /// really drawn is up to the system.
    private(set) var redrawRequests = 0
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            if newValue { redrawRequests += 1 }
            super.needsDisplay = newValue
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if state == .on {
            let r = bounds.insetBy(dx: 1, dy: 2)
            let path = NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5)
            NSColor.controlAccentColor.withAlphaComponent(0.22).setFill()
            path.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.9).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        super.draw(dirtyRect)
    }
}

/// The button bar between the in-window menu and the tabs.
///
/// There is one source of truth, the menu: each button has a hidden `NSMenuItem` with the same action. The bar finds the
/// receiver in the responder chain of *its own* window (`NSApp.target(forAction:)` follows the key window instead) and asks
/// it to validate that item, so "enabled" and "pressed" always equal what the menu shows.
final class EditorToolbarView: NSView {
    static let height: CGFloat = 30
    private static let buttonWidth: CGFloat = 28
    private static let buttonGap: CGFloat = 2
    private static let groupGap: CGFloat = 12
    private static let margin: CGFloat = 8

    /// Clipboard asked for "is there text to paste". Tests pass a private one.
    var pasteboard: NSPasteboard = .general
    /// Receivers asked after the responder chain of the window, in this order (window controller, app controller).
    var fallbackTargets: [AnyObject] = []

    private final class Entry {
        let command: ToolbarCommand
        let button: ToolbarButton
        let item: NSMenuItem
        /// What the button shows; nil before the first refresh.
        var shown: (enabled: Bool, on: Bool)?

        init(command: ToolbarCommand, button: ToolbarButton, item: NSMenuItem) {
            (self.command, self.button, self.item) = (command, button, item)
        }
    }

    private var entries: [Entry] = []
    private let overflowButton = ToolbarButton()
    private var refreshScheduled = false
    private var observers: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    private(set) var hiddenCommandIDs: [String] = []

    /// `menus` are the window's menus: the shortcut shown in a tooltip is taken from the menu item of the same action.
    init(menus: [NSMenu]) {
        super.init(frame: .zero)
        for command in ToolbarCommand.all {
            let menuItem = Self.menuItem(for: command.action, in: menus)
            let item = NSMenuItem(title: menuItem?.title ?? command.title, action: command.action,
                                  keyEquivalent: menuItem?.keyEquivalent ?? "")
            item.keyEquivalentModifierMask = menuItem?.keyEquivalentModifierMask ?? []
            item.tag = menuItem?.tag ?? 0

            let b = ToolbarButton()
            b.isBordered = false
            b.imagePosition = .imageOnly
            b.setButtonType(.momentaryChange)
            b.refusesFirstResponder = true
            if let img = NSImage(systemSymbolName: command.symbol, accessibilityDescription: command.title) {
                b.image = img
            } else {
                b.title = String(command.title.prefix(1))
                b.imagePosition = .noImage
            }
            b.target = self
            b.action = #selector(buttonClicked(_:))
            b.identifier = NSUserInterfaceItemIdentifier(command.id)
            var tip = command.title
            if let scope = command.scope { tip += " (\(scope))" }
            if !item.keyEquivalent.isEmpty { tip += "  " + MenuBuilder.shortcutString(item) }
            b.toolTip = tip
            b.setAccessibilityLabel(command.title)
            b.setAccessibilityRole(command.isToggle ? .checkBox : .button)
            addSubview(b)
            entries.append(Entry(command: command, button: b, item: item))
        }
        overflowButton.isBordered = false
        overflowButton.imagePosition = .imageOnly
        overflowButton.setButtonType(.momentaryChange)
        overflowButton.refusesFirstResponder = true
        overflowButton.image = NSImage(systemSymbolName: "chevron.right.2", accessibilityDescription: L("Ещё", "More"))
        overflowButton.target = self
        overflowButton.action = #selector(overflowClicked(_:))
        overflowButton.toolTip = L("Остальные кнопки", "More buttons")
        overflowButton.setAccessibilityLabel(L("Остальные кнопки", "More buttons"))
        overflowButton.isHidden = true
        addSubview(overflowButton)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel(L("Панель кнопок", "Button bar"))

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) {
            [weak self] _ in self?.setNeedsRefresh() // the clipboard may have changed while another app was active
        })
        observers.append(center.addObserver(forName: NSMenu.didSendActionNotification, object: nil, queue: .main) {
            [weak self] _ in self?.setNeedsRefresh()
        })
        // Cut and Copy in the folder tree are about its selected files.
        observers.append(center.addObserver(forName: NSOutlineView.selectionDidChangeNotification, object: nil, queue: .main) { [weak self] n in
            if let self, let tree = n.object as? TreeOutlineView, tree.window === self.window { self.setNeedsRefresh() }
        })
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains(.command) { self?.setNeedsRefresh() }
            return event
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        setNeedsRefresh()
    }

    private static func menuItem(for action: Selector, in menus: [NSMenu]) -> NSMenuItem? {
        for menu in menus {
            for item in menu.items {
                if item.action == action { return item }
                if let sub = item.submenu, let found = menuItem(for: action, in: [sub]) { return found }
            }
        }
        return nil
    }

    // MARK: Receiver and state

    /// The receiver of `action` for this bar's window: first responder → `nextResponder` up to the window and its
    /// controller → window delegate → `NSApp` → app delegate → the explicit fallbacks.
    func target(for action: Selector) -> AnyObject? {
        var chain: [AnyObject] = []
        var r: NSResponder? = window?.firstResponder
        while let x = r { chain.append(x); r = x.nextResponder }
        if let w = window {
            chain.append(w)
            if let d = w.delegate { chain.append(d) }
        }
        chain.append(NSApp)
        if let d = NSApp.delegate { chain.append(d) }
        chain.append(contentsOf: fallbackTargets)
        return chain.first { $0.responds(to: action) }
    }

    /// Undo manager of whoever has the focus: a field editor has its own, the terminal gets an empty one from the window.
    private func focusedUndoManager() -> UndoManager? {
        (window?.firstResponder as? NSTextView)?.undoManager ?? window?.undoManager
    }

    private func isEnabled(_ entry: Entry) -> Bool {
        let action = entry.command.action
        entry.item.state = .off
        switch entry.command.id {
        case "undo": return focusedUndoManager()?.canUndo ?? false
        case "redo": return focusedUndoManager()?.canRedo ?? false
        default: break
        }
        guard let t = target(for: action) else { return false }
        var ok = true
        if let v = t as? NSMenuItemValidation { ok = v.validateMenuItem(entry.item) }
        else if let v = t as? NSUserInterfaceValidations { ok = v.validateUserInterfaceItem(entry.item) }
        if entry.command.id == "paste", !(t is TreeOutlineView) { ok = ok && pasteboard.availableType(from: [.string]) != nil }
        return ok
    }

    /// Current (enabled, pressed) of a command, as the menu would show it.
    func state(of id: String) -> (enabled: Bool, on: Bool)? {
        guard let e = entries.first(where: { $0.command.id == id }) else { return nil }
        let enabled = isEnabled(e)
        return (enabled, e.item.state == .on)
    }

    var commandIDs: [String] { entries.map(\.command.id) }
    func button(_ id: String) -> NSButton? { entries.first { $0.command.id == id }?.button }

    // MARK: Refresh

    /// Coalesces the many reasons to update (edit, selection, focus, tabs, settings, clipboard) into one pass per run-loop turn.
    func setNeedsRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refreshNow()
        }
    }

    /// Runs on every key, so only the buttons whose state changed are drawn again.
    func refreshNow() {
        for e in entries {
            let enabled = isEnabled(e)
            let on = e.item.state == .on
            if let shown = e.shown, shown == (enabled, on) { continue }
            e.shown = (enabled, on)
            e.button.isEnabled = enabled
            e.button.state = on ? .on : .off
            e.button.needsDisplay = true
            if e.command.isToggle {
                e.button.setAccessibilityValueDescription(on ? L("нажата", "pressed", note: "read by VoiceOver: state of a button") : L("отжата", "not pressed", note: "read by VoiceOver: state of a button"))
            }
            e.button.setAccessibilityEnabled(enabled)
        }
    }

    // MARK: Actions

    @objc private func buttonClicked(_ sender: NSButton) {
        guard let e = entries.first(where: { $0.button === sender }) else { return }
        perform(e.command.id)
    }

    /// Runs a command on the same receiver the menu would use. Also used by the overflow menu.
    func perform(_ id: String) {
        guard let e = entries.first(where: { $0.command.id == id }) else { return }
        switch id {
        case "undo": focusedUndoManager()?.undo()
        case "redo": focusedUndoManager()?.redo()
        default:
            if let t = target(for: e.command.action) { NSApp.sendAction(e.command.action, to: t, from: e.item) }
        }
        setNeedsRefresh()
    }

    @objc private func overflowClicked(_ sender: NSButton) {
        overflowMenu().popUp(positioning: nil, at: NSPoint(x: sender.frame.minX, y: sender.frame.maxY + 2), in: self)
    }

    /// The commands that did not fit, grouped like on the bar. Built when opened, so the state is current.
    func overflowMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var lastGroup: Int?
        for e in entries where hiddenCommandIDs.contains(e.command.id) {
            if let lastGroup, lastGroup != e.command.group { menu.addItem(.separator()) }
            lastGroup = e.command.group
            let item = NSMenuItem(title: e.command.title, action: #selector(overflowItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = e.command.id
            item.isEnabled = isEnabled(e)
            item.state = e.item.state
            menu.addItem(item)
        }
        return menu
    }

    @objc private func overflowItemChosen(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { perform(id) }
    }

    // MARK: Layout

    private var groups: [[Entry]] {
        Dictionary(grouping: entries, by: { $0.command.group }).sorted { $0.key < $1.key }.map(\.value)
    }

    private static func width(ofGroup n: Int) -> CGFloat {
        CGFloat(n) * buttonWidth + CGFloat(max(0, n - 1)) * buttonGap
    }

    override func layout() {
        super.layout()
        let all = groups
        let avail = bounds.width - 2 * Self.margin
        // The largest number of leading groups that fits; the rest moves into the overflow menu as whole groups.
        func needed(_ k: Int) -> CGFloat {
            var w: CGFloat = 0
            for (i, g) in all.prefix(k).enumerated() { w += (i > 0 ? Self.groupGap : 0) + Self.width(ofGroup: g.count) }
            if k < all.count { w += Self.groupGap + Self.buttonWidth }
            return w
        }
        var visibleGroups = all.count
        while visibleGroups > 0, needed(visibleGroups) > avail { visibleGroups -= 1 }
        var x = Self.margin
        let y = (bounds.height - 24) / 2
        hiddenCommandIDs = []
        for (i, g) in all.enumerated() {
            if i > 0, i < visibleGroups { x += Self.groupGap }
            for e in g {
                if i < visibleGroups {
                    e.button.isHidden = false
                    e.button.frame = NSRect(x: x, y: y, width: Self.buttonWidth, height: 24)
                    x += Self.buttonWidth + Self.buttonGap
                } else {
                    e.button.isHidden = true
                    hiddenCommandIDs.append(e.command.id)
                }
            }
            if i < visibleGroups { x -= Self.buttonGap }
        }
        overflowButton.isHidden = visibleGroups == all.count
        if !overflowButton.isHidden {
            overflowButton.frame = NSRect(x: x + Self.groupGap, y: y, width: Self.buttonWidth, height: 24)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        // Dividers between visible groups.
        var previousMaxX: CGFloat?
        for g in groups {
            guard let first = g.first, !first.button.isHidden, let last = g.last else { continue }
            if let p = previousMaxX {
                let mid = (p + first.button.frame.minX) / 2
                NSRect(x: mid, y: 6, width: 1, height: bounds.height - 12).fill()
            }
            previousMaxX = last.button.frame.maxX
        }
    }
}
