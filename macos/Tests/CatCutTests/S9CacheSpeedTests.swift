import XCTest

@testable import CatCutKit

// MARK: - S9b: cache panel + beat-speed trigger view models
//
// Quantitative assertions throughout: exact byte accounting from a
// temp cache dir with known files, exact removed-byte counts from
// `enforceQuota()` / `purgeCategory(_:)`, auto-clean behaviour on
// refresh (runs only when on + over quota), UserDefaults persistence
// of the toggle, exact `rate(forBeatIndex:)` alternation, and exact
// duration math through the S8 engine path
// (`TimelineDocument.applyBeatVariableSpeed`). No "did not throw" tests.
// The real caches directory is never touched.

final class S9CacheSpeedTests: XCTestCase {
    private var dir: URL!
    private var manager: CacheManager!

    // Reference grid used everywhere: 120 BPM, beats every 0.5 s from 0,
    // default pattern [1.5x, 0.75x]. One beat pair (1.0 s timeline)
    // consumes (1.5 + 0.75) * 0.5 = 1.125 source seconds.
    private let grid = BeatGrid(bpm: 120, beatTimes: [0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0], confidence: 1)
    private let pattern = BeatSpeedPattern(fast: 1.5, slow: 0.75)

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutS9bCacheSpeedTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        manager = CacheManager(cacheDirectory: dir)
        UserDefaults.standard.removeObject(forKey: CachePanelViewModel.autoCleanDefaultsKey)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removeObject(forKey: CachePanelViewModel.autoCleanDefaultsKey)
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

    private func beatClip(sourceDuration: Double = 2.25, start: Double = 0) -> S2Clip {
        var clip = S2Clip()
        clip.name = "Beat"
        clip.startSeconds = start
        clip.durationSeconds = sourceDuration
        clip.inSeconds = 0
        clip.outSeconds = sourceDuration
        return clip
    }

    // MARK: Cache view model — usage report state

