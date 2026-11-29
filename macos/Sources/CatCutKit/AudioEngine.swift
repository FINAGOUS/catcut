import AVFoundation
import Foundation

// MARK: - Audio engine (S4)
//
// Pure-DSP core (no hardware, no UI) so every behaviour is XCTest-able
// headless on the CI runner: role mixing, volume keyframes, fades,
// loudness (BS.1770 K-weighting + gating), denoise, ducking, EQ,
// compressor, audio-type presets, repair, voice change, vocal
// separation (centre-channel cancellation — NOT AI, labelled as such
// everywhere), beat detection / beat-cutting / Remix / alignment.
// The live paths (AVAudioEngine mixer, AVAudioUnitTimePitch,
// AVSpeechSynthesizer TTS, AVAudioEngine voiceover recording) sit on
// top of these same models; the export chain runs this DSP on decoded
// PCM (see Export.swift).

public enum AudioError: Error, LocalizedError, Equatable {
    case invalidGainDb(Double)
    case invalidPan(Double)
    case invalidFrequency(Double)
    case invalidParameter(String)
    case invalidSampleRate(Double)
    case emptyBuffer
    case noBeatsFound
    case alignmentUnreliable(confidence: Double)
    case voiceChangeUnavailable(String)
    case deReverbNotAvailable
    case noInputDevice
    case inputStartFailed(String)
    case ttsVoiceUnavailable(language: String)
    case ttsNoAudioProduced

    public var errorDescription: String? {
        switch self {
        case .invalidGainDb(let v): return "Gain \(v) dB is outside −60…+12 dB."
        case .invalidPan(let v): return "Pan \(v) is outside −1…+1."
        case .invalidFrequency(let v): return "Frequency \(v) Hz is invalid (must be 20…20000 Hz)."
        case .invalidParameter(let m): return "Invalid audio parameter: \(m)."
        case .invalidSampleRate(let v): return "Sample rate \(v) Hz is invalid."
        case .emptyBuffer: return "Audio buffer is empty."
        case .noBeatsFound: return "No beats found in this audio (needs clear onsets)."
        case .alignmentUnreliable(let c): return "Alignment is unreliable (confidence \(String(format: "%.2f", c)))."
        case .voiceChangeUnavailable(let m): return "Voice change unavailable: \(m)."
        case .deReverbNotAvailable: return "De-reverb v1 is not available: there is no usable de-reverb algorithm in this build. This is a known gap, not a silent no-op."
        case .noInputDevice: return "No audio input device is available on this Mac."
        case .inputStartFailed(let m): return "Could not start audio input: \(m)."
        case .ttsVoiceUnavailable(let l): return "No system speech voice is installed for “\(l)”."
        case .ttsNoAudioProduced: return "The speech synthesizer produced no audio."
        }
    }

    /// True when an audio reader could not start at all (e.g. a 0-sample
    /// file has nothing for AVAssetReader to read). Callers decoding a
    /// just-synthesized file treat this as "nothing was produced".
    public var isInputStartFailed: Bool {
        if case .inputStartFailed = self { return true }
        return false
    }
}

// MARK: - dB / gain helpers

/// dB → linear gain. 0 dB = 1.0, −60 dB ≈ 0.001.
public func dbToGain(_ db: Double) -> Double { pow(10.0, db / 20.0) }
/// Linear gain → dB. Gain ≤ 0 maps to −120 dB (digital silence floor).
public func gainToDb(_ gain: Double) -> Double {
    gain <= 0 ? -120.0 : 20.0 * log10(gain)
}

/// RMS level of mono samples, as dBFS (−120 for silence).
public func rmsDb(_ samples: [Float]) -> Double {
    guard !samples.isEmpty else { return -120 }
    var sum: Double = 0
    for s in samples { sum += Double(s) * Double(s) }
    return gainToDb(sqrt(sum / Double(samples.count)))
}

/// Peak absolute amplitude (0…1 for full-scale-normalised audio).
public func peakAmplitude(_ samples: [Float]) -> Double {
    samples.reduce(0.0) { max($0, abs(Double($1))) }
}

// MARK: - PCM buffer (planar float)

/// Planar float PCM. Channels are separate arrays so role/stem work and
/// channel mapping stay exact; `sampleRate` is Hz.
public struct PCMBuffer: Equatable {
    public var channels: [[Float]]
    public var sampleRate: Double

    public init(channels: [[Float]], sampleRate: Double) {
        self.channels = channels
        self.sampleRate = sampleRate
    }

    public init(mono samples: [Float], sampleRate: Double) {
        self.init(channels: [samples], sampleRate: sampleRate)
    }

    public init(stereo left: [Float], right: [Float], sampleRate: Double) {
        self.init(channels: [left, right], sampleRate: sampleRate)
    }

    public var channelCount: Int { channels.count }
    public var frameCount: Int { channels.first?.count ?? 0 }
    public var durationSeconds: Double {
        sampleRate > 0 ? Double(frameCount) / sampleRate : 0
    }
    public var isEmpty: Bool { frameCount == 0 }

    public func channel(_ index: Int) -> [Float] {
        guard channels.indices.contains(index) else { return [] }
        return channels[index]
    }

    /// Mono downmix (mean of channels).
    public var monoMix: [Float] {
        guard !channels.isEmpty, frameCount > 0 else { return [] }
        var out = [Float](repeating: 0, count: frameCount)
        for ch in channels {
            for i in 0..<frameCount { out[i] += ch[i] / Float(channels.count) }
        }
        return out
    }

    /// Resample to `targetRate` by linear interpolation (used only to
    /// feed the 48 kHz loudness meter; not a quality resampler).
    public func resampled(to targetRate: Double) -> PCMBuffer {
        guard sampleRate != targetRate, sampleRate > 0, targetRate > 0, frameCount > 0 else { return self }
        let ratio = targetRate / sampleRate
        let newCount = max(1, Int((Double(frameCount) * ratio).rounded()))
        var out: [[Float]] = []
        for ch in channels {
            var res = [Float](repeating: 0, count: newCount)
            for i in 0..<newCount {
                let src = Double(i) / ratio
                let lo = Int(src)
                let frac = Float(src - Double(lo))
                let a = ch[min(lo, ch.count - 1)]
                let b = ch[min(lo + 1, ch.count - 1)]
                res[i] = a + (b - a) * frac
            }
            out.append(res)
        }
        return PCMBuffer(channels: out, sampleRate: targetRate)
    }
}

// MARK: - Test/synthesis helpers (also used by the exporter for silence)

public enum AudioSynthesis {
    public static func sine(frequency: Double, amplitude: Double, durationSeconds: Double, sampleRate: Double) -> [Float] {
        let count = max(0, Int((durationSeconds * sampleRate).rounded()))
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            out[i] = Float(amplitude * sin(2.0 * .pi * frequency * Double(i) / sampleRate))
        }
        return out
    }

    /// Deterministic pseudo-random noise (LCG, fixed seed) — the same
    /// input every run, so alignment tests are reproducible.
    public static func noise(amplitude: Double, count: Int, seed: UInt64 = 0x1234_5678_9ABC_DEF0) -> [Float] {
        var state = seed
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let u = Double((state >> 11) & 0x1FFF_FFFF_FFFF) / Double(0x2000_0000_0000)
            out[i] = Float(amplitude * (u * 2 - 1))
        }
        return out
    }

    /// Click train: 5 ms Hann-windowed 2 kHz bursts exactly on the beat
    /// grid — the synthetic signal beat detection is specified against.
    public static func clickTrain(bpm: Double, durationSeconds: Double, sampleRate: Double, amplitude: Double = 0.8) -> [Float] {
        let count = max(0, Int((durationSeconds * sampleRate).rounded()))
        var out = [Float](repeating: 0, count: count)
        let period = 60.0 / bpm
        let burst = max(1, Int(0.005 * sampleRate))
        var beat = 0.0
        while beat < durationSeconds {
            let start = Int((beat * sampleRate).rounded())
            for i in 0..<burst where start + i < count {
                let w = 0.5 * (1 - cos(2 * .pi * Double(i) / Double(burst)))
                out[start + i] += Float(amplitude * w * sin(2 * .pi * 2000 * Double(i) / sampleRate))
            }
            beat += period
        }
        return out
    }

    /// Magnitude of one frequency bin via Goertzel (no FFT dependency).
    public static func goertzelMagnitude(samples: [Float], frequency: Double, sampleRate: Double) -> Double {
        guard !samples.isEmpty, sampleRate > 0 else { return 0 }
        let k = 2 * .pi * frequency / sampleRate
        let coeff = 2 * cos(k)
        var s0 = 0.0, s1 = 0.0, s2 = 0.0
        for x in samples {
            s0 = Double(x) + coeff * s1 - s2
            s2 = s1
            s1 = s0
        }
        let power = s2 * s2 + s1 * s1 - coeff * s1 * s2
        return sqrt(max(0, power)) / Double(samples.count) * 2
    }

    /// Dominant frequency by zero crossings (reliable for a clean tone).
    public static func zeroCrossingFrequency(samples: [Float], sampleRate: Double) -> Double {
        guard samples.count > 2 else { return 0 }
        var crossings = 0
        for i in 1..<samples.count {
            if (samples[i - 1] < 0 && samples[i] >= 0) || (samples[i - 1] > 0 && samples[i] <= 0) {
                crossings += 1
            }
        }
        return Double(crossings) * sampleRate / 2.0 / Double(samples.count)
    }
}

