// MARK: - Colour render wiring (S3)
//
// Bridges the pure math in ColorGrade.swift to pixels:
// - RGBA pixel buffers <-> CGImage (RGBA order internally; the S2
//   compositor's BGRA contexts are converted at the boundary).
// - One shared per-layer pre-pass (denoise -> grade LUT -> keying ->
//   beauty -> shape mask -> 3D perspective warp). Both render paths
//   (Metal and software) call the same pre-pass, so preview and export
//   stay the same path: the colour work happens before compositing.
// - Adjustment layers (brightness/contrast/saturation) are applied once
//   to the composited frame in SharedRenderPath (see the edit in
//   TimelineRenderer.swift), not once per path.
// - Vision person segmentation (system framework, no bundled model).
// - Scope pictures (waveform / vectorscope / histogram).

import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Vision

// MARK: - Pixel buffers (RGBA order, 8-bit, row-major)

public enum ColorRender {
    /// CGImage -> RGBA bytes. Returns nil for an unreadable image.
    public static func rgbaBytes(of image: CGImage) -> (bytes: [UInt8], width: Int, height: Int)? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue),
              let data = context.data
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        memcpy(&bytes, data, bytes.count)
        return (bytes, width, height)
    }

    /// RGBA bytes -> CGImage (premultiplied alpha, as drawn).
    public static func cgImage(fromRGBA bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, bytes.count == width * height * 4 else { return nil }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Solid-colour RGBA buffer (for tests and thumbnails).
    public static func solidRGBA(r: UInt8, g: UInt8, b: UInt8, width: Int, height: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(width * height * 4)
        for _ in 0..<(width * height) {
            out.append(contentsOf: [r, g, b, 255])
        }
        return out
    }
}

// MARK: - Baked-LUT cache (one bake per distinct grade)

public final class LUTCache {
    public static let shared = LUTCache()
    private var cache: [String: CubeLUT] = [:]
    private var order: [String] = []
    private let maxEntries = 8

    public func lut(for grade: AdvancedColor, size: Int = 17) throws -> CubeLUT {
        let key = gradeKey(grade, size: size)
        if let hit = cache[key] { return hit }
        let lut = try buildColorLUT(grade, size: size)
        cache[key] = lut
        order.append(key)
        while order.count > maxEntries {
            cache.removeValue(forKey: order.removeFirst())
        }
        return lut
    }

    private func gradeKey(_ grade: AdvancedColor, size: Int) -> String {
        let data = (try? JSONEncoder().encode(grade)) ?? Data()
        return "\(size)-\(data.base64EncodedString())"
    }
}

// MARK: - Buffer operations

