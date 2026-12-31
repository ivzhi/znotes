import AppKit
import ZNotesCore
import ZNotesPlugins

/// Hooks for end-to-end tests and measurements, enabled only by environment variables:
/// - `ZNOTES_TEST_SCRIPT=<json>`: run steps after launch (`new`, `open`, `type`, `wait`, `mark`, `snapshot`, `quit`; after a
///   step the next one starts when the app is quiet again, see `settle`;
///   `regex` opens the regex editor and sets its fields, `regex-type` (text; name: pattern,
///   replacement or none for the test text) types into it,
///   `regex-action` (name: selector) acts as its menu command, `regex-dump` writes its state).
/// Console steps: `console-toggle`, `console-new`, `console-select` (index), `console-send` (text; `\n` and `\e` expand),
///   `console-wait-for` (text, timeout), `console-wait-cwd` (path, timeout), `panel-size` (size), `dump` (path),
///   `console-wait-busy` (a foreground process runs), `console-wait-shell` (the active tab has started its shell: a restored console does it after the launch, and text sent before is lost), `terminal-shell` (path; as the Shell menu), `measure-main-latency-start` / `-stop`. A wait that times out writes the dump next to the script and exits with code 3.
/// Plugins: `attachPlugin` (name), `toolbarClick` (name: item id; index: of an option of a list), `toolbarMore` (the same in the menu of `»`), `reload` (text), `theme` (index), `pluginCommand` (name, text), `pluginUntil` (name, text, path, pattern, timeout: asks a plugin's test command until
///   the answer fits), `pluginState` (path).
/// Folder tree: `tree-toggle`, `tree-wait` (path: a row; name: its state `open`, `unsaved` or `closed`; text `gone`: no such row), `tree-expand` and `tree-collapse` (path),
///   `tree-select` (paths; confirm: drawn as in an active window), `tree-open` (path; as a double click), `tree-page` (path: folder; name: `folders` or `files`; index: from 0),
///   `tree-current` (its button), `tree-drag` (name: `editor`, `tabs`, `terminal` or `folder` with path: the selected rows are dropped there), `tree-size` (size),
///   `tree-cut`, `tree-copy` (paths), `tree-paste` (path: a row; goes on when everything is pasted),
///   `tree-rename` (path; text: the new name, typed into the row and confirmed with ↩; without it the field stays open),
///   `window-width` (size), `tree-sort` (name: `name`, `created`, `modified`, `size`), `tree-column` (name: the column to turn
///   on or off), `tree-favorite` (path). The state of the tree is in the dump.
/// Plugin panels: `panel-drag` (size: the divider dragged so that the panel is that wide), `select-tab` (index),
///   `tab-language` (name: a language of the text, as chosen in the status bar; none: by extension),
///   `window-grow` (size: points added to the height of the window),
///   `replace-all` (path, name), `memory` (path), `view-state` (path), `top-state` (path; lines on the screen and their numbers), `save-as` (path), `save-place` (path: the answer to "where to save" from now on; none: cancelled), `scroll` (at: 0…1 of the document), `scroll-by` (size: points), `scroll-text` (range: the line of this offset comes to the top),
///   `system-key` (name: shortcut with B, I, K or 0…6), `press` (name: shortcut or key; a key event for the window, it goes where the focus is). Every step takes `window` (index; default: the key window).
/// Tables: `type` with the flag `focus` types where the focus is, `compose` (text) leaves unfinished text of an input method there.
/// Speed: `bench` (typing, see TypingBench), `perf` (name, count, intervalMs, path: repeats one action, see PerfBench).
/// Closed windows: `reopen` (a click on the Dock icon), `main-menu-key` (name: a shortcut, given to the system menu),
///   `write-file` (path, text), `remove-file` (path) and `move-file` (path, text: the new path) as another program, `answer` (name: first, second or third button of
///   the sheet on the screen; without `ZNOTES_TEST_ALERT_ANSWER` sheets are real). These and `open`, `new`, `dump`, `mark`, `wait`, `quit`
///   also work while no window is open.
/// Language: `language` (name: a code or `system`, as chosen in the settings window), `system-texts` (path: what macOS
///   answers in this process, for scripts/check-bundle-language.sh), `removePlugin` (name; the answer to the question is yes),
///   `ui-open` (opens every window of znotes), `ui-texts` (path: every text in the windows and menus),
///   `ui-clipped` (path: the texts that do not fit, in the usual and in the smallest size of every window),
///   `ui-snapshots` (path: a folder for a picture of every window and of every section of the settings),
///   `file-panel` (name: `open` or `save`; path, text: accepts the panel with this file, writes what the panel shows into the file `text`;
///   goes on when the file is saved or opened, `timeout` seconds for each wait).
/// Waiting for an event, `timeout` seconds at most (10): `session-wait` (all changes so far are in the session on the disk),
///   `place-wait` (a restored tab has its text, and its scroll position is not corrected any more), `notice-wait` (text: the message
///   about missing files has it; none: no message is on its way), `alert-wait` (name; count: that many of them, 1 without it),
///   `text-wait` (text: the active tab has it), `disk-wait` (path: znotes has looked at the file since a step changed it; an
///   error if no step has), `regex-wait` (the regular expression editor shows the result for its fields),
///   `thread-wait` (name: no thread has it any more; text `runs`: a thread has it),
///   `ui-wait` (name: a key of `pluginState`; text: its JSON has it, `pattern`: does not have it; times out without the key).
///   A plain `wait` is for what has no event: that nothing happens meanwhile, or that the app is killed during it.
/// - `ZNOTES_TEST_SESSION_DELAY=<ms>`: with a script, the session is written this long after a change instead of 1 s. Not for
///   tests of what `kill -9` may lose.
/// - `ZNOTES_TEST_RESTART_SCRIPT=<json>`: the script of the run that znotes starts when it restarts itself; the first
///   script is not run again.
/// - `ZNOTES_TEST_KILL_AT=<point>`: znotes kills itself while it renames or moves a file: `journal` (nothing is renamed yet),
///   `reserved` (the new name is taken by an empty file, exFAT), `renamed` or `session` (it has the new path). A file going to
///   another disk: `copying`, `copied` (under a temporary name), `placed` (the old file is still there). A replaced file:
///   `released` (its tabs let it go), `trashed`.
/// - `ZNOTES_TEST_TRASH=<folder>`: with a script, this folder is used instead of the Trash.
/// - `ZNOTES_TEST_PASTEBOARD=<name>`: with a script, this pasteboard is used instead of the clipboard.
/// - `ZNOTES_TEST_DUMP=<json>`: after restoring the session write its state to the file and exit.
/// - `ZNOTES_LAUNCH_METRICS=<json>`: write time-to-window and memory footprint.
enum TestHooks {
    static let env = ProcessInfo.processInfo.environment
    static var scriptPath: String? { env["ZNOTES_TEST_SCRIPT"] }
    static var dumpPath: String? { env["ZNOTES_TEST_DUMP"] }
    static var isActive: Bool { scriptPath != nil || dumpPath != nil }

    static var trash: URL? { isActive ? env["ZNOTES_TEST_TRASH"].map { URL(fileURLWithPath: $0, isDirectory: true) } : nil }

    static func moveToTrash(_ url: URL, _ trash: URL) throws -> URL {
        let place = trash.appendingPathComponent(url.lastPathComponent)
        if rename(url.path, place.path) != 0 { try FileManager.default.moveItem(at: url, to: place) } // from another disk
        return place
    }

    static var sessionWriteDelay: TimeInterval? {
        scriptPath == nil ? nil : env["ZNOTES_TEST_SESSION_DELAY"].flatMap(Double.init).map { $0 / 1000 }
    }

    /// Files that steps have changed and `AppController.checkDisk` has not looked at since.
    private static var uncheckedFiles: Set<String> = []
    /// All files that steps have changed.
    private static var changedFiles: Set<String> = []
    private static func fileChanged(_ path: String) {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        changedFiles.insert(path)
        uncheckedFiles.insert(path)
    }
    static func diskChecked(_ url: URL) { uncheckedFiles.remove(url.standardizedFileURL.path) }

    /// `kill -9` at a point of a renaming.
    static func reached(_ point: String) {
        if isActive, env["ZNOTES_TEST_KILL_AT"] == point { kill(getpid(), SIGKILL) }
    }

    struct Step: Decodable {
        var op: String
        var text: String?
        var path: String?
        var ms: Int?
        /// Delay between typed characters.
        var intervalMs: Int?
        /// `bench`: number of keystrokes and where to put the caret first (0…1 of the text).
        var count: Int?
        var at: Double?
        /// `action`: selector sent along the responder chain (e.g. "toggleInvisibles:").
        var name: String?
        /// `select`: [location, length]; `block`: [anchorLine, anchorColumn, headLine, headColumn].
        var range: [Int]?
        /// `installPlugin`: answer of the confirmation dialog (default true).
        var confirm: Bool?
        /// `console-select`: tab index.
        var index: Int?
        /// `console-wait-*`: seconds, default 10.
        var timeout: Double?
        /// `panel-size`: height in points.
        var size: Double?
        var paths: [String]?
        /// `regex`: fields of the regex editor (`text` is the test text); flags: ignoreCase, multiline, dotAll, extended.
        var pattern: String?
        var replacement: String?
        var flags: [String]?
        var window: Int?
    }

    static func runScript(_ app: AppController) {
        guard let path = scriptPath, let data = FileManager.default.contents(atPath: path),
              let steps = try? JSONDecoder().decode([Step].self, from: data) else { return }
        run(steps[...], app)
    }

    private static func run(_ steps: ArraySlice<Step>, _ app: AppController) {
        endEvent(app) { perform(steps, app) }
    }

