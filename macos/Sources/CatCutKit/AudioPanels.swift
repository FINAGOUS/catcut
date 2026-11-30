import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Audio / subtitle / export panels (S4)
//
// SwiftUI panels wired into the S0 docking shell (see Panels.swift).
// The view models are headless-testable: role mix state, meter math,
// EQ/compressor/ducking/voice settings, subtitle cue editing, and the
// export dialog state live in plain Swift; SwiftUI only renders them.

// MARK: - Mixer view model

public final class MixerViewModel: ObservableObject {
    @Published public var mix: AudioMixSettings = AudioMixSettings()
    /// Live peak levels per role (dBFS), fed by the preview pipeline.
    @Published public var rolePeakDb: [String: Double] = [:]
    @Published public var masterPeakDb: Double = -120

    public init() {}

    public func ensureRoles(_ roles: [String]) {
        for role in roles where !mix.roles.contains(where: { $0.role == role }) {
            mix.roles.append(RoleMixSettings(role: role))
        }
    }

    public func setGain(role: String, db: Double) {
        if let index = mix.roles.firstIndex(where: { $0.role == role }) {
            mix.roles[index].gainDb = min(12, max(-60, db))
        } else {
            mix.roles.append(RoleMixSettings(role: role, gainDb: db))
        }
    }

    public func setPan(role: String, pan: Double) {
        if let index = mix.roles.firstIndex(where: { $0.role == role }) {
            mix.roles[index].pan = min(1, max(-1, pan))
        } else {
            mix.roles.append(RoleMixSettings(role: role, pan: pan))
        }
    }

    public func toggleMute(role: String) {
        if let index = mix.roles.firstIndex(where: { $0.role == role }) {
            mix.roles[index].muted.toggle()
        }
    }

    public func toggleSolo(role: String) {
        if let index = mix.roles.firstIndex(where: { $0.role == role }) {
            mix.roles[index].soloed.toggle()
        }
    }

    /// Updates live meter levels from a mixed stereo buffer.
    public func updateMeters(mix mixBuffer: PCMBuffer, stems: [String: PCMBuffer]) {
        masterPeakDb = gainToDb(peakAmplitude(mixBuffer.channel(0) + mixBuffer.channel(1)))
        var levels: [String: Double] = [:]
        for (role, stem) in stems {
            levels[role] = gainToDb(max(peakAmplitude(stem.channel(0)), peakAmplitude(stem.channel(1))))
        }
        rolePeakDb = levels
    }
}

// MARK: - Mixer panel view

public struct MixerPanelView: View {
    @StateObject private var mixer = MixerViewModel()
    @State private var roles: [String] = ClipRole.builtIn

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Mixer").font(.headline)
            ForEach(roles, id: \.self) { role in
                let settings = mixer.mix.settings(for: role)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(role.capitalized).font(.subheadline).bold()
                        Spacer()
                        Text("\(String(format: "%.1f", settings.gainDb)) dB")
                            .font(.caption).monospaced()
                        Button(settings.muted ? "Unmute" : "Mute") { mixer.toggleMute(role: role) }
                            .font(.caption)
                        Button(settings.soloed ? "Unsolo" : "Solo") { mixer.toggleSolo(role: role) }
                            .font(.caption)
                    }
                    Slider(value: Binding(
                        get: { settings.gainDb },
                        set: { mixer.setGain(role: role, db: $0) }),
                        in: -60...12, step: 0.5)
                    HStack {
                        Text("L").font(.caption)
                        Slider(value: Binding(
                            get: { settings.pan },
                            set: { mixer.setPan(role: role, pan: $0) }),
                            in: -1...1, step: 0.05)
                        Text("R").font(.caption)
                    }
                    LevelBarView(levelDb: mixer.rolePeakDb[role] ?? -120)
                }
                Divider()
            }
            HStack {
                Text("Master").bold()
                Spacer()
                Text("\(String(format: "%.1f", mixer.masterPeakDb)) dBFS")
                    .font(.caption).monospaced()
            }
            LevelBarView(levelDb: mixer.masterPeakDb)
            HStack {
                Text("Loudness target").font(.caption)
                TextField("−16", value: Binding(
                    get: { mixer.mix.master.loudnessTargetLufs },
                    set: { mixer.mix.master.loudnessTargetLufs = min(-1, max(-40, $0)) }),
                    format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                Text("LUFS").font(.caption)
                Toggle("Normalize", isOn: $mixer.mix.normalizeToTarget)
                    .font(.caption)
            }
            Text("Finished loudness is measured and normalized to the target (default −16 LUFS) on export; the report shows before/after.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(10)
    }
}

