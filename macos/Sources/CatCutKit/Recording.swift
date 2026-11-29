import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

// MARK: - Recording (S5)
//
// Screen / window / region capture via ScreenCaptureKit (NV12 video +
// system audio from the stream), camera picture-in-picture overlay and
// microphone via AVCaptureSession, pause/resume with gapless output
// timestamps, tap-to-mark markers onto the S2 timeline marker model, and
// a per-recording diagnostics JSON next to the file (DogSC parity).
//
// Recordings are ordinary media: on stop the panel hands the file to the
// S1 `MediaImporter` (probe + proxy + thumbnail + waveform flow) —
// nothing here duplicates that pipeline.
//
// What CI cannot verify: real screen/mic/camera capture on a real Mac.
// The runner has no shareable content and no mic/camera, so live capture
// is exercised here only through an injectable frame source
// (`RecordingFrameSource`) and the S1 factory pattern (XCTSkip, never a
// fake pass).

// MARK: - Errors

public enum RecordingError: Error, LocalizedError, Equatable {
    case invalidTransition(String)
    case invalidConfig(String)
    case noShareableContent
    case noMicrophone
    case noCamera
    case captureFailed(String)
    case encoderNotReady(String)

    public var errorDescription: String? {
        switch self {
        case .invalidTransition(let detail):
            return "Recording state error: \(detail)"
        case .invalidConfig(let detail):
            return "Recording configuration is invalid: \(detail)"
        case .noShareableContent:
            return "Nothing can be captured on this Mac right now (no display or window is shareable). Grant Screen Recording permission in System Settings and try again."
        case .noMicrophone:
            return "Microphone recording is on but no microphone was found."
        case .noCamera:
            return "Camera overlay is on but no camera was found."
        case .captureFailed(let detail):
            return "Recording failed: \(detail)"
        case .encoderNotReady(let detail):
            return "The video encoder never became ready: \(detail)"
        }
    }
}

// MARK: - Source & config

public enum RecordingSourceKind: String, Codable, CaseIterable {
    case display, window, region
}

public struct RecordingSource: Codable, Equatable {
    public var kind: RecordingSourceKind = .display
    /// CGDirectDisplayID of the display (display + region sources).
    public var displayID: UInt32 = 0
    /// CGWindowID of the window (window source).
    public var windowID: UInt32 = 0
    public var displayName: String = ""
    public var windowTitle: String = ""
    /// Capture rectangle, in display coordinates (region source).
    public var region: CodableRect = CodableRect(x: 0, y: 0, width: 1920, height: 1080)

    public init() {}

    public init(
        kind: RecordingSourceKind = .display,
        displayID: UInt32 = 0,
        windowID: UInt32 = 0,
        displayName: String = "",
        windowTitle: String = "",
        region: CodableRect = CodableRect(x: 0, y: 0, width: 1920, height: 1080)
    ) {
        self.kind = kind
        self.displayID = displayID
        self.windowID = windowID
        self.displayName = displayName
        self.windowTitle = windowTitle
        self.region = region
    }

    public var describe: String {
        switch kind {
        case .display: return displayName.isEmpty ? "Display \(displayID)" : "Display: \(displayName)"
        case .window: return windowTitle.isEmpty ? "Window \(windowID)" : "Window: \(windowTitle)"
        case .region: return "Region \(Int(region.width))×\(Int(region.height)) at (\(Int(region.x)), \(Int(region.y)))"
        }
    }
}

public enum CameraOverlayPosition: String, Codable, CaseIterable {
    case bottomRight, bottomLeft, topRight, topLeft
}

/// Picture-in-picture camera overlay. The camera is composited into the
/// recorded frames at this corner; the overlay geometry is recorded in
/// diagnostics so it can be re-derived.
public struct CameraOverlayConfig: Codable, Equatable {
    public var position: CameraOverlayPosition = .bottomRight
    /// Overlay width as a fraction of the capture width (0.10…0.50).
    public var widthFraction: Double = 0.25
    public var cornerRadius: Double = 12
    /// Margin from the frame edge, points.
    public var margin: Double = 16

    public init() {}
}

public struct RecordingConfig: Codable, Equatable {
    public var source: RecordingSource = RecordingSource()
    /// 30 or 60 only (plan §1.0).
    public var frameRate: Double = 30
    public var captureCamera: Bool = false
    /// AVCaptureDevice uniqueID; nil = default camera.
    public var cameraDeviceID: String? = nil
    public var cameraOverlay: CameraOverlayConfig = CameraOverlayConfig()
    public var includeMicrophone: Bool = false
    /// AVCaptureDevice uniqueID; nil = default microphone.
    public var microphoneDeviceID: String? = nil
    public var includeSystemAudio: Bool = true
    /// nil = ~/Movies/CatCut.
    public var outputDirectory: String? = nil
    /// nil = "CatCut Recording <date>".
    public var fileNameBase: String? = nil

