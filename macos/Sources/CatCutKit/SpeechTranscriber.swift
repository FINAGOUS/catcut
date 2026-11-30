// MARK: - On-device speech transcription (S10)
//
// Auto-subtitles, implemented with Apple's Speech framework — no
// vendored model, no network when the device can do it on-device, no
// cloud service. This replaces the S4–S9 honest-error hook
// (`AutoSubtitleService` threw `.transcriberNotInstalled` because no
// transcription model was bundled).
//
// How it works:
//   audio/video file → `PCMDecoder` (16 kHz mono) → sliced into
//   ≤55 s chunk WAVs → `SFSpeechURLRecognitionRequest` per chunk → word
//   segments (`SFTranscriptionSegment`, with timestamps) → grouped into
//   `SubtitleCue`s (gap / length / duration splits) carrying their
//   `WordTimestamp`s, which is also what the karaoke burn-in renders.
//
// Recognition route, in order:
//   1. On-device (`requiresOnDeviceRecognition = true`) when the
//      recognizer reports `supportsOnDeviceRecognition` — Mandarin
//      (zh-CN) is an on-device language on every Mac, and on-device
//      has no 1-minute cap and no daily request limit.
//   2. Server recognition (Apple's service, needs network) when
//      on-device is unavailable or fails — still chunked to ≤55 s
//      because the server route enforces a ~1-minute cap per request.
//   3. Honest error (`SubtitleError.speechRecognitionFailed` /
//      `.speechAuthorizationDenied` / `.speechRecognizerUnavailable`)
//      when neither route works. Nothing is ever faked.
//
// The 1-minute cap is why the audio is chunked at all: a 10-minute
// clip is ~11 requests, not one. Chunk boundaries can split a word;
// that is documented here, not hidden — clips under a minute (the
// common auto-subtitle case) are a single chunk and unaffected.
//
// `SpeechRecognizing` is a protocol so tests can substitute a
// deterministic stub that returns canned segments with no microphone,
// no authorization prompt, and no network. The live path
// (`SystemSpeechRecognizer`) is only exercised on a real Mac.

import AVFoundation
import Foundation
import Speech

// MARK: - Segments

/// One recognised word (or word-like segment) with absolute timing.
public struct SpeechSegment: Equatable, Sendable {
    public var text: String
    public var startSeconds: Double
    public var endSeconds: Double

    public init(text: String, startSeconds: Double, endSeconds: Double) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

// MARK: - Recognizer protocol (stubbed in tests)

/// The one transcription operation the auto-subtitle service needs.
/// The live implementation is `SystemSpeechRecognizer`; tests use a
/// stub that returns canned segments.
public protocol SpeechRecognizing: Sendable {
    /// Transcribes `url` (an audio file) in `locale`, returning
    /// word-level segments with times relative to the file start.
    func recognize(url: URL, locale: Locale) async throws -> [SpeechSegment]
}

// MARK: - Live implementation (Speech framework)

/// On-device-first speech recognition via `SFSpeechRecognizer`.
/// File-based only (`SFSpeechURLRecognitionRequest`) — the microphone
/// is never opened, so no `NSMicrophoneUsageDescription` is needed for
/// this feature (speech recognition itself needs
/// `NSSpeechRecognitionUsageDescription` in the app's Info.plist; see
/// the workflow's generated plist).
public final class SystemSpeechRecognizer: SpeechRecognizing, @unchecked Sendable {
    /// Chunk length: under the server route's ~1-minute cap, with
    /// headroom. On-device has no cap, but chunking is harmless and
    /// keeps per-request work bounded.
    public static let maxChunkSeconds = 55.0
    /// Sample rate the audio is decoded at for recognition.
    public static let recognitionSampleRate = 16_000.0

    public init() {}

