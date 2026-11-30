// MARK: - Color & picture core (S3)
//
// Pure, deterministic color/camera math for the S3 color pipeline.
// No Metal, no Vision, no file I/O here, so XCTest can drive every
// function with exact numbers. The render wiring lives in
// ColorRender.swift; the panels live in ColorPanels.swift.
//
// Behaviour specs (own implementation, values pinned from the v1 engine
// spec and the manufacturers' published formulas):
// - Colour wheels / HSL zones / curves / white balance: same order and
//   weights as the v1 colour engine (WB gains, HSL pass, per-channel
//   curves, then master curve), baked into one 3D LUT.
// - S-Log3: Sony's published formula (Technical Summary for
//   S-Gamut3.Cine/S-Log3, appendix "S-Log3 Formula"): 18% grey lands on
//   420/1023, 90% white on 598/1023.
// - Hable tonemap: Hejl-Burgess-Dawson filmic curve, white point 8.0.
// - Camera springs / auto-zoom grouping: DogSC v1 values (MIT open
//   source, read as a behaviour spec): screen spring mass 2.4 /
//   stiffness 210 / damping 42; cursor spring 2.8 / 450 / 66; auto-zoom
//   hold 0.9 s, enter/exit 0.7 s, click-group gap 1.4 s, scale 1.6,
//   safe inset 0.12.

import CoreGraphics
import Foundation

public enum ColorError: Error, LocalizedError {
    case invalidCurve(reason: String)
    case invalidCube(reason: String)
    case unsupportedLUTSize(size: Int)
    case invalidGrade(reason: String)
    case invalidMask(reason: String)
    case invalidCamera(reason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidCurve(let r): return "Invalid curve: \(r)"
        case .invalidCube(let r): return "Invalid .cube file: \(r)"
        case .unsupportedLUTSize(let s): return "Unsupported LUT size \(s): import 17 or 33."
        case .invalidGrade(let r): return "Invalid grade: \(r)"
        case .invalidMask(let r): return "Invalid mask: \(r)"
        case .invalidCamera(let r): return "Invalid camera settings: \(r)"
        }
    }
}

// MARK: - Small helpers

public func clamp01(_ v: Double) -> Double { min(1, max(0, v)) }

private func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = clamp01((x - a) / (b - a))
    return t * t * (3 - 2 * t)
}

/// Circular hue distance in degrees (0...180).
public func hueDistance(_ a: Double, _ b: Double) -> Double {
    let d = abs(a - b).truncatingRemainder(dividingBy: 360)
    return min(d, 360 - d)
}

/// RGB (0...1) -> HSL (h degrees 0...360, s/l 0...1).
public func rgbToHSL(r: Double, g: Double, b: Double) -> (h: Double, s: Double, l: Double) {
    let mx = max(r, g, b)
    let mn = min(r, g, b)
    let l = (mx + mn) / 2
    let d = mx - mn
    guard d > 1e-12 else { return (0, 0, l) }
    let s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
    var h: Double
    if mx == r { h = 60 * ((g - b) / d).truncatingRemainder(dividingBy: 6) }
    else if mx == g { h = 60 * ((b - r) / d + 2) }
    else { h = 60 * ((r - g) / d + 4) }
    if h < 0 { h += 360 }
    return (h, s, l)
}

/// HSL -> RGB (0...1).
public func hslToRGB(h: Double, s: Double, l: Double) -> (r: Double, g: Double, b: Double) {
    guard s > 1e-12 else { return (l, l, l) }
    let c = (1 - abs(2 * l - 1)) * s
    let hp = (h.truncatingRemainder(dividingBy: 360)) / 60
    let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1))
    let m = l - c / 2
    let (r, g, b): (Double, Double, Double)
    switch hp {
    case 0..<1: (r, g, b) = (c, x, 0)
    case 1..<2: (r, g, b) = (x, c, 0)
    case 2..<3: (r, g, b) = (0, c, x)
    case 3..<4: (r, g, b) = (0, x, c)
    case 4..<5: (r, g, b) = (x, 0, c)
    default: (r, g, b) = (c, 0, x)
    }
    return (r + m, g + m, b + m)
}

// MARK: - Curves

/// One control point of a draggable curve (x/y in 0...1).
public struct CurvePoint: Codable, Equatable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = clamp01(x)
        self.y = clamp01(y)
    }
}

/// Piecewise-linear curve lookup. Points need not be sorted; identity
/// outside the first/last point. Throws on an empty list or duplicate x.
public func applyCurve(_ points: [CurvePoint], _ x: Double) throws -> Double {
    guard !points.isEmpty else { throw ColorError.invalidCurve(reason: "curve has no points") }
    let sorted = points.sorted { $0.x < $1.x }
    for i in 1..<sorted.count where sorted[i].x <= sorted[i - 1].x {
        throw ColorError.invalidCurve(reason: "curve x values must strictly increase")
    }
    let v = clamp01(x)
    if v <= sorted[0].x { return sorted[0].y }
    if v >= sorted.last!.x { return sorted.last!.y }
    for i in 0..<(sorted.count - 1) {
        let p0 = sorted[i], p1 = sorted[i + 1]
        if v >= p0.x, v <= p1.x {
            let t = (v - p0.x) / (p1.x - p0.x)
            return p0.y + (p1.y - p0.y) * t
        }
    }
    return sorted.last!.y
}

public func identityCurve() -> [CurvePoint] { [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)] }

// MARK: - HSL zones

public enum HueZone: String, Codable, CaseIterable {
    case red, orange, yellow, green, cyan, blue, magenta

    public var centerDegrees: Double {
        switch self {
        case .red: return 0
        case .orange: return 30
        case .yellow: return 60
        case .green: return 120
        case .cyan: return 180
        case .blue: return 240
        case .magenta: return 300
        }
    }
}

/// One HSL zone adjustment. `saturation` is a multiplier (1 = neutral);
/// `lightness` is an additive delta (-1...1).
public struct HSLZoneAdjust: Codable, Equatable {
    public var hue: HueZone
    public var saturation: Double
    public var lightness: Double

    public init(hue: HueZone, saturation: Double = 1, lightness: Double = 0) {
        self.hue = hue
        self.saturation = max(0, saturation)
        self.lightness = min(1, max(-1, lightness))
    }
}

/// Seven-zone half-width: a zone's weight falls linearly to 0 at ±45°.
public let hslZoneHalfWidth = 45.0

// MARK: - Colour wheels

public enum WheelZone: String, Codable, CaseIterable {
    case shadows, midtones, highlights
}

/// One colour-wheel disc: hue shift in degrees + saturation multiplier.
public struct ColorWheelZone: Codable, Equatable {
    public var hueShift: Double
    public var saturation: Double

    public init(hueShift: Double = 0, saturation: Double = 1) {
        self.hueShift = hueShift
        self.saturation = max(0, saturation)
    }
}

/// Smoothstep zone weight for a lightness value (v1 formula, verified:
/// L=0.25 -> shadows 0.9446 / midtones 0.0741 / highlights 0;
/// L=0.50 -> 0.0554 / 1.0 / 0.0554; L=0.75 -> 0 / 0.0741 / 0.9446).
public func colorWheelWeight(_ zone: WheelZone, lightness: Double) -> Double {
    let l = clamp01(lightness)
    switch zone {
    case .shadows: return 1 - smoothstep(0.2, 0.55, l)
    case .highlights: return smoothstep(0.45, 0.8, l)
    case .midtones: return smoothstep(0.2, 0.5, l) * (1 - smoothstep(0.5, 0.8, l))
    }
}

public struct ColorWheels: Codable, Equatable {
    public var shadows: ColorWheelZone
    public var midtones: ColorWheelZone
    public var highlights: ColorWheelZone

    public init(
        shadows: ColorWheelZone = ColorWheelZone(),
        midtones: ColorWheelZone = ColorWheelZone(),
        highlights: ColorWheelZone = ColorWheelZone()
    ) {
        self.shadows = shadows
        self.midtones = midtones
        self.highlights = highlights
    }
}

// MARK: - White balance & HSL curves

public struct WhiteBalance: Codable, Equatable {
    /// -1...1. +1 = red +25% / blue -25%.
    public var temperature: Double
    /// -1...1. +1 (magenta) = green -15% / red+blue +7.5% each.
    public var tint: Double

    public init(temperature: Double = 0, tint: Double = 0) {
        self.temperature = min(1, max(-1, temperature))
        self.tint = min(1, max(-1, tint))
    }
}

/// Hue-vs-saturation (multiplier curve, identity = 1) and hue-vs-luma
/// (additive curve, identity = 0). x is hue/360.
public struct HSLCurves: Codable, Equatable {
    public var hueVsSat: [CurvePoint]
    public var hueVsLum: [CurvePoint]

    public init(
        hueVsSat: [CurvePoint] = [CurvePoint(x: 0, y: 1), CurvePoint(x: 1, y: 1)],
        hueVsLum: [CurvePoint] = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 0)]
    ) {
        self.hueVsSat = hueVsSat
        self.hueVsLum = hueVsLum
    }
}

public struct RGBCurves: Codable, Equatable {
    public var master: [CurvePoint]
    public var red: [CurvePoint]
    public var green: [CurvePoint]
    public var blue: [CurvePoint]

    public init(
        master: [CurvePoint] = identityCurve(),
        red: [CurvePoint] = identityCurve(),
        green: [CurvePoint] = identityCurve(),
        blue: [CurvePoint] = identityCurve()
    ) {
        self.master = master
        self.red = red
        self.green = green
        self.blue = blue
    }
}

// MARK: - Advanced grade (everything bakes into one 3D LUT)

/// The full advanced grade for one clip. Order of application (v1):
/// white balance -> HSL pass (zones, then wheels, then HSL curves) ->
/// per-channel curves -> master curve. All of it bakes into one LUT.
public struct AdvancedColor: Codable, Equatable {
    public var whiteBalance: WhiteBalance
    public var hslZones: [HSLZoneAdjust]
    public var colorWheels: ColorWheels
    public var hslCurves: HSLCurves
    public var curves: RGBCurves
    /// Basic lift carried over from the S2 adjustment layer (brightness
    /// -1...1, contrast/saturation multipliers). Applied after the LUT
    /// bake's curve stage so adjustment layers and grades compose.
    public var brightness: Double
    public var contrast: Double
    public var saturation: Double

    public init(
        whiteBalance: WhiteBalance = WhiteBalance(),
        hslZones: [HSLZoneAdjust] = [],
        colorWheels: ColorWheels = ColorWheels(),
        hslCurves: HSLCurves = HSLCurves(),
        curves: RGBCurves = RGBCurves(),
        brightness: Double = 0,
        contrast: Double = 1,
        saturation: Double = 1
    ) {
        self.whiteBalance = whiteBalance
        self.hslZones = hslZones
        self.colorWheels = colorWheels
        self.hslCurves = hslCurves
        self.curves = curves
        self.brightness = min(1, max(-1, brightness))
        self.contrast = max(0, contrast)
        self.saturation = max(0, saturation)
    }

    public var isIdentity: Bool {
        self == AdvancedColor()
    }
}