public enum BufferOps {
    /// Applies a baked LUT to an RGBA buffer in place (alpha untouched).
    public static func applyLUT(_ lut: CubeLUT, to rgba: inout [UInt8]) {
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let out = lut.sample(
                r: Double(rgba[i]) / 255, g: Double(rgba[i + 1]) / 255, b: Double(rgba[i + 2]) / 255)
            rgba[i] = UInt8(clamp01(out.r) * 255)
            rgba[i + 1] = UInt8(clamp01(out.g) * 255)
            rgba[i + 2] = UInt8(clamp01(out.b) * 255)
        }
    }

    /// Adjustment-layer LUT (brightness/contrast/saturation) on a buffer.
    public static func applyAdjustments(_ adjustments: [AdjustmentParams], to rgba: inout [UInt8]) {
        guard !adjustments.isEmpty else { return }
        var brightness = 0.0, contrast = 1.0, saturation = 1.0
        for p in adjustments {
            brightness += p.brightness
            contrast *= p.contrast
            saturation *= p.saturation
        }
        brightness = min(1, max(-1, brightness))
        for i in stride(from: 0, to: rgba.count, by: 4) {
            var r = Double(rgba[i]) / 255, g = Double(rgba[i + 1]) / 255, b = Double(rgba[i + 2]) / 255
            r = (r - 0.5) * contrast + 0.5
            g = (g - 0.5) * contrast + 0.5
            b = (b - 0.5) * contrast + 0.5
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            r = luma + (r - luma) * saturation
            g = luma + (g - luma) * saturation
            b = luma + (b - luma) * saturation
            r += brightness; g += brightness; b += brightness
            rgba[i] = UInt8(clamp01(r) * 255)
            rgba[i + 1] = UInt8(clamp01(g) * 255)
            rgba[i + 2] = UInt8(clamp01(b) * 255)
        }
    }

    /// 3x3 box blur of one channel plane (separable, two passes).
    public static func boxBlurPlane(_ plane: [Double], width: Int, height: Int) -> [Double] {
        guard width > 0, height > 0 else { return plane }
        var tmp = [Double](repeating: 0, count: plane.count)
        for y in 0..<height {
            for x in 0..<width {
                var sum = 0.0, n = 0.0
                for dx in -1...1 {
                    let nx = min(width - 1, max(0, x + dx))
                    sum += plane[y * width + nx]
                    n += 1
                }
                tmp[y * width + x] = sum / n
            }
        }
        var out = [Double](repeating: 0, count: plane.count)
        for y in 0..<height {
            for x in 0..<width {
                var sum = 0.0, n = 0.0
                for dy in -1...1 {
                    let ny = min(height - 1, max(0, y + dy))
                    sum += tmp[ny * width + x]
                    n += 1
                }
                out[y * width + x] = sum / n
            }
        }
        return out
    }

    /// Beauty: blur blended inside the portrait mask + brightening lift.
    /// Pixels outside the mask are untouched, byte for byte.
    public static func applyBeauty(_ rgba: inout [UInt8], width: Int, height: Int, mask: PortraitMask, settings: BeautySettings) {
        guard settings.smoothing > 0 || settings.brightening > 0 else { return }
        guard mask.width == width, mask.height == height else { return }
        var planes: [[Double]] = [[], [], []]
        for c in 0..<3 {
            var plane = [Double](repeating: 0, count: width * height)
            for i in 0..<(width * height) {
                plane[i] = Double(rgba[i * 4 + c]) / 255
            }
            planes[c] = boxBlurPlane(boxBlurPlane(plane, width: width, height: height), width: width, height: height)
        }
        for i in 0..<(width * height) {
            let m = Double(mask.alpha[i])
            guard m > 0 else { continue }
            for c in 0..<3 {
                let orig = Double(rgba[i * 4 + c]) / 255
                var v = orig + (planes[c][i] - orig) * settings.smoothing * m
                v += settings.brightening * 0.2 * m
                rgba[i * 4 + c] = UInt8(clamp01(v) * 255)
            }
        }
    }

    /// Chroma key: sets alpha from the key distance + despill on edges.
    public static func applyChromaKey(_ rgba: inout [UInt8], settings: ChromaKeySettings) {
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let r = Double(rgba[i]) / 255, g = Double(rgba[i + 1]) / 255, b = Double(rgba[i + 2]) / 255
            let a = chromaKeyAlpha(r: r, g: g, b: b, settings: settings)
            let (dr, dg, db) = despill(r: r, g: g, b: b, settings: settings)
            rgba[i] = UInt8(clamp01(dr) * 255)
            rgba[i + 1] = UInt8(clamp01(dg) * 255)
            rgba[i + 2] = UInt8(clamp01(db) * 255)
            rgba[i + 3] = UInt8(a * 255)
        }
    }

    /// Portrait mask: multiplies alpha by the mask (background -> 0).
    public static func applyPortraitMask(_ rgba: inout [UInt8], width: Int, height: Int, mask: PortraitMask) {
        guard mask.width == width, mask.height == height else { return }
        for i in 0..<(width * height) {
            rgba[i * 4 + 3] = UInt8(Double(rgba[i * 4 + 3]) * Double(mask.alpha[i]))
        }
    }

    /// Shape mask: multiplies alpha by the shape alpha at each pixel's
    /// canvas position (layer rect maps image pixels to canvas coords).
    public static func applyShapeMask(
        _ rgba: inout [UInt8], width: Int, height: Int,
        mask: ShapeMask, layerRect: CGRect, clipLocalTime t: Double = 0
    ) {
        for y in 0..<height {
            for x in 0..<width {
                let cx = layerRect.minX + (Double(x) + 0.5) / Double(width) * layerRect.width
                let cy = layerRect.minY + (Double(y) + 0.5) / Double(height) * layerRect.height
                let a = shapeMaskAlpha(mask, at: CGPoint(x: cx, y: cy), t: t)
                let i = (y * width + x) * 4
                rgba[i + 3] = UInt8(Double(rgba[i + 3]) * a)
            }
        }
    }

    /// Spatial denoise: 3x3 box-blur blend by strength (temporal part
    /// needs the previous frame; the single-frame path uses spatial only).
    public static func applyDenoise(_ rgba: inout [UInt8], width: Int, height: Int, settings: DenoiseSettings, previous: [UInt8]? = nil) {
        guard settings.strength > 0 else { return }
        var planes: [[Double]] = []
        for c in 0..<3 {
            var plane = [Double](repeating: 0, count: width * height)
            for i in 0..<(width * height) {
                plane[i] = Double(rgba[i * 4 + c]) / 255
            }
            planes.append(boxBlurPlane(plane, width: width, height: height))
        }
        for i in 0..<(width * height) {
            for c in 0..<3 {
                let cur = Double(rgba[i * 4 + c]) / 255
                let prev = previous.map { Double($0[i * 4 + c]) / 255 }
                let v = denoisePixel(current: cur, spatialMean: planes[c][i], previous: prev, strength: settings.strength)
                rgba[i * 4 + c] = UInt8(clamp01(v) * 255)
            }
        }
    }

    /// Premultiplies RGB by alpha (required before the CGImage is drawn).
    public static func premultiply(_ rgba: inout [UInt8]) {
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let a = Double(rgba[i + 3]) / 255
            rgba[i] = UInt8(Double(rgba[i]) * a)
            rgba[i + 1] = UInt8(Double(rgba[i + 1]) * a)
            rgba[i + 2] = UInt8(Double(rgba[i + 2]) * a)
        }
    }

    /// Per-layer crop on the SOURCE frame: returns the cropped CGImage.
    public static func cropSource(_ image: CGImage, crop: LayerCrop) -> CGImage? {
        let r = crop.rect
        guard r.width > 0, r.height > 0, r.width < 1 || r.height < 1 || r.minX > 0 || r.minY > 0 else { return image }
        let rect = CGRect(
            x: r.minX * Double(image.width),
            y: r.minY * Double(image.height),
            width: r.width * Double(image.width),
            height: r.height * Double(image.height))
        return image.cropping(to: rect)
    }
}