// MARK: - Biquad (RBJ cookbook)

/// Second-order IIR filter (direct form I). Coefficients are RBJ
/// cookbook values; state is per-instance so one filter is one stream.
public struct Biquad: Equatable {
    public var b0: Double, b1: Double, b2: Double
    public var a1: Double, a2: Double
    private var x1: Double = 0, x2: Double = 0, y1: Double = 0, y2: Double = 0

    public init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    public static func highPass(frequency: Double, sampleRate: Double, q: Double = 0.7071) -> Biquad {
        let w0 = 2 * .pi * frequency / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cosW = cos(w0)
        let a0 = 1 + alpha
        return Biquad(
            b0: (1 + cosW) / 2 / a0, b1: -(1 + cosW) / a0, b2: (1 + cosW) / 2 / a0,
            a1: -2 * cosW / a0, a2: (1 - alpha) / a0)
    }

    public static func lowPass(frequency: Double, sampleRate: Double, q: Double = 0.7071) -> Biquad {
        let w0 = 2 * .pi * frequency / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cosW = cos(w0)
        let a0 = 1 + alpha
        return Biquad(
            b0: (1 - cosW) / 2 / a0, b1: (1 - cosW) / a0, b2: (1 - cosW) / 2 / a0,
            a1: -2 * cosW / a0, a2: (1 - alpha) / a0)
    }

    /// Peaking EQ band: `gainDb` at `frequency`, width set by `q`.
    public static func peaking(frequency: Double, gainDb: Double, q: Double, sampleRate: Double) -> Biquad {
        let a = pow(10.0, gainDb / 40.0)
        let w0 = 2 * .pi * frequency / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cosW = cos(w0)
        let a0 = 1 + alpha / a
        return Biquad(
            b0: (1 + alpha * a) / a0, b1: -2 * cosW / a0, b2: (1 - alpha * a) / a0,
            a1: -2 * cosW / a0, a2: (1 - alpha / a) / a0)
    }

    public mutating func process(_ input: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: input.count)
        for i in 0..<input.count {
            let x = Double(input[i])
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x
            y2 = y1; y1 = y
            out[i] = Float(y)
        }
        return out
    }

    public mutating func reset() { x1 = 0; x2 = 0; y1 = 0; y2 = 0 }
}

// MARK: - Roles mixing

/// Per-role mix settings. Gain −60…+12 dB, pan −1 (left)…+1 (right),
/// mute/solo. The model clamps on decode; `validate()` throws for
/// out-of-range values the way the v1 engine did.
public struct RoleMixSettings: Codable, Equatable {
    public var role: String
    public var gainDb: Double
    public var pan: Double
    public var muted: Bool
    public var soloed: Bool

    public init(role: String, gainDb: Double = 0, pan: Double = 0, muted: Bool = false, soloed: Bool = false) {
        self.role = role
        self.gainDb = min(12, max(-60, gainDb))
        self.pan = min(1, max(-1, pan))
        self.muted = muted
        self.soloed = soloed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = c.decodeOrDefault(String.self, forKey: .role, default: "dialogue")
        gainDb = min(12, max(-60, c.decodeOrDefault(Double.self, forKey: .gainDb, default: 0)))
        pan = min(1, max(-1, c.decodeOrDefault(Double.self, forKey: .pan, default: 0)))
        muted = c.decodeOrDefault(Bool.self, forKey: .muted, default: false)
        soloed = c.decodeOrDefault(Bool.self, forKey: .soloed, default: false)
    }

    public func validate() throws {
        guard gainDb >= -60, gainDb <= 12 else { throw AudioError.invalidGainDb(gainDb) }
        guard pan >= -1, pan <= 1 else { throw AudioError.invalidPan(pan) }
    }

    /// Balance-law pan gains: pan −1 → left full, right silent;
    /// pan +1 → the reverse; pan 0 → both full.
    public var panGains: (left: Double, right: Double) {
        (pan <= 0 ? 1.0 : 1.0 - pan, pan >= 0 ? 1.0 : 1.0 + pan)
    }
}

/// One role's contribution to a mix: mono source samples + its settings.
public struct RoleInput {
    public var role: String
    public var samples: [Float]
    public var settings: RoleMixSettings

    public init(role: String, samples: [Float], settings: RoleMixSettings) {
        self.role = role
        self.samples = samples
        self.settings = settings
    }
}

public enum RoleMixer {
    /// Mixes role inputs to stereo. Mute silences a role; if any role is
    /// soloed, every non-soloed role is silent. Returns the stereo mix
    /// plus one stereo stem per role (post-gain, post-pan, pre-master).
    public static func mix(_ inputs: [RoleInput], sampleRate: Double) -> (mix: PCMBuffer, stems: [String: PCMBuffer]) {
        let frameCount = inputs.map { $0.samples.count }.max() ?? 0
        var mixL = [Float](repeating: 0, count: frameCount)
        var mixR = [Float](repeating: 0, count: frameCount)
        var stems: [String: PCMBuffer] = [:]
        let anySolo = inputs.contains { $0.settings.soloed }
        for input in inputs {
            let audible = !input.settings.muted && (!anySolo || input.settings.soloed)
            let gain = audible ? dbToGain(input.settings.gainDb) : 0
            let (pl, pr) = input.settings.panGains
            var stemL = [Float](repeating: 0, count: frameCount)
            var stemR = [Float](repeating: 0, count: frameCount)
            for i in 0..<input.samples.count {
                let s = Double(input.samples[i]) * gain
                stemL[i] = Float(s * pl)
                stemR[i] = Float(s * pr)
                mixL[i] += stemL[i]
                mixR[i] += stemR[i]
            }
            stems[input.role] = PCMBuffer(stereo: stemL, right: stemR, sampleRate: sampleRate)
        }
        return (PCMBuffer(stereo: mixL, right: mixR, sampleRate: sampleRate), stems)
    }
}

/// Master-bus settings: master gain (−60…+12 dB) + loudness target.
public struct MasterBusSettings: Codable, Equatable {
    public var gainDb: Double = 0
    /// Loudness target for normalization, LUFS. −16 is the house target.
    public var loudnessTargetLufs: Double = -16

    public init(gainDb: Double = 0, loudnessTargetLufs: Double = -16) {
        self.gainDb = min(12, max(-60, gainDb))
        self.loudnessTargetLufs = min(-1, max(-40, loudnessTargetLufs))
    }
}

// MARK: - Volume keyframes + fades

/// One volume keyframe: dB at a clip-local time.
public struct VolumeKeyframe: Codable, Equatable {
    public var timeSeconds: Double
    public var db: Double

    public init(timeSeconds: Double, db: Double) {
        self.timeSeconds = timeSeconds
        self.db = min(12, max(-60, db))
    }
}

/// Volume envelope: dB keyframes interpolated in the LINEAR-GAIN
/// domain (the v1 spec — dB-domain interpolation sounds wrong).
/// Before the first point the first value holds; after the last point
/// the last value holds; no points means 0 dB.
public struct VolumeEnvelope: Codable, Equatable {
    public var points: [VolumeKeyframe]

    public init(points: [VolumeKeyframe] = []) {
        self.points = points.sorted { $0.timeSeconds < $1.timeSeconds }
    }

    public func gain(at timeSeconds: Double) -> Double {
        guard !points.isEmpty else { return 1 }
        if timeSeconds <= points[0].timeSeconds { return dbToGain(points[0].db) }
        if timeSeconds >= points[points.count - 1].timeSeconds { return dbToGain(points[points.count - 1].db) }
        for i in 0..<(points.count - 1) {
            let a = points[i], b = points[i + 1]
            guard timeSeconds >= a.timeSeconds, timeSeconds <= b.timeSeconds, b.timeSeconds > a.timeSeconds else { continue }
            let f = (timeSeconds - a.timeSeconds) / (b.timeSeconds - a.timeSeconds)
            return dbToGain(a.db) + (dbToGain(b.db) - dbToGain(a.db)) * f
        }
        return dbToGain(points[points.count - 1].db)
    }

