import Foundation

// MARK: - Subtitle-driven auto-zoom keyframes (S8, plan §1.5-5)
//
// From subtitle segments (start/end/text) generates REAL, visible,
// editable scale keyframes on the clip — stored as a genuine
// `KeyframeTrack(property: .scale)` on `S2Clip.keyframes`, so they
// show in the keyframe lane, can be dragged/deleted there, and are
// evaluated by the shared render path (`clip.keyframeValue(.scale)`)
// in preview AND export. There is no hidden flag.
//
// Rules (all values in the options, all testable):
//   * emphasis sentence -> zooms to `emphasisPeak` (capped at 1.6);
//     a normal sentence -> a smaller `normalPeak` (default 1.15).
//   * emphasis = ends with "!" / "！" , or contains a word of >= 3
//     capital letters, or is short (<= 10 characters) and ends with
//     "?" / "？".
//   * ramps take `easeSeconds` (default 0.15 s) at the start and end
//     of each cue; the peak holds between the two ramps.
//   * pauses ease back: when the gap to the next cue is >=
//     `minGapToEaseBack` (default 0.3 s) the scale returns to
//     `baseScale` (1.0) at the cue end; short gaps transition
//     peak-to-peak with no dip to 1.0.
//   * silence segments (no cue covering the time) sit at 1.0.
//   * cues are timeline times; `apply(to:clipId:...)` converts them
//     to clip-local times using the clip's timeline start.

// MARK: - Options

public struct SubtitleZoomOptions: Codable, Equatable {
    /// Scale outside speech.
    public var baseScale: Double = 1.0
    /// Peak scale for an ordinary sentence. Hard-capped at 1.6.
    public var normalPeak: Double = 1.15 {
        didSet { normalPeak = min(1.6, max(baseScale, normalPeak)) }
    }
    /// Peak scale for an emphasis sentence. Hard-capped at 1.6.
    public var emphasisPeak: Double = 1.6 {
        didSet { emphasisPeak = min(1.6, max(baseScale, emphasisPeak)) }
    }
    /// Ramp time at the start and end of each cue.
    public var easeSeconds: Double = 0.15
    /// A gap this long (or longer) earns an ease back to baseScale;
    /// shorter gaps transition peak-to-peak.
    public var minGapToEaseBack: Double = 0.3

    public init(
        baseScale: Double = 1.0, normalPeak: Double = 1.15,
        emphasisPeak: Double = 1.6, easeSeconds: Double = 0.15,
        minGapToEaseBack: Double = 0.3
    ) {
        self.baseScale = baseScale
        self.normalPeak = min(1.6, max(baseScale, normalPeak))
        self.emphasisPeak = min(1.6, max(baseScale, emphasisPeak))
        self.easeSeconds = max(0, easeSeconds)
        self.minGapToEaseBack = max(0, minGapToEaseBack)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let base = c.decodeOrDefault(Double.self, forKey: .baseScale, default: 1.0)
        baseScale = base
        normalPeak = min(1.6, max(base, c.decodeOrDefault(Double.self, forKey: .normalPeak, default: 1.15)))
        emphasisPeak = min(1.6, max(base, c.decodeOrDefault(Double.self, forKey: .emphasisPeak, default: 1.6)))
        easeSeconds = max(0, c.decodeOrDefault(Double.self, forKey: .easeSeconds, default: 0.15))
        minGapToEaseBack = max(0, c.decodeOrDefault(Double.self, forKey: .minGapToEaseBack, default: 0.3))
    }
}

// MARK: - Plan summary

/// What `generate` produced, alongside the track itself.
public struct SubtitleZoomPlan: Equatable {
    public var track: KeyframeTrack
    public var emphasisCueCount: Int
    public var normalCueCount: Int
    /// Silence segments (gaps >= minGapToEaseBack, plus leading /
    /// trailing silence) where the scale sits at baseScale.
    public var silenceSegments: [(start: Double, end: Double)]
    public var maxScale: Double

    public init(
        track: KeyframeTrack, emphasisCueCount: Int, normalCueCount: Int,
        silenceSegments: [(start: Double, end: Double)], maxScale: Double
    ) {
        self.track = track
        self.emphasisCueCount = emphasisCueCount
        self.normalCueCount = normalCueCount
        self.silenceSegments = silenceSegments
        self.maxScale = maxScale
    }

    public static func == (lhs: SubtitleZoomPlan, rhs: SubtitleZoomPlan) -> Bool {
        lhs.track == rhs.track
            && lhs.emphasisCueCount == rhs.emphasisCueCount
            && lhs.normalCueCount == rhs.normalCueCount
            && lhs.maxScale == rhs.maxScale
            && lhs.silenceSegments.count == rhs.silenceSegments.count
            && zip(lhs.silenceSegments, rhs.silenceSegments).allSatisfy {
                abs($0.0.start - $0.1.start) < 1e-9 && abs($0.0.end - $0.1.end) < 1e-9
            }
    }
}