/// Applies the grade to one RGB triple (0...1 in, 0...1 out).
public func applyAdvancedColor(_ adv: AdvancedColor, r: Double, g: Double, b: Double) throws -> (r: Double, g: Double, b: Double) {
    var r = r, g = g, b = b
    // White balance gains.
    let t = adv.whiteBalance.temperature
    let tint = adv.whiteBalance.tint
    r = r * (1 + 0.25 * t) * (1 + 0.075 * tint)
    g = g * (1 - 0.15 * tint)
    b = b * (1 - 0.25 * t) * (1 + 0.075 * tint)
    r = clamp01(r); g = clamp01(g); b = clamp01(b)
    // One HSL pass: zones, then wheels, then HSL curves.
    var (h, s, l) = rgbToHSL(r: r, g: g, b: b)
    for z in adv.hslZones {
        let w = max(0, 1 - hueDistance(h, z.hue.centerDegrees) / hslZoneHalfWidth)
        guard w > 0 else { continue }
        s = clamp01(s * (1 + (z.saturation - 1) * w))
        l = clamp01(l + z.lightness * w)
    }
    for zone in WheelZone.allCases {
        let z: ColorWheelZone
        switch zone {
        case .shadows: z = adv.colorWheels.shadows
        case .midtones: z = adv.colorWheels.midtones
        case .highlights: z = adv.colorWheels.highlights
        }
        let w = colorWheelWeight(zone, lightness: l)
        guard w > 0 else { continue }
        h = ((h + z.hueShift * w).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        s = clamp01(s * (1 + (z.saturation - 1) * w))
    }
    let hx = h / 360
    s = clamp01(s * (try applyCurve(adv.hslCurves.hueVsSat, hx)))
    l = clamp01(l + (try applyCurve(adv.hslCurves.hueVsLum, hx)))
    (r, g, b) = hslToRGB(h: h, s: s, l: l)
    // Per-channel curves, then master.
    r = try applyCurve(adv.curves.red, r)
    g = try applyCurve(adv.curves.green, g)
    b = try applyCurve(adv.curves.blue, b)
    r = try applyCurve(adv.curves.master, r)
    g = try applyCurve(adv.curves.master, g)
    b = try applyCurve(adv.curves.master, b)
    // Basic lift (adjustment-layer values): contrast around 0.5, then
    // saturation toward luma, then brightness offset.
    if adv.contrast != 1 || adv.saturation != 1 || adv.brightness != 0 {
        r = (r - 0.5) * adv.contrast + 0.5
        g = (g - 0.5) * adv.contrast + 0.5
        b = (b - 0.5) * adv.contrast + 0.5
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        r = luma + (r - luma) * adv.saturation
        g = luma + (g - luma) * adv.saturation
        b = luma + (b - luma) * adv.saturation
        r += adv.brightness
        g += adv.brightness
        b += adv.brightness
    }
    return (clamp01(r), clamp01(g), clamp01(b))
}

// MARK: - 3D LUTs

/// A baked 3D LUT. Data layout is the .cube convention: R fastest,
/// then G, then B (index = (b * size + g) * size + r, 3 floats per node).
public struct CubeLUT: Equatable {
    public var size: Int
    public var data: [Double]

    public init(size: Int, data: [Double]) {
        self.size = size
        self.data = data
    }

    public static func identity(size: Int) -> CubeLUT {
        var data: [Double] = []
        data.reserveCapacity(size * size * size * 3)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let d = Double(size - 1)
                    data.append(contentsOf: [Double(r) / d, Double(g) / d, Double(b) / d])
                }
            }
        }
        return CubeLUT(size: size, data: data)
    }

    /// Trilinear sample at (r, g, b) in 0...1.
    public func sample(r: Double, g: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        let n = Double(size - 1)
        let x = clamp01(r) * n, y = clamp01(g) * n, z = clamp01(b) * n
        let x0 = min(Int(floor(x)), size - 2), y0 = min(Int(floor(y)), size - 2), z0 = min(Int(floor(z)), size - 2)
        let fx = x - Double(x0), fy = y - Double(y0), fz = z - Double(z0)
        func node(_ ix: Int, _ iy: Int, _ iz: Int, _ c: Int) -> Double {
            data[((iz * size + iy) * size + ix) * 3 + c]
        }
        var out = (r: 0.0, g: 0.0, b: 0.0)
        for c in 0..<3 {
            let c000 = node(x0, y0, z0, c), c100 = node(x0 + 1, y0, z0, c)
            let c010 = node(x0, y0 + 1, z0, c), c110 = node(x0 + 1, y0 + 1, z0, c)
            let c001 = node(x0, y0, z0 + 1, c), c101 = node(x0 + 1, y0, z0 + 1, c)
            let c011 = node(x0, y0 + 1, z0 + 1, c), c111 = node(x0 + 1, y0 + 1, z0 + 1, c)
            let v = (c000 * (1 - fx) + c100 * fx) * (1 - fy) * (1 - fz)
                + (c010 * (1 - fx) + c110 * fx) * fy * (1 - fz)
                + (c001 * (1 - fx) + c101 * fx) * (1 - fy) * fz
                + (c011 * (1 - fx) + c111 * fx) * fy * fz
            switch c {
            case 0: out.r = v
            case 1: out.g = v
            default: out.b = v
            }
        }
        return out
    }
}

/// Bakes a grade into one LUT (default 17^3). `size` must be 17 or 33.
public func buildColorLUT(_ adv: AdvancedColor, size: Int = 17) throws -> CubeLUT {
    guard size == 17 || size == 33 else { throw ColorError.unsupportedLUTSize(size: size) }
    var data: [Double] = []
    data.reserveCapacity(size * size * size * 3)
    let d = Double(size - 1)
    for b in 0..<size {
        for g in 0..<size {
            for r in 0..<size {
                let out = try applyAdvancedColor(adv, r: Double(r) / d, g: Double(g) / d, b: Double(b) / d)
                data.append(contentsOf: [out.r, out.g, out.b])
            }
        }
    }
    return CubeLUT(size: size, data: data)
}

/// Serialises a LUT as .cube text.
public func lutToCube(_ lut: CubeLUT, title: String = "CatCut grade") -> String {
    var lines = ["# \(title)", "LUT_3D_SIZE \(lut.size)", "DOMAIN_MIN 0.0 0.0 0.0", "DOMAIN_MAX 1.0 1.0 1.0"]
    for i in stride(from: 0, to: lut.data.count, by: 3) {
        lines.append(String(format: "%.6f %.6f %.6f", lut.data[i], lut.data[i + 1], lut.data[i + 2]))
    }
    return lines.joined(separator: "\n") + "\n"
}

/// Parses a .cube file (17 or 33 grids, optional DOMAIN_MIN/MAX).
/// Throws on missing size, wrong row count, non-numeric rows, or a
/// size other than 17/33.
public func parseCube(_ text: String) throws -> CubeLUT {
    var size: Int? = nil
    var domainMin = (0.0, 0.0, 0.0)
    var domainMax = (1.0, 1.0, 1.0)
    var rows: [(Double, Double, Double)] = []
    for rawLine in text.components(separatedBy: .newlines) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#") else { continue }
        if line.hasPrefix("TITLE") { continue }
        if line.hasPrefix("LUT_3D_SIZE") {
            let parts = line.split(separator: " ")
            guard parts.count == 2, let n = Int(parts[1]) else {
                throw ColorError.invalidCube(reason: "bad LUT_3D_SIZE line: \(line)")
            }
            size = n
            continue
        }
        if line.hasPrefix("DOMAIN_MIN") || line.hasPrefix("DOMAIN_MAX") {
            let parts = line.split(separator: " ")
            guard parts.count == 4,
                  let a = Double(parts[1]), let b = Double(parts[2]), let c = Double(parts[3])
            else { throw ColorError.invalidCube(reason: "bad DOMAIN line: \(line)") }
            if line.hasPrefix("DOMAIN_MIN") { domainMin = (a, b, c) } else { domainMax = (a, b, c) }
            continue
        }
        let parts = line.split(separator: " ")
        guard parts.count == 3,
              let r = Double(parts[0]), let g = Double(parts[1]), let b = Double(parts[2])
        else { throw ColorError.invalidCube(reason: "bad data row: \(line)") }
        rows.append((r, g, b))
    }
    guard let n = size else { throw ColorError.invalidCube(reason: "missing LUT_3D_SIZE") }
    guard n == 17 || n == 33 else { throw ColorError.unsupportedLUTSize(size: n) }
    guard rows.count == n * n * n else {
        throw ColorError.invalidCube(reason: "expected \(n * n * n) rows, got \(rows.count)")
    }
    // Rescale from the file's domain into 0...1.
    var data: [Double] = []
    data.reserveCapacity(rows.count * 3)
    for (r, g, b) in rows {
        let map: (Double, Double, Double) -> Double = { v, lo, hi in
            hi > lo ? clamp01((v - lo) / (hi - lo)) : clamp01(v)
        }
        data.append(contentsOf: [
            map(r, domainMin.0, domainMax.0),
            map(g, domainMin.1, domainMax.1),
            map(b, domainMin.2, domainMax.2),
        ])
    }
    return CubeLUT(size: n, data: data)
}

// MARK: - Colour spaces, log curves, HDR

public enum ColorSpace: String, Codable, CaseIterable {
    case sRGB
    case rec709
    case rec2020
    case sLog3
    case hlg
    case pq

    public var displayName: String {
        switch self {
        case .sRGB: return "sRGB"
        case .rec709: return "Rec.709"
        case .rec2020: return "Rec.2020"
        case .sLog3: return "S-Log3"
        case .hlg: return "HLG"
        case .pq: return "PQ (ST 2084)"
        }
    }
}

/// Sony S-Log3 encode (scene-linear reflection -> code value).
/// Official formula: 18% grey -> 420/1023, 90% white -> 598/1023,
/// black (0) -> 95/1023. Log/linear junction at 0.01125.
public func sLog3Encode(_ linear: Double) -> Double {
    if linear >= 0.01125 {
        return (420 + 261.5 * log10((linear + 0.01) / 0.19)) / 1023
    }
    return (linear * (171.2102946929 - 95) / 0.01125 + 95) / 1023
}

/// Sony S-Log3 decode (code value -> scene-linear reflection).
public func sLog3Decode(_ code: Double) -> Double {
    if code >= 171.2102946929 / 1023 {
        return pow(10, (code * 1023 - 420) / 261.5) * 0.19 - 0.01
    }
    return (code * 1023 - 95) * 0.01125 / (171.2102946929 - 95)
}

/// Hable (Hejl-Burgess-Dawson) filmic tonemap, normalised so linear
/// `whitePoint` (default 8.0) maps to exactly 1.0; output clamped to 0...1.
/// Reference values: 0 -> 0, 0.18 -> 0.0731, 1.0 -> 0.3315, 8.0 -> 1.0.
public func hableTonemap(_ linear: Double, whitePoint: Double = 8.0) -> Double {
    func partial(_ x: Double) -> Double {
        let a = 0.15, b = 0.50, c = 0.10, d = 0.20, e = 0.02, f = 0.30
        return ((x * (a * x + c * b) + d * e) / (x * (a * x + b) + d * f)) - e / f
    }
    let w = max(whitePoint, 0.01)
    return clamp01(partial(max(0, linear)) / partial(w))
}

/// HDR -> SDR: tonemap a linear-light value into display 0...1.
public func hdrToSDR(_ linear: Double) -> Double { hableTonemap(linear) }

/// SDR -> HDR tagging only: the value is unchanged (pseudo-HDR adds no
/// dynamic range); the caller must tag the output PQ/BT.2020 10-bit.
/// Returns the input, so a test can assert the value is not invented.
public func sdrToHDRValue(_ sdr: Double) -> Double { clamp01(sdr) }

// MARK: - Scopes (numbers, not just pictures)

/// Numeric scope read-outs for one frame (RGBA bytes, row-major).
public struct ScopeNumbers: Equatable {
    public var meanLuma: Double
    public var meanR: Double
    public var meanG: Double
    public var meanB: Double
    public var peakR: Double
    public var peakG: Double
    public var peakB: Double
    public var p99R: Double
    public var p99G: Double
    public var p99B: Double
    /// Mean saturation (0...1) and circular-mean hue in degrees (nil for grey).
    public var meanSaturation: Double
    public var dominantHueDegrees: Double?
    /// 12 hue bins of 30 degrees, weighted by saturation, summing to 1
    /// (all zeros for a grey frame).
    public var hueHistogram: [Double]
    /// Fraction of pixels with all channels > 250 (blown) / < 5 (crushed).
    public var highlightClip: Double
    public var shadowClip: Double
}