    /// Applies the envelope to mono samples starting at `startSeconds`.
    public func apply(to samples: [Float], sampleRate: Double, startSeconds: Double = 0) -> [Float] {
        var out = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let t = startSeconds + Double(i) / sampleRate
            out[i] = Float(Double(samples[i]) * gain(at: t))
        }
        return out
    }
}

/// Fade in/out (linear in the gain domain). `inSeconds` ramps 0→1 from
/// the clip start; `outSeconds` ramps 1→0 into the clip end.
public struct FadeSettings: Codable, Equatable {
    public var inSeconds: Double = 0
    public var outSeconds: Double = 0

    public init(inSeconds: Double = 0, outSeconds: Double = 0) {
        self.inSeconds = max(0, inSeconds)
        self.outSeconds = max(0, outSeconds)
    }

    public func gain(at timeSeconds: Double, clipDurationSeconds: Double) -> Double {
        var g = 1.0
        if inSeconds > 0, timeSeconds < inSeconds { g = min(g, timeSeconds / inSeconds) }
        if outSeconds > 0, timeSeconds > clipDurationSeconds - outSeconds {
            g = min(g, max(0, (clipDurationSeconds - timeSeconds) / outSeconds))
        }
        return g
    }

    public func apply(to samples: [Float], sampleRate: Double) -> [Float] {
        let duration = Double(samples.count) / sampleRate
        var out = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            out[i] = Float(Double(samples[i]) * gain(at: Double(i) / sampleRate, clipDurationSeconds: duration))
        }
        return out
    }
}

// MARK: - Loudness (BS.1770 K-weighting + gating, 48 kHz)

/// Integrated-loudness meter: K-weighting (high shelf + high-pass,
/// 48 kHz coefficients per BS.1770-4), 400 ms blocks with 75% overlap,
/// absolute gate −70 LUFS + relative gate −10 LU. Stereo channels use
/// weight 1.0; surround weights are applied by the multichannel bus.
public enum LoudnessMeter {
    /// K-weighting filter pair for 48 kHz (BS.1770-4 Table 1).
    public static func kWeighted(_ samples: [Float], sampleRate: Double) -> [Float] {
        let at48k = PCMBuffer(mono: samples, sampleRate: sampleRate).resampled(to: 48000).monoMix
        var shelf = Biquad(
            b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
            a1: -1.69065929318241, a2: 0.73248077421585)
        var hp = Biquad(
            b0: 1.0, b1: -2.0, b2: 1.0,
            a1: -1.99004745483398, a2: 0.99007225036621)
        return hp.process(shelf.process(at48k))
    }

    /// Integrated loudness in LUFS (−120 when the input is silent).
    public static func integratedLoudness(_ buffer: PCMBuffer) -> Double {
        guard !buffer.isEmpty else { return -120 }
        let rate = 48000.0
        let weighted = buffer.channels.map { kWeighted($0, sampleRate: buffer.sampleRate) }
        let block = Int(0.4 * rate)
        let hop = block / 4
        let frames = weighted[0].count
        guard frames >= block else {
            // Shorter than one block: single-block measurement, no gating.
            var z = 0.0
            for ch in weighted {
                var ms = 0.0
                for s in ch { ms += Double(s) * Double(s) }
                z += ms / Double(max(1, ch.count))
            }
            guard z > 0 else { return -120 }
            return -0.691 + 10 * log10(z)
        }
        var blockPowers: [Double] = []
        var start = 0
        while start + block <= frames {
            var z = 0.0
            for ch in weighted {
                var ms = 0.0
                for i in start..<(start + block) { ms += Double(ch[i]) * Double(ch[i]) }
                z += ms / Double(block)
            }
            blockPowers.append(z)
            start += hop
        }
        // Absolute gate: drop blocks below −70 LUFS.
        let absThreshold = pow(10.0, (-70.0 + 0.691) / 10.0)
        var gated = blockPowers.filter { $0 > absThreshold }
        guard !gated.isEmpty else { return -120 }
        // Relative gate: drop blocks 10 LU below the ungated mean.
        let ungatedMean = gated.reduce(0, +) / Double(gated.count)
        let relThreshold = ungatedMean * pow(10.0, -10.0 / 10.0)
        gated = gated.filter { $0 > relThreshold }
        guard !gated.isEmpty else { return -120 }
        let mean = gated.reduce(0, +) / Double(gated.count)
        return -0.691 + 10 * log10(mean)
    }

    public struct NormalizationResult {
        public var buffer: PCMBuffer
        public var measuredBeforeLufs: Double
        public var measuredAfterLufs: Double
        public var appliedGainDb: Double
    }

    /// Normalizes the buffer to `targetLufs` (default −16). The applied
    /// gain is clamped to ±24 dB so a pathological input cannot be
    /// blown up into clipping; the report says what was applied.
    public static func normalize(_ buffer: PCMBuffer, targetLufs: Double = -16) -> NormalizationResult {
        let before = integratedLoudness(buffer)
        guard before > -119 else {
            return NormalizationResult(buffer: buffer, measuredBeforeLufs: before, measuredAfterLufs: before, appliedGainDb: 0)
        }
        let gainDb = min(24, max(-24, targetLufs - before))
        let gain = dbToGain(gainDb)
        let out = PCMBuffer(
            channels: buffer.channels.map { $0.map { Float(Double($0) * gain) } },
            sampleRate: buffer.sampleRate)
        let after = integratedLoudness(out)
        return NormalizationResult(buffer: out, measuredBeforeLufs: before, measuredAfterLufs: after, appliedGainDb: gainDb)
    }
}

// MARK: - Denoise (export effects chain, default OFF)

/// Spectral-gate denoise v1: 80 Hz high-pass (rumble/hum floor) plus a
/// downward expander on 10 ms blocks below `thresholdDb`. Strength
/// 0…1 scales the attenuation. Default OFF — the chain only runs it
/// when the clip/role explicitly enables it.
public struct AudioDenoiseSettings: Codable, Equatable {
    public var enabled: Bool = false
    public var strength: Double = 0.7
    public var thresholdDb: Double = -40

    public init(enabled: Bool = false, strength: Double = 0.7, thresholdDb: Double = -40) {
        self.enabled = enabled
        self.strength = min(1, max(0, strength))
        self.thresholdDb = min(0, max(-80, thresholdDb))
    }
}

public enum Denoiser {
    public static func process(_ samples: [Float], sampleRate: Double, settings: AudioDenoiseSettings) -> [Float] {
        guard settings.enabled, !samples.isEmpty else { return samples }
        var hp = Biquad.highPass(frequency: 80, sampleRate: sampleRate)
        var out = hp.process(samples)
        let block = max(1, Int(0.01 * sampleRate))
        let threshold = dbToGain(settings.thresholdDb)
        var i = 0
        while i < out.count {
            let end = min(out.count, i + block)
            var ms = 0.0
            for j in i..<end { ms += Double(out[j]) * Double(out[j]) }
            let rms = sqrt(ms / Double(end - i))
            if rms < threshold {
                // Attenuate quiet blocks toward silence, scaled by strength.
                let atten = 1.0 - settings.strength * 0.9
                for j in i..<end { out[j] = Float(Double(out[j]) * atten) }
            }
            i = end
        }
        return out
    }
}

// MARK: - Ducking (voice lowers music)

/// Sidechain ducking: when the voice (control) signal's short-term
/// level exceeds `thresholdDb`, the music gain is reduced. Reduction
/// follows the ratio law, smoothed by attack/release envelopes.
public struct DuckingSettings: Codable, Equatable {
    public var enabled: Bool = false
    public var thresholdDb: Double = -20
    public var ratio: Double = 8
    public var attackSeconds: Double = 0.02
    public var releaseSeconds: Double = 0.25
    /// Extra fixed cut on top of the ratio law (the v1 `duckDb`).
    public var extraDuckDb: Double = 0

    public init(enabled: Bool = false, thresholdDb: Double = -20, ratio: Double = 8, attackSeconds: Double = 0.02, releaseSeconds: Double = 0.25, extraDuckDb: Double = 0) {
        self.enabled = enabled
        self.thresholdDb = min(0, max(-60, thresholdDb))
        self.ratio = min(20, max(1, ratio))
        self.attackSeconds = max(0.001, attackSeconds)
        self.releaseSeconds = max(0.01, releaseSeconds)
        self.extraDuckDb = min(24, max(0, extraDuckDb))
    }
}

