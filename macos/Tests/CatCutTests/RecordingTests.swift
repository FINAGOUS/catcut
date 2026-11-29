import AVFoundation
import CoreMedia
import CoreVideo
import XCTest
@testable import CatCutKit

// MARK: - Recording tests (S5)
//
// Model/state-machine tests run anywhere (fake clock). Live capture is
// exercised only through a synthetic frame source: the runner has no
// shareable content and no mic/camera, so any test that needs the real
// encoder or real hardware degrades to XCTSkip with a reason (S1/S4
// precedent) — never a fake pass. Any test that encodes bounds its wait
// and skips on stall after retries; nothing here hangs CI.

/// Generates solid NV12 frames at the configured frame rate, standing in
/// for ScreenCaptureKit on a headless runner. The runner's throttled vCPU
/// delivers these well below 30 fps (the S5 CI run showed ~11 fps), so
/// tests coordinate on the emitted-frame COUNT, never on wall time.
final class SyntheticFrameSource: RecordingFrameSource {
    var onVideoFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    var onError: ((Error) -> Void)?

    var captureSize = CGSize(width: 640, height: 360)

    private var task: Task<Void, Never>?
    private let countLock = NSLock()
    private var _emittedCount = 0

    var emittedCount: Int {
        countLock.lock()
        defer { countLock.unlock() }
        return _emittedCount
    }

    /// Waits until at least `count` frames have been handed to the engine.
    /// Returns false on timeout (the source stalled — a test failure, not
    /// a skip: the source is ours, not the runner's hardware).
    func waitUntilEmitted(_ count: Int, timeoutSeconds: Double = 30) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while emittedCount < count {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    func start(with config: RecordingConfig) async throws {
        task = Task {
            let intervalNanoseconds = UInt64(1_000_000_000 / Int(config.frameRate))
            var index = 0
            while !Task.isCancelled {
                if let buffer = TestMediaFactory.makePixelBuffer(
                    width: 640, height: 360,
                    pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
                    onVideoFrame?(buffer, CMTime(value: CMTimeValue(index), timescale: 30))
                    countLock.lock()
                    _emittedCount += 1
                    countLock.unlock()
                }
                index += 1
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
            }
        }
    }

    func stop() async {
        task?.cancel()
        task = nil
    }
}

final class RecordingTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutS5Tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    // MARK: Config

    func testConfigValidation() throws {
        var config = RecordingConfig()
        XCTAssertNoThrow(try config.validate())
        config.frameRate = 24
        XCTAssertThrowsError(try config.validate(), "only 30/60 fps are supported")
        config.frameRate = 120
        XCTAssertThrowsError(try config.validate())
        config.frameRate = 60
        XCTAssertNoThrow(try config.validate())

        config = RecordingConfig()
        config.source.kind = .region
        config.source.region = CodableRect(x: 0, y: 0, width: 0, height: 1080)
        XCTAssertThrowsError(try config.validate(), "a zero-width region is invalid")
        config.source.region = CodableRect(x: 0, y: 0, width: 1920, height: 1080)
        XCTAssertNoThrow(try config.validate())

        config = RecordingConfig()
        config.cameraOverlay.widthFraction = 0.6
        XCTAssertThrowsError(try config.validate(), "overlay wider than half the frame is invalid")
        config.cameraOverlay.widthFraction = 0.25
        XCTAssertNoThrow(try config.validate())
        config.cameraOverlay.cornerRadius = 100
        XCTAssertThrowsError(try config.validate())
    }

    func testBitrateFormula() {
        // DogSC rule: pixels × fps / 6, 12 Mbps floor, 65/100/130 Mbps caps.
        let config = RecordingConfig()
        XCTAssertEqual(config.bitrateBitsPerSecond(width: 1920, height: 1080), 12_000_000,
                       "1920×1080@30 raw is 10,368,000 bps — the 12 Mbps floor binds")
        XCTAssertEqual(config.bitrateBitsPerSecond(width: 3840, height: 2160), 41_472_000,
                       "4K@30 raw is 41,472,000 bps — under the 100 Mbps cap")
        XCTAssertEqual(config.bitrateBitsPerSecond(width: 7680, height: 4320), 130_000_000,
                       "8K@30 raw is 331,776,000 bps — the 130 Mbps cap binds")
        var config60 = RecordingConfig()
        config60.frameRate = 60
        XCTAssertEqual(config60.bitrateBitsPerSecond(width: 1920, height: 1080), 20_736_000,
                       "1080p@60 raw is 20,736,000 bps — above the floor, under the cap")
    }

