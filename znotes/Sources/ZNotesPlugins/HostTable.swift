import Darwin
import Foundation
import ZNotesCore
import ZNotesPluginABI

/// The host function table given to every plugin (`ZnHostApiV1`). Each function checks its inputs and never
/// crashes on bad ones: NULL, short structs, invalid UTF-8, ranges outside the text, stale handles, wrong thread.
extension PluginRuntime {
    nonisolated(unsafe) private static var lock = os_unfair_lock()

    static func instance(_ h: ZnPlugin) -> PluginInstance? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return liveInstances[h]
    }

    static func setInstance(_ h: UInt64, _ i: PluginInstance?) {
        os_unfair_lock_lock(&lock)
        liveInstances[h] = i
        os_unfair_lock_unlock(&lock)
    }

    static var isMain: Bool { pthread_main_np() != 0 }

    /// Main-thread call with a live plugin and runtime.
    static func onMain(_ h: ZnPlugin, _ body: (PluginInstance, PluginRuntime) -> ZnStatus) -> ZnStatus {
        guard isMain else { return ZnStatus(ZN_ERR_WRONG_THREAD) }
        guard let inst = instance(h), inst.alive, let rt = inst.runtime else { return ZnStatus(ZN_ERR_STALE) }
        // Host code: a crash here is not written down to the plugin that called it, except while reading or writing
        // the plugin's memory (the helpers below).
        return CrashGuard.host(caller: inst.slot) { body(inst, rt) }
    }

    /// `load`: the function looks at the text, so a tab restored from the session reads its file first.
    static func withDoc(_ h: ZnPlugin, _ d: ZnDoc, load: Bool = true,
                        _ body: (PluginInstance, PluginRuntime, PluginDocument) -> ZnStatus) -> ZnStatus {
        onMain(h) { inst, rt in
            guard let doc = rt.document(d) else { return ZnStatus(ZN_ERR_STALE) }
            if load { doc.pluginLoadIfNeeded() }
            return body(inst, rt, doc)
        }
    }

    /// A UTF-16 range inside the text that does not split a surrogate pair.
    static func validRange(_ r: NSRange, in text: NSString) -> Bool {
        guard r.location >= 0, r.length >= 0, NSMaxRange(r) <= text.length else { return false }
        func splits(_ i: Int) -> Bool {
            guard i > 0, i < text.length else { return false }
            return UTF16.isLeadSurrogate(text.character(at: i - 1)) && UTF16.isTrailSurrogate(text.character(at: i))
        }
        return !splits(r.location) && !splits(NSMaxRange(r))
    }

    static let maxStringBytes = 64 * 1024 * 1024

    /// `ZNOTES_TEST_CRASH_IN_HOST=1`: `log("crash-host")` aborts inside the host (CrashGuard E2E only).
    static let testCrashInHost = ProcessInfo.processInfo.environment["ZNOTES_TEST_CRASH_IN_HOST"] == "1"

    nonisolated(unsafe) static let hostTable: UnsafeMutablePointer<ZnHostApiV1> = {
        let t = UnsafeMutablePointer<ZnHostApiV1>.allocate(capacity: 1)
        var h = ZnHostApiV1()
        h.struct_size = UInt32(MemoryLayout<ZnHostApiV1>.size)
        h.api_version = UInt32(ZN_ABI_VERSION)
        h.draft_revision = UInt32(ZN_ABI_DRAFT_REVISION)

        h.log = { self_, level, msg in
            let inst = instance(self_)
            CrashGuard.host(caller: inst?.slot ?? 0) {
                let id = inst?.id ?? "?"
                let text = string(msg) ?? "<invalid UTF-8>"
                // E2E of CrashGuard: the host itself crashes inside a call from a plugin (the plugin is not to blame).
                if text == "crash-host", testCrashInHost { abort() }
                FileHandle.standardError.write(Data("[plugin \(id)] \(["debug", "info", "warn", "error"][Int(min(level, 3))]): \(text)\n".utf8))
            }
        }
        h.report_error = { self_, msg in
            let message = string(msg).map { LMessage(verbatim: $0) }
                ?? LMessage("сообщение плагина не в UTF-8", "the message of the plugin is not in UTF-8")
            let apply = {
                guard let inst = instance(self_), inst.alive else { return }
                inst.pendingError = message
                // Outside a call (e.g. from a timer the plugin owns) disable right away.
                if inst.callDepth == 0, let rt = inst.runtime { rt.callPlugin(inst) { ZnStatus(ZN_OK) } }
            }
            if isMain { apply() } else { DispatchQueue.main.async(execute: apply) }
        }
        h.post_to_main = { self_, fn, data, drop in
            guard let fn else { return ZnStatus(ZN_ERR_INVALID_ARG) }
            guard let inst = instance(self_), inst.alive else {
                drop?(data)
                return ZnStatus(ZN_ERR_STALE)
            }
            let schedule = {
                guard inst.alive else { CrashGuard.plugin(inst.slot) { drop?(data) }; return }
                let id = inst.nextPost
                inst.nextPost += 1
                inst.pendingPosts[id] = (fn, data, drop)
                DispatchQueue.main.async {
                    guard let p = inst.pendingPosts.removeValue(forKey: id) else { return } // dropped on disable
                    if inst.alive, let rt = inst.runtime { rt.callPlugin(inst) { p.fn(p.data); return ZnStatus(ZN_OK) } }
                    else { CrashGuard.plugin(inst.slot) { p.drop?(p.data) } }
                }
            }
            if isMain { schedule() } else { DispatchQueue.main.async(execute: schedule) }
            return ZnStatus(ZN_OK)
        }
        h.has_capability = { name in
            guard let n = string(name) else { return false }
            return PluginRuntime.hostCapabilities.contains(n)
        }
        h.buf_free = { p in free(p) }

        h.active_doc = { self_, out in
            onMain(self_) { _, rt in
                guard let out else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                writeOut(rt.ui?.pluginActiveDocument().map { rt.handle(for: $0) } ?? 0, to: out)
                return ZnStatus(ZN_OK)
            }
        }
        h.doc_info = { self_, d, out in
            withDoc(self_, d) { _, _, doc in
                guard let out else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                let cap = Int(structSize(out))
                guard cap >= MemoryLayout<ZnDocInfo>.offset(of: \ZnDocInfo.path)! else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                var info = ZnDocInfo()
                info.length = UInt32(doc.pluginText.length)
                info.rev = doc.pluginRevision
                info.dirty = doc.pluginIsDirty
                info.has_path = doc.pluginFilePath != nil
                if cap >= MemoryLayout<ZnDocInfo>.offset(of: \ZnDocInfo.path)! + MemoryLayout<ZnBuf>.size { info.path = makeBuf(Array((doc.pluginFilePath ?? "").utf8)) }
                writeSized(info, to: UnsafeMutableRawPointer(out))
                return ZnStatus(ZN_OK)
            }
        }
        h.doc_text = { self_, d, range, out in
            withDoc(self_, d) { _, _, doc in
                guard let out else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                let text = doc.pluginText
                let r = NSRange(location: Int(range.start), length: Int(range.len))
                guard validRange(r, in: text) else { return ZnStatus(ZN_ERR_OUT_OF_RANGE) }
                writeOut(makeBuf(Array(text.substring(with: r).utf8)), to: out)
                return ZnStatus(ZN_OK)
            }
        }
        h.apply_edits = { self_, d, baseRev, edits, undo in
            withDoc(self_, d) { _, rt, doc in rt.applyEdits(doc, baseRev: baseRev, edits: edits, undoName: undo) }
        }
        h.get_selection = { self_, d, out in
            withDoc(self_, d) { _, _, doc in
                guard let out, structSize(out) >= UInt32(MemoryLayout<ZnSelection>.offset(of: \ZnSelection.block)!) else {
                    return ZnStatus(ZN_ERR_INVALID_ARG)
                }
                let sel = doc.pluginSelection()
                var s = ZnSelection()
                s.kind = sel.kind.rawValue
                let n = sel.ranges.count
                let p = malloc(max(1, n * MemoryLayout<ZnRange>.stride))!.assumingMemoryBound(to: ZnRange.self)
                for (i, r) in sel.ranges.enumerated() { p[i] = ZnRange(start: UInt32(r.location), len: UInt32(r.length)) }
                s.ranges = ZnArray(ptr: UnsafeRawPointer(p), n: n, elem_size: MemoryLayout<ZnRange>.stride)
                if let b = sel.block {
                    s.block = ZnBlockRect(anchor_line: UInt32(b.anchorLine), anchor_vcol: UInt32(b.anchorColumn),
                                          head_line: UInt32(b.headLine), head_vcol: UInt32(b.headColumn))
                }
                writeSized(s, to: UnsafeMutableRawPointer(out))
                return ZnStatus(ZN_OK)
            }
        }
        h.set_selection = { self_, d, sel in
            withDoc(self_, d) { _, _, doc in
                guard let s = readSized(sel, minSize: MemoryLayout<ZnSelection>.offset(of: \ZnSelection.block)!, as: ZnSelection.self) else {
                    return ZnStatus(ZN_ERR_INVALID_ARG)
                }
                switch s.kind {
                case UInt32(ZN_SEL_LINEAR.rawValue), UInt32(ZN_SEL_MULTI.rawValue): break
                case UInt32(ZN_SEL_BLOCK.rawValue): return ZnStatus(ZN_ERR_UNSUPPORTED) // capability "selection.block"
                default: return ZnStatus(ZN_ERR_INVALID_ARG)
                }
                guard let ranges = readArray(s.ranges, minElem: MemoryLayout<ZnRange>.size, as: ZnRange.self), !ranges.isEmpty else {
                    return ZnStatus(ZN_ERR_INVALID_ARG)
                }
                let text = doc.pluginText
                let rs = ranges.map { NSRange(location: Int($0.start), length: Int($0.len)) }
                guard rs.allSatisfy({ validRange($0, in: text) }) else { return ZnStatus(ZN_ERR_OUT_OF_RANGE) }
                doc.pluginSetSelection(s.kind == UInt32(ZN_SEL_LINEAR.rawValue) ? [rs[0]] : rs)
                return ZnStatus(ZN_OK)
            }
        }
        h.doc_state_get = { self_, d, out in
            withDoc(self_, d, load: false) { inst, rt, doc in
                guard let out else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                let b64 = rt.tabStates[doc.pluginDocumentID]?[inst.id]?.docState
                writeOut(makeBuf(Array(b64.flatMap { Data(base64Encoded: $0) } ?? Data())), to: out)
                return ZnStatus(ZN_OK)
            }
        }
        h.doc_state_set = { self_, d, bytes in
            withDoc(self_, d, load: false) { inst, rt, doc in
                guard bytes.len == 0 || bytes.ptr != nil else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                guard bytes.len <= Int(ZN_DOC_STATE_MAX) else { return ZnStatus(ZN_ERR_TOO_LARGE) }
                let data = readBytes(bytes)
                rt.setDocState(doc, inst.id, data)
                return ZnStatus(ZN_OK)
            }
        }
        h.register_command = { self_, desc in
            onMain(self_) { inst, rt in rt.registerCommand(inst, desc) }
        }
        h.unregister_command = { self_, id in
            onMain(self_) { inst, rt in
                guard let id = string(id) else { return ZnStatus(ZN_ERR_INVALID_UTF8) }
                guard rt.commands.unregister(pluginID: inst.id, id: id) else { return ZnStatus(ZN_ERR_NOT_FOUND) }
                rt.ui?.pluginUIChanged()
                return ZnStatus(ZN_OK)
            }
        }
        h.set_toolbar = { self_, d, items in
            onMain(self_) { inst, rt in rt.setToolbar(inst, d, items) }
        }
        h.set_toolbar_item_state = { self_, d, itemID, state in
            onMain(self_) { inst, rt in
                guard let id = string(itemID) else { return ZnStatus(ZN_ERR_INVALID_UTF8) }
                if d != 0, rt.document(d) == nil { return ZnStatus(ZN_ERR_STALE) }
                var found = false
                for key in [d, 0] {
                    guard var list = inst.toolbars[key] else { continue }
                    for i in list.indices where list[i].id == id { list[i].state = state; found = true }
                    inst.toolbars[key] = list
                }
                guard found else { return ZnStatus(ZN_ERR_NOT_FOUND) }
                rt.ui?.pluginToolbarsChanged()
                return ZnStatus(ZN_OK)
            }
        }
        h.visible_range = { self_, d, out in
            withDoc(self_, d) { _, rt, doc in
                guard let out else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                let visible = doc.pluginVisibleRange(), r = visible ?? NSRange(location: 0, length: 0)
                rt.visibleRangeRead(doc, visible)
                writeOut(ZnRange(start: UInt32(r.location), len: UInt32(r.length)), to: out)
                return ZnStatus(ZN_OK)
            }
        }
        h.scroll_to = { self_, d, offset, align in
            withDoc(self_, d) { _, _, doc in
                guard Int(offset) <= doc.pluginText.length else { return ZnStatus(ZN_ERR_OUT_OF_RANGE) }
                doc.pluginScroll(to: Int(offset), center: align == 1)
                return ZnStatus(ZN_OK)
            }
        }
        h.panel_create = { self_, d, desc, out in
            withDoc(self_, d, load: false) { inst, rt, doc in rt.createPanel(inst, doc, desc, out) }
        }
        h.panel_native_view = { self_, p in
            var view: UnsafeMutableRawPointer?
            _ = onMain(self_) { inst, rt in
                guard let panel = rt.panel(p, of: inst) else { return ZnStatus(ZN_ERR_STALE) }
                view = rt.nativeView(panel).map { Unmanaged.passUnretained($0).toOpaque() }
                return ZnStatus(ZN_OK)
            }
            return view
        }
        h.panel_set_visible = { self_, p, visible in
            onMain(self_) { inst, rt in
                guard let panel = rt.panel(p, of: inst) else { return ZnStatus(ZN_ERR_STALE) }
                rt.setPanelVisible(panel, visible)
                return ZnStatus(ZN_OK)
            }
        }
        h.panel_destroy = { self_, p in
            onMain(self_) { inst, rt in
                guard let panel = rt.panel(p, of: inst) else { return ZnStatus(ZN_ERR_STALE) }
                rt.destroyPanel(panel)
                return ZnStatus(ZN_OK)
            }
        }
        h.set_decorations = { self_, d, rev, layer, decorations in
            withDoc(self_, d) { inst, rt, doc in rt.setDecorations(inst, doc, rev: rev, layer: layer, decorations) }
        }
        h.clear_decorations = { self_, d, layer in
            withDoc(self_, d, load: false) { inst, rt, doc in rt.clearDecorations(inst, doc, layer: layer) }
        }
        h.table_cursor_get = { self_, d, out in
            withDoc(self_, d) { inst, _, doc in
                let minSize = MemoryLayout<ZnTableCursor>.offset(of: \ZnTableCursor.deco_id)! + MemoryLayout<UInt64>.size
                guard let out, structSize(out) >= UInt32(minSize) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                guard let cursor = doc.pluginTableCursor(), cursor.table.layer.plugin == inst.id else { return ZnStatus(ZN_ERR_NOT_FOUND) }
                var c = ZnTableCursor()
                (c.row, c.column) = (UInt32(cursor.row), UInt32(cursor.column))
                (c.rows, c.columns) = (UInt32(cursor.rows), UInt32(cursor.columns))
                c.deco_id = cursor.table.id
                writeSized(c, to: UnsafeMutableRawPointer(out))
                return ZnStatus(ZN_OK)
            }
        }
        h.table_cursor_set = { self_, d, row, column in
            withDoc(self_, d) { inst, _, doc in
                ZnStatus(doc.pluginSetTableCursor(row: Int(row), column: Int(column), plugin: inst.id) ? ZN_OK : ZN_ERR_NOT_FOUND)
            }
        }
        h.set_text_column = { self_, d, on in
            withDoc(self_, d, load: false) { inst, rt, doc in
                // Nothing would ever take it back from a plugin that is not attached.
                guard rt.isTold(inst, doc), !inst.stopping else { return ZnStatus(ZN_ERR_STALE) }
                doc.pluginSetTextColumn(on, plugin: inst.id)
                return ZnStatus(ZN_OK)
            }
        }
        h.set_status = { self_, d, text in
            withDoc(self_, d, load: false) { inst, rt, doc in
                guard text.len <= Int(ZN_STATUS_MAX) else { return ZnStatus(ZN_ERR_TOO_LARGE) }
                guard let s = string(text) else { return ZnStatus(ZN_ERR_INVALID_UTF8) }
                // As with the column: nothing would ever remove it.
                guard rt.isTold(inst, doc), !inst.stopping else { return ZnStatus(ZN_ERR_STALE) }
                rt.setStatus(inst, doc, s.oneLine(limit: Int(ZN_STATUS_MAX)))
                return ZnStatus(ZN_OK)
            }
        }
        h.run_host_command = { self_, d, baseRev, id, target in
            withDoc(self_, d) { inst, rt, doc in rt.runHostCommand(inst, doc, baseRev: baseRev, id: id, target: target) }
        }

        h.setting_bool = { self_, key, out in
            setting(self_, key, .bool) { v in
                guard let b = v.boolValue else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                if let out { writeOut(b, to: out) }
                return ZnStatus(ZN_OK)
            }
        }
        h.setting_int = { self_, key, out in
            setting(self_, key, .int) { v in
                // 1e300, NaN or ±inf in settings.json do not fit int64_t: an error, not a trap.
                guard let n = v.doubleValue, let i = Int64(exactly: n.rounded(.towardZero)) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                if let out { writeOut(i, to: out) }
                return ZnStatus(ZN_OK)
            }
        }
        h.setting_double = { self_, key, out in
            setting(self_, key, .double) { v in
                guard let n = v.doubleValue else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                if let out { writeOut(n, to: out) }
                return ZnStatus(ZN_OK)
            }
        }
        h.setting_string = { self_, key, out in
            setting(self_, key, .string) { v in
                guard let s = v.stringValue, let out else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                writeOut(makeBuf(Array(s.utf8)), to: out)
                return ZnStatus(ZN_OK)
            }
        }
        h.translate = { self_, en, out in
            onMain(self_) { inst, rt in
                guard let out else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                guard let en = string(en) else { return ZnStatus(ZN_ERR_INVALID_UTF8) }
                guard let text = rt.translation(of: en, pluginID: inst.id, builtin: inst.builtin) else { return ZnStatus(ZN_ERR_NOT_FOUND) }
                writeOut(makeBuf(Array(text.utf8)), to: out)
                return ZnStatus(ZN_OK)
            }
        }
        t.initialize(to: h)
        return t
    }()

    nonisolated(unsafe) static var hostCapabilities: Set<String> = ["panels", "host.settings", "decorations", "decorations.widget.table",
                                                               "decorations.widget.table.cursor", "decorations.widget.below", "host.commands", "editor.text_column",
                                                               "decorations.style.script", "decorations.widget.text",
                                                               "decorations.color.alerts", "decorations.layout",
                                                               "decorations.layout.hang", "decorations.syntax", "panels.cover", "status", "commands.any_tab"]

    static func setting(_ h: ZnPlugin, _ key: ZnStr, _ kind: PluginManifest.Setting.Kind, _ body: (JSONValue) -> ZnStatus) -> ZnStatus {
        onMain(h) { inst, rt in
            guard let k = string(key) else { return ZnStatus(ZN_ERR_INVALID_UTF8) }
            if k.hasPrefix(PluginManifest.hostSettingPrefix) {
                guard let v = rt.hostSetting(k, for: inst) else { return ZnStatus(ZN_ERR_NOT_FOUND) }
                guard kind == v.kind else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                return body(v.value)
            }
            guard let decl = inst.manifest.settings.first(where: { $0.key == k }) else { return ZnStatus(ZN_ERR_NOT_FOUND) }
            guard decl.type == kind || (decl.type == .int && kind == .double) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
            let user = rt.ui?.pluginSettingValue(pluginID: inst.id, key: k)
            let typed: JSONValue? = {
                guard let user else { return nil }
                switch kind {
                case .bool: return user.boolValue != nil ? user : nil
                case .int, .double: return user.doubleValue != nil ? user : nil
                case .string: return user.stringValue != nil ? user : nil
                }
            }()
            guard let v = typed ?? decl.default else { return ZnStatus(ZN_ERR_NOT_FOUND) }
            return body(v)
        }
    }

    /// Keys every plugin may read (capability "host.settings"): what znotes knows and a manifest cannot declare.
    func hostSetting(_ key: String, for inst: PluginInstance) -> (kind: PluginManifest.Setting.Kind, value: JSONValue)? {
        switch key {
        case "host.editor_font_size": return ui.map { (.double, .number($0.pluginEditorFontSize())) }
        case "host.text_margin": return ui.map { (.double, .number($0.pluginTextMargin())) }
        case "host.text_column_unit": return ui.map { (.string, .string($0.pluginTextColumn()?.unit ?? "none")) }
        // Without a limit there is no number: 0.
        case "host.text_column": return ui.map { (.double, .number($0.pluginTextColumn()?.value ?? 0)) }
        case "host.language": return (.string, .string(language.code))
        case "host.data_dir": return store.makeDataDirectory(inst.id).map { (.string, .string($0.path)) }
        default: return nil
        }
    }

    // MARK: Larger host functions

    func applyEdits(_ doc: PluginDocument, baseRev: UInt64, edits: ZnArray, undoName: ZnStr) -> ZnStatus {
        guard let raw = readArray(edits, minElem: Self.minEditSize, as: ZnEdit.self) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
        guard let undo = string(undoName) else { return ZnStatus(ZN_ERR_INVALID_UTF8) }
        guard baseRev == doc.pluginRevision else { return ZnStatus(ZN_ERR_STALE_REV) }
        let text = doc.pluginText
        var list: [(range: NSRange, text: String, order: Int)] = []
        for (i, e) in raw.enumerated() {
            let r = NSRange(location: Int(e.range.start), length: Int(e.range.len))
            guard Self.validRange(r, in: text) else { return ZnStatus(ZN_ERR_OUT_OF_RANGE) }
            guard e.text.len <= Self.maxStringBytes else { return ZnStatus(ZN_ERR_TOO_LARGE) }
            guard let s = string(e.text) else { return e.text.ptr == nil ? ZnStatus(ZN_ERR_INVALID_ARG) : ZnStatus(ZN_ERR_INVALID_UTF8) }
            list.append((r, s, i))
        }
        guard !list.isEmpty else { return ZnStatus(ZN_OK) }
        // Stable sort by start; at one start insertions go before a replacement whatever the array order, and
        // insertions keep the order of the array.
        list.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            if ($0.range.length == 0) != ($1.range.length == 0) { return $0.range.length == 0 }
            return $0.order < $1.order
        }
        for (a, b) in zip(list, list.dropFirst()) where NSMaxRange(a.range) > b.range.location {
            return ZnStatus(ZN_ERR_OVERLAP)
        }
        // Edits starting at the same point (insertions, then at most one replacement) become one edit.
        var merged: [(range: NSRange, text: String)] = []
        for e in list {
            if let last = merged.last, last.range.location == e.range.location, last.range.length == 0 {
                merged[merged.count - 1] = (e.range, last.text + e.text)
            } else {
                merged.append((e.range, e.text))
            }
        }
        doc.pluginApply(merged, undoName: undo.isEmpty ? L("Правка плагина", "Plugin Edit") : undo)
        return ZnStatus(ZN_OK)
    }

    func setDocState(_ doc: PluginDocument, _ plugin: String, _ data: Data) {
        var s = tabStates[doc.pluginDocumentID]?[plugin] ?? TabPluginState()
        s.docState = data.isEmpty ? nil : data.base64EncodedString()
        setTabState(doc.pluginDocumentID, plugin, s)
        onTabStateChange?()
    }

    func registerCommand(_ inst: PluginInstance, _ p: UnsafePointer<ZnCommandDesc>?) -> ZnStatus {
        let minSize = MemoryLayout<ZnCommandDesc>.offset(of: \ZnCommandDesc.shortcut)! + MemoryLayout<ZnStr>.size
        guard let d = readSized(p, minSize: minSize, as: ZnCommandDesc.self) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
        guard let id = string(d.id), let ru = string(d.title_ru), let en = string(d.title_en), let sc = string(d.shortcut) else {
            return ZnStatus(ZN_ERR_INVALID_UTF8)
        }
        guard !id.isEmpty, id.count <= 128, !id.contains(":"), !(ru.isEmpty && en.isEmpty) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
        var shortcut: Shortcut?
        if !sc.isEmpty {
            guard let s = Shortcut(parsing: sc) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
            shortcut = s
        }
        // One title of the two: the plugin has chosen the text itself, it is shown in every language.
        let title: LocalizedText = ru.isEmpty ? .single(en) : en.isEmpty ? .single(ru) : LocalizedText(ru: ru, en: en)
        let outcome = commands.register(PluginCommand(pluginID: inst.id, id: id, title: title, requestedShortcut: shortcut, shortcut: nil,
                                                      anyTab: d.flags & UInt32(ZN_CMD_ANY_TAB) != 0))
        ui?.pluginUIChanged()
        switch outcome {
        // A taken shortcut is not an error: the command is in the menu without it, the manager shows the conflict.
        case .registered, .registeredWithoutShortcut: return ZnStatus(ZN_OK)
        case .duplicateID: return ZnStatus(ZN_ERR_CONFLICT)
        }
    }

    func setToolbar(_ inst: PluginInstance, _ d: ZnDoc, _ items: ZnArray) -> ZnStatus {
        if d != 0, document(d) == nil { return ZnStatus(ZN_ERR_STALE) }
        let minElem = MemoryLayout<ZnToolbarItem>.offset(of: \ZnToolbarItem.command_id)! + MemoryLayout<ZnStr>.size
        guard let raw = readArray(items, minElem: minElem, as: ZnToolbarItem.self) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
        var out: [PluginToolbarItem] = []
        for it in raw {
            guard let kind = PluginToolbarItem.Kind(rawValue: it.kind) else { continue } // unknown kinds are ignored
            guard let id = string(it.id), let title = string(it.title), let symbol = string(it.symbol), let cmd = string(it.command_id) else {
                return ZnStatus(ZN_ERR_INVALID_UTF8)
            }
            var options: [String] = []
            if kind == .dropdown {
                guard let opts = readArray(it.options, minElem: MemoryLayout<ZnStr>.size, as: ZnStr.self) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                for o in opts {
                    guard let s = string(o) else { return ZnStatus(ZN_ERR_INVALID_UTF8) }
                    options.append(s)
                }
            }
            out.append(PluginToolbarItem(pluginID: inst.id, kind: kind, state: it.state, id: id, title: title, symbol: symbol,
                                         commandID: cmd, options: options))
        }
        inst.toolbars[d] = out.isEmpty ? nil : out
        ui?.pluginToolbarsChanged()
        return ZnStatus(ZN_OK)
    }
}
