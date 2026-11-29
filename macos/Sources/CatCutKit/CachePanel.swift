import Foundation
import SwiftUI

// MARK: - Cache quota / auto-clean panel (S9b, item 5)
//
// Visualization + triggers on top of the S8 `CacheManager` engine — no
// new accounting or deletion logic here. The view model reads
// `CacheUsageReport` (total vs quota, over-quota flag, per-category
// segments) and drives the engine's own `enforceQuota()` /
// `purgeCategory(_:)`; the app-level entry points are
// `MediaLibraryStore.cacheUsage()` / `enforceCacheQuota()` (used by the
// `init(library:)` path) and `CacheManager` directly (used by tests and
// by the `init(manager:)` path).
//
// Auto-clean honesty: the toggle does NOT install a background daemon.
// When it is on, `refresh()` runs `enforceQuota()` immediately if the
// freshly read report is over quota, then re-reads the report. The
// panel says exactly that in the UI.

@MainActor
public final class CachePanelViewModel: ObservableObject {
    /// UserDefaults key for the auto-clean toggle (shared by every
    /// `CachePanelViewModel`, so the setting survives restarts).
    public static let autoCleanDefaultsKey = "catcut.cache.autoCleanEnabled"

    private let usageImpl: () -> CacheUsageReport
    private let enforceImpl: () -> CacheCleanupResult
    private let purgeImpl: (CacheCategory) -> Int64
    /// Warning when the cache lives on an external / network volume, or
    /// nil for a fast local disk. Supplied by the store/manager at init.
    public let volumeWarning: String?

    @Published public private(set) var report: CacheUsageReport?
    @Published public private(set) var lastCleanup: CacheCleanupResult?
    @Published public private(set) var lastPurgedCategory: CacheCategory?
    @Published public private(set) var lastPurgedBytes: Int64 = 0
    /// True only when the last `refresh()` actually ran enforcement
    /// because auto-clean was on and the cache was over quota.
    @Published public private(set) var autoCleanRanOnLastRefresh = false
    /// Persisted in UserDefaults; toggling it writes immediately.
    @Published public var autoCleanEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoCleanEnabled, forKey: Self.autoCleanDefaultsKey)
        }
    }

    /// Direct engine wiring (tests, standalone use).
    public init(manager: CacheManager) {
        self.usageImpl = { manager.usageReport() }
        self.enforceImpl = { manager.enforceQuota() }
        self.purgeImpl = { manager.purgeCategory($0) }
        self.volumeWarning = CacheManager.volumeWarning(for: manager.cacheDirectory)
        self.autoCleanEnabled = UserDefaults.standard.bool(forKey: Self.autoCleanDefaultsKey)
    }

    /// App wiring through the media library store (the app-level entry
    /// points `cacheUsage()` / `enforceCacheQuota()`).
    public init(library: MediaLibraryStore) {
        self.usageImpl = { library.cacheUsage() }
        self.enforceImpl = { library.enforceCacheQuota() }
        self.purgeImpl = { library.cacheManager.purgeCategory($0) }
        self.volumeWarning = library.cacheVolumeWarning()
        self.autoCleanEnabled = UserDefaults.standard.bool(forKey: Self.autoCleanDefaultsKey)
    }

    public var totalBytes: Int64 { report?.totalBytes ?? 0 }
    public var quotaBytes: Int64 { report?.quotaBytes ?? 0 }
    public var isOverQuota: Bool { report?.isOverQuota ?? false }

    /// Re-reads the usage report. When auto-clean is on and the report
    /// is over quota, enforces the quota right now (synchronously, on
    /// this refresh — no background daemon) and re-reads the report.
    public func refresh() {
        var current = usageImpl()
        autoCleanRanOnLastRefresh = false
        if autoCleanEnabled, current.isOverQuota {
            lastCleanup = enforceImpl()
            autoCleanRanOnLastRefresh = true
            current = usageImpl()
        }
        report = current
    }

    /// "Clean now": enforces the quota immediately (LRU, oldest managed
    /// files first; `.other` files are never deleted) and re-reads the
    /// report. The result is kept in `lastCleanup` for the UI.
    public func cleanNow() {
        lastCleanup = enforceImpl()
        autoCleanRanOnLastRefresh = false
        report = usageImpl()
    }

    /// Deletes one whole managed category. `.other` is never purged
    /// (the engine returns 0 for it), so this is a no-op for `.other`.
    public func purge(category: CacheCategory) {
        guard category.isManaged else { return }
        let freed = purgeImpl(category)
        lastPurgedCategory = category
        lastPurgedBytes = freed
        report = usageImpl()
    }

    public static func formattedBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - View

