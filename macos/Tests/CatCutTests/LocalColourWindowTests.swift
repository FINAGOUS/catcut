import CoreGraphics
import XCTest
@testable import CatCutKit

// MARK: - S8 trackable local colour windows (plan §1.3-2).
//
// Helpers reused from TimelineTests.swift (same target): solidImage,
// pixelBytes, pixel. The render tests drive `S3LayerPrepass` directly
// with a `SceneLayer` whose `sourceTimeSeconds` is the plan's time
// base, and assert the graded region moves with the tracked centre
// while pixels outside the window stay byte-identical.

final class LocalColourWindowTests: XCTestCase {

    private func brightWindow() -> LocalColourWindow {
        LocalColourWindow(
            name: "Lift", shape: .ellipse,
            size: CGSize(width: 0.4, height: 0.4),
            grade: AdvancedColor(brightness: 0.25),
            feather: 0.02, opacity: 1)
    }

    private func layerWithPlan(_ plan: LocalColourWindowPlan, sourceTime: Double) -> SceneLayer {
        let settings = ColorLayerSettings(localColourWindows: [plan])
        return SceneLayer(
            clipId: UUID(), mediaId: UUID(), sourceTimeSeconds: sourceTime,
            rect: CGRect(x: 0, y: 0, width: 1, height: 1),
            rotationDegrees: 0, opacity: 1, zIndex: 0, visible: true,
            transition: nil, adjustment: nil, color: settings, camera: nil,
            fromCompound: false)
    }

    // MARK: Tracking (SubjectTracker pattern)

    func testTrackerSmoothsWithFiveFrameMovingAverage() {
        let points = LocalColourWindowTracker.track(
            centres: [(0.2, 0.5), (0.22, 0.5), (0.24, 0.5)], frameRate: 10)
        XCTAssertEqual(points.count, 3)
        XCTAssertFalse(points[2].lost)
        XCTAssertEqual(points[2].x, 0.22, accuracy: 1e-9, "mean of 0.2/0.22/0.24")
        XCTAssertEqual(points[2].y, 0.5, accuracy: 1e-9)
    }

    func testTrackerClampsSpeedToPointSixPerSecond() {
        // One frame at 10 fps may move at most 0.6/10 = 0.06.
        let points = LocalColourWindowTracker.track(
            centres: [(0.2, 0.5), (0.9, 0.5)], frameRate: 10)
        XCTAssertEqual(points[1].x, 0.26, accuracy: 1e-9, "0.2 + 0.06 speed cap, not 0.55 mean")
    }

    func testTrackerHoldsOnLostAndNeverInvents() {
        let points = LocalColourWindowTracker.track(
            centres: [(0.3, 0.4), nil, nil], frameRate: 10)
        XCTAssertTrue(points[1].lost)
        XCTAssertTrue(points[2].lost)
        let plan = LocalColourWindowPlan(window: brightWindow(), frameRate: 10, points: points)
        XCTAssertNil(plan.centre(at: 0.1), "lost frame has no centre")
        XCTAssertNil(plan.centre(at: 0.2), "second lost frame still has no centre")
        let held = plan.centreHolding(at: 0.2)
        XCTAssertEqual(held?.x ?? -1, 0.3, accuracy: 1e-9, "lost frames hold the last found centre")
        XCTAssertEqual(held?.y ?? -1, 0.4, accuracy: 1e-9)
    }

    func testTrackerBeforeFirstDetectionHasNoCentreUnlessInitialGiven() {
        let points = LocalColourWindowTracker.track(centres: [nil, nil], frameRate: 10)
        let noInitial = LocalColourWindowPlan(window: brightWindow(), frameRate: 10, points: points)
        XCTAssertNil(noInitial.centreHolding(at: 0), "nothing found yet and no initial centre: no window")
        let withInitial = LocalColourWindowPlan(
            window: brightWindow(), frameRate: 10, points: points,
            initialCentre: CGPoint(x: 0.6, y: 0.6))
        XCTAssertEqual(withInitial.centreHolding(at: 0)?.x ?? -1, 0.6, accuracy: 1e-9)
        XCTAssertEqual(withInitial.centreHolding(at: 0)?.y ?? -1, 0.6, accuracy: 1e-9)
    }

    func testPlanRectFollowsHeldCentre() {
        let points = [
            TrackedWindowPoint(x: 0.3, y: 0.5, lost: false),
            TrackedWindowPoint(x: 0.3, y: 0.5, lost: true),
        ]
        let plan = LocalColourWindowPlan(window: brightWindow(), frameRate: 2, points: points)
        XCTAssertEqual(plan.rect(at: 0)?.minX ?? -1, 0.1, accuracy: 1e-9)
        XCTAssertEqual(plan.rect(at: 0.5)?.minX ?? -1, 0.1, accuracy: 1e-9, "lost frame holds the rect")
        XCTAssertEqual(plan.rect(at: 0.5)?.width ?? -1, 0.4, accuracy: 1e-9)
    }

    // MARK: Window shape / alpha

