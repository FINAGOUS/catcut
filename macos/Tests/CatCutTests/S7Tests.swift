import CoreGraphics
import XCTest
@testable import CatCutKit

// MARK: - S7 gap closure tests
//
// Every S7 wiring is asserted on synthetic frames through the shared
// render path — no media files, no encoder sessions, no GPU:
//   (a) reframe crop windows, sticker follow, clone composite and
//       Morph Cut all reach the pixels in preview AND export (same
//       path, so one render assertion covers both);
//   (b) render-state store (merge / fraction / yellow→blue segments);
//   (c) Alt-key link break through the timeline view model;
//   (d) non-modal background export (start returns at once, jobs
//       finish/fail/cancel with a fake runner).

// MARK: Helpers

/// Left half one colour, right half another.
func halfHalfImage(
    left: (CGFloat, CGFloat, CGFloat), right: (CGFloat, CGFloat, CGFloat),
    width: Int = 64, height: Int = 36
) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue:
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    let context = CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4,
        space: colorSpace, bitmapInfo: bitmapInfo.rawValue)!
    context.setFillColor(CGColor(red: left.0, green: left.1, blue: left.2, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    context.setFillColor(CGColor(red: right.0, green: right.1, blue: right.2, alpha: 1))
    context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    return context.makeImage()!
}

final class SingleImageFrameSource: FrameSourceProvider {
    let images: [UUID: CGImage]
    init(_ images: [UUID: CGImage]) { self.images = images }
    func frameImage(mediaId: UUID, at sourceTime: Double, maxDimension: Int) -> CGImage? {
        images[mediaId]
    }
}

/// Red before 2 s, blue from 2 s — the time-aware source the clone
/// and Morph Cut tests need (a snapshot source would serve the same
/// frame for every time and hide both effects).
final class TimeVaryingFrameSource: FrameSourceProvider {
    let mediaId: UUID
    init(mediaId: UUID) { self.mediaId = mediaId }
    func frameImage(mediaId: UUID, at sourceTime: Double, maxDimension: Int) -> CGImage? {
        guard mediaId == self.mediaId else { return nil }
        return sourceTime < 2 ? solidImage(r: 1, g: 0, b: 0) : solidImage(r: 0, g: 0, b: 1)
    }
}

final class S7Tests: XCTestCase {

    // MARK: (a1) Reframe — evaluator carries the window, renderer crops it

    func testReframeWindowIndexing() {
        let plan = ReframePlan(
            clipId: UUID(), frameRate: 2,
            windows: [
                ReframeWindow(x: 0, y: 0, width: 0.5, height: 1, zoom: 1),
                ReframeWindow(x: 0.5, y: 0, width: 0.5, height: 1, zoom: 1.2),
            ])
        XCTAssertEqual(plan.window(at: 0)?.x, 0)
        XCTAssertEqual(plan.window(at: 0.6)?.x, 0.5)
        // Past the end: clamps to the last window, never out of range.
        XCTAssertEqual(plan.window(at: 100)?.x, 0.5)
        XCTAssertNil(ReframePlan(clipId: UUID(), frameRate: 0, windows: plan.windows).window(at: 0))
    }

    func testReframeEvaluatorSetsCropRect() throws {
        var document = TimelineDocument()
        let media = UUID()
        let clip = makeClip(name: "Clip", duration: 4, mediaId: media)
        try document.appendMain(clip)
        document.aiEffects = AIEffects(reframe: ReframePlan(
            clipId: clip.id, frameRate: 2,
            windows: [ReframeWindow(x: 0.5, y: 0, width: 0.5, height: 1, zoom: 1)]))
        let scene = FrameEvaluator.evaluate(document, at: 0)
        XCTAssertEqual(scene.layers.count, 1)
        XCTAssertEqual(scene.layers[0].cropRect, CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
    }

    func testReframeRenderCropsSourceFrame() throws {
        var document = TimelineDocument()
        let media = UUID()
        let clip = makeClip(name: "Clip", duration: 4, mediaId: media)
        try document.appendMain(clip)
        document.aiEffects = AIEffects(reframe: ReframePlan(
            clipId: clip.id, frameRate: 2,
            windows: [ReframeWindow(x: 0.5, y: 0, width: 0.5, height: 1, zoom: 1)]))
        // Source: left half red, right half blue. Cropping to the right
        // half must leave the whole canvas blue.
        let source = SingleImageFrameSource([media: halfHalfImage(left: (1, 0, 0), right: (0, 0, 1))])
        let rendered = renderScene(document, at: 0, source: source)
        guard let image = rendered.image else { return XCTFail("no image rendered") }
        let bytes = pixelBytes(of: image)
        XCTAssertEqual(pixel(bytes.bytes, width: bytes.width, x: 0, y: 0).b, 255)
        XCTAssertEqual(pixel(bytes.bytes, width: bytes.width, x: 63, y: 35).b, 255)
        // Centre pixel is blue; a few units of red may bleed through the
        // device-RGB colour-space round-trip at the crop seam (S3 records the
        // same shift on pure red), so assert a small bound, not exact 0.
        XCTAssertLessThanOrEqual(pixel(bytes.bytes, width: bytes.width, x: 32, y: 18).r, 8)
    }

    // MARK: (a2) Sticker follow — evaluator moves the rect, lost holds

    func testStickerFollowCentre() {
        let plan = StickerFollowPlan(
            clipId: UUID(), frameRate: 1,
            points: [
                StickerFollowPoint(x: 0.25, y: 0.25, lost: false),
                StickerFollowPoint(x: 0, y: 0, lost: true),
            ])
        XCTAssertEqual(plan.centre(at: 0)?.x, 0.25)
        XCTAssertEqual(plan.centre(at: 0)?.y, 0.25)
        XCTAssertNil(plan.centre(at: 1.5))
    }

    func testStickerFollowEvaluatorMovesRect() throws {
        var document = TimelineDocument()
        let media = UUID()
        let main = makeClip(name: "Main", duration: 4, mediaId: media)
        try document.appendMain(main)
        let sticker = makeClip(name: "Sticker", duration: 4, track: 4, mediaId: media)
        let stickerId = sticker.id
        try document.addConnectedClip(ConnectedClip(
            clip: sticker, anchorClipId: main.id, anchorTimeSeconds: 0))
        document.aiEffects = AIEffects(stickerFollow: StickerFollowPlan(
            clipId: stickerId, frameRate: 1,
            points: [
                StickerFollowPoint(x: 0.25, y: 0.25, lost: false),
                StickerFollowPoint(x: 0, y: 0, lost: true),
            ]))
        let atFound = FrameEvaluator.evaluate(document, at: 0.5)
        let foundLayer = atFound.layers.first { $0.clipId == stickerId }
        XCTAssertNotNil(foundLayer)
        XCTAssertEqual(foundLayer?.rect.midX ?? -1, 0.25, accuracy: 1e-9)
        XCTAssertEqual(foundLayer?.rect.midY ?? -1, 0.25, accuracy: 1e-9)
        // Lost frame: the layer stays at its default centre.
        let atLost = FrameEvaluator.evaluate(document, at: 1.5)
        let lostLayer = atLost.layers.first { $0.clipId == stickerId }
        XCTAssertEqual(lostLayer?.rect.midX ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(lostLayer?.rect.midY ?? -1, 0.5, accuracy: 1e-9)
    }

    // MARK: (a3) Clone — evaluator carries the composite, renderer splits

    func testCloneEvaluatorSetsComposite() throws {
        var document = TimelineDocument()
        let clip = makeClip(name: "Clip", duration: 6, mediaId: UUID())
        try document.appendMain(clip)
        document.aiEffects = AIEffects(clone: CloneGroup(
            clipId: clip.id, laneCount: 2, offsets: [0, 2]))
        let scene = FrameEvaluator.evaluate(document, at: 0)
        XCTAssertEqual(scene.layers[0].clone?.laneCount, 2)
        XCTAssertEqual(scene.layers[0].clone?.offsets, [0, 2])
        XCTAssertEqual(scene.layers[0].clone?.baseSourceTime ?? -1, 0, accuracy: 1e-9)
    }

    func testCloneRenderSplitsScreen() throws {
        var document = TimelineDocument()
        let media = UUID()
        let clip = makeClip(name: "Clip", duration: 6, mediaId: media)
        try document.appendMain(clip)
        document.aiEffects = AIEffects(clone: CloneGroup(
            clipId: clip.id, laneCount: 2, offsets: [0, 2]))
        // Lane 0 (t=0) is red, lane 1 (t=2) is blue.
        let rendered = renderScene(document, at: 0, source: TimeVaryingFrameSource(mediaId: media))
        guard let image = rendered.image else { return XCTFail("no image rendered") }
        let bytes = pixelBytes(of: image)
        XCTAssertEqual(pixel(bytes.bytes, width: bytes.width, x: 8, y: 18).r, 255)
        XCTAssertEqual(pixel(bytes.bytes, width: bytes.width, x: 56, y: 18).b, 255)
        // Right lane is blue; same few-units bleed bound as the reframe seam.
        XCTAssertLessThanOrEqual(pixel(bytes.bytes, width: bytes.width, x: 56, y: 18).r, 8)
    }

    // MARK: (a4) Morph Cut — evaluator carries the blend, renderer blends

    func testMorphEvaluatorWindow() throws {
        var document = TimelineDocument()
        let media = UUID()
        try document.appendMain(makeClip(name: "A", duration: 2, mediaId: media))
        try document.appendMain(makeClip(name: "B", duration: 2, mediaId: media))
        document.aiEffects = AIEffects(morphCut: MorphCutPlan(
            boundarySeconds: 2, durationSeconds: 0.2, mediaId: media,
            beforeSourceTime: 1.9, afterSourceTime: 2.2))
        XCTAssertNil(FrameEvaluator.evaluate(document, at: 1.0).morph)
        let mid = FrameEvaluator.evaluate(document, at: 2.1).morph
        XCTAssertNotNil(mid)
        XCTAssertEqual(mid?.alpha ?? -1, 0.5, accuracy: 0.01)
        XCTAssertEqual(mid?.beforeSourceTime ?? -1, 1.9, accuracy: 1e-9)
        XCTAssertEqual(mid?.afterSourceTime ?? -1, 2.2, accuracy: 1e-9)
        XCTAssertNil(FrameEvaluator.evaluate(document, at: 2.3).morph)
    }

    func testMorphRenderBlendsSides() throws {
        var document = TimelineDocument()
        let media = UUID()
        try document.appendMain(makeClip(name: "A", duration: 2, mediaId: media))
        try document.appendMain(makeClip(name: "B", duration: 2, mediaId: media))
        document.aiEffects = AIEffects(morphCut: MorphCutPlan(
            boundarySeconds: 2, durationSeconds: 0.2, mediaId: media,
            beforeSourceTime: 1.0, afterSourceTime: 3.0))
        // Before (t=1) is red, after (t=3) is blue; at alpha 0.5 the
        // frame must be a genuine blend, not either side.
        let rendered = renderScene(document, at: 2.1, source: TimeVaryingFrameSource(mediaId: media))
        guard let image = rendered.image else { return XCTFail("no image rendered") }
        let bytes = pixelBytes(of: image)
        let centre = pixel(bytes.bytes, width: bytes.width, x: 32, y: 18)
        XCTAssertTrue((110...145).contains(centre.r), "red channel \(centre.r) is not a mid blend")
        XCTAssertTrue((110...145).contains(centre.b), "blue channel \(centre.b) is not a mid blend")
    }

    // MARK: (a5) AI effects survive a project JSON round-trip

    func testAIEffectsJSONRoundTrip() throws {
        var document = TimelineDocument()
        let clipId = UUID()
        let media = UUID()
        document.aiEffects = AIEffects(
            reframe: ReframePlan(
                clipId: clipId, frameRate: 4,
                windows: [ReframeWindow(x: 0.1, y: 0.2, width: 0.3, height: 0.4, zoom: 1.1)]),
            stickerFollow: StickerFollowPlan(
                clipId: clipId, frameRate: 4,
                points: [StickerFollowPoint(x: 0.3, y: 0.4, lost: false)]),
            clone: CloneGroup(clipId: clipId, laneCount: 2, offsets: [0, 2]),
            morphCut: MorphCutPlan(
                boundarySeconds: 2, durationSeconds: 0.2, mediaId: media,
                beforeSourceTime: 1.9, afterSourceTime: 2.2))
        let data = try JSONEncoder().encode(document)
        let decoded = try JSONDecoder().decode(TimelineDocument.self, from: data)
        XCTAssertEqual(decoded.aiEffects, document.aiEffects)
        // And a document without effects decodes with aiEffects == nil.
        let plain = try JSONDecoder().decode(TimelineDocument.self, from: JSONEncoder().encode(TimelineDocument()))
        XCTAssertNil(plain.aiEffects)
    }

    // MARK: (b) Render state — merge, fraction, yellow→blue segments

    func testRenderStateMerging() {
        var store = RenderStateStore()
        XCTAssertFalse(store.isRendered(at: 1))
        store.markRendered(0...2)
        store.markRendered(1.5...4)
        XCTAssertEqual(store.rendered, [0...4])
        XCTAssertTrue(store.isRendered(at: 3.9))
        XCTAssertFalse(store.isRendered(at: 4.1))
        store.markRendered(6...8)
        XCTAssertEqual(store.rendered, [0...4, 6...8])
        // Adjacent ranges join.
        store.markRendered(4...6)
        XCTAssertEqual(store.rendered, [0...8])
        // Empty range is a no-op.
        store.markRendered(5...5)
        XCTAssertEqual(store.rendered, [0...8])
    }

    func testRenderStateFractionAndSegments() {
        var store = RenderStateStore()
        store.markRendered(0...2)
        store.markRendered(4...6)
        XCTAssertEqual(store.renderedFraction(in: 0...6), 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(store.renderedFraction(in: 2...4), 0, accuracy: 1e-9)
        let segments = store.segments(upTo: 8)
        // [0...2 rendered][2...4 gap][4...6 rendered][6...8 gap] = 4 segments.
        XCTAssertEqual(segments.count, 4)
        XCTAssertEqual(segments[0].rendered, true)
        XCTAssertEqual(segments[1].rendered, false)
        XCTAssertEqual(segments[2].rendered, true)
        XCTAssertEqual(segments[3].rendered, false)
        XCTAssertEqual(segments[0].range, 0...2)
        XCTAssertEqual(segments[3].range, 6...8)
        XCTAssertTrue(store.segments(upTo: 0).isEmpty)
    }

    func testRenderStateMarkedByCurrentSceneAndExport() throws {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "Clip", duration: 4, mediaId: UUID()))
        let viewModel = TimelineViewModel(document: document)
        XCTAssertEqual(viewModel.renderState.renderedFraction(in: 0...4), 0, accuracy: 1e-9)
        viewModel.playheadSeconds = 1
        _ = viewModel.currentScene()
        XCTAssertTrue(viewModel.renderState.isRendered(at: 1.0))
        XCTAssertFalse(viewModel.renderState.isRendered(at: 3.0))
        viewModel.markExported()
        XCTAssertEqual(viewModel.renderState.renderedFraction(in: 0...4), 1, accuracy: 1e-9)
    }

    // MARK: (c) Alt-key link break through the view model

    private func linkedDocument() throws -> (TimelineDocument, UUID, UUID) {
        var document = TimelineDocument()
        var main = makeClip(name: "Main", duration: 2, mediaId: UUID())
        let audioId = UUID()
        main.linkedAudioClipId = audioId
        try document.appendMain(main)
        var audio = makeClip(name: "Audio", duration: 2, track: 1, mediaId: UUID())
        audio.id = audioId
        try document.addConnectedClip(ConnectedClip(
            clip: audio, anchorClipId: main.id, anchorTimeSeconds: 0))
        return (document, main.id, audioId)
    }

    func testRippleDeleteWithAltBreaksLink() throws {
        let (document, mainId, audioId) = try linkedDocument()
        let viewModel = TimelineViewModel(document: document)
        viewModel.selectClip(id: mainId)
        viewModel.altKeyHeld = true
        viewModel.rippleDeleteSelected()
        XCTAssertNil(viewModel.lastError)
        XCTAssertTrue(viewModel.document.mainStoryline.isEmpty)
        // The link break skips the linked-audio deletion, but the audio's
        // anchor is gone, so deleteMain moves it to the "Disconnected"
        // secondary storyline at its absolute position (disconnect escape) —
        // it survives there, it is not in connectedClips any more.
        let disconnected = viewModel.document.secondaryStorylines
            .first { $0.name == "Disconnected" }?.clips ?? []
        XCTAssertTrue(
            disconnected.contains { $0.id == audioId },
            "Alt-held delete must keep the linked audio clip (in Disconnected)")
        XCTAssertFalse(
            viewModel.document.connectedClips.contains { $0.clip.id == audioId })
    }

    func testRippleDeleteWithoutAltDeletesLinkedAudio() throws {
        let (document, mainId, audioId) = try linkedDocument()
        let viewModel = TimelineViewModel(document: document)
        viewModel.selectClip(id: mainId)
        viewModel.altKeyHeld = false
        viewModel.rippleDeleteSelected()
        XCTAssertNil(viewModel.lastError)
        XCTAssertFalse(viewModel.document.connectedClips.contains { $0.clip.id == audioId })
        // Without Alt the linked audio is deleted outright, not disconnected.
        XCTAssertFalse(viewModel.document.secondaryStorylines
            .flatMap { $0.clips }.contains { $0.id == audioId })
    }

    // MARK: (d) Non-modal background export

    private func fakeContext() -> Exporter.Context {
        Exporter.Context(
            document: TimelineDocument(), mediaItems: [:],
            proxyManager: ProxyManager(),
            cacheDir: FileManager.default.temporaryDirectory)
    }

    private func fakeSettings() -> ExportSettings {
        ExportSettings(
            preset: .bilibili, bitrateTier: .recommended,
            outputURL: FileManager.default.temporaryDirectory.appendingPathComponent("s7-test.mp4"),
            mode: .normal, includeChapters: false, includeSpherical: false)
    }

    private func fakeReport() -> ExportReport {
        ExportReport(
            outputURL: FileManager.default.temporaryDirectory.appendingPathComponent("s7-test.mp4"),
            durationSeconds: 2, videoCodec: "H.264",
            encoderUsed: .software, encoderNote: "fake")
    }

    private func waitForJob(
        _ manager: BackgroundExportManager, id: UUID, timeout: Double = 10
    ) async -> BackgroundExportJobState? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let job = manager.job(id: id), !job.isActive { return job.state }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return manager.job(id: id)?.state
    }

    func testBackgroundExportStartsImmediatelyAndFinishes() async {
        let manager = BackgroundExportManager()
        let report = fakeReport()
        // start() must return at once with the job already listed.
        let id = manager.start(settings: fakeSettings(), context: fakeContext()) { _, _, progress in
            progress(0.5)
            return report
        }
        let listed = manager.job(id: id)
        XCTAssertNotNil(listed)
        XCTAssertTrue(listed?.isActive == true)
        let state = await waitForJob(manager, id: id)
        XCTAssertEqual(state, .done(report: report))
    }

    func testBackgroundExportFailureIsReported() async {
        let manager = BackgroundExportManager()
        let id = manager.start(settings: fakeSettings(), context: fakeContext()) { _, _, _ in
            throw ExportError.exportFailed("boom")
        }
        let state = await waitForJob(manager, id: id)
        if case .failed(let message) = state {
            XCTAssertTrue(message.contains("boom"), "failure message: \(message)")
        } else {
            XCTFail("expected .failed, got \(String(describing: state))")
        }
    }

    func testBackgroundExportCancel() async {
        let manager = BackgroundExportManager()
        let id = manager.start(settings: fakeSettings(), context: fakeContext()) { _, _, _ in
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return self.fakeReport()
        }
        manager.cancel(id: id)
        let state = await waitForJob(manager, id: id)
        XCTAssertEqual(state, .cancelled)
    }

    func testBackgroundExportTwoJobsRunTogether() async {
        let manager = BackgroundExportManager()
        let report = fakeReport()
        let first = manager.start(settings: fakeSettings(), context: fakeContext()) { _, _, _ in report }
        let second = manager.start(settings: fakeSettings(), context: fakeContext()) { _, _, _ in report }
        XCTAssertNotEqual(first, second)
        let firstState = await waitForJob(manager, id: first)
        XCTAssertEqual(firstState, .done(report: report))
        let secondState = await waitForJob(manager, id: second)
        XCTAssertEqual(secondState, .done(report: report))
    }
}
