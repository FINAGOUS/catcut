import CoreGraphics
import CoreImage
import XCTest
@testable import CatCutKit

// MARK: - S3 colour & picture tests (quantitative assertions only)
//
// Helpers reused from TimelineTests.swift (same target): solidImage,
// pixelBytes, pixel, maxChannelDiff, renderScene, makeClip,
// twoClipDocument, SolidColorFrameSource.

func rgbaBuffer(r: UInt8, g: UInt8, b: UInt8, width: Int, height: Int) -> [UInt8] {
    ColorRender.solidRGBA(r: r, g: g, b: b, width: width, height: height)
}

func solidColorImage(r: CGFloat, g: CGFloat, b: CGFloat, width: Int = 64, height: Int = 36) -> CGImage {
    solidImage(r: r, g: g, b: b, width: width, height: height)
}

final class ColorTests: XCTestCase {

    // MARK: Colour wheels

    func testWheelWeights() {
        // v1 smoothstep values (see ColorGrade.swift).
        XCTAssertEqual(colorWheelWeight(.shadows, lightness: 0.25), 0.9446, accuracy: 0.001)
        XCTAssertEqual(colorWheelWeight(.midtones, lightness: 0.25), 0.0741, accuracy: 0.001)
        XCTAssertEqual(colorWheelWeight(.highlights, lightness: 0.25), 0, accuracy: 0.001)
        XCTAssertEqual(colorWheelWeight(.shadows, lightness: 0.5), 0.0554, accuracy: 0.001)
        XCTAssertEqual(colorWheelWeight(.midtones, lightness: 0.5), 1.0, accuracy: 0.001)
        XCTAssertEqual(colorWheelWeight(.highlights, lightness: 0.5), 0.0554, accuracy: 0.001)
        XCTAssertEqual(colorWheelWeight(.shadows, lightness: 0.75), 0, accuracy: 0.001)
        XCTAssertEqual(colorWheelWeight(.midtones, lightness: 0.75), 0.0741, accuracy: 0.001)
        XCTAssertEqual(colorWheelWeight(.highlights, lightness: 0.75), 0.9446, accuracy: 0.001)
    }

    func testWheelShiftsOnlyItsZone() throws {
        // Dark red + shadow wheel hue +120° -> green; bright red untouched.
        var grade = AdvancedColor()
        grade.colorWheels.shadows = ColorWheelZone(hueShift: 120, saturation: 1)
        let dark = try applyAdvancedColor(grade, r: 0.5, g: 0, b: 0)
        XCTAssertGreaterThan(dark.g, 0.3, "dark red moved toward green")
        XCTAssertLessThan(dark.r, 0.2)
        let bright = try applyAdvancedColor(grade, r: 1, g: 0, b: 0)
        XCTAssertGreaterThan(bright.r, 0.9, "bright red is outside the shadow zone")
        XCTAssertLessThan(bright.g, 0.15, "only a 6.6° nudge from the weak shadow weight")
    }

    // MARK: Curves

