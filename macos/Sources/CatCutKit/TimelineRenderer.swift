import CoreGraphics
import CoreImage
import Foundation
import Metal

// MARK: - Shared render path (S2)
//
// ONE render path serves preview AND export: both evaluate the timeline
// to a FrameScene and composite it here. Preview decodes from proxies
// (S1 ProxyManager), export re-links to originals; the compositor is the
// same code either way, so preview/export pixel consistency is structural,
// not a hope. The compositor tries Metal first (textured quads) and falls
// back to CoreGraphics software compositing when there is no Metal device
// or any Metal step fails; `RenderedFrame.pathUsed` always says which
// path produced the pixels. Runner VMs have no GPU, so CI exercises the
// software path and the Metal-attempt path (with fallback) — never a
// claim of hardware decode/render verification.

public enum RenderPath: String, Equatable {
    case metal
    case softwareCoreGraphics
}

public struct RenderedFrame {
    public var image: CGImage?
    /// Which path actually produced `image`.
    public var pathUsed: RenderPath
    /// Non-fatal problems (missing media, decode failure, Metal fallback).
    public var errors: [String]
}

/// Synchronous frame provider for the compositor. The preview/export
/// entry points decode the needed frames first (async, via S1
/// VideoDecoder) and hand the compositor a snapshot provider.
public protocol FrameSourceProvider {
    func frameImage(mediaId: UUID, at sourceTime: Double, maxDimension: Int) -> CGImage?
}

/// In-memory snapshot provider backed by already-decoded images.
public final class SnapshotFrameSource: FrameSourceProvider {
    private var images: [UUID: CGImage]

    public init(images: [UUID: CGImage]) {
        self.images = images
    }

    public func frameImage(mediaId: UUID, at sourceTime: Double, maxDimension: Int) -> CGImage? {
        images[mediaId]
    }
}

/// S7: time-aware wrapper. The snapshot provider serves one frame per
/// media id; clone lanes and Morph Cut need *different* frames of the
/// same media at different source times. Callers that decoded those
/// frames (TimelineRenderer.render) register them here by exact source
/// time; anything else falls through to the base provider.
public final class TimeAwareFrameSource: FrameSourceProvider {
    private let base: FrameSourceProvider
    private let overrides: [UUID: [Double: CGImage]]

    public init(base: FrameSourceProvider, overrides: [UUID: [Double: CGImage]]) {
        self.base = base
        self.overrides = overrides
    }

    public func frameImage(mediaId: UUID, at sourceTime: Double, maxDimension: Int) -> CGImage? {
        if let byTime = overrides[mediaId] {
            for (time, image) in byTime where abs(time - sourceTime) < 1e-6 {
                return image
            }
        }
        return base.frameImage(mediaId: mediaId, at: sourceTime, maxDimension: maxDimension)
    }
}

public enum SharedRenderPath {

    /// Renders one evaluated scene. Tries Metal, falls back to software.
    /// S3: adjustment layers (brightness/contrast/saturation) and the
    /// cursor overlay are applied ONCE here, after compositing, so both
    /// paths produce the same pixels. Per-layer S3 work (grade/keying/
    /// mask/beauty/3D) runs in the shared S3LayerPrepass inside each
    /// compositor, before the layer is drawn.
    public static func render(
        scene: FrameScene,
        canvasSize: CGSize,
        frameSource: FrameSourceProvider,
        preferMetal: Bool = true,
        cursor: CursorOverlay? = nil
    ) -> RenderedFrame {
        var errors: [String] = []
        // S7: clone — compose each clone layer's lanes (same media at
        // different source times) once, then serve the composite to
        // whichever compositor runs.
        var effectiveSource: FrameSourceProvider = frameSource
        var composites: [UUID: CGImage] = [:]
        for layer in scene.layers where layer.clone != nil {
            guard let mediaId = layer.mediaId, let clone = layer.clone,
                  composites[mediaId] == nil else { continue }
            do {
                var lanes: [[UInt8]] = []
                var laneWidth = 0
                var laneHeight = 0
                for offset in clone.offsets {
                    guard let laneImage = frameSource.frameImage(
                        mediaId: mediaId, at: clone.baseSourceTime + offset,
                        maxDimension: Int(max(canvasSize.width, canvasSize.height))),
                          let rgba = ColorRender.rgbaBytes(of: laneImage) else {
                        throw AIAutomationError.invalidCloneOffsets(
                            "clone lane frame unavailable at source time \(clone.baseSourceTime + offset)s")
                    }
                    lanes.append(rgba.bytes)
                    laneWidth = rgba.width
                    laneHeight = rgba.height
                }
                let composed = try CloneEffect.compose(lanes: lanes, width: laneWidth, height: laneHeight)
                guard let cg = ColorRender.cgImage(fromRGBA: composed, width: laneWidth, height: laneHeight) else {
                    throw AIAutomationError.invalidCloneOffsets("clone composite could not be encoded")
                }
                composites[mediaId] = cg
            } catch {
                errors.append("Clone composite failed (\(error.localizedDescription)); showing the un-composited frame.")
            }
        }
        if !composites.isEmpty {
            effectiveSource = CloneCompositingFrameSource(base: frameSource, composites: composites)
        }
        var image: CGImage?
        var path: RenderPath
        if preferMetal, let metal = MetalTimelineRenderer() {
            do {
                image = try metal.render(scene: scene, canvasSize: canvasSize, frameSource: effectiveSource)
                path = .metal
            } catch {
                errors.append("Metal render failed (\(error.localizedDescription)); fell back to software compositing.")
                image = SoftwareTimelineRenderer.render(scene: scene, canvasSize: canvasSize, frameSource: effectiveSource)
                path = .softwareCoreGraphics
            }
        } else if preferMetal {
            errors.append("No Metal device available; using software compositing.")
            image = SoftwareTimelineRenderer.render(scene: scene, canvasSize: canvasSize, frameSource: effectiveSource)
            path = .softwareCoreGraphics
        } else {
            image = SoftwareTimelineRenderer.render(scene: scene, canvasSize: canvasSize, frameSource: effectiveSource)
            path = .softwareCoreGraphics
        }
        // S7: Morph Cut — blend the composited frame between the last
        // frame before the cut and the first frame after the morph
        // window. Both side frames are fetched through the original
        // frame source (not the clone wrapper).
        if let morph = scene.morph, let base = image {
            if let blended = morphFrame(
                morph: morph, frameSource: frameSource, canvasSize: canvasSize) {
                image = blended
            } else {
                errors.append("Morph Cut frames unavailable; showing the hard cut.")
            }
        }
        image = ColorPostProcess.process(
            image: image, adjustments: scene.activeAdjustments,
            cursor: cursor, canvasSize: canvasSize)
        return RenderedFrame(image: image, pathUsed: path, errors: errors)
    }

