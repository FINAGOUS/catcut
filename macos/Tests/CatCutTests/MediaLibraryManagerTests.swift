import XCTest
@testable import CatCutKit

// MARK: - Media-library management tests (S8, plan §1.0-7)
//
// Pure model tests plus disk tests in temp directories only. No media
// decoding is needed here except for the relink durations, which are
// plain values on the items.

final class MediaLibraryManagerTests: XCTestCase {
    private var dir: URL!
    private var manager: MediaLibraryManager!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutS8LibraryTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        manager = MediaLibraryManager()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func makeItem(
        name: String, duration: Double? = 2.0, kind: MediaKind = .video, path: String? = nil
    ) -> MediaItem {
        var item = MediaItem()
        item.name = name
        item.path = path ?? dir.appendingPathComponent(name + ".mp4").path
        item.kind = kind
        item.durationSeconds = duration
        item.frameRate = 30
        return item
    }

    private func writeFile(named name: String, bytes: Int) -> URL {
        let url = dir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(repeating: 0x41, count: bytes).write(to: url)
        return url
    }

    // MARK: Bins

    func testCreateBinAndAssignItems() throws {
        let bin = try manager.createBin(name: "Interviews")
        XCTAssertEqual(manager.bins.count, 1)
        var items = [makeItem(name: "a"), makeItem(name: "b")]
        items[0].binID = bin.id
        XCTAssertEqual(manager.items(inBin: bin.id, from: items).count, 1)
        XCTAssertEqual(manager.items(inBin: bin.id, from: items).first?.name, "a")
        XCTAssertEqual(manager.items(inBin: nil, from: items).count, 1)
        XCTAssertEqual(manager.items(inBin: nil, from: items).first?.name, "b")
    }

    func testNestedBinPath() throws {
        let parent = try manager.createBin(name: "Project")
        let child = try manager.createBin(name: "Day 1", parentID: parent.id)
        let grandchild = try manager.createBin(name: "Selects", parentID: child.id)
        XCTAssertEqual(manager.binPath(for: grandchild.id), "Project / Day 1 / Selects")
        XCTAssertEqual(manager.binPath(for: parent.id), "Project")
        XCTAssertNil(manager.binPath(for: UUID()))
    }

    func testCreateBinWithMissingParentThrows() {
        XCTAssertThrowsError(try manager.createBin(name: "Orphan", parentID: UUID())) { error in
            guard case MediaLibraryError.binNotFound = error else {
                XCTFail("Expected binNotFound, got \(error)")
                return
            }
        }
        XCTAssertEqual(manager.bins.count, 0)
    }

    func testRenameBin() throws {
        let bin = try manager.createBin(name: "Old")
        try manager.renameBin(id: bin.id, to: "New")
        XCTAssertEqual(manager.bins.first?.name, "New")
        XCTAssertThrowsError(try manager.renameBin(id: UUID(), to: "X"))
    }

    func testDeleteBinReparentsChildrenAndUnassignsItems() throws {
        let parent = try manager.createBin(name: "Parent")
        let child = try manager.createBin(name: "Child", parentID: parent.id)
        let grandchild = try manager.createBin(name: "Grandchild", parentID: child.id)
        var items = [makeItem(name: "a"), makeItem(name: "b")]
        items[0].binID = child.id
        items[1].binID = parent.id
        let unassigned = try manager.deleteBin(id: child.id, items: &items)
        XCTAssertEqual(unassigned.count, 1)
        XCTAssertEqual(unassigned.first?.name, "a")
        XCTAssertNil(items[0].binID)
        XCTAssertEqual(items[1].binID, parent.id, "items in other bins are untouched")
        XCTAssertEqual(
            manager.bins.first(where: { $0.id == grandchild.id })?.parentID, parent.id,
            "grandchild is reparented to the deleted bin's parent")
        XCTAssertEqual(manager.bins.count, 2)
        // Deleting the parent unassigns its items too.
        let unassigned2 = try manager.deleteBin(id: parent.id, items: &items)
        XCTAssertEqual(unassigned2.count, 1)
        XCTAssertEqual(manager.bins.count, 1,
                       "the grandchild survives, reparented to top level")
        XCTAssertNil(manager.bins.first?.parentID)
    }

