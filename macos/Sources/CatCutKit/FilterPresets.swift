// MARK: - Filter presets x12 (S8, plan §1.3-1)
//
// Twelve named filter presets as parameter sets over the existing
// grade model (`AdvancedColor`: brightness / contrast / saturation /
// white-balance temperature / HSL zones / colour wheels / curves).
// Own names, own values — no preset copied from any other editor.
// A preset IS its grade: applying it replaces the clip's grade, and
// its LUT form is the grade baked by `buildColorLUT` (the render
// path already bakes the grade into one 3D LUT, so preset and LUT
// are the same numbers, not two diverging copies).
// Every preset is non-identity and moves at least one probe pixel
// measurably; see FilterPresetTests.

import CoreGraphics
import Foundation

/// One named filter preset: an id, a display name, a category, and
/// the grade parameter set it applies.
public struct FilterPreset: Codable, Equatable {
    public var id: String
    public var name: String
    public var category: String
    public var blurb: String
    public var grade: AdvancedColor

    public init(id: String, name: String, category: String, blurb: String, grade: AdvancedColor) {
        self.id = id
        self.name = name
        self.category = category
        self.blurb = blurb
        self.grade = grade
    }

    /// The preset as a baked 3D LUT (the form the renderer uses).
    public func bakedLUT(size: Int = 17) throws -> CubeLUT {
        try buildColorLUT(grade, size: size)
    }

    /// Hover thumbnail: the preset's baked LUT applied to a small
    /// hue-sweep test strip — the same strip
    /// `LUTLibrary.thumbnailPixels` uses, so preset and LUT thumbnails
    /// agree. Rendered at runtime from the preset parameters; no
    /// bundled images.
    public func thumbnailPixels(width: Int = 64, height: Int = 16) throws -> [UInt8] {
        let lut = try bakedLUT()
        var out: [UInt8] = []
        out.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let h = Double(x) / Double(max(1, width - 1)) * 360
                let l = 0.25 + 0.5 * Double(y) / Double(max(1, height - 1))
                let (r, g, b) = hslToRGB(h: h, s: 0.9, l: l)
                let o = lut.sample(r: r, g: g, b: b)
                out.append(contentsOf: [
                    UInt8(clamp01(o.r) * 255), UInt8(clamp01(o.g) * 255),
                    UInt8(clamp01(o.b) * 255), 255,
                ])
            }
        }
        return out
    }
}

