import Foundation

// MARK: - Keyframes (S2)
//
// Position / scale / rotation / opacity / effect-parameter tracks with
// cubic-bezier interpolation between points, plus a headless-testable
// keyframe graph view model. Evaluation is a pure function of time, so
// tests can assert exact values without any UI or media.

/// Which clip property a keyframe track animates.
public enum KeyframeProperty: String, Codable, CaseIterable {
    /// Normalized horizontal centre of the clip frame (0...1, default 0.5).
    case positionX
    /// Normalized vertical centre of the clip frame (0...1, default 0.5).
    case positionY
    /// Uniform scale factor (default 1.0).
    case scale
    /// Rotation in degrees, clockwise (default 0).
    case rotation
    /// Opacity 0...1 (default 1.0).
    case opacity
    /// Generic effect parameter, 0...1 (default 0).
    case effect

    public var defaultValue: Double {
        switch self {
        case .positionX, .positionY: return 0.5
        case .scale: return 1.0
        case .rotation: return 0.0
        case .opacity: return 1.0
        case .effect: return 0.0
        }
    }
}

/// One keyframe point. `outTangent` / `inTangent` are cubic-bezier control
/// offsets expressed as fractions of the neighbouring segment (time 0...1,
/// value 0...1). (0, 0) eases smoothly through the point (flat tangents);
/// (1/3, 1/3) is a straight linear segment. Tangents are clamped to
/// [-1, 1] on decode.
public struct KeyframePoint: Codable, Equatable {
    /// Seconds, relative to the clip start.
    public var time: Double
    public var value: Double
    /// Outgoing tangent (time fraction, value fraction).
    public var outTangentX: Double
    public var outTangentY: Double
    /// Incoming tangent (time fraction, value fraction).
    public var inTangentX: Double
    public var inTangentY: Double

    public init(
        time: Double,
        value: Double,
        outTangentX: Double = 0, outTangentY: Double = 0,
        inTangentX: Double = 0, inTangentY: Double = 0
    ) {
        self.time = time
        self.value = value
        self.outTangentX = outTangentX
        self.outTangentY = outTangentY
        self.inTangentX = inTangentX
        self.inTangentY = inTangentY
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        time = c.decodeOrDefault(Double.self, forKey: .time, default: 0)
        value = c.decodeOrDefault(Double.self, forKey: .value, default: 0)
        outTangentX = min(1, max(-1, c.decodeOrDefault(Double.self, forKey: .outTangentX, default: 0)))
        outTangentY = min(1, max(-1, c.decodeOrDefault(Double.self, forKey: .outTangentY, default: 0)))
        inTangentX = min(1, max(-1, c.decodeOrDefault(Double.self, forKey: .inTangentX, default: 0)))
        inTangentY = min(1, max(-1, c.decodeOrDefault(Double.self, forKey: .inTangentY, default: 0)))
    }
}

/// A sorted list of keyframe points for one property.
public struct KeyframeTrack: Codable, Equatable {
    public var property: KeyframeProperty
    /// Sorted by time; enforced on decode and by every mutator.
    public var points: [KeyframePoint]

    public init(property: KeyframeProperty, points: [KeyframePoint] = []) {
        self.property = property
        self.points = points.sorted { $0.time < $1.time }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        property = c.decodeOrDefault(KeyframeProperty.self, forKey: .property, default: .opacity)
        points = c.decodeOrDefault([KeyframePoint].self, forKey: .points, default: []).sorted { $0.time < $1.time }
    }

    /// Value at clip-local time `t`. Before the first point the first value
    /// holds; after the last point the last value holds; with no points the
    /// property default is returned. Between points the value follows the
    /// cubic-bezier segment (sampled inversion, 64 steps — deterministic).
    public func value(at t: Double) -> Double {
        guard !points.isEmpty else { return property.defaultValue }
        if t <= points[0].time { return points[0].value }
        if t >= points[points.count - 1].time { return points[points.count - 1].value }
        for i in 0..<(points.count - 1) {
            let p0 = points[i], p1 = points[i + 1]
            guard t >= p0.time, t <= p1.time else { continue }
            let dt = p1.time - p0.time
            guard dt > 0 else { return p1.value }
            let u = Self.bezierU(forTimeFraction: (t - p0.time) / dt, p0: p0, p1: p1)
            return Self.cubicBezier(u: u, p0: p0.value, p1: p1.value, p0Out: p0.outTangentY, p1In: p1.inTangentY)
        }
        return points[points.count - 1].value
    }

    /// Inverts the bezier time curve: finds u in [0,1] whose x(u) equals
    /// `fraction`. Linear tangents make x(u) == u exactly.
    private static func bezierU(forTimeFraction fraction: Double, p0: KeyframePoint, p1: KeyframePoint) -> Double {
        // Cubic x(u) with control points c0x = p0.outTangentX, c1x = 1 - p1.inTangentX.
        let c0x = p0.outTangentX
        let c1x = 1.0 - p1.inTangentX
        // 64-step sampled inversion; x(u) is monotone for tangents in [0,1],
        // and clamping keeps degenerate tangents from breaking the search.
        var prevU = 0.0
        var prevX = 0.0
        for step in 1...64 {
            let u = Double(step) / 64.0
            let x = cubicX(u: u, c0: c0x, c1: c1x)
            if x >= fraction {
                let span = x - prevX
                guard span > 0 else { return u }
                return prevU + (fraction - prevX) / span * (u - prevU)
            }
            prevU = u
            prevX = x
        }
        return 1.0
    }

