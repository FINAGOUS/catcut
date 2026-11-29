import AVFoundation
import CoreMedia
import CoreVideo
import XCTest
@testable import CatCutKit

// MARK: - Test media factory (AVAssetWriter only; no ffmpeg on the runner)
//
// Every factory method returns nil when the writer/encoder is unavailable
// on the runner; callers turn that into XCTSkip — never a fake pass.

final class TestMediaFactory {
    /// Waits until a writer input can accept more data, giving up after
    /// 30 s (a stuck encoder must fail the factory — returning nil turns
    /// into XCTSkip — instead of hanging the test run forever).
    private static func waitUntilReady(_ input: AVAssetWriterInput) async -> Bool {
        let deadline = Date().addingTimeInterval(30)
        while !input.isReadyForMoreMediaData {
            if Date() > deadline {
                print("FACTORY TIMEOUT: writer input (\(input.mediaType.rawValue)) not ready for 30s; giving up")
                return false
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return true
    }

    /// Writes a video file. `includeAudio` adds a 440 Hz AAC tone track.
    static func makeVideo(
        url: URL,
        codec: AVVideoCodecType,
        pixelFormat: OSType,
        width: Int,
        height: Int,
        frameRate: Int32 = 30,
        durationSeconds: Double,
        includeAudio: Bool = false
    ) async throws -> URL? {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            return nil
        }
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        // ProRes is a fixed-quality intra codec: AVAssetWriterInput throws an
        // uncatchable NSInvalidArgumentException if AverageBitRate is set.
        if codec != .proRes422 {
            videoSettings[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: 8_000_000]
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { return nil }
        writer.add(videoInput)
        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput, sourcePixelBufferAttributes: adaptorAttrs)

        var audioInput: AVAssetWriterInput?
        if includeAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
            audioInput = input
        }

        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        let totalFrames = Int(durationSeconds * Double(frameRate))
        var audioFrame: Int64 = 0
        for frameIndex in 0..<totalFrames {
            guard await waitUntilReady(videoInput) else { return nil }
            guard let pixelBuffer = makePixelBuffer(width: width, height: height, pixelFormat: pixelFormat) else {
                return nil
            }
            let pts = CMTime(value: CMTimeValue(frameIndex), timescale: frameRate)
            guard adaptor.append(pixelBuffer, withPresentationTime: pts) else { return nil }
            if let audioInput {
                let frameEndSample = Int64(frameIndex + 1) * 44100 / Int64(frameRate)
                while audioFrame < frameEndSample {
                    guard await waitUntilReady(audioInput) else { return nil }
                    let chunk = min(1024, Int(frameEndSample - audioFrame))
                    guard let sample = makeToneSampleBuffer(
                        startFrame: audioFrame, frameCount: chunk, frequency: 440) else { return nil }
                    guard audioInput.append(sample) else { return nil }
                    audioFrame += Int64(chunk)
                }
            }
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            writer.finishWriting { cont.resume(returning: writer.status == .completed) }
        }
        guard ok else { return nil }
        return url
    }