    public func recognize(url: URL, locale: Locale) async throws -> [SpeechSegment] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SubtitleError.speechRecognitionFailed(
                detail: "audio file not found: \(url.lastPathComponent)")
        }
        let recognizer = try Self.recognizer(for: locale)
        try await Self.ensureAuthorized()
        // Decode once (16 kHz mono), then slice into chunk WAVs.
        let pcm: PCMBuffer
        do {
            pcm = try await PCMDecoder.decode(url: url, sampleRate: Self.recognitionSampleRate)
        } catch {
            throw SubtitleError.speechRecognitionFailed(detail: error.localizedDescription)
        }
        let mono = pcm.monoMix
        guard !mono.isEmpty else {
            throw SubtitleError.speechRecognitionFailed(detail: "audio file has no audible samples")
        }
        let chunkSamples = Int(Self.maxChunkSeconds * Self.recognitionSampleRate)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutSpeech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var segments: [SpeechSegment] = []
        var offset = 0
        var chunkIndex = 0
        while offset < mono.count {
            let count = min(chunkSamples, mono.count - offset)
            let chunkURL = dir.appendingPathComponent("chunk-\(chunkIndex).wav")
            try Self.writeWAV(samples: Array(mono[offset..<(offset + count)]),
                              sampleRate: Self.recognitionSampleRate, to: chunkURL)
            let chunkOffset = Double(offset) / Self.recognitionSampleRate
            let chunkSegments = try await Self.recognizeChunk(
                url: chunkURL, recognizer: recognizer, offsetSeconds: chunkOffset)
            segments.append(contentsOf: chunkSegments)
            offset += count
            chunkIndex += 1
        }
        return segments
    }

    // MARK: - Recognizer setup

    /// Returns a recognizer for `locale`, or throws the honest
    /// unavailable error when the locale is not supported on this Mac.
    public static func recognizer(for locale: Locale) throws -> SFSpeechRecognizer {
        guard SFSpeechRecognizer.supportedLocales().contains(where: { $0.identifier == locale.identifier }) else {
            throw SubtitleError.speechRecognizerUnavailable(language: locale.identifier)
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw SubtitleError.speechRecognizerUnavailable(language: locale.identifier)
        }
        guard recognizer.isAvailable else {
            throw SubtitleError.speechRecognizerUnavailable(language: locale.identifier)
        }
        return recognizer
    }

    /// Requests speech-recognition authorization when undecided;
    /// throws `.speechAuthorizationDenied` when denied/restricted.
    /// Never presents UI itself beyond the system prompt.
    public static func ensureAuthorized() async throws {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return
        case .denied, .restricted:
            throw SubtitleError.speechAuthorizationDenied
        case .notDetermined:
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
            guard status == .authorized else {
                throw SubtitleError.speechAuthorizationDenied
            }
        @unknown default:
            throw SubtitleError.speechAuthorizationDenied
        }
    }

    // MARK: - One chunk

    /// Transcribes one chunk file. Tries on-device first when the
    /// recognizer supports it, then the server route; both failures
    /// surface the underlying message instead of a fake transcript.
    private static func recognizeChunk(
        url: URL, recognizer: SFSpeechRecognizer, offsetSeconds: Double
    ) async throws -> [SpeechSegment] {
        let onDevice = recognizer.supportsOnDeviceRecognition
        if onDevice {
            do {
                return try await runRequest(url: url, recognizer: recognizer,
                                            requiresOnDevice: true, offsetSeconds: offsetSeconds)
            } catch {
                // On-device failed (e.g. the language model is not
                // downloaded on this Mac) — fall through to the server
                // route instead of failing the whole transcription.
            }
        }
        do {
            return try await runRequest(url: url, recognizer: recognizer,
                                        requiresOnDevice: false, offsetSeconds: offsetSeconds)
        } catch {
            throw SubtitleError.speechRecognitionFailed(detail: error.localizedDescription)
        }
    }

    /// Runs one `SFSpeechURLRecognitionRequest` to its final result
    /// and returns its word segments with absolute times. Cancelling
    /// the awaiting task cancels the recognition task too.
    private static func runRequest(
        url: URL, recognizer: SFSpeechRecognizer,
        requiresOnDevice: Bool, offsetSeconds: Double
    ) async throws -> [SpeechSegment] {
        final class TaskBox: @unchecked Sendable {
            var task: SFSpeechRecognitionTask?
            func cancel() { task?.cancel() }
        }
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let request = SFSpeechURLRecognitionRequest(url: url)
                request.requiresOnDeviceRecognition = requiresOnDevice
                request.shouldReportPartialResults = false
                // The handler fires exactly once with a final result or
                // an error; `resumed` guards against a second resume.
                var resumed = false
                box.task = recognizer.recognitionTask(with: request) { result, error in
                    guard !resumed else { return }
                    if let error {
                        resumed = true
                        continuation.resume(throwing: error)
                    } else if let result, result.isFinal {
                        resumed = true
                        let segments = result.bestTranscription.segments.map { segment in
                            SpeechSegment(
                                text: segment.substring,
                                startSeconds: offsetSeconds + segment.timestamp,
                                endSeconds: offsetSeconds + segment.timestamp + segment.duration)
                        }
                        continuation.resume(returning: segments)
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    // MARK: - Chunk WAV writing

    /// Writes mono Float32 samples as a 16-bit PCM WAV (the format
    /// `SFSpeechURLRecognitionRequest` reads most reliably).
    static func writeWAV(samples: [Float], sampleRate: Double, to url: URL) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
            channels: 1, interleaved: false) else {
            throw SubtitleError.speechRecognitionFailed(detail: "could not create WAV format")
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw SubtitleError.speechRecognitionFailed(detail: "could not create WAV buffer")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

// MARK: - Segments → cues (pure, headless-testable)

/// Groups recognised word segments into subtitle cues. A new cue
/// starts when the gap since the previous word exceeds
/// `maxGapSeconds`, when the running text would exceed
/// `maxCharsPerCue`, or when the cue would exceed
/// `maxCueSeconds`. Each cue keeps its words (`WordTimestamp`) so
/// karaoke burn-in and text-based cutting get real word timings.
public enum SpeechCueBuilder {
    public static let maxGapSeconds = 1.0
    public static let maxCharsPerCue = 42
    public static let maxCueSeconds = 7.0

    public static func cues(from segments: [SpeechSegment]) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var currentWords: [WordTimestamp] = []
        var currentStart = 0.0
        var currentEnd = 0.0
        var currentText = ""
        func flush() {
            guard !currentWords.isEmpty else { return }
            var cue = SubtitleCue(
                startSeconds: currentStart, endSeconds: currentEnd,
                primary: currentText)
            cue.words = currentWords
            cues.append(cue)
            currentWords = []
            currentText = ""
        }
        for segment in segments {
            let word = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty else { continue }
            let start = segment.startSeconds
            let end = max(segment.endSeconds, start)
            if currentWords.isEmpty {
                currentStart = start
                currentEnd = end
                currentText = word
                currentWords = [WordTimestamp(word: word, startSeconds: start, endSeconds: end)]
                continue
            }
            let gap = start - currentEnd
            let nextText = currentText + word
            let nextDuration = end - currentStart
            if gap > maxGapSeconds || nextText.count > maxCharsPerCue || nextDuration > maxCueSeconds {
                flush()
                currentStart = start
                currentEnd = end
                currentText = word
                currentWords = [WordTimestamp(word: word, startSeconds: start, endSeconds: end)]
            } else {
                currentEnd = end
                currentText = currentText + " " + word
                currentWords.append(WordTimestamp(word: word, startSeconds: start, endSeconds: end))
            }
        }
        flush()
        return cues
    }
}
