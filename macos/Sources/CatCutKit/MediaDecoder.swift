import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

// MARK: - Decode path (reported honestly; never claim hardware when the
// software fallback was used)

public enum DecodePath: String, Codable {
    /// Decoded by a VTDecompressionSession (VideoToolbox hardware path).
    case hardwareVideoToolbox
    /// Decoded by AVAssetReader (software path).
    case softwareAVFoundation
}

public struct DecodedFrame {
    public let pixelBuffer: CVPixelBuffer
    public let presentationTime: Double
    public let pathUsed: DecodePath
    /// Non-nil exactly when pathUsed == .softwareAVFoundation after a
    /// VideoToolbox attempt failed.
    public let fallbackReason: String?

    public init(pixelBuffer: CVPixelBuffer, presentationTime: Double, pathUsed: DecodePath, fallbackReason: String?) {
        self.pixelBuffer = pixelBuffer
        self.presentationTime = presentationTime
        self.pathUsed = pathUsed
        self.fallbackReason = fallbackReason
    }
}

public enum VideoDecoderError: Error, LocalizedError {
    case hardwareUnavailable(status: OSStatus)
    case hardwareDecodeFailed(status: OSStatus)
    case hardwareTimeout

    public var errorDescription: String? {
        switch self {
        case .hardwareUnavailable(let status):
            return "VideoToolbox session could not be created (OSStatus \(status))."
        case .hardwareDecodeFailed(let status):
            return "VideoToolbox decode failed (OSStatus \(status))."
        case .hardwareTimeout:
            return "VideoToolbox decode timed out after 15 seconds."
        }
    }
}

// MARK: - Video decoder: VideoToolbox first, AVAssetReader fallback

/// Resume-once holder for a VT decode continuation. The VT output handler
/// and the task-cancellation handler race; whichever fires first wins and
/// the other becomes a no-op, so the continuation is resumed exactly once.
/// Also covers the race where cancellation arrives before the continuation
/// is even created (the pending result is delivered as soon as it is set).
private final class DecodeResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CVPixelBuffer, Error>?
    private var pendingResult: Result<CVPixelBuffer, Error>?
    private var done = false

    func setContinuation(_ continuation: CheckedContinuation<CVPixelBuffer, Error>) {
        var resultToDeliver: Result<CVPixelBuffer, Error>?
        lock.lock()
        if let pending = pendingResult {
            resultToDeliver = pending
        } else {
            self.continuation = continuation
        }
        lock.unlock()
        if let resultToDeliver {
            deliverTo(continuation, result: resultToDeliver)
        }
    }

    func resume(returning value: CVPixelBuffer) { deliver(.success(value)) }
    func resume(throwing error: Error) { deliver(.failure(error)) }

    private func deliver(_ result: Result<CVPixelBuffer, Error>) {
        var continuationToResume: CheckedContinuation<CVPixelBuffer, Error>?
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        done = true
        if let continuation {
            continuationToResume = continuation
            self.continuation = nil
        } else {
            pendingResult = result
        }
        lock.unlock()
        if let continuationToResume {
            deliverTo(continuationToResume, result: result)
        }
    }

    private func deliverTo(_ continuation: CheckedContinuation<CVPixelBuffer, Error>, result: Result<CVPixelBuffer, Error>) {
        switch result {
        case .success(let value): continuation.resume(returning: value)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }
}

/// Decodes a single frame at a given time. Tries a VTDecompressionSession
/// (hardware) first; on any failure falls back to AVAssetReader (software)
/// and records the fallback reason. The reported `pathUsed` always matches
/// the path that actually produced the pixel buffer.
public final class VideoDecoder {
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func frame(at seconds: Double) async throws -> DecodedFrame {
        let asset = AVAsset(url: url)
        // loadTracks itself throws for a still image (AVFoundation
        // -11828 "Cannot Open") instead of returning an empty list,
        // so a throw must fall through to the ImageIO path below
        // exactly like "no video track" does. A genuinely unreadable
        // video still ends in .noStreams: stillImagePixelBuffer
        // returns nil for non-images.
        let videoTrack = (try? await asset.loadTracks(withMediaType: .video))?.first
        guard let videoTrack else {
            // No video track: a still image decodes via ImageIO instead.
            if let still = await Self.stillImagePixelBuffer(url: url) {
                return DecodedFrame(
                    pixelBuffer: still,
                    presentationTime: seconds,
                    pathUsed: .softwareAVFoundation,
                    fallbackReason: "Still image decoded via ImageIO.")
            }
            throw ImportFailure.noStreams
        }
        let formatDescriptions = try? await videoTrack.load(.formatDescriptions)

        if let desc = formatDescriptions?.first {
            let sample = try await readSampleBuffer(at: seconds, pixelFormat: nil)
            do {
                let pixelBuffer = try await decodeWithVideoToolbox(
                    sampleBuffer: sample, formatDescription: desc)
                return DecodedFrame(
                    pixelBuffer: pixelBuffer,
                    presentationTime: seconds,
                    pathUsed: .hardwareVideoToolbox,
                    fallbackReason: nil)
            } catch {
                let pixelBuffer = try await readPixelBuffer(at: seconds)
                return DecodedFrame(
                    pixelBuffer: pixelBuffer,
                    presentationTime: seconds,
                    pathUsed: .softwareAVFoundation,
                    fallbackReason: "VideoToolbox decode failed (\(error.localizedDescription)); fell back to AVAssetReader software decode.")
            }
        } else {
            let pixelBuffer = try await readPixelBuffer(at: seconds)
            return DecodedFrame(
                pixelBuffer: pixelBuffer,
                presentationTime: seconds,
                pathUsed: .softwareAVFoundation,
                fallbackReason: "No format description available for VideoToolbox; used AVAssetReader software decode.")
        }
    }