    private static func cubicX(u: Double, c0: Double, c1: Double) -> Double {
        // P0=0, P3=1.
        let v = 1 - u
        return 3 * v * v * u * c0 + 3 * v * u * u * c1 + u * u * u
    }

    private static func cubicBezier(u: Double, p0: Double, p1: Double, p0Out: Double, p1In: Double) -> Double {
        let v = 1 - u
        let c0 = p0 + p0Out * (p1 - p0)
        let c1 = p1 - p1In * (p1 - p0)
        return v * v * v * p0 + 3 * v * v * u * c0 + 3 * v * u * u * c1 + u * u * u * p1
    }

    // MARK: Mutation (keeps points sorted)

    public mutating func add(_ point: KeyframePoint) {
        points.append(point)
        points.sort { $0.time < $1.time }
    }

    public mutating func remove(at time: Double) {
        points.removeAll { abs($0.time - time) < 1e-9 }
    }

    public mutating func move(from oldTime: Double, to newTime: Double, newValue: Double? = nil) {
        guard let index = points.firstIndex(where: { abs($0.time - oldTime) < 1e-9 }) else { return }
        var point = points[index]
        point.time = newTime
        if let newValue { point.value = newValue }
        points[index] = point
        points.sort { $0.time < $1.time }
    }
}

// MARK: - Keyframe graph view model (headless-testable)

/// Graph coordinates for one track: x is time 0...1 across the clip, y is
/// the value normalized into the track's display range.
public struct KeyframeGraphViewModel: Equatable {
    public var property: KeyframeProperty
    public var clipDurationSeconds: Double
    public var displayMin: Double
    public var displayMax: Double
    public var points: [KeyframePoint]
    public var selectedIndex: Int?

    public init(track: KeyframeTrack, clipDurationSeconds: Double) {
        self.property = track.property
        self.clipDurationSeconds = max(0.001, clipDurationSeconds)
        switch track.property {
        case .positionX, .positionY: (displayMin, displayMax) = (0, 1)
        case .scale: (displayMin, displayMax) = (0, 2)
        case .rotation: (displayMin, displayMax) = (-180, 180)
        case .opacity, .effect: (displayMin, displayMax) = (0, 1)
        }
        self.points = track.points
        self.selectedIndex = nil
    }

    /// Normalized graph points (x: time fraction, y: value fraction, y=1 at top).
    public var graphPoints: [(x: Double, y: Double)] {
        points.map { point in
            let x = point.time / clipDurationSeconds
            let y = (point.value - displayMin) / (displayMax - displayMin)
            return (x: min(1, max(0, x)), y: min(1, max(0, y)))
        }
    }

    public mutating func addPoint(time: Double, value: Double) {
        let point = KeyframePoint(time: time, value: value)
        points.append(point)
        points.sort { $0.time < $1.time }
        selectedIndex = points.firstIndex { abs($0.time - time) < 1e-9 }
    }

    public mutating func moveSelected(to time: Double, value: Double) {
        guard let index = selectedIndex, points.indices.contains(index) else { return }
        points[index].time = time
        points[index].value = value
        points.sort { $0.time < $1.time }
        selectedIndex = points.firstIndex { abs($0.time - time) < 1e-9 }
    }

    public mutating func deleteSelected() {
        guard let index = selectedIndex, points.indices.contains(index) else { return }
        points.remove(at: index)
        selectedIndex = nil
    }
}

// MARK: - Speed

/// One point of a speed curve: playback rate at a clip-local time.
/// Rate is piecewise-linear between points; the curve is normalized so the
/// integral over the clip equals the source duration (see SpeedSettings).
public struct SpeedPoint: Codable, Equatable {
    /// Seconds, relative to the clip start.
    public var time: Double
    /// Playback rate (0.1...8.0).
    public var rate: Double

    public init(time: Double, rate: Double) {
        self.time = time
        self.rate = min(8, max(0.1, rate))
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        time = c.decodeOrDefault(Double.self, forKey: .time, default: 0)
        rate = min(8, max(0.1, c.decodeOrDefault(Double.self, forKey: .rate, default: 1)))
    }
}

/// Constant speed, speed curve (ease in/out), reverse and freeze frame.
/// Timeline time always runs forward; the mapping below converts it to a
/// source time inside [inSeconds, outSeconds].
public struct SpeedSettings: Codable, Equatable {
    /// Constant rate when `curve` is nil (0.1...8.0).
    public var rate: Double = 1.0
    /// Speed curve over clip-local time; nil means constant `rate`.
    public var curve: [SpeedPoint]? = nil
    /// Play the source backwards.
    public var reversed: Bool = false
    /// If set, the whole clip shows this source time (freeze frame).
    public var freezeAtSourceSeconds: Double? = nil