// MARK: - Shared per-layer pre-pass

/// Runs every S3 per-layer effect on one decoded frame, in order:
/// crop (source) -> denoise -> grade LUT -> chroma key -> portrait
/// mask -> beauty -> shape mask -> 3D perspective warp.
/// Returns the input image unchanged when the layer has no S3 work.
/// The same function feeds the Metal and the software compositor.
public enum S3LayerPrepass {
    public static func process(
        image: CGImage,
        layer: SceneLayer,
        canvasSize: CGSize,
        clipLocalTime t: Double = 0
    ) -> CGImage {
        guard let settings = layer.color, settings.hasWork || layer.camera?.corners != nil else {
            return image
        }
        var working = image
        if let crop = settings.crop, let cropped = BufferOps.cropSource(working, crop: crop) {
            working = cropped
        }
        // 3D perspective warp first (Core Image on the CGImage), then
        // all pixel work happens on the warped frame. Corners arrive in
        // canvas coords; convert them to image-relative coords first
        // (the warp maps the layer's own frame, not the whole canvas).
        if let corners = layer.camera?.corners {
            let rel = corners.map { p in
                CGPoint(
                    x: (p.x - layer.rect.minX) / max(1e-9, layer.rect.width),
                    y: (p.y - layer.rect.minY) / max(1e-9, layer.rect.height))
            }
            if let warped = applyPerspectiveWarp(working, corners: rel, canvasSize: canvasSize) {
                working = warped
            }
        }
        guard var rgba = ColorRender.rgbaBytes(of: working) else { return working }
        let width = rgba.width, height = rgba.height
        var pixels = rgba.bytes
        if let denoise = settings.denoise {
            BufferOps.applyDenoise(&pixels, width: width, height: height, settings: denoise)
        }
        if !settings.grade.isIdentity {
            if let lut = try? LUTCache.shared.lut(for: settings.grade) {
                BufferOps.applyLUT(lut, to: &pixels)
            }
        }
        if let keying = settings.keying {
            if let chroma = keying.chroma {
                BufferOps.applyChromaKey(&pixels, settings: chroma)
            }
            if let mask = keying.portraitMask {
                // Resample the stored mask to the frame size if needed.
                let resampled = resampleMask(mask, toWidth: width, toHeight: height)
                BufferOps.applyPortraitMask(&pixels, width: width, height: height, mask: resampled)
                if let outline = keying.outlineColor, keying.outlineThickness > 0 {
                    drawKeyingOutline(&pixels, width: width, height: height, mask: resampled,
                        thickness: keying.outlineThickness, color: outline)
                }
            }
            if case .color(let r, let g, let b) = keying.background {
                // Keyed-out pixels become the replacement colour (opaque).
                for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 3] == 0 {
                    pixels[i] = UInt8(clamp01(r) * 255)
                    pixels[i + 1] = UInt8(clamp01(g) * 255)
                    pixels[i + 2] = UInt8(clamp01(b) * 255)
                    pixels[i + 3] = 255
                }
            }
        }
        if let beauty = settings.beauty {
            if let tracked = settings.trackedBeauty {
                // S8 §1.3-3: beauty follows the tracked face. The mask is
                // built from the held face rect at this frame's SOURCE
                // time (tracking follows media frames); when no face has
                // ever been found the mask is nil and beauty applies
                // nowhere — it never invents a face, and does not fall
                // back to the static mask while a tracked plan is set.
                if let mask = tracked.mask(at: layer.sourceTimeSeconds, width: width, height: height) {
                    BufferOps.applyBeauty(&pixels, width: width, height: height, mask: mask, settings: beauty)
                }
            } else if let mask = settings.keying?.portraitMask {
                let resampled = resampleMask(mask, toWidth: width, toHeight: height)
                BufferOps.applyBeauty(&pixels, width: width, height: height, mask: resampled, settings: beauty)
            }
        }
        // S8 §1.3-2: trackable local colour windows, graded locally at
        // each window's held centre for this frame's source time.
        // Runs after the global grade and beauty, before the shape mask.
        if let plans = settings.localColourWindows {
            for plan in plans {
                if let centre = plan.centreHolding(at: layer.sourceTimeSeconds) {
                    applyLocalColourWindow(&pixels, width: width, height: height, window: plan.window, centre: centre)
                }
            }
        }
        if let shape = settings.shapeMask {
            BufferOps.applyShapeMask(&pixels, width: width, height: height, mask: shape, layerRect: layer.rect, clipLocalTime: t)
        }
        BufferOps.premultiply(&pixels)
        return ColorRender.cgImage(fromRGBA: pixels, width: width, height: height) ?? working
    }

    /// Nearest-neighbour resample of a portrait mask to frame size.
    public static func resampleMask(_ mask: PortraitMask, toWidth width: Int, toHeight height: Int) -> PortraitMask {
        guard mask.width != width || mask.height != height else { return mask }
        guard width > 0, height > 0, mask.width > 0, mask.height > 0 else { return mask }
        var out = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let sx = min(mask.width - 1, Int(Double(x) / Double(width) * Double(mask.width)))
                let sy = min(mask.height - 1, Int(Double(y) / Double(height) * Double(mask.height)))
                out[y * width + x] = mask.alpha[sy * mask.width + sx]
            }
        }
        return PortraitMask(width: width, height: height, alpha: out, foundPerson: mask.foundPerson)
    }

    /// Draws the keying outline ring (opaque, given colour).
    public static func drawKeyingOutline(
        _ rgba: inout [UInt8], width: Int, height: Int, mask: PortraitMask,
        thickness: Int, color: (r: Double, g: Double, b: Double)
    ) {
        let ring = keyingOutline(mask: mask, thickness: thickness)
        for i in 0..<(width * height) where ring[i] {
            rgba[i * 4] = UInt8(clamp01(color.r) * 255)
            rgba[i * 4 + 1] = UInt8(clamp01(color.g) * 255)
            rgba[i * 4 + 2] = UInt8(clamp01(color.b) * 255)
            rgba[i * 4 + 3] = 255
        }
    }

    /// True-perspective warp via Core Image (CIPerspectiveTransform).
    /// `corners` are TL/TR/BR/BL in normalized canvas coords; the warp
    /// maps the layer's full-frame image onto them.
    public static func applyPerspectiveWarp(_ image: CGImage, corners: [CGPoint], canvasSize: CGSize) -> CGImage? {
        guard corners.count == 4 else { return nil }
        let ciImage = CIImage(cgImage: image)
        guard let filter = CIFilter(name: "CIPerspectiveTransform") else { return nil }
        filter.setValue(ciImage, forKey: kCIInputImageKey)
        let w = Double(image.width), h = Double(image.height)
        func vec(_ p: CGPoint) -> CIVector {
            // CI origin is bottom-left; our corners are top-left origin.
            CIVector(x: p.x * w, y: (1 - p.y) * h)
        }
        filter.setValue(vec(corners[0]), forKey: "inputTopLeft")
        filter.setValue(vec(corners[1]), forKey: "inputTopRight")
        filter.setValue(vec(corners[2]), forKey: "inputBottomRight")
        filter.setValue(vec(corners[3]), forKey: "inputBottomLeft")
        guard let out = filter.outputImage else { return nil }
        let context = CIContext(options: nil)
        return context.createCGImage(out, from: CGRect(x: 0, y: 0, width: w, height: h))
    }
}

