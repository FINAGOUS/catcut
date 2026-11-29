import XCTest
@testable import CatCutKit

// MARK: - S9a media-library + optimized-media tests
//
// View-model tests run against a real MediaLibraryStore in a temp cache
// directory; no media is decoded except for the DNxHR path, which fails
// before any decode. Optimized-media "ready" is staged with a dummy file
// at the manager's canonical path — the tests assert the playback
// resolution logic, not the encoder (encoder coverage stays in
// OptimizedMediaTests).

final class S9MediaTests: XCTestCase {
    private var dir: URL!
    private var manager: MediaLibraryManager!
    private var optimizedManager: OptimizedMediaManager!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutS9MediaTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        manager = MediaLibraryManager()
        optimizedManager = OptimizedMediaManager()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func makeItem(
        name: String, duration: Double? = 10.0, kind: MediaKind = .video, path: String? = nil
    ) -> MediaItem {
        var item = MediaItem()
        item.name = name
        item.path = path ?? dir.appendingPathComponent(name + ".mp4").path
        item.kind = kind
        item.durationSeconds = duration
        item.frameRate = 30
        return item
    }

    private func writeFile(named name: String, bytes: Int = 64) -> URL {
        let url = dir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(repeating: 0x41, count: bytes).write(to: url)
        return url
    }

    private func makeStore(items: [MediaItem] = []) async -> MediaLibraryStore {
        let store = await MediaLibraryStore(cacheDirectory: dir)
        await MainActor.run { store.items = items }
        return store
    }

    // MARK: Bins

    func testBinCreateRenameDeleteAndFiltering() throws {
        let parent = try manager.createBin(name: "Interviews")
        let child = try manager.createBin(name: "Day 1", parentID: parent.id)
        XCTAssertEqual(manager.bins.count, 2)
        XCTAssertEqual(manager.binPath(for: child.id), "Interviews / Day 1")

        try manager.renameBin(id: child.id, to: "Day One")
        XCTAssertEqual(manager.bins.first(where: { $0.id == child.id })?.name, "Day One")

        var items = [makeItem(name: "a"), makeItem(name: "b"), makeItem(name: "c")]
        items[0].binID = parent.id
        items[1].binID = child.id
        XCTAssertEqual(manager.items(inBin: parent.id, from: items).map(\.name), ["a"])
        XCTAssertEqual(manager.items(inBin: child.id, from: items).map(\.name), ["b"])
        XCTAssertEqual(manager.items(inBin: nil, from: items).map(\.name), ["c"])

        // Deleting the parent reparents the child to top level and
        // unassigns the parent's items (items are never deleted).
        let unassigned = try manager.deleteBin(id: parent.id, items: &items)
        XCTAssertEqual(unassigned.map(\.name), ["a"])
        XCTAssertEqual(manager.bins.count, 1)
        XCTAssertNil(manager.bins.first?.parentID)
        XCTAssertNil(items[0].binID)
        XCTAssertEqual(items[1].binID, child.id)

        XCTAssertThrowsError(try manager.renameBin(id: UUID(), to: "Nope"))
        XCTAssertThrowsError(try manager.deleteBin(id: UUID(), items: &items))
        XCTAssertThrowsError(try manager.createBin(name: "Orphan", parentID: UUID()))
    }

    // MARK: Keywords / rating / favorite

