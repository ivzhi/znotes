import AppKit
import QuartzCore

/// Measures typing latency: for every keystroke, the time from the key reaching the text view to the window being
/// redrawn (status bar included; with `isDecorated` it also counts the keys that were drawn together with the decorations
/// of plugins made for that very text), plus main-thread stalls (a 4 ms heartbeat that reports how late it fired) during the whole run.
enum TypingBench {
    static func run(_ tv: NSTextView, window: NSWindow?, count: Int, at: Double, intervalMs: Int,
                    command: String? = nil, text: String? = nil, isDecorated: @escaping () -> Bool = { false }, output: String?, done: @escaping () -> Void) {
        let len = tv.textStorage?.length ?? 0
        if at >= 0 { // a negative position keeps the current selection (e.g. a block)
            let caret = max(0, min(len, Int(Double(len) * at)))
            tv.setSelectedRange(NSRange(location: caret, length: 0))
        }
        tv.scrollRangeToVisible(tv.selectedRange())
        window?.displayIfNeeded()

        var latencies: [Double] = []
        var stalls: [Double] = []
        var decorated = 0
        /// Stalls longer than a frame: the number of the keystroke before them and the length.
        var slow: [[Double]] = []
        var last = CACurrentMediaTime()
        let heartbeat = Timer(timeInterval: 0.004, repeats: true) { _ in
            let now = CACurrentMediaTime()
            stalls.append((now - last) * 1000)
            if now - last > 0.016 { slow.append([Double(latencies.count), (now - last) * 1000]) }
            last = now
        }
        RunLoop.main.add(heartbeat, forMode: .common)
        let chars = Array(text ?? "the quick brown fox jumps over the lazy dog ")
        func step(_ i: Int) {
            guard i < count else {
                heartbeat.invalidate()
                report(latencies, stalls, slow, decorated: decorated, len: len, output: output)
                done()
                return
            }
            let t0 = CACurrentMediaTime()
            let key = String(chars[i % chars.count])
            // In a cell of a table its editor has the focus.
            let tv = window?.firstResponder as? TableCellEditor ?? tv
            if let command { // e.g. insertTab: instead of a character
                tv.doCommand(by: Selector(command))
            } else if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: window?.windowNumber ?? 0, context: nil, characters: key,
                                            charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0) {
                tv.keyDown(with: event)
            }
            window?.displayIfNeeded()
            latencies.append((CACurrentMediaTime() - t0) * 1000)
            if isDecorated() { decorated += 1 }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(intervalMs) / 1000) { step(i + 1) }
        }
        step(0)
    }

    private static func report(_ lat: [Double], _ stalls: [Double], _ slow: [[Double]], decorated: Int, len: Int, output: String?) {
        func pct(_ a: [Double], _ p: Double) -> Double {
            guard !a.isEmpty else { return 0 }
            let s = a.sorted()
            return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
        }
        let json: [String: Any] = [
            "textLength": len,
            "keystrokes": lat.count, "keysDrawnWithDecorations": decorated,
            "latencyMedianMs": pct(lat, 0.5), "latencyP95Ms": pct(lat, 0.95), "latencyMaxMs": lat.max() ?? 0,
            "heartbeatMaxGapMs": stalls.max() ?? 0, "heartbeatP99GapMs": pct(stalls, 0.99),
            "stallsOver16Ms": slow,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        if let output { FileManager.default.createFile(atPath: output, contents: data) }
        else { FileHandle.standardError.write(data) }
    }
}