    /// Writes an audio-only .m4a with a 440 Hz tone.
    static func makeToneAudio(url: URL, durationSeconds: Double) async throws -> URL? {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        } catch {
            return nil
        }
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else { return nil }
        writer.add(audioInput)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        let totalSamples = Int(durationSeconds * 44100)
        var written = 0
        while written < totalSamples {
            guard await waitUntilReady(audioInput) else { return nil }
            let chunk = min(1024, totalSamples - written)
            guard let sample = makeToneSampleBuffer(
                startFrame: Int64(written), frameCount: chunk, frequency: 440) else { return nil }
            guard audioInput.append(sample) else { return nil }
            written += chunk
        }
        audioInput.markAsFinished()
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            writer.finishWriting { cont.resume(returning: writer.status == .completed) }
        }
        guard ok else { return nil }
        return url
    }

    static func makePixelBuffer(width: Int, height: Int, pixelFormat: OSType) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, pixelFormat, attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
            let buffer = pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let planeCount = CVPixelBufferGetPlaneCount(buffer)
        if planeCount == 0 {
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, 0x80, CVPixelBufferGetDataSize(buffer))
            }
        } else {
            for plane in 0..<planeCount {
                if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) {
                    memset(
                        base, 0x80,
                        CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                            * CVPixelBufferGetHeightOfPlane(buffer, plane))
                }
            }
        }
        return buffer
    }

    static func makeToneSampleBuffer(
        startFrame: Int64, frameCount: Int, frequency: Double, sampleRate: Double = 44100
    ) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0)
        var formatDescription: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &formatDescription) == noErr,
            let fmt = formatDescription else { return nil }
        var samples = [Int16](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            let t = Double(startFrame + Int64(i)) / sampleRate
            samples[i] = Int16(0.7 * Double(Int16.max) * sin(2 * .pi * frequency * t))
        }
        var blockBuffer: CMBlockBuffer?
        let dataSize = frameCount * MemoryLayout<Int16>.size
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: dataSize,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: dataSize, flags: 0, blockBufferOut: &blockBuffer) == noErr,
            let bb = blockBuffer else { return nil }
        let copyStatus: OSStatus = samples.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: dataSize)
        }
        guard copyStatus == noErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: Int32(sampleRate)),
            presentationTimeStamp: CMTime(value: startFrame, timescale: Int32(sampleRate)),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: bb, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt,
            sampleCount: CMItemCount(frameCount), sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer)
        guard status == noErr else { return nil }
        return sampleBuffer
    }
}

// MARK: - Media pipeline tests (S1)

