import XCTest
@testable import CatCutKit

// MARK: - Subtitle zoom tests (S8, plan §1.5-5)
//
// The generated scale keyframes are REAL KeyframeTrack points on
// the clip: every assertion reads them back through
// KeyframeTrack.value(at:) / clip.keyframeValue(.scale, at:) —
// the same evaluation the shared render path uses — so a passing
// test means preview and export both see the zoom.

final class SubtitleZoomTests: XCTestCase {

    private func cue(_ start: Double, _ end: Double, _ text: String) -> SubtitleCue {
        SubtitleCue(startSeconds: start, endSeconds: end, primary: text)
    }

    // MARK: Emphasis detection

    func testEmphasisDetection() {
        XCTAssertTrue(SubtitleZoomGenerator.isEmphasis("Wow!"))
        XCTAssertTrue(SubtitleZoomGenerator.isEmphasis("太棒了！"))
        XCTAssertTrue(SubtitleZoomGenerator.isEmphasis("THIS IS HUGE"))
        XCTAssertTrue(SubtitleZoomGenerator.isEmphasis("Really?"), "short question (7 chars) is emphasis")
        XCTAssertFalse(SubtitleZoomGenerator.isEmphasis("Hello world today"))
        XCTAssertFalse(SubtitleZoomGenerator.isEmphasis("What is happening here?"), "long question (23 chars) is not emphasis")
        XCTAssertFalse(SubtitleZoomGenerator.isEmphasis("It is ok"))
        XCTAssertFalse(SubtitleZoomGenerator.isEmphasis(""))
        XCTAssertFalse(SubtitleZoomGenerator.isEmphasis("   "))
    }

    // MARK: Single emphasis cue

