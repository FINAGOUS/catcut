import CoreGraphics
import Foundation
import ImageIO

// MARK: - Media library store
//
// Import flow: pick/drop a file → probe (async, never throws) → item added
// with probe info → proxy generation enqueued automatically (default ON) →
// thumbnail + waveform generated in the background. Disk cache lives under
// the cache directory: thumbnails/<hash>.jpg, waveforms/<hash>.json,
// proxies/<hash>_<tier>.mp4. External/network volumes get a warning on the
// item (plan §1.1; full S7 treatment deferred).

@MainActor
public final class MediaLibraryStore: ObservableObject {
    @Published public var items: [MediaItem] = []
    @Published public var probeResults: [UUID: ProbeResult] = [:]
    @Published public var proxyStatus: [UUID: ProxyStatus] = [:]
    @Published public var thumbnails: [UUID: CGImage] = [:]
    @Published public var waveforms: [UUID: [Float]] = [:]
    @Published public var selectedItemID: UUID?
    @Published public var playbackSource: PlaybackSource = .proxy
    /// S9a: when true, playback prefers a ready optimized-media file
    /// over the proxy/original resolution below; when no optimized
    /// file is ready the existing resolution applies unchanged.
    @Published public var preferOptimizedMedia = false
    @Published public var backgroundTasks: [BackgroundTask] = []
    @Published public var lastImportError: ImportFailure?
    @Published public var lastImportURL: URL?

    public var proxySettings = ProxySettings()
    public let proxyManager = ProxyManager()
    public let libraryManager = MediaLibraryManager()
    public let optimizedMediaManager = OptimizedMediaManager()
    public let cacheDirectory: URL
    public let cacheManager: CacheManager

    private var taskHandles: [UUID: Task<Void, Never>] = [:]

