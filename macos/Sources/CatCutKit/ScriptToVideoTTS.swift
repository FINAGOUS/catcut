// MARK: - Script-to-video TTS wiring (S8, §1.7-7)
//
// Script-to-video assembly (template + auto beat-cut) already exists in
// AIAutomation.swift and TTS (`TTSSynthesizer`, AVSpeechSynthesizer)
// already exists in AudioEngine.swift — but they were never wired
// together: the panel estimated segment lengths from character count and
// told the user to "add TTS audio" themselves. This file is the wiring:
//
//   script lines → TTS synthesis (one WAV per line) → the MEASURED
//   rendered duration of each line drives its segment length → the
//   existing auto-beat-cut assembly → a timeline whose video segments
//   carry the lines and whose narration-role audio clips carry the real
//   TTS audio, connected to their segments.
//
// Failure is loud, never silent: no system voice, a synthesis failure,
// or audio that renders silent/empty throws `ScriptToVideoTTSError`
// naming the line — no placeholder clip, no estimated fake audio, and
// the timeline is left untouched (the document is only built after
// every line has synthesized successfully).
//
// The synthesizer is a protocol so tests can use a deterministic fake
// (known WAV durations, no voice needed); the live path uses the system
// voice through `SystemTTSSynthesizer`. The one live-voice test follows
// the S4 precedent: skip when no Chinese voice is installed.

import Foundation

// MARK: - Errors

public enum ScriptToVideoTTSError: Error, LocalizedError, Equatable {
    case emptyScript
    case emptyLine(lineIndex: Int)
    case noVoice(language: String)
    case synthesisFailed(lineIndex: Int, text: String, detail: String)
    case noAudioProduced(lineIndex: Int, text: String)
    case unreadableOutput(lineIndex: Int, text: String, detail: String)
    case countMismatch(segments: Int, narrations: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyScript:
            return "Script-to-video TTS: the script is empty."
        case .emptyLine(let i):
            return "Script-to-video TTS: line \(i + 1) is empty."
        case .noVoice(let language):
            return "Script-to-video TTS: no system speech voice is installed for “\(language)” — install a voice in System Settings → Accessibility → Spoken Content, or pick another language. No narration was generated."
        case .synthesisFailed(let i, let text, let detail):
            return "Script-to-video TTS: synthesis failed on line \(i + 1) (“\(String(text.prefix(24)) )”): \(detail). No narration was generated."
        case .noAudioProduced(let i, let text):
            return "Script-to-video TTS: the synthesizer produced no audible audio for line \(i + 1) (“\(String(text.prefix(24)) )”). No narration was generated."
        case .unreadableOutput(let i, let text, let detail):
            return "Script-to-video TTS: the rendered audio for line \(i + 1) (“\(String(text.prefix(24)) )”) could not be read back: \(detail). No narration was generated."
        case .countMismatch(let segments, let narrations):
            return "Script-to-video TTS: \(segments) segment(s) but \(narrations) narration clip(s) — every segment needs exactly one narration clip."
        }
    }
}

// MARK: - Synthesizer (protocol + live adapter)

/// The one TTS operation the wiring needs. `TTSSynthesizer` itself is
/// the live implementation; this protocol exists so tests can substitute
/// a fake that writes WAVs of known duration without a system voice.
public protocol ScriptTTSSynthesizing: Sendable {
    func speakToFile(text: String, language: String, outputURL: URL) async throws -> URL
}

/// Live adapter: the system voice via `TTSSynthesizer` (AVSpeechSynthesizer).
public struct SystemTTSSynthesizer: ScriptTTSSynthesizing {
    public init() {}

    public func speakToFile(text: String, language: String, outputURL: URL) async throws -> URL {
        try await TTSSynthesizer.speakToFile(text: text, language: language, outputURL: outputURL)
    }
}

// MARK: - Result types

/// One line, synthesized: the rendered WAV, its measured duration, and
/// the media id its timeline clip will carry.
public struct ScriptNarrationTake: Equatable {
    public var lineIndex: Int
    public var text: String
    public var audioURL: URL
    public var mediaId: UUID
    public var durationSeconds: Double

    public init(lineIndex: Int, text: String, audioURL: URL, mediaId: UUID = UUID(), durationSeconds: Double) {
        self.lineIndex = lineIndex
        self.text = text
        self.audioURL = audioURL
        self.mediaId = mediaId
        self.durationSeconds = durationSeconds
    }
}

/// One narration clip placed on the timeline: the take plus its start
/// (the segment's start — the video segment may be longer than the
/// narration when the beat-cut snaps it to the next beat).
public struct ScriptNarrationClip: Equatable {
    public var lineIndex: Int
    public var text: String
    public var audioURL: URL
    public var mediaId: UUID
    public var startSeconds: Double
    public var durationSeconds: Double

