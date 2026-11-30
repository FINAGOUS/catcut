import Foundation
import XCTest
@testable import CatCutKit

// MARK: - S10 bundled content (FIX 5)
//
// Every bundled .cube file parses, matches the grade it was baked
// from (checked at exact grid nodes, so no interpolation tolerance
// is involved), and is listed in the BundledLUTs manifest; every
// exposed preset list covers exactly what its engine supports; the
// demo clips are present and non-trivial. Pure model/file code —
// no GPU, no encoder, no app launch.

// Deterministic grid probes: (r, g, b) node coordinates in a 17^3 grid
// (doubled for 33^3). Covers corners, primaries, secondaries, greys
// and mixed hues so every HSL zone / wheel / curve gets exercised.
private let s10ProbeNodes17: [(Int, Int, Int)] = [
    (0, 0, 0), (16, 16, 16), (16, 0, 0), (0, 16, 0), (0, 0, 16),
    (16, 16, 0), (16, 0, 16), (0, 16, 16), (8, 8, 8), (16, 8, 0),
    (8, 16, 0), (0, 8, 16), (12, 4, 4), (4, 12, 4), (4, 4, 12),
    (16, 12, 8), (8, 4, 12), (12, 12, 4), (4, 8, 8), (8, 12, 16),
    (16, 4, 12), (12, 16, 8),
]

final class S10ContentTests: XCTestCase {

    // MARK: - Bundled LUT files

    func testBundledLUTFilesExistAndParse() throws {
        XCTAssertEqual(BundledLUTs.files.count, 26,
                       "12 presets x 2 grid sizes + identity x 2")
        for file in BundledLUTs.files {
            let url = BundledLUTs.url(for: file)
            XCTAssertNotNil(url, "bundled LUT missing from bundle: \(file.resourceName).cube")
            let lut = try BundledLUTs.load(file)
            XCTAssertEqual(lut.size, file.size, file.resourceName)
            XCTAssertEqual(lut.data.count, file.size * file.size * file.size * 3,
                           file.resourceName)
            XCTAssertTrue(lut.data.allSatisfy { $0 >= 0 && $0 <= 1 }, file.resourceName)
        }
    }

    func testBundledLUTManifestCounts() {
        XCTAssertEqual(BundledLUTs.files.filter { $0.size == 17 }.count, 13)
        XCTAssertEqual(BundledLUTs.files.filter { $0.size == 33 }.count, 13)
        for preset in FilterPresets.all {
            let sizes = BundledLUTs.files
                .filter { $0.presetId == preset.id }.map { $0.size }.sorted()
            XCTAssertEqual(sizes, [17, 33], "preset \(preset.id) must have both grid sizes")
        }
        let identity = BundledLUTs.files.filter { $0.presetId == nil }
        XCTAssertEqual(identity.map { $0.size }.sorted(), [17, 33])
        XCTAssertEqual(identity.map { $0.resourceName }.sorted(),
                       ["identity", "identity-33"])
    }

    /// Exact-node check: a parsed .cube node's value must equal the
    /// Swift grade math at that exact grid coordinate (%.6f rounding
    /// only, so 2e-4 is generous). Any drift between the baked file
    /// and the preset it claims to be fails here.
    func testBundledLUTNodesMatchGrade() throws {
        for file in BundledLUTs.files {
            let lut = try BundledLUTs.load(file)
            let scale = file.size == 33 ? 2 : 1
            let d = Double(file.size - 1)
            var maxNodeError = 0.0
            var maxDiffFromIdentity = 0.0
            for (r17, g17, b17) in s10ProbeNodes17 {
                let ri = r17 * scale, gi = g17 * scale, bi = b17 * scale
                let flat = ((bi * file.size + gi) * file.size + ri) * 3
                let node = (lut.data[flat], lut.data[flat + 1], lut.data[flat + 2])
                let coord = (Double(ri) / d, Double(gi) / d, Double(bi) / d)
                let expected: (Double, Double, Double)
                if let id = file.presetId, let preset = FilterPresets.preset(id: id) {
                    expected = try applyAdvancedColor(preset.grade, r: coord.0, g: coord.1, b: coord.2)
                } else {
                    expected = coord
                }
                maxNodeError = max(maxNodeError,
                                   abs(node.0 - expected.0),
                                   abs(node.1 - expected.1),
                                   abs(node.2 - expected.2))
                maxDiffFromIdentity = max(maxDiffFromIdentity,
                                          abs(node.0 - coord.0),
                                          abs(node.1 - coord.1),
                                          abs(node.2 - coord.2))
            }
            XCTAssertLessThanOrEqual(maxNodeError, 2e-4,
                                     "baked LUT does not match its grade: \(file.resourceName)")
            if file.presetId != nil {
                XCTAssertGreaterThan(maxDiffFromIdentity, 0.05,
                                     "preset LUT is (near-)identity: \(file.resourceName)")
            } else {
                XCTAssertLessThanOrEqual(maxDiffFromIdentity, 1e-6,
                                         "identity LUT is not identity: \(file.resourceName)")
            }
        }
    }

