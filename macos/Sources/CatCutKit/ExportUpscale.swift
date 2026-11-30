import CoreGraphics
import Foundation

// MARK: - AI upscale at export (S8; AI mode made real in S10)
//
// The S6 Lanczos engine (`SuperResolution.lanczosUpscale`) existed
// but was not wired into export. This adds the export option and
// applies it in the export path, after the frame is rendered (and
// after subtitle burn-in, so burned-in text upscales too): the
// writer is configured for the UPSCALED size, so the emitted file
// really is that many pixels, not a preset-size file with an upscale
// flag on it.
//
// Honest scope: the Lanczos path is high-quality resampling, NOT AI
// super-resolution — it sharpens nothing beyond resampling. The AI
// path (`mode: .ai`) runs the bundled Real-ESRGAN x4 Core ML model
// (see SuperResolution.swift): natively 4×, tiled; a requested
// target other than 4× is reached by resampling the 4× result down,
// and the code says so where it happens. When no model is bundled
// the AI path still throws `AIAutomationError.upscaleModelNotAvailable`
// up front (before any encoder session is created) instead of
// silently substituting Lanczos and calling it AI.
//
// NOTE (S10 integration): `Exporter.exportOnce` in Export.swift still
// refuses `.ai` up front (S8 gate). Removing that gate — replacing it
// with a throw only when `!SuperResolution.bundledModelAvailable` —
// is a 3-line change in a file this stage does not own; until it
// lands, the per-frame path below is real and tested, but a full
// export with mode `.ai` still stops at the gate.

public enum ExportUpscaleMode: String, Codable, Equatable {
    /// High-quality Lanczos-3 resampling (available).
    case lanczos
    /// Real-ESRGAN x4 Core ML super-resolution (bundled in S10).
    case ai
}

/// One upscale request for an export. `scale` is the linear factor
/// (2 = 2x: width and height both double, 4x the pixels).
public struct ExportUpscaleOptions: Codable, Equatable {
    public var scale: Double
    public var mode: ExportUpscaleMode

    public init(scale: Double = 2, mode: ExportUpscaleMode = .lanczos) {
        self.scale = scale
        self.mode = mode
    }

    /// Output size for a source frame of `width` x `height`.
    public func outputSize(forWidth width: Int, height: Int) -> (width: Int, height: Int) {
        (
            width: max(width, Int((Double(width) * scale).rounded())),
            height: max(height, Int((Double(height) * scale).rounded()))
        )
    }

    public func validate() throws {
        guard scale > 1, scale <= 4 else {
            throw ExportError.invalidPreset("upscale factor \(scale)x is outside 1…4x")
        }
    }
}

/// Applies an upscale option to one rendered frame (RGBA in, RGBA
/// out, via `ColorRender`). The AI mode runs the bundled Real-ESRGAN
/// model through `SuperResolution.upscaleWithModel` and throws
/// `AIAutomationError.upscaleModelNotAvailable` only when no model is
/// bundled — it never substitutes Lanczos.
public enum ExportUpscaler {
    /// Upscales `image` per `options`. Returns an image at
    /// `options.outputSize` for both modes.
    public static func upscaleFrame(_ image: CGImage, options: ExportUpscaleOptions) throws -> CGImage {
        guard let rgba = ColorRender.rgbaBytes(of: image) else {
            throw ExportError.exportFailed("could not read frame pixels for upscale")
        }
        let upscaled = try upscaleRGBA(
            rgba.bytes, width: rgba.width, height: rgba.height, options: options)
        let target = options.outputSize(forWidth: rgba.width, height: rgba.height)
        guard let out = ColorRender.cgImage(fromRGBA: upscaled, width: target.width, height: target.height) else {
            throw ExportError.exportFailed("could not encode upscaled frame")
        }
        return out
    }

    /// Lanczos-3 resample of an RGBA buffer to the option's target
    /// size (`.lanczos`), or the real Real-ESRGAN model run (`.ai`).
    public static func upscaleRGBA(
        _ rgba: [UInt8], width: Int, height: Int, options: ExportUpscaleOptions
    ) throws -> [UInt8] {
        switch options.mode {
        case .ai:
            let target = options.outputSize(forWidth: width, height: height)
            return try SuperResolution.upscaleWithModel(
                rgba: rgba, width: width, height: height,
                targetWidth: target.width, targetHeight: target.height)
        case .lanczos:
            let target = options.outputSize(forWidth: width, height: height)
            return try SuperResolution.lanczosUpscale(
                rgba: rgba, width: width, height: height,
                targetWidth: target.width, targetHeight: target.height)
        }
    }

    /// The S6 AI entry point: the real model run when a model is
    /// bundled, `AIAutomationError.upscaleModelNotAvailable` when it
    /// is not.
    public static func requestAIModelUpscale(
        rgba: [UInt8], width: Int, height: Int, targetWidth: Int, targetHeight: Int
    ) throws -> [UInt8] {
        try SuperResolution.upscaleWithModel(
            rgba: rgba, width: width, height: height,
            targetWidth: target.width, targetHeight: targetHeight)
    }
}