    public init(lineIndex: Int, text: String, audioURL: URL, mediaId: UUID, startSeconds: Double, durationSeconds: Double) {
        self.lineIndex = lineIndex
        self.text = text
        self.audioURL = audioURL
        self.mediaId = mediaId
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
    }
}

public struct ScriptToVideoTTSResult: Equatable {
    /// Beat-cut assembly whose segment lengths are the measured TTS durations.
    public var assembly: ScriptAssembly
    /// One narration clip per segment, in segment order.
    public var narrations: [ScriptNarrationClip]
    /// Timeline with the video segments on the main storyline and the
    /// narration clips connected to their segments on the narration role.
    public var document: TimelineDocument

    public init(assembly: ScriptAssembly, narrations: [ScriptNarrationClip], document: TimelineDocument) {
        self.assembly = assembly
        self.narrations = narrations
        self.document = document
    }

    public var totalDurationSeconds: Double { assembly.totalDurationSeconds }
}

// MARK: - Wiring

public enum ScriptToVideoTTS {
    public static let defaultLanguage = TTSSynthesizer.defaultLanguage
    public static let narrationRole = "narration"
    /// Rendered audio quieter than this is treated as "no audio
    /// produced" — the same −50 dBFS audibility bar the S4 TTS test uses.
    public static let minimumAudibleRmsDb = -50.0

