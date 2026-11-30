import Foundation
import SwiftUI

// MARK: - AI automation panel (S6, wired into the render path in S7)
//
// One panel for all eleven S6 functions. The engine lives in
// AIAutomation.swift (pure model code, fully XCTest-covered); this file
// is only wiring: run the analysis on the selected clip, show the
// result, and register the plan on the document (`aiEffects`), where
// the shared render path applies it in preview and export alike.
// Interpolation and AI upscaling are still engine-level only (see
// their notes); everything else the panel registers is really rendered.

@MainActor
public final class AIAutomationViewModel: ObservableObject {
    @Published public var sceneThreshold = SceneSplitDetector.defaultThreshold
    @Published public var status = "Pick a clip on the timeline, then run an analysis."
    @Published public var cutPoints: [Double] = []
    @Published public var classifications: [(startSeconds: Double, classification: AudioClassification)] = []
    @Published public var silences: [SilenceRange] = []
    @Published public var silenceThresholdDb = -50.0
    @Published public var silenceMinDuration = 0.3
    @Published public var silenceMode: SilenceEditMode = .delete
    @Published public var trajectory: [TrackedPoint] = []
    @Published public var lostFrames = 0
    @Published public var reframeWindows: [ReframeWindow] = []
    @Published public var reframeSampleRate = 4.0
    @Published public var interpolateSummary = ""
    @Published public var scriptText = ""
    @Published public var objectTracked = 0
    @Published public var objectLost = 0
    @Published public var objectPoints: [ObjectTrackPoint] = []
    @Published public var objectSampleRate = 4.0
    @Published public var objectFrameWidth = 0
    @Published public var objectFrameHeight = 0
    @Published public var boxCenterX = 0.5
    @Published public var boxCenterY = 0.5
    @Published public var boxWidth = 0.2
    @Published public var boxHeight = 0.2
    @Published public var cloneLaneCount = 2
    @Published public var cloneOffsetSeconds = 2.0
    @Published public var isRunning = false
    @Published public var beatWarning: String? = nil

    public let upscaleStatus: String = {
        if SuperResolution.bundledModelAvailable {
            return "AI super-resolution model bundled — 4× on-device upscale available at export."
        }
        return "AI super-resolution model not available — no CoreML model is bundled in this build. Lanczos upscale is available at export instead; it sharpens nothing beyond resampling."
    }()
    public let morphNote = MorphCut.qualityNote
    public let interpolationNote =
        "Frame interpolation is block-motion-compensated blending, not optical flow and not Adobe quality. It runs at export; the preview is unchanged."

    private weak var docking: DockingManager?

    public init() {}

    public func attach(docking: DockingManager) {
        self.docking = docking
    }

    // MARK: Selection

    private var timeline: TimelineViewModel? { docking?.timeline }

    private var selectedClip: S2Clip? {
        guard let timeline else { return nil }
        return timeline.selectedClip ?? timeline.document.mainStoryline.first
    }

    private func selectedItem(for clip: S2Clip) -> MediaItem? {
        guard let id = clip.activeMediaId else { return nil }
        return docking?.mediaLibrary.items.first { $0.id == id }
    }

    private func requireClip() -> (clip: S2Clip, item: MediaItem)? {
        guard let clip = selectedClip else {
            status = "No clip on the timeline yet."
            return nil
        }
        guard let item = selectedItem(for: clip) else {
            status = "Selected clip “\(clip.name)” has no media file to analyse."
            return nil
        }
        return (clip, item)
    }

    /// Thumbnails sampled across the clip (0.5 s steps, max 120), as RGBA.
    private func sampledFrames(clip: S2Clip, item: MediaItem, step: Double = 0.5, maxSamples: Int = 120) async -> [(time: Double, rgba: [UInt8], width: Int, height: Int)] {
        let url = URL(fileURLWithPath: item.path)
        let duration = max(0.1, clip.durationSeconds)
        let count = min(maxSamples, max(2, Int(duration / step) + 1))
        var out: [(Double, [UInt8], Int, Int)] = []
        for i in 0..<count {
            let local = Double(i) * duration / Double(max(1, count - 1))
            let sourceTime = clip.inSeconds + local
            guard let cg = await ThumbnailGenerator.thumbnail(url: url, at: sourceTime, maxDimension: 320),
                  let rgba = ColorRender.rgbaBytes(of: cg) else { continue }
            out.append((clip.startSeconds + local, rgba.bytes, rgba.width, rgba.height))
        }
        return out
    }

