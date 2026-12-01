// MARK: - Real AI super-resolution (S10)
//
// The S6–S9 AI upscale path was an honest error: no CoreML model was
// bundled, so `SuperResolution.upscaleWithModel` always threw
// `.upscaleModelNotAvailable`. This file is the real engine behind
// that entry point.
//
// Model: Real-ESRGAN x4plus (xinntao/Real-ESRGAN, BSD-3-Clause),
// converted to Core ML by john-rocky / mlboydaisuke
// (`RealESRGAN_x4.mlpackage`, 512×512 RGB in → 2048×2048 RGB out,
// neural-network format, compute units `.all`, peak RAM ~500 MB).
// The `.mlpackage` is bundled under
// `CatCutKit/Resources/Models/RealESRGAN_x4.mlpackage/` (already
// covered by the target's `.process("Resources")` — no Package.swift
// change needed). The 66.8 MB `model.mlmodel` ships split into four
// ~16.7 MB parts (`model.mlmodel.part0`…`part3`) because the GitHub
// Contents API refuses single files over ~50 MB; the parts are
// reassembled into Application Support on first use (SHA-256
// verified, see `preparedPackageURL`) and compiled with
// `MLModel.compileModel(at:)`; the compiled model is cached in
// memory for the life of the process, so a multi-frame export pays
// the compile cost once.
//
// How a frame is upscaled: the model only accepts 512×512 tiles, so
// the input is split into 512×512 tiles with a 16 px overlap, each
// tile is run through the model, and the 2048×2048 outputs are
// stitched with a linear cross-fade over the 64 px output overlap —
// no hard seams. Edge tiles are padded by edge replication. The
// model is natively 4×; a requested target other than 4× (the dialog
// offers 2×/3×/4×) is reached by box-averaging the 4× result down to
// the target — the detail is still AI-generated, the resample only
// changes the size, and the code says so where it happens.
//
// `tileInference` is injectable so the tiling / stitching /
// downscale math is fully testable without the model (a stub that
// returns its input upscaled by nearest-neighbour); the real-model
// test asserts on pixels with the model loaded, and skips loudly
// when the model cannot compile on the runner.

import CoreGraphics
import CoreML
import CoreVideo
import CryptoKit
import Foundation

// MARK: - Engine

/// Real-ESRGAN x4 Core ML upscaler. Stateless apart from the cached
/// compiled model; all entry points are safe to call from an async
/// export loop (the model cache is lock-guarded).
public enum CoreMLSuperResolution {
    public static let modelName = "RealESRGAN_x4"
    public static let modelExtension = "mlpackage"
    public static let modelsSubdirectory = "Models"
    /// Native tile the model accepts (px) and native scale.
    public static let tileSize = 512
    public static let nativeScale = 4
    /// Input-tile overlap (px); output overlap is `overlap * scale`.
    public static let tileOverlap = 16
    /// Model card: compute units `.all` is the verified configuration.
    public static let inputFeatureName = "input"
    public static let outputFeatureName = "activation_out"
    /// SHA-256 of the publisher's `model.mlmodel`, verified against
    /// the publisher's zipped `.mlpackage` (SHA-256 of the zip matches
    /// the model card). A reassembled model that does not match is
    /// refused, never silently used.
    public static let expectedModelSHA256 =
        "6107dc417de87bf974e5b225a2632e2c78f2849265dc897981f482e922050ec9"
    public static let modelFileName = "model.mlmodel"
    public static let modelPartNames = [
        "model.mlmodel.part0", "model.mlmodel.part1",
        "model.mlmodel.part2", "model.mlmodel.part3",
    ]
    public static let modelByteCount = 66_857_221

    /// URL of the bundled `.mlpackage`, or nil when the model is not
    /// in this build (older builds / a stripped resource bundle).
    public static var bundledPackageURL: URL? {
        Bundle.module.url(
            forResource: modelName, withExtension: modelExtension,
            subdirectory: modelsSubdirectory)
    }