    func testKeywordRatingFavoriteRoundTrips() async throws {
        let item = makeItem(name: "clip")
        let store = await makeStore(items: [item])
        await MainActor.run { store.selectedItemID = item.id }
        let viewModel = await MediaLibraryPanelViewModel(library: store)

        // Keywords normalize to lowercase and deduplicate.
        await MainActor.run { viewModel.newKeyword = " Interview " }
        await viewModel.addKeywordToSelected()
        await MainActor.run { viewModel.newKeyword = "INTERVIEW" }
        await viewModel.addKeywordToSelected()
        let lastErrorMessage = await viewModel.lastErrorMessage
        XCTAssertNotNil(lastErrorMessage, "duplicate keyword must be rejected")
        var selectedItem = await viewModel.selectedItem
        var selected = try XCTUnwrap(selectedItem)
        XCTAssertEqual(selected.keywords, ["interview"])

        await viewModel.removeKeywordFromSelected("INTERVIEW")
        selectedItem = await viewModel.selectedItem
        selected = try XCTUnwrap(selectedItem)
        XCTAssertTrue(selected.keywords.isEmpty)

        // Ratings clamp to 0...5; favorites toggle.
        await viewModel.setRatingForSelected(7)
        selectedItem = await viewModel.selectedItem
        selected = try XCTUnwrap(selectedItem)
        XCTAssertEqual(selected.rating, 5)
        await viewModel.setRatingForSelected(-2)
        selectedItem = await viewModel.selectedItem
        selected = try XCTUnwrap(selectedItem)
        XCTAssertEqual(selected.rating, 0)
        await viewModel.setRatingForSelected(4)
        selectedItem = await viewModel.selectedItem
        selected = try XCTUnwrap(selectedItem)
        XCTAssertEqual(selected.rating, 4)
        await viewModel.toggleFavoriteForSelected()
        selectedItem = await viewModel.selectedItem
        selected = try XCTUnwrap(selectedItem)
        XCTAssertTrue(selected.isFavorite)
        await viewModel.toggleFavoriteForSelected()
        selectedItem = await viewModel.selectedItem
        selected = try XCTUnwrap(selectedItem)
        XCTAssertFalse(selected.isFavorite)
    }

    // MARK: Smart selects

    func testSmartSelectMatching() throws {
        var a = makeItem(name: "a")
        a.keywords = ["interview"]
        a.rating = 5
        a.isFavorite = true
        var b = makeItem(name: "b")
        b.rating = 1
        var c = makeItem(name: "c")
        c.keywords = ["interview"]
        c.durationSeconds = 120
        let items = [a, b, c]

        XCTAssertEqual(manager.items(matching: .favorite, from: items).map(\.name), ["a"])
        XCTAssertEqual(manager.items(matching: .keyword("Interview"), from: items).map(\.name), ["a", "c"])
        XCTAssertEqual(manager.items(matching: .ratingAtLeast(4), from: items).map(\.name), ["a"])
        XCTAssertEqual(manager.items(matching: .durationLongerThan(60), from: items).map(\.name), ["c"])
        XCTAssertEqual(
            manager.items(matching: .and([.keyword("interview"), .ratingAtLeast(4)]), from: items).map(\.name),
            ["a"])
        XCTAssertEqual(
            manager.items(matching: .or([.favorite, .durationLongerThan(60)]), from: items).map(\.name),
            ["a", "c"])
        XCTAssertEqual(manager.items(matching: .not(.favorite), from: items).map(\.name), ["b", "c"])

        let select = manager.createSmartSelect(name: "Favs", predicate: .favorite)
        XCTAssertEqual(manager.smartSelects.count, 1)
        XCTAssertEqual(manager.items(matching: select, from: items).map(\.name), ["a"])
        try manager.deleteSmartSelect(id: select.id)
        XCTAssertTrue(manager.smartSelects.isEmpty)
        XCTAssertThrowsError(try manager.deleteSmartSelect(id: UUID()))
    }

    // MARK: Metadata + ALE

    func testMetadataApplyRoundTrip() {
        var item = makeItem(name: "clip")
        item.scene = "S1"
        item.take = "T1"
        item.keywords = ["b-roll"]
        item.notes = "old note"

        var metadata = manager.metadata(for: item)
        XCTAssertEqual(metadata.scene, "S1")
        XCTAssertEqual(metadata.take, "T1")
        XCTAssertEqual(metadata.keywords, ["b-roll"])
        XCTAssertEqual(metadata.notes, "old note")

        metadata.scene = "S2"
        metadata.take = ""
        metadata.keywords = ["Interview", "interview ", "", "b-roll"]
        metadata.notes = "new note"
        manager.applyMetadata(metadata, to: &item)
        XCTAssertEqual(item.scene, "S2")
        XCTAssertNil(item.take, "empty take clears to nil")
        XCTAssertEqual(item.keywords, ["interview", "b-roll"], "keywords normalize + dedupe + drop empties")
        XCTAssertEqual(item.notes, "new note")
    }

