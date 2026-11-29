// MARK: - Trackable local colour windows (S8, plan §1.3-2)
//
// A local colour window is a shape (ellipse / rect) plus a per-window
// grade. Its centre follows a tracked trajectory across frames — the
// same pattern as `SubjectTracker` in AIAutomation.swift: sampled
// positions, a 5-frame moving average, a 0.6 normalized-units/second
// speed limit, and lost frames that hold the last known position and
// never invent one. The window's grade applies locally in the shared
// render pre-pass (`S3LayerPrepass`, CPU LUT path), so preview and
// export see the same pixels.
//
// Time base: plans are indexed by SOURCE time (media time in seconds,
// `SceneLayer.sourceTimeSeconds`). Tracking follows media frames, not
// timeline position, so a plan stays correct when the clip is moved
// or trimmed on the timeline.

import CoreGraphics
import Foundation

public enum LocalColourWindowShape: String, Codable, CaseIterable {
    case ellipse, rect
}

/// The static definition of one window: shape, size, grade, edge
/// feather and strength. The centre is NOT stored here — it comes
/// from the tracked plan, frame by frame.
public struct LocalColourWindow: Codable, Equatable {
    public var id: UUID
    public var name: String
    public var shape: LocalColourWindowShape
    /// Normalized size (0...1 of the frame), centred on the tracked point.
    public var size: CGSize
    public var grade: AdvancedColor
    /// Edge feather in normalized canvas units (0 = hard edge).
    public var feather: Double
    /// 0...1 strength of the window's grade.
    public var opacity: Double

    public init(
        id: UUID = UUID(), name: String = "", shape: LocalColourWindowShape = .ellipse,
        size: CGSize = CGSize(width: 0.4, height: 0.4), grade: AdvancedColor = AdvancedColor(),
        feather: Double = 0.05, opacity: Double = 1
    ) {
        self.id = id
        self.name = name
        self.shape = shape
        self.size = CGSize(width: clamp01(size.width), height: clamp01(size.height))
        self.grade = grade
        self.feather = max(0, feather)
        self.opacity = clamp01(opacity)
    }
}

/// One sampled centre of a tracked window. `lost` frames carry the
/// last known centre in `x`/`y` but must never be used as a fresh
/// detection — callers use `centre(at:)` (nil on lost) or
/// `centreHolding(at:)` (last found centre).
public struct TrackedWindowPoint: Codable, Equatable {
    public var x: Double
    public var y: Double
    public var lost: Bool

    public init(x: Double, y: Double, lost: Bool) {
        self.x = clamp01(x)
        self.y = clamp01(y)
        self.lost = lost
    }
}

/// A tracked window: its definition plus one sampled centre per
/// frame at `frameRate` (the tracking sample rate, not the timeline
/// frame rate — same convention as `ReframePlan`).
public struct LocalColourWindowPlan: Codable, Equatable {
    public var window: LocalColourWindow
    public var frameRate: Double
    public var points: [TrackedWindowPoint]
    /// Centre to use before the first detection (e.g. the author's
    /// placed position). Nil = no window until the first detection.
    public var initialCentre: CGPoint?

    public init(
        window: LocalColourWindow, frameRate: Double,
        points: [TrackedWindowPoint] = [], initialCentre: CGPoint? = nil
    ) {
        self.window = window
        self.frameRate = frameRate
        self.points = points
        self.initialCentre = initialCentre
    }

    private func index(at time: Double) -> Int? {
        guard frameRate > 0, !points.isEmpty else { return nil }
        return min(points.count - 1, max(0, Int(time * frameRate)))
    }

    /// Tracked centre at source time `time`; nil on lost frames and
    /// before the first detection (when there is no initial centre).
    public func centre(at time: Double) -> CGPoint? {
        guard let i = index(at: time) else { return initialCentre }
        let point = points[i]
        return point.lost ? nil : CGPoint(x: point.x, y: point.y)
    }

    /// Centre for rendering at source time `time`: the tracked centre
    /// when found, otherwise the last found centre at or before this
    /// frame, otherwise `initialCentre`. Nil only when nothing has
    /// ever been found and no initial centre was set — the window is
    /// then not drawn at all.
    public func centreHolding(at time: Double) -> CGPoint? {
        guard let i = index(at: time) else { return initialCentre }
        for j in stride(from: i, through: 0, by: -1) where !points[j].lost {
            return CGPoint(x: points[j].x, y: points[j].y)
        }
        return initialCentre
    }

    /// The window's rect (normalized canvas coords) at source time
    /// `time`, holding on lost frames. Nil when there is no centre.
    public func rect(at time: Double) -> CGRect? {
        guard let c = centreHolding(at: time) else { return nil }
        return CGRect(
            x: c.x - window.size.width / 2, y: c.y - window.size.height / 2,
            width: window.size.width, height: window.size.height)
    }
}

