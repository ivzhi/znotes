import AppKit
import ZNotesCore

/// Tab strip of the console: tab titles with ×, "+" and a collapse button.
final class ConsoleStrip: NSView, NSViewToolTipOwner {
    static let height: CGFloat = 24
    var titles: [String] = [] { didSet { needsLayout = true; needsDisplay = true } }
    var selected = 0 { didSet { needsDisplay = true } }
    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onNew: (() -> Void)?
    var onCollapse: (() -> Void)?

    private let tabWidth: CGFloat = 130
    override var isFlipped: Bool { true }

    private func tabRect(_ i: Int) -> NSRect { NSRect(x: 6 + CGFloat(i) * tabWidth, y: 2, width: tabWidth - 2, height: Self.height - 4) }
    private var plusRect: NSRect { NSRect(x: 6 + CGFloat(titles.count) * tabWidth, y: 2, width: 24, height: Self.height - 4) }
    private var collapseRect: NSRect { NSRect(x: bounds.width - 28, y: 2, width: 24, height: Self.height - 4) }
    private func closeRect(_ i: Int) -> NSRect { let r = tabRect(i); return NSRect(x: r.maxX - 18, y: r.minY, width: 18, height: r.height) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        for (i, t) in titles.enumerated() {
            let r = tabRect(i)
            if i == selected {
                NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
                NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            }
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor,
                                                        .paragraphStyle: para]
            (t as NSString).draw(in: NSRect(x: r.minX + 8, y: r.minY + 3, width: r.width - 28, height: 14), withAttributes: attrs)
            ("×" as NSString).draw(in: closeRect(i).insetBy(dx: 4, dy: 1), withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor])
        }
        let sym: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.secondaryLabelColor]
        ("+" as NSString).draw(in: plusRect.insetBy(dx: 7, dy: 0), withAttributes: sym)
        ("▾" as NSString).draw(in: collapseRect.insetBy(dx: 6, dy: 1), withAttributes: sym)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if collapseRect.contains(p) { onCollapse?(); return }
        if plusRect.contains(p) { onNew?(); return }
        for i in titles.indices where tabRect(i).contains(p) {
            if closeRect(i).contains(p) { onClose?(i) } else { onSelect?(i) }
            return
        }
    }

    override func resetCursorRects() {}

    // MARK: Tooltips

    /// The strip draws its buttons itself, so it also tells AppKit where they are.
    private enum Spot: Equatable { case tab(Int), close(Int), new, collapse }
    private var tips: [(tag: NSView.ToolTipTag, spot: Spot, rect: NSRect)] = []

    override func layout() {
        super.layout()
        var spots: [(Spot, NSRect)] = titles.indices.flatMap { i -> [(Spot, NSRect)] in
            let tab = tabRect(i), close = closeRect(i)
            return [(.tab(i), NSRect(x: tab.minX, y: tab.minY, width: close.minX - tab.minX, height: tab.height)), (.close(i), close)]
        }
        spots.append((.new, plusRect))
        // Many tabs reach under the collapse button, and a click there collapses.
        spots.removeAll { $0.1.intersects(collapseRect) }
        spots.append((.collapse, collapseRect))
        // Registering again hides a tooltip on screen, and the titles change often.
        guard !spots.elementsEqual(tips, by: { $0.0 == $1.spot && $0.1 == $1.rect }) else { return }
        tips.forEach { removeToolTip($0.tag) }
        tips = spots.map { (addToolTip($0.1, owner: self, userData: nil), $0.0, $0.1) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        tips.first { $0.tag == tag }.flatMap { text(for: $0.spot) } ?? ""
    }

    /// The tooltip registered at this point (tests).
    func toolTip(at point: NSPoint) -> String? {
        tips.first { $0.rect.contains(point) }.map { view(self, stringForToolTip: $0.tag, point: point, userData: nil) }
    }

    private func text(for spot: Spot) -> String? {
        switch spot {
        case .tab(let i): return titles.indices.contains(i) ? titles[i] : nil
        case .close(let i):
            // ⌘W closes the active tab only.
            return i == selected ? L("Закрыть вкладку терминала (⌘W)", "Close terminal tab (⌘W)") : L("Закрыть вкладку терминала", "Close terminal tab")
        case .new: return L("Новая вкладка терминала (⌃⇧`)", "New terminal tab (⌃⇧`)")
        case .collapse: return L("Скрыть терминал (⌃`)", "Hide the terminal (⌃`)")
        }
    }
}

