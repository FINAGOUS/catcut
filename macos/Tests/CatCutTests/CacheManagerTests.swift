import XCTest
@testable import CatCutKit

// MARK: - Cache manager tests (S8, plan §1.1-6)
//
// All disk tests run in temp directories; the real caches directory is
// never touched. File sizes and modification dates are exact, so every
// accounting assertion is quantitative.

final class CacheManagerTests: XCTestCase {
    private var dir: URL!
    private var manager: CacheManager!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutS8CacheTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        manager = CacheManager(cacheDirectory: dir)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    @discardableResult
    private func writeFile(category: CacheCategory, name: String, bytes: Int, mtime: Date? = nil) -> URL {
        let targetDir = category == .other ? dir! : dir.appendingPathComponent(category.directoryName)
        try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let url = targetDir.appendingPathComponent(name)
        try? Data(repeating: 0x42, count: bytes).write(to: url)
        if let mtime {
            try? FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }
        return url
    }

    // MARK: Default quota

    func testDefaultQuotaIsTenGiB() {
        XCTAssertEqual(CacheManager.defaultQuotaBytes, 10 * 1024 * 1024 * 1024)
        XCTAssertEqual(manager.quotaBytes, 10 * 1024 * 1024 * 1024)
        let custom = CacheManager(cacheDirectory: dir, quotaBytes: 1_000)
        XCTAssertEqual(custom.quotaBytes, 1_000)
    }

    // MARK: Accounting

