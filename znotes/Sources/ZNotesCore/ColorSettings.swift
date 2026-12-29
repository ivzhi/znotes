import Foundation

/// An opaque sRGB color written as `#RRGGBB` in settings.json.
public struct HexColor: Equatable, Hashable, Sendable {
    public var red, green, blue: UInt8

    /// nil unless the string is `#` and six hex digits.
    public init?(_ string: String) {
        let digits = string.utf8.dropFirst()
        guard string.utf8.first == UInt8(ascii: "#"), digits.count == 6,
              digits.allSatisfy({ isxdigit(Int32($0)) != 0 }), let v = UInt32(string.dropFirst(), radix: 16) else { return nil }
        self.init(rgb: v)
    }

    public init(rgb: UInt32) {
        red = UInt8(rgb >> 16 & 0xFF)
        green = UInt8(rgb >> 8 & 0xFF)
        blue = UInt8(rgb & 0xFF)
    }

    public var string: String { String(format: "#%02X%02X%02X", red, green, blue) }

    /// Text with less contrast is hard to read (WCAG AA).
    public static let readableContrast = 4.5

    /// WCAG contrast ratio, 1…21.
    public func contrast(with other: HexColor) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// `self` (with this opacity) over `background`, moved toward it until their contrast is at most `limit`; the hue stays.
    /// A color that is already that close to the background stays as it is.
    public func softened(opacity: Double = 1, on background: HexColor, contrast limit: Double) -> HexColor {
        func mix(_ share: Double) -> HexColor {
            func channel(_ from: UInt8, _ to: UInt8) -> UInt8 { UInt8((Double(from) + (Double(to) - Double(from)) * share).rounded()) }
            var c = self
            c.red = channel(background.red, red)
            c.green = channel(background.green, green)
            c.blue = channel(background.blue, blue)
            return c
        }
        var low = 0.0, high = min(max(opacity, 0), 1)
        guard mix(high).contrast(with: background) > limit else { return mix(high) }
        for _ in 0..<12 { // finer than one step of a channel
            let middle = (low + high) / 2
            if mix(middle).contrast(with: background) <= limit { low = middle } else { high = middle }
        }
        return mix(low)
    }

    /// How much of `self` over `background` gives this contrast between the two. `most`, when even that much gives less.
    public func opacity(on background: HexColor, contrast wanted: Double, atMost most: Double = 1) -> Double {
        func contrast(_ share: Double) -> Double {
            func channel(_ from: UInt8, _ to: UInt8) -> Double { Double(from) + (Double(to) - Double(from)) * share }
            let mixed = Self.luminance(channel(background.red, red), channel(background.green, green), channel(background.blue, blue))
            return (max(mixed, background.luminance) + 0.05) / (min(mixed, background.luminance) + 0.05)
        }
        guard contrast(most) > wanted else { return most }
        var low = 0.0, high = most
        for _ in 0..<16 {
            let middle = (low + high) / 2
            if contrast(middle) < wanted { low = middle } else { high = middle }
        }
        return high
    }

    /// Dark letters read on it better than light ones.
    public var isLight: Bool { contrast(with: HexColor(rgb: 0)) > contrast(with: HexColor(rgb: 0xFFFFFF)) }

    private var luminance: Double { Self.luminance(Double(red), Double(green), Double(blue)) }

