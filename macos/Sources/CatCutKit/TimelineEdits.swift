import Foundation

// MARK: - Timeline edits (S2): three-point, replace, J/L, paste attributes,
// adjustment layers, auditions, markers/chapters, index search, transitions.

public struct TimelineSearchHit: Equatable {
    public var timeSeconds: Double
    public var kind: String  // "clip" | "marker" | "role"
    public var label: String
}

extension TimelineDocument {

    // MARK: Three-point edit

    /// Three-point insert: source window [sourceIn, sourceOut] goes in at
    /// `timelineTime`, rippling everything after it right. Splits a clip
    /// straddling the insert point first.
    @discardableResult
    public mutating func threePointInsert(
        mediaId: UUID, name: String, sourceIn: Double, sourceOut: Double,
        at timelineTime: Double, track: Int = 0, role: String = "dialogue"
    ) throws -> S2Clip {
        guard sourceOut > sourceIn else {
            throw TimelineError.invalidTimeRange(reason: "source out must be after source in")
        }
        try requireUnlocked(track: track)
        guard roles.contains(role) else { throw TimelineError.invalidRole(name: role) }
        // Split a straddling clip so the insert lands on a boundary.
        if let straddler = mainStoryline.first(where: { $0.startSeconds < timelineTime && $0.endSeconds > timelineTime }) {
            try splitMain(id: straddler.id, at: timelineTime)
        }
        let duration = sourceOut - sourceIn
        var clip = S2Clip()
        clip.mediaId = mediaId
        clip.name = name
        clip.track = track
        clip.role = role
        clip.durationSeconds = duration
        clip.inSeconds = sourceIn
        clip.outSeconds = sourceOut
        // Insert at the boundary index and ripple.
        let index = mainStoryline.firstIndex(where: { $0.startSeconds >= timelineTime }) ?? mainStoryline.count
        clip.startSeconds = timelineTime
        mainStoryline.insert(clip, at: index)
        for i in (index + 1)..<mainStoryline.count {
            mainStoryline[i].startSeconds += duration
        }
        return clip
    }

    /// Three-point overwrite: source window [sourceIn, sourceOut] replaces
    /// whatever is in [timelineTime, timelineTime + duration]. Total
    /// timeline duration does not change (unless the region runs past the
    /// end, where it extends).
    @discardableResult
    public mutating func threePointOverwrite(
        mediaId: UUID, name: String, sourceIn: Double, sourceOut: Double,
        at timelineTime: Double, track: Int = 0, role: String = "dialogue"
    ) throws -> S2Clip {
        guard sourceOut > sourceIn else {
            throw TimelineError.invalidTimeRange(reason: "source out must be after source in")
        }
        try requireUnlocked(track: track)
        guard roles.contains(role) else { throw TimelineError.invalidRole(name: role) }
        let duration = sourceOut - sourceIn
        let regionStart = timelineTime
        let regionEnd = timelineTime + duration
        // Split at both region boundaries so overlapped clips are exact.
        for boundary in [regionStart, regionEnd] {
            if let straddler = mainStoryline.first(where: { $0.startSeconds < boundary && $0.endSeconds > boundary }) {
                try splitMain(id: straddler.id, at: boundary)
            }
        }
        mainStoryline.removeAll { $0.startSeconds >= regionStart && $0.startSeconds < regionEnd }
        var clip = S2Clip()
        clip.mediaId = mediaId
        clip.name = name
        clip.track = track
        clip.role = role
        clip.startSeconds = regionStart
        clip.durationSeconds = duration
        clip.inSeconds = sourceIn
        clip.outSeconds = sourceOut
        let index = mainStoryline.firstIndex(where: { $0.startSeconds >= regionStart }) ?? mainStoryline.count
        mainStoryline.insert(clip, at: index)
        return clip
    }

    // MARK: Replace footage