// MARK: - Post-process (adjustments + cursor, once, after compositing)

public enum ColorPostProcess {
    /// Applies the active adjustment layers (brightness/contrast/
    /// saturation) and the cursor overlay to a composited frame.
    public static func process(
        image: CGImage?,
        adjustments: [AdjustmentParams],
        cursor: CursorOverlay?,
        canvasSize: CGSize
    ) -> CGImage? {
        guard var image = image else { return nil }
        if !adjustments.isEmpty {
            if var rgba = ColorRender.rgbaBytes(of: image) {
                BufferOps.applyAdjustments(adjustments, to: &rgba.bytes)
                BufferOps.premultiply(&rgba.bytes)
                if let out = ColorRender.cgImage(fromRGBA: rgba.bytes, width: rgba.width, height: rgba.height) {
                    image = out
                }
            }
        }
        if let cursor = cursor {
            image = drawCursor(image, overlay: cursor, canvasSize: canvasSize) ?? image
        }
        return image
    }

    private static func drawCursor(_ image: CGImage, overlay: CursorOverlay, canvasSize: CGSize) -> CGImage? {
        let width = image.width, height = image.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let cx = overlay.position.x * Double(width)
        let cy = overlay.position.y * Double(height)
        let r = 10 * overlay.size
        context.saveGState()
        switch overlay.style {
        case .arrow:
            // Simple triangular arrow, white with a dark outline.
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.setLineWidth(1.5)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: cx, y: cy))
            path.addLine(to: CGPoint(x: cx, y: cy + r * 1.6))
            path.addLine(to: CGPoint(x: cx + r * 0.55, y: cy + r * 1.15))
            path.addLine(to: CGPoint(x: cx + r * 0.9, y: cy + r * 1.5))
            path.addLine(to: CGPoint(x: cx + r * 1.15, y: cy + r * 1.1))
            path.addLine(to: CGPoint(x: cx + r * 0.55, y: cy + r * 0.75))
            path.closeSubpath()
            context.addPath(path)
            context.drawPath(using: .fillStroke)
        case .ring:
            context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.setLineWidth(2)
            context.strokeEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        case .dot:
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fillEllipse(in: CGRect(x: cx - r / 2, y: cy - r / 2, width: r, height: r))
        }
        if overlay.clickActive {
            context.setStrokeColor(CGColor(red: 1, green: 0.8, blue: 0, alpha: 1))
            context.setLineWidth(2.5)
            context.strokeEllipse(in: CGRect(x: cx - r * 1.8, y: cy - r * 1.8, width: r * 3.6, height: r * 3.6))
        }
        context.restoreGState()
        return context.makeImage()
    }
}