    // MARK: State machine

    func testStateMachineTransitions() throws {
        var session = RecordingSession()
        XCTAssertEqual(session.state, .idle)
        XCTAssertThrowsError(try session.pause(), "pause from idle is illegal")
        XCTAssertThrowsError(try session.resume(), "resume from idle is illegal")
        XCTAssertThrowsError(try session.mark(label: "x"), "mark from idle is illegal")
        XCTAssertThrowsError(try session.stop(), "stop from idle is illegal")
        try session.start()
        XCTAssertEqual(session.state, .recording)
        XCTAssertThrowsError(try session.start(), "double start is illegal")
        try session.pause()
        XCTAssertEqual(session.state, .paused)
        XCTAssertThrowsError(try session.pause(), "double pause is illegal")
        try session.resume()
        XCTAssertEqual(session.state, .recording)
        XCTAssertThrowsError(try session.resume(), "resume while recording is illegal")
        XCTAssertNoThrow(try session.mark(label: "A"))
        try session.stop()
        XCTAssertEqual(session.state, .finished)
        XCTAssertThrowsError(try session.start(), "a finished session does not restart")
    }

    func testPauseExcludesPausedTime() throws {
        var now = Date(timeIntervalSince1970: 1_000_000)
        var session = RecordingSession()
        session.clock = { now }
        try session.start()
        now = now.addingTimeInterval(2.0)
        try session.pause()
        now = now.addingTimeInterval(5.0)
        XCTAssertEqual(session.elapsedSeconds, 2.0, accuracy: 1e-9,
                       "elapsed time must freeze while paused")
        try session.resume()
        now = now.addingTimeInterval(3.0)
        XCTAssertEqual(session.elapsedSeconds, 5.0, accuracy: 1e-9,
                       "2 s + 3 s of recording, 5 s of pause excluded")
        let marker = try session.mark(label: "mid")
        XCTAssertEqual(marker.timeSeconds, 5.0, accuracy: 1e-9,
                       "marker timestamps use recorded (pause-excluded) time")
        try session.stop()
        XCTAssertEqual(session.elapsedSeconds, 5.0, accuracy: 1e-9)
        XCTAssertEqual(session.markers.count, 1)
    }

    func testMarkerLabelsAndTimelineMapping() throws {
        var now = Date(timeIntervalSince1970: 1_000_000)
        var session = RecordingSession()
        session.clock = { now }
        try session.start()
        let first = try session.mark(label: "")
        XCTAssertEqual(first.label, "Marker 1", "an empty label auto-numbers")
        now = now.addingTimeInterval(1.5)
        let second = try session.mark(label: "  Intro  ")
        XCTAssertEqual(second.label, "Intro", "labels are trimmed")
        XCTAssertEqual(second.timeSeconds, 1.5, accuracy: 1e-9)
        try session.stop()
        let timelineMarkers = session.timelineMarkers(clipStart: 4.0)
        XCTAssertEqual(timelineMarkers.map { $0.timeSeconds }, [4.0, 5.5])
        XCTAssertEqual(timelineMarkers.map { $0.text }, ["Marker 1", "Intro"])
        var document = TimelineDocument()
        for marker in timelineMarkers {
            document.addMarker(time: marker.timeSeconds, text: marker.text)
        }
        XCTAssertEqual(document.markers.map { $0.text }, ["Marker 1", "Intro"])
    }