    public init() {}

    public func validate() throws {
        guard frameRate == 30 || frameRate == 60 else {
            throw RecordingError.invalidConfig("frame rate must be 30 or 60 fps (got \(frameRate))")
        }
        if source.kind == .region {
            guard source.region.width >= 120, source.region.width <= 7680,
                  source.region.height >= 120, source.region.height <= 4320 else {
                throw RecordingError.invalidConfig(
                    "region must be 120×120…7680×4320 (got \(Int(source.region.width))×\(Int(source.region.height)))")
            }
        }
        guard cameraOverlay.widthFraction >= 0.10, cameraOverlay.widthFraction <= 0.50 else {
            throw RecordingError.invalidConfig(
                "camera overlay width fraction must be 0.10…0.50 (got \(cameraOverlay.widthFraction))")
        }
        guard cameraOverlay.cornerRadius >= 0, cameraOverlay.cornerRadius <= 64 else {
            throw RecordingError.invalidConfig("camera overlay corner radius must be 0…64")
        }
    }

    /// DogSC bitrate rule (v2 research §3): pixels × fps / 6, clamped to a
    /// 12 Mbps floor and a resolution-tier cap (65 / 100 / 130 Mbps).
    public func bitrateBitsPerSecond(width: Int, height: Int) -> Int {
        let raw = Double(width * height) * frameRate / 6.0
        let cap: Double
        if width * height <= 1920 * 1080 { cap = 65_000_000 }
        else if width * height <= 3840 * 2160 { cap = 100_000_000 }
        else { cap = 130_000_000 }
        return Int(min(max(raw, 12_000_000), cap))
    }

    public func defaultOutputDirectory() -> URL {
        if let outputDirectory {
            return URL(fileURLWithPath: outputDirectory)
        }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CatCut")
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("CatCut")
    }

    public func outputURL(startedAt: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        let base = fileNameBase ?? "CatCut Recording \(formatter.string(from: startedAt))"
        return defaultOutputDirectory().appendingPathComponent(base).appendingPathExtension("mp4")
    }
}

// MARK: - Markers

public struct RecordingMarker: Codable, Equatable {
    /// Seconds into the recording, excluding paused time.
    public var timeSeconds: Double
    public var label: String

    public init(timeSeconds: Double, label: String) {
        self.timeSeconds = timeSeconds
        self.label = label
    }
}

// MARK: - Session state machine (pure; injectable clock for tests)

public struct RecordingSession {
    public enum State: String, Codable, Equatable {
        case idle, recording, paused, finished
    }

    private struct Segment {
        var start: Date
        var end: Date?
    }

    public private(set) var state: State = .idle
    public private(set) var markers: [RecordingMarker] = []
    public private(set) var startedAt: Date?
    public private(set) var endedAt: Date?
    /// Test seam: defaults to the real clock.
    public var clock: () -> Date = { Date() }

    private var segments: [Segment] = []

    public init() {}

    /// Recorded time: the sum of the open/closed segments, so paused time
    /// never counts toward elapsed time or marker timestamps.
    public var elapsedSeconds: Double {
        segments.reduce(0) { total, segment in
            total + (segment.end ?? clock()).timeIntervalSince(segment.start)
        }
    }

    public mutating func start() throws {
        guard state == .idle else {
            throw RecordingError.invalidTransition("cannot start from \(state.rawValue); create a new session")
        }
        let now = clock()
        startedAt = now
        segments = [Segment(start: now, end: nil)]
        state = .recording
    }

    public mutating func pause() throws {
        guard state == .recording else {
            throw RecordingError.invalidTransition("cannot pause while \(state.rawValue)")
        }
        segments[segments.count - 1].end = clock()
        state = .paused
    }

    public mutating func resume() throws {
        guard state == .paused else {
            throw RecordingError.invalidTransition("cannot resume while \(state.rawValue)")
        }
        segments.append(Segment(start: clock(), end: nil))
        state = .recording
    }

    /// Tap-to-mark. Only while recording or paused; the timestamp is the
    /// recorded (pause-excluded) elapsed time.
    @discardableResult
    public mutating func mark(label: String) throws -> RecordingMarker {
        guard state == .recording || state == .paused else {
            throw RecordingError.invalidTransition("cannot mark while \(state.rawValue)")
        }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = RecordingMarker(
            timeSeconds: elapsedSeconds,
            label: trimmed.isEmpty ? "Marker \(markers.count + 1)" : trimmed)
        markers.append(marker)
        return marker
    }

