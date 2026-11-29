import XCTest

@testable import CatCutKit

// MARK: - Beat-alternating variable speed (S8, §1.2-8)
//
// Quantitative assertions throughout: exact rates at beat midpoints and
// just either side of each boundary, exact timeline-duration math from
// the beat-by-beat integral, source-time mapping through the real
// `SpeedSettings` path (including the trapezoid error of
// `integratedRate`, hence the 0.02 s tolerance on intermediate source
// times), renderer evaluation via `FrameEvaluator`, and ripple through
// `TimelineDocument.applyBeatVariableSpeed`. No "did not throw" tests.
//
// Reference grid used everywhere: 120 BPM, beats every 0.5 s from 0,
// default pattern [1.5x, 0.75x]. One beat pair (1.0 s timeline)
// consumes (1.5 + 0.75) * 0.5 = 1.125 source seconds.

final class BeatVariableSpeedTests: XCTestCase {

    private let grid = BeatGrid(bpm: 120, beatTimes: [0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0], confidence: 1)
    private let pattern = BeatSpeedPattern(fast: 1.5, slow: 0.75)

    private func beatClip(sourceDuration: Double = 2.25, start: Double = 0) -> S2Clip {
        var clip = S2Clip()
        clip.name = "Beat"
        clip.startSeconds = start
        clip.durationSeconds = sourceDuration
        clip.inSeconds = 0
        clip.outSeconds = sourceDuration
        return clip
    }

    // MARK: Rate values at beats

    func testRateAlternatesPerBeatAtMidpoints() throws {
        let settings = try BeatVariableSpeed.speedSettings(beatTimes: grid.beatTimes, clipDuration: 2.0, pattern: pattern)
        // Beat 1 (fast): [0, 0.5). Beat 2 (slow): [0.5, 1.0). And so on.
        XCTAssertEqual(settings.rate(at: 0.25), 1.5, accuracy: 1e-9, "first beat must be fast")
        XCTAssertEqual(settings.rate(at: 0.75), 0.75, accuracy: 1e-9, "second beat must be slow")
        XCTAssertEqual(settings.rate(at: 1.25), 1.5, accuracy: 1e-9, "third beat must be fast again")
        XCTAssertEqual(settings.rate(at: 1.75), 0.75, accuracy: 1e-9, "fourth beat must be slow again")
    }

    func testRateSwitchesExactlyAtBeatBoundaries() throws {
        let settings = try BeatVariableSpeed.speedSettings(beatTimes: grid.beatTimes, clipDuration: 2.0, pattern: pattern)
        // Just before the 0.5 s beat the outgoing (fast) rate still holds;
        // just after it the incoming (slow) rate holds.
        XCTAssertEqual(settings.rate(at: 0.5 - 1e-6), 1.5, accuracy: 1e-9)
        XCTAssertEqual(settings.rate(at: 0.5 + 1e-6), 0.75, accuracy: 1e-9)
        XCTAssertEqual(settings.rate(at: 1.0 - 1e-6), 0.75, accuracy: 1e-9)
        XCTAssertEqual(settings.rate(at: 1.0 + 1e-6), 1.5, accuracy: 1e-9)
        XCTAssertEqual(settings.rate(at: 0), 1.5, accuracy: 1e-9, "clip starts on the fast beat")
        XCTAssertEqual(settings.rate(at: 2.0), 0.75, accuracy: 1e-9, "clip ends inside the slow beat")
    }

