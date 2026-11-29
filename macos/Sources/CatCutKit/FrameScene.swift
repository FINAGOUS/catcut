import Foundation
import CoreGraphics

// MARK: - Frame evaluation (S2)
//
// Evaluation is separated from rendering: `FrameEvaluator.evaluate`
// reduces a TimelineDocument at one time to an immutable FrameScene
// snapshot (geometry, visibility, projection, focus, masks placeholder).
// Tests can assert on the snapshot alone, with no media and no GPU.
// The renderer (TimelineRenderer) only draws what the snapshot says.

public struct RGBColor: Equatable {
    public var r: Double
    public var g: Double
    public var b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    public static let black = RGBColor(r: 0, g: 0, b: 0)
    public static let white = RGBColor(r: 1, g: 1, b: 1)
}

/// Transition state carried by a scene layer that is mid-transition.
public struct SceneTransitionState: Equatable {
    public var kind: TransitionKind
    public var blend: TransitionBlend
    /// The other clip's media and source time at this frame.
    public var otherMediaId: UUID?
    public var otherSourceTime: Double
    /// The other clip's frame rect (normalized canvas coords).
    public var otherRect: CGRect
    public var otherOpacity: Double
    /// S3: the other clip's colour settings (grade/keying/mask), so its
    /// pre-pass applies while it is still visible mid-transition.
    public var otherColor: ColorLayerSettings?
}

/// One drawable layer in a frame.
public struct SceneLayer: Equatable {
    public var clipId: UUID
    public var mediaId: UUID?
    /// Source time inside the media for this frame.
    public var sourceTimeSeconds: Double
    /// Frame rect in normalized canvas coords (origin top-left, 0...1).
    public var rect: CGRect
    public var rotationDegrees: Double
    public var opacity: Double
    /// Draw order; main storyline = 0, connected = 10+, secondary = 20+.
    public var zIndex: Int
    public var visible: Bool
    public var transition: SceneTransitionState?
    /// Adjustment-layer params active for this layer (nil when none).
    public var adjustment: AdjustmentParams?
    /// S3 colour/picture settings for this layer (nil = no S3 work).
    public var color: ColorLayerSettings?
    /// S3 evaluated camera state for this frame (nil = no camera work).
    public var camera: CameraLayerState?
    /// True when this layer came from inside a compound clip.
    public var fromCompound: Bool
    /// S7: per-frame source crop (normalized source coords, top-left
    /// origin) from a registered reframe plan. Nil = show the whole frame.
    public var cropRect: CGRect? = nil
    /// S7: clone composite for this layer (nil = normal single lane).
    public var clone: CloneComposite? = nil

    public static func == (lhs: SceneLayer, rhs: SceneLayer) -> Bool {
        lhs.clipId == rhs.clipId
            && lhs.mediaId == rhs.mediaId
            && abs(lhs.sourceTimeSeconds - rhs.sourceTimeSeconds) < 1e-9
            && lhs.rect == rhs.rect
            && abs(lhs.rotationDegrees - rhs.rotationDegrees) < 1e-9
            && abs(lhs.opacity - rhs.opacity) < 1e-9
            && lhs.zIndex == rhs.zIndex
            && lhs.visible == rhs.visible
            && lhs.transition == rhs.transition
            && lhs.adjustment == rhs.adjustment
            && lhs.color == rhs.color
            && lhs.camera == rhs.camera
            && lhs.fromCompound == rhs.fromCompound
            && lhs.cropRect == rhs.cropRect
            && lhs.clone == rhs.clone
    }
}

/// S7: Morph Cut interpolation for one frame: blend between the
/// last frame before the cut (`beforeSourceTime`) and the first frame
/// after the morph window (`afterSourceTime`), at `alpha` (0 = fully
/// before, 1 = fully after).
public struct MorphTransition: Equatable {
    public var mediaId: UUID
    public var beforeSourceTime: Double
    public var afterSourceTime: Double
    public var alpha: Double