    /// Of channels from 0 to 255.
    private static func luminance(_ red: Double, _ green: Double, _ blue: Double) -> Double {
        func linear(_ v: Double) -> Double {
            let c = v / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}

/// Colors of one theme.
public struct ThemeColors: Equatable, Sendable {
    public var editorBackground: HexColor
    public var editorText: HexColor
    public var terminalBackground: HexColor
    public var terminalText: HexColor
    /// ANSI colors 0–15: black, red, green, yellow, blue, magenta, cyan, white, then the bright ones.
    public var terminalAnsi: [HexColor]

    /// White editor, Solarized Light terminal background, Atom One Light text, VS Code Light ANSI colors
    /// (yellow, cyan and the bright ones darkened until they read on the cream background).
    public static let light = ThemeColors(
        editorBackground: HexColor(rgb: 0xFFFFFF), editorText: HexColor(rgb: 0x000000),
        terminalBackground: HexColor(rgb: 0xFDF6E3), terminalText: HexColor(rgb: 0x383A42),
        terminalAnsi: [0x000000, 0xCD3131, 0x107C10, 0x806600, 0x0451A5, 0xBC05BC, 0x05748F, 0x555555,
                       0x666666, 0xD22B2B, 0x12801A, 0x8A6D00, 0x0B62C4, 0xC022C0, 0x047A94, 0x737373].map(HexColor.init(rgb:)))

    /// Nord editor, Atom One Dark terminal.
    public static let dark = ThemeColors(
        editorBackground: HexColor(rgb: 0x2E3440), editorText: HexColor(rgb: 0xD8DEE9),
        terminalBackground: HexColor(rgb: 0x21252B), terminalText: HexColor(rgb: 0xABB2BF),
        terminalAnsi: [0x3F4451, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xABB2BF,
                       0x7F848E, 0xE88388, 0xA9D18E, 0xF0D197, 0x7DBEF5, 0xD592E8, 0x73CBD6, 0xD7DAE0].map(HexColor.init(rgb:)))

    /// Solarized Light. The colors of the text are darker than the original ones until they read on the cream background;
    /// the bright ones are colors too (grays in the original), because bold text is written in them.
    static let solarized = ThemeColors(
        editorBackground: HexColor(rgb: 0xFDF6E3), editorText: HexColor(rgb: 0x475B62),
        terminalBackground: HexColor(rgb: 0xEEE8D5), terminalText: HexColor(rgb: 0x475B62),
        terminalAnsi: [0x073642, 0xAE201D, 0x536000, 0x725600, 0x1A5E8F, 0xA62463, 0x1A645E, 0x586E75,
                       0x657B83, 0xC72421, 0x5E6C00, 0x826200, 0x1D6BA2, 0xBD2971, 0x1E726C, 0x6C8086].map(HexColor.init(rgb:)))

    /// Nord. The terminal has its background and the editor a darker one; the other way round the editor would look as with
    /// the default colors. The colors of the text are lighter than the original ones where those are hard to read.
    static let nord = ThemeColors(
        editorBackground: HexColor(rgb: 0x242933), editorText: HexColor(rgb: 0xE5E9F0),
        terminalBackground: HexColor(rgb: 0x2E3440), terminalText: HexColor(rgb: 0xD8DEE9),
        terminalAnsi: [0x4C566A, 0xD08B92, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB793B1, 0x88C0D0, 0xD8DEE9,
                       0x8490A8, 0xD89FA5, 0xB7CCA5, 0xF2DEB5, 0x97B1CC, 0xC3A5BE, 0xA4CFDB, 0xECEFF4].map(HexColor.init(rgb:)))

    /// Takes the valid keys of a JSON object; a missing or wrong one keeps the color of `defaults`.
    /// `terminalAnsi` must have 16 entries, a wrong entry keeps the default of its position.
    init(json: JSONValue?, defaults: ThemeColors) {
        self = defaults
        func color(_ v: JSONValue?) -> HexColor? { v?.stringValue.flatMap { HexColor($0) } }
        editorBackground = color(json?["editorBackground"]) ?? editorBackground
        editorText = color(json?["editorText"]) ?? editorText
        terminalBackground = color(json?["terminalBackground"]) ?? terminalBackground
        terminalText = color(json?["terminalText"]) ?? terminalText
        if case .array(let list)? = json?["terminalAnsi"], list.count == terminalAnsi.count {
            terminalAnsi = zip(list, terminalAnsi).map { color($0) ?? $1 }
        }
    }

    private init(editorBackground: HexColor, editorText: HexColor, terminalBackground: HexColor, terminalText: HexColor,
                 terminalAnsi: [HexColor]) {
        self.editorBackground = editorBackground
        self.editorText = editorText
        self.terminalBackground = terminalBackground
        self.terminalText = terminalText
        self.terminalAnsi = terminalAnsi
    }

    public var json: JSONValue {
        .object(["editorBackground": .string(editorBackground.string), "editorText": .string(editorText.string),
                 "terminalBackground": .string(terminalBackground.string), "terminalText": .string(terminalText.string),
                 "terminalAnsi": .array(terminalAnsi.map { .string($0.string) })])
    }
}

public enum ColorTheme: String, CaseIterable, Sendable { case light, dark }

/// A ready set of colors for one theme. settings.json has only the colors: which scheme they are is found by comparing.
public struct ColorScheme: Equatable, Sendable {
    public enum Name: Sendable { case standard, solarized, nord }
    public let name: Name
    public let colors: ThemeColors

    /// The default colors are the first. In every other scheme the backgrounds of the editor and the terminal differ, and
    /// neither is black.
    public static func all(for theme: ColorTheme) -> [ColorScheme] {
        switch theme {
        case .light: [ColorScheme(name: .standard, colors: .light), ColorScheme(name: .solarized, colors: .solarized)]
        case .dark: [ColorScheme(name: .standard, colors: .dark), ColorScheme(name: .nord, colors: .nord)]
        }
    }

    /// nil: the user has chosen the colors one by one.
    public static func of(_ colors: ThemeColors, in theme: ColorTheme) -> ColorScheme? { all(for: theme).first { $0.colors == colors } }

    /// What to write to settings.json: the colors of this theme, nothing of the other one.
    public func edits(for theme: ColorTheme) -> [SettingsStore.Edit] {
        (colors.json.objectValue ?? [:]).sorted { $0.key < $1.key }.map { (["colors", theme.rawValue, $0.key], $0.value) }
    }
}

/// The `colors` section of settings.json.
public struct ColorSettings: Codable, Equatable, Sendable {
    public var light = ThemeColors.light
    public var dark = ThemeColors.dark

    public init() {}

    public subscript(theme: ColorTheme) -> ThemeColors { theme == .light ? light : dark }

    public init(json: JSONValue?) {
        light = ThemeColors(json: json?["light"], defaults: .light)
        dark = ThemeColors(json: json?["dark"], defaults: .dark)
    }

    public init(from decoder: Decoder) throws { self.init(json: try JSONValue(from: decoder)) }

    public func encode(to encoder: Encoder) throws { try json.encode(to: encoder) }

    public var json: JSONValue { .object(["light": light.json, "dark": dark.json]) }
}