// MARK: - Generator

public enum SubtitleZoomGenerator {

    /// Emphasis test, applied to one cue's text (trimmed).
    public static func isEmphasis(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasSuffix("!") || trimmed.hasSuffix("！") { return true }
        // A word of >= 3 capital letters ("WOW", "AMAZING").
        let words = trimmed.split(whereSeparator: { $0.isWhitespace || ",.!?;:，。！？；：".contains($0) })
        if words.contains(where: { $0.count >= 3 && $0.allSatisfy { $0.isUppercase && $0.isLetter } }) {
            return true
        }
        // Short question — a punchy beat, not a statement.
        if trimmed.count <= 10 && (trimmed.hasSuffix("?") || trimmed.hasSuffix("？")) { return true }
        return false
    }

    /// Silence segments inside [0, clipDuration]: leading silence,
    /// gaps between cues, trailing silence. Only gaps >= `minGap`
    /// count as silence (short gaps are peak-to-peak transitions).
    public static func silenceSegments(
        cues: [SubtitleCue], clipDuration: Double, minGap: Double = 0.3
    ) -> [(start: Double, end: Double)] {
        let clipped = clippedCues(cues, clipDuration: clipDuration)
        var segments: [(Double, Double)] = []
        var cursor = 0.0
        for cue in clipped {
            if cue.startSeconds - cursor >= minGap {
                segments.append((cursor, cue.startSeconds))
            }
            cursor = max(cursor, cue.endSeconds)
        }
        if clipDuration - cursor >= minGap {
            segments.append((cursor, clipDuration))
        }
        return segments
    }

    /// Generates the scale track. `cues` are CLIP-LOCAL times
    /// (0 = clip start); use `apply(to:clipId:...)` for timeline cues.
    public static func generate(
        cues: [SubtitleCue], clipDuration: Double,
        options: SubtitleZoomOptions = SubtitleZoomOptions()
    ) -> SubtitleZoomPlan {
        let clipped = clippedCues(cues, clipDuration: clipDuration)
        var points: [KeyframePoint] = []
        var emphasisCount = 0
        var maxScale = options.baseScale

        func add(time: Double, value: Double) {
            let t = min(max(0, time), max(0, clipDuration))
            if let last = points.last, abs(last.time - t) < 1e-9 {
                // Same instant: the later value wins (a transition
                // point replaces the hold point before it).
                points[points.count - 1] = KeyframePoint(time: t, value: value)
            } else {
                points.append(KeyframePoint(time: t, value: value))
            }
        }

        if clipped.isEmpty {
            // No speech at all: a flat 1.0 track (two points so the
            // lane shows something editable, not an empty track).
            points = [
                KeyframePoint(time: 0, value: options.baseScale),
                KeyframePoint(time: max(0, clipDuration), value: options.baseScale),
            ]
            return SubtitleZoomPlan(
                track: KeyframeTrack(property: .scale, points: points),
                emphasisCueCount: 0, normalCueCount: 0,
                silenceSegments: clipDuration > 0 ? [(0, clipDuration)] : [],
                maxScale: options.baseScale)
        }

        // Leading silence starts at baseScale.
        add(time: 0, value: options.baseScale)

        for (index, cue) in clipped.enumerated() {
            let emphasis = isEmphasis(cue.primary)
            if emphasis { emphasisCount += 1 }
            let peak = emphasis ? options.emphasisPeak : options.normalPeak
            maxScale = max(maxScale, peak)
            let ease = min(options.easeSeconds, cue.durationSeconds / 2)
            let rampEnd = cue.startSeconds + ease
            let holdEnd = cue.endSeconds - ease
            let next = index + 1 < clipped.count ? clipped[index + 1] : nil
            let gapToNext = next.map { $0.startSeconds - cue.endSeconds } ?? .infinity
            let easeBack = gapToNext >= options.minGapToEaseBack

            // Ramp up: from the current value (baseScale after a pause,
            // or the previous peak across a short gap) to this peak.
            if cue.startSeconds > 0 {
                add(time: cue.startSeconds, value: points.last?.value ?? options.baseScale)
            }
            add(time: rampEnd, value: peak)
            if holdEnd > rampEnd {
                add(time: holdEnd, value: peak)
            }
            // End of cue: ease back to base, or hold the peak for a
            // short-gap transition into the next cue.
            if easeBack {
                add(time: cue.endSeconds, value: options.baseScale)
            } else if let next {
                // Peak-to-peak: hold this peak until the next cue
                // starts, where the next iteration's ramp-up point
                // replaces it with the next peak.
                add(time: next.startSeconds, value: peak)
            } else {
                add(time: cue.endSeconds, value: options.baseScale)
            }
        }

        // Trailing silence: hold baseScale to the clip end.
        if let last = points.last, last.time < clipDuration - 1e-9 {
            add(time: clipDuration, value: options.baseScale)
        }

        // Normalize: sort by time, merge shared instants (last value
        // wins) so overlapping cues can never leave two points at
        // one time in the track.
        var merged: [KeyframePoint] = []
        for point in points.sorted(by: { $0.time < $1.time }) {
            if let last = merged.last, abs(last.time - point.time) < 1e-9 {
                merged[merged.count - 1] = point
            } else {
                merged.append(point)
            }
        }
        points = merged

        let track = KeyframeTrack(property: .scale, points: points)
        return SubtitleZoomPlan(
            track: track,
            emphasisCueCount: emphasisCount,
            normalCueCount: clipped.count - emphasisCount,
            silenceSegments: silenceSegments(cues: cues, clipDuration: clipDuration, minGap: options.minGapToEaseBack),
            maxScale: maxScale)
    }

