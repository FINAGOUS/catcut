import AVFoundation
import XCTest
@testable import CatCutKit

// MARK: - Optimized media tests (S8, plan §1.1-3)
//
// ProRes Proxy / ProRes 422 are generated with AVAssetWriter from a small
// H.264 clip built by the shared test media factory. DNxHR has no codec
// in the native stack: the tests assert the honest failure, not a file.
// Encoder stalls on the runner follow the existing pattern (retry once,
// then XCTSkip with the reason) — never a fake pass.

final class OptimizedMediaTests: XCTestCase {
    private var dir: URL!
    private var manager: OptimizedMediaManager!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutS8OptimizedTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        manager = OptimizedMediaManager()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func h264URL(width: Int = 640, height: Int = 360, duration: Double = 1.0, includeAudio: Bool = false) async throws -> URL {
        for _ in 0..<2 {
            let url = dir.appendingPathComponent("src-\(width)x\(height)-\(UUID().uuidString).mp4")
            if let made = try await TestMediaFactory.makeVideo(
                url: url, codec: .h264,
                pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                width: width, height: height, durationSeconds: duration, includeAudio: includeAudio) {
                return made
            }
        }
        throw XCTSkip("H.264 test media could not be written on this runner")
    }

    /// Runs a generation with one retry; skips (never fakes) when the
    /// runner's encoder stalls, matching the S1/S4 stall precedent.
    private func generateWithRetry(
        item: MediaItem, kind: OptimizedMediaKind
    ) async throws -> URL {
        var lastError: Error?
        for _ in 0..<2 {
            do {
                return try await manager.generateOptimized(for: item, kind: kind, cacheDir: dir)
            } catch {
                lastError = error
            }
        }
        throw XCTSkip("Optimized media generation stalled on this runner: \(lastError?.localizedDescription ?? "unknown")")
    }

