import AppKit
import ZNotesCore

/// For tests: every text znotes shows in its windows and menus, to find the ones that are not translated.
enum UITexts {
    static func openEverything(_ app: AppController, _ wc: MainWindowController) {
        wc.showReplaceBar(nil)
        app.showSettings(nil)
        wc.showDateCalculator(nil)
        let regex = RegexWindowController.show(from: wc)
        regex.apply({ var s = regex.state; s.pattern = "(a"; return s }())
        app.plugins?.showManager()
        MainActor.assumeIsolated {
            if let doc = wc.activeDocument, let tv = doc.editor?.textView, let window = wc.window,
               let session = MojibakeSession(document: doc, view: tv) { MojibakePanel.present(session, in: window) }
        }
    }

    static func of(_ window: NSWindow) -> [[String: String]] { collect([window], mainMenu: nil) }

    /// Texts with the place each was found in.
    static func all() -> [[String: String]] { collect(NSApp.windows, mainMenu: NSApp.mainMenu) }

    private static func collect(_ windows: [NSWindow], mainMenu: NSMenu?) -> [[String: String]] {
        var out: [[String: String]] = []
        var seenMenus = Set<ObjectIdentifier>()

        func add(_ text: String?, _ place: String) {
            if let text, !text.isEmpty { out.append(["text": text, "place": place]) }
        }
        func walk(_ menu: NSMenu, _ place: String) {
            guard seenMenus.insert(ObjectIdentifier(menu)).inserted else { return }
            menu.delegate?.menuNeedsUpdate?(menu)
            add(menu.title, place + " title")
            for item in menu.items {
                add(item.title, "\(place) › \(item.action.map(NSStringFromSelector) ?? "")")
                add(item.toolTip, place + " tooltip")
                if let sub = item.submenu { walk(sub, "\(place) › \(item.title)") }
            }
        }
        func walk(_ view: NSView, _ place: String) {
            let here = "\(place) › \(type(of: view))"
            add(view.toolTip, here + " tooltip")
            add(view.accessibilityLabel(), here + " accessibility label")
            add(view.accessibilityHelp(), here + " accessibility help")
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
            if let content = window.contentView { content.layoutSubtreeIfNeeded(); walk(content, place) }
        }
        return out
    }
}
