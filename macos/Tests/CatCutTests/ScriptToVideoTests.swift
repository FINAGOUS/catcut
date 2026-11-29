import XCTest

@testable import CatCutKit

// MARK: - Script-to-video TTS wiring (S8, §1.7-7)
//
// Quantitative assertions throughout: measured narration durations
// (never character-count estimates) drive segment lengths, narration
// clips land on the narration role at the segment starts with the true
// audio lengths, and every failure path throws a named error with the
// line number — and produces no document at all. The synthesizer is a
// deterministic fake writing WAVs of known duration, so no test needs a
// system voice; the one live-voice test follows the S4 precedent and
// skips when no Chinese voice is installed.

final class ScriptToVideoTests: XCTestCase {

    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutScriptTTS-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    // MARK: Fake synthesizer (deterministic WAVs, no voice needed)

    private final class FakeTTSSynthesizer: ScriptTTSSynthesizing, @unchecked Sendable {
        /// Duration written for each call, in call order.
        var durations: [Double]
        /// When set, every call throws this instead of writing audio.
        var errorToThrow: (any Error)?
        /// When true, writes 1 s of digital silence instead of a tone.
        var writeSilence = false
        /// When true, writes an empty (0-sample) WAV.
        var writeEmpty = false
        var calls: [(text: String, language: String)] = []

        init(durations: [Double]) { self.durations = durations }

        func speakToFile(text: String, language: String, outputURL: URL) async throws -> URL {
            calls.append((text: text, language: language))
            if let error = errorToThrow { throw error }
            let index = calls.count - 1
            let duration = index < durations.count ? durations[index] : 1.0
            let samples: [Float]
            if writeEmpty {
                samples = []
            } else if writeSilence {
                samples = [Float](repeating: 0, count: Int(duration * 22050))
            } else {
                samples = AudioSynthesis.sine(frequency: 440, amplitude: 0.5, durationSeconds: duration, sampleRate: 22050)
            }
            try WAVWriter.write(mono: samples, sampleRate: 22050, to: outputURL)
            return outputURL
        }
    }

    // MARK: Synthesis measures real durations

    func testSynthesizeMeasuresRenderedDurations() async throws {
        let fake = FakeTTSSynthesizer(durations: [1.0, 2.0])
        let takes = try await ScriptToVideoTTS.synthesizeLines(
            [ScriptLine(text: "第一句"), ScriptLine(text: "第二句")],
            outputDirectory: dir, synthesizer: fake)
        XCTAssertEqual(takes.count, 2)
        XCTAssertEqual(takes[0].durationSeconds, 1.0, accuracy: 0.05, "duration must be measured from the rendered WAV, not estimated")
        XCTAssertEqual(takes[1].durationSeconds, 2.0, accuracy: 0.05)
        XCTAssertNotEqual(takes[0].mediaId, takes[1].mediaId)
        for take in takes {
            XCTAssertTrue(FileManager.default.fileExists(atPath: take.audioURL.path))
        }
        XCTAssertEqual(fake.calls.map(\.language), ["zh-CN", "zh-CN"])
        XCTAssertEqual(fake.calls[0].text, "第一句")
    }

    // MARK: Assembly uses TTS durations, places narration clips

    func testAssembleUsesTTSDurationsNotEstimates() async throws {
        // 10 characters would estimate at 10 * 0.22 = 2.2 s; the TTS
        // render is 3.0 s, and the assembly must use 3.0 s.
        let fake = FakeTTSSynthesizer(durations: [3.0, 1.0])
        let result = try await ScriptToVideoTTS.assemble(
            lines: [ScriptLine(text: "一二三四五六七八九十"), ScriptLine(text: "二")],
            outputDirectory: dir, synthesizer: fake)
        XCTAssertEqual(result.assembly.segments.count, 2)
        XCTAssertEqual(result.assembly.segments[0].durationSeconds, 3.0, accuracy: 0.05)
        XCTAssertEqual(result.assembly.segments[1].durationSeconds, 1.0, accuracy: 0.05)
        XCTAssertEqual(result.assembly.segments[1].startSeconds, 3.0, accuracy: 0.05)
        XCTAssertEqual(result.totalDurationSeconds, 4.0, accuracy: 0.05)
        XCTAssertEqual(result.document.durationSeconds, 4.0, accuracy: 0.05)
        // Narration clips: one per segment, narration role, true lengths.
        XCTAssertEqual(result.narrations.count, 2)
        XCTAssertEqual(result.narrations[0].startSeconds, 0, accuracy: 1e-9)
        XCTAssertEqual(result.narrations[0].durationSeconds, 3.0, accuracy: 0.05)
        XCTAssertEqual(result.narrations[1].startSeconds, 3.0, accuracy: 0.05)
        XCTAssertEqual(result.narrations[1].durationSeconds, 1.0, accuracy: 0.05)
        let connected = result.document.connectedClips
        XCTAssertEqual(connected.count, 2, "narration clips ride as connected clips on their segments")
        for (index, connection) in connected.enumerated() {
            XCTAssertEqual(connection.clip.role, "narration")
            XCTAssertEqual(connection.clip.mediaId, result.narrations[index].mediaId)
            XCTAssertEqual(connection.clip.durationSeconds, result.narrations[index].durationSeconds, accuracy: 0.05)
            XCTAssertEqual(connection.anchorClipId, result.document.mainStoryline[index].id, "each narration clip anchors to its own segment")
            XCTAssertEqual(connection.absoluteStart(in: result.document), result.narrations[index].startSeconds, accuracy: 0.05)
        }
        // The narration track exists, is an audio lane, and carries the role.
        let narrationTracks = result.document.tracks.filter { $0.role == "narration" }
        XCTAssertEqual(narrationTracks.count, 1)
        XCTAssertEqual(narrationTracks[0].kind, .audio)
        XCTAssertEqual(connected[0].clip.track, result.document.tracks.firstIndex(where: { $0.role == "narration" }) ?? -1)
        XCTAssertEqual(result.document.markers.count, 2)
        XCTAssertEqual(result.document.markers[1].text, "二")
    }