    // MARK: 1. Scene split

    public func detectScenes() async {
        guard let (clip, item) = requireClip() else { return }
        isRunning = true
        defer { isRunning = false }
        let frames = await sampledFrames(clip: clip, item: item)
        guard frames.count >= 2 else {
            status = "Could not decode frames from “\(item.name)”."
            return
        }
        var scores: [Double] = []
        for i in 0..<(frames.count - 1) {
            guard frames[i].width == frames[i + 1].width, frames[i].height == frames[i + 1].height else { continue }
            scores.append((try? SceneSplitDetector.score(between: frames[i].rgba, and: frames[i + 1].rgba)) ?? 0)
        }
        let step = clip.durationSeconds / Double(max(1, frames.count - 1))
        do {
            // Scores are per 0.5 s sample step, not per video frame.
            let cuts = try SceneSplitDetector.cutPoints(scores: scores, frameRate: 1 / step, threshold: sceneThreshold)
            cutPoints = cuts
            let segments = SceneSplitDetector.segments(cutPoints: cuts, durationSeconds: clip.durationSeconds)
            status = "Scene split: \(cuts.count) cut(s), \(segments.count) segment(s) in “\(clip.name)” (threshold \(String(format: "%.2f", sceneThreshold)))."
        } catch {
            status = error.localizedDescription
        }
    }

    public func splitIntoSegments() {
        guard let timeline, let clip = selectedClip else {
            status = "No clip selected to split."
            return
        }
        let cuts = cutPoints.filter { $0 > clip.startSeconds + 0.01 && $0 < clip.endSeconds - 0.01 }.sorted()
        guard !cuts.isEmpty else {
            status = "No cut points inside the selected clip — run Detect scenes first."
            return
        }
        var currentId = clip.id
        var made = 0
        for cut in cuts {
            do {
                currentId = try timeline.document.splitMain(id: currentId, at: cut).id
                made += 1
            } catch {
                status = "Split stopped at \(String(format: "%.2f", cut)) s: \(error.localizedDescription)"
                return
            }
        }
        status = "Split “\(clip.name)” into \(made + 1) segments."
        cutPoints = []
    }

    // MARK: 2. Classification + 10. silence detection

    public func classifyAudio() async {
        guard let (_, item) = requireClip() else { return }
        isRunning = true
        defer { isRunning = false }
        guard let samples = await AudioSampleReader.readMono(url: URL(fileURLWithPath: item.path)) else {
            status = "“\(item.name)” has no readable audio track."
            return
        }
        classifications = AudioClassifier.classifySegments(samples: samples, sampleRate: AudioSampleReader.sampleRate)
        let summary = classifications.map { "\($0.classification.label.rawValue)@\(String(format: "%.0f", $0.startSeconds))s" }.joined(separator: ", ")
        status = "Audio classification (\(classifications.count) segments): \(summary). Low-confidence segments are labelled unknown, never guessed."
    }

    public func detectSilence() async {
        guard let (_, item) = requireClip() else { return }
        isRunning = true
        defer { isRunning = false }
        guard let samples = await AudioSampleReader.readMono(url: URL(fileURLWithPath: item.path)) else {
            status = "“\(item.name)” has no readable audio track."
            return
        }
        silences = SilenceDetector.detect(
            samples: samples, sampleRate: AudioSampleReader.sampleRate,
            thresholdDb: silenceThresholdDb, minDurationSeconds: silenceMinDuration)
        if silences.isEmpty {
            status = "No silence longer than \(String(format: "%.1f", silenceMinDuration)) s found."
        } else {
            let total = silences.reduce(0) { $0 + $1.durationSeconds }
            status = "Found \(silences.count) silence span(s), \(String(format: "%.1f", total)) s total. Trailing silence is kept."
        }
    }