    public init(mediaId: UUID, beforeSourceTime: Double, afterSourceTime: Double, alpha: Double) {
        self.mediaId = mediaId
        self.beforeSourceTime = beforeSourceTime
        self.afterSourceTime = afterSourceTime
        self.alpha = alpha
    }
}

/// Audio present in a frame (for level/role checks; S4 mixes it).
public struct SceneAudioLayer: Equatable {
    public var clipId: UUID
    public var role: String
    public var muted: Bool
    public var gainDb: Double
    /// Audio source time (J/L window applied).
    public var sourceTimeSeconds: Double
}

/// Immutable snapshot of one frame.
public struct FrameScene: Equatable {
    public var timeSeconds: Double
    public var canvasWidth: Int
    public var canvasHeight: Int
    public var backgroundColor: RGBColor
    /// Layers sorted by zIndex (draw order).
    public var layers: [SceneLayer]
    public var audioLayers: [SceneAudioLayer]
    /// Adjustment layers active at this time (applied to all layers beneath).
    public var activeAdjustments: [AdjustmentParams]
    /// Compound child scenes, keyed by compound clip id. Child layers are
    /// already transformed into the parent clip's frame rect.
    public var compoundScenes: [UUID: FrameScene]
    /// S7: Morph Cut interpolation active at this frame (nil = no morph).
    public var morph: MorphTransition? = nil

    public static func == (lhs: FrameScene, rhs: FrameScene) -> Bool {
        lhs.timeSeconds == rhs.timeSeconds
            && lhs.canvasWidth == rhs.canvasWidth
            && lhs.canvasHeight == rhs.canvasHeight
            && lhs.backgroundColor == rhs.backgroundColor
            && lhs.layers == rhs.layers
            && lhs.audioLayers == rhs.audioLayers
            && lhs.activeAdjustments == rhs.activeAdjustments
            && lhs.compoundScenes == rhs.compoundScenes
            && lhs.morph == rhs.morph
    }
}

public enum FrameEvaluator {