    public init(cacheDirectory: URL? = nil) {
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            self.cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent("com.catcut.macos")
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("com.catcut.macos")
        }
        // The store owns this directory: create it here so the
        // library is usable straight after init (a fresh machine has
        // no ~/Library/Caches/com.catcut.macos yet — the S10 test
        // caught that init left it missing).
        try? FileManager.default.createDirectory(
            at: self.cacheDirectory, withIntermediateDirectories: true)
        self.cacheManager = CacheManager(cacheDirectory: self.cacheDirectory)
    }

    // MARK: Disk cache paths

    public static func cacheKey(for item: MediaItem) -> String {
        item.fileHash ?? item.id.uuidString
    }

    public static func thumbnailCacheURL(for item: MediaItem, cacheDir: URL) -> URL {
        cacheDir.appendingPathComponent("thumbnails").appendingPathComponent("\(cacheKey(for: item)).jpg")
    }

    public static func waveformCacheURL(for item: MediaItem, cacheDir: URL) -> URL {
        cacheDir.appendingPathComponent("waveforms").appendingPathComponent("\(cacheKey(for: item)).json")
    }

    // MARK: Import

    /// Imports one file. On failure `lastImportError` / `lastImportURL` are
    /// set for the UI alert (with the Transcode & Import exit); the throw
    /// never escapes to the UI.
    public func importFile(url: URL) async {
        do {
            let (item, probe) = try await MediaImporter.importFile(url: url)
            probeResults[item.id] = probe
            items.append(item)
            proxyStatus[item.id] = .notStarted
            startBackgroundWork(for: item)
        } catch let failure as ImportFailure {
            lastImportError = failure
            lastImportURL = url
        } catch {
            lastImportError = .unreadableContainer
            lastImportURL = url
        }
    }

    public func clearLastImportError() {
        lastImportError = nil
        lastImportURL = nil
    }

    /// One-click exit from an import failure: transcode the failed file and
    /// import the result. The new item records `transcodedFrom`.
    public func transcodeAndImportLastFailure() async {
        guard let url = lastImportURL else { return }
        lastImportError = nil
        lastImportURL = nil
        let destDir = cacheDirectory.appendingPathComponent("transcoded")
        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        let dest = destDir.appendingPathComponent(
            url.deletingPathExtension().lastPathComponent + "-editable.mp4")
        let task = BackgroundTask(kind: .transcode, mediaItemID: nil, label: "Transcode: \(url.lastPathComponent)")
        backgroundTasks.append(task)
        do {
            let (item, probe) = try await Transcoder.transcodeAndImport(url: url, destination: dest)
            probeResults[item.id] = probe
            items.append(item)
            proxyStatus[item.id] = .notStarted
            updateTask(task.id, progress: 1, state: .done)
            startBackgroundWork(for: item)
        } catch let failure as ImportFailure {
            updateTask(task.id, progress: 0, state: .failed, errorMessage: failure.localizedDescription)
            lastImportError = failure
            lastImportURL = url
        } catch {
            updateTask(task.id, progress: 0, state: .failed, errorMessage: error.localizedDescription)
            lastImportError = .unreadableContainer
            lastImportURL = url
        }
    }

    // MARK: Playback resolution

    /// URL the player should use for `item`. When optimized playback is
    /// on and a ready optimized file exists for the item, that file wins.
    /// Otherwise the existing resolution applies: proxy mode with a proxy
    /// that is not ready throws `ProxyError.missingProxy` (hard error).
    public func playbackURL(for item: MediaItem) throws -> URL {
        if preferOptimizedMedia, let optimized = optimizedPlaybackURL(for: item) {
            return optimized
        }
        let status = proxyStatus[item.id] ?? proxyManager.status(for: item.id)
        return try proxyManager.playbackURL(
            for: item, proxyStatus: status,
            preferProxy: playbackSource == .proxy, cacheDir: cacheDirectory)
    }

    /// Export always uses the original, whatever the playback source is.
    public func originalURL(for item: MediaItem) -> URL {
        proxyManager.originalURL(for: item)
    }

    // MARK: Optimized-media status glue (S9a)

    /// Optimized-media status for `item`: the manager's in-memory state
    /// first (it tracks live generation), then the persisted
    /// `optimizedMediaStatusRaw` from the project JSON. A `.ready` whose
    /// file is gone on disk is reported `.failed`, so the player falls
    /// back instead of opening a missing file.
    public func optimizedStatus(for item: MediaItem) -> OptimizedMediaStatus {
        let live = optimizedMediaManager.status(for: item.id)
        let base: OptimizedMediaStatus
        switch live {
        case .notStarted:
            base = OptimizedMediaStatus.fromRawValue(item.optimizedMediaStatusRaw)
        default:
            base = live
        }
        if base == .ready, optimizedPlaybackURL(for: item) == nil {
            return .failed(reason: "Optimized media file is missing on disk")
        }
        return base
    }

    /// URL to play when optimized playback is on and an optimized file is
    /// ready, or nil when there is nothing playable (the caller falls
    /// back to proxy/original resolution). The stored path wins when it
    /// exists; otherwise the manager's canonical cache path is tried.
    public func optimizedPlaybackURL(for item: MediaItem) -> URL? {
        var candidates: [URL] = []
        if let path = item.optimizedMediaPath {
            candidates.append(URL(fileURLWithPath: path))
        }
        if let kind = optimizedKind(for: item) {
            candidates.append(optimizedMediaManager.optimizedURL(
                for: item, kind: kind, cacheDir: cacheDirectory))
        }
        return candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
    }

    /// The optimized-media kind recorded on the item ("ProRes Proxy" /
    /// "ProRes 422" / "DNxHR"), or nil when none was ever generated.
    public func optimizedKind(for item: MediaItem) -> OptimizedMediaKind? {
        guard let name = item.optimizedMediaKind else { return nil }
        return OptimizedMediaKind.allCases.first(where: { $0.displayName == name })
    }

    // MARK: Proxy tier switching

    /// Regenerates the proxy for `item` at `tier` (deletes the old one).
    public func regenerateProxy(for item: MediaItem, tier: ProxyTier) {
        // Cancel any in-flight proxy task for this item.
        for task in backgroundTasks where task.kind == .proxy && task.mediaItemID == item.id && task.state == .running {
            cancelBackgroundTask(id: task.id)
        }
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx].proxyTier = tier.rawValue
        }
        var updated = item
        updated.proxyTier = tier.rawValue
        proxyStatus[item.id] = .notStarted
        startProxyGeneration(for: updated, tier: tier)
    }

    // MARK: Optimized media (S8, plan §1.1-3)

    /// Generates optimized media for `item` in the background (same
    /// pattern as proxy generation: background task + progress + cancel).
    /// DNxHR fails honestly via the manager (no DNxHR encoder exists in
    /// the native stack); the task is marked failed with that reason.
    public func generateOptimizedMedia(for item: MediaItem, kind: OptimizedMediaKind) {
        let task = BackgroundTask(kind: .optimizedMedia, mediaItemID: item.id, label: "Optimized \(kind.displayName): \(item.name)")
        backgroundTasks.append(task)
        let handle = Task {
            do {
                for try await progress in self.optimizedMediaManager.generate(
                    for: item, kind: kind, cacheDir: self.cacheDirectory) {
                    self.updateTask(task.id, progress: progress, state: .running)
                }
                self.updateTask(task.id, progress: 1, state: .done)
                if let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                    self.items[idx].optimizedMediaPath = self.optimizedMediaManager.optimizedURL(
                        for: item, kind: kind, cacheDir: self.cacheDirectory).path
                    self.items[idx].optimizedMediaKind = kind.displayName
                    self.items[idx].optimizedMediaStatusRaw = OptimizedMediaStatus.ready.rawValue
                }
            } catch is CancellationError {
                self.setTaskState(task.id, state: .cancelled)
            } catch {
                self.updateTask(task.id, progress: 0, state: .failed, errorMessage: error.localizedDescription)
                if let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                    // Keep the DNxHR distinction: the engine reports it as
                    // unavailable (no codec), not a failed encode.
                    if case OptimizedMediaError.codecUnavailable = error {
                        self.items[idx].optimizedMediaStatusRaw =
                            OptimizedMediaStatus.unavailable(reason: error.localizedDescription).rawValue
                    } else {
                        self.items[idx].optimizedMediaStatusRaw =
                            OptimizedMediaStatus.failed(reason: error.localizedDescription).rawValue
                    }
                }
            }
        }
        taskHandles[task.id] = handle
        if let idx = backgroundTasks.firstIndex(where: { $0.id == task.id }) {
            backgroundTasks[idx].onCancel = { [weak self] in
                Task { @MainActor in self?.cancelBackgroundTask(id: task.id) }
            }
        }
    }

    // MARK: Cache quota (S8, plan §1.1-6)

    /// Enforces the cache quota (LRU auto-clean across proxies,
    /// thumbnails, waveforms, transcoded and optimized-media files).
    public func enforceCacheQuota() -> CacheCleanupResult {
        cacheManager.enforceQuota()
    }

    /// Current cache usage, per category, for the size visualization.
    public func cacheUsage() -> CacheUsageReport {
        cacheManager.usageReport()
    }

    /// Warning when the cache lives on an external or network volume, or
    /// nil for a fast local disk.
    public func cacheVolumeWarning() -> String? {
        CacheManager.volumeWarning(for: cacheDirectory)
    }

    // MARK: Background work

    private func startBackgroundWork(for item: MediaItem) {
        // Thumbnail.
        let thumbTask = BackgroundTask(kind: .thumbnail, mediaItemID: item.id, label: "Thumbnail: \(item.name)")
        backgroundTasks.append(thumbTask)
        Task {
            let cg: CGImage?
            if item.kind == .image {
                // Stills have no video track; thumbnail via ImageIO.
                cg = await ThumbnailGenerator.stillImageThumbnail(
                    url: URL(fileURLWithPath: item.path), maxDimension: 256)
            } else {
                cg = await ThumbnailGenerator.thumbnail(
                    url: URL(fileURLWithPath: item.path), at: 0, maxDimension: 256)
            }
            if let cg = cg {
                self.thumbnails[item.id] = cg
                Self.writeThumbnailJPEG(cg, to: Self.thumbnailCacheURL(for: item, cacheDir: self.cacheDirectory))
                if let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                    self.items[idx].thumbnailCached = true
                }
            }
            self.updateTask(thumbTask.id, progress: 1, state: .done)
        }

        // Waveform.
        let waveTask = BackgroundTask(kind: .waveform, mediaItemID: item.id, label: "Waveform: \(item.name)")
        backgroundTasks.append(waveTask)
        Task {
            let peaks = await WaveformGenerator.peaks(for: URL(fileURLWithPath: item.path), bucketCount: 100)
            self.waveforms[item.id] = peaks
            if let data = try? JSONEncoder().encode(peaks) {
                let url = Self.waveformCacheURL(for: item, cacheDir: self.cacheDirectory)
                try? FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url)
            }
            if let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                self.items[idx].waveformCached = true
            }
            self.updateTask(waveTask.id, progress: 1, state: .done)
        }

        // Proxy (default ON). Stills need no proxy.
        if proxySettings.enabled && item.kind != .image {
            let tier = ProxyTier(rawValue: proxySettings.tier) ?? .p720
            startProxyGeneration(for: item, tier: tier)
        }
    }

    private func startProxyGeneration(for item: MediaItem, tier: ProxyTier) {
        let proxyTask = BackgroundTask(kind: .proxy, mediaItemID: item.id, label: "Proxy \(tier.rawValue): \(item.name)")
        backgroundTasks.append(proxyTask)
        proxyStatus[item.id] = .generating(progress: 0)
        let handle = Task {
            do {
                for try await progress in self.proxyManager.generateProxy(
                    for: item, tier: tier, cacheDir: self.cacheDirectory) {
                    self.proxyStatus[item.id] = .generating(progress: progress)
                    self.updateTask(proxyTask.id, progress: progress, state: .running)
                }
                self.proxyStatus[item.id] = .ready
                self.updateTask(proxyTask.id, progress: 1, state: .done)
                if let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                    self.items[idx].proxyPath = self.proxyManager.proxyURL(
                        for: item, tier: tier, cacheDir: self.cacheDirectory).path
                    self.items[idx].proxyTier = tier.rawValue
                    self.items[idx].proxyStatusRaw = ProxyStatus.ready.rawValue
                }
            } catch is CancellationError {
                self.proxyStatus[item.id] = .cancelled
                self.setTaskState(proxyTask.id, state: .cancelled)
            } catch {
                self.proxyStatus[item.id] = .failed(reason: error.localizedDescription)
                self.updateTask(proxyTask.id, progress: 0, state: .failed, errorMessage: error.localizedDescription)
            }
        }
        taskHandles[proxyTask.id] = handle
        if let idx = backgroundTasks.firstIndex(where: { $0.id == proxyTask.id }) {
            backgroundTasks[idx].onCancel = { [weak self] in
                Task { @MainActor in self?.cancelBackgroundTask(id: proxyTask.id) }
            }
        }
    }

    // MARK: Task bookkeeping

    public func updateTask(_ id: UUID, progress: Double, state: BackgroundTaskState, errorMessage: String? = nil) {
        guard let idx = backgroundTasks.firstIndex(where: { $0.id == id }) else { return }
        backgroundTasks[idx].progress = progress
        backgroundTasks[idx].state = state
        if let errorMessage {
            backgroundTasks[idx].errorMessage = errorMessage
        }
    }

    public func setTaskState(_ id: UUID, state: BackgroundTaskState) {
        guard let idx = backgroundTasks.firstIndex(where: { $0.id == id }) else { return }
        backgroundTasks[idx].state = state
    }

    public func cancelBackgroundTask(id: UUID) {
        taskHandles[id]?.cancel()
        taskHandles[id] = nil
        setTaskState(id, state: .cancelled)
    }

    // MARK: Thumbnail disk cache

    private static func writeThumbnailJPEG(_ cgImage: CGImage, to url: URL) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(
            dest, cgImage,
            [kCGImageDestinationLossyCompressionQuality as String: 0.8] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }
}