final class MediaPipelineTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatCutS1Tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    // MARK: Media factories (skip, never fake, when the runner cannot encode)

    private func h264URL(includeAudio: Bool = false, width: Int = 1280, height: Int = 720, duration: Double = 2.0) async throws -> URL {
        let url = dir.appendingPathComponent("h264-\(width)x\(height)-\(UUID().uuidString).mp4")
        if let made = try await TestMediaFactory.makeVideo(
            url: url, codec: .h264,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            width: width, height: height, durationSeconds: duration, includeAudio: includeAudio) {
            return made
        }
        throw XCTSkip("H.264 test media could not be written on this runner")
    }

    private func hevcURL() async throws -> URL {
        let url = dir.appendingPathComponent("hevc-1080p-\(UUID().uuidString).mp4")
        if let made = try await TestMediaFactory.makeVideo(
            url: url, codec: .hevc,
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            width: 1920, height: 1080, durationSeconds: 2.0) {
            return made
        }
        throw XCTSkip("HEVC 10-bit test media could not be written on this runner")
    }

    private func proresURL() async throws -> URL {
        let url = dir.appendingPathComponent("prores-720p-\(UUID().uuidString).mp4")
        if let made = try await TestMediaFactory.makeVideo(
            url: url, codec: .proRes422,
            pixelFormat: kCVPixelFormatType_422YpCbCr8,
            width: 1280, height: 720, durationSeconds: 1.0) {
            return made
        }
        throw XCTSkip("ProRes test media could not be written on this runner")
    }

    private func toneAudioURL() async throws -> URL {
        let url = dir.appendingPathComponent("tone-\(UUID().uuidString).m4a")
        if let made = try await TestMediaFactory.makeToneAudio(url: url, durationSeconds: 2.0) {
            return made
        }
        throw XCTSkip("AAC tone test media could not be written on this runner")
    }

    // MARK: Probe

    func testProbeH264() async throws {
        let url = try await h264URL(includeAudio: true)
        let probe = await MediaProber.probe(url: url)
        XCTAssertEqual(probe.durationSeconds, 2.0, accuracy: 0.05)
        XCTAssertEqual(probe.width, 1280)
        XCTAssertEqual(probe.height, 720)
        XCTAssertEqual(probe.frameRate ?? 0, 30, accuracy: 0.5)
        XCTAssertTrue(probe.videoCodec?.contains("avc1") ?? false, "videoCodec was \(probe.videoCodec ?? "nil")")
        XCTAssertTrue(probe.hasAudio)
        XCTAssertTrue(probe.hasVideo)
    }

    func testProbeHEVC10Bit() async throws {
        let url = try await hevcURL()
        // Diagnostic: dump the hvcC record bytes so the bit-depth offset
        // can be verified against the real record (do not remove until
        // bitDepth detection is confirmed on CI).
        let asset = AVAsset(url: url)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let descs = try? await track.load(.formatDescriptions),
           let desc = descs.first,
           let atoms = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] {
            print("DIAG atoms keys: \(atoms.keys.sorted())")
            if let hvcC = atoms["hvcC"] as? Data {
                print("DIAG hvcC (\(hvcC.count) bytes): \(hvcC.map { String(format: "%02x", $0) }.joined(separator: " "))")
            } else {
                print("DIAG: no hvcC atom in format description")
            }
        } else {
            print("DIAG: could not load format description atoms")
        }
        let probe = await MediaProber.probe(url: url)
        XCTAssertEqual(probe.durationSeconds, 2.0, accuracy: 0.05)
        XCTAssertEqual(probe.width, 1920)
        XCTAssertEqual(probe.height, 1080)
        XCTAssertTrue(probe.videoCodec?.contains("hvc1") ?? false, "videoCodec was \(probe.videoCodec ?? "nil")")
        // Bit depth must be really detected (10), not defaulted: the hvcC
        // atom in the format description carries bit_depth_luma_minus8.
        XCTAssertEqual(probe.bitDepth, 10)
    }

    func testProbeProRes() async throws {
        let url = try await proresURL()
        let probe = await MediaProber.probe(url: url)
        XCTAssertEqual(probe.durationSeconds, 1.0, accuracy: 0.05)
        XCTAssertTrue(probe.videoCodec?.contains("apcn") ?? false, "videoCodec was \(probe.videoCodec ?? "nil")")
        XCTAssertTrue(probe.hasVideo)
    }

    func testProbeAudioOnlyFile() async throws {
        let url = try await toneAudioURL()
        let probe = await MediaProber.probe(url: url)
        XCTAssertFalse(probe.hasVideo)
        XCTAssertTrue(probe.hasAudio)
        XCTAssertFalse(probe.warnings.isEmpty, "audio-only file should carry a warning")
        // Import must succeed for an audio-only file (kind .audio), not throw.
        let (item, _) = try await MediaImporter.importFile(url: url)
        XCTAssertEqual(item.kind, .audio)
    }

    // MARK: Import failures

    func testImportCorruptFile() async throws {
        let url = dir.appendingPathComponent("corrupt.mp4")
        try Data((0..<4096).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        do {
            _ = try await MediaImporter.importFile(url: url)
            XCTFail("Corrupt file must not import")
        } catch let failure as ImportFailure {
            XCTAssertFalse(failure.localizedDescription.isEmpty)
            XCTAssertTrue(failure.transcodeRecommended)
        }
    }

    func testImportMissingFile() async throws {
        let missing = dir.appendingPathComponent("does-not-exist.mp4")
        do {
            _ = try await MediaImporter.importFile(url: missing)
            XCTFail("Missing file must not import")
        } catch let failure as ImportFailure {
            guard case .fileNotFound = failure else {
                XCTFail("Expected fileNotFound, got \(failure)")
                return
            }
            XCTAssertTrue(failure.localizedDescription.contains(missing.path))
        }
    }

    // MARK: Decode (first frame; reported path must match reality)

    private func assertFirstFrameDecodes(url: URL, width: Int, height: Int) async throws {
        let decoder = VideoDecoder(url: url)
        let frame = try await decoder.frame(at: 0)
        XCTAssertEqual(CVPixelBufferGetWidth(frame.pixelBuffer), width)
        XCTAssertEqual(CVPixelBufferGetHeight(frame.pixelBuffer), height)
        XCTAssertTrue(
            frame.pathUsed == .hardwareVideoToolbox || frame.pathUsed == .softwareAVFoundation)
        if frame.pathUsed == .softwareAVFoundation {
            XCTAssertFalse(frame.fallbackReason?.isEmpty ?? true, "software fallback must carry a reason")
        } else {
            XCTAssertNil(frame.fallbackReason, "hardware path must not carry a fallback reason")
        }
    }

    func testDecodeFirstFrameH264() async throws {
        try await assertFirstFrameDecodes(url: try await h264URL(), width: 1280, height: 720)
    }

    func testDecodeFirstFrameHEVC() async throws {
        try await assertFirstFrameDecodes(url: try await hevcURL(), width: 1920, height: 1080)
    }

    func testDecodeFirstFrameProRes() async throws {
        try await assertFirstFrameDecodes(url: try await proresURL(), width: 1280, height: 720)
    }

    // MARK: Thumbnail

    func testThumbnailH264() async throws {
        let url = try await h264URL()
        let maybeImage = await ThumbnailGenerator.thumbnail(url: url, at: 0, maxDimension: 256)
        let image = try XCTUnwrap(maybeImage)
        XCTAssertLessThanOrEqual(image.width, 256)
        XCTAssertGreaterThan(image.height, 0)
    }

    // MARK: Proxy

    func testProxy720pDimensions() async throws {
        let url = try await h264URL(width: 1920, height: 1080)
        let (item, _) = try await MediaImporter.importFile(url: url)
        let manager = ProxyManager()
        var sawProgress = false
        for try await progress in manager.generateProxy(for: item, tier: .p720, cacheDir: dir) {
            XCTAssertGreaterThanOrEqual(progress, 0)
            XCTAssertLessThanOrEqual(progress, 1)
            sawProgress = true
        }
        XCTAssertTrue(sawProgress)
        XCTAssertEqual(manager.status(for: item.id), .ready)
        let proxyURL = manager.proxyURL(for: item, tier: .p720, cacheDir: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: proxyURL.path))
        let probe = await MediaProber.probe(url: proxyURL)
        let longEdge720 = max(probe.width ?? 0, probe.height ?? 0)
        XCTAssertTrue(abs(longEdge720 - 1280) <= 2, "proxy long edge should be 1280 ± 2, got \(longEdge720)")
        XCTAssertEqual(probe.durationSeconds, 2.0, accuracy: 0.1)
    }

    func testProxy540pDimensions() async throws {
        let url = try await h264URL(width: 1920, height: 1080)
        let (item, _) = try await MediaImporter.importFile(url: url)
        let manager = ProxyManager()
        for try await _ in manager.generateProxy(for: item, tier: .p540, cacheDir: dir) {}
        let proxyURL = manager.proxyURL(for: item, tier: .p540, cacheDir: dir)
        let probe = await MediaProber.probe(url: proxyURL)
        let longEdge540 = max(probe.width ?? 0, probe.height ?? 0)
        XCTAssertTrue(abs(longEdge540 - 960) <= 2, "proxy long edge should be 960 ± 2, got \(longEdge540)")
        XCTAssertEqual(probe.durationSeconds, 2.0, accuracy: 0.1)
    }

    func testProxyNoUpscale() async throws {
        // 720p source at the 720p tier: proxy keeps source size, no upscale.
        let url = try await h264URL(width: 1280, height: 720)
        let (item, _) = try await MediaImporter.importFile(url: url)
        let manager = ProxyManager()
        for try await _ in manager.generateProxy(for: item, tier: .p720, cacheDir: dir) {}
        let probe = await MediaProber.probe(url: manager.proxyURL(for: item, tier: .p720, cacheDir: dir))
        XCTAssertEqual(probe.width, 1280)
        XCTAssertEqual(probe.height, 720)
    }

    func testProxyRelinkOriginal() async throws {
        let url = try await h264URL(width: 1920, height: 1080)
        let (item, _) = try await MediaImporter.importFile(url: url)
        let manager = ProxyManager()
        for try await _ in manager.generateProxy(for: item, tier: .p720, cacheDir: dir) {}
        // Playback in proxy mode returns the proxy…
        let playback = try manager.playbackURL(
            for: item, proxyStatus: .ready, preferProxy: true, cacheDir: dir)
        XCTAssertEqual(playback, manager.proxyURL(for: item, tier: .p720, cacheDir: dir))
        // …while the original URL is always the source, even in proxy mode.
        XCTAssertEqual(manager.originalURL(for: item).path, url.path)
    }

    func testMissingProxyHardError() async throws {
        let url = try await h264URL()
        let (item, _) = try await MediaImporter.importFile(url: url)
        let manager = ProxyManager()
        for status in [ProxyStatus.missing, .notStarted, .failed(reason: "boom"), .cancelled] {
            XCTAssertThrowsError(
                try manager.playbackURL(for: item, proxyStatus: status, preferProxy: true, cacheDir: dir)
            ) { error in
                guard case ProxyError.missingProxy = error else {
                    XCTFail("Expected ProxyError.missingProxy for status \(status), got \(error)")
                    return
                }
            }
        }
        // Original mode never throws for a missing proxy.
        XCTAssertNoThrow(try manager.playbackURL(
            for: item, proxyStatus: .missing, preferProxy: false, cacheDir: dir))
    }

    func testProxyCancel() async throws {
        let url = try await h264URL(width: 1920, height: 1080, duration: 10.0)
        let (item, _) = try await MediaImporter.importFile(url: url)
        let manager = ProxyManager()
        let task = Task {
            for try await _ in manager.generateProxy(for: item, tier: .p720, cacheDir: dir) {}
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        _ = await task.result
        // Poll briefly for the terminal status to settle.
        func isTerminal(_ s: ProxyStatus) -> Bool {
            switch s {
            case .cancelled, .ready, .failed: return true
            default: return false
            }
        }
        var status = manager.status(for: item.id)
        let deadline = Date().addingTimeInterval(5)
        while !isTerminal(status), Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            status = manager.status(for: item.id)
        }
        if status == .ready {
            throw XCTSkip("Proxy export finished before cancellation could be observed on this runner")
        }
        XCTAssertEqual(status, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: manager.proxyURL(for: item, tier: .p720, cacheDir: dir).path),
            "Cancelled proxy must not leave a partial file")
    }

    // MARK: Transcode

    func testTranscodeRoundTrip() async throws {
        let url = try await h264URL(width: 1920, height: 1080)
        let dest = dir.appendingPathComponent("transcoded.mp4")
        let (item, probe) = try await Transcoder.transcodeAndImport(url: url, destination: dest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertEqual(item.transcodedFrom, url.path)
        XCTAssertEqual(probe.durationSeconds, 2.0, accuracy: 0.1)
        XCTAssertEqual(probe.width, 1920)
        XCTAssertEqual(probe.height, 1080)
    }

    func testTranscodeUnsupportedContainer() async throws {
        // Same H.264 bytes, .mkv name: AVFoundation cannot demux the
        // container, so import must fail with a transcode recommendation.
        let source = try await h264URL()
        let mkvURL = dir.appendingPathComponent("renamed.mkv")
        try FileManager.default.copyItem(at: source, to: mkvURL)
        do {
            _ = try await MediaImporter.importFile(url: mkvURL)
            throw XCTSkip("Runner unexpectedly accepted the MKV-renamed MP4; transcode-path test not applicable")
        } catch let failure as ImportFailure {
            XCTAssertTrue(failure.transcodeRecommended)
            XCTAssertFalse(failure.localizedDescription.isEmpty)
        }
    }

    // MARK: Waveform

    func testWaveformTone() async throws {
        let url = try await toneAudioURL()
        let peaks = await WaveformGenerator.peaks(for: url, bucketCount: 100)
        XCTAssertEqual(peaks.count, 100)
        XCTAssertTrue(peaks.allSatisfy { $0 >= 0 && $0 <= 1 })
        XCTAssertGreaterThan(peaks.max() ?? 0, 0.5, "440 Hz tone at 0.7 amplitude must produce a loud peak")
    }

    func testWaveformAudioLessFile() async throws {
        let url = try await h264URL()
        let peaks = await WaveformGenerator.peaks(for: url, bucketCount: 100)
        XCTAssertTrue(peaks.isEmpty, "video-only file has no audio track, so peaks must be empty, not an error")
    }

    // MARK: Failure strings (bilingual, non-empty for every case)

    func testImportFailureStrings() {
        let cases: [ImportFailure] = [
            .fileNotFound(path: "/tmp/missing.mp4"),
            .unreadableContainer,
            .noStreams,
            .unsupportedCodec(codec: "VP9"),
            .unsupportedProfile(detail: "High 4:4:4 Predictive"),
            .unsupportedBitDepth(depth: 12),
            .corruptFile,
        ]
        for failure in cases {
            XCTAssertFalse(failure.localizedDescription.isEmpty, "\(failure) needs a description")
            XCTAssertFalse(failure.recoverySuggestion.isEmpty, "\(failure) needs an English suggestion")
            XCTAssertFalse(failure.recoverySuggestionZH.isEmpty, "\(failure) needs a Chinese suggestion")
            XCTAssertNotEqual(
                failure.recoverySuggestion, failure.recoverySuggestionZH,
                "\(failure): EN and ZH suggestions must differ")
        }
    }

    // MARK: Pure proxy sizing

    func testProxyTargetSizePure() {
        XCTAssertEqual(
            ProxyManager.expectedProxyDimensions(sourceWidth: 1920, sourceHeight: 1080, tier: .p720).width, 1280)
        XCTAssertEqual(
            ProxyManager.expectedProxyDimensions(sourceWidth: 1920, sourceHeight: 1080, tier: .p720).height, 720)
        XCTAssertEqual(
            ProxyManager.expectedProxyDimensions(sourceWidth: 1080, sourceHeight: 1920, tier: .p720).width, 720)
        XCTAssertEqual(
            ProxyManager.expectedProxyDimensions(sourceWidth: 1080, sourceHeight: 1920, tier: .p720).height, 1280)
        // Source smaller than the tier: no upscale.
        let small = ProxyManager.expectedProxyDimensions(sourceWidth: 720, sourceHeight: 480, tier: .p720)
        XCTAssertEqual(small.width, 720)
        XCTAssertEqual(small.height, 480)
        XCTAssertEqual(
            ProxyManager.expectedProxyDimensions(sourceWidth: 1920, sourceHeight: 1080, tier: .p540).width, 960)
        XCTAssertEqual(
            ProxyManager.expectedProxyDimensions(sourceWidth: 1920, sourceHeight: 1080, tier: .p540).height, 540)
    }

    // MARK: Model round-trip (S1 fields)

    func testMediaItemS1FieldsRoundTrip() throws {
        var project = CatCutProject()
        var item = MediaItem()
        item.name = "clip"
        item.path = "/tmp/clip.mp4"
        item.probeWarnings = ["Bit depth unknown."]
        item.proxyTier = "720p"
        item.proxyPath = "/tmp/cache/proxies/abc_720p.mp4"
        item.proxyStatusRaw = "ready"
        item.thumbnailCached = true
        item.waveformCached = true
        item.transcodedFrom = "/tmp/original.mkv"
        project.media = [item]
        let store = ProjectStore()
        let url = dir.appendingPathComponent("s1.catcut")
        try store.save(project, to: url)
        let loaded = try store.load(from: url)
        XCTAssertTrue(loaded.warnings.isEmpty, "S1 media keys must be known: \(loaded.warnings)")
        let back = try XCTUnwrap(loaded.project.media.first)
        XCTAssertEqual(back.probeWarnings, ["Bit depth unknown."])
        XCTAssertEqual(back.proxyTier, "720p")
        XCTAssertEqual(back.proxyPath, "/tmp/cache/proxies/abc_720p.mp4")
        XCTAssertEqual(back.proxyStatusRaw, "ready")
        XCTAssertTrue(back.thumbnailCached)
        XCTAssertTrue(back.waveformCached)
        XCTAssertEqual(back.transcodedFrom, "/tmp/original.mkv")
    }

    // MARK: Store end-to-end (import → auto proxy → playback resolution)

    func testStoreImportAndProxy() async throws {
        let url = try await h264URL(width: 1920, height: 1080)
        let store = await MediaLibraryStore(cacheDirectory: dir)
        await store.importFile(url: url)
        let items = await store.items
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        let probe = await store.probeResults[item.id]
        XCTAssertNotNil(probe)
        // Wait for the auto-generated proxy (background, default ON).
        let deadline = Date().addingTimeInterval(20)
        var status = await store.proxyStatus[item.id]
        while status != .ready, Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
            status = await store.proxyStatus[item.id]
        }
        XCTAssertEqual(status, .ready, "proxy should become ready within 20s")
        // Proxy playback resolves to the proxy file…
        let proxyPlayback = try await store.playbackURL(for: item)
        let expectedProxyPath = await store.proxyManager.proxyURL(for: item, tier: .p720, cacheDir: dir).path
        XCTAssertEqual(proxyPlayback.path, expectedProxyPath)
        // …and Original playback resolves to the source.
        await MainActor.run { store.playbackSource = .original }
        let originalPlayback = try await store.playbackURL(for: item)
        XCTAssertEqual(originalPlayback.path, url.path)
        // Export always uses the original.
        let exportURL = await store.originalURL(for: item)
        XCTAssertEqual(exportURL.path, url.path)
    }
}
