import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Optimized media (plan §1.1-3)
//
// Full-resolution intra-frame intermediates for grading / keying, written
// with AVAssetWriter + AVAssetReader (no export-session preset strings):
// ProRes Proxy and ProRes 422. DNxHR is the honest exception — see
// `dnxhrUnavailableReason`: AVVideoCodecType has no DNxHR case and
// AVAssetWriter exposes no DNxHR encoder in the native stack, so a DNxHR
// request fails loudly with that reason instead of producing a mislabeled
// file. Generation follows the proxy background-task pattern (progress
// stream, 120 s stall deadline, cancellation removes the partial file).

public enum OptimizedMediaKind: String, CaseIterable, Codable {
    case proResProxy
    case proRes422
    case dnxhr

    public var displayName: String {
        switch self {
        case .proResProxy: return "ProRes Proxy"
        case .proRes422: return "ProRes 422"
        case .dnxhr: return "DNxHR"
        }
    }

    /// File suffix for the generated intermediate.
    public var fileSuffix: String {
        switch self {
        case .proResProxy: return "_optimized-prores-proxy.mov"
        case .proRes422: return "_optimized-prores-422.mov"
        case .dnxhr: return "_optimized-dnxhr.mov"
        }
    }

    /// True only for kinds the native stack can actually encode.
    public var isAvailableOnNativeStack: Bool {
        switch self {
        case .proResProxy, .proRes422: return true
        case .dnxhr: return false
        }
    }

    /// The AVVideoCodecType for this kind, or nil when the native stack
    /// has no such codec (DNxHR).
    ///
    /// NOTE on naming: the task brief writes `AVVideoCodecType.proResProxy`,
    /// but that case does not exist in this SDK — the real case is
    /// `.proRes422Proxy` (FourCC "apco"). This property uses the real case.
    public var codecType: AVVideoCodecType? {
        switch self {
        case .proResProxy: return .proRes422Proxy
        case .proRes422: return .proRes422
        case .dnxhr: return nil
        }
    }
}

public enum OptimizedMediaStatus: Equatable {
    case notStarted
    case generating(progress: Double)
    case ready
    case failed(reason: String)
    case unavailable(reason: String)

    public var rawValue: String {
        switch self {
        case .notStarted: return "notStarted"
        case .generating: return "generating"
        case .ready: return "ready"
        case .failed: return "failed"
        case .unavailable: return "unavailable"
        }
    }

    public static func fromRawValue(_ raw: String) -> OptimizedMediaStatus {
        switch raw {
        case "ready": return .ready
        case "generating": return .generating(progress: 0)
        case "failed": return .failed(reason: "")
        case "unavailable": return .unavailable(reason: "")
        default: return .notStarted
        }
    }
}

public enum OptimizedMediaError: Error, LocalizedError {
    case sourceNotFound(path: String)
    case noVideoTrack
    case codecUnavailable(reason: String)
    case generationFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case .sourceNotFound(let path):
            return "Source file not found: \(path)"
        case .noVideoTrack:
            return "Optimized media needs a video track; this file has none."
        case .codecUnavailable(let reason):
            return reason
        case .generationFailed(let reason):
            return "Optimized media generation failed: \(reason)"
        }
    }
}

/// Resume-once state for the two-input (video + audio) AVAssetWriter drain:
/// whichever input finishes last (or errors first) triggers finishWriting
/// exactly once; the deadline task and the cancellation handler race the
/// same box, so the continuation is resumed exactly once.
private final class OptimizedWriteBox: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var error: Error?
    private var done = false
    private var continuation: CheckedContinuation<URL, Error>?
    private let writer: AVAssetWriter
    private let destination: URL

    init(inputs: Int, writer: AVAssetWriter, destination: URL) {
        self.remaining = inputs
        self.writer = writer
        self.destination = destination
    }

    func setContinuation(_ continuation: CheckedContinuation<URL, Error>) {
        var finishNow: (() -> Void)?
        lock.lock()
        self.continuation = continuation
        if done {
            finishNow = { [weak self] in self?.finishLocked() }
        }
        lock.unlock()
        finishNow?()
    }

    /// One input drained (nil error) or failed (non-nil error). An error
    /// from either input ends the whole write immediately.
    func inputFinished(error: Error?) {
        var finishNow: (() -> Void)?
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        if let error {
            self.error = error
            done = true
            finishNow = { [weak self] in self?.finishLocked() }
        } else {
            remaining -= 1
            if remaining <= 0 {
                done = true
                finishNow = { [weak self] in self?.finishLocked() }
            }
        }
        lock.unlock()
        finishNow?()
    }

    /// Cancellation / deadline: stop the writer and fail the write.
    func abort(error: Error) {
        var finishNow: (() -> Void)?
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        self.error = error
        done = true
        finishNow = { [weak self] in self?.finishLocked() }
        lock.unlock()
        finishNow?()
    }

    private func finishLocked() {
        // The continuation is claimed under the lock, so two racing
        // finishers can never resume it twice.
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        let error = self.error
        lock.unlock()
        if let error {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            continuation.resume(throwing: error)
        } else {
            writer.finishWriting {
                if self.writer.status == .completed {
                    continuation.resume(returning: self.destination)
                } else {
                    try? FileManager.default.removeItem(at: self.destination)
                    continuation.resume(throwing: OptimizedMediaError.generationFailed(
                        reason: self.writer.error?.localizedDescription ?? "writer failed for unknown reasons"))
                }
            }
        }
    }
}

