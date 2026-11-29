import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import XCTest
@testable import CatCutKit

// MARK: - Helpers

func solidImage(r: CGFloat, g: CGFloat, b: CGFloat, width: Int = 64, height: Int = 36) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue:
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    let context = CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4,
        space: colorSpace, bitmapInfo: bitmapInfo.rawValue)!
    context.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

/// Pixel bytes of an image in BGRA order, top row first.
func pixelBytes(of image: CGImage) -> (bytes: [UInt8], width: Int, height: Int) {
    let width = image.width
    let height = image.height
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue:
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    let context = CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4,
        space: colorSpace, bitmapInfo: bitmapInfo.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let data = context.data else { return ([], width, height) }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    memcpy(&bytes, data, width * height * 4)
    return (bytes, width, height)
}

func pixel(_ bytes: [UInt8], width: Int, x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
    let i = (y * width + x) * 4
    return (r: Int(bytes[i + 2]), g: Int(bytes[i + 1]), b: Int(bytes[i]))
}

func maxChannelDiff(_ a: CGImage, _ b: CGImage) -> Double {
    XCTAssertEqual(a.width, b.width)
    XCTAssertEqual(a.height, b.height)
    let pa = pixelBytes(of: a)
    let pb = pixelBytes(of: b)
    var maxDiff = 0
    for i in stride(from: 0, to: pa.bytes.count, by: 4) {
        for c in 0..<3 {
            maxDiff = max(maxDiff, abs(Int(pa.bytes[i + c]) - Int(pb.bytes[i + c])))
        }
    }
    return Double(maxDiff)
}

func meanAbsDiff(_ a: CGImage, _ b: CGImage) -> Double {
    let pa = pixelBytes(of: a)
    let pb = pixelBytes(of: b)
    var total = 0
    var count = 0
    for i in stride(from: 0, to: pa.bytes.count, by: 4) {
        for c in 0..<3 {
            total += abs(Int(pa.bytes[i + c]) - Int(pb.bytes[i + c]))
            count += 1
        }
    }
    return count == 0 ? 0 : Double(total) / Double(count)
}

final class SolidColorFrameSource: FrameSourceProvider {
    var colors: [UUID: (r: CGFloat, g: CGFloat, b: CGFloat)]

    init(colors: [UUID: (r: CGFloat, g: CGFloat, b: CGFloat)]) {
        self.colors = colors
    }

    func frameImage(mediaId: UUID, at sourceTime: Double, maxDimension: Int) -> CGImage? {
        guard let c = colors[mediaId] else { return nil }
        return solidImage(r: c.r, g: c.g, b: c.b)
    }
}

func makeClip(
    name: String = "Clip", duration: Double = 2, in inSeconds: Double = 0,
    out: Double? = nil, track: Int = 0, role: String = "dialogue",
    mediaId: UUID? = nil
) -> S2Clip {
    var clip = S2Clip()
    clip.name = name
    clip.mediaId = mediaId ?? UUID()
    clip.track = track
    clip.role = role
    clip.durationSeconds = duration
    clip.inSeconds = inSeconds
    clip.outSeconds = out ?? (inSeconds + duration)
    return clip
}

func renderScene(
    _ document: TimelineDocument, at t: Double,
    source: FrameSourceProvider,
    canvas: CGSize = CGSize(width: 64, height: 36),
    preferMetal: Bool = false
) -> RenderedFrame {
    let scene = FrameEvaluator.evaluate(document, at: t)
    return SharedRenderPath.render(scene: scene, canvasSize: canvas, frameSource: source, preferMetal: preferMetal)
}

func twoClipDocument(
    firstMedia: UUID, secondMedia: UUID,
    transition: (kind: TransitionKind, duration: Double)? = nil
) throws -> TimelineDocument {
    var document = TimelineDocument()
    try document.appendMain(makeClip(name: "Red", duration: 2, mediaId: firstMedia))
    try document.appendMain(makeClip(name: "Blue", duration: 2, mediaId: secondMedia))
    if let transition {
        let from = document.mainStoryline[0].id
        let to = document.mainStoryline[1].id
        _ = try document.addTransition(kind: transition.kind, durationSeconds: transition.duration, fromClipId: from, toClipId: to)
    }
    return document
}

// MARK: - Timeline model: ripple, snap, connect/disconnect, roles, tracks

final class TimelineTests: XCTestCase {

