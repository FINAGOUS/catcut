import CoreGraphics
import XCTest
@testable import CatCutKit

// MARK: - Background render + auto-render loop tests (S8, §1.1-5 / §1.2-10)
//
// Quantitative assertions throughout (ranges rendered, chunk counts,
// job states, progress) — no "did not throw" tests. All renderers
// here are fakes; nothing touches a decoder or an encoder.

/// Thread-safe fake renderer: records every range it was asked to
/// render and the progress values it reported.
final class S8RecordingRenderer {
    private let lock = NSLock()
    private(set) var ranges: [ClosedRange<Double>] = []
    private(set) var progressValues: [Double] = []
    var error: Error? = nil
    var sleepNanoseconds: UInt64? = nil

    func renderer() -> RenderRangeRenderer {
        { [weak self] range, progress in
            guard let self else { return }
            if let sleep = self.sleepNanoseconds {
                try await Task.sleep(nanoseconds: sleep)
            }
            if let error = self.error { throw error }
            self.lock.lock()
            self.ranges.append(range)
            self.lock.unlock()
            progress(0.5)
            progress(1.0)
            self.lock.lock()
            self.progressValues.append(contentsOf: [0.5, 1.0])
            self.lock.unlock()
        }
    }
}

final class BackgroundRenderTests: XCTestCase {

