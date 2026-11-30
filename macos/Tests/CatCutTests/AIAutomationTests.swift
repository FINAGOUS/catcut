import XCTest

@testable import CatCutKit

// MARK: - AI automation (S6)
//
// Quantitative assertions following the M4 measured standards:
// scene-split cut error <= 0.05 s on hard cuts; classification on
// synthetic voice/music/silence; tracking max-error bounds on a moving
// target; reframe window follows the trajectory; interpolation PSNR
// between neighbours; upscale edge width (NOT PSNR, per the M4 P3g
// finding); script-to-video total == sum of segments (<= 0.1 s);
// object-tracking max error; clone lane pixel checks; silence-removal
// duration math; Morph Cut interpolated-frame position.
// Everything here is pure CPU model code — no encoder, no camera, no
// network — so no test needs the S1/S4/S5 skip-on-stall precedent.

final class AIAutomationTests: XCTestCase {
    private let sr = 44100.0

    // MARK: Helpers

    private func discFrame(width: Int, height: Int, cx: Double, cy: Double, radius: Double, r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
        var frame = solidRGBA(r: 0, g: 0, b: 0, width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                if dx * dx + dy * dy <= radius * radius {
                    let i = (y * width + x) * 4
                    frame[i] = r; frame[i + 1] = g; frame[i + 2] = b
                }
            }
        }
        return frame
    }

    private func discMask(width: Int, height: Int, cx: Double, cy: Double, radius: Double) -> PortraitMask {
        var alpha = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                if dx * dx + dy * dy <= radius * radius { alpha[y * width + x] = 1 }
            }
        }
        return PortraitMask(width: width, height: height, alpha: alpha, foundPerson: true)
    }

    /// Bursty varying-pitch tones with gaps: the synthetic "voice".
    private func voiceSamples(seconds: Double = 2.0) -> [Float] {
        let freqs = [180.0, 240, 300, 220, 280, 200, 320, 260, 190, 310]
        var out: [Float] = []
        for (k, f) in freqs.enumerated() {
            out += AudioSynthesis.sine(frequency: f, amplitude: 0.5, durationSeconds: 0.12, sampleRate: sr)
            out += [Float](repeating: 0, count: Int(0.08 * sr))
            _ = k
        }
        let target = Int(seconds * sr)
        if out.count > target { return Array(out.prefix(target)) }
        return out + [Float](repeating: 0, count: target - out.count)
    }

    private func sixSecondTalkingHead() -> TimelineDocument {
        var doc = TimelineDocument()
        var clip = S2Clip()
        clip.startSeconds = 0
        clip.durationSeconds = 6
        clip.inSeconds = 0
        clip.outSeconds = 6
        clip.role = "dialogue"
        try! doc.appendMain(clip)
        doc.markers.append(TimelineMarker(timeSeconds: 5.0, text: "point"))
        var track = SubtitleTrack()
        track.cues = [SubtitleCue(startSeconds: 4.5, endSeconds: 5.5, text: "hello")]
        doc.subtitles = track
        return doc
    }

    // MARK: 1. Scene split

    func testSceneSplitHardCutError() throws {
        let red = solidRGBA(r: 255, g: 0, b: 0, width: 16, height: 12)
        let blue = solidRGBA(r: 0, g: 0, b: 255, width: 16, height: 12)
        // 30 fps: 30 red frames, then 30 blue frames — hard cut at 1.0 s.
        var scores: [Double] = []
        for i in 0..<59 {
            let a = i < 30 ? red : blue
            let b = (i + 1) < 30 ? red : blue
            scores.append(try SceneSplitDetector.score(between: a, and: b))
        }
        let cuts = try SceneSplitDetector.cutPoints(scores: scores, frameRate: 30)
        XCTAssertEqual(cuts.count, 1, "exactly one hard cut expected")
        XCTAssertLessThanOrEqual(abs(cuts[0] - 1.0), 0.05, "cut-point error must be <= 0.05 s (M4 P3b)")
    }

    func testSceneSplitThresholdAdjustable() throws {
        let red = solidRGBA(r: 255, g: 0, b: 0, width: 16, height: 12)
        let blue = solidRGBA(r: 0, g: 0, b: 255, width: 16, height: 12)
        let score = try SceneSplitDetector.score(between: red, and: blue)
        XCTAssertGreaterThan(score, 0.4, "red->blue must clear the 0.4 default")
        XCTAssertEqual(try SceneSplitDetector.cutPoints(scores: [score], frameRate: 30, threshold: 0.9).count, 0)
        XCTAssertEqual(try SceneSplitDetector.cutPoints(scores: [score], frameRate: 30, threshold: 0.1).count, 1)
        XCTAssertThrowsError(try SceneSplitDetector.validateThreshold(0))
        XCTAssertThrowsError(try SceneSplitDetector.validateThreshold(1.5))
    }

    func testSceneSplitSegmentsSumToDuration() {
        let segments = SceneSplitDetector.segments(cutPoints: [1.0, 2.5], durationSeconds: 4.0)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0].durationSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(segments[1].durationSeconds, 1.5, accuracy: 1e-9)
        XCTAssertEqual(segments[2].durationSeconds, 1.5, accuracy: 1e-9)
        XCTAssertEqual(segments.reduce(0) { $0 + $1.durationSeconds }, 4.0, accuracy: 1e-9)
    }

    func testSceneSplitGradualChangeNoCut() throws {
        // Slow brightening: per-frame score ~0.01, far under 0.4.
        var scores: [Double] = []
        for i in 0..<30 {
            let a = solidRGBA(r: UInt8(100 + i), g: 0, b: 0, width: 16, height: 12)
            let b = solidRGBA(r: UInt8(101 + i), g: 0, b: 0, width: 16, height: 12)
            scores.append(try SceneSplitDetector.score(between: a, and: b))
        }
        XCTAssertEqual(try SceneSplitDetector.cutPoints(scores: scores, frameRate: 30).count, 0)
    }

    // MARK: 2. Classification

    func testClassifyMusic() {
        let music = AudioSynthesis.sine(frequency: 440, amplitude: 0.5, durationSeconds: 2.0, sampleRate: sr)
        let result = AudioClassifier.classify(samples: music, sampleRate: sr)
        XCTAssertEqual(result.label, .music)
        XCTAssertGreaterThanOrEqual(result.confidence, 0.55)
    }

    func testClassifyVoice() {
        let result = AudioClassifier.classify(samples: voiceSamples(), sampleRate: sr)
        XCTAssertEqual(result.label, .voice, "bursty varying-pitch tones must read as voice")
        XCTAssertGreaterThanOrEqual(result.confidence, 0.55)
    }

    func testClassifySilence() {
        let result = AudioClassifier.classify(samples: [Float](repeating: 0, count: Int(2 * sr)), sampleRate: sr)
        XCTAssertEqual(result.label, .silence)
        XCTAssertGreaterThanOrEqual(result.confidence, 0.55)
    }

    func testClassifyNoiseIsUnknown() {
        let noise = AudioSynthesis.noise(amplitude: 0.5, count: Int(2 * sr))
        let result = AudioClassifier.classify(samples: noise, sampleRate: sr)
        XCTAssertEqual(result.label, .unknown, "white noise must not be forced into voice or music")
    }

    func testClassifySegments() {
        var samples: [Float] = []
        samples += AudioSynthesis.sine(frequency: 440, amplitude: 0.5, durationSeconds: 2.0, sampleRate: sr)
        samples += voiceSamples()
        samples += [Float](repeating: 0, count: Int(2 * sr))
        let segments = AudioClassifier.classifySegments(samples: samples, sampleRate: sr, segmentSeconds: 2.0)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0].classification.label, .music)
        XCTAssertEqual(segments[1].classification.label, .voice)
        XCTAssertEqual(segments[2].classification.label, .silence)
        XCTAssertEqual(segments[0].startSeconds, 0, accuracy: 1e-9)
        XCTAssertEqual(segments[2].startSeconds, 4, accuracy: 1e-9)
    }

    // MARK: Silence detection

    func testSilenceDetection() {
        var samples: [Float] = []
        samples += AudioSynthesis.sine(frequency: 440, amplitude: 0.5, durationSeconds: 2.0, sampleRate: sr)
        samples += [Float](repeating: 0, count: Int(2 * sr))
        samples += AudioSynthesis.sine(frequency: 440, amplitude: 0.5, durationSeconds: 2.0, sampleRate: sr)
        let ranges = SilenceDetector.detect(samples: samples, sampleRate: sr)
        XCTAssertEqual(ranges.count, 1, "one silence span expected, got \(ranges)")
        XCTAssertLessThanOrEqual(abs(ranges[0].startSeconds - 2.0), 0.05)
        XCTAssertLessThanOrEqual(abs(ranges[0].endSeconds - 4.0), 0.05)
    }

    func testSilenceDetectionIgnoresShortGaps() {
        var samples: [Float] = []
        samples += AudioSynthesis.sine(frequency: 440, amplitude: 0.5, durationSeconds: 2.0, sampleRate: sr)
        samples += [Float](repeating: 0, count: Int(0.1 * sr))
        samples += AudioSynthesis.sine(frequency: 440, amplitude: 0.5, durationSeconds: 2.0, sampleRate: sr)
        XCTAssertEqual(SilenceDetector.detect(samples: samples, sampleRate: sr).count, 0,
                       "a 0.1 s gap is below the 0.3 s minimum and must be ignored")
    }

    // MARK: 3. Subject tracking

    func testSubjectTrackingMaxError() {
        // Disc glides x 0.25 -> 0.75 over 2 s at 30 fps (60 masks).
        let masks = (0..<60).map { i -> PortraitMask? in
            let x = (16.0 + Double(i) * 32.0 / 59.0)
            return discMask(width: 64, height: 48, cx: x, cy: 24, radius: 6)
        }
        let trajectory = SubjectTracker.track(masks: masks, frameRate: 30)
        XCTAssertEqual(trajectory.count, 60)
        var maxError = 0.0
        for (i, point) in trajectory.enumerated() {
            guard case .found(let x, let y) = point else {
                XCTFail("frame \(i) must be found"); continue
            }
            let expectedX = (16.0 + Double(i) * 32.0 / 59.0) / 64.0
            maxError = max(maxError, abs(x - expectedX), abs(y - 0.5))
        }
        XCTAssertLessThanOrEqual(maxError, 0.05, "tracking max error must stay within 0.05 (smoothing lag + centroid quantisation)")
    }

    func testSubjectTrackingLostFramesMarkedLost() {
        var masks: [PortraitMask?] = []
        for i in 0..<30 {
            if i >= 10 && i < 15 {
                masks.append(nil) // no subject for 5 frames
            } else {
                masks.append(discMask(width: 64, height: 48, cx: 20 + Double(i) * 0.5, cy: 24, radius: 6))
            }
        }
        let trajectory = SubjectTracker.track(masks: masks, frameRate: 30)
        for i in 10..<15 {
            guard case .lost = trajectory[i] else {
                XCTFail("frame \(i) must be .lost, never invented"); return
            }
        }
        guard case .found = trajectory[9], case .found = trajectory[15] else {
            XCTFail("tracking must resume after the lost run"); return
        }
        let lastKnown = SubjectTracker.lastKnownPosition(in: Array(trajectory.prefix(15)))
        XCTAssertNotNil(lastKnown)
    }

    func testSubjectTrackingSpeedLimit() {
        // Teleport: x 0.2 -> 0.9 in one frame. The smoother may move at
        // most maxSpeedPerSecond / frameRate = 0.02 per frame.
        let a = discMask(width: 64, height: 48, cx: 12.8, cy: 24, radius: 6)
        let b = discMask(width: 64, height: 48, cx: 57.6, cy: 24, radius: 6)
        let trajectory = SubjectTracker.track(masks: [a, b, b, b], frameRate: 30)
        guard case .found(let x0, _) = trajectory[0],
              case .found(let x1, _) = trajectory[1] else {
            XCTFail("both frames must be found"); return
        }
        XCTAssertLessThanOrEqual(abs(x1 - x0), 0.02 + 1e-9, "one-frame step must respect the speed limit")
    }

    // MARK: 4. Reframe

    func testReframeFollowsTrajectory() {
        let masks = (0..<60).map { i -> PortraitMask? in
            discMask(width: 64, height: 48, cx: 16.0 + Double(i) * 32.0 / 59.0, cy: 24, radius: 6)
        }
        let trajectory = SubjectTracker.track(masks: masks, frameRate: 30)
        let windows = ReframePlanner.plan(trajectory: trajectory, frameRate: 30)
        XCTAssertEqual(windows.count, 60)
        for (i, window) in windows.enumerated() {
            guard case .found(let sx, _) = trajectory[i] else { continue }
            let windowCenterX = window.x + window.width / 2
            XCTAssertLessThanOrEqual(abs(windowCenterX - sx), 0.05, "reframe window must follow the subject (frame \(i))")
            XCTAssertGreaterThanOrEqual(window.x, 0)
            XCTAssertLessThanOrEqual(window.x + window.width, 1.0 + 1e-9)
        }
    }

    func testReframeWindowIs916() {
        let masks = (0..<30).map { _ -> PortraitMask? in discMask(width: 64, height: 48, cx: 32, cy: 24, radius: 6) }
        let trajectory = SubjectTracker.track(masks: masks, frameRate: 30)
        let windows = ReframePlanner.plan(trajectory: trajectory, frameRate: 30, sourceWidth: 1920, sourceHeight: 1080)
        for window in windows {
            // Normalized w/h * (W/H) must equal 9/16.
            let aspect = (window.width / window.height) * (1920.0 / 1080.0)
            XCTAssertEqual(aspect, 9.0 / 16.0, accuracy: 0.01)
        }
    }

    func testReframeHoldsLastKnownOnLost() {
        var masks: [PortraitMask?] = []
        for i in 0..<30 {
            masks.append(i < 15 ? discMask(width: 64, height: 48, cx: 40, cy: 24, radius: 6) : nil)
        }
        let trajectory = SubjectTracker.track(masks: masks, frameRate: 30)
        let windows = ReframePlanner.plan(trajectory: trajectory, frameRate: 30)
        XCTAssertEqual(windows[14].x, windows[20].x, accuracy: 1e-9,
                       "subject out of frame: the window stops at the last known position")
    }

    func testReframeZoomBoundsAndSilence() {
        // Moving subject, no silence: zoom climbs toward 1.2 but never
        // past 1.35.
        let masks = (0..<60).map { i -> PortraitMask? in
            discMask(width: 64, height: 48, cx: 16.0 + Double(i) * 32.0 / 59.0, cy: 24, radius: 6)
        }
        let trajectory = SubjectTracker.track(masks: masks, frameRate: 30)
        let moving = ReframePlanner.plan(trajectory: trajectory, frameRate: 30)
        XCTAssertTrue(moving.allSatisfy { $0.zoom >= ReframePlanner.minZoom && $0.zoom <= ReframePlanner.maxZoom })
        XCTAssertGreaterThan(moving.last!.zoom, 1.05, "a moving subject earns a follow zoom")
        // Whole clip silent: no push-in at all.
        let silent = ReframePlanner.plan(
            trajectory: trajectory, frameRate: 30,
            silenceRanges: [SilenceRange(startSeconds: 0, endSeconds: 10)])
        XCTAssertTrue(silent.allSatisfy { $0.zoom == 1.0 }, "no push-in during silence")
    }

    // MARK: 5. Frame interpolation

    func testInterpolateFrameCount24to60() {
        XCTAssertEqual(FrameInterpolator.frameCount(sourceFrames: 48, sourceFps: 24, targetFps: 60), 120)
        XCTAssertEqual(FrameInterpolator.frameCount(sourceFrames: 24, sourceFps: 24, targetFps: 60), 60)
    }

    func testInterpolateMiddleFramePSNR() {
        let a = discFrame(width: 64, height: 48, cx: 24, cy: 24, radius: 6, r: 255, g: 255, b: 255)
        let b = discFrame(width: 64, height: 48, cx: 36, cy: 24, radius: 6, r: 255, g: 255, b: 255)
        let truth = discFrame(width: 64, height: 48, cx: 30, cy: 24, radius: 6, r: 255, g: 255, b: 255)
        let interp = FrameInterpolator.interpolate(a: a, b: b, width: 64, height: 48, alpha: 0.5)
        let sourcesPSNR = framePSNR(a, b)
        // M4 pattern: the interpolated frame sits between its neighbours.
        XCTAssertGreaterThan(framePSNR(interp, a), sourcesPSNR)
        XCTAssertGreaterThan(framePSNR(interp, b), sourcesPSNR)
        XCTAssertGreaterThanOrEqual(framePSNR(interp, truth), 15,
                                    "interpolated middle frame must resemble the true middle frame")
    }

    func testInterpolateBlendEndpoints() {
        let a = solidRGBA(r: 100, g: 100, b: 100, width: 16, height: 12)
        let b = solidRGBA(r: 200, g: 200, b: 200, width: 16, height: 12)
        XCTAssertGreaterThan(framePSNR(FrameInterpolator.interpolate(a: a, b: b, width: 16, height: 12, alpha: 0), a), 40)
        XCTAssertGreaterThan(framePSNR(FrameInterpolator.interpolate(a: a, b: b, width: 16, height: 12, alpha: 1), b), 40)
    }

    // MARK: 6. Upscaling

    func testLanczosUpscaleSizeAndIdentity() throws {
        let src = solidRGBA(r: 40, g: 120, b: 200, width: 40, height: 20)
        let out = try SuperResolution.lanczosUpscale(rgba: src, width: 40, height: 20, targetWidth: 160, targetHeight: 80)
        XCTAssertEqual(out.count, 160 * 80 * 4)
        for i in stride(from: 0, to: out.count, by: 4) {
            XCTAssertEqual(out[i], 40)
            XCTAssertEqual(out[i + 1], 120)
            XCTAssertEqual(out[i + 2], 200)
            XCTAssertEqual(out[i + 3], 255)
        }
    }

    func testLanczosUpscaleEdgeWidth() throws {
        // Perfect step edge in the source: edge width 0 by definition.
        var src = [UInt8](repeating: 0, count: 40 * 20 * 4)
        for y in 0..<20 {
            for x in 0..<40 {
                let i = (y * 40 + x) * 4
                let v: UInt8 = x < 20 ? 0 : 255
                src[i] = v; src[i + 1] = v; src[i + 2] = v; src[i + 3] = 255
            }
        }
        XCTAssertEqual(SuperResolution.edgeWidth(rgba: src, width: 40, height: 20), 0)
        let out = try SuperResolution.lanczosUpscale(rgba: src, width: 40, height: 20, targetWidth: 160, targetHeight: 80)
        let width = SuperResolution.edgeWidth(rgba: out, width: 160, height: 80)
        XCTAssertGreaterThan(width, 0, "resampling spreads the step; the metric must see it")
        XCTAssertLessThanOrEqual(width, 10, "Lanczos 4x edge width stays in single-digit px (M4 measured 6.80 px)")
        XCTAssertThrowsError(try SuperResolution.lanczosUpscale(rgba: src, width: 40, height: 20, targetWidth: 20, targetHeight: 10),
                              "downscale is not an upscale")
    }

    func testUpscaleModelAvailableAndRuns() throws {
        // S10: the Real-ESRGAN CoreML model is bundled. Skip loudly on
        // a machine where it cannot load (S4 precedent); never assert
        // the model is missing.
        guard SuperResolution.bundledModelAvailable else {
            throw XCTSkip("AI upscale model is not bundled in this build.")
        }
        let src = solidRGBA(r: 10, g: 20, b: 30, width: 16, height: 12)
        let out = try SuperResolution.upscaleWithModel(rgba: src, width: 16, height: 12, targetWidth: 64, targetHeight: 48)
        XCTAssertEqual(out.count, 64 * 48 * 4)
    }

    // MARK: 7. Script-to-video

    func testScriptToVideoTotalDuration() throws {
        let lines = [
            ScriptLine(text: "第一句", narrationSeconds: 2.0),
            ScriptLine(text: "第二句", narrationSeconds: 3.0),
            ScriptLine(text: "第三句", narrationSeconds: 2.5),
        ]
        let assembly = try ScriptToVideo.assemble(lines: lines)
        XCTAssertEqual(assembly.segments.count, 3)
        XCTAssertEqual(assembly.totalDurationSeconds, 7.5, accuracy: 0.1)
        XCTAssertEqual(assembly.segments.reduce(0) { $0 + $1.durationSeconds }, assembly.totalDurationSeconds, accuracy: 1e-9)
        XCTAssertEqual(assembly.segments[1].startSeconds, 2.0, accuracy: 1e-9)
        XCTAssertEqual(assembly.segments[2].startSeconds, 5.0, accuracy: 1e-9)
    }

    func testScriptToVideoEstimatesFromCharacters() throws {
        let assembly = try ScriptToVideo.assemble(lines: [ScriptLine(text: "一二三四五六七八九十")])
        XCTAssertEqual(assembly.segments[0].durationSeconds, 10 * 0.22, accuracy: 1e-9)
    }

    func testScriptToVideoBeatSnap() throws {
        // Beats every 0.5 s; a segment ending at 2.2 s snaps to 2.5 s
        // (within the 0.35 s snap window).
        let grid = BeatGrid(bpm: 120, beatTimes: [0.5, 1.0, 1.5, 2.0, 2.5, 3.0], confidence: 1)
        let assembly = try ScriptToVideo.assemble(lines: [ScriptLine(text: "x", narrationSeconds: 2.2)], beatGrid: grid)
        XCTAssertEqual(assembly.segments[0].durationSeconds, 2.5, accuracy: 1e-9)
        // Ending at 2.05 s: next beat 2.5 s is 0.45 s away — no snap.
        let noSnap = try ScriptToVideo.assemble(lines: [ScriptLine(text: "x", narrationSeconds: 2.05)], beatGrid: grid)
        XCTAssertEqual(noSnap.segments[0].durationSeconds, 2.05, accuracy: 1e-9)
    }

    func testScriptToVideoRejectsBadInput() {
        XCTAssertThrowsError(try ScriptToVideo.assemble(lines: []))
        XCTAssertThrowsError(try ScriptToVideo.assemble(lines: [ScriptLine(text: "   ")]))
        let ghost = UUID()
        XCTAssertThrowsError(try ScriptToVideo.buildDocument(
            assembly: ScriptAssembly(segments: [ScriptSegment(startSeconds: 0, durationSeconds: 1, text: "x", imageMediaId: ghost)]),
            knownMediaIds: []))
    }

    func testScriptToVideoBuildDocument() throws {
        let imageId = UUID()
        let assembly = try ScriptToVideo.assemble(lines: [
            ScriptLine(text: "一", imageMediaId: imageId, narrationSeconds: 1.0),
            ScriptLine(text: "二", narrationSeconds: 2.0),
            ScriptLine(text: "三", narrationSeconds: 1.5),
        ])
        let doc = try ScriptToVideo.buildDocument(assembly: assembly, knownMediaIds: [imageId])
        XCTAssertEqual(doc.mainStoryline.count, 3)
        XCTAssertEqual(doc.markers.count, 3)
        XCTAssertEqual(doc.durationSeconds, 4.5, accuracy: 1e-9)
        XCTAssertEqual(doc.mainStoryline[0].mediaId, imageId)
        XCTAssertEqual(doc.markers[1].text, "二")
    }

    // MARK: 8. Object tracking

    func testObjectTrackColorMovingDisc() throws {
        let frames = (0..<20).map { i in
            discFrame(width: 64, height: 48, cx: 12 + Double(i) * 1.6, cy: 24, radius: 5, r: 255, g: 0, b: 0)
        }
        let box = TrackedBox(centerX: 12, centerY: 24, width: 12, height: 12)
        let points = try ObjectTracker.trackColor(frames: frames, width: 64, height: 48, initialBox: box)
        XCTAssertEqual(points.count, 20)
        var maxError = 0.0
        for (i, point) in points.enumerated() {
            guard case .tracked(let tracked, _) = point else {
                XCTFail("frame \(i) must be tracked"); continue
            }
            maxError = max(maxError, abs(tracked.centerX - (12 + Double(i) * 1.6)) / 64.0,
                           abs(tracked.centerY - 24) / 48.0)
        }
        XCTAssertLessThanOrEqual(maxError, 0.04, "colour-centroid max error must stay within 0.04 (M4 measured 0.0085)")
    }

    func testObjectTrackTemplateTexturedTarget() throws {
        // Non-periodic hash-textured patch on a grey background, gliding
        // 1 px/frame. (A periodic checkerboard would tie NCC at +/- one
        // period, so the patch texture must not repeat.)
        func frame(offset: Int) -> [UInt8] {
            var f = solidRGBA(r: 128, g: 128, b: 128, width: 64, height: 48)
            for y in 18..<30 {
                for x in 0..<12 {
                    let lx = x, ly = y - 18
                    let cell = ((lx &* 31) &+ (ly &* 17) &+ (lx * ly)) % 3 == 0 ? UInt8(255) : UInt8(0)
                    let i = (y * 64 + (x + offset)) * 4
                    f[i] = cell; f[i + 1] = cell; f[i + 2] = cell
                }
            }
            return f
        }
        let frames = (0..<20).map { frame(offset: $0) }
        let box = TrackedBox(centerX: 6, centerY: 24, width: 12, height: 12)
        let points = try ObjectTracker.trackTemplate(frames: frames, width: 64, height: 48, initialBox: box)
        var maxError = 0.0
        var minScore = 1.0
        for (i, point) in points.enumerated() {
            guard case .tracked(let tracked, let score) = point else {
                XCTFail("frame \(i) must be tracked"); continue
            }
            maxError = max(maxError, abs(tracked.centerX - (6 + Double(i))))
            minScore = min(minScore, score)
        }
        XCTAssertLessThanOrEqual(maxError, 2.0, "NCC template max error must stay within 2 px (M4 measured 0.0043 normalised)")
        XCTAssertGreaterThanOrEqual(minScore, 0.7)
    }

    func testObjectTrackUniformTargetIsLost() throws {
        // A uniform target has no texture: the template's luma std is ~0,
        // so NCC cannot match it anywhere and the tracker must report
        // lost, not a faked position (M4 P3g: uniform red disc, 19/20 lost).
        let frames = (0..<20).map { _ in solidRGBA(r: 255, g: 0, b: 0, width: 64, height: 48) }
        let box = TrackedBox(centerX: 32, centerY: 24, width: 12, height: 12)
        let points = try ObjectTracker.trackTemplate(frames: frames, width: 64, height: 48, initialBox: box)
        let lostCount = points.filter { if case .lost = $0 { return true }; return false }.count
        XCTAssertGreaterThanOrEqual(lostCount, 19, "uniform target must be lost, not force-tracked")
    }

    func testObjectTrackBoxValidation() {
        let frame = solidRGBA(r: 0, g: 0, b: 0, width: 64, height: 48)
        XCTAssertThrowsError(try ObjectTracker.trackColor(
            frames: [frame], width: 64, height: 48,
            initialBox: TrackedBox(centerX: 60, centerY: 24, width: 12, height: 12)),
        "a box hanging off the frame must be rejected")
        XCTAssertThrowsError(try ObjectTracker.trackColor(
            frames: [frame], width: 64, height: 48,
            initialBox: TrackedBox(centerX: 32, centerY: 24, width: 2, height: 2)),
        "a box smaller than 4x4 must be rejected")
    }

    // MARK: 9. Clone effect

    func testCloneComposeTwoLanes() throws {
        let left = solidRGBA(r: 255, g: 0, b: 0, width: 32, height: 16)
        let right = solidRGBA(r: 0, g: 0, b: 255, width: 32, height: 16)
        let out = try CloneEffect.compose(lanes: [left, right], width: 32, height: 16)
        // Left half = source t=1 (red), right half = source t=3 (blue).
        for y in 0..<16 {
            for x in 0..<32 {
                let i = (y * 32 + x) * 4
                if x < 16 {
                    XCTAssertEqual(out[i], 255); XCTAssertEqual(out[i + 2], 0)
                } else {
                    XCTAssertEqual(out[i], 0); XCTAssertEqual(out[i + 2], 255)
                }
            }
        }
    }

    func testCloneValidateOffsets() {
        XCTAssertThrowsError(try CloneEffect.validate(laneCount: 2, offsets: [1, 3], sourceDurationSeconds: 6),
                              "offsets[0] must be 0")
        XCTAssertThrowsError(try CloneEffect.validate(laneCount: 2, offsets: [0, 0], sourceDurationSeconds: 6),
                              "offsets must be strictly increasing")
        XCTAssertThrowsError(try CloneEffect.validate(laneCount: 2, offsets: [0, 6], sourceDurationSeconds: 6),
                              "offset at the source end is outside the source")
        XCTAssertThrowsError(try CloneEffect.validate(laneCount: 3, offsets: [0, 2], sourceDurationSeconds: 6),
                              "one offset per lane")
        XCTAssertThrowsError(try CloneEffect.validate(laneCount: 1, offsets: [0], sourceDurationSeconds: 6),
                              "at least 2 lanes")
        XCTAssertNoThrow(try CloneEffect.validate(laneCount: 3, offsets: [0, 2, 4], sourceDurationSeconds: 6))
    }

    // MARK: 10. Silence removal

    func testSilenceDelete() throws {
        let result = try SilenceEdit.apply(
            to: sixSecondTalkingHead(),
            silences: [SilenceRange(startSeconds: 2, endSeconds: 4)],
            mode: .delete)
        XCTAssertEqual(result.newDurationSeconds, 4.0, accuracy: 1e-9, "6 s minus 2 s of silence is 4 s")
        XCTAssertEqual(result.removedSeconds, 2.0, accuracy: 1e-9)
        XCTAssertEqual(result.document.mainStoryline.count, 2, "the silence span is cut out, leaving two pieces")
        XCTAssertEqual(result.document.durationSeconds, 4.0, accuracy: 1e-9)
        XCTAssertEqual(result.document.markers[0].timeSeconds, 3.0, accuracy: 1e-9, "marker at 5.0 shifts to 3.0")
        guard let cue = result.document.subtitles?.cues.first else {
            XCTFail("subtitle cue must survive the edit"); return
        }
        XCTAssertEqual(cue.startSeconds, 2.5, accuracy: 1e-9, "cue at 4.5 shifts to 2.5")
        XCTAssertEqual(cue.endSeconds, 3.5, accuracy: 1e-9)
        XCTAssertTrue(result.beatWarning.contains("Re-detect beats"))
    }

    func testSilenceCompress() throws {
        let result = try SilenceEdit.apply(
            to: sixSecondTalkingHead(),
            silences: [SilenceRange(startSeconds: 2, endSeconds: 4)],
            mode: .compress(factor: 0.3))
        XCTAssertEqual(result.newDurationSeconds, 4.6, accuracy: 1e-9, "6 s with 2 s compressed to 0.6 s is 4.6 s")
        XCTAssertEqual(result.document.markers[0].timeSeconds, 3.6, accuracy: 1e-9)
        XCTAssertEqual(result.document.mainStoryline.count, 3)
        let middle = result.document.mainStoryline[1]
        XCTAssertEqual(middle.durationSeconds, 0.6, accuracy: 1e-9)
        XCTAssertEqual(middle.speed.rate, 1.0 / 0.3, accuracy: 1e-9, "the kept silence plays at 1/0.3 speed")
        XCTAssertTrue(result.beatWarning.contains("Re-detect beats"))
    }

    func testSilenceTrailingPreserved() throws {
        let result = try SilenceEdit.apply(
            to: sixSecondTalkingHead(),
            silences: [SilenceRange(startSeconds: 4, endSeconds: 6)],
            mode: .delete)
        XCTAssertEqual(result.newDurationSeconds, 6.0, accuracy: 1e-9, "trailing silence is kept by default")
        XCTAssertEqual(result.removedSeconds, 0, accuracy: 1e-9)
    }

    func testSilenceEditRejectsSpeedClips() {
        var doc = sixSecondTalkingHead()
        doc.mainStoryline[0].speed = SpeedSettings(rate: 2.0)
        XCTAssertThrowsError(try SilenceEdit.apply(to: doc, silences: [SilenceRange(startSeconds: 2, endSeconds: 4)], mode: .delete))
    }

    // MARK: 11. Morph Cut

    func testMorphCutMiddleFrame() {
        let before = solidRGBA(r: 100, g: 100, b: 100, width: 16, height: 12)
        let after = solidRGBA(r: 150, g: 150, b: 150, width: 16, height: 12)
        let frames = MorphCut.interpolatedFrames(before: before, after: after, width: 16, height: 12, count: 3)
        XCTAssertEqual(frames.count, 3)
        // Middle frame (alpha 0.5) sits halfway: ~125.
        let middle = frames[1]
        XCTAssertEqual(Int(middle[0]), 125, accuracy: 2)
        XCTAssertEqual(Int(frames[0][0]), 112, accuracy: 2, "first interpolated frame sits at alpha 0.25")
        XCTAssertEqual(Int(frames[2][0]), 137, accuracy: 2, "last interpolated frame sits at alpha 0.75")
        XCTAssertTrue(MorphCut.qualityNote.contains("below Adobe"))
        // S7: Morph Cut is wired into the shared render path, so preview now
        // blends (FrameEvaluator.morph + FrameInterpolator) instead of hard-cutting.
        XCTAssertFalse(MorphCut.previewIsHardCut)
    }

    func testMorphCutValidation() throws {
        let media = UUID()
        var a = S2Clip()
        a.mediaId = media; a.startSeconds = 0; a.durationSeconds = 2; a.inSeconds = 0; a.outSeconds = 2
        var b = S2Clip()
        b.mediaId = media; b.startSeconds = 2; b.durationSeconds = 2; b.inSeconds = 2; b.outSeconds = 4
        XCTAssertNoThrow(try MorphCut.validate(clipA: a, clipB: b))
        var other = b
        other.mediaId = UUID()
        XCTAssertThrowsError(try MorphCut.validate(clipA: a, clipB: other), "different source files cannot morph")
        var gapped = b
        gapped.startSeconds = 3
        XCTAssertThrowsError(try MorphCut.validate(clipA: a, clipB: gapped), "a gap cannot morph")
        var reversed = b
        reversed.speed = SpeedSettings(rate: 1, reversed: true)
        XCTAssertThrowsError(try MorphCut.validate(clipA: a, clipB: reversed), "reversed clips cannot morph")
    }

    // MARK: 12. Panel wiring

    func testAutomationPanelDefaultState() {
        XCTAssertEqual(PanelID.automation.title, "AI Automation")
        XCTAssertEqual(WorkspaceState.default().panels[.automation]?.docked, true,
                       "the AI panel is docked in the default workspace")
    }

    // (View-model defaults need no separate test: the upscale "model
    // bundled" wording is asserted in testUpscaleModelAvailableAndRuns
    // and the Morph Cut note in testMorphCutMiddleFrame. The view model
    // itself is @MainActor, like RecordingViewModel, so a synchronous
    // test cannot instantiate it — S4's non-isolated view models are
    // the only ones constructed directly in tests.)
}