// MARK: - Vision person segmentation (system framework, no bundled model)

public enum PortraitSegmentationError: Error, LocalizedError {
    case visionFailed(String)
    case noImage

    public var errorDescription: String? {
        switch self {
        case .visionFailed(let s): return "Person segmentation failed: \(s)"
        case .noImage: return "No image to segment."
        }
    }
}

public enum VisionPortraitSegmentation {
    /// Runs VNGeneratePersonSegmentationRequest on a CGImage and returns
    /// a downsampled Float mask. `foundPerson` is false when Vision ran
    /// cleanly but found nobody. Throws only when Vision itself fails.
    public static func segment(_ image: CGImage, maxWidth: Int = 128) async throws -> PortraitMask {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent32Float
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw PortraitSegmentationError.visionFailed(error.localizedDescription)
        }
        guard let observation = request.results?.first as? VNPixelBufferObservation else {
            return PortraitMask.empty(width: 1, height: 1)
        }
        let buffer = observation.pixelBuffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            return PortraitMask.empty(width: 1, height: 1)
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        var full = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float.self)
            for x in 0..<w {
                full[y * w + x] = row[x]
            }
        }
        let found = full.contains { $0 > 0.5 }
        let scale = min(1.0, Double(maxWidth) / Double(max(1, w)))
        let outW = max(1, Int(Double(w) * scale))
        let outH = max(1, Int(Double(h) * scale))
        if outW == w, outH == h {
            return PortraitMask(width: w, height: h, alpha: full, foundPerson: found)
        }
        var out = [Float](repeating: 0, count: outW * outH)
        for y in 0..<outH {
            for x in 0..<outW {
                let sx = min(w - 1, Int(Double(x) / Double(outW) * Double(w)))
                let sy = min(h - 1, Int(Double(y) / Double(outH) * Double(h)))
                out[y * outW + x] = full[sy * w + sx]
            }
        }
        return PortraitMask(width: outW, height: outH, alpha: out, foundPerson: found)
    }
}

