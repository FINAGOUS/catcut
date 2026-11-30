// MARK: - AI automation (S6)
//
// All local, no cloud service. Every function here is a pure-Swift model
// over pixels / samples / the timeline document, so XCTest can drive it
// without an encoder, a camera, or a network — the same evidence rule as
// S0–S5: quantitative assertions, no "did not throw" placeholders.
//
// Honesty labels (kept in the code, not just the panel):
// - Scene split: mean absolute RGB frame difference, threshold default 0.4
//   (same default as the M4 P3b FFmpeg `select='gt(scene,0.4)'` finding).
// - Classification: local heuristics (energy envelope + Goertzel spectral
//   features), NOT an AI model. Low confidence -> `.unknown`, never a
//   forced guess.
// - Subject tracking: centroid of the S3 Vision person-segmentation mask,
//   moving-average + speed-limit smoothing. Frames with no subject are
//   `.lost`, never invented. Single portrait subject only.
// - Frame interpolation: block-motion-compensated blend. It is NOT
//   optical flow and NOT Adobe quality; the panel says so.
// - Upscaling: high-quality Lanczos-3 resampling, plus real AI
//   super-resolution (Real-ESRGAN x4 Core ML, bundled in S10 — see
//   SuperResolution.swift). An AI request with no model bundled
//   throws `.upscaleModelNotAvailable` with an honest message instead
//   of faking it (M4 P3g rule). The quality metric is edge-transition
//   width, NOT PSNR (M4 P3g finding: PSNR penalises the hallucinated
//   detail that makes super-resolution look better).
// - Morph Cut: interpolated frames between the two sides of a jump cut.
//   Quality below Adobe; preview stays a hard cut, effect visible on
//   export only.
// - Silence removal: beat points are NOT shifted (they are derived from
//   the audio, not stored in the document); the result carries a warning
//   telling the user to re-detect beats afterwards.

import AVFoundation
import CoreGraphics
import Foundation

// MARK: - Errors

public enum AIAutomationError: Error, LocalizedError, Equatable {
    case invalidInput(String)
    case emptyScript
    case unknownImage(UUID)
    case upscaleModelNotAvailable
    case invalidCloneOffsets(String)
    case unsupportedClipSpeed
    case morphCutUnavailable(String)
    case objectTrackingUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let m): return "AI automation: invalid input — \(m)."
        case .emptyScript: return "Script-to-video: the script is empty."
        case .unknownImage(let id):
            return "Script-to-video: image \(id.uuidString) is not in the project media."
        case .upscaleModelNotAvailable:
            return "AI super-resolution model not available: no CoreML super-resolution model is bundled in this build. Lanczos upscale is available instead; it sharpens nothing beyond resampling."
        case .invalidCloneOffsets(let m): return "Clone effect: \(m)."
        case .unsupportedClipSpeed:
            return "Silence removal needs constant 1x clips (no speed curves, no reverse, no freeze frames) in the range being edited."
        case .morphCutUnavailable(let m): return "Morph Cut unavailable: \(m)."
        case .objectTrackingUnavailable(let m): return "Object tracking unavailable: \(m)."
        }
    }
}

// MARK: - Shared helpers

/// Mean absolute difference of two RGBA frames, 0...1. Used by the scene
/// splitter and the interpolation fallback test.
public func frameMeanAbsDiff(_ a: [UInt8], _ b: [UInt8]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var sum = 0.0
    var i = 0
    while i < a.count {
        sum += abs(Double(a[i]) - Double(b[i]))
        sum += abs(Double(a[i + 1]) - Double(b[i + 1]))
        sum += abs(Double(a[i + 2]) - Double(b[i + 2]))
        i += 4
    }
    return sum / (Double(a.count / 4) * 3.0 * 255.0)
}

public func solidRGBA(r: UInt8, g: UInt8, b: UInt8, width: Int, height: Int) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: width * height * 4)
    for i in 0..<(width * height) {
        out[i * 4] = r
        out[i * 4 + 1] = g
        out[i * 4 + 2] = b
        out[i * 4 + 3] = 255
    }
    return out
}

/// Luma (Rec.601) of an RGBA buffer, one Double per pixel.
public func lumaPlane(of rgba: [UInt8], width: Int, height: Int) -> [Double] {
    var out = [Double](repeating: 0, count: width * height)
    for i in 0..<(width * height) {
        out[i] = 0.299 * Double(rgba[i * 4]) + 0.587 * Double(rgba[i * 4 + 1]) + 0.114 * Double(rgba[i * 4 + 2])
    }
    return out
}

/// PSNR between two same-size RGBA buffers (dB). Identical buffers give 99.
public func framePSNR(_ a: [UInt8], _ b: [UInt8]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var se = 0.0
    for i in 0..<a.count {
        let d = Double(a[i]) - Double(b[i])
        se += d * d
    }
    let mse = se / Double(a.count)
    guard mse > 0 else { return 99 }
    return 10 * log10(255 * 255 / mse)
}

// MARK: - 1. Scene split

public struct SceneSegment: Equatable {
    public var startSeconds: Double
    public var endSeconds: Double

    public init(startSeconds: Double, endSeconds: Double) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }

    public var durationSeconds: Double { endSeconds - startSeconds }
}

public enum SceneSplitDetector {
    /// M4 P3b default, same as FFmpeg `select='gt(scene,0.4)'`.
    public static let defaultThreshold = 0.4

    public static func validateThreshold(_ threshold: Double) throws {
        guard threshold > 0, threshold <= 1 else {
            throw AIAutomationError.invalidInput("scene threshold must be in (0, 1], got \(threshold)")
        }
    }

    /// Frame-difference score between two consecutive frames (0...1).
    public static func score(between a: [UInt8], and b: [UInt8]) throws -> Double {
        guard a.count == b.count, !a.isEmpty, a.count % 4 == 0 else {
            throw AIAutomationError.invalidInput("scene score needs two equal-size RGBA frames")
        }
        return frameMeanAbsDiff(a, b)
    }

    /// `scores[i]` is the score between frame i and frame i+1. A cut is
    /// reported at the boundary time (i+1)/frameRate whenever the score
    /// exceeds the threshold.
    public static func cutPoints(scores: [Double], frameRate: Double, threshold: Double = defaultThreshold) throws -> [Double] {
        try validateThreshold(threshold)
        guard frameRate > 0 else {
            throw AIAutomationError.invalidInput("frameRate must be > 0")
        }
        var cuts: [Double] = []
        for (i, s) in scores.enumerated() where s > threshold {
            cuts.append(Double(i + 1) / frameRate)
        }
        return cuts
    }

