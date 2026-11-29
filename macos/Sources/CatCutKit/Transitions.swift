import Foundation

// MARK: - Transitions (S2)
//
// Eight transition kinds between adjacent main-storyline clips, with an
// adjustable duration. Evaluation produces a blend description; the
// renderer (TimelineRenderer) implements the pixels. A transition's
// duration is clamped to the shorter neighbour clip so a transition can
// never eat a whole clip.

public enum TransitionKind: String, Codable, CaseIterable {
    /// Outgoing fades to black, incoming fades in from black (dip).
    case fade
    /// Straight crossfade between the two clips.
    case dissolve
    /// Incoming clip wipes in from the left.
    case wipeLeft
    /// Incoming clip wipes in from the right.
    case wipeRight
    /// Incoming clip slides in from the right over the outgoing clip.
    case slide
    /// Incoming clip opens from a centre circle growing to full frame.
    case circleOpen
    /// Dip to black (same shape as fade, kept as its own named preset).
    case fadeToBlack
    /// Dip to white.
    case fadeToWhite

    public var displayName: String {
        switch self {
        case .fade: return "Fade"
        case .dissolve: return "Dissolve"
        case .wipeLeft: return "Wipe Left"
        case .wipeRight: return "Wipe Right"
        case .slide: return "Slide"
        case .circleOpen: return "Circle Open"
        case .fadeToBlack: return "Fade to Black"
        case .fadeToWhite: return "Fade to White"
        }
    }

    /// True when the transition dips through a solid colour at its midpoint.
    public var dipsThroughSolid: Bool {
        switch self {
        case .fade, .fadeToBlack, .fadeToWhite: return true
        default: return false
        }
    }

    /// Solid colour (r, g, b) the dip goes through, if any.
    public var dipColor: (r: Double, g: Double, b: Double)? {
        switch self {
        case .fade, .fadeToBlack: return (0, 0, 0)
        case .fadeToWhite: return (1, 1, 1)
        default: return nil
        }
    }
}

/// A transition sitting on the join between two adjacent main-storyline
/// clips. The window is the last `durationSeconds` of the outgoing clip
/// (the join is the boundary; the incoming clip starts at the boundary).
public struct TimelineTransition: Codable, Equatable {
    public var kind: TransitionKind
    public var durationSeconds: Double
    public var fromClipId: UUID
    public var toClipId: UUID

    public init(kind: TransitionKind, durationSeconds: Double, fromClipId: UUID, toClipId: UUID) {
        self.kind = kind
        self.durationSeconds = max(0, durationSeconds)
        self.fromClipId = fromClipId
        self.toClipId = toClipId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = c.decodeOrDefault(TransitionKind.self, forKey: .kind, default: .dissolve)
        durationSeconds = max(0, c.decodeOrDefault(Double.self, forKey: .durationSeconds, default: 0.5))
        fromClipId = c.decodeOrDefault(UUID.self, forKey: .fromClipId, default: UUID())
        toClipId = c.decodeOrDefault(UUID.self, forKey: .toClipId, default: UUID())
    }

    /// Duration clamped to the shorter neighbour clip (a transition may
    /// use at most half of the shorter clip, and never less than one frame).
    public func clampedDuration(shorterClipDuration: Double, frameRate: Double) -> Double {
        let frame = frameRate > 0 ? 1.0 / frameRate : 1.0 / 30.0
        let maxDuration = max(frame, shorterClipDuration * 0.5)
        return min(durationSeconds, maxDuration)
    }
}

/// Blend state of a transition at a given progress 0...1.
public struct TransitionBlend: Equatable {
    public var kind: TransitionKind
    /// 0 = fully outgoing clip, 1 = fully incoming clip.
    public var progress: Double
    /// Outgoing clip opacity multiplier.
    public var fromOpacity: Double
    /// Incoming clip opacity multiplier.
    public var toOpacity: Double
    /// Solid-dip overlay opacity (0 = no overlay) for fade-style kinds.
    public var dipOpacity: Double
    /// Dip colour (r, g, b) when dipsThroughSolid.
    public var dipColor: (r: Double, g: Double, b: Double)?

    public static func == (lhs: TransitionBlend, rhs: TransitionBlend) -> Bool {
        lhs.kind == rhs.kind
            && abs(lhs.progress - rhs.progress) < 1e-9
            && abs(lhs.fromOpacity - rhs.fromOpacity) < 1e-9
            && abs(lhs.toOpacity - rhs.toOpacity) < 1e-9
            && abs(lhs.dipOpacity - rhs.dipOpacity) < 1e-9
    }
}

public enum TransitionEvaluator {
    /// Blend at progress 0...1 for a transition kind.
    public static func blend(kind: TransitionKind, progress p: Double) -> TransitionBlend {
        let progress = min(1, max(0, p))
        switch kind {
        case .dissolve, .wipeLeft, .wipeRight, .slide, .circleOpen:
            // Both clips fully opaque; the renderer reveals the incoming
            // clip by progress (wipe/slide/circle) or crossfades it.
            let crossfade = kind == .dissolve
            return TransitionBlend(
                kind: kind,
                progress: progress,
                fromOpacity: crossfade ? 1 - progress : 1,
                toOpacity: crossfade ? progress : 1,
                dipOpacity: 0,
                dipColor: nil)
        case .fade, .fadeToBlack, .fadeToWhite:
            // Dip: outgoing fades out in the first half, incoming fades
            // in during the second half, solid colour at the midpoint.
            let dip = 1 - abs(2 * progress - 1)
            return TransitionBlend(
                kind: kind,
                progress: progress,
                fromOpacity: progress < 0.5 ? 1 - progress * 2 : 0,
                toOpacity: progress > 0.5 ? (progress - 0.5) * 2 : 0,
                dipOpacity: dip,
                dipColor: kind.dipColor)
        }
    }
}
