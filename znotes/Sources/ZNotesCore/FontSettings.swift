/// Rules of the two editor fonts (`fontName`, `textFontName`) and their common size (`fontSize`).
public enum FontSettings {
    /// Sizes offered by the settings window and reachable with the zoom commands.
    public static let sizeRange: ClosedRange<Double> = 6...72

    public static func clampedSize(_ size: Double) -> Double {
        min(sizeRange.upperBound, max(sizeRange.lowerBound, size))
    }

    /// The chosen font if it can be used; nil means the system default (nothing chosen, or the font is not installed).
    /// The value in settings.json stays as it is either way, so the font comes back once it is installed.
    public static func usableName(_ name: String?, isInstalled: (String) -> Bool) -> String? {
        guard let name, !name.isEmpty, isInstalled(name) else { return nil }
        return name
    }
}
