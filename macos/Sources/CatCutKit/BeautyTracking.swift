// MARK: - Beauty face tracking (S8, plan §1.3-3)
//
// Beauty (skin smoothing / brightening, the existing S3 behaviour in
// `BufferOps.applyBeauty`, which only ever acts inside a portrait
// mask) following the face across frames. Face rects are detected per
// sampled frame with Vision `VNDetectFaceRectanglesRequest` through
// an injectable `FaceDetector`, so tests can drive the whole pipeline
// with synthetic rects headless; the real Vision path is exercised
// only where a real face (or an honest no-face result) is expected.
// Trajectory smoothing reuses the `SubjectTracker` pattern: a
// 5-frame moving average over centre and size, a 0.6
// normalized-units/second centre speed limit, and lost frames that
// hold the last rect and never invent one.
//
// Time base: plans are indexed by SOURCE time (media time in seconds,
// `SceneLayer.sourceTimeSeconds`), like `LocalColourWindowPlan` —
// tracking follows media frames, not timeline position.

import CoreGraphics
import Foundation
import Vision

/// A detected face rect in normalized canvas coords, top-left origin
/// (0...1). `confidence` is the Vision observation confidence when
/// the rect came from Vision, 1.0 for synthetic/test rects.
public struct FaceRect: Codable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var confidence: Double

    public init(x: Double, y: Double, width: Double, height: Double, confidence: Double = 1) {
        self.x = clamp01(x)
        self.y = clamp01(y)
        self.width = clamp01(width)
        self.height = clamp01(height)
        self.confidence = clamp01(confidence)
    }

    public init(centre: CGPoint, size: CGSize, confidence: Double = 1) {
        self.init(
            x: centre.x - size.width / 2, y: centre.y - size.height / 2,
            width: size.width, height: size.height, confidence: confidence)
    }

    public var centre: CGPoint { CGPoint(x: x + width / 2, y: y + height / 2) }
    public var size: CGSize { CGSize(width: width, height: height) }
    public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
}

/// Detects face rects in one frame. Injectable so the tracking logic
/// is testable headless; the production implementation is Vision.
public protocol FaceDetector {
    func detectFaces(in image: CGImage) async throws -> [FaceRect]
}

/// Vision face detection (`VNDetectFaceRectanglesRequest`, system
/// framework, no bundled model). Vision reports rects in normalized
/// coords with a bottom-left origin; they are flipped to the
/// top-left origin this codebase uses. Results are sorted largest
/// first. Returns [] when Vision runs cleanly and finds no face.
public struct VisionFaceDetector: FaceDetector {
    public init() {}

    public func detectFaces(in image: CGImage) async throws -> [FaceRect] {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        guard let observations = request.results else { return [] }
        return observations.map { obs in
            let box = obs.boundingBox
            return FaceRect(
                x: box.minX, y: 1 - box.maxY,
                width: box.width, height: box.height,
                confidence: Double(obs.confidence))
        }
        .filter { !$0.isEmpty }
        .sorted { $0.width * $0.height > $1.width * $1.height }
    }
}

/// Test / offline detector: returns the same configured rects for
/// every frame. (Production code uses `VisionFaceDetector`.)
public struct StaticFaceDetector: FaceDetector {
    public var rects: [FaceRect]

    public init(rects: [FaceRect]) {
        self.rects = rects
    }

    public func detectFaces(in image: CGImage) async throws -> [FaceRect] {
        rects
    }
}

/// One sampled face rect of a tracked beauty plan. `lost` frames
/// carry the last known rect but must never be used as a fresh
/// detection.
public struct TrackedFacePoint: Codable, Equatable {
    public var rect: FaceRect
    public var lost: Bool

    public init(rect: FaceRect, lost: Bool) {
        self.rect = rect
        self.lost = lost
    }
}

/// Builds tracked-face trajectories from sampled rects, using the
/// `SubjectTracker` pattern: 5-frame moving average over centre and
/// size, 0.6 normalized-units/second centre speed limit; lost samples
/// stay lost and hold the last rect.
public enum BeautyFaceTracker {
    public static let maxSpeedPerSecond = 0.6
    public static let smoothingWindow = 5

    /// One point per input rect. `nil` rects become lost points and
    /// never invent a position; the smoother holds its state across
    /// lost frames.
    public static func track(rects: [FaceRect?], frameRate: Double) -> [TrackedFacePoint] {
        guard frameRate > 0 else {
            return rects.map { _ in TrackedFacePoint(rect: FaceRect(x: 0, y: 0, width: 0, height: 0), lost: true) }
        }
        let maxStep = maxSpeedPerSecond / frameRate
        var history: [FaceRect] = []
        var previous: FaceRect? = nil
        var lastKnown: FaceRect? = nil
        var out: [TrackedFacePoint] = []
        for rect in rects {
            guard let raw = rect, !raw.isEmpty else {
                let held = lastKnown ?? FaceRect(x: 0, y: 0, width: 0, height: 0)
                out.append(TrackedFacePoint(rect: held, lost: true))
                continue
            }
            history.append(raw)
            if history.count > smoothingWindow { history.removeFirst() }
            let n = Double(history.count)
            var avg = FaceRect(
                centre: CGPoint(
                    x: history.map { $0.centre.x }.reduce(0, +) / n,
                    y: history.map { $0.centre.y }.reduce(0, +) / n),
                size: CGSize(
                    width: history.map { $0.width }.reduce(0, +) / n,
                    height: history.map { $0.height }.reduce(0, +) / n),
                confidence: raw.confidence)
            if let prev = previous {
                let dx = avg.centre.x - prev.centre.x, dy = avg.centre.y - prev.centre.y
                let step = sqrt(dx * dx + dy * dy)
                if step > maxStep, step > 0 {
                    let cx = prev.centre.x + dx * maxStep / step
                    let cy = prev.centre.y + dy * maxStep / step
                    avg = FaceRect(centre: CGPoint(x: cx, y: cy), size: avg.size, confidence: avg.confidence)
                }
            }
            previous = avg
            lastKnown = avg
            out.append(TrackedFacePoint(rect: avg, lost: false))
        }
        return out
    }