/// Builds tracked-window trajectories from sampled centres, using
/// the `SubjectTracker` pattern: 5-frame moving average + 0.6
/// normalized-units/second speed limit; lost samples stay lost.
public enum LocalColourWindowTracker {
    public static let maxSpeedPerSecond = 0.6
    public static let smoothingWindow = 5

    /// One point per input centre. `nil` centres become `.lost` and
    /// never invent a position; the smoother holds its state across
    /// lost frames.
    public static func track(
        centres: [(x: Double, y: Double)?], frameRate: Double
    ) -> [TrackedWindowPoint] {
        guard frameRate > 0 else {
            return centres.map { _ in TrackedWindowPoint(x: 0.5, y: 0.5, lost: true) }
        }
        let maxStep = maxSpeedPerSecond / frameRate
        var history: [(x: Double, y: Double)] = []
        var previous: (x: Double, y: Double)? = nil
        var lastKnown: (x: Double, y: Double) = (0.5, 0.5)
        var out: [TrackedWindowPoint] = []
        for centre in centres {
            guard let raw = centre else {
                out.append(TrackedWindowPoint(x: lastKnown.x, y: lastKnown.y, lost: true))
                continue
            }
            history.append(raw)
            if history.count > smoothingWindow { history.removeFirst() }
            var avg = (
                x: history.map { $0.x }.reduce(0, +) / Double(history.count),
                y: history.map { $0.y }.reduce(0, +) / Double(history.count))
            if let prev = previous {
                let dx = avg.x - prev.x, dy = avg.y - prev.y
                let step = sqrt(dx * dx + dy * dy)
                if step > maxStep, step > 0 {
                    avg.x = prev.x + dx * maxStep / step
                    avg.y = prev.y + dy * maxStep / step
                }
            }
            previous = avg
            lastKnown = avg
            out.append(TrackedWindowPoint(x: avg.x, y: avg.y, lost: false))
        }
        return out
    }
}

// MARK: - Local application (CPU pixel path)

/// Alpha (0...1) of a window at a normalized canvas point, for a
/// window centred at `centre`. SDF-based, same convention as
/// `shapeMaskAlpha`: 1 inside the shape, smooth ramp over `feather`
/// outside the edge.
public func localWindowAlpha(_ window: LocalColourWindow, centre: CGPoint, at point: CGPoint) -> Double {
    let dx = (point.x - centre.x) / max(1e-9, window.size.width / 2)
    let dy = (point.y - centre.y) / max(1e-9, window.size.height / 2)
    let d: Double
    switch window.shape {
    case .ellipse:
        d = sqrt(dx * dx + dy * dy) - 1
    case .rect:
        d = max(abs(dx), abs(dy)) - 1
    }
    let featherUnits = window.feather / max(1e-9, window.size.width / 2)
    if featherUnits <= 0 { return d <= 0 ? 1 : 0 }
    return clamp01(0.5 - d / (2 * featherUnits))
}

/// Applies one tracked window's grade to an RGBA buffer (alpha
/// untouched): each pixel blends from its original colour toward
/// the window grade by `alpha * opacity`. Pixels outside the window
/// are untouched, byte for byte.
public func applyLocalColourWindow(
    _ rgba: inout [UInt8], width: Int, height: Int,
    window: LocalColourWindow, centre: CGPoint
) {
    guard width > 0, height > 0, window.opacity > 0, !window.grade.isIdentity else { return }
    for y in 0..<height {
        for x in 0..<width {
            let point = CGPoint(
                x: (Double(x) + 0.5) / Double(width),
                y: (Double(y) + 0.5) / Double(height))
            let a = localWindowAlpha(window, centre: centre, at: point) * window.opacity
            guard a > 0 else { continue }
            let i = (y * width + x) * 4
            guard let graded = try? applyAdvancedColor(
                window.grade,
                r: Double(rgba[i]) / 255, g: Double(rgba[i + 1]) / 255, b: Double(rgba[i + 2]) / 255)
            else { continue }
            rgba[i] = UInt8(clamp01(Double(rgba[i]) / 255 + (graded.r - Double(rgba[i]) / 255) * a) * 255)
            rgba[i + 1] = UInt8(clamp01(Double(rgba[i + 1]) / 255 + (graded.g - Double(rgba[i + 1]) / 255) * a) * 255)
            rgba[i + 2] = UInt8(clamp01(Double(rgba[i + 2]) / 255 + (graded.b - Double(rgba[i + 2]) / 255) * a) * 255)
        }
    }
}

// MARK: - Placed plans (S9c)

extension LocalColourWindowPlan {
    /// A plan for a window the author placed by hand: one tracked
    /// point at `centre` plus that centre as the initial centre, so
    /// `centre(at:)` / `rect(at:)` return it for every source time
    /// until a real tracking pass replaces the points.
    public static func placed(window: LocalColourWindow, centre: CGPoint, frameRate: Double = 30) -> LocalColourWindowPlan {
        let point = TrackedWindowPoint(x: centre.x, y: centre.y, lost: false)
        return LocalColourWindowPlan(window: window, frameRate: frameRate, points: [point], initialCentre: centre)
    }
}