    private static func perform(_ steps: ArraySlice<Step>, _ app: AppController) {
        guard let step = steps.first else { return }
        MainLatency.step = step.op
        let rest = steps.dropFirst()
        let next = { (delay: Double) in
            let go = { run(rest, app) }
            // `wait` is a pause of the script itself; after other steps the app gets as long as it has something to do.
            if step.op == "wait" || delay == 0 { after(delay, go) } else { settle(app, atMost: delay, go) }
        }
        if performWithoutWindow(step, app, next) { return }
        let chosen = step.window.flatMap { app.windowControllers.indices.contains($0) ? app.windowControllers[$0] : nil }
        guard let wc = chosen ?? app.keyWindowController ?? app.windowControllers.last else { return }
        wc.window?.ignoresMouseEvents = true // of the person at this computer
        switch step.op {
        case "new":
            wc.newDocument(nil)
            next(0.05)
        case "open":
            if let p = step.path { app.open([URL(fileURLWithPath: p)], in: wc) }
            next(0.05)
        case "type":
            let chars = Array(step.text ?? "")
            let interval = Double(step.intervalMs ?? 0) / 1000
            if step.flags?.contains("focus") == true {
                // Key by key, where the focus is: a cell of a table, a field.
                func press(_ i: Int) {
                    guard i < chars.count, let view = wc.window?.firstResponder as? NSTextView else { return next(0.05) }
                    view.insertText(String(chars[i]), replacementRange: NSRange(location: NSNotFound, length: 0))
                    after(max(interval, 0.01)) { press(i + 1) }
                }
                return press(0)
            }
            func typeFrom(_ i: Int) {
                guard i < chars.count else { next(0); return }
                if let tv = wc.activeDocument?.editor?.textView {
                    if interval == 0 {
                        // With several carets or a block, as a key press: at all of them.
                        let range = tv.hasMultiSelection ? NSRange(location: NSNotFound, length: 0) : tv.selectedRange()
                        tv.insertText(String(chars[i...]), replacementRange: range)
                        next(0)
                        return
                    }
                    tv.insertText(String(chars[i]), replacementRange: tv.selectedRange())
                }
                after(interval) { typeFrom(i + 1) }
            }
            typeFrom(0)
        case "compose":
            // Unfinished text of an input method, where the focus is.
            if let s = step.text, let view = wc.window?.firstResponder as? NSTextView {
                view.setMarkedText(s, selectedRange: NSRange(location: s.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            next(0.05)
        case "bench":
            if let doc = wc.activeDocument, let editor = doc.editor {
                let tv = editor.textView
                TypingBench.run(tv, window: wc.window, count: step.count ?? 200, at: step.at ?? 0.5,
                                intervalMs: step.intervalMs ?? 30, command: step.name, text: step.text,
                                isDecorated: { editor.decorations.layerRevision == doc.revision && !tv.needsLayout && !tv.needsDisplay },
                                output: step.path) { next(0) }
            } else { next(0) }
        case "perf":
            // `name`: one of the actions of PerfBench. An unknown one ends the run: there would be numbers for nothing.
            guard PerfBench.run(step.name ?? "", count: step.count ?? 20, intervalMs: step.intervalMs ?? 50, text: step.text,
                                app: app, wc: wc, output: step.path, done: { next(0.05) }) else {
                NSLog("znotes test: cannot measure \(step.name ?? "nothing")")
                exit(3)
            }
        case "replace-all":
            // The whole text becomes the contents of the file `path`, as one edit; `name` gets the time in ms.
            if let p = step.path, let data = FileManager.default.contents(atPath: p), let tv = wc.activeDocument?.editor?.textView {
                let new = String(decoding: data, as: UTF8.self)
                let started = Date()
                tv.apply([TextEdit(NSRange(location: 0, length: tv.text.length), new)], selection: [NSRange(location: 0, length: 0)])
                wc.window?.displayIfNeeded()
                if let n = step.name {
                    FileManager.default.createFile(atPath: n, contents: Data("\(Date().timeIntervalSince(started) * 1000)".utf8))
                }
            }
            next(0.05)
        case "replace-in-place":
            // As an edit by a plugin: the caret stays, nothing is scrolled.
            if let r = step.range, r.count == 2, let tv = wc.activeDocument?.editor?.textView {
                tv.apply([TextEdit(NSRange(location: r[0], length: r[1]), step.text ?? "")], actionName: nil)
            }
            next(0.05)
        case "memory":
            // Largest memory footprint of the process so far, MB.
            if let p = step.path { FileManager.default.createFile(atPath: p, contents: Data("\(LaunchMetrics.footprintMB(peak: true))".utf8)) }
            next(0)
        case "top-state":
            if let p = step.path { writeTopState(wc, to: p) }
            next(0)
        case "view-state":
            if let p = step.path { writeViewState(wc, to: p) }
            next(0)
        case "action":
            // The app is not activated in test mode (no key window): start at the window's first responder.
            if let n = step.name, wc.window?.firstResponder?.tryToPerform(Selector(n), with: nil) != true {
                NSApp.sendAction(Selector(n), to: nil, from: nil)
            }
            next(0.05)
        case "command":
            // A key command (insertNewline:, deleteBackward:, insertTab:) sent straight to the active editor.
            if let n = step.name, let tv = wc.activeDocument?.editor?.textView { tv.doCommand(by: Selector(n)) }
            next(0.02)
        case "select":
            if let r = step.range, r.count == 2, let tv = wc.activeDocument?.editor?.textView {
                tv.setSelectedRange(NSRange(location: r[0], length: r[1]))
            }
            next(0.05)
        case "click":
            // With the mouse, in the middle of the character at `range[0]`.
            if let at = step.range?.first, let tv = wc.activeDocument?.editor?.textView, let w = wc.window, let r = tv.caretRect(at: at) {
                let width = tv.caretRect(at: at + 1).map { $0.minY == r.minY ? $0.minX - r.minX : 0 } ?? 0
                // Half a point before the middle: exactly there the press and the release may choose different sides of the character.
                let point = tv.convert(NSPoint(x: r.minX + max(width / 2, 2) - 0.5, y: r.midY), to: nil)
                let event = { (type: NSEvent.EventType, p: NSPoint) in
                    NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                if let down = event(.leftMouseDown, point), var up = event(.leftMouseUp, point) {
                    // On a scaled display the queue moves the event several points away: it gets one that ends up at the point.
                    NSApp.postEvent(up, atStart: true)
                    if let moved = NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .eventTracking, dequeue: true)?.locationInWindow {
                        up = event(.leftMouseUp, NSPoint(x: 2 * point.x - moved.x, y: 2 * point.y - moved.y)) ?? up
                    }
                    NSApp.postEvent(up, atStart: true) // the view waits for it
                    // Grids and views of plugins are above the text.
                    let hit = w.contentView?.superview.flatMap { w.contentView?.hitTest($0.convert(point, from: nil)) }
                    (hit?.isDescendant(of: tv) == true ? hit! : tv).mouseDown(with: down)
                }
            }
            next(0.05)
        case "block":
            if let r = step.range, r.count == 4, let tv = wc.activeDocument?.editor?.textView {
                tv.setBlock(BlockSelection(anchorLine: r[0], anchorColumn: r[1], headLine: r[2], headColumn: r[3]))
            }
            next(0.05)
        case "find":
            wc.findBar.show(replace: step.text != nil)
            wc.findBar.findField.stringValue = step.path ?? ""
            if let rep = step.text { wc.findBar.replaceField.stringValue = rep }
            wc.findBar.regexBox.state = step.flags?.contains("regex") == true ? .on : .off
            wc.findBar.specialsBox.state = step.flags?.contains("specials") == true ? .on : .off
            wc.findBar.refresh()
            next(0.1)
        case "find-dump":
            if let p = step.path {
                let bar = wc.findBar
                var json: [String: Any] = ["status": bar.statusText, "replacing": bar.isReplacing,
                                           "length": wc.activeDocument?.editor?.textView.text.length ?? 0]
                if let m = bar.lastMessage { json["message"] = m }
                MainLatency.write(to: &json)
                if let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                    FileManager.default.createFile(atPath: p, contents: data)
                }
            }
            next(0)
        case "save":
            wc.saveDocument(nil)
            next(0.05)
        case "save-place":
            // The answer to the next questions where to save, instead of the panel; without a path: "Cancel".
            let place = step.path.map { URL(fileURLWithPath: $0) }
            app.chooseSavePlace = { _, _, _, _, done in DispatchQueue.main.async { done(place) } }
            next(0)
        case "save-as":
            // What the save panel does after a name was chosen.
            if let p = step.path, let doc = wc.activeDocument {
                app.write(doc, to: URL(fileURLWithPath: p), in: wc)
            }
            next(0.05)
        case "select-tab":
            wc.activate(step.index ?? 0)
            next(0.05)
        case "scroll":
            if let sv = wc.activeDocument?.editor?.scrollView, let h = sv.documentView?.frame.height {
                sv.contentView.scroll(to: NSPoint(x: sv.contentView.bounds.minX, y: max(0, h - sv.contentView.bounds.height) * (step.at ?? 0)))
                sv.reflectScrolledClipView(sv.contentView)
            }
            next(0.1)
        case "scroll-by":
            // As the wheel: by `size` points.
            if let sv = wc.activeDocument?.editor?.scrollView {
                sv.contentView.scroll(to: NSPoint(x: sv.contentView.bounds.minX, y: sv.contentView.bounds.minY + (step.size ?? 0)))
                sv.reflectScrolledClipView(sv.contentView)
            }
            next(0.1)
        case "scroll-text":
            // After a big change TextKit corrects its heights a moment later and moves the line away: scroll again then.
            func scroll(_ attempts: Int) {
                guard let doc = wc.activeDocument else { return next(0) }
                doc.pluginScroll(to: step.range?.first ?? 0, center: false)
                let line = doc.pluginVisibleRange()?.location
                after(0.05) {
                    if attempts > 0, doc.pluginVisibleRange()?.location != line { scroll(attempts - 1) } else { next(0) }
                }
            }
            scroll(10)
        case "window-grow":
            if let w = wc.window {
                w.setFrame(NSRect(x: w.frame.minX, y: w.frame.minY, width: w.frame.width, height: w.frame.height + (step.size ?? 0)), display: true)
            }
            next(0.05)
        case "window-width":
            if let w = wc.window {
                w.setFrame(NSRect(x: w.frame.minX, y: w.frame.minY, width: step.size ?? 900, height: w.frame.height), display: true)
            }
            next(0.05)
        case "tree-toggle":
            wc.toggleTree(nil)
            next(0.05)
        case "tree-wait":
            waitUntil(timeout: step.timeout ?? 10, app: app, what: "\(step.path ?? "") in the tree") {
                guard let tree = wc.folderTree else { return false }
                let entry = (0..<tree.outline.numberOfRows).lazy.compactMap { tree.node(at: $0)?.entry }.first { $0.path == step.path }
                guard let entry else { return step.text == "gone" }
                return step.text != "gone" && (step.name == nil || step.name == "\(entry.state)")
            } done: { next(0) }
        case "tree-expand", "tree-collapse":
            if let tree = wc.folderTree, let row = tree.testRow(step.path) {
                let item = tree.outline.item(atRow: row)
                if step.op == "tree-expand" { tree.outline.expandItem(item) } else { tree.outline.collapseItem(item) }
            }
            next(0.05)
        case "tree-select":
            // A row that is missing would leave less selected, and the steps after it would act on that.
            waitUntil(timeout: step.timeout ?? 10, app: app, what: "\(step.paths ?? []) in the tree to select") {
                guard let tree = wc.folderTree else { return false }
                return (step.paths ?? []).allSatisfy { tree.testRow($0) != nil }
            } done: {
                guard let tree = wc.folderTree else { return next(0.05) }
                tree.outline.selectRowIndexes(IndexSet((step.paths ?? []).compactMap(tree.testRow)), byExtendingSelection: false)
                wc.window?.makeFirstResponder(tree.outline)
                // `confirm`: the look of the selection in an active window; the app is not active in tests.
                if step.confirm == true { tree.outline.enumerateAvailableRowViews { view, _ in view.isEmphasized = true } }
                next(0.05)
            }
        case "tree-open":
            if let tree = wc.folderTree, let row = tree.testRow(step.path) { tree.activate(row: row) }
            next(0.05)
        case "tree-rename":
            if let tree = wc.folderTree, let row = tree.testRow(step.path) {
                tree.outline.selectRowIndexes([row], byExtendingSelection: false)
                tree.startRenaming()
                if let name = step.text { tree.rename?.testCommit(name) }
            }
            next(0.05)
        case "tree-cut", "tree-copy", "tree-paste":
            if let tree = wc.folderTree {
                tree.outline.selectRowIndexes(IndexSet((step.paths ?? [step.path ?? ""]).compactMap(tree.testRow)), byExtendingSelection: false)
                wc.window?.makeFirstResponder(tree.outline)
                switch step.op {
                case "tree-cut": tree.outline.cut(nil)
                case "tree-copy": tree.outline.copy(nil)
                default: tree.outline.paste(nil)
                }
            }
            waitUntil(timeout: step.timeout ?? 30, app: app, what: "the end of pasting") { app.transfer == nil } done: { next(0.05) }
        case "tree-page":
            wc.folderTree?.turn(step.path ?? "/", step.name == "folders" ? .folders : .files, to: step.index ?? 0)
            next(0.05)
        case "tree-sort":
            if let sort = step.name.flatMap(TreeSort.init) { app.setTreeSort(sort) }
            next(0.05)
        case "tree-column":
            if let column = step.name.flatMap(TreeColumn.init) { app.toggleTreeColumn(column) }
            next(0.05)
        case "tree-favorite":
            if let path = step.path { app.changeFavorites { $0.add(path) } }
            next(0.05)
        case "tree-current":
            wc.folderTree?.view.showCurrent.performClick(nil)
            next(0.05)
        case "tree-drag":
            if let tree = wc.folderTree {
                let drag = TestDrag(tree)
                switch step.name {
                case "folder":
                    drag.hover(tree, step.path)
                    _ = tree.outline.performDragOperation(drag)
                case "tabs": _ = wc.tabBar.performDragOperation(drag)
                case "terminal":
                    return waitUntil(timeout: step.timeout ?? 10, app: app, what: "the terminal to take the files") {
                        consoleViews(in: wc.bottomSplit.panel).first?.performDragOperation(drag) == true
                    } done: { next(0) }
                default: _ = wc.activeDocument?.editor?.textView.performDragOperation(drag)
                }
            }
            next(0.1)
        case "tree-size":
            wc.treeSplit.setPosition(step.size ?? 220, ofDividerAt: 0)
            next(0.05)
        case "panel-drag":
            let split = wc.sideSplit, w = CGFloat(step.size ?? 0)
            split.setPosition(split.panelFirst ? w : split.bounds.width - split.dividerThickness - w, ofDividerAt: 0)
            next(0.05)
        case "lineEnding":
            // Both the status bar and the main menu send a tagged menu item.
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.tag = step.index ?? 0
            wc.setLineEnding(item)
            next(0.05)
        case "convertEncoding":
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.tag = step.index ?? 0
            wc.convertEncoding(item)
            next(0.05)
        case "convertLineEndings":
            // The menu item of the whole file; `timeout` is how long the conversion may take.
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.tag = step.index ?? 0
            let doc = wc.activeDocument, target = LineEnding.allCases[item.tag], deadline = Date().addingTimeInterval(step.timeout ?? 30)
            wc.convertLineEndings(item)
            func wait() {
                if let editor = doc?.editor, editor.lineIndex.hasBreaks(otherThan: target), Date() < deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: wait)
                } else { next(0.05) }
            }
            wait()
        case "indent":
            // Same code path as the status bar menu: `index` is 0 for tabs, else the number of spaces.
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.tag = step.index ?? 4
            app.setIndentStyle(item)
            next(0.05)
        case "tab-language":
            // Same code path as the status bar menu; `name` is a `LanguageChoice` token, none: by extension.
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.representedObject = step.name
            app.setLanguage(item)
            next(0.05)
        case "wait":
            next(Double(step.ms ?? 0) / 1000)
        case "place-wait":
            waitUntil(timeout: step.timeout ?? 20, app: app, what: "the end of restoring the scroll position") {
                guard let doc = wc.activeDocument, let editor = doc.editor, !doc.needsLoadFromDisk else { return false }
                return editor.textView.window != nil && editor.restored?.pending == nil
            } done: { next(0.1) } // drawn after the last correction
        case "notice-wait":
            waitUntil(timeout: step.timeout ?? 10, app: app, what: "the message \(step.text ?? "about missing files"), now: \(wc.noticeBar.text)") {
                guard let want = step.text else { return !app.hasUnreportedFiles }
                return !wc.noticeBar.isHidden && wc.noticeBar.text.contains(want)
            } done: { next(0) }
        case "text-wait":
            let want = step.text ?? ""
            waitUntil(timeout: step.timeout ?? 10, app: app, what: "the text \(want.prefix(100))") {
                wc.activeDocument?.text.contains(want) == true
            } done: { next(0) }
        case "ui-wait":
            var last = ""
            waitUntil(timeout: step.timeout ?? 10, app: app,
                      what: "\(step.name ?? "") \(step.text.map { "with \($0)" } ?? "") \(step.pattern.map { "without \($0)" } ?? ""), now: \(last.prefix(500))") {
                let state = pluginStateObject(app, wc)
                // Some keys come later, with a tab for example. One that never comes must not pass as "does not have it".
                guard let value = state[step.name ?? ""],
                      let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) else {
                    last = "no such key, there are \(state.keys.sorted().joined(separator: ", "))"
                    return false
                }
                last = String(decoding: data, as: UTF8.self)
                return (step.text.map(last.contains) ?? true) && !(step.pattern.map(last.contains) ?? false)
            } done: { next(0) }
        case "mark":
            if let p = step.path { FileManager.default.createFile(atPath: p, contents: Data("\(Date().timeIntervalSince1970)".utf8)) }
            next(0)
        case "delete-file":
            if let p = step.path { try? FileManager.default.removeItem(atPath: p) }
            next(0)
        case "snapshot":
            if let p = step.path, let view = wc.window?.contentView { snapshot(view, to: p) }
            next(0)
        case "askToInstallPlugin":
            // The real question; it stays on the screen.
            if let p = step.path { app.plugins?.install(from: URL(fileURLWithPath: p), in: wc.window) }
            next(0.5)
        case "installPlugin":
            if let p = step.path, let host = app.plugins {
                host.install(from: URL(fileURLWithPath: p), in: wc.window, confirm: step.confirm ?? true) { _ in next(0.05) }
            } else { next(0) }
        case "saveTemplate":
            if let p = step.path { app.plugins?.saveTranslationTemplate(to: URL(fileURLWithPath: p), in: wc.window) }
            next(0)
        case "enablePlugin", "disablePlugin":
            if let id = step.name { app.plugins?.setEnabled(id, step.op == "enablePlugin", in: wc.window) }
            next(0.05)
        case "removePlugin":
            if let id = step.name { app.plugins?.uninstall(id) }
            next(0.05)
        case "ui-open":
            UITexts.openEverything(app, wc)
            waitUntil(timeout: step.timeout ?? 20, app: app, what: "the contents of the windows") { UITexts.isEverythingShown(wc) } done: { next(0.2) }
        case "ui-texts":
            if let p = step.path, let data = try? JSONSerialization.data(withJSONObject: UITexts.all(), options: [.prettyPrinted, .sortedKeys]) {
                FileManager.default.createFile(atPath: p, contents: data)
            }
            if let w = wc.window, let sheet = w.attachedSheet { w.endSheet(sheet) } // znotes does not quit with a sheet
            next(0)
        case "ui-clipped":
            if let p = step.path, let data = try? JSONSerialization.data(withJSONObject: UITexts.clipped(), options: [.prettyPrinted, .sortedKeys]) {
                FileManager.default.createFile(atPath: p, contents: data)
            }
            next(0)
        case "ui-snapshots":
            // path: a folder; every window as a picture.
            if let p = step.path {
                for (n, w) in NSApp.windows.enumerated() where w.isVisible {
                    guard let view = w.contentView else { continue }
                    if let settings = w.windowController as? SettingsWindowController {
                        for section in settings.sections {
                            settings.show(section.id)
                            RunLoop.main.run(until: Date().addingTimeInterval(0.1)) // drawn for the first time
                            snapshot(view, to: "\(p)/\(n)-settings-\(section.id.rawValue).png")
                        }
                        continue
                    }
                    snapshot(view, to: "\(p)/\(n)-\(type(of: w)).png")
                }
            }
            next(0)
        case "file-panel":
            // Chooses the file like a person does: the panel is the real one of "Open…" or "Save As…".
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            if step.name == "save" { wc.saveDocumentAs(nil) } else { app.openDocument(nil) }
            let url = URL(fileURLWithPath: step.path ?? ""), saves = step.name == "save", timeout = step.timeout ?? 30
            var panel: NSWindow?
            waitUntil(timeout: timeout, app: app, what: "a file panel") {
                panel = NSApp.windows.first { !before.contains(ObjectIdentifier($0)) && $0.isVisible && $0.responds(to: NSSelectorFromString("directoryURL")) }
                return panel != nil
            } done: {
                guard let panel else { return next(0) }
                // Another process draws the usual panel: it can only be cancelled from here.
                guard !(panel is NSSavePanel) else {
                    panel.perform(NSSelectorFromString("cancel:"), with: nil)
                    return waitUntil(timeout: timeout, app: app, what: "the end of the file panel") { !panel.isVisible } done: { next(0) }
                }
                // The panel reads the folder first and selects the file after that; "Open" does nothing until then.
                // On a busy machine a panel that has just appeared may forget the file. The same file again changes nothing in a
                // panel that already shows its folder: go to another folder first, and come back a moment later.
                var again = Date(), pause = 1.0, away = true
                waitUntil(timeout: timeout, app: app, what: "\(url.path) in the file panel") {
                    if let chosen = panel.value(forKey: "URL") as? URL, isSameFile(chosen, url) { return true }
                    guard Date() >= again else { return false }
                    if away {
                        panel.setValue(saves ? url.deletingLastPathComponent() : url, forKey: "directoryURL")
                        if saves { panel.setValue(url.lastPathComponent, forKey: "nameFieldStringValue") }
                        again = Date().addingTimeInterval(pause)
                        pause *= 2
                    } else {
                        panel.setValue(URL(fileURLWithPath: "/"), forKey: "directoryURL")
                        again = Date().addingTimeInterval(0.3)
                    }
                    away.toggle()
                    return false
                } done: {
                    if let p = step.text, let data = try? JSONSerialization.data(withJSONObject: UITexts.of(panel), options: [.prettyPrinted, .sortedKeys]) {
                        FileManager.default.createFile(atPath: p, contents: data)
                    }
                    panel.perform(NSSelectorFromString("ok:"), with: nil)
                    waitUntil(timeout: timeout, app: app, what: "\(url.path) to be \(saves ? "saved" : "opened")") {
                        !panel.isVisible && app.windowControllers.contains { $0.documents.contains { doc in
                            doc.fileURL.map { isSameFile($0, url) } == true && !(saves ? doc.isDirty : doc.needsLoadFromDisk)
                        } }
                    } done: { next(0) }
                }
            }
        case "press":
            if let n = step.name, let w = wc.window {
                // A key without modifiers is not a shortcut.
                let named: [String: (String, UInt16)] = ["return": ("\r", 36), "tab": ("\t", 48), "space": (" ", 49)]
                let (plain, code) = named[n] ?? (n, 0)
                let (chars, mods) = Shortcut(parsing: n).map(PluginHost.keyEquivalent) ?? (plain, [])
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: w.windowNumber, context: nil, characters: chars,
                                                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                        // The app is not active in tests and drops keys: do what it does for the key window.
                        if type == .keyDown, mods.contains(.command) {
                            let restore = aimMenus(at: w)
                            let taken = w.performKeyEquivalent(with: e)
                            restore()
                            if taken { continue }
                        }
                        w.sendEvent(e)
                    }
                }
            }
            next(0.1)
        case "key":
            // name: shortcut like "ctrl+cmd+u", delivered as a key equivalent to the window (menu route)
            if let n = step.name, let sc = Shortcut(parsing: n), let w = wc.window {
                let (chars, mods) = PluginHost.keyEquivalent(sc)
                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                                            windowNumber: w.windowNumber, context: nil, characters: chars,
                                            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 0) {
                    _ = w.performKeyEquivalent(with: e)
                }
            }
            next(0.05)
        case "system-key":
            // Like `key`, but the event is as the system makes it from a key of the keyboard: menus take an event made by hand
            // for ⌘K as ⇧⌘K, too.
            let codes: [String: CGKeyCode] = ["b": 11, "i": 34, "k": 40, "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22,
                                             "s": 1, "f": 3, "z": 6]
            if let sc = step.name.flatMap(Shortcut.init(parsing:)), let code = codes[sc.key], let w = wc.window,
               let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
                e.flags = CGEventFlags(rawValue: UInt64(PluginHost.keyEquivalent(sc).1.rawValue))
                let restore = aimMenus(at: w)
                if let event = NSEvent(cgEvent: e) { _ = w.performKeyEquivalent(with: event) }
                restore()
            }
            next(0.05)
        case "pluginCommand":
            // name: "<plugin id>/<command id>", like a menu click; text: appended to the id after ":"
            runPluginCommand(step.name, argument: step.text, app, wc)
            next(0.05)
        case "pluginUntil":
            // A plugin's test command that writes its answer into the file `path` (its argument: "<path>[\n<text>]"),
            // repeated until the answer contains `pattern`. An empty answer is "not ready": the command is repeated.
            let file = step.path ?? "", want = step.pattern ?? ""
            var asked = false, last = "none"
            waitUntil(timeout: step.timeout ?? 10, app: app,
                      what: "\(want) from \(step.name ?? "") \(step.text ?? ""), last answer: \(last.prefix(500))") {
                // The file is written and read here, on the main thread, again and again: a busy disk makes that wait.
                MainLatency.withoutCounting {
                    if asked, let answer = FileManager.default.contents(atPath: file) {
                        last = answer.isEmpty ? "not ready" : String(decoding: answer, as: UTF8.self)
                        if !answer.isEmpty, want.isEmpty || last.contains(want) { return true }
                        asked = false
                    }
                    if !asked {
                        try? FileManager.default.removeItem(atPath: file)
                        runPluginCommand(step.name, argument: file + (step.text.map { "\n" + $0 } ?? ""), app, wc)
                        asked = true
                    }
                    return false
                }
            } done: { next(0) }
        case "attachPlugin":
            // name: plugin id; "Enable for This Tab"
            if let id = step.name, let doc = wc.activeDocument {
                app.plugins?.runtime.setManuallyAttached(id, doc, app.plugins?.runtime.tabStates[doc.id]?[id]?.attached != true)
            }
            next(0.05)
        case "toolbarClick":
            let button = wc.pluginToolbar.button(step.name ?? "")
            if let i = step.index, let list = button as? NSPopUpButton {
                if list.isEnabled { list.selectItem(at: i); list.sendAction(list.action, to: list.target) }
            } else {
                button?.performClick(nil)
            }
            next(0.05)
        case "toolbarMore":
            // An item in the menu of `»`; index: of an option of a list.
            var menu: NSMenu? = wc.pluginToolbar.overflowMenu()
            var i = menu?.items.firstIndex { $0.identifier?.rawValue == step.name } ?? -1
            if let option = step.index, i >= 0 { menu = menu?.items[i].submenu; i = option }
            if let menu, menu.items.indices.contains(i), menu.items[i].isEnabled { menu.performActionForItem(at: i) }
            next(0.05)
        case "reload":
            // The file gets new contents (text); the answer "Reload" to "changed on disk".
            if let doc = wc.activeDocument, let url = doc.fileURL {
                try? Data((step.text ?? "").utf8).write(to: url)
                app.reload(doc, in: wc, encoding: doc.encoding, confirm: false)
            }
            next(0.05)
        case "theme":
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.tag = step.index ?? 0
            app.setTheme(item)
            next(0.05)
        case "pluginSettings":
            // name: plugin id, text: JSON object
            if let id = step.name, let t = step.text, let v = try? JSONDecoder().decode(JSONValue.self, from: Data(t.utf8)),
               let o = v.objectValue {
                _ = app.plugins?.saveSettings(id, o, in: nil)
            }
            next(0.05)
        case "pluginState":
            if let p = step.path { writePluginState(app, wc, to: p) }
            next(0)
        case "language":
            if let n = step.name {
                app.showSettings(nil)
                app.settingsWindow?.show(.general)
                if let popUp = (app.settingsWindow?.pane(.general).rows.first { $0.entry.id == "language" } as? PopUpRow)?.popUp,
                   let i = popUp.itemArray.firstIndex(where: { $0.representedObject as? JSONValue == .string(n) }) {
                    popUp.selectItem(at: i)
                    popUp.sendAction(popUp.action, to: popUp.target)
                }
            }
            next(0.05)
        case "system-texts":
            if let p = step.path {
                let missing = URL(fileURLWithPath: "/nonexistent/file")
                var texts: [String: Any] = ["language": L10n.language.code, "applied": InterfaceLanguage.applied,
                                            "open": NSOpenPanel().prompt ?? "", "save": NSSavePanel.make().prompt ?? "",
                                            // The class that draws the panel here does not inherit from NSSavePanel.
                                            "panelInProcess": !(NSSavePanel.make() as AnyObject).isKind(of: NSSavePanel.self),
                                            "undo": UndoManager().undoMenuItemTitle]
                do { _ = try Data(contentsOf: missing) } catch { texts["error"] = error.localizedDescription }
                if let data = try? JSONSerialization.data(withJSONObject: texts, options: [.prettyPrinted, .sortedKeys]) {
                    FileManager.default.createFile(atPath: p, contents: data)
                }
            }
            next(0)
        case "quit":
            NSApp.terminate(nil)
            next(0.2) // reached only when quitting was cancelled (e.g. the running-process confirmation)
        case "terminal-shell":
            // Same code path as View › Terminal › Shell: merge-writes terminal.shell into settings.json.
            app.writeTerminalSetting(["shell": step.path])
            next(0.1)
        case "console-wait-shell":
            waitUntil(timeout: step.timeout ?? 20, app: app, what: "the shell of the console") {
                guard let p = wc.console else { return false }
                return p.tabInfos.indices.contains(p.activeIndex) && p.tabInfos[p.activeIndex].shellStartedAt != nil
            } done: { next(0) }
        case "console-wait-busy":
            waitUntil(timeout: step.timeout ?? 10, app: app, what: "a foreground process in the console") {
                guard let p = wc.console else { return false }
                return p.tabInfos.indices.contains(p.activeIndex) && p.tabInfos[p.activeIndex].busy
            } done: { next(0) }
        case "console-toggle":
            wc.toggleConsole(nil)
            next(0.05)
        case "console-new":
            wc.newConsoleTab(nil)
            next(0.05)
        case "console-close":
            wc.console?.closeActiveTab()
            next(0.05)
        case "console-select":
            wc.console?.selectTab(step.index ?? 0)
            next(0.05)
        case "console-send":
            wc.console?.send(text: expandEscapes(step.text ?? ""))
            next(0.05)
        case "console-wait-for":
            // `joined`: the text may go on in the next row, as a long path does.
            let needle = step.text ?? "", joined = step.name == "joined"
            // The timeout is for silence: while the output goes on, a slow machine may take as long as it needs.
            var last: String?
            // Not more often: each look reads 300 rows on the main thread, whose latency tests measure meanwhile.
            waitUntil(timeout: step.timeout ?? 10, every: 0.05, app: app, what: "console text \(needle)", progress: {
                let tail = wc.console?.activeTail(rows: 300)
                defer { last = tail }
                return tail != last
            }) { (joined ? last?.replacingOccurrences(of: "\n", with: "") : last)?.contains(needle) == true } done: { next(0) }
        case "console-wait-cwd":
            let want = step.path ?? ""
            waitUntil(timeout: step.timeout ?? 10, app: app, what: "console cwd \(want)") {
                guard let panel = wc.console else { return false }
                panel.pollCwd()
                return panel.state.tabs.indices.contains(panel.activeIndex)
                    && URL(fileURLWithPath: panel.state.tabs[panel.activeIndex].cwd).resolvingSymlinksInPath().path
                        == URL(fileURLWithPath: want).resolvingSymlinksInPath().path
            } done: { next(0) }
        case "panel-size":
            if wc.bottomSplit.state.collapsed { wc.expandConsole() }
            wc.bottomSplit.state.size = step.size ?? 220
            app.markSessionChanged()
            next(0.1)
        case "measure-main-latency-start":
            MainLatency.start()
            next(0)
        case "measure-main-latency-stop":
            MainLatency.stop()
            next(0)
        case "dump":
            if let p = step.path { writeDump(app, to: p) }
            next(0)
        case "regex":
            // Opens the regex editor (as Search › Regular Expression Editor) and sets the given fields.
            let rw = RegexWindowController.show(from: wc)
            var state = rw.state
            if let p = step.pattern { state.pattern = p }
            if let r = step.replacement { state.replacement = r }
            if let t = step.text { state.testText = t }
            if let f = step.flags {
                state.ignoreCase = f.contains("ignoreCase")
                state.multiline = f.contains("multiline")
                state.dotAll = f.contains("dotAll")
                state.extended = f.contains("extended")
            }
            if step.pattern != nil || step.replacement != nil || step.text != nil || step.flags != nil {
                rw.apply(state)
                rw.saveNow()
            }
            next(0.05)
        case "regex-type":
            // Types `text` at the end of a field of the open regex editor, as the keyboard does.
            // name: "pattern" or "replacement"; none: the test text.
            if let rw = RegexWindowController.current, let t = step.text {
                let field = ["pattern": rw.patternField, "replacement": rw.replacementField][step.name ?? ""]
                rw.window?.makeFirstResponder(field ?? rw.testView)
                if let tv = (field?.currentEditor() as? NSTextView) ?? (field == nil ? rw.testView : nil) {
                    tv.insertText(t, replacementRange: NSRange(location: (tv.string as NSString).length, length: 0))
                }
            }
            next(0.05)
        case "regex-action":
            // name: selector sent along the responder chain of the regex editor (e.g. "undo:").
            if let n = step.name { _ = RegexWindowController.current?.window?.firstResponder?.tryToPerform(Selector(n), with: nil) }
            next(0.05)
        case "regex-wait":
            waitUntil(timeout: step.timeout ?? 10, app: app, what: "the result of the regular expression") {
                RegexWindowController.current?.isUpToDate == true
            } done: { next(0) }
        case "regex-dump":
            if let p = step.path, let rw = RegexWindowController.current {
                let s = rw.state
                var json: [String: Any] = [
                    "pattern": s.pattern, "replacement": s.replacement, "testText": s.testText,
                    "flags": ["ignoreCase": s.ignoreCase, "multiline": s.multiline, "dotAll": s.dotAll, "extended": s.extended],
                    "status": rw.statusLabel.stringValue, "rows": rw.table.numberOfRows, "preview": rw.previewView.string, "visible": rw.window?.isVisible == true,
                ]
                if case .interrupted = rw.evaluation { json["interrupted"] = true }
                if case .tooComplex = rw.evaluation { json["tooComplex"] = true }
                MainLatency.write(to: &json)
                if let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                    FileManager.default.createFile(atPath: p, contents: data)
                }
            }
            next(0)
        default:
            next(0)
        }
    }

    /// Steps that need no window, or mean something else while none is open.
    private static func performWithoutWindow(_ step: Step, _ app: AppController, _ next: @escaping (Double) -> Void) -> Bool {
        switch step.op {
        case "reopen":
            _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: !app.windowControllers.isEmpty)
            next(0.3)
        case "write-file":
            if let p = step.path {
                fileChanged(p)
                try? Data((step.text ?? "").utf8).write(to: URL(fileURLWithPath: p))
            }
            next(0)
        case "remove-file":
            if let p = step.path {
                fileChanged(p)
                try? FileManager.default.removeItem(atPath: p)
            }
            next(0)
        case "move-file":
            // As `mv`: a file at the new place (text) is replaced in one step.
            if let p = step.path, let to = step.text {
                fileChanged(to)
                rename(p, to)
            }
            next(0)
        case "session-wait":
            // Not at once: a restored session is marked as changed a turn of the main loop later.
            after(0.05) {
                waitUntil(timeout: step.timeout ?? 10, app: app, what: "the session to be written") { app.isSessionWritten } done: { next(0) }
            }
        case "alert-wait":
            let name = step.name ?? ""
            waitUntil(timeout: step.timeout ?? 10, app: app, what: "the alert \(name), shown: \(Alerts.shown)") {
                Alerts.shown.filter { $0 == name }.count >= step.count ?? 1
            } done: { next(0.05) }
        case "thread-wait":
            let name = step.name ?? ""
            let runs = step.text == "runs"
            if let text = step.text, !runs { fail(app, "thread-wait: unknown text \(text), there is only runs") }
            waitUntil(timeout: step.timeout ?? 30, app: app, what: "the \(runs ? "start" : "end") of the thread \(name)") { hasThread(name) == runs } done: { next(0) }
        case "disk-wait":
            let path = URL(fileURLWithPath: step.path ?? "").standardizedFileURL.path
            guard changedFiles.contains(path) else { fail(app, "disk-wait: no step has changed \(path)") }
            waitUntil(timeout: step.timeout ?? 10, app: app, what: "a look at \(path)") { !uncheckedFiles.contains(path) } done: { next(0.05) }
        case "answer":
            let button = ["first", "second", "third"].firstIndex(of: step.name ?? "") ?? -1
            if !Alerts.click(button) { Alerts.note(id: "no sheet to answer") }
            next(0.5)
        case "main-menu-key":
            if let sc = step.name.flatMap(Shortcut.init(parsing:)) {
                let (chars, mods) = PluginHost.keyEquivalent(sc)
                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0,
                                            context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 0) {
                    _ = NSApp.mainMenu?.performKeyEquivalent(with: e)
                }
            }
            next(0.3)
        case "open" where app.windowControllers.isEmpty:
            if let p = step.path { app.open([URL(fileURLWithPath: p)], in: nil) }
            next(0.05)
        case "new" where app.windowControllers.isEmpty:
            app.newDocument(nil)
            next(0.05)
        case "dump" where app.windowControllers.isEmpty:
            if let p = step.path { writeDump(app, to: p) }
            next(0)
        case "mark" where app.windowControllers.isEmpty:
            if let p = step.path { FileManager.default.createFile(atPath: p, contents: Data("\(Date().timeIntervalSince1970)".utf8)) }
            next(0)
        case "wait" where app.windowControllers.isEmpty:
            next(Double(step.ms ?? 0) / 1000)
        case "quit" where app.windowControllers.isEmpty:
            NSApp.terminate(nil)
            next(0.2)
        default: return false
        }
        return true
    }

    /// A step stands for an action of the user, which is an event. AppKit closes the undo group of an event only when it
    /// handles the next one, and steps are not events: without this, ⌘Z would take back several steps or one, depending
    /// on whether the window server happened to send something in between.
    private static func endEvent(_ app: AppController, tries: Int = 200, done: @escaping () -> Void) {
        let open = app.windowControllers.flatMap(\.documents).contains { $0.undoManager.groupingLevel > 0 }
        guard open, tries > 0 else {
            if open { NSLog("znotes test: the undo group of the last step is still open, the next step joins it") }
            done()
            return
        }
        // The manager cannot be told to close the group: it remembers that the event has one.
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(event, atStart: false)
        }
        after(0.005) { endEvent(app, tries: tries - 1, done: done) }
    }

    /// The app and its web views use the pasteboard named in `ZNOTES_TEST_PASTEBOARD` instead of the clipboard, which
    /// belongs to the whole machine: the user or another run of the tests would change it in the middle of a test.
    /// Called before the first window: an editor remembers its pasteboard when it is made.
    static func redirectPasteboard() {
        guard scriptPath != nil, env["ZNOTES_TEST_PASTEBOARD"] != nil else { return }
        // WebKit asks for the clipboard by name.
        for (original, replacement) in [(#selector(getter: NSPasteboard.general), #selector(NSPasteboard.znTestGeneral)),
                                        (#selector(NSPasteboard.init(name:)), #selector(NSPasteboard.znTestNamed(_:)))] {
            guard let a = class_getClassMethod(NSPasteboard.self, original),
                  let b = class_getClassMethod(NSPasteboard.self, replacement) else { fatalError("no \(original)") }
            method_exchangeImplementations(a, b)
        }
    }

    /// Menu items without a target look for it from the key window, and an inactive app has none. Until the returned
    /// function is called they have the target they would find if `w` were the key window.
    private static func aimMenus(at w: NSWindow) -> () -> Void {
        var chain: [NSObject] = []
        var next: NSResponder? = w.firstResponder
        while let r = next { chain.append(r); next = r.nextResponder }
        chain += [w, w.delegate as? NSObject, NSApp, NSApp.delegate as? NSObject].compactMap { $0 }
        func items(_ m: NSMenu) -> [NSMenuItem] { m.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) } }
        let aimed = ((w as? MainWindow)?.menuBar?.menus ?? []).flatMap(items).filter { $0.target == nil && $0.action != nil }
        for i in aimed { i.target = chain.first { $0.responds(to: i.action!) } }
        return { aimed.forEach { $0.target = nil } }
    }

    /// Goes on when the app is quiet, twice in a row: the main run loop has nothing more to do (what a step changed is
    /// laid out and drawn), no other thread runs, and no event of the editor or correction of a restored scroll position is
    /// put off to a timer. After `limit` seconds goes on anyway: an app that is never quiet is not waited for longer than
    /// that. Other timers and other processes are not seen here: a step that needs them waits for them by name.
    private static func settle(_ app: AppController, atMost limit: Double, _ done: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(limit)
        var quiet = 0
        func check() {
            whenMainLoopSleeps {
                quiet = otherThreadsRest() && !hasPutOffWork(app) ? quiet + 1 : 0
                if quiet >= 2 || Date() >= deadline { done() } else { after(0.002, check) }
            }
        }
        check()
    }

    private static func hasPutOffWork(_ app: AppController) -> Bool {
        app.plugins?.runtime.hasPendingEditorEvents == true
            || app.windowControllers.contains { $0.activeDocument?.editor?.restored?.pending != nil }
    }

    private static func whenMainLoopSleeps(_ body: @escaping () -> Void) {
        // The last of the observers: windows are drawn by one that runs before it.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in
            // Not from inside the observer: the loop is about to sleep and would not see what the step queues.
            after(0, body)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private static func otherThreadsRest() -> Bool {
        var threads: thread_act_array_t?, count = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else { return false }
        defer {
            for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threads)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        let own = pthread_mach_thread_np(pthread_self())
        return (0..<Int(count)).allSatisfy { i in
            var info = thread_basic_info()
            var size = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &size) }
            }
            // A thread that has just ended has no info.
            return threads[i] == own || result != KERN_SUCCESS
                || (info.run_state != TH_STATE_RUNNING && info.run_state != TH_STATE_UNINTERRUPTIBLE)
        }
    }

    /// `asyncAfter` lets macOS join timers of an app that is not active: on the CI runner a step came up to 150 ms late
    /// while the main thread was free. A strict timer comes on time.
    private static func after(_ seconds: Double, _ body: @escaping () -> Void) {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + seconds, leeway: .nanoseconds(0))
        timer.setEventHandler {
            timer.cancel()
            body()
        }
        timer.resume()
    }

    /// Nil: the threads cannot be listed.
    private static func hasThread(_ name: String) -> Bool? {
        var threads: thread_act_array_t?, count = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else { return nil }
        defer {
            for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threads)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        return (0..<Int(count)).contains { i in
            var buffer = [CChar](repeating: 0, count: 64)
            guard let thread = pthread_from_mach_thread_np(threads[i]) else { return false }
            return pthread_getname_np(thread, &buffer, buffer.count) == 0 && String(cString: buffer) == name
        }
    }

    private static func runPluginCommand(_ name: String?, argument: String?, _ app: AppController, _ wc: MainWindowController) {
        guard let name, let slash = name.lastIndex(of: "/"), let doc = wc.activeDocument else { return }
        let command = String(name[name.index(after: slash)...]) + (argument.map { ":" + $0 } ?? "")
        _ = app.plugins?.runtime.runCommand(pluginID: String(name[..<slash]), commandID: command, doc: doc)
    }

    /// Renders the window contents (in-window menu, tabs, editor, status bar) to a PNG. Needs no screen-recording permission.
    static func snapshot(_ view: NSView, to path: String) {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded() // the app may be inactive: draw what changed (e.g. button states) before the layers are read
        // Layer-backed views (TextKit 2 renders text in sublayers): render the layer tree, which is what is on screen.
        if let layer = view.layer, ProcessInfo.processInfo.environment["ZNOTES_SNAPSHOT_VIEWS"] == nil {
            let scale = view.window?.backingScaleFactor ?? 2
            let w = Int(view.bounds.width * scale), h = Int(view.bounds.height * scale)
            if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.scaleBy(x: scale, y: scale)
                if view.isFlipped { ctx.translateBy(x: 0, y: view.bounds.height); ctx.scaleBy(x: 1, y: -1) }
                layer.render(in: ctx)
                for console in consoleViews(in: view) {
                    guard let img = consoleImage(console, scale: scale) else { continue }
                    ctx.saveGState()
                    let r = console.convert(console.bounds, to: view)
                    // The image is drawn upright whatever the orientation of the context.
                    ctx.translateBy(x: r.minX, y: view.isFlipped ? r.maxY : r.minY)
                    if view.isFlipped { ctx.scaleBy(x: 1, y: -1) }
                    ctx.draw(img, in: CGRect(origin: .zero, size: r.size))
                    ctx.restoreGState()
                }
                // The window draws its background itself, under the views.
                ctx.setBlendMode(.destinationOver)
                view.effectiveAppearance.performAsCurrentDrawingAppearance { ctx.setFillColor(NSColor.windowBackgroundColor.cgColor) }
                ctx.fill(view.bounds)
                if let img = ctx.makeImage(), let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
                    FileManager.default.createFile(atPath: path, contents: png)
                    return
                }
            }
        }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            FileManager.default.createFile(atPath: path, contents: png)
        }
    }

    private static func consoleViews(in view: NSView) -> [NSView] {
        if view is ConsoleFocusMarker { return view.isHiddenOrHasHiddenAncestor ? [] : [view] }
        return view.subviews.flatMap(consoleViews)
    }

    /// The terminal's text does not show up when the layer tree is rendered: draw the view into a bitmap of its own,
    /// over the background color of its layer.
    private static func consoleImage(_ view: NSView, scale: CGFloat) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(view.bounds.width * scale), height: Int(view.bounds.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.draw(view.bounds) }
        NSGraphicsContext.restoreGraphicsState()
        // The view clears what it draws over, so the background goes underneath afterwards.
        ctx.setBlendMode(.destinationOver)
        if let background = view.layer?.backgroundColor { ctx.setFillColor(background) }
        ctx.fill(view.bounds)
        return ctx.makeImage()
    }

    /// Plugins, their menu and toolbar as the user sees them, and the active tab's text.
    static func writePluginState(_ app: AppController, _ wc: MainWindowController, to path: String) {
        guard app.plugins != nil else { return }
        if let data = try? JSONSerialization.data(withJSONObject: pluginStateObject(app, wc), options: [.prettyPrinted, .sortedKeys]) {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    private static func pluginStateObject(_ app: AppController, _ wc: MainWindowController) -> [String: Any] {
        guard let host = app.plugins else { return [:] }
        host.refreshLanguages() // as opening the manager does
        let rt = host.runtime
        let plugins: [[String: Any]] = rt.store.records.map { r in
            var d: [String: Any] = ["id": r.id, "enabled": r.enabled, "loaded": rt.instances[r.id]?.alive == true]
            if let reason = r.disabledReason(in: rt.language) { d["disabledReason"] = reason }
            if let language = r.language {
                d["language"] = language
                d["status"] = host.languageStatusText(r)
                d["details"] = host.languageDetails(r) + host.translationDetails(r)
            }
            if let e = rt.loadErrors[r.id] { d["loadError"] = e }
            d["conflicts"] = rt.commands.conflicts(of: r.id).map { "\($0.command.id):\($0.owner)" }
            return d
        }
        func items(_ m: NSMenu) -> [[String: Any]] {
            m.items.filter { !$0.isSeparatorItem }.map { i in
                var d: [String: Any] = ["title": i.title, "enabled": i.isEnabled, "on": i.state == .on]
                if !i.keyEquivalent.isEmpty { d["key"] = i.keyEquivalent; d["mods"] = i.keyEquivalentModifierMask.rawValue }
                if let sub = i.submenu { d["items"] = items(sub) }
                return d
            }
        }
        let menu = wc.menuBar.menus.first { $0.identifier == MenuBuilder.pluginsMenuID }.map(items) ?? []
        let toolbar = wc.pluginToolbar.items.map {
            ["id": $0.id, "title": $0.title, "plugin": $0.pluginID, "enabled": $0.isEnabled,
             "on": $0.kind == .toggle && wc.pluginToolbar.button($0.id)?.state == .on, "selected": $0.selectedOption ?? -1,
             "tip": wc.pluginToolbar.button($0.id)?.toolTip ?? "", "label": wc.pluginToolbar.button($0.id)?.accessibilityLabel() ?? ""] as [String: Any]
        }
        var json: [String: Any] = ["plugins": plugins, "menu": menu, "toolbar": toolbar, "notifications": host.notifications,
                                   "toolbarMore": wc.pluginToolbar.hiddenIDs, "toolbarVisible": wc.mainArea.pluginToolbarHeight > 0,
                                   "tabsReadFromDisk": wc.documents.filter { !$0.needsLoadFromDisk }.count]
        json["focus"] = wc.window?.firstResponder.map { String(describing: type(of: $0)) }
        if let doc = wc.activeDocument {
            json["text"] = doc.text
            // Without what plugins hide.
            if let tv = doc.editor?.textView {
                json["shownText"] = tv.visibleRows().map { row in
                    let shown = row.look?.hidden.reduce([row.range]) { parts, hidden in
                        parts.flatMap { $0.parts(outside: NSRange(location: row.paragraph.location + hidden.location, length: hidden.length)) }
                    }
                    return (shown ?? [row.range]).map { tv.text.substring(with: $0) }.joined()
                }.joined()
            }
            if let tv = doc.editor?.textView {
                // Texts that plugins show in place of the source.
                json["widgetTexts"] = tv.visibleRows().flatMap { row in
                    (row.look?.widgets ?? []).filter { NSLocationInRange(row.paragraph.location + $0.at, row.range) }.compactMap { $0.text?.string }
                }
                // Grids on the screen, cell by cell, and the cell with the cursor.
                json["tables"] = tv.subviews.compactMap { $0 as? TableGridView }.filter { !$0.isHidden }.sorted { $0.start < $1.start }
                    .map { grid in grid.grid.cells.indices.map(grid.shownText) }
                if let cell = tv.tableCell { json["cell"] = [cell.row, cell.column] }
            }
            json["dirty"] = doc.isDirty
            json["selection"] = [doc.editor?.textView.selectedRange().location ?? 0, doc.editor?.textView.selectedRange().length ?? 0]
            json["revision"] = doc.revision
            json["canUndo"] = doc.undoManager.canUndo
            if let r = doc.pluginVisibleRange() { json["visibleRange"] = [r.location, r.length] }
        }
        json["panel"] = wc.panelDump()
        json["cover"] = wc.coverDump()
        json["status"] = wc.statusBar.pluginStatus.stringValue
        json["languages"] = InterfaceLanguage.choices.map { [$0.code, InterfaceLanguage.name($0)] }
        return json
    }

    /// Paragraphs at the places where they are on the screen, from the views TextKit draws them into. Neither estimates
    /// nor `ZTextView.drawnRows` take part, so a test can compare those with it. `start` is an offset in the text.
    private static func paragraphsOnScreen(_ tv: ZTextView) -> [(start: Int, y: CGFloat, fragment: NSTextLayoutFragment)] {
        guard let tcm = tv.textLayoutManager?.textContentManager else { return [] }
        var out: [(start: Int, y: CGFloat, fragment: NSTextLayoutFragment)] = []
        func walk(_ view: NSView) {
            for v in view.subviews {
                // The name of the property depends on the macOS version.
                let key = ["element", "layoutFragment"].first { v.responds(to: Selector(($0))) }
                guard let key, let f = v.value(forKey: key) as? NSTextLayoutFragment else {
                    walk(v)
                    continue
                }
                // The view may be larger than the paragraph: it has room for what sticks out of it.
                let y = v.convert(NSPoint(x: 0, y: v.bounds.minY - f.renderingSurfaceBounds.minY), to: tv).y
                out.append((tcm.offset(from: tcm.documentRange.location, to: f.rangeInElement.location), y, f))
            }
        }
        walk(tv)
        return out.sorted { $0.y < $1.y }
    }

    /// Lines (0-based) that start on the screen.
    static func linesOnScreen(_ editor: EditorController) -> [(line: Int, y: Double, height: Double)] {
        let tv = editor.textView
        return paragraphsOnScreen(tv).compactMap { start, y, f in
            // The first row, without the room above it.
            let row = f.textLineFragments.first?.typographicBounds ?? .zero, y = y + row.minY, height = row.height
            guard y + height > tv.visibleRect.minY + 0.5, y < tv.visibleRect.maxY - 0.5, tv.text.startsLine(at: start) else { return nil }
            return (editor.lineIndex.line(at: start), Double(y), Double(height))
        }
    }

    /// The drawn paragraphs fill the visible part of the editor, or reach the start and the end of the text. Only looks at
    /// the views: unlike `visibleLines()` of the ruler, it never makes the editor lay the text out.
    static func isScreenDrawn(_ editor: EditorController) -> Bool {
        let tv = editor.textView, visible = tv.visibleRect, paragraphs = paragraphsOnScreen(tv)
        guard let content = tv.textLayoutManager?.textContentManager, let first = paragraphs.first, let last = paragraphs.last else { return false }
        let end = content.offset(from: content.documentRange.location, to: last.fragment.rangeInElement.endLocation)
        // The views stand at whole pixels.
        return (first.start == 0 || first.y <= visible.minY + 1)
            && (end == tv.text.length || last.y + last.fragment.layoutFragmentFrame.height >= visible.maxY - 1)
    }

    /// The first row on the screen: its line, where it starts in the line and its place below the edge (negative: above).
    /// A row of which only a point is seen does not count: the views stand at whole pixels.
    static func topRowOnScreen(_ editor: EditorController) -> (line: Int, column: Int, y: Double)? {
        let tv = editor.textView, top = tv.visibleRect.minY
        for (start, y, f) in paragraphsOnScreen(tv) {
            guard let row = f.textLineFragments.first(where: { y + $0.typographicBounds.maxY > top + 1 }) else { continue }
            let line = editor.lineIndex.line(at: start + row.characterRange.location)
            return (line, start + row.characterRange.location - editor.lineIndex.start(ofLine: line), Double(y + row.typographicBounds.minY - top))
        }
        return nil
    }

    private static func writeTopState(_ wc: MainWindowController, to path: String) {
        guard let editor = wc.activeDocument?.editor else { return }
        let json: [String: Any] = [
            "scrollY": editor.scrollView.contentView.bounds.minY,
            "text": linesOnScreen(editor).map { [Double($0.line), $0.y] },
            "heights": linesOnScreen(editor).map(\.height),
            "top": topRowOnScreen(editor).map { [Double($0.line), Double($0.column), $0.y] } ?? [],
            // The middle of the first line of text in every row of the grids.
            "grids": editor.textView.subviews.compactMap { $0 as? TableGridView }.filter { !$0.isHidden }.sorted { $0.start < $1.start }.map { grid in
                (0..<grid.grid.rows).map { row in Double(editor.textView.convert(grid.firstLine(ofRow: row), from: grid).midY) }
            },
            "numbers": editor.ruler.visibleLines().map { [Double($0.line), Double($0.row.minY)] },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    /// The text laid out for the screen. A lookup by height (`pluginVisibleRange`) may name another place in a big text:
    /// TextKit corrects its estimates after the text is drawn, and does not move it.
    private static func drawnRange(_ tv: NSTextView) -> [Int]? {
        guard let tlm = tv.textLayoutManager, let tcm = tlm.textContentManager,
              let r = tlm.textViewportLayoutController.viewportRange else { return nil }
        return [r.location, r.endLocation].map { tcm.offset(from: tcm.documentRange.location, to: $0) }
    }

    /// Caret and scroll position of the active tab, without its text: `dump` is slow for a 50 MB file.
    private static func writeViewState(_ wc: MainWindowController, to path: String) {
        guard let editor = wc.activeDocument?.editor else { return }
        let tv = editor.textView, sel = tv.selectedRange()
        let around = NSRange(location: max(0, sel.location - 40), length: min(40, sel.location))
        let json: [String: Any] = [
            "length": tv.text.length, "selection": [sel.location, sel.length], "before": tv.text.substring(with: around),
            "scrollY": editor.scrollView.contentView.bounds.minY, "height": tv.frame.height, "width": tv.frame.width,
            "drawn": drawnRange(tv) ?? [],
            "caretY": tv.caretRect(at: sel.location).map { Double($0.minY) } ?? -1,
            "caretVisible": tv.caretRect(at: sel.location).map { tv.visibleRect.contains(NSPoint(x: tv.visibleRect.minX, y: $0.midY)) } ?? false,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    private static func expandEscapes(_ s: String) -> String {
        s.replacingOccurrences(of: "\\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            .replacingOccurrences(of: "\\e", with: "\u{1b}")
    }

    /// The open panel gives a file reference (`file:///.file/id=…`), and the folder of temporary files is behind a symbolic link.
    private static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        func path(_ url: URL) -> String {
            let url = (url as NSURL).filePathURL ?? url
            // The folder, not the file: the file to save does not exist yet.
            return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
        }
        return path(a) == path(b)
    }

    /// Writes the reason and the dump next to the script and exits with code 3. The reason is in a file too: after a restart
    /// the app has no output.
    private static func fail(_ app: AppController, _ why: String) -> Never {
        NSLog("znotes test: \(why)")
        if let p = scriptPath {
            try? Data(why.utf8).write(to: URL(fileURLWithPath: p + ".fail.txt"))
            writeDump(app, to: p + ".fail.json")
        }
        exit(3)
    }

    /// Polls a condition every 10 ms, or as often as `every` says (seconds). A timeout is a failure of the script, see `fail`.
    /// `progress` is asked before each check; true starts the timeout anew.
    private static func waitUntil(timeout: Double, every interval: Double = 0.01, app: AppController, what: @escaping @autoclosure () -> String, progress: @escaping () -> Bool = { false },
                                  condition: @escaping () -> Bool,
                                  done: @escaping () -> Void) {
        var deadline = Date().addingTimeInterval(timeout)
        func poll() {
            if progress() { deadline = Date().addingTimeInterval(timeout) }
            if condition() { done(); return }
            if Date() > deadline { fail(app, "timed out waiting for \(what())") }
            after(interval) { poll() }
        }
        poll()
    }

    static func dumpObject(_ app: AppController) -> [String: Any] {
        var windows: [[String: Any]] = []
        for wc in app.windowControllers {
            var tabs: [[String: Any]] = []
            for (i, doc) in wc.documents.enumerated() {
                let marked = wc.tabBar.items.indices.contains(i) && wc.tabBar.items[i].isDirty // what the tab strip shows
                if doc.needsLoadFromDisk { app.loadFromDisk(doc, in: nil) }
                var t: [String: Any] = [
                    "id": doc.id.uuidString,
                    "title": doc.displayName,
                    "scrollY": doc.scrollY,
                    "text": doc.text,
                    "dirty": doc.isDirty,
                    "unsavedMark": marked,
                    "encoding": doc.encoding.rawValue,
                    "lineEnding": doc.lineEnding.rawValue,
                    "selection": [doc.selection.location, doc.selection.length],
                    "monospaced": doc.monospaced,
                    "formattedMonospaced": doc.formattedMonospaced,
                    "indent": doc.effectiveIndent(settings: app.effectiveSettings, text: doc.text as NSString).token,
                ]
                if doc === wc.activeDocument, let editor = doc.editor, let top = topRowOnScreen(editor) { t["top"] = [top.line, top.column] }
                if let l = doc.language { t["language"] = l.id }
                if let p = doc.fileURL?.path { t["path"] = p }
                if let font = doc.editor?.textView.font { t["font"] = font.fontName }
                tabs.append(t)
            }
            wc.rootView.layoutSubtreeIfNeeded()
            let bar: [String: Any] = ["visible": !wc.editorToolbar.isHidden, "height": wc.editorToolbar.frame.height,
                                      "tabBarMinX": wc.tabBar.convert(wc.tabBar.bounds, to: wc.rootView).minX,
                                      "tabBarMinY": wc.tabBar.convert(wc.tabBar.bounds, to: wc.rootView).minY, "menuBarHeight": InWindowMenuBar.height,
                                      "docCanUndo": wc.activeDocument?.undoManager.canUndo ?? false,
                                      "undoEnabled": wc.editorToolbar.state(of: "undo")?.enabled ?? false,
                                      "undoButtonEnabled": wc.editorToolbar.button("undo")?.isEnabled ?? false]
            windows.append(["tabs": tabs, "activeTab": wc.activeIndex, "console": wc.consoleDump(), "toolbar": bar,
                            "notice": wc.noticeBar.isHidden ? "" : wc.noticeBar.text,
                            "lineEndingTitle": wc.statusBar.lineEndingButton.title,
                            "panel": wc.panelDump(), "tree": wc.treeDump(), "frame": wc.sessionState().frame ?? []])
        }
        var json: [String: Any] = ["windows": windows,
                                   "windowsOnScreen": NSApp.windows.filter { $0 is MainWindow && $0.isVisible }.count,
                                   "alerts": Alerts.shown, "alive": true, "spellChecker": NSSpellChecker.sharedSpellCheckerExists,
                                   "language": L10n.language.code, "languageSetting": app.settings.language,
                                   "footprintMB": LaunchMetrics.footprintMB()]
        if let r = LaunchMetrics.readyAt { json["windowReadyAt"] = r }
        MainLatency.write(to: &json)
        if let first = windows.first?["console"] { json["console"] = first }
        if let rt = app.plugins?.runtime {
            json["plugins"] = rt.store.records.map { r -> [String: Any] in
                var d: [String: Any] = ["id": r.id, "enabled": r.enabled, "loaded": rt.instances[r.id]?.alive == true]
                if let reason = r.disabledReason(in: rt.language) { d["disabledReason"] = reason }
                return d
            }
        }
        return json
    }

    static func writeDump(_ app: AppController, to path: String) {
        if let data = try? JSONSerialization.data(withJSONObject: dumpObject(app), options: [.prettyPrinted, .sortedKeys]) {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    /// Writes the restored session (what the user would see) and exits without touching the journal.
    static func dump(_ app: AppController) {
        guard let path = dumpPath else { return }
        writeDump(app, to: path)
        exit(0)
    }
}

private extension NSPasteboard {
    // Both are called instead of the original methods, whose names then lead here.
    @objc class func znTestGeneral() -> NSPasteboard { NSPasteboard(name: .general) }
    @objc class func znTestNamed(_ name: NSPasteboard.Name) -> NSPasteboard {
        // The original method.
        znTestNamed(name == .general ? NSPasteboard.Name(TestHooks.env["ZNOTES_TEST_PASTEBOARD"] ?? "") : name)
    }
}

/// How long the UI thread was blocked.
enum MainLatency {
    /// Largest delay of a 20 ms main-queue timer. On a loaded machine the timer itself comes late, by tens of
    /// milliseconds, while the run loop keeps turning: good for finding long blocks only.
    private(set) static var maxMs: Double?
    /// How long an event arriving at a random moment waits for the run loop, on average. The run loop takes events
    /// between its turns, so a wait is the rest of the current turn: long turns count by their square. Short pauses
    /// of a busy machine hardly matter, but a single one of several hundred milliseconds does: if a limit on this
    /// fails once in a while, look at the longest turn first. Sleeping and drawing are not counted (a frame costs nothing for a
    /// covered window and tens of milliseconds without a GPU, whatever the app does in between).
    static var meanWaitMs: Double? { stopped > started ? squares / 2 / (stopped - started) : nil }
    /// Average time of `work()` done on the main thread in between: the speed of this machine and moment. It slows down
    /// together with the app; `meanWaitMs / referenceMs` is comparable between machines and builds.
    static var referenceMs: Double? { ticks > 0 ? reference / ticks : nil }
    private static var longestTurnMs = 0.0
    /// The most processor time the main thread took in one turn, in units of `work()` as fast as it ever was meanwhile:
    /// how much the app does at once, whatever the speed of the machine. Waiting is not in it: neither for a processor
    /// that others keep busy, nor for a disk or a lock.
    static var longestTurnWork: Double? { fastestWork < .infinity ? longestTurnCPU / fastestWork : nil }
    private static var longestTurnCPU = 0.0, fastestWork = Double.infinity
    /// Which turn that was: the step of the script (two, if the next one began in it) and the time since `start()`.
    private(set) static var longestTurnPlace = "none"
    /// The step the script is at. A step that waits stays the current one.
    static var step: String? { didSet { stepNumber += 1 } }
    private static var stepNumber = 0
    /// The longest turn of every step since `start()`, whose own step is the first. A turn in which steps change counts for each of them.
    /// The same script has the same steps in every launch, so launches can be compared step by step.
    private static var longestTurnsOfSteps: [Double] = []
    private static var firstStepNumber = 0

    /// What the current turn spent in `withoutCounting`.
    private static var notCounted = (wall: 0.0, cpu: 0.0)

    /// Work of the test itself in the middle of a turn: the turn is measured as if it took no time.
    static func withoutCounting<T>(_ work: () -> T) -> T {
        let began = now(), cpuBegan = cpuTime()
        defer {
            notCounted.wall += now() - began
            notCounted.cpu += cpuTime() - cpuBegan
        }
        return work()
    }

    private static var running = false
    private static var started = 0.0, stopped = 0.0, squares = 0.0, ticks = 0.0, reference = 0.0
    private static var observers: [CFRunLoopObserver] = []
    private static var names: [String] = []

    static func start() {
        // The same names in the same mixed order every time, ready before the first measurement.
        names = (0..<100).map { "file \($0 * 37 % 100).txt" }
        maxMs = 0
        (squares, ticks, reference, longestTurnMs) = (0, 0, 0, 0)
        (longestTurnCPU, fastestWork, longestTurnPlace) = (0, .infinity, "none")
        (longestTurnsOfSteps, firstStepNumber) = ([], stepNumber)
        started = now()
        stopped = started
        running = true
        measureTurns()
        tick(expected: now() + 20)
    }

    static func stop() {
        running = false
        stopped = now()
        observers.forEach(CFRunLoopObserverInvalidate)
        observers = []
    }

    /// Work happens between two calls of the run loop's observers; AppKit draws in the observers, between ours.
    private static func measureTurns() {
        observers.forEach(CFRunLoopObserverInvalidate)
        var turnStart = now(), cpuStart = cpuTime(), asleep = false, firstStep = step, number = stepNumber
        let all = CFRunLoopActivity.allActivities.rawValue
        observers = [
            CFRunLoopObserverCreateWithHandler(nil, all, true, CFIndex.min) { _, _ in
                guard !asleep else { return }
                let turn = now() - turnStart - notCounted.wall
                squares += turn * turn
                longestTurnMs = max(longestTurnMs, turn)
                let last = stepNumber - firstStepNumber
                while longestTurnsOfSteps.count <= last { longestTurnsOfSteps.append(0) }
                for i in number - firstStepNumber...last { longestTurnsOfSteps[i] = max(longestTurnsOfSteps[i], turn) }
                let cpu = cpuTime() - cpuStart - notCounted.cpu
                guard cpu > longestTurnCPU else { return }
                longestTurnCPU = cpu
                let steps = [firstStep, step == firstStep ? nil : step].compactMap { $0 }.joined(separator: " → ")
                longestTurnPlace = "\(steps.isEmpty ? "" : steps + ", ")\(Int(turnStart - started)) ms after the start"
            },
            CFRunLoopObserverCreateWithHandler(nil, all, true, CFIndex.max) { _, activity in
                notCounted = (0, 0)
                turnStart = now()
                cpuStart = cpuTime()
                firstStep = step
                number = stepNumber
                asleep = activity == .beforeWaiting
            },
        ]
        observers.forEach { CFRunLoopAddObserver(CFRunLoopGetMain(), $0, .commonModes) }
    }

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
    /// Of the calling thread, in milliseconds.
    private static func cpuTime() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }

    private static func tick(expected: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            let fired = now()
            maxMs = max(maxMs ?? 0, fired - expected)
            let cpu = cpuTime()
            work()
            fastestWork = min(fastestWork, cpuTime() - cpu)
            let done = now()
            reference += done - fired
            ticks += 1
            if running { tick(expected: done + 20) }
        }
    }

    /// Sorts 100 names, as the folder tree does. Nearly all of it runs inside macOS, so it takes the same time in a debug and
    /// in an optimized build: a loop of our own would get many times faster with `-O`, and the limits would lose their meaning.
    private static func work() {
        _ = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Adds the measurements to a dump.
    static func write(to json: inout [String: Any]) {
        guard maxMs != nil else { return }
        json["mainLatencyMaxMs"] = maxMs
        json["mainLatencyMeanWaitMs"] = meanWaitMs
        json["mainLatencyReferenceMs"] = referenceMs
        json["mainLatencyLongestTurnMs"] = longestTurnMs
        json["mainLatencyLongestTurnsOfStepsMs"] = longestTurnsOfSteps
        json["mainLatencyLongestTurnWork"] = longestTurnWork
        json["mainLatencyLongestTurnPlace"] = longestTurnPlace
    }
}

/// Time from process start to the first window ready for typing, and memory footprint.
enum LaunchMetrics {
    private static var start: Double = 0
    private static var pluginsReadyMs: Double?

    /// Enabled plugins are loaded (or failed): time from process start.
    static func markPluginsReady() { pluginsReadyMs = (Date().timeIntervalSince1970 - start) * 1000 }

    static func markProcessStart() {
        start = processStartTime() ?? Date().timeIntervalSince1970
    }

    static func processStartTime() -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let tv = info.kp_proc.p_starttime
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
    }

    static func footprintMB(peak: Bool = false) -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(peak ? UInt64(info.ledger_phys_footprint_peak) : info.phys_footprint) / 1_048_576 : -1
    }

    /// When the first window became ready for input (unix time); shells of a restored console start after it.
    private(set) static var readyAt: Double?

    static func reportWhenWindowIsReady(_ window: NSWindow?) {
        window?.displayIfNeeded()
        // The next runloop turn is the first moment the window has been drawn and accepts keystrokes.
        DispatchQueue.main.async {
            readyAt = Date().timeIntervalSince1970
            guard let path = ProcessInfo.processInfo.environment["ZNOTES_LAUNCH_METRICS"] else { return }
            let launchMs = (Date().timeIntervalSince1970 - start) * 1000
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let plugins = pluginsReadyMs.map { String(format: ", \"pluginsReadyMs\": %.1f", $0) } ?? ""
                let json = String(format: "{\"launchMs\": %.1f, \"footprintMB\": %.1f", launchMs, footprintMB()) + plugins + "}\n"
                FileManager.default.createFile(atPath: path, contents: Data(json.utf8))
                if ProcessInfo.processInfo.environment["ZNOTES_EXIT_AFTER_METRICS"] == "1" { exit(0) }
            }
        }
    }
}