    @MainActor
    func testCacheViewModelReportsTotalsAndFractions() {
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 750)
        _ = writeFile(category: .thumbnails, name: "a.jpg", bytes: 250)
        manager.quotaBytes = 10_000
        let viewModel = CachePanelViewModel(manager: manager)
        viewModel.refresh()
        guard let report = viewModel.report else {
            XCTFail("refresh must populate the report"); return
        }
        XCTAssertEqual(report.totalBytes, 1000)
        XCTAssertEqual(report.quotaBytes, 10_000)
        XCTAssertFalse(report.isOverQuota)
        XCTAssertFalse(viewModel.isOverQuota)
        XCTAssertEqual(viewModel.totalBytes, 1000)
        XCTAssertEqual(report.perCategory[.proxies], 750)
        XCTAssertEqual(report.perCategory[.thumbnails], 250)
        XCTAssertEqual(report.segments.count, 2)
        XCTAssertEqual(report.segments[0].category, .proxies, "segments are largest-first")
        XCTAssertEqual(report.segments[0].fractionOfTotal, 0.75, accuracy: 0.001)
        XCTAssertEqual(report.segments[1].fractionOfTotal, 0.25, accuracy: 0.001)
        XCTAssertEqual(report.segments[0].fractionOfQuota, 0.075, accuracy: 0.001)
        XCTAssertEqual(report.segments[1].fractionOfQuota, 0.025, accuracy: 0.001)
    }

    @MainActor
    func testCacheViewModelFlagsOverQuota() {
        manager.quotaBytes = 500
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 600)
        let viewModel = CachePanelViewModel(manager: manager)
        viewModel.refresh()
        XCTAssertTrue(viewModel.report?.isOverQuota ?? false)
        XCTAssertTrue(viewModel.isOverQuota)
        XCTAssertEqual(viewModel.totalBytes, 600)
        XCTAssertEqual(viewModel.quotaBytes, 500)
    }

    // MARK: Clean now + per-category purge

    @MainActor
    func testCleanNowEnforcesQuotaAndReportsRemovedBytes() {
        let old = Date(timeIntervalSinceNow: -10_000)
        let mid = Date(timeIntervalSinceNow: -5_000)
        let recent = Date(timeIntervalSinceNow: -100)
        _ = writeFile(category: .proxies, name: "old.mp4", bytes: 400, mtime: old)
        _ = writeFile(category: .thumbnails, name: "mid.jpg", bytes: 400, mtime: mid)
        _ = writeFile(category: .optimized, name: "new.mov", bytes: 400, mtime: recent)
        _ = writeFile(category: .other, name: "stray.txt", bytes: 400, mtime: old)
        // Total 1600, quota 800: must delete 800 bytes of managed files.
        manager.quotaBytes = 800
        let viewModel = CachePanelViewModel(manager: manager)
        viewModel.cleanNow()
        guard let cleanup = viewModel.lastCleanup else {
            XCTFail("cleanNow must record a cleanup result"); return
        }
        XCTAssertTrue(cleanup.wasOverQuota)
        XCTAssertEqual(cleanup.totalBytesBefore, 1600)
        XCTAssertEqual(cleanup.removedBytes, 800, "exactly the two oldest managed files (400 + 400)")
        XCTAssertEqual(cleanup.removedFileCount, 2)
        XCTAssertEqual(cleanup.totalBytesAfter, 800)
        XCTAssertEqual(viewModel.report?.totalBytes, 800, "the refreshed report must show the post-clean total")
        XCTAssertEqual(manager.totalBytes(), 800)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("stray.txt").path),
            ".other files are never auto-deleted, even when old")
    }

    @MainActor
    func testPerCategoryPurgeRemovesOnlyThatCategory() {
        _ = writeFile(category: .proxies, name: "a.mp4", bytes: 300)
        _ = writeFile(category: .proxies, name: "b.mp4", bytes: 200)
        _ = writeFile(category: .thumbnails, name: "a.jpg", bytes: 50)
        let viewModel = CachePanelViewModel(manager: manager)
        viewModel.refresh()
        viewModel.purge(category: .proxies)
        XCTAssertEqual(viewModel.lastPurgedCategory, .proxies)
        XCTAssertEqual(viewModel.lastPurgedBytes, 500)
        XCTAssertEqual(viewModel.report?.perCategory[.proxies], 0)
        XCTAssertEqual(viewModel.report?.perCategory[.thumbnails], 50, "other categories are untouched")
        XCTAssertEqual(viewModel.report?.totalBytes, 50)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("proxies").path))
        // Purging .other is a no-op: nothing is recorded, nothing removed.
        viewModel.purge(category: .other)
        XCTAssertEqual(viewModel.lastPurgedCategory, .proxies, "purging .other must not overwrite the last purge record")
        XCTAssertEqual(viewModel.report?.totalBytes, 50)
    }

    // MARK: Auto-clean toggle

    @MainActor
    func testAutoCleanTriggersEnforcementOnRefreshWhenOverQuota() {
        let old = Date(timeIntervalSinceNow: -10_000)
        let mid = Date(timeIntervalSinceNow: -5_000)
        let recent = Date(timeIntervalSinceNow: -100)
        _ = writeFile(category: .proxies, name: "old.mp4", bytes: 400, mtime: old)
        _ = writeFile(category: .thumbnails, name: "mid.jpg", bytes: 400, mtime: mid)
        _ = writeFile(category: .optimized, name: "new.mov", bytes: 400, mtime: recent)
        _ = writeFile(category: .other, name: "stray.txt", bytes: 400, mtime: old)
        manager.quotaBytes = 800
        let viewModel = CachePanelViewModel(manager: manager)
        viewModel.autoCleanEnabled = true
        viewModel.refresh()
        XCTAssertTrue(viewModel.autoCleanRanOnLastRefresh)
        XCTAssertEqual(viewModel.lastCleanup?.removedBytes, 800)
        XCTAssertEqual(viewModel.lastCleanup?.removedFileCount, 2)
        XCTAssertEqual(viewModel.report?.totalBytes, 800)
        XCTAssertFalse(viewModel.report?.isOverQuota ?? true)
    }

    @MainActor
    func testAutoCleanDoesNothingWhenOffOrUnderQuota() {
        let old = Date(timeIntervalSinceNow: -10_000)
        _ = writeFile(category: .proxies, name: "old.mp4", bytes: 400, mtime: old)
        _ = writeFile(category: .thumbnails, name: "mid.jpg", bytes: 400, mtime: Date(timeIntervalSinceNow: -100))
        _ = writeFile(category: .other, name: "stray.txt", bytes: 400, mtime: old)
        manager.quotaBytes = 800
        // Off + over quota: refresh must leave everything in place.
        let offViewModel = CachePanelViewModel(manager: manager)
        offViewModel.autoCleanEnabled = false
        offViewModel.refresh()
        XCTAssertFalse(offViewModel.autoCleanRanOnLastRefresh)
        XCTAssertNil(offViewModel.lastCleanup)
        XCTAssertEqual(offViewModel.report?.totalBytes, 1200)
        // On + under quota: refresh must also remove nothing.
        manager.quotaBytes = 10_000
        let onViewModel = CachePanelViewModel(manager: manager)
        onViewModel.autoCleanEnabled = true
        onViewModel.refresh()
        XCTAssertFalse(onViewModel.autoCleanRanOnLastRefresh)
        XCTAssertNil(onViewModel.lastCleanup)
        XCTAssertEqual(onViewModel.report?.totalBytes, 1200)
    }

    @MainActor
    func testAutoCleanTogglePersistsAcrossViewModels() {
        let first = CachePanelViewModel(manager: manager)
        XCTAssertFalse(first.autoCleanEnabled, "toggle defaults to off")
        first.autoCleanEnabled = true
        XCTAssertTrue(UserDefaults.standard.bool(forKey: CachePanelViewModel.autoCleanDefaultsKey))
        let second = CachePanelViewModel(manager: manager)
        XCTAssertTrue(second.autoCleanEnabled, "a new view model must read the persisted toggle")
        second.autoCleanEnabled = false
        let third = CachePanelViewModel(manager: manager)
        XCTAssertFalse(third.autoCleanEnabled)
    }

    // MARK: Beat pattern alternation

    @MainActor
    func testBeatPatternRateAlternatesPerBeat() {
        XCTAssertEqual(pattern.rate(forBeatIndex: 0), 1.5, accuracy: 1e-9)
        XCTAssertEqual(pattern.rate(forBeatIndex: 1), 0.75, accuracy: 1e-9)
        XCTAssertEqual(pattern.rate(forBeatIndex: 2), 1.5, accuracy: 1e-9)
        XCTAssertEqual(pattern.rate(forBeatIndex: 3), 0.75, accuracy: 1e-9)
        XCTAssertEqual(pattern.rate(forBeatIndex: -1), 0.75, accuracy: 1e-9, "negative indices wrap to the end of the cycle")
        XCTAssertEqual(pattern.rate(forBeatIndex: -2), 1.5, accuracy: 1e-9)
        let three = BeatSpeedPattern(rates: [1.5, 1.0, 0.75])
        XCTAssertEqual(three.rate(forBeatIndex: 0), 1.5, accuracy: 1e-9)
        XCTAssertEqual(three.rate(forBeatIndex: 1), 1.0, accuracy: 1e-9)
        XCTAssertEqual(three.rate(forBeatIndex: 2), 0.75, accuracy: 1e-9)
        XCTAssertEqual(three.rate(forBeatIndex: 3), 1.5, accuracy: 1e-9, "3-step cycle wraps after beat 2")
        XCTAssertEqual(three.rate(forBeatIndex: -1), 0.75, accuracy: 1e-9)
    }

    // MARK: Beat view model — apply through the engine path

    @MainActor
    func testBeatViewModelApplyChangesClipDurationAndRipples() throws {
        var document = TimelineDocument()
        try document.appendMain(beatClip(sourceDuration: 2.25))
        var second = S2Clip()
        second.name = "B"
        second.durationSeconds = 1.0
        second.inSeconds = 0
        second.outSeconds = 1.0
        try document.appendMain(second)
        XCTAssertEqual(document.durationSeconds, 3.25, accuracy: 1e-9)
        let clipId = document.mainStoryline[0].id
        var handedBack: TimelineDocument?
        let viewModel = BeatSpeedViewModel(
            document: document, selectedClipID: clipId, grid: grid,
            onDocumentChanged: { handedBack = $0 })
        XCTAssertEqual(viewModel.beatCount, 9)
        XCTAssertTrue(viewModel.canApply)
        XCTAssertEqual(viewModel.previewRates(), [1.5, 0.75, 1.5, 0.75])
        viewModel.apply()
        XCTAssertNil(viewModel.lastError)
        XCTAssertEqual(try XCTUnwrap(viewModel.lastAppliedOldDuration), 2.25, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(viewModel.lastAppliedNewDuration), 2.0, accuracy: 1e-9, "2.25 source seconds at alternating 1.5x/0.75x over 0.5 s beats takes 2.0 s")
        XCTAssertEqual(try XCTUnwrap(viewModel.durationDelta), -0.25, accuracy: 1e-9)
        XCTAssertEqual(viewModel.lastAppliedClipName, "Beat")
        XCTAssertEqual(viewModel.document.mainStoryline[0].durationSeconds, 2.0, accuracy: 1e-9)
        XCTAssertEqual(viewModel.document.mainStoryline[0].inSeconds, 0, accuracy: 1e-9, "source window is unchanged")
        XCTAssertEqual(viewModel.document.mainStoryline[0].outSeconds, 2.25, accuracy: 1e-9, "source window is unchanged")
        XCTAssertEqual(viewModel.document.mainStoryline[0].speed.rate(at: 0.25), 1.5, accuracy: 1e-9)
        XCTAssertEqual(viewModel.document.mainStoryline[0].speed.rate(at: 0.75), 0.75, accuracy: 1e-9)
        XCTAssertEqual(viewModel.document.mainStoryline[1].startSeconds, 2.0, accuracy: 1e-9, "the later clip ripples left by the 0.25 s saved")
        XCTAssertEqual(viewModel.document.durationSeconds, 3.0, accuracy: 1e-9)
        XCTAssertNotNil(handedBack, "the updated document must be handed back to the mounting panel")
        XCTAssertEqual(try XCTUnwrap(handedBack?.mainStoryline[0].durationSeconds), 2.0, accuracy: 1e-9)
    }

    @MainActor
    func testBeatViewModelThreeStepPatternDuration() throws {
        var document = TimelineDocument()
        try document.appendMain(beatClip(sourceDuration: 1.625))
        let viewModel = BeatSpeedViewModel(
            document: document,
            selectedClipID: document.mainStoryline[0].id,
            grid: grid)
        viewModel.preset = .threeStep
        XCTAssertEqual(viewModel.pattern.rates, [1.5, 1.0, 0.75])
        XCTAssertEqual(viewModel.previewRates(count: 3), [1.5, 1.0, 0.75])
        viewModel.apply()
        XCTAssertNil(viewModel.lastError)
        XCTAssertEqual(try XCTUnwrap(viewModel.lastAppliedNewDuration), 1.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(viewModel.durationDelta), -0.125, accuracy: 1e-9)
    }

    @MainActor
    func testBeatViewModelApplyReportsErrorsWithoutChangingDuration() throws {
        var document = TimelineDocument()
        try document.appendMain(beatClip(sourceDuration: 2.25))
        let clipId = document.mainStoryline[0].id

        // No grid: Apply must refuse and leave the clip untouched.
        let noGrid = BeatSpeedViewModel(document: document, selectedClipID: clipId, grid: nil)
        XCTAssertFalse(noGrid.canApply)
        noGrid.apply()
        XCTAssertNotNil(noGrid.lastError)
        XCTAssertNil(noGrid.lastAppliedNewDuration)
        XCTAssertEqual(noGrid.document.mainStoryline[0].durationSeconds, 2.25, accuracy: 1e-9)

        // No selection: same refusal.
        let noSelection = BeatSpeedViewModel(document: document, selectedClipID: nil, grid: grid)
        XCTAssertFalse(noSelection.canApply)
        noSelection.apply()
        XCTAssertNotNil(noSelection.lastError)
        XCTAssertEqual(noSelection.document.mainStoryline[0].durationSeconds, 2.25, accuracy: 1e-9)

        // Clip with no beat inside it: the engine refuses (no silent
        // constant speed), and the view model surfaces the message.
        var farDocument = TimelineDocument()
        try farDocument.appendMain(beatClip(sourceDuration: 2.25, start: 5.0))
        // appendMain ripples, so it resets startSeconds to the end of
        // the storyline (0 here); move the clip to 5.0 s by hand so
        // its window (5.0...7.25) holds no beat from the 0...4 s grid.
        farDocument.mainStoryline[0].startSeconds = 5.0
        let noBeats = BeatSpeedViewModel(
            document: farDocument,
            selectedClipID: farDocument.mainStoryline[0].id,
            grid: grid)
        noBeats.apply()
        XCTAssertNotNil(noBeats.lastError)
        XCTAssertTrue(noBeats.lastError?.contains("no beat") ?? false)
        XCTAssertNil(noBeats.lastAppliedNewDuration)
        XCTAssertEqual(noBeats.document.mainStoryline[0].durationSeconds, 2.25, accuracy: 1e-9)
    }
}