    func testWindowAlphaCentreOneFarZeroEdgeHalf() {
        let window = brightWindow()
        let centre = CGPoint(x: 0.5, y: 0.5)
        XCTAssertEqual(localWindowAlpha(window, centre: centre, at: CGPoint(x: 0.5, y: 0.5)), 1, accuracy: 1e-9)
        XCTAssertEqual(localWindowAlpha(window, centre: centre, at: CGPoint(x: 0.95, y: 0.5)), 0, accuracy: 1e-9)
        XCTAssertEqual(localWindowAlpha(window, centre: centre, at: CGPoint(x: 0.7, y: 0.5)), 0.5, accuracy: 1e-9,
                       "SDF edge is the 50% point, as in shapeMaskAlpha")
        let rectWindow = LocalColourWindow(name: "R", shape: .rect, size: CGSize(width: 0.4, height: 0.4),
                                           grade: AdvancedColor(), feather: 0)
        XCTAssertEqual(localWindowAlpha(rectWindow, centre: centre, at: CGPoint(x: 0.65, y: 0.65)), 1, accuracy: 1e-9)
        XCTAssertEqual(localWindowAlpha(rectWindow, centre: centre, at: CGPoint(x: 0.75, y: 0.5)), 0, accuracy: 1e-9)
    }

    // MARK: Local application

    func testWindowGradeAppliesLocallyOnly() {
        var rgba = ColorRender.solidRGBA(r: 128, g: 128, b: 128, width: 32, height: 32)
        applyLocalColourWindow(&rgba, width: 32, height: 32, window: brightWindow(), centre: CGPoint(x: 0.5, y: 0.5))
        let centre = (16 * 32 + 16) * 4
        XCTAssertGreaterThanOrEqual(Int(rgba[centre]), 185, "centre brightened by ~+0.25*255")
        let corner = 0
        XCTAssertEqual(Int(rgba[corner]), 128, "corner outside the window is untouched")
        XCTAssertEqual(Int(rgba[corner + 1]), 128)
        XCTAssertEqual(Int(rgba[corner + 2]), 128)
    }

    func testWindowOpacityZeroAppliesNothing() {
        var rgba = ColorRender.solidRGBA(r: 128, g: 128, b: 128, width: 8, height: 8)
        var window = brightWindow()
        window.opacity = 0
        applyLocalColourWindow(&rgba, width: 8, height: 8, window: window, centre: CGPoint(x: 0.5, y: 0.5))
        XCTAssertTrue(rgba.allSatisfy { $0 == 128 || $0 == 255 }, "opacity 0 leaves every pixel alone")
    }

    // MARK: Render pre-pass integration (shared preview/export path)

    func testPrepassWindowFollowsTrackedCentreAcrossSourceTimes() {
        let plan = LocalColourWindowPlan(
            window: brightWindow(), frameRate: 2,
            points: [
                TrackedWindowPoint(x: 0.25, y: 0.5, lost: false),
                TrackedWindowPoint(x: 0.75, y: 0.5, lost: false),
            ])
        let image = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 32, height: 32)
        let base = Int(ColorRender.rgbaBytes(of: image)!.bytes[(16 * 32 + 8) * 4])
        let atStart = S3LayerPrepass.process(image: image, layer: layerWithPlan(plan, sourceTime: 0), canvasSize: CGSize(width: 32, height: 32))
        let startBytes = ColorRender.rgbaBytes(of: atStart)!
        let leftStart = Int(startBytes.bytes[(16 * 32 + 8) * 4])
        let rightStart = Int(startBytes.bytes[(16 * 32 + 24) * 4])
        XCTAssertGreaterThanOrEqual(leftStart, base + 50, "window at 0.25 brightens the left pixel at t=0")
        XCTAssertEqual(rightStart, base, "right pixel outside the window at t=0 is untouched")
        let atLater = S3LayerPrepass.process(image: image, layer: layerWithPlan(plan, sourceTime: 0.5), canvasSize: CGSize(width: 32, height: 32))
        let laterBytes = ColorRender.rgbaBytes(of: atLater)!
        XCTAssertEqual(Int(laterBytes.bytes[(16 * 32 + 8) * 4]), base, "window moved away: left pixel back to original")
        XCTAssertGreaterThanOrEqual(Int(laterBytes.bytes[(16 * 32 + 24) * 4]), base + 50, "window at 0.75 brightens the right pixel at t=0.5")
    }

    func testPrepassWindowHoldsOnLostFrame() {
        let plan = LocalColourWindowPlan(
            window: brightWindow(), frameRate: 2,
            points: [
                TrackedWindowPoint(x: 0.25, y: 0.5, lost: false),
                TrackedWindowPoint(x: 0.25, y: 0.5, lost: true),
            ])
        let image = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 32, height: 32)
        let base = Int(ColorRender.rgbaBytes(of: image)!.bytes[(16 * 32 + 8) * 4])
        let out = S3LayerPrepass.process(image: image, layer: layerWithPlan(plan, sourceTime: 0.5), canvasSize: CGSize(width: 32, height: 32))
        let bytes = ColorRender.rgbaBytes(of: out)!
        XCTAssertGreaterThanOrEqual(Int(bytes.bytes[(16 * 32 + 8) * 4]), base + 50, "lost frame holds the window at its last centre")
    }

    func testPlanJSONRoundTripAndEmptyDecode() throws {
        let plan = LocalColourWindowPlan(
            window: brightWindow(), frameRate: 4,
            points: [TrackedWindowPoint(x: 0.3, y: 0.4, lost: false)],
            initialCentre: CGPoint(x: 0.3, y: 0.4))
        let data = try JSONEncoder().encode(plan)
        XCTAssertEqual(try JSONDecoder().decode(LocalColourWindowPlan.self, from: data), plan)
        // Old documents without the new fields still decode.
        let settings = try JSONDecoder().decode(ColorLayerSettings.self, from: Data("{}".utf8))
        XCTAssertNil(settings.localColourWindows)
        XCTAssertNil(settings.trackedBeauty)
        XCTAssertFalse(settings.hasWork)
    }
}
