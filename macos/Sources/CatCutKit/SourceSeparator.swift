// MARK: - AI vocal separation with HTDemucs (S10)
//
// The S4–S9 vocal separation was centre-channel cancellation only
// (`VocalSeparator` — (L−R)/2), honestly labelled "not AI". This file
// is the real AI separator. `VocalSeparator` is untouched: its
// centre-cancellation behaviour is pinned by existing tests and it
// stays as the instant, no-model fallback.
//
// Model: HTDemucs (adefossez/demucs, MIT), converted to Core ML by
// john-rocky / mlboydaisuke (`HTDemucs_SourceSeparation_F32`,
// 44.1 kHz stereo, 4 stems — drums, bass, other, vocals —
// compute units `.cpuOnly` per the model card, peak RAM ~1 GB).
// The `.mlpackage` is bundled under
// `CatCutKit/Resources/Models/HTDemucs_SourceSeparation_F32.mlpackage/`.
// Its `weight.bin` is 104,599,040 bytes — over the 100 MB per-file
// GitHub Contents API limit — so it ships as two halves,
// `weight.bin.part0` + `weight.bin.part1`, reassembled on first use
// into Application Support and SHA-256-verified against the
// publisher's pinned hash before the model is compiled. (If a future
// build bundles the whole `weight.bin`, it is used directly.)
//
// Host contract (from the conversion's own sample app, same model):
// the model is stateless and takes 7.8 s segments (343,980 samples
// @ 44.1 kHz). Its two inputs are the stereo waveform
// `audio_waveform` [1,2,343980] and the complex STFT packed as four
// channels `spectral_magnitude` [1,4,2048,336] (4096-point FFT,
// 1024 hop, periodic Hann, reflect padding, 1/√4096 normalisation —
// PyTorch `torch.stft(normalized=True)` parity). Its two outputs are
// `freq_output` [1,16,2048,336] (4 stems × L/R × real/imag, inverse
// STFT + √4096 rescale) and `time_output` [1,8,343980] (4 stems ×
// stereo); each stem is the SUM of its frequency and time branches.
// Segments overlap by 25% with a triangular window and overlap-add,
// exactly as the reference host does. Source order is Demucs order:
// drums, bass, other, vocals.
//
// `segmentProcessor` is injectable so chunking, overlap-add,
// resampling and stem assembly are fully testable without the model
// (a stub that returns its input as the vocals stem and silence
// elsewhere); the real-model test asserts on a synthetic mix with
// the model loaded, and skips loudly when the model cannot compile
// on the runner.

import Accelerate
import AVFoundation
import CoreML
import CryptoKit
import Foundation

// MARK: - Errors

public enum SourceSeparationError: Error, LocalizedError, Equatable {
    case modelNotAvailable
    case packageCorrupt(String)
    case invalidInput(String)
    case resampleFailed(String)
    case predictionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotAvailable:
            return "AI vocal separation is not available: the HTDemucs Core ML model is not bundled in this build. Centre-channel removal is still available instead."
        case .packageCorrupt(let m):
            return "AI vocal separation model package is corrupt: \(m)."
        case .invalidInput(let m):
            return "AI vocal separation: invalid input — \(m)."
        case .resampleFailed(let m):
            return "AI vocal separation: resampling failed — \(m)."
        case .predictionFailed(let m):
            return "AI vocal separation: the model failed — \(m)."
        }
    }
}

// MARK: - Result

/// Four HTDemucs stems, in Demucs order, at the input sample rate.
public struct DemucsStems: Equatable {
    public var drums: PCMBuffer
    public var bass: PCMBuffer
    public var other: PCMBuffer
    public var vocals: PCMBuffer

    public init(drums: PCMBuffer, bass: PCMBuffer, other: PCMBuffer, vocals: PCMBuffer) {
        self.drums = drums
        self.bass = bass
        self.other = other
        self.vocals = vocals
    }

    /// The non-vocal mix (drums + bass + other), i.e. the "music"
    /// side of a vocals/music split.
    public var music: PCMBuffer {
        let count = max(drums.frameCount, bass.frameCount, other.frameCount)
        var left = [Float](repeating: 0, count: count)
        var right = [Float](repeating: 0, count: count)
        for stem in [drums, bass, other] {
            let l = stem.channel(0), r = stem.channel(1)
            for i in 0..<min(count, l.count) { left[i] += l[i] }
            for i in 0..<min(count, r.count) { right[i] += r[i] }
        }
        return PCMBuffer(stereo: left, right: right, sampleRate: vocals.sampleRate)
    }
}

// MARK: - DSP (pure; ported host contract, CatCutKit implementation)

