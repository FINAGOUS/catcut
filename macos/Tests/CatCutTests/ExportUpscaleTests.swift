import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import XCTest
@testable import CatCutKit

// MARK: - AI upscale at export tests (S8, §1.7-6)
//
// Lanczos is asserted on pixels (exact output dimensions, colour
// preserved); the AI path is asserted to fail honestly with the S6
// model-missing error; the real export is a short synthetic clip
// whose emitted dimensions are probed back from the file. A runner
// encoder stall turns the real-export test into XCTSkip, never a
// fake pass (same rule as the S4 export tests).

final class ExportUpscaleTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutS8UpscaleTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    // MARK: Helpers (s8- names; the S4 helpers are class-private there)

    private func s8VideoURL(width: Int = 320, height: Int = 180, duration: Double = 0.5) async throws -> URL {
        for attempt in 0..<2 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 60_000_000_000) }
            let url = dir.appendingPathComponent("s8up-\(width)x\(height)-\(UUID().uuidString).mp4")
            if let made = try await TestMediaFactory.makeVideo(
                url: url, codec: .h264,
                pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                width: width, height: height, durationSeconds: duration, includeAudio: false) {
                return made
            }
        }
        throw XCTSkip("H.264 test media could not be written on this runner")
    }

    private func s8DocumentForItem(_ item: MediaItem, duration: Double) throws -> TimelineDocument {
        var doc = TimelineDocument()
        doc.canvasWidth = 320
        doc.canvasHeight = 180
        doc.frameRate = 10
        var clip = S2Clip()
        clip.mediaId = item.id
        clip.name = item.name
        clip.track = 0
        clip.role = "dialogue"
        clip.durationSeconds = duration
        clip.inSeconds = 0
        clip.outSeconds = duration
        try doc.appendMain(clip)
        return doc
    }

    private func s8Context(document: TimelineDocument, items: [UUID: MediaItem]) -> Exporter.Context {
        Exporter.Context(document: document, mediaItems: items, proxyManager: ProxyManager(), cacheDir: dir)
    }

    private func s8ProbeVideo(url: URL) async throws -> (width: Int, height: Int, duration: Double) {
        let asset = AVAsset(url: url)
        let videoTrack = try await asset.loadTracks(withMediaType: .video).first
        let duration = try await asset.load(.duration).seconds
        guard let videoTrack else { return (0, 0, duration) }
        let size = try await videoTrack.load(.naturalSize)
        return (Int(size.width), Int(size.height), duration)
    }

    private func s8CountVideoFrames(url: URL) async throws -> Int {
        let asset = AVAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return 0 }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        reader.startReading()
        var count = 0
        while output.copyNextSampleBuffer() != nil { count += 1 }
        return count
    }

    private func s8TinyPreset() -> ExportPreset {
        ExportPreset(
            id: "s8-tiny", name: "S8 Tiny", width: 320, height: 180,
            frameRate: 10, codec: .h264, container: .mp4, bitrateTier: .recommended)
    }

    // MARK: Options

    func testUpscaleOptionsOutputSize() {
        XCTAssertEqual(ExportUpscaleOptions(scale: 2).outputSize(forWidth: 320, height: 180).width, 640)
        XCTAssertEqual(ExportUpscaleOptions(scale: 2).outputSize(forWidth: 320, height: 180).height, 360)
        XCTAssertEqual(ExportUpscaleOptions(scale: 1.5).outputSize(forWidth: 320, height: 180).width, 480)
        XCTAssertEqual(ExportUpscaleOptions(scale: 1.5).outputSize(forWidth: 320, height: 180).height, 270)
        XCTAssertEqual(ExportUpscaleOptions(scale: 4).outputSize(forWidth: 320, height: 180).width, 1280)
    }

    func testUpscaleOptionsValidation() {
        XCTAssertThrowsError(try ExportUpscaleOptions(scale: 1).validate(),
                             "1x is not an upscale")
        XCTAssertThrowsError(try ExportUpscaleOptions(scale: 0.5).validate())
        XCTAssertThrowsError(try ExportUpscaleOptions(scale: 5).validate())
        XCTAssertNoThrow(try ExportUpscaleOptions(scale: 2).validate())
        XCTAssertNoThrow(try ExportUpscaleOptions(scale: 4).validate())
        let out = dir.appendingPathComponent("upscale-validate.mp4")
        XCTAssertThrowsError(try ExportSettings(
            preset: s8TinyPreset(), outputURL: out,
            upscale: ExportUpscaleOptions(scale: 1)).validate(),
            "a 1x upscale option must fail export-settings validation")
        XCTAssertNoThrow(try ExportSettings(
            preset: s8TinyPreset(), outputURL: out,
            upscale: ExportUpscaleOptions(scale: 2)).validate())
    }

    // MARK: Lanczos pixels

    func testLanczosUpscaleDoublesDimensionsAndKeepsColour() throws {
        let red = solidRGBA(r: 255, g: 0, b: 0, width: 16, height: 12)
        let options = ExportUpscaleOptions(scale: 2, mode: .lanczos)
        let up = try ExportUpscaler.upscaleRGBA(red, width: 16, height: 12, options: options)
        XCTAssertEqual(up.count, 32 * 24 * 4, "2x upscale of 16x12 must be 32x24 RGBA")
        // Solid colour stays solid through Lanczos.
        XCTAssertEqual(Int(up[0]), 255)
        XCTAssertEqual(Int(up[1]), 0)
        XCTAssertEqual(Int(up[2]), 0)
        let image = try ExportUpscaler.upscaleFrame(
            ColorRender.cgImage(fromRGBA: red, width: 16, height: 12)!, options: options)
        XCTAssertEqual(image.width, 32)
        XCTAssertEqual(image.height, 24)
    }

    func testLanczosUpscalePreservesStepEdgeSides() throws {
        // Left half red, right half blue; after 2x the left edge pixel
        // must still be red and the right edge pixel still blue.
        let source = halfHalfImage(left: (1, 0, 0), right: (0, 0, 1), width: 32, height: 16)
        let options = ExportUpscaleOptions(scale: 2, mode: .lanczos)
        let upscaled = try ExportUpscaler.upscaleFrame(source, options: options)
        XCTAssertEqual(upscaled.width, 64)
        XCTAssertEqual(upscaled.height, 32)
        let bytes = pixelBytes(of: upscaled)
        XCTAssertEqual(pixel(bytes.bytes, width: bytes.width, x: 0, y: 16).r, 255,
                       "left edge must stay red after upscale")
        XCTAssertEqual(pixel(bytes.bytes, width: bytes.width, x: 63, y: 16).b, 255,
                       "right edge must stay blue after upscale")
    }

    // MARK: AI path — bundled model, real upscale (S10)

    func testAIModelUpscaleRunsWithBundledModel() throws {
        // S10: the Real-ESRGAN CoreML model is bundled. Skip loudly on
        // a machine where it cannot load (S4 precedent).
        guard SuperResolution.bundledModelAvailable else {
            throw XCTSkip("AI upscale model is not bundled in this build.")
        }
        let red = solidRGBA(r: 255, g: 0, b: 0, width: 8, height: 8)
        let ai = ExportUpscaleOptions(scale: 2, mode: .ai)
        do {
            let rgba = try ExportUpscaler.upscaleRGBA(red, width: 8, height: 8, options: ai)
            XCTAssertEqual(rgba.count, 16 * 16 * 4)
            let frame = try ExportUpscaler.upscaleFrame(
                ColorRender.cgImage(fromRGBA: red, width: 8, height: 8)!, options: ai)
            XCTAssertEqual(frame.width, 16)
            XCTAssertEqual(frame.height, 16)
            // The S6 engine entry point itself: same call, direct count.
            let direct = try ExportUpscaler.requestAIModelUpscale(
                rgba: red, width: 8, height: 8, targetWidth: 16, targetHeight: 16)
            XCTAssertEqual(direct.count, 16 * 16 * 4)
        } catch let error as AIAutomationError {
            throw XCTSkip("AI upscale model failed to load on this runner: \(error)")
        }
    }

    // MARK: Real synthetic exports

    func testRealExportUpscaleDoublesDimensions() async throws {
        let url = try await s8VideoURL(duration: 0.5)
        let item = try await MediaImporter.importFile(url: url).item
        let doc = try s8DocumentForItem(item, duration: 0.5)
        let outURL = dir.appendingPathComponent("upscale-2x.mp4")
        let settings = ExportSettings(
            preset: s8TinyPreset(), outputURL: outURL,
            mode: .videoOnly, includeChapters: false,
            upscale: ExportUpscaleOptions(scale: 2, mode: .lanczos))
        let report: ExportReport
        do {
            report = try await Exporter.export(
                context: s8Context(document: doc, items: [item.id: item]), settings: settings)
        } catch ExportError.encoderNotReady(let message) {
            throw XCTSkip("encoder stalled on this runner: \(message)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))
        let probe = try await s8ProbeVideo(url: outURL)
        XCTAssertEqual(probe.width, 640, "2x upscale of a 320-wide export must emit 640-wide video")
        XCTAssertEqual(probe.height, 360, "2x upscale of a 180-high export must emit 360-high video")
        XCTAssertEqual(probe.duration, 0.5, accuracy: 0.15)
        let frames = try await s8CountVideoFrames(url: outURL)
        XCTAssertEqual(frames, 5, "0.5 s at 10 fps must still emit 5 frames after upscale")
        XCTAssertEqual(report.upscaleScale, 2)
        XCTAssertGreaterThan(report.fileSizeBytes, 0)
    }

    func testRealExportAIModeRuns() async throws {
        // S10: AI mode now runs on the bundled model instead of
        // refusing up front.
        guard SuperResolution.bundledModelAvailable else {
            throw XCTSkip("AI upscale model is not bundled in this build.")
        }
        let url = try await s8VideoURL(duration: 0.5)
        let item = try await MediaImporter.importFile(url: url).item
        let doc = try s8DocumentForItem(item, duration: 0.5)
        let outURL = dir.appendingPathComponent("upscale-ai.mp4")
        let settings = ExportSettings(
            preset: s8TinyPreset(), outputURL: outURL,
            mode: .videoOnly, includeChapters: false,
            upscale: ExportUpscaleOptions(scale: 2, mode: .ai))
        let report: ExportReport
        do {
            report = try await Exporter.export(
                context: s8Context(document: doc, items: [item.id: item]), settings: settings)
        } catch ExportError.encoderNotReady(let message) {
            throw XCTSkip("encoder stalled on this runner: \(message)")
        } catch let error as AIAutomationError {
            throw XCTSkip("AI upscale model failed to load on this runner: \(error)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))
        XCTAssertGreaterThan(report.fileSizeBytes, 0)
        let probe = try await s8ProbeVideo(url: outURL)
        XCTAssertEqual(probe.width, 640, "2x AI upscale of a 320-wide export must emit 640-wide video")
        XCTAssertEqual(probe.height, 360, "2x AI upscale of a 180-high export must emit 360-high video")
    }
}
