import Foundation

// MARK: - Background tasks (proxy / transcode / thumbnail / waveform)
//
// The store owns the list; each entry is shown in the Media Library panel
// (bottom section) with a progress bar and a Cancel button while running.
// The cancel closure handle lives on the task: the store wires it to the
// underlying Task when one exists (proxy/transcode); thumbnail and waveform
// work is short-lived and has no handle.

public enum BackgroundTaskKind: String, Codable {
    case proxy
    case transcode
    case thumbnail
    case waveform
    case optimizedMedia
    /// S8: background render (plan §1.1-5) — a real task kind, queued
    /// with progress/cancel/done/failed like the others.
    case render
}

public enum BackgroundTaskState: String, Codable {
    case running
    case cancelled
    case failed
    case done
}

public struct BackgroundTask: Identifiable {
    public let id: UUID
    public let kind: BackgroundTaskKind
    public let mediaItemID: UUID?
    public var label: String
    /// 0...1.
    public var progress: Double
    public var state: BackgroundTaskState
    public var errorMessage: String?
    /// Cancel handle, wired by the store when the work is cancellable.
    public var onCancel: (() -> Void)?

    public init(
        id: UUID = UUID(),
        kind: BackgroundTaskKind,
        mediaItemID: UUID? = nil,
        label: String,
        progress: Double = 0,
        state: BackgroundTaskState = .running,
        errorMessage: String? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        self.id = id
        self.kind = kind
        self.mediaItemID = mediaItemID
        self.label = label
        self.progress = progress
        self.state = state
        self.errorMessage = errorMessage
        self.onCancel = onCancel
    }
}