    // MARK: Keywords / ratings / favorites

    func testKeywordsNormalizedAndDeduplicated() {
        var item = makeItem(name: "a")
        XCTAssertTrue(manager.addKeyword("  Interview ", to: &item))
        XCTAssertEqual(item.keywords, ["interview"])
        XCTAssertFalse(manager.addKeyword("INTERVIEW", to: &item), "duplicate keyword must not be added twice")
        XCTAssertFalse(manager.addKeyword("   ", to: &item), "blank keyword must be rejected")
        XCTAssertEqual(item.keywords.count, 1)
        XCTAssertTrue(manager.addKeyword("B-Roll", to: &item))
        XCTAssertEqual(item.keywords, ["interview", "b-roll"])
        XCTAssertTrue(manager.removeKeyword("B-ROLL", from: &item))
        XCTAssertEqual(item.keywords, ["interview"])
        XCTAssertFalse(manager.removeKeyword("missing", from: &item))
    }

    func testRatingClampedToZeroThroughFive() {
        var item = makeItem(name: "a")
        manager.setRating(4, for: &item)
        XCTAssertEqual(item.rating, 4)
        manager.setRating(9, for: &item)
        XCTAssertEqual(item.rating, 5, "rating above 5 clamps to 5")
        manager.setRating(-3, for: &item)
        XCTAssertEqual(item.rating, 0, "rating below 0 clamps to 0")
    }

    func testFavoriteToggle() {
        var item = makeItem(name: "a")
        XCTAssertFalse(item.isFavorite)
        manager.toggleFavorite(for: &item)
        XCTAssertTrue(item.isFavorite)
        manager.toggleFavorite(for: &item)
        XCTAssertFalse(item.isFavorite)
    }

    // MARK: Smart selects

    func testSmartSelectKeywordRatingFavorite() {
        var a = makeItem(name: "a", duration: 10)
        _ = manager.addKeyword("interview", to: &a)
        manager.setRating(4, for: &a)
        var b = makeItem(name: "b", duration: 1)
        manager.toggleFavorite(for: &b)
        let items = [a, b]
        XCTAssertEqual(manager.items(matching: .keyword("interview"), from: items).count, 1)
        XCTAssertEqual(manager.items(matching: .ratingAtLeast(4), from: items).count, 1)
        XCTAssertEqual(manager.items(matching: .favorite, from: items).count, 1)
        XCTAssertEqual(manager.items(matching: .favorite, from: items).first?.name, "b")
        XCTAssertEqual(manager.items(matching: .durationLongerThan(5), from: items).count, 1)
        XCTAssertEqual(manager.items(matching: .durationShorterThan(5), from: items).count, 1)
        XCTAssertEqual(manager.items(matching: .nameContains("A"), from: items).count, 1)
        XCTAssertEqual(manager.items(matching: .kind(.audio), from: items).count, 0)
    }

    func testSmartSelectAndOrNotComposition() {
        var a = makeItem(name: "a", duration: 10)
        _ = manager.addKeyword("interview", to: &a)
        manager.setRating(5, for: &a)
        var b = makeItem(name: "b", duration: 10)
        _ = manager.addKeyword("interview", to: &b)
        manager.setRating(2, for: &b)
        let items = [a, b]
        let both = SmartSelectPredicate.and([.keyword("interview"), .ratingAtLeast(4)])
        XCTAssertEqual(manager.items(matching: both, from: items).count, 1)
        let either = SmartSelectPredicate.or([.ratingAtLeast(5), .nameContains("b")])
        XCTAssertEqual(manager.items(matching: either, from: items).count, 2)
        let notFav = SmartSelectPredicate.not(.favorite)
        XCTAssertEqual(manager.items(matching: notFav, from: items).count, 2)
        // Stored select stays live: adding a matching item later matches.
        let select = manager.createSmartSelect(name: "Top interviews", predicate: both)
        XCTAssertEqual(manager.smartSelects.count, 1)
        var c = makeItem(name: "c", duration: 3)
        _ = manager.addKeyword("interview", to: &c)
        manager.setRating(5, for: &c)
        XCTAssertEqual(manager.items(matching: select, from: items + [c]).count, 2)
        XCTAssertNoThrow(try manager.deleteSmartSelect(id: select.id))
        XCTAssertTrue(manager.smartSelects.isEmpty)
        XCTAssertThrowsError(try manager.deleteSmartSelect(id: select.id))
    }

