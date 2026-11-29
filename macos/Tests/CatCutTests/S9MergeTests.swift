import XCTest
@testable import CatCutKit

// MARK: - S9 merge-wiring tests
//
// Tests for the merge glue that connects the four S9 clusters to their
// hosts: TimelineDocument.setColor (colour-panel apply), the beat-grid
// sample reader + detector (beat-speed trigger), and the preset ->
// setColor round trip. View mounting (sheets, panel composition) is
// covered by the CI build itself; these tests cover the callable glue.

final class S9MergeTests: XCTestCase {

    // MARK: setColor

    func testSetColorMainStoryline() throws {
        var document = TimelineDocument()
        var clip = S2Clip()
        clip.name = "Main"
        clip.durationSeconds = 2
        clip.outSeconds = 2
        try document.appendMain(clip)
        let settings = settings(forPreset: "ember-warm")
        XCTAssertTrue(document.setColor(settings, forClipId: clip.id))
        XCTAssertEqual(document.mainStoryline.first?.color, settings)
    }

    func testSetColorConnectedClip() throws {
        var document = TimelineDocument()
        var anchor = S2Clip()
        anchor.name = "Anchor"
        anchor.durationSeconds = 2
        anchor.outSeconds = 2
        try document.appendMain(anchor)
        var connected = S2Clip()
        connected.name = "Connected"
        connected.durationSeconds = 2
        connected.outSeconds = 2
        document.connectedClips.append(ConnectedClip(clip: connected, anchorClipId: anchor.id, anchorTimeSeconds: 0))
        let settings = settings(forPreset: "glacier-cool")
        XCTAssertTrue(document.setColor(settings, forClipId: connected.id))
        XCTAssertEqual(document.connectedClips.first?.clip.color, settings)
        XCTAssertNil(document.mainStoryline.first?.color, "the anchor keeps no colour")
    }

    func testSetColorSecondaryStoryline() throws {
        var document = TimelineDocument()
        var clip = S2Clip()
        clip.name = "B-roll"
        clip.durationSeconds = 2
        clip.outSeconds = 2
        document.secondaryStorylines.append(SecondaryStoryline(name: "B-roll", clips: [clip]))
        let settings = settings(forPreset: "noir-mono")
        XCTAssertTrue(document.setColor(settings, forClipId: clip.id))
        XCTAssertEqual(document.secondaryStorylines.first?.clips.first?.color, settings)
    }

    func testSetColorUnknownIdReturnsFalseAndChangesNothing() throws {
        var document = TimelineDocument()
        var clip = S2Clip()
        clip.durationSeconds = 2
        clip.outSeconds = 2
        try document.appendMain(clip)
        XCTAssertFalse(document.setColor(settings(forPreset: "ember-warm"), forClipId: UUID()))
        XCTAssertNil(document.mainStoryline.first?.color)
    }

    func testSetColorNilClears() throws {
        var document = TimelineDocument()
        var clip = S2Clip()
        clip.durationSeconds = 2
        clip.outSeconds = 2
        try document.appendMain(clip)
        XCTAssertTrue(document.setColor(settings(forPreset: "ember-warm"), forClipId: clip.id))
        XCTAssertTrue(document.setColor(nil, forClipId: clip.id))
        XCTAssertNil(document.mainStoryline.first?.color)
    }

    func testPresetRoundTripThroughSetColor() throws {
        // The colour panel's Apply path: preset -> colorLayerSettings -> setColor.
        let model = ColorPanelViewModel()
        let preset = FilterPresets.preset(id: "vivid-market")!
        model.applyFilterPreset(preset)
        let settings = model.colorLayerSettings()
        XCTAssertEqual(settings.grade, preset.grade)
        var document = TimelineDocument()
        var clip = S2Clip()
        clip.durationSeconds = 2
        clip.outSeconds = 2
        try document.appendMain(clip)
        XCTAssertTrue(document.setColor(settings, forClipId: clip.id))
        XCTAssertEqual(document.mainStoryline.first?.color?.grade, preset.grade)
    }

    // MARK: beat detection

    @MainActor
    func testDetectBeatsOnSynthetic120BPMClickTrain() async throws {
        let url = try writeClickTrainWAV(bpm: 120, seconds: 8)
        defer { try? FileManager.default.removeItem(at: url) }
        let viewModel = BeatSpeedViewModel(document: TimelineDocument(), selectedClipID: nil, grid: nil, mediaURL: url)
        await viewModel.detectBeats()
        guard let grid = viewModel.grid else {
            XCTFail("no grid detected: \(viewModel.lastError ?? "no error recorded")")
            return
        }
        XCTAssertEqual(grid.bpm, 120, accuracy: 6, "click train is 120 BPM")
        XCTAssertGreaterThanOrEqual(grid.beatTimes.count, 12, "8 s at 120 BPM has 16 clicks")
    }

    @MainActor
    func testDetectBeatsWithoutMediaSetsHonestError() async {
        let viewModel = BeatSpeedViewModel(document: TimelineDocument(), selectedClipID: nil, grid: nil, mediaURL: nil)
        await viewModel.detectBeats()
        XCTAssertNil(viewModel.grid)
        XCTAssertNotNil(viewModel.lastError)
    }

    func testBeatGridSampleReaderRejectsNonAudioFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("s9-merge-not-audio-\(UUID().uuidString).txt")
        try "this is not audio".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = await BeatGridSampleReader.samples(for: url)
        XCTAssertNil(result, "a text file has no audio track to read")
    }

    // MARK: helpers

    private func settings(forPreset id: String) -> ColorLayerSettings {
        let model = ColorPanelViewModel()
        model.applyFilterPreset(FilterPresets.preset(id: id)!)
        return model.colorLayerSettings()
    }

    /// Writes a mono 16-bit 44.1 kHz WAV: short 1 kHz bursts on the beat.
    private func writeClickTrainWAV(bpm: Double, seconds: Double) throws -> URL {
        let sampleRate = 44100
        let total = Int(seconds * Double(sampleRate))
        var pcm = [Int16](repeating: 0, count: total)
        let interval = Double(sampleRate) * 60.0 / bpm
        var nextClick = 0.0
        while nextClick < Double(total) {
            let start = Int(nextClick)
            for n in 0..<220 {
                guard start + n < total else { break }
                let phase = Double(n) / 220.0 * .pi * 2.0 * 5.0
                pcm[start + n] = Int16(0.9 * 32767.0 * sin(phase))
            }
            nextClick += interval
        }
        var data = Data()
        func append32(_ value: UInt32) { data.append(contentsOf: withUnsafeBytes(of: value.littleEndian, Array.init)) }
        func append16(_ value: UInt16) { data.append(contentsOf: withUnsafeBytes(of: value.littleEndian, Array.init)) }
        let dataSize = UInt32(total * 2)
        data.append(contentsOf: "RIFF".utf8)
        append32(36 + dataSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        append32(16)
        append16(1)
        append16(1)
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))
        append16(2)
        append16(16)
        data.append(contentsOf: "data".utf8)
        append32(dataSize)
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("s9-merge-clicktrain-\(UUID().uuidString).wav")
        try data.write(to: url)
        return url
    }
}
