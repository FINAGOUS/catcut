import Foundation
import SwiftUI

// MARK: - Beat-alternating variable speed trigger (S9b, item 6)
//
// Trigger UI on top of the S8 `BeatVariableSpeed` engine — no new
// application path. Apply goes through the exact path S8 tested:
// `TimelineDocument.applyBeatVariableSpeed(clipId:grid:pattern:)`,
// which calls `BeatVariableSpeed.apply(to:grid:pattern:)`, sets the
// beat-step `SpeedSettings` curve on the clip, resizes its timeline
// footprint to the beat-by-beat integral, and ripples later clips.
// The renderer needs no change (`FrameEvaluator` follows
// `clip.sourceTime(at:)`).
//
// The view model owns a copy of the document and hands the updated
// document back through `onDocumentChanged` so the mounting panel can
// write it into its own timeline state. The beat grid itself comes
// from the caller: no UI type owns a `BeatGrid` yet, so until beat
// detection is wired the grid is nil and Apply stays disabled with an
// explanation (never a fake grid).

public enum BeatSpeedPatternPreset: String, CaseIterable, Identifiable {
    case fastSlow
    case slowFast
    case threeStep
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fastSlow: return "Fast / Slow"
        case .slowFast: return "Slow / Fast"
        case .threeStep: return "Fast / Normal / Slow"
        case .custom: return "Custom"
        }
    }
}

@MainActor
public final class BeatSpeedViewModel: ObservableObject {
    @Published public var document: TimelineDocument
    @Published public var selectedClipID: UUID?
    @Published public var grid: BeatGrid?
    @Published public var preset: BeatSpeedPatternPreset = .fastSlow
    /// Fast rate (x) — first beat of Fast/Slow, outer rate of 3-step.
    @Published public var fastRate: Double = 1.5
    /// Slow rate (x) — second beat of Fast/Slow, outer rate of 3-step.
    @Published public var slowRate: Double = 0.75
    @Published public private(set) var lastAppliedOldDuration: Double?
    @Published public private(set) var lastAppliedNewDuration: Double?
    @Published public private(set) var lastAppliedClipName: String?
    @Published public private(set) var lastError: String?

    /// Called with the updated document after a successful apply, so
    /// the mounting panel can write it back into timeline state.
    public var onDocumentChanged: ((TimelineDocument) -> Void)?

    public init(
        document: TimelineDocument = TimelineDocument(),
        selectedClipID: UUID? = nil,
        grid: BeatGrid? = nil,
        onDocumentChanged: ((TimelineDocument) -> Void)? = nil
    ) {
        self.document = document
        self.selectedClipID = selectedClipID
        self.grid = grid
        self.onDocumentChanged = onDocumentChanged
    }

    /// The pattern the Apply button will use, from the picker + rates.
    /// `BeatSpeedPattern` clamps every rate to 0.1...8.0.
    public var pattern: BeatSpeedPattern {
        switch preset {
        case .fastSlow:
            return BeatSpeedPattern(fast: fastRate, slow: slowRate)
        case .slowFast:
            return BeatSpeedPattern(fast: slowRate, slow: fastRate)
        case .threeStep:
            return BeatSpeedPattern(rates: [fastRate, 1.0, slowRate])
        case .custom:
            return BeatSpeedPattern(fast: fastRate, slow: slowRate)
        }
    }

    /// Number of beats in the supplied grid (0 when there is no grid).
    public var beatCount: Int { grid?.beatTimes.count ?? 0 }

    /// The selected clip, if it is on the main storyline (the engine's
    /// document apply only handles main-storyline clips).
    public var selectedClip: S2Clip? {
        guard let selectedClipID else { return nil }
        return document.mainStoryline.first { $0.id == selectedClipID }
    }

    public var canApply: Bool {
        selectedClip != nil && grid != nil && !(grid?.beatTimes.isEmpty ?? true)
    }