    func testSmartSelectBinPredicate() throws {
        let bin = try manager.createBin(name: "Selects")
        var a = makeItem(name: "a")
        a.binID = bin.id
        let b = makeItem(name: "b")
        XCTAssertEqual(manager.items(matching: .bin(bin.id), from: [a, b]).count, 1)
    }

    // MARK: Metadata panel model

    func testMetadataPanelRoundTrip() {
        var item = makeItem(name: "a")
        item.scene = "3"
        item.take = "2"
        item.notes = "  keeper  "
        _ = manager.addKeyword("Interview", to: &item)
        let model = manager.metadata(for: item)
        XCTAssertEqual(model.scene, "3")
        XCTAssertEqual(model.take, "2")
        XCTAssertEqual(model.keywords, ["interview"])
        XCTAssertEqual(model.notes, "  keeper  ")
        // Write-back normalizes keywords and drops empty scene/take/notes.
        var edited = model
        edited.scene = ""
        edited.take = "4"
        edited.keywords = ["B-Roll", "b-roll", "  ", "Interview"]
        edited.notes = ""
        manager.applyMetadata(edited, to: &item)
        XCTAssertNil(item.scene)
        XCTAssertEqual(item.take, "4")
        XCTAssertEqual(item.keywords, ["b-roll", "interview"])
        XCTAssertNil(item.notes)
    }

    // MARK: ALE export

    func testALEExportExactTimecodes() {
        var a = makeItem(name: "clip_a", duration: 2.0)
        a.scene = "1"
        a.take = "3"
        _ = manager.addKeyword("interview", to: &a)
        a.notes = "keeper"
        var b = makeItem(name: "clip_b", duration: 0.5, kind: .audio)
        b.frameRate = 25
        let text = manager.aleText(for: [a, b])
        XCTAssertTrue(text.hasPrefix("Heading\n"), "ALE must start with the Heading section")
        XCTAssertTrue(text.contains("Column\n"), "ALE must have a Column section")
        XCTAssertTrue(text.contains("Data\n"), "ALE must have a Data section")
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let dataIndex = lines.firstIndex(of: "Data")!
        let rows = lines[(dataIndex + 1)...].filter { !$0.isEmpty }
        XCTAssertEqual(rows.count, 2, "one Data row per item")
        let rowA = rows[0].split(separator: "\t").map(String.init)
        XCTAssertEqual(rowA[0], "clip_a")
        XCTAssertEqual(rowA[1], "01:00:00:00", "ALE start defaults to 01:00:00:00")
        XCTAssertEqual(rowA[2], "01:00:02:00", "2.0s at 30fps ends at 01:00:02:00")
        XCTAssertEqual(rowA[3], "00:00:02:00")
        XCTAssertEqual(rowA[4], "V1A1")
        XCTAssertEqual(rowA[6], "1")
        XCTAssertEqual(rowA[7], "3")
        XCTAssertEqual(rowA[8], "30")
        XCTAssertEqual(rowA[9], "interview")
        XCTAssertEqual(rowA[10], "keeper")
        let rowB = rows[1].split(separator: "\t").map(String.init)
        XCTAssertEqual(rowB[4], "A1", "audio-only item gets the A1 track label")
        XCTAssertEqual(rowB[2], "01:00:00:13", "0.5s at 25fps is 12.5 frames, rounded away from zero to 13")
        XCTAssertEqual(rowB[3], "00:00:00:13")
    }