/// Bottom panel of one window: a strip of console tabs over the active terminal.
final class ConsolePanelController: NSObject, ConsolePanel {
    let root = ConsoleRootView()
    private let strip = ConsoleStrip()
    private var sessions: [ConsoleSession] = []
    private(set) var activeIndex = 0
    private var context: ConsoleContext
    private var restored: ConsoleState?
    private var started = false
    private var pollTimer: Timer?

    var onChange: (() -> Void)?
    var onLastTabClosed: (() -> Void)?
    var onCollapseRequested: (() -> Void)?
    var onSelectionChange: (() -> Void)?
    var onFilesRejected: (() -> Void)?
    var onOpenLink: ((TerminalLink?) -> Void)?
    var view: AnyObject { root }

    init(context: ConsoleContext) {
        self.context = context
        restored = context.restored
        super.init()
        root.strip = strip
        root.addSubview(strip)
        strip.onSelect = { [weak self] in self?.selectTab($0) }
        strip.onClose = { [weak self] in self?.close(at: $0) }
        strip.onNew = { [weak self] in self?.newTab(cwd: nil) }
        strip.onCollapse = { [weak self] in self?.onCollapseRequested?() }
    }

    deinit { pollTimer?.invalidate() }

    // MARK: State

    var state: ConsoleState {
        if !started, let restored { return restored }
        return ConsoleState(tabs: sessions.map { ConsoleTabState(cwd: $0.cwd) }, activeIndex: activeIndex)
    }

    var tabInfos: [ConsoleTabInfo] {
        if !started, let r = restored {
            return r.tabs.map { ConsoleTabInfo(cwd: $0.cwd, shellPid: 0, foregroundPid: 0, foregroundName: nil, title: "", alive: false, busy: false, shellStartedAt: nil) }
        }
        return sessions.map { s in
            ConsoleTabInfo(cwd: s.cwd, shellPid: s.shellPid, foregroundPid: s.foregroundPid,
                           foregroundName: s.foregroundPid > 0 ? ProcessProbe.name(s.foregroundPid) : nil,
                           title: s.displayTitle, alive: s.isAlive, busy: s.isBusy, shellStartedAt: s.startedAt)
        }
    }

    var activeText: String {
        guard sessions.indices.contains(activeIndex) else { return "" }
        let t = sessions[activeIndex].text
        return t.count > 200_000 ? String(t.suffix(200_000)) : t
    }

    func activeTail(rows: Int) -> String {
        guard sessions.indices.contains(activeIndex) else { return "" }
        return sessions[activeIndex].text(lastRows: rows)
    }

    // MARK: Tabs

    func startIfNeeded() {
        guard !started else { return }
        started = true
        let tabs = restored?.tabs.isEmpty == false ? restored!.tabs : [ConsoleTabState(cwd: context.defaultCwd())]
        let active = restored.map { min(max(0, $0.activeIndex), tabs.count - 1) } ?? 0
        restored = nil
        for t in tabs { addSession(cwd: ConsoleState.resolveCwd(t.cwd)) }
        select(active, notify: false)
        startPolling()
        onChange?()
    }

    func newTab(cwd: String?) {
        if !started { startIfNeeded(); if cwd == nil { return } } // first tab already created in the default folder
        addSession(cwd: ConsoleState.resolveCwd(cwd ?? context.defaultCwd()))
        select(sessions.count - 1, notify: false)
        startPolling()
        root.window?.makeFirstResponder(sessions[activeIndex].view)
        onChange?()
    }

