import Foundation

/// A keyboard shortcut: lowercase key ("u", "f5", "up") and modifiers.
public struct Shortcut: Hashable, Sendable, CustomStringConvertible {
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1)
        public static let shift = Modifiers(rawValue: 2)
        public static let option = Modifiers(rawValue: 4)
        public static let control = Modifiers(rawValue: 8)
    }

    public var key: String
    public var modifiers: Modifiers

    public init(key: String, modifiers: Modifiers) {
        self.key = key.lowercased()
        self.modifiers = modifiers
    }

    /// Parses "ctrl+cmd+u", "cmd+shift+k", "opt+f5". Returns nil for an unknown token or no key.
    public init?(parsing s: String) {
        var mods: Modifiers = []
        var key: String?
        for raw in s.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch raw {
            case "cmd", "command", "⌘": mods.insert(.command)
            case "shift", "⇧": mods.insert(.shift)
            case "opt", "option", "alt", "⌥": mods.insert(.option)
            case "ctrl", "control", "⌃": mods.insert(.control)
            default:
                guard key == nil, !raw.isEmpty else { return nil }
                guard raw.count == 1 || Self.namedKeys.contains(raw) else { return nil }
                key = raw
            }
        }
        guard let key, !mods.isEmpty || key.hasPrefix("f") && key.count > 1 else { return nil }
        self.init(key: key, modifiers: mods)
    }

    public static let namedKeys: Set<String> = Set(["up", "down", "left", "right", "tab", "space", "return", "delete", "escape",
                                                "home", "end", "pageup", "pagedown"])
        .union((1...20).map { "f\($0)" })

    public var description: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        return s + key.uppercased()
    }
}

/// A command a plugin registered.
public struct PluginCommand: Equatable, Sendable {
    public var pluginID: String
    public var id: String
    public var title: LocalizedText
    /// Requested shortcut, and whether it was granted.
    public var requestedShortcut: Shortcut?
    public var shortcut: Shortcut?
    /// Also works in tabs the plugin is not attached to (`ZN_CMD_ANY_TAB`).
    public var anyTab = false
}

/// Commands of all plugins, and who owns which shortcut.
///
/// A shortcut of the host's menus is never given to a plugin. Between plugins the first registration wins
/// (plugins are loaded in `id` order); the loser's command is registered without the shortcut and the conflict is
/// listed for the plugin manager.
public final class CommandRegistry {
    public enum Outcome: Equatable { case registered, registeredWithoutShortcut(conflictWith: String), duplicateID }

    public private(set) var commands: [PluginCommand] = []
    /// Shortcuts of the host's own menus.
    public var reserved: Set<Shortcut> = []
    public static let hostOwner = "znotes"

    public init() {}

    @discardableResult
    public func register(_ c: PluginCommand) -> Outcome {
        guard !commands.contains(where: { $0.pluginID == c.pluginID && $0.id == c.id }) else { return .duplicateID }
        var c = c
        c.shortcut = nil
        var outcome = Outcome.registered
        if let s = c.requestedShortcut {
            if reserved.contains(s) {
                outcome = .registeredWithoutShortcut(conflictWith: Self.hostOwner)
            } else if let owner = commands.first(where: { $0.shortcut == s }) {
                outcome = .registeredWithoutShortcut(conflictWith: owner.pluginID)
            } else {
                c.shortcut = s
            }
        }
        commands.append(c)
        return outcome
    }

    public func unregister(pluginID: String, id: String) -> Bool {
        guard let i = commands.firstIndex(where: { $0.pluginID == pluginID && $0.id == id }) else { return false }
        commands.remove(at: i)
        return true
    }

    public func removeAll(pluginID: String) { commands.removeAll { $0.pluginID == pluginID } }

    public func commands(of pluginID: String) -> [PluginCommand] { commands.filter { $0.pluginID == pluginID } }

    public func command(for shortcut: Shortcut) -> PluginCommand? { commands.first { $0.shortcut == shortcut } }

    /// Commands whose shortcut was refused, with who holds it.
    public func conflicts(of pluginID: String) -> [(command: PluginCommand, owner: String)] {
        commands(of: pluginID).compactMap { c in
            guard let s = c.requestedShortcut, c.shortcut == nil else { return nil }
            if reserved.contains(s) { return (c, Self.hostOwner) }
            return commands.first(where: { $0.shortcut == s }).map { (c, $0.pluginID) }
        }
    }
}