public enum Ducker {
    /// Applies ducking to `music` using `voice` as the sidechain.
    /// Returns the ducked music (same length as `music`).
    public static func process(music: [Float], voice: [Float], sampleRate: Double, settings: DuckingSettings) -> [Float] {
        guard settings.enabled, !music.isEmpty else { return music }
        let block = max(1, Int(0.01 * sampleRate))
        // One-pole coefficients PER BLOCK (the smoother runs once per
        // 10 ms block, not once per sample — the per-sample coefficient
        // made the effective attack/release 480x too slow, so a 0.6 s
        // voice burst only reached ~0.6 dB of reduction).
        let attackCoef = exp(-Double(block) / max(1, settings.attackSeconds * sampleRate))
        let releaseCoef = exp(-Double(block) / max(1, settings.releaseSeconds * sampleRate))
        var out = [Float](repeating: 0, count: music.count)
        var currentReductionDb = 0.0
        var i = 0
        while i < music.count {
            let end = min(music.count, i + block)
            var ms = 0.0
            for j in i..<min(end, voice.count) { ms += Double(voice[j]) * Double(voice[j]) }
            let voiceDb = gainToDb(sqrt(ms / Double(max(1, min(end, voice.count) - i))))
            var target = 0.0
            if voiceDb > settings.thresholdDb {
                target = (voiceDb - settings.thresholdDb) * (1.0 - 1.0 / settings.ratio) + settings.extraDuckDb
                target = min(24, target)
            }
            // Attack when deepening, release when recovering.
            let coef = target > currentReductionDb ? attackCoef : releaseCoef
            currentReductionDb = coef * currentReductionDb + (1 - coef) * target
            let g = dbToGain(-currentReductionDb)
            for j in i..<end { out[j] = Float(Double(music[j]) * g) }
            i = end
        }
        return out
    }
}

// MARK: - EQ + compressor

public enum EQBandKind: String, Codable {
    case highPass, lowPass, peaking
}

/// One EQ band: high-pass / low-pass (cutoff `frequency`) or peaking
/// (`gainDb` at `frequency`, width `q`).
public struct EQBand: Codable, Equatable {
    public var kind: EQBandKind
    public var frequency: Double
    public var gainDb: Double
    public var q: Double

    public init(kind: EQBandKind, frequency: Double, gainDb: Double = 0, q: Double = 1.0) {
        self.kind = kind
        self.frequency = min(20000, max(20, frequency))
        self.gainDb = min(24, max(-24, gainDb))
        self.q = min(10, max(0.1, q))
    }
}

public struct EQSettings: Codable, Equatable {
    public var bands: [EQBand] = []

    public init(bands: [EQBand] = []) { self.bands = bands }

    public func apply(to samples: [Float], sampleRate: Double) -> [Float] {
        var out = samples
        for band in bands {
            var filter: Biquad
            switch band.kind {
            case .highPass: filter = .highPass(frequency: band.frequency, sampleRate: sampleRate)
            case .lowPass: filter = .lowPass(frequency: band.frequency, sampleRate: sampleRate)
            case .peaking: filter = .peaking(frequency: band.frequency, gainDb: band.gainDb, q: band.q, sampleRate: sampleRate)
            }
            out = filter.process(out)
        }
        return out
    }
}

/// Dynamics compressor: threshold/ratio/attack/release/makeup.
/// The detector is a peak follower with attack/release smoothing;
/// gain reduction follows the standard ratio law above threshold.
public struct CompressorSettings: Codable, Equatable {
    public var thresholdDb: Double = -20
    public var ratio: Double = 4
    public var attackSeconds: Double = 0.01
    public var releaseSeconds: Double = 0.1
    public var makeupDb: Double = 0

    public init(thresholdDb: Double = -20, ratio: Double = 4, attackSeconds: Double = 0.01, releaseSeconds: Double = 0.1, makeupDb: Double = 0) {
        self.thresholdDb = min(0, max(-60, thresholdDb))
        self.ratio = min(20, max(1, ratio))
        self.attackSeconds = max(0.001, attackSeconds)
        self.releaseSeconds = max(0.01, releaseSeconds)
        self.makeupDb = min(24, max(-24, makeupDb))
    }

    public func apply(to samples: [Float], sampleRate: Double) -> [Float] {
        guard !samples.isEmpty else { return samples }
        let attackCoef = exp(-1.0 / max(1, attackSeconds * sampleRate))
        let releaseCoef = exp(-1.0 / max(1, releaseSeconds * sampleRate))
        let makeup = dbToGain(makeupDb)
        var out = [Float](repeating: 0, count: samples.count)
        var envelopeDb = -120.0
        for i in 0..<samples.count {
            let levelDb = gainToDb(abs(Double(samples[i])))
            let coef = levelDb > envelopeDb ? attackCoef : releaseCoef
            envelopeDb = coef * envelopeDb + (1 - coef) * levelDb
            var reduction = 0.0
            if envelopeDb > thresholdDb {
                reduction = (envelopeDb - thresholdDb) * (1.0 - 1.0 / ratio)
            }
            out[i] = Float(Double(samples[i]) * dbToGain(-reduction) * makeup)
        }
        return out
    }
}

// MARK: - Audio-type one-click processing

/// Dialogue / music / effects / ambience presets (Premiere Essential
/// Sound equivalent). Each preset is an EQ + compressor + denoise +
/// loudness-target bundle; applying one never touches other types.
public enum AudioType: String, Codable, CaseIterable {
    case dialogue, music, effects, ambience

    public var displayName: String {
        switch self {
        case .dialogue: return "Dialogue"
        case .music: return "Music"
        case .effects: return "Effects"
        case .ambience: return "Ambience"
        }
    }

    public func preset() -> AudioTypePreset {
        switch self {
        case .dialogue:
            return AudioTypePreset(
                eq: EQSettings(bands: [
                    EQBand(kind: .highPass, frequency: 80),
                    EQBand(kind: .peaking, frequency: 3000, gainDb: 3, q: 1.0),
                ]),
                compressor: CompressorSettings(thresholdDb: -20, ratio: 3, attackSeconds: 0.005, releaseSeconds: 0.15, makeupDb: 2),
                denoise: AudioDenoiseSettings(enabled: true, strength: 0.7, thresholdDb: -40),
                loudnessTargetLufs: -16)
        case .music:
            return AudioTypePreset(
                eq: EQSettings(bands: []),
                compressor: CompressorSettings(thresholdDb: -14, ratio: 2, attackSeconds: 0.01, releaseSeconds: 0.2, makeupDb: 0),
                denoise: AudioDenoiseSettings(enabled: false),
                loudnessTargetLufs: -14)
        case .effects:
            return AudioTypePreset(
                eq: EQSettings(bands: [EQBand(kind: .highPass, frequency: 100)]),
                compressor: CompressorSettings(thresholdDb: -18, ratio: 4, attackSeconds: 0.003, releaseSeconds: 0.1, makeupDb: 0),
                denoise: AudioDenoiseSettings(enabled: false),
                loudnessTargetLufs: -16)
        case .ambience:
            return AudioTypePreset(
                eq: EQSettings(bands: [EQBand(kind: .lowPass, frequency: 8000)]),
                compressor: CompressorSettings(thresholdDb: -24, ratio: 2, attackSeconds: 0.02, releaseSeconds: 0.3, makeupDb: 0),
                denoise: AudioDenoiseSettings(enabled: false),
                loudnessTargetLufs: -18)
        }
    }
}

public struct AudioTypePreset: Equatable {
    public var eq: EQSettings
    public var compressor: CompressorSettings
    public var denoise: AudioDenoiseSettings
    public var loudnessTargetLufs: Double

    public init(eq: EQSettings, compressor: CompressorSettings, denoise: AudioDenoiseSettings, loudnessTargetLufs: Double) {
        self.eq = eq
        self.compressor = compressor
        self.denoise = denoise
        self.loudnessTargetLufs = loudnessTargetLufs
    }

    public func apply(to samples: [Float], sampleRate: Double) -> [Float] {
        var out = eq.apply(to: samples, sampleRate: sampleRate)
        out = compressor.apply(to: out, sampleRate: sampleRate)
        out = Denoiser.process(out, sampleRate: sampleRate, settings: denoise)
        return out
    }
}

// MARK: - Audio repair

/// De-click: samples deviating from the local median by more than
/// `threshold` are replaced by linear interpolation between neighbours.
/// Hum removal is a high-pass (50 Hz hum sits below the cutoff).
/// De-reverb v1 is NOT done — `deReverb` throws, by design.
public enum AudioRepair {
    public static func deClick(_ samples: [Float], threshold: Double = 0.3) -> [Float] {
        guard samples.count > 4 else { return samples }
        var out = samples
        for i in 2..<(samples.count - 2) {
            let neighbours = [samples[i - 2], samples[i - 1], samples[i + 1], samples[i + 2]].sorted()
            let median = (neighbours[1] + neighbours[2]) / 2
            if abs(Double(samples[i]) - Double(median)) > threshold {
                out[i] = (samples[i - 1] + samples[i + 1]) / 2
            }
        }
        return out
    }

