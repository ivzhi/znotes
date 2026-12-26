import AppKit
import QuartzCore
import ZNotesCore

/// Repeats one action of the user in the real window and measures every repetition (scripts/bench-actions.py):
/// - `action`: until the action itself returned;
/// - `drawn`: until the window was laid out and drawn;
/// - `settled`: until the work that the action left for the main queue (syntax colors) was done and drawn too;
/// - `cpu`: CPU time of the whole process until the next repetition;
/// - `paragraphs`: paragraphs laid out in all tabs until the next repetition; does not depend on the load of the machine.
/// Times are in milliseconds.
enum PerfBench {
    /// Returns false when there is no such action or no text to act on.
    static func run(_ name: String, count: Int, intervalMs: Int, text: String?, app: AppController, wc: MainWindowController,
                    output: String?, done: @escaping () -> Void) -> Bool {
        guard wc.activeDocument?.editor != nil, let (prepare, act) = action(name, text: text, app: app, wc: wc) else { return false }
        let pause = Double(intervalMs) / 1000
        var samples: [String: [Double]] = [:]
        func draw() {
            wc.window?.layoutIfNeeded()
            wc.window?.displayIfNeeded()
        }
        func measure(_ i: Int) {
            let cpu = cpuMs(), layouts = InvisiblesLayoutFragment.layouts, start = CACurrentMediaTime()
            func note(_ key: String, _ value: Double) { samples[key, default: []].append(value) }
            func noteTime(_ key: String) { note(key, (CACurrentMediaTime() - start) * 1000) }
            act(i)
            noteTime("action")
            draw()
            noteTime("drawn")
            DispatchQueue.main.async {
                draw()
                noteTime("settled")
                DispatchQueue.main.asyncAfter(deadline: .now() + pause) {
                    note("cpu", cpuMs() - cpu)
                    note("paragraphs", Double(InvisiblesLayoutFragment.layouts - layouts))
                    step(i + 1)
                }
            }
        }
        func step(_ i: Int) {
            guard i < count else {
                write(samples, wc, to: output)
                done()
                return
            }
            guard let prepare else { return measure(i) }
            prepare(i)
            draw()
            DispatchQueue.main.asyncAfter(deadline: .now() + pause) { measure(i) }
        }
        step(0)
        return true
    }

    private typealias Act = (Int) -> Void

    /// The measured action and what has to happen before each repetition of it, unmeasured.
    private static func action(_ name: String, text: String?, app: AppController, wc: MainWindowController) -> (prepare: Act?, act: Act)? {
        func font(_ i: Int) { app.changeFontSize(by: i % 2 == 0 ? 1 : -1) }
        switch name {
        case "idle": return (nil, { _ in })
        case "wrap": return (nil, { _ in app.toggleWrapLines(nil) })
        case "invisibles": return (nil, { _ in app.toggleInvisibles(nil) })
        case "font": return (nil, font)
        case "font-after-invisibles": return ({ _ in app.toggleInvisibles(nil) }, font)
        case "theme":
            return (nil, { i in
                let item = NSMenuItem()
                item.tag = i % 2 == 0 ? 2 : 1
                app.setTheme(item)
            })
        case "text-color", "background-color": // as from the color panel: the setting, settings.json, every tab
            let key = name == "text-color" ? "editorText" : "editorBackground"
            return (nil, { i in
                let color = HexColor(rgb: (name == "text-color" ? 0x101010 : 0xF0F0F0) + UInt32(i % 16))
                app.changeSettings(["light", "dark"].map { (["colors", $0, key], .string(color.string)) })
            })
        case "scroll": // three lines, as one step of a wheel
            return (nil, { _ in
                guard let sv = wc.activeDocument?.editor?.scrollView else { return }
                sv.contentView.scroll(to: NSPoint(x: sv.contentView.bounds.minX, y: sv.contentView.bounds.minY + 48))
                sv.reflectScrolledClipView(sv.contentView)
            })
        case "caret": return (nil, { _ in wc.activeDocument?.editor?.textView.moveDown(nil) })
        case "type":
            let keys = Array("the quick brown fox jumps over the lazy dog ").map(String.init)
            return (nil, { i in
                let key = keys[i % keys.count]
                if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: wc.window?.windowNumber ?? 0, context: nil, characters: key,
                                                charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0) {
                    wc.activeDocument?.editor?.textView.keyDown(with: event)
                }
            })
        case "resize":
            guard let window = wc.window else { return nil }
            let frame = window.frame
            return (nil, { i in
                var f = frame
                f.size.width -= CGFloat((i % 20 + 1) * 10)
                window.setFrame(f, display: true)
            })
        case "tab", "return": // between the last two tabs
            let last = wc.documents.count - 1
            guard last > 0 else { return nil }
            if name == "tab" { return (nil, { i in wc.activate(i % 2 == 0 ? last - 1 : last) }) }
            // Back to the last tab after wrapping was switched in the one before it.
            return ({ _ in
                wc.activate(last - 1)
                app.toggleWrapLines(nil)
            }, { _ in wc.activate(last) })
        case "open": // a new file every time: `text` has a path in every line
            let files = (text ?? "").split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
            guard !files.isEmpty else { return nil }
            return (nil, { i in if i < files.count { app.open([files[i]], in: wc) } })
        default: return nil
        }
    }

    private static func cpuMs() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func ms(_ t: timeval) -> Double { Double(t.tv_sec) * 1000 + Double(t.tv_usec) / 1000 }
        return ms(usage.ru_utime) + ms(usage.ru_stime)
    }

    private static func write(_ samples: [String: [Double]], _ wc: MainWindowController, to output: String?) {
        guard let output else { return }
        var load = [0.0]
        getloadavg(&load, 1)
        let json: [String: Any] = ["samples": samples, "load": load[0],
                                   "textLength": wc.activeDocument?.editor?.textView.text.length ?? 0]
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) else { return }
        FileManager.default.createFile(atPath: output, contents: data)
    }
}