    public func applySilenceRemoval() {
        guard let timeline else {
            status = "No timeline open."
            return
        }
        guard !silences.isEmpty else {
            status = "Nothing to remove — run Detect silence first."
            return
        }
        do {
            let result = try SilenceEdit.apply(to: timeline.document, silences: silences, mode: silenceMode)
            timeline.document = result.document
            beatWarning = result.beatWarning
            status = "Silence removal: \(String(format: "%.1f", result.removedSeconds)) s removed, timeline is now \(String(format: "%.1f", result.newDurationSeconds)) s. \(result.shiftedSubtitleCount) subtitle cue(s), \(result.shiftedMarkerCount) marker(s) shifted. \(result.beatWarning)"
            silences = []
        } catch {
            status = error.localizedDescription
        }
    }

    // MARK: 3. Subject tracking + 4. reframe

    public func trackSubject() async {
        guard let (clip, item) = requireClip() else { return }
        isRunning = true
        defer { isRunning = false }
        let frames = await sampledFrames(clip: clip, item: item, step: 0.25, maxSamples: 60)
        guard !frames.isEmpty else {
            status = "Could not decode frames from “\(item.name)”."
            return
        }
        var masks: [PortraitMask?] = []
        for frame in frames {
            guard let cg = ColorRender.cgImage(fromRGBA: frame.rgba, width: frame.width, height: frame.height) else {
                masks.append(nil)
                continue
            }
            masks.append(try? await VisionPortraitSegmentation.segment(cg))
        }
        let step = clip.durationSeconds / Double(max(1, frames.count - 1))
        trajectory = SubjectTracker.track(masks: masks, frameRate: 1 / max(step, 0.01))
        lostFrames = trajectory.filter { if case .lost = $0 { return true }; return false }.count
        status = "Subject tracking: \(trajectory.count - lostFrames)/\(trajectory.count) frames found, \(lostFrames) lost (marked lost, never invented). Single portrait subject only."
    }

    public func planReframe() {
        guard !trajectory.isEmpty else {
            status = "Run Track subject first — the reframe window follows its trajectory."
            return
        }
        guard let timeline, let clip = selectedClip else { return }
        // The trajectory was sampled at ~0.25 s steps, not at the
        // timeline frame rate: index the plan by the tracking sample
        // rate, or the windows would run out in the first second.
        let sampleRate = clip.durationSeconds > 0
            ? Double(max(1, trajectory.count - 1)) / clip.durationSeconds
            : timeline.document.frameRate
        reframeWindows = ReframePlanner.plan(
            trajectory: trajectory, frameRate: sampleRate, silenceRanges: silences,
            sourceWidth: Double(timeline.document.canvasWidth), sourceHeight: Double(timeline.document.canvasHeight))
        reframeSampleRate = sampleRate
        if let first = reframeWindows.first, let last = reframeWindows.last {
            status = "Reframe plan: \(reframeWindows.count) windows, 9:16, zoom \(String(format: "%.2f", first.zoom)) → \(String(format: "%.2f", last.zoom)) (max 1.35). Apply sets the canvas to 1080x1920; the per-frame crop windows then apply in preview and export."
        }
    }

    public func applyReframe() {
        guard let timeline, !reframeWindows.isEmpty else {
            status = "Run Plan reframe first."
            return
        }
        guard let clip = selectedClip else {
            status = "No clip selected to reframe."
            return
        }
        timeline.document.canvasWidth = 1080
        timeline.document.canvasHeight = 1920
        var effects = timeline.document.aiEffects ?? AIEffects()
        effects.reframe = ReframePlan(
            clipId: clip.id, frameRate: reframeSampleRate, windows: reframeWindows)
        timeline.document.aiEffects = effects
        timeline.document.markers.append(TimelineMarker(
            timeSeconds: timeline.playheadSeconds, text: "9:16 reframe applied (follow windows: \(reframeWindows.count))"))
        status = "Canvas set to 1080x1920 (9:16). The follow windows are registered on “\(clip.name)” and crop the frame in preview and export."
    }

    // MARK: 5. Frame interpolation