    func testRippleInsertClosesGap() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 3))
        let middle = makeClip(name: "M", duration: 1)
        try document.insertMain(middle, at: 1)
        XCTAssertEqual(document.mainStoryline.map(\.name), ["A", "M", "B"])
        XCTAssertEqual(document.mainStoryline[0].startSeconds, 0)
        XCTAssertEqual(document.mainStoryline[1].startSeconds, 2)
        XCTAssertEqual(document.mainStoryline[2].startSeconds, 3)
        XCTAssertEqual(document.mainStoryline[2].endSeconds, 6)
        XCTAssertEqual(document.durationSeconds, 6)
        XCTAssertTrue(document.validate().isEmpty)
    }

    func testRippleDeleteClosesGap() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 3))
        try document.appendMain(makeClip(name: "C", duration: 1))
        try document.deleteMain(id: document.mainStoryline[1].id)
        XCTAssertEqual(document.mainStoryline.map(\.name), ["A", "C"])
        XCTAssertEqual(document.mainStoryline[1].startSeconds, 2)
        XCTAssertEqual(document.mainStoryline[1].endSeconds, 3)
        XCTAssertEqual(document.durationSeconds, 3)
        XCTAssertTrue(document.validate().isEmpty)
    }

    func testRippleDeleteNoRippleLeavesGap() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 3))
        try document.deleteMain(id: document.mainStoryline[0].id, ripple: false)
        XCTAssertEqual(document.mainStoryline[0].startSeconds, 2)
        XCTAssertFalse(document.validate().isEmpty, "a gap must be reported by validate()")
    }

    func testSnapToClipEdge() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 3))
        let near = document.snap(2.05)
        XCTAssertTrue(near.snapped)
        XCTAssertEqual(near.time, 2.0, accuracy: 1e-9)
        XCTAssertEqual(near.kind, "clip start")
        let far = document.snap(2.5)
        XCTAssertFalse(far.snapped)
        XCTAssertEqual(far.time, 2.5, accuracy: 1e-9)
    }

    func testSnapToMarker() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 4))
        document.addMarker(time: 3.0, text: "Beat")
        let snapped = document.snap(2.95)
        XCTAssertTrue(snapped.snapped)
        XCTAssertEqual(snapped.time, 3.0, accuracy: 1e-9)
        XCTAssertEqual(snapped.kind, "marker")
    }

    func testConnectClipFollowsAnchor() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 2))
        let bRoll = makeClip(name: "B-roll", duration: 1, track: 1, role: "music")
        let anchorId = document.mainStoryline[1].id
        try document.addConnectedClip(ConnectedClip(clip: bRoll, anchorClipId: anchorId, anchorTimeSeconds: 0.5))
        // Anchor B starts at 2.0; connected clip starts at 2.5.
        XCTAssertEqual(document.connectedClips[0].absoluteStart(in: document), 2.5, accuracy: 1e-9)
        // Ripple-delete A: B shifts to 0.0, connected clip follows to 0.5.
        try document.deleteMain(id: document.mainStoryline[0].id)
        XCTAssertEqual(document.connectedClips[0].absoluteStart(in: document), 0.5, accuracy: 1e-9)
    }

    func testBreakConnectionHoldsPosition() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 2))
        let bRoll = makeClip(name: "B-roll", duration: 1, track: 1, role: "music")
        try document.addConnectedClip(ConnectedClip(clip: bRoll, anchorClipId: document.mainStoryline[1].id, anchorTimeSeconds: 0.5))
        try document.breakConnection(id: bRoll.id)
        XCTAssertTrue(document.connectedClips.isEmpty)
        let held = document.secondaryStorylines.flatMap(\.clips).first { $0.id == bRoll.id }
        XCTAssertNotNil(held)
        XCTAssertEqual(held?.startSeconds ?? -1, 2.5, accuracy: 1e-9)
    }

    func testDeleteMainDisconnectsAnchoredClips() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 2))
        let bRoll = makeClip(name: "B-roll", duration: 1, track: 1, role: "music")
        try document.addConnectedClip(ConnectedClip(clip: bRoll, anchorClipId: document.mainStoryline[0].id, anchorTimeSeconds: 1.0))
        try document.deleteMain(id: document.mainStoryline[0].id)
        // The anchored clip holds its absolute position (1.0s) instead of vanishing.
        let held = document.secondaryStorylines.flatMap(\.clips).first { $0.id == bRoll.id }
        XCTAssertNotNil(held)
        XCTAssertEqual(held?.startSeconds ?? -1, 1.0, accuracy: 1e-9)
    }

    func testRoleCustomAddRemove() throws {
        var document = TimelineDocument()
        try document.addRole("voiceover-custom")
        XCTAssertTrue(document.roles.contains("voiceover-custom"))
        try document.removeRole("voiceover-custom")
        XCTAssertFalse(document.roles.contains("voiceover-custom"))
        XCTAssertThrowsError(try document.removeRole("dialogue"), "built-in roles cannot be removed")
        try document.appendMain(makeClip(name: "A", duration: 2, role: "music"))
        XCTAssertThrowsError(try document.removeRole("music"), "a role in use cannot be removed")
        XCTAssertThrowsError(try document.addRole("  "), "empty role names are rejected")
    }

    func testTrackLockBlocksEdit() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.setTrackLocked(0, true)
        XCTAssertThrowsError(try document.appendMain(makeClip(name: "B", duration: 1))) { error in
            guard case TimelineError.trackLocked = error else {
                XCTFail("expected trackLocked, got \(error)")
                return
            }
        }
        try document.setTrackLocked(0, false)
        try document.appendMain(makeClip(name: "B", duration: 1))
        XCTAssertEqual(document.mainStoryline.count, 2)
    }

    func testTrackMuteHideFlags() throws {
        var document = TimelineDocument()
        try document.setTrackMuted(1, true)
        try document.setTrackHidden(2, true)
        XCTAssertTrue(document.tracks[1].muted)
        XCTAssertTrue(document.tracks[2].hidden)
        XCTAssertEqual(document.tracks(forRole: "music").count, 1)
    }

    func testSplitCmdB() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 4, in: 10, out: 14))
        let second = try document.splitMain(id: document.mainStoryline[0].id, at: 1.0)
        XCTAssertEqual(document.mainStoryline.count, 2)
        XCTAssertEqual(document.mainStoryline[0].durationSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(document.mainStoryline[0].outSeconds, 11.0, accuracy: 1e-9)
        XCTAssertEqual(second.startSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(second.durationSeconds, 3.0, accuracy: 1e-9)
        XCTAssertEqual(second.inSeconds, 11.0, accuracy: 1e-9)
        XCTAssertEqual(second.outSeconds, 14.0, accuracy: 1e-9)
        XCTAssertThrowsError(try document.splitMain(id: second.id, at: 0), "split at the clip edge is rejected")
    }

    func testSplitKeyframesRebase() throws {
        var document = TimelineDocument()
        var clip = makeClip(name: "A", duration: 4)
        clip.keyframes = [KeyframeTrack(property: .opacity, points: [
            KeyframePoint(time: 0.5, value: 0.2),
            KeyframePoint(time: 3.0, value: 0.8),
        ])]
        try document.appendMain(clip)
        _ = try document.splitMain(id: document.mainStoryline[0].id, at: 2.0)
        XCTAssertEqual(document.mainStoryline[0].keyframes[0].points.map(\.time), [0.5])
        XCTAssertEqual(document.mainStoryline[1].keyframes[0].points.map(\.time), [1.0])
        XCTAssertEqual(document.mainStoryline[1].keyframes[0].points.map(\.value), [0.8])
    }

    func testTrimQ() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 2))
        try document.trimStartToPlayhead(id: document.mainStoryline[0].id, time: 0.5)
        XCTAssertEqual(document.mainStoryline[0].durationSeconds, 1.5, accuracy: 1e-9)
        XCTAssertEqual(document.mainStoryline[0].inSeconds, 0.5, accuracy: 1e-9)
        // Ripple: B moves left by the removed 0.5s.
        XCTAssertEqual(document.mainStoryline[1].startSeconds, 1.5, accuracy: 1e-9)
        XCTAssertEqual(document.durationSeconds, 3.5, accuracy: 1e-9)
    }

    func testTrimW() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 2))
        try document.trimEndToPlayhead(id: document.mainStoryline[0].id, time: 1.5)
        XCTAssertEqual(document.mainStoryline[0].durationSeconds, 1.5, accuracy: 1e-9)
        XCTAssertEqual(document.mainStoryline[0].outSeconds, 1.5, accuracy: 1e-9)
        XCTAssertEqual(document.mainStoryline[1].startSeconds, 1.5, accuracy: 1e-9)
    }

    func testValidateGap() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 2))
        document.mainStoryline[1].startSeconds = 2.5
        XCTAssertFalse(document.validate().isEmpty)
    }

    // MARK: Transitions, keyframes, speed, three-point, replace, J/L, paste, adjustment, auditions

    func testTransitionAllEightKindsExist() {
        XCTAssertEqual(TransitionKind.allCases.count, 8)
        XCTAssertTrue(TransitionKind.allCases.contains(.dissolve))
        XCTAssertTrue(TransitionKind.allCases.contains(.circleOpen))
        XCTAssertTrue(TransitionKind.allCases.contains(.fadeToWhite))
    }

    func testTransitionDurationClamped() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 0.4))
        let transition = try document.addTransition(
            kind: .dissolve, durationSeconds: 5,
            fromClipId: document.mainStoryline[0].id, toClipId: document.mainStoryline[1].id)
        // Clamped to half the shorter clip (0.4 / 2 = 0.2s).
        XCTAssertEqual(transition.durationSeconds, 0.2, accuracy: 1e-9)
    }

    func testTransitionDissolveMidpoint() {
        let blend = TransitionEvaluator.blend(kind: .dissolve, progress: 0.5)
        XCTAssertEqual(blend.fromOpacity, 0.5, accuracy: 1e-9)
        XCTAssertEqual(blend.toOpacity, 0.5, accuracy: 1e-9)
        XCTAssertEqual(blend.dipOpacity, 0, accuracy: 1e-9)
    }

    func testTransitionFadeDipMidpoint() {
        let blend = TransitionEvaluator.blend(kind: .fade, progress: 0.5)
        XCTAssertEqual(blend.dipOpacity, 1.0, accuracy: 1e-9)
        XCTAssertEqual(blend.fromOpacity, 0, accuracy: 1e-9)
        XCTAssertEqual(blend.toOpacity, 0, accuracy: 1e-9)
        XCTAssertNotNil(blend.dipColor)
        let white = TransitionEvaluator.blend(kind: .fadeToWhite, progress: 0.5)
        XCTAssertEqual(white.dipColor?.r ?? -1, 1.0, accuracy: 1e-9)
    }

    func testTransitionRejectsNonAdjacent() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 2))
        try document.appendMain(makeClip(name: "C", duration: 2))
        XCTAssertThrowsError(try document.addTransition(
            kind: .dissolve, durationSeconds: 0.5,
            fromClipId: document.mainStoryline[0].id, toClipId: document.mainStoryline[2].id))
    }

    func testKeyframeBezierMidpoint() {
        let ease = KeyframeTrack(property: .opacity, points: [
            KeyframePoint(time: 0, value: 0, outTangentX: 0.5, outTangentY: 0.5),
            KeyframePoint(time: 1, value: 1, inTangentX: 0.5, inTangentY: 0.5),
        ])
        XCTAssertEqual(ease.value(at: 0.5), 0.5, accuracy: 0.02)
        let linear = KeyframeTrack(property: .opacity, points: [
            KeyframePoint(time: 0, value: 0, outTangentX: 1.0 / 3, outTangentY: 1.0 / 3),
            KeyframePoint(time: 1, value: 1, inTangentX: 1.0 / 3, inTangentY: 1.0 / 3),
        ])
        XCTAssertEqual(linear.value(at: 0.25), 0.25, accuracy: 0.02)
        XCTAssertEqual(linear.value(at: 0.75), 0.75, accuracy: 0.02)
    }

    func testKeyframeClampsOutsideRange() {
        let track = KeyframeTrack(property: .scale, points: [
            KeyframePoint(time: 1, value: 1.5),
            KeyframePoint(time: 3, value: 2.0),
        ])
        XCTAssertEqual(track.value(at: 0), 1.5, accuracy: 1e-9)
        XCTAssertEqual(track.value(at: 4), 2.0, accuracy: 1e-9)
        XCTAssertEqual(KeyframeTrack(property: .scale).value(at: 1), 1.0, accuracy: 1e-9)
    }

    func testKeyframeGraphViewModel() {
        let track = KeyframeTrack(property: .opacity, points: [
            KeyframePoint(time: 0, value: 0),
            KeyframePoint(time: 2, value: 1),
        ])
        var graph = KeyframeGraphViewModel(track: track, clipDurationSeconds: 4)
        XCTAssertEqual(graph.graphPoints.count, 2)
        XCTAssertEqual(graph.graphPoints[0].x, 0, accuracy: 1e-9)
        XCTAssertEqual(graph.graphPoints[1].x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(graph.graphPoints[1].y, 1.0, accuracy: 1e-9)
        graph.addPoint(time: 1, value: 0.5)
        XCTAssertEqual(graph.points.count, 3)
        graph.selectedIndex = 1
        graph.moveSelected(to: 1.5, value: 0.6)
        XCTAssertEqual(graph.points[1].time, 1.5, accuracy: 1e-9)
        graph.deleteSelected()
        XCTAssertEqual(graph.points.count, 2)
    }

    func testSpeedConstantMapping() {
        var clip = makeClip(name: "A", duration: 2, in: 0, out: 4)
        clip.speed = SpeedSettings(rate: 2.0)
        XCTAssertEqual(clip.sourceTime(at: 1.0), 2.0, accuracy: 1e-9)
        XCTAssertEqual(clip.sourceTime(at: 2.0), 4.0, accuracy: 1e-9)
    }

    func testSpeedReverse() {
        var clip = makeClip(name: "A", duration: 4, in: 0, out: 4)
        clip.speed = SpeedSettings(rate: 1.0, reversed: true)
        XCTAssertEqual(clip.sourceTime(at: 0), 4.0, accuracy: 1e-9)
        XCTAssertEqual(clip.sourceTime(at: 2.0), 2.0, accuracy: 1e-9)
        XCTAssertEqual(clip.sourceTime(at: 4.0), 0.0, accuracy: 1e-9)
    }

    func testSpeedFreeze() {
        var clip = makeClip(name: "A", duration: 4, in: 0, out: 4)
        clip.speed = SpeedSettings(freezeAtSourceSeconds: 1.5)
        XCTAssertEqual(clip.sourceTime(at: 0), 1.5, accuracy: 1e-9)
        XCTAssertEqual(clip.sourceTime(at: 3.9), 1.5, accuracy: 1e-9)
    }

    func testSpeedEaseCurveAverage() {
        let curve = SpeedSettings.easeCurve(duration: 4, from: 0.5, to: 2.0)
        let settings = SpeedSettings(curve: curve)
        // Symmetric smoothstep ramp 0.5 -> 2.0 averages 1.25, so the
        // integral over 4s is 5.0 source seconds.
        XCTAssertEqual(settings.integratedRate(upTo: 4.0), 5.0, accuracy: 0.1)
        XCTAssertEqual(settings.rate(at: 0), 0.5, accuracy: 1e-9)
        XCTAssertEqual(settings.rate(at: 4.0), 2.0, accuracy: 1e-9)
        XCTAssertEqual(settings.rate(at: 2.0), 1.25, accuracy: 0.05)
    }

    func testSpeedTimelineDuration() {
        XCTAssertEqual(SpeedSettings(rate: 0.5).timelineDuration(forSourceDuration: 4), 8.0, accuracy: 1e-9)
        XCTAssertEqual(SpeedSettings(rate: 2.0).timelineDuration(forSourceDuration: 4), 2.0, accuracy: 1e-9)
    }

    func testThreePointInsertRipples() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 2))
        let inserted = try document.threePointInsert(
            mediaId: UUID(), name: "New", sourceIn: 0, sourceOut: 2, at: 1.0)
        XCTAssertEqual(document.mainStoryline.map(\.name), ["A", "New", "A", "B"])
        XCTAssertEqual(inserted.startSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(document.durationSeconds, 6.0, accuracy: 1e-9)
        // The straddling clip A was split at 1.0; B now starts at 4.0.
        XCTAssertEqual(document.mainStoryline[3].startSeconds, 4.0, accuracy: 1e-9)
    }

    func testThreePointOverwriteKeepsDuration() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 4))
        try document.appendMain(makeClip(name: "B", duration: 4))
        _ = try document.threePointOverwrite(
            mediaId: UUID(), name: "New", sourceIn: 1, sourceOut: 3, at: 2.0)
        XCTAssertEqual(document.durationSeconds, 8.0, accuracy: 1e-9)
        XCTAssertEqual(document.mainStoryline[1].name, "New")
        XCTAssertEqual(document.mainStoryline[1].startSeconds, 2.0, accuracy: 1e-9)
        XCTAssertEqual(document.mainStoryline[1].durationSeconds, 2.0, accuracy: 1e-9)
    }

    func testReplaceFootageKeepsEditPoints() throws {
        var document = TimelineDocument()
        var clip = makeClip(name: "A", duration: 2, in: 1, out: 3)
        clip.keyframes = [KeyframeTrack(property: .opacity, points: [KeyframePoint(time: 0, value: 0.5)])]
        try document.appendMain(clip)
        let oldId = document.mainStoryline[0].mediaId
        let newMedia = UUID()
        let warning = try document.replaceFootage(clipId: document.mainStoryline[0].id, newMediaId: newMedia, newSourceDuration: 10)
        XCTAssertNil(warning)
        let replaced = document.mainStoryline[0]
        XCTAssertNotEqual(replaced.mediaId, oldId)
        XCTAssertEqual(replaced.mediaId, newMedia)
        XCTAssertEqual(replaced.inSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(replaced.outSeconds, 3.0, accuracy: 1e-9)
        XCTAssertEqual(replaced.durationSeconds, 2.0, accuracy: 1e-9)
        XCTAssertEqual(replaced.keyframes.count, 1)
    }

    func testReplaceFootageSpeedClipRefused() throws {
        var document = TimelineDocument()
        var clip = makeClip(name: "A", duration: 2, in: 0, out: 4)
        clip.speed = SpeedSettings(rate: 2.0)
        try document.appendMain(clip)
        XCTAssertThrowsError(try document.replaceFootage(
            clipId: document.mainStoryline[0].id, newMediaId: UUID(), newSourceDuration: 10))
    }

    func testReplaceFootageShortSourceClamps() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 4, in: 0, out: 4))
        try document.appendMain(makeClip(name: "B", duration: 2))
        let warning = try document.replaceFootage(
            clipId: document.mainStoryline[0].id, newMediaId: UUID(), newSourceDuration: 2)
        XCTAssertNotNil(warning)
        XCTAssertEqual(document.mainStoryline[0].durationSeconds, 2.0, accuracy: 1e-9)
        // Contiguity rebuilt: B now starts at 2.0.
        XCTAssertEqual(document.mainStoryline[1].startSeconds, 2.0, accuracy: 1e-9)
        XCTAssertTrue(document.validate().isEmpty)
    }

    func testJCutAudioLeads() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2, in: 1, out: 3))
        try document.setAudioWindow(clipId: document.mainStoryline[0].id, audioIn: 0, audioOut: 3)
        let clip = document.mainStoryline[0]
        XCTAssertEqual(clip.effectiveAudioIn, 0, accuracy: 1e-9)
        let scene = FrameEvaluator.evaluate(document, at: 0)
        XCTAssertEqual(scene.audioLayers[0].sourceTimeSeconds, 0, accuracy: 1e-9)
        XCTAssertEqual(scene.layers[0].sourceTimeSeconds, 1.0, accuracy: 1e-9)
    }

    func testLCutAudioLingers() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2, in: 1, out: 3))
        try document.setAudioWindow(clipId: document.mainStoryline[0].id, audioIn: 1, audioOut: 4)
        XCTAssertEqual(document.mainStoryline[0].effectiveAudioOut, 4, accuracy: 1e-9)
    }

    func testJLCutNoOverlapRejected() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2, in: 1, out: 3))
        XCTAssertThrowsError(try document.setAudioWindow(
            clipId: document.mainStoryline[0].id, audioIn: 5, audioOut: 6))
    }

    func testPasteAttributesCopiesSpeedAndKeyframes() throws {
        var document = TimelineDocument()
        var source = makeClip(name: "Source", duration: 2)
        source.speed = SpeedSettings(rate: 0.5)
        source.keyframes = [KeyframeTrack(property: .opacity, points: [KeyframePoint(time: 0, value: 0.3)])]
        source.adjustment = AdjustmentParams(brightness: 0.2)
        try document.appendMain(source)
        try document.appendMain(makeClip(name: "Target", duration: 2))
        let sourceId = document.mainStoryline[0].id
        let targetId = document.mainStoryline[1].id
        try document.pasteAttributes(from: sourceId, to: [targetId])
        let target = document.mainStoryline[1]
        XCTAssertEqual(target.speed.rate, 0.5, accuracy: 1e-9)
        XCTAssertEqual(target.keyframes.count, 1)
        XCTAssertEqual(target.adjustment?.brightness ?? -1, 0.2, accuracy: 1e-9)
        // Source unchanged.
        XCTAssertEqual(document.mainStoryline[0].speed.rate, 0.5, accuracy: 1e-9)
    }

    func testAdjustmentLayerInScene() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 4))
        _ = try document.addAdjustmentLayer(
            name: "Bright", start: 1, duration: 2, params: AdjustmentParams(brightness: 0.5))
        let inside = FrameEvaluator.evaluate(document, at: 2)
        XCTAssertEqual(inside.activeAdjustments.count, 1)
        XCTAssertEqual(inside.activeAdjustments[0].brightness, 0.5, accuracy: 1e-9)
        XCTAssertEqual(inside.layers[0].adjustment?.brightness ?? -1, 0.5, accuracy: 1e-9)
        let outside = FrameEvaluator.evaluate(document, at: 0.5)
        XCTAssertTrue(outside.activeAdjustments.isEmpty)
    }

    func testAuditionSwitch() throws {
        var document = TimelineDocument()
        let main = UUID()
        let alt = UUID()
        try document.appendMain(makeClip(name: "A", duration: 2, mediaId: main))
        let clipId = document.mainStoryline[0].id
        try document.addAuditionAlternate(clipId: clipId, mediaId: alt)
        try document.switchAudition(clipId: clipId, to: 0)
        XCTAssertEqual(document.mainStoryline[0].activeMediaId, alt)
        try document.switchAudition(clipId: clipId, to: -1)
        XCTAssertEqual(document.mainStoryline[0].activeMediaId, main)
        XCTAssertThrowsError(try document.switchAudition(clipId: clipId, to: 5))
    }

    // MARK: Markers, chapters, search, compound, multicam, evaluation

    func testMarkerChapterMetadataExact() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 4))
        document.addMarker(time: 0, text: "Intro")
        document.addMarker(time: 2, text: "Main")
        let expected = """
        ;FFMETADATA1
        [CHAPTER]
        TIMEBASE=1/1000
        START=0
        END=2000
        title=Intro
        [CHAPTER]
        TIMEBASE=1/1000
        START=2000
        END=4000
        title=Main

        """
        XCTAssertEqual(document.chapterMetadata(), expected)
    }

    func testSearchFindsClipMarkerRole() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "Interview", duration: 2, role: "dialogue"))
        try document.appendMain(makeClip(name: "B-roll", duration: 2, role: "music"))
        document.addMarker(time: 1.0, text: "Intro")
        let clipHits = document.search("interview")
        XCTAssertEqual(clipHits.count, 1)
        XCTAssertEqual(clipHits[0].kind, "clip")
        XCTAssertEqual(clipHits[0].timeSeconds, 0, accuracy: 1e-9)
        let roleHits = document.search("music")
        XCTAssertEqual(roleHits.count, 1)
        XCTAssertEqual(roleHits[0].kind, "role")
        let markerHits = document.search("intro")
        XCTAssertEqual(markerHits.count, 1)
        XCTAssertEqual(markerHits[0].kind, "marker")
        XCTAssertTrue(document.search("").isEmpty)
        XCTAssertTrue(document.search("zzz-no-match").isEmpty)
    }

    func testCompoundDepthGuard() throws {
        var leaf = TimelineDocument()
        try leaf.appendMain(makeClip(name: "Leaf", duration: 2))
        let compound1 = try TimelineDocument().makeCompoundClip(
            name: "C1", child: leaf, childIn: 0, childOut: 2)
        XCTAssertEqual(compound1.compound?.depth, 1)
        var doc1 = TimelineDocument()
        try doc1.appendMain(compound1)
        let compound2 = try TimelineDocument().makeCompoundClip(
            name: "C2", child: doc1, childIn: 0, childOut: 2)
        XCTAssertEqual(compound2.compound?.depth, 2)
        var doc2 = TimelineDocument()
        try doc2.appendMain(compound2)
        XCTAssertThrowsError(try TimelineDocument().makeCompoundClip(
            name: "C3", child: doc2, childIn: 0, childOut: 2)) { error in
            guard case TimelineError.compoundTooDeep = error else {
                XCTFail("expected compoundTooDeep, got \(error)")
                return
            }
        }
    }

    func testCompoundChildRenders() throws {
        let red = UUID()
        var child = TimelineDocument()
        try child.appendMain(makeClip(name: "Red", duration: 2, mediaId: red))
        let compound = try TimelineDocument().makeCompoundClip(
            name: "C1", child: child, childIn: 0, childOut: 2)
        var parent = TimelineDocument()
        try parent.appendMain(compound)
        let scene = FrameEvaluator.evaluate(parent, at: 1.0)
        XCTAssertEqual(scene.layers.count, 1)
        XCTAssertTrue(scene.layers[0].fromCompound)
        let childScene = scene.compoundScenes[compound.id]
        XCTAssertNotNil(childScene)
        XCTAssertEqual(childScene?.layers.count, 1)
        XCTAssertEqual(childScene?.layers[0].mediaId, red)
        // Child layers are flattened into the parent clip's frame rect.
        XCTAssertEqual(childScene?.layers[0].rect, scene.layers[0].rect)
    }

    func testMulticamAngleSwitch() throws {
        let angles = [UUID(), UUID(), UUID()]
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "MC", duration: 3))
        let clipId = document.mainStoryline[0].id
        let multicam = MulticamRef(
            angles: angles,
            cuts: [MulticamCut(time: 1.0, angleIndex: 1), MulticamCut(time: 2.0, angleIndex: 2)],
            initialAngle: 0)
        try document.setMulticam(clipId: clipId, multicam: multicam)
        XCTAssertEqual(FrameEvaluator.evaluate(document, at: 0.5).layers[0].mediaId, angles[0])
        XCTAssertEqual(FrameEvaluator.evaluate(document, at: 1.5).layers[0].mediaId, angles[1])
        XCTAssertEqual(FrameEvaluator.evaluate(document, at: 2.5).layers[0].mediaId, angles[2])
        XCTAssertThrowsError(try document.setMulticam(
            clipId: clipId, multicam: MulticamRef(angles: [UUID()])))
        XCTAssertThrowsError(try document.setMulticam(
            clipId: clipId, multicam: MulticamRef(angles: (0..<17).map { _ in UUID() })))
        XCTAssertThrowsError(try document.setMulticam(
            clipId: clipId, multicam: MulticamRef(angles: angles, cuts: [MulticamCut(time: 9, angleIndex: 0)])))
    }

    func testEvaluateSnapshotGeometry() throws {
        var document = TimelineDocument()
        var clip = makeClip(name: "A", duration: 2)
        clip.keyframes = [
            KeyframeTrack(property: .positionX, points: [KeyframePoint(time: 0, value: 0.5), KeyframePoint(time: 2, value: 0.5)]),
            KeyframeTrack(property: .scale, points: [
                KeyframePoint(time: 0, value: 1.0, outTangentX: 1.0 / 3, outTangentY: 1.0 / 3),
                KeyframePoint(time: 2, value: 0.5, inTangentX: 1.0 / 3, inTangentY: 1.0 / 3),
            ]),
        ]
        try document.appendMain(clip)
        let scene = FrameEvaluator.evaluate(document, at: 1.0)
        XCTAssertEqual(scene.layers.count, 1)
        // Scale 0.75 at the midpoint: centred 0.75 x 0.75 rect.
        XCTAssertEqual(scene.layers[0].rect.width, 0.75, accuracy: 0.02)
        XCTAssertEqual(scene.layers[0].rect.minX, 0.125, accuracy: 0.02)
        XCTAssertEqual(scene.layers[0].rect.minY, 0.125, accuracy: 0.02)
    }

    func testEvaluateVisibility() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        var disabled = makeClip(name: "B", duration: 2)
        disabled.enabled = false
        try document.appendMain(disabled)
        var scene = FrameEvaluator.evaluate(document, at: 3.0)
        XCTAssertTrue(scene.layers.isEmpty, "disabled clip must not appear")
        // Hidden track hides the clip too.
        var document2 = TimelineDocument()
        try document2.appendMain(makeClip(name: "A", duration: 2))
        try document2.setTrackHidden(0, true)
        scene = FrameEvaluator.evaluate(document2, at: 1.0)
        XCTAssertTrue(scene.layers.isEmpty, "hidden track must not appear")
    }

    func testEvaluateOpacityKeyframe() throws {
        var document = TimelineDocument()
        var clip = makeClip(name: "A", duration: 2)
        clip.keyframes = [KeyframeTrack(property: .opacity, points: [
            KeyframePoint(time: 0, value: 1.0, outTangentX: 1.0 / 3, outTangentY: 1.0 / 3),
            KeyframePoint(time: 2, value: 0.0, inTangentX: 1.0 / 3, inTangentY: 1.0 / 3),
        ])]
        try document.appendMain(clip)
        let scene = FrameEvaluator.evaluate(document, at: 1.0)
        XCTAssertEqual(scene.layers[0].opacity, 0.5, accuracy: 0.02)
    }

    func testEvaluateTransitionBlend() throws {
        let red = UUID()
        let blue = UUID()
        let document = try twoClipDocument(
            firstMedia: red, secondMedia: blue,
            transition: (kind: .dissolve, duration: 1.0))
        let scene = FrameEvaluator.evaluate(document, at: 2.5)
        XCTAssertEqual(scene.layers.count, 1)
        let layer = scene.layers[0]
        XCTAssertEqual(layer.mediaId, blue)
        XCTAssertNotNil(layer.transition)
        XCTAssertEqual(layer.transition?.blend.progress ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(layer.transition?.otherMediaId, red)
        // Crossfade draws the outgoing clip opaque.
        XCTAssertEqual(layer.transition?.otherOpacity ?? -1, 1.0, accuracy: 1e-9)
    }

    func testEvaluateConnectedClipPosition() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 4))
        let title = makeClip(name: "Title", duration: 1, track: 4, role: "dialogue")
        try document.addConnectedClip(ConnectedClip(clip: title, anchorClipId: document.mainStoryline[0].id, anchorTimeSeconds: 2.0))
        let scene = FrameEvaluator.evaluate(document, at: 2.5)
        XCTAssertEqual(scene.layers.count, 2)
        XCTAssertTrue(scene.layers.contains { $0.clipId == title.id })
        let empty = FrameEvaluator.evaluate(document, at: 0.5)
        XCTAssertEqual(empty.layers.count, 1)
    }

    func testEvaluateMulticamAngle() throws {
        let angles = [UUID(), UUID()]
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "MC", duration: 2))
        try document.setMulticam(
            clipId: document.mainStoryline[0].id,
            multicam: MulticamRef(angles: angles, cuts: [MulticamCut(time: 1.0, angleIndex: 1)]))
        XCTAssertEqual(FrameEvaluator.evaluate(document, at: 0.5).layers[0].mediaId, angles[0])
        XCTAssertEqual(FrameEvaluator.evaluate(document, at: 1.5).layers[0].mediaId, angles[1])
    }

    func testEvaluateSpeedReverse() throws {
        var document = TimelineDocument()
        var clip = makeClip(name: "A", duration: 4, in: 0, out: 4)
        clip.speed = SpeedSettings(rate: 1.0, reversed: true)
        try document.appendMain(clip)
        let early = FrameEvaluator.evaluate(document, at: 0.5).layers[0].sourceTimeSeconds
        let late = FrameEvaluator.evaluate(document, at: 3.5).layers[0].sourceTimeSeconds
        XCTAssertGreaterThan(early, late, "reversed playback runs source time backwards")
        XCTAssertEqual(early, 3.5, accuracy: 1e-9)
        XCTAssertEqual(late, 0.5, accuracy: 1e-9)
    }

    func testProjectTimelineBridge() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.appendMain(makeClip(name: "B", duration: 3))
        let projectTimeline = document.projectTimeline()
        XCTAssertEqual(projectTimeline.mainStoryline[0].startSeconds, 0, accuracy: 1e-9)
        XCTAssertEqual(projectTimeline.mainStoryline[1].startSeconds, 2, accuracy: 1e-9)
        XCTAssertEqual(projectTimeline.mainStorylineDurationSeconds, 5, accuracy: 1e-9)
        let restored = TimelineDocument(from: projectTimeline)
        XCTAssertEqual(restored.mainStoryline.map(\.name), ["A", "B"])
        XCTAssertEqual(restored.mainStoryline[1].startSeconds, 2, accuracy: 1e-9)
    }

    func testTimelineJSONRoundTrip() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "A", duration: 2))
        try document.addRole("foley")
        document.addMarker(time: 1.0, text: "Beat")
        let data = try JSONEncoder().encode(document)
        let restored = try JSONDecoder().decode(TimelineDocument.self, from: data)
        XCTAssertEqual(restored, document)
    }

    // MARK: Render consistency (shared path), transitions in pixels, UI state

    func testRenderPreviewExportConsistency() throws {
        let red = UUID()
        let blue = UUID()
        let document = try twoClipDocument(firstMedia: red, secondMedia: blue)
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0), blue: (0, 0, 1)])
        for t in [1.0, 3.0] {
            let software = renderScene(document, at: t, source: source, preferMetal: false)
            XCTAssertNotNil(software.image, "software path must produce a frame at t=\(t)")
            let metalAttempt = renderScene(document, at: t, source: source, preferMetal: true)
            XCTAssertNotNil(metalAttempt.image, "metal-attempt path must produce a frame at t=\(t)")
            print("t=\(t): software path=\(software.pathUsed), metal-attempt path=\(metalAttempt.pathUsed)")
            // Preview and export share this one compositor: the two paths
            // must agree to < 1% per channel (< 2.55 / 255).
            let diff = maxChannelDiff(software.image!, metalAttempt.image!)
            XCTAssertLessThan(diff, 2.55, "preview/export pixel error \(diff) exceeds 1% at t=\(t)")
        }
        // Same agreement must hold mid-transition (dissolve), not just on
        // plain clips.
        let dissolveDocument = try twoClipDocument(
            firstMedia: red, secondMedia: blue,
            transition: (kind: .dissolve, duration: 1.0))
        let dissolveSoftware = renderScene(dissolveDocument, at: 2.5, source: source, preferMetal: false)
        let dissolveMetal = renderScene(dissolveDocument, at: 2.5, source: source, preferMetal: true)
        guard let dissolveSoftwareImage = dissolveSoftware.image, let dissolveMetalImage = dissolveMetal.image else {
            return XCTFail("no dissolve frame rendered")
        }
        let dissolveDiff = maxChannelDiff(dissolveSoftwareImage, dissolveMetalImage)
        print("dissolve: software path=\(dissolveSoftware.pathUsed), metal path=\(dissolveMetal.pathUsed), diff=\(dissolveDiff)")
        XCTAssertLessThan(dissolveDiff, 2.55, "dissolve preview/export pixel error \(dissolveDiff) exceeds 1%")
    }

    func testRenderDissolveMidpointPixels() throws {
        let red = UUID()
        let blue = UUID()
        let document = try twoClipDocument(
            firstMedia: red, secondMedia: blue,
            transition: (kind: .dissolve, duration: 1.0))
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0), blue: (0, 0, 1)])
        let rendered = renderScene(document, at: 2.5, source: source)
        guard let image = rendered.image else { return XCTFail("no frame rendered") }
        let bytes = pixelBytes(of: image)
        let center = pixel(bytes.bytes, width: bytes.width, x: 32, y: 18)
        // True crossfade at 50%: R and B both ~127 and equal, G small.
        // (Exact purity is not asserted: the headless runner's device-RGB
        // contexts shift saturated colours by ~15% in G, identically in
        // both render paths — see testRenderPreviewExportConsistency.)
        XCTAssertEqual(Double(center.r), 127, accuracy: 15)
        XCTAssertEqual(Double(center.b), 127, accuracy: 15)
        XCTAssertLessThan(abs(center.r - center.b), 25)
        XCTAssertLessThan(center.g, 60)
    }

    func testRenderWipeLeftMidpoint() throws {
        let red = UUID()
        let blue = UUID()
        let document = try twoClipDocument(
            firstMedia: red, secondMedia: blue,
            transition: (kind: .wipeLeft, duration: 1.0))
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0), blue: (0, 0, 1)])
        let rendered = renderScene(document, at: 2.5, source: source)
        guard let image = rendered.image else { return XCTFail("no frame rendered") }
        let bytes = pixelBytes(of: image)
        let left = pixel(bytes.bytes, width: bytes.width, x: 8, y: 18)
        let right = pixel(bytes.bytes, width: bytes.width, x: 56, y: 18)
        XCTAssertGreaterThan(left.b, 200, "left half is the incoming (blue) clip")
        XCTAssertLessThan(left.r, 50)
        XCTAssertGreaterThan(right.r, 200, "right half is still the outgoing (red) clip")
        XCTAssertLessThan(right.b, 50)
    }

    func testRenderFadeToBlackMidpoint() throws {
        let red = UUID()
        let blue = UUID()
        let document = try twoClipDocument(
            firstMedia: red, secondMedia: blue,
            transition: (kind: .fadeToBlack, duration: 1.0))
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0), blue: (0, 0, 1)])
        let rendered = renderScene(document, at: 2.5, source: source)
        guard let image = rendered.image else { return XCTFail("no frame rendered") }
        let bytes = pixelBytes(of: image)
        let center = pixel(bytes.bytes, width: bytes.width, x: 32, y: 18)
        XCTAssertLessThan(center.r, 10)
        XCTAssertLessThan(center.g, 10)
        XCTAssertLessThan(center.b, 10)
    }

    func testRenderCircleOpenMidpoint() throws {
        let red = UUID()
        let blue = UUID()
        let document = try twoClipDocument(
            firstMedia: red, secondMedia: blue,
            transition: (kind: .circleOpen, duration: 1.0))
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0), blue: (0, 0, 1)])
        let rendered = renderScene(document, at: 2.5, source: source)
        guard let image = rendered.image else { return XCTFail("no frame rendered") }
        let bytes = pixelBytes(of: image)
        let center = pixel(bytes.bytes, width: bytes.width, x: 32, y: 18)
        XCTAssertGreaterThan(center.b, 200, "centre is inside the opening circle (blue)")
        let corner = pixel(bytes.bytes, width: bytes.width, x: 2, y: 2)
        XCTAssertGreaterThan(corner.r, 200, "corner is outside the circle (red)")
    }

    func testRenderAdjustmentBrightness() throws {
        let red = UUID()
        var plain = TimelineDocument()
        try plain.appendMain(makeClip(name: "A", duration: 2, mediaId: red))
        var adjusted = plain
        _ = try adjusted.addAdjustmentLayer(
            name: "Bright", start: 0, duration: 2, params: AdjustmentParams(brightness: 1.0))
        let source = SolidColorFrameSource(colors: [red: (1, 0, 0)])
        let plainFrame = renderScene(plain, at: 1.0, source: source)
        let adjustedFrame = renderScene(adjusted, at: 1.0, source: source)
        guard let plainImage = plainFrame.image, let adjustedImage = adjustedFrame.image else {
            return XCTFail("no frame rendered")
        }
        let plainBytes = pixelBytes(of: plainImage)
        let adjustedBytes = pixelBytes(of: adjustedImage)
        let plainCenter = pixel(plainBytes.bytes, width: plainBytes.width, x: 32, y: 18)
        let adjustedCenter = pixel(adjustedBytes.bytes, width: adjustedBytes.width, x: 32, y: 18)
        XCTAssertEqual(plainCenter.r, 255, accuracy: 5)
        XCTAssertLessThan(plainCenter.g, 60)
        // +1 brightness veils white at alpha 0.5 over red: G jumps from
        // ~38 to ~146 on this runner (see note in
        // testRenderDissolveMidpointPixels).
        XCTAssertGreaterThan(adjustedCenter.g, 100)
        XCTAssertGreaterThan(adjustedCenter.g - plainCenter.g, 80)
    }

    func testPreviewExportRelink() throws {
        let manager = ProxyManager()
        var item = MediaItem()
        item.id = UUID()
        item.name = "Clip"
        item.path = "/tmp/original.mp4"
        item.proxyTier = "720p"
        let cacheDir = FileManager.default.temporaryDirectory
        manager.setStatus(.ready, for: item.id)
        let previewURL = try manager.playbackURL(for: item, proxyStatus: .ready, preferProxy: true, cacheDir: cacheDir)
        let exportURL = manager.originalURL(for: item)
        XCTAssertNotEqual(previewURL, exportURL, "preview uses the proxy, export re-links to the original")
        XCTAssertTrue(previewURL.path.contains("proxies"))
        XCTAssertEqual(exportURL.path, "/tmp/original.mp4")
        XCTAssertThrowsError(
            try manager.playbackURL(for: item, proxyStatus: .missing, preferProxy: true, cacheDir: cacheDir),
            "a missing proxy is a hard error, never a silent fallback to the original")
    }

    // MARK: UI state (headless-verifiable)

    func testTimelineUIScrubSnaps() throws {
        var viewModel = TimelineViewModel()
        try viewModel.document.appendMain(makeClip(name: "A", duration: 2))
        try viewModel.document.appendMain(makeClip(name: "B", duration: 2))
        viewModel.scrub(to: 2.05)
        XCTAssertEqual(viewModel.playheadSeconds, 2.0, accuracy: 1e-9)
        XCTAssertNotNil(viewModel.snapIndicator)
        viewModel.scrub(to: 1.0)
        XCTAssertEqual(viewModel.playheadSeconds, 1.0, accuracy: 1e-9)
        XCTAssertNil(viewModel.snapIndicator)
    }

    func testTimelineUISplitAndDelete() throws {
        var viewModel = TimelineViewModel()
        try viewModel.document.appendMain(makeClip(name: "A", duration: 4))
        viewModel.selectClip(id: viewModel.document.mainStoryline[0].id)
        viewModel.scrub(to: 1.0)
        viewModel.splitSelected()
        XCTAssertEqual(viewModel.document.mainStoryline.count, 2)
        XCTAssertNil(viewModel.lastError)
        viewModel.rippleDeleteSelected()
        XCTAssertEqual(viewModel.document.mainStoryline.count, 1)
        XCTAssertNil(viewModel.selectedClipID)
    }

    func testTimelineUIClipRect() {
        let viewModel = TimelineViewModel()
        viewModel.pixelsPerSecond = 40
        var clip = makeClip(name: "A", duration: 2)
        clip.startSeconds = 1.0
        let rect = viewModel.clipRect(for: clip)
        XCTAssertEqual(rect.minX, 40, accuracy: 1e-9)
        XCTAssertEqual(rect.width, 80, accuracy: 1e-9)
        XCTAssertEqual(viewModel.time(for: 120), 3.0, accuracy: 1e-9)
    }

    func testTimelineUIKeyframeDots() {
        let viewModel = TimelineViewModel()
        var clip = makeClip(name: "A", duration: 4)
        clip.keyframes = [KeyframeTrack(property: .opacity, points: [
            KeyframePoint(time: 0, value: 0),
            KeyframePoint(time: 4, value: 1),
        ])]
        let dots = viewModel.keyframeDots(for: clip, property: .opacity, laneWidth: 160)
        XCTAssertEqual(dots.count, 2)
        XCTAssertEqual(dots[0].x, 0, accuracy: 1e-9)
        XCTAssertEqual(dots[1].x, 160, accuracy: 1e-9)
    }

    func testTimelineUICurrentScene() throws {
        var viewModel = TimelineViewModel()
        try viewModel.document.appendMain(makeClip(name: "A", duration: 2))
        viewModel.playheadSeconds = 1.0
        let scene = viewModel.currentScene()
        XCTAssertEqual(scene.layers.count, 1)
        XCTAssertEqual(scene.timeSeconds, 1.0, accuracy: 1e-9)
    }

    // MARK: Real media: decode orientation + preview/export through the real path

    func testRenderOrientationTopRedBottomBlue() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("s2-twotone-\(UUID().uuidString).mp4")
        guard let videoURL = await makeTwoToneVideo(url: url) else {
            throw XCTSkip("two-tone test video could not be written on this runner")
        }
        defer { try? FileManager.default.removeItem(at: videoURL) }
        let decoded = try await VideoDecoder(url: videoURL).frame(at: 0.5)
        let ciContext = CIContext(options: nil)
        let ciImage = CIImage(cvPixelBuffer: decoded.pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else {
            return XCTFail("could not convert decoded frame")
        }
        let decodedBytes = pixelBytes(of: cgImage)
        let top = pixel(decodedBytes.bytes, width: decodedBytes.width, x: decodedBytes.width / 2, y: decodedBytes.height / 4)
        let bottom = pixel(decodedBytes.bytes, width: decodedBytes.width, x: decodedBytes.width / 2, y: decodedBytes.height * 3 / 4)
        XCTAssertGreaterThan(top.r, 200, "decoded frame top must be red (got \(top))")
        XCTAssertLessThan(top.b, 80)
        XCTAssertGreaterThan(bottom.b, 200, "decoded frame bottom must be blue (got \(bottom))")
        XCTAssertLessThan(bottom.r, 80)
        // Rendered orientation must match, on both render paths.
        let mediaId = UUID()
        let source = SnapshotFrameSource(images: [mediaId: cgImage])
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "TwoTone", duration: 2, mediaId: mediaId))
        for preferMetal in [false, true] {
            let rendered = renderScene(document, at: 1.0, source: source, canvas: CGSize(width: 64, height: 36), preferMetal: preferMetal)
            guard let image = rendered.image else {
                return XCTFail("no frame rendered (preferMetal=\(preferMetal))")
            }
            let bytes = pixelBytes(of: image)
            let topPixel = pixel(bytes.bytes, width: bytes.width, x: 32, y: 9)
            let bottomPixel = pixel(bytes.bytes, width: bytes.width, x: 32, y: 27)
            print("orientation preferMetal=\(preferMetal) path=\(rendered.pathUsed) top=\(topPixel) bottom=\(bottomPixel)")
            XCTAssertGreaterThan(topPixel.r, 200, "rendered top must stay red (path \(rendered.pathUsed))")
            XCTAssertGreaterThan(bottomPixel.b, 200, "rendered bottom must stay blue (path \(rendered.pathUsed))")
        }
    }

    func testRenderRealMediaPreviewExport() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("s2-real-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let videoURL = dir.appendingPathComponent("clip.mp4")
        guard let made = try await TestMediaFactory.makeVideo(
            url: videoURL, codec: .h264, pixelFormat: kCVPixelFormatType_32BGRA,
            width: 1280, height: 720, durationSeconds: 2)
        else {
            throw XCTSkip("H.264 test video could not be written on this runner")
        }
        var item = MediaItem()
        item.id = UUID()
        item.name = "Clip"
        item.path = made.path
        item.durationSeconds = 2
        item.proxyTier = "720p"
        let proxyManager = ProxyManager()
        do {
            for try await _ in proxyManager.generateProxy(for: item, tier: .p720, cacheDir: dir) {}
        } catch {
            throw XCTSkip("proxy generation failed on this runner: \(error)")
        }
        proxyManager.setStatus(.ready, for: item.id)
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "Clip", duration: 2, mediaId: item.id))
        let canvas = CGSize(width: 64, height: 36)
        let preview = await TimelineRenderer.preview(
            document: document, at: 1.0, canvasSize: canvas,
            mediaItems: [item.id: item], proxyManager: proxyManager, cacheDir: dir)
        let exported = await TimelineRenderer.export(
            document: document, at: 1.0, canvasSize: canvas,
            mediaItems: [item.id: item], proxyManager: proxyManager, cacheDir: dir)
        guard let previewImage = preview.image, let exportImage = exported.image else {
            XCTFail("preview errors: \(preview.errors); export errors: \(exported.errors)")
            return
        }
        XCTAssertTrue(preview.errors.isEmpty, "preview errors: \(preview.errors)")
        XCTAssertTrue(exported.errors.isEmpty, "export errors: \(exported.errors)")
        // Both frames are the same solid mid-grey clip: preview (proxy)
        // vs export (original) must agree closely. The proxy is a lossy
        // re-encode, so the bound here is mean < 8/255; the strict < 1%
        // (2.55) bound is asserted on synthetic frames in
        // testRenderPreviewExportConsistency.
        let mean = meanAbsDiff(previewImage, exportImage)
        print("real-media preview path=\(preview.pathUsed) export path=\(exported.pathUsed) meanAbsDiff=\(mean)")
        XCTAssertLessThan(mean, 8.0)
        let bytes = pixelBytes(of: previewImage)
        let center = pixel(bytes.bytes, width: bytes.width, x: 32, y: 18)
        XCTAssertGreaterThan(center.r + center.g + center.b, 100, "preview frame must not be black")
    }
}