    public static func segments(cutPoints: [Double], durationSeconds: Double) -> [SceneSegment] {
        var bounds = [0.0] + cutPoints.filter { $0 > 0 && $0 < durationSeconds } + [durationSeconds]
        bounds = bounds.sorted()
        var out: [SceneSegment] = []
        for i in 0..<(bounds.count - 1) where bounds[i + 1] > bounds[i] {
            out.append(SceneSegment(startSeconds: bounds[i], endSeconds: bounds[i + 1]))
        }
        return out
    }
}

// MARK: - Silence detection (shared by classification + silence removal)

public struct SilenceRange: Equatable {
    public var startSeconds: Double
    public var endSeconds: Double

    public init(startSeconds: Double, endSeconds: Double) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }

    public var durationSeconds: Double { endSeconds - startSeconds }
}

public enum SilenceDetector {
    /// RMS-window silence detection. Windows are `windowSeconds` long;
    /// a window counts as silent below `thresholdDb`. Silent windows
    /// separated by less than 0.1 s are merged; runs shorter than
    /// `minDurationSeconds` are dropped.
    public static func detect(
        samples: [Float],
        sampleRate: Double,
        thresholdDb: Double = -50,
        minDurationSeconds: Double = 0.3,
        windowSeconds: Double = 0.01
    ) -> [SilenceRange] {
        guard !samples.isEmpty, sampleRate > 0 else { return [] }
        let window = max(1, Int(windowSeconds * sampleRate))
        var silent: [Bool] = []
        var i = 0
        while i < samples.count {
            let end = min(samples.count, i + window)
            silent.append(rmsDb(Array(samples[i..<end])) < thresholdDb)
            i = end
        }
        var ranges: [SilenceRange] = []
        var start: Int? = nil
        for (w, isSilent) in silent.enumerated() {
            if isSilent, start == nil { start = w }
            if !isSilent, let s = start {
                ranges.append(SilenceRange(
                    startSeconds: Double(s * window) / sampleRate,
                    endSeconds: Double(w * window) / sampleRate))
                start = nil
            }
        }
        if let s = start {
            ranges.append(SilenceRange(
                startSeconds: Double(s * window) / sampleRate,
                endSeconds: Double(samples.count) / sampleRate))
        }
        // Merge runs separated by < 0.1 s of non-silence.
        var merged: [SilenceRange] = []
        for r in ranges {
            if let last = merged.last, r.startSeconds - last.endSeconds < 0.1 {
                merged[merged.count - 1].endSeconds = r.endSeconds
            } else {
                merged.append(r)
            }
        }
        return merged.filter { $0.durationSeconds >= minDurationSeconds }
    }
}

// MARK: - 2. Voice / music classification (local heuristics, not a model)

public enum AudioSegmentLabel: String, Codable, CaseIterable {
    case voice, music, silence, unknown
}

public struct AudioClassification: Equatable {
    public var label: AudioSegmentLabel
    /// 0...1. Below 0.55 the label is forced to `.unknown`.
    public var confidence: Double

    public init(label: AudioSegmentLabel, confidence: Double) {
        self.label = label
        self.confidence = min(1, max(0, confidence))
    }
}

public enum AudioClassifier {
    private static let probeFrequencies: [Double] = [100, 200, 300, 440, 600, 900, 1600, 3200]
    private static let f0Frequencies: [Double] = [100, 150, 200, 250, 300, 400, 500, 700, 1000]

    public static func classify(samples: [Float], sampleRate: Double) -> AudioClassification {
        guard !samples.isEmpty, sampleRate > 0 else {
            return AudioClassification(label: .unknown, confidence: 0.5)
        }
        let level = rmsDb(samples)
        if level < -50 {
            // Digital-silence floor is -120 dB; -50 dB is the quiet edge.
            let conf = min(0.95, max(0.55, (-50 - level) / 30.0))
            return AudioClassification(label: .silence, confidence: conf)
        }
        // Intermittency: RMS spread across 100 ms sub-windows.
        let sub = max(1, Int(0.1 * sampleRate))
        var subRMS: [Double] = []
        var i = 0
        while i < samples.count {
            let end = min(samples.count, i + sub)
            subRMS.append(rmsDb(Array(samples[i..<end])))
            i = end
        }
        // Work in linear energy for the spread (dB spread exaggerates).
        let energies = subRMS.map { pow(10, $0 / 10.0) }
        let meanEnergy = energies.reduce(0, +) / Double(max(1, energies.count))
        let energyStd: Double = {
            guard meanEnergy > 0 else { return 0 }
            let variance = energies.map { ($0 - meanEnergy) * ($0 - meanEnergy) }.reduce(0, +) / Double(energies.count)
            return sqrt(variance) / meanEnergy
        }()
        let intermittency = energyStd
        // Tonality: Goertzel peak / mean over probe frequencies.
        let mags = probeFrequencies.map { AudioSynthesis.goertzelMagnitude(samples: samples, frequency: $0, sampleRate: sampleRate) }
        let meanMag = mags.reduce(0, +) / Double(mags.count)
        let tonality = meanMag > 0 ? (mags.max() ?? 0) / meanMag : 0
        // Zero-crossing rate as a frequency estimate.
        let zcr = AudioSynthesis.zeroCrossingFrequency(samples: samples, sampleRate: sampleRate)
        // F0 movement: per-sub-window Goertzel peak frequency, std/mean
        // over sub-windows that actually contain energy.
        var peakFreqs: [Double] = []
        i = 0
        while i < samples.count {
            let end = min(samples.count, i + sub)
            let window = Array(samples[i..<end])
            if rmsDb(window) > -50 {
                var bestFreq = f0Frequencies[0]
                var bestMag = -1.0
                for f in f0Frequencies {
                    let m = AudioSynthesis.goertzelMagnitude(samples: window, frequency: f, sampleRate: sampleRate)
                    if m > bestMag { bestMag = m; bestFreq = f }
                }
                peakFreqs.append(bestFreq)
            }
            i = end
        }
        let f0Movement: Double = {
            guard peakFreqs.count > 1 else { return 0 }
            let mean = peakFreqs.reduce(0, +) / Double(peakFreqs.count)
            guard mean > 0 else { return 0 }
            let variance = peakFreqs.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(peakFreqs.count)
            return sqrt(variance) / mean
        }()
        // Voice: intermittent + speech-range zero crossings + moving F0.
        if intermittency > 0.35, zcr >= 80, zcr <= 1200, f0Movement > 0.04 {
            let conf = 0.55
                + 0.15 * min(1, (intermittency - 0.35) / 0.65)
                + 0.15 * min(1, f0Movement / 0.3)
            return AudioClassification(label: .voice, confidence: conf)
        }
        // Music: sustained + tonal (tonality 3.0 keeps white noise, whose
        // Goertzel max/mean sits near ~1.5-2, safely out).
        if tonality > 3.0, intermittency < 0.35 {
            let conf = 0.55
                + 0.15 * min(1, (tonality - 3.0) / 3.0)
                + 0.15 * (0.35 - intermittency) / 0.35
            return AudioClassification(label: .music, confidence: conf)
        }
        return AudioClassification(label: .unknown, confidence: 0.5)
    }

