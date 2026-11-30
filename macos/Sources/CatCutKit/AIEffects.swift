import CoreGraphics
import Foundation

// MARK: - AI effects applied by the shared render path (S7)
//
// S6 built the AI engines and stored their outputs in the panel view
// model only — the renderer never saw them, so reframe crops, sticker
// follow, the clone composite and Morph Cut were export-time promises
// the panel had to admit it could not keep. S7 moves the plans onto
// the document (`TimelineDocument.aiEffects`) and applies them in the
// ONE shared path: `FrameEvaluator` turns a plan into per-frame scene
// data (`SceneLayer.cropRect` / `.clone`, `FrameScene.morph`), and
// `SharedRenderPath` honours it in both the Metal and the software
// compositor. Preview and export therefore show the same pixels —
// there is no separate export-only effect path to drift.

/// One lane of a clone composite: which source-time offset (seconds,
/// relative to the layer's own source time) this lane shows.
/// offsets[0] is always 0 (the live lane); later offsets must be
/// strictly increasing (validated by `CloneEffect.validate` at plan time).
public struct CloneComposite: Codable, Equatable {
    public var laneCount: Int
    public var offsets: [Double]
    public var baseSourceTime: Double

    public init(laneCount: Int, offsets: [Double], baseSourceTime: Double) {
        self.laneCount = laneCount
        self.offsets = offsets
        self.baseSourceTime = baseSourceTime
    }
}

/// Per-frame 9:16 crop windows for one clip, as planned by
/// `ReframePlanner`. `frameRate` is the rate the windows were sampled
/// at (the subject-tracking sample rate, NOT the timeline frame rate —
/// tracking samples at ~4 fps, so indexing by the timeline rate would
/// run the plan out in the first second).
public struct ReframePlan: Codable, Equatable {
    public var clipId: UUID
    public var frameRate: Double
    public var windows: [ReframeWindow]

    public init(clipId: UUID, frameRate: Double, windows: [ReframeWindow]) {
        self.clipId = clipId
        self.frameRate = frameRate
        self.windows = windows
    }

    /// Window for clip-local time `t` (clamped to the last window).
    public func window(at localTime: Double) -> ReframeWindow? {
        guard frameRate > 0, !windows.isEmpty else { return nil }
        let index = min(windows.count - 1, max(0, Int(localTime * frameRate)))
        return windows[index]
    }
}

/// One tracked sticker position (normalized canvas coords, 0...1).
public struct StickerFollowPoint: Codable, Equatable {
    public var x: Double
    public var y: Double
    /// Lost frames hold no position; the evaluator keeps the layer
    /// where it was instead of inventing a new one.
    public var lost: Bool

    public init(x: Double, y: Double, lost: Bool) {
        self.x = x
        self.y = y
        self.lost = lost
    }
}

/// Per-frame sticker/text follow for one (title/sticker) clip.
public struct StickerFollowPlan: Codable, Equatable {
    public var clipId: UUID
    public var frameRate: Double
    public var points: [StickerFollowPoint]

    public init(clipId: UUID, frameRate: Double, points: [StickerFollowPoint]) {
        self.clipId = clipId
        self.frameRate = frameRate
        self.points = points
    }

    /// Tracked centre for clip-local time `t`; nil on lost frames.
    public func centre(at localTime: Double) -> (x: Double, y: Double)? {
        guard frameRate > 0, !points.isEmpty else { return nil }
        let index = min(points.count - 1, max(0, Int(localTime * frameRate)))
        let point = points[index]
        return point.lost ? nil : (point.x, point.y)
    }
}

/// One registered clone (split-screen) effect for one clip.
public struct CloneGroup: Codable, Equatable {
    public var clipId: UUID
    public var laneCount: Int
    public var offsets: [Double]

    public init(clipId: UUID, laneCount: Int, offsets: [Double]) {
        self.clipId = clipId
        self.laneCount = laneCount
        self.offsets = offsets
    }
}

/// One registered Morph Cut: the jump cut at `boundarySeconds` between
/// two adjacent clips of the same file is replaced, for
/// `durationSeconds`, by interpolated frames between the last frame
/// before the cut (`beforeSourceTime`) and the first frame after the
/// morph window (`afterSourceTime`).
public struct MorphCutPlan: Codable, Equatable {
    public var boundarySeconds: Double
    public var durationSeconds: Double
    public var mediaId: UUID
    public var beforeSourceTime: Double
    public var afterSourceTime: Double

    public init(
        boundarySeconds: Double, durationSeconds: Double, mediaId: UUID,
        beforeSourceTime: Double, afterSourceTime: Double
    ) {
        self.boundarySeconds = boundarySeconds
        self.durationSeconds = durationSeconds
        self.mediaId = mediaId
        self.beforeSourceTime = beforeSourceTime
        self.afterSourceTime = afterSourceTime
    }
}

/// All S6/S7 AI effects registered on a document. Each is optional;
/// an absent plan means "no effect", never a faked one.
public struct AIEffects: Codable, Equatable {
    public var reframe: ReframePlan? = nil
    public var stickerFollow: StickerFollowPlan? = nil
    public var clone: CloneGroup? = nil
    public var morphCut: MorphCutPlan? = nil

    public init(
        reframe: ReframePlan? = nil,
        stickerFollow: StickerFollowPlan? = nil,
        clone: CloneGroup? = nil,
        morphCut: MorphCutPlan? = nil
    ) {
        self.reframe = reframe
        self.stickerFollow = stickerFollow
        self.clone = clone
        self.morphCut = morphCut
    }
}

// MARK: - Bridge to the S0 project model (S10)
//
// `TimelineDocument.aiEffects` (S7) held the plans only in memory:
// saving a .catcut project dropped them, and loading one could never
// restore them. The S0 project now carries them under
// `CatCutProject.macos.aiEffects` (macOS-only namespace; v1 format
// unchanged, lenient decode). These two calls are the copy, both
// ways; the project load/save call sites invoke them (integration:
// call `storeAIEffects(from:)` before `ProjectStore.save`, and
// `restoreAIEffects(to:)` after `ProjectStore.load`).

public extension CatCutProject {
    /// Copies the document's AI effects into the project for saving.
    mutating func storeAIEffects(from document: TimelineDocument) {
        macos.aiEffects = document.aiEffects
    }

    /// Restores saved AI effects onto a document after loading.
    /// A project with no saved effects leaves the document untouched.
    func restoreAIEffects(to document: inout TimelineDocument) {
        if let effects = macos.aiEffects {
            document.aiEffects = effects
        }
    }
}