    public func planInterpolation() {
        guard let (clip, item) = requireClip() else { return }
        let sourceFps = item.frameRate ?? 30
        let sourceFrames = Int((clip.durationSeconds * sourceFps).rounded())
        let targetFrames = FrameInterpolator.frameCount(sourceFrames: sourceFrames, sourceFps: sourceFps, targetFps: 60)
        interpolateSummary = "\(Int(sourceFps)) fps → 60 fps: \(sourceFrames) frames become \(targetFrames) (duration unchanged). \(interpolationNote)"
        status = interpolateSummary
    }

    // MARK: 6. Upscaling (honest: no model bundled)

    public func checkUpscale() {
        let message = upscaleStatus
        status = message + " Lanczos 1080p/4K targets are available at export."
    }

    // MARK: 7. Script-to-video

    public func assembleScript() {
        guard let timeline else {
            status = "No timeline open."
            return
        }
        let lines = scriptText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { ScriptLine(text: $0) }
        do {
            let assembly = try ScriptToVideo.assemble(lines: lines)
            let known = Set(docking?.mediaLibrary.items.map { $0.id } ?? [])
            let built = try ScriptToVideo.buildDocument(assembly: assembly, knownMediaIds: known)
            let base = timeline.document.durationSeconds
            for var clip in built.mainStoryline {
                clip.startSeconds += base
                try timeline.document.appendMain(clip)
            }
            for marker in built.markers {
                timeline.document.markers.append(TimelineMarker(
                    timeSeconds: marker.timeSeconds + base, text: marker.text))
            }
            status = "Script-to-video: \(assembly.segments.count) segment(s), \(String(format: "%.1f", assembly.totalDurationSeconds)) s, appended at \(String(format: "%.1f", base)) s. Durations are estimated from character count; add TTS audio to hear the narration."
        } catch {
            status = error.localizedDescription
        }
    }

    // MARK: 7b. Script-to-video with TTS narration

    /// Assembles the script with real TTS narration: each line is
    /// synthesized (system voice, no cloud), its measured duration drives
    /// the segment length, and the WAV lands as a narration-role audio
    /// clip connected to its segment. A synthesis failure leaves the
    /// timeline untouched and reports the line — no silent fake audio.
    public func assembleScriptWithNarration(language: String = ScriptToVideoTTS.defaultLanguage) async {
        guard let timeline else {
            status = "No timeline open."
            return
        }
        let lines = scriptText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { ScriptLine(text: $0) }
        guard !lines.isEmpty else {
            status = "Script-to-video: the script is empty."
            return
        }
        isRunning = true
        defer { isRunning = false }
        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCut-script-tts", isDirectory: true)
        do {
            let result = try await ScriptToVideoTTS.assemble(
                lines: lines, language: language, outputDirectory: outputDir)
            let base = timeline.document.durationSeconds
            for var clip in result.document.mainStoryline {
                clip.startSeconds += base
                try timeline.document.appendMain(clip)
            }
            for marker in result.document.markers {
                timeline.document.markers.append(TimelineMarker(
                    timeSeconds: marker.timeSeconds + base, text: marker.text))
            }
            // Narration track in the OPEN timeline (not the result's
            // track index — the open timeline may already have one).
            let narrationTrackIndex: Int
            if let existing = timeline.document.tracks.firstIndex(where: { $0.kind == .audio && $0.role == "narration" }) {
                narrationTrackIndex = existing
            } else {
                timeline.document.tracks.append(TimelineTrack(name: "A4 · Narration", kind: .audio, role: "narration"))
                narrationTrackIndex = timeline.document.tracks.count - 1
            }
            for connected in result.document.connectedClips {
                var clip = connected.clip
                clip.track = narrationTrackIndex
                try timeline.document.addConnectedClip(ConnectedClip(
                    clip: clip, anchorClipId: connected.anchorClipId,
                    anchorTimeSeconds: connected.anchorTimeSeconds,
                    offsetSeconds: connected.offsetSeconds))
            }
            docking?.mediaLibrary.items.append(contentsOf: ScriptToVideoTTS.mediaItems(for: result.narrations))
            status = "Script-to-video + TTS: \(result.narrations.count) narration clip(s), \(String(format: "%.1f", result.totalDurationSeconds)) s, appended at \(String(format: "%.1f", base)) s. Narration audio is real system-voice synthesis, on the narration role."
        } catch {
            status = error.localizedDescription
        }
    }

