import AppKit
import ZNotesCore

/// For tests: every text znotes shows in its windows and menus, to find the ones that are not translated.
enum UITexts {
    private static var mojibake: MojibakeSession?

    /// What `openEverything` leaves to be computed in the background is on the screen.
    static func isEverythingShown(_ wc: MainWindowController) -> Bool {
        MainActor.assumeIsolated { mojibake?.isSettled != false } && RegexWindowController.current?.isUpToDate == true && (wc.folderTree?.outline.numberOfRows ?? 0) > 0
    }

    static func openEverything(_ app: AppController, _ wc: MainWindowController) {
        wc.showReplaceBar(nil)
        wc.noticeBar.missing = ["a", "b"].map { MissingFile(id: UUID(), name: "\($0).txt", path: "/\($0)", textIsInTab: true) }
        wc.noticeBar.settingsAreUnreadable = true
        if !wc.treeSplit.isPanelShown { wc.toggleTree(nil) }
        TransferPanel.sample.show(over: wc.window)
        app.showSettings(nil)
        wc.showDateCalculator(nil)
        let regex = RegexWindowController.show(from: wc)
        regex.apply({ var s = regex.state; s.pattern = "(a"; return s }())
        app.plugins?.showManager()
        MainActor.assumeIsolated {
            if let doc = wc.activeDocument, let tv = doc.editor?.textView, let window = wc.window,
               let session = MojibakeSession(document: doc, view: tv) {
                mojibake = session
                MojibakePanel.present(session, in: window)
            }
        }
    }

    static func of(_ window: NSWindow) -> [[String: String]] { collect([window], mainMenu: nil) }

    /// Texts with the place each was found in; menu items also with their shortcut, names of fonts with `font`.
    static func all() -> [[String: String]] { collect(NSApp.windows, mainMenu: NSApp.mainMenu) }

    /// Texts that do not fit where they are shown: cut off, outside the window or over another one. Every window is looked
    /// at in its usual size and, when it can be resized, in the smallest one.
    static func clipped() -> [[String: String]] {
        var out: [[String: String]] = []
        for window in NSApp.windows where window.isVisible {
            guard let content = window.contentView else { continue }
            let name = String(describing: type(of: window)) + " " + window.title
            func look(_ size: String) {
                content.layoutSubtreeIfNeeded()
                out += clipped(in: content).map { ["text": $0.text, "why": $0.why, "place": "\(name), \(size) › \($0.place)"] }
            }
            if let settings = window.windowController as? SettingsWindowController {
                eachSection(of: settings) { look($0) }
                continue
            }
            look("usual size")
            guard window.styleMask.contains(.resizable) else { continue }
            let frame = window.frame
            window.setFrame(NSRect(origin: frame.origin, size: window.minSize), display: true)
            // The replace bar needs more room than a panel or two messages leave it in the smallest window: one at a time.
            if let wc = window.windowController as? MainWindowController, wc.treeSplit.isPanelShown, !wc.findBar.isHidden {
                wc.findBar.close(nil)
                look("smallest size with the tree")
                wc.collapseTree()
                wc.showReplaceBar(nil)
                let files = wc.noticeBar.missing
                wc.noticeBar.missing = []
                look("smallest size with the message about settings.json")
                wc.noticeBar.settingsAreUnreadable = false
                wc.noticeBar.missing = files
            }
            look("smallest size")
            window.setFrame(frame, display: true)
        }
        return out
    }

    /// Every section of the settings window in turn, with all its messages.
    static func eachSection(of settings: SettingsWindowController, _ body: (String) -> Void) {
        let current = settings.section
        for section in settings.sections {
            settings.show(section.id)
            settings.unreadableWarning.isHidden = false
            settings.pane(section.id).rows.forEach { $0.showEveryText() }
            settings.window?.contentView?.layoutSubtreeIfNeeded()
            body("section \(section.id.rawValue)")
            settings.pane(section.id).sync(finished: true)
        }
        settings.show(current)
        settings.sync()
    }