public func analyzePixels(rgba: [UInt8], width: Int, height: Int) -> ScopeNumbers {
    let count = max(1, width * height)
    var sumR = 0.0, sumG = 0.0, sumB = 0.0
    var peakR = 0.0, peakG = 0.0, peakB = 0.0
    var histR = [Int](repeating: 0, count: 256)
    var histG = [Int](repeating: 0, count: 256)
    var histB = [Int](repeating: 0, count: 256)
    var hueBins = [Double](repeating: 0, count: 12)
    var satSum = 0.0
    var hueX = 0.0, hueY = 0.0
    var blown = 0, crushed = 0
    for i in 0..<count {
        let base = i * 4
        guard base + 2 < rgba.count else { break }
        let r = Double(rgba[base]) / 255, g = Double(rgba[base + 1]) / 255, b = Double(rgba[base + 2]) / 255
        sumR += r; sumG += g; sumB += b
        peakR = max(peakR, r); peakG = max(peakG, g); peakB = max(peakB, b)
        histR[Int(rgba[base])] += 1
        histG[Int(rgba[base + 1])] += 1
        histB[Int(rgba[base + 2])] += 1
        let (h, s, _) = rgbToHSL(r: r, g: g, b: b)
        satSum += s
        if s > 0.01 {
            let rad = h * Double.pi / 180
            hueX += s * cos(rad)
            hueY += s * sin(rad)
            hueBins[Int(h / 30) % 12] += s
        }
        if rgba[base] > 250, rgba[base + 1] > 250, rgba[base + 2] > 250 { blown += 1 }
        if rgba[base] < 5, rgba[base + 1] < 5, rgba[base + 2] < 5 { crushed += 1 }
    }
    func p99(_ hist: [Int]) -> Double {
        let target = Int(ceil(0.99 * Double(count)))
        var acc = 0
        for v in 0..<256 {
            acc += hist[v]
            if acc >= target { return Double(v) / 255 }
        }
        return 1
    }
    let n = Double(count)
    let meanR = sumR / n, meanG = sumG / n, meanB = sumB / n
    let meanSat = satSum / n
    let hueTotal = hueBins.reduce(0, +)
    let hueHist = hueTotal > 0 ? hueBins.map { $0 / hueTotal } : hueBins
    var dominant: Double? = nil
    if hueTotal > 0 {
        var deg = atan2(hueY, hueX) * 180 / Double.pi
        if deg < 0 { deg += 360 }
        dominant = deg
    }
    return ScopeNumbers(
        meanLuma: 0.2126 * meanR + 0.7152 * meanG + 0.0722 * meanB,
        meanR: meanR, meanG: meanG, meanB: meanB,
        peakR: peakR, peakG: peakG, peakB: peakB,
        p99R: p99(histR), p99G: p99(histG), p99B: p99(histB),
        meanSaturation: meanSat, dominantHueDegrees: dominant,
        hueHistogram: hueHist,
        highlightClip: Double(blown) / n,
        shadowClip: Double(crushed) / n)
}

// MARK: - Shot-to-shot colour matching

/// Per-channel histogram match: maps source levels onto the target
/// distribution (256-entry CDF match per channel). Inputs are flat RGB
/// triples (no alpha).
public func histogramMatchMap(source: [UInt8], target: [UInt8]) -> [[UInt8]] {
    func cdf(_ values: [UInt8]) -> [Double] {
        var hist = [Int](repeating: 0, count: 256)
        for v in values { hist[Int(v)] += 1 }
        var out = [Double](repeating: 0, count: 256)
        var acc = 0.0
        let n = max(1, Double(values.count))
        for i in 0..<256 {
            acc += Double(hist[i]) / n
            out[i] = acc
        }
        return out
    }
    var maps: [[UInt8]] = []
    for channel in 0..<3 {
        let srcVals = stride(from: channel, to: source.count, by: 3).map { source[$0] }
        let tgtVals = stride(from: channel, to: target.count, by: 3).map { target[$0] }
        let s = cdf(srcVals), t = cdf(tgtVals)
        var map = [UInt8](repeating: 0, count: 256)
        for level in 0..<256 {
            var j = 0
            while j < 255, t[j] < s[level] { j += 1 }
            map[level] = UInt8(j)
        }
        maps.append(map)
    }
    return maps
}

/// Bakes a histogram match (source frame -> target frame) into one LUT.
public func bakeMatchToLUT(sourceRGBA: [UInt8], targetRGBA: [UInt8], size: Int = 17) throws -> CubeLUT {
    guard size == 17 || size == 33 else { throw ColorError.unsupportedLUTSize(size: size) }
    // Strip alpha: per-channel maps work on flat RGB triples.
    let flatSrc = Array(sourceRGBA.enumerated().filter { $0.offset % 4 != 3 }.map { $0.element })
    let flatTgt = Array(targetRGBA.enumerated().filter { $0.offset % 4 != 3 }.map { $0.element })
    let maps = histogramMatchMap(source: flatSrc, target: flatTgt)
    var data: [Double] = []
    let d = Double(size - 1)
    for b in 0..<size {
        for g in 0..<size {
            for r in 0..<size {
                let ri = Int(round(Double(r) / d * 255)), gi = Int(round(Double(g) / d * 255)), bi = Int(round(Double(b) / d * 255))
                data.append(contentsOf: [
                    Double(maps[0][ri]) / 255,
                    Double(maps[1][gi]) / 255,
                    Double(maps[2][bi]) / 255,
                ])
            }
        }
    }
    return CubeLUT(size: size, data: data)
}

// MARK: - Node-based grading

public enum GradeBlendMode: String, Codable, CaseIterable {
    case normal, multiply, screen, overlay, softLight

    /// Blends base with blend at `opacity` (0...1).
    public func blend(base: Double, blend: Double, opacity: Double) -> Double {
        let o = clamp01(opacity)
        let v: Double
        switch self {
        case .normal: v = blend
        case .multiply: v = base * blend
        case .screen: v = 1 - (1 - base) * (1 - blend)
        case .overlay: v = base < 0.5 ? 2 * base * blend : 1 - 2 * (1 - base) * (1 - blend)
        case .softLight: v = blend < 0.5
            ? base - (1 - 2 * blend) * base * (1 - base)
            : base + (2 * blend - 1) * (sqrt(max(0, base)) - base)
        }
        return clamp01(base + (v - base) * o)
    }
}

/// One node of a grade graph. Nodes run in order; nodes sharing a
/// `parallelGroup` run on the same input and blend into each other.
/// A node with `mask == nil` affects the whole frame.
public struct GradeNode: Codable, Equatable {
    public var id: UUID
    public var name: String
    public var grade: AdvancedColor
    public var blend: GradeBlendMode
    public var opacity: Double
    public var enabled: Bool
    /// Nil = serial. Non-nil groups nodes that run in parallel.
    public var parallelGroup: Int?

    public init(
        id: UUID = UUID(), name: String = "", grade: AdvancedColor = AdvancedColor(),
        blend: GradeBlendMode = .normal, opacity: Double = 1, enabled: Bool = true,
        parallelGroup: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.grade = grade
        self.blend = blend
        self.opacity = clamp01(opacity)
        self.enabled = enabled
        self.parallelGroup = parallelGroup
    }
}

public struct GradeNodeGraph: Codable, Equatable {
    public var nodes: [GradeNode]

    public init(nodes: [GradeNode] = []) {
        self.nodes = nodes
    }

    /// Applies the graph to one RGB triple.
    public func apply(r: Double, g: Double, b: Double) throws -> (r: Double, g: Double, b: Double) {
        var current = (r: r, g: g, b: b)
        var i = 0
        while i < nodes.count {
            let node = nodes[i]
            guard node.enabled else { i += 1; continue }
            if let group = node.parallelGroup {
                // Collect the whole parallel group: each member grades
                // the same group input, then they blend in order.
                let groupInput = current
                var groupNodes: [GradeNode] = []
                while i < nodes.count, nodes[i].parallelGroup == group {
                    if nodes[i].enabled { groupNodes.append(nodes[i]) }
                    i += 1
                }
                for member in groupNodes {
                    let graded = try applyAdvancedColor(member.grade, r: groupInput.r, g: groupInput.g, b: groupInput.b)
                    current = (
                        r: member.blend.blend(base: current.r, blend: graded.r, opacity: member.opacity),
                        g: member.blend.blend(base: current.g, blend: graded.g, opacity: member.opacity),
                        b: member.blend.blend(base: current.b, blend: graded.b, opacity: member.opacity))
                }
            } else {
                let graded = try applyAdvancedColor(node.grade, r: current.r, g: current.g, b: current.b)
                current = (
                    r: node.blend.blend(base: current.r, blend: graded.r, opacity: node.opacity),
                    g: node.blend.blend(base: current.g, blend: graded.g, opacity: node.opacity),
                    b: node.blend.blend(base: current.b, blend: graded.b, opacity: node.opacity))
                i += 1
            }
        }
        return current
    }
}

// MARK: - LUT library

public struct LUTLibraryEntry: Codable, Equatable {
    public var id: UUID
    public var name: String
    public var category: String
    public var favorite: Bool
    /// The .cube text (17 or 33 grid).
    public var cubeText: String

    public init(id: UUID = UUID(), name: String, category: String, favorite: Bool = false, cubeText: String) {
        self.id = id
        self.name = name
        self.category = category
        self.favorite = favorite
        self.cubeText = cubeText
    }
}

public struct LUTLibrary: Codable, Equatable {
    public var entries: [LUTLibraryEntry]

    public init(entries: [LUTLibraryEntry] = []) {
        self.entries = entries
    }

    public var categories: [String] {
        Array(Set(entries.map { $0.category })).sorted()
    }

    public func search(_ query: String) -> [LUTLibraryEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter { $0.name.lowercased().contains(q) || $0.category.lowercased().contains(q) }
    }

    public func favorites() -> [LUTLibraryEntry] {
        entries.filter { $0.favorite }
    }

    public func inCategory(_ category: String) -> [LUTLibraryEntry] {
        entries.filter { $0.category == category }
    }