    /// Swaps the source media of a clip, keeping edit points, keyframes,
    /// speed and effects. Speed clips are refused (their source mapping
    /// would not survive a swap). If the new source is shorter than the
    /// clip's source window, the window is clamped and a warning returned.
    @discardableResult
    public mutating func replaceFootage(
        clipId: UUID, newMediaId: UUID, newSourceDuration: Double
    ) throws -> String? {
        guard let index = mainStoryline.firstIndex(where: { $0.id == clipId }) else {
            throw TimelineError.clipNotFound(id: clipId)
        }
        var clip = mainStoryline[index]
        try requireUnlocked(track: clip.track)
        if clip.speed.rate != 1.0 || clip.speed.curve != nil || clip.speed.reversed || clip.speed.freezeAtSourceSeconds != nil {
            throw TimelineError.invalidSpeed(reason: "cannot replace footage on a speed-changed clip")
        }
        clip.mediaId = newMediaId
        clip.activeAlternate = -1
        clip.alternates = []
        var warning: String? = nil
        if clip.outSeconds > newSourceDuration {
            clip.outSeconds = newSourceDuration
            clip.durationSeconds = max(0, clip.outSeconds - clip.inSeconds)
            warning = "New source is shorter (\(newSourceDuration)s); clip trimmed to \(clip.durationSeconds)s"
        }
        mainStoryline[index] = clip
        // Rebuild contiguity after a clamp (a shorter clip leaves a gap).
        var cursor = 0.0
        for i in mainStoryline.indices {
            mainStoryline[i].startSeconds = cursor
            cursor += mainStoryline[i].durationSeconds
        }
        return warning
    }

    // MARK: J/L cuts (audio window independent of video window)

    /// Sets the clip's audio window. J cut: audioIn < video in (audio
    /// leads). L cut: audioOut > video out (audio lingers). The audio
    /// window must still overlap the video window.
    public mutating func setAudioWindow(clipId: UUID, audioIn: Double, audioOut: Double) throws {
        guard let index = mainStoryline.firstIndex(where: { $0.id == clipId }) else {
            throw TimelineError.clipNotFound(id: clipId)
        }
        var clip = mainStoryline[index]
        try requireUnlocked(track: clip.track)
        guard audioOut > audioIn else {
            throw TimelineError.invalidTimeRange(reason: "audio out must be after audio in")
        }
        guard audioIn < clip.outSeconds, audioOut > clip.inSeconds else {
            throw TimelineError.noOverlap(reason: "audio window [\(audioIn), \(audioOut)] does not overlap video window [\(clip.inSeconds), \(clip.outSeconds)]")
        }
        clip.audioInSeconds = audioIn
        clip.audioOutSeconds = audioOut
        mainStoryline[index] = clip
    }

    // MARK: Paste attributes

    /// Copies speed, keyframes and adjustment params from one clip to
    /// others. The source clip is unchanged.
    public mutating func pasteAttributes(from sourceId: UUID, to targetIds: [UUID]) throws {
        guard let source = mainStoryline.first(where: { $0.id == sourceId }) else {
            throw TimelineError.clipNotFound(id: sourceId)
        }
        for targetId in targetIds {
            guard let index = mainStoryline.firstIndex(where: { $0.id == targetId }) else {
                throw TimelineError.clipNotFound(id: targetId)
            }
            try requireUnlocked(track: mainStoryline[index].track)
            mainStoryline[index].speed = source.speed
            mainStoryline[index].keyframes = source.keyframes
            mainStoryline[index].adjustment = source.adjustment
        }
    }

    // MARK: Adjustment layer

    /// Adds an adjustment layer over [start, start + duration]: its filter
    /// applies to every clip beneath it in that range at evaluation time.
    @discardableResult
    public mutating func addAdjustmentLayer(
        name: String, start: Double, duration: Double, params: AdjustmentParams, track: Int = 0
    ) throws -> S2Clip {
        guard duration > 0 else {
            throw TimelineError.invalidTimeRange(reason: "adjustment layer duration must be positive")
        }
        try requireUnlocked(track: track)
        var layer = S2Clip()
        layer.name = name
        layer.track = track
        layer.role = "effects"
        layer.startSeconds = start
        layer.durationSeconds = duration
        layer.inSeconds = 0
        layer.outSeconds = duration
        layer.isAdjustmentLayer = true
        layer.adjustment = params
        // Adjustment layers live on a secondary storyline so they never
        // disturb main-storyline contiguity.
        if let existing = secondaryStorylines.firstIndex(where: { $0.name == "Adjustment" }) {
            secondaryStorylines[existing].clips.append(layer)
        } else {
            secondaryStorylines.append(SecondaryStoryline(name: "Adjustment", clips: [layer]))
        }
        return layer
    }

    // MARK: Auditions

    public mutating func addAuditionAlternate(clipId: UUID, mediaId: UUID) throws {
        guard let index = mainStoryline.firstIndex(where: { $0.id == clipId }) else {
            throw TimelineError.clipNotFound(id: clipId)
        }
        mainStoryline[index].alternates.append(mediaId)
    }