/// The Demucs host-side DSP: STFT / iSTFT and segment bookkeeping.
/// Constants are the model's contract (4096 FFT / 1024 hop /
/// 336 frames / 343,980-sample segments @ 44.1 kHz); the code here is
/// an independent implementation of that contract on vDSP.
public enum DemucsDSP {
    public static let fftSize = 4096
    public static let hopSize = 1024
    public static let numBins = 2048
    public static let numFrames = 336
    public static let segmentLength = 343980
    public static let sampleRate = 44_100.0
    public static let overlap = 0.25
    public static var segmentStride: Int { Int(Double(segmentLength) * (1.0 - overlap)) }

    /// Periodic Hann window (PyTorch `hann_window(periodic=True)`).
    public static let window: [Float] = (0..<fftSize).map {
        Float(0.5 * (1.0 - cos(2.0 * Double.pi * Double($0) / Double(fftSize))))
    }

    /// Reflect-pad with asymmetric amounts (PyTorch `F.pad`
    /// `mode='reflect'`).
    public static func reflectPad(signal: [Float], left: Int, right: Int) -> [Float] {
        let n = signal.count
        guard n > 1, left >= 0, right >= 0 else { return signal }
        var padded = [Float](repeating: 0, count: n + left + right)
        for i in 0..<left { padded[i] = signal[left - i] }
        padded.replaceSubrange(left..<(left + n), with: signal)
        for i in 0..<right { padded[left + n + i] = signal[n - 2 - i] }
        return padded
    }

    /// Forward STFT (vDSP). Returns real/imag planes in
    /// [bin][frame] layout, `numBins` bins × `frames` frames, with
    /// the DC bin's imaginary part zero. Values are unnormalised
    /// (the caller applies 1/√4096 to match `torch.stft`).
    public static func forwardSTFT(signal: [Float]) -> (real: [Float], imag: [Float], frames: Int) {
        let log2n = vDSP_Length(log2(Float(fftSize)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return ([], [], 0) }
        defer { vDSP_destroy_fftsetup(setup) }
        let halfN = fftSize / 2
        let totalFrames = max(1, (signal.count - fftSize) / hopSize + 1)
        var allReal = [Float](repeating: 0, count: numBins * totalFrames)
        var allImag = [Float](repeating: 0, count: numBins * totalFrames)
        var frame = [Float](repeating: 0, count: fftSize)
        var rp = [Float](repeating: 0, count: halfN)
        var ip = [Float](repeating: 0, count: halfN)
        for f in 0..<totalFrames {
            let start = f * hopSize
            let avail = min(fftSize, max(0, signal.count - start))
            vDSP_vclr(&frame, 1, vDSP_Length(fftSize))
            if avail > 0 {
                signal.withUnsafeBufferPointer { src in
                    frame.withUnsafeMutableBufferPointer { dst in
                        memcpy(dst.baseAddress!, src.baseAddress! + start, avail * MemoryLayout<Float>.size)
                    }
                }
            }
            vDSP_vmul(frame, 1, window, 1, &frame, 1, vDSP_Length(fftSize))
            frame.withUnsafeBufferPointer { src in
                src.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                    rp.withUnsafeMutableBufferPointer { rpBuf in
                        ip.withUnsafeMutableBufferPointer { ipBuf in
                            var sc = DSPSplitComplex(realp: rpBuf.baseAddress!, imagp: ipBuf.baseAddress!)
                            vDSP_ctoz(complexPtr, 2, &sc, 1, vDSP_Length(halfN))
                        }
                    }
                }
            }
            rp.withUnsafeMutableBufferPointer { rpBuf in
                ip.withUnsafeMutableBufferPointer { ipBuf in
                    var sc = DSPSplitComplex(realp: rpBuf.baseAddress!, imagp: ipBuf.baseAddress!)
                    vDSP_fft_zrip(setup, &sc, 1, log2n, FFTDirection(kFFTDirection_Forward))
                }
            }
            // vDSP's real FFT packs DC/Nyquist specially; the first
            // bin is halved here and the DC imaginary part is zero,
            // matching the reference host's unpacking.
            allReal[f] = rp[0] * 0.5
            allImag[f] = 0
            for k in 1..<numBins {
                let idx = k * totalFrames + f
                allReal[idx] = rp[k] * 0.5
                allImag[idx] = ip[k] * 0.5
            }
        }
        return (allReal, allImag, totalFrames)
    }