    public static func classifySegments(
        samples: [Float],
        sampleRate: Double,
        segmentSeconds: Double = 2.0
    ) -> [(startSeconds: Double, classification: AudioClassification)] {
        guard !samples.isEmpty, sampleRate > 0, segmentSeconds > 0 else { return [] }
        let perSegment = Int(segmentSeconds * sampleRate)
        var out: [(Double, AudioClassification)] = []
        var i = 0
        while i < samples.count {
            let end = min(samples.count, i + perSegment)
            out.append((Double(i) / sampleRate, classify(samples: Array(samples[i..<end]), sampleRate: sampleRate)))
            i = end
        }
        return out
    }
}

// MARK: - Audio sample reader (AVAssetReader; nil when no audio track)

public enum AudioSampleReader {
    public static let sampleRate = 44100.0

    /// Mono Float samples at 44.1 kHz, up to `maxSeconds`. Returns nil
    /// when the file has no readable audio track (a note, not an error —
    /// callers fall back to "no audio").
    public static func readMono(url: URL, maxSeconds: Double = 120) async -> [Float]? {
        let asset = AVAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else { return nil }
        let maxSamples = Int(maxSeconds * sampleRate)
        var out: [Float] = []
        while let buffer = output.copyNextSampleBuffer(),
              let block = CMSampleBufferGetDataBuffer(buffer) {
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCVReturnSuccess,
                  let ptr else { continue }
            let count = length / MemoryLayout<Int16>.size
            ptr.withMemoryRebound(to: Int16.self, capacity: count) { rebound in
                for k in 0..<count {
                    if out.count >= maxSamples { break }
                    out.append(Float(rebound[k]) / Float(Int16.max))
                }
            }
            if out.count >= maxSamples { break }
        }
        return out.isEmpty ? nil : out
    }
}

// MARK: - 3. Subject tracking (S3 Vision person mask centroid)

public enum TrackedPoint: Equatable {
    case found(x: Double, y: Double)
    case lost
}

/// Alpha-weighted centroid of a person mask in normalized 0...1 coords.
/// Nil when the mask has no foreground (or `foundPerson` is false).
public func maskCentroid(_ mask: PortraitMask) -> (x: Double, y: Double)? {
    guard mask.foundPerson, mask.width > 0, mask.height > 0,
          mask.alpha.count == mask.width * mask.height else { return nil }
    var sum = 0.0, sx = 0.0, sy = 0.0
    for y in 0..<mask.height {
        for x in 0..<mask.width {
            let a = Double(mask.alpha[y * mask.width + x])
            sum += a
            sx += a * (Double(x) + 0.5) / Double(mask.width)
            sy += a * (Double(y) + 0.5) / Double(mask.height)
        }
    }
    guard sum > 0.001 * Double(mask.width * mask.height) else { return nil }
    return (x: sx / sum, y: sy / sum)
}

public enum SubjectTracker {
    /// Fastest a tracked subject is allowed to move, normalized units/s.
    public static let maxSpeedPerSecond = 0.6
    public static let smoothingWindow = 5

    /// One point per input mask. `nil` masks (or masks with no person)
    /// become `.lost` and never invent a position; the smoother holds its
    /// state across lost frames.
    public static func track(masks: [PortraitMask?], frameRate: Double) -> [TrackedPoint] {
        guard frameRate > 0 else { return masks.map { _ in .lost } }
        let maxStep = maxSpeedPerSecond / frameRate
        var history: [(x: Double, y: Double)] = []
        var previous: (x: Double, y: Double)? = nil
        var out: [TrackedPoint] = []
        for mask in masks {
            guard let mask, let raw = maskCentroid(mask) else {
                out.append(.lost)
                continue
            }
            history.append(raw)
            if history.count > smoothingWindow { history.removeFirst() }
            var avg = (
                x: history.map { $0.x }.reduce(0, +) / Double(history.count),
                y: history.map { $0.y }.reduce(0, +) / Double(history.count))
            if let prev = previous {
                let dx = avg.x - prev.x, dy = avg.y - prev.y
                let step = sqrt(dx * dx + dy * dy)
                if step > maxStep, step > 0 {
                    avg.x = prev.x + dx * maxStep / step
                    avg.y = prev.y + dy * maxStep / step
                }
            }
            previous = avg
            out.append(.found(x: avg.x, y: avg.y))
        }
        return out
    }

    public static func lastKnownPosition(in trajectory: [TrackedPoint]) -> (x: Double, y: Double)? {
        for point in trajectory.reversed() {
            if case .found(let x, let y) = point { return (x, y) }
        }
        return nil
    }
}

// MARK: - 4. Vertical reframe + follow camera

public struct ReframeWindow: Equatable, Codable {
    /// Normalized 0...1 crop rect in the source frame.
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var zoom: Double

    public init(x: Double, y: Double, width: Double, height: Double, zoom: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.zoom = zoom
    }
}

public enum ReframePlanner {
    public static let minZoom = 1.0
    public static let maxZoom = 1.35
    /// Fastest the follow zoom may change, per second.
    public static let maxZoomRatePerSecond = 0.1

    /// One 9:16 window per trajectory frame. The window's x follows the
    /// subject centre; when the subject is lost the window stops at the
    /// last known position. Zoom eases toward 1.0 during silence — never
    /// a push-in while nobody is speaking.
    public static func plan(
        trajectory: [TrackedPoint],
        frameRate: Double,
        silenceRanges: [SilenceRange] = [],
        sourceWidth: Double = 1920,
        sourceHeight: Double = 1080
    ) -> [ReframeWindow] {
        guard frameRate > 0, sourceWidth > 0, sourceHeight > 0 else { return [] }
        let aspect = sourceHeight / sourceWidth // normalized w per unit h
        var windows: [ReframeWindow] = []
        var lastKnown: (x: Double, y: Double)? = nil
        var previousCenter: (x: Double, y: Double)? = nil
        var zoom = 1.0
        for (i, point) in trajectory.enumerated() {
            let t = Double(i) / frameRate
            let center: (x: Double, y: Double)
            switch point {
            case .found(let x, let y):
                center = (x, y)
                lastKnown = center
            case .lost:
                center = lastKnown ?? (0.5, 0.5)
            }
            let inSilence = silenceRanges.contains { t >= $0.startSeconds && t < $0.endSeconds }
            // Zoom target: 1.2 while the subject is moving, 1.0 when
            // still, and always 1.0 in silence.
            var target = 1.0
            if !inSilence, let prev = previousCenter {
                let dx = center.x - prev.x, dy = center.y - prev.y
                let speed = sqrt(dx * dx + dy * dy) * frameRate
                if speed > 0.05 { target = 1.2 }
            }
            let maxStep = maxZoomRatePerSecond / frameRate
            zoom = min(maxZoom, max(minZoom, zoom + min(maxStep, max(-maxStep, target - zoom))))
            let h = 1.0 / zoom
            let w = h * (9.0 / 16.0) * aspect
            let x = min(max(0, center.x - w / 2), max(0, 1 - w))
            let y = (1 - h) / 2
            windows.append(ReframeWindow(x: x, y: y, width: w, height: h, zoom: zoom))
            previousCenter = center
        }
        return windows
    }
}

