import CoreGraphics
import XCTest
@testable import CatCutKit

// MARK: - S9c colour last mile: preset selector, local colour windows,
// beauty tracking (plan §1.3, UI wiring onto the S8 engines).
//
// Helpers reused from TimelineTests.swift (same target): solidImage.
// The pre-pass tests drive `S3LayerPrepass` with
// the settings the panel view model exports, so they prove the panel
// state actually reaches the shared preview/export path. All
// assertions are quantitative: grade values, pixel deltas, plan
// centres, state transitions.

final class S9ColorTests: XCTestCase {

    private func layerWithSettings(_ settings: ColorLayerSettings, sourceTime: Double) -> SceneLayer {
        SceneLayer(
            clipId: UUID(), mediaId: UUID(), sourceTimeSeconds: sourceTime,
            rect: CGRect(x: 0, y: 0, width: 1, height: 1),
            rotationDegrees: 0, opacity: 1, zIndex: 0, visible: true,
            transition: nil, adjustment: nil, color: settings, camera: nil,
            fromCompound: false)
    }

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

    /// A detector that waits until `resume()` is called, so the test
    /// can observe the `.detecting` state mid-flight.
    private final class GatedFaceDetector: FaceDetector {
        var faces: [FaceRect]
        private var continuation: CheckedContinuation<[FaceRect], Never>?

        init(faces: [FaceRect]) { self.faces = faces }

        func detectFaces(in image: CGImage) async throws -> [FaceRect] {
            await withCheckedContinuation { (cont: CheckedContinuation<[FaceRect], Never>) in
                self.continuation = cont
            }
        }

        func resume() {
            guard let cont = continuation else { return }
            continuation = nil
            cont.resume(returning: faces)
        }
    }

    // MARK: (8) Filter preset selector

    func testPresetSelectorListsAllTwelveGroupedByCategory() {
        let model = ColorPanelViewModel()
        let categories = model.filterPresetCategories
        XCTAssertEqual(categories.count, 7, "Warm, Cool, Black & White, Nature, Film, Bold, Portrait")
        XCTAssertEqual(FilterPresets.categories, categories)
        XCTAssertEqual(FilterPresets.presets(in: "Warm").map(\.id), ["ember-warm", "golden-hour"])
        XCTAssertEqual(FilterPresets.presets(in: "Cool").count, 3)
        XCTAssertEqual(FilterPresets.presets(in: "Black & White").count, 2)
        XCTAssertEqual(FilterPresets.presets(in: "Bold").count, 2)
        var listed = 0
        for category in categories {
            let presets = model.filterPresets(in: category)
            XCTAssertFalse(presets.isEmpty, "\(category) must list at least one preset")
            XCTAssertTrue(presets.allSatisfy { $0.category == category }, "no preset leaks into the wrong group")
            listed += presets.count
        }
        XCTAssertEqual(listed, 12, "the groups cover all twelve presets")
        XCTAssertEqual(Set(FilterPresets.all.map(\.id)).count, 12, "preset ids are unique")
        XCTAssertEqual(model.filterPresets(in: "No such category").count, 0)
    }

    func testSelectingEachPresetChangesHeldGrade() throws {
        var seenGrades = Set<String>()
        for preset in FilterPresets.all {
            let model = ColorPanelViewModel()
            XCTAssertTrue(model.grade.isIdentity, "fresh panel grade is identity")
            model.applyFilterPreset(preset)
            XCTAssertEqual(model.grade, preset.grade, "\(preset.id): the held grade must be the preset grade")
            XCTAssertEqual(model.selectedFilterPreset?.id, preset.id, "\(preset.id): the selector must show it active")
            XCTAssertFalse(model.grade.isIdentity, "\(preset.id) must not be the identity grade")
            let data = try JSONEncoder().encode(model.grade)
            seenGrades.insert(String(decoding: data, as: UTF8.self))
        }
        XCTAssertEqual(seenGrades.count, 12, "all 12 presets hold a different grade")
    }

