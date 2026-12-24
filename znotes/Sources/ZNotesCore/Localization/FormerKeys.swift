import Foundation

/// Keys that texts had before a typo or the punctuation of their English was corrected: a translation made by someone
/// else still finds them. Written by `python3 scripts/l10n.py reword` (docs/localization.md), not by hand.
/// Not for the plugins that come with znotes: their translations are confirmed anew.
public enum FormerKeys {
    /// Section of strings.json → key now → keys before, the latest first.
    public static let table = (try? JSONDecoder().decode([String: [String: [String]]].self, from: Data(json.utf8))) ?? [:]

    static let json = #"""
    {}
    """#
}