// MARK: - 5. Frame interpolation (block-motion-compensated blend)

public enum FrameInterpolator {
    public static func blend(_ a: [UInt8], _ b: [UInt8], alpha: Double) -> [UInt8] {
        guard a.count == b.count else { return a }
        let a0 = min(1, max(0, alpha))
        var out = [UInt8](repeating: 0, count: a.count)
        for i in 0..<a.count {
            out[i] = UInt8(min(255, max(0, Int((1 - a0) * Double(a[i]) + a0 * Double(b[i])))))
        }
        return out
    }

    /// Interpolated frame at time `alpha` between `a` (t=0) and `b`
    /// (t=1). Per 8x8 block, the A->B motion vector is found by luma SAD
    /// search; the output samples A at p - alpha*v and B at
    /// p + (1-alpha)*v. Blocks with no reliable match fall back to a
    /// plain blend. This is motion-compensated blending, not optical
    /// flow — quality is honestly below Adobe's.
    public static func interpolate(
        a: [UInt8], b: [UInt8],
        width: Int, height: Int,
        alpha: Double,
        blockSize: Int = 8,
        searchRadius: Int = 16
    ) -> [UInt8] {
        guard a.count == b.count, a.count == width * height * 4, width > 0, height > 0 else { return a }
        let a0 = min(1, max(0, alpha))
        let lumaA = lumaPlane(of: a, width: width, height: height)
        let lumaB = lumaPlane(of: b, width: width, height: height)
        var out = [UInt8](repeating: 0, count: a.count)
        // Per-block motion vectors (nil = unreliable, blend instead).
        let blocksX = (width + blockSize - 1) / blockSize
        let blocksY = (height + blockSize - 1) / blockSize
        var vectors = [[(dx: Int, dy: Int)?]](repeating: [(dx: Int, dy: Int)?](repeating: nil, count: blocksX), count: blocksY)
        for by in 0..<blocksY {
            for bx in 0..<blocksX {
                let x0 = bx * blockSize, y0 = by * blockSize
                let bw = min(blockSize, width - x0), bh = min(blockSize, height - y0)
                var bestSad = Double.greatestFiniteMagnitude
                var best: (dx: Int, dy: Int)? = nil
                for dy in -searchRadius...searchRadius {
                    for dx in -searchRadius...searchRadius {
                        let tx = x0 + dx, ty = y0 + dy
                        guard tx >= 0, ty >= 0, tx + bw <= width, ty + bh <= height else { continue }
                        var sad = 0.0
                        for yy in 0..<bh {
                            for xx in 0..<bw {
                                sad += abs(lumaA[(y0 + yy) * width + x0 + xx] - lumaB[(ty + yy) * width + tx + xx])
                            }
                        }
                        if sad < bestSad { bestSad = sad; best = (dx, dy) }
                    }
                }
                // Reliable only if the best match is actually close: mean
                // abs luma error under 40 per pixel.
                if let best, bestSad / Double(bw * bh) < 40 {
                    vectors[by][bx] = best
                }
            }
        }
        func sample(_ rgba: [UInt8], x: Int, y: Int, channel: Int) -> Double {
            let cx = min(width - 1, max(0, x))
            let cy = min(height - 1, max(0, y))
            return Double(rgba[(cy * width + cx) * 4 + channel])
        }
        for y in 0..<height {
            for x in 0..<width {
                let v = vectors[y / blockSize][x / blockSize]
                for c in 0..<4 {
                    let value: Double
                    if let v {
                        let ax = Int((Double(x) - a0 * Double(v.dx)).rounded())
                        let ay = Int((Double(y) - a0 * Double(v.dy)).rounded())
                        let bx = Int((Double(x) + (1 - a0) * Double(v.dx)).rounded())
                        let by = Int((Double(y) + (1 - a0) * Double(v.dy)).rounded())
                        value = (1 - a0) * sample(a, x: ax, y: ay, channel: c)
                            + a0 * sample(b, x: bx, y: by, channel: c)
                    } else {
                        value = (1 - a0) * Double(a[(y * width + x) * 4 + c])
                            + a0 * Double(b[(y * width + x) * 4 + c])
                    }
                    out[(y * width + x) * 4 + c] = UInt8(min(255, max(0, Int(value.rounded()))))
                }
            }
        }
        return out
    }

    /// Output frame count for retiming `sourceFrames` at `sourceFps` to
    /// `targetFps` (same duration).
    public static func frameCount(sourceFrames: Int, sourceFps: Double, targetFps: Double) -> Int {
        guard sourceFrames > 0, sourceFps > 0, targetFps > 0 else { return 0 }
        return Int((Double(sourceFrames) / sourceFps * targetFps).rounded())
    }
}

// MARK: - 6. Video upscaling (Lanczos + real AI model, S10)

public enum SuperResolution {
    /// True when the Real-ESRGAN Core ML model is bundled in this
    /// build (`CoreMLSuperResolution.isModelBundled`). S6–S9 this was
    /// always false; S10 bundles the model (see SuperResolution.swift).
    public static var bundledModelAvailable: Bool { CoreMLSuperResolution.isModelBundled }
    public static let target1080p = (width: 1920, height: 1080)
    public static let target4K = (width: 3840, height: 2160)

    /// AI upscaling with the bundled Real-ESRGAN x4 Core ML model
    /// (tiled 4×, then resampled to the target when the target is
    /// not 4×). Throws `.upscaleModelNotAvailable` only when no model
    /// is bundled — never fakes an upscale.
    public static func upscaleWithModel(
        rgba: [UInt8], width: Int, height: Int, targetWidth: Int, targetHeight: Int
    ) throws -> [UInt8] {
        try CoreMLSuperResolution.upscale(
            rgba: rgba, width: width, height: height,
            targetWidth: targetWidth, targetHeight: targetHeight)
    }

