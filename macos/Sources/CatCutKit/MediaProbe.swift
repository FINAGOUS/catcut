import AVFoundation
import CoreMedia
import Foundation

// MARK: - Probe result
//
// Every missing value becomes an estimate/default plus a warning entry.
// Probing NEVER throws: a half-readable file still yields a usable result.

public struct ProbeResult {
    public var durationSeconds: Double = 0
    public var width: Int?
    public var height: Int?
    public var frameRate: Double?
    /// Video codec FourCC string, e.g. "avc1", "hvc1", "apcn".
    public var videoCodec: String?
    /// Audio codec FourCC string, e.g. "aac ".
    public var audioCodec: String?
    /// Bit depth (8 / 10 / 12), nil when the container does not report it.
    public var bitDepth: Int?
    public var chromaSubsampling: String?
    public var colorPrimaries: String?
    public var transferFunction: String?
    public var hasAudio: Bool = false
    public var hasVideo: Bool = false
    public var warnings: [String] = []

    public init() {}
}

/// FourCC code (e.g. 0x61766331) rendered as a 4-character string ("avc1").
func fourCCString(_ code: FourCharCode) -> String {
    let bytes: [UInt8] = [
        UInt8((code >> 24) & 0xff),
        UInt8((code >> 16) & 0xff),
        UInt8((code >> 8) & 0xff),
        UInt8(code & 0xff),
    ]
    return String(bytes: bytes, encoding: .ascii) ?? String(format: "%08x", code)
}

// MARK: - Import failures (readable reason + one-click transcode exit)

public enum ImportFailure: Error, LocalizedError {
    case fileNotFound(path: String)
    case unreadableContainer
    case noStreams
    case unsupportedCodec(codec: String)
    case unsupportedProfile(detail: String)
    case unsupportedBitDepth(depth: Int)
    case corruptFile

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .unreadableContainer:
            return "Could not open the file: the container is not recognized or its header is damaged."
        case .noStreams:
            return "No video or audio streams were found in the file."
        case .unsupportedCodec(let codec):
            return "Unsupported codec or container: \(codec). AVFoundation cannot decode it."
        case .unsupportedProfile(let detail):
            return "Unsupported codec profile: \(detail)."
        case .unsupportedBitDepth(let depth):
            return "Unsupported bit depth: \(depth)-bit video. AVFoundation cannot decode it on this Mac."
        case .corruptFile:
            return "The file looks corrupt: no playable streams could be read."
        }
    }

    /// English recovery suggestion (shown in the UI next to the error).
    public var recoverySuggestion: String {
        switch self {
        case .fileNotFound:
            return "Check the file path, or relink the missing media."
        case .unreadableContainer, .noStreams, .corruptFile:
            return "Transcode to H.264/AAC MP4 and import again."
        case .unsupportedCodec, .unsupportedProfile, .unsupportedBitDepth:
            return "Transcode to H.264/AAC MP4 and import again."
        }
    }

    /// Chinese recovery suggestion (UI is bilingual).
    public var recoverySuggestionZH: String {
        switch self {
        case .fileNotFound:
            return "请检查文件路径，或重新链接缺失的素材。"
        case .unreadableContainer, .noStreams, .corruptFile:
            return "一键转码为 H.264/AAC MP4 后导入。"
        case .unsupportedCodec, .unsupportedProfile, .unsupportedBitDepth:
            return "一键转码为 H.264/AAC MP4 后导入。"
        }
    }

    /// True when the one-click transcode path is a plausible fix.
    public var transcodeRecommended: Bool {
        switch self {
        case .fileNotFound: return false
        case .unreadableContainer, .noStreams, .unsupportedCodec,
             .unsupportedProfile, .unsupportedBitDepth, .corruptFile:
            return true
        }
    }
}

// MARK: - Prober

/// Resume-once holder for a probe load. The load task and the timeout task
/// race; the first result wins and the other is discarded, so the
/// continuation is resumed exactly once.
private final class TimeoutResumeBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    private var hasPending = false
    private var pendingValue: T?
    private var done = false

    func setContinuation(_ continuation: CheckedContinuation<T?, Never>) {
        var deliver: T?
        var shouldDeliver = false
        lock.lock()
        if hasPending {
            deliver = pendingValue
            shouldDeliver = true
        } else {
            self.continuation = continuation
        }
        lock.unlock()
        if shouldDeliver {
            continuation.resume(returning: deliver)
        }
    }

    func resume(returning value: T?) {
        var toResume: CheckedContinuation<T?, Never>?
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        done = true
        if let continuation {
            toResume = continuation
            self.continuation = nil
        } else {
            hasPending = true
            pendingValue = value
        }
        lock.unlock()
        toResume?.resume(returning: value)
    }
}