    func testALETextContainsExpectedRows() {
        var a = makeItem(name: "interview-a.mp4", duration: 12.5)
        a.scene = "S1"
        a.take = "T2"
        a.keywords = ["interview", "b-roll"]
        a.notes = "keep"
        var b = makeItem(name: "music.mp3", duration: 30, kind: .audio)
        b.frameRate = 25
        let text = manager.aleText(for: [a, b])

        XCTAssertTrue(text.contains("Heading"))
        XCTAssertTrue(text.contains("Column"))
        XCTAssertTrue(text.contains("Name\tStart\tEnd\tDuration\tTracks\tTape\tScene\tTake\tFPS\tKeywords\tNotes"))
        XCTAssertTrue(text.contains("interview-a.mp4"))
        XCTAssertTrue(text.contains("01:00:00:00"), "ALE start defaults to 01:00:00:00")
        XCTAssertTrue(text.contains("01:00:12:15"), "12.5s at 30fps ends at 01:00:12:15")
        XCTAssertTrue(text.contains("S1"))
        XCTAssertTrue(text.contains("T2"))
        XCTAssertTrue(text.contains("interview, b-roll"))
        XCTAssertTrue(text.contains("V1A1"))
        XCTAssertTrue(text.contains("A1"), "audio rows use the A1 track")
        XCTAssertTrue(text.contains("music.mp3"))
        let dataRows = text.components(separatedBy: "\n").filter { $0.contains("\t") && !$0.hasPrefix("Name") }
        XCTAssertEqual(dataRows.count, 2, "exactly one ALE data row per item")
    }

    // MARK: Subclips

    func testSubclipDurationAndTimelineClip() throws {
        let master = makeItem(name: "master", duration: 10.0)
        let subclip = try manager.createSubclip(master: master, name: "Best bit", inSeconds: 2, outSeconds: 5)
        XCTAssertEqual(subclip.durationSeconds, 3.0, accuracy: 1e-9)
        XCTAssertEqual(manager.subclips(forMaster: master.id).count, 1)
        XCTAssertTrue(manager.subclips(forMaster: UUID()).isEmpty)

        let clip = subclip.timelineClip(track: 2, startSeconds: 7)
        XCTAssertEqual(clip.mediaId, master.id)
        XCTAssertEqual(clip.name, "Best bit")
        XCTAssertEqual(clip.track, 2)
        XCTAssertEqual(clip.startSeconds, 7)
        XCTAssertEqual(clip.durationSeconds, 3.0, accuracy: 1e-9)
        XCTAssertEqual(clip.inSeconds, 2)
        XCTAssertEqual(clip.outSeconds, 5)

        XCTAssertThrowsError(try manager.createSubclip(master: master, name: "x", inSeconds: -1, outSeconds: 2))
        XCTAssertThrowsError(try manager.createSubclip(master: master, name: "x", inSeconds: 5, outSeconds: 5))
        XCTAssertThrowsError(try manager.createSubclip(master: master, name: "x", inSeconds: 5, outSeconds: 2))
        XCTAssertThrowsError(try manager.createSubclip(master: master, name: "x", inSeconds: 9, outSeconds: 11))
    }

    // MARK: View model — filters