    func testCurvePointsAreStepsAtBeatBoundaries() throws {
        let points = try BeatVariableSpeed.curvePoints(beatTimes: grid.beatTimes, clipDuration: 2.0, pattern: pattern)
        // Start + 3 interior beats x 2 points each + end = 8 points.
        XCTAssertEqual(points.count, 8)
        XCTAssertEqual(points[0], SpeedPoint(time: 0, rate: 1.5))
        XCTAssertEqual(points[1], SpeedPoint(time: 0.5, rate: 1.5), "outgoing rate at the boundary")
        XCTAssertEqual(points[2], SpeedPoint(time: 0.5, rate: 0.75), "incoming rate at the boundary")
        XCTAssertEqual(points[3], SpeedPoint(time: 1.0, rate: 0.75))
        XCTAssertEqual(points[4], SpeedPoint(time: 1.0, rate: 1.5))
        XCTAssertEqual(points[5], SpeedPoint(time: 1.5, rate: 1.5))
        XCTAssertEqual(points[6], SpeedPoint(time: 1.5, rate: 0.75))
        XCTAssertEqual(points[7], SpeedPoint(time: 2.0, rate: 0.75))
    }

    // MARK: Rendered duration math

    func testTimelineDurationFromBeatIntegral() throws {
        // One beat pair = 1.125 source seconds per 1.0 s timeline.
        XCTAssertEqual(try BeatVariableSpeed.timelineDuration(forSourceDuration: 1.125, beatTimes: grid.beatTimes, pattern: pattern), 1.0, accuracy: 1e-9)
        XCTAssertEqual(try BeatVariableSpeed.timelineDuration(forSourceDuration: 2.25, beatTimes: grid.beatTimes, pattern: pattern), 2.0, accuracy: 1e-9)
        XCTAssertEqual(try BeatVariableSpeed.timelineDuration(forSourceDuration: 4.5, beatTimes: grid.beatTimes, pattern: pattern), 4.0, accuracy: 1e-9)
        // Half a pair (one fast beat): 0.75 source seconds in 0.5 s.
        XCTAssertEqual(try BeatVariableSpeed.timelineDuration(forSourceDuration: 0.75, beatTimes: grid.beatTimes, pattern: pattern), 0.5, accuracy: 1e-9)
        // Two pairs + one fast beat: 2.25 + 0.75 = 3.0 source in 2.5 s.
        XCTAssertEqual(try BeatVariableSpeed.timelineDuration(forSourceDuration: 3.0, beatTimes: grid.beatTimes, pattern: pattern), 2.5, accuracy: 1e-9)
        // A duration landing mid-beat: 2.25 + half a fast beat (0.375
        // source at 1.5x = 0.25 s) = 2.25 s timeline.
        XCTAssertEqual(try BeatVariableSpeed.timelineDuration(forSourceDuration: 2.625, beatTimes: grid.beatTimes, pattern: pattern), 2.25, accuracy: 1e-9)
    }

    func testTimelineDurationSlowStartAndThreeRateCycle() throws {
        let slowFirst = BeatSpeedPattern(fast: 0.75, slow: 1.5)
        XCTAssertEqual(try BeatVariableSpeed.timelineDuration(forSourceDuration: 2.25, beatTimes: grid.beatTimes, pattern: slowFirst), 2.0, accuracy: 1e-9, "starting slow still consumes a pair in 1.0 s")
        XCTAssertEqual(try BeatVariableSpeed.timelineDuration(forSourceDuration: 0.375, beatTimes: grid.beatTimes, pattern: slowFirst), 0.5, accuracy: 1e-9, "first (slow) beat takes 0.5 s for 0.375 source seconds")
        // Three-rate cycle [1.5, 1.0, 0.75]: one cycle (1.5 s timeline)
        // consumes (1.5 + 1.0 + 0.75) * 0.5 = 1.625 source seconds.
        let three = BeatSpeedPattern(rates: [1.5, 1.0, 0.75])
        XCTAssertEqual(try BeatVariableSpeed.timelineDuration(forSourceDuration: 1.625, beatTimes: grid.beatTimes, pattern: three), 1.5, accuracy: 1e-9)
        let threeSettings = try BeatVariableSpeed.speedSettings(beatTimes: grid.beatTimes, clipDuration: 1.5, pattern: three)
        XCTAssertEqual(threeSettings.rate(at: 0.25), 1.5, accuracy: 1e-9)
        XCTAssertEqual(threeSettings.rate(at: 0.75), 1.0, accuracy: 1e-9)
        XCTAssertEqual(threeSettings.rate(at: 1.25), 0.75, accuracy: 1e-9)
    }