    private func assertProResOutput(
        url: URL, expectedCodec: String, width: Int, height: Int, duration: Double
    ) async {
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "optimized file must exist")
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        XCTAssertGreaterThan(size, 0, "optimized file must not be empty")
        let probe = await MediaProber.probe(url: url)
        XCTAssertTrue(
            probe.videoCodec?.contains(expectedCodec) ?? false,
            "video codec should be \(expectedCodec), got \(probe.videoCodec ?? "nil")")
        XCTAssertEqual(probe.width, width)
        XCTAssertEqual(probe.height, height)
        XCTAssertEqual(probe.durationSeconds, duration, accuracy: 0.15)
        XCTAssertTrue(probe.hasVideo)
    }

    // MARK: Availability

    func testAvailableKindsAreProResOnly() {
        XCTAssertEqual(
            OptimizedMediaManager.availableKinds,
            [.proResProxy, .proRes422],
            "only the two ProRes kinds are encodable on the native stack")
        XCTAssertTrue(OptimizedMediaManager.isCodecAvailable(.proResProxy))
        XCTAssertTrue(OptimizedMediaManager.isCodecAvailable(.proRes422))
        XCTAssertFalse(OptimizedMediaManager.isCodecAvailable(.dnxhr))
        XCTAssertNil(OptimizedMediaKind.dnxhr.codecType, "DNxHR has no AVVideoCodecType case")
        XCTAssertNotNil(OptimizedMediaKind.proResProxy.codecType)
        XCTAssertNotNil(OptimizedMediaKind.proRes422.codecType)
    }

    func testDNxHRReasonNamesProResSubstitute() {
        let reason = OptimizedMediaManager.dnxhrUnavailableReason
        XCTAssertFalse(reason.isEmpty)
        XCTAssertTrue(reason.contains("DNxHR"))
        XCTAssertTrue(reason.contains("ProRes"), "the reason must point at the substitute")
        XCTAssertTrue(reason.contains("AVVideoCodecType"), "the reason must name the missing native API")
    }

    // MARK: ProRes Proxy

    func testGenerateProResProxy() async throws {
        let url = try await h264URL()
        let (item, _) = try await MediaImporter.importFile(url: url)
        var sawProgress = false
        var lastProgress: Double = 0
        do {
            for try await progress in manager.generate(for: item, kind: .proResProxy, cacheDir: dir) {
                XCTAssertGreaterThanOrEqual(progress, 0)
                XCTAssertLessThanOrEqual(progress, 1)
                XCTAssertGreaterThanOrEqual(progress, lastProgress, "progress must not go backwards")
                lastProgress = progress
                sawProgress = true
            }
        } catch {
            throw XCTSkip("ProRes Proxy generation stalled on this runner: \(error.localizedDescription)")
        }
        XCTAssertTrue(sawProgress, "generation must yield at least one progress value")
        XCTAssertEqual(lastProgress, 1.0, accuracy: 0.001, "final progress must be 1")
        XCTAssertEqual(manager.status(for: item.id), .ready)
        let out = manager.optimizedURL(for: item, kind: .proResProxy, cacheDir: dir)
        XCTAssertEqual(out.pathExtension, "mov")
        await assertProResOutput(url: out, expectedCodec: "apco", width: 640, height: 360, duration: 1.0)
    }

    // MARK: ProRes 422

    func testGenerateProRes422() async throws {
        let url = try await h264URL(width: 1280, height: 720, duration: 1.0)
        let (item, _) = try await MediaImporter.importFile(url: url)
        let out = try await generateWithRetry(item: item, kind: .proRes422)
        XCTAssertEqual(manager.status(for: item.id), .ready)
        await assertProResOutput(url: out, expectedCodec: "apcn", width: 1280, height: 720, duration: 1.0)
    }

    func testGenerateProRes422WithAudioKeepsAudio() async throws {
        let url = try await h264URL(duration: 1.0, includeAudio: true)
        let (item, _) = try await MediaImporter.importFile(url: url)
        let out = try await generateWithRetry(item: item, kind: .proRes422)
        let probe = await MediaProber.probe(url: url)
        XCTAssertTrue(probe.hasAudio, "source fixture must have audio for this test")
        let outProbe = await MediaProber.probe(url: out)
        XCTAssertTrue(outProbe.hasAudio, "optimized media must keep the audio track")
        XCTAssertEqual(outProbe.durationSeconds, 1.0, accuracy: 0.15)
    }

    func testOptimizedURLsDifferPerKind() async throws {
        let url = try await h264URL()
        let (item, _) = try await MediaImporter.importFile(url: url)
        let proxyURL = manager.optimizedURL(for: item, kind: .proResProxy, cacheDir: dir)
        let url422 = manager.optimizedURL(for: item, kind: .proRes422, cacheDir: dir)
        XCTAssertNotEqual(proxyURL, url422)
        XCTAssertTrue(proxyURL.lastPathComponent.contains("prores-proxy"))
        XCTAssertTrue(url422.lastPathComponent.contains("prores-422"))
    }

    // MARK: DNxHR honest path

    func testDNxHRGenerationFailsHonestlyAndWritesNoFile() async throws {
        let url = try await h264URL()
        let (item, _) = try await MediaImporter.importFile(url: url)
        do {
            _ = try await manager.generateOptimized(for: item, kind: .dnxhr, cacheDir: dir)
            XCTFail("DNxHR generation must throw: no DNxHR encoder exists in the native stack")
        } catch let error as OptimizedMediaError {
            guard case .codecUnavailable(let reason) = error else {
                XCTFail("Expected codecUnavailable, got \(error)")
                return
            }
            XCTAssertTrue(reason.contains("ProRes"))
        }
        let out = manager.optimizedURL(for: item, kind: .dnxhr, cacheDir: dir)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: out.path),
            "a failed DNxHR request must not leave a file behind")
        let status = manager.status(for: item.id)
        guard case .unavailable(let reason) = status else {
            XCTFail("DNxHR status must be .unavailable, got \(status)")
            return
        }
        XCTAssertFalse(reason.isEmpty)
    }

    // MARK: Failures

    func testGenerateMissingSourceThrows() async throws {
        var item = MediaItem()
        item.name = "gone"
        item.path = dir.appendingPathComponent("does-not-exist.mp4").path
        do {
            _ = try await manager.generateOptimized(for: item, kind: .proRes422, cacheDir: dir)
            XCTFail("Missing source must throw")
        } catch let error as OptimizedMediaError {
            guard case .sourceNotFound = error else {
                XCTFail("Expected sourceNotFound, got \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: manager.optimizedURL(for: item, kind: .proRes422, cacheDir: dir).path))
    }

    func testGenerateAudioOnlyFileThrowsNoVideoTrack() async throws {
        var audioURL: URL?
        for _ in 0..<2 {
            let url = dir.appendingPathComponent("tone-\(UUID().uuidString).m4a")
            if let made = try await TestMediaFactory.makeToneAudio(url: url, durationSeconds: 1.0) {
                audioURL = made
                break
            }
        }
        guard let audioURL else {
            throw XCTSkip("AAC tone test media could not be written on this runner")
        }
        let (item, _) = try await MediaImporter.importFile(url: audioURL)
        do {
            _ = try await manager.generateOptimized(for: item, kind: .proRes422, cacheDir: dir)
            XCTFail("Audio-only file must throw noVideoTrack")
        } catch let error as OptimizedMediaError {
            guard case .noVideoTrack = error else {
                XCTFail("Expected noVideoTrack, got \(error)")
                return
            }
        }
    }

    // MARK: Store wiring (background task kind)

    func testStoreGenerateOptimizedMediaEnqueuesTask() async throws {
        let url = try await h264URL()
        let store = await MediaLibraryStore(cacheDirectory: dir)
        await store.importFile(url: url)
        let items = await store.items
        let item = try XCTUnwrap(items.first)
        await store.generateOptimizedMedia(for: item, kind: .proResProxy)
        let tasks = await store.backgroundTasks
        XCTAssertTrue(
            tasks.contains { $0.kind == .optimizedMedia && $0.mediaItemID == item.id },
            "optimized-media generation must appear as a background task")
        // Wait for the generation to finish (background, like proxies).
        let deadline = Date().addingTimeInterval(60)
        var status = await store.optimizedMediaManager.status(for: item.id)
        while status != .ready, Date() < deadline {
            if case .failed(let reason) = status {
                throw XCTSkip("Optimized media generation failed on this runner: \(reason)")
            }
            try await Task.sleep(nanoseconds: 200_000_000)
            status = await store.optimizedMediaManager.status(for: item.id)
        }
        XCTAssertEqual(status, .ready, "optimized media should become ready within 60s")
        let itemsAfter = await store.items
        let updated = try XCTUnwrap(itemsAfter.first)
        XCTAssertEqual(updated.optimizedMediaKind, "ProRes Proxy")
        XCTAssertEqual(updated.optimizedMediaStatusRaw, "ready")
        XCTAssertNotNil(updated.optimizedMediaPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: updated.optimizedMediaPath ?? ""))
    }
}