    /// Crops a decoded frame to a normalized source rect (top-left
    /// origin). Shared by both compositors so a reframe crop is
    /// identical in preview and export.
    static func croppedImage(_ image: CGImage, to normalized: CGRect) -> CGImage? {
        let px = CGRect(
            x: normalized.minX * CGFloat(image.width),
            y: normalized.minY * CGFloat(image.height),
            width: normalized.width * CGFloat(image.width),
            height: normalized.height * CGFloat(image.height))
        let clamped = px.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard clamped.width >= 1, clamped.height >= 1 else { return nil }
        return image.cropping(to: clamped)
    }

    /// Scales an image to the canvas size (no-op when already exact).
    static func scaledToCanvas(_ image: CGImage, canvasSize: CGSize) -> CGImage? {
        let width = max(1, Int(canvasSize.width))
        let height = max(1, Int(canvasSize.height))
        guard image.width != width || image.height != height else { return image }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Interpolated Morph Cut frame at `morph.alpha` between the
    /// before/after side frames, at canvas size.
    private static func morphFrame(
        morph: MorphTransition,
        frameSource: FrameSourceProvider, canvasSize: CGSize
    ) -> CGImage? {
        let maxDimension = Int(max(canvasSize.width, canvasSize.height))
        guard let beforeImage = frameSource.frameImage(
                mediaId: morph.mediaId, at: morph.beforeSourceTime, maxDimension: maxDimension),
              let afterImage = frameSource.frameImage(
                mediaId: morph.mediaId, at: morph.afterSourceTime, maxDimension: maxDimension),
              let before = scaledToCanvas(beforeImage, canvasSize: canvasSize),
              let after = scaledToCanvas(afterImage, canvasSize: canvasSize),
              let beforeRGBA = ColorRender.rgbaBytes(of: before),
              let afterRGBA = ColorRender.rgbaBytes(of: after),
              beforeRGBA.width == afterRGBA.width, beforeRGBA.height == afterRGBA.height
        else { return nil }
        let blended = FrameInterpolator.interpolate(
            a: beforeRGBA.bytes, b: afterRGBA.bytes,
            width: beforeRGBA.width, height: beforeRGBA.height, alpha: morph.alpha)
        return ColorRender.cgImage(fromRGBA: blended, width: beforeRGBA.width, height: beforeRGBA.height)
    }
}

/// Serves a pre-composed clone image whenever a clone layer's media is
/// requested, falling through to the base provider otherwise.
private final class CloneCompositingFrameSource: FrameSourceProvider {
    private let base: FrameSourceProvider
    private let composites: [UUID: CGImage]

    init(base: FrameSourceProvider, composites: [UUID: CGImage]) {
        self.base = base
        self.composites = composites
    }

    func frameImage(mediaId: UUID, at sourceTime: Double, maxDimension: Int) -> CGImage? {
        if let composite = composites[mediaId] { return composite }
        return base.frameImage(mediaId: mediaId, at: sourceTime, maxDimension: maxDimension)
    }
}

// MARK: - Software compositor (CoreGraphics, deterministic)

public enum SoftwareTimelineRenderer {