    /// Evaluates the document at timeline time `t`. Pure and deterministic.
    public static func evaluate(_ document: TimelineDocument, at t: Double) -> FrameScene {
        var layers: [SceneLayer] = []
        var audioLayers: [SceneAudioLayer] = []
        var activeAdjustments: [AdjustmentParams] = []

        // Adjustment layers active at t (secondary "Adjustment" storyline).
        for story in document.secondaryStorylines {
            for clip in story.clips where clip.isAdjustmentLayer && clip.enabled {
                if t >= clip.startSeconds, t < clip.endSeconds, let params = clip.adjustment {
                    activeAdjustments.append(params)
                }
            }
        }

        // Main storyline.
        for (index, clip) in document.mainStoryline.enumerated() {
            guard clip.enabled else { continue }
            guard let track = document.track(at: clip.track), !track.hidden else { continue }
            guard t >= clip.startSeconds, t < clip.endSeconds else { continue }
            let layer = layerForClip(
                clip, in: document, at: t, zIndex: index, fromCompound: false,
                mainIndex: index)
            layers.append(layer)
            audioLayers.append(audioLayerForClip(clip, in: document, at: t))
        }

        // Connected clips (anchored to a main-storyline frame).
        for (offset, connected) in document.connectedClips.enumerated() {
            let clip = connected.clip
            guard clip.enabled else { continue }
            guard let track = document.track(at: clip.track), !track.hidden else { continue }
            let start = connected.absoluteStart(in: document)
            guard t >= start, t < start + clip.durationSeconds else { continue }
            var placed = clip
            placed.startSeconds = start
            let layer = layerForClip(placed, in: document, at: t, zIndex: 10 + offset, fromCompound: false, mainIndex: nil)
            layers.append(layer)
            audioLayers.append(audioLayerForClip(placed, in: document, at: t))
        }

        // Secondary storylines (absolute times, moved as units).
        for story in document.secondaryStorylines {
            for (offset, clip) in story.clips.enumerated() {
                guard !clip.isAdjustmentLayer, clip.enabled else { continue }
                guard let track = document.track(at: clip.track), !track.hidden else { continue }
                guard t >= clip.startSeconds, t < clip.endSeconds else { continue }
                let layer = layerForClip(clip, in: document, at: t, zIndex: 20 + offset, fromCompound: false, mainIndex: nil)
                layers.append(layer)
                audioLayers.append(audioLayerForClip(clip, in: document, at: t))
            }
        }

        // Attach active adjustments to every video layer beneath (all of
        // them: adjustment layers sit above the clips they affect).
        if !activeAdjustments.isEmpty {
            let merged = mergeAdjustments(activeAdjustments)
            for i in layers.indices {
                layers[i].adjustment = merged
            }
        }

        layers.sort { $0.zIndex < $1.zIndex }
        // Compound child scenes travel with the snapshot so the renderer
        // can draw compound content without re-evaluating the document.
        var compoundScenes: [UUID: FrameScene] = [:]
        for layer in layers where layer.fromCompound {
            if let clip = findClip(id: layer.clipId, in: document),
               let childScene = evaluateCompound(clip, in: document, at: t) {
                compoundScenes[layer.clipId] = childScene
            }
        }
        // S7: Morph Cut interpolation active inside the morph window.
        var morph: MorphTransition? = nil
        if let plan = document.aiEffects?.morphCut,
           t >= plan.boundarySeconds, t < plan.boundarySeconds + plan.durationSeconds {
            morph = MorphTransition(
                mediaId: plan.mediaId,
                beforeSourceTime: plan.beforeSourceTime,
                afterSourceTime: plan.afterSourceTime,
                alpha: (t - plan.boundarySeconds) / plan.durationSeconds)
        }
        return FrameScene(
            timeSeconds: t,
            canvasWidth: document.canvasWidth,
            canvasHeight: document.canvasHeight,
            backgroundColor: .black,
            layers: layers,
            audioLayers: audioLayers,
            activeAdjustments: activeAdjustments,
            compoundScenes: compoundScenes,
            morph: morph)
    }

    private static func findClip(id: UUID, in document: TimelineDocument) -> S2Clip? {
        if let clip = document.mainStoryline.first(where: { $0.id == id }) { return clip }
        if let connected = document.connectedClips.first(where: { $0.clip.id == id }) { return connected.clip }
        for story in document.secondaryStorylines {
            if let clip = story.clips.first(where: { $0.id == id }) { return clip }
        }
        return nil
    }

    // MARK: Layer construction