    // MARK: Apply

    /// Replaces (or adds) the clip's scale track with the generated
    /// one. Other keyframe tracks are untouched. `cues` are
    /// clip-local times. Returns the generated plan.
    @discardableResult
    public static func apply(
        to clip: inout S2Clip, cues: [SubtitleCue],
        options: SubtitleZoomOptions = SubtitleZoomOptions()
    ) -> SubtitleZoomPlan {
        let plan = generate(cues: cues, clipDuration: clip.durationSeconds, options: options)
        clip.keyframes.removeAll { $0.property == .scale }
        clip.keyframes.append(plan.track)
        return plan
    }

    /// Applies timeline-time cues to one clip of a document. Cues are
    /// converted to clip-local times using the clip's timeline start
    /// (absolute start for connected clips). Throws
    /// `TimelineError.clipNotFound` for an unknown id.
    @discardableResult
    public static func apply(
        to document: inout TimelineDocument, clipId: UUID, cues: [SubtitleCue],
        options: SubtitleZoomOptions = SubtitleZoomOptions()
    ) throws -> SubtitleZoomPlan {
        // Main storyline.
        if let index = document.mainStoryline.firstIndex(where: { $0.id == clipId }) {
            let start = document.mainStoryline[index].startSeconds
            let local = localCues(cues, clipStart: start)
            return apply(to: &document.mainStoryline[index], cues: local, options: options)
        }
        // Connected clips (absolute start against the main storyline).
        if let index = document.connectedClips.firstIndex(where: { $0.clip.id == clipId }) {
            let start = document.connectedClips[index].absoluteStart(in: document)
            let local = localCues(cues, clipStart: start)
            return apply(to: &document.connectedClips[index].clip, cues: local, options: options)
        }
        // Secondary storylines.
        for storyIndex in document.secondaryStorylines.indices {
            if let index = document.secondaryStorylines[storyIndex].clips.firstIndex(where: { $0.id == clipId }) {
                let start = document.secondaryStorylines[storyIndex].clips[index].startSeconds
                let local = localCues(cues, clipStart: start)
                return apply(to: &document.secondaryStorylines[storyIndex].clips[index], cues: local, options: options)
            }
        }
        throw TimelineError.clipNotFound(id: clipId)
    }

    // MARK: Helpers

    /// Clips cues to [0, clipDuration], drops empty/inverted ones,
    /// sorts by start. Merging is NOT done: overlapping cues keep
    /// their own peaks (the later ramp wins at shared instants).
    private static func clippedCues(_ cues: [SubtitleCue], clipDuration: Double) -> [SubtitleCue] {
        cues
            .map { cue -> SubtitleCue in
                var copy = cue
                copy.startSeconds = min(max(0, cue.startSeconds), max(0, clipDuration))
                copy.endSeconds = min(max(0, cue.endSeconds), max(0, clipDuration))
                return copy
            }
            .filter { $0.endSeconds > $0.startSeconds }
            .sorted { $0.startSeconds < $1.startSeconds }
    }

    /// Shifts timeline-time cues into a clip's local time base.
    private static func localCues(_ cues: [SubtitleCue], clipStart: Double) -> [SubtitleCue] {
        cues.map { cue in
            var copy = cue
            copy.startSeconds = cue.startSeconds - clipStart
            copy.endSeconds = cue.endSeconds - clipStart
            return copy
        }
    }
}
