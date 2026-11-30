import AVFoundation
import CoreMedia
import Foundation
import ImageIO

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

    /// Bit depth from the codec configuration atoms in the format
    /// description, or from the FourCC for ProRes. Returns nil when the
    /// atoms are absent (caller records a warning).
    /// - HEVC (hvc1/hev1): general_profile_idc (record byte 1, low 5
    ///   bits) implies the depth for the Main family — Main=8, Main
    ///   10=10, Main 12=12, 4:2:2 10=10, 4:2:2 12=12, 4:4:4 10=10,
    ///   4:4:4 12=12. The bit_depth_luma_minus8 field itself is NOT
    ///   used: encoders leave it at 0 even for Main 10 (verified on CI:
    ///   profile 2, fields 0). Only the ambiguous Main 4:4:4 profile
    ///   falls back to that field, and only when it is nonzero.
    /// - H.264 (avc1): AVCDecoderConfigurationRecord byte 1 = profile;
    ///   110 (High 10) and 122 (High 4:2:2) are 10-bit, 66/77/88/100 are
    ///   8-bit; anything else is ambiguous (depth lives in the SPS).
    /// - ProRes: the 422 family (apcn/apch/apcs/apco) is 10-bit, the
    ///   4444 family (ap4h/ap4x) is 12-bit.
    /// The atom values are the full boxes (8-byte size + type header),
    /// so the header is stripped before reading the record offsets.
    private static func bitDepthFromFormatDescription(_ desc: CMFormatDescription, codec: String?) -> Int? {
        let atoms = CMFormatDescriptionGetExtension(
            desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        func recordBytes(_ data: Data, fourCC: [UInt8]) -> [UInt8]? {
            var bytes = [UInt8](data)
            if bytes.count >= 8, Array(bytes[4..<8]) == fourCC {
                bytes.removeFirst(8)
            }
            return bytes
        }
        switch codec?.lowercased() {
        case "hvc1", "hev1":
            if let hvcC = atoms?["hvcC"] as? Data,
               let bytes = recordBytes(hvcC, fourCC: [0x68, 0x76, 0x63, 0x43]), bytes.count > 17 {
                switch Int(bytes[1] & 0x1F) {
                case 1: return 8
                case 2, 4, 7: return 10
                case 3, 5, 8: return 12
                default:
                    let lumaMinus8 = Int(bytes[17] & 0x07)
                    return lumaMinus8 == 0 ? nil : lumaMinus8 + 8
                }
            }
            return nil
        case "avc1":
            if let avcC = atoms?["avcC"] as? Data,
               let bytes = recordBytes(avcC, fourCC: [0x61, 0x76, 0x63, 0x43]), bytes.count > 1 {
                switch bytes[1] {
                case 110, 122: return 10
                case 66, 77, 88, 100: return 8
                default: return nil
                }
            }
            return nil
        case "apcn", "apch", "apcs", "apco":
            return 10
        case "ap4h", "ap4x":
            return 12
        default:
            return nil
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
                // Bit depth comes from the codec configuration atoms (see
                // bitDepthFromFormatDescription). The old Depth-extension
                // read returned 24 ("millions of colors") for both 8-bit
                // and 10-bit files, so it cannot distinguish bit depths.
                result.bitDepth = bitDepthFromFormatDescription(desc, codec: result.videoCodec)
                if result.bitDepth == nil {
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

    /// Still-image extensions the importer accepts via ImageIO
    /// (AVFoundation cannot probe files with no video/audio track).
    public static let stillImageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic"]

    /// Default timeline length for an imported still image (trimmable
    /// on the timeline once inserted).
    public static let defaultStillDurationSeconds: Double = 5.0

    /// Imports a still image via ImageIO: dimensions from the file,
    /// default still duration, no proxy (stills need none). Throws
    /// `.corruptFile` when the file is not a readable image.
    public static func importStillImage(url: URL) throws -> (item: MediaItem, probe: ProbeResult) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            throw ImportFailure.corruptFile
        }
        var probe = ProbeResult()
        probe.durationSeconds = defaultStillDurationSeconds
        probe.width = width
        probe.height = height
        probe.warnings = ["Still image: shown for \(defaultStillDurationSeconds)s on the timeline (trimmable)."]
        var item = MediaItem()
        item.name = url.deletingPathExtension().lastPathComponent
        item.path = url.path
        item.kind = .image
        item.durationSeconds = defaultStillDurationSeconds
        item.width = width
        item.height = height
        item.codec = url.pathExtension.uppercased()
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 {
            item.fileSize = size
        }
        item.fileHash = try? MediaHash.sha256Hex(of: url)
        item.probeWarnings = probe.warnings
        return (item, probe)
    }

    /// Probes the file and builds a MediaItem. Throws a readable
    /// ImportFailure for files that cannot be used; never crashes on
    /// malformed input.
    public static func importFile(url: URL) async throws -> (item: MediaItem, probe: ProbeResult) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ImportFailure.fileNotFound(path: url.path)
        }
        let ext = url.pathExtension.lowercased()
        if stillImageExtensions.contains(ext) {
            return try importStillImage(url: url)
        }
        let probe = await MediaProber.probe(url: url)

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
