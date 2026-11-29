import Foundation

// MARK: - Compound clips & multicam (S2)
//
// Compound: a child TimelineDocument rendered to an intermediate and then
// played as a normal clip. Nesting is capped at 2 levels (parent -> child
// -> grandchild); a third level is refused. Multicam: 2-16 pre-synced
// angles with an angle-switch track; audio comes from one angle.

/// Reference to a nested timeline held inline on a clip.
public struct CompoundRef: Codable, Equatable {
    public static let maxDepth = 2
    /// The child timeline (its own clips, transitions, markers).
    public var child: TimelineDocument
    /// Depth of this compound: 1 + the deepest compound inside the child.
    public var depth: Int

    public init(child: TimelineDocument, depth: Int) {
        self.child = child
        self.depth = depth
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        child = c.decodeOrDefault(TimelineDocument.self, forKey: .child, default: TimelineDocument())
        depth = c.decodeOrDefault(Int.self, forKey: .depth, default: 1)
    }
}

public struct MulticamCut: Codable, Equatable {
    /// Seconds, relative to the clip start.
    public var time: Double
    /// Angle index into `MulticamRef.angles`.
    public var angleIndex: Int

    public init(time: Double, angleIndex: Int) {
        self.time = time
        self.angleIndex = angleIndex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        time = c.decodeOrDefault(Double.self, forKey: .time, default: 0)
        angleIndex = c.decodeOrDefault(Int.self, forKey: .angleIndex, default: 0)
    }
}

/// Multicam clip: pre-synced angles, one active at a time.
public struct MulticamRef: Codable, Equatable {
    /// Media ids of the angles, in sync (all start at the clip's in-point).
    public var angles: [UUID]
    /// Angle switches, sorted by time. The angle before the first cut is
    /// `initialAngle`.
    public var cuts: [MulticamCut]
    public var initialAngle: Int
    /// Which angle supplies the audio (default: the active angle).
    public var audioAngle: Int?

    public init(angles: [UUID], cuts: [MulticamCut] = [], initialAngle: Int = 0, audioAngle: Int? = nil) {
        self.angles = angles
        self.cuts = cuts.sorted { $0.time < $1.time }
        self.initialAngle = initialAngle
        self.audioAngle = audioAngle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        angles = c.decodeOrDefault([UUID].self, forKey: .angles, default: [])
        cuts = c.decodeOrDefault([MulticamCut].self, forKey: .cuts, default: []).sorted { $0.time < $1.time }
        initialAngle = c.decodeOrDefault(Int.self, forKey: .initialAngle, default: 0)
        audioAngle = try c.decodeIfPresent(Int.self, forKey: .audioAngle)
    }

    /// Active angle index at clip-local time `t`.
    public func angle(at t: Double) -> Int {
        var active = initialAngle
        for cut in cuts where cut.time <= t {
            active = cut.angleIndex
        }
        return min(max(0, active), max(0, angles.count - 1))
    }

    /// Active media id at clip-local time `t`.
    public func activeMediaId(at t: Double) -> UUID? {
        guard !angles.isEmpty else { return nil }
        return angles[angle(at: t)]
    }

    /// Audio angle media id (explicit audioAngle, else the active angle).
    public func audioMediaId(at t: Double) -> UUID? {
        if let audioAngle, audioAngle >= 0, audioAngle < angles.count {
            return angles[audioAngle]
        }
        return activeMediaId(at: t)
    }

    public func validate(clipDuration: Double) throws {
        guard angles.count >= 2, angles.count <= 16 else {
            throw TimelineError.multicamAngleCount(count: angles.count)
        }
        guard initialAngle >= 0, initialAngle < angles.count else {
            throw TimelineError.multicamAngleCount(count: initialAngle)
        }
        for cut in cuts {
            guard cut.time >= 0, cut.time <= clipDuration else {
                throw TimelineError.multicamCutOutOfRange(time: cut.time)
            }
            guard cut.angleIndex >= 0, cut.angleIndex < angles.count else {
                throw TimelineError.multicamAngleCount(count: cut.angleIndex)
            }
        }
        for i in 1..<cuts.count where cuts[i].time <= cuts[i - 1].time {
            throw TimelineError.multicamCutOutOfRange(time: cuts[i].time)
        }
    }
}

extension TimelineDocument {

    /// Deepest compound depth anywhere in this document (0 = no compounds).
    public var maxCompoundDepth: Int {
        var depth = 0
        for clip in mainStoryline {
            if let compound = clip.compound {
                depth = max(depth, compound.depth)
            }
        }
        for connected in connectedClips {
            if let compound = connected.clip.compound {
                depth = max(depth, compound.depth)
            }
        }
        for story in secondaryStorylines {
            for clip in story.clips {
                if let compound = clip.compound {
                    depth = max(depth, compound.depth)
                }
            }
        }
        return depth
    }

    /// Builds a compound clip from a child timeline. The child's own
    /// compound depth must leave room: new depth = 1 + child depth, and
    /// the result must be <= CompoundRef.maxDepth (2). The compound clip
    /// plays the child's [childIn, childOut] window.
    public func makeCompoundClip(
        name: String, child: TimelineDocument, childIn: Double, childOut: Double,
        track: Int = 0, role: String = "dialogue"
    ) throws -> S2Clip {
        guard childOut > childIn else {
            throw TimelineError.invalidTimeRange(reason: "compound window must be positive")
        }
        let depth = 1 + child.maxCompoundDepth
        guard depth <= CompoundRef.maxDepth else {
            throw TimelineError.compoundTooDeep(maxDepth: CompoundRef.maxDepth)
        }
        var clip = S2Clip()
        clip.name = name
        clip.track = track
        clip.role = role
        clip.durationSeconds = childOut - childIn
        clip.inSeconds = childIn
        clip.outSeconds = childOut
        clip.compound = CompoundRef(child: child, depth: depth)
        return clip
    }

    /// Attaches multicam angles to a main clip (validates 2-16 angles,
    /// cuts in range and sorted).
    public mutating func setMulticam(clipId: UUID, multicam: MulticamRef) throws {
        guard let index = mainStoryline.firstIndex(where: { $0.id == clipId }) else {
            throw TimelineError.clipNotFound(id: clipId)
        }
        try multicam.validate(clipDuration: mainStoryline[index].durationSeconds)
        mainStoryline[index].multicam = multicam
    }
}
