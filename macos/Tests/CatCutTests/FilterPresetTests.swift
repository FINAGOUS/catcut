import CoreGraphics
import XCTest
@testable import CatCutKit

// MARK: - S8 filter presets x12 (plan §1.3-1): quantitative assertions only.
//
// Helpers reused from ColorTests.swift (same target): rgbaBuffer.
// Probe frames: a skin-tone frame and a green frame, so HSL-zone
// presets that only move one hue family still have to show a pixel
// change on at least one of them.

final class FilterPresetTests: XCTestCase {

    private func meanAndMaxDiff(before: [UInt8], after: [UInt8]) -> (mean: Double, max: Int) {
        var total = 0, maxDiff = 0, count = 0
        for i in stride(from: 0, to: before.count, by: 4) {
            for c in 0..<3 {
                let d = abs(Int(before[i + c]) - Int(after[i + c]))
                total += d
                maxDiff = max(maxDiff, d)
                count += 1
            }
        }
        return (count == 0 ? 0 : Double(total) / Double(count), maxDiff)
    }

    private func lutDiff(for preset: FilterPreset, frame: [UInt8]) throws -> (mean: Double, max: Int) {
        let lut = try preset.bakedLUT(size: 17)
        var out = frame
        BufferOps.applyLUT(lut, to: &out)
        return meanAndMaxDiff(before: frame, after: out)
    }

    func testTwelvePresetsExistWithUniqueIdsAndNames() {
        XCTAssertEqual(FilterPresets.all.count, 12, "exactly twelve filter presets")
        XCTAssertEqual(Set(FilterPresets.all.map(\.id)).count, 12, "preset ids are unique")
        XCTAssertEqual(Set(FilterPresets.all.map(\.name)).count, 12, "preset names are unique")
        XCTAssertFalse(FilterPresets.all.contains { $0.name.isEmpty || $0.category.isEmpty })
        for preset in FilterPresets.all {
            XCTAssertFalse(preset.grade.isIdentity, "\(preset.id) must not be the identity grade")
        }
        XCTAssertNil(FilterPresets.preset(id: "does-not-exist"))
        XCTAssertEqual(FilterPresets.preset(id: "noir-mono")?.name, "Noir Mono")
    }

    func testPresetParameterValues() {
        let noir = FilterPresets.preset(id: "noir-mono")!
        XCTAssertEqual(noir.grade.saturation, 0, accuracy: 1e-9, "noir drains all saturation")
        XCTAssertEqual(noir.grade.contrast, 1.25, accuracy: 1e-9)
        let ember = FilterPresets.preset(id: "ember-warm")!
        XCTAssertEqual(ember.grade.whiteBalance.temperature, 0.45, accuracy: 1e-9)
        XCTAssertEqual(ember.grade.saturation, 1.15, accuracy: 1e-9)
        let glacier = FilterPresets.preset(id: "glacier-cool")!
        XCTAssertEqual(glacier.grade.whiteBalance.temperature, -0.5, accuracy: 1e-9)
        let fade = FilterPresets.preset(id: "soft-fade")!
        XCTAssertEqual(fade.grade.contrast, 0.82, accuracy: 1e-9)
        XCTAssertEqual(fade.grade.curves.master[0].y, 0.08, accuracy: 1e-9, "fade lifts black")
        let crimson = FilterPresets.preset(id: "crimson-punch")!
        XCTAssertEqual(crimson.grade.hslZones.first?.hue, .red)
        XCTAssertEqual(crimson.grade.hslZones.first?.saturation ?? -1, 1.5, accuracy: 1e-9)
        let silver = FilterPresets.preset(id: "silver-frost")!
        XCTAssertEqual(silver.grade.saturation, 0.55, accuracy: 1e-9)
        let vivid = FilterPresets.preset(id: "vivid-market")!
        XCTAssertEqual(vivid.grade.saturation, 1.35, accuracy: 1e-9)
        XCTAssertEqual(vivid.grade.contrast, 1.18, accuracy: 1e-9)
    }

    func testEveryPresetChangesPixelsOnATestFrame() throws {
        let skin = rgbaBuffer(r: 150, g: 110, b: 80, width: 16, height: 16)
        let green = rgbaBuffer(r: 60, g: 140, b: 70, width: 16, height: 16)
        for preset in FilterPresets.all {
            let onSkin = try lutDiff(for: preset, frame: skin)
            let onGreen = try lutDiff(for: preset, frame: green)
            let mean = max(onSkin.mean, onGreen.mean)
            let maxDiff = max(onSkin.max, onGreen.max)
            XCTAssertGreaterThan(mean, 1.0, "\(preset.id): mean pixel change \(mean) is not measurable")
            XCTAssertGreaterThan(maxDiff, 3, "\(preset.id): max pixel change \(maxDiff) is not measurable")
        }
    }

    func testBakedLUTMatchesDirectGrade() throws {
        for preset in FilterPresets.all {
            let lut = try preset.bakedLUT(size: 17)
            let direct = try applyAdvancedColor(preset.grade, r: 0.6, g: 0.4, b: 0.3)
            let baked = lut.sample(r: 0.6, g: 0.4, b: 0.3)
            XCTAssertEqual(baked.r, direct.r, accuracy: 0.03, "\(preset.id) LUT r drifts from grade")
            XCTAssertEqual(baked.g, direct.g, accuracy: 0.03, "\(preset.id) LUT g drifts from grade")
            XCTAssertEqual(baked.b, direct.b, accuracy: 0.03, "\(preset.id) LUT b drifts from grade")
        }
    }

    func testApplyPresetReplacesGradeButPreservesOtherSettings() {
        let preset = FilterPresets.preset(id: "golden-hour")!
        let mask = ShapeMask(kind: .circle, center: CGPoint(x: 0.5, y: 0.5), size: CGSize(width: 0.4, height: 0.4))
        let before = ColorLayerSettings(grade: AdvancedColor(brightness: 0.5), shapeMask: mask, beauty: BeautySettings(smoothing: 0.7))
        let after = FilterPresets.apply(preset, to: before)
        XCTAssertEqual(after.grade, preset.grade, "preset grade replaces the old grade")
        XCTAssertEqual(after.shapeMask, mask, "shape mask survives the preset")
        XCTAssertEqual(after.beauty, BeautySettings(smoothing: 0.7), "beauty settings survive the preset")
        XCTAssertNotEqual(after.grade.brightness, 0.5, "the old brightness is gone")
    }

    func testPresetJSONRoundTrip() throws {
        let preset = FilterPresets.preset(id: "teal-dusk")!
        let data = try JSONEncoder().encode(preset)
        let back = try JSONDecoder().decode(FilterPreset.self, from: data)
        XCTAssertEqual(back, preset)
    }

    func testPanelViewModelAppliesFilterPreset() {
        let model = ColorPanelViewModel()
        let preset = FilterPresets.preset(id: "noir-mono")!
        model.applyFilterPreset(preset)
        XCTAssertEqual(model.grade, preset.grade)
        XCTAssertEqual(model.selectedFilterPreset?.id, "noir-mono")
    }
}