    func testPresetSelectorSwitchesActivePresetAndClearKeepsGrade() {
        let model = ColorPanelViewModel()
        model.applyFilterPreset(FilterPresets.preset(id: "noir-mono")!)
        XCTAssertEqual(model.selectedFilterPreset?.name, "Noir Mono")
        XCTAssertEqual(model.grade.saturation, 0, accuracy: 1e-9)
        model.applyFilterPreset(FilterPresets.preset(id: "vivid-market")!)
        XCTAssertEqual(model.selectedFilterPreset?.id, "vivid-market")
        XCTAssertEqual(model.grade.saturation, 1.35, accuracy: 1e-9)
        XCTAssertEqual(model.grade.contrast, 1.18, accuracy: 1e-9)
        model.clearSelectedFilterPreset()
        XCTAssertNil(model.selectedFilterPreset, "clearing the marker removes the active highlight")
        XCTAssertEqual(model.grade.saturation, 1.35, accuracy: 1e-9, "clearing the marker keeps the grade")
    }

    // MARK: (9) Local colour windows

    func testAddWindowPersistsAndCentreIsInsideFrame() {
        let model = ColorPanelViewModel()
        let plan = model.addLocalColourWindow(name: "Lift", shape: .ellipse, centre: CGPoint(x: 0.3, y: 0.4))
        XCTAssertEqual(model.localColourWindowPlans.count, 1, "the window persists on the panel")
        XCTAssertEqual(model.selectedWindowID, plan.window.id, "a new window becomes the selected one")
        XCTAssertEqual(plan.window.name, "Lift")
        XCTAssertEqual(plan.window.shape, .ellipse)
        let centre = plan.centre(at: 0)
        XCTAssertEqual(centre?.x ?? -1, 0.3, accuracy: 1e-9)
        XCTAssertEqual(centre?.y ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertEqual(plan.centre(at: 100)?.x ?? -1, 0.3, accuracy: 1e-9, "a placed plan holds its centre")
        guard let rect = plan.rect(at: 0) else { return XCTFail("placed window must have a rect") }
        XCTAssertEqual(rect.minX, 0.1, accuracy: 1e-9)
        XCTAssertEqual(rect.minY, 0.2, accuracy: 1e-9)
        XCTAssertEqual(rect.width, 0.4, accuracy: 1e-9)
        XCTAssertEqual(rect.height, 0.4, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(rect.minX, 0)
        XCTAssertLessThanOrEqual(rect.maxX, 1)
        XCTAssertGreaterThanOrEqual(rect.minY, 0)
        XCTAssertLessThanOrEqual(rect.maxY, 1)
        XCTAssertEqual(model.colorLayerSettings().localColourWindows?.count, 1, "the export carries the window")
        // A blank name falls back to a numbered default, never "".
        let unnamed = model.addLocalColourWindow(name: "   ", shape: .rect, centre: CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(unnamed.window.name, "Window 2")
    }

    func testPlacedPlanFactory() {
        let window = LocalColourWindow(name: "P", shape: .rect, size: CGSize(width: 0.2, height: 0.3))
        let plan = LocalColourWindowPlan.placed(window: window, centre: CGPoint(x: 0.6, y: 0.7), frameRate: 30)
        XCTAssertEqual(plan.centre(at: 0)?.x ?? -1, 0.6, accuracy: 1e-9)
        XCTAssertEqual(plan.centre(at: 100)?.y ?? -1, 0.7, accuracy: 1e-9)
        XCTAssertEqual(plan.rect(at: 0)?.width ?? -1, 0.2, accuracy: 1e-9)
        XCTAssertEqual(plan.rect(at: 0)?.height ?? -1, 0.3, accuracy: 1e-9)
        XCTAssertEqual(plan.frameRate, 30, accuracy: 1e-9)
    }

    func testAddedWindowGradeIsVisibleAndPrepassAppliesItLocally() {
        let model = ColorPanelViewModel()
        _ = model.addLocalColourWindow(name: "Lift", shape: .ellipse, centre: CGPoint(x: 0.5, y: 0.5))
        let settings = model.colorLayerSettings()
        guard let window = settings.localColourWindows?.first?.window else {
            return XCTFail("export must carry the window")
        }
        XCTAssertFalse(window.grade.isIdentity, "a fresh window must visibly change pixels (identity grades are skipped by the render path)")
        XCTAssertEqual(window.grade.brightness, 0.25, accuracy: 1e-9, "default lift when the panel grade is identity")
        XCTAssertTrue(settings.hasWork)
        let image = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 32, height: 32)
        guard let baseBytes = ColorRender.rgbaBytes(of: image) else { return XCTFail("could not read base pixels") }
        let base = Int(baseBytes.bytes[(16 * 32 + 16) * 4])
        let out = S3LayerPrepass.process(image: image, layer: layerWithSettings(settings, sourceTime: 0), canvasSize: CGSize(width: 32, height: 32))
        guard let outBytes = ColorRender.rgbaBytes(of: out) else { return XCTFail("could not read output pixels") }
        XCTAssertGreaterThanOrEqual(Int(outBytes.bytes[(16 * 32 + 16) * 4]), base + 50, "centre pixel inside the window is brightened")
        XCTAssertEqual(Int(outBytes.bytes[0]), base, "corner pixel outside the window is untouched")
    }

    func testDeleteWindowRemovesItAndClearsSelection() {
        let model = ColorPanelViewModel()
        let first = model.addLocalColourWindow(name: "A", shape: .ellipse, centre: CGPoint(x: 0.3, y: 0.3))
        let second = model.addLocalColourWindow(name: "B", shape: .rect, centre: CGPoint(x: 0.7, y: 0.7))
        XCTAssertEqual(model.localColourWindowPlans.count, 2)
        XCTAssertEqual(model.selectedWindowID, second.window.id)
        model.removeLocalColourWindow(id: second.window.id)
        XCTAssertEqual(model.localColourWindowPlans.count, 1)
        XCTAssertEqual(model.localColourWindowPlans.first?.window.id, first.window.id)
        XCTAssertNil(model.selectedWindowID, "removing the selected window clears the selection")
        model.removeLocalColourWindow(id: first.window.id)
        XCTAssertTrue(model.localColourWindowPlans.isEmpty)
        XCTAssertNil(model.colorLayerSettings().localColourWindows, "no windows left: the export carries none")
        XCTAssertFalse(model.colorLayerSettings().hasWork)
        model.removeLocalColourWindow(id: UUID())
        XCTAssertTrue(model.localColourWindowPlans.isEmpty, "deleting an unknown id is a no-op")
    }

    func testMoveSelectedWindowAndApplyCurrentGrade() {
        let model = ColorPanelViewModel()
        model.moveSelectedWindow(to: CGPoint(x: 0.9, y: 0.9))
        XCTAssertTrue(model.localColourWindowPlans.isEmpty, "moving with nothing selected is a no-op")
        _ = model.addLocalColourWindow(name: "Lift", shape: .ellipse, centre: CGPoint(x: 0.3, y: 0.4))
        model.moveSelectedWindow(to: CGPoint(x: 0.7, y: 0.2))
        XCTAssertEqual(model.selectedWindowPlan?.centre(at: 0)?.x ?? -1, 0.7, accuracy: 1e-9)
        XCTAssertEqual(model.selectedWindowPlan?.centre(at: 0)?.y ?? -1, 0.2, accuracy: 1e-9)
        XCTAssertEqual(model.selectedWindowPlan?.rect(at: 0)?.minX ?? -1, 0.5, accuracy: 1e-9)
        let ember = FilterPresets.preset(id: "ember-warm")!
        model.applyFilterPreset(ember)
        model.applyCurrentGradeToSelectedWindow()
        XCTAssertEqual(model.selectedWindowPlan?.window.grade, ember.grade, "the window takes the panel grade")
    }

    func testSetWindowOpacityClamps() {
        let model = ColorPanelViewModel()
        let plan = model.addLocalColourWindow(name: "Lift", shape: .ellipse, centre: CGPoint(x: 0.5, y: 0.5))
        model.setWindowOpacity(id: plan.window.id, opacity: 2)
        XCTAssertEqual(model.selectedWindowPlan?.window.opacity ?? -1, 1, accuracy: 1e-9)
        model.setWindowOpacity(id: plan.window.id, opacity: -0.5)
        XCTAssertEqual(model.selectedWindowPlan?.window.opacity ?? -1, 0, accuracy: 1e-9)
        model.setWindowOpacity(id: plan.window.id, opacity: 0.4)
        XCTAssertEqual(model.selectedWindowPlan?.window.opacity ?? -1, 0.4, accuracy: 1e-9)
        model.setWindowOpacity(id: UUID(), opacity: 0.1)
        XCTAssertEqual(model.selectedWindowPlan?.window.opacity ?? -1, 0.4, accuracy: 1e-9, "unknown id is a no-op")
    }

    func testFreshModelExportsNoWork() {
        let model = ColorPanelViewModel()
        XCTAssertTrue(model.grade.isIdentity)
        XCTAssertTrue(model.localColourWindowPlans.isEmpty)
        XCTAssertNil(model.trackedBeauty)
        let settings = model.colorLayerSettings()
        XCTAssertNil(settings.localColourWindows)
        XCTAssertNil(settings.trackedBeauty)
        XCTAssertNil(settings.beauty)
        XCTAssertFalse(settings.hasWork)
    }

    // MARK: (10) Beauty tracking

    func testFaceDetectionFoundBuildsTrackedPlan() async {
        let model = ColorPanelViewModel()
        XCTAssertEqual(model.beautyDetectionState, .idle)
        XCTAssertEqual(model.beautyDetectionStatusText, "Face detection not run yet.")
        let face = FaceRect(centre: CGPoint(x: 0.4, y: 0.5), size: CGSize(width: 0.3, height: 0.3))
        let image = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 16, height: 16)
        await model.detectFaces(on: image, detector: StaticFaceDetector(rects: [face]))
        XCTAssertEqual(model.beautyDetectionState, .found(count: 1))
        XCTAssertEqual(model.detectedFaces.count, 1)
        XCTAssertEqual(model.detectedFaces.first?.centre.x ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertEqual(model.detectedFaces.first?.centre.y ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(model.beautyDetectionStatusText, "1 face found — beauty follows the largest face.")
        guard let plan = model.trackedBeauty else { return XCTFail("a found face must build a plan") }
        XCTAssertEqual(plan.rect(at: 0)?.centre.x ?? -1, 0.4, accuracy: 1e-9, "plan rect follows the detected rect")
        XCTAssertEqual(plan.rect(at: 0)?.centre.y ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(plan.rect(at: 10)?.centre.x ?? -1, 0.4, accuracy: 1e-9, "single-frame plan holds the rect")
        XCTAssertEqual(plan.rect(at: 0)?.width ?? -1, 0.3, accuracy: 1e-9)
        let settings = model.colorLayerSettings()
        XCTAssertNotNil(settings.trackedBeauty, "the export carries the tracked plan")
        XCTAssertNotNil(settings.beauty, "the export carries beauty settings with the plan")
        XCTAssertTrue(settings.hasWork)
    }

    func testFaceDetectionFollowsLargestFaceAndCountsAll() async {
        let model = ColorPanelViewModel()
        let small = FaceRect(centre: CGPoint(x: 0.2, y: 0.2), size: CGSize(width: 0.1, height: 0.1))
        let large = FaceRect(centre: CGPoint(x: 0.6, y: 0.5), size: CGSize(width: 0.4, height: 0.4))
        let image = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 16, height: 16)
        await model.detectFaces(on: image, detector: StaticFaceDetector(rects: [small, large]))
        XCTAssertEqual(model.beautyDetectionState, .found(count: 2), "both faces are reported")
        XCTAssertEqual(model.detectedFaces.count, 2)
        XCTAssertEqual(model.trackedBeauty?.rect(at: 0)?.centre.x ?? -1, 0.6, accuracy: 1e-9, "the plan follows the largest face")
        XCTAssertEqual(model.beautyDetectionStatusText, "2 faces found — beauty follows the largest face.")
    }

    func testFaceDetectionNoneFoundIsHonestAndAppliesNothing() async {
        let model = ColorPanelViewModel()
        let image = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 16, height: 16)
        await model.detectFaces(on: image, detector: StaticFaceDetector(rects: []))
        XCTAssertEqual(model.beautyDetectionState, .noneFound, "an empty detection is a real result, not an error")
        XCTAssertTrue(model.detectedFaces.isEmpty, "no rects are invented")
        XCTAssertNil(model.trackedBeauty, "no face: no plan")
        XCTAssertEqual(model.beautyDetectionStatusText, "No face detected in this frame — beauty is not applied.")
        let settings = model.colorLayerSettings()
        XCTAssertNil(settings.trackedBeauty)
        XCTAssertNil(settings.beauty)
        XCTAssertFalse(settings.hasWork)
        // The pre-pass with those settings returns the frame unchanged.
        let frame = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 32, height: 32)
        guard let before = ColorRender.rgbaBytes(of: frame) else { return XCTFail("could not read base pixels") }
        let out = S3LayerPrepass.process(image: frame, layer: layerWithSettings(settings, sourceTime: 0), canvasSize: CGSize(width: 32, height: 32))
        guard let after = ColorRender.rgbaBytes(of: out) else { return XCTFail("could not read output pixels") }
        XCTAssertEqual(after.bytes, before.bytes, "no face found: the frame is byte-identical")
    }

    func testFaceDetectionShowsDetectingState() async {
        let model = ColorPanelViewModel()
        let face = FaceRect(centre: CGPoint(x: 0.4, y: 0.5), size: CGSize(width: 0.3, height: 0.3))
        let gated = GatedFaceDetector(faces: [face])
        let image = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 16, height: 16)
        let task = Task { await model.detectFaces(on: image, detector: gated) }
        var sawDetecting = false
        for _ in 0..<500 {
            if model.beautyDetectionState == .detecting { sawDetecting = true; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(sawDetecting, "state must pass through .detecting while the detector is gated")
        guard sawDetecting else { return }
        gated.resume()
        await task.value
        XCTAssertEqual(model.beautyDetectionState, .found(count: 1), "idle → detecting → found(count)")
    }

    func testBeautyPlanAppliesOnlyInsideTrackedFaceViaPrepass() async {
        let model = ColorPanelViewModel()
        model.beautySettings = BeautySettings(smoothing: 1, brightening: 0)
        let face = FaceRect(centre: CGPoint(x: 0.25, y: 0.5), size: CGSize(width: 0.4, height: 0.4))
        let frame = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 16, height: 16)
        await model.detectFaces(on: frame, detector: StaticFaceDetector(rects: [face]))
        XCTAssertEqual(model.beautyDetectionState, .found(count: 1))
        let settings = model.colorLayerSettings()
        guard let image = ColorRender.cgImage(fromRGBA: checkerRGBA(width: 32, height: 32), width: 32, height: 32) else {
            return XCTFail("could not build the checker frame")
        }
        let out = S3LayerPrepass.process(image: image, layer: layerWithSettings(settings, sourceTime: 0), canvasSize: CGSize(width: 32, height: 32))
        guard let bytes = ColorRender.rgbaBytes(of: out) else { return XCTFail("could not read output pixels") }
        let inside = (16 * 32 + 8) * 4
        XCTAssertGreaterThan(abs(Int(bytes.bytes[inside]) - 0), 50, "black checker pixel inside the tracked face is blurred up")
        let outside = (16 * 32 + 28) * 4
        XCTAssertEqual(Int(bytes.bytes[outside]), 0, "pixel outside the tracked face mask is untouched")
        XCTAssertEqual(Int(bytes.bytes[0]), 0, "corner pixel outside the mask is untouched")
    }

    func testDetectFacesOnCurrentFrameUsesVisionAndHonoursNoFrame() async {
        let model = ColorPanelViewModel()
        await model.detectFacesOnCurrentFrame()
        XCTAssertEqual(model.beautyDetectionState, .idle, "no frame loaded: detection must not run")
        XCTAssertNil(model.trackedBeauty)
        model.currentFrame = solidImage(r: 0.5, g: 0.5, b: 0.5, width: 64, height: 64)
        await model.detectFacesOnCurrentFrame()
        XCTAssertEqual(model.beautyDetectionState, .noneFound, "Vision on a solid frame finds nobody — honest empty result")
        XCTAssertTrue(model.detectedFaces.isEmpty)
    }

    func testClearBeautyPlan() async {
        let model = ColorPanelViewModel()
        let face = FaceRect(centre: CGPoint(x: 0.4, y: 0.5), size: CGSize(width: 0.3, height: 0.3))
        await model.detectFaces(on: solidImage(r: 0.5, g: 0.5, b: 0.5, width: 16, height: 16), detector: StaticFaceDetector(rects: [face]))
        XCTAssertEqual(model.beautyDetectionState, .found(count: 1))
        model.clearBeautyPlan()
        XCTAssertNil(model.trackedBeauty)
        XCTAssertTrue(model.detectedFaces.isEmpty)
        XCTAssertEqual(model.beautyDetectionState, .idle)
        XCTAssertNil(model.colorLayerSettings().trackedBeauty)
    }
}