    private static func layerForClip(
        _ clip: S2Clip, in document: TimelineDocument, at t: Double,
        zIndex: Int, fromCompound: Bool, mainIndex: Int?
    ) -> SceneLayer {
        // Compound clips: evaluate the child at the child-local time and
        // flatten its layers into this clip's frame. The flattened result
        // is returned by evaluateCompound; here we handle the plain case.
        if let compound = clip.compound {
            return compoundLayer(clip: clip, compound: compound, in: document, at: t, zIndex: zIndex)
        }
        let local = t - clip.startSeconds
        let sourceTime = clip.sourceTime(at: t)
        let mediaId = mediaIdForClip(clip, localTime: local)
        var rect = frameRect(for: clip, at: t)
        var cameraState: CameraLayerState? = nil
        if let cameraSettings = clip.camera, cameraSettings.hasWork {
            let state = CameraEvaluator.state(for: cameraSettings, at: local)
            if let focus = state.focus, state.scale != 1 {
                rect = CameraEvaluator.zoomedRect(rect, focus: focus, scale: state.scale)
            }
            rect = rect.offsetBy(dx: state.stabilizeOffset.x, dy: state.stabilizeOffset.y)
            var withCorners = state
            if let screen3D = cameraSettings.screen3D {
                withCorners.corners = projectedCorners(of: rect, state: screen3D)
            }
            cameraState = withCorners
        }
        let rotation = clip.keyframeValue(.rotation, at: t)
        var opacity = clip.keyframeValue(.opacity, at: t)

        // S7: AI effects registered on the document, applied here so
        // preview and export (same evaluator, same scene) agree.
        var cropRect: CGRect? = nil
        if let plan = document.aiEffects?.reframe, plan.clipId == clip.id,
           let window = plan.window(at: local) {
            cropRect = CGRect(x: window.x, y: window.y, width: window.width, height: window.height)
        }
        if let plan = document.aiEffects?.stickerFollow, plan.clipId == clip.id,
           let centre = plan.centre(at: local) {
            // Move the layer so its centre follows the tracked point,
            // keeping its size. Lost frames return nil and leave the
            // layer where it was.
            rect = CGRect(
                x: centre.x - rect.width / 2, y: centre.y - rect.height / 2,
                width: rect.width, height: rect.height)
        }
        var clone: CloneComposite? = nil
        if let group = document.aiEffects?.clone, group.clipId == clip.id {
            clone = CloneComposite(
                laneCount: group.laneCount, offsets: group.offsets,
                baseSourceTime: sourceTime)
        }

        var transitionState: SceneTransitionState? = nil
        // Transition into this clip: the window is the first `duration`
        // seconds of the incoming clip (join at clip.startSeconds).
        if let mainIndex, let transition = document.transition(into: clip.id) {
            let fromClip = document.mainStoryline[mainIndex - 1]
            let duration = transition.clampedDuration(
                shorterClipDuration: min(fromClip.durationSeconds, clip.durationSeconds),
                frameRate: document.frameRate)
            if local < duration, duration > 0 {
                let progress = local / duration
                let blend = TransitionEvaluator.blend(kind: transition.kind, progress: progress)
                // Outgoing clip's source time keeps running past its end
                // (clamped to its out-point) so the crossfade has a frame.
                // Render alpha for the outgoing clip: a dissolve crossfades
                // over an opaque outgoing frame (result = (1-p)*A + p*B),
                // while fade-style kinds genuinely fade the outgoing clip
                // out toward the dip colour.
                let fromSource = fromClip.sourceTime(at: min(t, fromClip.endSeconds - 1e-6))
                let outgoingRenderOpacity = transition.kind == .dissolve ? 1.0 : blend.fromOpacity
                transitionState = SceneTransitionState(
                    kind: transition.kind,
                    blend: blend,
                    otherMediaId: mediaIdForClip(fromClip, localTime: t - fromClip.startSeconds),
                    otherSourceTime: fromSource,
                    otherRect: frameRect(for: fromClip, at: min(t, fromClip.endSeconds - 1e-6)),
                    otherOpacity: outgoingRenderOpacity,
                    otherColor: fromClip.color)
                opacity = blend.toOpacity
            }
        }

        return SceneLayer(
            clipId: clip.id,
            mediaId: mediaId,
            sourceTimeSeconds: sourceTime,
            rect: rect,
            rotationDegrees: rotation,
            opacity: opacity,
            zIndex: zIndex,
            visible: true,
            transition: transitionState,
            adjustment: nil,
            color: clip.color,
            camera: cameraState,
            fromCompound: fromCompound,
            cropRect: cropRect,
            clone: clone)
    }

    /// Compound clip: the child timeline is evaluated at the child-local
    /// time and its layers are flattened into the parent clip's rect.
    /// The returned layer represents the compound as one drawable unit
    /// (the renderer draws the child scene into this rect).
    private static func compoundLayer(
        clip: S2Clip, compound: CompoundRef, in document: TimelineDocument,
        at t: Double, zIndex: Int
    ) -> SceneLayer {
        let childTime = clip.sourceTime(at: t)
        let childScene = evaluate(compound.child, at: childTime)
        // The compound layer carries the child's first video layer media
        // (or nil for a child with no video at this time); the renderer
        // uses `compoundScene` via the scene cache — here we encode the
        // child scene's layer count into the rect-independent fields and
        // keep the child scene reachable through the clip id.
        _ = childScene
        return SceneLayer(
            clipId: clip.id,
            mediaId: childScene.layers.first?.mediaId,
            sourceTimeSeconds: childTime,
            rect: frameRect(for: clip, at: t),
            rotationDegrees: clip.keyframeValue(.rotation, at: t),
            opacity: clip.keyframeValue(.opacity, at: t),
            zIndex: zIndex,
            visible: true,
            transition: nil,
            adjustment: nil,
            color: clip.color,
            camera: nil,
            fromCompound: true)
    }

