import Foundation

// MARK: - Non-modal background export (S7, plan §1.6)
//
// v2's export dialog was modal: while an export ran, the user could
// not keep editing (the worker read the document while the UI could
// mutate it). The Mac target is non-modal: `start` hands the runner
// the document as it is at start time (a value type, so later edits
// cannot corrupt the running export) and returns immediately; the
// export runs in a detached Task while the user keeps working.
// Progress and completion are published on `jobs` (main thread); the
// dialog that started the job can close at once.
//
// The manager is deliberately UI-free: the `runner` is injectable, so
// tests run it with a fake exporter and never touch AVAssetWriter.
// The default runner is `Exporter.export`.

public enum BackgroundExportJobState: Equatable {
    case pending
    case running(progress: Double)
    case done(report: ExportReport)
    case failed(String)
    case cancelled
}

public struct BackgroundExportJob: Identifiable, Equatable {
    public let id: UUID
    public let settings: ExportSettings
    public var state: BackgroundExportJobState

    public init(id: UUID = UUID(), settings: ExportSettings, state: BackgroundExportJobState = .pending) {
        self.id = id
        self.settings = settings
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

public final class BackgroundExportManager: ObservableObject {
    public typealias Runner = (
        _ context: Exporter.Context,
        _ settings: ExportSettings,
        _ progress: @escaping (Double) -> Void
    ) async throws -> ExportReport

    @Published public private(set) var jobs: [BackgroundExportJob] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]

    /// Serialises `jobs`/`tasks`: `start` appends from the caller's
    /// thread while the detached task's `setState` runs on the main
    /// actor — without this lock two near-simultaneous starts could
    /// lose an append (a job vanishing from the list; S7 two-job test
    /// flaked exactly that way in run 46601211804).
    private let lock = NSLock()

    public init() {}

    /// Starts an export in the background and returns its job id
    /// immediately. `onComplete` fires once, on the main actor, with
    /// the outcome (used by the UI to mark the timeline rendered).
    @discardableResult
    public func start(
        settings: ExportSettings,
        context: Exporter.Context,
        runner: @escaping Runner = Exporter.export,
        onComplete: ((Result<ExportReport, Error>) -> Void)? = nil
    ) -> UUID {
        let id = UUID()
        lock.lock()
        jobs.append(BackgroundExportJob(id: id, settings: settings, state: .pending))
        lock.unlock()
        let task = Task { [weak self] in
            guard let self else { return }
            await MainActor.run { self.setState(id: id, state: .running(progress: 0)) }
            do {
                let report = try await runner(context, settings) { progress in
                    Task { @MainActor [weak self] in
                        self?.setState(id: id, state: .running(progress: progress))
                    }
                }
                await MainActor.run {
                    self.setState(id: id, state: .done(report: report))
                    self.lock.lock()
                    self.tasks.removeValue(forKey: id)
                    self.lock.unlock()
                }
                await MainActor.run { onComplete?(.success(report)) }
            } catch is CancellationError {
                await MainActor.run {
                    self.setState(id: id, state: .cancelled)
                    self.lock.lock()
                    self.tasks.removeValue(forKey: id)
                    self.lock.unlock()
                }
                await MainActor.run { onComplete?(.failure(ExportError.cancelled)) }
            } catch {
                await MainActor.run {
                    self.setState(id: id, state: .failed(error.localizedDescription))
                    self.lock.lock()
                    self.tasks.removeValue(forKey: id)
                    self.lock.unlock()
                }
                await MainActor.run { onComplete?(.failure(error)) }
            }
        }
        lock.lock()
        tasks[id] = task
        lock.unlock()
        return id
    }

    /// Cancels a running export. The runner must honour task
    /// cancellation (Exporter.export does, via Task.checkCancellation);
    /// a runner that ignores it keeps running, and the job stays
    /// `.running` until the runner returns — the cancel is still
    /// recorded as a task cancellation, never silently dropped.
    public func cancel(id: UUID) {
        lock.lock()
        let task = tasks[id]
        lock.unlock()
        task?.cancel()
    }

    public func remove(id: UUID) {
        lock.lock()
        let task = tasks[id]
        tasks.removeValue(forKey: id)
        jobs.removeAll { $0.id == id }
        lock.unlock()
        task?.cancel()
    }

    public func job(id: UUID) -> BackgroundExportJob? {
        lock.lock()
        defer { lock.unlock() }
        return jobs.first { $0.id == id }
    }

    private func setState(id: UUID, state: BackgroundExportJobState) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].state = state
    }
}