    /// Lanczos-3 separable resample (upscale only). Honest label: this
    /// is high-quality resampling, not AI super-resolution.
    public static func lanczosUpscale(
        rgba: [UInt8], width: Int, height: Int, targetWidth: Int, targetHeight: Int
    ) throws -> [UInt8] {
        guard width > 0, height > 0, targetWidth >= width, targetHeight >= height,
              rgba.count == width * height * 4 else {
            throw AIAutomationError.invalidInput("lanczos upscale needs an RGBA frame and a target at least as large as the source")
        }
        func lanczos(_ x: Double) -> Double {
            guard abs(x) < 3 else { return 0 }
            guard abs(x) > 1e-9 else { return 1 }
            let pix = Double.pi * x
            return (sin(pix) / pix) * (sin(pix / 3) / (pix / 3))
        }
        // Horizontal pass weights per output column.
        struct Tap { let index: Int; let weight: Double }
        func weights(outCount: Int, inCount: Int) -> [[Tap]] {
            let scale = Double(inCount) / Double(outCount)
            // Anti-aliasing widening: for downscale the kernel widens
            // by the scale factor; for upscale it stays at the native
            // Lanczos-3 width (3 input px). Dividing by `scale`
            // unconditionally (the old bug) narrowed the kernel to
            // ~nearest-neighbour on upscale, so a step edge stayed a
            // 0 px step.
            let filterScale = max(1.0, scale)
            return (0..<outCount).map { o in
                let center = (Double(o) + 0.5) * scale - 0.5
                let lo = max(0, Int(floor(center - 3 * filterScale)))
                let hi = min(inCount - 1, Int(ceil(center + 3 * filterScale)))
                var taps: [Tap] = []
                var sum = 0.0
                for i in lo...hi {
                    let w = lanczos((Double(i) - center) / filterScale)
                    taps.append(Tap(index: i, weight: w))
                    sum += w
                }
                guard sum != 0 else { return taps }
                return taps.map { Tap(index: $0.index, weight: $0.weight / sum) }
            }
        }
        let xWeights = weights(outCount: targetWidth, inCount: width)
        let yWeights = weights(outCount: targetHeight, inCount: height)
        // Horizontal pass into a Double buffer.
        var tmp = [Double](repeating: 0, count: targetWidth * height * 4)
        for y in 0..<height {
            for x in 0..<targetWidth {
                for tap in xWeights[x] {
                    for c in 0..<4 {
                        tmp[(y * targetWidth + x) * 4 + c] += tap.weight * Double(rgba[(y * width + tap.index) * 4 + c])
                    }
                }
            }
        }
        var out = [UInt8](repeating: 0, count: targetWidth * targetHeight * 4)
        // Vertical pass with a proper Double accumulator.
        var acc = [Double](repeating: 0, count: targetWidth * targetHeight * 4)
        for y in 0..<targetHeight {
            for tap in yWeights[y] {
                for x in 0..<targetWidth {
                    for c in 0..<4 {
                        acc[(y * targetWidth + x) * 4 + c] += tap.weight * tmp[(tap.index * targetWidth + x) * 4 + c]
                    }
                }
            }
        }
        for i in 0..<acc.count {
            out[i] = UInt8(min(255, max(0, Int(acc[i].rounded()))))
        }
        return out
    }

    /// Edge-transition width (px) of the middle row's luma: distance
    /// between the 10% and 90% crossings of the row's min->max range.
    /// 0 when there is no edge. Per the M4 P3g finding this — not PSNR —
    /// is the upscale quality metric.
    public static func edgeWidth(rgba: [UInt8], width: Int, height: Int) -> Double {
        guard width >= 2, height > 0, rgba.count == width * height * 4 else { return 0 }
        let row = height / 2
        var profile: [Double] = []
        for x in 0..<width {
            let i = (row * width + x) * 4
            profile.append(0.299 * Double(rgba[i]) + 0.587 * Double(rgba[i + 1]) + 0.114 * Double(rgba[i + 2]))
        }
        guard let lo = profile.min(), let hi = profile.max(), hi - lo >= 10 else { return 0 }
        let t10 = lo + 0.1 * (hi - lo)
        let t90 = lo + 0.9 * (hi - lo)
        var x10: Int? = nil
        var x90: Int? = nil
        for (x, v) in profile.enumerated() {
            if x10 == nil, v >= t10 { x10 = x }
            if v >= t90 { x90 = x; break }
        }
        guard let a = x10, let b = x90 else { return 0 }
        return Double(b - a)
    }
}

// MARK: - 7. Script-to-video

public struct ScriptLine: Equatable {
    public var text: String
    public var imageMediaId: UUID?
    /// Narration length in seconds, when already known (e.g. from TTS).
    /// Nil means "estimate from the character count".
    public var narrationSeconds: Double?

    public init(text: String, imageMediaId: UUID? = nil, narrationSeconds: Double? = nil) {
        self.text = text
        self.imageMediaId = imageMediaId
        self.narrationSeconds = narrationSeconds
    }
}

public struct ScriptSegment: Equatable {
    public var startSeconds: Double
    public var durationSeconds: Double
    public var text: String
    public var imageMediaId: UUID?

    public init(startSeconds: Double, durationSeconds: Double, text: String, imageMediaId: UUID? = nil) {
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
        self.text = text
        self.imageMediaId = imageMediaId
    }
}

public struct ScriptAssembly: Equatable {
    public var segments: [ScriptSegment]

    public init(segments: [ScriptSegment]) {
        self.segments = segments
    }

    public var totalDurationSeconds: Double {
        segments.reduce(0) { $0 + $1.durationSeconds }
    }
}

public enum ScriptToVideo {
    /// ~4.5 Chinese characters per second of narration.
    public static let defaultSecondsPerCharacter = 0.22
    /// A segment may stretch to the next beat by at most this much.
    public static let maxSnapToBeatSeconds = 0.35

    public static func assemble(lines: [ScriptLine], beatGrid: BeatGrid? = nil) throws -> ScriptAssembly {
        guard !lines.isEmpty else { throw AIAutomationError.emptyScript }
        for line in lines where line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AIAutomationError.invalidInput("script line with empty text")
        }
        var segments: [ScriptSegment] = []
        var cursor = 0.0
        for line in lines {
            var duration = line.narrationSeconds ?? max(0.5, Double(line.text.count) * defaultSecondsPerCharacter)
            if let grid = beatGrid {
                let end = cursor + duration
                if let nextBeat = grid.beatTimes.first(where: { $0 > end }),
                   nextBeat - end <= maxSnapToBeatSeconds {
                    duration = nextBeat - cursor
                }
            }
            segments.append(ScriptSegment(startSeconds: cursor, durationSeconds: duration, text: line.text, imageMediaId: line.imageMediaId))
            cursor += duration
        }
        return ScriptAssembly(segments: segments)
    }

    /// Builds a timeline document: one clip per segment (image when the
    /// line has one, otherwise a gap the editor fills), plus a marker per
    /// segment carrying the line's text. `knownMediaIds == nil` skips the
    /// image check; otherwise an unknown image id throws.
    public static func buildDocument(
        assembly: ScriptAssembly,
        canvasWidth: Int = 1920,
        canvasHeight: Int = 1080,
        frameRate: Double = 30,
        knownMediaIds: Set<UUID>? = nil
    ) throws -> TimelineDocument {
        guard !assembly.segments.isEmpty else { throw AIAutomationError.emptyScript }
        var document = TimelineDocument()
        document.canvasWidth = canvasWidth
        document.canvasHeight = canvasHeight
        document.frameRate = frameRate
        for segment in assembly.segments {
            if let imageId = segment.imageMediaId, let known = knownMediaIds, !known.contains(imageId) {
                throw AIAutomationError.unknownImage(imageId)
            }
            var clip = S2Clip()
            clip.mediaId = segment.imageMediaId
            clip.name = String(segment.text.prefix(24))
            clip.startSeconds = segment.startSeconds
            clip.durationSeconds = segment.durationSeconds
            clip.inSeconds = 0
            clip.outSeconds = segment.durationSeconds
            clip.role = "dialogue"
            try document.appendMain(clip)
            document.markers.append(TimelineMarker(timeSeconds: segment.startSeconds, text: segment.text))
        }
        return document
    }
}