/// Horizontal level bar: green below −18, amber to −6, red above.
public struct LevelBarView: View {
    public var levelDb: Double

    public init(levelDb: Double) { self.levelDb = levelDb }

    public var body: some View {
        GeometryReader { geometry in
            let fraction = min(1, max(0, (levelDb + 60) / 60))
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.gray.opacity(0.25))
                Rectangle()
                    .fill(levelDb > -6 ? Color.red : (levelDb > -18 ? Color.orange : Color.green))
                    .frame(width: geometry.size.width * fraction)
            }
        }
        .frame(height: 8)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - Audio effects panel

public final class AudioEffectsViewModel: ObservableObject {
    @Published public var clipAudio = ClipAudioSettings()
    @Published public var ducking = DuckingSettings()
    @Published public var audioType: AudioType = .dialogue
    @Published public var repairNote: String? = nil

    public init() {}

    public func applyAudioType(_ type: AudioType) {
        audioType = type
        clipAudio.type = type
    }

    /// De-reverb is v1-not-done: the button reports it instead of
    /// pretending to work.
    public func requestDeReverb() {
        repairNote = AudioError.deReverbNotAvailable.localizedDescription
    }
}

public struct AudioEffectsPanelView: View {
    @StateObject private var model = AudioEffectsViewModel()

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Audio Effects").font(.headline)
            Picker("Audio type", selection: $model.audioType) {
                ForEach(AudioType.allCases, id: \.self) { type in
                    Text(type.displayName).tag(type)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: model.audioType) { _, new in model.applyAudioType(new) }
            Text("One-click processing: \(model.audioType.displayName) preset (EQ + compressor + denoise + loudness target).")
                .font(.caption).foregroundStyle(.secondary)

            Group {
                Text("EQ").font(.subheadline).bold()
                HStack {
                    Text("Low-cut").font(.caption)
                    Slider(value: Binding(
                        get: { Double(model.clipAudio.eq?.bands.first { $0.kind == .highPass }?.frequency ?? 80) },
                        set: { freq in
                            var eq = model.clipAudio.eq ?? EQSettings()
                            eq.bands.removeAll { $0.kind == .highPass }
                            eq.bands.append(EQBand(kind: .highPass, frequency: freq))
                            model.clipAudio.eq = eq
                        }), in: 20...1000)
                    Text("Hz").font(.caption)
                }
                Text("Compressor").font(.subheadline).bold()
                HStack {
                    Text("Threshold").font(.caption)
                    Slider(value: Binding(
                        get: { Double(model.clipAudio.compressor?.thresholdDb ?? -20) },
                        set: { v in
                            var c = model.clipAudio.compressor ?? CompressorSettings()
                            c.thresholdDb = v
                            model.clipAudio.compressor = c
                        }), in: -60...0)
                }
                HStack {
                    Text("Ratio").font(.caption)
                    Slider(value: Binding(
                        get: { Double(model.clipAudio.compressor?.ratio ?? 4) },
                        set: { v in
                            var c = model.clipAudio.compressor ?? CompressorSettings()
                            c.ratio = v
                            model.clipAudio.compressor = c
                        }), in: 1...20)
                }
            }

            Group {
                Text("Ducking (voice lowers music)").font(.subheadline).bold()
                Toggle("Enable ducking", isOn: $model.ducking.enabled)
                HStack {
                    Text("Threshold").font(.caption)
                    Slider(value: $model.ducking.thresholdDb, in: -60...0)
                }
                HStack {
                    Text("Ratio").font(.caption)
                    Slider(value: $model.ducking.ratio, in: 1...20)
                }
            }

            Group {
                Text("Voice change").font(.subheadline).bold()
                HStack {
                    Text("Pitch").font(.caption)
                    Slider(value: Binding(
                        get: { Double(model.clipAudio.voice?.pitchSemitones ?? 0) },
                        set: { v in
                            var voice = model.clipAudio.voice ?? VoiceSettings()
                            voice.pitchSemitones = v
                            model.clipAudio.voice = voice
                        }), in: -12...12, step: 1)
                    Text("\(Int(model.clipAudio.voice?.pitchSemitones ?? 0)) st").font(.caption).monospaced()
                }
                HStack {
                    Text("Reverb").font(.caption)
                    Slider(value: Binding(
                        get: { Double(model.clipAudio.voice?.reverbMix ?? 0) },
                        set: { v in
                            var voice = model.clipAudio.voice ?? VoiceSettings()
                            voice.reverbMix = v
                            model.clipAudio.voice = voice
                        }), in: 0...1)
                }
                HStack {
                    Text("Echo").font(.caption)
                    Slider(value: Binding(
                        get: { Double(model.clipAudio.voice?.echoMix ?? 0) },
                        set: { v in
                            var voice = model.clipAudio.voice ?? VoiceSettings()
                            voice.echoMix = v
                            model.clipAudio.voice = voice
                        }), in: 0...1)
                }
            }

            Group {
                Text("Repair").font(.subheadline).bold()
                Toggle("Denoise (export chain)", isOn: Binding(
                    get: { model.clipAudio.denoise?.enabled ?? false },
                    set: { v in
                        var d = model.clipAudio.denoise ?? AudioDenoiseSettings()
                        d.enabled = v
                        model.clipAudio.denoise = d
                    }))
                Button("De-reverb") { model.requestDeReverb() }
                if let note = model.repairNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                Text("Vocal separation v1 is centre-channel cancellation (not AI); Demucs-level AI separation is a later item.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(10)
    }
}

// MARK: - Subtitle panel

public final class SubtitlePanelViewModel: ObservableObject {
    @Published public var track = SubtitleTrack()
    @Published public var autoSubtitleError: String? = nil
    @Published public var isTranscribing: Bool = false

    public init() {}

    public func addCue(start: Double, end: Double, primary: String, secondary: String? = nil) {
        track.cues.append(SubtitleCue(startSeconds: start, endSeconds: end, primary: primary, secondary: secondary))
        track.cues.sort { $0.startSeconds < $1.startSeconds }
    }

    public func deleteCue(id: UUID) {
        track.cues.removeAll { $0.id == id }
    }

    /// S8: selected text style preset (plan §1.5-1). Applying writes
    /// the preset id into every cue's `style` field.
    @Published public var selectedTextStyleId: String = TextStylePresets.defaultStyle.id

    @discardableResult
    public func applySelectedTextStyle() -> Int {
        guard let style = TextStylePresets.preset(id: selectedTextStyleId) else { return 0 }
        return TextStylePresets.apply(style, to: &track)
    }

    /// Auto-subtitles (S10): transcribes the clip's speech on device
    /// and appends the returned cues — with per-word timings — to the
    /// panel's track. The caller commits the track to the document
    /// (see the Auto-subtitle button below).
    public func runAutoSubtitle(audioURL: URL) async {
        isTranscribing = true
        autoSubtitleError = nil
        defer { isTranscribing = false }
        do {
            let cues = try await AutoSubtitleService.transcribe(
                audioURL: audioURL, locale: Locale(identifier: track.primaryLanguage))
            var updated = track
            updated.cues.append(contentsOf: cues)
            updated.cues.sort { $0.startSeconds < $1.startSeconds }
            track = updated
        } catch {
            autoSubtitleError = error.localizedDescription
        }
    }
}

public struct SubtitlePanelView: View {
    @StateObject private var model = SubtitlePanelViewModel()
    @EnvironmentObject var docking: DockingManager

    public init() {}

    /// The selected timeline clip's original audio file, for
    /// auto-subtitling. Images have no speech; unselected or
    /// adjustment-layer clips have no media.
    private var selectedClipAudioURL: URL? {
        guard let clip = docking.timeline?.selectedClip,
              let mediaId = clip.mediaId,
              let item = docking.mediaLibrary.items.first(where: { $0.id == mediaId }),
              item.kind == .video || item.kind == .audio else { return nil }
        return docking.mediaLibrary.originalURL(for: item)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Subtitles").font(.headline)
            HStack {
                Button("Auto-subtitle…") {
                    guard let url = selectedClipAudioURL else { return }
                    Task {
                        await model.runAutoSubtitle(audioURL: url)
                        // The exporter burns in from
                        // `TimelineDocument.subtitles`, so commit the
                        // transcribed track (same as "Apply style").
                        docking.timeline?.document.commitSubtitleTrack(model.track)
                    }
                }
                .disabled(model.isTranscribing || selectedClipAudioURL == nil)
                .help("Transcribe the selected clip's speech into subtitles")
                Picker("Format", selection: $model.track.sidecarFormat) {
                    ForEach(SidecarFormat.allCases, id: \.self) { format in
                        Text(format.rawValue.uppercased()).tag(format)
                    }
                }
                .pickerStyle(.segmented)
            }
            if let error = model.autoSubtitleError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            Picker("Output", selection: $model.track.mode) {
                Text("Sidecar").tag(SubtitleOutputMode.sidecar)
                Text("Burn-in").tag(SubtitleOutputMode.burnIn)
            }
            .pickerStyle(.segmented)
            TextStylePresetPickerView(selectedStyleId: $model.selectedTextStyleId)
            Button("Apply style to all cues") {
                _ = model.applySelectedTextStyle()
                // S9 merge: commit the styled track to the document —
                // the exporter burns in from `TimelineDocument.subtitles`,
                // and nothing else ever committed this panel's local track.
                docking.timeline?.document.commitSubtitleTrack(model.track)
            }
                .buttonStyle(.bordered).controlSize(.small)
            HStack {
                Text("Second language").font(.caption)
                TextField("e.g. en-US (optional)", text: Binding(
                    get: { model.track.secondaryLanguage ?? "" },
                    set: { model.track.secondaryLanguage = $0.isEmpty ? nil : $0 }))
                    .textFieldStyle(.roundedBorder)
            }
            Text("Dual subtitles: primary + second language (ASS dual styles; SRT/VTT merge both lines into one cue).")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach(model.track.cues, id: \.id) { cue in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(String(format: "%.2f", cue.startSeconds))s – \(String(format: "%.2f", cue.endSeconds))s")
                            .font(.caption).monospaced()
                        Text(cue.primary)
                        if let secondary = cue.secondary {
                            Text(secondary).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet { model.deleteCue(id: model.track.cues[index].id) }
                }
            }
            .frame(minHeight: 120)
            Spacer()
        }
        .padding(10)
    }
}

// MARK: - Export dialog (S7: non-modal background export)
//
// The dialog is presented as a sheet; Export starts a background job
// (BackgroundExportManager) and closes at once — the user keeps
// editing while the export runs, and progress shows in the timeline
// header. There is no modal export path any more.

public struct ExportDialogView: View {
    @ObservedObject var model: ExportViewModel
    public var onExport: () -> Void
    public var onCancel: () -> Void

