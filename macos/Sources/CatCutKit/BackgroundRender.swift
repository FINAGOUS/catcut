import CoreGraphics
import Foundation

// MARK: - Background render (S8, plan §1.1-5)
//
// Render as a real background task kind — OFF by default, explicitly
// triggered by the user (the Timeline panel's "Render" button, or
// `TimelineViewModel.startBackgroundRender`), queued with
// progress/cancel/done/failed, following the existing
// BackgroundExportManager pattern (injectable runner, detached Task,
// MainActor-published job list, cancellation via task cancellation).
//
// Two pieces live here:
//  * `BackgroundRenderManager` — the explicit, user-triggered job
//    queue. `isEnabled` starts false; `start` returns nil while it is
//    false, so nothing renders unless the user asked for it.
//  * `RenderAutoLoop` — the §1.2-10 idle-driven loop (see below).
//
// A render job produces frames through the shared render path
// (`TimelineRenderer.export`, the same path preview and export use)
// and discards the pixels: the point of background rendering is that
// the frames have been produced (and the strip can turn blue), not
// that a file is written. The renderer is injectable, so tests drive
// it with a fake and never touch a decoder or encoder.

/// Renders one timeline range. Reports 0...1 progress as frames are
/// produced; must honour task cancellation.
public typealias RenderRangeRenderer = (
    _ range: ClosedRange<Double>,
    _ progress: @escaping (Double) -> Void
) async throws -> Void

// MARK: - Background render manager

public enum BackgroundRenderJobState: Equatable {
    case pending
    case running(progress: Double)
    case done(range: ClosedRange<Double>)
    case failed(String)
    case cancelled
}

public struct BackgroundRenderJob: Identifiable, Equatable {
    public let id: UUID
    public let range: ClosedRange<Double>
    public var state: BackgroundRenderJobState

    public init(id: UUID = UUID(), range: ClosedRange<Double>, state: BackgroundRenderJobState = .pending) {
        self.id = id
        self.range = range
        self.state = state
    }

    public var progress: Double {
        switch state {
        case .pending: return 0
        case .running(let p): return p
        case .done: return 1
        case .failed, .cancelled: return 0
        }
    }

    public var isActive: Bool {
        switch state {
        case .pending, .running: return true
        case .done, .failed, .cancelled: return false
        }
    }
}

public final class BackgroundRenderManager: ObservableObject {
    @Published public private(set) var jobs: [BackgroundRenderJob] = []
    /// OFF by default (plan §1.1-5). Only an explicit user trigger
    /// (`enable()` — called by the Render button / view-model entry
    /// point) turns it on; `start` refuses while it is false.
    public var isEnabled: Bool = false
    private var tasks: [UUID: Task<Void, Never>] = [:]

    public init() {}

    public func enable() { isEnabled = true }

    /// Turns off new starts. A job already running is left to finish
    /// (or be cancelled); disabling never silently drops it.
    public func disable() { isEnabled = false }

    /// Queues a background render of `range` and returns its job id
    /// immediately, or nil when background render is off or the range
    /// is empty. `onRangeRendered` fires once, on the main actor, with
    /// the range that was actually rendered (the UI marks it blue).
    @discardableResult
    public func start(
        range: ClosedRange<Double>,
        renderer: @escaping RenderRangeRenderer,
        onRangeRendered: ((ClosedRange<Double>) -> Void)? = nil
    ) -> UUID? {
        guard isEnabled else { return nil }
        guard range.lowerBound < range.upperBound else { return nil }
        let id = UUID()
        jobs.append(BackgroundRenderJob(id: id, range: range, state: .pending))
        let task = Task { [weak self] in
            guard let self else { return }
            await MainActor.run { self.setState(id: id, state: .running(progress: 0)) }
            do {
                try await renderer(range) { progress in
                    Task { @MainActor [weak self] in
                        self?.setState(id: id, state: .running(progress: progress))
                    }
                }
                await MainActor.run {
                    self.setState(id: id, state: .done(range: range))
                    self.tasks.removeValue(forKey: id)
                }
                await MainActor.run { onRangeRendered?(range) }
            } catch is CancellationError {
                await MainActor.run {
                    self.setState(id: id, state: .cancelled)
                    self.tasks.removeValue(forKey: id)
                }
            } catch {
                await MainActor.run {
                    self.setState(id: id, state: .failed(error.localizedDescription))
                    self.tasks.removeValue(forKey: id)
                }
            }
        }
        tasks[id] = task
        return id
    }

    /// Cancels a running render. A renderer that ignores cancellation
    /// keeps running and the job stays `.running` until it returns —
    /// the cancel is still recorded as a task cancellation, never
    /// silently dropped (same contract as BackgroundExportManager).
    public func cancel(id: UUID) {
        tasks[id]?.cancel()
    }

    public func remove(id: UUID) {
        tasks[id]?.cancel()
        tasks.removeValue(forKey: id)
        jobs.removeAll { $0.id == id }
    }

    public func job(id: UUID) -> BackgroundRenderJob? {
        jobs.first { $0.id == id }
    }

