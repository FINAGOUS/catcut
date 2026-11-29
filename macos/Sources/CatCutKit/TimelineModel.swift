import Foundation

// MARK: - Timeline model (S2, magnetic-lite)
//
// Main storyline (ripple: insert/delete close gaps, never leaves holes) +
// connected clips anchored to a main-storyline frame + secondary
// storylines as moveable units. A disconnect escape exists from day one:
// breaking a connection keeps the clip at its absolute position.
// Roles (dialogue/music/effects/narration + custom) get per-role lanes.
// All edits are pure value-type operations on TimelineDocument and throw
// TimelineError instead of silently doing the wrong thing.

public enum TimelineError: Error, LocalizedError {
    case trackLocked(trackName: String)
    case trackNotFound
    case clipNotFound(id: UUID)
    case invalidTimeRange(reason: String)
    case invalidSpeed(reason: String)
    case invalidRole(name: String)
    case roleInUse(name: String)
    case builtinRole(name: String)
    case compoundTooDeep(maxDepth: Int)
    case multicamAngleCount(count: Int)
    case multicamCutOutOfRange(time: Double)
    case auditionIndexOutOfRange(index: Int)
    case noOverlap(reason: String)
    case sourceTooShort(sourceDuration: Double, needed: Double)
    case validationFailed([String])

    public var errorDescription: String? {
        switch self {
        case .trackLocked(let name): return "Track “\(name)” is locked."
        case .trackNotFound: return "Track not found."
        case .clipNotFound(let id): return "Clip not found: \(id)."
        case .invalidTimeRange(let reason): return "Invalid time range: \(reason)."
        case .invalidSpeed(let reason): return "Invalid speed: \(reason)."
        case .invalidRole(let name): return "Unknown role “\(name)”."
        case .roleInUse(let name): return "Role “\(name)” is still used by clips."
        case .builtinRole(let name): return "Built-in role “\(name)” cannot be removed."
        case .compoundTooDeep(let max): return "Compound clips nest at most \(max) levels deep."
        case .multicamAngleCount(let count): return "Multicam needs 2–16 angles, got \(count)."
        case .multicamCutOutOfRange(let time): return "Multicam cut at \(time)s is outside the clip."
        case .auditionIndexOutOfRange(let index): return "Audition index \(index) is out of range."
        case .noOverlap(let reason): return "No overlap: \(reason)."
        case .sourceTooShort(let have, let need): return "Source is \(have)s but the edit needs \(need)s."
        case .validationFailed(let problems): return "Timeline validation failed: \(problems.joined(separator: "; "))"
        }
    }
}

// MARK: - Roles

public enum ClipRole {
    /// Built-in roles. Custom roles are plain strings in `TimelineDocument.roles`.
    public static let builtIn = ["dialogue", "music", "effects", "narration"]
}

// MARK: - Tracks

public enum TrackKind: String, Codable {
    case video, audio, title, sticker
}

public struct TimelineTrack: Codable, Equatable {
    public var id: UUID = UUID()
    public var name: String = ""
    public var kind: TrackKind = .video
    /// Role this lane carries (audio/title tracks); nil for the main video track.
    public var role: String? = nil
    public var locked: Bool = false
    public var muted: Bool = false
    public var hidden: Bool = false

    public init(id: UUID = UUID(), name: String = "", kind: TrackKind = .video, role: String? = nil, locked: Bool = false, muted: Bool = false, hidden: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.role = role
        self.locked = locked
        self.muted = muted
        self.hidden = hidden
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decodeOrDefault(UUID.self, forKey: .id, default: UUID())
        name = c.decodeOrDefault(String.self, forKey: .name, default: "")
        kind = c.decodeOrDefault(TrackKind.self, forKey: .kind, default: .video)
        role = try c.decodeIfPresent(String.self, forKey: .role)
        locked = c.decodeOrDefault(Bool.self, forKey: .locked, default: false)
        muted = c.decodeOrDefault(Bool.self, forKey: .muted, default: false)
        hidden = c.decodeOrDefault(Bool.self, forKey: .hidden, default: false)
    }
}

// MARK: - Adjustment layer parameters

/// Filter parameters carried by an adjustment layer (or pasted as attributes).
/// Brightness -1...1 (0 = neutral); contrast/saturation are multipliers.
public struct AdjustmentParams: Codable, Equatable {
    public var brightness: Double = 0
    public var contrast: Double = 1
    public var saturation: Double = 1

    public init(brightness: Double = 0, contrast: Double = 1, saturation: Double = 1) {
        self.brightness = min(1, max(-1, brightness))
        self.contrast = max(0, contrast)
        self.saturation = max(0, saturation)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        brightness = min(1, max(-1, c.decodeOrDefault(Double.self, forKey: .brightness, default: 0)))
        contrast = max(0, c.decodeOrDefault(Double.self, forKey: .contrast, default: 1))
        saturation = max(0, c.decodeOrDefault(Double.self, forKey: .saturation, default: 1))
    }
}