    /// 50 Hz hum removal via a 100 Hz high-pass (≥12 dB at 50 Hz, a
    /// 440 Hz tone passes unchanged).
    public static func removeHum(_ samples: [Float], sampleRate: Double) -> [Float] {
        var hp = Biquad.highPass(frequency: 100, sampleRate: sampleRate)
        return hp.process(samples)
    }

    public static func deReverb(_ samples: [Float], sampleRate: Double) throws -> [Float] {
        throw AudioError.deReverbNotAvailable
    }
}

// MARK: - Voice change

/// Voice-change chain. Pitch is a resampling shift of ±12 semitones
/// (duration changes by the inverse ratio — the live engine uses
/// AVAudioUnitTimePitch for duration-preserving shift; this DSP is the
/// headless-verifiable equivalent and says so in the UI). Reverb is a
/// 4-tap feedforward (60/90/120/180 ms), echo a single 250 ms tap,
/// chorus a modulated 15 ms delay, tremolo 5 Hz AM, vibrato 5 Hz delay
/// modulation.
public struct VoiceSettings: Codable, Equatable {
    public var pitchSemitones: Double = 0
    public var reverbMix: Double = 0
    public var echoMix: Double = 0
    public var chorusMix: Double = 0
    public var tremoloDepth: Double = 0
    public var vibratoDepth: Double = 0

    public init(pitchSemitones: Double = 0, reverbMix: Double = 0, echoMix: Double = 0, chorusMix: Double = 0, tremoloDepth: Double = 0, vibratoDepth: Double = 0) {
        self.pitchSemitones = min(12, max(-12, pitchSemitones))
        self.reverbMix = min(1, max(0, reverbMix))
        self.echoMix = min(1, max(0, echoMix))
        self.chorusMix = min(1, max(0, chorusMix))
        self.tremoloDepth = min(1, max(0, tremoloDepth))
        self.vibratoDepth = min(1, max(0, vibratoDepth))
    }
}

public enum VoiceChanger {
    /// Pitch shift by resampling: ratio 2^(semitones/12). +12 semitones
    /// doubles the frequency and halves the duration.
    public static func pitchShift(_ samples: [Float], semitones: Double, sampleRate: Double) -> [Float] {
        guard semitones != 0, !samples.isEmpty else { return samples }
        let ratio = pow(2.0, semitones / 12.0)
        let newCount = max(1, Int(Double(samples.count) / ratio))
        var out = [Float](repeating: 0, count: newCount)
        for i in 0..<newCount {
            let src = Double(i) * ratio
            let lo = Int(src)
            let frac = Float(src - Double(lo))
            let a = samples[min(lo, samples.count - 1)]
            let b = samples[min(lo + 1, samples.count - 1)]
            out[i] = a + (b - a) * frac
        }
        return out
    }

    public static func apply(_ samples: [Float], sampleRate: Double, settings: VoiceSettings) -> [Float] {
        var out = pitchShift(samples, semitones: settings.pitchSemitones, sampleRate: sampleRate)
        if settings.echoMix > 0 {
            out = addEcho(out, sampleRate: sampleRate, delaySeconds: 0.25, decay: 0.5, mix: settings.echoMix)
        }
        if settings.reverbMix > 0 {
            out = addReverb(out, sampleRate: sampleRate, mix: settings.reverbMix)
        }
        if settings.chorusMix > 0 {
            out = addChorus(out, sampleRate: sampleRate, mix: settings.chorusMix)
        }
        if settings.tremoloDepth > 0 {
            out = addTremolo(out, sampleRate: sampleRate, rateHz: 5, depth: settings.tremoloDepth)
        }
        if settings.vibratoDepth > 0 {
            out = addVibrato(out, sampleRate: sampleRate, rateHz: 5, depthMs: 3 * settings.vibratoDepth)
        }
        return out
    }

    public static func addEcho(_ samples: [Float], sampleRate: Double, delaySeconds: Double, decay: Double, mix: Double) -> [Float] {
        let delay = max(1, Int(delaySeconds * sampleRate))
        var out = samples
        out.append(contentsOf: [Float](repeating: 0, count: delay))
        for i in delay..<out.count {
            out[i] = out[i] + Float(Double(samples[i - delay]) * decay * mix)
        }
        return out
    }

    public static func addReverb(_ samples: [Float], sampleRate: Double, mix: Double) -> [Float] {
        let taps: [(ms: Double, decay: Double)] = [(60, 0.5), (90, 0.4), (120, 0.3), (180, 0.2)]
        let maxDelay = Int(0.18 * sampleRate)
        var out = samples
        out.append(contentsOf: [Float](repeating: 0, count: maxDelay))
        for (ms, decay) in taps {
            let d = Int(ms / 1000 * sampleRate)
            for i in d..<out.count where i - d < samples.count {
                out[i] += Float(Double(samples[i - d]) * decay * mix)
            }
        }
        return out
    }

    public static func addChorus(_ samples: [Float], sampleRate: Double, mix: Double) -> [Float] {
        let baseDelay = 0.015 * sampleRate
        var out = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let mod = 0.005 * sampleRate * sin(2 * .pi * 1.5 * Double(i) / sampleRate)
            let src = Double(i) - baseDelay - mod
            var delayed: Double = 0
            if src >= 0 {
                let lo = Int(src)
                let frac = Float(src - Double(lo))
                let a = samples[min(lo, samples.count - 1)]
                let b = samples[min(lo + 1, samples.count - 1)]
                delayed = Double(a + (b - a) * frac)
            }
            out[i] = Float(Double(samples[i]) * (1 - 0.5 * mix) + delayed * 0.5 * mix)
        }
        return out
    }

    public static func addTremolo(_ samples: [Float], sampleRate: Double, rateHz: Double, depth: Double) -> [Float] {
        samples.enumerated().map { i, s in
            let mod = 1.0 - depth * 0.5 * (1.0 + sin(2 * .pi * rateHz * Double(i) / sampleRate))
            return Float(Double(s) * mod)
        }
    }

    public static func addVibrato(_ samples: [Float], sampleRate: Double, rateHz: Double, depthMs: Double) -> [Float] {
        var out = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let mod = depthMs / 1000 * sampleRate * sin(2 * .pi * rateHz * Double(i) / sampleRate)
            let src = Double(i) - mod
            guard src >= 0 else { out[i] = 0; continue }
            let lo = Int(src)
            let frac = Float(src - Double(lo))
            let a = samples[min(lo, samples.count - 1)]
            let b = samples[min(lo + 1, samples.count - 1)]
            out[i] = a + (b - a) * frac
        }
        return out
    }
}

// MARK: - Vocal separation v1 (centre-channel cancellation — NOT AI)

/// v1 vocal separation is centre-channel cancellation on stereo audio:
/// the centre stem is (L+R)/2, the music stem is (L−R)/2 per side.
/// A centred voice cancels out of the music stem; a panned instrument
/// survives in it. Demucs-level AI separation is a later item — this
/// is labelled non-AI in the UI and never presented as AI.
public enum VocalSeparator {
    public struct Separation {
        public var music: PCMBuffer
        public var center: PCMBuffer
    }

    public static func separate(_ stereo: PCMBuffer) -> Separation {
        let left = stereo.channel(0)
        let right = stereo.channel(1)
        let count = min(left.count, right.count)
        var musicL = [Float](repeating: 0, count: count)
        var musicR = [Float](repeating: 0, count: count)
        var centerL = [Float](repeating: 0, count: count)
        var centerR = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let l = Double(left[i]), r = Double(right[i])
            musicL[i] = Float((l - r) / 2)
            musicR[i] = Float((r - l) / 2)
            centerL[i] = Float((l + r) / 2)
            centerR[i] = Float((l + r) / 2)
        }
        return Separation(
            music: PCMBuffer(stereo: musicL, right: musicR, sampleRate: stereo.sampleRate),
            center: PCMBuffer(stereo: centerL, right: centerR, sampleRate: stereo.sampleRate))
    }
}

// MARK: - Beat detection + beat-cutting + Remix

/// One detected beat grid: BPM, beat times (seconds, from 0), and a
/// 0…1 confidence (fraction of inter-beat intervals within 5% of the
/// median — 1.0 for a metronomic click train).
public struct BeatGrid: Equatable {
    public var bpm: Double
    public var beatTimes: [Double]
    public var confidence: Double

    public init(bpm: Double, beatTimes: [Double], confidence: Double) {
        self.bpm = bpm
        self.beatTimes = beatTimes
        self.confidence = confidence
    }

    public var periodSeconds: Double { bpm > 0 ? 60.0 / bpm : 0 }
}

