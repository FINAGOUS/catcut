import AVFoundation
import Foundation

// MARK: - Proxy tiers

public enum ProxyTier: String, CaseIterable, Codable {
    case p720 = "720p"
    case p540 = "540p"

    /// Long-edge size in pixels.
    public var longEdge: Int {
        switch self {
        case .p720: return 1280
        case .p540: return 960
        }
    }

    /// Export preset for this tier.
    public var exportPreset: String {
        switch self {
        case .p720: return AVAssetExportPreset1280x720
        case .p540: return AVAssetExportPreset960x540
        }
    }
}

public enum PlaybackSource: String, Codable, CaseIterable {
    case original
    case proxy
}

/// Per-item proxy state. `.missing` / `.notStarted` / `.failed` / `.cancelled`
/// are all hard states: playback in proxy mode throws instead of silently
/// falling back to the original.
public enum ProxyStatus: Equatable {
    case notStarted
    case generating(progress: Double)
    case ready
    case failed(reason: String)
    case missing
    case cancelled

    /// Value stored on MediaItem.proxyStatusRaw (project JSON).
    public var rawValue: String {
        switch self {
        case .notStarted: return "notStarted"
        case .generating: return "generating"
        case .ready: return "ready"
        case .failed: return "failed"
        case .missing: return "missing"
        case .cancelled: return "cancelled"
        }
    }

    public static func fromRawValue(_ raw: String) -> ProxyStatus {
        switch raw {
        case "ready": return .ready
        case "generating": return .generating(progress: 0)
        case "failed": return .failed(reason: "")
        case "missing": return .missing
        case "cancelled": return .cancelled
        default: return .notStarted
        }
    }
}

public enum ProxyError: Error, LocalizedError {
    case missingProxy(itemName: String)
    case generationFailed(reason: String)
    case sourceNotFound(path: String)

    public var errorDescription: String? {
        switch self {
        case .missingProxy(let itemName):
            return "Proxy missing for “\(itemName)”: playback in proxy mode cannot silently fall back to the original. Generate the proxy or switch playback to Original."
        case .generationFailed(let reason):
            return "Proxy generation failed: \(reason)"
        case .sourceNotFound(let path):
            return "Source file not found: \(path)"
        }
    }
}

// MARK: - Proxy manager

/// Generates H.264 proxy files in the background (default ON), resolves
/// playback URLs, and enforces the hard rule: a missing proxy is an error,
/// never a silent fallback. Export always uses the original (see
/// `originalURL(for:)`).
public final class ProxyManager {
    private var statuses: [UUID: ProxyStatus] = [:]
    private let statusesLock = NSLock()

    public init() {}

    public func status(for id: UUID) -> ProxyStatus {
        statusesLock.lock()
        defer { statusesLock.unlock() }
        return statuses[id] ?? .notStarted
    }

    public func setStatus(_ status: ProxyStatus, for id: UUID) {
        statusesLock.lock()
        defer { statusesLock.unlock() }
        statuses[id] = status
    }

    // MARK: Paths

    public func proxyURL(for item: MediaItem, tier: ProxyTier, cacheDir: URL) -> URL {
        let key = item.fileHash ?? item.id.uuidString
        return cacheDir
            .appendingPathComponent("proxies")
            .appendingPathComponent("\(key)_\(tier.rawValue).mp4")
    }

    public func originalURL(for item: MediaItem) -> URL {
        URL(fileURLWithPath: item.path)
    }

    /// Aspect-preserving target size for a tier. A source smaller than the
    /// tier is never upscaled: the proxy keeps the source size.
    public static func expectedProxyDimensions(
        sourceWidth: Int, sourceHeight: Int, tier: ProxyTier
    ) -> (width: Int, height: Int) {
        let longEdge = max(sourceWidth, sourceHeight)
        guard longEdge > tier.longEdge else {
            return (sourceWidth, sourceHeight)
        }
        let scale = Double(tier.longEdge) / Double(longEdge)
        // H.264 needs even dimensions.
        let width = max(2, (Int((Double(sourceWidth) * scale).rounded()) / 2) * 2)
        let height = max(2, (Int((Double(sourceHeight) * scale).rounded()) / 2) * 2)
        return (width, height)
    }

