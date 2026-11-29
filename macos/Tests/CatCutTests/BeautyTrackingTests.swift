import CoreGraphics
import CoreImage
import XCTest
@testable import CatCutKit

// MARK: - S8 beauty face tracking (plan §1.3-3).
//
// Helpers reused from TimelineTests.swift (same target): solidImage.
// The tracking logic is driven by synthetic rects headless; the real
// Vision detector is covered by two tests at the bottom — a solid
// frame must return no faces, and a hand-drawn figure is SKIPPED when
// Vision finds nobody in it (the honest S3 precedent: Vision does not
// see a drawn figure as a person, so that path is runner-dependent
// and is not faked as a pass).

final class BeautyTrackingTests: XCTestCase {

    private func checkerRGBA(width: Int, height: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v: UInt8 = (x + y) % 2 == 0 ? 0 : 255
                out.append(contentsOf: [v, v, v, 255])
            }
        }
        return out
    }

    private func layerWithTrackedBeauty(_ plan: TrackedBeautyPlan, sourceTime: Double) -> SceneLayer {
        let settings = ColorLayerSettings(
            beauty: BeautySettings(smoothing: 1, brightening: 0),
            trackedBeauty: plan)
        return SceneLayer(
            clipId: UUID(), mediaId: UUID(), sourceTimeSeconds: sourceTime,
            rect: CGRect(x: 0, y: 0, width: 1, height: 1),
            rotationDegrees: 0, opacity: 1, zIndex: 0, visible: true,
            transition: nil, adjustment: nil, color: settings, camera: nil,
            fromCompound: false)
    }

    // MARK: Tracking (SubjectTracker pattern)

    func testTrackerSmoothsCentreAndSize() {
        let rects: [FaceRect?] = [
            FaceRect(centre: CGPoint(x: 0.3, y: 0.5), size: CGSize(width: 0.2, height: 0.2)),
            FaceRect(centre: CGPoint(x: 0.32, y: 0.5), size: CGSize(width: 0.3, height: 0.3)),
            FaceRect(centre: CGPoint(x: 0.34, y: 0.5), size: CGSize(width: 0.4, height: 0.4)),
        ]
        let points = BeautyFaceTracker.track(rects: rects, frameRate: 10)
        XCTAssertEqual(points.count, 3)
        XCTAssertFalse(points[2].lost)
        XCTAssertEqual(points[2].rect.centre.x, 0.32, accuracy: 1e-9, "mean of 0.30/0.32/0.34")
        XCTAssertEqual(points[2].rect.width, 0.3, accuracy: 1e-9, "mean of 0.2/0.3/0.4")
    }

    func testTrackerClampsCentreSpeed() {
        let rects: [FaceRect?] = [
            FaceRect(centre: CGPoint(x: 0.2, y: 0.5), size: CGSize(width: 0.2, height: 0.2)),
            FaceRect(centre: CGPoint(x: 0.9, y: 0.5), size: CGSize(width: 0.2, height: 0.2)),
        ]
        let points = BeautyFaceTracker.track(rects: rects, frameRate: 10)
        XCTAssertEqual(points[1].rect.centre.x, 0.26, accuracy: 1e-9, "0.2 + 0.06 speed cap, not 0.55 mean")
        XCTAssertEqual(points[1].rect.width, 0.2, accuracy: 1e-9, "size is not speed-clamped")
    }

    func testTrackerHoldsLastRectOnLost() {
        let face = FaceRect(centre: CGPoint(x: 0.3, y: 0.4), size: CGSize(width: 0.2, height: 0.3))
        let plan = BeautyFaceTracker.plan(from: [face, nil, nil], frameRate: 10)
        XCTAssertNil(plan.rect(at: 0.1), "lost frame reports no rect")
        XCTAssertNil(plan.rect(at: 0.2), "second lost frame still reports no rect")
        let held = plan.rectHolding(at: 0.2)
        XCTAssertEqual(held?.centre.x ?? -1, 0.3, accuracy: 1e-9, "lost frames hold the last rect")
        XCTAssertEqual(held?.centre.y ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertEqual(held?.width ?? -1, 0.2, accuracy: 1e-9)
    }

    func testTrackerBeforeFirstDetectionHasNoRect() {
        let plan = BeautyFaceTracker.plan(from: [nil, nil], frameRate: 10)
        XCTAssertNil(plan.rect(at: 0))
        XCTAssertNil(plan.rectHolding(at: 0), "no face ever found: no mask, no beauty")
        XCTAssertNil(plan.mask(at: 0, width: 32, height: 32))
    }

    // MARK: Face mask

    func testBeautyMaskIsEllipseInsideFaceRect() {
        let rect = FaceRect(centre: CGPoint(x: 0.25, y: 0.5), size: CGSize(width: 0.4, height: 0.4))
        let mask = TrackedBeautyPlan.beautyMask(for: rect, width: 32, height: 32)
        XCTAssertEqual(mask.width, 32)
        XCTAssertTrue(mask.foundPerson)
        XCTAssertEqual(Double(mask.alpha[16 * 32 + 8]), 1, accuracy: 1e-6, "face centre is fully inside")
        XCTAssertEqual(Double(mask.alpha[16 * 32 + 28]), 0, accuracy: 1e-6, "far side is fully outside")
        XCTAssertEqual(Double(mask.alpha[0]), 0, accuracy: 1e-6, "corner is outside the face ellipse")
        // x=13 sits at d≈0.86 radii — inside the 0.8–1.0 feather ramp.
        let edge = Double(mask.alpha[16 * 32 + 13])
        XCTAssertGreaterThan(edge, 0)
        XCTAssertLessThan(edge, 1, "ellipse edge feathers instead of cutting hard")
    }

    func testBeautyAppliesOnlyInsideFaceMask() {
        // Checkerboard: smoothing must move interior pixels a lot.
        var rgba = checkerRGBA(width: 32, height: 32)
        let rect = FaceRect(centre: CGPoint(x: 0.25, y: 0.5), size: CGSize(width: 0.4, height: 0.4))
        let mask = TrackedBeautyPlan.beautyMask(for: rect, width: 32, height: 32)
        BufferOps.applyBeauty(&rgba, width: 32, height: 32, mask: mask, settings: BeautySettings(smoothing: 1, brightening: 0))
        let inside = (16 * 32 + 8) * 4
        XCTAssertGreaterThan(abs(Int(rgba[inside]) - 0), 50, "black checker pixel inside the face is blurred up")
        let outside = (16 * 32 + 28) * 4
        XCTAssertEqual(Int(rgba[outside]), 0, "pixel outside the face mask is untouched (its raw checker value is 0)")
        XCTAssertEqual(Int(rgba[0]), 0, "corner pixel outside the mask is untouched")
    }

    func testStaticDetectorBuildsPlan() async throws {
        let face = FaceRect(centre: CGPoint(x: 0.4, y: 0.5), size: CGSize(width: 0.3, height: 0.3))
        let detector = StaticFaceDetector(rects: [face])
        let frames = [solidImage(r: 0.5, g: 0.5, b: 0.5, width: 16, height: 16),
                      solidImage(r: 0.5, g: 0.5, b: 0.5, width: 16, height: 16)]
        let plan = try await BeautyFaceTracker.plan(from: detector, frames: frames, frameRate: 2)
        XCTAssertEqual(plan.points.count, 2)
        XCTAssertFalse(plan.points[0].lost)
        XCTAssertEqual(plan.rect(at: 0)?.centre.x ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertEqual(plan.rect(at: 0.5)?.centre.x ?? -1, 0.4, accuracy: 1e-9)
    }

    // MARK: Render pre-pass integration (shared preview/export path)

    func testPrepassBeautyFollowsFaceAcrossSourceTimes() {
        let plan = TrackedBeautyPlan(
            frameRate: 2,
            points: [
                TrackedFacePoint(rect: FaceRect(x: 0.05, y: 0.1, width: 0.4, height: 0.8), lost: false),
                TrackedFacePoint(rect: FaceRect(x: 0.55, y: 0.1, width: 0.4, height: 0.8), lost: false),
            ])
        let image = ColorRender.cgImage(fromRGBA: checkerRGBA(width: 32, height: 32), width: 32, height: 32)!
        let atStart = S3LayerPrepass.process(image: image, layer: layerWithTrackedBeauty(plan, sourceTime: 0), canvasSize: CGSize(width: 32, height: 32))
        let startBytes = ColorRender.rgbaBytes(of: atStart)!
        XCTAssertGreaterThan(abs(Int(startBytes.bytes[(16 * 32 + 8) * 4]) - 0), 50,
                             "face on the left at t=0: left checker pixel is smoothed")
        XCTAssertEqual(Int(startBytes.bytes[(16 * 32 + 28) * 4]), 0,
                       "right pixel outside the face at t=0 is untouched (its raw checker value is 0)")
        let atLater = S3LayerPrepass.process(image: image, layer: layerWithTrackedBeauty(plan, sourceTime: 0.5), canvasSize: CGSize(width: 32, height: 32))
        let laterBytes = ColorRender.rgbaBytes(of: atLater)!
        XCTAssertEqual(Int(laterBytes.bytes[(16 * 32 + 8) * 4]), 0,
                       "face moved right: left pixel is back to its raw checker value")
        XCTAssertGreaterThan(abs(Int(laterBytes.bytes[(16 * 32 + 28) * 4]) - 0), 50,
                             "face on the right at t=0.5: right checker pixel is smoothed up from 0")
    }

    func testPrepassBeautyHoldsOnLostFrame() {
        let face = FaceRect(x: 0.05, y: 0.1, width: 0.4, height: 0.8)
        let plan = TrackedBeautyPlan(
            frameRate: 2,
            points: [
                TrackedFacePoint(rect: face, lost: false),
                TrackedFacePoint(rect: face, lost: true),
            ])
        let image = ColorRender.cgImage(fromRGBA: checkerRGBA(width: 32, height: 32), width: 32, height: 32)!
        let out = S3LayerPrepass.process(image: image, layer: layerWithTrackedBeauty(plan, sourceTime: 0.5), canvasSize: CGSize(width: 32, height: 32))
        let bytes = ColorRender.rgbaBytes(of: out)!
        XCTAssertGreaterThan(abs(Int(bytes.bytes[(16 * 32 + 8) * 4]) - 0), 50,
                             "lost frame holds the last face rect, so beauty still applies there")
    }

    func testPrepassBeautyWithNoFaceEverFoundChangesNothing() {
        let plan = BeautyFaceTracker.plan(from: [nil, nil], frameRate: 2)
        let image = ColorRender.cgImage(fromRGBA: checkerRGBA(width: 32, height: 32), width: 32, height: 32)!
        let out = S3LayerPrepass.process(image: image, layer: layerWithTrackedBeauty(plan, sourceTime: 0), canvasSize: CGSize(width: 32, height: 32))
        let bytes = ColorRender.rgbaBytes(of: out)!
        XCTAssertEqual(Int(bytes.bytes[(16 * 32 + 8) * 4]), 0, "no face found: beauty must not invent a mask")
        XCTAssertEqual(Int(bytes.bytes[(16 * 32 + 28) * 4]), 0)
    }

    func testTrackedBeautyPlanJSONRoundTrip() throws {
        let plan = BeautyFaceTracker.plan(
            from: [FaceRect(centre: CGPoint(x: 0.3, y: 0.4), size: CGSize(width: 0.2, height: 0.3)), nil],
            frameRate: 4, settings: BeautySettings(smoothing: 0.8, brightening: 0.2))
        let data = try JSONEncoder().encode(plan)
        XCTAssertEqual(try JSONDecoder().decode(TrackedBeautyPlan.self, from: data), plan)
    }

    // MARK: Real Vision path (runner-dependent, honestly reported)

    func testVisionDetectorFindsNoFaceInSolidFrame() async throws {
        let detector = VisionFaceDetector()
        let image = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 64, height: 64)
        let faces = try await detector.detectFaces(in: image)
        XCTAssertTrue(faces.isEmpty, "Vision must find no face in a solid-colour frame")
    }

    func testVisionDetectorOnDrawnFigureIsRunnerDependent() async throws {
        // A hand-drawn face (the S3 synthetic-figure precedent): Vision
        // does not reliably see a drawn figure as a person. Skip rather
        // than fake a pass when it finds nobody.
        let width = 128, height = 128
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue)!
        context.setFillColor(CGColor(red: 0.9, green: 0.8, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.95, green: 0.75, blue: 0.6, alpha: 1))
        context.fillEllipse(in: CGRect(x: 34, y: 24, width: 60, height: 80))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fillEllipse(in: CGRect(x: 50, y: 50, width: 8, height: 8))
        context.fillEllipse(in: CGRect(x: 70, y: 50, width: 8, height: 8))
        guard let image = context.makeImage() else { return XCTFail("could not draw the test figure") }
        let faces = try await VisionFaceDetector().detectFaces(in: image)
        guard let face = faces.first else {
            throw XCTSkip("Vision found no face in the drawn figure on this runner — real-face detection needs a real photo (runner-dependent, not faked)")
        }
        XCTAssertGreaterThan(face.width, 0)
        XCTAssertLessThanOrEqual(face.x + face.width, 1.0001)
        XCTAssertLessThanOrEqual(face.y + face.height, 1.0001)
    }
}