    public init(model: ExportViewModel, onExport: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.model = model
        self.onExport = onExport
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export").font(.title2).bold()
            Picker("Preset", selection: $model.preset) {
                ForEach(ExportPreset.builtIns + model.customPresets, id: \.id) { preset in
                    Text(preset.name).tag(preset)
                }
            }
            if model.preset.isPseudoHDR {
                Text("Pseudo-HDR: H.265 + PQ + 10-bit tagging. The dynamic range does not increase for SDR sources.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Bitrate", selection: $model.bitrateTier) {
                Text("Lower").tag(BitrateTier.low)
                Text("Recommended").tag(BitrateTier.recommended)
                Text("Higher").tag(BitrateTier.high)
            }
            .pickerStyle(.segmented)
            Picker("Mode", selection: $model.mode) {
                Text("Video + audio").tag(ExportMode.normal)
                Text("Video only").tag(ExportMode.videoOnly)
                Text("Audio only").tag(ExportMode.audioOnly)
                Text("Subtitles only").tag(ExportMode.subtitleOnly)
            }
            .pickerStyle(.segmented)
            Toggle("Include chapters (timeline markers)", isOn: $model.includeChapters)
            Toggle("Inject Spherical V2 (360°)", isOn: $model.includeSpherical)
                // S9d merge: frame interpolation + AI upscale switches (Lanczos real; AI keeps its honest error).
                ExportFrameEnhancementOptionsView(model: model)
            HStack {
                Text("Output:").font(.caption)
                Text(model.outputURL.path).font(.caption).monospaced().lineLimit(1).truncationMode(.middle)
            }
            if model.isExporting {
                ProgressView(value: model.progress)
                Text("Exporting… \(Int(model.progress * 100))%")
                    .font(.caption)
            }
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if let report = model.lastReport {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Done: \(report.videoCodec), \(report.encoderNote)")
                    if let after = report.loudnessAfterLufs {
                        Text("Loudness: \(String(format: "%.2f", report.loudnessBeforeLufs ?? 0)) → \(String(format: "%.2f", after)) LUFS")
                    }
                    if report.chaptersWritten > 0 {
                        Text("Chapters written: \(report.chaptersWritten)")
                    }
                    if report.sphericalWritten {
                        Text("Spherical V2 injected.")
                    }
                    ForEach(report.warnings, id: \.self) { warning in
                        Text(warning).foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }
            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                Button("Export in Background") { onExport() }
                    .disabled(model.isExporting || model.validate() != nil)
                    .keyboardShortcut(.defaultAction)
            }
            Text("Runs in the background — you can keep editing while it exports; progress shows in the timeline header.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 480)
    }
}