    /// Evaluates a compound clip's child scene at parent time `t`, with
    /// child layers transformed into the parent clip's frame rect.
    /// Used by the renderer to draw compound content.
    public static func evaluateCompound(
        _ clip: S2Clip, in document: TimelineDocument, at t: Double
    ) -> FrameScene? {
        guard let compound = clip.compound else { return nil }
        let childTime = clip.sourceTime(at: t)
        var childScene = evaluate(compound.child, at: childTime)
        let parentRect = frameRect(for: clip, at: t)
        for i in childScene.layers.indices {
            let childRect = childScene.layers[i].rect
            childScene.layers[i].rect = CGRect(
                x: parentRect.minX + childRect.minX * parentRect.width,
                y: parentRect.minY + childRect.minY * parentRect.height,
                width: childRect.width * parentRect.width,
                height: childRect.height * parentRect.height)
            childScene.layers[i].fromCompound = true
            // The parent transform already moved the rect; a child 3D warp
            // would double-apply, so clear child perspective corners here.
            if var cam = childScene.layers[i].camera {
                cam.corners = nil
                childScene.layers[i].camera = cam
            }
        }
        return childScene
    }

    private static func mediaIdForClip(_ clip: S2Clip, localTime: Double) -> UUID? {
        if let multicam = clip.multicam {
            return multicam.activeMediaId(at: localTime)
        }
        return clip.activeMediaId
    }

    private static func audioLayerForClip(_ clip: S2Clip, in document: TimelineDocument, at t: Double) -> SceneAudioLayer {
        let track = document.track(at: clip.track)
        // J/L: the audio source time follows the audio window, not the video window.
        let local = t - clip.startSeconds
        let audioSpan = max(0, clip.effectiveAudioOut - clip.effectiveAudioIn)
        let videoSpan = max(0, clip.outSeconds - clip.inSeconds)
        let fraction = videoSpan > 0 ? (clip.sourceTime(at: t) - clip.inSeconds) / videoSpan : 0
        let audioSource = clip.effectiveAudioIn + fraction * audioSpan
        _ = local
        return SceneAudioLayer(
            clipId: clip.id,
            role: clip.role,
            muted: track?.muted ?? false,
            gainDb: 0,
            sourceTimeSeconds: audioSource)
    }

    /// Frame rect from keyframes: centre (positionX, positionY), uniform
    /// scale, in normalized canvas coords.
    public static func frameRect(for clip: S2Clip, at t: Double) -> CGRect {
        let cx = clip.keyframeValue(.positionX, at: t)
        let cy = clip.keyframeValue(.positionY, at: t)
        let scale = max(0.01, clip.keyframeValue(.scale, at: t))
        // Aspect: the clip fills the canvas; scale shrinks/grows around centre.
        let width = scale
        let height = scale
        return CGRect(x: cx - width / 2, y: cy - height / 2, width: width, height: height)
    }

    private static func mergeAdjustments(_ list: [AdjustmentParams]) -> AdjustmentParams {
        var brightness = 0.0
        var contrast = 1.0
        var saturation = 1.0
        for params in list {
            brightness += params.brightness
            contrast *= params.contrast
            saturation *= params.saturation
        }
        return AdjustmentParams(
            brightness: min(1, max(-1, brightness)),
            contrast: contrast,
            saturation: saturation)
    }
}
