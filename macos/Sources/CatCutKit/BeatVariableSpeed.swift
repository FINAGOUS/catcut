// MARK: - Beat-alternating variable speed (S8, §1.2-8)
//
// Builds a real time-remap from the existing beat grid
// (`BeatDetector` / `BeatGrid` in AudioEngine.swift): the playback rate
// alternates once per beat — fast on one beat, slow on the next
// (default 1.5x / 0.75x, configurable) — as a `SpeedSettings` curve on
// the clip. No new render path: `FrameEvaluator` already reads
// `clip.sourceTime(at:)`, which follows `clip.speed`, so a clip with a
// beat-speed curve is remapped in preview and export alike.
//
// Two duration facts the design rests on (both tested):
//  * The curve is a step function: one rate per beat interval, switching
//    exactly at beat boundaries (duplicate `SpeedPoint`s at each
//    boundary — the outgoing rate, then the incoming rate). At the exact
//    beat instant `SpeedSettings.rate(at:)` returns the outgoing beat's
//    rate; the new rate applies immediately after.
//  * `SpeedSettings.sourceTime` normalises the curve so the whole clip
//    consumes exactly its source window. `timelineDuration` therefore
//    solves the raw integral — the timeline length that consumes the
//    source window at the alternating rates — so after `apply` the
//    normalisation scale is 1 and the source-time mapping equals the raw
//    beat-by-beat integral (up to the trapezoid error of
//    `integratedRate`, ~0.004 s per beat boundary; tests assert with a
//    0.02 s tolerance for that reason).

import Foundation

public enum BeatVariableSpeedError: Error, LocalizedError, Equatable {
    case emptyBeatGrid
    case noBeatsInClip
    case invalidClipDuration
    case invalidSourceDuration
    case conflictingSpeedSettings(String)

    public var errorDescription: String? {
        switch self {
        case .emptyBeatGrid:
            return "Beat-alternating speed needs a beat grid, but the grid has no beats."
        case .noBeatsInClip:
            return "Beat-alternating speed: no beat falls inside this clip, so the speed would never alternate. Refusing instead of applying a constant speed."
        case .invalidClipDuration:
            return "Beat-alternating speed: clip duration must be positive."
        case .invalidSourceDuration:
            return "Beat-alternating speed: the clip's source window (out − in) must be positive."
        case .conflictingSpeedSettings(let m):
            return "Beat-alternating speed: \(m)."
        }
    }
}

/// One playback rate per beat, cycling. The default alternates 1.5x /
/// 0.75x — a fast beat consumes twice as much source as a slow beat, so
/// the picture visibly rushes on one beat and lingers on the next.
/// Longer cycles are allowed (e.g. [1.5, 1.0, 0.75]).
public struct BeatSpeedPattern: Codable, Equatable {
    public var rates: [Double]

    public init(rates: [Double]) {
        self.rates = rates.isEmpty ? [1.0] : rates.map { min(8, max(0.1, $0)) }
    }

    public init(fast: Double = 1.5, slow: Double = 0.75) {
        self.init(rates: [fast, slow])
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let decoded = try c.decode([Double].self)
        self.rates = decoded.isEmpty ? [1.0] : decoded.map { min(8, max(0.1, $0)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rates)
    }

    public static let `default` = BeatSpeedPattern(fast: 1.5, slow: 0.75)

    /// Rate for beat index `index`, wrapping (negative indices wrap to
    /// the end of the cycle, so a clip starting mid-beat still phases
    /// correctly against beats before its start).
    public func rate(forBeatIndex index: Int) -> Double {
        rates[((index % rates.count) + rates.count) % rates.count]
    }
}

public enum BeatVariableSpeed {

    /// Beat index of the interval containing clip-local time `t`: the
    /// number of beats at or before `t`, minus one. A beat exactly at `t`
    /// starts the next interval, so it counts toward the new interval's
    /// index, not the one ending at `t`.
    public static func beatIndex(at localTime: Double, beatTimes: [Double]) -> Int {
        beatTimes.filter { $0 <= localTime }.count - 1
    }

    /// Rate in force at clip-local time `t` (the interval containing `t`).
    public static func rate(at localTime: Double, beatTimes: [Double], pattern: BeatSpeedPattern = .default) -> Double {
        pattern.rate(forBeatIndex: beatIndex(at: localTime, beatTimes: beatTimes))
    }