    func testBeatSnapStretchesVideoButNotNarration() async throws {
        // Beats every 0.5 s; a 2.2 s narration ends 0.3 s before the 2.5 s
        // beat, inside the 0.35 s snap window — the video segment snaps
        // to 2.5 s, the narration clip stays 2.2 s.
        let grid = BeatGrid(bpm: 120, beatTimes: [0.5, 1.0, 1.5, 2.0, 2.5, 3.0], confidence: 1)
        let fake = FakeTTSSynthesizer(durations: [2.2])
        let result = try await ScriptToVideoTTS.assemble(
            lines: [ScriptLine(text: "x")], beatGrid: grid,
            outputDirectory: dir, synthesizer: fake)
        XCTAssertEqual(result.assembly.segments[0].durationSeconds, 2.5, accuracy: 1e-9)
        XCTAssertEqual(result.narrations[0].durationSeconds, 2.2, accuracy: 0.05, "narration keeps its true audio length")
        XCTAssertEqual(result.narrations[0].startSeconds, 0, accuracy: 1e-9)
        XCTAssertEqual(result.document.mainStoryline[0].durationSeconds, 2.5, accuracy: 1e-9)
        XCTAssertEqual(result.document.connectedClips[0].clip.durationSeconds, 2.2, accuracy: 0.05)
    }

    func testBuildDocumentDirectlyAndMediaItems() throws {
        let assembly = ScriptAssembly(segments: [
            ScriptSegment(startSeconds: 0, durationSeconds: 2.0, text: "一"),
            ScriptSegment(startSeconds: 2.0, durationSeconds: 1.5, text: "二"),
        ])
        let narrations = [
            ScriptNarrationClip(lineIndex: 0, text: "一", audioURL: dir.appendingPathComponent("a.wav"), mediaId: UUID(), startSeconds: 0, durationSeconds: 2.0),
            ScriptNarrationClip(lineIndex: 1, text: "二", audioURL: dir.appendingPathComponent("b.wav"), mediaId: UUID(), startSeconds: 2.0, durationSeconds: 1.5),
        ]
        let document = try ScriptToVideoTTS.buildDocument(assembly: assembly, narrations: narrations)
        XCTAssertEqual(document.mainStoryline.count, 2)
        XCTAssertEqual(document.connectedClips.count, 2)
        XCTAssertEqual(document.durationSeconds, 3.5, accuracy: 1e-9)
        // Media items resolve the clips' ids to the WAV files.
        let items = ScriptToVideoTTS.mediaItems(for: narrations)
        XCTAssertEqual(items.map(\.id), narrations.map(\.mediaId))
        XCTAssertTrue(items.allSatisfy { $0.kind == .audio })
        XCTAssertEqual(items[0].path, narrations[0].audioURL.path)
        XCTAssertEqual(items[1].durationSeconds ?? -1, 1.5, accuracy: 1e-9)
        // A narration count that does not match the segments is refused.
        XCTAssertThrowsError(try ScriptToVideoTTS.buildDocument(assembly: assembly, narrations: Array(narrations.prefix(1)))) { error in
            XCTAssertEqual(error as? ScriptToVideoTTSError, .countMismatch(segments: 2, narrations: 1))
        }
    }

    // MARK: Honest failure paths — no silent fake audio