    // MARK: Apply to a clip (real time-remap)

    func testApplySetsCurveDurationAndSourceMapping() throws {
        var clip = beatClip(sourceDuration: 2.25)
        let duration = try BeatVariableSpeed.apply(to: &clip, grid: grid, pattern: pattern)
        XCTAssertEqual(duration, 2.0, accuracy: 1e-9)
        XCTAssertEqual(clip.durationSeconds, 2.0, accuracy: 1e-9, "timeline footprint shrinks to the beat integral")
        XCTAssertEqual(clip.inSeconds, 0, accuracy: 1e-9, "source window is unchanged")
        XCTAssertEqual(clip.outSeconds, 2.25, accuracy: 1e-9, "source window is unchanged")
        XCTAssertEqual(clip.speed.rate(at: 0.25), 1.5, accuracy: 1e-9)
        XCTAssertEqual(clip.speed.rate(at: 0.75), 0.75, accuracy: 1e-9)
        // Source-time mapping through the real SpeedSettings path: a fast
        // beat consumes 0.75 source seconds, a slow beat 0.375. The 0.02
        // tolerance is the trapezoid error of integratedRate at the step
        // boundaries (see BeatVariableSpeed.swift header).
        XCTAssertEqual(clip.sourceTime(at: 0.5), 0.75, accuracy: 0.02)
        XCTAssertEqual(clip.sourceTime(at: 1.0), 1.125, accuracy: 0.02)
        XCTAssertEqual(clip.sourceTime(at: 1.5), 1.875, accuracy: 0.02)
        XCTAssertEqual(clip.sourceTime(at: 2.0), 2.25, accuracy: 1e-9, "the full clip consumes exactly its source window")
        let fastConsumed = clip.sourceTime(at: 0.5) - clip.sourceTime(at: 0)
        let slowConsumed = clip.sourceTime(at: 1.0) - clip.sourceTime(at: 0.5)
        XCTAssertEqual(fastConsumed / slowConsumed, 2.0, accuracy: 0.05, "a fast beat consumes twice the source of a slow beat")
    }

    func testApplyIsIdempotentAndPhasesToClipStart() throws {
        // Clip starting at timeline 1.0 s: local beats are -1, -0.5, 0,
        // 0.5, ... — the beat at the clip start is beat index 2, so the
        // first interval is fast again (pattern index 2 % 2 == 0).
        var clip = beatClip(sourceDuration: 2.25, start: 1.0)
        let first = try BeatVariableSpeed.apply(to: &clip, grid: grid, pattern: pattern)
        XCTAssertEqual(first, 2.0, accuracy: 1e-9)
        XCTAssertEqual(clip.speed.rate(at: 0.25), 1.5, accuracy: 1e-9, "phase must follow the music grid, not restart at the clip")
        XCTAssertEqual(clip.speed.rate(at: 0.75), 0.75, accuracy: 1e-9)
        // Re-applying with the same grid changes nothing (source window
        // is unchanged, so the same duration and curve come back).
        let second = try BeatVariableSpeed.apply(to: &clip, grid: grid, pattern: pattern)
        XCTAssertEqual(second, 2.0, accuracy: 1e-9)
        XCTAssertEqual(clip.durationSeconds, 2.0, accuracy: 1e-9)
    }