public enum FilterPresets {
    public static let all: [FilterPreset] = [
        FilterPreset(
            id: "ember-warm", name: "Ember Warm", category: "Warm",
            blurb: "Warm amber lift for skin and late light.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: 0.45, tint: -0.05),
                hslZones: [HSLZoneAdjust(hue: .orange, saturation: 1.15, lightness: 0.03)],
                brightness: 0.03, contrast: 1.08, saturation: 1.15)),
        FilterPreset(
            id: "glacier-cool", name: "Glacier Cool", category: "Cool",
            blurb: "Cold blue cast, lifted shadows, clean highlights.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: -0.5, tint: 0.1),
                hslZones: [HSLZoneAdjust(hue: .blue, saturation: 1.2, lightness: 0.02)],
                brightness: 0.02, contrast: 1.05, saturation: 1.05)),
        FilterPreset(
            id: "noir-mono", name: "Noir Mono", category: "Black & White",
            blurb: "Hard monochrome: no colour, crushed contrast curve.",
            grade: AdvancedColor(
                curves: RGBCurves(master: [
                    CurvePoint(x: 0, y: 0), CurvePoint(x: 0.5, y: 0.45), CurvePoint(x: 1, y: 1),
                ]),
                brightness: -0.02, contrast: 1.25, saturation: 0)),
        FilterPreset(
            id: "verdant-pop", name: "Verdant Pop", category: "Nature",
            blurb: "Greens and yellows pushed hard; everything else stays.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: -0.1, tint: 0),
                hslZones: [
                    HSLZoneAdjust(hue: .green, saturation: 1.4, lightness: 0.02),
                    HSLZoneAdjust(hue: .yellow, saturation: 1.3, lightness: 0),
                ],
                brightness: 0.01, contrast: 1.06, saturation: 1.2)),
        FilterPreset(
            id: "golden-hour", name: "Golden Hour", category: "Warm",
            blurb: "Low-sun gold: warm highlights, gentle lift.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: 0.6, tint: -0.1),
                colorWheels: ColorWheels(highlights: ColorWheelZone(hueShift: 25, saturation: 1.1)),
                brightness: 0.05, contrast: 1.04, saturation: 1.1)),
        FilterPreset(
            id: "teal-dusk", name: "Teal Dusk", category: "Cool",
            blurb: "Cool shadows pulled toward teal, warm skin kept.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: -0.35, tint: 0.05),
                colorWheels: ColorWheels(shadows: ColorWheelZone(hueShift: 30, saturation: 1.15)),
                brightness: 0.0, contrast: 1.12, saturation: 1.1)),
        FilterPreset(
            id: "soft-fade", name: "Soft Fade", category: "Film",
            blurb: "Washed film look: lifted blacks, low contrast, muted colour.",
            grade: AdvancedColor(
                curves: RGBCurves(master: [
                    CurvePoint(x: 0, y: 0.08), CurvePoint(x: 0.5, y: 0.52), CurvePoint(x: 1, y: 0.95),
                ]),
                brightness: 0.06, contrast: 0.82, saturation: 0.85)),
        FilterPreset(
            id: "crimson-punch", name: "Crimson Punch", category: "Bold",
            blurb: "Reds turned up to full; contrast to match.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: 0.15, tint: 0.05),
                hslZones: [HSLZoneAdjust(hue: .red, saturation: 1.5, lightness: 0.02)],
                brightness: 0.0, contrast: 1.15, saturation: 1.18)),
        FilterPreset(
            id: "ocean-deep", name: "Ocean Deep", category: "Cool",
            blurb: "Deep blue/cyan water tones, cool overall cast.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: -0.45, tint: 0.1),
                hslZones: [
                    HSLZoneAdjust(hue: .blue, saturation: 1.35, lightness: 0),
                    HSLZoneAdjust(hue: .cyan, saturation: 1.3, lightness: 0),
                ],
                brightness: 0.0, contrast: 1.1, saturation: 1.12)),
        FilterPreset(
            id: "honey-skin", name: "Honey Skin", category: "Portrait",
            blurb: "Warm, gentle skin tones; orange zone lifted slightly.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: 0.3, tint: -0.05),
                hslZones: [HSLZoneAdjust(hue: .orange, saturation: 1.15, lightness: 0.05)],
                brightness: 0.04, contrast: 1.03, saturation: 1.08)),
        FilterPreset(
            id: "silver-frost", name: "Silver Frost", category: "Black & White",
            blurb: "Near-mono cold silver: most colour drained, bright lift.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: -0.3, tint: 0),
                brightness: 0.08, contrast: 0.95, saturation: 0.55)),
        FilterPreset(
            id: "vivid-market", name: "Vivid Market", category: "Bold",
            blurb: "Maximum shelf pop: saturation and contrast both up.",
            grade: AdvancedColor(
                whiteBalance: WhiteBalance(temperature: 0.1, tint: 0),
                brightness: 0.02, contrast: 1.18, saturation: 1.35)),
    ]

    public static func preset(id: String) -> FilterPreset? {
        all.first { $0.id == id }
    }

    /// Categories of `all`, in first-appearance order (S9c selector
    /// grouping — no new preset data, just the existing categories).
    public static var categories: [String] {
        var seen: [String] = []
        for preset in all where !seen.contains(preset.category) {
            seen.append(preset.category)
        }
        return seen
    }

    /// The presets in one category, in catalogue order.
    public static func presets(in category: String) -> [FilterPreset] {
        all.filter { $0.category == category }
    }

    /// Applies a preset to a grade: the preset's parameter set
    /// replaces the grade wholesale (presets are looks, not deltas).
    public static func apply(_ preset: FilterPreset, to grade: AdvancedColor) -> AdvancedColor {
        _ = grade
        return preset.grade
    }

    /// Applies a preset to a clip's colour settings: only the grade
    /// is replaced; shape mask, keying, beauty, denoise and canvas
    /// settings on the clip are preserved.
    public static func apply(_ preset: FilterPreset, to settings: ColorLayerSettings) -> ColorLayerSettings {
        var out = settings
        out.grade = preset.grade
        return out
    }
}