    public static func render(
        scene: FrameScene,
        canvasSize: CGSize,
        frameSource: FrameSourceProvider
    ) -> CGImage? {
        let width = max(1, Int(canvasSize.width))
        let height = max(1, Int(canvasSize.height))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue)
        else { return nil }
        // Background.
        context.setFillColor(CGColor(
            red: scene.backgroundColor.r, green: scene.backgroundColor.g,
            blue: scene.backgroundColor.b, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // No flip: a raw CGBitmapContext's memory is bottom-row-first, and
        // CGContext.draw places a CGImage's first row at the rect's bottom
        // edge, so drawing unflipped keeps the image upright in the
        // returned CGImage (verified against the Metal path, which is
        // independently correct — see TimelineTests
        // testRenderOrientationTopRedBottomBlue). All rects below are
        // therefore y-up pixel rects (see pixelRect).

        for layer in scene.layers where layer.visible {
            drawLayer(layer, scene: scene, in: context, canvasSize: canvasSize, frameSource: frameSource)
        }
        // S3: adjustments are applied once in SharedRenderPath (post-pass),
        // not here — otherwise the Metal and software paths would diverge.
        return context.makeImage()
    }

    private static func drawLayer(
        _ layer: SceneLayer,
        scene: FrameScene,
        in context: CGContext,
        canvasSize: CGSize,
        frameSource: FrameSourceProvider
    ) {
        // Compound: draw the flattened child scene inside this layer's rect.
        if layer.fromCompound, let childScene = scene.compoundScenes[layer.clipId] {
            context.saveGState()
            context.setAlpha(CGFloat(layer.opacity))
            for child in childScene.layers where child.visible {
                drawLayer(child, scene: childScene, in: context, canvasSize: canvasSize, frameSource: frameSource)
            }
            context.restoreGState()
            return
        }
        guard let mediaId = layer.mediaId,
              var image = frameSource.frameImage(mediaId: mediaId, at: layer.sourceTimeSeconds, maxDimension: Int(max(canvasSize.width, canvasSize.height)))
        else { return }
        // S3 shared pre-pass (grade/keying/mask/beauty/3D): same pixels
        // the Metal path produces.
        image = S3LayerPrepass.process(image: image, layer: layer, canvasSize: canvasSize)
        // S7: reframe crop — crop the source frame before drawing, so
        // both compositors show the same window.
        if let crop = layer.cropRect, let cropped = SharedRenderPath.croppedImage(image, to: crop) {
            image = cropped
        }

        let rect = pixelRect(layer.rect, canvasSize: canvasSize)
        if let transition = layer.transition {
            drawTransitionedLayer(
                image: image, layer: layer, transition: transition,
                in: context, canvasSize: canvasSize, frameSource: frameSource)
            return
        }
        context.saveGState()
        drawImage(image, in: rect, rotationDegrees: layer.rotationDegrees, alpha: CGFloat(layer.opacity), context: context)
        context.restoreGState()
    }

    /// Fetches the outgoing clip's frame and applies its own S3 colour
    /// pre-pass, so a grade survives while the clip is visible mid-transition.
    private static func transitionOtherImage(
        transition: SceneTransitionState,
        canvasSize: CGSize,
        frameSource: FrameSourceProvider
    ) -> CGImage? {
        guard let otherId = transition.otherMediaId,
              let image = frameSource.frameImage(mediaId: otherId, at: transition.otherSourceTime, maxDimension: Int(max(canvasSize.width, canvasSize.height))) else {
            return nil
        }
        guard let otherColor = transition.otherColor else { return image }
        let temp = SceneLayer(
            clipId: UUID(), mediaId: otherId, sourceTimeSeconds: transition.otherSourceTime,
            rect: transition.otherRect, rotationDegrees: 0, opacity: 1, zIndex: 0, visible: true,
            transition: nil, adjustment: nil, color: otherColor, camera: nil, fromCompound: false)
        return S3LayerPrepass.process(image: image, layer: temp, canvasSize: canvasSize)
    }

    private static func drawTransitionedLayer(
        image: CGImage,
        layer: SceneLayer,
        transition: SceneTransitionState,
        in context: CGContext,
        canvasSize: CGSize,
        frameSource: FrameSourceProvider
    ) {
        let rect = pixelRect(layer.rect, canvasSize: canvasSize)
        let otherRect = pixelRect(transition.otherRect, canvasSize: canvasSize)
        let blend = transition.blend
        switch transition.kind {
        case .dissolve:
            if let otherImage = transitionOtherImage(transition: transition, canvasSize: canvasSize, frameSource: frameSource) {
                context.saveGState()
                drawImage(otherImage, in: otherRect, rotationDegrees: 0, alpha: CGFloat(transition.otherOpacity), context: context)
                context.restoreGState()
            }
            context.saveGState()
            drawImage(image, in: rect, rotationDegrees: layer.rotationDegrees, alpha: CGFloat(layer.opacity), context: context)
            context.restoreGState()
        case .wipeLeft, .wipeRight:
            if let otherImage = transitionOtherImage(transition: transition, canvasSize: canvasSize, frameSource: frameSource) {
                context.saveGState()
                drawImage(otherImage, in: otherRect, rotationDegrees: 0, alpha: 1, context: context)
                context.restoreGState()
            }
            context.saveGState()
            let clipRect: CGRect
            if transition.kind == .wipeLeft {
                clipRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width * CGFloat(blend.progress), height: rect.height)
            } else {
                clipRect = CGRect(x: rect.maxX - rect.width * CGFloat(blend.progress), y: rect.minY, width: rect.width * CGFloat(blend.progress), height: rect.height)
            }
            context.clip(to: clipRect)
            drawImage(image, in: rect, rotationDegrees: 0, alpha: CGFloat(layer.opacity), context: context)
            context.restoreGState()
        case .slide:
            if let otherImage = transitionOtherImage(transition: transition, canvasSize: canvasSize, frameSource: frameSource) {
                context.saveGState()
                drawImage(otherImage, in: otherRect, rotationDegrees: 0, alpha: 1, context: context)
                context.restoreGState()
            }
            context.saveGState()
            let offset = rect.width * CGFloat(1 - blend.progress)
            let slidRect = rect.offsetBy(dx: offset, dy: 0)
            drawImage(image, in: slidRect, rotationDegrees: 0, alpha: CGFloat(layer.opacity), context: context)
            context.restoreGState()
        case .circleOpen:
            if let otherImage = transitionOtherImage(transition: transition, canvasSize: canvasSize, frameSource: frameSource) {
                context.saveGState()
                drawImage(otherImage, in: otherRect, rotationDegrees: 0, alpha: 1, context: context)
                context.restoreGState()
            }
            context.saveGState()
            let maxRadius = 0.75 * max(rect.width, rect.height)
            let radius = CGFloat(blend.progress) * maxRadius
            let circle = CGPath(
                ellipseIn: CGRect(
                    x: rect.midX - radius, y: rect.midY - radius,
                    width: radius * 2, height: radius * 2),
                transform: nil)
            context.addPath(circle)
            context.clip()
            drawImage(image, in: rect, rotationDegrees: 0, alpha: CGFloat(layer.opacity), context: context)
            context.restoreGState()
        case .fade, .fadeToBlack, .fadeToWhite:
            let dip = blend.dipColor ?? (r: 0, g: 0, b: 0)
            if let otherImage = transitionOtherImage(transition: transition, canvasSize: canvasSize, frameSource: frameSource) {
                context.saveGState()
                drawImage(otherImage, in: otherRect, rotationDegrees: 0, alpha: CGFloat(transition.otherOpacity), context: context)
                context.restoreGState()
            }
            if blend.dipOpacity > 0 {
                context.saveGState()
                context.setFillColor(CGColor(red: dip.r, green: dip.g, blue: dip.b, alpha: CGFloat(blend.dipOpacity)))
                context.fill(rect)
                context.restoreGState()
            }
            context.saveGState()
            drawImage(image, in: rect, rotationDegrees: layer.rotationDegrees, alpha: CGFloat(layer.opacity), context: context)
            context.restoreGState()
        }
    }