// MARK: - 8. Object tracking (user-drawn box; colour centroid + NCC template)

public struct TrackedBox: Equatable {
    /// Centre in pixels.
    public var centerX: Double
    public var centerY: Double
    public var width: Double
    public var height: Double

    public init(centerX: Double, centerY: Double, width: Double, height: Double) {
        self.centerX = centerX
        self.centerY = centerY
        self.width = width
        self.height = height
    }

    public var x0: Double { centerX - width / 2 }
    public var y0: Double { centerY - height / 2 }
    public var x1: Double { centerX + width / 2 }
    public var y1: Double { centerY + height / 2 }
}

public enum ObjectTrackPoint: Equatable {
    case tracked(box: TrackedBox, score: Double)
    case lost
}

public enum ObjectTracker {
    /// Colour-centroid tracking: the target colour is the mean RGB of the
    /// initial box in frame 0. Each frame, pixels within `colorTolerance`
    /// (Euclidean RGB distance) of the target inside a search window
    /// around the last box vote for the new centroid. Too few votes ->
    /// `.lost`, never a faked position. Speed 1 only (frames are
    /// consecutive).
    public static func trackColor(
        frames: [[UInt8]], width: Int, height: Int,
        initialBox: TrackedBox, colorTolerance: Double = 60
    ) throws -> [ObjectTrackPoint] {
        let box = try validatedBox(initialBox, width: width, height: height, frames: frames)
        guard let first = frames.first else { return [] }
        // Target colour: mean RGB of the INNER HALF of the initial box.
        // (The full-box mean would mix in background pixels and push the
        // target colour away from the object itself.)
        let inner = TrackedBox(
            centerX: box.centerX, centerY: box.centerY,
            width: max(4, box.width / 2), height: max(4, box.height / 2))
        var tr = 0.0, tg = 0.0, tb = 0.0, tn = 0.0
        for y in Int(inner.y0)..<Int(inner.y1) {
            for x in Int(inner.x0)..<Int(inner.x1) {
                let i = (y * width + x) * 4
                tr += Double(first[i]); tg += Double(first[i + 1]); tb += Double(first[i + 2])
                tn += 1
            }
        }
        guard tn > 0 else { throw AIAutomationError.objectTrackingUnavailable("initial box is empty") }
        let target = (r: tr / tn, g: tg / tn, b: tb / tn)
        let minVotes = max(4.0, 0.05 * box.width * box.height)
        var current = box
        var out: [ObjectTrackPoint] = []
        for frame in frames {
            // Search window: last box expanded by 50% on each side.
            let sx0 = max(0, Int(current.x0 - current.width / 2))
            let sy0 = max(0, Int(current.y0 - current.height / 2))
            let sx1 = min(width, Int(current.x1 + current.width / 2))
            let sy1 = min(height, Int(current.y1 + current.height / 2))
            var sx = 0.0, sy = 0.0, votes = 0.0
            for y in sy0..<sy1 {
                for x in sx0..<sx1 {
                    let i = (y * width + x) * 4
                    let dr = Double(frame[i]) - target.r
                    let dg = Double(frame[i + 1]) - target.g
                    let db = Double(frame[i + 2]) - target.b
                    if sqrt(dr * dr + dg * dg + db * db) < colorTolerance {
                        sx += Double(x) + 0.5
                        sy += Double(y) + 0.5
                        votes += 1
                    }
                }
            }
            if votes < minVotes {
                out.append(.lost)
                continue
            }
            let next = TrackedBox(centerX: sx / votes, centerY: sy / votes, width: box.width, height: box.height)
            current = next
            out.append(.tracked(box: next, score: min(1, votes / (box.width * box.height))))
        }
        return out
    }

    /// NCC template tracking on luma: the template is the initial box in
    /// frame 0. Best match below `minNCC` -> `.lost`. A near-uniform
    /// template (std < 1) has no texture to match and is `.lost` on every
    /// later frame — reported honestly, not force-tracked.
    public static func trackTemplate(
        frames: [[UInt8]], width: Int, height: Int,
        initialBox: TrackedBox, minNCC: Double = 0.7, searchRadius: Int = 8
    ) throws -> [ObjectTrackPoint] {
        let box = try validatedBox(initialBox, width: width, height: height, frames: frames)
        guard let first = frames.first else { return [] }
        let template = lumaPlane(of: first, width: width, height: height)
        let bw = Int(box.width), bh = Int(box.height)
        let tx0 = Int(box.x0), ty0 = Int(box.y0)
        // Template mean/std.
        var tSum = 0.0
        for y in 0..<bh {
            for x in 0..<bw { tSum += template[(ty0 + y) * width + tx0 + x] }
        }
        let tMean = tSum / Double(bw * bh)
        var tVar = 0.0
        for y in 0..<bh {
            for x in 0..<bw {
                let d = template[(ty0 + y) * width + tx0 + x] - tMean
                tVar += d * d
            }
        }
        let tStd = sqrt(tVar / Double(bw * bh))
        guard tStd >= 1.0 else {
            // Uniform target: no texture to match.
            return frames.map { _ in .lost }
        }
        var current = box
        var out: [ObjectTrackPoint] = []
        for frame in frames {
            let luma = lumaPlane(of: frame, width: width, height: height)
            var bestNCC = -2.0
            var best: (x: Int, y: Int)? = nil
            let cx = Int(current.centerX.rounded()), cy = Int(current.centerY.rounded())
            for dy in -searchRadius...searchRadius {
                for dx in -searchRadius...searchRadius {
                    let ox = cx + dx - bw / 2, oy = cy + dy - bh / 2
                    guard ox >= 0, oy >= 0, ox + bw <= width, oy + bh <= height else { continue }
                    var cSum = 0.0
                    for y in 0..<bh {
                        for x in 0..<bw { cSum += luma[(oy + y) * width + ox + x] }
                    }
                    let cMean = cSum / Double(bw * bh)
                    var num = 0.0, cVar = 0.0
                    for y in 0..<bh {
                        for x in 0..<bw {
                            let td = template[(ty0 + y) * width + tx0 + x] - tMean
                            let cd = luma[(oy + y) * width + ox + x] - cMean
                            num += td * cd
                            cVar += cd * cd
                        }
                    }
                    let denom = sqrt(tVar * cVar)
                    guard denom > 0 else { continue }
                    let ncc = num / denom
                    if ncc > bestNCC { bestNCC = ncc; best = (ox, oy) }
                }
            }
            guard let best, bestNCC >= minNCC else {
                out.append(.lost)
                continue
            }
            let next = TrackedBox(centerX: Double(best.x) + Double(bw) / 2, centerY: Double(best.y) + Double(bh) / 2, width: box.width, height: box.height)
            current = next
            out.append(.tracked(box: next, score: bestNCC))
        }
        return out
    }