    func testEngineRejectsCallsBeforeStart() async throws {
        let engine = RecordingEngine(frameSource: SyntheticFrameSource())
        XCTAssertThrowsError(try engine.pause())
        XCTAssertThrowsError(try engine.resume())
        XCTAssertThrowsError(try engine.mark(label: "x"))
        do {
            _ = try await engine.stop()
            XCTFail("stop before start must throw")
        } catch let error as RecordingError {
            if case .invalidTransition = error { /* expected */ } else {
                XCTFail("wrong error: \(error)")
            }
        }
    }

    // MARK: Diagnostics

    func testDiagnosticsRoundTripAndWrite() throws {
        var diagnostics = RecordingDiagnostics(
            config: RecordingConfig(),
            outputFileName: "recording.mp4", width: 1280, height: 720,
            startedAt: Date(timeIntervalSince1970: 1000))
        diagnostics.endedAt = Date(timeIntervalSince1970: 1002)
        diagnostics.durationSeconds = 2.0
        diagnostics.framesCaptured = 60
        diagnostics.framesDropped = 2
        diagnostics.audioSamplesSystem = 96000
        diagnostics.markers = [RecordingMarker(timeSeconds: 1.0, label: "Intro")]
        let url = dir.appendingPathComponent("recording.diagnostics.json")
        try diagnostics.write(to: url)
        let back = try RecordingDiagnostics.read(from: url)
        XCTAssertEqual(back, diagnostics, "diagnostics must round-trip through JSON")
        XCTAssertTrue(back.summaryLine.contains("60 frames"))
        XCTAssertTrue(back.summaryLine.contains("2 dropped"))
        XCTAssertTrue(back.summaryLine.contains("1 markers"))
        XCTAssertEqual(
            RecordingDiagnostics.diagnosticsURL(for: dir.appendingPathComponent("recording.mp4")),
            dir.appendingPathComponent("recording.diagnostics.json"),
            "diagnostics sit next to the recording")
    }

    // MARK: Enumeration degrades gracefully headless

    func testSourceEnumerationNeverThrows() async {
        // These must return (possibly empty) arrays on any machine, never
        // throw. On this runner both are expected empty — that is the skip
        // condition for live capture, not a failure.
        let displays = await RecordingSources.displays()
        let windows = await RecordingSources.windows()
        let microphones = RecordingSources.microphones()
        let cameras = RecordingSources.cameras()
        print("S5 enumeration: \(displays.count) displays, \(windows.count) windows, " +
              "\(microphones.count) microphones, \(cameras.count) cameras")
        XCTAssertNotNil(displays)
        XCTAssertNotNil(windows)
        XCTAssertNotNil(microphones)
        XCTAssertNotNil(cameras)
    }

    func testEngineFailsCleanlyWithNoShareableContent() async throws {
        guard await RecordingSources.displays().isEmpty,
              await RecordingSources.windows().isEmpty else {
            throw XCTSkip("this runner has shareable content; live capture needs a real Mac")
        }
        let engine = RecordingEngine()
        var config = RecordingConfig()
        config.outputDirectory = dir.path
        do {
            _ = try await engine.start(config: config)
            XCTFail("starting a display capture with no shareable content must fail")
        } catch let error as RecordingError {
            XCTAssertTrue(
                error == .noShareableContent || {
                    if case .captureFailed = error { return true }
                    return false
                }(),
                "expected noShareableContent or a clean capture failure, got \(error)")
        }
    }

    // MARK: Scripted capture (synthetic source, real writer)

    private func recordingConfig() -> RecordingConfig {
        var config = RecordingConfig()
        config.frameRate = 30
        config.outputDirectory = dir.path
        config.includeSystemAudio = false
        config.fileNameBase = "s5-test-\(UUID().uuidString)"
        return config
    }

    private func startEngine(_ engine: RecordingEngine, config: RecordingConfig) async throws -> URL {
        do {
            return try await engine.start(config: config)
        } catch let error as RecordingError {
            if case .encoderNotReady = error {
                throw XCTSkip("runner encoder stalled; scripted capture skipped (S1/S4 precedent)")
            }
            throw error
        }
    }