    /// Draws an image into a y-up pixel rect with a clockwise rotation
    /// about the rect centre and an alpha. (No flip: see render().)
    private static func drawImage(_ image: CGImage, in rect: CGRect, rotationDegrees: Double, alpha: CGFloat, context: CGContext) {
        context.saveGState()
        context.setAlpha(alpha)
        context.translateBy(x: rect.midX, y: rect.midY)
        context.rotate(by: CGFloat(-rotationDegrees * Double.pi / 180.0))
        context.draw(image, in: CGRect(x: -rect.width / 2, y: -rect.height / 2, width: rect.width, height: rect.height))
        context.restoreGState()
    }

    /// Normalized (top-left origin) rect -> y-up pixel rect.
    private static func pixelRect(_ normalized: CGRect, canvasSize: CGSize) -> CGRect {
        CGRect(
            x: normalized.minX * canvasSize.width,
            y: (1 - normalized.minY - normalized.height) * canvasSize.height,
            width: normalized.width * canvasSize.width,
            height: normalized.height * canvasSize.height)
    }
}

// MARK: - Metal compositor (textured quads; falls back to software)

/// Metal render path for the shared compositor. Returns nil from init when
/// no Metal device exists (runner VMs). Any runtime failure throws and the
/// caller falls back to the software path — never a crash, never a lie
/// about which path produced the pixels.
public final class MetalTimelineRenderer {
    private let device: MTLDevice
    private let pipelineState: MTLRenderPipelineState
    private let commandQueue: MTLCommandQueue
    private let sampler: MTLSamplerState

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };
    struct DrawUniforms {
        float opacity;
        int effectKind;
        float effectProgress;
        int useTexture;
        float4 solidColor;
        float aspect;
    };
    vertex VertexOut vertexMain(
        uint vertexID [[vertex_id]],
        constant float4 *positions [[buffer(0)]],
        constant float2 *texCoords [[buffer(1)]]) {
        VertexOut out;
        out.position = positions[vertexID];
        out.texCoord = texCoords[vertexID];
        return out;
    }
    fragment float4 fragmentMain(
        VertexOut in [[stage_in]],
        texture2d<float> tex [[texture(0)]],
        constant DrawUniforms &u [[buffer(0)]],
        sampler s [[sampler(0)]]) {
        if (u.useTexture == 0) {
            return float4(u.solidColor.rgb, u.solidColor.a * u.opacity);
        }
        float2 uv = in.texCoord;
        if (u.effectKind == 1 && uv.x > u.effectProgress) { discard_fragment(); }
        if (u.effectKind == 2 && uv.x < 1.0 - u.effectProgress) { discard_fragment(); }
        if (u.effectKind == 3) {
            float2 d = float2((uv.x - 0.5) * u.aspect, uv.y - 0.5);
            if (length(d) > u.effectProgress * 0.75 * max(u.aspect, 1.0)) { discard_fragment(); }
        }
        float4 c = tex.sample(s, uv);
        c.a *= u.opacity;
        return c;
    }
    """

    /// Effect kinds for the fragment shader: 0 none, 1 wipe left,
    /// 2 wipe right, 3 circle open. Fade dips are solid overlay quads.
    private struct DrawUniforms {
        var opacity: Float
        var effectKind: Int32
        var effectProgress: Float
        var useTexture: Int32
        var solidColor: SIMD4<Float>
        /// Canvas aspect (width/height): makes the circle-open radius
        /// match the software path (radius = progress * 0.75 *
        /// max(width, height) pixels).
        var aspect: Float
    }

    public init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            guard let vertex = library.makeFunction(name: "vertexMain"),
                  let fragment = library.makeFunction(name: "fragmentMain") else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.colorAttachments[0].isBlendingEnabled = true
            descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
            let samplerDescriptor = MTLSamplerDescriptor()
            samplerDescriptor.minFilter = .linear
            samplerDescriptor.magFilter = .linear
            samplerDescriptor.sAddressMode = .clampToEdge
            samplerDescriptor.tAddressMode = .clampToEdge
            guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
            self.sampler = sampler
        } catch {
            return nil
        }
        self.device = device
        self.commandQueue = queue
    }

    public func render(
        scene: FrameScene,
        canvasSize: CGSize,
        frameSource: FrameSourceProvider
    ) throws -> CGImage {
        let width = max(1, Int(canvasSize.width))
        let height = max(1, Int(canvasSize.height))
        let targetDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        targetDescriptor.usage = [.renderTarget, .shaderRead]
        targetDescriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: targetDescriptor),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw RenderError.metalUnavailable
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: scene.backgroundColor.r, green: scene.backgroundColor.g,
            blue: scene.backgroundColor.b, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw RenderError.metalUnavailable
        }
        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentSamplerState(sampler, index: 0)
        for layer in scene.layers where layer.visible {
            try drawLayer(layer, scene: scene, encoder: encoder, canvasSize: canvasSize, frameSource: frameSource)
        }
        // S3: adjustments are applied once in SharedRenderPath (post-pass).
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard let image = readback(texture: target, width: width, height: height) else {
            throw RenderError.readbackFailed
        }
        return image
    }

    private func drawLayer(
        _ layer: SceneLayer,
        scene: FrameScene,
        encoder: MTLRenderCommandEncoder,
        canvasSize: CGSize,
        frameSource: FrameSourceProvider
    ) throws {
        if layer.fromCompound, let childScene = scene.compoundScenes[layer.clipId] {
            for child in childScene.layers where child.visible {
                try drawLayer(child, scene: childScene, encoder: encoder, canvasSize: canvasSize, frameSource: frameSource)
            }
            return
        }
        guard let mediaId = layer.mediaId,
              var image = frameSource.frameImage(mediaId: mediaId, at: layer.sourceTimeSeconds, maxDimension: Int(max(canvasSize.width, canvasSize.height)))
        else { return }
        // S3 shared pre-pass (grade/keying/mask/beauty/3D): same pixels
        // the software path produces.
        image = S3LayerPrepass.process(image: image, layer: layer, canvasSize: canvasSize)
        // S7: reframe crop (see the software compositor's twin).
        if let crop = layer.cropRect, let cropped = SharedRenderPath.croppedImage(image, to: crop) {
            image = cropped
        }
        guard let texture = texture(for: image) else { return }

        if let transition = layer.transition {
            try drawTransitionedLayer(
                incomingTexture: texture, layer: layer, transition: transition,
                encoder: encoder, canvasSize: canvasSize, frameSource: frameSource)
            return
        }
        drawTexturedQuad(
            texture: texture, rect: layer.rect, rotationDegrees: layer.rotationDegrees,
            opacity: Float(layer.opacity), effectKind: 0, effectProgress: 0,
            encoder: encoder, canvasSize: canvasSize)
    }

    /// Fetches the outgoing clip's texture with its own S3 colour
    /// pre-pass applied (see the software renderer's twin).
    private func transitionOtherTexture(
        transition: SceneTransitionState,
        canvasSize: CGSize,
        frameSource: FrameSourceProvider
    ) -> MTLTexture? {
        guard let otherId = transition.otherMediaId,
              var image = frameSource.frameImage(mediaId: otherId, at: transition.otherSourceTime, maxDimension: Int(max(canvasSize.width, canvasSize.height))) else {
            return nil
        }
        if let otherColor = transition.otherColor {
            let temp = SceneLayer(
                clipId: UUID(), mediaId: otherId, sourceTimeSeconds: transition.otherSourceTime,
                rect: transition.otherRect, rotationDegrees: 0, opacity: 1, zIndex: 0, visible: true,
                transition: nil, adjustment: nil, color: otherColor, camera: nil, fromCompound: false)
            image = S3LayerPrepass.process(image: image, layer: temp, canvasSize: canvasSize)
        }
        return texture(for: image)
    }

    private func drawTransitionedLayer(
        incomingTexture: MTLTexture,
        layer: SceneLayer,
        transition: SceneTransitionState,
        encoder: MTLRenderCommandEncoder,
        canvasSize: CGSize,
        frameSource: FrameSourceProvider
    ) throws {
        let blend = transition.blend
        // Outgoing clip first.
        if let otherTexture = transitionOtherTexture(transition: transition, canvasSize: canvasSize, frameSource: frameSource) {
            drawTexturedQuad(
                texture: otherTexture, rect: transition.otherRect, rotationDegrees: 0,
                opacity: Float(transition.otherOpacity), effectKind: 0, effectProgress: 0,
                encoder: encoder, canvasSize: canvasSize)
        }
        switch transition.kind {
        case .dissolve:
            drawTexturedQuad(
                texture: incomingTexture, rect: layer.rect, rotationDegrees: layer.rotationDegrees,
                opacity: Float(layer.opacity), effectKind: 0, effectProgress: 0,
                encoder: encoder, canvasSize: canvasSize)
        case .wipeLeft, .wipeRight:
            drawTexturedQuad(
                texture: incomingTexture, rect: layer.rect, rotationDegrees: 0,
                opacity: Float(layer.opacity),
                effectKind: transition.kind == .wipeLeft ? 1 : 2,
                effectProgress: Float(blend.progress),
                encoder: encoder, canvasSize: canvasSize)
        case .slide:
            var slid = layer.rect
            slid.origin.x += (1 - blend.progress) * layer.rect.width
            drawTexturedQuad(
                texture: incomingTexture, rect: slid, rotationDegrees: 0,
                opacity: Float(layer.opacity), effectKind: 0, effectProgress: 0,
                encoder: encoder, canvasSize: canvasSize)
        case .circleOpen:
            drawTexturedQuad(
                texture: incomingTexture, rect: layer.rect, rotationDegrees: 0,
                opacity: Float(layer.opacity), effectKind: 3,
                effectProgress: Float(blend.progress),
                encoder: encoder, canvasSize: canvasSize)
        case .fade, .fadeToBlack, .fadeToWhite:
            if blend.dipOpacity > 0, let dip = blend.dipColor {
                drawSolidQuad(
                    color: SIMD4<Float>(Float(dip.r), Float(dip.g), Float(dip.b), Float(blend.dipOpacity)),
                    rect: layer.rect, encoder: encoder, canvasSize: canvasSize)
            }
            drawTexturedQuad(
                texture: incomingTexture, rect: layer.rect, rotationDegrees: layer.rotationDegrees,
                opacity: Float(layer.opacity), effectKind: 0, effectProgress: 0,
                encoder: encoder, canvasSize: canvasSize)
        }
    }

    /// Draws a textured quad for a normalized rect (top-left origin).
    private func drawTexturedQuad(
        texture: MTLTexture,
        rect: CGRect,
        rotationDegrees: Double,
        opacity: Float,
        effectKind: Int32,
        effectProgress: Float,
        encoder: MTLRenderCommandEncoder,
        canvasSize: CGSize
    ) {
        let corners = quadCorners(rect: rect, rotationDegrees: rotationDegrees, canvasSize: canvasSize)
        let positions: [SIMD4<Float>] = corners.map { $0.position }
        let texCoords: [SIMD2<Float>] = corners.map { $0.texCoord }
        positions.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: positions.count * MemoryLayout<SIMD4<Float>>.stride, index: 0) }
        texCoords.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: texCoords.count * MemoryLayout<SIMD2<Float>>.stride, index: 1) }
        var uniforms = DrawUniforms(opacity: opacity, effectKind: effectKind, effectProgress: effectProgress, useTexture: 1, solidColor: SIMD4<Float>(0, 0, 0, 0), aspect: Float(canvasSize.width / max(1, canvasSize.height)))
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    private func drawSolidQuad(
        color: SIMD4<Float>,
        rect: CGRect,
        encoder: MTLRenderCommandEncoder,
        canvasSize: CGSize
    ) {
        let corners = quadCorners(rect: rect, rotationDegrees: 0, canvasSize: canvasSize)
        let positions: [SIMD4<Float>] = corners.map { $0.position }
        let texCoords: [SIMD2<Float>] = corners.map { $0.texCoord }
        positions.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: positions.count * MemoryLayout<SIMD4<Float>>.stride, index: 0) }
        texCoords.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: texCoords.count * MemoryLayout<SIMD2<Float>>.stride, index: 1) }
        var uniforms = DrawUniforms(opacity: 1, effectKind: 0, effectProgress: 0, useTexture: 0, solidColor: color, aspect: Float(canvasSize.width / max(1, canvasSize.height)))
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    /// Two triangles (6 vertices) for a rect, rotated about its centre.
    /// Position is Metal clip space; texCoord v=0 at the rect's top edge
    /// (matches the top-row-first texture upload below).
    private func quadCorners(
        rect: CGRect, rotationDegrees: Double, canvasSize: CGSize
    ) -> [(position: SIMD4<Float>, texCoord: SIMD2<Float>)] {
        let cx = rect.midX
        let cy = rect.midY
        let angle = rotationDegrees * Double.pi / 180.0
        let cosA = cos(angle)
        let sinA = sin(angle)
        func corner(nx: Double, ny: Double) -> (position: SIMD4<Float>, texCoord: SIMD2<Float>) {
            let dx = nx - cx
            let dy = ny - cy
            let rx = cx + dx * cosA - dy * sinA
            let ry = cy + dx * sinA + dy * cosA
            let clipX = Float(rx * 2 - 1)
            let clipY = Float(1 - ry * 2)
            let u = Float((nx - rect.minX) / max(1e-9, rect.width))
            let v = Float((ny - rect.minY) / max(1e-9, rect.height))
            return (SIMD4<Float>(clipX, clipY, 0, 1), SIMD2<Float>(u, v))
        }
        let tl = corner(nx: rect.minX, ny: rect.minY)
        let tr = corner(nx: rect.maxX, ny: rect.minY)
        let bl = corner(nx: rect.minX, ny: rect.maxY)
        let br = corner(nx: rect.maxX, ny: rect.maxY)
        return [tl, bl, tr, tr, bl, br]
    }

    /// Uploads a CGImage as a BGRA texture. CGBitmapContext data is
    /// top-row-first, so texture row 0 is the image's top row.
    private func texture(for image: CGImage) -> MTLTexture? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue),
              let data = context.data
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0, withBytes: data, bytesPerRow: width * 4)
        return texture
    }


    private func readback(texture: MTLTexture, width: Int, height: Int) -> CGImage? {
        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        guard let raw = malloc(byteCount) else { return nil }
        texture.getBytes(raw, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        // Copy into a Data so the CGImage owns its pixels (the malloc'd
        // buffer is freed here; the image must not reference it).
        let data = Data(bytes: raw, count: byteCount)
        free(raw)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

public enum RenderError: Error, LocalizedError {
    case metalUnavailable
    case readbackFailed

    public var errorDescription: String? {
        switch self {
        case .metalUnavailable: return "Metal device or command encoder unavailable."
        case .readbackFailed: return "Reading pixels back from the Metal render target failed."
        }
    }
}

// MARK: - Preview / export entry points (shared path, different sources)

public enum TimelineRenderer {

    /// Renders one frame of the document at `time`. Preview decodes from
    /// proxies (hard error when a proxy is missing — the layer is skipped
    /// and the failure recorded); export re-links to originals.
    public static func preview(
        document: TimelineDocument,
        at time: Double,
        canvasSize: CGSize,
        mediaItems: [UUID: MediaItem],
        proxyManager: ProxyManager,
        cacheDir: URL,
        preferMetal: Bool = true
    ) async -> RenderedFrame {
        await render(
            document: document, at: time, canvasSize: canvasSize,
            mediaItems: mediaItems, useProxy: true,
            proxyManager: proxyManager, cacheDir: cacheDir, preferMetal: preferMetal)
    }

    public static func export(
        document: TimelineDocument,
        at time: Double,
        canvasSize: CGSize,
        mediaItems: [UUID: MediaItem],
        proxyManager: ProxyManager,
        cacheDir: URL,
        preferMetal: Bool = true
    ) async -> RenderedFrame {
        await render(
            document: document, at: time, canvasSize: canvasSize,
            mediaItems: mediaItems, useProxy: false,
            proxyManager: proxyManager, cacheDir: cacheDir, preferMetal: preferMetal)
    }

    private static func render(
        document: TimelineDocument,
        at time: Double,
        canvasSize: CGSize,
        mediaItems: [UUID: MediaItem],
        useProxy: Bool,
        proxyManager: ProxyManager,
        cacheDir: URL,
        preferMetal: Bool
    ) async -> RenderedFrame {
        let scene = FrameEvaluator.evaluate(document, at: time)
        // S3: cursor overlay for this frame (nil when no cursor track or
        // when the cursor is hidden at this time).
        var cursorOverlay: CursorOverlay? = nil
        if let track = document.cursorTrack,
           let position = track.position(at: time),
           track.isVisible(at: time) {
            cursorOverlay = CursorOverlay(
                position: position, style: track.style, size: track.size,
                clickActive: track.clickActive(at: time))
        }
        var errors: [String] = []
        var images: [UUID: CGImage] = [:]
        var needed: [(UUID, Double)] = []
        for layer in scene.layers {
            if let mediaId = layer.mediaId { needed.append((mediaId, layer.sourceTimeSeconds)) }
            if let otherId = layer.transition?.otherMediaId, let otherTime = layer.transition?.otherSourceTime {
                needed.append((otherId, otherTime))
            }
        }
        for childScene in scene.compoundScenes.values {
            for layer in childScene.layers {
                if let mediaId = layer.mediaId { needed.append((mediaId, layer.sourceTimeSeconds)) }
            }
        }
        let ciContext = CIContext(options: nil)
        for (mediaId, sourceTime) in needed {
            guard images[mediaId] == nil else { continue }
            guard let item = mediaItems[mediaId] else {
                errors.append("No media item for clip media \(mediaId)")
                continue
            }
            let url: URL
            // Stills have no proxy file; always use the original.
            if useProxy && item.kind != .image {
                do {
                    let status = proxyManager.status(for: mediaId)
                    url = try proxyManager.playbackURL(for: item, proxyStatus: status, preferProxy: true, cacheDir: cacheDir)
                } catch {
                    errors.append("Preview proxy unavailable for “\(item.name)”: \(error.localizedDescription)")
                    continue
                }
            } else {
                url = proxyManager.originalURL(for: item)
            }
            do {
                let decoded = try await VideoDecoder(url: url).frame(at: sourceTime)
                let ciImage = CIImage(cvPixelBuffer: decoded.pixelBuffer)
                if let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) {
                    images[mediaId] = cgImage
                } else {
                    errors.append("Could not convert decoded frame for “\(item.name)”")
                }
            } catch {
                errors.append("Decode failed for “\(item.name)” at \(sourceTime)s: \(error.localizedDescription)")
            }
        }
        // S7: time-specific frames the snapshot provider cannot serve:
        // clone lanes (same media, different source times) and Morph Cut
        // before/after frames. Decoded here and served through a
        // time-aware wrapper, so the shared path sees distinct frames
        // instead of the same base frame for every lane/time.
        var timeOverrides: [UUID: [Double: CGImage]] = [:]
        var overrideTimes: [(UUID, Double)] = []
        var overrideLayers = scene.layers
        for childScene in scene.compoundScenes.values {
            overrideLayers.append(contentsOf: childScene.layers)
        }
        for layer in overrideLayers {
            if let mediaId = layer.mediaId, let clone = layer.clone {
                for offset in clone.offsets where abs(offset) > 1e-9 {
                    overrideTimes.append((mediaId, clone.baseSourceTime + offset))
                }
            }
        }
        if let morph = scene.morph {
            overrideTimes.append((morph.mediaId, morph.beforeSourceTime))
            overrideTimes.append((morph.mediaId, morph.afterSourceTime))
        }
        for (mediaId, sourceTime) in overrideTimes {
            guard timeOverrides[mediaId]?[sourceTime] == nil else { continue }
            guard let item = mediaItems[mediaId] else {
                errors.append("No media item for clone/morph frame \(mediaId)")
                continue
            }
            let url: URL
            // Stills have no proxy file; always use the original.
            if useProxy && item.kind != .image {
                do {
                    let status = proxyManager.status(for: mediaId)
                    url = try proxyManager.playbackURL(for: item, proxyStatus: status, preferProxy: true, cacheDir: cacheDir)
                } catch {
                    errors.append("Preview proxy unavailable for clone/morph frame of “\(item.name)”: \(error.localizedDescription)")
                    continue
                }
            } else {
                url = proxyManager.originalURL(for: item)
            }
            do {
                let decoded = try await VideoDecoder(url: url).frame(at: sourceTime)
                let ciImage = CIImage(cvPixelBuffer: decoded.pixelBuffer)
                if let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) {
                    timeOverrides[mediaId, default: [:]][sourceTime] = cgImage
                } else {
                    errors.append("Could not convert clone/morph frame for “\(item.name)”")
                }
            } catch {
                errors.append("Decode failed for clone/morph frame of “\(item.name)” at \(sourceTime)s: \(error.localizedDescription)")
            }
        }
        let frameSource: FrameSourceProvider = timeOverrides.isEmpty
            ? SnapshotFrameSource(images: images)
            : TimeAwareFrameSource(base: SnapshotFrameSource(images: images), overrides: timeOverrides)
        var rendered = SharedRenderPath.render(
            scene: scene, canvasSize: canvasSize,
            frameSource: frameSource,
            preferMetal: preferMetal, cursor: cursorOverlay)
        rendered.errors = errors + rendered.errors
        return rendered
    }
}