    public mutating func toggleFavorite(id: UUID) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].favorite.toggle()
    }

    /// Hover thumbnail: the LUT applied to a small hue-sweep test strip.
    /// Returns RGBA pixels (no CGImage here; ColorRender turns it into one).
    public func thumbnailPixels(for entry: LUTLibraryEntry, width: Int = 64, height: Int = 16) throws -> [UInt8] {
        let lut = try parseCube(entry.cubeText)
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

// MARK: - Bundled content library (S10)
//
// The .cube files under Resources/LUTs are baked from the 12 filter
// presets in FilterPresets.swift with the app's own grade math
// (`buildColorLUT`), in both 17^3 (fast preview) and 33^3 (export
// quality) grids, plus a neutral identity LUT in both sizes. They are
// real files in the app bundle — not generated at runtime — so the LUT
// library works with no project open. `BundledLUTs` is the manifest:
// the single source of truth for which files exist, so a missing or
// misnamed file fails a test instead of silently vanishing from the UI.
// Demo media lives under Resources/DemoMedia (generated test clips,
// clearly labelled demo content, not stock footage).

public enum BundledLUTs {
    /// One bundled .cube file.
    public struct BundledLUTFile: Equatable {
        /// Resource name without extension (e.g. "ember-warm", "ember-warm-33").
        public var resourceName: String
        /// Filter preset id the LUT was baked from; nil for neutral identity.
        public var presetId: String?
        /// Grid size (17 or 33).
        public var size: Int

        public init(resourceName: String, presetId: String?, size: Int) {
            self.resourceName = resourceName
            self.presetId = presetId
            self.size = size
        }
    }

    /// All 26 bundled .cube files: 12 presets x 2 grid sizes + identity x 2.
    public static let files: [BundledLUTFile] = {
        var out: [BundledLUTFile] = []
        for preset in FilterPresets.all {
            out.append(BundledLUTFile(resourceName: preset.id, presetId: preset.id, size: 17))
            out.append(BundledLUTFile(resourceName: "\(preset.id)-33", presetId: preset.id, size: 33))
        }
        out.append(BundledLUTFile(resourceName: "identity", presetId: nil, size: 17))
        out.append(BundledLUTFile(resourceName: "identity-33", presetId: nil, size: 33))
        return out
    }()

    /// The CatCutKit resource bundle. This accessor lives in CatCutKit,
    /// so it resolves to CatCutKit's bundle — not the test target's —
    /// when called from tests.
    public static var bundle: Bundle { Bundle.module }

    public static func url(for file: BundledLUTFile) -> URL? {
        bundle.url(forResource: file.resourceName, withExtension: "cube", subdirectory: "LUTs")
    }

    public static func cubeText(for file: BundledLUTFile) throws -> String {
        guard let url = url(for: file) else {
            throw ColorError.invalidCube(reason: "bundled LUT missing from bundle: \(file.resourceName).cube")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    public static func load(_ file: BundledLUTFile) throws -> CubeLUT {
        try parseCube(try cubeText(for: file))
    }

    /// The whole bundled set as a LUTLibrary: 17^3 entries named after
    /// the preset, 33^3 entries suffixed " (33)", identity as "Neutral".
    public static func bundledLibrary() throws -> LUTLibrary {
        var entries: [LUTLibraryEntry] = []
        for file in files {
            let text = try cubeText(for: file)
            if let id = file.presetId, let preset = FilterPresets.preset(id: id) {
                let name = file.size == 33 ? "\(preset.name) (33)" : preset.name
                entries.append(LUTLibraryEntry(name: name, category: preset.category, cubeText: text))
            } else {
                let name = file.size == 33 ? "Neutral Identity (33)" : "Neutral Identity"
                entries.append(LUTLibraryEntry(name: name, category: "Neutral", cubeText: text))
            }
        }
        return LUTLibrary(entries: entries)
    }

    /// Bundled demo clips (resource names without extension) under
    /// Resources/SampleMedia. Generated test clips, not stock footage.
    public static let demoMediaFiles = ["demo-color-bars", "demo-test-pattern"]

    public static func demoMediaURL(named name: String) -> URL? {
        bundle.url(forResource: name, withExtension: "mp4", subdirectory: "SampleMedia")
    }

    /// Clips rendered at BUILD TIME by the workflow (4K ProRes, drawn
    /// with CoreGraphics and encoded with AVFoundation) — never
    /// committed to git, so they exist in the installed app only, not
    /// in `swift test`. The workflow's install self-test verifies them
    /// inside the installed .app; XCTest must not require them.
    public static let generatedSampleMediaFiles = [
        "demo-4k-color-bars", "demo-4k-gradient-motion", "demo-4k-countdown", "demo-4k-noise",
    ]

    public static func generatedSampleMediaURL(named name: String) -> URL? {
        bundle.url(forResource: name, withExtension: "mov", subdirectory: "SampleMedia")
    }
}

// MARK: - Bundled audio library (S10)
//
// The .wav files under Resources/Audio are 100% synthesised original
// CatCut content (CC0): chord pads, drum loops, SFX and ambient beds.
// The manifest lists every file with its kind and duration; the S10
// tests check each file parses as a valid 48 kHz stereo WAV with real
// (non-silent) content.

public enum BundledAudio {
    /// One bundled .wav file.
    public struct BundledAudioFile: Equatable {
        /// Resource name without extension (e.g. "pad-cmaj7").
        public var resourceName: String
        /// "pad", "loop", "sfx" or "bed".
        public var kind: String
        public var blurb: String
        /// Expected duration in seconds (checked against the WAV header).
        public var durationSeconds: Double

        public init(resourceName: String, kind: String, blurb: String, durationSeconds: Double) {
            self.resourceName = resourceName
            self.kind = kind
            self.blurb = blurb
            self.durationSeconds = durationSeconds
        }
    }

    public static let files: [BundledAudioFile] = [
        BundledAudioFile(resourceName: "pad-cmaj7", kind: "pad",
                         blurb: "Cmaj7 chord pad, 8 s.", durationSeconds: 8),
        BundledAudioFile(resourceName: "pad-am7", kind: "pad",
                         blurb: "Am7 chord pad, 8 s.", durationSeconds: 8),
        BundledAudioFile(resourceName: "pad-fmaj7", kind: "pad",
                         blurb: "Fmaj7 chord pad, 8 s.", durationSeconds: 8),
        BundledAudioFile(resourceName: "pad-g7", kind: "pad",
                         blurb: "G7 chord pad, 8 s.", durationSeconds: 8),
        BundledAudioFile(resourceName: "loop-groove-a", kind: "loop",
                         blurb: "Four-on-the-floor drum loop, 4 bars at 100 BPM.", durationSeconds: 9.6),
        BundledAudioFile(resourceName: "loop-groove-b", kind: "loop",
                         blurb: "Syncopated drum loop, 4 bars at 100 BPM.", durationSeconds: 9.6),
        BundledAudioFile(resourceName: "sfx-whoosh", kind: "sfx",
                         blurb: "Filtered noise sweep for transitions, 2 s.", durationSeconds: 2),
        BundledAudioFile(resourceName: "sfx-riser", kind: "sfx",
                         blurb: "200 to 1200 Hz riser for build-ups, 2 s.", durationSeconds: 2),
        BundledAudioFile(resourceName: "sfx-impact", kind: "sfx",
                         blurb: "60 Hz thump with noise burst, 1.5 s.", durationSeconds: 1.5),
        BundledAudioFile(resourceName: "sfx-click", kind: "sfx",
                         blurb: "UI click, 0.1 s.", durationSeconds: 0.1),
        BundledAudioFile(resourceName: "sfx-pop", kind: "sfx",
                         blurb: "Pop blip, 0.15 s.", durationSeconds: 0.15),
        BundledAudioFile(resourceName: "sfx-chime", kind: "sfx",
                         blurb: "880 + 1320 Hz chime, 2 s.", durationSeconds: 2),
        BundledAudioFile(resourceName: "bed-dawn", kind: "bed",
                         blurb: "Slow C-major ambient bed, 60 s.", durationSeconds: 60),
        BundledAudioFile(resourceName: "bed-dusk", kind: "bed",
                         blurb: "Slow A-minor ambient bed, 60 s.", durationSeconds: 60),
    ]

    public static var bundle: Bundle { Bundle.module }

    public static func url(for file: BundledAudioFile) -> URL? {
        bundle.url(forResource: file.resourceName, withExtension: "wav", subdirectory: "Audio")
    }

    /// Minimal WAV header read-out (RIFF / PCM / channels / rate / bits
    /// / data bytes). Throws on anything that is not a plain PCM WAV.
    public struct WAVInfo: Equatable {
        public var sampleRate: Int
        public var channels: Int
        public var bitsPerSample: Int
        public var dataBytes: Int
        /// Duration from the data chunk (dataBytes / (rate * channels * bytesPerSample)).
        public var durationSeconds: Double
        /// Peak absolute sample value (0...1) over the data chunk.
        public var peak: Double
    }

    public static func wavInfo(for file: BundledAudioFile) throws -> WAVInfo {
        guard let url = url(for: file) else {
            throw ColorError.invalidCube(reason: "bundled audio missing from bundle: \(file.resourceName).wav")
        }
        let data = try Data(contentsOf: url)
        guard data.count >= 44,
              data[0..<4] == Data("RIFF".utf8),
              data[8..<12] == Data("WAVE".utf8)
        else {
            throw ColorError.invalidCube(reason: "\(file.resourceName).wav is not a RIFF/WAVE file")
        }
        func u16(_ offset: Int) -> Int {
            Int(data[offset]) | (Int(data[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> Int {
            Int(data[offset]) | (Int(data[offset + 1]) << 8)
                | (Int(data[offset + 2]) << 16) | (Int(data[offset + 3]) << 24)
        }
        // Walk the chunks from offset 12: "fmt " first, then "data".
        var offset = 12
        var format: Int? = nil
        var channels: Int? = nil
        var sampleRate: Int? = nil
        var bits: Int? = nil
        var dataOffset: Int? = nil
        var dataBytes: Int? = nil
        while offset + 8 <= data.count {
            let id = String(bytes: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let size = u32(offset + 4)
            let body = offset + 8
            guard body + size <= data.count else { break }
            if id == "fmt " {
                format = u16(body)
                channels = u16(body + 2)
                sampleRate = u32(body + 4)
                bits = u16(body + 14)
            } else if id == "data" {
                dataOffset = body
                dataBytes = size
            }
            offset = body + size
            if offset % 2 == 1 { offset += 1 } // word-aligned chunks
        }
        guard format == 1, let ch = channels, let rate = sampleRate,
              let bps = bits, let dOff = dataOffset, let dBytes = dataBytes
        else {
            throw ColorError.invalidCube(reason: "\(file.resourceName).wav has no PCM fmt/data chunk")
        }
        let bytesPerSample = max(1, bps / 8)
        let duration = Double(dBytes) / Double(max(1, rate * ch * bytesPerSample))
        var peak = 0.0
        if bps == 16 {
            for i in stride(from: dOff, to: min(data.count, dOff + dBytes - 1), by: 2) {
                let v = Int(Int16(bitPattern: UInt16(data[i]) | (UInt16(data[i + 1]) << 8)))
                peak = max(peak, abs(Double(v)) / 32768)
            }
        }
        return WAVInfo(sampleRate: rate, channels: ch, bitsPerSample: bps,
                       dataBytes: dBytes, durationSeconds: duration, peak: peak)
    }
}

// MARK: - Bundled preset catalogues (S10)
//
// Resources/Presets/*.json are human/tool-readable catalogues of the
// preset libraries, transcribed from the Swift sources. The S10 tests
// cross-check every id/name/category/blurb and key numeric field
// against the Swift lists, so a stale catalogue fails loudly.

public enum BundledPresets {
    /// JSON catalogue resource names (without extension) under Resources/Presets.
    public static let files = ["filter-presets", "transition-presets", "title-templates"]

    public static var bundle: Bundle { Bundle.module }

    public static func url(forResource name: String) -> URL? {
        bundle.url(forResource: name, withExtension: "json", subdirectory: "Presets")
    }

    public static func jsonData(forResource name: String) throws -> Data {
        guard let url = url(forResource: name) else {
            throw ColorError.invalidCube(reason: "bundled preset catalogue missing: \(name).json")
        }
        return try Data(contentsOf: url)
    }
}

// MARK: - Reference stills & before/after

public struct ReferenceStill: Codable, Equatable {
    public var id: UUID
    public var name: String
    public var grade: AdvancedColor
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, grade: AdvancedColor, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.grade = grade
        self.createdAt = createdAt
    }
}

public struct ReferenceStillLibrary: Codable, Equatable {
    public var stills: [ReferenceStill]

    public init(stills: [ReferenceStill] = []) {
        self.stills = stills
    }

    public mutating func add(_ still: ReferenceStill) {
        stills.append(still)
    }

    public func still(named name: String) -> ReferenceStill? {
        stills.first { $0.name == name }
    }
}

/// Before/after compare: split position 0...1 (0 = all before, 1 = all after).
public struct BeforeAfterCompare: Equatable {
    public var before: AdvancedColor
    public var after: AdvancedColor
    public var split: Double

    public init(before: AdvancedColor = AdvancedColor(), after: AdvancedColor = AdvancedColor(), split: Double = 0.5) {
        self.before = before
        self.after = after
        self.split = clamp01(split)
    }

    /// Which grade applies at horizontal position `x` (0...1).
    public func grade(atX x: Double) -> AdvancedColor {
        x < split ? before : after
    }
}

// MARK: - Beauty & portrait masks

/// Beauty that only ever acts inside a real portrait mask. Without a
/// mask the image is returned unchanged (and the caller records that the
/// effect was skipped) — beauty must never smooth the whole frame.
public struct BeautySettings: Codable, Equatable {
    /// 0...1 skin-smoothing strength.
    public var smoothing: Double
    /// 0...1 brightening lift inside the mask.
    public var brightening: Double

    public init(smoothing: Double = 0.5, brightening: Double = 0) {
        self.smoothing = clamp01(smoothing)
        self.brightening = clamp01(brightening)
    }
}

/// A person-segmentation mask: per-pixel alpha 0...1, row-major, in
/// `width` x `height`. Produced by Vision (see ColorRender) or by tests
/// from a synthetic shape. `foundPerson` is false when Vision ran and
/// found nobody — distinct from "segmentation unavailable".
public struct PortraitMask: Codable, Equatable {
    public var width: Int
    public var height: Int
    public var alpha: [Float]
    public var foundPerson: Bool

    public init(width: Int, height: Int, alpha: [Float], foundPerson: Bool = true) {
        self.width = width
        self.height = height
        self.alpha = alpha
        self.foundPerson = foundPerson
    }

    public static func empty(width: Int, height: Int) -> PortraitMask {
        PortraitMask(width: width, height: height, alpha: [Float](repeating: 0, count: width * height), foundPerson: false)
    }

    /// Alpha at a normalized point (nearest sample).
    public func alphaAt(x: Double, y: Double) -> Double {
        guard width > 0, height > 0, alpha.count == width * height else { return 0 }
        let ix = min(width - 1, max(0, Int(x * Double(width))))
        let iy = min(height - 1, max(0, Int(y * Double(height))))
        return Double(alpha[iy * width + ix])
    }
}

/// Foreground share + edge quality of a portrait key, for the acceptance
/// metrics. `edgeUncertaintyShare` is the fraction of pixels with alpha
/// strictly between 0.05 and 0.95 (a thin soft edge, not a mushy halo).
public struct PortraitKeyMetrics: Equatable {
    public var foregroundShare: Double
    public var edgeUncertaintyShare: Double
    /// Mean alpha in the four image corners (background must stay ~0).
    public var cornerBackground: Double
}

public func portraitKeyMetrics(_ mask: PortraitMask) -> PortraitKeyMetrics {
    guard !mask.alpha.isEmpty else {
        return PortraitKeyMetrics(foregroundShare: 0, edgeUncertaintyShare: 0, cornerBackground: 0)
    }
    var fg = 0.0
    var edge = 0
    for a in mask.alpha {
        fg += Double(a)
        if a > 0.05, a < 0.95 { edge += 1 }
    }
    let n = Double(mask.alpha.count)
    // Corners: 5% x 5% squares.
    let cw = max(1, mask.width / 20), ch = max(1, mask.height / 20)
    var cornerSum = 0.0, cornerCount = 0
    for (ox, oy) in [(0, 0), (mask.width - cw, 0), (0, mask.height - ch), (mask.width - cw, mask.height - ch)] {
        for y in oy..<(oy + ch) {
            for x in ox..<(ox + cw) {
                cornerSum += Double(mask.alpha[y * mask.width + x])
                cornerCount += 1
            }
        }
    }
    return PortraitKeyMetrics(
        foregroundShare: fg / n,
        edgeUncertaintyShare: Double(edge) / n,
        cornerBackground: cornerCount > 0 ? cornerSum / Double(cornerCount) : 0)
}

/// Expands a mask outward by `thickness` pixels (keying outline).
/// Returns the outline ring as a boolean grid (true = outline pixel).
public func keyingOutline(mask: PortraitMask, thickness: Int) -> [Bool] {
    let t = max(0, thickness)
    guard t > 0, mask.width > 0, mask.height > 0 else {
        return [Bool](repeating: false, count: mask.width * mask.height)
    }
    // Dilate the foreground by t pixels (square structuring element),
    // then subtract the original foreground.
    var dilated = [Bool](repeating: false, count: mask.width * mask.height)
    for y in 0..<mask.height {
        for x in 0..<mask.width where mask.alpha[y * mask.width + x] > 0.5 {
            for dy in -t...t {
                for dx in -t...t {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, nx < mask.width, ny >= 0, ny < mask.height else { continue }
                    dilated[ny * mask.width + nx] = true
                }
            }
        }
    }
    return zip(dilated, mask.alpha).map { $0 && $1 <= 0.5 }
}

// MARK: - Chroma keying

public enum ChromaKeyColor: String, Codable, CaseIterable {
    case green, blue

    public var rgb: (r: Double, g: Double, b: Double) {
        switch self {
        case .green: return (0, 1, 0)
        case .blue: return (0, 0, 1)
        }
    }
}

public struct ChromaKeySettings: Codable, Equatable {
    public var keyColor: ChromaKeyColor
    /// Distance below which a pixel is fully keyed out (default 0.1, v1).
    public var similarity: Double
    /// Blend width above `similarity` over which alpha ramps to 1.
    public var feather: Double
    /// 0...1 green/blue spill removal on edge pixels.
    public var despill: Double

    public init(keyColor: ChromaKeyColor = .green, similarity: Double = 0.1, feather: Double = 0.1, despill: Double = 0.5) {
        self.keyColor = keyColor
        self.similarity = clamp01(similarity)
        self.feather = clamp01(feather)
        self.despill = clamp01(despill)
    }
}

/// Alpha (0 = keyed out) for one RGB pixel against the key colour.
/// Distance is normalised Euclidean RGB distance.
public func chromaKeyAlpha(r: Double, g: Double, b: Double, settings: ChromaKeySettings) -> Double {
    let k = settings.keyColor.rgb
    let d = sqrt(((r - k.r) * (r - k.r) + (g - k.g) * (g - k.g) + (b - k.b) * (b - k.b)) / 3)
    let span = max(settings.feather, 0.001)
    return clamp01((d - settings.similarity) / span)
}

/// Removes key-colour spill: pulls the key channel down toward the
/// largest of the other two channels, by `strength`.
public func despill(r: Double, g: Double, b: Double, settings: ChromaKeySettings) -> (r: Double, g: Double, b: Double) {
    guard settings.despill > 0 else { return (r, g, b) }
    switch settings.keyColor {
    case .green:
        let cap = max(r, b)
        return (r, g + (cap - g) * settings.despill, b)
    case .blue:
        let cap = max(r, g)
        return (r, g, b + (cap - b) * settings.despill)
    }
}

/// What replaces a keyed-out background.
public enum KeyBackground: Codable, Equatable {
    case color(r: Double, g: Double, b: Double)
    case image(mediaId: UUID)
    case video(mediaId: UUID)

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        let kind = try c.decode(String.self)
        switch kind {
        case "color":
            self = .color(r: try c.decode(Double.self), g: try c.decode(Double.self), b: try c.decode(Double.self))
        case "image":
            self = .image(mediaId: try c.decode(UUID.self))
        case "video":
            self = .video(mediaId: try c.decode(UUID.self))
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown KeyBackground \(kind)"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        switch self {
        case .color(let r, let g, let b):
            try c.encode("color"); try c.encode(r); try c.encode(g); try c.encode(b)
        case .image(let id):
            try c.encode("image"); try c.encode(id)
        case .video(let id):
            try c.encode("video"); try c.encode(id)
        }
    }
}

public struct KeyingSettings: Codable, Equatable {
    public var chroma: ChromaKeySettings?
    /// Portrait (no-green-screen) keying: the mask is computed by Vision
    /// and stored on the clip; the renderer only applies it.
    public var portraitMask: PortraitMask?
    public var background: KeyBackground
    /// Outline drawn around the keyed subject (colour + thickness px).
    public var outlineColor: (r: Double, g: Double, b: Double)?
    public var outlineThickness: Int

    public init(
        chroma: ChromaKeySettings? = nil,
        portraitMask: PortraitMask? = nil,
        background: KeyBackground = .color(r: 0, g: 0, b: 0),
        outlineColor: (r: Double, g: Double, b: Double)? = nil,
        outlineThickness: Int = 0
    ) {
        self.chroma = chroma
        self.portraitMask = portraitMask
        self.background = background
        self.outlineColor = outlineColor
        self.outlineThickness = max(0, outlineThickness)
    }

    // Tuples do not conform to Equatable, so synthesis is impossible:
    // compare the outline colour component-wise.
    public static func == (lhs: KeyingSettings, rhs: KeyingSettings) -> Bool {
        lhs.chroma == rhs.chroma
            && lhs.portraitMask == rhs.portraitMask
            && lhs.background == rhs.background
            && lhs.outlineColor?.r == rhs.outlineColor?.r
            && lhs.outlineColor?.g == rhs.outlineColor?.g
            && lhs.outlineColor?.b == rhs.outlineColor?.b
            && lhs.outlineThickness == rhs.outlineThickness
    }

    // (r,g,b) tuples are not Codable; encode the outline colour manually.
    private enum CodingKeys: String, CodingKey {
        case chroma, portraitMask, background, outlineR, outlineG, outlineB, outlineThickness
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chroma = try c.decodeIfPresent(ChromaKeySettings.self, forKey: .chroma)
        portraitMask = try c.decodeIfPresent(PortraitMask.self, forKey: .portraitMask)
        background = try c.decodeIfPresent(KeyBackground.self, forKey: .background) ?? .color(r: 0, g: 0, b: 0)
        if let r = try c.decodeIfPresent(Double.self, forKey: .outlineR),
           let g = try c.decodeIfPresent(Double.self, forKey: .outlineG),
           let b = try c.decodeIfPresent(Double.self, forKey: .outlineB) {
            outlineColor = (r, g, b)
        } else {
            outlineColor = nil
        }
        outlineThickness = max(0, try c.decodeIfPresent(Int.self, forKey: .outlineThickness) ?? 0)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(chroma, forKey: .chroma)
        try c.encodeIfPresent(portraitMask, forKey: .portraitMask)
        try c.encode(background, forKey: .background)
        if let o = outlineColor {
            try c.encode(o.r, forKey: .outlineR)
            try c.encode(o.g, forKey: .outlineG)
            try c.encode(o.b, forKey: .outlineB)
        }
        try c.encode(outlineThickness, forKey: .outlineThickness)
    }
}

// MARK: - Shape masks & canvas

public enum ShapeMaskKind: String, Codable, CaseIterable {
    case circle, ellipse, roundedRect, rect
}

/// A shape mask in normalized canvas coordinates (origin top-left).
/// `feather` is in normalized canvas units (0 = hard edge).
/// `morphTo` supports the shape keyframe: the mask interpolates toward
/// `morphTo` over `morphDuration` seconds from the clip start.
public struct ShapeMask: Codable, Equatable {
    public var kind: ShapeMaskKind
    public var center: CGPoint
    public var size: CGSize
    public var cornerRadius: Double
    public var feather: Double
    public var morphTo: ShapeMaskKind?
    public var morphDuration: Double

    public init(
        kind: ShapeMaskKind = .circle,
        center: CGPoint = CGPoint(x: 0.5, y: 0.5),
        size: CGSize = CGSize(width: 0.5, height: 0.5),
        cornerRadius: Double = 0,
        feather: Double = 0,
        morphTo: ShapeMaskKind? = nil,
        morphDuration: Double = 0
    ) {
        self.kind = kind
        self.center = center
        self.size = size
        self.cornerRadius = max(0, cornerRadius)
        self.feather = max(0, feather)
        self.morphTo = morphTo
        self.morphDuration = max(0, morphDuration)
    }

    /// Kind at clip-local time `t` (morph is a hard switch at the
    /// midpoint of the morph window; the alpha SDF itself is continuous).
    public func kind(at t: Double) -> ShapeMaskKind {
        guard let target = morphTo, morphDuration > 0 else { return kind }
        return t >= morphDuration / 2 ? target : kind
    }
}

/// Alpha (0...1) of the mask at a normalized canvas point, for the
/// mask's kind at clip-local time `t`. SDF-based: 1 inside the shape,
/// smoothstep ramp over `feather` outside the edge.
public func shapeMaskAlpha(_ mask: ShapeMask, at point: CGPoint, t: Double = 0) -> Double {
    let kind = mask.kind(at: t)
    let dx = (point.x - mask.center.x) / max(1e-9, mask.size.width / 2)
    let dy = (point.y - mask.center.y) / max(1e-9, mask.size.height / 2)
    let d: Double
    switch kind {
    case .circle, .ellipse:
        // A circle in canvas space is only a true circle when the mask
        // is square *in pixels*; the caller checks that separately.
        d = sqrt(dx * dx + dy * dy) - 1
    case .rect:
        d = max(abs(dx), abs(dy)) - 1
    case .roundedRect:
        let r = clamp01(mask.cornerRadius)
        // Rounded-box SDF in the unit square.
        let qx = abs(dx) - (1 - r), qy = abs(dy) - (1 - r)
        let ox = max(qx, 0), oy = max(qy, 0)
        d = sqrt(ox * ox + oy * oy) + min(max(qx, qy), 0) - r
    }
    // Feather is in normalized canvas units; express the SDF in the same
    // units by scaling with the mask's half-size (x axis).
    let featherUnits = mask.feather / max(1e-9, mask.size.width / 2)
    if featherUnits <= 0 { return d <= 0 ? 1 : 0 }
    return clamp01(0.5 - d / (2 * featherUnits))
}

/// True-circle check: a `.circle` mask is a true circle on screen only
/// when its pixel width equals its pixel height.
public func maskPixelSize(_ mask: ShapeMask, canvasWidth: Int, canvasHeight: Int) -> (width: Double, height: Double) {
    (mask.size.width * Double(canvasWidth), mask.size.height * Double(canvasHeight))
}

public func maskIsTrueCircle(_ mask: ShapeMask, canvasWidth: Int, canvasHeight: Int) -> Bool {
    guard mask.kind == .circle else { return false }
    let px = maskPixelSize(mask, canvasWidth: canvasWidth, canvasHeight: canvasHeight)
    return abs(px.width - px.height) < 1
}

/// Per-layer crop: acts on the SOURCE frame (not the composited frame).
/// Normalized rect inside the source image.
public struct LayerCrop: Codable, Equatable {
    public var rect: CGRect

    public init(rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) {
        self.rect = rect
    }
}

/// Canvas composition: crop / padding / rounded corners / stroke / shadow,
/// all in normalized canvas coordinates.
public struct CanvasComposition: Codable, Equatable {
    public var crop: CGRect
    public var padding: Double
    public var cornerRadius: Double
    public var strokeWidth: Double
    public var strokeR: Double
    public var strokeG: Double
    public var strokeB: Double
    public var shadowRadius: Double
    public var shadowOffset: CGSize

    public var strokeColor: (r: Double, g: Double, b: Double) { (strokeR, strokeG, strokeB) }

    public init(
        crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        padding: Double = 0,
        cornerRadius: Double = 0,
        strokeWidth: Double = 0,
        strokeColor: (r: Double, g: Double, b: Double) = (1, 1, 1),
        shadowRadius: Double = 0,
        shadowOffset: CGSize = .zero
    ) {
        self.crop = crop
        self.padding = clamp01(padding)
        self.cornerRadius = max(0, cornerRadius)
        self.strokeWidth = max(0, strokeWidth)
        self.strokeR = clamp01(strokeColor.r)
        self.strokeG = clamp01(strokeColor.g)
        self.strokeB = clamp01(strokeColor.b)
        self.shadowRadius = max(0, shadowRadius)
        self.shadowOffset = shadowOffset
    }

    /// Final rect of the content inside the canvas after crop + padding.
    public func composedRect() -> CGRect {
        CGRect(
            x: crop.minX + padding, y: crop.minY + padding,
            width: max(0, crop.width - 2 * padding),
            height: max(0, crop.height - 2 * padding))
    }
}

public struct Sticker: Codable, Equatable {
    public var id: UUID
    public var name: String
    public var rect: CGRect
    public var rotationDegrees: Double
    public var opacity: Double

    public init(
        id: UUID = UUID(), name: String = "", rect: CGRect = CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2),
        rotationDegrees: Double = 0, opacity: Double = 1
    ) {
        self.id = id
        self.name = name
        self.rect = rect
        self.rotationDegrees = rotationDegrees
        self.opacity = clamp01(opacity)
    }

    public func pixelRect(canvasWidth: Int, canvasHeight: Int) -> CGRect {
        CGRect(
            x: rect.minX * Double(canvasWidth), y: rect.minY * Double(canvasHeight),
            width: rect.width * Double(canvasWidth), height: rect.height * Double(canvasHeight))
    }
}

/// A device mockup frame: the screen rect is computed from the frame
/// rect and the device's screen aspect — geometry, not a pasted image.
public enum MockupDevice: String, Codable, CaseIterable {
    case laptop16x10, phone9x16, monitor16x9

    /// Screen aspect (width/height) and bezel fractions (top/side/bottom).
    public var screenAspect: Double {
        switch self {
        case .laptop16x10: return 1.6
        case .phone9x16: return 9.0 / 16.0
        case .monitor16x9: return 16.0 / 9.0
        }
    }

    public var bezel: (top: Double, side: Double, bottom: Double) {
        switch self {
        case .laptop16x10: return (0.06, 0.04, 0.09)
        case .phone9x16: return (0.05, 0.03, 0.05)
        case .monitor16x9: return (0.03, 0.03, 0.06)
        }
    }
}

public struct MockupFrame: Codable, Equatable {
    public var device: MockupDevice
    public var frameRect: CGRect

    public init(device: MockupDevice = .laptop16x10, frameRect: CGRect = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)) {
        self.device = device
        self.frameRect = frameRect
    }

    /// Screen rect inside the frame, preserving the device aspect.
    public func screenRect() -> CGRect {
        let b = device.bezel
        let inner = CGRect(
            x: frameRect.minX + frameRect.width * b.side,
            y: frameRect.minY + frameRect.height * b.top,
            width: frameRect.width * (1 - 2 * b.side),
            height: frameRect.height * (1 - b.top - b.bottom))
        // Fit the device aspect inside the bezel rect (letterbox).
        let target = device.screenAspect
        let innerAspect = inner.width / max(1e-9, inner.height)
        if innerAspect > target {
            let w = inner.height * target
            return CGRect(x: inner.midX - w / 2, y: inner.minY, width: w, height: inner.height)
        } else {
            let h = inner.width / target
            return CGRect(x: inner.minX, y: inner.midY - h / 2, width: inner.width, height: h)
        }
    }
}

// MARK: - Camera semantics (DogSC v1)

/// Spring parameters, one set for the screen and one for the cursor
/// (DogSC v1 `MotionStyle` defaults). Both are under-damped:
/// screen zeta = 42 / (2*sqrt(210*2.4)) = 0.935; cursor zeta = 0.9297.
public struct MotionStyle: Codable, Equatable {
    public var screenSpringMass: Double
    public var screenSpringStiffness: Double
    public var screenSpringDamping: Double
    public var cursorSpringMass: Double
    public var cursorSpringStiffness: Double
    public var cursorSpringDamping: Double
    /// Default zoom enter/exit duration in seconds (v1: 0.7).
    public var defaultZoomTransitionDuration: Double

    public init(
        screenSpringMass: Double = 2.4,
        screenSpringStiffness: Double = 210,
        screenSpringDamping: Double = 42,
        cursorSpringMass: Double = 2.8,
        cursorSpringStiffness: Double = 450,
        cursorSpringDamping: Double = 66,
        defaultZoomTransitionDuration: Double = 0.7
    ) {
        self.screenSpringMass = screenSpringMass
        self.screenSpringStiffness = screenSpringStiffness
        self.screenSpringDamping = screenSpringDamping
        self.cursorSpringMass = cursorSpringMass
        self.cursorSpringStiffness = cursorSpringStiffness
        self.cursorSpringDamping = cursorSpringDamping
        self.defaultZoomTransitionDuration = defaultZoomTransitionDuration
    }

    public static let v1Default = MotionStyle()

    public var screenDampingRatio: Double {
        screenSpringDamping / (2 * sqrt(screenSpringStiffness * screenSpringMass))
    }

    public var cursorDampingRatio: Double {
        cursorSpringDamping / (2 * sqrt(cursorSpringStiffness * cursorSpringMass))
    }
}

/// Normalised under-damped spring progress (DogSC v1 `springProgress`):
/// response over a 0.72 s window, divided by the response at the window
/// end so every segment lands exactly on its endpoint. `t` in 0...1.
public func springProgress(_ t: Double, mass: Double, stiffness: Double, damping: Double) -> Double {
    let v = clamp01(t)
    guard v > 0, v < 1 else { return v }
    let safeMass = max(mass, 0.01)
    let safeStiffness = max(stiffness, 0.01)
    let safeDamping = max(damping, 0.01)
    let omega0 = sqrt(safeStiffness / safeMass)
    let zeta = min(safeDamping / (2 * sqrt(safeStiffness * safeMass)), 0.9999)
    let omegaD = omega0 * sqrt(max(1 - zeta * zeta, Double.leastNonzeroMagnitude))
    let duration = 0.72
    func response(at seconds: Double) -> Double {
        let envelope = exp(-zeta * omega0 * seconds)
        let oscillation = cos(omegaD * seconds) + (zeta * omega0 / omegaD) * sin(omegaD * seconds)
        return 1 - envelope * oscillation
    }
    return min(max(response(at: v * duration) / response(at: duration), 0), 1)
}

/// One click from the recording: where and when the user clicked.
public struct PointerClick: Codable, Equatable {
    public var time: Double
    public var location: CGPoint

    public init(time: Double, location: CGPoint) {
        self.time = time
        self.location = location
    }
}

/// One automatic zoom animation: enter (spring) -> hold -> exit (spring).
public struct ZoomAnimationClip: Codable, Equatable {
    public var startTime: Double
    public var endTime: Double
    public var scale: Double
    public var focus: CGPoint
    public var enterDuration: Double
    public var exitDuration: Double

    public init(
        startTime: Double, endTime: Double, scale: Double = 1.6,
        focus: CGPoint, enterDuration: Double = 0.7, exitDuration: Double = 0.7
    ) {
        self.startTime = startTime
        self.endTime = endTime
        self.scale = scale
        self.focus = focus
        self.enterDuration = enterDuration
        self.exitDuration = exitDuration
    }

    /// Scale at time `t` (spring in, hold at `scale`, spring out).
    /// Outside the clip the scale is 1.0.
    public func scale(at t: Double, motion: MotionStyle = .v1Default) -> Double {
        guard t >= startTime else { return 1 }
        let enterEnd = startTime + enterDuration
        let exitStart = endTime - exitDuration
        if t < enterEnd, enterDuration > 0 {
            let p = springProgress((t - startTime) / enterDuration,
                mass: motion.screenSpringMass, stiffness: motion.screenSpringStiffness,
                damping: motion.screenSpringDamping)
            return 1 + (scale - 1) * p
        }
        if t <= exitStart || exitDuration <= 0 { return scale }
        if t >= endTime { return 1 }
        let p = springProgress((t - exitStart) / exitDuration,
            mass: motion.screenSpringMass, stiffness: motion.screenSpringStiffness,
            damping: motion.screenSpringDamping)
        return scale - (scale - 1) * p
    }
}

public enum AutoZoomPlanner {
    /// v1 defaults: zoom 1.6, enter/exit 0.7 s, hold 0.9 s, clicks within
    /// 1.4 s group in time, safe inset 0.12.
    public static let defaultZoomScale = 1.6
    public static let defaultEnterDuration = 0.7
    public static let defaultHoldDuration = 0.9
    public static let defaultExitDuration = 0.7
    public static let defaultClickGroupGap = 1.4
    public static let defaultSafeInset = 0.12

    /// Groups clicks by space + time into stable focuses (v1
    /// `AutoZoomPlanner.makeAnimations`): temporal groups (gap <= 1.4 s),
    /// then spatial focus groups whose accumulated span fits in the
    /// zoomed viewport (span X <= visibleExtent * 0.50, Y <= * 0.70).
    /// Each focus group becomes one zoom clip holding 0.9 s past the
    /// last click in its temporal group.
    public static func makeAnimations(
        for clicks: [PointerClick],
        zoomScale: Double = defaultZoomScale,
        enterDuration: Double = defaultEnterDuration,
        holdDuration: Double = defaultHoldDuration,
        exitDuration: Double = defaultExitDuration,
        clickGroupGap: Double = defaultClickGroupGap,
        safeInset: Double = defaultSafeInset
    ) -> [ZoomAnimationClip] {
        let ordered = clicks.sorted { $0.time < $1.time }
        guard !ordered.isEmpty else { return [] }
        // Temporal groups.
        var temporal: [[PointerClick]] = []
        for click in ordered {
            if let last = temporal.last?.last, click.time - last.time <= clickGroupGap {
                temporal[temporal.count - 1].append(click)
            } else {
                temporal.append([click])
            }
        }
        let visibleExtent = 1 / max(zoomScale, 1)
        let maxSpanX = visibleExtent * 0.50
        let maxSpanY = visibleExtent * 0.70
        var animations: [ZoomAnimationClip] = []
        var earliestNextStart = 0.0
        for group in temporal {
            guard let first = group.first, let last = group.last else { continue }
            // Spatial focus groups (accumulated span must fit).
            var focusGroups: [[PointerClick]] = []
            for click in group {
                if var g = focusGroups.last {
                    let xs = g.map { $0.location.x } + [click.location.x]
                    let ys = g.map { $0.location.y } + [click.location.y]
                    if xs.max()! - xs.min()! <= maxSpanX, ys.max()! - ys.min()! <= maxSpanY {
                        g.append(click)
                        focusGroups[focusGroups.count - 1] = g
                        continue
                    }
                }
                focusGroups.append([click])
            }
            var starts: [Double] = []
            starts.append(max(first.time - enterDuration * 0.18, earliestNextStart, 0))
            for focusGroup in focusGroups.dropFirst() {
                let minimumStart = (starts.last ?? 0) + 0.16
                starts.append(max(focusGroup.first!.time - enterDuration, minimumStart))
            }
            for index in focusGroups.indices {
                let start = starts[index]
                let isLast = index == focusGroups.count - 1
                let end = isLast
                    ? max(last.time + holdDuration, start + enterDuration)
                    : starts[index + 1]
                guard end - start > 0.01 else { continue }
                let focus = focusGroups[index].reduce(CGPoint.zero) { acc, c in
                    CGPoint(x: acc.x + c.location.x, y: acc.y + c.location.y)
                }
                let n = Double(focusGroups[index].count)
                let centroid = CGPoint(x: focus.x / n, y: focus.y / n)
                let clamped = CGPoint(
                    x: min(max(centroid.x, safeInset), 1 - safeInset),
                    y: min(max(centroid.y, safeInset), 1 - safeInset))
                animations.append(ZoomAnimationClip(
                    startTime: start, endTime: end, scale: zoomScale,
                    focus: clamped, enterDuration: enterDuration,
                    exitDuration: isLast ? exitDuration : 0))
            }
            earliestNextStart = animations.last?.endTime ?? last.time
        }
        return animations
    }
}

// MARK: - Screen 3D (true perspective)

/// Screen 3D state: position/size/X·Y tilt/Z rotation/true perspective
/// (v1 `ScreenMotionState`). `perspective` 0...1 maps to a focal length;
/// 0.65 is the v1 default.
public struct Screen3DState: Codable, Equatable {
    public var position: CGPoint
    public var scale: Double
    public var rotationX: Double
    public var rotationY: Double
    public var rotationZ: Double
    public var perspective: Double

    public init(
        position: CGPoint = CGPoint(x: 0.5, y: 0.5),
        scale: Double = 1,
        rotationX: Double = 0,
        rotationY: Double = 0,
        rotationZ: Double = 0,
        perspective: Double = 0.65
    ) {
        self.position = position
        self.scale = max(0.01, scale)
        self.rotationX = rotationX
        self.rotationY = rotationY
        self.rotationZ = rotationZ
        self.perspective = clamp01(perspective)
    }

    /// Focal length in normalized units (perspective 0.65 -> ~1.538).
    public var focalLength: Double { 1.0 / max(perspective, 0.01) }
}

/// Projects one point (normalized canvas coords, origin top-left)
/// through the 3D state with TRUE perspective divide — never the
/// cosine-shortening approximation (which would give x' = x*cosθ).
public func project3DPoint(_ point: CGPoint, state: Screen3DState) -> CGPoint {
    let rx = (point.x - state.position.x) * state.scale
    let ry = (point.y - state.position.y) * state.scale
    // Rotate around Z (in-plane), then X, then Y.
    let zr = state.rotationZ * Double.pi / 180
    var x = rx * cos(zr) - ry * sin(zr)
    var y = rx * sin(zr) + ry * cos(zr)
    var z = 0.0
    let xr = state.rotationX * Double.pi / 180
    let yAfterX = y * cos(xr)
    let zAfterX = y * sin(xr)
    y = yAfterX
    z = zAfterX
    let yr = state.rotationY * Double.pi / 180
    let xAfterY = x * cos(yr) + z * sin(yr)
    let zAfterY = -x * sin(yr) + z * cos(yr)
    x = xAfterY
    z = zAfterY
    // Perspective divide: points nearer the viewer (z > 0) grow.
    let f = state.focalLength
    let s = f / max(f - z, 0.01)
    return CGPoint(x: state.position.x + x * s, y: state.position.y + y * s)
}

/// The four corners of `rect` after 3D projection (TL, TR, BR, BL).
public func projectedCorners(of rect: CGRect, state: Screen3DState) -> [CGPoint] {
    [
        project3DPoint(CGPoint(x: rect.minX, y: rect.minY), state: state),
        project3DPoint(CGPoint(x: rect.maxX, y: rect.minY), state: state),
        project3DPoint(CGPoint(x: rect.maxX, y: rect.maxY), state: state),
        project3DPoint(CGPoint(x: rect.minX, y: rect.maxY), state: state),
    ]
}

/// Cosine-shortening approximation (what NOT to do): for the test that
/// proves the projection is true perspective.
public func cosineCorners(of rect: CGRect, state: Screen3DState) -> [CGPoint] {
    let cx = state.position.x, cy = state.position.y
    let cosY = cos(state.rotationY * Double.pi / 180)
    let cosX = cos(state.rotationX * Double.pi / 180)
    return [
        CGPoint(x: cx + (rect.minX - cx) * state.scale * cosY, y: cy + (rect.minY - cy) * state.scale * cosX),
        CGPoint(x: cx + (rect.maxX - cx) * state.scale * cosY, y: cy + (rect.minY - cy) * state.scale * cosX),
        CGPoint(x: cx + (rect.maxX - cx) * state.scale * cosY, y: cy + (rect.maxY - cy) * state.scale * cosX),
        CGPoint(x: cx + (rect.minX - cx) * state.scale * cosY, y: cy + (rect.maxY - cy) * state.scale * cosX),
    ]
}

// MARK: - Cursor track (stored separately from the video)

public enum CursorStyle: String, Codable, CaseIterable {
    case arrow, ring, dot
}

public struct CursorEvent: Codable, Equatable {
    public var time: Double
    public var position: CGPoint
    public var clicked: Bool

    public init(time: Double, position: CGPoint, clicked: Bool = false) {
        self.time = time
        self.position = position
        self.clicked = clicked
    }
}

/// The cursor's own track: trajectory stored separately from the video,
/// with style/size/still-hide/time-calibration/click feedback (v1).
public struct CursorTrack: Codable, Equatable {
    public var events: [CursorEvent]
    public var style: CursorStyle
    /// v1 default 1.25, clamped 0.25...6.
    public var size: Double
    public var hideWhenIdle: Bool
    /// Seconds of stillness before hiding (when hideWhenIdle).
    public var idleDelay: Double
    /// Time calibration: milliseconds added to every event time.
    public var timeOffsetMs: Double
    public var clickFeedback: Bool

    public init(
        events: [CursorEvent] = [],
        style: CursorStyle = .arrow,
        size: Double = 1.25,
        hideWhenIdle: Bool = true,
        idleDelay: Double = 2.0,
        timeOffsetMs: Double = 0,
        clickFeedback: Bool = true
    ) {
        self.events = events.sorted { $0.time < $1.time }
        self.style = style
        self.size = min(6, max(0.25, size))
        self.hideWhenIdle = hideWhenIdle
        self.idleDelay = max(0, idleDelay)
        self.timeOffsetMs = timeOffsetMs
        self.clickFeedback = clickFeedback
    }

    /// Calibrated event times (offset applied).
    public var calibratedEvents: [CursorEvent] {
        events.map { CursorEvent(time: $0.time + timeOffsetMs / 1000, position: $0.position, clicked: $0.clicked) }
    }

    /// Linear-interpolated position at `t` (nil when no events cover t).
    public func position(at t: Double) -> CGPoint? {
        let ev = calibratedEvents
        guard !ev.isEmpty else { return nil }
        if t <= ev[0].time { return ev[0].position }
        if t >= ev.last!.time { return ev.last!.position }
        for i in 0..<(ev.count - 1) {
            let a = ev[i], b = ev[i + 1]
            if t >= a.time, t <= b.time {
                let f = (t - a.time) / max(1e-9, b.time - a.time)
                return CGPoint(x: a.position.x + (b.position.x - a.position.x) * f,
                               y: a.position.y + (b.position.y - a.position.y) * f)
            }
        }
        return ev.last!.position
    }

    /// Visible at `t`: false when idle-hide is on and the cursor has not
    /// moved for `idleDelay` seconds.
    public func isVisible(at t: Double) -> Bool {
        guard hideWhenIdle else { return true }
        let ev = calibratedEvents
        guard let lastMove = ev.last(where: { $0.time <= t }) else { return true }
        // Stillness = no *position change* since lastMove; find the last
        // event whose position differs from the current one.
        var stillSince = lastMove.time
        for e in ev.reversed() where e.time <= t {
            if e.position != lastMove.position { break }
            stillSince = e.time
        }
        return t - stillSince < idleDelay
    }

    /// Click feedback active at `t`: a click within the last 0.3 s.
    public func clickActive(at t: Double) -> Bool {
        guard clickFeedback else { return false }
        return calibratedEvents.contains { $0.clicked && t >= $0.time && t - $0.time < 0.3 }
    }
}

/// The cursor as drawn on one frame (runtime value for the renderer).
public struct CursorOverlay: Equatable {
    public var position: CGPoint
    public var style: CursorStyle
    public var size: Double
    public var clickActive: Bool
}

// MARK: - Soften / spotlight following the camera

/// Focus follow (v1 FocusEffect semantics at the CatCut level):
/// soften strength 0.55, dimming 0.22, fade in/out 0.3 s. Follows the
/// camera focus; when a 3D focus is active it owns the single effect —
/// never two full-frame blurs stacked.
public struct FocusFollow: Codable, Equatable {
    public var strength: Double
    public var dimming: Double
    public var fadeDuration: Double
    public var enabled: Bool

    public init(strength: Double = 0.55, dimming: Double = 0.22, fadeDuration: Double = 0.3, enabled: Bool = true) {
        self.strength = clamp01(strength)
        self.dimming = clamp01(dimming)
        self.fadeDuration = max(0, fadeDuration)
        self.enabled = enabled
    }

    /// Spotlight alpha for a camera move in progress 0...1 (ramps in
    /// over `fadeDuration` of the move, out over the last `fadeDuration`).
    public func alpha(moveProgress: Double) -> Double {
        guard enabled else { return 0 }
        let p = clamp01(moveProgress)
        let f = fadeDuration
        guard f > 0 else { return strength }
        let rampIn = min(1, p / max(f, 1e-9))
        let rampOut = min(1, (1 - p) / max(f, 1e-9))
        return strength * min(rampIn, rampOut)
    }
}

// MARK: - Stabilization, denoise, 360°

public struct StabilizerSettings: Codable, Equatable {
    /// 0...1 smoothing strength (0 = raw, 1 = fully smoothed).
    public var smoothing: Double
    /// Maximum crop-in to hide the correction borders (0...0.2).
    public var maxCrop: Double

    public init(smoothing: Double = 0.5, maxCrop: Double = 0.1) {
        self.smoothing = clamp01(smoothing)
        self.maxCrop = min(0.2, max(0, maxCrop))
    }
}

/// One raw camera-position sample (normalized).
public struct StabilizationSample: Codable, Equatable {
    public var time: Double
    public var x: Double
    public var y: Double

    public init(time: Double, x: Double, y: Double) {
        self.time = time
        self.x = x
        self.y = y
    }
}

/// Exponential-moving-average smoothing of a shaky trajectory.
/// Returns the smoothed samples (same times).
public func smoothTrajectory(_ samples: [StabilizationSample], smoothing: Double) -> [StabilizationSample] {
    guard !samples.isEmpty else { return [] }
    // `smoothing` is how much smoothing: 1 = fully smoothed (output
    // barely moves), 0 = raw passthrough. The EMA step is therefore
    // (1 - smoothing), not smoothing itself.
    let a = 1 - clamp01(smoothing)
    var out: [StabilizationSample] = []
    var sx = samples[0].x, sy = samples[0].y
    for s in samples {
        sx = sx + a * (s.x - sx)
        sy = sy + a * (s.y - sy)
        out.append(StabilizationSample(time: s.time, x: sx, y: sy))
    }
    return out
}

/// Correction offset for one frame: smoothed minus raw (apply the
/// negative to the picture to cancel the shake).
public func stabilizationOffset(raw: StabilizationSample, smoothed: StabilizationSample) -> CGPoint {
    CGPoint(x: smoothed.x - raw.x, y: smoothed.y - raw.y)
}

public struct DenoiseSettings: Codable, Equatable {
    /// 0...1 strength (0 = off).
    public var strength: Double

    public init(strength: Double = 0.5) {
        self.strength = clamp01(strength)
    }
}

/// Spatiotemporal denoise for one pixel: spatial neighbour mean and the
/// previous frame's value, blended by `strength`.
public func denoisePixel(
    current: Double, spatialMean: Double, previous: Double?,
    strength: Double
) -> Double {
    let s = clamp01(strength)
    guard s > 0 else { return current }
    var v = current + (spatialMean - current) * s * 0.5
    if let prev = previous {
        v = v + (prev - v) * s * 0.5
    }
    return v
}

public enum EquirectDetection: String, Equatable {
    case none, likely, certain
}

/// Equirectangular detection: 2:1 aspect is the 360° signature.
public func detectEquirectangular(width: Int, height: Int) -> EquirectDetection {
    guard width > 0, height > 0 else { return .none }
    let aspect = Double(width) / Double(height)
    if abs(aspect - 2.0) < 0.02 { return .certain }
    if abs(aspect - 2.0) <= 0.1 + 1e-9 { return .likely } // epsilon: 1900/1000 reads 0.10000000000000009
    return .none
}

/// Spherical Video V2 `sv3d` metadata box (106 bytes, per the v1 export
/// spec). Layout: sv3d header (size + type + version/flags), an `svhd`
/// header box, and a `proj` box holding an equirectangular projection
/// box. The box is injected on export (S4 muxing); this builder is
/// tested here for exact size and box structure.
public func sphericalV2Box() -> Data {
    func u32(_ v: UInt32) -> [UInt8] {
        [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
    func box(type: String, payload: [UInt8]) -> [UInt8] {
        var out = u32(UInt32(payload.count + 8))
        out.append(contentsOf: Array(type.utf8))
        out.append(contentsOf: payload)
        return out
    }
    // svhd: version/flags (4) + metadata string "equirectangular" + NUL.
    var svhdPayload: [UInt8] = [0, 0, 0, 0]
    svhdPayload.append(contentsOf: Array("equirectangular".utf8))
    svhdPayload.append(0)
    // equi box: version/flags + top/bottom/left/right bounds (degrees * 100).
    // Full sphere: top 0, bottom 18000, left 0, right 36000... stored as
    // 4 x int32 after the projection type in the proj box.
    var equiPayload: [UInt8] = [0, 0, 0, 0]
    for v: Int32 in [0, 18000, 0, 36000] {
        let u = UInt32(bitPattern: v)
        equiPayload.append(contentsOf: u32(u))
    }
    let equi = box(type: "equi", payload: equiPayload)
    // proj: version/flags + projection type 0 (equirectangular) + equi box.
    var projPayload: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0]
    projPayload.append(contentsOf: equi)
    let proj = box(type: "proj", payload: projPayload)
    let svhd = box(type: "svhd", payload: svhdPayload)
    var inner = svhd + proj
    // Pad the sv3d payload to reach exactly 106 bytes total
    // (8-byte box header + 4 version/flags + inner payload).
    let total = 12 + inner.count
    if total < 106 {
        inner.append(contentsOf: [UInt8](repeating: 0, count: 106 - total))
    }
    var out = u32(106)
    out.append(contentsOf: Array("sv3d".utf8))
    out.append(contentsOf: [0, 0, 0, 0])
    out.append(contentsOf: inner)
    return Data(out)
}

// MARK: - One-click presets

/// One packaged preset: subtitle style + mask + zoom amplitude.
/// Individually editable after applying; JSON exportable.
public struct TalkPreset: Codable, Equatable {
    public var id: String
    public var name: String
    public var subtitleFontSize: Double
    public var subtitlePositionY: Double
    public var wordHighlight: Bool
    public var mask: ShapeMask?
    public var zoomAmplitude: Double
    public var aspect: String

    public init(
        id: String, name: String, subtitleFontSize: Double, subtitlePositionY: Double,
        wordHighlight: Bool, mask: ShapeMask?, zoomAmplitude: Double, aspect: String
    ) {
        self.id = id
        self.name = name
        self.subtitleFontSize = subtitleFontSize
        self.subtitlePositionY = subtitlePositionY
        self.wordHighlight = wordHighlight
        self.mask = mask
        self.zoomAmplitude = zoomAmplitude
        self.aspect = aspect
    }
}

public enum TalkPresets {
    public static let all: [TalkPreset] = [
        TalkPreset(
            id: "talking-head-round-frame",
            name: "口播 · 圆框小窗",
            subtitleFontSize: 36, subtitlePositionY: 0.82,
            wordHighlight: false,
            mask: ShapeMask(
                kind: .circle, center: CGPoint(x: 0.72, y: 0.68),
                size: CGSize(width: 0.34, height: 0.34), feather: 0.02),
            zoomAmplitude: 1.3, aspect: "16:9"),
        TalkPreset(
            id: "talking-head-big-text",
            name: "口播 · 大字强调",
            subtitleFontSize: 64, subtitlePositionY: 0.5,
            wordHighlight: false,
            mask: nil,
            zoomAmplitude: 1.4, aspect: "16:9"),
        TalkPreset(
            id: "vertical-word-highlight",
            name: "竖屏 · 逐词高亮",
            subtitleFontSize: 48, subtitlePositionY: 0.85,
            wordHighlight: true,
            mask: nil,
            zoomAmplitude: 1.25, aspect: "9:16"),
    ]

    public static func preset(id: String) -> TalkPreset? {
        all.first { $0.id == id }
    }
}

// MARK: - Per-layer / per-clip settings (stored on S2Clip, evaluated into the scene)

/// Everything the S3 pipeline needs for one clip layer.
public struct ColorLayerSettings: Codable, Equatable {
    public var grade: AdvancedColor
    public var shapeMask: ShapeMask?
    public var crop: LayerCrop?
    public var keying: KeyingSettings?
    public var beauty: BeautySettings?
    public var denoise: DenoiseSettings?
    public var canvas: CanvasComposition?
    /// S8: trackable local colour windows (plan §1.3-2). Nil = none.
    public var localColourWindows: [LocalColourWindowPlan]? = nil
    /// S8: tracked beauty plan (plan §1.3-3). Nil = beauty uses the
    /// static portrait mask, as before.
    public var trackedBeauty: TrackedBeautyPlan? = nil

    public init(
        grade: AdvancedColor = AdvancedColor(),
        shapeMask: ShapeMask? = nil,
        crop: LayerCrop? = nil,
        keying: KeyingSettings? = nil,
        beauty: BeautySettings? = nil,
        denoise: DenoiseSettings? = nil,
        canvas: CanvasComposition? = nil,
        localColourWindows: [LocalColourWindowPlan]? = nil,
        trackedBeauty: TrackedBeautyPlan? = nil
    ) {
        self.grade = grade
        self.shapeMask = shapeMask
        self.crop = crop
        self.keying = keying
        self.beauty = beauty
        self.denoise = denoise
        self.canvas = canvas
        self.localColourWindows = localColourWindows
        self.trackedBeauty = trackedBeauty
    }

    public var hasWork: Bool {
        !grade.isIdentity || shapeMask != nil || crop != nil || keying != nil
            || beauty != nil || denoise != nil || canvas != nil
            || !(localColourWindows?.isEmpty ?? true) || trackedBeauty != nil
    }

    /// Hand-written decode: every field falls back to its default, so
    /// documents written before the S8 fields (or an empty `{}`) still
    /// decode. The synthesized decoder would require `grade` and throw
    /// keyNotFound on old documents.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grade = c.decodeOrDefault(AdvancedColor.self, forKey: .grade, default: AdvancedColor())
        shapeMask = try c.decodeIfPresent(ShapeMask.self, forKey: .shapeMask)
        crop = try c.decodeIfPresent(LayerCrop.self, forKey: .crop)
        keying = try c.decodeIfPresent(KeyingSettings.self, forKey: .keying)
        beauty = try c.decodeIfPresent(BeautySettings.self, forKey: .beauty)
        denoise = try c.decodeIfPresent(DenoiseSettings.self, forKey: .denoise)
        canvas = try c.decodeIfPresent(CanvasComposition.self, forKey: .canvas)
        localColourWindows = try c.decodeIfPresent([LocalColourWindowPlan].self, forKey: .localColourWindows)
        trackedBeauty = try c.decodeIfPresent(TrackedBeautyPlan.self, forKey: .trackedBeauty)
    }
}

/// Authored camera motion for one clip.
public struct CameraMotionSettings: Codable, Equatable {
    public var autoZoomClips: [ZoomAnimationClip]
    public var screen3D: Screen3DState?
    public var stabilize: StabilizerSettings?
    public var stabilizeSamples: [StabilizationSample]
    public var focusFollow: FocusFollow?

    public init(
        autoZoomClips: [ZoomAnimationClip] = [],
        screen3D: Screen3DState? = nil,
        stabilize: StabilizerSettings? = nil,
        stabilizeSamples: [StabilizationSample] = [],
        focusFollow: FocusFollow? = nil
    ) {
        self.autoZoomClips = autoZoomClips
        self.screen3D = screen3D
        self.stabilize = stabilize
        self.stabilizeSamples = stabilizeSamples
        self.focusFollow = focusFollow
    }

    public var hasWork: Bool {
        !autoZoomClips.isEmpty || screen3D != nil || stabilize != nil || focusFollow != nil
    }
}

/// Runtime camera state for one frame (evaluated from CameraMotionSettings).
public struct CameraLayerState: Equatable {
    public var scale: Double
    public var focus: CGPoint?
    /// Projected corners (TL, TR, BR, BL, normalized) when a 3D tilt is active.
    public var corners: [CGPoint]?
    public var stabilizeOffset: CGPoint

    public init(scale: Double = 1, focus: CGPoint? = nil, corners: [CGPoint]? = nil, stabilizeOffset: CGPoint = .zero) {
        self.scale = scale
        self.focus = focus
        self.corners = corners
        self.stabilizeOffset = stabilizeOffset
    }
}

public enum CameraEvaluator {
    /// Evaluates authored camera motion at clip-local time `t`.
    public static func state(for settings: CameraMotionSettings, at t: Double, motion: MotionStyle = .v1Default) -> CameraLayerState {
        var scale = 1.0
        var focus: CGPoint? = nil
        for clip in settings.autoZoomClips where t >= clip.startTime && t < clip.endTime {
            scale = clip.scale(at: t, motion: motion)
            focus = clip.focus
        }
        var offset = CGPoint.zero
        if let stab = settings.stabilize, !settings.stabilizeSamples.isEmpty {
            let raw = sampleTrajectory(settings.stabilizeSamples, at: t)
            let smoothed = smoothTrajectory(settings.stabilizeSamples, smoothing: stab.smoothing)
            let s = sampleTrajectory(smoothed, at: t)
            if let r = raw, let sm = s {
                offset = stabilizationOffset(raw: r, smoothed: sm)
            }
        }
        return CameraLayerState(scale: scale, focus: focus, corners: nil, stabilizeOffset: offset)
    }

    private static func sampleTrajectory(_ samples: [StabilizationSample], at t: Double) -> StabilizationSample? {
        guard !samples.isEmpty else { return nil }
        if t <= samples[0].time { return samples[0] }
        if t >= samples.last!.time { return samples.last! }
        for i in 0..<(samples.count - 1) {
            let a = samples[i], b = samples[i + 1]
            if t >= a.time, t <= b.time {
                let f = (t - a.time) / max(1e-9, b.time - a.time)
                return StabilizationSample(time: t, x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
            }
        }
        return samples.last!
    }

    /// Zooms a layer rect around a focus point by `scale` (focus stays put).
    public static func zoomedRect(_ rect: CGRect, focus: CGPoint, scale: Double) -> CGRect {
        CGRect(
            x: focus.x + (rect.minX - focus.x) * scale,
            y: focus.y + (rect.minY - focus.y) * scale,
            width: rect.width * scale,
            height: rect.height * scale)
    }
}