    func testBundledLibraryLoads() throws {
        let library = try BundledLUTs.bundledLibrary()
        XCTAssertEqual(library.entries.count, 26)
        XCTAssertTrue(library.categories.contains("Neutral"))
        for preset in FilterPresets.all {
            XCTAssertTrue(library.categories.contains(preset.category), preset.category)
            XCTAssertNotNil(library.search(preset.name).first, preset.name)
        }
        // Every bundled entry parses and renders a thumbnail strip.
        for entry in library.entries {
            let pixels = try library.thumbnailPixels(for: entry)
            XCTAssertEqual(pixels.count, 64 * 16 * 4, entry.name)
        }
    }

    // MARK: - Filter preset library

    func testFilterPresetLibrary() throws {
        XCTAssertEqual(FilterPresets.all.count, 12)
        XCTAssertEqual(FilterPresets.categories,
                       ["Warm", "Cool", "Black & White", "Nature", "Film", "Bold", "Portrait"])
        XCTAssertEqual(FilterPresets.presets(in: "Warm").count, 2)
        XCTAssertEqual(FilterPresets.presets(in: "Cool").count, 3)
        for preset in FilterPresets.all {
            // Runtime thumbnail from the preset parameters (no bundled image).
            let pixels = try preset.thumbnailPixels()
            XCTAssertEqual(pixels.count, 64 * 16 * 4, preset.id)
            // The baked LUT agrees with the grade math off-node too
            // (trilinear interpolation on a 17^3 grid, generous bound).
            let lut = try preset.bakedLUT(size: 17)
            let exact = try applyAdvancedColor(preset.grade, r: 0.3, g: 0.6, b: 0.9)
            let sampled = lut.sample(r: 0.3, g: 0.6, b: 0.9)
            XCTAssertLessThan(abs(sampled.r - exact.r), 0.06, preset.id)
            XCTAssertLessThan(abs(sampled.g - exact.g), 0.06, preset.id)
            XCTAssertLessThan(abs(sampled.b - exact.b), 0.06, preset.id)
        }
    }

    // MARK: - Transition presets

    func testTransitionPresetsCoverAllKinds() {
        XCTAssertEqual(TransitionPresets.all.count, TransitionKind.allCases.count)
        XCTAssertEqual(Set(TransitionPresets.all.map { $0.kind }),
                       Set(TransitionKind.allCases),
                       "every engine transition kind must have a selectable preset")
        for preset in TransitionPresets.all {
            XCTAssertFalse(preset.displayName.isEmpty, preset.kind.rawValue)
            XCTAssertFalse(preset.category.isEmpty, preset.kind.rawValue)
            XCTAssertFalse(preset.blurb.isEmpty, preset.kind.rawValue)
            XCTAssertGreaterThan(preset.defaultDurationSeconds, 0)
            XCTAssertLessThanOrEqual(preset.defaultDurationSeconds, 1.5)
            XCTAssertEqual(TransitionPresets.preset(for: preset.kind)?.kind, preset.kind)
            // The preset builds a real timeline transition, and the
            // evaluator produces sane blends at both ends.
            let transition = TransitionPresets.makeTransition(
                preset, from: UUID(), to: UUID())
            XCTAssertEqual(transition.kind, preset.kind)
            XCTAssertEqual(transition.durationSeconds, preset.defaultDurationSeconds)
            let start = TransitionEvaluator.blend(kind: preset.kind, progress: 0)
            let end = TransitionEvaluator.blend(kind: preset.kind, progress: 1)
            for blend in [start, end] {
                XCTAssertTrue((0...1).contains(blend.fromOpacity), preset.kind.rawValue)
                XCTAssertTrue((0...1).contains(blend.toOpacity), preset.kind.rawValue)
                XCTAssertTrue((0...1).contains(blend.dipOpacity), preset.kind.rawValue)
            }
        }
        XCTAssertEqual(TransitionPresets.categories,
                       ["Dissolve", "Fade", "Wipe", "Motion", "Shape"])
    }