    /// Spectral model input for one stereo segment: the complex STFT
    /// of each channel, reflect-padded to exactly `numFrames`
    /// frames, packed as [L-re, L-im, R-re, R-im] in [bin][frame]
    /// layout, normalised by 1/√4096 (`torch.stft(normalized=True)`).
    public static func spectralInput(left: [Float], right: [Float]) -> [Float] {
        let padLeft = hopSize / 2 * 3
        let padRight = padLeft + numFrames * hopSize - segmentLength
        let channelSize = numBins * numFrames
        var result = [Float](repeating: 0, count: 4 * channelSize)
        for (ch, signal) in [left, right].enumerated() {
            let padded = reflectPad(signal: signal, left: padLeft, right: padRight)
            let (real, imag, _) = forwardSTFT(signal: padded)
            guard real.count == channelSize, imag.count == channelSize else { continue }
            result.replaceSubrange((ch * 2) * channelSize..<(ch * 2 + 1) * channelSize, with: real)
            result.replaceSubrange((ch * 2 + 1) * channelSize..<(ch * 2 + 2) * channelSize, with: imag)
        }
        var scale = Float(1.0 / sqrt(Double(fftSize)))
        vDSP_vsmul(result, 1, &scale, &result, 1, vDSP_Length(result.count))
        return result
    }

    /// Inverse STFT with overlap-add and window-sum normalisation.
    /// `real`/`imag` are [bin][frame] planes; `outputLength` is the
    /// number of samples to produce.
    public static func inverseSTFT(real: [Float], imag: [Float], outputLength: Int) -> [Float] {
        let log2n = vDSP_Length(log2(Float(fftSize)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        let halfN = fftSize / 2
        let totalFrames = max(0, real.count / numBins)
        var output = [Float](repeating: 0, count: outputLength)
        var windowSum = [Float](repeating: 0, count: outputLength)
        var rp = [Float](repeating: 0, count: halfN)
        var ip = [Float](repeating: 0, count: halfN)
        var frame = [Float](repeating: 0, count: fftSize)
        for f in 0..<totalFrames {
            rp[0] = real[f] * 2.0
            ip[0] = 0
            for k in 1..<numBins {
                let idx = k * totalFrames + f
                rp[k] = real[idx] * 2.0
                ip[k] = imag[idx] * 2.0
            }
            rp.withUnsafeMutableBufferPointer { rpBuf in
                ip.withUnsafeMutableBufferPointer { ipBuf in
                    var sc = DSPSplitComplex(realp: rpBuf.baseAddress!, imagp: ipBuf.baseAddress!)
                    vDSP_fft_zrip(setup, &sc, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                }
            }
            rp.withUnsafeBufferPointer { rpBuf in
                ip.withUnsafeBufferPointer { ipBuf in
                    var sc = DSPSplitComplex(
                        realp: UnsafeMutablePointer(mutating: rpBuf.baseAddress!),
                        imagp: UnsafeMutablePointer(mutating: ipBuf.baseAddress!))
                    frame.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                            vDSP_ztoc(&sc, 1, complexPtr, 2, vDSP_Length(halfN))
                        }
                    }
                }
            }
            var scale: Float = 1.0 / Float(2 * fftSize)
            vDSP_vsmul(frame, 1, &scale, &frame, 1, vDSP_Length(fftSize))
            vDSP_vmul(frame, 1, window, 1, &frame, 1, vDSP_Length(fftSize))
            let start = f * hopSize
            for i in 0..<fftSize {
                let idx = start + i
                guard idx < outputLength else { break }
                output[idx] += frame[i]
                windowSum[idx] += window[i] * window[i]
            }
        }
        for i in 0..<outputLength where windowSum[i] > 1e-8 {
            output[i] /= windowSum[i]
        }
        return output
    }

    /// Inverse of `spectralInput` for one mono channel: re-pads the
    /// 336 frames to 340 (offset 2), runs the inverse STFT, and trims
    /// the padding to exactly one segment. The caller multiplies the
    /// result by √4096 (undoing the forward normalisation).
    public static func inverseSpec(real: [Float], imag: [Float]) -> [Float] {
        let totalFrames = numFrames + 4
        let specPad = hopSize / 2 * 3
        let centerPad = fftSize / 2
        var paddedReal = [Float](repeating: 0, count: numBins * totalFrames)
        var paddedImag = [Float](repeating: 0, count: numBins * totalFrames)
        for bin in 0..<numBins {
            let srcOffset = bin * numFrames
            let dstOffset = bin * totalFrames + 2
            paddedReal.replaceSubrange(
                dstOffset..<(dstOffset + numFrames),
                with: real[srcOffset..<(srcOffset + numFrames)])
            paddedImag.replaceSubrange(
                dstOffset..<(dstOffset + numFrames),
                with: imag[srcOffset..<(srcOffset + numFrames)])
        }
        let rawLen = (totalFrames - 1) * hopSize + fftSize
        let raw = inverseSTFT(real: paddedReal, imag: paddedImag, outputLength: rawLen)
        let trimStart = centerPad + specPad
        guard raw.count >= trimStart + segmentLength else { return [] }
        return Array(raw[trimStart..<(trimStart + segmentLength)])
    }

    /// Triangular overlap-add window (reference host's `buildWeight`):
    /// ramps 0→1 over the first half, 1→0 over the second, normalised
    /// so the peak is 1.
    public static func triangularWeight() -> [Float] {
        let half = segmentLength / 2
        var w = [Float](repeating: 0, count: segmentLength)
        for i in 0..<half { w[i] = Float(i + 1) }
        for i in half..<segmentLength { w[i] = Float(segmentLength - i) }
        var maxVal: Float = 0
        vDSP_maxv(w, 1, &maxVal, vDSP_Length(segmentLength))
        if maxVal > 0 {
            var inv = 1.0 / maxVal
            vDSP_vsmul(w, 1, &inv, &w, 1, vDSP_Length(segmentLength))
        }
        return w
    }

    /// Segment start offsets for a full track (25% overlap; the last
    /// segment is shifted back so it ends exactly at the track end).
    public static func segmentOrigins(totalSamples: Int) -> [Int] {
        guard totalSamples > 0 else { return [] }
        if totalSamples <= segmentLength { return [0] }
        let stride = segmentStride
        let count = max(1, Int(ceil(Double(totalSamples - segmentLength) / Double(stride))) + 1)
        return (0..<count).map { min($0 * stride, totalSamples - segmentLength) }
    }
}

// MARK: - Separator (model loading + segmentation + overlap-add)

/// HTDemucs AI source separation. The model file handling, the
/// segment loop and the stem assembly live here; the DSP lives in
/// `DemucsDSP` above.
public enum DemucsSeparator {
    public static let modelName = "HTDemucs_SourceSeparation_F32"
    public static let modelExtension = "mlpackage"
    public static let modelsSubdirectory = "Models"
    /// SHA-256 of the publisher's `weight.bin`, verified against the
    /// publisher's zipped `.mlpackage` (SHA-256 of the zip matches the
    /// model card). A reassembled weight file that does not match is
    /// refused, never silently used.
    public static let expectedWeightSHA256 =
        "508b3a0e3f9fd69db1e252ee120d5fc5cff742cad4a3bea9ccab42248f80efb3"
    public static let weightFileName = "weight.bin"
    public static let weightPartNames = [
        "weight.bin.part0", "weight.bin.part1", "weight.bin.part2",
        "weight.bin.part3", "weight.bin.part4", "weight.bin.part5",
    ]
    public static let weightByteCount = 104_599_040
    /// Model card: `cpuOnly` is the verified configuration — moving
    /// to another compute unit can silently change the numerics or
    /// crash on the GPU.
    public static let spectralInputName = "spectral_magnitude"
    public static let waveformInputName = "audio_waveform"
    public static let freqOutputName = "freq_output"
    public static let timeOutputName = "time_output"
    /// Demucs source order: drums, bass, other, vocals.
    public static let sourceOrder = ["drums", "bass", "other", "vocals"]