// MARK: - Clip

/// One clip on any storyline. Source window [inSeconds, outSeconds];
/// timeline footprint is [startSeconds, startSeconds + durationSeconds].
/// With constant speed 1, durationSeconds == outSeconds - inSeconds.
public struct S2Clip: Codable, Equatable {
    public var id: UUID = UUID()
    public var mediaId: UUID? = nil
    public var name: String = ""
    /// Index into `TimelineDocument.tracks`.
    public var track: Int = 0
    public var role: String = "dialogue"
    public var startSeconds: Double = 0
    public var durationSeconds: Double = 0
    public var inSeconds: Double = 0
    public var outSeconds: Double = 0
    public var enabled: Bool = true
    /// True for adjustment-layer clips: no media, carries `adjustment`.
    public var isAdjustmentLayer: Bool = false
    public var adjustment: AdjustmentParams? = nil
    /// J/L cut: audio window independent of the video window. Nil means
    /// the audio window equals [inSeconds, outSeconds].
    public var audioInSeconds: Double? = nil
    public var audioOutSeconds: Double? = nil
    /// Linked audio clip (same clip's audio, or a separate audio clip).
    public var linkedAudioClipId: UUID? = nil
    /// When true, move/delete carries the linked audio clip too.
    public var linkLocked: Bool = true
    public var speed: SpeedSettings = SpeedSettings()
    public var keyframes: [KeyframeTrack] = []
    /// Audition alternates: other media ids for this slot. -1 = main media.
    public var alternates: [UUID] = []
    public var activeAlternate: Int = -1
    public var compound: CompoundRef? = nil
    public var multicam: MulticamRef? = nil
    /// S3 colour/picture settings for this clip (grade, mask, keying,
    /// beauty, denoise, canvas). Nil = no S3 work on this clip.
    public var color: ColorLayerSettings? = nil
    /// S3 authored camera motion (auto-zoom clips, screen 3D, stabilizer).
    public var camera: CameraMotionSettings? = nil
    /// S4 audio settings for this clip (type preset, EQ, compressor,
    /// denoise, voice change, volume keyframes, fades). Nil = inherit
    /// the role mix.
    public var audio: ClipAudioSettings? = nil

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decodeOrDefault(UUID.self, forKey: .id, default: UUID())
        mediaId = try c.decodeIfPresent(UUID.self, forKey: .mediaId)
        name = c.decodeOrDefault(String.self, forKey: .name, default: "")
        track = c.decodeOrDefault(Int.self, forKey: .track, default: 0)
        role = c.decodeOrDefault(String.self, forKey: .role, default: "dialogue")
        startSeconds = c.decodeOrDefault(Double.self, forKey: .startSeconds, default: 0)
        durationSeconds = c.decodeOrDefault(Double.self, forKey: .durationSeconds, default: 0)
        inSeconds = c.decodeOrDefault(Double.self, forKey: .inSeconds, default: 0)
        outSeconds = c.decodeOrDefault(Double.self, forKey: .outSeconds, default: 0)
        enabled = c.decodeOrDefault(Bool.self, forKey: .enabled, default: true)
        isAdjustmentLayer = c.decodeOrDefault(Bool.self, forKey: .isAdjustmentLayer, default: false)
        adjustment = try c.decodeIfPresent(AdjustmentParams.self, forKey: .adjustment)
        audioInSeconds = try c.decodeIfPresent(Double.self, forKey: .audioInSeconds)
        audioOutSeconds = try c.decodeIfPresent(Double.self, forKey: .audioOutSeconds)
        linkedAudioClipId = try c.decodeIfPresent(UUID.self, forKey: .linkedAudioClipId)
        linkLocked = c.decodeOrDefault(Bool.self, forKey: .linkLocked, default: true)
        speed = c.decodeOrDefault(SpeedSettings.self, forKey: .speed, default: SpeedSettings())
        keyframes = c.decodeOrDefault([KeyframeTrack].self, forKey: .keyframes, default: [])
        alternates = c.decodeOrDefault([UUID].self, forKey: .alternates, default: [])
        activeAlternate = c.decodeOrDefault(Int.self, forKey: .activeAlternate, default: -1)
        compound = try c.decodeIfPresent(CompoundRef.self, forKey: .compound)
        multicam = try c.decodeIfPresent(MulticamRef.self, forKey: .multicam)
        color = try c.decodeIfPresent(ColorLayerSettings.self, forKey: .color)
        camera = try c.decodeIfPresent(CameraMotionSettings.self, forKey: .camera)
        audio = try c.decodeIfPresent(ClipAudioSettings.self, forKey: .audio)
    }

    public var endSeconds: Double { startSeconds + durationSeconds }

    /// Media actually shown: the active audition alternate, or the main media.
    public var activeMediaId: UUID? {
        if activeAlternate >= 0, activeAlternate < alternates.count {
            return alternates[activeAlternate]
        }
        return mediaId
    }

    /// Effective audio window (defaults to the video window).
    public var effectiveAudioIn: Double { audioInSeconds ?? inSeconds }
    public var effectiveAudioOut: Double { audioOutSeconds ?? outSeconds }

    /// Source time for a timeline time inside this clip.
    public func sourceTime(at timelineTime: Double) -> Double {
        speed.sourceTime(
            localTime: timelineTime - startSeconds,
            inSeconds: inSeconds, outSeconds: outSeconds,
            timelineDuration: durationSeconds)
    }

    public func keyframeValue(_ property: KeyframeProperty, at timelineTime: Double) -> Double {
        keyframes.first { $0.property == property }?.value(at: timelineTime - startSeconds)
            ?? property.defaultValue
    }
}