    func testSingleEmphasisCueZoomsToCap() {
        let plan = SubtitleZoomGenerator.generate(
            cues: [cue(1.0, 3.0, "Wow!")], clipDuration: 10)
        XCTAssertEqual(plan.emphasisCueCount, 1)
        XCTAssertEqual(plan.normalCueCount, 0)
        XCTAssertEqual(plan.maxScale, 1.6, accuracy: 1e-9)
        XCTAssertEqual(plan.track.property, .scale)
        // (0,1.0) (1.0,1.0) (1.15,1.6) (2.85,1.6) (3.0,1.0) (10,1.0).
        XCTAssertEqual(plan.track.points.count, 6)
        XCTAssertEqual(plan.track.value(at: 0.5), 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 1.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 1.15), 1.6, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 2.0), 1.6, accuracy: 1e-9, "peak holds through the cue")
        XCTAssertEqual(plan.track.value(at: 2.85), 1.6, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 3.0), 1.0, accuracy: 1e-9, "pause eases back to 1.0")
        XCTAssertEqual(plan.track.value(at: 5.0), 1.0, accuracy: 1e-9, "silence sits at 1.0")
        XCTAssertEqual(plan.track.value(at: 10.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.silenceSegments.count, 2)
        XCTAssertEqual(plan.silenceSegments[0].start, 0, accuracy: 1e-9)
        XCTAssertEqual(plan.silenceSegments[0].end, 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.silenceSegments[1].start, 3.0, accuracy: 1e-9)
        XCTAssertEqual(plan.silenceSegments[1].end, 10.0, accuracy: 1e-9)
    }

    func testNormalCuePeaksLowerThanEmphasis() {
        let plan = SubtitleZoomGenerator.generate(
            cues: [cue(1.0, 3.0, "Hello world today")], clipDuration: 10)
        XCTAssertEqual(plan.emphasisCueCount, 0)
        XCTAssertEqual(plan.normalCueCount, 1)
        XCTAssertEqual(plan.maxScale, 1.15, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 2.0), 1.15, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 0.5), 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.track.points.count, 6)
    }

    func testEmphasisPeakIsCappedAtOnePointSix() {
        var options = SubtitleZoomOptions()
        options.emphasisPeak = 2.0
        XCTAssertEqual(options.emphasisPeak, 1.6, accuracy: 1e-9, "init clamps the cap")
        let plan = SubtitleZoomGenerator.generate(
            cues: [cue(0.0, 2.0, "Wow!")], clipDuration: 4, options: options)
        XCTAssertEqual(plan.maxScale, 1.6, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 1.0), 1.6, accuracy: 1e-9)
        // A custom lower cap is honoured too.
        let low = SubtitleZoomOptions(emphasisPeak: 1.3)
        let lowPlan = SubtitleZoomGenerator.generate(
            cues: [cue(0.0, 2.0, "Wow!")], clipDuration: 4, options: low)
        XCTAssertEqual(lowPlan.maxScale, 1.3, accuracy: 1e-9)
        XCTAssertEqual(lowPlan.track.value(at: 1.0), 1.3, accuracy: 1e-9)
    }

    // MARK: Gaps — ease back vs peak-to-peak

    func testLongGapEasesBackToOne() {
        let plan = SubtitleZoomGenerator.generate(
            cues: [cue(1.0, 2.0, "Hello world today"), cue(3.0, 4.0, "Wow!")],
            clipDuration: 10)
        XCTAssertEqual(plan.track.value(at: 2.0), 1.0, accuracy: 1e-9, "1.0 s gap eases back at cue end")
        XCTAssertEqual(plan.track.value(at: 2.5), 1.0, accuracy: 1e-9, "mid-gap silence is 1.0")
        XCTAssertEqual(plan.track.value(at: 3.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 3.5), 1.6, accuracy: 1e-9)
        XCTAssertEqual(plan.emphasisCueCount, 1)
        XCTAssertEqual(plan.normalCueCount, 1)
        XCTAssertEqual(plan.silenceSegments.count, 3, "leading + mid + trailing")
    }

    func testShortGapTransitionsPeakToPeakWithoutDipping() {
        let plan = SubtitleZoomGenerator.generate(
            cues: [cue(1.0, 2.0, "Hello world today"), cue(2.2, 3.2, "Wow!")],
            clipDuration: 10)
        // The 0.2 s gap is below the 0.3 s threshold: no 1.0 point
        // may appear between the two cues.
        let between = plan.track.points.filter { $0.time > 1.0 && $0.time < 3.2 }
        XCTAssertFalse(between.contains { $0.value == 1.0 }, "short gap must not dip to 1.0: \(between)")
        XCTAssertEqual(plan.track.value(at: 2.1), 1.15, accuracy: 1e-9, "holds the first peak across the gap")
        XCTAssertEqual(plan.track.value(at: 2.5), 1.6, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 3.2), 1.0, accuracy: 1e-9, "eases back after the last cue")
    }

    // MARK: Edge cases

    func testNoCuesGivesFlatOnePointZeroTrack() {
        let plan = SubtitleZoomGenerator.generate(cues: [], clipDuration: 10)
        XCTAssertEqual(plan.track.points.count, 2)
        XCTAssertEqual(plan.track.value(at: 0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 5), 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 10), 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.maxScale, 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.silenceSegments.count, 1)
        XCTAssertEqual(plan.silenceSegments[0].start, 0, accuracy: 1e-9)
        XCTAssertEqual(plan.silenceSegments[0].end, 10, accuracy: 1e-9)
    }

    func testVeryShortCueStillReachesItsPeak() {
        // 0.1 s cue: ease clamps to half the duration (0.05 s).
        let plan = SubtitleZoomGenerator.generate(
            cues: [cue(1.0, 1.1, "Hello world today")], clipDuration: 4)
        XCTAssertEqual(plan.track.points.count, 5)
        XCTAssertEqual(plan.track.value(at: 1.05), 1.15, accuracy: 1e-9)
        XCTAssertEqual(plan.track.value(at: 1.1), 1.0, accuracy: 1e-9)
    }

    func testCuesOutsideClipAreClippedAndInvalidOnesDropped() {
        let plan = SubtitleZoomGenerator.generate(
            cues: [
                cue(-2.0, 1.0, "Hello world today"),
                cue(9.0, 12.0, "Wow!"),
                cue(5.0, 5.0, "empty"),
                cue(7.0, 6.0, "inverted"),
            ],
            clipDuration: 10)
        XCTAssertEqual(plan.normalCueCount, 1)
        XCTAssertEqual(plan.emphasisCueCount, 1)
        XCTAssertEqual(plan.track.value(at: 0.5), 1.15, accuracy: 1e-9, "first cue clipped to start at 0")
        XCTAssertEqual(plan.track.value(at: 9.5), 1.6, accuracy: 1e-9, "second cue clipped to end at 10")
    }

    func testSilenceSegmentsHelper() {
        let segments = SubtitleZoomGenerator.silenceSegments(
            cues: [cue(1.0, 2.0, "a"), cue(5.0, 6.0, "b")], clipDuration: 10)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0].start, 0, accuracy: 1e-9)
        XCTAssertEqual(segments[0].end, 1.0, accuracy: 1e-9)
        XCTAssertEqual(segments[1].start, 2.0, accuracy: 1e-9)
        XCTAssertEqual(segments[1].end, 5.0, accuracy: 1e-9)
        XCTAssertEqual(segments[2].start, 6.0, accuracy: 1e-9)
        XCTAssertEqual(segments[2].end, 10.0, accuracy: 1e-9)
        // Gaps below the threshold are not silence.
        XCTAssertEqual(
            SubtitleZoomGenerator.silenceSegments(
                cues: [cue(1.0, 2.0, "a"), cue(2.2, 3.0, "b")], clipDuration: 4).count, 2)
    }

    // MARK: Apply — real keyframes on a real clip

    func testApplyToClipWritesScaleTrackAndKeepsOtherTracks() throws {
        var clip = makeClip(name: "Clip", duration: 10, mediaId: UUID())
        clip.keyframes = [KeyframeTrack(property: .opacity, points: [KeyframePoint(time: 0, value: 0.5)])]
        let plan = SubtitleZoomGenerator.apply(
            to: &clip, cues: [cue(1.0, 3.0, "Wow!")])
        XCTAssertEqual(plan.maxScale, 1.6, accuracy: 1e-9)
        // The scale track is a real, editable track on the clip.
        let scale = clip.keyframes.first { $0.property == .scale }
        XCTAssertNotNil(scale)
        XCTAssertEqual(scale?.points.count, 6)
        XCTAssertEqual(clip.keyframeValue(.scale, at: 2.0), 1.6, accuracy: 1e-9)
        XCTAssertEqual(clip.keyframeValue(.scale, at: 5.0), 1.0, accuracy: 1e-9)
        // The pre-existing opacity track is untouched.
        XCTAssertEqual(clip.keyframes.filter { $0.property == .opacity }.count, 1)
        XCTAssertEqual(clip.keyframeValue(.opacity, at: 0), 0.5, accuracy: 1e-9)
        // Re-applying replaces the old scale track instead of stacking.
        _ = SubtitleZoomGenerator.apply(to: &clip, cues: [cue(1.0, 3.0, "Hello world today")])
        XCTAssertEqual(clip.keyframes.filter { $0.property == .scale }.count, 1)
        XCTAssertEqual(clip.keyframeValue(.scale, at: 2.0), 1.15, accuracy: 1e-9)
    }

    func testApplyToDocumentConvertsTimelineTimesToClipLocal() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 4, mediaId: UUID()))
        let clipB = makeClip(name: "B", duration: 6, mediaId: UUID())
        try document.appendMain(clipB)
        // Timeline cue 5.0–7.0 on clip B (starts at 4.0) = local 1.0–3.0.
        let plan = try SubtitleZoomGenerator.apply(
            to: &document, clipId: clipB.id, cues: [cue(5.0, 7.0, "Wow!")])
        XCTAssertEqual(plan.maxScale, 1.6, accuracy: 1e-9)
        let stored = document.mainStoryline[1]
        XCTAssertEqual(stored.keyframeValue(.scale, at: 6.0), 1.6, accuracy: 1e-9)
        XCTAssertEqual(stored.keyframeValue(.scale, at: 4.5), 1.0, accuracy: 1e-9)
        // Clip A is untouched.
        XCTAssertTrue(document.mainStoryline[0].keyframes.isEmpty)
    }

    func testApplyToDocumentThrowsForUnknownClip() {
        var document = TimelineDocument()
        XCTAssertThrowsError(
            try SubtitleZoomGenerator.apply(
                to: &document, clipId: UUID(), cues: [cue(0.0, 1.0, "Wow!")])
        ) { error in
            guard case TimelineError.clipNotFound = error else {
                return XCTFail("expected clipNotFound, got \(error)")
            }
        }
    }

    func testGeneratedTrackSurvivesDocumentJSONRoundTrip() throws {
        var document = TimelineDocument()
        let clip = makeClip(name: "Clip", duration: 10, mediaId: UUID())
        try document.appendMain(clip)
        document.subtitles = SubtitleTrack()
        document.subtitles?.cues = [cue(1.0, 3.0, "Wow!")]
        _ = try SubtitleZoomGenerator.apply(
            to: &document, clipId: clip.id, cues: document.subtitles!.cues)
        let decoded = try JSONDecoder().decode(TimelineDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded.mainStoryline[0].keyframeValue(.scale, at: 2.0), 1.6, accuracy: 1e-9)
        XCTAssertEqual(decoded.mainStoryline[0].keyframeValue(.scale, at: 5.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(decoded.subtitles?.cues.count, 1)
    }

    func testViewModelGeneratesZoomForSelectedClip() throws {
        var document = TimelineDocument()
        let clip = makeClip(name: "Clip", duration: 10, mediaId: UUID())
        try document.appendMain(clip)
        document.subtitles = SubtitleTrack()
        document.subtitles?.cues = [cue(1.0, 3.0, "Wow!")]
        let viewModel = TimelineViewModel(document: document)
        viewModel.selectClip(id: clip.id)
        let plan = viewModel.generateSubtitleZoomForSelectedClip()
        XCTAssertNotNil(plan)
        XCTAssertEqual(plan?.maxScale ?? -1, 1.6, accuracy: 1e-9)
        XCTAssertNil(viewModel.lastError)
        XCTAssertEqual(viewModel.document.mainStoryline[0].keyframeValue(.scale, at: 2.0) ?? -1, 1.6, accuracy: 1e-9)
        // No selection -> nil + readable error, no crash.
        viewModel.selectClip(id: nil)
        XCTAssertNil(viewModel.generateSubtitleZoomForSelectedClip())
        XCTAssertNotNil(viewModel.lastError)
    }
}