    func testCurveInterpolation() throws {
        let points = [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.5, y: 0.75), CurvePoint(x: 1, y: 1)]
        XCTAssertEqual(try applyCurve(points, 0.25), 0.375, accuracy: 1e-9)
        XCTAssertEqual(try applyCurve(points, 0.75), 0.875, accuracy: 1e-9)
        XCTAssertEqual(try applyCurve(points, 0), 0, accuracy: 1e-9)
        XCTAssertEqual(try applyCurve(points, 1), 1, accuracy: 1e-9)
        XCTAssertEqual(try applyCurve(identityCurve(), 0.37), 0.37, accuracy: 1e-9)
        XCTAssertThrowsError(try applyCurve([], 0.5), "empty curve must throw")
        XCTAssertThrowsError(
            try applyCurve([CurvePoint(x: 0.5, y: 0), CurvePoint(x: 0.5, y: 1)], 0.5),
            "duplicate x must throw")
    }

    // MARK: White balance

    func testWhiteBalanceDirection() throws {
        var warm = AdvancedColor()
        warm.whiteBalance = WhiteBalance(temperature: 1, tint: 0)
        let out = try applyAdvancedColor(warm, r: 0.5, g: 0.5, b: 0.5)
        XCTAssertGreaterThan(out.r - out.b, 0.2, "temperature +1 raises R over B")
        var magenta = AdvancedColor()
        magenta.whiteBalance = WhiteBalance(temperature: 0, tint: 1)
        let out2 = try applyAdvancedColor(magenta, r: 0.5, g: 0.5, b: 0.5)
        XCTAssertLessThan(out2.g, 0.45, "tint +1 (magenta) pulls green down")
        XCTAssertGreaterThan(out2.r, 0.5)
    }

    // MARK: LUT baking & .cube

    func testLUTBakingAccuracy() throws {
        var grade = AdvancedColor()
        grade.curves.red = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 0.5)]
        let lut = try buildColorLUT(grade, size: 17)
        let red = lut.sample(r: 1, g: 0, b: 0)
        XCTAssertEqual(red.r, 0.5, accuracy: 0.02, "red channel halved by the baked LUT")
        XCTAssertEqual(red.g, 0, accuracy: 0.01)
        XCTAssertEqual(red.b, 0, accuracy: 0.01)
        let identity = try buildColorLUT(AdvancedColor(), size: 17)
        let mid = identity.sample(r: 0.3, g: 0.6, b: 0.9)
        XCTAssertEqual(mid.r, 0.3, accuracy: 0.02)
        XCTAssertEqual(mid.g, 0.6, accuracy: 0.02)
        XCTAssertEqual(mid.b, 0.9, accuracy: 0.02)
        XCTAssertThrowsError(try buildColorLUT(grade, size: 32), "only 17/33 grids bake")
    }

    func testCubeParseRoundTrip() throws {
        let lut = try buildColorLUT(AdvancedColor(), size: 17)
        let text = lutToCube(lut, title: "round trip")
        let parsed = try parseCube(text)
        XCTAssertEqual(parsed.size, 17)
        let a = lut.sample(r: 0.2, g: 0.4, b: 0.8)
        let b = parsed.sample(r: 0.2, g: 0.4, b: 0.8)
        XCTAssertEqual(a.r, b.r, accuracy: 0.001)
        XCTAssertEqual(a.g, b.g, accuracy: 0.001)
        XCTAssertEqual(a.b, b.b, accuracy: 0.001)
        XCTAssertThrowsError(try parseCube("TITLE x\n1.0 0.0 0.0\n"), "missing LUT_3D_SIZE must throw")
        XCTAssertThrowsError(try parseCube("LUT_3D_SIZE 32\n"), "size 32 must throw")
        XCTAssertThrowsError(try parseCube("LUT_3D_SIZE 17\n0.0 0.0 0.0\n"), "short row count must throw")
        XCTAssertThrowsError(try parseCube("LUT_3D_SIZE 17\nnot a row\n"), "non-numeric row must throw")
    }

    func testLUTCache() throws {
        var grade = AdvancedColor()
        grade.curves.red = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 0.5)]
        let a = try LUTCache.shared.lut(for: grade)
        let b = try LUTCache.shared.lut(for: grade)
        XCTAssertEqual(a, b, "same grade bakes to the same LUT")
        let c = try LUTCache.shared.lut(for: AdvancedColor())
        XCTAssertNotEqual(a, c, "different grade bakes differently")
    }

    // MARK: HDR & log

    func testHDRTonemapValues() {
        XCTAssertEqual(hableTonemap(0), 0, accuracy: 1e-9)
        XCTAssertEqual(hableTonemap(0.18), 0.0731, accuracy: 0.002)
        XCTAssertEqual(hableTonemap(1.0), 0.3315, accuracy: 0.002)
        XCTAssertEqual(hableTonemap(8.0), 1.0, accuracy: 0.001, "white point maps to exactly 1")
        XCTAssertEqual(hableTonemap(16.0), 1.0, accuracy: 1e-9, "output clamps at 1")
        XCTAssertLessThan(hableTonemap(0.5), hableTonemap(2.0), "tonemap is monotonic")
        XCTAssertEqual(sdrToHDRValue(0.5), 0.5, accuracy: 1e-9, "SDR->HDR tagging changes no value")
    }

    func testSLog3Anchors() {
        // Sony's published anchors: 18% grey -> 420/1023, 90% -> 598/1023.
        XCTAssertEqual(sLog3Encode(0.18), 420.0 / 1023.0, accuracy: 0.0005)
        XCTAssertEqual(sLog3Encode(0.9), 598.0 / 1023.0, accuracy: 0.001)
        XCTAssertEqual(sLog3Encode(0), 95.0 / 1023.0, accuracy: 0.001)
        for x in [0.02, 0.18, 1.0, 8.0] {
            XCTAssertEqual(sLog3Decode(sLog3Encode(x)), x, accuracy: 1e-6, "round-trip at \(x)")
        }
        XCTAssertLessThan(sLog3Encode(0.1), sLog3Encode(0.5), "log curve is monotonic")
    }

    // MARK: Scopes

    func testScopesNumbers() {
        let red = rgbaBuffer(r: 255, g: 0, b: 0, width: 8, height: 8)
        let s = analyzePixels(rgba: red, width: 8, height: 8)
        XCTAssertEqual(s.meanLuma, 0.2126, accuracy: 0.005, "Rec.709 luma of pure red")
        XCTAssertEqual(s.meanSaturation, 1.0, accuracy: 0.001)
        XCTAssertEqual(s.dominantHueDegrees ?? -1, 0, accuracy: 2)
        XCTAssertEqual(s.hueHistogram[0], 1.0, accuracy: 0.001, "all hue weight in the red bin")
        XCTAssertEqual(s.highlightClip, 0, accuracy: 0)
        XCTAssertEqual(s.shadowClip, 0, accuracy: 0)
        let grey = rgbaBuffer(r: 128, g: 128, b: 128, width: 4, height: 4)
        let sg = analyzePixels(rgba: grey, width: 4, height: 4)
        XCTAssertEqual(sg.meanSaturation, 0, accuracy: 0.001)
        XCTAssertNil(sg.dominantHueDegrees, "grey has no dominant hue")
        let white = rgbaBuffer(r: 255, g: 255, b: 255, width: 4, height: 4)
        XCTAssertEqual(analyzePixels(rgba: white, width: 4, height: 4).highlightClip, 1.0, accuracy: 0.001)
        let black = rgbaBuffer(r: 0, g: 0, b: 0, width: 4, height: 4)
        XCTAssertEqual(analyzePixels(rgba: black, width: 4, height: 4).shadowClip, 1.0, accuracy: 0.001)
    }

    func testScopeImages() {
        let red = rgbaBuffer(r: 255, g: 0, b: 0, width: 64, height: 36)
        let wave = ScopesRenderer.waveformImage(rgba: red, width: 64, height: 36)
        XCTAssertNotNil(wave)
        XCTAssertEqual(wave?.width, 64)
        XCTAssertEqual(wave?.height, 36)
        // Pure red luma ~54/255: the bright waveform row sits ~7 rows
        // above the bottom (row 28 of 36, top-origin readback).
        let bytes = pixelBytes(of: wave!)
        let brightRow = pixel(bytes.bytes, width: bytes.width, x: 32, y: 28)
        XCTAssertGreaterThan(brightRow.r, 200, "waveform bright at the red luma row")
        let darkRow = pixel(bytes.bytes, width: bytes.width, x: 32, y: 5)
        XCTAssertLessThan(darkRow.r, 10, "waveform dark away from the luma row")
        XCTAssertNotNil(ScopesRenderer.vectorscopeImage(rgba: red, width: 64, height: 36))
        XCTAssertNotNil(ScopesRenderer.histogramImage(rgba: red, width: 64, height: 36))
    }

    // MARK: Shot matching & nodes

    func testHistogramMatchBake() throws {
        let dark = rgbaBuffer(r: 64, g: 64, b: 64, width: 8, height: 8)
        let bright = rgbaBuffer(r: 192, g: 192, b: 192, width: 8, height: 8)
        let lut = try bakeMatchToLUT(sourceRGBA: dark, targetRGBA: bright)
        let mapped = lut.sample(r: 64.0 / 255, g: 64.0 / 255, b: 64.0 / 255)
        XCTAssertEqual(mapped.r, 192.0 / 255, accuracy: 0.05, "dark source maps onto the bright target")
        XCTAssertEqual(mapped.g, 192.0 / 255, accuracy: 0.05)
    }

    func testNodeGraphSerialAndParallel() throws {
        var halfRed = AdvancedColor()
        halfRed.curves.red = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 0.5)]
        var lift = AdvancedColor()
        lift.brightness = 0.1
        let serial = GradeNodeGraph(nodes: [
            GradeNode(name: "half", grade: halfRed),
            GradeNode(name: "lift", grade: lift),
        ])
        let s = try serial.apply(r: 1, g: 0, b: 0)
        XCTAssertEqual(s.r, 0.6, accuracy: 0.01, "serial: half red then +0.1 lift")
        XCTAssertEqual(s.g, 0.1, accuracy: 0.01)
        let parallel = GradeNodeGraph(nodes: [
            GradeNode(name: "a", grade: halfRed, opacity: 0.5, parallelGroup: 0),
            GradeNode(name: "b", grade: lift, opacity: 0.5, parallelGroup: 0),
        ])
        let p = try parallel.apply(r: 1, g: 0, b: 0)
        // Both members grade the same group input (1,0,0): A -> (0.5,0,0)
        // blended at 0.5 gives (0.75,0,0); B -> (1,0.1,0.1) blended at
        // 0.5 onto that gives (0.875,0.05,0.05).
        XCTAssertEqual(p.r, 0.875, accuracy: 0.01, "parallel members grade the same input")
        XCTAssertEqual(p.g, 0.05, accuracy: 0.01)
        let disabled = GradeNodeGraph(nodes: [
            GradeNode(name: "off", grade: halfRed, enabled: false),
        ])
        let d = try disabled.apply(r: 1, g: 0, b: 0)
        XCTAssertEqual(d.r, 1, accuracy: 1e-9, "disabled node is ignored")
    }

    func testBlendModes() {
        XCTAssertEqual(GradeBlendMode.multiply.blend(base: 0.5, blend: 0.5, opacity: 1), 0.25, accuracy: 1e-9)
        XCTAssertEqual(GradeBlendMode.screen.blend(base: 0.5, blend: 0.5, opacity: 1), 0.75, accuracy: 1e-9)
        XCTAssertEqual(GradeBlendMode.normal.blend(base: 0.5, blend: 0.8, opacity: 0), 0.5, accuracy: 1e-9)
        XCTAssertEqual(GradeBlendMode.normal.blend(base: 0.5, blend: 0.8, opacity: 0.5), 0.65, accuracy: 1e-9)
    }

    // MARK: LUT library, stills, before/after

    func testLUTLibrary() throws {
        let identity = lutToCube(try buildColorLUT(AdvancedColor(), size: 17))
        var warm = AdvancedColor()
        warm.whiteBalance = WhiteBalance(temperature: 0.5)
        let warmCube = lutToCube(try buildColorLUT(warm, size: 17))
        var lib = LUTLibrary(entries: [
            LUTLibraryEntry(name: "Warm Sunset", category: "Warm", cubeText: warmCube),
            LUTLibraryEntry(name: "Cool Night", category: "Cool", cubeText: identity),
            LUTLibraryEntry(name: "Warm Glow", category: "Warm", favorite: true, cubeText: warmCube),
        ])
        XCTAssertEqual(lib.categories, ["Cool", "Warm"])
        XCTAssertEqual(lib.search("warm").count, 2)
        XCTAssertEqual(lib.search("").count, 3)
        XCTAssertEqual(lib.favorites().count, 1)
        XCTAssertEqual(lib.inCategory("Cool").count, 1)
        lib.toggleFavorite(id: lib.entries[1].id)
        XCTAssertEqual(lib.favorites().count, 2)
        let thumb = try lib.thumbnailPixels(for: lib.entries[0], width: 64, height: 16)
        XCTAssertEqual(thumb.count, 64 * 16 * 4)
        // The warm thumbnail is redder than the identity thumbnail.
        let thumbId = try lib.thumbnailPixels(for: lib.entries[1], width: 64, height: 16)
        let meanR: (ArraySlice<UInt8>) -> Double = { px in
            var sum = 0.0, n = 0.0
            for i in stride(from: 0, to: px.count, by: 4) { sum += Double(px[i]); n += 1 }
            return sum / n
        }
        XCTAssertGreaterThan(meanR(thumb[0...]), meanR(thumbId[0...]), "warm LUT thumbnail is redder")
    }

    func testReferenceStillsAndBeforeAfter() throws {
        let model = ColorPanelViewModel()
        model.grade.curves.red = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 0.5)]
        model.saveReferenceStill(name: "Half red")
        XCTAssertEqual(model.stills.stills.count, 1)
        XCTAssertNotNil(model.stills.still(named: "Half red"))
        model.grade = AdvancedColor()
        model.applyReferenceStill(model.stills.stills[0])
        XCTAssertEqual(model.grade.curves.red[1].y, 0.5, accuracy: 1e-9)
        let cmp = BeforeAfterCompare(before: AdvancedColor(), after: model.grade, split: 0.5)
        XCTAssertEqual(cmp.grade(atX: 0.25), AdvancedColor(), "left of split is before")
        XCTAssertEqual(cmp.grade(atX: 0.75), model.grade, "right of split is after")
    }

    // MARK: Keying & beauty

    func testChromaKeyAlpha() {
        let green = ChromaKeySettings(keyColor: .green, similarity: 0.1, feather: 0.1, despill: 0)
        XCTAssertEqual(chromaKeyAlpha(r: 0, g: 1, b: 0, settings: green), 0, accuracy: 1e-9, "pure green keys to 0")
        XCTAssertEqual(chromaKeyAlpha(r: 1, g: 0, b: 0, settings: green), 1, accuracy: 1e-9, "red subject stays 1")
        let blue = ChromaKeySettings(keyColor: .blue, similarity: 0.1, feather: 0.1, despill: 0)
        XCTAssertEqual(chromaKeyAlpha(r: 0, g: 0, b: 1, settings: blue), 0, accuracy: 1e-9, "pure blue keys to 0")
        XCTAssertEqual(chromaKeyAlpha(r: 1, g: 0, b: 0, settings: blue), 1, accuracy: 1e-9)
    }

    func testDespill() {
        let s = ChromaKeySettings(keyColor: .green, similarity: 0.1, feather: 0.1, despill: 1)
        let out = despill(r: 0.5, g: 0.9, b: 0.4, settings: s)
        XCTAssertEqual(out.g, 0.5, accuracy: 1e-9, "green spill pulled down to max(R,B)")
        XCTAssertEqual(out.r, 0.5, accuracy: 1e-9)
        let off = despill(r: 0.5, g: 0.9, b: 0.4, settings: ChromaKeySettings(despill: 0))
        XCTAssertEqual(off.g, 0.9, accuracy: 1e-9, "despill 0 leaves the pixel alone")
    }

    func testPortraitKeyMetrics() {
        // Synthetic person: central ellipse on a 64x48 mask.
        var alpha = [Float](repeating: 0, count: 64 * 48)
        for y in 0..<48 {
            for x in 0..<64 {
                let dx = (Double(x) - 31.5) / 12, dy = (Double(y) - 23.5) / 18
                if dx * dx + dy * dy <= 1 { alpha[y * 64 + x] = 1 }
            }
        }
        let mask = PortraitMask(width: 64, height: 48, alpha: alpha)
        let m = portraitKeyMetrics(mask)
        let expected = Double.pi * 12 * 18 / Double(64 * 48)
        XCTAssertEqual(m.foregroundShare, expected, accuracy: 0.03, "foreground share is the ellipse area")
        XCTAssertEqual(m.cornerBackground, 0, accuracy: 1e-9, "corners are background")
        XCTAssertLessThan(m.edgeUncertaintyShare, 0.05, "hard synthetic edge has no uncertainty band")
        XCTAssertEqual(portraitKeyMetrics(PortraitMask.empty(width: 8, height: 8)).foregroundShare, 0, accuracy: 0)
    }

    func testBeautyMaskLimits() {
        // Noisy patch: inside-mask pixels vary, outside-mask pixels vary.
        let w = 8, h = 8
        var rgba: [UInt8] = []
        for y in 0..<h {
            for x in 0..<w {
                let v: UInt8 = ((x + y) % 2 == 0) ? 100 : 200
                rgba.append(contentsOf: [v, v, v, 255])
            }
        }
        let before = rgba
        var maskAlpha = [Float](repeating: 0, count: w * h)
        for y in 0..<4 {
            for x in 0..<4 { maskAlpha[y * w + x] = 1 }
        }
        let mask = PortraitMask(width: w, height: h, alpha: maskAlpha)
        BufferOps.applyBeauty(&rgba, width: w, height: h, mask: mask, settings: BeautySettings(smoothing: 1, brightening: 0))
        // Outside the mask: byte-for-byte identical.
        for y in 4..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                XCTAssertEqual(rgba[i], before[i], "beauty never touches pixels outside the mask")
            }
        }
        // Inside the mask: the checkerboard is smoothed toward the mean.
        var insideVar = 0.0
        for y in 0..<4 {
            for x in 0..<4 {
                let i = (y * w + x) * 4
                insideVar += abs(Double(rgba[i]) - 150)
            }
        }
        XCTAssertLessThan(insideVar, 16 * 50, "smoothing pulls inside-mask pixels toward the mean")
        // No mask at all (beauty without a portrait mask) is a no-op by
        // construction: the pre-pass only calls beauty with a stored mask.
        var untouched = before
        BufferOps.applyBeauty(&untouched, width: w, height: h, mask: PortraitMask.empty(width: w, height: h), settings: BeautySettings(smoothing: 1))
        XCTAssertEqual(untouched, before)
    }

    func testKeyingOutline() {
        var alpha = [Float](repeating: 0, count: 16 * 16)
        for y in 6..<10 {
            for x in 6..<10 { alpha[y * 16 + x] = 1 }
        }
        let mask = PortraitMask(width: 16, height: 16, alpha: alpha)
        let ring1 = keyingOutline(mask: mask, thickness: 1)
        let ring2 = keyingOutline(mask: mask, thickness: 2)
        XCTAssertEqual(keyingOutline(mask: mask, thickness: 0).filter { $0 }.count, 0)
        XCTAssertGreaterThan(ring1.filter { $0 }.count, 0)
        XCTAssertGreaterThan(ring2.filter { $0 }.count, ring1.filter { $0 }.count, "thicker outline covers more pixels")
        // The ring never overlaps the subject itself.
        for i in 0..<256 where alpha[i] > 0.5 {
            XCTAssertFalse(ring2[i], "outline ring excludes the foreground")
        }
    }

    // MARK: Masks & canvas

    func testMaskGeometryCircle() {
        // A naive 0.5 x 0.5 mask on 1920x1080 is 960x540 px: NOT a circle.
        let naive = ShapeMask(kind: .circle, size: CGSize(width: 0.5, height: 0.5))
        XCTAssertFalse(maskIsTrueCircle(naive, canvasWidth: 1920, canvasHeight: 1080))
        // Square in pixels at 1080p: 480x480.
        let square = ShapeMask(kind: .circle, size: CGSize(width: 0.25, height: 0.4444444444))
        XCTAssertTrue(maskIsTrueCircle(square, canvasWidth: 1920, canvasHeight: 1080))
        XCTAssertTrue(maskIsTrueCircle(square, canvasWidth: 3840, canvasHeight: 2160), "same mask is a true circle at 4K too")
        let px = maskPixelSize(square, canvasWidth: 1920, canvasHeight: 1080)
        XCTAssertEqual(px.width, 480, accuracy: 0.5)
        XCTAssertEqual(px.height, 480, accuracy: 0.5)
        // Alpha: centre 1, far corner 0, feather zone strictly between.
        XCTAssertEqual(shapeMaskAlpha(square, at: CGPoint(x: 0.5, y: 0.5)), 1, accuracy: 1e-9)
        XCTAssertEqual(shapeMaskAlpha(square, at: CGPoint(x: 0.05, y: 0.05)), 0, accuracy: 1e-9)
        let feathered = ShapeMask(kind: .circle, center: CGPoint(x: 0.5, y: 0.5), size: CGSize(width: 0.25, height: 0.4444444444), feather: 0.02)
        let edge = shapeMaskAlpha(feathered, at: CGPoint(x: 0.5 + 0.125, y: 0.5))
        XCTAssertGreaterThan(edge, 0)
        XCTAssertLessThan(edge, 1, "feathered edge is strictly between 0 and 1")
    }

    func testMaskMorph() {
        let mask = ShapeMask(kind: .rect, morphTo: .circle, morphDuration: 2)
        XCTAssertEqual(mask.kind(at: 0), .rect)
        XCTAssertEqual(mask.kind(at: 2), .circle)
    }

    func testCanvasCompositionAndMockup() {
        let canvas = CanvasComposition(crop: CGRect(x: 0, y: 0, width: 1, height: 1), padding: 0.05)
        let r = canvas.composedRect()
        XCTAssertEqual(r.minX, 0.05, accuracy: 1e-9)
        XCTAssertEqual(r.width, 0.9, accuracy: 1e-9)
        let mock = MockupFrame(device: .laptop16x10, frameRect: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))
        let screen = mock.screenRect()
        XCTAssertTrue(mock.frameRect.contains(screen), "screen rect sits inside the frame")
        XCTAssertEqual(screen.width / screen.height, 1.6, accuracy: 0.01, "screen keeps the 16:10 aspect")
        let sticker = Sticker(rect: CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2))
        XCTAssertEqual(sticker.pixelRect(canvasWidth: 1920, canvasHeight: 1080).width, 384, accuracy: 1e-9)
    }

    func testLayerCropActsOnSource() {
        let image = solidColorImage(r: 1, g: 0, b: 0, width: 64, height: 36)
        let cropped = BufferOps.cropSource(image, crop: LayerCrop(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)))
        XCTAssertEqual(cropped?.width, 32)
        XCTAssertEqual(cropped?.height, 18)
        let full = BufferOps.cropSource(image, crop: LayerCrop())
        XCTAssertEqual(full?.width, 64, "identity crop returns the source untouched")
    }

    // MARK: Camera

    func testSpringParamsMatchV1() {
        let m = MotionStyle.v1Default
        XCTAssertEqual(m.screenSpringMass, 2.4, accuracy: 1e-9)
        XCTAssertEqual(m.screenSpringStiffness, 210, accuracy: 1e-9)
        XCTAssertEqual(m.screenSpringDamping, 42, accuracy: 1e-9)
        XCTAssertEqual(m.cursorSpringMass, 2.8, accuracy: 1e-9)
        XCTAssertEqual(m.cursorSpringStiffness, 450, accuracy: 1e-9)
        XCTAssertEqual(m.cursorSpringDamping, 66, accuracy: 1e-9)
        XCTAssertLessThan(m.screenDampingRatio, 1, "screen spring is under-damped")
        XCTAssertLessThan(m.cursorDampingRatio, 1, "cursor spring is under-damped")
        XCTAssertEqual(m.screenDampingRatio, 0.9354, accuracy: 0.001)
        XCTAssertEqual(m.cursorDampingRatio, 0.9297, accuracy: 0.001)
    }

    func testSpringProgressValues() {
        XCTAssertEqual(springProgress(0, mass: 2.4, stiffness: 210, damping: 42), 0, accuracy: 1e-9)
        XCTAssertEqual(springProgress(1, mass: 2.4, stiffness: 210, damping: 42), 1, accuracy: 1e-9)
        XCTAssertEqual(springProgress(0.25, mass: 2.4, stiffness: 210, damping: 42), 0.5225, accuracy: 0.005)
        XCTAssertEqual(springProgress(0.5, mass: 2.4, stiffness: 210, damping: 42), 0.8806, accuracy: 0.005)
        XCTAssertEqual(springProgress(0.25, mass: 2.8, stiffness: 450, damping: 66), 0.6945, accuracy: 0.005)
        XCTAssertGreaterThan(
            springProgress(0.25, mass: 2.8, stiffness: 450, damping: 66),
            springProgress(0.25, mass: 2.4, stiffness: 210, damping: 42),
            "the cursor spring settles faster than the screen spring")
        XCTAssertNotEqual(
            springProgress(0.25, mass: 2.4, stiffness: 210, damping: 42), 0.25,
            accuracy: 0.01, "the spring is not a linear ramp")
    }

    func testAutoZoomGrouping() {
        let clicks = [
            PointerClick(time: 0, location: CGPoint(x: 0.5, y: 0.5)),
            PointerClick(time: 0.5, location: CGPoint(x: 0.52, y: 0.48)),
            PointerClick(time: 1.0, location: CGPoint(x: 0.48, y: 0.52)),
            PointerClick(time: 5.0, location: CGPoint(x: 0.9, y: 0.9)),
        ]
        let clips = AutoZoomPlanner.makeAnimations(for: clicks)
        XCTAssertEqual(clips.count, 2, "nearby clicks form one focus; the far click forms another")
        XCTAssertEqual(clips[0].scale, 1.6, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(clips[0].endTime, 1.0 + 0.9, "first clip holds 0.9 s past its last click")
        XCTAssertEqual(clips[0].focus.x, 0.5, accuracy: 0.03, "focus is the centroid of its group")
        XCTAssertEqual(clips[0].focus.y, 0.5, accuracy: 0.03)
        XCTAssertEqual(clips[1].focus.x, 0.88, accuracy: 0.03, "far focus is clamped to the safe inset")
        XCTAssertEqual(clips[1].focus.y, 0.88, accuracy: 0.03)
    }

    func testAutoZoomHold() {
        let clips = AutoZoomPlanner.makeAnimations(for: [PointerClick(time: 2, location: CGPoint(x: 0.5, y: 0.5))])
        XCTAssertEqual(clips.count, 1)
        XCTAssertEqual(clips[0].startTime, 2 - 0.7 * 0.18, accuracy: 1e-9, "first clip starts enter*0.18 before the click")
        XCTAssertEqual(clips[0].endTime, 2.9, accuracy: 1e-9, "hold is exactly 0.9 s")
        XCTAssertEqual(clips[0].scale(at: 0), 1.0, accuracy: 1e-9, "before the clip there is no zoom")
        XCTAssertEqual(clips[0].scale(at: 10), 1.0, accuracy: 1e-9, "after the clip the zoom is out")
        // At the click the zoom is still entering (enter runs to 2.574);
        // the peak of this short clip is past 1.4x, reached near 2.2 s.
        XCTAssertGreaterThan(clips[0].scale(at: 2.0), 1.1, "entering at the click")
        XCTAssertLessThan(clips[0].scale(at: 2.0), 1.4)
        XCTAssertGreaterThan(clips[0].scale(at: 2.2), 1.4, "peak of the short clip")
        // Two clicks 1 s apart stretch the hold, so a true 1.6x plateau exists.
        let long = AutoZoomPlanner.makeAnimations(for: [
            PointerClick(time: 2, location: CGPoint(x: 0.5, y: 0.5)),
            PointerClick(time: 3, location: CGPoint(x: 0.5, y: 0.5)),
        ])
        XCTAssertEqual(long.count, 1)
        XCTAssertEqual(long[0].scale(at: 2.8), 1.6, accuracy: 1e-9, "plateau at full zoom between enter and exit")
    }

    func testPerspectiveVsCosine() {
        let state = Screen3DState(rotationY: 30, perspective: 0.65)
        let rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        let projected = projectedCorners(of: rect, state: state)
        let cosine = cosineCorners(of: rect, state: state)
        // Top-right corner (1,0): rotated x = 0.5*cos30 = 0.433, depth
        // z = -0.25 (right edge recedes), perspective factor
        // 1.538/(1.538+0.25) = 0.860 -> dx = 0.372. Cosine gives 0.433.
        let trueDX = projected[1].x - 0.5
        let cosDX = cosine[1].x - 0.5
        XCTAssertEqual(trueDX, 0.372, accuracy: 0.01, "true perspective projection of the right edge")
        XCTAssertEqual(cosDX, 0.433, accuracy: 0.01, "cosine approximation of the same edge")
        XCTAssertGreaterThan(abs(trueDX - cosDX), 0.05, "perspective is provably not cosine shortening")
        // No tilt: projection is the identity.
        let flat = projectedCorners(of: rect, state: Screen3DState())
        XCTAssertEqual(flat[0].x, 0, accuracy: 1e-9)
        XCTAssertEqual(flat[2].x, 1, accuracy: 1e-9)
    }

    func testZoomedRect() {
        let rect = CameraEvaluator.zoomedRect(CGRect(x: 0, y: 0, width: 1, height: 1), focus: CGPoint(x: 0.5, y: 0.5), scale: 2)
        XCTAssertEqual(rect.minX, -0.5, accuracy: 1e-9)
        XCTAssertEqual(rect.width, 2, accuracy: 1e-9)
        let off = CameraEvaluator.zoomedRect(CGRect(x: 0, y: 0, width: 1, height: 1), focus: CGPoint(x: 0.25, y: 0.25), scale: 2)
        XCTAssertEqual(off.minX, -0.25, accuracy: 1e-9, "zoom keeps the focus point fixed")
        XCTAssertEqual(off.minY, -0.25, accuracy: 1e-9)
    }

    func testCursorTrack() {
        let track = CursorTrack(
            events: [
                CursorEvent(time: 0, position: CGPoint(x: 0.2, y: 0.2)),
                CursorEvent(time: 2, position: CGPoint(x: 0.8, y: 0.8), clicked: true),
            ],
            hideWhenIdle: true, idleDelay: 2.0, timeOffsetMs: 500, clickFeedback: true)
        // Time offset shifts every event by +0.5 s.
        XCTAssertEqual(track.position(at: 0.5)?.x ?? -1, 0.2, accuracy: 1e-9)
        XCTAssertEqual(track.position(at: 1.5)?.x ?? -1, 0.5, accuracy: 1e-9, "midpoint interpolates linearly")
        XCTAssertEqual(track.position(at: 2.5)?.x ?? -1, 0.8, accuracy: 1e-9)
        XCTAssertTrue(track.clickActive(at: 2.6), "click feedback lives 0.3 s")
        XCTAssertFalse(track.clickActive(at: 2.9))
        // Stillness: after the last event the cursor never moves again.
        let still = CursorTrack(
            events: [CursorEvent(time: 0, position: CGPoint(x: 0.5, y: 0.5))],
            hideWhenIdle: true, idleDelay: 2.0)
        XCTAssertTrue(still.isVisible(at: 1.5))
        XCTAssertFalse(still.isVisible(at: 2.5), "hidden after 2 s of stillness")
        XCTAssertTrue(CursorTrack(events: [CursorEvent(time: 0, position: CGPoint(x: 0.5, y: 0.5))], hideWhenIdle: false).isVisible(at: 99))
    }

    func testFocusFollow() {
        let f = FocusFollow()
        XCTAssertEqual(f.strength, 0.55, accuracy: 1e-9)
        XCTAssertEqual(f.dimming, 0.22, accuracy: 1e-9)
        XCTAssertEqual(f.fadeDuration, 0.3, accuracy: 1e-9)
        XCTAssertEqual(f.alpha(moveProgress: 0), 0, accuracy: 1e-9)
        XCTAssertEqual(f.alpha(moveProgress: 0.5), 0.55, accuracy: 1e-9, "full strength mid-move")
        XCTAssertEqual(f.alpha(moveProgress: 1), 0, accuracy: 1e-9)
        XCTAssertEqual(FocusFollow(enabled: false).alpha(moveProgress: 0.5), 0, accuracy: 0)
    }

    // MARK: Stabilization, denoise, 360°

    func testStabilizationSmoothing() {
        var raw: [StabilizationSample] = []
        for i in 0..<20 {
            raw.append(StabilizationSample(time: Double(i) * 0.1, x: 0.5 + (i % 2 == 0 ? 0.05 : -0.05), y: 0.5))
        }
        func stddev(_ xs: [Double]) -> Double {
            let m = xs.reduce(0, +) / Double(xs.count)
            return sqrt(xs.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(xs.count))
        }
        let rawDev = stddev(raw.map { $0.x })
        let smoothed = smoothTrajectory(raw, smoothing: 0.8)
        let smoothDev = stddev(smoothed.map { $0.x })
        XCTAssertGreaterThan(rawDev, 0.04, "synthetic shake is real")
        XCTAssertLessThan(smoothDev, rawDev * 0.5, "smoothing cuts the shake by more than half")
        let off = stabilizationOffset(raw: raw[5], smoothed: smoothed[5])
        XCTAssertEqual(off.x, smoothed[5].x - raw[5].x, accuracy: 1e-9)
    }

    func testDenoisePixel() {
        XCTAssertEqual(denoisePixel(current: 0.5, spatialMean: 0.8, previous: nil, strength: 0), 0.5, accuracy: 1e-9, "strength 0 is a no-op")
        let v = denoisePixel(current: 0.5, spatialMean: 0.8, previous: 0.9, strength: 1)
        XCTAssertGreaterThan(v, 0.5)
        XCTAssertLessThan(v, 0.9, "denoised value sits between current and its neighbours")
    }

    func testEquirectDetection() {
        XCTAssertEqual(detectEquirectangular(width: 3840, height: 1920), .certain)
        XCTAssertEqual(detectEquirectangular(width: 1920, height: 1080), .none)
        XCTAssertEqual(detectEquirectangular(width: 1900, height: 1000), .likely)
    }

    func testSphericalV2Box() {
        let box = sphericalV2Box()
        XCTAssertEqual(box.count, 106, "sv3d box is exactly 106 bytes (v1 export spec)")
        XCTAssertEqual(box[0], 0)
        XCTAssertEqual(box[3], 106, "first four bytes are the big-endian box size")
        XCTAssertEqual(String(bytes: box[4..<8], encoding: .ascii), "sv3d")
        let text = String(decoding: box, as: UTF8.self)
        XCTAssertTrue(text.contains("proj"), "box contains the projection box")
        XCTAssertTrue(text.contains("equi"), "box declares equirectangular projection")
    }

    // MARK: Presets

    func testPresetRoundTrip() throws {
        XCTAssertEqual(TalkPresets.all.count, 3)
        XCTAssertEqual(Set(TalkPresets.all.map { $0.id }).count, 3, "preset ids are distinct")
        for preset in TalkPresets.all {
            let data = try JSONEncoder().encode(preset)
            let back = try JSONDecoder().decode(TalkPreset.self, from: data)
            XCTAssertEqual(back, preset, "preset \(preset.id) survives JSON round-trip")
        }
        XCTAssertEqual(TalkPresets.preset(id: "talking-head-round-frame")?.zoomAmplitude ?? 0, 1.3, accuracy: 1e-9)
        XCTAssertEqual(TalkPresets.preset(id: "talking-head-big-text")?.zoomAmplitude ?? 0, 1.4, accuracy: 1e-9)
        XCTAssertEqual(TalkPresets.preset(id: "vertical-word-highlight")?.zoomAmplitude ?? 0, 1.25, accuracy: 1e-9)
        XCTAssertEqual(TalkPresets.preset(id: "vertical-word-highlight")?.aspect, "9:16")
        XCTAssertTrue(TalkPresets.preset(id: "vertical-word-highlight")?.wordHighlight ?? false)
        XCTAssertEqual(TalkPresets.preset(id: "talking-head-round-frame")?.mask?.kind, .circle)
    }

    func testPresetApplyViaViewModel() {
        let model = ColorPanelViewModel()
        model.applyPreset(TalkPresets.preset(id: "talking-head-round-frame")!)
        XCTAssertEqual(model.pendingMask?.kind, .circle)
        XCTAssertEqual(model.pendingZoomAmplitude, 1.3, accuracy: 1e-9)
        XCTAssertTrue(model.importLUT(name: "Bad", category: "Test", cubeText: "LUT_3D_SIZE 32\n") == false, "bad LUT import is rejected")
        XCTAssertNotNil(model.lutError)
    }

    // MARK: Render integration (preview/export share one path)

    func testGradePreviewExportConsistency() throws {
        let red = UUID()
        var document = TimelineDocument()
        var clip = makeClip(name: "Red", duration: 2, mediaId: red)
        var grade = AdvancedColor()
        grade.curves.red = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 0.5)]
        clip.color = ColorLayerSettings(grade: grade)
        try document.appendMain(clip)
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0)])
        let software = renderScene(document, at: 1.0, source: source, preferMetal: false)
        let metalAttempt = renderScene(document, at: 1.0, source: source, preferMetal: true)
        XCTAssertNotNil(software.image)
        XCTAssertNotNil(metalAttempt.image)
        print("grade: software path=\(software.pathUsed), metal-attempt path=\(metalAttempt.pathUsed)")
        let diff = maxChannelDiff(software.image!, metalAttempt.image!)
        XCTAssertLessThan(diff, 2.55, "graded preview/export pixel error \(diff) exceeds 1%")
        let bytes = pixelBytes(of: software.image!)
        let center = pixel(bytes.bytes, width: bytes.width, x: 32, y: 18)
        XCTAssertGreaterThan(center.r, 100, "red halved by the grade LUT")
        XCTAssertLessThan(center.r, 160)
        XCTAssertLessThan(center.g, 60)
    }

    func testAdjustmentContrastSaturationWired() throws {
        let red = UUID()
        var plain = TimelineDocument()
        try plain.appendMain(makeClip(name: "A", duration: 2, mediaId: red))
        var adjusted = plain
        _ = try adjusted.addAdjustmentLayer(
            name: "Flat", start: 0, duration: 2,
            params: AdjustmentParams(brightness: 0, contrast: 0, saturation: 0))
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0)])
        let frame = renderScene(adjusted, at: 1.0, source: source)
        guard let image = frame.image else { return XCTFail("no frame rendered") }
        let bytes = pixelBytes(of: image)
        let center = pixel(bytes.bytes, width: bytes.width, x: 32, y: 18)
        // Contrast 0 collapses every channel to 0.5 -> mid grey.
        XCTAssertGreaterThan(center.r, 100)
        XCTAssertLessThan(center.r, 160)
        XCTAssertGreaterThan(center.g, 100)
        XCTAssertLessThan(center.g, 160)
        XCTAssertGreaterThan(center.b, 100)
        XCTAssertLessThan(center.b, 160)
    }

    func testMaskRenderCircle() throws {
        let red = UUID()
        var document = TimelineDocument()
        var clip = makeClip(name: "Red", duration: 2, mediaId: red)
        clip.color = ColorLayerSettings(shapeMask: ShapeMask(
            kind: .circle, center: CGPoint(x: 0.5, y: 0.5),
            size: CGSize(width: 0.5, height: 0.5), feather: 0))
        try document.appendMain(clip)
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0)])
        let frame = renderScene(document, at: 1.0, source: source)
        guard let image = frame.image else { return XCTFail("no frame rendered") }
        let bytes = pixelBytes(of: image)
        let center = pixel(bytes.bytes, width: bytes.width, x: 32, y: 18)
        XCTAssertGreaterThan(center.r, 200, "centre is inside the circle mask")
        let corner = pixel(bytes.bytes, width: bytes.width, x: 2, y: 2)
        XCTAssertLessThan(corner.r, 10, "corner is outside the circle mask (background)")
        XCTAssertLessThan(corner.g, 10)
    }

    func testChromaKeyRender() throws {
        let green = UUID()
        var document = TimelineDocument()
        var clip = makeClip(name: "Green", duration: 2, mediaId: green)
        clip.color = ColorLayerSettings(keying: KeyingSettings(
            chroma: ChromaKeySettings(keyColor: .green, similarity: 0.1, feather: 0.1, despill: 0.5),
            background: .color(r: 1, g: 0, b: 0)))
        try document.appendMain(clip)
        let source = SolidColorFrameSource(colors: [green: (0, 1, 0)])
        let frame = renderScene(document, at: 1.0, source: source)
        guard let image = frame.image else { return XCTFail("no frame rendered") }
        let bytes = pixelBytes(of: image)
        let center = pixel(bytes.bytes, width: bytes.width, x: 32, y: 18)
        XCTAssertGreaterThan(center.r, 200, "keyed green is replaced by the red background")
        XCTAssertLessThan(center.g, 60)
        XCTAssertLessThan(center.b, 60)
    }

    func testEvaluateColorAndCamera() throws {
        var document = TimelineDocument()
        var clip = makeClip(name: "A", duration: 4, mediaId: UUID())
        var grade = AdvancedColor()
        grade.curves.red = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 0.5)]
        clip.color = ColorLayerSettings(grade: grade)
        clip.camera = CameraMotionSettings(autoZoomClips: AutoZoomPlanner.makeAnimations(
            for: [
                PointerClick(time: 2, location: CGPoint(x: 0.5, y: 0.5)),
                PointerClick(time: 3, location: CGPoint(x: 0.5, y: 0.5)),
            ]))
        try document.appendMain(clip)
        let scene = FrameEvaluator.evaluate(document, at: 2.8)
        XCTAssertEqual(scene.layers.count, 1)
        XCTAssertEqual(scene.layers[0].color?.grade, grade, "grade reaches the scene")
        XCTAssertEqual(scene.layers[0].camera?.scale ?? 0, 1.6, accuracy: 1e-9, "auto-zoom is fully in on the plateau")
        XCTAssertEqual(scene.layers[0].rect.width, 1.6, accuracy: 1e-9, "zoomed rect grows around the focus")
        let early = FrameEvaluator.evaluate(document, at: 0.5)
        XCTAssertEqual(early.layers[0].camera?.scale ?? -1, 1.0, accuracy: 1e-9, "no zoom before the clip")
    }

    func testEvaluateScreen3DCorners() throws {
        var document = TimelineDocument()
        var clip = makeClip(name: "A", duration: 2, mediaId: UUID())
        clip.camera = CameraMotionSettings(screen3D: Screen3DState(rotationY: 30, perspective: 0.65))
        try document.appendMain(clip)
        let scene = FrameEvaluator.evaluate(document, at: 1.0)
        let corners = scene.layers[0].camera?.corners
        XCTAssertNotNil(corners, "3D tilt produces projected corners")
        XCTAssertEqual(corners?.count, 4)
        // Right edge moves under true perspective (dx ~0.372, not the
        // cosine 0.433): see testPerspectiveVsCosine for the derivation.
        XCTAssertEqual((corners?[1].x ?? 0) - 0.5, 0.372, accuracy: 0.01)
    }

    func testCursorOverlayRender() throws {
        let red = UUID()
        let document = try twoClipDocument(firstMedia: red, secondMedia: UUID())
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0), document.mainStoryline[1].mediaId!: (0, 0, 1)])
        let scene = FrameEvaluator.evaluate(document, at: 1.0)
        let plain = SharedRenderPath.render(scene: scene, canvasSize: CGSize(width: 64, height: 36), frameSource: source, preferMetal: false)
        let withCursor = SharedRenderPath.render(
            scene: scene, canvasSize: CGSize(width: 64, height: 36), frameSource: source, preferMetal: false,
            cursor: CursorOverlay(position: CGPoint(x: 0.5, y: 0.5), style: .arrow, size: 1.25, clickActive: false))
        XCTAssertNotNil(plain.image)
        XCTAssertNotNil(withCursor.image)
        let plainBytes = pixelBytes(of: plain.image!)
        let cursorBytes = pixelBytes(of: withCursor.image!)
        // Sample inside the arrow body (top-origin pixel (36,8) is
        // inside the triangle; the tip pixel itself sits on the edge).
        let plainArrow = pixel(plainBytes.bytes, width: plainBytes.width, x: 36, y: 8)
        let cursorArrow = pixel(cursorBytes.bytes, width: cursorBytes.width, x: 36, y: 8)
        XCTAssertGreaterThan(cursorArrow.g, plainArrow.g, "the white cursor arrow brightens its pixel")
        XCTAssertGreaterThan(cursorArrow.g, 150, "the arrow pixel is near-white")
    }

    func testClipJSONRoundTripS3() throws {
        var document = TimelineDocument()
        var clip = makeClip(name: "A", duration: 2, mediaId: UUID())
        clip.color = ColorLayerSettings(
            grade: AdvancedColor(),
            shapeMask: ShapeMask(kind: .circle, size: CGSize(width: 0.25, height: 0.4444444444)),
            keying: KeyingSettings(chroma: ChromaKeySettings(), outlineThickness: 2))
        clip.camera = CameraMotionSettings(
            autoZoomClips: [ZoomAnimationClip(startTime: 0, endTime: 1, focus: CGPoint(x: 0.5, y: 0.5))],
            screen3D: Screen3DState(rotationY: 10))
        document.cursorTrack = CursorTrack(events: [CursorEvent(time: 0, position: CGPoint(x: 0.5, y: 0.5), clicked: true)])
        try document.appendMain(clip)
        let data = try JSONEncoder().encode(document)
        let back = try JSONDecoder().decode(TimelineDocument.self, from: data)
        XCTAssertEqual(back.mainStoryline[0].color, clip.color, "S3 colour settings survive JSON")
        XCTAssertEqual(back.mainStoryline[0].camera, clip.camera, "S3 camera settings survive JSON")
        XCTAssertEqual(back.cursorTrack, document.cursorTrack, "cursor track survives JSON")
    }

    func testVisionPortraitSegmentationSynthetic() async throws {
        // A drawn "person": skin-tone figure on a blue background. This is
        // NOT a real-person photo, so Vision is expected to find nobody;
        // the test asserts the request runs cleanly and, if it does find
        // a person, the metrics are sane. The real-person-photo check is
        // recorded as unverified in the stage verify record (no real
        // photo may be shipped to CI).
        let image = personLikeImage()
        let mask = try await VisionPortraitSegmentation.segment(image)
        if !mask.foundPerson {
            throw XCTSkip("Vision found no person in the synthetic figure — not a real-person photo; real-photo metrics unverified in CI")
        }
        let m = portraitKeyMetrics(mask)
        XCTAssertGreaterThan(m.foregroundShare, 0.02)
        XCTAssertLessThan(m.foregroundShare, 0.9)
        XCTAssertLessThan(m.cornerBackground, 0.1, "corners must stay background")
        XCTAssertLessThan(m.edgeUncertaintyShare, 0.25, "edge band must stay thin")
    }

    private func personLikeImage() -> CGImage {
        let w = 128, h = 128
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let context = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Skin-tone head + torso.
        context.setFillColor(CGColor(red: 0.91, green: 0.72, blue: 0.54, alpha: 1))
        context.fillEllipse(in: CGRect(x: 54, y: 14, width: 20, height: 24))
        context.fillEllipse(in: CGRect(x: 40, y: 40, width: 48, height: 70))
        return context.makeImage()!
    }

    func testScopesOnRenderedFrame() throws {
        let red = UUID()
        let document = try twoClipDocument(firstMedia: red, secondMedia: UUID())
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0), document.mainStoryline[1].mediaId!: (0, 0, 1)])
        let frame = renderScene(document, at: 1.0, source: source)
        guard let image = frame.image,
              let rgba = ColorRender.rgbaBytes(of: image) else {
            return XCTFail("no frame rendered")
        }
        let s = analyzePixels(rgba: rgba.bytes, width: rgba.width, height: rgba.height)
        // The headless runner's device-RGB contexts shift saturated
        // colours (red renders with G~38), so luma reads ~0.32, not the
        // textbook 0.2126 — assert dominance, not purity (S2 precedent).
        XCTAssertGreaterThan(s.meanR, 0.9, "rendered frame is red-dominant")
        // Device shift puts G~38 on pure red, which reads as hue
        // 60*38/255 = 8.94 deg, not 0 — allow the shift, not purity.
        XCTAssertEqual(s.dominantHueDegrees ?? -1, 0, accuracy: 12)
        XCTAssertGreaterThan(s.meanLuma, 0.15)
    }

    func testColorPanelViewModelLUT() throws {
        let model = ColorPanelViewModel()
        let cube = lutToCube(try buildColorLUT(AdvancedColor(), size: 17))
        XCTAssertTrue(model.importLUT(name: "Identity", category: "Test", cubeText: cube))
        XCTAssertEqual(model.library.entries.count, 1)
        XCTAssertFalse(model.importLUT(name: "Bad", category: "Test", cubeText: "LUT_3D_SIZE 9\n"))
        XCTAssertNotNil(model.lutError)
        model.library.toggleFavorite(id: model.library.entries[0].id)
        XCTAssertEqual(model.library.favorites().count, 1)
    }
}