    func testTimecodeMath() {
        XCTAssertEqual(MediaLibraryManager.timecode(seconds: 0, fps: 30), "00:00:00:00")
        XCTAssertEqual(MediaLibraryManager.timecode(seconds: 3661.5, fps: 30), "01:01:01:15")
        XCTAssertEqual(MediaLibraryManager.timecode(seconds: 1.0, fps: 24), "00:00:01:00")
        XCTAssertEqual(MediaLibraryManager.timecode(seconds: 1.0 / 24.0, fps: 24), "00:00:00:01")
    }

    // MARK: Subclips

    func testSubclipValidRangeAndTimelineClip() throws {
        let master = makeItem(name: "master", duration: 10.0)
        let sub = try manager.createSubclip(master: master, name: "best take", inSeconds: 2.0, outSeconds: 5.5)
        XCTAssertEqual(sub.durationSeconds, 3.5, accuracy: 0.0001)
        XCTAssertEqual(manager.subclips(forMaster: master.id).count, 1)
        let clip = sub.timelineClip(track: 2, startSeconds: 7.0)
        XCTAssertEqual(clip.mediaId, master.id)
        XCTAssertEqual(clip.name, "best take")
        XCTAssertEqual(clip.track, 2)
        XCTAssertEqual(clip.startSeconds, 7.0)
        XCTAssertEqual(clip.durationSeconds, 3.5, accuracy: 0.0001)
        XCTAssertEqual(clip.inSeconds, 2.0)
        XCTAssertEqual(clip.outSeconds, 5.5)
    }

    func testSubclipInvalidRangesThrow() {
        let master = makeItem(name: "master", duration: 10.0)
        XCTAssertThrowsError(try manager.createSubclip(master: master, name: "x", inSeconds: 5, outSeconds: 5)) {
            guard case MediaLibraryError.invalidSubclipRange = $0 else {
                XCTFail("Expected invalidSubclipRange for in == out, got \($0)"); return
            }
        }
        XCTAssertThrowsError(try manager.createSubclip(master: master, name: "x", inSeconds: 6, outSeconds: 4))
        XCTAssertThrowsError(try manager.createSubclip(master: master, name: "x", inSeconds: -1, outSeconds: 4))
        XCTAssertThrowsError(try manager.createSubclip(master: master, name: "x", inSeconds: 9, outSeconds: 10.5)) {
            guard case MediaLibraryError.invalidSubclipRange = $0 else {
                XCTFail("Expected invalidSubclipRange for out past duration, got \($0)"); return
            }
        }
        XCTAssertTrue(manager.subclips.isEmpty, "failed subclips must not be stored")
        // Unknown master duration: only in < out is enforced.
        let unknown = makeItem(name: "u", duration: nil)
        XCTAssertNoThrow(try manager.createSubclip(master: unknown, name: "x", inSeconds: 0, outSeconds: 60))
        XCTAssertEqual(manager.subclips.count, 1)
    }

    // MARK: Consolidate / archive / backup

