import XCTest
@testable import CatCutKit

final class ProjectModelTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutTests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func sampleProject() -> CatCutProject {
        var project = CatCutProject()
        project.name = "S0 Round-trip"
        project.canvas.width = 3840
        project.canvas.height = 2160
        project.canvas.frameRate = 25

        var clip1 = MediaItem()
        clip1.name = "a-roll.mp4"
        clip1.path = "/tmp/does-not-need-to-exist-a-roll.mp4"
        clip1.kind = .video
        clip1.durationSeconds = 12.5
        clip1.width = 3840
        clip1.height = 2160
        clip1.codec = "hevc"
        clip1.fileHash = "deadbeef"

        var clip2 = MediaItem()
        clip2.name = "voiceover.wav"
        clip2.path = "media/voiceover.wav"
        clip2.kind = .audio
        clip2.durationSeconds = 12.5

        project.media = [clip1, clip2]

        var main = TimelineClip()
        main.mediaId = clip1.id
        main.name = "A-roll"
        main.track = 0
        main.role = "dialogue"
        main.startSeconds = 0
        main.durationSeconds = 12.5
        main.inSeconds = 0
        main.outSeconds = 12.5

        var connected = TimelineClip()
        connected.mediaId = clip2.id
        connected.name = "VO"
        connected.track = 1
        connected.role = "voiceover"
        connected.durationSeconds = 12.5

        project.timeline.mainStoryline = [main]
        project.timeline.connectedClips = [connected]
        project.timeline.markers = [TimelineMarker(timeSeconds: 3, color: "#FF3B30", text: "hook")]