    /// Switches the active take for a slot: -1 is the main media, 0...n-1
    /// are the alternates. One call, no rebuild.
    public mutating func switchAudition(clipId: UUID, to index: Int) throws {
        guard let clipIndex = mainStoryline.firstIndex(where: { $0.id == clipId }) else {
            throw TimelineError.clipNotFound(id: clipId)
        }
        let clip = mainStoryline[clipIndex]
        guard index >= -1, index < clip.alternates.count else {
            throw TimelineError.auditionIndexOutOfRange(index: index)
        }
        mainStoryline[clipIndex].activeAlternate = index
    }

    // MARK: Markers & chapters

    public mutating func addMarker(time: Double, color: String = "#FFD60A", text: String = "") {
        markers.append(TimelineMarker(timeSeconds: time, color: color, text: text))
        markers.sort { $0.timeSeconds < $1.timeSeconds }
    }

    public mutating func removeMarker(at time: Double) {
        markers.removeAll { abs($0.timeSeconds - time) < 1e-6 }
    }

    /// ffmetadata text for MP4 chapter export: one chapter per marker,
    /// running to the next marker (or the timeline end). Times are integer
    /// milliseconds; marker text becomes the chapter title (empty text
    /// falls back to "Chapter N").
    public func chapterMetadata() -> String {
        var lines: [String] = [";FFMETADATA1"]
        let sorted = markers.sorted { $0.timeSeconds < $1.timeSeconds }
        for (i, marker) in sorted.enumerated() {
            let startMs = max(0, Int((marker.timeSeconds * 1000).rounded()))
            let next = i + 1 < sorted.count ? sorted[i + 1].timeSeconds : durationSeconds
            let endMs = max(startMs, Int((next * 1000).rounded()))
            let title = marker.text.isEmpty ? "Chapter \(i + 1)" : marker.text
            lines.append("[CHAPTER]")
            lines.append("TIMEBASE=1/1000")
            lines.append("START=\(startMs)")
            lines.append("END=\(endMs)")
            lines.append("title=\(title)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Timeline index search

    /// Searches clip names, marker text and role names; returns hits with
    /// the time to jump to. Empty query returns nothing.
    public func search(_ query: String) -> [TimelineSearchHit] {
        let needle = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var hits: [TimelineSearchHit] = []
        for clip in mainStoryline {
            if clip.name.lowercased().contains(needle) {
                hits.append(TimelineSearchHit(timeSeconds: clip.startSeconds, kind: "clip", label: clip.name))
            } else if clip.role.lowercased().contains(needle) {
                hits.append(TimelineSearchHit(timeSeconds: clip.startSeconds, kind: "role", label: "\(clip.name) (\(clip.role))"))
            }
        }
        for connected in connectedClips {
            if connected.clip.name.lowercased().contains(needle) {
                hits.append(TimelineSearchHit(timeSeconds: connected.absoluteStart(in: self), kind: "clip", label: connected.clip.name))
            }
        }
        for marker in markers where marker.text.lowercased().contains(needle) {
            hits.append(TimelineSearchHit(timeSeconds: marker.timeSeconds, kind: "marker", label: marker.text))
        }
        return hits.sorted { $0.timeSeconds < $1.timeSeconds }
    }

    // MARK: Transitions

    /// Adds a transition on the join between two adjacent main clips.
    /// Duration is clamped to half the shorter neighbour clip.
    @discardableResult
    public mutating func addTransition(kind: TransitionKind, durationSeconds: Double, fromClipId: UUID, toClipId: UUID) throws -> TimelineTransition {
        guard let from = mainStoryline.first(where: { $0.id == fromClipId }),
              let to = mainStoryline.first(where: { $0.id == toClipId }) else {
            throw TimelineError.clipNotFound(id: fromClipId)
        }
        guard let fromIndex = mainStoryline.firstIndex(where: { $0.id == fromClipId }),
              let toIndex = mainStoryline.firstIndex(where: { $0.id == toClipId }),
              toIndex == fromIndex + 1 else {
            throw TimelineError.invalidTimeRange(reason: "transition clips must be adjacent on the main storyline")
        }
        let shorter = min(from.durationSeconds, to.durationSeconds)
        var transition = TimelineTransition(kind: kind, durationSeconds: durationSeconds, fromClipId: fromClipId, toClipId: toClipId)
        transition.durationSeconds = transition.clampedDuration(shorterClipDuration: shorter, frameRate: frameRate)
        transitions.removeAll { $0.fromClipId == fromClipId && $0.toClipId == toClipId }
        transitions.append(transition)
        return transition
    }

    public func transition(into clipId: UUID) -> TimelineTransition? {
        transitions.first { $0.toClipId == clipId }
    }

    public func transition(outOf clipId: UUID) -> TimelineTransition? {
        transitions.first { $0.fromClipId == clipId }
    }
}