    func testConsolidateCopiesExistingAndReportsMissing() {
        let aURL = writeFile(named: "a.mp4", bytes: 100)
        let bURL = writeFile(named: "b.mp4", bytes: 250)
        let a = makeItem(name: "a", path: aURL.path)
        let b = makeItem(name: "b", path: bURL.path)
        let missing = makeItem(name: "gone", path: dir.appendingPathComponent("gone.mp4").path)
        let dest = dir.appendingPathComponent("consolidated")
        let report = manager.consolidate(items: [a, b, missing], to: dest)
        XCTAssertEqual(report.copied.count, 2)
        XCTAssertEqual(report.totalBytesCopied, 350)
        XCTAssertEqual(report.missing.count, 1)
        XCTAssertEqual(report.missing.first?.name, "gone")
        XCTAssertTrue(report.failed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dest.appendingPathComponent("Media/a.mp4").path))
        XCTAssertEqual(
            (try? Data(contentsOf: dest.appendingPathComponent("Media/b.mp4")))?.count, 250)
        // Name collision: a second item with the same filename is kept
        // under a suffixed name instead of overwriting the first copy.
        let otherDir = dir.appendingPathComponent("other")
        let a2URL = writeFile(named: "other/a.mp4", bytes: 7)
        let a2 = makeItem(name: "a2", path: a2URL.path)
        let report2 = manager.consolidate(items: [a, a2], to: dest)
        XCTAssertEqual(report2.copied.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dest.appendingPathComponent("Media/a (2).mp4").path))
    }

    func testArchiveWritesManifestAndProject() {
        let aURL = writeFile(named: "a.mp4", bytes: 40)
        let a = makeItem(name: "a", path: aURL.path)
        let dest = dir.appendingPathComponent("archive")
        let projectData = "{\"format\":\"catcut-editor\"}".data(using: .utf8)
        let report = manager.archive(items: [a], projectData: projectData, to: dest)
        XCTAssertEqual(report.mediaCopied, 1)
        XCTAssertTrue(report.mediaMissing.isEmpty)
        XCTAssertTrue(report.projectCopied)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("project.catcut").path))
        XCTAssertEqual(report.manifest.itemCount, 1)
        XCTAssertEqual(report.manifest.files, ["a.mp4"])
        XCTAssertEqual(report.manifest.totalBytes, 40)
        // The manifest file on disk decodes back to the same numbers
        // (same ISO8601 date strategy as the encoder used).
        let data = try? Data(contentsOf: report.manifestURL)
        XCTAssertNotNil(data)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = data.flatMap { try? decoder.decode(ArchiveManifest.self, from: $0) }
        XCTAssertEqual(decoded?.itemCount, 1)
        XCTAssertEqual(decoded?.totalBytes, 40)
    }

    func testBackupCopiesProxyAndOptimizedToo() {
        let aURL = writeFile(named: "a.mp4", bytes: 100)
        let proxyURL = writeFile(named: "a_720p.mp4", bytes: 50)
        let optURL = writeFile(named: "a_opt.mov", bytes: 200)
        var a = makeItem(name: "a", path: aURL.path)
        a.proxyPath = proxyURL.path
        a.optimizedMediaPath = optURL.path
        let missing = makeItem(name: "gone", path: dir.appendingPathComponent("gone.mp4").path)
        let dest = dir.appendingPathComponent("backup")
        let report = manager.backup(items: [a, missing], to: dest)
        XCTAssertEqual(report.copiedFiles, 3, "original + proxy + optimized media")
        XCTAssertEqual(report.totalBytesCopied, 350)
        XCTAssertEqual(report.missingOriginals.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dest.appendingPathComponent("Proxies/a_720p.mp4").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dest.appendingPathComponent("Optimized/a_opt.mov").path))
    }

    // MARK: Relink

    func testRelinkMatchesFilenamePlusDurationWithinTolerance() {
        let item = makeItem(name: "clip", duration: 2.0,
                            path: "/old/drive/clip.mp4")
        let candidates = [
            RelinkCandidate(url: dir.appendingPathComponent("clip.mp4"), durationSeconds: 2.05),
            RelinkCandidate(url: dir.appendingPathComponent("other.mp4"), durationSeconds: 2.0),
            RelinkCandidate(url: dir.appendingPathComponent("clip.mp4"), durationSeconds: 2.5),
        ]
        // Two candidates share the filename; the 0.05s delta wins over 0.5s.
        let match = MediaLibraryManager.relinkMatch(for: item, candidates: candidates)
        XCTAssertNotNil(match)
        XCTAssertEqual(match?.durationDeltaSeconds ?? -1, 0.05, accuracy: 0.001)
        // 0.2s off is outside the ±0.1s tolerance.
        let tooFar = MediaLibraryManager.relinkMatch(
            for: item,
            candidates: [RelinkCandidate(url: dir.appendingPathComponent("clip.mp4"), durationSeconds: 2.2)])
        XCTAssertNil(tooFar)
        // Exactly at the boundary matches: 2.1 vs 2.0 is 0.1.
        let boundary = MediaLibraryManager.relinkMatch(
            for: item,
            candidates: [RelinkCandidate(url: dir.appendingPathComponent("clip.mp4"), durationSeconds: 2.1)])
        XCTAssertNotNil(boundary)
        XCTAssertEqual(boundary?.durationDeltaSeconds ?? -1, 0.1, accuracy: 0.001)
        // Wrong filename never matches, even with an exact duration.
        let wrongName = MediaLibraryManager.relinkMatch(
            for: item,
            candidates: [RelinkCandidate(url: dir.appendingPathComponent("other.mp4"), durationSeconds: 2.0)])
        XCTAssertNil(wrongName)
    }

    func testRelinkFilenameOnlyWhenDurationUnknown() {
        let item = makeItem(name: "clip", duration: nil)
        let match = MediaLibraryManager.relinkMatch(
            for: item,
            candidates: [RelinkCandidate(url: dir.appendingPathComponent("CLIP.MP4"))])
        XCTAssertNotNil(match, "case-insensitive filename match with no durations")
        XCTAssertNil(match?.durationDeltaSeconds, "filename-only match carries no delta")
    }

    func testRelinkReportSplitsMatchedAndUnmatched() {
        let a = makeItem(name: "a", duration: 2.0, path: "/old/a.mp4")
        let b = makeItem(name: "b", duration: 3.0, path: "/old/b.mp4")
        let candidates = [
            RelinkCandidate(url: dir.appendingPathComponent("a.mp4"), durationSeconds: 2.0),
        ]
        let report = manager.relink(items: [a, b], candidates: candidates)
        XCTAssertEqual(report.matched.count, 1)
        XCTAssertEqual(report.matched.first?.itemID, a.id)
        XCTAssertEqual(report.unmatched.count, 1)
        XCTAssertEqual(report.unmatched.first?.name, "b")
    }

    func testRelinkCandidateScanFindsSameNameInDirectory() {
        _ = writeFile(named: "clip.mp4", bytes: 10)
        _ = writeFile(named: "other.mp4", bytes: 10)
        let item = makeItem(name: "clip", path: "/old/clip.mp4")
        let found = MediaLibraryManager.relinkCandidates(for: item, in: dir)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.lastPathComponent, "clip.mp4")
    }

    // MARK: Project round-trip (S8 fields)

    func testMediaItemS8FieldsRoundTrip() throws {
        var project = CatCutProject()
        var item = makeItem(name: "clip", duration: 4.0)
        let bin = try manager.createBin(name: "Selects")
        item.binID = bin.id
        item.keywords = ["interview", "b-roll"]
        item.rating = 4
        item.isFavorite = true
        item.scene = "2"
        item.take = "1"
        item.notes = "keeper"
        item.optimizedMediaPath = "/tmp/cache/optimized/x.mov"
        item.optimizedMediaKind = "ProRes 422"
        item.optimizedMediaStatusRaw = "ready"
        project.media = [item]
        let store = ProjectStore()
        let url = dir.appendingPathComponent("s8.catcut")
        try store.save(project, to: url)
        let loaded = try store.load(from: url)
        XCTAssertTrue(loaded.warnings.isEmpty, "S8 media keys must be known: \(loaded.warnings)")
        let back = try XCTUnwrap(loaded.project.media.first)
        XCTAssertEqual(back.binID, bin.id)
        XCTAssertEqual(back.keywords, ["interview", "b-roll"])
        XCTAssertEqual(back.rating, 4)
        XCTAssertTrue(back.isFavorite)
        XCTAssertEqual(back.scene, "2")
        XCTAssertEqual(back.take, "1")
        XCTAssertEqual(back.notes, "keeper")
        XCTAssertEqual(back.optimizedMediaPath, "/tmp/cache/optimized/x.mov")
        XCTAssertEqual(back.optimizedMediaKind, "ProRes 422")
        XCTAssertEqual(back.optimizedMediaStatusRaw, "ready")
    }
}
