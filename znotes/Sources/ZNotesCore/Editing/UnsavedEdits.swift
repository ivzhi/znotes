import Foundation

/// Tells whether a text is again what it was when it was saved, without keeping a copy of the whole text.
///
/// Remembers what was in the changed places; between them the text is unchanged. Only texts of the same length are
/// compared, so most keystrokes cost nothing however large the file is.
/// UTF-16 units are compared: `String` would call a composed and a decomposed “é” equal, but they are different files.
public struct UnsavedEdits {
    struct Place {
        /// In the text as it is now.
        var range: NSRange
        /// What the saved text had there.
        var original: [unichar]
        var end: Int { NSMaxRange(range) }
    }

    /// Ascending; between two of them there is always unchanged text.
    private(set) var places: [Place] = []
    /// Many edits (a replacement of every match) would make every next one slow: the nearest place takes in the new one.
    static let maxPlaces = 8
    /// Where in the saved text the last comparison found a difference: looked at first the next time.
    private var difference = 0

    public init() {}

    /// Has to be called before every change: `text` still has the characters that are about to be replaced.
    public mutating func willReplace(_ replaced: NSRange, withLength length: Int, in text: NSString) {
        guard replaced.length > 0 || length > 0 else { return }
        var start = replaced.location, end = NSMaxRange(replaced)
        if let near = places.firstIndex(where: { $0.range.location <= end && $0.end >= start })
            ?? (places.count < Self.maxPlaces ? nil : nearest(to: start)) {
            // Growing by at least the size it has keeps many edits in a row, each a bit further, from copying it every time.
            let place = places[near]
            start = start < place.range.location ? max(0, min(start, place.range.location - place.original.count)) : place.range.location
            end = end > place.end ? min(text.length, max(end, place.end + place.original.count)) : place.end
        }
        let i = cover(start, end, in: text)
        places[i].range.length += length - replaced.length
        for later in places.indices where later > i { places[later].range.location += length - replaced.length }
    }

    /// `text` is the one after all the changes. When it is the saved one, everything remembered is dropped.
    public mutating func isUndone(in text: NSString) -> Bool {
        guard places.reduce(0, { $0 + $1.range.length - $1.original.count }) == 0 else { return false }
        if differs(at: difference, text) { return false }
        // Position in the saved text; the text now has to have the same there.
        var position = 0, unchanged = 0
        for i in 0...places.count {
            let gap = (i < places.count ? places[i].range.location : text.length) - unchanged
            if unchanged != position, let found = Self.firstDifference(gap, { Self.units(of: text, unchanged + $0, $1) }, text, at: position) {
                difference = found
                return false
            }
            position += gap
            guard i < places.count else { break }
            let original = places[i].original
            if let found = Self.firstDifference(original.count, { original[$0..<$0 + $1] }, text, at: position) {
                difference = found
                return false
            }
            position += original.count
            unchanged = places[i].end
        }
        self = UnsavedEdits()
        return true
    }

    // MARK: Places

    private func nearest(to location: Int) -> Int? {
        places.indices.min { distance($0, location) < distance($1, location) }
    }

    private func distance(_ i: Int, _ location: Int) -> Int { max(places[i].range.location - location, location - places[i].end) }

    /// Makes one place of everything between `start` and `end` and of the places that touch it.
    private mutating func cover(_ start: Int, _ end: Int, in text: NSString) -> Int {
        let first = places.firstIndex { $0.end >= start } ?? places.count
        let last = places[first...].firstIndex { $0.range.location > end } ?? places.count
        if last == first + 1, places[first].range.location <= start, places[first].end >= end { return first }
        let from = first < last ? min(start, places[first].range.location) : start
        let to = first < last ? max(end, places[last - 1].end) : end
        var original: [unichar] = [], done = from
        for place in places[first..<last] {
            original += Self.units(of: text, done, place.range.location - done)
            original += place.original
            done = place.end
        }
        original += Self.units(of: text, done, to - done)
        places.replaceSubrange(first..<last, with: [Place(range: NSRange(location: from, length: to - from), original: original)])
        return first
    }

    // MARK: Comparison

    /// `position` is one of the saved text, which is as long as `text`.
    private func differs(at position: Int, _ text: NSString) -> Bool {
        guard position < text.length else { return false }
        let now = text.character(at: position)
        var start = 0, unchanged = 0
        for place in places {
            let gap = place.range.location - unchanged
            if position < start + gap { break }
            start += gap
            if position < start + place.original.count { return place.original[position - start] != now }
            start += place.original.count
            unchanged = place.end
        }
        return text.character(at: unchanged + position - start) != now
    }

    private static let step = 64 * 1024

    /// Compares `count` units of the saved text, read by `saved`, with those of `text` from `position` on.
    private static func firstDifference<Units: RandomAccessCollection>(
        _ count: Int, _ saved: (_ offset: Int, _ count: Int) -> Units, _ text: NSString, at position: Int
    ) -> Int? where Units.Element == unichar {
        var done = 0
        while done < count {
            let part = min(step, count - done)
            let now = units(of: text, position + done, part)
            if let i = zip(saved(done, part), now).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset {
                return position + done + i
            }
            done += part
        }
        return nil
    }

    private static func units(of text: NSString, _ location: Int, _ length: Int) -> [unichar] {
        [unichar](unsafeUninitializedCapacity: length) { buffer, count in
            if let start = buffer.baseAddress, length > 0 { text.getCharacters(start, range: NSRange(location: location, length: length)) }
            count = length
        }
    }
}