    func testSizeByCategoryExactBytes() {
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 100)
        _ = writeFile(category: .proxies, name: "b.mp4", bytes: 200)
        _ = writeFile(category: .thumbnails, name: "a.jpg", bytes: 50)
        _ = writeFile(category: .waveforms, name: "a.json", bytes: 25)
        _ = writeFile(category: .transcoded, name: "a.mp4", bytes: 400)
        _ = writeFile(category: .optimized, name: "a.mov", bytes: 1000)
        _ = writeFile(category: .other, name: "stray.txt", bytes: 7)
        let sizes = manager.sizeByCategory()
        XCTAssertEqual(sizes[.proxies], 300)
        XCTAssertEqual(sizes[.thumbnails], 50)
        XCTAssertEqual(sizes[.waveforms], 25)
        XCTAssertEqual(sizes[.transcoded], 400)
        XCTAssertEqual(sizes[.optimized], 1000)
        XCTAssertEqual(sizes[.other], 7)
        XCTAssertEqual(manager.totalBytes(), 1782)
    }

    func testEmptyCacheReportsZero() {
        let sizes = manager.sizeByCategory()
        XCTAssertTrue(sizes.values.allSatisfy { $0 == 0 }, "empty cache must report 0 in every category")
        XCTAssertEqual(manager.totalBytes(), 0)
        let report = manager.usageReport()
        XCTAssertEqual(report.totalBytes, 0)
        XCTAssertFalse(report.isOverQuota)
        XCTAssertTrue(report.segments.isEmpty)
    }

    func testUsageReportSegmentsAndFractions() {
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 750)
        _ = writeFile(category: .thumbnails, name: "a.jpg", bytes: 250)
        let report = manager.usageReport()
        XCTAssertEqual(report.totalBytes, 1000)
        XCTAssertEqual(report.perCategory[.proxies], 750)
        XCTAssertEqual(report.perCategory[.thumbnails], 250)
        XCTAssertEqual(report.segments.count, 2)
        XCTAssertEqual(report.segments[0].category, .proxies, "segments are largest-first")
        XCTAssertEqual(report.segments[0].fractionOfTotal, 0.75, accuracy: 0.001)
        XCTAssertEqual(report.segments[1].fractionOfTotal, 0.25, accuracy: 0.001)
        let fractionSum = report.segments.reduce(0) { $0 + $1.fractionOfTotal }
        XCTAssertEqual(fractionSum, 1.0, accuracy: 0.001, "fractions must sum to 1")
        XCTAssertEqual(
            report.segments[0].fractionOfQuota,
            750.0 / Double(CacheManager.defaultQuotaBytes), accuracy: 1e-12)
    }

    func testUsageReportOverQuotaFlag() {
        manager.quotaBytes = 500
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 600)
        let report = manager.usageReport()
        XCTAssertTrue(report.isOverQuota)
        XCTAssertEqual(report.totalBytes, 600)
        XCTAssertEqual(report.quotaBytes, 500)
    }

    // MARK: LRU auto-clean

    func testEnforceQuotaIsNoopWhenUnderQuota() {
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 100)
        manager.quotaBytes = 10_000
        let result = manager.enforceQuota()
        XCTAssertEqual(result.removedFileCount, 0)
        XCTAssertEqual(result.removedBytes, 0)
        XCTAssertEqual(result.totalBytesBefore, 100)
        XCTAssertEqual(result.totalBytesAfter, 100)
        XCTAssertFalse(result.wasOverQuota)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("proxies/a.mp4").path))
    }

    func testEnforceQuotaRemovesOldestFirstUntilUnderQuota() {
        let old = Date(timeIntervalSinceNow: -10_000)
        let mid = Date(timeIntervalSinceNow: -5_000)
        let recent = Date(timeIntervalSinceNow: -100)
        let oldURL = writeFile(category: .proxies, name: "old.mp4", bytes: 400, mtime: old)
        let midURL = writeFile(category: .thumbnails, name: "mid.jpg", bytes: 400, mtime: mid)
        let newURL = writeFile(category: .optimized, name: "new.mov", bytes: 400, mtime: recent)
        _ = writeFile(category: .other, name: "stray.txt", bytes: 400, mtime: old)
        // Total 1600, quota 800: must delete 800 bytes of managed files.
        manager.quotaBytes = 800
        let result = manager.enforceQuota()
        XCTAssertTrue(result.wasOverQuota)
        XCTAssertEqual(result.totalBytesBefore, 1600)
        XCTAssertEqual(result.removedBytes, 800, "exactly the two oldest managed files (400 + 400)")
        XCTAssertEqual(result.removedFileCount, 2)
        XCTAssertEqual(result.totalBytesAfter, 800)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path), "oldest file must be removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: midURL.path), "second-oldest file must be removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newURL.path), "newest file must survive")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: dir.appendingPathComponent("stray.txt").path),
            ".other files are never auto-deleted, even when old")
        XCTAssertEqual(manager.totalBytes(), 800)
    }

    func testEnforceQuotaDeletesEverythingManagedWhenQuotaIsZero() {
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 100)
        _ = writeFile(category: .waveforms, name: "a.json", bytes: 50)
        manager.quotaBytes = 0
        let result = manager.enforceQuota()
        XCTAssertEqual(result.removedFileCount, 2)
        XCTAssertEqual(result.removedBytes, 150)
        XCTAssertEqual(result.totalBytesAfter, 0)
    }

    func testRemoveFilesOlderThanKeepsRecent() {
        let oldURL = writeFile(category: .proxies, name: "old.mp4", bytes: 100,
                               mtime: Date(timeIntervalSinceNow: -7200))
        let newURL = writeFile(category: .proxies, name: "new.mp4", bytes: 200,
                               mtime: Date(timeIntervalSinceNow: -60))
        let result = manager.removeFilesOlderThan(3600)
        XCTAssertEqual(result.removedFileCount, 1)
        XCTAssertEqual(result.removedBytes, 100)
        XCTAssertEqual(result.totalBytesAfter, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newURL.path))
    }

    func testPurgeCategoryFreesExactBytes() {
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 300)
        _ = writeFile(category: .proxies, name: "b.mp4", bytes: 200)
        _ = writeFile(category: .thumbnails, name: "a.jpg", bytes: 50)
        let freed = manager.purgeCategory(.proxies)
        XCTAssertEqual(freed, 500)
        XCTAssertEqual(manager.sizeByCategory()[.proxies], 0)
        XCTAssertEqual(manager.sizeByCategory()[.thumbnails], 50, "other categories are untouched")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("proxies").path))
        XCTAssertEqual(manager.purgeCategory(.proxies), 0, "purging a missing category frees 0")
        XCTAssertEqual(manager.purgeCategory(.other), 0, ".other is never purged")
    }

    // MARK: External / network volume warning

    func testLocalTempCacheHasNoWarning() {
        XCTAssertFalse(CacheManager.isExternalOrNetworkVolume(dir))
        XCTAssertNil(CacheManager.volumeWarning(for: dir))
    }

    func testVolumesPathWarnsWithoutTouchingDisk() {
        let external = URL(fileURLWithPath: "/Volumes/ExternalDrive/CatCutCache")
        XCTAssertTrue(CacheManager.isExternalOrNetworkVolume(external))
        let warning = CacheManager.volumeWarning(for: external)
        XCTAssertNotNil(warning)
        XCTAssertTrue(warning?.contains("/Volumes/ExternalDrive/CatCutCache") ?? false)
        XCTAssertTrue(warning?.contains("local disk") ?? false)
    }

    // MARK: Store wiring

    func testStoreCacheManagerUsesStoreCacheDirectory() async {
        let store = await MediaLibraryStore(cacheDirectory: dir)
        let cacheManager = await store.cacheManager
        XCTAssertEqual(cacheManager.cacheDirectory, dir)
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 1234)
        let report = await store.cacheUsage()
        XCTAssertEqual(report.totalBytes, 1234)
        XCTAssertEqual(report.perCategory[.proxies], 1234)
        let volumeWarning = await store.cacheVolumeWarning()
        XCTAssertNil(volumeWarning, "temp-dir cache is local: no warning")
        // Quota enforcement through the store removes the over-quota file.
        let storeManager = await store.cacheManager
        storeManager.quotaBytes = 100
        let result = await store.enforceCacheQuota()
        XCTAssertEqual(result.removedBytes, 1234)
        XCTAssertEqual(result.totalBytesAfter, 0)
    }
}