    public mutating func stop() throws {
        guard state == .recording || state == .paused else {
            throw RecordingError.invalidTransition("cannot stop while \(state.rawValue)")
        }
        if state == .recording {
            segments[segments.count - 1].end = clock()
        }
        endedAt = clock()
        state = .finished
    }

    /// Markers as S2 timeline markers, offset to the clip's timeline start.
    public func timelineMarkers(clipStart: Double) -> [TimelineMarker] {
        markers.map { TimelineMarker(timeSeconds: clipStart + $0.timeSeconds, text: $0.label) }
    }
}

// MARK: - Diagnostics (written next to each recording)

public struct RecordingDiagnostics: Codable, Equatable {
    public var appVersion: String = "0.6.0"
    public var sourceKind: String = "display"
    public var sourceDescription: String = ""
    public var frameRate: Double = 30
    public var captureCamera: Bool = false
    public var includeMicrophone: Bool = false
    public var includeSystemAudio: Bool = true
    public var outputFileName: String = ""
    public var width: Int = 0
    public var height: Int = 0
    public var startedAt: Date = Date()
    public var endedAt: Date?
    public var durationSeconds: Double = 0
    public var framesCaptured: Int = 0
    public var framesDropped: Int = 0
    public var framesSkippedWhilePaused: Int = 0
    public var audioSamplesMicrophone: Int = 0
    public var audioSamplesSystem: Int = 0
    public var markers: [RecordingMarker] = []
    public var errors: [String] = []
    public var encoderNote: String = ""

    public init() {}

    public init(config: RecordingConfig, outputFileName: String, width: Int, height: Int, startedAt: Date) {
        self.sourceKind = config.source.kind.rawValue
        self.sourceDescription = config.source.describe
        self.frameRate = config.frameRate
        self.captureCamera = config.captureCamera
        self.includeMicrophone = config.includeMicrophone
        self.includeSystemAudio = config.includeSystemAudio
        self.outputFileName = outputFileName
        self.width = width
        self.height = height
        self.startedAt = startedAt
    }

    public var summaryLine: String {
        "\(width)×\(height) @\(Int(frameRate))fps: \(framesCaptured) frames, " +
        "\(framesDropped) dropped, \(framesSkippedWhilePaused) skipped while paused, " +
        "\(markers.count) markers, \(errors.count) errors"
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(self).write(to: url)
    }

    public static func read(from url: URL) throws -> RecordingDiagnostics {
        try decoder.decode(RecordingDiagnostics.self, from: Data(contentsOf: url))
    }

    /// `<name>.diagnostics.json` next to `<name>.mp4`.
    public static func diagnosticsURL(for outputURL: URL) -> URL {
        outputURL.deletingPathExtension().appendingPathExtension("diagnostics.json")
    }
}

public struct RecordingResult: Equatable {
    public var outputURL: URL
    public var diagnosticsURL: URL
    public var diagnostics: RecordingDiagnostics
    public var durationSeconds: Double { diagnostics.durationSeconds }
    public var markers: [RecordingMarker] { diagnostics.markers }

    public init(outputURL: URL, diagnosticsURL: URL, diagnostics: RecordingDiagnostics) {
        self.outputURL = outputURL
        self.diagnosticsURL = diagnosticsURL
        self.diagnostics = diagnostics
    }
}

// MARK: - Source enumeration (best-effort, never throws)
//
// On a headless runner these return empty arrays — that is a fact about
// the machine, not an error. The engine is strict instead: starting a
// capture with no shareable content throws `.noShareableContent`.

public enum RecordingSources {
    public struct DisplayInfo: Equatable {
        public var id: CGDirectDisplayID
        public var name: String
        public var width: Int
        public var height: Int
    }

    public struct WindowInfo: Equatable {
        public var id: CGWindowID
        public var title: String
        public var appName: String
        public var width: Int
        public var height: Int
    }

    /// Completion-handler API bridged to async: this SDK exposes only
    /// `getExcludingDesktopWindows(_:onScreenWindowsOnly:completionHandler:)`.
    static func fetchShareableContent() async throws -> SCShareableContent {
        try await withCheckedThrowingContinuation { continuation in
            SCShareableContent.getExcludingDesktopWindows(
                false, onScreenWindowsOnly: true
            ) { content, error in
                if let content {
                    continuation.resume(returning: content)
                } else {
                    continuation.resume(throwing: error ?? RecordingError.noShareableContent)
                }
            }
        }
    }

    public static func displays() async -> [DisplayInfo] {
        guard let content = try? await fetchShareableContent() else { return [] }
        return content.displays.map {
            DisplayInfo(id: $0.displayID, name: "Display \($0.displayID)", width: $0.width, height: $0.height)
        }
    }