    // MARK: Still images

    /// Decodes a still image file (png/jpg/heic) into a pixel buffer so
    /// image clips render in preview and export like any other clip.
    static func stillImagePixelBuffer(url: URL) async -> CVPixelBuffer? {
        await Task.detached {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return pixelBuffer(from: cgImage)
        }.value
    }

    static func pixelBuffer(from image: CGImage) -> CVPixelBuffer? {
        let width = image.width
        let height = image.height
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let pixelBuffer = buffer else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }

    // MARK: Sample reading

    /// Reads the first sample at or after `seconds`. With `pixelFormat` nil
    /// the sample is compressed (for VideoToolbox); otherwise it is a
    /// decoded BGRA pixel buffer (software path).
    private func readSampleBuffer(at seconds: Double, pixelFormat: OSType?) async throws -> CMSampleBuffer {
        let asset = AVAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ImportFailure.noStreams
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any]? = pixelFormat.map {
            [kCVPixelBufferPixelFormatTypeKey as String: $0]
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        let start = CMTime(seconds: seconds, preferredTimescale: 600)
        reader.timeRange = CMTimeRange(
            start: start, duration: CMTime(seconds: 1, preferredTimescale: 600))
        guard reader.startReading() else {
            throw ImportFailure.unreadableContainer
        }
        guard let sample = output.copyNextSampleBuffer() else {
            throw ImportFailure.noStreams
        }
        return sample
    }

    private func readPixelBuffer(at seconds: Double) async throws -> CVPixelBuffer {
        let sample = try await readSampleBuffer(at: seconds, pixelFormat: kCVPixelFormatType_32BGRA)
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sample) else {
            throw ImportFailure.noStreams
        }
        return imageBuffer
    }

    // MARK: VideoToolbox

    private func decodeWithVideoToolbox(
        sampleBuffer: CMSampleBuffer,
        formatDescription: CMFormatDescription
    ) async throws -> CVPixelBuffer {
        var session: VTDecompressionSession?
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        let createStatus = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session)
        guard createStatus == noErr, let session else {
            throw VideoDecoderError.hardwareUnavailable(status: createStatus)
        }
        defer { VTDecompressionSessionInvalidate(session) }

        // Race the decode against a 15 s timeout. The decode task MUST be
        // cancellable: a VT output handler that never fires would otherwise
        // leave the checked continuation suspended forever and the task
        // group waiting on it — the previous version hung CI for 25+ min
        // on the ProRes test (this runner VM has no working hardware
        // ProRes decoder, so the handler never fires). The resume-once
        // box below makes cancellation actually resume the continuation,
        // so the timeout genuinely bounds the call and the caller can
        // fall back to software decode.
        return try await withThrowingTaskGroup(of: CVPixelBuffer.self) { group in
            group.addTask {
                let box = DecodeResumeBox()
                do {
                    return try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CVPixelBuffer, Error>) in
                            box.setContinuation(continuation)
                            var infoFlags = VTDecodeInfoFlags()
                            // Renamed in this SDK: VTDecompressionSessionDecodeFrame
                            // (_:sampleBuffer:flags:infoFlagsOut:outputHandler:).
                            let decodeStatus = VTDecompressionSessionDecodeFrame(
                                session,
                                sampleBuffer: sampleBuffer,
                                flags: [],
                                infoFlagsOut: &infoFlags
                            ) { status, _, imageBuffer, _, _ in
                                if status == noErr, let imageBuffer {
                                    box.resume(returning: imageBuffer)
                                } else {
                                    box.resume(throwing: VideoDecoderError.hardwareDecodeFailed(status: status))
                                }
                            }
                            if decodeStatus != noErr {
                                box.resume(throwing: VideoDecoderError.hardwareDecodeFailed(status: decodeStatus))
                            }
                        }
                    } onCancel: {
                        box.resume(throwing: CancellationError())
                    }
                } catch is CancellationError {
                    // The timeout task won the race and cancelled this
                    // decode (or the caller cancelled it): report a
                    // timeout so the caller falls back to software decode.
                    throw VideoDecoderError.hardwareTimeout
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 15_000_000_000)
                throw VideoDecoderError.hardwareTimeout
            }
            guard let result = try await group.next() else {
                throw VideoDecoderError.hardwareDecodeFailed(status: -1)
            }
            group.cancelAll()
            return result
        }
    }
}

// MARK: - Thumbnails

public enum ThumbnailGenerator {
    /// Renders a still at `seconds`, scaled so the long edge is at most
    /// `maxDimension` pixels. Returns nil when no frame can be rendered.
    public static func thumbnail(url: URL, at seconds: Double = 0, maxDimension: Int = 256) async -> CGImage? {
        // copyCGImage can block; keep it off the main actor.
        await Task.detached {
            let asset = AVAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            return try? generator.copyCGImage(at: time, actualTime: nil)
        }.value
    }

    /// Thumbnail for a still image file (ImageIO; AVAssetImageGenerator
    /// cannot read files with no video track).
    public static func stillImageThumbnail(url: URL, maxDimension: Int = 256) async -> CGImage? {
        await Task.detached {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
    }
}