    private func waitForRenderJob(
        _ manager: BackgroundRenderManager, id: UUID, timeout: Double = 10
    ) async -> BackgroundRenderJobState? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let job = manager.job(id: id), !job.isActive { return job.state }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return manager.job(id: id)?.state
    }

    private func fourSecondDocument() throws -> TimelineDocument {
        var document = TimelineDocument()
        try document.appendMain(makeClip(name: "Clip", duration: 4, mediaId: UUID()))
        return document
    }

    // MARK: (4) Background render — off by default, explicit trigger

    func testBackgroundRenderOffByDefault() {
        let manager = BackgroundRenderManager()
        XCTAssertFalse(manager.isEnabled, "background render must be OFF by default")
        let fake = S8RecordingRenderer()
        XCTAssertNil(manager.start(range: 0...2, renderer: fake.renderer()),
                     "start must refuse while background render is off")
        XCTAssertTrue(manager.jobs.isEmpty, "no job may be queued while off")
        XCTAssertTrue(fake.ranges.isEmpty, "renderer must never be called while off")
    }

    func testBackgroundRenderKindExists() {
        let task = BackgroundTask(kind: .render, label: "Render 0…2s")
        XCTAssertEqual(task.kind, .render)
        XCTAssertEqual(task.state, .running)
    }

    func testBackgroundRenderExplicitStartFinishesAndMarksRange() async {
        let manager = BackgroundRenderManager()
        manager.enable()
        let fake = S8RecordingRenderer()
        // The fake renderer returns instantly, so without a delay the
        // background task can reach .done before the "active at once"
        // assert below runs (a scheduling race, not a product bug).
        // 0.5 s keeps the job active at the assert; the wait below
        // still sees it finish.
        fake.sleepNanoseconds = 500_000_000
        var marked: [ClosedRange<Double>] = []
        let id = manager.start(range: 0...2, renderer: fake.renderer()) { marked.append($0) }
        XCTAssertNotNil(id, "explicit start after enable() must queue a job")
        guard let id else { return XCTFail("no job id") }
        XCTAssertTrue(manager.job(id: id)?.isActive == true, "job must be listed active at once")
        let state = await waitForRenderJob(manager, id: id)
        XCTAssertEqual(state, .done(range: 0...2))
        XCTAssertEqual(fake.ranges, [0...2], "renderer must be asked for exactly the queued range")
        XCTAssertEqual(marked, [0...2], "onRangeRendered must fire once with the rendered range")
        XCTAssertTrue(fake.progressValues.contains(1.0), "renderer must report progress to 1.0")
        XCTAssertEqual(manager.job(id: id)?.progress ?? -1, 1.0, accuracy: 1e-9)
    }

    func testBackgroundRenderFailureIsReportedAndRangeNotMarked() async {
        let manager = BackgroundRenderManager()
        manager.enable()
        let fake = S8RecordingRenderer()
        fake.error = ExportError.exportFailed("boom")
        var marked: [ClosedRange<Double>] = []
        guard let id = manager.start(range: 0...2, renderer: fake.renderer(), onRangeRendered: { marked.append($0) }) else {
            return XCTFail("no job id")
        }
        let state = await waitForRenderJob(manager, id: id)
        if case .failed(let message) = state {
            XCTAssertTrue(message.contains("boom"), "failure message: \(message)")
        } else {
            XCTFail("expected .failed, got \(String(describing: state))")
        }
        XCTAssertTrue(marked.isEmpty, "a failed range must not be marked rendered")
    }

    func testBackgroundRenderCancel() async {
        let manager = BackgroundRenderManager()
        manager.enable()
        let fake = S8RecordingRenderer()
        fake.sleepNanoseconds = 30_000_000_000
        guard let id = manager.start(range: 0...2, renderer: fake.renderer()) else {
            return XCTFail("no job id")
        }
        manager.cancel(id: id)
        let state = await waitForRenderJob(manager, id: id)
        XCTAssertEqual(state, .cancelled)
    }

    func testBackgroundRenderEmptyRangeRefused() {
        let manager = BackgroundRenderManager()
        manager.enable()
        let fake = S8RecordingRenderer()
        XCTAssertNil(manager.start(range: 2...2, renderer: fake.renderer()),
                     "an empty range must not queue a job")
        XCTAssertTrue(manager.jobs.isEmpty)
    }

    func testBackgroundRenderTwoJobsBothFinish() async {
        let manager = BackgroundRenderManager()
        manager.enable()
        let fake = S8RecordingRenderer()
        guard let first = manager.start(range: 0...1, renderer: fake.renderer()),
              let second = manager.start(range: 1...2, renderer: fake.renderer()) else {
            return XCTFail("both jobs must queue")
        }
        XCTAssertNotEqual(first, second)
        let firstResult = await waitForRenderJob(manager, id: first)
        let secondResult = await waitForRenderJob(manager, id: second)
        XCTAssertEqual(firstResult, .done(range: 0...1))
        XCTAssertEqual(secondResult, .done(range: 1...2))
        XCTAssertEqual(fake.ranges.count, 2, "both queued ranges must be rendered")
    }

    func testBackgroundRenderDisableStopsNewStartsButNotRunningJob() async {
        let manager = BackgroundRenderManager()
        manager.enable()
        let fake = S8RecordingRenderer()
        guard let id = manager.start(range: 0...1, renderer: fake.renderer()) else {
            return XCTFail("no job id")
        }
        manager.disable()
        XCTAssertFalse(manager.isEnabled)
        XCTAssertNil(manager.start(range: 1...2, renderer: fake.renderer()),
                     "disable must stop new starts")
        let runningResult = await waitForRenderJob(manager, id: id)
        XCTAssertEqual(runningResult, .done(range: 0...1),
                       "the already-running job must still finish")
    }

    // MARK: (7) Auto-render loop — idle-driven, gaps only, yellow stays yellow

    func testAutoLoopOffByDefaultStaysYellow() async {
        let loop = RenderAutoLoop()
        XCTAssertFalse(loop.isEnabled, "auto-render loop must be OFF by default")
        var called = 0
        loop.renderer = { _, _ in called += 1 }
        let disabledRendered = await loop.runIdlePass(duration: 4)
        XCTAssertFalse(disabledRendered,
                       "a disabled loop must not render")
        XCTAssertEqual(called, 0, "renderer must never be called while off")
        XCTAssertEqual(loop.renderState.renderedFraction(in: 0...4), 0, accuracy: 1e-9,
                       "a never-rendered timeline stays yellow (0% rendered)")
    }

    func testAutoLoopRendersOnlyGapsInChunks() async {
        let loop = RenderAutoLoop()
        loop.chunkSeconds = 1.0
        loop.renderState.markRendered(0...2)
        loop.renderState.markRendered(4...6)
        var rendered: [ClosedRange<Double>] = []
        loop.renderer = { range, _ in rendered.append(range) }
        loop.enable()
        let chunks = await loop.runUntilDone(duration: 8)
        XCTAssertEqual(chunks, 4, "gaps 2…4 and 6…8 at 1 s chunks = 4 chunks")
        XCTAssertEqual(rendered, [2...3, 3...4, 6...7, 7...8],
                       "loop must render exactly the unrendered gaps, in order")
        XCTAssertEqual(loop.renderState.renderedFraction(in: 0...8), 1, accuracy: 1e-9,
                       "after the loop the whole timeline is blue")
    }

    func testAutoLoopOneIdlePassRendersOneChunk() async {
        let loop = RenderAutoLoop()
        loop.chunkSeconds = 1.0
        loop.renderer = { _, _ in }
        loop.enable()
        let firstPass = await loop.runIdlePass(duration: 4)
        XCTAssertTrue(firstPass, "first idle pass must render a chunk")
        XCTAssertEqual(loop.renderState.rendered, [0...1])
        XCTAssertEqual(loop.renderState.renderedFraction(in: 0...4), 0.25, accuracy: 1e-9)
        let secondPass = await loop.runIdlePass(duration: 4)
        XCTAssertTrue(secondPass, "second idle pass must render the next chunk")
        XCTAssertEqual(loop.renderState.rendered, [0...2])
    }

    func testAutoLoopNextUnrenderedRange() {
        let loop = RenderAutoLoop()
        loop.renderState.markRendered(0...2)
        XCTAssertEqual(loop.nextUnrenderedRange(duration: 6), 2...6)
        XCTAssertNil(loop.nextUnrenderedRange(duration: 0), "empty duration has no range to render")
        var full = RenderStateStore()
        full.markRendered(0...6)
        loop.renderState = full
        XCTAssertNil(loop.nextUnrenderedRange(duration: 6), "a fully rendered timeline has no next range")
    }

    func testAutoLoopFailedChunkIsNotMarked() async {
        let loop = RenderAutoLoop()
        loop.chunkSeconds = 1.0
        var calls = 0
        loop.renderer = { _, _ in
            calls += 1
            throw ExportError.exportFailed("render boom")
        }
        loop.enable()
        let failedRendered = await loop.runIdlePass(duration: 4)
        XCTAssertFalse(failedRendered, "a failed chunk must report no render")
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(loop.renderState.renderedFraction(in: 0...4), 0, accuracy: 1e-9,
                       "a failed chunk must stay yellow")
        XCTAssertTrue(loop.lastError?.contains("boom") == true, "lastError: \(loop.lastError ?? "nil")")
        let doneCount = await loop.runUntilDone(duration: 4)
        XCTAssertEqual(doneCount, 0,
                       "runUntilDone must stop after the failing chunk, not spin")
    }

    func testAutoLoopFullyRenderedDoesNothing() async {
        let loop = RenderAutoLoop()
        loop.renderState.markRendered(0...4)
        var calls = 0
        loop.renderer = { _, _ in calls += 1 }
        loop.enable()
        let fullyRendered = await loop.runIdlePass(duration: 4)
        XCTAssertFalse(fullyRendered)
        XCTAssertEqual(calls, 0, "a fully rendered timeline must not call the renderer")
    }

    // MARK: View-model wiring — loop + background render turn the strip blue

    func testViewModelAutoRenderPassMarksStripBlue() async throws {
        let viewModel = TimelineViewModel(document: try fourSecondDocument())
        XCTAssertEqual(viewModel.renderState.renderedFraction(in: 0...4), 0, accuracy: 1e-9,
                       "timeline starts yellow")
        var rendered: [ClosedRange<Double>] = []
        viewModel.autoRenderLoop.chunkSeconds = 2.0
        viewModel.autoRenderLoop.renderer = { range, _ in rendered.append(range) }
        viewModel.autoRenderLoop.enable()
        let chunks = await viewModel.runAutoRenderUntilDone()
        XCTAssertEqual(chunks, 2, "4 s at 2 s chunks = 2 chunks")
        XCTAssertEqual(rendered, [0...2, 2...4])
        XCTAssertEqual(viewModel.renderState.renderedFraction(in: 0...4), 1, accuracy: 1e-9,
                       "view-model strip must be fully blue after the loop")
    }

    func testViewModelBackgroundRenderMarksStripBlue() async throws {
        let viewModel = TimelineViewModel(document: try fourSecondDocument())
        let fake = S8RecordingRenderer()
        guard let id = viewModel.startBackgroundRender(range: 0...2, renderer: fake.renderer()) else {
            return XCTFail("explicit background render must queue")
        }
        XCTAssertTrue(viewModel.backgroundRender.isEnabled,
                      "the explicit trigger must enable background render")
        let state = await waitForRenderJob(viewModel.backgroundRender, id: id)
        XCTAssertEqual(state, .done(range: 0...2))
        XCTAssertTrue(viewModel.renderState.isRendered(at: 1.0), "rendered range must be blue")
        XCTAssertFalse(viewModel.renderState.isRendered(at: 3.0), "unrendered range must stay yellow")
    }

    func testViewModelAutoRenderEnableWithoutRendererRefuses() {
        let viewModel = TimelineViewModel(document: TimelineDocument())
        viewModel.setAutoRenderEnabled(true, renderer: nil)
        XCTAssertFalse(viewModel.autoRenderLoop.isEnabled,
                       "auto-render must not enable with no renderer to drive it")
        XCTAssertNotNil(viewModel.lastError)
    }
}