    public init(rate: Double = 1.0, curve: [SpeedPoint]? = nil, reversed: Bool = false, freezeAtSourceSeconds: Double? = nil) {
        self.rate = min(8, max(0.1, rate))
        self.curve = curve?.sorted { $0.time < $1.time }
        self.reversed = reversed
        self.freezeAtSourceSeconds = freezeAtSourceSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rate = min(8, max(0.1, c.decodeOrDefault(Double.self, forKey: .rate, default: 1)))
        curve = try c.decodeIfPresent([SpeedPoint].self, forKey: .curve)?.sorted { $0.time < $1.time }
        reversed = c.decodeOrDefault(Bool.self, forKey: .reversed, default: false)
        freezeAtSourceSeconds = try c.decodeIfPresent(Double.self, forKey: .freezeAtSourceSeconds)
    }

    /// Rate at clip-local time (constant, or linearly interpolated on the curve).
    public func rate(at localTime: Double) -> Double {
        guard let curve, !curve.isEmpty else { return rate }
        if localTime <= curve[0].time { return curve[0].rate }
        if localTime >= curve[curve.count - 1].time { return curve[curve.count - 1].rate }
        for i in 0..<(curve.count - 1) {
            let a = curve[i], b = curve[i + 1]
            guard localTime >= a.time, localTime <= b.time, b.time > a.time else { continue }
            let f = (localTime - a.time) / (b.time - a.time)
            return a.rate + (b.rate - a.rate) * f
        }
        return curve[curve.count - 1].rate
    }

    /// Raw integral of the rate over [0, localTime] (trapezoid, 200 steps).
    /// For a constant rate this is exactly rate * localTime.
    public func integratedRate(upTo localTime: Double) -> Double {
        guard localTime > 0 else { return 0 }
        if curve == nil { return rate * localTime }
        let steps = 200
        let dt = localTime / Double(steps)
        var sum = 0.0
        for i in 0..<steps {
            let t0 = Double(i) * dt
            let t1 = Double(i + 1) * dt
            sum += (rate(at: t0) + rate(at: t1)) * 0.5 * dt
        }
        return sum
    }

    /// Source time for a clip-local timeline time, given the clip's source
    /// window [inSeconds, outSeconds] and timeline duration. The curve is
    /// normalized so the full clip consumes exactly the source window.
    public func sourceTime(localTime: Double, inSeconds: Double, outSeconds: Double, timelineDuration: Double) -> Double {
        if let freeze = freezeAtSourceSeconds {
            return min(outSeconds, max(inSeconds, freeze))
        }
        let sourceSpan = max(0, outSeconds - inSeconds)
        guard timelineDuration > 0, sourceSpan > 0 else { return inSeconds }
        let total = integratedRate(upTo: timelineDuration)
        guard total > 0 else { return inSeconds }
        let scale = sourceSpan / total
        let forward = integratedRate(upTo: min(timelineDuration, max(0, localTime))) * scale
        if reversed {
            return outSeconds - forward
        }
        return inSeconds + forward
    }

    /// Timeline duration needed to play `sourceDuration` seconds of source.
    public func timelineDuration(forSourceDuration sourceDuration: Double) -> Double {
        if freezeAtSourceSeconds != nil { return sourceDuration }
        if curve == nil { return sourceDuration / rate }
        // Solve integratedRate(t) * scale == sourceDuration by bisection;
        // scale is unknown without a duration, so integrate the raw curve
        // and use the average rate over a long horizon estimate instead:
        // for a curve defined over the clip itself the caller passes the
        // clip duration, so this helper integrates over [0, t] directly.
        var lo = 0.0
        var hi = max(1.0, sourceDuration / 0.1)
        for _ in 0..<60 {
            let mid = (lo + hi) * 0.5
            if integratedRate(upTo: mid) < sourceDuration { lo = mid } else { hi = mid }
        }
        return (lo + hi) * 0.5
    }

    /// Ease-in/out curve: rate ramps `from` -> `to` with a smoothstep
    /// profile over `duration` seconds (5 control points).
    public static func easeCurve(duration: Double, from: Double, to: Double) -> [SpeedPoint] {
        let steps = 4
        return (0...steps).map { i in
            let f = Double(i) / Double(steps)
            let smooth = f * f * (3 - 2 * f)
            return SpeedPoint(time: duration * f, rate: from + (to - from) * smooth)
        }
    }

    /// Ease-in only (slow -> fast) and ease-out only (fast -> slow).
    public static func easeInCurve(duration: Double, from: Double, to: Double) -> [SpeedPoint] {
        let steps = 4
        return (0...steps).map { i in
            let f = Double(i) / Double(steps)
            return SpeedPoint(time: duration * f, rate: from + (to - from) * f * f)
        }
    }

    public static func easeOutCurve(duration: Double, from: Double, to: Double) -> [SpeedPoint] {
        let steps = 4
        return (0...steps).map { i in
            let f = Double(i) / Double(steps)
            return SpeedPoint(time: duration * f, rate: from + (to - from) * (1 - (1 - f) * (1 - f)))
        }
    }
}