    /// Runs a detector over sampled frames and builds a plan from the
    /// largest detected face per frame (nil when a frame has no face).
    public static func plan(
        from detector: any FaceDetector, frames: [CGImage],
        frameRate: Double, settings: BeautySettings = BeautySettings()
    ) async throws -> TrackedBeautyPlan {
        var rects: [FaceRect?] = []
        for frame in frames {
            rects.append(try await detector.detectFaces(in: frame).first)
        }
        return TrackedBeautyPlan(frameRate: frameRate, points: track(rects: rects, frameRate: frameRate), settings: settings)
    }

    /// Builds a plan directly from sampled rects (no detector).
    public static func plan(
        from rects: [FaceRect?], frameRate: Double,
        settings: BeautySettings = BeautySettings()
    ) -> TrackedBeautyPlan {
        TrackedBeautyPlan(frameRate: frameRate, points: track(rects: rects, frameRate: frameRate), settings: settings)
    }
}

/// A tracked beauty plan: one sampled face rect per frame at
/// `frameRate` (the tracking sample rate), plus the beauty settings
/// to apply inside the face mask.
public struct TrackedBeautyPlan: Codable, Equatable {
    public var frameRate: Double
    public var points: [TrackedFacePoint]
    public var settings: BeautySettings

    public init(frameRate: Double, points: [TrackedFacePoint] = [], settings: BeautySettings = BeautySettings()) {
        self.frameRate = frameRate
        self.points = points
        self.settings = settings
    }

    /// A plan from a single detected face (one sampled frame): the
    /// face rect holds for every source time until a multi-frame
    /// tracking pass replaces the points. Used by the colour panel's
    /// Detect-faces entry, which only has the current frame.
    public init(singleFace face: FaceRect, frameRate: Double, settings: BeautySettings = BeautySettings()) {
        self.init(frameRate: frameRate, points: BeautyFaceTracker.track(rects: [face], frameRate: frameRate), settings: settings)
    }

    private func index(at time: Double) -> Int? {
        guard frameRate > 0, !points.isEmpty else { return nil }
        return min(points.count - 1, max(0, Int(time * frameRate)))
    }

    /// Tracked face rect at source time `time`; nil on lost frames
    /// and before the first detection.
    public func rect(at time: Double) -> FaceRect? {
        guard let i = index(at: time) else { return nil }
        let point = points[i]
        return point.lost || point.rect.isEmpty ? nil : point.rect
    }

    /// Face rect for rendering at source time `time`: the tracked
    /// rect when found, otherwise the last found rect at or before
    /// this frame. Nil only when no face has ever been found — the
    /// beauty mask is then empty and nothing is applied.
    public func rectHolding(at time: Double) -> FaceRect? {
        guard let i = index(at: time) else { return nil }
        for j in stride(from: i, through: 0, by: -1) where !points[j].lost && !points[j].rect.isEmpty {
            return points[j].rect
        }
        return nil
    }

    /// Portrait mask for the frame at source time `time`: an ellipse
    /// inscribed in the held face rect, alpha 1 inside 80% of the
    /// ellipse radius and ramping to 0 at the edge. Nil when no face
    /// has ever been found. The mask is built at frame size, so the
    /// pre-pass can use it directly without resampling.
    public func mask(at time: Double, width: Int, height: Int) -> PortraitMask? {
        guard let rect = rectHolding(at: time) else { return nil }
        return TrackedBeautyPlan.beautyMask(for: rect, width: width, height: height)
    }

    /// Ellipse-inscribed portrait mask for one face rect.
    public static func beautyMask(for rect: FaceRect, width: Int, height: Int) -> PortraitMask {
        guard width > 0, height > 0, !rect.isEmpty else {
            return PortraitMask.empty(width: max(1, width), height: max(1, height))
        }
        let centre = rect.centre
        var alpha = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let nx = (Double(x) + 0.5) / Double(width)
                let ny = (Double(y) + 0.5) / Double(height)
                let dx = (nx - centre.x) / max(1e-9, rect.width / 2)
                let dy = (ny - centre.y) / max(1e-9, rect.height / 2)
                let d = sqrt(dx * dx + dy * dy)
                // 1 inside 0.8 radii, linear ramp to 0 at the edge.
                let a = d <= 0.8 ? 1.0 : clamp01((1.0 - d) / 0.2)
                alpha[y * width + x] = Float(a)
            }
        }
        return PortraitMask(width: width, height: height, alpha: alpha, foundPerson: true)
    }
}
