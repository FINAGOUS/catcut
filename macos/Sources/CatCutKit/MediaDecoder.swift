import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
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
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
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

        // A decode whose output handler never fires must not hang CI forever.
        return try await withThrowingTaskGroup(of: CVPixelBuffer.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CVPixelBuffer, Error>) in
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
                            continuation.resume(returning: imageBuffer)
                        } else {
                            continuation.resume(throwing: VideoDecoderError.hardwareDecodeFailed(status: status))
                        }
                    }
                    if decodeStatus != noErr {
                        continuation.resume(throwing: VideoDecoderError.hardwareDecodeFailed(status: decodeStatus))
                    }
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
}
