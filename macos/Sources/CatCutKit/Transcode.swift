import AVFoundation
import Foundation

// MARK: - Transcode

public enum TranscodePreset {
    /// H.264/AAC MP4 at highest quality — the general "make it editable" path.
    case editableMP4
    /// ProRes 422 in MOV — optimized media for grading / keying (S1: only
    /// when the source is already ProRes-family or the user picks it).
    case optimizedProRes
}

public enum TranscodeEvent {
    case progress(Double)
    case done(URL)
}

public enum TranscodeError: Error, LocalizedError {
    case failed(reason: String)
    case noOutput

    public var errorDescription: String? {
        switch self {
        case .failed(let reason):
            return "Transcode failed: \(reason)"
        case .noOutput:
            return "Transcode finished without producing a file."
        }
    }
}

/// One-click transcode out of an import failure. Uses AVAssetExportSession
/// only — so it can fix files AVFoundation can read (wrong codec/profile/
/// bit depth) but NOT containers AVFoundation cannot demux (MKV/WebM/AVI:
/// see the codec matrix doc; that gap is the documented FFmpeg boundary).
public enum Transcoder {
    public static func transcodeToEditable(
        url: URL,
        destination: URL,
        preset: TranscodePreset = .editableMP4
    ) async throws -> URL {
        for try await event in transcodeWithProgress(url: url, destination: destination, preset: preset) {
            if case .done(let out) = event {
                return out
            }
        }
        throw TranscodeError.noOutput
    }

    public static func transcodeWithProgress(
        url: URL,
        destination: URL,
        preset: TranscodePreset = .editableMP4
    ) -> AsyncThrowingStream<TranscodeEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await runTranscode(url: url, destination: destination, preset: preset) { progress in
                        continuation.yield(.progress(progress))
                    }
                    continuation.yield(.done(destination))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    /// Transcodes, then re-imports the result through MediaImporter.
    /// The returned item records `transcodedFrom` = the original path.
    public static func transcodeAndImport(
        url: URL,
        destination: URL,
        preset: TranscodePreset = .editableMP4
    ) async throws -> (item: MediaItem, probe: ProbeResult) {
        let out = try await transcodeToEditable(url: url, destination: destination, preset: preset)
        var (item, probe) = try await MediaImporter.importFile(url: out)
        item.transcodedFrom = url.path
        return (item, probe)
    }

    private static func runTranscode(
        url: URL,
        destination: URL,
        preset: TranscodePreset,
        progress: @escaping (Double) -> Void
    ) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ImportFailure.fileNotFound(path: url.path)
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        let asset = AVAsset(url: url)
        let presetName: String
        let outputFileType: AVFileType
        switch preset {
        case .editableMP4:
            presetName = AVAssetExportPresetHighestQuality
            outputFileType = .mp4
        case .optimizedProRes:
            // No AVAssetExportPresetAppleProRes422 constant in this SDK;
            // use the preset's string value. Session creation returns nil
            // if the preset is unavailable, which surfaces as a clear error.
            presetName = "com.apple.propres-422"
            outputFileType = .mov
        }
        // Note: this SDK has no AVAssetExportSession(asset:presetName:outputFileType:)
        // initializer; use the failable 2-argument init and set outputFileType.
        guard let session = AVAssetExportSession(asset: asset, presetName: presetName) else {
            throw TranscodeError.failed(reason: "Could not create export session for preset \(presetName)")
        }
        session.outputURL = destination
        session.outputFileType = outputFileType
        // Classic completion-handler export; the polling loop below watches
        // session.status (thread-safe) for completion / failure / cancel.
        session.exportAsynchronously {}
        // Hard deadline: a stalled export session must fail loudly instead
        // of hanging the caller (and CI) forever.
        let exportDeadline = Date().addingTimeInterval(120)
        do {
            var done = false
            while !done {
                try Task.checkCancellation()
                if Date() > exportDeadline {
                    throw TranscodeError.failed(reason: "Export timed out after 120 seconds")
                }
                switch session.status {
                case .completed:
                    done = true
                case .failed:
                    throw session.error
                        ?? TranscodeError.failed(reason: "Export failed for unknown reasons")
                case .cancelled:
                    throw CancellationError()
                default:
                    progress(Double(session.progress))
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            progress(1.0)
        } catch is CancellationError {
            session.cancelExport()
            try? FileManager.default.removeItem(at: destination)
            throw CancellationError()
        } catch {
            session.cancelExport()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}