    private func addSession(cwd: String) {
        let s = ConsoleSession(cwd: cwd, settings: context.settings, colors: context.colors, font: font())
        s.onExit = { [weak self] s in self?.sessionEnded(s) }
        s.onMetaChange = { [weak self] _ in self?.refreshStrip(); self?.onChange?() }
        s.view.onSelectionChange = { [weak self] in self?.onSelectionChange?() }
        s.view.onFilesRejected = { [weak self] in self?.onFilesRejected?() }
        s.view.onOpenLink = { [weak self] in self?.onOpenLink?($0) }
        s.view.activatesAppOnDrop = context.activatesAppOnDrop
        sessions.append(s)
        s.start(settings: context.settings, localeIdentifier: context.localeIdentifier, appVersion: context.appVersion)
    }

    private func font() -> NSFont {
        let size = CGFloat(context.settings.fontSize ?? context.editorFontSize)
        let name = context.settings.fontName ?? context.editorFontName
        return name.flatMap { NSFont(name: $0, size: size) } ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func selectTab(_ index: Int) { select(index, notify: true) }

    private func select(_ index: Int, notify: Bool) {
        guard sessions.indices.contains(index) else { return }
        activeIndex = index
        for (i, s) in sessions.enumerated() {
            if i == index {
                if s.view.superview !== root { root.addSubview(s.view) }
                s.view.isHidden = false
            } else {
                s.view.removeFromSuperview()
            }
        }
        root.needsLayout = true
        refreshStrip()
        if notify {
            root.window?.makeFirstResponder(sessions[index].view)
            onChange?()
        }
    }

    func closeActiveTab() { close(at: activeIndex) }

    private func close(at index: Int) {
        guard sessions.indices.contains(index) else { return }
        let s = sessions[index]
        removeSession(s)
        s.close()
    }

    private func sessionEnded(_ s: ConsoleSession) { removeSession(s) }

    private func removeSession(_ s: ConsoleSession) {
        guard let i = sessions.firstIndex(where: { $0 === s }) else { return }
        s.view.removeFromSuperview()
        sessions.remove(at: i)
        if sessions.isEmpty {
            pollTimer?.invalidate()
            pollTimer = nil
            started = false
            restored = nil
            refreshStrip()
            onChange?()
            onLastTabClosed?()
            return
        }
        let newActive = i < activeIndex ? activeIndex - 1 : min(activeIndex, sessions.count - 1)
        select(newActive, notify: false)
        if root.window?.firstResponder === root.window || root.window?.firstResponder == nil {
            root.window?.makeFirstResponder(sessions[activeIndex].view)
        }
        onChange?()
    }

    private func refreshStrip() {
        strip.titles = sessions.map { $0.displayTitle }
        strip.selected = activeIndex
    }

    // MARK: Cwd polling

    private func startPolling() {
        guard pollTimer == nil else { return }
        // The shell's folder changes without any notification; sample it every 2 s while tabs exist.
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.pollCwd() }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    func pollCwd() {
        var changed = false
        for s in sessions where s.refreshCwd() { changed = true }
        if changed { onChange?() }
    }

    // MARK: Misc

    func focus() {
        startIfNeeded()
        guard sessions.indices.contains(activeIndex) else { return }
        root.window?.makeFirstResponder(sessions[activeIndex].view)
    }

    func applySettings(_ new: ConsoleContext) {
        context = new
        let font = font()
        for s in sessions {
            // Setting even the same font drops the selection.
            if s.view.font != font { s.view.font = font }
            s.view.optionAsMetaKey = new.settings.optionAsMeta
            s.view.colors = new.colors
            s.view.allowClipboardWrite = new.settings.allowClipboardWrite
        }
    }

    func send(text: String) {
        guard sessions.indices.contains(activeIndex) else { return }
        sessions[activeIndex].send(text: text)
    }

    func terminateAll() {
        pollTimer?.invalidate()
        pollTimer = nil
        let own = sessions
        sessions.removeAll()
        started = false
        ConsoleRegistry.terminate(own)
    }
}

/// Lays out the strip on top and the active terminal below it.
final class ConsoleRootView: NSView {
    weak var strip: ConsoleStrip?
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let h = ConsoleStrip.height
        strip?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: h)
        for v in subviews where v !== strip && !v.isHidden {
            v.frame = NSRect(x: 0, y: h, width: bounds.width, height: max(0, bounds.height - h))
        }
    }
}