    private func stopEngine(_ engine: RecordingEngine) async throws -> RecordingResult {
        do {
            return try await engine.stop()
        } catch let error as RecordingError {
            if case .encoderNotReady = error {
                throw XCTSkip("runner encoder stalled; scripted capture skipped (S1/S4 precedent)")
            }
            throw error
        }
    }

    func testScriptedCaptureWritesPlayableFile() async throws {
        let source = SyntheticFrameSource()
        let engine = RecordingEngine(frameSource: source)
        _ = try await startEngine(engine, config: recordingConfig())
        // Coordinate on emitted frames, not wall time: the runner's
        // throttled vCPU delivers ~11 fps, not 30.
        let emitted36 = await source.waitUntilEmitted(36)
        XCTAssertTrue(emitted36, "synthetic source must emit 36 frames")
        let marker = try engine.mark(label: "Intro")
        let elapsedAtMark = engine.sessionSnapshot.elapsedSeconds
        XCTAssertEqual(marker.timeSeconds, elapsedAtMark, accuracy: 0.1,
                       "the marker must be stamped at the elapsed time when it was tapped")
        XCTAssertGreaterThan(marker.timeSeconds, 0.2, "marker must be stamped after recording starts")
        let emitted45 = await source.waitUntilEmitted(45)
        XCTAssertTrue(emitted45, "synthetic source must emit 45 frames")
        let result = try await stopEngine(engine)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path),
                      "the recording file must exist after stop")
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.diagnosticsURL.path),
                      "the diagnostics file must sit next to the recording")
        let diagnostics = try RecordingDiagnostics.read(from: result.diagnosticsURL)
        print("S5 capture: \(diagnostics.summaryLine)")
        XCTAssertGreaterThanOrEqual(diagnostics.framesCaptured, 40,
                                    "45 emitted frames must almost all be captured")
        XCTAssertLessThanOrEqual(diagnostics.framesCaptured, 48,
                                 "no more frames may be captured than were emitted (plus a couple racing stop)")
        XCTAssertLessThanOrEqual(diagnostics.framesDropped, 2,
                                 "the software encoder must keep up with synthetic 640×360")
        XCTAssertEqual(diagnostics.markers.count, 1)
        XCTAssertEqual(diagnostics.markers[0].label, "Intro")
        XCTAssertEqual(diagnostics.width, 640)
        XCTAssertEqual(diagnostics.height, 360)
        XCTAssertEqual(marker.timeSeconds, diagnostics.markers[0].timeSeconds, accuracy: 1e-9,
                       "the diagnostics must record the same marker the engine returned")
        // The recording is ordinary media: the S1 pipeline probes it.
        // File duration follows captured frames (45/30 = 1.5 s), NOT wall
        // time — the runner delivers frames slowly, so the session's
        // wall-clock elapsed time is longer than the file.
        let (item, probe) = try await MediaImporter.importFile(url: result.outputURL)
        XCTAssertTrue(probe.hasVideo, "the recording must probe as video")
        XCTAssertEqual(probe.videoCodec, "avc1", "recordings are H.264")
        XCTAssertEqual(probe.durationSeconds, Double(diagnostics.framesCaptured) / 30.0, accuracy: 0.15,
                       "file duration must equal captured frames at 30 fps")
        XCTAssertEqual(item.durationSeconds ?? 0, probe.durationSeconds, accuracy: 0.05)
        XCTAssertGreaterThanOrEqual(diagnostics.durationSeconds, probe.durationSeconds - 0.05,
                                    "the session must run at least as long as the file it wrote")
    }

    func testScriptedCapturePauseExcludesPausedTime() async throws {
        let source = SyntheticFrameSource()
        let engine = RecordingEngine(frameSource: source)
        _ = try await startEngine(engine, config: recordingConfig())
        let emitted21 = await source.waitUntilEmitted(21)
        XCTAssertTrue(emitted21, "synthetic source must emit 21 frames")
        try engine.pause()
        XCTAssertEqual(engine.sessionSnapshot.state, .paused)
        // Frames keep arriving while paused; the engine must skip them.
        let emitted39 = await source.waitUntilEmitted(39)
        XCTAssertTrue(emitted39, "synthetic source must emit 18 frames during the pause")
        try engine.resume()
        XCTAssertEqual(engine.sessionSnapshot.state, .recording)
        let emitted60 = await source.waitUntilEmitted(60)
        XCTAssertTrue(emitted60, "synthetic source must emit 21 frames after resume")
        let result = try await stopEngine(engine)
        print("S5 pause capture: \(result.diagnostics.summaryLine)")
        // 42 frames of active recording (21 + 21); the 18 paused frames
        // must not appear in the file.
        XCTAssertGreaterThanOrEqual(result.diagnostics.framesCaptured, 35,
                                    "42 active frames must almost all be captured")
        XCTAssertLessThanOrEqual(result.diagnostics.framesCaptured, 45,
                                 "paused frames must not be captured (plus a couple racing stop)")
        XCTAssertGreaterThanOrEqual(result.diagnostics.framesSkippedWhilePaused, 10,
                                    "frames arriving during the pause must be counted as skipped")
        let (_, probe) = try await MediaImporter.importFile(url: result.outputURL)
        XCTAssertEqual(probe.durationSeconds, Double(result.diagnostics.framesCaptured) / 30.0, accuracy: 0.2,
                       "the recorded file must not contain the paused stretch")
        XCTAssertEqual(probe.durationSeconds, 1.4, accuracy: 0.35,
                       "42 active frames at 30 fps is a 1.4 s file")
    }

    // MARK: Recording → timeline → export chain

    func testRecordingToTimelineToExportChain() async throws {
        let source = SyntheticFrameSource()
        let engine = RecordingEngine(frameSource: source)
        _ = try await startEngine(engine, config: recordingConfig())
        let emitted30 = await source.waitUntilEmitted(30)
        XCTAssertTrue(emitted30, "synthetic source must emit 30 frames")
        _ = try engine.mark(label: "Intro")
        let emitted39 = await source.waitUntilEmitted(39)
        XCTAssertTrue(emitted39, "synthetic source must emit 9 more frames")
        let result = try await stopEngine(engine)
        // Import via the S1 pipeline.
        let (item, _) = try await MediaImporter.importFile(url: result.outputURL)
        // Land on the timeline with the recording's markers.
        var document = TimelineDocument()
        document.canvasWidth = 1280
        document.canvasHeight = 720
        document.frameRate = 30
        let duration = item.durationSeconds ?? 1.0
        var clip = S2Clip()
        clip.mediaId = item.id
        clip.name = item.name
        clip.track = 0
        clip.role = "dialogue"
        clip.durationSeconds = duration
        clip.inSeconds = 0
        clip.outSeconds = duration
        try document.appendMain(clip)
        document.addMarker(time: 0, text: "Intro")
        document.addMarker(time: min(0.5, duration / 2), text: "Main")
        // Export via the S4 exporter.
        let outURL = dir.appendingPathComponent("chain-export.mp4")
        let settings = ExportSettings(preset: .bilibili, outputURL: outURL, includeChapters: true)
        let report: ExportReport
        do {
            report = try await Exporter.export(
                context: Exporter.Context(
                    document: document, mediaItems: [item.id: item],
                    proxyManager: ProxyManager(), cacheDir: dir),
                settings: settings)
        } catch ExportError.encoderNotReady {
            throw XCTSkip("runner encoder stalled; chain export skipped (S1/S4 precedent)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))
        XCTAssertEqual(report.chaptersWritten, 2, "both markers must be muxed as chapters")
        let asset = AVAsset(url: outURL)
        let videoTrack = try await asset.loadTracks(withMediaType: .video).first
        let size = try await videoTrack?.load(.naturalSize)
        XCTAssertEqual(Int(size?.width ?? 0), 1920, "bilibili preset must export 1920 wide")
        XCTAssertEqual(Int(size?.height ?? 0), 1080, "bilibili preset must export 1080 high")
        let exportedDuration = try await asset.load(.duration).seconds
        XCTAssertEqual(exportedDuration, duration, accuracy: 0.3,
                       "exported duration must match the recording")
    }
}