// MARK: - Scope pictures

public enum ScopesRenderer {
    /// Waveform: columns are image columns; brightness at each row is
    /// the luma histogram of that column. Size = image size.
    public static func waveformImage(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, rgba.count == width * height * 4 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        for x in 0..<width {
            for y in 0..<height {
                let i = (y * width + x) * 4
                let luma = 0.2126 * Double(rgba[i]) + 0.7152 * Double(rgba[i + 1]) + 0.0722 * Double(rgba[i + 2])
                // Row index from the top: luma 255 -> row 0. CGContext
                // y is bottom-origin, so flip the row before drawing.
                let row = height - 1 - Int(luma / 255 * Double(height - 1))
                context.fill(CGRect(x: x, y: height - 1 - row, width: 1, height: 1))
            }
        }
        return context.makeImage()
    }

    /// Vectorscope: each pixel plots at (hue angle, saturation radius).
    public static func vectorscopeImage(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, rgba.count == width * height * 4 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cx = Double(width) / 2, cy = Double(height) / 2
        let radius = min(cx, cy) - 1
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let r = Double(rgba[i]) / 255, g = Double(rgba[i + 1]) / 255, b = Double(rgba[i + 2]) / 255
            let (h, s, _) = rgbToHSL(r: r, g: g, b: b)
            guard s > 0.02 else { continue }
            let rad = (h - 90) * Double.pi / 180
            let px = cx + cos(rad) * s * radius
            let py = cy + sin(rad) * s * radius
            context.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
            context.fill(CGRect(x: px, y: py, width: 1, height: 1))
        }
        return context.makeImage()
    }

    /// Histogram: three stacked channel strips (R top, G middle, B bottom).
    public static func histogramImage(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, rgba.count == width * height * 4 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        var hist = [[Int]](repeating: [Int](repeating: 0, count: 256), count: 3)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            hist[0][Int(rgba[i])] += 1
            hist[1][Int(rgba[i + 1])] += 1
            hist[2][Int(rgba[i + 2])] += 1
        }
        let stripH = height / 3
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1)]
        for c in 0..<3 {
            let peak = max(1, hist[c].max() ?? 1)
            context.setFillColor(CGColor(red: colors[c].0, green: colors[c].1, blue: colors[c].2, alpha: 1))
            for level in 0..<256 {
                let x = level * width / 256
                let h = hist[c][level] * stripH / peak
                guard h > 0 else { continue }
                // Strip c sits at top-origin rows c*stripH..(c+1)*stripH;
                // bars grow upward from the strip's bottom (Quartz y).
                context.fill(CGRect(x: x, y: height - (c + 1) * stripH, width: max(1, width / 256), height: h))
            }
        }
        return context.makeImage()
    }
}
