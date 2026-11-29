import Foundation

// MARK: - Cache quota / auto-clean / size visualization (plan §1.1-6)
//
// One manager for everything under the cache directory: a configurable
// quota (10 GiB default), LRU auto-clean across the managed categories
// (proxies / thumbnails / waveforms / transcoded / optimized media),
// per-category size accounting, and a visualization model (segments with
// fractions of total and of quota) for the UI. Files outside the managed
// categories are counted in the report as `.other` but are never deleted
// by auto-clean. The existing external/network-volume warning is carried
// through here: a cache on a non-local volume warns, a local disk does not.

public enum CacheCategory: String, CaseIterable, Codable {
    case proxies
    case thumbnails
    case waveforms
    case transcoded
    case optimized
    /// Files under the cache root that belong to no managed category.
    /// Counted, never auto-deleted.
    case other

    public var directoryName: String {
        switch self {
        case .proxies: return "proxies"
        case .thumbnails: return "thumbnails"
        case .waveforms: return "waveforms"
        case .transcoded: return "transcoded"
        case .optimized: return "optimized"
        case .other: return ""
        }
    }

    public var displayName: String {
        switch self {
        case .proxies: return "Proxies"
        case .thumbnails: return "Thumbnails"
        case .waveforms: return "Waveforms"
        case .transcoded: return "Transcoded"
        case .optimized: return "Optimized media"
        case .other: return "Other"
        }
    }

    /// True for categories auto-clean may delete from.
    public var isManaged: Bool { self != .other }
}

public struct CacheUsageSegment: Equatable {
    public var category: CacheCategory
    public var bytes: Int64
    /// Share of the total cache size (0 when the cache is empty).
    public var fractionOfTotal: Double
    /// Share of the quota (can exceed 1 when over quota).
    public var fractionOfQuota: Double
}

public struct CacheUsageReport: Equatable {
    public var totalBytes: Int64
    public var quotaBytes: Int64
    public var isOverQuota: Bool { totalBytes > quotaBytes }
    public var perCategory: [CacheCategory: Int64]
    /// Segments sorted largest first; fractions sum to 1 when non-empty.
    public var segments: [CacheUsageSegment]
}

public struct CacheCleanupResult: Equatable {
    public var removedFileCount: Int
    public var removedBytes: Int64
    public var totalBytesBefore: Int64
    public var totalBytesAfter: Int64
    public var wasOverQuota: Bool
}

private struct CacheFileEntry {
    var url: URL
    var bytes: Int64
    var modificationDate: Date
    var category: CacheCategory
}

public final class CacheManager {
    /// Sane default quota: 10 GiB. Proxies + optimized media are large;
    /// 10 GiB holds a typical session's worth without filling the disk.
    public static let defaultQuotaBytes: Int64 = 10 * 1024 * 1024 * 1024

    public let cacheDirectory: URL
    public var quotaBytes: Int64

    public init(cacheDirectory: URL, quotaBytes: Int64 = CacheManager.defaultQuotaBytes) {
        self.cacheDirectory = cacheDirectory
        self.quotaBytes = quotaBytes
    }

    // MARK: Accounting

    public func directory(for category: CacheCategory) -> URL {
        category == .other
            ? cacheDirectory
            : cacheDirectory.appendingPathComponent(category.directoryName)
    }

    /// Bytes per category (missing directories count as 0).
    public func sizeByCategory() -> [CacheCategory: Int64] {
        var sizes: [CacheCategory: Int64] = [:]
        for entry in scanEntries() {
            sizes[entry.category, default: 0] += entry.bytes
        }
        for category in CacheCategory.allCases {
            sizes[category, default: 0] += 0
        }
        return sizes
    }

    public func totalBytes() -> Int64 {
        scanEntries().reduce(0) { $0 + $1.bytes }
    }

    /// Full usage report for the size visualization.
    public func usageReport() -> CacheUsageReport {
        let perCategory = sizeByCategory()
        let total = perCategory.values.reduce(0, +)
        let segments = CacheCategory.allCases
            .map { category -> CacheUsageSegment in
                let bytes = perCategory[category] ?? 0
                return CacheUsageSegment(
                    category: category,
                    bytes: bytes,
                    fractionOfTotal: total > 0 ? Double(bytes) / Double(total) : 0,
                    fractionOfQuota: quotaBytes > 0 ? Double(bytes) / Double(quotaBytes) : 0)
            }
            .filter { $0.bytes > 0 }
            .sorted { $0.bytes > $1.bytes }
        return CacheUsageReport(
            totalBytes: total,
            quotaBytes: quotaBytes,
            perCategory: perCategory,
            segments: segments)
    }

    // MARK: Auto-clean (LRU)

