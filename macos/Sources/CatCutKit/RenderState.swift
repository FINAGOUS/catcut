import Foundation

// MARK: - Render state (S7, plan §1.2: yellow→blue line)
//
// Which timeline ranges have actually been rendered (a frame produced
// by the shared render path), and which have not. The timeline panel
// draws this as a strip: yellow = not yet rendered, blue = rendered.
// Ranges are merged on insert, so marking the same span twice is a
// no-op and marking adjacent spans joins them.
//
// Honest scope: ranges become blue when a frame is really produced —
// an export finishing (the background export manager marks the whole
// exported range), a frame evaluated through
// `TimelineViewModel.currentScene()`, a background render job, or an
// idle pass of the S8 auto-render loop (`RenderAutoLoop`). The loop
// is OFF by default and only marks ranges it actually rendered, so a
// timeline that has never been rendered stays yellow. That is the
// truth the strip shows, not a promise of rendering that did not happen.

public struct RenderStateStore: Equatable {
    /// Merged, sorted, non-overlapping rendered ranges (seconds).
    public private(set) var rendered: [ClosedRange<Double>] = []

    public init() {}

    /// Marks `range` rendered, merging with any overlapping or
    /// adjacent ranges already stored.
    public mutating func markRendered(_ range: ClosedRange<Double>) {
        guard range.lowerBound < range.upperBound else { return }
        var merged = range
        var kept: [ClosedRange<Double>] = []
        for existing in rendered {
            if existing.upperBound < merged.lowerBound - 1e-9
                || existing.lowerBound > merged.upperBound + 1e-9 {
                kept.append(existing)
            } else {
                merged = min(existing.lowerBound, merged.lowerBound)
                    ... max(existing.upperBound, merged.upperBound)
            }
        }
        kept.append(merged)
        rendered = kept.sorted { $0.lowerBound < $1.lowerBound }
    }

    public func isRendered(at time: Double) -> Bool {
        rendered.contains { $0.contains(time) }
    }

    /// Fraction of `range` that is rendered (0...1).
    public func renderedFraction(in range: ClosedRange<Double>) -> Double {
        let total = range.upperBound - range.lowerBound
        guard total > 0 else { return 0 }
        var covered = 0.0
        for existing in rendered {
            let lo = max(existing.lowerBound, range.lowerBound)
            let hi = min(existing.upperBound, range.upperBound)
            if hi > lo { covered += hi - lo }
        }
        return min(1, covered / total)
    }

    /// Alternating rendered/unrendered segments covering
    /// [0, duration], for the timeline strip. Empty duration -> [].
    public func segments(upTo duration: Double) -> [(range: ClosedRange<Double>, rendered: Bool)] {
        guard duration > 0 else { return [] }
        var out: [(range: ClosedRange<Double>, rendered: Bool)] = []
        var cursor = 0.0
        for existing in rendered {
            let lo = max(0, existing.lowerBound)
            let hi = min(duration, existing.upperBound)
            guard hi > lo else { continue }
            if lo > cursor + 1e-9 {
                out.append((cursor...lo, false))
            }
            out.append((lo...hi, true))
            cursor = max(cursor, hi)
        }
        if cursor < duration - 1e-9 {
            out.append((cursor...duration, false))
        }
        return out
    }
}