    // MARK: - Title templates

    func testTitleTemplates() {
        XCTAssertEqual(TextStylePresets.all.count, 14, "10 original + 4 S10 styles")
        XCTAssertEqual(TextStylePresets.titleTemplates.count,
                       TextStylePresets.all.count)
        XCTAssertEqual(TextStylePresets.templateRolesList,
                       ["Title", "Lower third", "Caption", "Banner", "Karaoke"])
        XCTAssertEqual(TextStylePresets.templates(forRole: "Title").count, 6)
        XCTAssertEqual(TextStylePresets.templates(forRole: "Banner").count, 2)
        XCTAssertEqual(TextStylePresets.templates(forRole: "Karaoke").count, 1)
        for template in TextStylePresets.titleTemplates {
            // Every template resolves to a real style the engine can apply.
            XCTAssertEqual(TextStylePresets.preset(id: template.style.id)?.id,
                           template.style.id)
            XCTAssertFalse(template.role.isEmpty)
            XCTAssertGreaterThan(template.suggestedDurationSeconds, 0)
            let line = template.style.assStyleLine()
            XCTAssertTrue(line.hasPrefix("Style: CatCut_\(template.style.id),"),
                          template.style.id)
        }
        // The four S10 styles are combinations of existing parameters only.
        for id in ["title-card", "top-banner", "quote-italic", "caption-bold"] {
            XCTAssertNotNil(TextStylePresets.preset(id: id), id)
        }
    }

    // MARK: - Audio presets (engine data exists; no fake presets invented)

    func testAudioTypePresetsExistAndApply() {
        // AudioType lives in AudioEngine.swift (out of S10 scope); the
        // four one-click presets are real engine data, already picked
        // in the audio panel. Voice-change has parameters only — no
        // named voice presets exist, so none are claimed here.
        XCTAssertEqual(AudioType.allCases.count, 4)
        let names = AudioType.allCases.map { $0.displayName }
        XCTAssertEqual(Set(names).count, 4)
        var samples: [Float] = []
        for i in 0..<4800 {
            samples.append(Float(0.5 * sin(2 * Double.pi * 440 * Double(i) / 48000)))
        }
        for type in AudioType.allCases {
            let preset = type.preset()
            XCTAssertTrue(preset.loudnessTargetLufs.isFinite, type.rawValue)
            XCTAssertTrue((-30...(-10)).contains(preset.loudnessTargetLufs), type.rawValue)
            XCTAssertTrue(preset.eq.bands.allSatisfy { $0.frequency > 0 }, type.rawValue)
            XCTAssertTrue(preset.compressor.thresholdDb < 0, type.rawValue)
            let out = preset.apply(to: samples, sampleRate: 48000)
            XCTAssertEqual(out.count, samples.count, type.rawValue)
            XCTAssertTrue(out.allSatisfy { $0.isFinite }, type.rawValue)
        }
    }

    // MARK: - Demo media

    func testDemoMediaBundled() throws {
        XCTAssertEqual(BundledLUTs.demoMediaFiles,
                       ["demo-color-bars", "demo-test-pattern"])
        for name in BundledLUTs.demoMediaFiles {
            let url = BundledLUTs.demoMediaURL(named: name)
            XCTAssertNotNil(url, "bundled demo media missing: \(name).mp4")
            guard let url else { continue }
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            XCTAssertGreaterThan(size, 50_000, "\(name).mp4 is suspiciously small")
        }
    }
}