/// Lock-guarded frame counter for the writer drain closures: Swift 6
/// forbids mutating a captured var from concurrently-executing code.
private final class OptimizedFrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

public final class OptimizedMediaManager {
    /// The honest DNxHR answer: no DNxHR codec exists in the native
    /// AVFoundation stack, so DNxHR optimized media cannot be produced
    /// without a third-party encoder. ProRes is the substitute.
    public static let dnxhrUnavailableReason =
        "DNxHR is not available in the native AVFoundation stack on macOS: " +
        "AVVideoCodecType has no DNxHR case and AVAssetWriter exposes no DNxHR encoder. " +
        "Use ProRes Proxy or ProRes 422 instead."

    private var statuses: [UUID: OptimizedMediaStatus] = [:]
    private let statusesLock = NSLock()

    public init() {}

    public static func isCodecAvailable(_ kind: OptimizedMediaKind) -> Bool {
        kind.isAvailableOnNativeStack
    }

    public static var availableKinds: [OptimizedMediaKind] {
        OptimizedMediaKind.allCases.filter { $0.isAvailableOnNativeStack }
    }

    public func status(for id: UUID) -> OptimizedMediaStatus {
        statusesLock.lock()
        defer { statusesLock.unlock() }
        return statuses[id] ?? .notStarted
    }

    public func setStatus(_ status: OptimizedMediaStatus, for id: UUID) {
        statusesLock.lock()
        defer { statusesLock.unlock() }
        statuses[id] = status
    }

    // MARK: Paths

    public func optimizedURL(for item: MediaItem, kind: OptimizedMediaKind, cacheDir: URL) -> URL {
        let key = item.fileHash ?? item.id.uuidString
        return cacheDir
            .appendingPathComponent("optimized")
            .appendingPathComponent("\(key)\(kind.fileSuffix)")
    }

    // MARK: Generation (background-task pattern, mirrors ProxyManager)

