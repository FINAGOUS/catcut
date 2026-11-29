import CoreGraphics
import Foundation

// MARK: - Frame interpolation at export (S8, plan §1.7-5)
//
// S6 computed only an interpolation summary (`FrameInterpolator
// .frameCount`): nothing stored it and nothing applied it. This wires
// interpolation into the export path (the shared render path —
// `TimelineRenderer` / `FrameScene`): an export option "interpolate
// to N fps" that actually emits interpolated frames at export.
//
// How it works: the export loop runs at the TARGET frame rate. For
// each output frame the plan finds the two bracketing SOURCE frames
// (at the preset frame rate) and the blend factor between them; both
// source frames are rendered through the shared path and blended with
// the S6 block-motion-compensated `FrameInterpolator.interpolate`.
// Output frames that land exactly on a source frame, and the final
// source frame (which has no successor), are emitted unblended —
// interpolation never invents a frame past the end of the timeline.
//
// Honest scope: this is motion-compensated blending, not optical
// flow — quality is below Adobe's, as S6 already states. It changes
// the frame COUNT (duration is unchanged); audio is untouched.

/// The interpolation plan for one export: source fps -> target fps
/// over a fixed duration. Pure value type, fully headless-testable.
public struct ExportInterpolationPlan: Equatable {
    public var durationSeconds: Double
    public var sourceFps: Double
    public var targetFps: Double

    public init(durationSeconds: Double, sourceFps: Double, targetFps: Double) {
        self.durationSeconds = durationSeconds
        self.sourceFps = sourceFps
        self.targetFps = targetFps
    }

    /// Number of frames the source timeline has at `sourceFps`.
    public var sourceFrameCount: Int {
        max(1, Int((durationSeconds * sourceFps).rounded()))
    }

    /// Number of frames the export emits at `targetFps` (same
    /// duration). Delegates to the S6 frame-count rule.
    public var outputFrameCount: Int {
        FrameInterpolator.frameCount(
            sourceFrames: sourceFrameCount, sourceFps: sourceFps, targetFps: targetFps)
    }

    /// Output frame times at the target frame rate.
    public func outputTimes() -> [Double] {
        (0..<outputFrameCount).map { Double($0) / targetFps }
    }

    /// The two source frames bracketing output frame `index`, and the
    /// blend factor between them (0 = exactly the first frame,
    /// 1 = exactly the second). The second time is clamped to the last
    /// source frame, so the final output frame never reads past the end.
    public func sourcePair(forOutputFrame index: Int) -> (t0: Double, t1: Double, alpha: Double) {
        let time = Double(index) / targetFps
        let position = time * sourceFps
        let i0 = Int(floor(position))
        let alpha = position - Double(i0)
        let t0 = Double(i0) / sourceFps
        let t1 = Double(min(i0 + 1, sourceFrameCount - 1)) / sourceFps
        return (t0, t1, alpha)
    }

    /// True when output frame `index` is a genuine blend (strictly
    /// between two distinct source frames). Frames on a source
    /// boundary and the held last frame are not interpolated.
    public func isInterpolated(outputFrameIndex index: Int) -> Bool {
        let pair = sourcePair(forOutputFrame: index)
        return pair.alpha > 1e-9 && pair.t1 > pair.t0
    }

    /// How many of the output frames are genuine blends.
    public var interpolatedFrameCount: Int {
        (0..<outputFrameCount).filter { isInterpolated(outputFrameIndex: $0) }.count
    }

    /// Validates an "interpolate to N fps" request against the preset
    /// frame rate. Interpolating to at-or-below the source rate would
    /// emit no new frames, so it is rejected, not silently ignored.
    public static func validate(targetFps: Double, sourceFps: Double) throws {
        guard targetFps > 0, targetFps <= 120 else {
            throw ExportError.invalidPreset("interpolation target frame rate \(targetFps) is outside 1…120 fps")
        }
        guard targetFps > sourceFps else {
            throw ExportError.invalidPreset(
                "interpolation target \(targetFps) fps must be above the preset frame rate \(sourceFps) fps")
        }
    }
}

/// Renders output frames for an interpolated export through the
/// shared render path. Falls back to the nearest source frame when a
/// blend cannot be produced (missing frame, size mismatch) — the
/// export still emits a frame for every output slot, never a gap.
public enum ExportFrameInterpolator {
    /// Blends two same-size RGBA frames at `alpha` (0 = `a`, 1 = `b`).
    public static func interpolateFrames(
        a: [UInt8], b: [UInt8], width: Int, height: Int, alpha: Double
    ) -> [UInt8] {
        FrameInterpolator.interpolate(a: a, b: b, width: width, height: height, alpha: alpha)
    }

    /// Renders the output frame at `time` (an output-frame time at
    /// `targetFps`) by rendering its bracketing source frames and
    /// blending them. Returns nil only when no source frame at all
    /// could be rendered (the caller then writes a blank frame, as
    /// the non-interpolated path already does).
    public static func renderOutputFrame(
        document: TimelineDocument,
        at time: Double,
        sourceFps: Double,
        targetFps: Double,
        canvasSize: CGSize,
        mediaItems: [UUID: MediaItem],
        proxyManager: ProxyManager,
        cacheDir: URL,
        preferMetal: Bool = true
    ) async -> CGImage? {
        let plan = ExportInterpolationPlan(
            durationSeconds: document.durationSeconds, sourceFps: sourceFps, targetFps: targetFps)
        let index = Int((time * targetFps).rounded())
        let pair = plan.sourcePair(forOutputFrame: index)
        let first = await TimelineRenderer.export(
            document: document, at: pair.t0,
            canvasSize: canvasSize,
            mediaItems: mediaItems,
            proxyManager: proxyManager,
            cacheDir: cacheDir,
            preferMetal: preferMetal)
        guard let firstImage = first.image else { return nil }
        guard pair.alpha > 1e-9, pair.t1 > pair.t0 else { return firstImage }
        let second = await TimelineRenderer.export(
            document: document, at: pair.t1,
            canvasSize: canvasSize,
            mediaItems: mediaItems,
            proxyManager: proxyManager,
            cacheDir: cacheDir,
            preferMetal: preferMetal)
        guard let secondImage = second.image,
              let a = ColorRender.rgbaBytes(of: firstImage),
              let b = ColorRender.rgbaBytes(of: secondImage),
              a.width == b.width, a.height == b.height else {
            return firstImage
        }
        let blended = FrameInterpolator.interpolate(
            a: a.bytes, b: b.bytes, width: a.width, height: a.height, alpha: pair.alpha)
        return ColorRender.cgImage(fromRGBA: blended, width: a.width, height: a.height) ?? firstImage
    }
}