// MARK: - Connected clips & secondary storylines

/// A clip anchored to a main-storyline frame: its absolute start is the
/// anchor clip's start + `anchorTimeSeconds` (frame inside the anchor clip)
/// + `offsetSeconds`.
public struct ConnectedClip: Codable, Equatable {
    public var clip: S2Clip
    public var anchorClipId: UUID
    public var anchorTimeSeconds: Double
    public var offsetSeconds: Double

    public init(clip: S2Clip, anchorClipId: UUID, anchorTimeSeconds: Double, offsetSeconds: Double = 0) {
        self.clip = clip
        self.anchorClipId = anchorClipId
        self.anchorTimeSeconds = anchorTimeSeconds
        self.offsetSeconds = offsetSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clip = c.decodeOrDefault(S2Clip.self, forKey: .clip, default: S2Clip())
        anchorClipId = c.decodeOrDefault(UUID.self, forKey: .anchorClipId, default: UUID())
        anchorTimeSeconds = c.decodeOrDefault(Double.self, forKey: .anchorTimeSeconds, default: 0)
        offsetSeconds = c.decodeOrDefault(Double.self, forKey: .offsetSeconds, default: 0)
    }

    /// Absolute timeline start, resolved against the document's main storyline.
    public func absoluteStart(in document: TimelineDocument) -> Double {
        guard let anchor = document.mainStoryline.first(where: { $0.id == anchorClipId }) else {
            return clip.startSeconds
        }
        return anchor.startSeconds + anchorTimeSeconds + offsetSeconds
    }
}

/// A named unit of clips with absolute times; moves as one unit.
public struct SecondaryStoryline: Codable, Equatable {
    public var id: UUID = UUID()
    public var name: String = ""
    public var clips: [S2Clip] = []

    public init(id: UUID = UUID(), name: String = "", clips: [S2Clip] = []) {
        self.id = id
        self.name = name
        self.clips = clips
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decodeOrDefault(UUID.self, forKey: .id, default: UUID())
        name = c.decodeOrDefault(String.self, forKey: .name, default: "")
        clips = c.decodeOrDefault([S2Clip].self, forKey: .clips, default: [])
    }
}

// MARK: - Document