    public static var isModelBundled: Bool { bundledPackageURL != nil }

    // MARK: Model loading (cached)

    private static let lock = NSLock()
    private static var cachedModel: MLModel?
    private static var preparedURLCache: URL?

    /// Returns a directory holding a complete, verified `.mlpackage`.
    /// Prefers the bundled package when its `model.mlmodel` is
    /// already whole; otherwise reassembles the four shipped parts
    /// into Application Support and verifies the SHA-256 before
    /// returning. Throws `.upscaleModelNotAvailable` when nothing is
    /// bundled, and `.invalidInput` when the parts do not reassemble
    /// to the pinned hash.
    public static func preparedPackageURL() throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        return try preparedPackageURLLocked()
    }

    /// As `preparedPackageURL`, but the caller must already hold
    /// `lock` (NSLock is not re-entrant).
    static func preparedPackageURLLocked() throws -> URL {
        if let preparedURLCache { return preparedURLCache }
        guard let bundleURL = bundledPackageURL else {
            throw AIAutomationError.upscaleModelNotAvailable
        }
        let modelDir = bundleURL.appendingPathComponent("Data/com.apple.CoreML")
        let wholeModel = modelDir.appendingPathComponent(modelFileName)
        if fileSize(wholeModel) == modelByteCount {
            preparedURLCache = bundleURL
            return bundleURL
        }
        // Reassemble the parts into Application Support.
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
            .appendingPathComponent("CatCut/Models/\(modelName).\(modelExtension)")
        let targetModelDir = support.appendingPathComponent("Data/com.apple.CoreML")
        try FileManager.default.createDirectory(
            at: targetModelDir, withIntermediateDirectories: true)
        // Copy the small files (manifest) from the bundle.
        let manifestSrc = bundleURL.appendingPathComponent("Manifest.json")
        let manifestDst = support.appendingPathComponent("Manifest.json")
        if FileManager.default.fileExists(atPath: manifestDst.path) {
            try FileManager.default.removeItem(at: manifestDst)
        }
        try FileManager.default.copyItem(at: manifestSrc, to: manifestDst)
        let targetModel = targetModelDir.appendingPathComponent(modelFileName)
        // Reassemble only when the cached copy is missing or wrong;
        // otherwise reuse it (reassembly writes ~67 MB).
        if fileSize(targetModel) != modelByteCount
            || sha256(of: targetModel) != expectedModelSHA256 {
            try reassembleModel(partsFrom: modelDir, to: targetModel)
            guard sha256(of: targetModel) == expectedModelSHA256 else {
                try? FileManager.default.removeItem(at: targetModel)
                throw AIAutomationError.invalidInput(
                    "reassembled Real-ESRGAN model does not match the pinned SHA-256")
            }
        }
        preparedURLCache = support
        return support
    }

    /// Concatenates the shipped parts into `destination`.
    static func reassembleModel(partsFrom dir: URL, to destination: URL) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: destination) else {
            throw AIAutomationError.invalidInput("could not create reassembled model file")
        }
        defer { try? handle.close() }
        for part in modelPartNames {
            let partURL = dir.appendingPathComponent(part)
            guard let data = try? Data(contentsOf: partURL) else {
                throw AIAutomationError.invalidInput("missing model part: \(part)")
            }
            try handle.write(contentsOf: data)
        }
    }

    private static func fileSize(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    }

    /// SHA-256 hex of a file, streamed (the model file is ~67 MB).
    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Loads (and compiles, on first use) the bundled model. Throws
    /// `.upscaleModelNotAvailable` when no model is bundled, so the
    /// honest error survives for builds without the model.
    public static func loadModel() throws -> MLModel {
        lock.lock()
        defer { lock.unlock() }
        if let cachedModel { return cachedModel }
        let packageURL = try preparedPackageURLLocked()
        let config = MLModelConfiguration()
        config.computeUnits = .all
        let compiled: URL
        do {
            compiled = try MLModel.compileModel(at: packageURL)
        } catch {
            throw AIAutomationError.upscaleModelNotAvailable
        }
        do {
            let model = try MLModel(contentsOf: compiled, configuration: config)
            cachedModel = model
            return model
        } catch {
            throw AIAutomationError.upscaleModelNotAvailable
        }
    }

    /// Forgets the cached model (tests only; the next call recompiles).
    static func resetCachedModelForTests() {
        lock.lock()
        defer { lock.unlock() }
        cachedModel = nil
        preparedURLCache = nil
    }

    // MARK: - Full-frame upscale

    /// Upscales an RGBA frame to `targetWidth`×`targetHeight` with
    /// the real model. `targetWidth`/`targetHeight` must be at least
    /// the source size (this is an upscaler); the native model run is
    /// 4×, and any other target is reached by box-averaging down from
    /// the 4× result. Throws `.upscaleModelNotAvailable` when no
    /// model is bundled.
    public static func upscale(
        rgba: [UInt8], width: Int, height: Int,
        targetWidth: Int, targetHeight: Int,
        tileInference: ((CGImage) throws -> CGImage)? = nil
    ) throws -> [UInt8] {
        guard width > 0, height > 0,
              targetWidth >= width, targetHeight >= height,
              rgba.count == width * height * 4 else {
            throw AIAutomationError.invalidInput(
                "AI upscale needs an RGBA frame and a target at least as large as the source")
        }
        let nativeWidth = width * nativeScale
        let nativeHeight = height * nativeScale
        let infer = tileInference ?? { try upscaleTile($0) }
        let native = try upscaleTiled(
            rgba: rgba, width: width, height: height, tileInference: infer)
        guard native.count == nativeWidth * nativeHeight * 4 else {
            throw AIAutomationError.invalidInput("AI upscale produced the wrong size")
        }
        if targetWidth == nativeWidth && targetHeight == nativeHeight {
            return native
        }
        // Requested scale is not 4×: the detail is AI-generated at
        // 4×, this step only resamples it down to the target size.
        return boxDownscale(
            rgba: native, width: nativeWidth, height: nativeHeight,
            targetWidth: targetWidth, targetHeight: targetHeight)
    }

    /// Runs one 512×512 tile through the model. The tile must already
    /// be exactly `tileSize`×`tileSize`.
    public static func upscaleTile(_ tile: CGImage) throws -> CGImage {
        guard tile.width == tileSize, tile.height == tileSize else {
            throw AIAutomationError.invalidInput(
                "AI upscale tile must be \(tileSize)×\(tileSize), got \(tile.width)×\(tile.height)")
        }
        let model = try loadModel()
        guard let inputBuffer = pixelBuffer(from: tile) else {
            throw AIAutomationError.invalidInput("AI upscale could not build a pixel buffer for a tile")
        }
        let input = try MLDictionaryFeatureProvider(dictionary: [
            inputFeatureName: MLFeatureValue(pixelBuffer: inputBuffer),
        ])
        let output: MLFeatureProvider
        do {
            output = try model.prediction(from: input)
        } catch {
            throw AIAutomationError.invalidInput("AI upscale prediction failed: \(error.localizedDescription)")
        }
        guard let outBuffer = output.featureValue(for: outputFeatureName)?.imageBufferValue,
              CVPixelBufferGetWidth(outBuffer) == tileSize * nativeScale,
              CVPixelBufferGetHeight(outBuffer) == tileSize * nativeScale else {
            throw AIAutomationError.invalidInput("AI upscale returned an unexpected output image")
        }
        guard let outImage = cgImage(from: outBuffer) else {
            throw AIAutomationError.invalidInput("AI upscale could not read the output image")
        }
        return outImage
    }

    // MARK: - Tiling

    /// Tile origins for one axis: 512-wide tiles with a 16 px
    /// overlap (stride 496); the last tile is shifted back so it ends
    /// exactly at `length`. A length ≤ 512 is a single tile at 0.
    static func tileOrigins(length: Int) -> [Int] {
        guard length > tileSize else { return [0] }
        let stride = tileSize - tileOverlap
        var origins: [Int] = []
        var origin = 0
        while origin + tileSize < length {
            origins.append(origin)
            origin += stride
        }
        origins.append(length - tileSize)
        return origins
    }

    /// Upscales the whole frame tile by tile and stitches the tiles
    /// with a linear cross-fade over the overlap bands. Pure
    /// geometry + the injected `tileInference`; the model is only
    /// involved through that closure.
    static func upscaleTiled(
        rgba: [UInt8], width: Int, height: Int,
        tileInference: (CGImage) throws -> CGImage
    ) throws -> [UInt8] {
        let outWidth = width * nativeScale
        let outHeight = height * nativeScale
        // Float accumulators: weighted colour sums + weight sums.
        var acc = [Float](repeating: 0, count: outWidth * outHeight * 4)
        var weights = [Float](repeating: 0, count: outWidth * outHeight)
        let xOrigins = tileOrigins(length: width)
        let yOrigins = tileOrigins(length: height)
        for y0 in yOrigins {
            for x0 in xOrigins {
                let tile = tileRGBA(rgba: rgba, width: width, height: height, x0: x0, y0: y0)
                guard let tileImage = ColorRender.cgImage(fromRGBA: tile, width: tileSize, height: tileSize) else {
                    throw AIAutomationError.invalidInput("AI upscale could not build a tile image")
                }
                let upscaled = try tileInference(tileImage)
                guard let upBytes = ColorRender.rgbaBytes(of: upscaled),
                      upBytes.width == tileSize * nativeScale,
                      upBytes.height == tileSize * nativeScale else {
                    throw AIAutomationError.invalidInput("AI upscale tile returned the wrong size")
                }
                blendTile(
                    upBytes.bytes, tileWidth: tileSize * nativeScale,
                    outX0: x0 * nativeScale, outY0: y0 * nativeScale,
                    outWidth: outWidth, outHeight: outHeight,
                    isFirstX: x0 == xOrigins.first, isLastX: x0 == xOrigins.last,
                    isFirstY: y0 == yOrigins.first, isLastY: y0 == yOrigins.last,
                    into: &acc, weights: &weights)
            }
        }
        // Normalise by the weight sums.
        var out = [UInt8](repeating: 0, count: outWidth * outHeight * 4)
        for i in 0..<(outWidth * outHeight) {
            let w = weights[i]
            guard w > 0 else { continue }
            for c in 0..<4 {
                out[i * 4 + c] = UInt8(min(255, max(0, Int((acc[i * 4 + c] / w).rounded()))))
            }
        }
        return out
    }

    /// Extracts one 512×512 input tile at (`x0`, `y0`), padding by
    /// edge replication when the tile overhangs the frame.
    static func tileRGBA(rgba: [UInt8], width: Int, height: Int, x0: Int, y0: Int) -> [UInt8] {
        var tile = [UInt8](repeating: 0, count: tileSize * tileSize * 4)
        for y in 0..<tileSize {
            let sy = min(height - 1, max(0, y0 + y))
            for x in 0..<tileSize {
                let sx = min(width - 1, max(0, x0 + x))
                let src = (sy * width + sx) * 4
                let dst = (y * tileSize + x) * 4
                tile[dst] = rgba[src]
                tile[dst + 1] = rgba[src + 1]
                tile[dst + 2] = rgba[src + 2]
                tile[dst + 3] = rgba[src + 3]
            }
        }
        return tile
    }

    /// Blends one upscaled tile into the accumulators. The weight is
    /// 1 in the tile interior and ramps linearly to 0 across the
    /// output overlap (64 px) at each edge that has a neighbour tile,
    /// so overlapping tiles cross-fade instead of seaming.
    static func blendTile(
        _ tile: [UInt8], tileWidth: Int,
        outX0: Int, outY0: Int, outWidth: Int, outHeight: Int,
        isFirstX: Bool, isLastX: Bool, isFirstY: Bool, isLastY: Bool,
        into acc: inout [Float], weights: inout [Float]
    ) {
        let overlapOut = tileOverlap * nativeScale
        let tileHeight = tile.count / max(1, tileWidth * 4)
        for y in 0..<tileHeight {
            let oy = outY0 + y
            guard oy >= 0, oy < outHeight else { continue }
            let wy: Float
            if !isFirstY, y < overlapOut {
                wy = Float(y + 1) / Float(overlapOut + 1)
            } else if !isLastY, y >= tileHeight - overlapOut {
                wy = Float(tileHeight - y) / Float(overlapOut + 1)
            } else {
                wy = 1
            }
            for x in 0..<tileWidth {
                let ox = outX0 + x
                guard ox >= 0, ox < outWidth else { continue }
                let wx: Float
                if !isFirstX, x < overlapOut {
                    wx = Float(x + 1) / Float(overlapOut + 1)
                } else if !isLastX, x >= tileWidth - overlapOut {
                    wx = Float(tileWidth - x) / Float(overlapOut + 1)
                } else {
                    wx = 1
                }
                let w = wx * wy
                let o = (oy * outWidth + ox)
                let s = (y * tileWidth + x) * 4
                for c in 0..<4 {
                    acc[o * 4 + c] += w * Float(tile[s + c])
                }
                weights[o] += w
            }
        }
    }

    /// Area-average downscale (used only to take a native 4× result
    /// to a requested 2×/3× target). Each output pixel averages the
    /// source pixels its footprint covers.
    static func boxDownscale(
        rgba: [UInt8], width: Int, height: Int,
        targetWidth: Int, targetHeight: Int
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: targetWidth * targetHeight * 4)
        let scaleX = Double(width) / Double(targetWidth)
        let scaleY = Double(height) / Double(targetHeight)
        for oy in 0..<targetHeight {
            let y0 = Int(Double(oy) * scaleY)
            let y1 = max(y0 + 1, Int(Double(oy + 1) * scaleY))
            for ox in 0..<targetWidth {
                let x0 = Int(Double(ox) * scaleX)
                let x1 = max(x0 + 1, Int(Double(ox + 1) * scaleX))
                var sums = [Double](repeating: 0, count: 4)
                var count = 0
                for sy in y0..<min(y1, height) {
                    for sx in x0..<min(x1, width) {
                        let s = (sy * width + sx) * 4
                        for c in 0..<4 { sums[c] += Double(rgba[s + c]) }
                        count += 1
                    }
                }
                let d = (oy * targetWidth + ox) * 4
                for c in 0..<4 {
                    out[d + c] = UInt8(min(255, max(0, Int((sums[c] / Double(max(1, count))).rounded()))))
                }
            }
        }
        return out
    }

    // MARK: - Pixel-buffer conversion

    /// Draws a CGImage into a 32BGRA pixel buffer (the format Core
    /// ML accepts for an image input; the model card's RGB constraint
    /// is honoured by Core ML's own colour conversion).
    static func pixelBuffer(from image: CGImage) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, image.width, image.height,
            kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let context = CGContext(
            data: base, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }

    /// Reads a Core ML output image buffer as a CGImage. Handles the
    /// 32BGRA buffers Core ML produces for image outputs (and 32ARGB
    /// as a fallback); returns nil for anything else.
    static func cgImage(from buffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let bitmapInfo: UInt32
        switch format {
        case kCVPixelFormatType_32BGRA:
            bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        case kCVPixelFormatType_32ARGB:
            bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        default:
            return nil
        }
        guard let context = CGContext(
            data: base, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo) else { return nil }
        return context.makeImage()
    }
}