    /// Synthesizes every line to `<outputDirectory>/narration-<nn>.wav`
    /// and measures each rendered file's real duration (decoded back,
    /// never estimated from character count). Throws on the first line
    /// that fails — the caller gets no partial takes to mistake for a
    /// complete narration.
    public static func synthesizeLines(
        _ lines: [ScriptLine],
        language: String = defaultLanguage,
        outputDirectory: URL,
        synthesizer: ScriptTTSSynthesizing = SystemTTSSynthesizer()
    ) async throws -> [ScriptNarrationTake] {
        guard !lines.isEmpty else { throw ScriptToVideoTTSError.emptyScript }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        var takes: [ScriptNarrationTake] = []
        for (index, line) in lines.enumerated() {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw ScriptToVideoTTSError.emptyLine(lineIndex: index) }
            let url = outputDirectory.appendingPathComponent(String(format: "narration-%02d.wav", index + 1))
            do {
                _ = try await synthesizer.speakToFile(text: text, language: language, outputURL: url)
            } catch let error as AudioError {
                switch error {
                case .ttsVoiceUnavailable(let lang):
                    throw ScriptToVideoTTSError.noVoice(language: lang)
                case .ttsNoAudioProduced:
                    throw ScriptToVideoTTSError.noAudioProduced(lineIndex: index, text: text)
                default:
                    throw ScriptToVideoTTSError.synthesisFailed(lineIndex: index, text: text, detail: error.localizedDescription)
                }
            } catch {
                throw ScriptToVideoTTSError.synthesisFailed(lineIndex: index, text: text, detail: error.localizedDescription)
            }
            let decoded: PCMBuffer
            do {
                decoded = try await PCMDecoder.decode(url: url, sampleRate: 22050)
            } catch let error as AudioError {
                // A 0-sample WAV has nothing for AVAssetReader to read, so
                // the reader refuses to start (.inputStartFailed) instead
                // of yielding an empty buffer — same meaning here: the
                // synthesizer produced no audio for this line.
                if error == .emptyBuffer || error.isInputStartFailed {
                    throw ScriptToVideoTTSError.noAudioProduced(lineIndex: index, text: text)
                }
                throw ScriptToVideoTTSError.unreadableOutput(lineIndex: index, text: text, detail: error.localizedDescription)
            } catch {
                throw ScriptToVideoTTSError.unreadableOutput(lineIndex: index, text: text, detail: error.localizedDescription)
            }
            guard decoded.durationSeconds > 0, rmsDb(decoded.monoMix) > minimumAudibleRmsDb else {
                throw ScriptToVideoTTSError.noAudioProduced(lineIndex: index, text: text)
            }
            takes.append(ScriptNarrationTake(
                lineIndex: index, text: text, audioURL: url,
                durationSeconds: decoded.durationSeconds))
        }
        return takes
    }

    /// Full wiring: synthesize → assemble with the measured durations as
    /// `narrationSeconds` (the existing beat-cut snap still applies, so
    /// a video segment may stretch to the next beat) → build the
    /// timeline with narration clips. `AIAutomationError` from the
    /// assembly step (empty script, unknown image) propagates unchanged.
    public static func assemble(
        lines: [ScriptLine],
        beatGrid: BeatGrid? = nil,
        language: String = defaultLanguage,
        outputDirectory: URL,
        synthesizer: ScriptTTSSynthesizing = SystemTTSSynthesizer(),
        canvasWidth: Int = 1920,
        canvasHeight: Int = 1080,
        frameRate: Double = 30,
        knownMediaIds: Set<UUID>? = nil
    ) async throws -> ScriptToVideoTTSResult {
        let takes = try await synthesizeLines(lines, language: language, outputDirectory: outputDirectory, synthesizer: synthesizer)
        let timedLines = zip(lines, takes).map { line, take in
            ScriptLine(text: line.text, imageMediaId: line.imageMediaId, narrationSeconds: take.durationSeconds)
        }
        let assembly = try ScriptToVideo.assemble(lines: timedLines, beatGrid: beatGrid)
        let narrations = zip(assembly.segments, takes).map { segment, take in
            ScriptNarrationClip(
                lineIndex: take.lineIndex, text: take.text, audioURL: take.audioURL,
                mediaId: take.mediaId, startSeconds: segment.startSeconds,
                durationSeconds: take.durationSeconds)
        }
        let document = try buildDocument(
            assembly: assembly, narrations: narrations,
            canvasWidth: canvasWidth, canvasHeight: canvasHeight, frameRate: frameRate,
            knownMediaIds: knownMediaIds)
        return ScriptToVideoTTSResult(assembly: assembly, narrations: narrations, document: document)
    }

    /// Builds the timeline for an assembly + its narration clips: video
    /// segments on the main storyline (via the existing
    /// `ScriptToVideo.buildDocument`, markers included), then one audio
    /// clip per narration on the narration role, connected to its
    /// segment's clip so it follows the segment if the segment moves.
    /// The narration track is found by role, or appended as
    /// "A4 · Narration" when the document has none.
    public static func buildDocument(
        assembly: ScriptAssembly,
        narrations: [ScriptNarrationClip],
        canvasWidth: Int = 1920,
        canvasHeight: Int = 1080,
        frameRate: Double = 30,
        knownMediaIds: Set<UUID>? = nil
    ) throws -> TimelineDocument {
        guard narrations.count == assembly.segments.count else {
            throw ScriptToVideoTTSError.countMismatch(segments: assembly.segments.count, narrations: narrations.count)
        }
        var document = try ScriptToVideo.buildDocument(
            assembly: assembly, canvasWidth: canvasWidth, canvasHeight: canvasHeight,
            frameRate: frameRate, knownMediaIds: knownMediaIds)
        let narrationTrackIndex: Int
        if let existing = document.tracks.firstIndex(where: { $0.kind == .audio && $0.role == narrationRole }) {
            narrationTrackIndex = existing
        } else {
            document.tracks.append(TimelineTrack(name: "A4 · Narration", kind: .audio, role: narrationRole))
            narrationTrackIndex = document.tracks.count - 1
        }
        for (index, narration) in narrations.enumerated() {
            let segment = assembly.segments[index]
            var clip = S2Clip()
            clip.mediaId = narration.mediaId
            clip.name = "Narration \(index + 1): \(String(narration.text.prefix(24)))"
            clip.track = narrationTrackIndex
            clip.role = narrationRole
            clip.startSeconds = narration.startSeconds
            clip.durationSeconds = narration.durationSeconds
            clip.inSeconds = 0
            clip.outSeconds = narration.durationSeconds
            // Role "narration" already counts as voice for ducking in the
            // export mix (see Export.swift), so no ClipAudioSettings needed.
            let anchor = document.mainStoryline[index]
            try document.addConnectedClip(ConnectedClip(
                clip: clip, anchorClipId: anchor.id, anchorTimeSeconds: 0,
                offsetSeconds: narration.startSeconds - segment.startSeconds))
        }
        return document
    }

    /// Media items for the narration WAVs, so a media library can resolve
    /// the narration clips' media ids to files. The ids are the clips'
    /// ids (not a re-probe's fresh ids), the durations are the measured
    /// rendered durations, and the one warning says so — no probed
    /// metadata is invented for these generated files.
    public static func mediaItems(for narrations: [ScriptNarrationClip]) -> [MediaItem] {
        narrations.enumerated().map { index, narration in
            var item = MediaItem()
            item.id = narration.mediaId
            item.name = "Narration \(index + 1)"
            item.path = narration.audioURL.path
            item.kind = .audio
            item.durationSeconds = narration.durationSeconds
            item.probeWarnings = ["TTS-generated WAV; duration measured from the rendered audio, not estimated."]
            return item
        }
    }
}