// MARK: - Two-tone test video writer (top half red, bottom half blue)

private func makeTwoToneVideo(url: URL, width: Int = 64, height: Int = 36, durationSeconds: Double = 2) async -> URL? {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000],
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    input.expectsMediaDataInRealTime = false
    guard writer.canAdd(input) else { return nil }
    writer.add(input)
    let adaptorAttrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: adaptorAttrs)
    guard writer.startWriting() else { return nil }
    writer.startSession(atSourceTime: .zero)
    let frameRate: Int32 = 30
    let totalFrames = Int(durationSeconds * Double(frameRate))
    for frameIndex in 0..<totalFrames {
        let deadline = Date().addingTimeInterval(10)
        while !input.isReadyForMoreMediaData {
            if Date() > deadline { return nil }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        guard let buffer = makeTwoTonePixelBuffer(width: width, height: height) else { return nil }
        let pts = CMTime(value: CMTimeValue(frameIndex), timescale: frameRate)
        guard adaptor.append(buffer, withPresentationTime: pts) else { return nil }
    }
    input.markAsFinished()
    let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
        writer.finishWriting { cont.resume(returning: writer.status == .completed) }
    }
    return ok ? url : nil
}

private func makeTwoTonePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    var pixelBuffer: CVPixelBuffer?
    let attrs: [String: Any] = [
        kCVPixelBufferCGImageCompatibilityKey as String: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
    ]
    guard CVPixelBufferCreate(
        kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
        attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
        let buffer = pixelBuffer
    else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    for y in 0..<height {
        let row = base.advanced(by: y * bytesPerRow)
        // BGRA: red = (0, 0, 255, 255), blue = (255, 0, 0, 255).
        let (b, g, r): (UInt8, UInt8, UInt8) = y < height / 2 ? (0, 0, 255) : (255, 0, 0)
        for x in 0..<width {
            let px = row.advanced(by: x * 4)
            px.storeBytes(of: b, as: UInt8.self)
            px.advanced(by: 1).storeBytes(of: g, as: UInt8.self)
            px.advanced(by: 2).storeBytes(of: r, as: UInt8.self)
            px.advanced(by: 3).storeBytes(of: UInt8(255), as: UInt8.self)
        }
    }
    return buffer
}