    // MARK: Package location

    /// URL of the bundled `.mlpackage` directory, or nil when it is
    /// not in this build.
    public static var bundledPackageURL: URL? {
        Bundle.module.url(
            forResource: modelName, withExtension: modelExtension,
            subdirectory: modelsSubdirectory)
    }

    private static var preparedURLCache: URL?
    private static let lock = NSLock()
    private static var cachedModel: MLModel?

    /// Returns a directory holding a complete, verified `.mlpackage`.
    /// Prefers the bundled package when its `weight.bin` is already
    /// whole; otherwise reassembles the six shipped parts into
    /// Application Support and verifies the SHA-256 before returning.
    /// Throws `.modelNotAvailable` when nothing is bundled, and
    /// `.packageCorrupt` when the parts do not reassemble to the
    /// pinned hash.
    public static func preparedPackageURL() throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        return try preparedPackageURLLocked()
    }

    /// As `preparedPackageURL`, but the caller must already hold
    /// `lock` (NSLock is not re-entrant).
    static func preparedPackageURLLocked() throws -> URL {
        if let preparedURLCache { return preparedURLCache }
        guard let bundleURL = bundledPackageURL else {
            throw SourceSeparationError.modelNotAvailable
        }
        let weightsDir = bundleURL
            .appendingPathComponent("Data/com.apple.CoreML/weights")
        let wholeWeight = weightsDir.appendingPathComponent(weightFileName)
        if fileSize(wholeWeight) == weightByteCount {
            preparedURLCache = bundleURL
            return bundleURL
        }
        // Reassemble the halves into Application Support.
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
            .appendingPathComponent("CatCut/Models/\(modelName).\(modelExtension)")
        let targetWeights = support
            .appendingPathComponent("Data/com.apple.CoreML/weights")
        try FileManager.default.createDirectory(
            at: targetWeights, withIntermediateDirectories: true)
        // Copy the small files (spec + manifest) from the bundle.
        for relative in [
            "Data/com.apple.CoreML/model.mlmodel",
            "Manifest.json",
        ] {
            let src = bundleURL.appendingPathComponent(relative)
            let dst = support.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: dst.path) {
                try FileManager.default.removeItem(at: dst)
            }
            try FileManager.default.copyItem(at: src, to: dst)
        }
        let targetWeight = targetWeights.appendingPathComponent(weightFileName)
        // Reassemble only when the cached copy is missing or wrong;
        // otherwise reuse it (reassembly writes ~100 MB).
        if fileSize(targetWeight) != weightByteCount
            || sha256(of: targetWeight) != expectedWeightSHA256 {
            try reassembleWeight(partsFrom: weightsDir, to: targetWeight)
            guard sha256(of: targetWeight) == expectedWeightSHA256 else {
                try? FileManager.default.removeItem(at: targetWeight)
                throw SourceSeparationError.packageCorrupt(
                    "reassembled weight.bin does not match the pinned SHA-256")
            }
        }
        preparedURLCache = support
        return support
    }

    /// Concatenates the six shipped parts into `destination`.
    static func reassembleWeight(partsFrom dir: URL, to destination: URL) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: destination) else {
            throw SourceSeparationError.packageCorrupt("could not create reassembled weight file")
        }
        defer { try? handle.close() }
        for part in weightPartNames {
            let partURL = dir.appendingPathComponent(part)
            guard let data = try? Data(contentsOf: partURL) else {
                throw SourceSeparationError.packageCorrupt("missing weight part: \(part)")
            }
            try handle.write(contentsOf: data)
        }
    }

    private static func fileSize(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    }

    /// SHA-256 hex of a file, streamed (the weight file is ~100 MB).
    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Forgets cached model/package state (tests only).
    static func resetForTests() {
        lock.lock()
        defer { lock.unlock() }
        cachedModel = nil
        preparedURLCache = nil
    }

    // MARK: Model loading (cached)

    /// Loads (and compiles, on first use) the bundled model with
    /// `.cpuOnly` compute units. Throws `.modelNotAvailable` when no
    /// model is bundled.
    public static func loadModel() throws -> MLModel {
        lock.lock()
        defer { lock.unlock() }
        if let cachedModel { return cachedModel }
        let packageURL: URL
        do {
            packageURL = try preparedPackageURLLocked()
        } catch let error as SourceSeparationError {
            throw error
        } catch {
            throw SourceSeparationError.modelNotAvailable
        }
        return try loadModelFromPackage(packageURL)
    }

    /// Compiles + loads from an already-prepared package URL. Called
    /// with `lock` held by `loadModel`; also usable directly by tests
    /// that prepared a package themselves.
    static func loadModelFromPackage(_ packageURL: URL) throws -> MLModel {
        if let cachedModel { return cachedModel }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        let compiled: URL
        do {
            // NOTE: compileModel has no configuration overload, so
            // compilation always targets every compute unit including
            // the Neural Engine, even though the load below is cpuOnly.
            // On a headless CI runner VM (no Neural Engine) compiling
            // this model traps the process (SIGTRAP, runs #10/#13/#17)
            // instead of failing cleanly; the real-model tests skip
            // under CI for that reason and are verified on a real Mac.
            compiled = try MLModel.compileModel(at: packageURL)
        } catch {
            throw SourceSeparationError.predictionFailed(
                "could not compile the separation model: \(error.localizedDescription)")
        }
        do {
            let model = try MLModel(contentsOf: compiled, configuration: config)
            cachedModel = model
            return model
        } catch {
            throw SourceSeparationError.predictionFailed(
                "could not load the separation model: \(error.localizedDescription)")
        }
    }

    // MARK: - Separation

    /// One segment's model run. `segmentProcessor` is injectable:
    /// the default runs the real model; tests pass a stub to exercise
    /// chunking / overlap-add / resampling without the model.
    public typealias SegmentProcessor = (
        _ left: [Float], _ right: [Float]
    ) throws -> [(left: [Float], right: [Float])]

    /// Separates a stereo buffer into the four HTDemucs stems at the
    /// input sample rate. Input is resampled to 44.1 kHz for the
    /// model and the stems are resampled back. `progress` reports
    /// 0…1 across segments.
    public static func separate(
        _ stereo: PCMBuffer,
        progress: ((Double) -> Void)? = nil,
        segmentProcessor: SegmentProcessor? = nil
    ) async throws -> DemucsStems {
        guard stereo.channelCount >= 2, !stereo.isEmpty else {
            throw SourceSeparationError.invalidInput("separation needs non-empty stereo audio")
        }
        let at441 = stereo.sampleRate == DemucsDSP.sampleRate
            ? stereo
            : try resample(stereo, to: DemucsDSP.sampleRate)
        let left = at441.channel(0)
        let right = at441.channel(1)
        let total = min(left.count, right.count)
        let processor = segmentProcessor ?? { try processSegment(left: $0, right: $1) }
        let weight = DemucsDSP.triangularWeight()
        let origins = DemucsDSP.segmentOrigins(totalSamples: total)
        var accL = (0..<4).map { _ in [Float](repeating: 0, count: total) }
        var accR = (0..<4).map { _ in [Float](repeating: 0, count: total) }
        var weightSum = [Float](repeating: 0, count: total)
        for (index, origin) in origins.enumerated() {
            let chunkLen = min(DemucsDSP.segmentLength, total - origin)
            var segL = Array(left[origin..<(origin + chunkLen)])
            var segR = Array(right[origin..<(origin + chunkLen)])
            if segL.count < DemucsDSP.segmentLength {
                segL.append(contentsOf: [Float](
                    repeating: 0, count: DemucsDSP.segmentLength - segL.count))
                segR.append(contentsOf: [Float](
                    repeating: 0, count: DemucsDSP.segmentLength - segR.count))
            }
            let stems = try processor(segL, segR)
            guard stems.count == 4 else {
                throw SourceSeparationError.predictionFailed(
                    "segment processor returned \(stems.count) stems, expected 4")
            }
            for stemIndex in 0..<4 {
                for i in 0..<chunkLen {
                    accL[stemIndex][origin + i] += stems[stemIndex].left[i] * weight[i]
                    accR[stemIndex][origin + i] += stems[stemIndex].right[i] * weight[i]
                }
            }
            for i in 0..<chunkLen { weightSum[origin + i] += weight[i] }
            progress?(Double(index + 1) / Double(origins.count))
        }
        for stemIndex in 0..<4 {
            for i in 0..<total where weightSum[i] > 1e-8 {
                accL[stemIndex][i] /= weightSum[i]
                accR[stemIndex][i] /= weightSum[i]
            }
        }
        var stems = DemucsStems(
            drums: PCMBuffer(stereo: accL[0], right: accR[0], sampleRate: DemucsDSP.sampleRate),
            bass: PCMBuffer(stereo: accL[1], right: accR[1], sampleRate: DemucsDSP.sampleRate),
            other: PCMBuffer(stereo: accL[2], right: accR[2], sampleRate: DemucsDSP.sampleRate),
            vocals: PCMBuffer(stereo: accL[3], right: accR[3], sampleRate: DemucsDSP.sampleRate))
        if stereo.sampleRate != DemucsDSP.sampleRate {
            stems = DemucsStems(
                drums: try resample(stems.drums, to: stereo.sampleRate),
                bass: try resample(stems.bass, to: stereo.sampleRate),
                other: try resample(stems.other, to: stereo.sampleRate),
                vocals: try resample(stems.vocals, to: stereo.sampleRate))
        }
        return stems
    }

    /// Vocals + music (drums + bass + other) split — the two-stem
    /// view the vocal-removal feature needs.
    public static func separateVocals(
        _ stereo: PCMBuffer,
        progress: ((Double) -> Void)? = nil,
        segmentProcessor: SegmentProcessor? = nil
    ) async throws -> (vocals: PCMBuffer, music: PCMBuffer) {
        let stems = try await separate(stereo, progress: progress, segmentProcessor: segmentProcessor)
        return (vocals: stems.vocals, music: stems.music)
    }

    // MARK: - One segment through the model

    /// Runs one 7.8 s stereo segment through the model and returns
    /// the four stems (drums, bass, other, vocals), each stereo.
    public static func processSegment(
        left: [Float], right: [Float], model: MLModel? = nil
    ) throws -> [(left: [Float], right: [Float])] {
        guard left.count == DemucsDSP.segmentLength,
              right.count == DemucsDSP.segmentLength else {
            throw SourceSeparationError.invalidInput(
                "segment must be \(DemucsDSP.segmentLength) samples, got \(left.count)")
        }
        let model = try model ?? loadModel()
        let spectral = DemucsDSP.spectralInput(left: left, right: right)
        let spectralArray = try multiArray(
            shape: [1, 4, DemucsDSP.numBins, DemucsDSP.numFrames],
            values: spectral)
        let waveformArray = try multiArray(
            shape: [1, 2, DemucsDSP.segmentLength],
            values: left + right)
        let input: MLFeatureProvider
        do {
            input = try MLDictionaryFeatureProvider(dictionary: [
                spectralInputName: MLFeatureValue(multiArray: spectralArray),
                waveformInputName: MLFeatureValue(multiArray: waveformArray),
            ])
        } catch {
            throw SourceSeparationError.invalidInput("could not build model input: \(error.localizedDescription)")
        }
        let output: MLFeatureProvider
        do {
            output = try model.prediction(from: input)
        } catch {
            throw SourceSeparationError.predictionFailed(error.localizedDescription)
        }
        guard let freqOut = output.featureValue(for: freqOutputName)?.multiArrayValue,
              let timeOut = output.featureValue(for: timeOutputName)?.multiArrayValue else {
            throw SourceSeparationError.predictionFailed("model output is missing a stem tensor")
        }
        let ispecScale = Float(sqrt(Double(DemucsDSP.fftSize)))
        var results: [(left: [Float], right: [Float])] = []
        for stem in 0..<4 {
            let freqLR = try channel(freqOut, channel: 4 * stem, height: DemucsDSP.numBins, width: DemucsDSP.numFrames)
            let freqLI = try channel(freqOut, channel: 4 * stem + 1, height: DemucsDSP.numBins, width: DemucsDSP.numFrames)
            let freqRR = try channel(freqOut, channel: 4 * stem + 2, height: DemucsDSP.numBins, width: DemucsDSP.numFrames)
            let freqRI = try channel(freqOut, channel: 4 * stem + 3, height: DemucsDSP.numBins, width: DemucsDSP.numFrames)
            var freqLeft = DemucsDSP.inverseSpec(real: freqLR, imag: freqLI)
            var freqRight = DemucsDSP.inverseSpec(real: freqRR, imag: freqRI)
            var scale = ispecScale
            vDSP_vsmul(freqLeft, 1, &scale, &freqLeft, 1, vDSP_Length(freqLeft.count))
            vDSP_vsmul(freqRight, 1, &scale, &freqRight, 1, vDSP_Length(freqRight.count))
            let timeLeft = try channel1D(timeOut, channel: 2 * stem, width: DemucsDSP.segmentLength)
            let timeRight = try channel1D(timeOut, channel: 2 * stem + 1, width: DemucsDSP.segmentLength)
            var stemLeft = [Float](repeating: 0, count: DemucsDSP.segmentLength)
            var stemRight = [Float](repeating: 0, count: DemucsDSP.segmentLength)
            vDSP_vadd(freqLeft, 1, timeLeft, 1, &stemLeft, 1, vDSP_Length(DemucsDSP.segmentLength))
            vDSP_vadd(freqRight, 1, timeRight, 1, &stemRight, 1, vDSP_Length(DemucsDSP.segmentLength))
            results.append((left: stemLeft, right: stemRight))
        }
        return results
    }

    // MARK: - MLMultiArray helpers

    /// Builds a Float32 multi-array from channel-major values
    /// ([channel][height][width] row-major).
    static func multiArray(shape: [Int], values: [Float]) throws -> MLMultiArray {
        let array = try MLMultiArray(
            shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
        guard array.count == values.count else {
            throw SourceSeparationError.invalidInput(
                "multi-array shape \(shape) needs \(array.count) values, got \(values.count)")
        }
        let strides = array.strides.map { $0.intValue }
        let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        if strides == defaultStrides(shape: shape) {
            values.withUnsafeBufferPointer { src in
                memcpy(ptr, src.baseAddress!, values.count * MemoryLayout<Float>.size)
            }
        } else {
            // Non-contiguous: write element-wise via strides.
            var index = [Int](repeating: 0, count: shape.count)
            for (flat, value) in values.enumerated() {
                var remainder = flat
                for d in (0..<shape.count).reversed() {
                    index[d] = remainder % shape[d]
                    remainder /= shape[d]
                }
                var offset = 0
                for d in 0..<shape.count { offset += index[d] * strides[d] }
                ptr[offset] = value
            }
        }
        return array
    }

    static func defaultStrides(shape: [Int]) -> [Int] {
        var strides = [Int](repeating: 0, count: shape.count)
        var stride = 1
        for d in (0..<shape.count).reversed() {
            strides[d] = stride
            stride *= shape[d]
        }
        return strides
    }

    /// Extracts one [height][width] channel from a 4-D multi-array,
    /// honouring strides and both Float32 and Float16 storage.
    static func channel(
        _ array: MLMultiArray, channel: Int, height: Int, width: Int
    ) throws -> [Float] {
        guard array.shape.count == 4 else {
            throw SourceSeparationError.predictionFailed("expected a 4-D model output")
        }
        let strides = array.strides.map { $0.intValue }
        let base = channel * strides[1]
        var result = [Float](repeating: 0, count: height * width)
        if array.dataType == .float32 {
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
            if strides[3] == 1 {
                result.withUnsafeMutableBufferPointer { dst in
                    for h in 0..<height {
                        memcpy(dst.baseAddress! + h * width, ptr + base + h * strides[2],
                               width * MemoryLayout<Float>.size)
                    }
                }
            } else {
                for h in 0..<height {
                    for w in 0..<width {
                        result[h * width + w] = ptr[base + h * strides[2] + w * strides[3]]
                    }
                }
            }
        } else if array.dataType == .float16 {
            let ptr = array.dataPointer.assumingMemoryBound(to: UInt16.self)
            for h in 0..<height {
                for w in 0..<width {
                    result[h * width + w] = float16ToFloat32(ptr[base + h * strides[2] + w * strides[3]])
                }
            }
        } else {
            throw SourceSeparationError.predictionFailed("unexpected model output data type")
        }
        return result
    }

    /// Extracts one [width] channel from a 3-D multi-array.
    static func channel1D(
        _ array: MLMultiArray, channel: Int, width: Int
    ) throws -> [Float] {
        guard array.shape.count == 3 else {
            throw SourceSeparationError.predictionFailed("expected a 3-D model output")
        }
        let strides = array.strides.map { $0.intValue }
        let base = channel * strides[1]
        var result = [Float](repeating: 0, count: width)
        if array.dataType == .float32 {
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
            if strides[2] == 1 {
                result.withUnsafeMutableBufferPointer { dst in
                    memcpy(dst.baseAddress!, ptr + base, width * MemoryLayout<Float>.size)
                }
            } else {
                for w in 0..<width { result[w] = ptr[base + w * strides[2]] }
            }
        } else if array.dataType == .float16 {
            let ptr = array.dataPointer.assumingMemoryBound(to: UInt16.self)
            for w in 0..<width {
                result[w] = float16ToFloat32(ptr[base + w * strides[2]])
            }
        } else {
            throw SourceSeparationError.predictionFailed("unexpected model output data type")
        }
        return result
    }

    /// IEEE 754 half-precision → Float32 (exact; no Accelerate
    /// dependency for a conversion Core ML already documents).
    static func float16ToFloat32(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        var exp = UInt32((bits >> 10) & 0x1F)
        var mantissa = UInt32(bits & 0x03FF)
        if exp == 0 {
            if mantissa == 0 { return Float(bitPattern: sign) }
            // Subnormal: normalise.
            exp = 1
            while mantissa & 0x0400 == 0 {
                mantissa <<= 1
                exp -= 1
            }
            mantissa &= 0x03FF
            exp += 127 - 15
            return Float(bitPattern: sign | (exp << 23) | (mantissa << 13))
        }
        if exp == 31 {
            return Float(bitPattern: sign | 0x7F800000 | (mantissa << 13))
        }
        exp += 127 - 15
        return Float(bitPattern: sign | (exp << 23) | (mantissa << 13))
    }

    // MARK: - Resampling (AVAudioConverter, quality path)

    /// Resamples a buffer to `targetRate` with AVAudioConverter
    /// (proper sample-rate conversion, not the linear-interpolation
    /// helper `PCMBuffer.resampled`).
    static func resample(_ buffer: PCMBuffer, to targetRate: Double) throws -> PCMBuffer {
        guard buffer.sampleRate != targetRate,
              buffer.sampleRate > 0, targetRate > 0, !buffer.isEmpty else { return buffer }
        guard let inFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: buffer.sampleRate,
            channels: AVAudioChannelCount(buffer.channelCount), interleaved: false),
              let outFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: targetRate,
                channels: AVAudioChannelCount(buffer.channelCount), interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw SourceSeparationError.resampleFailed("could not create a converter")
        }
        guard let inBuffer = audioBuffer(from: buffer, format: inFormat) else {
            throw SourceSeparationError.resampleFailed("could not build an input buffer")
        }
        let ratio = targetRate / buffer.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameCount) * ratio).rounded(.up)) + 2048
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else {
            throw SourceSeparationError.resampleFailed("could not build an output buffer")
        }
        var provided = false
        var convertError: NSError?
        let status = converter.convert(to: outBuffer, error: &convertError) { _, outStatus in
            if provided {
                outStatus.pointee = .endOfStream
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inBuffer
        }
        if status == .error {
            throw SourceSeparationError.resampleFailed(
                convertError?.localizedDescription ?? "converter reported an error")
        }
        return pcmBuffer(from: outBuffer)
    }

    static func audioBuffer(from buffer: PCMBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let audioBuffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(buffer.frameCount)) else {
            return nil
        }
        audioBuffer.frameLength = AVAudioFrameCount(buffer.frameCount)
        for ch in 0..<buffer.channelCount {
            let samples = buffer.channel(ch)
            samples.withUnsafeBufferPointer { src in
                audioBuffer.floatChannelData![ch].update(from: src.baseAddress!, count: samples.count)
            }
        }
        return audioBuffer
    }

    static func pcmBuffer(from audioBuffer: AVAudioPCMBuffer) -> PCMBuffer {
        let count = Int(audioBuffer.frameLength)
        var channels: [[Float]] = []
        for ch in 0..<Int(audioBuffer.format.channelCount) {
            let ptr = audioBuffer.floatChannelData![ch]
            channels.append(Array(UnsafeBufferPointer(start: ptr, count: count)))
        }
        return PCMBuffer(channels: channels, sampleRate: audioBuffer.format.sampleRate)
    }
}
