import AVFoundation
import CoreMedia
import Foundation

// MARK: - Waveform peaks

/// Peak-amplitude waveform for a media file: `bucketCount` values in 0...1.
/// An audio-less item yields an empty array (a note, not an error).
public enum WaveformGenerator {
    public static func peaks(for url: URL, bucketCount: Int = 100) async -> [Float] {
        let asset = AVAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else {
            return []
        }
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            return []
        }
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        reader.add(output)
        guard reader.startReading() else {
            return []
        }
        var samples: [Int16] = []
        samples.reserveCapacity(44100 * 4)
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                continue
            }
            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                totalLengthOut: &length, dataPointerOut: &dataPointer)
            guard status == kCVReturnSuccess, let ptr = dataPointer else {
                continue
            }
            let count = length / MemoryLayout<Int16>.size
            ptr.withMemoryRebound(to: Int16.self, capacity: count) { rebound in
                samples.append(contentsOf: UnsafeBufferPointer(start: rebound, count: count))
            }
        }
        guard !samples.isEmpty, bucketCount > 0 else {
            return []
        }
        // Cap work for very long files: stride-sample to at most ~100s of audio.
        let maxSamples = 4_410_000
        let stride = max(1, samples.count / maxSamples)
        let sampledCount = (samples.count + stride - 1) / stride
        var peaks = [Float](repeating: 0, count: bucketCount)
        let bucketSize = max(1, sampledCount / bucketCount)
        for bucket in 0..<bucketCount {
            let start = bucket * bucketSize
            let end = min(sampledCount, start + bucketSize)
            guard start < end else {
                peaks[bucket] = 0
                continue
            }
            var maxAbs: Int32 = 0
            var i = start
            while i < end {
                let value = abs(Int32(samples[i * stride]))
                if value > maxAbs {
                    maxAbs = value
                }
                i += 1
            }
            peaks[bucket] = Float(maxAbs) / Float(Int16.max)
        }
        return peaks
    }
}