    func testViewModelBinFilterAndSmartSelectFilter() async throws {
        var a = makeItem(name: "a")
        a.keywords = ["interview"]
        a.rating = 5
        a.isFavorite = true
        var b = makeItem(name: "b")
        b.rating = 1
        var c = makeItem(name: "c")
        c.keywords = ["interview"]
        let store = await makeStore(items: [a, b, c])
        let viewModel = await MediaLibraryPanelViewModel(library: store)
        await MainActor.run { viewModel.newBinName = "B1" }
        await viewModel.createBin()
        let storeBinIDValue = await MainActor.run { viewModel.manager.bins.first?.id }
        let storeBinID = try XCTUnwrap(storeBinIDValue)
        await MainActor.run {
            store.items[0].binID = storeBinID
            store.items[1].binID = storeBinID
        }

        await viewModel.selectBinFilter(.bin(storeBinID))
        var filtered = await viewModel.filteredItems
        XCTAssertEqual(filtered.map(\.name), ["a", "b"])
        await viewModel.selectBinFilter(.root)
        filtered = await viewModel.filteredItems
        XCTAssertEqual(filtered.map(\.name), ["c"])
        await viewModel.selectBinFilter(.all)
        filtered = await viewModel.filteredItems
        XCTAssertEqual(filtered.count, 3)

        // Moving the selected clip between bins updates the filter counts.
        await MainActor.run { store.selectedItemID = b.id }
        await viewModel.moveSelectedItem(toBin: nil)
        await viewModel.selectBinFilter(.bin(storeBinID))
        filtered = await viewModel.filteredItems
        XCTAssertEqual(filtered.map(\.name), ["a"])
        await viewModel.selectBinFilter(.root)
        filtered = await viewModel.filteredItems
        XCTAssertEqual(filtered.map(\.name), ["b", "c"])

        // Smart select filter wins over the bin filter.
        await MainActor.run {
            viewModel.smartSelectName = "Favs"
            viewModel.smartSelectKind = .favorites
        }
        await viewModel.createSmartSelect()
        filtered = await viewModel.filteredItems
        XCTAssertEqual(filtered.map(\.name), ["a"])
        let binFilter = await viewModel.binFilter
        XCTAssertEqual(binFilter, .all, "selecting a smart select clears the bin filter")
        await MainActor.run {
            viewModel.smartSelectName = "With Keyword"
            viewModel.smartSelectKind = .keyword
            viewModel.smartSelectKeyword = "interview"
        }
        await viewModel.createSmartSelect()
        filtered = await viewModel.filteredItems
        XCTAssertEqual(filtered.map(\.name), ["a", "c"])
        await viewModel.selectSmartSelect(nil)
        filtered = await viewModel.filteredItems
        XCTAssertEqual(filtered.count, 3)
    }

    // MARK: View model — subclip to timeline

    func testViewModelSubclipAndTimelineInsert() async throws {
        let master = makeItem(name: "master", duration: 10.0)
        let store = await makeStore(items: [master])
        await MainActor.run { store.selectedItemID = master.id }
        let viewModel = await MediaLibraryPanelViewModel(library: store)
        await MainActor.run {
            viewModel.subclipInText = "2"
            viewModel.subclipOutText = "5"
            viewModel.subclipName = "Best bit"
        }
        await viewModel.createSubclipForSelected()
        let subclips = await viewModel.subclipsForSelected()
        XCTAssertEqual(subclips.count, 1)
        let subclip = try XCTUnwrap(subclips.first)
        XCTAssertEqual(subclip.durationSeconds, 3.0, accuracy: 1e-9)

        let s2 = await viewModel.s2Clip(for: subclip)
        XCTAssertEqual(s2.mediaId, master.id)
        XCTAssertEqual(s2.name, "Best bit")
        XCTAssertEqual(s2.inSeconds, 2)
        XCTAssertEqual(s2.outSeconds, 5)
        XCTAssertEqual(s2.durationSeconds, 3.0, accuracy: 1e-9)

        let timeline = TimelineViewModel()
        await viewModel.insertSubclipIntoTimeline(subclip, into: timeline)
        XCTAssertEqual(timeline.document.mainStoryline.count, 1)
        let placed = try XCTUnwrap(timeline.document.mainStoryline.first)
        XCTAssertEqual(placed.mediaId, master.id)
        XCTAssertEqual(placed.inSeconds, 2)
        XCTAssertEqual(placed.outSeconds, 5)

        // Invalid range is rejected with a message and adds nothing.
        await MainActor.run {
            viewModel.subclipInText = "6"
            viewModel.subclipOutText = "4"
        }
        await viewModel.createSubclipForSelected()
        let errorMessage = await viewModel.lastErrorMessage
        XCTAssertNotNil(errorMessage)
        let subclipsAfterBadRange = await viewModel.subclipsForSelected()
        XCTAssertEqual(subclipsAfterBadRange.count, 1)
    }