    /// Duration change from the last successful apply (new − old), or
    /// nil when nothing has been applied yet (or the last apply failed).
    public var durationDelta: Double? {
        guard let old = lastAppliedOldDuration, let new = lastAppliedNewDuration else { return nil }
        return new - old
    }

    /// Rates the pattern will use for the first `count` beats, for the
    /// on-screen preview (wraps, like the engine).
    public func previewRates(count: Int = 4) -> [Double] {
        (0..<max(0, count)).map { pattern.rate(forBeatIndex: $0) }
    }

    /// Applies the pattern to the selected clip through
    /// `TimelineDocument.applyBeatVariableSpeed` and records the
    /// resulting duration change. On failure `lastError` is set and the
    /// document is left untouched.
    public func apply() {
        lastError = nil
        lastAppliedOldDuration = nil
        lastAppliedNewDuration = nil
        lastAppliedClipName = nil
        guard let clip = selectedClip else {
            lastError = "Select a main-storyline clip first — beat speed applies to main-storyline clips."
            return
        }
        guard let grid else {
            lastError = "No beat grid yet — detect beats on the music first."
            return
        }
        let oldDuration = clip.durationSeconds
        do {
            let newDuration = try document.applyBeatVariableSpeed(clipId: clip.id, grid: grid, pattern: pattern)
            lastAppliedOldDuration = oldDuration
            lastAppliedNewDuration = newDuration
            lastAppliedClipName = clip.name
            onDocumentChanged?(document)
        } catch {
            lastError = error.localizedDescription
        }
    }
}

// MARK: - View

public struct BeatSpeedView: View {
    @StateObject private var viewModel: BeatSpeedViewModel

    public init(viewModel: BeatSpeedViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    public init(
        document: TimelineDocument,
        selectedClipID: UUID?,
        grid: BeatGrid?,
        onDocumentChanged: ((TimelineDocument) -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: BeatSpeedViewModel(
            document: document,
            selectedClipID: selectedClipID,
            grid: grid,
            onDocumentChanged: onDocumentChanged))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Beat Speed").font(.headline)

            if let clip = viewModel.selectedClip {
                Text("Clip: \(clip.name.isEmpty ? "Untitled clip" : clip.name) — \(String(format: "%.2f", clip.durationSeconds))s")
                    .font(.subheadline)
                    .monospacedDigit()
            } else {
                Text("No main-storyline clip selected.")
                    .foregroundStyle(.secondary)
            }

            if let grid = viewModel.grid {
                Text("Beat grid: \(viewModel.beatCount) beats at \(String(format: "%.0f", grid.bpm)) BPM")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("No beat grid yet — detect beats on the music first. Apply stays disabled until a grid is supplied.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("Pattern", selection: $viewModel.preset) {
                ForEach(BeatSpeedPatternPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                Stepper("Fast: \(String(format: "%.2f", viewModel.fastRate))×", value: $viewModel.fastRate, in: 0.1...8.0, step: 0.25)
                    .controlSize(.small)
                Stepper("Slow: \(String(format: "%.2f", viewModel.slowRate))×", value: $viewModel.slowRate, in: 0.1...8.0, step: 0.25)
                    .controlSize(.small)
            }
            .help("Fast and slow rates for the alternating pattern. The 3-step pattern uses fast, 1.0×, then slow.")

            Text("Beats: " + viewModel.previewRates().enumerated().map { "Beat \($0.offset + 1): \(String(format: "%.2f", $0.element))×" }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Button("Apply beat speed") { viewModel.apply() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!viewModel.canApply)
                    .help("Apply the alternating fast/slow speed curve to the selected clip, one rate per beat. Later clips ripple by the duration change.")
                if let old = viewModel.lastAppliedOldDuration,
                   let new = viewModel.lastAppliedNewDuration,
                   let delta = viewModel.durationDelta {
                    Text("\(viewModel.lastAppliedClipName ?? "Clip"): \(String(format: "%.2f", old))s → \(String(format: "%.2f", new))s (\(delta >= 0 ? "+" : "")\(String(format: "%.2f", delta))s)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
            }

            if let error = viewModel.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }
}