    private func setState(id: UUID, state: BackgroundRenderJobState) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].state = state
    }

    // MARK: Default renderer (shared render path)

    /// Renders every frame of `range` through the shared render path
    /// (`TimelineRenderer.export`, originals, not proxies — the same
    /// frames export would write) and discards the pixels. Progress
    /// is per frame; cancellation is checked per frame.
    public static func timelineRenderer(
        document: TimelineDocument,
        mediaItems: [UUID: MediaItem],
        proxyManager: ProxyManager,
        cacheDir: URL,
        canvasSize: CGSize,
        frameRate: Double? = nil,
        preferMetal: Bool = true
    ) -> RenderRangeRenderer {
        { range, progress in
            let fps = max(1, frameRate ?? document.frameRate)
            let span = range.upperBound - range.lowerBound
            guard span > 0 else { return }
            let frames = max(1, Int((span * fps).rounded()))
            for i in 0..<frames {
                try Task.checkCancellation()
                let time = range.lowerBound + Double(i) / fps
                guard time < range.upperBound else { break }
                _ = await TimelineRenderer.export(
                    document: document, at: time,
                    canvasSize: canvasSize,
                    mediaItems: mediaItems,
                    proxyManager: proxyManager,
                    cacheDir: cacheDir,
                    preferMetal: preferMetal)
                progress(Double(i + 1) / Double(frames))
            }
        }
    }
}

// MARK: - Render-state auto-render loop (S8, plan §1.2-10)
//
// S7 built only the yellow→blue strip visualization
// (`RenderStateStore`): ranges turned blue when an export finished or
// a frame was evaluated at the playhead. This is the actual loop:
// when enabled, an idle-driven pass renders the next unrendered
// range (in `chunkSeconds` chunks) through an injectable renderer and
// marks the chunk rendered, so the strip turns blue chunk by chunk.
// A timeline that is never rendered stays yellow — the loop never
// marks a range it did not produce, and a failed chunk is not marked
// and stops the run (its error is kept in `lastError`).
//
// The loop is headless-testable by design: the "idle trigger" is the
// `runIdlePass(duration:)` call (the UI calls it when idle, and
// `TimelineViewModel.runAutoRenderPass()` is the view-model entry
// point); the renderer is injected, so tests use a fake that records
// which ranges it was asked for and never touch a decoder.

public final class RenderAutoLoop {
    /// OFF by default. Nothing renders until the user turns auto-render
    /// on (Timeline panel toggle) — a never-rendered timeline stays
    /// yellow, exactly as S7 showed it.
    public var isEnabled: Bool = false
    /// True while a pass is in flight (re-entrant passes are refused).
    public private(set) var isRunning: Bool = false
    /// One idle pass renders at most this many seconds (default 1 s).
    public var chunkSeconds: Double = 1.0
    /// Ranges rendered so far (the strip's source of truth).
    public var renderState = RenderStateStore()
    /// Last renderer failure, if any. A failed chunk is not marked.
    public var lastError: String? = nil
    /// Injected renderer (fake in tests, `BackgroundRenderManager
    /// .timelineRenderer` in the app).
    public var renderer: RenderRangeRenderer?
    /// Fires once per chunk actually rendered (the UI marks it blue).
    public var onRangeRendered: ((ClosedRange<Double>) -> Void)?

    public init() {}

    public func enable(renderer: RenderRangeRenderer? = nil) {
        if let renderer { self.renderer = renderer }
        isEnabled = true
    }

    public func disable() { isEnabled = false }

    /// First unrendered range of [0, duration], or nil when everything
    /// is rendered / the duration is empty.
    public func nextUnrenderedRange(duration: Double) -> ClosedRange<Double>? {
        guard duration > 0 else { return nil }
        return renderState.segments(upTo: duration).first { !$0.rendered }?.range
    }

    /// One idle pass: renders the next unrendered chunk (at most
    /// `chunkSeconds`) and marks it rendered. Returns true when a chunk
    /// was rendered; false when disabled, already running, fully
    /// rendered, or the chunk failed (see `lastError`).
    @discardableResult
    public func runIdlePass(duration: Double) async -> Bool {
        guard isEnabled, !isRunning, let renderer else { return false }
        guard let gap = nextUnrenderedRange(duration: duration) else { return false }
        let chunkEnd = min(gap.upperBound, gap.lowerBound + max(0.05, chunkSeconds))
        let chunk = gap.lowerBound...chunkEnd
        isRunning = true
        do {
            try await renderer(chunk) { _ in }
            renderState.markRendered(chunk)
            isRunning = false
            onRangeRendered?(chunk)
            return true
        } catch is CancellationError {
            isRunning = false
            lastError = "Render cancelled."
            return false
        } catch {
            isRunning = false
            lastError = error.localizedDescription
            return false
        }
    }

    /// Runs idle passes until the timeline is fully rendered or a
    /// chunk fails. Returns the number of chunks rendered.
    public func runUntilDone(duration: Double) async -> Int {
        var rendered = 0
        while true {
            guard await runIdlePass(duration: duration) else { break }
            rendered += 1
        }
        return rendered
    }

    public func reset() {
        renderState = RenderStateStore()
        lastError = nil
    }
}