    private static func validatedBox(_ box: TrackedBox, width: Int, height: Int, frames: [[UInt8]]) throws -> TrackedBox {
        guard !frames.isEmpty else {
            throw AIAutomationError.objectTrackingUnavailable("no frames to track across")
        }
        for frame in frames where frame.count != width * height * 4 {
            throw AIAutomationError.invalidInput("object tracking frames must all be \(width)x\(height) RGBA")
        }
        guard box.width >= 4, box.height >= 4,
              box.x0 >= 0, box.y0 >= 0, box.x1 <= Double(width), box.y1 <= Double(height) else {
            throw AIAutomationError.objectTrackingUnavailable("initial box must be at least 4x4 px and fully inside the frame")
        }
        return box
    }
}

// MARK: - 9. Clone effect (fixed-mask split-screen composite)

public enum CloneEffect {
    public static func validate(laneCount: Int, offsets: [Double], sourceDurationSeconds: Double) throws {
        guard laneCount >= 2 else {
            throw AIAutomationError.invalidCloneOffsets("need at least 2 lanes, got \(laneCount)")
        }
        guard offsets.count == laneCount else {
            throw AIAutomationError.invalidCloneOffsets("need one offset per lane (\(laneCount)), got \(offsets.count)")
        }
        guard offsets[0] == 0 else {
            throw AIAutomationError.invalidCloneOffsets("offsets[0] must be 0, got \(offsets[0])")
        }
        for i in 1..<offsets.count {
            guard offsets[i] > offsets[i - 1] else {
                throw AIAutomationError.invalidCloneOffsets("offsets must be strictly increasing, got \(offsets)")
            }
        }
        for offset in offsets {
            guard offset >= 0, offset < sourceDurationSeconds else {
                throw AIAutomationError.invalidCloneOffsets("offset \(offset) is outside the source (0...\(sourceDurationSeconds))")
            }
        }
    }

    /// Fixed vertical split: lane i fills x in [i*W/n, (i+1)*W/n).
    /// `lanes[i]` is the full source frame at that lane's offset time.
    public static func compose(lanes: [[UInt8]], width: Int, height: Int) throws -> [UInt8] {
        guard lanes.count >= 2 else {
            throw AIAutomationError.invalidCloneOffsets("need at least 2 lanes to compose")
        }
        for lane in lanes where lane.count != width * height * 4 {
            throw AIAutomationError.invalidInput("clone lanes must all be \(width)x\(height) RGBA")
        }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let lane = min(lanes.count - 1, x * lanes.count / width)
                let i = (y * width + x) * 4
                out[i] = lanes[lane][i]
                out[i + 1] = lanes[lane][i + 1]
                out[i + 2] = lanes[lane][i + 2]
                out[i + 3] = lanes[lane][i + 3]
            }
        }
        return out
    }
}

// MARK: - 10. Silence removal / cut talking-head

public enum SilenceEditMode: Equatable {
    /// Delete the silence outright.
    case delete
    /// Shrink each silence span to `factor` of its length (0.3 = the
    /// M4/W9 0.3x compress; the kept span plays at 1/factor speed).
    case compress(factor: Double)
}

public struct SilenceEditResult {
    public var document: TimelineDocument
    public var removedSeconds: Double
    public var newDurationSeconds: Double
    /// Beat points are NOT shifted — the user must re-detect beats.
    public var beatWarning: String
    public var shiftedSubtitleCount: Int
    public var shiftedMarkerCount: Int
    public var droppedCueCount: Int
}

public enum SilenceEdit {
    public static let beatWarning =
        "Beat points were NOT shifted by silence removal. Re-detect beats after applying this edit."