    /// Step-function speed curve over [0, `clipDuration`]: one rate per
    /// beat interval, switching exactly at each beat boundary inside the
    /// clip (two points at each boundary — outgoing rate, then incoming
    /// rate — since `SpeedSettings` interpolates linearly between points).
    /// Beats at or before 0 only set the phase; beats at or after the end
    /// do not add points.
    public static func curvePoints(beatTimes: [Double], clipDuration: Double, pattern: BeatSpeedPattern = .default) throws -> [SpeedPoint] {
        guard !beatTimes.isEmpty else { throw BeatVariableSpeedError.emptyBeatGrid }
        guard clipDuration > 0 else { throw BeatVariableSpeedError.invalidClipDuration }
        let beats = beatTimes.sorted()
        var points: [SpeedPoint] = [SpeedPoint(time: 0, rate: rate(at: 0, beatTimes: beats, pattern: pattern))]
        for beat in beats where beat > 1e-9 && beat < clipDuration - 1e-9 {
            let afterIndex = beatIndex(at: beat, beatTimes: beats)
            points.append(SpeedPoint(time: beat, rate: pattern.rate(forBeatIndex: afterIndex - 1)))
            points.append(SpeedPoint(time: beat, rate: pattern.rate(forBeatIndex: afterIndex)))
        }
        // End point: the rate of the interval ENDING at the clip end
        // (beats strictly before the end), not rate(at: clipDuration) —
        // that is the rate of the interval starting there, which would
        // ramp the last beat toward the next beat's rate.
        let endIndex = beats.filter { $0 < clipDuration }.count - 1
        let endRate = pattern.rate(forBeatIndex: endIndex)
        if let last = points.last, abs(last.time - clipDuration) < 1e-9 {
            // Clip ends on a beat whose after-rate point is already last.
        } else {
            points.append(SpeedPoint(time: clipDuration, rate: endRate))
        }
        return points
    }

    /// `SpeedSettings` for the beat curve (the object the clip carries;
    /// the renderer follows it through `clip.sourceTime(at:)`).
    public static func speedSettings(beatTimes: [Double], clipDuration: Double, pattern: BeatSpeedPattern = .default) throws -> SpeedSettings {
        SpeedSettings(curve: try curvePoints(beatTimes: beatTimes, clipDuration: clipDuration, pattern: pattern))
    }

    /// Timeline duration needed to play `sourceDuration` seconds of
    /// source at the alternating rates, walking beat by beat from local
    /// time 0. Exact (no bisection): each beat interval consumes
    /// `rate * intervalLength` source seconds. Past the last beat the
    /// final interval's rate continues.
    public static func timelineDuration(forSourceDuration sourceDuration: Double, beatTimes: [Double], pattern: BeatSpeedPattern = .default) throws -> Double {
        guard !beatTimes.isEmpty else { throw BeatVariableSpeedError.emptyBeatGrid }
        guard sourceDuration > 0 else { throw BeatVariableSpeedError.invalidSourceDuration }
        let beats = beatTimes.sorted()
        // Strictly increasing boundaries after 0 (duplicates collapsed).
        var boundaries: [Double] = []
        for beat in beats where beat > 0 {
            if let last = boundaries.last, beat - last <= 1e-9 { continue }
            boundaries.append(beat)
        }
        var remaining = sourceDuration
        var t = 0.0
        var index = beatIndex(at: 0, beatTimes: beats)
        for boundary in boundaries {
            let span = boundary - t
            guard span > 0 else { continue }
            let rate = pattern.rate(forBeatIndex: index)
            let consumable = rate * span
            if consumable >= remaining { return t + remaining / rate }
            remaining -= consumable
            t = boundary
            index += 1
        }
        return t + remaining / pattern.rate(forBeatIndex: index)
    }

    /// Applies beat-alternating speed to a clip in place and returns its
    /// new timeline duration. `grid.beatTimes` are timeline seconds (the
    /// music's grid); they are shifted by the clip's start so the phase
    /// lines up with the music. The source window [in, out] is unchanged
    /// — only the timeline footprint and the speed curve change, so
    /// re-applying with the same grid is idempotent.
    ///
    /// Throws instead of faking: an empty grid, a clip with no beat
    /// inside it (the speed would silently be constant), a non-positive
    /// source window, or a clip already reversed / freeze-framed (the
    /// beat curve would silently discard that setting).
    @discardableResult
    public static func apply(to clip: inout S2Clip, grid: BeatGrid, pattern: BeatSpeedPattern = .default) throws -> Double {
        guard !grid.beatTimes.isEmpty, grid.bpm > 0 else { throw BeatVariableSpeedError.emptyBeatGrid }
        guard clip.speed.freezeAtSourceSeconds == nil, !clip.speed.reversed else {
            throw BeatVariableSpeedError.conflictingSpeedSettings("beat-alternating speed cannot combine with reverse or freeze-frame on the same clip")
        }
        let sourceDuration = clip.outSeconds - clip.inSeconds
        guard sourceDuration > 0 else { throw BeatVariableSpeedError.invalidSourceDuration }
        let localBeats = grid.beatTimes.map { $0 - clip.startSeconds }
        let duration = try timelineDuration(forSourceDuration: sourceDuration, beatTimes: localBeats, pattern: pattern)
        guard localBeats.contains(where: { $0 > 1e-9 && $0 < duration - 1e-9 }) else {
            throw BeatVariableSpeedError.noBeatsInClip
        }
        clip.speed = try speedSettings(beatTimes: localBeats, clipDuration: duration, pattern: pattern)
        clip.durationSeconds = duration
        return duration
    }
}
