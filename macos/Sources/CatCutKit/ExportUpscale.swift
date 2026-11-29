import CoreGraphics
import Foundation

// MARK: - AI upscale at export (S8, plan §1.7-6)
//
// The S6 Lanczos engine (`SuperResolution.lanczosUpscale`) existed
// but was not wired into export. This adds the export option and
// applies it in the export path, after the frame is rendered (and
// after subtitle burn-in, so burned-in text upscales too): the
// writer is configured for the UPSCALED size, so the emitted file
// really is that many pixels, not a preset-size file with an upscale
// flag on it.
//
// Honest scope, kept from S6: the Lanczos path is high-quality
// resampling, NOT AI super-resolution — it sharpens nothing beyond
// resampling. The AI path (`mode: .ai`) still throws the S6
// `.upscaleModelNotAvailable` error, because no CoreML
// super-resolution model is bundled in this build; the export
// refuses the AI request up front (before any encoder session is
// created) instead of silently substituting Lanczos and calling it AI.

public enum ExportUpscaleMode: String, Codable, Equatable {
    /// High-quality Lanczos-3 resampling (available).
    case lanczos
    /// CoreML super-resolution (no model bundled — always errors).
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
/// out, via `ColorRender`). The AI mode throws
/// `AIAutomationError.upscaleModelNotAvailable` — the same honest
/// error the S6 engine throws — and never substitutes Lanczos.
public enum ExportUpscaler {
    /// Upscales `image` per `options`. Returns an image at
    /// `options.outputSize` for the Lanczos mode.
    public static func upscaleFrame(_ image: CGImage, options: ExportUpscaleOptions) throws -> CGImage {
        switch options.mode {
        case .ai:
            throw AIAutomationError.upscaleModelNotAvailable
        case .lanczos:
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
    }

    /// Lanczos-3 resample of an RGBA buffer to the option's target
    /// size. The AI mode throws `.upscaleModelNotAvailable`.
    public static func upscaleRGBA(
        _ rgba: [UInt8], width: Int, height: Int, options: ExportUpscaleOptions
    ) throws -> [UInt8] {
        switch options.mode {
        case .ai:
            throw AIAutomationError.upscaleModelNotAvailable
        case .lanczos:
            let target = options.outputSize(forWidth: width, height: height)
            return try SuperResolution.lanczosUpscale(
                rgba: rgba, width: width, height: height,
                targetWidth: target.width, targetHeight: target.height)
        }
    }

    /// The S6 AI entry point, kept as the canonical model-missing
    /// check: it always throws `.upscaleModelNotAvailable` until a
    /// freely usable CoreML super-resolution model is bundled and its
    /// licence verified.
    public static func requestAIModelUpscale(
        rgba: [UInt8], width: Int, height: Int, targetWidth: Int, targetHeight: Int
    ) throws -> [UInt8] {
        try SuperResolution.upscaleWithModel(
            rgba: rgba, width: width, height: height,
            targetWidth: targetWidth, targetHeight: targetHeight)
    }
}