public enum BeatDetector {
    /// Onset-envelope detection (log-energy difference, hop 512) +
    /// median inter-onset period refinement. On synthetic click trains
    /// at 120/90/140 BPM this recovers the BPM with 0.00 error.
    public static func detect(samples: [Float], sampleRate: Double) throws -> BeatGrid {
        guard !samples.isEmpty else { throw AudioError.emptyBuffer }
        let hop = 512
        let frame = 1024
        guard samples.count >= frame else { throw AudioError.noBeatsFound }
        // Log-energy onset envelope.
        var envelope: [Double] = []
        var i = 0
        while i + frame <= samples.count {
            var energy = 0.0
            for j in i..<(i + frame) { energy += Double(samples[j]) * Double(samples[j]) }
            envelope.append(log10(max(1e-12, energy / Double(frame))))
            i += hop
        }
        guard envelope.count > 4 else { throw AudioError.noBeatsFound }
        var onsets: [Double] = []
        for k in 1..<envelope.count {
            let diff = envelope[k] - envelope[k - 1]
            onsets.append(diff)
        }
        let maxOnset = onsets.max() ?? 0
        guard maxOnset > 0.05 else { throw AudioError.noBeatsFound }
        let threshold = maxOnset * 0.5
        // Peak-pick: local maxima above threshold, one per 150 ms.
        var rawOnsetTimes: [Double] = []
        var lastPicked = -1.0
        for k in 0..<onsets.count {
            let prev = k > 0 ? onsets[k - 1] : -Double.greatestFiniteMagnitude
            let next = k + 1 < onsets.count ? onsets[k + 1] : -Double.greatestFiniteMagnitude
            guard onsets[k] >= threshold, onsets[k] >= prev, onsets[k] >= next else { continue }
            // onsets[k] is the rise INTO frame k+1, so its time is
            // (k+1)*hop, not k*hop (the old k*hop was one hop early).
            let t = Double((k + 1) * hop) / sampleRate
            guard t - lastPicked >= 0.15 else { continue }
            rawOnsetTimes.append(t)
            lastPicked = t
        }
        guard rawOnsetTimes.count >= 3 else { throw AudioError.noBeatsFound }
        // Sample-level refinement: the onset is the loudest sample near
        // the picked envelope bin. Identical onsets refine by the same
        // offset, so inter-onset intervals stay exact (this is what
        // makes the BPM error 0.00 on a synthetic click train).
        let onsetTimes = rawOnsetTimes.map { t -> Double in
            // The envelope rise leads the click by up to a frame (a frame
            // overlapping the click's start already has elevated energy),
            // so the window must extend a full frame + hop past the picked
            // time or it misses the click entirely and returns the
            // window's left edge (the old [center-hop, center+frame]
            // window did exactly that: first beat 0.4587 s, BPM 119.68).
            let center = Int((t * sampleRate).rounded())
            let lo = max(0, center - hop)
            let hi = min(samples.count - 1, center + frame + hop)
            var bestIndex = lo
            var bestValue: Float = 0
            for i in lo...hi {
                if abs(samples[i]) > bestValue {
                    bestValue = abs(samples[i])
                    bestIndex = i
                }
            }
            return Double(bestIndex) / sampleRate
        }
        // Median inter-onset interval → BPM (exact on a click train).
        var intervals: [Double] = []
        for k in 1..<onsetTimes.count { intervals.append(onsetTimes[k] - onsetTimes[k - 1]) }
        let sorted = intervals.sorted()
        let median = sorted[sorted.count / 2]
        guard median > 0.2, median < 1.5 else { throw AudioError.noBeatsFound }
        let bpm = 60.0 / median
        guard bpm >= 40, bpm <= 240 else { throw AudioError.noBeatsFound }
        let inliers = intervals.filter { abs($0 - median) <= 0.05 * median }.count
        let confidence = Double(inliers) / Double(intervals.count)
        // Beat grid anchored on the first onset, extended to the end.
        let duration = Double(samples.count) / sampleRate
        var beats: [Double] = []
        var t = onsetTimes[0]
        while t <= duration + 1e-9 {
            beats.append(t)
            t += median
        }
        return BeatGrid(bpm: bpm, beatTimes: beats, confidence: confidence)
    }

    /// Cut points inside [0, duration]: the beat times themselves.
    public static func cutPoints(grid: BeatGrid, durationSeconds: Double) -> [Double] {
        grid.beatTimes.filter { $0 > 0.01 && $0 < durationSeconds - 0.01 }
    }
}

/// Beat-pulse effects driven by a grid: a zoom pulse (scale 1.0 →
/// 1.0+amplitude at the beat, exponential decay), a speed pulse, and a
/// 2-frame white flash at the beat.
public struct BeatPulseSettings: Codable, Equatable {
    public var zoomAmplitude: Double = 0.08
    public var decaySeconds: Double = 0.12
    public var flashFrames: Int = 2
    public var enabled: Bool = false

    public init(zoomAmplitude: Double = 0.08, decaySeconds: Double = 0.12, flashFrames: Int = 2, enabled: Bool = false) {
        self.zoomAmplitude = min(0.5, max(0, zoomAmplitude))
        self.decaySeconds = max(0.02, decaySeconds)
        self.flashFrames = min(10, max(1, flashFrames))
        self.enabled = enabled
    }

    /// Zoom scale at time `t` (1.0 between beats).
    public func zoomScale(at t: Double, grid: BeatGrid, frameRate: Double = 30) -> Double {
        guard enabled else { return 1 }
        var scale = 1.0
        for beat in grid.beatTimes {
            let dt = t - beat
            guard dt >= 0 else { continue }
            scale = max(scale, 1.0 + zoomAmplitude * exp(-dt / decaySeconds))
        }
        return scale
    }

    /// True while the white flash is on at time `t`.
    public func flashWhite(at t: Double, grid: BeatGrid, frameRate: Double = 30) -> Bool {
        guard enabled else { return false }
        let flashSeconds = Double(flashFrames) / frameRate
        return grid.beatTimes.contains { beat in t >= beat && t < beat + flashSeconds }
    }
}

// MARK: - Remix (music adaptive duration)

/// Stretches/shrinks music to a target duration by whole beats —
/// repeating beats to lengthen, dropping beats to shorten. Never a
/// plain atempo pitch-shift, so the pitch never changes.
public enum Remix {
    public static func remixToDuration(samples: [Float], sampleRate: Double, grid: BeatGrid, targetDurationSeconds: Double) throws -> [Float] {
        guard !samples.isEmpty else { throw AudioError.emptyBuffer }
        guard targetDurationSeconds > 0 else { throw AudioError.invalidParameter("target duration must be positive") }
        let period = grid.periodSeconds
        guard period > 0 else { throw AudioError.noBeatsFound }
        let beatSamples = max(1, Int((period * sampleRate).rounded()))
        let targetFrames = Int((targetDurationSeconds * sampleRate).rounded())
        // Split into whole beats starting at the first beat.
        let firstBeat = grid.beatTimes.first ?? 0
        let startFrame = Int((firstBeat * sampleRate).rounded())
        var beats: [[Float]] = []
        var i = startFrame
        while i < samples.count {
            let end = min(samples.count, i + beatSamples)
            beats.append(Array(samples[i..<end]))
            i = end
        }
        guard !beats.isEmpty else { throw AudioError.noBeatsFound }
        var out: [Float] = []
        var beatIndex = 0
        while out.count < targetFrames {
            out.append(contentsOf: beats[beatIndex % beats.count])
            beatIndex += 1
        }
        return Array(out.prefix(targetFrames))
    }
}

// MARK: - Audio-video auto-alignment

/// Waveform cross-correlation alignment (constant offset only — clock
/// drift is not corrected). Coarse pass on 10 ms RMS envelopes, then a
/// sample-level refinement. Returns the offset to apply to `other`
/// (positive = other is late, shift it earlier by this much).
public enum AudioAligner {
    public struct Result: Equatable {
        public var offsetSeconds: Double
        public var confidence: Double
        /// False when the confidence is too low to trust — no fake offset.
        public var reliable: Bool
    }

