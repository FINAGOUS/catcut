import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Timeline view model (S2)
//
// Headless-testable UI state for the timeline panel: playhead, selection,
// zoom, snap indicator, keyframe lane. All geometry is computed from the
// document; SwiftUI only renders it. Editing ops delegate to
// TimelineDocument and surface errors as `lastError`.

public final class TimelineViewModel: ObservableObject {
    @Published public var document: TimelineDocument
    @Published public var playheadSeconds: Double = 0
    @Published public var selectedClipID: UUID? = nil
    /// Pixels per second on the timeline ruler.
    @Published public var pixelsPerSecond: Double = 40
    /// Active snap indicator (time + what was snapped to), if any.
    @Published public var snapIndicator: (time: Double, kind: String)? = nil
    @Published public var showKeyframeLane: Bool = false
    @Published public var lastError: String? = nil

    public init(document: TimelineDocument = TimelineDocument()) {
        self.document = document
    }

    // MARK: Selection & playhead

    public var selectedClip: S2Clip? {
        guard let id = selectedClipID else { return nil }
        return document.mainStoryline.first { $0.id == id }
            ?? document.connectedClips.first { $0.clip.id == id }?.clip
            ?? document.secondaryStorylines.flatMap { $0.clips }.first { $0.id == id }
    }

    public func selectClip(id: UUID?) {
        selectedClipID = id
    }

    /// Scrub: moves the playhead, snapping to edges/markers within 0.1s.
    public func scrub(to time: Double) {
        let snapped = document.snap(max(0, time), playhead: nil)
        playheadSeconds = snapped.time
        snapIndicator = snapped.snapped ? (snapped.time, snapped.kind ?? "edge") : nil
    }

    // MARK: Geometry (view coords; track header width is the caller's job)

    public func x(for time: Double) -> Double {
        time * pixelsPerSecond
    }

    public func time(for x: Double) -> Double {
        max(0, x / pixelsPerSecond)
    }

    /// Rect of a main-storyline clip in lane coordinates.
    public func clipRect(for clip: S2Clip, laneHeight: Double = 28) -> CGRect {
        CGRect(
            x: x(for: clip.startSeconds),
            y: 0,
            width: max(2, clip.durationSeconds * pixelsPerSecond),
            height: laneHeight)
    }

    /// Keyframe dots for the selected clip, in lane coordinates.
    public func keyframeDots(for clip: S2Clip, property: KeyframeProperty, laneWidth: Double) -> [(x: Double, y: Double)] {
        guard let track = clip.keyframes.first(where: { $0.property == property }) else { return [] }
        let graph = KeyframeGraphViewModel(track: track, clipDurationSeconds: clip.durationSeconds)
        return graph.graphPoints.map { point in
            (x: clip.startSeconds * pixelsPerSecond + point.x * laneWidth,
             y: (1 - point.y) * 20)
        }
    }

    // MARK: Edits (delegate to the document)

    public func splitSelected() {
        guard let id = selectedClipID else { return }
        do {
            let second = try document.splitMain(id: id, at: playheadSeconds)
            selectedClipID = second.id
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func rippleDeleteSelected() {
        guard let id = selectedClipID else { return }
        do {
            try document.deleteMain(id: id)
            selectedClipID = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Q trim: trim the selected clip's start to the playhead.
    public func trimStartSelectedToPlayhead() {
        guard let id = selectedClipID else { return }
        do {
            try document.trimStartToPlayhead(id: id, time: playheadSeconds)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// W trim: trim the selected clip's end to the playhead.
    public func trimEndSelectedToPlayhead() {
        guard let id = selectedClipID else { return }
        do {
            try document.trimEndToPlayhead(id: id, time: playheadSeconds)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func trimStart(clipId: UUID, to time: Double) {
        do {
            try document.trimStartToPlayhead(id: clipId, time: time)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func trimEnd(clipId: UUID, to time: Double) {
        do {
            try document.trimEndToPlayhead(id: clipId, time: time)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func insertMediaItem(_ item: MediaItem, at time: Double? = nil) {
        guard let duration = item.durationSeconds, duration > 0 else {
            lastError = "Cannot insert “\(item.name)”: no duration"
            return
        }
        do {
            if let time {
                _ = try document.threePointInsert(
                    mediaId: item.id, name: item.name,
                    sourceIn: 0, sourceOut: duration, at: time)
            } else {
                var clip = S2Clip()
                clip.mediaId = item.id
                clip.name = item.name
                clip.durationSeconds = duration
                clip.inSeconds = 0
                clip.outSeconds = duration
                try document.appendMain(clip)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func addMarkerAtPlayhead(text: String = "") {
        document.addMarker(time: playheadSeconds, text: text)
    }

    public func toggleTrackLocked(_ index: Int) {
        guard let track = document.track(at: index) else { return }
        do {
            try document.setTrackLocked(index, !track.locked)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func toggleTrackMuted(_ index: Int) {
        guard let track = document.track(at: index) else { return }
        do {
            try document.setTrackMuted(index, !track.muted)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func toggleTrackHidden(_ index: Int) {
        guard let track = document.track(at: index) else { return }
        do {
            try document.setTrackHidden(index, !track.hidden)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// FrameScene for the current playhead (used by the preview panel).
    public func currentScene() -> FrameScene {
        FrameEvaluator.evaluate(document, at: playheadSeconds)
    }
}