    /// Generates optimized media, yielding progress 0...1. DNxHR throws
    /// `OptimizedMediaError.codecUnavailable` immediately and writes no
    /// file. Cancellation removes the partial file.
    public func generate(
        for item: MediaItem,
        kind: OptimizedMediaKind,
        cacheDir: URL
    ) -> AsyncThrowingStream<Double, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runGenerate(item: item, kind: kind, cacheDir: cacheDir) { progress in
                        continuation.yield(progress)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    /// Convenience: run the whole generation and return the output URL.
    public func generateOptimized(
        for item: MediaItem, kind: OptimizedMediaKind, cacheDir: URL
    ) async throws -> URL {
        var lastProgress: Double = 0
        for try await progress in generate(for: item, kind: kind, cacheDir: cacheDir) {
            lastProgress = progress
        }
        _ = lastProgress
        return optimizedURL(for: item, kind: kind, cacheDir: cacheDir)
    }

    private func runGenerate(
        item: MediaItem,
        kind: OptimizedMediaKind,
        cacheDir: URL,
        progress: @escaping (Double) -> Void
    ) async throws {
        guard let codec = kind.codecType else {
            setStatus(.unavailable(reason: Self.dnxhrUnavailableReason), for: item.id)
            throw OptimizedMediaError.codecUnavailable(reason: Self.dnxhrUnavailableReason)
        }
        let sourceURL = URL(fileURLWithPath: item.path)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            setStatus(.failed(reason: "Source file not found"), for: item.id)
            throw OptimizedMediaError.sourceNotFound(path: sourceURL.path)
        }
        let dest = optimizedURL(for: item, kind: kind, cacheDir: cacheDir)
        try FileManager.default.createDirectory(
            at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        setStatus(.generating(progress: 0), for: item.id)

        // Dimensions / frame rate / duration from the probe (never throws).
        let probe = await MediaProber.probe(url: sourceURL)
        let asset = AVAsset(url: sourceURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            setStatus(.failed(reason: "No video track"), for: item.id)
            throw OptimizedMediaError.noVideoTrack
        }
        let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
        let width = probe.width ?? Int(naturalSize.width)
        let height = probe.height ?? Int(naturalSize.height)
        guard width > 0, height > 0 else {
            setStatus(.failed(reason: "Video dimensions unknown"), for: item.id)
            throw OptimizedMediaError.generationFailed(reason: "Video dimensions unknown")
        }
        let fps = probe.frameRate ?? 30
        let totalFrames = max(1, Int((probe.durationSeconds * fps).rounded()))
        let hasAudio = probe.hasAudio

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            setStatus(.failed(reason: error.localizedDescription), for: item.id)
            throw OptimizedMediaError.generationFailed(reason: error.localizedDescription)
        }
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr8,
        ])
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderTrackOutput?
        if hasAudio, let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
            ])
            reader.add(output)
            audioOutput = output
        }

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: dest, fileType: .mov)
        } catch {
            setStatus(.failed(reason: error.localizedDescription), for: item.id)
            throw OptimizedMediaError.generationFailed(reason: error.localizedDescription)
        }
        // ProRes is fixed-quality intra: NO AverageBitRate key (the writer
        // input throws an uncatchable exception if it is set — same rule
        // as the test media factory).
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            setStatus(.failed(reason: "ProRes writer input rejected"), for: item.id)
            throw OptimizedMediaError.generationFailed(reason: "AVAssetWriter cannot add a ProRes video input on this Mac")
        }
        writer.add(videoInput)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr8,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000,
            ])
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard writer.startWriting() else {
            setStatus(.failed(reason: writer.error?.localizedDescription ?? "writer failed to start"), for: item.id)
            throw OptimizedMediaError.generationFailed(
                reason: writer.error?.localizedDescription ?? "AVAssetWriter failed to start")
        }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            writer.cancelWriting()
            setStatus(.failed(reason: "reader failed to start"), for: item.id)
            throw OptimizedMediaError.generationFailed(reason: "AVAssetReader failed to start")
        }

        let inputCount = audioInput == nil ? 1 : 2
        let box = OptimizedWriteBox(inputs: inputCount, writer: writer, destination: dest)
        let queue = DispatchQueue(label: "com.catcut.optimized-media", qos: .userInitiated)
        let frameCounter = OptimizedFrameCounter()

        // The 120 s stall deadline and task cancellation both abort the
        // write through the same resume-once box as the input drains.
        let deadlineTask = Task {
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            box.abort(error: OptimizedMediaError.generationFailed(reason: "Optimized media export timed out after 120 seconds"))
        }

        do {
            let outputURL: URL = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                    box.setContinuation(continuation)

                    videoInput.requestMediaDataWhenReady(on: queue) {
                        while videoInput.isReadyForMoreMediaData {
                            guard let sample = videoOutput.copyNextSampleBuffer(),
                                  let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else {
                                videoInput.markAsFinished()
                                box.inputFinished(error: nil)
                                return
                            }
                            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                            if !adaptor.append(pixelBuffer, withPresentationTime: pts) {
                                videoInput.markAsFinished()
                                box.inputFinished(error: OptimizedMediaError.generationFailed(
                                    reason: writer.error?.localizedDescription ?? "video append failed"))
                                return
                            }
                            let written = frameCounter.increment()
                            progress(min(1, Double(written) / Double(totalFrames)))
                        }
                    }

                    if let audioInput, let audioOutput {
                        audioInput.requestMediaDataWhenReady(on: queue) {
                            while audioInput.isReadyForMoreMediaData {
                                guard let sample = audioOutput.copyNextSampleBuffer() else {
                                    audioInput.markAsFinished()
                                    box.inputFinished(error: nil)
                                    return
                                }
                                if !audioInput.append(sample) {
                                    audioInput.markAsFinished()
                                    box.inputFinished(error: OptimizedMediaError.generationFailed(
                                        reason: writer.error?.localizedDescription ?? "audio append failed"))
                                    return
                                }
                            }
                        }
                    }
                }
            } onCancel: {
                box.abort(error: CancellationError())
            }
            deadlineTask.cancel()
            progress(1.0)
            setStatus(.ready, for: item.id)
            return outputURL
        } catch is CancellationError {
            deadlineTask.cancel()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: dest)
            setStatus(.failed(reason: "Cancelled"), for: item.id)
            throw CancellationError()
        } catch {
            deadlineTask.cancel()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: dest)
            setStatus(.failed(reason: error.localizedDescription), for: item.id)
            throw error
        }
    }
}