    // MARK: 8. Object tracking

    public func trackObject() async {
        guard let (clip, item) = requireClip() else { return }
        isRunning = true
        defer { isRunning = false }
        let frames = await sampledFrames(clip: clip, item: item, step: 0.25, maxSamples: 60)
        guard let first = frames.first else {
            status = "Could not decode frames from “\(item.name)”."
            return
        }
        let box = TrackedBox(
            centerX: boxCenterX * Double(first.width),
            centerY: boxCenterY * Double(first.height),
            width: boxWidth * Double(first.width),
            height: boxHeight * Double(first.height))
        do {
            let points = try ObjectTracker.trackColor(
                frames: frames.map { $0.rgba }, width: first.width, height: first.height, initialBox: box)
            objectPoints = points
            objectFrameWidth = first.width
            objectFrameHeight = first.height
            objectSampleRate = clip.durationSeconds > 0
                ? Double(max(1, frames.count - 1)) / clip.durationSeconds
                : 4.0
            objectTracked = points.filter { if case .tracked = $0 { return true }; return false }.count
            objectLost = points.count - objectTracked
            if objectLost == points.count {
                status = "Object tracking lost the target on every frame — the box may not match the target, or the target left the frame. Nothing was faked."
            } else {
                status = "Object tracking: \(objectTracked)/\(points.count) frames tracked, \(objectLost) lost. Apply sticker follow to register the path on the selected clip — it then follows in preview and export."
            }
        } catch {
            status = error.localizedDescription
        }
    }

    /// Registers the tracked path as a sticker-follow plan on the
    /// selected clip: the evaluator moves the clip's rect to the
    /// tracked centre each frame (lost frames hold position).
    public func applyStickerFollow() {
        guard let timeline, let clip = selectedClip else {
            status = "No clip selected for sticker follow."
            return
        }
        guard !objectPoints.isEmpty, objectFrameWidth > 0, objectFrameHeight > 0 else {
            status = "Run Track object first."
            return
        }
        let points = objectPoints.map { point -> StickerFollowPoint in
            switch point {
            case .tracked(let box, _):
                return StickerFollowPoint(
                    x: box.centerX / Double(objectFrameWidth),
                    y: box.centerY / Double(objectFrameHeight),
                    lost: false)
            case .lost:
                return StickerFollowPoint(x: 0, y: 0, lost: true)
            }
        }
        var effects = timeline.document.aiEffects ?? AIEffects()
        effects.stickerFollow = StickerFollowPlan(
            clipId: clip.id, frameRate: objectSampleRate, points: points)
        timeline.document.aiEffects = effects
        status = "Sticker follow registered on “\(clip.name)”: \(objectTracked) tracked frame(s), \(objectLost) lost (hold position). The clip follows the path in preview and export."
    }

    // MARK: 9. Clone effect

    public func applyClone() {
        guard let timeline, let clip = selectedClip else {
            status = "No clip selected to clone."
            return
        }
        do {
            let offsets = (0..<cloneLaneCount).map { Double($0) * cloneOffsetSeconds }
            try CloneEffect.validate(
                laneCount: cloneLaneCount,
                offsets: offsets,
                sourceDurationSeconds: clip.durationSeconds)
            // S7: register the composite on the document instead of
            // appending sequential copies — the shared render path
            // composes the lanes into one split-screen frame, in
            // preview and export alike. Offsets are relative to the
            // layer's current source time.
            var effects = timeline.document.aiEffects ?? AIEffects()
            effects.clone = CloneGroup(clipId: clip.id, laneCount: cloneLaneCount, offsets: offsets)
            timeline.document.aiEffects = effects
            status = "Clone registered on “\(clip.name)”: \(cloneLaneCount) lane(s) (offsets 0, \(String(format: "%.1f", cloneOffsetSeconds)) s, …). The split-screen composite renders in preview and export."
        } catch {
            status = error.localizedDescription
        }
    }