        project.color.saturation = 1.15
        project.color.presetName = "Rec709"
        project.audio.rolesGainDb = ["music": -6.0]
        project.subtitles.cues = [SubtitleCue(startSeconds: 0, endSeconds: 2, text: "Hello")]
        project.proxy.tier = "540p"
        project.settings.defaultExportPreset = "douyin-9x16"
        project.macos.workspacePreset = "edit"
        return project
    }

    func testDefaults() {
        let project = CatCutProject()
        XCTAssertEqual(project.format, "catcut-editor")
        XCTAssertEqual(project.version, 1)
        XCTAssertEqual(project.canvas.width, 1920)
        XCTAssertEqual(project.canvas.height, 1080)
        XCTAssertEqual(project.canvas.frameRate, 30)
        XCTAssertTrue(project.proxy.enabled, "Proxy must be ON by default")
        XCTAssertEqual(project.proxy.tier, "720p")
        XCTAssertEqual(project.audio.loudnessTargetLUFS, -16, accuracy: 0.001)
        XCTAssertEqual(project.timeline.roles, ["dialogue", "music", "effects", "voiceover"])
    }

    func testRoundTrip() throws {
        let store = ProjectStore()
        let url = tempDir.appendingPathComponent("roundtrip.catcut")
        let project = sampleProject()
        try store.save(project, to: url)
        let loaded = try store.load(from: url)
        XCTAssertTrue(loaded.warnings.isEmpty)
        XCTAssertEqual(loaded.project, project)
    }

    func testUnknownFieldsIgnoredWithWarning() throws {
        let store = ProjectStore()
        let url = tempDir.appendingPathComponent("unknown.catcut")
        let json = """
        {
          "format": "catcut-editor", "version": 1, "name": "X",
          "futureFeature": true,
          "canvas": {"width": 1920, "height": 1080, "frameRate": 30, "background": "#000000"},
          "media": [{"id": "\(UUID().uuidString)", "name": "m.mp4", "path": "/tmp/m.mp4",
                     "kind": "video", "someNewField": 42}],
          "timeline": {"mainStoryline": [], "connectedClips": [], "roles": ["dialogue"], "markers": []},
          "color": {}, "audio": {}, "subtitles": {"cues": []},
          "proxy": {}, "settings": {}, "macos": {}
        }
        """
        try json.write(to: url, atomically: true, encoding: .utf8)
        let loaded = try store.load(from: url)
        XCTAssertEqual(loaded.project.name, "X")
        XCTAssertEqual(loaded.warnings.count, 2, "One top-level + one media unknown field")
        XCTAssertTrue(loaded.warnings.contains { $0.contains("futureFeature") })
        XCTAssertTrue(loaded.warnings.contains { $0.contains("someNewField") })
    }

    func testTooOldRefusesToRead() throws {
        let store = ProjectStore()
        let url = tempDir.appendingPathComponent("old.catcut")
        let json = """
        {"format": "catcut-editor", "version": 0, "name": "Old",
         "canvas": {}, "media": [], "timeline": {}, "color": {}, "audio": {},
         "subtitles": {}, "proxy": {}, "settings": {}, "macos": {}}
        """
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try store.load(from: url)) { error in
            guard case ProjectError.tooOld(let v) = error else {
                return XCTFail("Expected tooOld, got \(error)")
            }
            XCTAssertEqual(v, 0)
        }
    }

    func testFutureVersionRefusesToRead() throws {
        let store = ProjectStore()
        let url = tempDir.appendingPathComponent("future.catcut")
        let json = """
        {"format": "catcut-editor", "version": 99, "name": "Future",
         "canvas": {}, "media": [], "timeline": {}, "color": {}, "audio": {},
         "subtitles": {}, "proxy": {}, "settings": {}, "macos": {}}
        """
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try store.load(from: url)) { error in
            guard case ProjectError.tooNew(let v) = error else {
                return XCTFail("Expected tooNew, got \(error)")
            }
            XCTAssertEqual(v, 99)
        }
    }

    func testFutureVersionRefusesToWrite() {
        let store = ProjectStore()
        var project = sampleProject()
        project.version = 99
        let url = tempDir.appendingPathComponent("nope.catcut")
        XCTAssertThrowsError(try store.save(project, to: url)) { error in
            guard case ProjectError.writeRefusedFuture(let v) = error else {
                return XCTFail("Expected writeRefusedFuture, got \(error)")
            }
            XCTAssertEqual(v, 99)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWrongFormatRefusesToRead() throws {
        let store = ProjectStore()
        let url = tempDir.appendingPathComponent("wrong.catcut")
        try "{\"format\": \"something-else\", \"version\": 1}".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try store.load(from: url)) { error in
            guard case ProjectError.invalidFormat = error else {
                return XCTFail("Expected invalidFormat, got \(error)")
            }
        }
    }

    func testAtomicSaveKeepsPreviousVersionBackup() throws {
        let store = ProjectStore()
        let url = tempDir.appendingPathComponent("backup.catcut")
        var project = sampleProject()
        project.name = "version one"
        try store.save(project, to: url)
        project.name = "version two"
        try store.save(project, to: url)

        let current = try store.load(from: url)
        XCTAssertEqual(current.project.name, "version two")

        let backupURL = URL(fileURLWithPath: url.path + ".bak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path), "Previous version backup must exist")
        let backup = try store.load(from: backupURL)
        XCTAssertEqual(backup.project.name, "version one")
    }

    func testAutosaveWritesSidecarWithoutTouchingMainFile() throws {
        let store = ProjectStore()
        let url = tempDir.appendingPathComponent("main.catcut")
        var project = sampleProject()
        project.name = "saved"
        try store.save(project, to: url)

        project.name = "edited-not-saved"
        try store.autosave(project, for: url)

        let main = try store.load(from: url)
        XCTAssertEqual(main.project.name, "saved", "Autosave must not touch the main file")
        let autosaved = try store.load(from: store.autosaveURL(for: url))
        XCTAssertEqual(autosaved.project.name, "edited-not-saved")
        XCTAssertEqual(store.autosaveURL(for: url).lastPathComponent, "main.autosave.catcut")
    }

    func testMissingMediaDetection() throws {
        let store = ProjectStore()
        let realFile = tempDir.appendingPathComponent("real.mp4")
        try Data("fake".utf8).write(to: realFile)
        var project = CatCutProject()
        var present = MediaItem()
        present.name = "real.mp4"
        present.path = realFile.path
        var absent = MediaItem()
        absent.name = "gone.mp4"
        absent.path = tempDir.appendingPathComponent("gone.mp4").path
        var relative = MediaItem()
        relative.name = "rel.mp4"
        relative.path = "media/rel.mp4"
        project.media = [present, absent, relative]
        let missing = store.missingMedia(in: project, projectDirectory: tempDir)
        XCTAssertEqual(missing.map(\.name).sorted(), ["gone.mp4", "rel.mp4"])
    }

    func testTimelineDuration() {
        var timeline = Timeline()
        var a = TimelineClip(); a.durationSeconds = 2.5
        var b = TimelineClip(); b.durationSeconds = 3.5
        timeline.mainStoryline = [a, b]
        XCTAssertEqual(timeline.mainStorylineDurationSeconds, 6.0, accuracy: 0.0001)
    }

    func testMediaHashKnownVector() {
        // SHA-256("abc") — standard test vector.
        XCTAssertEqual(
            MediaHash.sha256Hex(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testMediaHashOfFileAndMissingFile() throws {
        let file = tempDir.appendingPathComponent("hash.bin")
        try Data("abc".utf8).write(to: file)
        XCTAssertEqual(
            try MediaHash.sha256Hex(of: file),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertThrowsError(try MediaHash.sha256Hex(of: tempDir.appendingPathComponent("nope.bin")))
    }
}