    func testNoVoiceThrowsNamedErrorAndBuildsNothing() async {
        let fake = FakeTTSSynthesizer(durations: [1.0])
        fake.errorToThrow = AudioError.ttsVoiceUnavailable(language: "xx-YY")
        do {
            _ = try await ScriptToVideoTTS.assemble(
                lines: [ScriptLine(text: "你好")], language: "xx-YY",
                outputDirectory: dir, synthesizer: fake)
            XCTFail("assembly with no voice must throw")
        } catch let error as ScriptToVideoTTSError {
            XCTAssertEqual(error, .noVoice(language: "xx-YY"))
            XCTAssertTrue(error.localizedDescription.contains("xx-YY"))
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    func testSynthesisFailureNamesTheLine() async {
        let fake = FakeTTSSynthesizer(durations: [1.0, 1.0])
        fake.errorToThrow = AudioError.invalidParameter("synthesizer exploded")
        do {
            _ = try await ScriptToVideoTTS.assemble(
                lines: [ScriptLine(text: "第一句"), ScriptLine(text: "第二句")],
                outputDirectory: dir, synthesizer: fake)
            XCTFail("assembly with a failing synthesizer must throw")
        } catch let error as ScriptToVideoTTSError {
            // The failure is on line 1 (index 0) and names it.
            XCTAssertEqual(error, .synthesisFailed(lineIndex: 0, text: "第一句", detail: "Invalid audio parameter: synthesizer exploded."))
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    func testSilentOrEmptyAudioIsRefused() async {
        let silent = FakeTTSSynthesizer(durations: [1.0])
        silent.writeSilence = true
        await XCTAssertThrowsErrorAsync(
            try await ScriptToVideoTTS.assemble(lines: [ScriptLine(text: "你好")], outputDirectory: dir, synthesizer: silent)
        ) { error in
            XCTAssertEqual(error as? ScriptToVideoTTSError, .noAudioProduced(lineIndex: 0, text: "你好"))
        }
        let empty = FakeTTSSynthesizer(durations: [1.0])
        empty.writeEmpty = true
        await XCTAssertThrowsErrorAsync(
            try await ScriptToVideoTTS.assemble(lines: [ScriptLine(text: "你好")], outputDirectory: dir, synthesizer: empty)
        ) { error in
            XCTAssertEqual(error as? ScriptToVideoTTSError, .noAudioProduced(lineIndex: 0, text: "你好"))
        }
    }

    func testEmptyScriptAndEmptyLineThrow() async {
        let fake = FakeTTSSynthesizer(durations: [1.0])
        await XCTAssertThrowsErrorAsync(
            try await ScriptToVideoTTS.assemble(lines: [], outputDirectory: dir, synthesizer: fake)
        ) { error in
            XCTAssertEqual(error as? ScriptToVideoTTSError, .emptyScript)
        }
        await XCTAssertThrowsErrorAsync(
            try await ScriptToVideoTTS.assemble(lines: [ScriptLine(text: "   ")], outputDirectory: dir, synthesizer: fake)
        ) { error in
            XCTAssertEqual(error as? ScriptToVideoTTSError, .emptyLine(lineIndex: 0))
        }
    }

    // MARK: Live voice (S4 precedent — skip when no voice is installed)

    func testLiveVoiceEndToEnd() async throws {
        guard TTSSynthesizer.voice() != nil else {
            throw XCTSkip("No system Chinese speech voice is installed on this runner")
        }
        let result = try await ScriptToVideoTTS.assemble(
            lines: [ScriptLine(text: "你好，这是测试旁白。")],
            outputDirectory: dir, synthesizer: SystemTTSSynthesizer())
        XCTAssertEqual(result.narrations.count, 1)
        XCTAssertGreaterThan(result.narrations[0].durationSeconds, 0.5, "live TTS output must be audible-length speech")
        XCTAssertLessThan(result.narrations[0].durationSeconds, 15, "a 9-character line must not run away")
        XCTAssertEqual(result.assembly.segments[0].durationSeconds, result.narrations[0].durationSeconds, accuracy: 0.05)
        XCTAssertEqual(result.document.connectedClips.count, 1)
        XCTAssertEqual(result.document.connectedClips[0].clip.role, "narration")
        XCTAssertEqual(result.document.durationSeconds, result.narrations[0].durationSeconds, accuracy: 0.05)
    }
}

// MARK: - Helper

/// `XCTAssertThrowsError` has no async variant; this is the same shape
/// (expression must throw, then the handler checks the error).
private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ handler: (any Error) -> Void = { _ in },
    file: StaticString = #filePath, line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("expression must throw", file: file, line: line)
    } catch {
        handler(error)
    }
}