    public static func windows() async -> [WindowInfo] {
        guard let content = try? await fetchShareableContent() else { return [] }
        return content.windows.map {
            WindowInfo(
                id: $0.windowID,
                title: $0.title ?? "",
                appName: $0.owningApplication?.applicationName ?? "",
                width: Int($0.frame.width), height: Int($0.frame.height))
        }
    }

    public static func microphones() -> [String] {
        AVCaptureDevice.devices(for: .audio).map { $0.localizedName }
    }

    public static func cameras() -> [String] {
        AVCaptureDevice.devices(for: .video).map { $0.localizedName }
    }
}

// MARK: - Frame source (injectable: real ScreenCaptureKit vs synthetic)

public protocol RecordingFrameSource: AnyObject {
    var onVideoFrame: ((CVPixelBuffer, CMTime) -> Void)? { get set }
    var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)? { get set }
    var onError: ((Error) -> Void)? { get set }
    var captureSize: CGSize { get }
    func start(with config: RecordingConfig) async throws
    func stop() async
}

/// ScreenCaptureKit source: display / window / region video (NV12) +
/// system audio from the same stream.
public final class ScreenCaptureSource: NSObject, RecordingFrameSource, SCStreamOutput, SCStreamDelegate {
    public var onVideoFrame: ((CVPixelBuffer, CMTime) -> Void)?
    public var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    public var onError: ((Error) -> Void)?

    public private(set) var captureSize: CGSize = .zero

    private var stream: SCStream?

    public override init() { super.init() }