    // MARK: View model — consolidate / archive / backup / relink

    func testViewModelConsolidateArchiveBackupRelink() async throws {
        let srcA = writeFile(named: "src/a.mp4", bytes: 100)
        let srcB = writeFile(named: "src/b.mp4", bytes: 200)
        let a = makeItem(name: "a", path: srcA.path)
        let b = makeItem(name: "b", path: srcB.path)
        var missing = makeItem(name: "gone")
        missing.path = dir.appendingPathComponent("src/gone.mp4").path
        let store = await makeStore(items: [a, b, missing])
        let viewModel = await MediaLibraryPanelViewModel(library: store)

        await viewModel.consolidate(to: dir.appendingPathComponent("consolidated"))
        var message = await viewModel.lastMessage
        XCTAssertTrue(message?.contains("2 file(s) copied") ?? false)
        XCTAssertTrue(message?.contains("1 missing") ?? false)
        let consolidatedFiles = try FileManager.default.contentsOfDirectory(
            atPath: dir.appendingPathComponent("consolidated/Media").path)
        XCTAssertEqual(consolidatedFiles.count, 2)

        await viewModel.backup(to: dir.appendingPathComponent("backup"))
        message = await viewModel.lastMessage
        XCTAssertTrue(message?.contains("2 file(s)") ?? false)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("backup/Media/a.mp4").path))

        await viewModel.archive(to: dir.appendingPathComponent("archive"))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("archive/ArchiveManifest.json").path))
        message = await viewModel.lastMessage
        XCTAssertTrue(message?.contains("2 file(s) copied") ?? false)

        // Relink: the missing clip's file reappears under a new folder.
        _ = writeFile(named: "found/gone.mp4", bytes: 50)
        await viewModel.relink(from: dir.appendingPathComponent("found"))
        message = await viewModel.lastMessage
        XCTAssertTrue(message?.contains("1 item(s) relinked") ?? false)
        let relinkedPath = await MainActor.run { store.items.first(where: { $0.name == "gone" })?.path }
        XCTAssertEqual(relinkedPath, dir.appendingPathComponent("found/gone.mp4").path)
    }

    // MARK: Optimized media — status transitions + playback resolution

    func testOptimizedStatusTransitions() {
        let id = UUID()
        XCTAssertEqual(optimizedManager.status(for: id), .notStarted)
        optimizedManager.setStatus(.generating(progress: 0.5), for: id)
        XCTAssertEqual(optimizedManager.status(for: id), .generating(progress: 0.5))
        optimizedManager.setStatus(.ready, for: id)
        XCTAssertEqual(optimizedManager.status(for: id), .ready)
        XCTAssertEqual(OptimizedMediaStatus.fromRawValue("ready"), .ready)
        XCTAssertEqual(OptimizedMediaStatus.fromRawValue("bogus"), .notStarted)
        XCTAssertEqual(OptimizedMediaStatus.ready.rawValue, "ready")
    }

    func testOptimizedPlaybackURLReturnsOptimizedWhenReady() async throws {
        let source = writeFile(named: "clip.mp4", bytes: 128)
        var item = makeItem(name: "clip", path: source.path)
        let store = await makeStore(items: [item])

        // Nothing generated yet: no optimized URL, status not started.
        let playbackURLBefore = await store.optimizedPlaybackURL(for: item)
        XCTAssertNil(playbackURLBefore)
        let statusBefore = await store.optimizedStatus(for: item)
        XCTAssertEqual(statusBefore, .notStarted)
        let kindBefore = await store.optimizedKind(for: item)
        XCTAssertNil(kindBefore)

        // Stage a ready optimized file at the canonical cache path.
        let optURL = await MainActor.run {
            store.optimizedMediaManager.optimizedURL(for: item, kind: .proResProxy, cacheDir: dir)
        }
        try FileManager.default.createDirectory(
            at: optURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x4F, count: 256).write(to: optURL)
        item.optimizedMediaPath = optURL.path
        item.optimizedMediaKind = OptimizedMediaKind.proResProxy.displayName
        item.optimizedMediaStatusRaw = OptimizedMediaStatus.ready.rawValue
        await MainActor.run {
            store.items[0] = item
            store.playbackSource = .original
            store.preferOptimizedMedia = true
        }
        let kindReady = await store.optimizedKind(for: item)
        XCTAssertEqual(kindReady, .proResProxy)
        let statusReady = await store.optimizedStatus(for: item)
        XCTAssertEqual(statusReady, .ready)
        let optimizedPlayback = try await store.playbackURL(for: item)
        XCTAssertEqual(optimizedPlayback.path, optURL.path)

        // Toggle off: original wins again.
        await MainActor.run { store.preferOptimizedMedia = false }
        let originalPlayback = try await store.playbackURL(for: item)
        XCTAssertEqual(originalPlayback.path, source.path)

        // Optimized file deleted on disk: status reports failed and
        // playback falls back to the original instead of a missing file.
        try FileManager.default.removeItem(at: optURL)
        await MainActor.run { store.preferOptimizedMedia = true }
        let status = await store.optimizedStatus(for: item)
        guard case .failed(let reason) = status else {
            return XCTFail("expected .failed for a ready item whose file is gone, got \(status)")
        }
        XCTAssertTrue(reason.contains("missing"))
        let playbackURLAfterMissing = await store.optimizedPlaybackURL(for: item)
        XCTAssertNil(playbackURLAfterMissing)
        let fallbackPlayback = try await store.playbackURL(for: item)
        XCTAssertEqual(fallbackPlayback.path, source.path)
    }

    // MARK: DNxHR honest error

    func testDNxHRGenerationSurfacesHonestError() async {
        let item = makeItem(name: "clip")
        do {
            for try await _ in optimizedManager.generate(for: item, kind: .dnxhr, cacheDir: dir) {
                XCTFail("DNxHR must not yield progress")
            }
            XCTFail("DNxHR generation must throw")
        } catch let error as OptimizedMediaError {
            guard case .codecUnavailable(let reason) = error else {
                return XCTFail("expected codecUnavailable, got \(error)")
            }
            XCTAssertTrue(reason.contains("DNxHR"))
            XCTAssertTrue(reason.contains("ProRes"), "error must point at the ProRes substitute")
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
        XCTAssertEqual(
            optimizedManager.status(for: item.id),
            .unavailable(reason: OptimizedMediaManager.dnxhrUnavailableReason))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: optimizedManager.optimizedURL(for: item, kind: .dnxhr, cacheDir: dir).path),
            "DNxHR must write no file")
    }

    func testStoreDNxHRMarksItemUnavailable() async throws {
        let item = makeItem(name: "clip")
        let store = await makeStore(items: [item])
        await store.generateOptimizedMedia(for: item, kind: .dnxhr)
        let deadline = Date().addingTimeInterval(10)
        var raw = ""
        while Date() < deadline {
            raw = await MainActor.run { store.items.first?.optimizedMediaStatusRaw ?? "" }
            if raw == "unavailable" { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(raw, "unavailable", "store must record DNxHR as unavailable, not failed")
        let taskState = await MainActor.run {
            store.backgroundTasks.first(where: { $0.kind == .optimizedMedia })?.state
        }
        XCTAssertEqual(taskState, .failed)
        let taskError = await MainActor.run {
            store.backgroundTasks.first(where: { $0.kind == .optimizedMedia })?.errorMessage
        }
        XCTAssertTrue(taskError?.contains("DNxHR") ?? false,
                      "background task must carry the honest DNxHR reason")
    }
}