    /// `BeatVariableSpeed.apply` takes its clip `inout`, which cannot go
    /// inside `XCTAssertThrowsError`'s autoclosure, so the rejection
    /// cases go through this do/catch helper instead.
    private func assertApplyThrows(_ clip: S2Clip, grid: BeatGrid, expected: BeatVariableSpeedError, file: StaticString = #filePath, line: UInt = #line) {
        var clip = clip
        do {
            try BeatVariableSpeed.apply(to: &clip, grid: grid, pattern: pattern)
            XCTFail("apply must throw", file: file, line: line)
        } catch let error as BeatVariableSpeedError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("wrong error type: \(error)", file: file, line: line)
        }
    }

    func testApplyRejectsEmptyGridNoBeatsInClipAndConflicts() {
        assertApplyThrows(beatClip(), grid: BeatGrid(bpm: 120, beatTimes: [], confidence: 0), expected: .emptyBeatGrid)
        // All beats before the clip starts: the speed would silently be
        // constant, so apply must refuse.
        assertApplyThrows(beatClip(start: 5.0), grid: grid, expected: .noBeatsInClip)
        // Reversed / freeze-frame clips: the beat curve would silently
        // discard that setting.
        var reversed = beatClip()
        reversed.speed = SpeedSettings(rate: 1.0, reversed: true)
        assertApplyThrows(reversed, grid: grid, expected: .conflictingSpeedSettings("beat-alternating speed cannot combine with reverse or freeze-frame on the same clip"))
        var frozen = beatClip()
        frozen.speed = SpeedSettings(freezeAtSourceSeconds: 1.0)
        assertApplyThrows(frozen, grid: grid, expected: .conflictingSpeedSettings("beat-alternating speed cannot combine with reverse or freeze-frame on the same clip"))
        // Non-positive source window.
        assertApplyThrows(beatClip(sourceDuration: 0), grid: grid, expected: .invalidSourceDuration)
    }

    func testPatternClampsRates() {
        XCTAssertEqual(BeatSpeedPattern(fast: 20, slow: 0.01).rates, [8.0, 0.1])
        XCTAssertEqual(BeatSpeedPattern(rates: []).rates, [1.0], "an empty cycle degrades to constant 1x, not a crash")
    }

    // MARK: Renderer + document wiring

    func testFrameEvaluatorFollowsBeatSpeed() throws {
        var document = TimelineDocument()
        var clip = beatClip(sourceDuration: 2.25)
        try BeatVariableSpeed.apply(to: &clip, grid: grid, pattern: pattern)
        try document.appendMain(clip)
        // 0.25 s into the fast beat: ~1.5 * 0.25 = 0.375 source seconds.
        let early = FrameEvaluator.evaluate(document, at: 0.25).layers[0].sourceTimeSeconds
        XCTAssertEqual(early, 0.375, accuracy: 0.02)
        // 0.75 s in (fast beat + half a slow beat): ~0.75 + 0.75*0.25.
        let mid = FrameEvaluator.evaluate(document, at: 0.75).layers[0].sourceTimeSeconds
        XCTAssertEqual(mid, 0.9375, accuracy: 0.02)
        XCTAssertGreaterThan(mid, early)
        // The clip's whole source window is consumed by its end.
        let end = FrameEvaluator.evaluate(document, at: 2.0 - 1e-6).layers[0].sourceTimeSeconds
        XCTAssertEqual(end, 2.25, accuracy: 0.02)
    }

    func testDocumentApplyRipplesLaterClips() throws {
        var document = TimelineDocument()
        var a = beatClip(sourceDuration: 2.25)
        a.name = "A"
        try document.appendMain(a)
        var b = S2Clip()
        b.name = "B"
        b.durationSeconds = 1.0
        b.inSeconds = 0
        b.outSeconds = 1.0
        try document.appendMain(b)
        XCTAssertEqual(document.durationSeconds, 3.25, accuracy: 1e-9)
        let newDuration = try document.applyBeatVariableSpeed(clipId: document.mainStoryline[0].id, grid: grid, pattern: pattern)
        XCTAssertEqual(newDuration, 2.0, accuracy: 1e-9)
        XCTAssertEqual(document.mainStoryline[0].durationSeconds, 2.0, accuracy: 1e-9)
        XCTAssertEqual(document.mainStoryline[1].startSeconds, 2.0, accuracy: 1e-9, "the later clip ripples left by the 0.25 s saved")
        XCTAssertEqual(document.durationSeconds, 3.0, accuracy: 1e-9)
        XCTAssertTrue(document.validate().isEmpty)
        XCTAssertThrowsError(try document.applyBeatVariableSpeed(clipId: UUID(), grid: grid, pattern: pattern))
    }
}