    // MARK: Playback resolution (hard missing-proxy error)

    /// Returns the URL the player should use. Proxy mode with a proxy that
    /// is not `.ready` throws `ProxyError.missingProxy` — never the original.
    public func playbackURL(
        for item: MediaItem,
        proxyStatus: ProxyStatus,
        preferProxy: Bool,
        cacheDir: URL
    ) throws -> URL {
        if preferProxy {
            guard proxyStatus == .ready else {
                throw ProxyError.missingProxy(itemName: item.name)
            }
            let tier = ProxyTier(rawValue: item.proxyTier ?? ProxyTier.p720.rawValue) ?? .p720
            return proxyURL(for: item, tier: tier, cacheDir: cacheDir)
        }
        return originalURL(for: item)
    }

    // MARK: Generation

    /// Generates the proxy, yielding progress 0...1. Cancellation of the
    /// consuming task cancels the export session and removes the partial file.
    public func generateProxy(
        for item: MediaItem,
        tier: ProxyTier,
        cacheDir: URL
    ) -> AsyncThrowingStream<Double, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runProxyExport(item: item, tier: tier, cacheDir: cacheDir) { progress in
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

    private func runProxyExport(
        item: MediaItem,
        tier: ProxyTier,
        cacheDir: URL,
        progress: @escaping (Double) -> Void
    ) async throws {
        let sourceURL = originalURL(for: item)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            setStatus(.failed(reason: "Source file not found"), for: item.id)
            throw ProxyError.sourceNotFound(path: sourceURL.path)
        }
        let dest = proxyURL(for: item, tier: tier, cacheDir: cacheDir)
        try FileManager.default.createDirectory(
            at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        setStatus(.generating(progress: 0), for: item.id)

        // No-upscale path: the source is already at or below the tier, so
        // the proxy is a copy at source size (flagged by the caller via
        // expectedProxyDimensions, not by upscaling).
        if let width = item.width, let height = item.height,
           max(width, height) <= tier.longEdge {
            do {
                try FileManager.default.copyItem(at: sourceURL, to: dest)
            } catch {
                setStatus(.failed(reason: error.localizedDescription), for: item.id)
                throw ProxyError.generationFailed(reason: error.localizedDescription)
            }
            progress(1.0)
            setStatus(.ready, for: item.id)
            return
        }

        let asset = AVAsset(url: sourceURL)
        // Note: this SDK has no AVAssetExportSession(asset:presetName:outputFileType:)
        // initializer; use the failable 2-argument init and set outputFileType.
        guard let session = AVAssetExportSession(asset: asset, presetName: tier.exportPreset) else {
            setStatus(.failed(reason: "Could not create export session"), for: item.id)
            throw ProxyError.generationFailed(reason: "Could not create export session for preset \(tier.exportPreset)")
        }
        session.outputURL = dest
        session.outputFileType = .mp4
        // Classic completion-handler export; the polling loop below watches
        // session.status (thread-safe) for completion / failure / cancel.
        session.exportAsynchronously {}
        // Hard deadline: a stalled export session must fail loudly instead
        // of hanging the caller (and CI) forever.
        let exportDeadline = Date().addingTimeInterval(120)
        do {
            var done = false
            while !done {
                try Task.checkCancellation()
                if Date() > exportDeadline {
                    throw ProxyError.generationFailed(reason: "Export timed out after 120 seconds")
                }
                switch session.status {
                case .completed:
                    done = true
                case .failed:
                    throw session.error
                        ?? ProxyError.generationFailed(reason: "Export failed for unknown reasons")
                case .cancelled:
                    throw CancellationError()
                default:
                    progress(Double(session.progress))
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            progress(1.0)
            setStatus(.ready, for: item.id)
        } catch is CancellationError {
            session.cancelExport()
            try? FileManager.default.removeItem(at: dest)
            setStatus(.cancelled, for: item.id)
            throw CancellationError()
        } catch {
            session.cancelExport()
            try? FileManager.default.removeItem(at: dest)
            setStatus(.failed(reason: error.localizedDescription), for: item.id)
            throw error
        }
    }
}