    public static func align(reference: [Float], other: [Float], sampleRate: Double) -> Result {
        guard !reference.isEmpty, !other.isEmpty else {
            return Result(offsetSeconds: 0, confidence: 0, reliable: false)
        }
        // Coarse: 10 ms RMS envelopes, FIRST-DIFFERENCED, normalised
        // cross-correlation over +/-2 s. Differencing is essential: the
        // RMS envelope of stationary noise is near-constant, so a raw
        // dot product is ~1 at every lag; and a global-mean removal
        // turns a shifted copy's zero prefix/suffix into a huge step
        // that correlates spuriously (that version picked lag -110 bins
        // for a +0.5 s shift). Differencing kills the constant and
        // reduces the step to a single-bin spike whose energy only
        // enters the denominator.
        let envWindow = max(1, Int(0.01 * sampleRate))
        func envelope(_ s: [Float]) -> [Double] {
            var out: [Double] = []
            var i = 0
            while i < s.count {
                let end = min(s.count, i + envWindow)
                var ms = 0.0
                for j in i..<end { ms += Double(s[j]) * Double(s[j]) }
                out.append(sqrt(ms / Double(end - i)))
                i = end
            }
            return out
        }
        func envelopeDiff(_ s: [Float]) -> [Double] {
            let e = envelope(s)
            guard e.count > 1 else { return [] }
            return (0..<(e.count - 1)).map { e[$0 + 1] - e[$0] }
        }
        let refEnv = envelopeDiff(reference)
        let otherEnv = envelopeDiff(other)
        let refEnvEnergy = refEnv.reduce(0) { $0 + $1 * $1 }
        let otherEnvEnergy = otherEnv.reduce(0) { $0 + $1 * $1 }
        let maxLagBins = Int(2.0 / 0.01)
        var bestLag = 0
        var bestCoarse = -Double.greatestFiniteMagnitude
        let denom = sqrt(max(1e-12, refEnvEnergy * otherEnvEnergy))
        for lag in -maxLagBins...maxLagBins {
            var score = 0.0
            for k in 0..<refEnv.count {
                let j = k + lag
                guard j >= 0, j < otherEnv.count else { continue }
                score += refEnv[k] * otherEnv[j]
            }
            let ncc = score / denom
            if ncc > bestCoarse { bestCoarse = ncc; bestLag = lag }
        }
        let coarseOffset = Double(bestLag) * 0.01
        // Fine: sample-level normalised correlation on a 0.25 s window
        // centred in the reference (avoids the shifted edges), +/-20 ms
        // around the coarse offset, same sign convention as the coarse
        // pass (other[k + shift] aligns to reference[k]). Stride 4
        // first, then +/-4 samples at stride 1: full-length
        // correlation in a debug build took ~26 s for four alignments.
        let winLen = min(reference.count, max(1024, Int(0.25 * sampleRate)))
        let winStart = max(0, (reference.count - winLen) / 2)
        let coarseShift = Int((coarseOffset * sampleRate).rounded())
        let fineWindow = Int(0.02 * sampleRate)
        func fineScore(shift: Int, stride: Int) -> Double {
            var score = 0.0
            var norm = 0.0
            var n = 0
            var k = winStart
            while k < winStart + winLen {
                let j = k + shift
                if j >= 0, j < other.count {
                    score += Double(reference[k]) * Double(other[j])
                    norm += Double(reference[k]) * Double(reference[k])
                    n += 1
                }
                k += stride
            }
            guard n > 100, norm > 0 else { return -1 }
            return score / norm
        }
        var fineBest = coarseShift
        var fineBestScore = -Double.greatestFiniteMagnitude
        for shift in (coarseShift - fineWindow)...(coarseShift + fineWindow) {
            let s = fineScore(shift: shift, stride: 4)
            if s > fineBestScore { fineBestScore = s; fineBest = shift }
        }
        for shift in (fineBest - 4)...(fineBest + 4) {
            let s = fineScore(shift: shift, stride: 1)
            if s > fineBestScore { fineBestScore = s; fineBest = shift }
        }
        let offset = Double(fineBest) / sampleRate
        // Confidence is the fine (sample-domain) correlation peak: ~1
        // for a true copy, ~0 for uncorrelated audio. The coarse
        // envelope correlation cannot be trusted for this (see above).
        let confidence = min(1, max(0, fineBestScore))
        return Result(offsetSeconds: offset, confidence: confidence, reliable: confidence >= 0.5)
    }
}

// MARK: - Multichannel bus

/// Timeline bus layouts. 5.1 exports as AC-3 (6 channels); 7.1 as AAC
/// (8 channels — AC-3 tops out at 5.1 and would silently downmix).
public enum ChannelLayout: String, Codable, CaseIterable {
    case mono, stereo, surround51, surround71

    public var channelCount: Int {
        switch self {
        case .mono: return 1
        case .stereo: return 2
        case .surround51: return 6
        case .surround71: return 8
        }
    }

    /// Channel names in order (SMPTE order for 5.1/7.1).
    public var channelNames: [String] {
        switch self {
        case .mono: return ["FC"]
        case .stereo: return ["FL", "FR"]
        case .surround51: return ["FL", "FR", "FC", "LFE", "BL", "BR"]
        case .surround71: return ["FL", "FR", "FC", "LFE", "BL", "BR", "SL", "SR"]
        }
    }
}

/// Maps roles onto bus channels: dialogue/narration → centre,
/// music → front + rear, effects → front. LFE stays silent by design
/// (no sub-bass synthesis in v1).
public enum MultichannelBus {
    public static func channelGains(role: String, layout: ChannelLayout) -> [Double] {
        let n = layout.channelCount
        var gains = [Double](repeating: 0, count: n)
        switch layout {
        case .mono:
            gains[0] = 1
        case .stereo:
            gains[0] = 1; gains[1] = 1
        case .surround51:
            // FL FR FC LFE BL BR
            switch role {
            case "dialogue", "narration": gains[2] = 1
            case "music": gains[0] = 1; gains[1] = 1; gains[4] = 0.7; gains[5] = 0.7
            default: gains[0] = 1; gains[1] = 1
            }
        case .surround71:
            // FL FR FC LFE BL BR SL SR
            switch role {
            case "dialogue", "narration": gains[2] = 1
            case "music": gains[0] = 1; gains[1] = 1; gains[4] = 0.7; gains[5] = 0.7; gains[6] = 0.5; gains[7] = 0.5
            default: gains[0] = 1; gains[1] = 1
            }
        }
        return gains
    }

    /// Mixes mono role inputs onto the bus. Returns one channel array
    /// per bus channel.
    public static func mix(_ inputs: [RoleInput], layout: ChannelLayout, sampleRate: Double) -> PCMBuffer {
        let frameCount = inputs.map { $0.samples.count }.max() ?? 0
        var out = [[Float]](repeating: [Float](repeating: 0, count: frameCount), count: layout.channelCount)
        let anySolo = inputs.contains { $0.settings.soloed }
        for input in inputs {
            let audible = !input.settings.muted && (!anySolo || input.settings.soloed)
            guard audible else { continue }
            let gain = dbToGain(input.settings.gainDb)
            let gains = channelGains(role: input.role, layout: layout)
            for i in 0..<input.samples.count {
                let s = Double(input.samples[i]) * gain
                for c in 0..<layout.channelCount where gains[c] != 0 {
                    out[c][i] += Float(s * gains[c])
                }
            }
        }
        return PCMBuffer(channels: out, sampleRate: sampleRate)
    }
}

// MARK: - Per-clip audio settings (stored on S2Clip.audio)

/// Everything audio a clip can carry: type preset, EQ, compressor,
/// denoise, ducking participation, voice change, volume keyframes,
/// fades, and a per-clip gain. All optional — nil means "inherit the
/// role mix".
public struct ClipAudioSettings: Codable, Equatable {
    public var type: AudioType? = nil
    public var gainDb: Double = 0
    public var eq: EQSettings? = nil
    public var compressor: CompressorSettings? = nil
    public var denoise: AudioDenoiseSettings? = nil
    public var voice: VoiceSettings? = nil
    public var volumeEnvelope: VolumeEnvelope? = nil
    public var fades: FadeSettings? = nil
    /// When true this clip is the voice sidechain for ducking; when
    /// false it is ducked music. Nil = decide by role (dialogue /
    /// narration are voice).
    public var isVoiceForDucking: Bool? = nil

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decodeIfPresent(AudioType.self, forKey: .type)
        gainDb = min(30, max(-30, c.decodeOrDefault(Double.self, forKey: .gainDb, default: 0)))
        eq = try c.decodeIfPresent(EQSettings.self, forKey: .eq)
        compressor = try c.decodeIfPresent(CompressorSettings.self, forKey: .compressor)
        denoise = try c.decodeIfPresent(AudioDenoiseSettings.self, forKey: .denoise)
        voice = try c.decodeIfPresent(VoiceSettings.self, forKey: .voice)
        volumeEnvelope = try c.decodeIfPresent(VolumeEnvelope.self, forKey: .volumeEnvelope)
        fades = try c.decodeIfPresent(FadeSettings.self, forKey: .fades)
        isVoiceForDucking = try c.decodeIfPresent(Bool.self, forKey: .isVoiceForDucking)
    }

    /// Applies the clip chain to mono samples (EQ → compressor →
    /// voice → denoise → gain → volume keyframes → fades), in the
    /// order the export chain uses.
    public func apply(to samples: [Float], sampleRate: Double, clipDurationSeconds: Double) -> [Float] {
        var out = samples
        if let type { out = type.preset().apply(to: out, sampleRate: sampleRate) }
        if let eq { out = eq.apply(to: out, sampleRate: sampleRate) }
        if let compressor { out = compressor.apply(to: out, sampleRate: sampleRate) }
        if let voice { out = VoiceChanger.apply(out, sampleRate: sampleRate, settings: voice) }
        if let denoise { out = Denoiser.process(out, sampleRate: sampleRate, settings: denoise) }
        if gainDb != 0 {
            let g = dbToGain(gainDb)
            out = out.map { Float(Double($0) * g) }
        }
        if let volumeEnvelope { out = volumeEnvelope.apply(to: out, sampleRate: sampleRate) }
        if let fades { out = fades.apply(to: out, sampleRate: sampleRate) }
        return out
    }
}

