import AVFoundation
import CoreMedia
import CoreVideo
import XCTest
@testable import CatCutKit

// MARK: - Frame interpolation at export tests (S8, §1.7-5)
//
// Plan math is asserted exactly (frame counts, bracketing pairs,
// blend factors); the real export is a short synthetic clip whose
// emitted frame count and duration are probed back from the file.
// A runner encoder stall turns the real-export tests into XCTSkip,
// never a fake pass (same rule as the S4 export tests).

final class ExportInterpolationTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutS8InterpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    // MARK: Helpers (s8- names; the S4 helpers are class-private there)

    private func s8VideoURL(width: Int = 320, height: Int = 180, duration: Double = 1.0) async throws -> URL {
        for attempt in 0..<2 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 60_000_000_000) }
            let url = dir.appendingPathComponent("s8-\(width)x\(height)-\(UUID().uuidString).mp4")
            if let made = try await TestMediaFactory.makeVideo(
                url: url, codec: .h264,
                pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                width: width, height: height, durationSeconds: duration, includeAudio: false) {
                return made
            }
        }
        throw XCTSkip("H.264 test media could not be written on this runner")
    }

    private func s8DocumentForItem(_ item: MediaItem, duration: Double, frameRate: Double = 10) throws -> TimelineDocument {
        var doc = TimelineDocument()
        doc.canvasWidth = 320
        doc.canvasHeight = 180
        doc.frameRate = frameRate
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

    private func s8TinyPreset(frameRate: Double = 10) -> ExportPreset {
        ExportPreset(
            id: "s8-tiny", name: "S8 Tiny", width: 320, height: 180,
            frameRate: frameRate, codec: .h264, container: .mp4, bitrateTier: .recommended)
    }

    // MARK: Plan math

    func testPlanOutputFrameCount10To20() {
        let plan = ExportInterpolationPlan(durationSeconds: 1.0, sourceFps: 10, targetFps: 20)
        XCTAssertEqual(plan.sourceFrameCount, 10, "1 s at 10 fps = 10 source frames")
        XCTAssertEqual(plan.outputFrameCount, 20, "1 s at 20 fps = 20 output frames")
        XCTAssertEqual(plan.outputTimes().count, 20)
        XCTAssertEqual(plan.outputTimes().first ?? -1, 0, accuracy: 1e-9)
        XCTAssertEqual(plan.outputTimes().last ?? -1, 0.95, accuracy: 1e-9)
    }

    func testPlanSourcePairs10To20() {
        let plan = ExportInterpolationPlan(durationSeconds: 1.0, sourceFps: 10, targetFps: 20)
        // Output frame 0 lands exactly on source frame 0.
        let first = plan.sourcePair(forOutputFrame: 0)
        XCTAssertEqual(first.t0, 0, accuracy: 1e-9)
        XCTAssertEqual(first.t1, 0.1, accuracy: 1e-9)
        XCTAssertEqual(first.alpha, 0, accuracy: 1e-9)
        XCTAssertFalse(plan.isInterpolated(outputFrameIndex: 0))
        // Output frame 1 is exactly halfway between source frames 0 and 1.
        let second = plan.sourcePair(forOutputFrame: 1)
        XCTAssertEqual(second.t0, 0, accuracy: 1e-9)
        XCTAssertEqual(second.t1, 0.1, accuracy: 1e-9)
        XCTAssertEqual(second.alpha, 0.5, accuracy: 1e-9)
        XCTAssertTrue(plan.isInterpolated(outputFrameIndex: 1))
        // Output frame 19 is halfway past the last source frame: the
        // second time clamps to the last frame, so it is a hold, not a blend.
        let last = plan.sourcePair(forOutputFrame: 19)
        XCTAssertEqual(last.t0, 0.9, accuracy: 1e-9)
        XCTAssertEqual(last.t1, 0.9, accuracy: 1e-9)
        XCTAssertEqual(last.alpha, 0.5, accuracy: 1e-9)
        XCTAssertFalse(plan.isInterpolated(outputFrameIndex: 19))
        // 9 genuine blends: odd output frames 1, 3, …, 17.
        XCTAssertEqual(plan.interpolatedFrameCount, 9)
    }

    func testPlan24To60() {
        let plan = ExportInterpolationPlan(durationSeconds: 1.0, sourceFps: 24, targetFps: 60)
        XCTAssertEqual(plan.sourceFrameCount, 24)
        XCTAssertEqual(plan.outputFrameCount, 60)
        // Output frame 5 lands exactly on source frame 2 (5/60 * 24 = 2.0).
        XCTAssertEqual(plan.sourcePair(forOutputFrame: 5).alpha, 0, accuracy: 1e-9)
        XCTAssertFalse(plan.isInterpolated(outputFrameIndex: 5))
        // Output frame 7 sits at 2.8 source frames.
        let seventh = plan.sourcePair(forOutputFrame: 7)
        XCTAssertEqual(seventh.t0, 2.0 / 24.0, accuracy: 1e-9)
        XCTAssertEqual(seventh.alpha, 0.8, accuracy: 1e-9)
        XCTAssertTrue(plan.isInterpolated(outputFrameIndex: 7))
        // Output frames 58 and 59 both sit past the last source frame
        // (source position 23.2 and 23.6 of 24 frames), so both hold
        // the last frame and are not blends.
        XCTAssertFalse(plan.isInterpolated(outputFrameIndex: 58))
        XCTAssertFalse(plan.isInterpolated(outputFrameIndex: 59))
        // 60 outputs − 12 on-boundary (every 5th) − 2 held last-frame outputs = 46 blends.
        XCTAssertEqual(plan.interpolatedFrameCount, 46)
    }

    func testPlanValidationRejectsAtOrBelowSourceRate() {
        XCTAssertThrowsError(try ExportInterpolationPlan.validate(targetFps: 30, sourceFps: 30),
                             "interpolating to the source rate emits no new frames")
        XCTAssertThrowsError(try ExportInterpolationPlan.validate(targetFps: 10, sourceFps: 30),
                             "interpolating down must be rejected, not silently ignored")
        XCTAssertThrowsError(try ExportInterpolationPlan.validate(targetFps: 0, sourceFps: 30))
        XCTAssertThrowsError(try ExportInterpolationPlan.validate(targetFps: 121, sourceFps: 30))
        XCTAssertNoThrow(try ExportInterpolationPlan.validate(targetFps: 60, sourceFps: 30))
    }

    func testSettingsValidationRejectsBadInterpolationTarget() {
        let out = dir.appendingPathComponent("interp-validate.mp4")
        XCTAssertThrowsError(try ExportSettings(
            preset: .bilibili, outputURL: out, interpolationTargetFps: 30).validate(),
            "target 30 fps on a 30 fps preset must fail validation")
        XCTAssertNoThrow(try ExportSettings(
            preset: .bilibili, outputURL: out, interpolationTargetFps: 60).validate())
    }

    // MARK: Pixel-level blend

    func testInterpolateFramesMidBlendIsGenuineBlend() {
        let red = solidRGBA(r: 255, g: 0, b: 0, width: 8, height: 8)
        let blue = solidRGBA(r: 0, g: 0, b: 255, width: 8, height: 8)
        let mid = ExportFrameInterpolator.interpolateFrames(a: red, b: blue, width: 8, height: 8, alpha: 0.5)
        XCTAssertEqual(mid.count, 8 * 8 * 4)
        // Centre pixel is a genuine blend, not either side.
        XCTAssertTrue((110...145).contains(Int(mid[0])), "red channel \(mid[0]) is not a mid blend")
        XCTAssertTrue((110...145).contains(Int(mid[2])), "blue channel \(mid[2]) is not a mid blend")
        // Endpoints are exact.
        XCTAssertEqual(ExportFrameInterpolator.interpolateFrames(a: red, b: blue, width: 8, height: 8, alpha: 0), red)
        XCTAssertEqual(ExportFrameInterpolator.interpolateFrames(a: red, b: blue, width: 8, height: 8, alpha: 1), blue)
    }

    // MARK: Shared-path frame rendering (no encoder)

    func testRenderOutputFrameReturnsCanvasSizedImage() async throws {
        let url = try await s8VideoURL(duration: 1.0)
        let (item, _) = try await MediaImporter.importFile(url: url)
        let doc = try s8DocumentForItem(item, duration: 1.0)
        // On a source boundary: the source frame itself, canvas-sized.
        let onBoundary = await ExportFrameInterpolator.renderOutputFrame(
            document: doc, at: 0.0, sourceFps: 10, targetFps: 20,
            canvasSize: CGSize(width: 320, height: 180),
            mediaItems: [item.id: item], proxyManager: ProxyManager(), cacheDir: dir)
        XCTAssertNotNil(onBoundary, "boundary frame must render")
        XCTAssertEqual(onBoundary?.width, 320)
        XCTAssertEqual(onBoundary?.height, 180)
        // Halfway between source frames 0 and 1: a blended frame, still canvas-sized.
        let blended = await ExportFrameInterpolator.renderOutputFrame(
            document: doc, at: 0.05, sourceFps: 10, targetFps: 20,
            canvasSize: CGSize(width: 320, height: 180),
            mediaItems: [item.id: item], proxyManager: ProxyManager(), cacheDir: dir)
        XCTAssertNotNil(blended, "interpolated frame must render")
        XCTAssertEqual(blended?.width, 320)
        XCTAssertEqual(blended?.height, 180)
    }

    // MARK: Real synthetic export — frame count / duration at target fps

    func testRealExportInterpolatedFrameCount() async throws {
        let url = try await s8VideoURL(duration: 1.0)
        let item = try await MediaImporter.importFile(url: url).item
        let doc = try s8DocumentForItem(item, duration: 1.0)
        let outURL = dir.appendingPathComponent("interp-20fps.mp4")
        let settings = ExportSettings(
            preset: s8TinyPreset(frameRate: 10), outputURL: outURL,
            mode: .videoOnly, includeChapters: false, interpolationTargetFps: 20)
        let report: ExportReport
        do {
            report = try await Exporter.export(
                context: s8Context(document: doc, items: [item.id: item]), settings: settings)
        } catch ExportError.encoderNotReady(let message) {
            throw XCTSkip("encoder stalled on this runner: \(message)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))
        let probe = try await s8ProbeVideo(url: outURL)
        XCTAssertEqual(probe.width, 320, "interpolation must not change the frame size")
        XCTAssertEqual(probe.height, 180)
        XCTAssertEqual(probe.duration, 1.0, accuracy: 0.15,
                       "interpolation changes the frame count, not the duration")
        let frames = try await s8CountVideoFrames(url: outURL)
        XCTAssertEqual(frames, 20, "1 s at target 20 fps must emit exactly 20 frames (was 10 at source 10 fps)")
        XCTAssertEqual(report.interpolatedFrames, 9,
                       "9 of the 20 emitted frames must be genuine blends (odd frames 1…17)")
        XCTAssertEqual(report.durationSeconds, 1.0, accuracy: 1e-9)
        XCTAssertGreaterThan(report.fileSizeBytes, 0)
    }
}