    public static func apply(
        to document: TimelineDocument,
        silences: [SilenceRange],
        mode: SilenceEditMode,
        preserveTrailingSilence: Bool = true
    ) throws -> SilenceEditResult {
        let duration = document.durationSeconds
        guard duration > 0 else {
            throw AIAutomationError.invalidInput("silence removal needs a non-empty timeline")
        }
        if case .compress(let factor) = mode {
            guard factor > 0.05, factor <= 1 else {
                throw AIAutomationError.invalidInput("compress factor must be in the range (0.05, 1.0], got \(factor)")
            }
        }
        // Clips being edited must be constant 1x (source-window mapping
        // is only exact then).
        for clip in document.mainStoryline {
            guard clip.speed.rate == 1, clip.speed.curve == nil,
                  !clip.speed.reversed, clip.speed.freezeAtSourceSeconds == nil else {
                throw AIAutomationError.unsupportedClipSpeed
            }
        }
        // Normalise spans: clip to the timeline, sort, drop overlaps and
        // (by default) trailing silence.
        var spans: [(start: Double, end: Double, newDuration: Double)] = []
        for s in silences.sorted(by: { $0.startSeconds < $1.startSeconds }) {
            let start = max(0, s.startSeconds)
            let end = min(duration, s.endSeconds)
            guard end > start else { continue }
            if preserveTrailingSilence, end >= duration - 1e-9 { continue }
            if let last = spans.last, start < last.end { continue } // overlapping: keep the first
            let length = end - start
            let newDuration: Double
            switch mode {
            case .delete: newDuration = 0
            case .compress(let factor): newDuration = length * factor
            }
            spans.append((start, end, newDuration))
        }
        func mapTime(_ t: Double) -> Double {
            var removed = 0.0
            for span in spans {
                if t >= span.end {
                    removed += (span.end - span.start) - span.newDuration
                } else if t > span.start {
                    // Inside a span: scale into its kept remainder.
                    let kept = span.newDuration
                    let length = span.end - span.start
                    return span.start - removed + (t - span.start) * (length > 0 ? kept / length : 0)
                } else {
                    break
                }
            }
            return t - removed
        }
        var newDoc = document
        // Split each main clip at every span boundary, then drop / shrink
        // the pieces that fall inside a span.
        var rebuilt: [S2Clip] = []
        for clip in document.mainStoryline {
            let pieces = splitClipAtBoundaries(clip, boundaries: spans.flatMap { [$0.start, $0.end] })
            for piece in pieces {
                let pieceStart = piece.startSeconds
                let pieceEnd = piece.endSeconds
                var insideSpan: (start: Double, end: Double, newDuration: Double)? = nil
                for span in spans where pieceStart >= span.start - 1e-9 && pieceEnd <= span.end + 1e-9 {
                    insideSpan = span
                }
                if let span = insideSpan {
                    if span.newDuration == 0 { continue } // deleted
                    var kept = piece
                    kept.startSeconds = mapTime(pieceStart)
                    kept.durationSeconds = mapTime(pieceEnd) - mapTime(pieceStart)
                    kept.speed = SpeedSettings(rate: 1.0 / max(0.05, span.newDuration / max(1e-9, span.end - span.start)))
                    rebuilt.append(kept)
                } else {
                    var kept = piece
                    kept.startSeconds = mapTime(pieceStart)
                    kept.durationSeconds = mapTime(pieceEnd) - mapTime(pieceStart)
                    rebuilt.append(kept)
                }
            }
        }
        newDoc.mainStoryline = rebuilt
        // Markers shift with the cut (a marker inside a deleted span
        // collapses onto the cut point).
        var shiftedMarkers = 0
        for i in newDoc.markers.indices {
            let old = newDoc.markers[i].timeSeconds
            newDoc.markers[i].timeSeconds = mapTime(old)
            if newDoc.markers[i].timeSeconds != old { shiftedMarkers += 1 }
        }
        // Subtitles shift; a cue fully inside a deleted span collapses to
        // zero length and is dropped.
        var shiftedCues = 0
        var droppedCues = 0
        if var track = newDoc.subtitles {
            var cues: [SubtitleCue] = []
            for cue in track.cues {
                let start = mapTime(cue.startSeconds)
                let end = mapTime(cue.endSeconds)
                if end - start < 0.01 {
                    droppedCues += 1
                    continue
                }
                var moved = cue
                moved.startSeconds = start
                moved.endSeconds = end
                if start != cue.startSeconds || end != cue.endSeconds { shiftedCues += 1 }
                cues.append(moved)
            }
            track.cues = cues
            newDoc.subtitles = track
        }
        // Connected clips + secondary storylines: shift starts, scale
        // durations through the same map (approximation for clips that
        // straddle a cut — their content is not re-split).
        for i in newDoc.connectedClips.indices {
            let clip = newDoc.connectedClips[i].clip
            let start = mapTime(clip.startSeconds)
            newDoc.connectedClips[i].clip.startSeconds = start
            newDoc.connectedClips[i].clip.durationSeconds = mapTime(clip.endSeconds) - start
        }
        for s in newDoc.secondaryStorylines.indices {
            for c in newDoc.secondaryStorylines[s].clips.indices {
                let clip = newDoc.secondaryStorylines[s].clips[c]
                let start = mapTime(clip.startSeconds)
                newDoc.secondaryStorylines[s].clips[c].startSeconds = start
                newDoc.secondaryStorylines[s].clips[c].durationSeconds = mapTime(clip.endSeconds) - start
            }
        }
        let newDuration = mapTime(duration)
        return SilenceEditResult(
            document: newDoc,
            removedSeconds: duration - newDuration,
            newDurationSeconds: newDuration,
            beatWarning: beatWarning,
            shiftedSubtitleCount: shiftedCues,
            shiftedMarkerCount: shiftedMarkers,
            droppedCueCount: droppedCues)
    }

    /// Splits a clip at timeline-time boundaries strictly inside it.
    /// Pieces keep the clip's source window sliced to match.
    static func splitClipAtBoundaries(_ clip: S2Clip, boundaries: [Double]) -> [S2Clip] {
        let cuts = boundaries.filter { $0 > clip.startSeconds + 1e-9 && $0 < clip.endSeconds - 1e-9 }.sorted()
        guard !cuts.isEmpty else { return [clip] }
        var pieces: [S2Clip] = []
        var cursor = clip.startSeconds
        var sourceCursor = clip.inSeconds
        for cut in cuts + [clip.endSeconds] {
            var piece = clip
            piece.startSeconds = cursor
            piece.durationSeconds = cut - cursor
            piece.inSeconds = sourceCursor
            piece.outSeconds = sourceCursor + (cut - cursor)
            pieces.append(piece)
            sourceCursor += cut - cursor
            cursor = cut
        }
        return pieces
    }
}

// MARK: - 11. Morph Cut (smooth jump-cut transition)

public struct MorphCutSettings: Equatable {
    /// Transition length in seconds, 0.1...0.5 (M4/W6 default 0.2).
    public var durationSeconds: Double

    public init(durationSeconds: Double = 0.2) {
        self.durationSeconds = min(0.5, max(0.1, durationSeconds))
    }
}

public enum MorphCut {
    public static let qualityNote =
        "Morph Cut quality is below Adobe Premiere's: transitions are motion-compensated blends, not true optical flow. S7 wires the interpolated frames into the shared render path, so the effect shows in preview and export alike."
    public static let previewIsHardCut = false

    /// Only same-file, 1x, non-gap boundaries can morph (M4/W6 rule).
    public static func validate(clipA: S2Clip, clipB: S2Clip) throws {
        guard clipA.activeMediaId != nil, clipA.activeMediaId == clipB.activeMediaId else {
            throw AIAutomationError.morphCutUnavailable("both sides must be the same source file")
        }
        guard clipA.speed.rate == 1, clipB.speed.rate == 1,
              clipA.speed.curve == nil, clipB.speed.curve == nil,
              !clipA.speed.reversed, !clipB.speed.reversed else {
            throw AIAutomationError.morphCutUnavailable("both sides must be 1x speed (no curves, no reverse)")
        }
        guard abs(clipB.startSeconds - clipA.endSeconds) < 1e-6 else {
            throw AIAutomationError.morphCutUnavailable("clips must be adjacent with no gap")
        }
    }

    /// `count` interpolated frames between `before` and `after`, at
    /// alpha (i+1)/(count+1). The middle frame of an even blend sits
    /// halfway between the two sides.
    public static func interpolatedFrames(
        before: [UInt8], after: [UInt8],
        width: Int, height: Int, count: Int
    ) -> [[UInt8]] {
        guard count > 0 else { return [] }
        return (0..<count).map { i in
            let alpha = Double(i + 1) / Double(count + 1)
            return FrameInterpolator.interpolate(a: before, b: after, width: width, height: height, alpha: alpha)
        }
    }
}