    // MARK: 11. Morph Cut

    public func checkMorphCut() {
        guard let timeline else {
            status = "No timeline open."
            return
        }
        let t = timeline.playheadSeconds
        let clips = timeline.document.mainStoryline.sorted { $0.startSeconds < $1.startSeconds }
        guard let index = clips.firstIndex(where: { abs($0.endSeconds - t) < 0.5 }),
              index + 1 < clips.count else {
            status = "Morph Cut: move the playhead onto a jump cut between two clips of the same file."
            return
        }
        do {
            try MorphCut.validate(clipA: clips[index], clipB: clips[index + 1])
            let frames = Int((MorphCutSettings().durationSeconds * timeline.document.frameRate).rounded())
            // S7: register the morph on the document — the shared render
            // path blends the frames in preview and export alike.
            let boundary = clips[index].endSeconds
            let duration = MorphCutSettings().durationSeconds
            let frameRate = max(1, timeline.document.frameRate)
            guard let mediaId = clips[index].activeMediaId else {
                status = "Morph Cut: the clips have no media."
                return
            }
            var effects = timeline.document.aiEffects ?? AIEffects()
            effects.morphCut = MorphCutPlan(
                boundarySeconds: boundary,
                durationSeconds: duration,
                mediaId: mediaId,
                beforeSourceTime: clips[index].sourceTime(at: boundary - 1 / frameRate),
                afterSourceTime: clips[index + 1].sourceTime(at: boundary + duration))
            timeline.document.aiEffects = effects
            status = "Morph Cut registered at \(String(format: "%.2f", boundary)) s: \(frames) interpolated frames over \(duration) s. The blend renders in preview and export. \(morphNote)"
        } catch {
            status = error.localizedDescription
        }
    }
}

// MARK: - Panel view

