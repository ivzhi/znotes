import AppKit
import ZNotesCore

extension MenuBuilder {
    static func completionItems() -> [NSMenuItem] {
        let complete = NSMenuItem(title: L("Дополнить слово", "Complete Word"), action: #selector(NSTextView.complete(_:)),
                                  keyEquivalent: "\u{1b}")
        complete.keyEquivalentModifierMask = .option
        let automatic = NSMenuItem(title: L("Дополнять при наборе", "Complete While Typing"),
                                   action: #selector(ZNotesActions.toggleAutoCompletion(_:)), keyEquivalent: "")
        let tags = NSMenuItem(title: L("Закрывать HTML-теги", "Close HTML Tags"),
                              action: #selector(ZNotesActions.toggleHTMLTagClosing(_:)), keyEquivalent: "")
        let surround = NSMenuItem(title: L("Окружать выделение скобками и кавычками", "Surround Selection with Brackets and Quotes"),
                                  action: #selector(ZNotesActions.toggleSurroundSelection(_:)), keyEquivalent: "")
        return [complete, automatic, tags, surround]
    }
}