/// Document-level audio mix: per-role settings + master bus + ducking.
public struct AudioMixSettings: Codable, Equatable {
    public var roles: [RoleMixSettings] = []
    public var master: MasterBusSettings = MasterBusSettings()
    public var ducking: DuckingSettings = DuckingSettings()
    public var normalizeToTarget: Bool = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        roles = c.decodeOrDefault([RoleMixSettings].self, forKey: .roles, default: [])
        master = c.decodeOrDefault(MasterBusSettings.self, forKey: .master, default: MasterBusSettings())
        ducking = c.decodeOrDefault(DuckingSettings.self, forKey: .ducking, default: DuckingSettings())
        normalizeToTarget = c.decodeOrDefault(Bool.self, forKey: .normalizeToTarget, default: true)
    }

    public func settings(for role: String) -> RoleMixSettings {
        roles.first { $0.role == role } ?? RoleMixSettings(role: role)
    }
}

// MARK: - Level meter

/// Peak + RMS level for one channel, in dBFS, with peak hold.
public struct LevelMeter {
    public static func levels(samples: [Float]) -> (peakDb: Double, rmsDb: Double) {
        (gainToDb(peakAmplitude(samples)), rmsDb(samples))
    }

    /// Per-role meter snapshot for the mixer panel (peak per channel).
    public static func roleLevels(stems: [String: PCMBuffer]) -> [String: (leftPeakDb: Double, rightPeakDb: Double)] {
        var out: [String: (Double, Double)] = [:]
        for (role, stem) in stems {
            out[role] = (
                gainToDb(peakAmplitude(stem.channel(0))),
                gainToDb(peakAmplitude(stem.channel(1))))
        }
        return out
    }
}

// MARK: - Voiceover recording (in-timeline, AVAudioEngine)

/// In-timeline voiceover: 3 s countdown, record into a take, multiple
/// takes land in audition slots on the narration role. Recording uses
/// AVAudioEngine input taps; on a machine with no microphone the start
/// fails cleanly with a readable error — real-mic recording needs a
/// real Mac and is marked as such in the test record.
public final class VoiceoverRecorder {
    public static let countdownSeconds = 3
    public var takes: [URL] = []
    public private(set) var isRecording = false

    private var engine: AVAudioEngine?
    private var outputFile: AVAudioFile?

    public init() {}

    /// Audio input device names (AVCapture). Empty on a headless runner
    /// — that is a fact, not an error.
    public static func availableInputNames() -> [String] {
        AVCaptureDevice.devices(for: .audio).map { $0.localizedName }
    }

    public static var hasInputDevice: Bool { !availableInputNames().isEmpty }

    /// Starts recording to `destination` (48 kHz mono WAV). Throws a
    /// readable error when there is no input or the engine cannot start.
    public func startRecording(to destination: URL) async throws {
        guard Self.hasInputDevice else { throw AudioError.noInputDevice }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw AudioError.inputStartFailed("input node reports no channels")
        }
        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forWriting: destination,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                ])
        } catch {
            throw AudioError.inputStartFailed("could not create take file: \(error.localizedDescription)")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            try? file.write(from: buffer)
        }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw AudioError.inputStartFailed(error.localizedDescription)
        }
        self.engine = engine
        self.outputFile = file
        isRecording = true
    }

    /// Stops recording and files the take into the audition slots.
    @discardableResult
    public func stopRecording() -> URL? {
        guard isRecording, let engine else { return nil }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRecording = false
        // The take URL is recovered from the file's URL.
        let url = outputFile?.url
        outputFile = nil
        self.engine = nil
        if let url { takes.append(url) }
        return url
    }
}

// MARK: - TTS voiceover (AVSpeechSynthesizer, system Chinese voice)

/// TTS voiceover via the system speech synthesizer (no cloud, no
/// model download). `speakToFile` renders offline with
/// `AVSpeechSynthesizer.write(_:toBufferCallback:)` and writes a WAV;
/// the narration track is then a normal timeline audio clip and mixes
/// through the same role bus as any other audio.
public enum TTSSynthesizer {
    public static let defaultLanguage = "zh-CN"

    public static func voice(for language: String = defaultLanguage) -> AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice(language: language)
    }

    /// Renders `text` to a 16-bit PCM WAV at `outputURL`. Throws when
    /// no voice is installed or the synthesizer produces no audio.
    /// Completion is detected by a 1.5 s quiet watchdog after the last
    /// buffer (the write callback has no explicit "done" signal).
    public static func speakToFile(text: String, language: String = defaultLanguage, outputURL: URL) async throws -> URL {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AudioError.invalidParameter("TTS text is empty")
        }
        guard let voice = voice(for: language) else {
            throw AudioError.ttsVoiceUnavailable(language: language)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        let synthesizer = AVSpeechSynthesizer()
        // Collect buffers on the synthesizer's callback queue.
        final class Collector: @unchecked Sendable {
            var samples: [Float] = []
            var sampleRate: Double = 0
            var lastArrival = Date()
            var lock = NSLock()
        }
        let collector = Collector()
        // write() must be called from the main thread on some OS versions.
        await MainActor.run {
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer,
                      let data = pcm.floatChannelData else { return }
                collector.lock.lock()
                defer { collector.lock.unlock() }
                if collector.sampleRate == 0 { collector.sampleRate = Double(pcm.format.sampleRate) }
                let frames = Int(pcm.frameLength)
                let channels = Int(pcm.format.channelCount)
                if channels == 1 {
                    collector.samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: frames))
                } else if channels >= 2 {
                    // Downmix to mono for the narration track.
                    for i in 0..<frames {
                        collector.samples.append((data[0][i] + data[1][i]) / 2)
                    }
                }
                collector.lastArrival = Date()
            }
        }
        // Watchdog: wait until 1.5 s pass with no new buffer (or 30 s max).
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
            collector.lock.lock()
            let quietFor = Date().timeIntervalSince(collector.lastArrival)
            let haveSamples = !collector.samples.isEmpty
            collector.lock.unlock()
            if haveSamples && quietFor > 1.5 { break }
        }
        collector.lock.lock()
        let samples = collector.samples
        let rate = collector.sampleRate > 0 ? collector.sampleRate : 22050
        collector.lock.unlock()
        guard !samples.isEmpty else { throw AudioError.ttsNoAudioProduced }
        try WAVWriter.write(mono: samples, sampleRate: rate, to: outputURL)
        return outputURL
    }
}

// MARK: - WAV read/write (PCM16, for TTS output and export tests)

public enum WAVWriter {
    public static func write(mono samples: [Float], sampleRate: Double, to url: URL) throws {
        var data = Data()
        func u32(_ v: UInt32) { data.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }
        func u16(_ v: UInt16) { data.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }
        let pcm = samples.map { s -> Int16 in
            let clamped = min(1, max(-1, Double(s)))
            return Int16((clamped * Double(Int16.max)).rounded())
        }
        let byteCount = pcm.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + byteCount))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate) * 2); u16(2); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(UInt32(byteCount))
        for s in pcm { u16(UInt16(bitPattern: s)) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

/// Decodes an audio file (any AVFoundation-readable format) to planar
/// float PCM at 48 kHz stereo — the export mixer's input format.
public enum PCMDecoder {
    public static func decode(url: URL, sampleRate: Double = 48000) async throws -> PCMBuffer {
        let asset = AVAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw AudioError.emptyBuffer
        }
        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        reader.add(output)
        guard reader.startReading() else {
            throw AudioError.inputStartFailed("could not start reading \(url.lastPathComponent)")
        }
        var left: [Float] = []
        var right: [Float] = []
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCVReturnSuccess,
                  let base = ptr else { continue }
            let count = length / MemoryLayout<Float>.size
            base.withMemoryRebound(to: Float.self, capacity: count) { rebound in
                for i in stride(from: 0, to: count, by: 2) {
                    left.append(rebound[i])
                    right.append(i + 1 < count ? rebound[i + 1] : rebound[i])
                }
            }
        }
        guard !left.isEmpty else { throw AudioError.emptyBuffer }
        return PCMBuffer(stereo: left, right: right, sampleRate: sampleRate)
    }
}