public struct TimelineDocument: Codable, Equatable {
    public var canvasWidth: Int = 1920
    public var canvasHeight: Int = 1080
    public var frameRate: Double = 30
    public var tracks: [TimelineTrack] = TimelineDocument.defaultTracks()
    public var mainStoryline: [S2Clip] = []
    public var connectedClips: [ConnectedClip] = []
    public var secondaryStorylines: [SecondaryStoryline] = []
    public var transitions: [TimelineTransition] = []
    public var roles: [String] = ClipRole.builtIn
    public var markers: [TimelineMarker] = []
    /// S3: the cursor's own track, stored separately from the video.
    public var cursorTrack: CursorTrack? = nil
    /// S4: document-level audio mix (per-role settings, master bus,
    /// ducking). Nil = defaults.
    public var audioMix: AudioMixSettings? = nil
    /// S4: subtitle track (cues + dual language + sidecar/burn mode).
    public var subtitles: SubtitleTrack? = nil
    /// S7: AI effects registered on the document (reframe / sticker
    /// follow / clone / Morph Cut). Nil = none registered.
    public var aiEffects: AIEffects? = nil

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        canvasWidth = c.decodeOrDefault(Int.self, forKey: .canvasWidth, default: 1920)
        canvasHeight = c.decodeOrDefault(Int.self, forKey: .canvasHeight, default: 1080)
        frameRate = c.decodeOrDefault(Double.self, forKey: .frameRate, default: 30)
        tracks = c.decodeOrDefault([TimelineTrack].self, forKey: .tracks, default: TimelineDocument.defaultTracks())
        mainStoryline = c.decodeOrDefault([S2Clip].self, forKey: .mainStoryline, default: [])
        connectedClips = c.decodeOrDefault([ConnectedClip].self, forKey: .connectedClips, default: [])
        secondaryStorylines = c.decodeOrDefault([SecondaryStoryline].self, forKey: .secondaryStorylines, default: [])
        transitions = c.decodeOrDefault([TimelineTransition].self, forKey: .transitions, default: [])
        roles = c.decodeOrDefault([String].self, forKey: .roles, default: ClipRole.builtIn)
        markers = c.decodeOrDefault([TimelineMarker].self, forKey: .markers, default: [])
        cursorTrack = try c.decodeIfPresent(CursorTrack.self, forKey: .cursorTrack)
        audioMix = try c.decodeIfPresent(AudioMixSettings.self, forKey: .audioMix)
        subtitles = try c.decodeIfPresent(SubtitleTrack.self, forKey: .subtitles)
        aiEffects = try c.decodeIfPresent(AIEffects.self, forKey: .aiEffects)
    }

    public static func defaultTracks() -> [TimelineTrack] {
        [
            TimelineTrack(name: "V1", kind: .video, role: nil),
            TimelineTrack(name: "A1 · Dialogue", kind: .audio, role: "dialogue"),
            TimelineTrack(name: "A2 · Music", kind: .audio, role: "music"),
            TimelineTrack(name: "A3 · Effects", kind: .audio, role: "effects"),
            TimelineTrack(name: "T1 · Titles", kind: .title, role: nil),
        ]
    }

    /// End of the latest clip/marker on any storyline.
    public var durationSeconds: Double {
        var end = 0.0
        for clip in mainStoryline { end = max(end, clip.endSeconds) }
        for connected in connectedClips {
            end = max(end, connected.absoluteStart(in: self) + connected.clip.durationSeconds)
        }
        for story in secondaryStorylines {
            for clip in story.clips { end = max(end, clip.endSeconds) }
        }
        for marker in markers { end = max(end, marker.timeSeconds) }
        return end
    }

    // MARK: Track helpers

    public func track(at index: Int) -> TimelineTrack? {
        guard tracks.indices.contains(index) else { return nil }
        return tracks[index]
    }

    public func requireUnlocked(track index: Int) throws {
        guard let track = track(at: index) else { throw TimelineError.trackNotFound }
        if track.locked { throw TimelineError.trackLocked(trackName: track.name) }
    }

    public mutating func setTrackLocked(_ index: Int, _ locked: Bool) throws {
        guard tracks.indices.contains(index) else { throw TimelineError.trackNotFound }
        tracks[index].locked = locked
    }

    public mutating func setTrackMuted(_ index: Int, _ muted: Bool) throws {
        guard tracks.indices.contains(index) else { throw TimelineError.trackNotFound }
        tracks[index].muted = muted
    }

    public mutating func setTrackHidden(_ index: Int, _ hidden: Bool) throws {
        guard tracks.indices.contains(index) else { throw TimelineError.trackNotFound }
        tracks[index].hidden = hidden
    }

    // MARK: Colour (S9 merge)

    /// Sets the colour/picture settings of one clip wherever it lives
    /// (main storyline, connected, secondary). Returns false when the
    /// clip id is unknown. Merge glue for the colour panel's
    /// "Apply colour to selected clip" trigger — the render pre-pass
    /// already reads `clip.color`.
    @discardableResult
    public mutating func setColor(_ settings: ColorLayerSettings?, forClipId id: UUID) -> Bool {
        if let index = mainStoryline.firstIndex(where: { $0.id == id }) {
            mainStoryline[index].color = settings
            return true
        }
        if let index = connectedClips.firstIndex(where: { $0.clip.id == id }) {
            connectedClips[index].clip.color = settings
            return true
        }
        for storyline in secondaryStorylines.indices {
            if let index = secondaryStorylines[storyline].clips.firstIndex(where: { $0.id == id }) {
                secondaryStorylines[storyline].clips[index].color = settings
                return true
            }
        }
        return false
    }

    /// Tracks carrying a role (per-role lanes).
    public func tracks(forRole role: String) -> [TimelineTrack] {
        tracks.filter { $0.role == role }
    }

    // MARK: Roles

    public mutating func addRole(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !roles.contains(trimmed) else {
            throw TimelineError.invalidRole(name: name)
        }
        roles.append(trimmed)
    }

    public mutating func removeRole(_ name: String) throws {
        guard !ClipRole.builtIn.contains(name) else { throw TimelineError.builtinRole(name: name) }
        let inUse = mainStoryline.contains { $0.role == name }
            || connectedClips.contains { $0.clip.role == name }
            || secondaryStorylines.contains { $0.clips.contains { $0.role == name } }
        if inUse { throw TimelineError.roleInUse(name: name) }
        roles.removeAll { $0 == name }
    }

    // MARK: Main storyline — ripple ops

    /// Appends to the end of the main storyline (ripple: starts where the last clip ends).
    public mutating func appendMain(_ clip: S2Clip) throws {
        var clip = clip
        try requireUnlocked(track: clip.track)
        guard roles.contains(clip.role) else { throw TimelineError.invalidRole(name: clip.role) }
        guard clip.durationSeconds > 0, clip.outSeconds > clip.inSeconds else {
            throw TimelineError.invalidTimeRange(reason: "clip duration must be positive")
        }
        clip.startSeconds = mainStoryline.last?.endSeconds ?? 0
        mainStoryline.append(clip)
    }

    /// Ripple insert at `index`: the new clip starts where the previous clip
    /// ends (or 0), and every later clip shifts right by its duration.
    public mutating func insertMain(_ clip: S2Clip, at index: Int) throws {
        var clip = clip
        try requireUnlocked(track: clip.track)
        guard roles.contains(clip.role) else { throw TimelineError.invalidRole(name: clip.role) }
        guard clip.durationSeconds > 0, clip.outSeconds > clip.inSeconds else {
            throw TimelineError.invalidTimeRange(reason: "clip duration must be positive")
        }
        let clamped = min(max(0, index), mainStoryline.count)
        clip.startSeconds = clamped == 0 ? 0 : mainStoryline[clamped - 1].endSeconds
        mainStoryline.insert(clip, at: clamped)
        for i in (clamped + 1)..<mainStoryline.count {
            mainStoryline[i].startSeconds += clip.durationSeconds
        }
    }

    /// Ripple delete: removes the clip and closes the gap. Connected clips
    /// anchored to it keep their absolute position (disconnect escape) by
    /// moving to the "Disconnected" secondary storyline. The linked audio
    /// clip is deleted too when linkLocked (unless `breakLinkTemporarily`).
    public mutating func deleteMain(id: UUID, ripple: Bool = true, breakLinkTemporarily: Bool = false) throws {
        guard let index = mainStoryline.firstIndex(where: { $0.id == id }) else {
            throw TimelineError.clipNotFound(id: id)
        }
        let clip = mainStoryline[index]
        try requireUnlocked(track: clip.track)
        // Capture anchored clips' absolute positions BEFORE the anchor is
        // removed: once it is gone the anchor lookup falls back to the
        // connected clip's own start (0) and the held position is lost.
        // (Computed into a plain dictionary so the removeAll closure below
        // never touches self — Swift's exclusivity rule.)
        var orphanedStarts: [UUID: Double] = [:]
        for connected in connectedClips where connected.anchorClipId == id {
            orphanedStarts[connected.clip.id] = connected.absoluteStart(in: self)
        }
        let removedDuration = ripple ? clip.durationSeconds : 0
        mainStoryline.remove(at: index)
        if ripple {
            for i in index..<mainStoryline.count {
                mainStoryline[i].startSeconds -= removedDuration
            }
        }
        // Disconnect escape: anchored clips hold their absolute position.
        var orphaned: [S2Clip] = []
        connectedClips.removeAll { connected in
            guard connected.anchorClipId == id else { return false }
            var held = connected.clip
            held.startSeconds = orphanedStarts[connected.clip.id] ?? connected.clip.startSeconds
            orphaned.append(held)
            return true
        }
        if !orphaned.isEmpty {
            if let existing = secondaryStorylines.firstIndex(where: { $0.name == "Disconnected" }) {
                secondaryStorylines[existing].clips.append(contentsOf: orphaned)
            } else {
                secondaryStorylines.append(SecondaryStoryline(name: "Disconnected", clips: orphaned))
            }
        }
        // Linked audio follows the video clip when the link is locked.
        if clip.linkLocked, !breakLinkTemporarily, let audioId = clip.linkedAudioClipId {
            deleteConnectedClip(id: audioId)
            for storyIndex in secondaryStorylines.indices {
                secondaryStorylines[storyIndex].clips.removeAll { $0.id == audioId }
            }
        }
    }

    /// Cmd+B split: splits the main clip containing `time` into two clips.
    /// Keyframes and speed-curve points after the split move to the second
    /// clip, rebased. Returns the new (second) clip.
    @discardableResult
    public mutating func splitMain(id: UUID, at time: Double) throws -> S2Clip {
        guard let index = mainStoryline.firstIndex(where: { $0.id == id }) else {
            throw TimelineError.clipNotFound(id: id)
        }
        var clip = mainStoryline[index]
        try requireUnlocked(track: clip.track)
        guard time > clip.startSeconds, time < clip.endSeconds else {
            throw TimelineError.invalidTimeRange(reason: "split time \(time)s is outside clip [\(clip.startSeconds), \(clip.endSeconds)]")
        }
        let local = time - clip.startSeconds
        let firstDuration = local
        let secondDuration = clip.durationSeconds - local
        // Source split point follows the speed mapping.
        let splitSource = clip.sourceTime(at: time)
        var second = clip
        second.id = UUID()
        second.startSeconds = time
        second.durationSeconds = secondDuration
        second.inSeconds = splitSource
        // outSeconds stays the clip's outSeconds.
        second.keyframes = clip.keyframes.map { track in
            var moved = track
            moved.points = track.points
                .filter { $0.time > local }
                .map { KeyframePoint(time: $0.time - local, value: $0.value, outTangentX: $0.outTangentX, outTangentY: $0.outTangentY, inTangentX: $0.inTangentX, inTangentY: $0.inTangentY) }
            return moved
        }.filter { !$0.points.isEmpty }
        second.speed = clip.speed.split(at: local, clipDuration: clip.durationSeconds)
        // First clip keeps points at/before the split.
        clip.durationSeconds = firstDuration
        clip.outSeconds = splitSource
        clip.keyframes = clip.keyframes.map { track in
            var kept = track
            kept.points = track.points.filter { $0.time <= local }
            return kept
        }.filter { !$0.points.isEmpty }
        clip.speed = clip.speed.trimmed(to: firstDuration, clipDuration: clip.durationSeconds + secondDuration)
        mainStoryline[index] = clip
        mainStoryline.insert(second, at: index + 1)
        return second
    }

    /// Q trim: trims the clip start to `time` and ripples everything after
    /// it left by the removed amount.
    public mutating func trimStartToPlayhead(id: UUID, time: Double) throws {
        guard let index = mainStoryline.firstIndex(where: { $0.id == id }) else {
            throw TimelineError.clipNotFound(id: id)
        }
        var clip = mainStoryline[index]
        try requireUnlocked(track: clip.track)
        guard time > clip.startSeconds, time < clip.endSeconds else {
            throw TimelineError.invalidTimeRange(reason: "Q trim time \(time)s is outside clip")
        }
        let removed = time - clip.startSeconds
        let newIn = clip.sourceTime(at: time)
        clip.inSeconds = newIn
        clip.durationSeconds -= removed
        // Keyframes before the trim point are dropped, the rest rebase.
        clip.keyframes = clip.keyframes.map { track in
            var kept = track
            kept.points = track.points
                .filter { $0.time >= removed }
                .map { KeyframePoint(time: $0.time - removed, value: $0.value, outTangentX: $0.outTangentX, outTangentY: $0.outTangentY, inTangentX: $0.inTangentX, inTangentY: $0.inTangentY) }
            return kept
        }.filter { !$0.points.isEmpty }
        mainStoryline[index] = clip
        for i in (index + 1)..<mainStoryline.count {
            mainStoryline[i].startSeconds -= removed
        }
    }

    /// W trim: trims the clip end to `time` and ripples everything after
    /// it left by the removed amount.
    public mutating func trimEndToPlayhead(id: UUID, time: Double) throws {
        guard let index = mainStoryline.firstIndex(where: { $0.id == id }) else {
            throw TimelineError.clipNotFound(id: id)
        }
        var clip = mainStoryline[index]
        try requireUnlocked(track: clip.track)
        guard time > clip.startSeconds, time < clip.endSeconds else {
            throw TimelineError.invalidTimeRange(reason: "W trim time \(time)s is outside clip")
        }
        let removed = clip.endSeconds - time
        clip.outSeconds = clip.sourceTime(at: time)
        clip.durationSeconds -= removed
        clip.keyframes = clip.keyframes.map { track in
            var kept = track
            kept.points = track.points.filter { $0.time <= clip.durationSeconds }
            return kept
        }.filter { !$0.points.isEmpty }
        mainStoryline[index] = clip
        for i in (index + 1)..<mainStoryline.count {
            mainStoryline[i].startSeconds -= removed
        }
    }

    /// Beat-alternating variable speed (§1.2-8): applies
    /// `BeatVariableSpeed` to a main-storyline clip — the clip's speed
    /// curve alternates fast/slow per beat of `grid`, its timeline
    /// duration becomes the exact time needed to play its source window
    /// at those alternating rates, and every later clip ripples by the
    /// change. The renderer needs no change: `FrameEvaluator` reads
    /// `clip.sourceTime(at:)`, which follows `clip.speed`.
    /// Returns the clip's new timeline duration.
    @discardableResult
    public mutating func applyBeatVariableSpeed(clipId: UUID, grid: BeatGrid, pattern: BeatSpeedPattern = .default) throws -> Double {
        guard let index = mainStoryline.firstIndex(where: { $0.id == clipId }) else {
            throw TimelineError.clipNotFound(id: clipId)
        }
        var clip = mainStoryline[index]
        try requireUnlocked(track: clip.track)
        let oldDuration = clip.durationSeconds
        let newDuration = try BeatVariableSpeed.apply(to: &clip, grid: grid, pattern: pattern)
        mainStoryline[index] = clip
        let delta = newDuration - oldDuration
        if delta != 0 {
            for i in (index + 1)..<mainStoryline.count {
                mainStoryline[i].startSeconds += delta
            }
        }
        return newDuration
    }

    // MARK: Snap

    /// Magnetic snap: returns the nearest candidate edge/marker/playhead
    /// within `threshold` seconds of `time`, else `time` unchanged.
    /// Ties (e.g. a join is both the previous clip's end and the next
    /// clip's start) break toward the higher-priority candidate: playhead
    /// > marker > clip start > clip end > timeline start.
    public func snap(_ time: Double, threshold: Double = 0.1, playhead: Double? = nil) -> (time: Double, snapped: Bool, kind: String?) {
        var candidates: [(time: Double, kind: String, priority: Int)] = [(0, "timeline start", 0)]
        for clip in mainStoryline {
            candidates.append((clip.startSeconds, "clip start", 2))
            candidates.append((clip.endSeconds, "clip end", 1))
        }
        for connected in connectedClips {
            let start = connected.absoluteStart(in: self)
            candidates.append((start, "connected clip", 2))
            candidates.append((start + connected.clip.durationSeconds, "connected clip end", 1))
        }
        for marker in markers {
            candidates.append((marker.timeSeconds, "marker", 3))
        }
        if let playhead { candidates.append((playhead, "playhead", 4)) }
        var best: (time: Double, kind: String, priority: Int)? = nil
        var bestDistance = Double.greatestFiniteMagnitude
        for candidate in candidates {
            let distance = abs(candidate.time - time)
            guard distance <= threshold else { continue }
            if best == nil || distance < bestDistance
                || (distance == bestDistance && candidate.priority > best!.priority) {
                best = candidate
                bestDistance = distance
            }
        }
        if let best {
            return (best.time, true, best.kind)
        }
        return (time, false, nil)
    }

    // MARK: Connected clips & secondary storylines

    public mutating func addConnectedClip(_ connected: ConnectedClip) throws {
        try requireUnlocked(track: connected.clip.track)
        guard roles.contains(connected.clip.role) else { throw TimelineError.invalidRole(name: connected.clip.role) }
        guard mainStoryline.contains(where: { $0.id == connected.anchorClipId }) else {
            throw TimelineError.clipNotFound(id: connected.anchorClipId)
        }
        connectedClips.append(connected)
    }

    /// Disconnect escape: breaks the anchor and keeps the clip at its
    /// current absolute position in a secondary storyline.
    public mutating func breakConnection(id: UUID) throws {
        guard let index = connectedClips.firstIndex(where: { $0.clip.id == id }) else {
            throw TimelineError.clipNotFound(id: id)
        }
        let connected = connectedClips[index]
        var held = connected.clip
        held.startSeconds = connected.absoluteStart(in: self)
        connectedClips.remove(at: index)
        if let existing = secondaryStorylines.firstIndex(where: { $0.name == "Disconnected" }) {
            secondaryStorylines[existing].clips.append(held)
        } else {
            secondaryStorylines.append(SecondaryStoryline(name: "Disconnected", clips: [held]))
        }
    }

    public mutating func deleteConnectedClip(id: UUID) {
        connectedClips.removeAll { $0.clip.id == id }
    }

    public mutating func moveSecondaryStoryline(id: UUID, by deltaSeconds: Double) throws {
        guard let index = secondaryStorylines.firstIndex(where: { $0.id == id }) else {
            throw TimelineError.clipNotFound(id: id)
        }
        for clipIndex in secondaryStorylines[index].clips.indices {
            let newStart = secondaryStorylines[index].clips[clipIndex].startSeconds + deltaSeconds
            guard newStart >= 0 else {
                throw TimelineError.invalidTimeRange(reason: "secondary storyline would move before 0")
            }
            secondaryStorylines[index].clips[clipIndex].startSeconds = newStart
        }
    }

    // MARK: Validation

    /// Returns human-readable problems; empty means the timeline is sound.
    /// Checks main-storyline contiguity (no gaps, no overlaps), role
    /// membership, locked-track edits are impossible by construction, and
    /// compound/multicam guards.
    public func validate() -> [String] {
        var problems: [String] = []
        var expectedStart = 0.0
        for clip in mainStoryline {
            if abs(clip.startSeconds - expectedStart) > 1e-6 {
                problems.append("Main storyline gap/overlap at clip “\(clip.name)”: starts \(clip.startSeconds)s, expected \(expectedStart)s")
            }
            if clip.durationSeconds <= 0 {
                problems.append("Clip “\(clip.name)” has non-positive duration")
            }
            if !roles.contains(clip.role) {
                problems.append("Clip “\(clip.name)” has unknown role “\(clip.role)”")
            }
            if let compound = clip.compound {
                if compound.depth > CompoundRef.maxDepth {
                    problems.append("Clip “\(clip.name)” compounds \(compound.depth) levels deep (max \(CompoundRef.maxDepth))")
                }
            }
            if let multicam = clip.multicam {
                if multicam.angles.count < 2 || multicam.angles.count > 16 {
                    problems.append("Clip “\(clip.name)” has \(multicam.angles.count) multicam angles (needs 2–16)")
                }
            }
            expectedStart = clip.endSeconds
        }
        for transition in transitions {
            if !mainStoryline.contains(where: { $0.id == transition.fromClipId })
                || !mainStoryline.contains(where: { $0.id == transition.toClipId }) {
                problems.append("Transition references a missing clip")
            }
        }
        return problems
    }

    public func assertValid() throws {
        let problems = validate()
        if !problems.isEmpty { throw TimelineError.validationFailed(problems) }
    }

    // MARK: Bridge to the .catcut project model (S0/S1 Timeline)

    public init(from projectTimeline: Timeline) {
        self.init()
        mainStoryline = projectTimeline.mainStoryline.map { clip in
            var s2 = S2Clip()
            s2.id = clip.id
            s2.mediaId = clip.mediaId
            s2.name = clip.name
            s2.track = clip.track
            s2.role = clip.role
            s2.startSeconds = clip.startSeconds
            s2.durationSeconds = clip.durationSeconds
            s2.inSeconds = clip.inSeconds
            s2.outSeconds = clip.outSeconds
            s2.enabled = clip.enabled
            return s2
        }
        // Rebuild contiguity (project model stores starts explicitly).
        var cursor = 0.0
        for i in mainStoryline.indices {
            mainStoryline[i].startSeconds = cursor
            cursor += mainStoryline[i].durationSeconds
        }
        connectedClips = projectTimeline.connectedClips.compactMap { clip in
            guard let anchor = mainStoryline.first else { return nil }
            return ConnectedClip(clip: {
                var s2 = S2Clip()
                s2.id = clip.id
                s2.mediaId = clip.mediaId
                s2.name = clip.name
                s2.track = clip.track
                s2.role = clip.role
                s2.startSeconds = clip.startSeconds
                s2.durationSeconds = clip.durationSeconds
                s2.inSeconds = clip.inSeconds
                s2.outSeconds = clip.outSeconds
                s2.enabled = clip.enabled
                return s2
            }(), anchorClipId: anchor.id, anchorTimeSeconds: 0, offsetSeconds: clip.startSeconds)
        }
        roles = projectTimeline.roles
        markers = projectTimeline.markers
    }

    public func projectTimeline() -> Timeline {
        var timeline = Timeline()
        timeline.mainStoryline = mainStoryline.map { clip in
            var out = TimelineClip()
            out.id = clip.id
            out.mediaId = clip.activeMediaId
            out.name = clip.name
            out.track = clip.track
            out.role = clip.role
            out.startSeconds = clip.startSeconds
            out.durationSeconds = clip.durationSeconds
            out.inSeconds = clip.inSeconds
            out.outSeconds = clip.outSeconds
            out.enabled = clip.enabled
            return out
        }
        timeline.connectedClips = connectedClips.map { connected in
            var out = TimelineClip()
            out.id = connected.clip.id
            out.mediaId = connected.clip.activeMediaId
            out.name = connected.clip.name
            out.track = connected.clip.track
            out.role = connected.clip.role
            out.startSeconds = connected.absoluteStart(in: self)
            out.durationSeconds = connected.clip.durationSeconds
            out.inSeconds = connected.clip.inSeconds
            out.outSeconds = connected.clip.outSeconds
            out.enabled = connected.clip.enabled
            return out
        }
        timeline.roles = roles
        timeline.markers = markers
        return timeline
    }
}

// MARK: - SpeedSettings split/trim helpers (used by TimelineDocument.splitMain)

extension SpeedSettings {
    /// Speed settings for the second half of a split at clip-local `splitTime`.
    func split(at splitTime: Double, clipDuration: Double) -> SpeedSettings {
        guard let curve else { return self }
        let secondPoints = curve
            .filter { $0.time >= splitTime }
            .map { SpeedPoint(time: $0.time - splitTime, rate: $0.rate) }
        var result = self
        result.curve = secondPoints.isEmpty ? nil : secondPoints
        return result
    }

    /// Speed settings for the first half of a split (curve truncated).
    func trimmed(to duration: Double, clipDuration: Double) -> SpeedSettings {
        guard let curve else { return self }
        var result = self
        result.curve = curve.filter { $0.time <= duration }
        if result.curve?.isEmpty == true { result.curve = nil }
        return result
    }
}
