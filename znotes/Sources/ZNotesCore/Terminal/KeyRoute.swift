import Foundation

public struct KeyModifiers: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let shift = KeyModifiers(rawValue: 1)
    public static let control = KeyModifiers(rawValue: 2)
    public static let option = KeyModifiers(rawValue: 4)
    public static let command = KeyModifiers(rawValue: 8)
    /// Fn / numeric-pad flags that the system adds to F-keys and arrows; they never change the route.
    public static let function = KeyModifiers(rawValue: 16)
}

/// Where a key press goes. One pure function decides for both `sendEvent` and `performKeyEquivalent`.
public enum KeyRoute {
    public enum Route: Equatable, Sendable {
        case togglePanel
        case newConsoleTab
        case openMenu(Int)
        case nextDocumentTab
        case previousDocumentTab
        case closeConsoleTab
        case passThrough
    }

    /// ANSI grave/tilde key, and the ISO key left of "1" (`kVK_ISO_Section`) found on many keyboards.
    public static let graveKeyCodes: Set<UInt16> = [50, 10]
    static let tabKeyCode: UInt16 = 48
    static let f10KeyCode: UInt16 = 109
    static let wKeyCode: UInt16 = 13
    /// F E S V P H → menu index.
    public static let menuLetterKeyCodes: [UInt16: Int] = [3: 0, 14: 1, 1: 2, 9: 3, 35: 4, 4: 5]

    public static func route(keyCode: UInt16, modifiers rawMods: KeyModifiers, focusInTerminal: Bool) -> Route {
        let mods = rawMods.subtracting(.function)
        // ⌃` / ⌃⇧` always belong to the app, whatever has focus.
        if graveKeyCodes.contains(keyCode), mods.contains(.control), !mods.contains(.command), !mods.contains(.option) {
            return mods.contains(.shift) ? .newConsoleTab : .togglePanel
        }
        if focusInTerminal {
            // Only ⌘-equivalents (menu) reach the app; ⌘W closes the console tab instead of the document.
            if keyCode == wKeyCode, mods == [.command] { return .closeConsoleTab }
            return .passThrough
        }
        if keyCode == tabKeyCode, mods.contains(.control), !mods.contains(.command) {
            return mods.contains(.shift) ? .previousDocumentTab : .nextDocumentTab
        }
        if keyCode == f10KeyCode, mods.isEmpty { return .openMenu(0) }
        if mods.isSuperset(of: [.control, .option]), !mods.contains(.command), let i = menuLetterKeyCodes[keyCode] {
            return .openMenu(i)
        }
        return .passThrough
    }

    /// Keys 7, 8 and 9 of the digit row and of the numeric pad (⇧⌘: the list commands).
    static let listDigitKeyCodes: Set<UInt16> = [26, 28, 25, 89, 91, 92]
    static let returnKeyCodes: Set<UInt16> = [36, 76]

    /// Whether the in-window menu may try its key equivalents for this key: with focus in a terminal only ⌘-based ones,
    /// and not those of the list commands, which must not change the document from there.
    public static func menuMayHandleEquivalent(keyCode: UInt16, modifiers: KeyModifiers, focusInTerminal: Bool) -> Bool {
        guard focusInTerminal else { return true }
        let mods = modifiers.subtracting(.function)
        if mods == [.command, .shift], listDigitKeyCodes.contains(keyCode) { return false }
        if mods == [.command], returnKeyCodes.contains(keyCode) { return false }
        return mods.contains(.command)
    }
}