public struct AIAutomationPanelView: View {
    @EnvironmentObject var docking: DockingManager
    @StateObject private var viewModel = AIAutomationViewModel()

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("AI Automation — all local, nothing leaves this Mac.")
                    .font(.headline)
                Text(viewModel.status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let warning = viewModel.beatWarning {
                    Text(warning)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Group {
                    section("Scene split") {
                        HStack {
                            Text("Threshold")
                            Slider(value: $viewModel.sceneThreshold, in: 0.05...1.0, step: 0.05)
                            Text(String(format: "%.2f", viewModel.sceneThreshold)).monospacedDigit()
                        }
                        HStack {
                            Button("Detect scenes") { Task { await viewModel.detectScenes() } }
                                .disabled(viewModel.isRunning)
                            Button("Split into segments") { viewModel.splitIntoSegments() }
                                .disabled(viewModel.cutPoints.isEmpty)
                        }
                        if !viewModel.cutPoints.isEmpty {
                            Text("Cuts: " + viewModel.cutPoints.map { String(format: "%.2fs", $0) }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    section("Voice / music classification") {
                        Button("Classify audio (2 s segments)") { Task { await viewModel.classifyAudio() } }
                            .disabled(viewModel.isRunning)
                        if !viewModel.classifications.isEmpty {
                            Text(viewModel.classifications.map { item in
                                "\(item.classification.label.rawValue) (\(String(format: "%.0f", item.classification.confidence * 100))%)"
                            }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Local heuristics only. Low confidence → unknown, never a forced guess.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    section("Subject tracking + vertical reframe") {
                        HStack {
                            Button("Track subject") { Task { await viewModel.trackSubject() } }
                                .disabled(viewModel.isRunning)
                            Button("Plan 9:16 reframe") { viewModel.planReframe() }
                                .disabled(viewModel.trajectory.isEmpty)
                            Button("Apply 9:16") { viewModel.applyReframe() }
                                .disabled(viewModel.reframeWindows.isEmpty)
                        }
                        if !viewModel.trajectory.isEmpty {
                            Text("Tracked \(viewModel.trajectory.count - viewModel.lostFrames)/\(viewModel.trajectory.count) frames, \(viewModel.lostFrames) lost. Follow zoom 1.0–1.35, no push-in during silence.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    section("Frame interpolation") {
                        Button("Plan 24 → 60 fps") { viewModel.planInterpolation() }
                        Text(viewModel.interpolationNote).font(.caption).foregroundStyle(.secondary)
                        if !viewModel.interpolateSummary.isEmpty {
                            Text(viewModel.interpolateSummary).font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    section("Video upscaling") {
                        Button("Check upscaling") { viewModel.checkUpscale() }
                        Text(viewModel.upscaleStatus).font(.caption).foregroundStyle(.secondary)
                        Text("Targets: 1080p / 4K at export (Lanczos).").font(.caption).foregroundStyle(.secondary)
                    }

                    section("Script-to-video") {
                        TextEditor(text: $viewModel.scriptText)
                            .frame(height: 80)
                            .border(Color.secondary.opacity(0.3))
                        Text("One line per segment. Durations are estimated from character count (≈4.5 chars/s); snap to beats when a beat grid is available.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Assemble into timeline") { viewModel.assembleScript() }
                        Button("Assemble with TTS narration") { Task { await viewModel.assembleScriptWithNarration() } }
                            .disabled(viewModel.isRunning)
                    }

                    section("Object tracking") {
                        HStack {
                            Text("Box centre")
                            Slider(value: $viewModel.boxCenterX, in: 0.05...0.95, step: 0.05)
                            Text(String(format: "%.2f", viewModel.boxCenterX)).monospacedDigit()
                        }
                        HStack {
                            Text("Box size")
                            Slider(value: $viewModel.boxWidth, in: 0.05...0.5, step: 0.05)
                            Text(String(format: "%.2f", viewModel.boxWidth)).monospacedDigit()
                        }
                        Button("Track object (colour centroid)") { Task { await viewModel.trackObject() } }
                            .disabled(viewModel.isRunning)
                        Button("Apply sticker follow") { viewModel.applyStickerFollow() }
                            .disabled(viewModel.objectPoints.isEmpty)
                        if viewModel.objectTracked + viewModel.objectLost > 0 {
                            Text("Tracked \(viewModel.objectTracked), lost \(viewModel.objectLost). Frames where tracking is lost are marked lost, not faked.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    section("Clone effect") {
                        HStack {
                            Stepper("Lanes: \(viewModel.cloneLaneCount)", value: $viewModel.cloneLaneCount, in: 2...4)
                            Stepper("Offset: \(String(format: "%.1f", viewModel.cloneOffsetSeconds)) s", value: $viewModel.cloneOffsetSeconds, in: 0.5...5, step: 0.5)
                        }
                        Button("Add clone lanes") { viewModel.applyClone() }
                        Text("Same source duplicated; the fixed-mask split-screen composite renders in preview and export.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    section("Silence removal") {
                        HStack {
                            Text("Threshold")
                            Slider(value: $viewModel.silenceThresholdDb, in: (-60)...(-30), step: 5)
                            Text("\(Int(viewModel.silenceThresholdDb)) dB").monospacedDigit()
                        }
                        Picker("Mode", selection: Binding(
                            get: { viewModel.silenceMode == .delete ? 0 : 1 },
                            set: { viewModel.silenceMode = $0 == 0 ? .delete : .compress(factor: 0.3) }
                        )) {
                            Text("Delete").tag(0)
                            Text("Compress 0.3x").tag(1)
                        }
                        .pickerStyle(.segmented)
                        HStack {
                            Button("Detect silence") { Task { await viewModel.detectSilence() } }
                                .disabled(viewModel.isRunning)
                            Button("Apply") { viewModel.applySilenceRemoval() }
                                .disabled(viewModel.silences.isEmpty)
                        }
                        if !viewModel.silences.isEmpty {
                            Text("Spans: " + viewModel.silences.map { String(format: "%.1f–%.1fs", $0.startSeconds, $0.endSeconds) }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Subtitles, markers and clips shift with the cut. Beat points do NOT shift — re-detect beats after.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    section("Morph Cut") {
                        Button("Check jump cut at playhead") { viewModel.checkMorphCut() }
                        Text(viewModel.morphNote).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)
        }
        .onAppear { viewModel.attach(docking: docking) }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline).bold()
            content()
            Divider()
        }
    }
}
