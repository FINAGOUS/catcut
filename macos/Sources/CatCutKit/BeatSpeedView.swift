import AVFoundation
import CoreMedia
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
// write it into its own timeline state. The beat grid is detected on
// demand from the selected clip's audio (`BeatGridSampleReader` + the
// S4 `BeatDetector`); until a grid is found Apply stays disabled
// (never a fake grid).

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
    /// The selected clip's original media file (supplied by the
    /// mounting panel). Beat detection reads its audio; nil when the
    /// clip has no media.
    public var mediaURL: URL?
    /// Set while a detection run is in flight.
    @Published public private(set) var isDetectingBeats = false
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
        mediaURL: URL? = nil,
        onDocumentChanged: ((TimelineDocument) -> Void)? = nil
    ) {
        self.document = document
        self.selectedClipID = selectedClipID
        self.grid = grid
        self.mediaURL = mediaURL
        self.onDocumentChanged = onDocumentChanged
    }

    /// Detects the beat grid from the selected clip's audio (S9 merge:
    /// the grid source S9b flagged as missing). Reads raw samples via
    /// AVAssetReader and runs the S4 `BeatDetector`. Honest failure:
    /// no audio, unreadable file, or no beats → `lastError`, grid
    /// stays nil, Apply stays disabled.
    public func detectBeats() async {
        guard !isDetectingBeats else { return }
        guard let mediaURL else {
            lastError = "No audio file for the selected clip — beat detection needs the clip's media."
            return
        }
        isDetectingBeats = true
        defer { isDetectingBeats = false }
        // Hoisted out of the guard: a trailing closure in a guard
        // condition hides the `else` from the parser.
        let read = await Task.detached {
            await BeatGridSampleReader.samples(for: mediaURL)
        }.value
        guard let (samples, sampleRate) = read else {
            lastError = "Could not read audio from the selected clip."
            return
        }
        do {
            let detected = try BeatDetector.detect(samples: samples, sampleRate: sampleRate)
            grid = detected
            lastError = nil
        } catch {
            lastError = "No beat grid found in this clip: \(error.localizedDescription)"
        }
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
        mediaURL: URL? = nil,
        onDocumentChanged: ((TimelineDocument) -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: BeatSpeedViewModel(
            document: document,
            selectedClipID: selectedClipID,
            grid: grid,
            mediaURL: mediaURL,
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
                HStack {
                    Button(viewModel.isDetectingBeats ? "Detecting beats…" : "Detect beats") {
                        Task { await viewModel.detectBeats() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.mediaURL == nil || viewModel.isDetectingBeats)
                    Text(viewModel.mediaURL == nil
                        ? "No audio file for the selected clip — beat detection needs the clip's media."
                        : "Detect the beat grid from the selected clip's audio first. Apply stays disabled until a grid is found.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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

// MARK: - Beat grid sample reader (S9 merge glue)

/// Reads raw mono Float samples for beat detection.
/// Mirrors `WaveformGenerator`'s AVAssetReader setup but keeps the raw
/// samples instead of reducing them to peaks. Capped at ~120 s so a
/// long music bed cannot allocate unbounded memory.
enum BeatGridSampleReader {
    static func samples(for url: URL, capSeconds: Double = 120) async -> (samples: [Float], sampleRate: Double)? {
        let asset = AVAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { return nil }
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        let maxSamples = Int(44100 * capSeconds)
        var samples: [Float] = []
        samples.reserveCapacity(min(maxSamples, 44100 * 10))
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPointer)
            guard status == kCVReturnSuccess, let ptr = dataPointer else { continue }
            let count = length / MemoryLayout<Float>.size
            ptr.withMemoryRebound(to: Float.self, capacity: count) { rebound in
                samples.append(contentsOf: UnsafeBufferPointer(start: rebound, count: count))
            }
            if samples.count >= maxSamples { break }
        }
        reader.cancelReading()
        guard !samples.isEmpty else { return nil }
        if samples.count > maxSamples { samples = Array(samples.prefix(maxSamples)) }
        return (samples, 44100)
    }
}