public enum MediaProber {
    /// Runs an AVFoundation property load with a hard deadline (default
    /// 10 s). `AVAsset.load` can stall indefinitely on malformed files;
    /// without this, probing a corrupt file would hang the caller forever
    /// (this hung CI for 5+ min on a 4 KB random-bytes file). Returns nil
    /// on timeout or on load error.
    private static func loadWithTimeout<T>(
        seconds: Double = 10,
        _ operation: @escaping () async throws -> T
    ) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let box = TimeoutResumeBox<T>()
            box.setContinuation(continuation)
            let work = Task {
                let value = try? await operation()
                box.resume(returning: value)
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                work.cancel()
                box.resume(returning: nil)
            }
        }
    }

    /// Probes a media file. Never throws; missing values become
    /// estimates/defaults and are recorded in `warnings`.
    public static func probe(url: URL) async -> ProbeResult {
        var result = ProbeResult()
        let asset = AVAsset(url: url)

        let videoTracks = await loadWithTimeout { try await asset.loadTracks(withMediaType: .video) } ?? []
        let audioTracks = await loadWithTimeout { try await asset.loadTracks(withMediaType: .audio) } ?? []
        result.hasVideo = !videoTracks.isEmpty
        result.hasAudio = !audioTracks.isEmpty

        // Duration: container first, then track time range, then 0 + warning.
        if let duration = await loadWithTimeout({ try await asset.load(.duration) }),
           duration.isNumeric, CMTimeGetSeconds(duration) > 0 {
            result.durationSeconds = CMTimeGetSeconds(duration)
        } else if let track = videoTracks.first ?? audioTracks.first,
                  let range = await loadWithTimeout({ try await track.load(.timeRange) }),
                  range.duration.isNumeric, CMTimeGetSeconds(range.duration) > 0 {
            result.durationSeconds = CMTimeGetSeconds(range.duration)
            result.warnings.append("Duration missing from container; estimated from track time range.")
        } else {
            result.warnings.append("Duration unknown; defaulted to 0.")
        }

        if let track = videoTracks.first {
            if let size = await loadWithTimeout({ try await track.load(.naturalSize) }), size.width > 0, size.height > 0 {
                result.width = Int(size.width)
                result.height = Int(size.height)
            } else {
                result.warnings.append("Video dimensions unknown.")
            }
            if let fps = await loadWithTimeout({ try await track.load(.nominalFrameRate) }), fps > 0 {
                result.frameRate = Double(fps)
            } else {
                result.frameRate = 30
                result.warnings.append("Frame rate unknown; defaulted to 30 fps.")
            }
            if let descriptions = await loadWithTimeout({ try await track.load(.formatDescriptions) }),
               let desc = descriptions.first {
                result.videoCodec = fourCCString(CMFormatDescriptionGetMediaSubType(desc))
                if let depth = CMFormatDescriptionGetExtension(
                    desc, extensionKey: kCMFormatDescriptionExtension_Depth) as? NSNumber {
                    result.bitDepth = depth.intValue
                } else {
                    result.warnings.append("Bit depth unknown.")
                }
                // Note: there is no kCMFormatDescriptionExtension_ChromaSubsampling
                // constant in this SDK, so chroma stays nil (unknown) rather
                // than guessing from an unverified key string.
                result.colorPrimaries = CMFormatDescriptionGetExtension(
                    desc, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
                result.transferFunction = CMFormatDescriptionGetExtension(
                    desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            } else {
                result.warnings.append("Video format description unavailable.")
            }
        } else if result.hasAudio {
            result.warnings.append("No video track; audio-only file.")
        }

        if let track = audioTracks.first,
           let descriptions = await loadWithTimeout({ try await track.load(.formatDescriptions) }),
           let desc = descriptions.first {
            result.audioCodec = fourCCString(CMFormatDescriptionGetMediaSubType(desc))
        }

        if !result.hasVideo && !result.hasAudio {
            result.warnings.append("No video or audio tracks found; the file may be corrupt or in an unsupported container.")
        }
        return result
    }
}

// MARK: - Importer

public enum MediaImporter {
    /// Containers AVFoundation cannot demux at all (no FFmpeg in S1).
    /// These fail import with a transcode recommendation; the transcode path
    /// can only fix files AVFoundation itself can read, so the UI must say
    /// so honestly if the transcode then fails too.
    public static let unsupportedContainerExtensions: Set<String> = [
        "mkv", "webm", "avi", "flv", "wmv", "vob", "mpg", "mpeg", "ts", "m2ts",
    ]

    /// Codecs AVFoundation cannot decode (VP9 / AV1 in a readable container).
    public static let unsupportedVideoCodecs: Set<String> = ["vp09", "vp08", "av01"]

    /// Probes the file and builds a MediaItem. Throws a readable
    /// ImportFailure for files that cannot be used; never crashes on
    /// malformed input.
    public static func importFile(url: URL) async throws -> (item: MediaItem, probe: ProbeResult) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ImportFailure.fileNotFound(path: url.path)
        }
        let probe = await MediaProber.probe(url: url)
        let ext = url.pathExtension.lowercased()

        if !probe.hasVideo && !probe.hasAudio {
            if unsupportedContainerExtensions.contains(ext) {
                throw ImportFailure.unsupportedCodec(codec: ext.uppercased() + " container")
            }
            throw ImportFailure.corruptFile
        }
        if let codec = probe.videoCodec?.lowercased(),
           unsupportedVideoCodecs.contains(codec) {
            throw ImportFailure.unsupportedCodec(codec: codec)
        }
        // 12-bit HEVC cannot be decoded by AVFoundation; 12-bit ProRes 4444
        // CAN, so the bit-depth rejection applies to HEVC only.
        if let codec = probe.videoCodec?.lowercased(),
           (codec == "hvc1" || codec == "hev1"), probe.bitDepth == 12 {
            throw ImportFailure.unsupportedBitDepth(depth: 12)
        }

        var item = MediaItem()
        item.name = url.deletingPathExtension().lastPathComponent
        item.path = url.path
        item.kind = probe.hasVideo ? .video : .audio
        item.durationSeconds = probe.durationSeconds
        item.width = probe.width
        item.height = probe.height
        item.frameRate = probe.frameRate
        item.codec = probe.videoCodec ?? probe.audioCodec
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 {
            item.fileSize = size
        }
        item.fileHash = try? MediaHash.sha256Hex(of: url)
        item.probeWarnings = probe.warnings
        return (item, probe)
    }
}