public struct CachePanelView: View {
    @StateObject private var viewModel: CachePanelViewModel

    public init(viewModel: CachePanelViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    public init(library: MediaLibraryStore) {
        _viewModel = StateObject(wrappedValue: CachePanelViewModel(library: library))
    }

    public init(manager: CacheManager) {
        _viewModel = StateObject(wrappedValue: CachePanelViewModel(manager: manager))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Cache").font(.headline)
                Spacer()
                Button("Refresh") { viewModel.refresh() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            if let warning = viewModel.volumeWarning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }

            if let report = viewModel.report {
                HStack {
                    Text("\(CachePanelViewModel.formattedBytes(report.totalBytes)) of \(CachePanelViewModel.formattedBytes(report.quotaBytes)) quota")
                        .font(.subheadline)
                        .monospacedDigit()
                    Spacer()
                    if report.isOverQuota {
                        Text("Over quota").font(.caption).bold().foregroundStyle(.red)
                    } else {
                        Text("Under quota").font(.caption).foregroundStyle(.secondary)
                    }
                }
                quotaBar(report: report)

                ForEach(report.segments, id: \.category) { segment in
                    segmentRow(segment: segment)
                }
                if (report.perCategory[.other] ?? 0) > 0 {
                    Text("“Other” files are counted but never deleted by auto-clean.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button("Clean now") { viewModel.cleanNow() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!report.isOverQuota && report.totalBytes == 0)
                        .help("Delete oldest cached files (proxies, thumbnails, waveforms, transcoded, optimized media) until the cache is back under quota. Files outside those categories are never deleted.")
                    if let cleanup = viewModel.lastCleanup {
                        Text("Removed \(cleanup.removedFileCount) file(s) (\(CachePanelViewModel.formattedBytes(cleanup.removedBytes))) — \(CachePanelViewModel.formattedBytes(cleanup.totalBytesBefore)) → \(CachePanelViewModel.formattedBytes(cleanup.totalBytesAfter))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                Toggle("Auto-clean on refresh", isOn: $viewModel.autoCleanEnabled)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                Text("When on, refreshing this panel runs Clean now automatically if the cache is over quota. It runs only when you refresh this panel — there is no background daemon watching the cache.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let purged = viewModel.lastPurgedCategory {
                    Text("Purged \(purged.displayName): freed \(CachePanelViewModel.formattedBytes(viewModel.lastPurgedBytes)).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No usage data yet — tap Refresh.")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { viewModel.refresh() }
    }

    private func quotaBar(report: CacheUsageReport) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.gray.opacity(0.25))
                Rectangle()
                    .fill(report.isOverQuota ? Color.red : Color.accentColor)
                    .frame(width: geometry.size.width * quotaFraction(report: report))
            }
        }
        .frame(height: 8)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func quotaFraction(report: CacheUsageReport) -> Double {
        guard report.quotaBytes > 0 else { return report.totalBytes > 0 ? 1 : 0 }
        return min(1, Double(report.totalBytes) / Double(report.quotaBytes))
    }

    private func segmentRow(segment: CacheUsageSegment) -> some View {
        HStack(spacing: 8) {
            Text(segment.category.displayName)
                .font(.caption)
                .frame(width: 110, alignment: .leading)
            GeometryReader { geometry in
                Rectangle()
                    .fill(Color.accentColor.opacity(0.7))
                    .frame(width: geometry.size.width * min(1, max(0, segment.fractionOfTotal)))
            }
            .frame(height: 8)
            Text(CachePanelViewModel.formattedBytes(segment.bytes))
                .font(.caption)
                .monospacedDigit()
            Text(String(format: "%.0f%%", segment.fractionOfTotal * 100))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 36, alignment: .trailing)
            if segment.category.isManaged {
                Button("Purge") { viewModel.purge(category: segment.category) }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Delete all \(segment.category.displayName) files from the cache.")
            }
        }
    }
}
