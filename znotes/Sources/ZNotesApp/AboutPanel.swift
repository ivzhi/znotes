import AppKit
import ZNotesCore

/// The standard "About" panel of macOS and, under the version, when the app was built.
enum AboutPanel {
    /// scripts/bundle.sh writes it into Info.plist of the app, such as `2026-12-27T09:41:59Z`; an executable without a bundle has none.
    static let buildDateKey = "ZNotesBuildDate"
    static var info: [String: Any] = Bundle.main.infoDictionary ?? [:] // replaced in tests

    static func options(info: [String: Any]) -> [NSApplication.AboutPanelOptionKey: Any] {
        guard let text = info[buildDateKey] as? String, let date = ISO8601DateFormatter().date(from: text) else { return [:] }
        let time = utc(date)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let line = NSAttributedString(string: L("Сборка: \(time) UTC", "Built: \(time) UTC"), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
        ])
        return [.credits: line]
    }

    /// `2026-12-27 09:41` in UTC, whatever the language, the time zone and the calendar of macOS are.
    static func utc(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
}

extension AppController {
    @objc func showAbout(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(options: AboutPanel.options(info: AboutPanel.info))
    }
}