    public func start(with config: RecordingConfig) async throws {
        let content: SCShareableContent
        do {
            content = try await RecordingSources.fetchShareableContent()
        } catch {
            throw RecordingError.captureFailed(
                "could not list shareable content: \(error.localizedDescription)")
        }
        let filter: SCContentFilter
        var width = 1920
        var height = 1080
        switch config.source.kind {
        case .display:
            guard let display = content.displays.first(where: { $0.displayID == config.source.displayID })
                ?? content.displays.first else {
                throw RecordingError.noShareableContent
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
            width = display.width
            height = display.height
        case .window:
            guard let window = content.windows.first(where: { $0.windowID == config.source.windowID }) else {
                throw RecordingError.noShareableContent
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            width = max(120, Int(window.frame.width))
            height = max(120, Int(window.frame.height))
        case .region:
            guard let display = content.displays.first(where: { $0.displayID == config.source.displayID })
                ?? content.displays.first else {
                throw RecordingError.noShareableContent
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
            width = Int(config.source.region.width)
            height = Int(config.source.region.height)
        }
        let streamConfig = SCStreamConfiguration()
        streamConfig.width = width
        streamConfig.height = height
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.frameRate))
        streamConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        streamConfig.capturesAudio = config.includeSystemAudio
        streamConfig.sampleRate = 48000
        streamConfig.channelCount = 2
        streamConfig.showsCursor = true
        streamConfig.queueDepth = 5
        if config.source.kind == .region {
            streamConfig.sourceRect = config.source.region.cgRect
        }
        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        let queue = DispatchQueue.global(qos: .userInitiated)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if config.includeSystemAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        try await stream.startCapture()
        self.stream = stream
        self.captureSize = CGSize(width: width, height: height)
    }

    public func stop() async {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
    }

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        switch outputType {
        case .screen:
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            onVideoFrame?(pixelBuffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        case .audio:
            onAudioSampleBuffer?(sampleBuffer)
        @unknown default:
            break
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }
}

// MARK: - Recording engine

/// Owns the writer, the frame source and the optional camera/mic capture
/// sessions. All appends run on one serial queue so writer inputs are
/// never touched concurrently; a writer input that is not ready drops the
/// frame and counts it (real-time capture must never block the capture
/// queue). Output timestamps are frame-index based (video) and
/// pause-rebased (audio), so a paused stretch leaves no gap in the file.
public final class RecordingEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate
{
    private enum AudioTrack { case microphone, system }

    private let engineQueue = DispatchQueue(label: "com.catcut.recording.engine")
    private let deviceQueue = DispatchQueue(label: "com.catcut.recording.devices")

    private let injectedSource: (any RecordingFrameSource)?

    private var config = RecordingConfig()
    private var session = RecordingSession()
    private var frameSource: (any RecordingFrameSource)?
    private var captureSession: AVCaptureSession?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var videoAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var microphoneInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var outputURL: URL?
    private var captureWidth = 0
    private var captureHeight = 0

    private var framesCaptured = 0
    private var framesDropped = 0
    private var framesSkippedWhilePaused = 0
    private var audioSamplesMicrophone = 0
    private var audioSamplesSystem = 0
    private var audioBuffersDropped = 0
    private var errors: [String] = []
    /// Accumulated paused wall time, used to rebase audio timestamps.
    private var pauseOffsetSeconds = 0.0
    private var pauseStartedAt: Date?

    private var latestCameraBuffer: CVPixelBuffer?
    private let cameraLock = NSLock()
    private var ciContext: CIContext?

    /// Snapshot of the session state machine (for the panel's elapsed
    /// timer and marker list). Safe to read from any thread.
    public var sessionSnapshot: RecordingSession {
        engineQueue.sync { session }
    }

    public var isRecording: Bool { sessionSnapshot.state == .recording }

    public init(frameSource: (any RecordingFrameSource)? = nil) {
        self.injectedSource = frameSource
        super.init()
    }

    // MARK: Lifecycle

    /// Starts recording. Returns the output URL (the file is written
    /// there; the diagnostics file lands next to it on stop).
    public func start(config: RecordingConfig) async throws -> URL {
        try config.validate()
        let source: any RecordingFrameSource = injectedSource ?? ScreenCaptureSource()
        source.onVideoFrame = { [weak self] buffer, _ in self?.handleVideoFrame(buffer) }
        source.onAudioSampleBuffer = { [weak self] buffer in self?.handleAudioBuffer(buffer, track: .system) }
        source.onError = { [weak self] error in self?.recordError(error.localizedDescription) }
        // Start the source first (async, off the engine queue) so the
        // writer settings match the frames that will actually arrive.
        do {
            try await source.start(with: config)
        } catch {
            throw error
        }
        let width = Int(source.captureSize.width)
        let height = Int(source.captureSize.height)
        guard width > 0, height > 0 else {
            await source.stop()
            throw RecordingError.captureFailed("capture source reported a zero size")
        }
        let url: URL
        do {
            url = try engineQueue.sync {
                try self.beginWriter(config: config, source: source, width: width, height: height)
            }
        } catch {
            await source.stop()
            throw error
        }
        // Wait briefly for the video input to become ready (S1 factory
        // precedent: a healthy encoder is ready in milliseconds; a stuck
        // one must fail the start — returning encoderNotReady turns into
        // XCTSkip in tests — instead of recording zero frames).
        guard let videoInput else {
            throw RecordingError.captureFailed("video writer input was not created")
        }
        let ready = await waitUntilReady(videoInput, timeoutSeconds: 10)
        if !ready {
            await cleanupAfterFailedStart()
            throw RecordingError.encoderNotReady("video input never became ready within 10s")
        }
        return url
    }

    /// Creates the writer/inputs and starts the camera/mic sessions.
    /// Runs on the engine queue; returns the output URL.
    private func beginWriter(
        config: RecordingConfig,
        source: any RecordingFrameSource,
        width: Int,
        height: Int
    ) throws -> URL {
        guard session.state == .idle else {
            throw RecordingError.invalidTransition("engine already started (state: \(session.state.rawValue))")
        }
        self.config = config
        self.frameSource = source
        let startedAt = Date()
        let url = config.outputURL(startedAt: startedAt)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
        do {
            try createWriter(outputURL: url, width: width, height: height, config: config)
        } catch {
            frameSource = nil
            throw error
        }
        do {
            try startCaptureDevices(config: config)
        } catch {
            frameSource = nil
            writer?.cancelWriting()
            writer = nil
            videoInput = nil
            videoAdaptor = nil
            microphoneInput = nil
            systemAudioInput = nil
            throw error
        }
        self.outputURL = url
        captureWidth = width
        captureHeight = height
        try session.start()
        return url
    }

    private func cleanupAfterFailedStart() async {
        if let frameSource { await frameSource.stop() }
        engineQueue.sync {
            self.frameSource = nil
            self.writer?.cancelWriting()
            self.writer = nil
            self.videoInput = nil
            self.videoAdaptor = nil
            self.microphoneInput = nil
            self.systemAudioInput = nil
            self.session = RecordingSession()
        }
        stopCaptureDevices()
    }

    private func createWriter(outputURL: URL, width: Int, height: Int, config: RecordingConfig) throws {
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            throw RecordingError.captureFailed("could not create writer: \(error.localizedDescription)")
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: config.bitrateBitsPerSecond(width: width, height: height),
            ],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            throw RecordingError.captureFailed("writer refused the video input")
        }
        writer.add(videoInput)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        var microphoneInput: AVAssetWriterInput?
        if config.includeMicrophone {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000,
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                throw RecordingError.captureFailed("writer refused the microphone input")
            }
            writer.add(input)
            microphoneInput = input
        }
        var systemAudioInput: AVAssetWriterInput?
        if config.includeSystemAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                throw RecordingError.captureFailed("writer refused the system-audio input")
            }
            writer.add(input)
            systemAudioInput = input
        }
        guard writer.startWriting() else {
            throw RecordingError.captureFailed(
                "writer would not start: \(writer.error?.localizedDescription ?? "unknown")")
        }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
        self.videoInput = videoInput
        self.videoAdaptor = adaptor
        self.microphoneInput = microphoneInput
        self.systemAudioInput = systemAudioInput
    }

    private func waitUntilReady(_ input: AVAssetWriterInput, timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !input.isReadyForMoreMediaData {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return true
    }

    // MARK: Camera + microphone capture sessions

    private func startCaptureDevices(config: RecordingConfig) throws {
        guard config.captureCamera || config.includeMicrophone else { return }
        let captureSession = AVCaptureSession()
        captureSession.beginConfiguration()
        if config.captureCamera {
            guard let device = cameraDevice(id: config.cameraDeviceID) else {
                throw RecordingError.noCamera
            }
            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: device)
            } catch {
                throw RecordingError.noCamera
            }
            guard captureSession.canAddInput(input) else { throw RecordingError.noCamera }
            captureSession.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.setSampleBufferDelegate(self, queue: deviceQueue)
            guard captureSession.canAddOutput(output) else { throw RecordingError.noCamera }
            captureSession.addOutput(output)
        }
        if config.includeMicrophone {
            guard let device = microphoneDevice(id: config.microphoneDeviceID) else {
                throw RecordingError.noMicrophone
            }
            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: device)
            } catch {
                throw RecordingError.noMicrophone
            }
            guard captureSession.canAddInput(input) else { throw RecordingError.noMicrophone }
            captureSession.addInput(input)
            let output = AVCaptureAudioDataOutput()
            output.setSampleBufferDelegate(self, queue: deviceQueue)
            guard captureSession.canAddOutput(output) else { throw RecordingError.noMicrophone }
            captureSession.addOutput(output)
        }
        captureSession.commitConfiguration()
        self.captureSession = captureSession
        deviceQueue.async { captureSession.startRunning() }
    }

    private func stopCaptureDevices() {
        guard let captureSession else { return }
        self.captureSession = nil
        deviceQueue.async { captureSession.stopRunning() }
    }

    private func cameraDevice(id: String?) -> AVCaptureDevice? {
        if let id { return AVCaptureDevice(uniqueID: id) }
        return AVCaptureDevice.default(for: .video)
    }

    private func microphoneDevice(id: String?) -> AVCaptureDevice? {
        if let id { return AVCaptureDevice(uniqueID: id) }
        return AVCaptureDevice.default(for: .audio)
    }

    // MARK: Pause / resume / mark

    public func pause() throws {
        try engineQueue.sync {
            pauseStartedAt = Date()
            try session.pause()
        }
    }

    public func resume() throws {
        try engineQueue.sync {
            if let started = pauseStartedAt {
                pauseOffsetSeconds += Date().timeIntervalSince(started)
                pauseStartedAt = nil
            }
            try session.resume()
        }
    }

    @discardableResult
    public func mark(label: String) throws -> RecordingMarker {
        try engineQueue.sync { try session.mark(label: label) }
    }

    // MARK: Stop

    public func stop() async throws -> RecordingResult {
        try engineQueue.sync { try session.stop() }
        if let frameSource { await frameSource.stop() }
        stopCaptureDevices()
        // Drain in-flight appends before touching the writer.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            engineQueue.async { continuation.resume() }
        }
        let (captured, dropped, errorsSnapshot, diagnostics): (
            Int, Int, [String], RecordingDiagnostics
        ) = engineQueue.sync {
            let diagnostics = self.buildDiagnostics()
            return (self.framesCaptured, self.framesDropped, self.errors, diagnostics)
        }
        guard let writer, let outputURL else {
            throw RecordingError.captureFailed("no recording in progress")
        }
        if captured == 0 {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            if dropped > 0 {
                throw RecordingError.encoderNotReady(
                    "no frames were accepted by the encoder (\(dropped) dropped)")
            }
            throw RecordingError.captureFailed("no video frames were captured")
        }
        videoInput?.markAsFinished()
        microphoneInput?.markAsFinished()
        systemAudioInput?.markAsFinished()
        let finished = await finishWriting(writer: writer, timeoutSeconds: 60)
        guard finished, writer.status == .completed else {
            let detail = writer.error?.localizedDescription ?? "writer status: \(writer.status.rawValue)"
            try? FileManager.default.removeItem(at: outputURL)
            throw RecordingError.captureFailed("writer did not finish: \(detail)")
        }
        var finalDiagnostics = diagnostics
        if !errorsSnapshot.isEmpty {
            finalDiagnostics.errors = errorsSnapshot
        }
        let diagnosticsURL = RecordingDiagnostics.diagnosticsURL(for: outputURL)
        try finalDiagnostics.write(to: diagnosticsURL)
        engineQueue.sync {
            self.writer = nil
            self.videoInput = nil
            self.videoAdaptor = nil
            self.microphoneInput = nil
            self.systemAudioInput = nil
        }
        return RecordingResult(outputURL: outputURL, diagnosticsURL: diagnosticsURL, diagnostics: finalDiagnostics)
    }

    private func finishWriting(writer: AVAssetWriter, timeoutSeconds: Double) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    writer.finishWriting {
                        continuation.resume(returning: writer.status == .completed)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            if !first {
                writer.cancelWriting()
            }
            return first
        }
    }

    private func buildDiagnostics() -> RecordingDiagnostics {
        var diagnostics = RecordingDiagnostics(
            config: config,
            outputFileName: outputURL?.lastPathComponent ?? "",
            width: captureWidth,
            height: captureHeight,
            startedAt: session.startedAt ?? Date())
        diagnostics.endedAt = session.endedAt
        diagnostics.durationSeconds = session.elapsedSeconds
        diagnostics.framesCaptured = framesCaptured
        diagnostics.framesDropped = framesDropped
        diagnostics.framesSkippedWhilePaused = framesSkippedWhilePaused
        diagnostics.audioSamplesMicrophone = audioSamplesMicrophone
        diagnostics.audioSamplesSystem = audioSamplesSystem
        diagnostics.markers = session.markers
        diagnostics.errors = errors
        diagnostics.encoderNote = "H.264 via AVAssetWriter; hardware-first with software fallback " +
            "(VideoToolbox chooses the path; see Export report for the same machine)."
        return diagnostics
    }

    // MARK: Frame / audio intake (engine queue)

    private func handleVideoFrame(_ pixelBuffer: CVPixelBuffer) {
        engineQueue.async { [weak self] in
            guard let self else { return }
            guard self.session.state == .recording else {
                self.framesSkippedWhilePaused += 1
                return
            }
            guard let videoInput = self.videoInput,
                  let adaptor = self.videoAdaptor,
                  videoInput.isReadyForMoreMediaData else {
                self.framesDropped += 1
                return
            }
            let buffer: CVPixelBuffer
            if self.config.captureCamera, let composed = self.compositeCamera(over: pixelBuffer) {
                buffer = composed
            } else {
                buffer = pixelBuffer
            }
            let pts = CMTime(value: CMTimeValue(self.framesCaptured), timescale: CMTimeScale(self.config.frameRate))
            if adaptor.append(buffer, withPresentationTime: pts) {
                self.framesCaptured += 1
            } else {
                self.framesDropped += 1
                self.recordError("video append failed: \(self.writer?.error?.localizedDescription ?? "unknown")")
            }
        }
    }

    private func handleAudioBuffer(_ sampleBuffer: CMSampleBuffer, track: AudioTrack) {
        engineQueue.async { [weak self] in
            guard let self else { return }
            guard self.session.state == .recording else { return }
            let input = track == .microphone ? self.microphoneInput : self.systemAudioInput
            guard let input, input.isReadyForMoreMediaData else {
                self.audioBuffersDropped += 1
                return
            }
            let buffer = self.rebasedAudioBuffer(sampleBuffer, offsetSeconds: self.pauseOffsetSeconds) ?? sampleBuffer
            if input.append(buffer) {
                let samples = CMSampleBufferGetNumSamples(sampleBuffer)
                if track == .microphone {
                    self.audioSamplesMicrophone += samples
                } else {
                    self.audioSamplesSystem += samples
                }
            } else {
                self.audioBuffersDropped += 1
                self.recordError("audio append failed: \(self.writer?.error?.localizedDescription ?? "unknown")")
            }
        }
    }

    /// Shifts an audio sample buffer's timestamps by the accumulated
    /// paused time, so pause leaves no gap in the audio track. Falls back
    /// to the original buffer (sync drift only) when the copy fails.
    private func rebasedAudioBuffer(_ buffer: CMSampleBuffer, offsetSeconds: Double) -> CMSampleBuffer? {
        guard offsetSeconds > 0 else { return buffer }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(buffer, at: 0, timingInfoOut: &timing) == noErr else {
            return nil
        }
        let offset = CMTime(seconds: offsetSeconds, preferredTimescale: 48000)
        timing.presentationTimeStamp = CMTimeSubtract(timing.presentationTimeStamp, offset)
        if timing.decodeTimeStamp != .invalid {
            timing.decodeTimeStamp = CMTimeSubtract(timing.decodeTimeStamp, offset)
        }
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: buffer,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &out)
        guard status == noErr else { return nil }
        return out
    }

    // MARK: Camera overlay compositing

    /// Composites the latest camera frame over the screen frame at the
    /// configured corner, with rounded corners. Returns nil when no camera
    /// frame has arrived yet (the screen frame is used as-is).
    private func compositeCamera(over screenBuffer: CVPixelBuffer) -> CVPixelBuffer? {
        cameraLock.lock()
        let cameraBuffer = latestCameraBuffer
        cameraLock.unlock()
        guard let cameraBuffer,
              let adaptor = videoAdaptor,
              let pool = adaptor.pixelBufferPool else { return nil }
        var outBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outBuffer) == kCVReturnSuccess,
              let outBuffer else { return nil }
        if ciContext == nil {
            ciContext = CIContext()
        }
        guard let ciContext else { return nil }
        let screenWidth = CGFloat(CVPixelBufferGetWidth(screenBuffer))
        let screenHeight = CGFloat(CVPixelBufferGetHeight(screenBuffer))
        let overlayWidth = screenWidth * CGFloat(config.cameraOverlay.widthFraction)
        let cameraWidth = CGFloat(CVPixelBufferGetWidth(cameraBuffer))
        let cameraHeight = CGFloat(CVPixelBufferGetHeight(cameraBuffer))
        guard cameraWidth > 0, cameraHeight > 0 else { return nil }
        let overlayHeight = overlayWidth * cameraHeight / cameraWidth
        let margin = CGFloat(config.cameraOverlay.margin)
        let origin: CGPoint
        switch config.cameraOverlay.position {
        case .bottomRight: origin = CGPoint(x: screenWidth - overlayWidth - margin, y: margin)
        case .bottomLeft: origin = CGPoint(x: margin, y: margin)
        case .topRight: origin = CGPoint(x: screenWidth - overlayWidth - margin, y: screenHeight - overlayHeight - margin)
        case .topLeft: origin = CGPoint(x: margin, y: screenHeight - overlayHeight - margin)
        }
        let overlayRect = CGRect(origin: origin, size: CGSize(width: overlayWidth, height: overlayHeight))
        // Both images go through the same CIImage-from-pixel-buffer
        // mapping, so the camera image lands upright relative to the
        // screen image with a plain scale + translate.
        var cameraImage = CIImage(cvPixelBuffer: cameraBuffer)
        cameraImage = cameraImage
            .transformed(by: CGAffineTransform(scaleX: overlayWidth / cameraWidth, y: overlayHeight / cameraHeight))
            .transformed(by: CGAffineTransform(translationX: overlayRect.minX, y: overlayRect.minY))
        // Rounded corners: blend the camera image over transparency with a
        // rounded-rectangle mask.
        if let rounded = cameraImage.applyingRoundedMask(rect: overlayRect, radius: CGFloat(config.cameraOverlay.cornerRadius)) {
            cameraImage = rounded
        }
        let screenImage = CIImage(cvPixelBuffer: screenBuffer)
        let composed = cameraImage.composited(over: screenImage)
        ciContext.render(composed, to: outBuffer)
        return outBuffer
    }

    private func recordError(_ message: String) {
        // Always hop onto the engine queue: the errors array is only ever
        // read there, and FIFO order guarantees an error recorded by an
        // in-flight append is included in the stop-time diagnostics.
        engineQueue.async { [weak self] in self?.errors.append(message) }
    }

    // MARK: AVCapture delegates (camera + microphone)

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output is AVCaptureVideoDataOutput {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            cameraLock.lock()
            latestCameraBuffer = pixelBuffer
            cameraLock.unlock()
        } else if output is AVCaptureAudioDataOutput {
            handleAudioBuffer(sampleBuffer, track: .microphone)
        }
    }
}

private extension CIImage {
    /// Clips the image to a rounded rectangle in the image's own
    /// coordinates (mask = white rounded rect, background = transparent).
    func applyingRoundedMask(rect: CGRect, radius: Double) -> CIImage? {
        guard let roundedRect = CIFilter(name: "CIRoundedRectangleGenerator") else { return nil }
        roundedRect.setValue(CIVector(cgRect: rect), forKey: "inputExtent")
        roundedRect.setValue(radius, forKey: "inputRadius")
        roundedRect.setValue(CIColor(red: 1, green: 1, blue: 1), forKey: "inputColor")
        guard let mask = roundedRect.outputImage else { return nil }
        return applyingFilter(
            "CIBlendWithMask",
            parameters: [
                kCIInputMaskImageKey: mask,
                kCIInputBackgroundImageKey: CIImage.empty(),
            ])
    }
}