    /// Deletes oldest-first across the managed categories until the total
    /// is at or under the quota. No-op when already under quota.
    /// `.other` files are never deleted. Returns what was removed.
    @discardableResult
    public func enforceQuota() -> CacheCleanupResult {
        let entries = scanEntries()
        let totalBefore = entries.reduce(0) { $0 + $1.bytes }
        guard totalBefore > quotaBytes else {
            return CacheCleanupResult(
                removedFileCount: 0, removedBytes: 0,
                totalBytesBefore: totalBefore, totalBytesAfter: totalBefore,
                wasOverQuota: false)
        }
        let managed = entries
            .filter { $0.category.isManaged }
            .sorted { $0.modificationDate < $1.modificationDate }
        var remaining = totalBefore
        var removedCount = 0
        var removedBytes: Int64 = 0
        for entry in managed where remaining > quotaBytes {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                remaining -= entry.bytes
                removedCount += 1
                removedBytes += entry.bytes
            }
        }
        return CacheCleanupResult(
            removedFileCount: removedCount, removedBytes: removedBytes,
            totalBytesBefore: totalBefore, totalBytesAfter: remaining,
            wasOverQuota: true)
    }

    /// Removes managed-category files older than `age` (seconds).
    @discardableResult
    public func removeFilesOlderThan(_ age: TimeInterval) -> CacheCleanupResult {
        let entries = scanEntries()
        let totalBefore = entries.reduce(0) { $0 + $1.bytes }
        let cutoff = Date().addingTimeInterval(-age)
        var removedCount = 0
        var removedBytes: Int64 = 0
        for entry in entries where entry.category.isManaged && entry.modificationDate < cutoff {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                removedCount += 1
                removedBytes += entry.bytes
            }
        }
        return CacheCleanupResult(
            removedFileCount: removedCount, removedBytes: removedBytes,
            totalBytesBefore: totalBefore, totalBytesAfter: totalBefore - removedBytes,
            wasOverQuota: totalBefore > quotaBytes)
    }

    /// Deletes one whole managed category (e.g. "clear all proxies").
    /// Returns the bytes freed, or 0 when the directory did not exist.
    @discardableResult
    public func purgeCategory(_ category: CacheCategory) -> Int64 {
        guard category.isManaged else { return 0 }
        let dir = directory(for: category)
        let bytes = sizeByCategory()[category] ?? 0
        guard FileManager.default.fileExists(atPath: dir.path) else { return 0 }
        do {
            try FileManager.default.removeItem(at: dir)
            return bytes
        } catch {
            return 0
        }
    }

    // MARK: External / network volume warning

    /// True when `url` sits on an external or network volume: anything
    /// mounted under /Volumes, or a volume that reports itself non-local.
    /// The cache default (~/Library/Caches) is local, so this is false
    /// for the normal setup.
    public static func isExternalOrNetworkVolume(_ url: URL) -> Bool {
        if url.path.hasPrefix("/Volumes/") { return true }
        if let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey]),
           let isLocal = values.volumeIsLocal, !isLocal {
            return true
        }
        return false
    }

    /// Human-readable warning for an external/network cache location, or
    /// nil for a fast local disk. Carried through from the S1 media
    /// library: cache/proxies on a slow or disconnectable volume must be
    /// called out, not silently used.
    public static func volumeWarning(for url: URL) -> String? {
        guard isExternalOrNetworkVolume(url) else { return nil }
        return "Cache is on an external or network volume (\(url.path)): " +
            "proxies, thumbnails and optimized media may be slow or unavailable " +
            "when the volume is disconnected. Prefer a fast local disk."
    }

    // MARK: Scan

    private func scanEntries() -> [CacheFileEntry] {
        var entries: [CacheFileEntry] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(
            at: cacheDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            let date = values.contentModificationDate ?? .distantPast
            entries.append(CacheFileEntry(
                url: fileURL, bytes: size, modificationDate: date,
                category: category(for: fileURL)))
        }
        return entries
    }

    private func category(for fileURL: URL) -> CacheCategory {
        // Compare path components after resolving symlinks on both sides.
        // `temporaryDirectory` (and any cache dir under it) sits under
        // /var, which is a symlink to /private/var: a plain string-prefix
        // strip of `cacheDirectory.path` never matches the enumerator's
        // resolved paths, so every file was misclassified as `.other`
        // (quota clean-up then deleted nothing, and the usage report
        // collapsed to a single segment).
        let base = cacheDirectory.resolvingSymlinksInPath().pathComponents
        let components = fileURL.resolvingSymlinksInPath().pathComponents
        guard components.count > base.count,
              Array(components.prefix(base.count)) == base else { return .other }
        let first = components[base.count]
        for category in CacheCategory.allCases where category.isManaged {
            if category.directoryName == first { return category }
        }
        return .other
    }
}
