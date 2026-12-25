import AppKit

/// A part of the text with one color. Lists of them are in order and do not overlap.
struct ColorRun: Equatable {
    var range: NSRange
    var color: NSColor

    /// The parts of `runs` inside `r`.
    static func clipped(_ runs: [ColorRun], to r: NSRange) -> [ColorRun] {
        runs.compactMap { run in
            let part = NSIntersectionRange(run.range, r)
            return part.length > 0 ? ColorRun(range: part, color: run.color) : nil
        }
    }

    /// What to do so that `shown` becomes `wanted`: a color to set, or nil to remove the one there. Nothing for the
    /// characters that already have the right color.
    static func changes(from shown: [ColorRun], to wanted: [ColorRun]) -> [(range: NSRange, color: NSColor?)] {
        var out: [(range: NSRange, color: NSColor?)] = []
        var i = 0, k = 0, at = 0
        while i < shown.count || k < wanted.count {
            // The color of each list at `at`, and where the first of them changes.
            var end = Int.max, old: NSColor?, new: NSColor?
            func look(_ runs: [ColorRun], _ n: Int, _ color: inout NSColor?) {
                guard n < runs.count else { return }
                if runs[n].range.location <= at { color = runs[n].color }
                end = min(end, color == nil ? runs[n].range.location : NSMaxRange(runs[n].range))
            }
            look(shown, i, &old)
            look(wanted, k, &new)
            if old != new, end > at {
                if let last = out.last, NSMaxRange(last.range) == at, last.color == new { out[out.count - 1].range.length += end - at }
                else { out.append((NSRange(location: at, length: end - at), new)) }
            }
            at = end
            while i < shown.count, NSMaxRange(shown[i].range) <= at { i += 1 }
            while k < wanted.count, NSMaxRange(wanted[k].range) <= at { k += 1 }
        }
        return out
    }
}