    private static func clipped(in content: NSView) -> [(text: String, why: String, place: String)] {
        var out: [(text: String, why: String, place: String)] = []
        var shown: [(text: String, pane: SettingsPane?, frame: NSRect)] = []

        /// The size the text needs and whether it is shown in full in another way when it does not get it.
        func needs(_ view: NSView) -> (text: String, size: NSSize, hasWayOut: Bool)? {
            switch view {
            // The hint counts also while the field has a text: it is there again when the text is deleted.
            case let v as NSTextField where v.isEditable:
                guard let hint = v.placeholderString, !hint.isEmpty, let cell = v.cell?.copy() as? NSTextFieldCell else { return nil }
                cell.stringValue = hint
                let width = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: 100_000, height: 100_000)).width
                return (hint, NSSize(width: width, height: 0), v.toolTip?.contains(hint) == true)
            case let v as NSTextField where !v.stringValue.trimmingCharacters(in: .whitespaces).isEmpty:
                let wraps = v.cell?.wraps == true && v.maximumNumberOfLines != 1
                let room = NSRect(x: 0, y: 0, width: wraps ? v.bounds.width : 100_000, height: 100_000)
                let truncates = [.byTruncatingTail, .byTruncatingMiddle, .byTruncatingHead].contains(v.lineBreakMode)
                return (v.stringValue, v.cell?.cellSize(forBounds: room) ?? .zero,
                        truncates && (v.allowsExpansionToolTips || (v.toolTip ?? v.superview?.toolTip)?.contains(v.stringValue) == true))
            case let v as NSPopUpButton:
                guard !v.title.isEmpty else { return nil }
                let arrow: CGFloat = v.isBordered ? 26 : 4 // without a border there is no arrow either
                let width = (v.title as NSString).size(withAttributes: [.font: v.font as Any]).width + arrow
                return (v.title, NSSize(width: width, height: 0), v.toolTip?.contains(v.title) == true)
            case let v as NSButton where !v.title.isEmpty && v.imagePosition != .imageOnly:
                // A title that goes on in the next line needs height, not width.
                if let cell = v.cell, cell.wraps, cell.lineBreakMode == .byWordWrapping {
                    return (v.title, cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: v.bounds.width, height: 100_000)), false)
                }
                return (v.title, NSSize(width: v.cell?.cellSize.width ?? 0, height: 0), false) // the height includes the bezel
            case let v as NSSegmentedControl:
                return ((0..<v.segmentCount).compactMap(v.label).joined(separator: " | "), NSSize(width: v.cell?.cellSize.width ?? 0, height: 0), false)
            default: return nil
            }
        }
        func walk(_ view: NSView, _ place: String) {
            guard !view.isHidden, view.alphaValue > 0 else { return }
            let here = "\(place)\(type(of: view))"
            if let (text, size, hasWayOut) = needs(view) {
                // Without the empty margins that some controls have in their frames.
                let have = view.bounds.size, frame = (view.superview ?? view).convert(view.alignmentRect(forFrame: view.frame), to: content)
                if !hasWayOut, size.width > have.width + 1 || size.height > have.height + 1 {
                    out.append((text, "needs \(Int(size.width.rounded(.up)))×\(Int(size.height.rounded(.up))), has \(Int(have.width))×\(Int(have.height))", here))
                }
                // A section of the settings is scrolled only up and down: its texts have to fit into the width.
                let pane = view.enclosingScrollView.flatMap { $0.documentView as? SettingsPane }
                if view.enclosingScrollView == nil || pane != nil {
                    let room = pane.map { $0.convert($0.bounds, to: content) } ?? content.bounds
                    if !room.insetBy(dx: -1, dy: -1).contains(frame) { out.append((text, "outside the window", here)) }
                    // What is scrolled away does not cover the texts around the section.
                    if let other = shown.first(where: { $0.pane === pane && $0.frame.insetBy(dx: 1, dy: 1).intersects(frame.insetBy(dx: 1, dy: 1)) }) {
                        out.append((text, "over “\(other.text)”", here))
                    }
                    shown.append((text, pane, frame))
                }
                return
            }
            view.subviews.forEach { walk($0, here + " › ") }
        }
        walk(content, "")
        return out
    }

    private static func collect(_ windows: [NSWindow], mainMenu: NSMenu?) -> [[String: String]] {
        var out: [[String: String]] = []
        var seenMenus = Set<ObjectIdentifier>()

        lazy var fontNames = Set(FontCatalog.installed(monospacedOnly: false).map(\.title))
        func add(_ text: String?, _ place: String) {
            if let text, !text.isEmpty { out.append(["text": text, "place": place]) }
        }
        lazy var terminalNames = Set(ExternalTerminals.all.map(\.name))
        /// A list of fonts or of apps: the names are not translated, the other items are.
        func mark(_ names: Set<String>, from start: Int) {
            for i in start..<out.count where names.contains(out[i]["text"]!) { out[i]["name"] = "1" }
        }
        func walk(_ menu: NSMenu, _ place: String) {
            guard seenMenus.insert(ObjectIdentifier(menu)).inserted else { return }
            menu.delegate?.menuNeedsUpdate?(menu)
            add(menu.title, place + " title")
            for item in menu.items {
                add(item.title, "\(place) › \(item.action.map(NSStringFromSelector) ?? "")")
                if !item.keyEquivalent.isEmpty, !out.isEmpty {
                    out[out.count - 1]["key"] = "\(item.keyEquivalentModifierMask.rawValue) \(item.keyEquivalent) \(item.action.map(NSStringFromSelector) ?? "")"
                }
                add(item.toolTip, place + " tooltip")
                if let sub = item.submenu { walk(sub, "\(place) › \(item.title)") }
            }
        }
        func walk(_ view: NSView, _ place: String) {
            let here = "\(place) › \(type(of: view))"
            // Names of files are not texts of znotes.
            if let entry = view as? TreeEntryView { return entry.stateWords.forEach { add($0, here) } }
            add(view.toolTip, here + " tooltip")
            add(view.accessibilityLabel(), here + " accessibility label")
            add(view.accessibilityHelp(), here + " accessibility help")
            let start = out.count
            defer {
                if view is NSPopUpButton, let id = view.identifier?.rawValue {
                    if ["textFontName", "fontName", "terminal.fontName"].contains(id) { mark(fontNames, from: start) }
                    if id == "terminal.externalTerminal" { mark(terminalNames, from: start) }
                }
            }
            if let menu = view.menu, !(view is NSText) { walk(menu, here) } // the menu of a text view belongs to macOS
            switch view {
            case let v as NSPopUpButton: add(v.title, here)
            case let v as NSButton where v.imagePosition != .imageOnly: add(v.title, here); add(v.alternateTitle, here)
            case let v as NSTextField: add(v.stringValue, here); add(v.placeholderString, here + " placeholder")
            case let v as NSTextView: add(v.string, here)
            case let v as NSSegmentedControl: for i in 0..<v.segmentCount { add(v.label(forSegment: i), here); add(v.toolTip(forSegment: i), here) }
            case let v as NSTableView where v.headerView != nil: for c in v.tableColumns { add(c.title, here); add(c.headerToolTip, here) }
            case let v as NSBox: add(v.titlePosition == .noTitle ? nil : v.title, here)
            default: break
            }
            view.subviews.forEach { walk($0, here) }
        }

        if let main = mainMenu { walk(main, "main menu") }
        for window in windows {
            let place = String(describing: type(of: window))
            add(window.title, place + " title")
            (window as? MainWindow)?.menuBar?.menus.forEach { walk($0, place + " menu") }
            guard let content = window.contentView else { continue }
            if let settings = window.windowController as? SettingsWindowController {
                eachSection(of: settings) { _ in walk(content, place) }
                continue
            }
            content.layoutSubtreeIfNeeded()
            walk(content, place)
        }
        return out
    }
}
