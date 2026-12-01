import AVFoundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CatCutKit

/// S10 media-library tests: the library always exists (never a "not
/// ready" state), video import works end to end, still images import
/// via ImageIO with a thumbnail and no proxy, and an imported still
/// inserts into the timeline. Pure store/model checks — no window —
/// so they run on CI.
@MainActor
final class S10MediaLibraryTests: XCTestCase {

    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("S10MediaLibrary-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    // MARK: - The library always exists

    func testDockingManagerCreatesUsableLibrary() {
        let docking = DockingManager(
            userDefaults: UserDefaults(suiteName: "S10MediaLibraryTests-\(UUID().uuidString)")!)
        XCTAssertTrue(docking.mediaLibrary.items.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: docking.mediaLibrary.cacheDirectory.path))
    }

    func testStoreStartsEmpty() {
        let store = MediaLibraryStore(cacheDirectory: dir)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.thumbnails.isEmpty)
    }

    // MARK: - Video import

    func testVideoImportAddsItemWithProbe() async throws {
        let url = try await makeVideo()
        let store = MediaLibraryStore(cacheDirectory: dir)
        await store.importFile(url: url)
        XCTAssertEqual(store.items.count, 1)
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.kind, .video)
        XCTAssertEqual(item.durationSeconds ?? -1, 2.0, accuracy: 0.1)
        XCTAssertEqual(item.width, 1280)
        XCTAssertEqual(item.height, 720)
    }

    // MARK: - Still image import

    func testImageImportAddsStillWithDefaultDuration() async throws {
        let url = try makePNG(name: "still.png", width: 64, height: 48)
        let store = MediaLibraryStore(cacheDirectory: dir)
        await store.importFile(url: url)
        XCTAssertEqual(store.items.count, 1)
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.kind, .image)
        XCTAssertEqual(item.durationSeconds, MediaImporter.defaultStillDurationSeconds)
        XCTAssertEqual(item.width, 64)
        XCTAssertEqual(item.height, 48)
    }

    func testImageImportProducesThumbnailAndNoProxy() async throws {
        let url = try makePNG(name: "thumb.png", width: 64, height: 48)
        let store = MediaLibraryStore(cacheDirectory: dir)
        await store.importFile(url: url)
        let item = try XCTUnwrap(store.items.first)
        // Thumbnail generation runs in the background; wait for it.
        let deadline = Date().addingTimeInterval(10)
        while store.thumbnails[item.id] == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNotNil(store.thumbnails[item.id], "Still image must get a thumbnail")
        XCTAssertEqual(store.proxyStatus[item.id], .notStarted,
                       "Stills need no proxy")
    }

    func testImageInsertsIntoTimeline() async throws {
        let url = try makePNG(name: "insert.png", width: 64, height: 48)
        let store = MediaLibraryStore(cacheDirectory: dir)
        await store.importFile(url: url)
        let item = try XCTUnwrap(store.items.first)
        let timeline = TimelineViewModel()
        timeline.insertMediaItem(item)
        XCTAssertNil(timeline.lastError)
        XCTAssertEqual(timeline.document.mainStoryline.count, 1)
        XCTAssertEqual(timeline.document.mainStoryline[0].mediaId, item.id)
        XCTAssertEqual(timeline.document.mainStoryline[0].durationSeconds,
                       MediaImporter.defaultStillDurationSeconds, accuracy: 1e-9)
    }

    func testCorruptImageIsRejected() throws {
        let url = dir.appendingPathComponent("broken.png")
        try "not an image".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try MediaImporter.importStillImage(url: url)) { error in
            guard case ImportFailure.corruptFile = error else {
                return XCTFail("Expected .corruptFile, got \(error)")
            }
        }
    }

    func testStillImageDecodesToPixelBuffer() async throws {
        let url = try makePNG(name: "decode.png", width: 32, height: 24)
        let decoded = try await VideoDecoder(url: url).frame(at: 0)
        XCTAssertEqual(CVPixelBufferGetWidth(decoded.pixelBuffer), 32)
        XCTAssertEqual(CVPixelBufferGetHeight(decoded.pixelBuffer), 24)
        XCTAssertEqual(decoded.pathUsed, .softwareAVFoundation)
    }

    // MARK: - Helpers

    private func makeVideo() async throws -> URL {
        for _ in 0..<2 {
            let url = dir.appendingPathComponent("h264-\(UUID().uuidString).mp4")
            if let made = try await TestMediaFactory.makeVideo(
                url: url, codec: .h264,
                pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                width: 1280, height: 720, durationSeconds: 2.0) {
                return made
            }
        }
        throw XCTSkip("H.264 test media could not be written on this runner")
    }

    private func makePNG(name: String, width: Int, height: Int) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw XCTSkip("Could not create test image context")
        }
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else {
            throw XCTSkip("Could not render test image")
        }
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw XCTSkip("Could not create PNG destination")
        }
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination), "PNG write must succeed")
        return url
    }
}
