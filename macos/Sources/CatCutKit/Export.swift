import AVFoundation
import CoreImage
import Combine
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import SwiftUI
import VideoToolbox

// MARK: - Export (S4)
//
// Presets (Douyin / Channels / Bilibili / horizontal 1080p/4K/8K,
// H.264/H.265/ProRes, MP4/MOV, four bitrate tiers), the export dialog
// model, mutually-exclusive video-only / audio-only / subtitle-only
// switches, the batch queue, custom preset management (JSON), HDR
// (H.265 + PQ + 10-bit, labelled pseudo-HDR), hardware-encode-first
// with a software-fallback note, MP4 chapter muxing (real box-level
// injection — S2 only wrote the ffmetadata text) and Spherical V2
// metadata injection that survives muxing. The writer is AVAssetWriter
// (VideoToolbox underneath); frames come from the shared S2 render
// path and audio from the S4 DSP mixer, so preview and export agree.

public enum ExportError: Error, LocalizedError {
    case invalidPreset(String)
    case invalidBitrate(String)
    case invalidOutput(String)
    case noTimelineContent
    case exportFailed(String)
    /// Transient: a writer input never became ready (writer stays
    /// .writing, no error) — the virtualised runner's software encoder
    /// intermittently stalls this way. Retryable with a fresh writer.
    case encoderNotReady(String)
    case cancelled
    case chapterInjectionFailed(String)
    case sphericalInjectionFailed(String)
    case presetNameCollision(String)
    case presetNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPreset(let m): return "Invalid export preset: \(m)."
        case .invalidBitrate(let m): return "Invalid bitrate: \(m)."
        case .invalidOutput(let m): return "Invalid export output: \(m)."
        case .noTimelineContent: return "Nothing to export: the timeline has no clips."
        case .exportFailed(let m): return "Export failed: \(m)."
        case .encoderNotReady(let m): return "Encoder not ready: \(m)."
        case .cancelled: return "Export was cancelled."
        case .chapterInjectionFailed(let m): return "Chapter muxing failed: \(m)."
        case .sphericalInjectionFailed(let m): return "Spherical metadata injection failed: \(m)."
        case .presetNameCollision(let n): return "A preset named “\(n)” already exists."
        case .presetNotFound(let n): return "No export preset named “\(n)”."
        }
    }
}

public enum ExportCodec: String, Codable, CaseIterable, Hashable {
    case h264, hevc, proRes

    public var avCodec: AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return .hevc
        case .proRes: return .proRes422
        }
    }

    public var displayName: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "H.265 (HEVC)"
        case .proRes: return "ProRes 422"
        }
    }
}

public enum ExportContainer: String, Codable, Hashable {
    case mp4, mov

    public var fileType: AVFileType {
        switch self {
        case .mp4: return .mp4
        case .mov: return .mov
        }
    }

    public var fileExtension: String {
        switch self {
        case .mp4: return "mp4"
        case .mov: return "mov"
        }
    }
}

/// Bitrate tiers: low / recommended / high are fractions of a
/// resolution-derived baseline; custom is an explicit bitrate.
public enum BitrateTier: Codable, Equatable, Hashable {
    case low, recommended, high
    case custom(bitsPerSecond: Int)

    public var displayName: String {
        switch self {
        case .low: return "Lower"
        case .recommended: return "Recommended"
        case .high: return "Higher"
        case .custom: return "Custom"
        }
    }

    /// Baseline bitrate for a resolution (H.264-equivalent ladder).
    public static func baselineBitsPerSecond(width: Int, height: Int, frameRate: Double) -> Int {
        let pixels = Double(width * height)
        // ≈0.15 bits per pixel per frame at 30 fps, scaled by fps.
        return Int((pixels * 0.15 * frameRate / 30.0).rounded())
    }

    public func bitsPerSecond(width: Int, height: Int, frameRate: Double) throws -> Int {
        let base = Self.baselineBitsPerSecond(width: width, height: height, frameRate: frameRate)
        switch self {
        case .low: return max(200_000, base / 2)
        case .recommended: return base
        case .high: return base * 2
        case .custom(let bps):
            guard bps >= 100_000, bps <= 500_000_000 else {
                throw ExportError.invalidBitrate("custom bitrate \(bps) bps is outside 100 kbps…500 Mbps")
            }
            return bps
        }
    }
}

/// One export preset. `isPseudoHDR` is set only on the HDR preset and
/// is surfaced in the UI: the dynamic range does not increase, the
/// file is just tagged PQ/BT.2020 10-bit.
public struct ExportPreset: Codable, Equatable, Hashable {
    public var id: String
    public var name: String
    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var codec: ExportCodec
    public var container: ExportContainer
    public var bitrateTier: BitrateTier
    public var isHDR: Bool
    public var isPseudoHDR: Bool

    public init(id: String, name: String, width: Int, height: Int, frameRate: Double, codec: ExportCodec, container: ExportContainer, bitrateTier: BitrateTier, isHDR: Bool = false, isPseudoHDR: Bool = false) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.codec = codec
        self.container = container
        self.bitrateTier = bitrateTier
        self.isHDR = isHDR
        self.isPseudoHDR = isPseudoHDR
    }

    public func validate() throws {
        guard width > 0, width <= 7680 else { throw ExportError.invalidPreset("width \(width) is outside 1…7680") }
        guard height > 0, height <= 4320 else { throw ExportError.invalidPreset("height \(height) is outside 1…4320") }
        guard frameRate >= 1, frameRate <= 120 else { throw ExportError.invalidPreset("frame rate \(frameRate) is outside 1…120 fps") }
        guard !name.isEmpty else { throw ExportError.invalidPreset("preset name is empty") }
        _ = try bitrateTier.bitsPerSecond(width: width, height: height, frameRate: frameRate)
    }

    public var aspectLabel: String { "\(width):\(height)" }

    // MARK: Built-ins

    public static let douyin = ExportPreset(
        id: "douyin-9x16", name: "Douyin 9:16", width: 1080, height: 1920,
        frameRate: 30, codec: .h264, container: .mp4, bitrateTier: .recommended)
    public static let channels = ExportPreset(
        id: "channels-9x16", name: "Channels 9:16", width: 1080, height: 1920,
        frameRate: 30, codec: .h264, container: .mp4, bitrateTier: .recommended)
    public static let bilibili = ExportPreset(
        id: "bilibili-16x9", name: "Bilibili 16:9", width: 1920, height: 1080,
        frameRate: 30, codec: .h264, container: .mp4, bitrateTier: .recommended)
    public static let horizontal1080p = ExportPreset(
        id: "horizontal-1080p", name: "Horizontal 1080p", width: 1920, height: 1080,
        frameRate: 30, codec: .h264, container: .mp4, bitrateTier: .recommended)
    public static let horizontal4K = ExportPreset(
        id: "horizontal-4k", name: "Horizontal 4K", width: 3840, height: 2160,
        frameRate: 30, codec: .hevc, container: .mp4, bitrateTier: .recommended)
    public static let horizontal8K = ExportPreset(
        id: "horizontal-8k", name: "Horizontal 8K", width: 7680, height: 4320,
        frameRate: 30, codec: .hevc, container: .mp4, bitrateTier: .recommended)
    /// HDR preset: H.265 + PQ + 10-bit. Pseudo-HDR — the tag does not
    /// add dynamic range to SDR sources; the dialog says so.
    public static let hdr4K = ExportPreset(
        id: "hdr-4k", name: "HDR 4K (pseudo-HDR)", width: 3840, height: 2160,
        frameRate: 30, codec: .hevc, container: .mp4, bitrateTier: .recommended,
        isHDR: true, isPseudoHDR: true)

    public static let builtIns: [ExportPreset] = [
        douyin, channels, bilibili, horizontal1080p, horizontal4K, horizontal8K, hdr4K,
    ]

    public static func builtIn(id: String) -> ExportPreset? {
        builtIns.first { $0.id == id }
    }
}

/// Export mode: the three switches are mutually exclusive by
/// construction — an enum, not three booleans that can contradict.
public enum ExportMode: String, Codable {
    case normal
    case videoOnly
    case audioOnly
    case subtitleOnly
}

public struct ExportSettings: Codable, Equatable {
    public var preset: ExportPreset
    public var bitrateTier: BitrateTier
    public var outputURL: URL
    public var mode: ExportMode
    public var includeChapters: Bool
    public var includeSpherical: Bool
    public var subtitleMode: SubtitleOutputMode
    public var sidecarFormat: SidecarFormat
    public var normalizeLoudness: Bool
    public var loudnessTargetLufs: Double
    /// S8 §1.7-5: interpolate to this frame rate at export (nil = off).
    public var interpolationTargetFps: Double?
    /// S8 §1.7-6: upscale at export (nil = off).
    public var upscale: ExportUpscaleOptions?

    public init(
        preset: ExportPreset,
        bitrateTier: BitrateTier? = nil,
        outputURL: URL,
        mode: ExportMode = .normal,
        includeChapters: Bool = true,
        includeSpherical: Bool = false,
        subtitleMode: SubtitleOutputMode = .sidecar,
        sidecarFormat: SidecarFormat = .srt,
        normalizeLoudness: Bool = true,
        loudnessTargetLufs: Double = -16,
        interpolationTargetFps: Double? = nil,
        upscale: ExportUpscaleOptions? = nil
    ) {
        self.preset = preset
        self.bitrateTier = bitrateTier ?? preset.bitrateTier
        self.outputURL = outputURL
        self.mode = mode
        self.includeChapters = includeChapters
        self.includeSpherical = includeSpherical
        self.subtitleMode = subtitleMode
        self.sidecarFormat = sidecarFormat
        self.normalizeLoudness = normalizeLoudness
        self.loudnessTargetLufs = loudnessTargetLufs
        self.interpolationTargetFps = interpolationTargetFps
        self.upscale = upscale
    }

    public func validate() throws {
        try preset.validate()
        _ = try bitrateTier.bitsPerSecond(width: preset.width, height: preset.height, frameRate: preset.frameRate)
        if let targetFps = interpolationTargetFps {
            try ExportInterpolationPlan.validate(targetFps: targetFps, sourceFps: preset.frameRate)
        }
        try upscale?.validate()
        guard outputURL.pathExtension.lowercased() == preset.container.fileExtension
            || mode == .audioOnly || mode == .subtitleOnly else {
            throw ExportError.invalidOutput("output extension must be .\(preset.container.fileExtension) for this preset")
        }
    }
}

// MARK: - Hardware encode probe (VideoToolbox)

public enum EncoderKind: String, Equatable {
    case hardware, software
}

/// Probes whether a hardware encoder exists for the codec by creating
/// a VTCompressionSession that REQUIRES hardware. The export uses
/// AVAssetWriter (VideoToolbox underneath) and records which path it
/// took; when hardware is missing the export still runs and the
/// report says "software fallback".
public enum VideoToolboxCapabilities {
    public static func hardwareEncoderAvailable(codec: ExportCodec) -> Bool {
        let codecType: CMVideoCodecType
        switch codec {
        case .h264: codecType = kCMVideoCodecType_H264
        case .hevc: codecType = kCMVideoCodecType_HEVC
        case .proRes: codecType = kCMVideoCodecType_AppleProRes422
        }
        var session: VTCompressionSession?
        let spec: [String: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 1920, height: 1080,
            codecType: codecType,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session)
        if status == noErr, let session {
            VTCompressionSessionInvalidate(session)
            return true
        }
        return false
    }
}

// MARK: - Custom preset management (JSON)

/// Custom export presets, stored as one JSON file per preset in a
/// directory. Built-in names/ids cannot be shadowed; bad JSON is
/// rejected on load, never silently skipped.
public enum CustomPresetStore {
    public static func save(_ preset: ExportPreset, to directory: URL) throws {
        guard ExportPreset.builtIn(id: preset.id) == nil else {
            throw ExportError.presetNameCollision(preset.id)
        }
        guard !ExportPreset.builtIns.contains(where: { $0.name == preset.name }) else {
            throw ExportError.presetNameCollision(preset.name)
        }
        try preset.validate()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(preset.id).json")
        if FileManager.default.fileExists(atPath: url.path) {
            throw ExportError.presetNameCollision(preset.id)
        }
        let data = try JSONEncoder().encode(preset)
        try data.write(to: url, options: .atomic)
    }

    public static func loadAll(from directory: URL) throws -> [ExportPreset] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        var out: [ExportPreset] = []
        for url in urls {
            let data = try Data(contentsOf: url)
            let preset = try JSONDecoder().decode(ExportPreset.self, from: data)
            try preset.validate()
            out.append(preset)
        }
        return out.sorted { $0.name < $1.name }
    }

    public static func delete(id: String, from directory: URL) throws {
        let url = directory.appendingPathComponent("\(id).json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ExportError.presetNotFound(id)
        }
        try FileManager.default.removeItem(at: url)
    }

    /// Shareable JSON for one preset (paste it, send it, import it).
    public static func shareJSON(_ preset: ExportPreset) throws -> String {
        let data = try JSONEncoder().encode(preset)
        return String(decoding: data, as: UTF8.self)
    }

    public static func importJSON(_ json: String) throws -> ExportPreset {
        guard let data = json.data(using: .utf8) else {
            throw ExportError.invalidPreset("preset JSON is not UTF-8")
        }
        let preset = try JSONDecoder().decode(ExportPreset.self, from: data)
        try preset.validate()
        return preset
    }
}

// MARK: - Batch export queue

public enum ExportQueueItemStatus: Equatable {
    case pending
    case running(progress: Double)
    case done
    case failed(String)
}

public struct ExportQueueItem: Equatable {
    public var id: UUID = UUID()
    public var name: String
    public var settings: ExportSettings
    public var status: ExportQueueItemStatus = .pending

    public init(name: String, settings: ExportSettings) {
        self.name = name
        self.settings = settings
    }
}

/// Batch queue: add/remove/reorder, run one by one. A failure in the
/// middle is recorded on that item and does NOT block the rest.
public final class ExportQueue {
    public private(set) var items: [ExportQueueItem] = []

    public init() {}

    public func add(_ item: ExportQueueItem) { items.append(item) }

    public func remove(id: UUID) { items.removeAll { $0.id == id } }

    public func move(id: UUID, to index: Int) {
        guard let from = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: from)
        items.insert(item, at: min(max(0, index), items.count))
    }

    /// Runs every pending item in order with `runner`. Each item's
    /// status is updated in place; failures are caught per item.
    public func runAll(runner: (ExportSettings) async throws -> Void) async {
        for index in items.indices {
            guard items[index].status == .pending else { continue }
            items[index].status = .running(progress: 0)
            do {
                try await runner(items[index].settings)
                items[index].status = .done
            } catch is CancellationError {
                items[index].status = .failed("cancelled")
                return
            } catch {
                items[index].status = .failed(error.localizedDescription)
                continue
            }
        }
    }

    public var doneCount: Int { items.filter { if case .done = $0.status { return true }; return false }.count }
    public var failedCount: Int { items.filter { if case .failed = $0.status { return true }; return false }.count }
}

// MARK: - Export dialog view model (headless-testable)

/// The export dialog's state: preset/bitrate/output path/progress/
/// cancel/readable errors. The dialog is non-modal since S7: Export
/// starts a BackgroundExportManager job and closes at once.
public final class ExportViewModel: ObservableObject {
    @Published public var preset: ExportPreset = .bilibili
    @Published public var bitrateTier: BitrateTier = .recommended
    @Published public var outputURL: URL = FileManager.default.temporaryDirectory.appendingPathComponent("CatCut-export.mp4")
    @Published public var mode: ExportMode = .normal
    @Published public var includeChapters: Bool = true
    @Published public var includeSpherical: Bool = false
    /// S8: dialog-held interpolation target (nil = off) and upscale option.
    @Published public var interpolationTargetFps: Double? = nil
    @Published public var upscale: ExportUpscaleOptions? = nil
    @Published public var progress: Double = 0
    @Published public var isExporting: Bool = false
    @Published public var errorMessage: String? = nil
    @Published public var lastReport: ExportReport? = nil
    @Published public var customPresets: [ExportPreset] = []

    public init() {}

    public var settings: ExportSettings {
        ExportSettings(
            preset: preset, bitrateTier: bitrateTier, outputURL: outputURL,
            mode: mode, includeChapters: includeChapters, includeSpherical: includeSpherical,
            interpolationTargetFps: interpolationTargetFps, upscale: upscale)
    }

    // MARK: S9d — frame-enhancement toggles (dialog bindings)

    /// Frame rates the dialog offers for interpolation (30/60/120),
    /// limited to rates above the preset's own frame rate:
    /// interpolating to at-or-below the source rate emits no new
    /// frames and fails validation.
    public var availableInterpolationTargets: [Double] {
        [30, 60, 120].filter { $0 > preset.frameRate }
    }

    /// Default target when the interpolation toggle is switched on.
    public var defaultInterpolationTarget: Double? {
        availableInterpolationTargets.first
    }

    /// Toggle binding for the dialog: on picks the default target
    /// (60 fps on a 30 fps preset); off clears the target (nil).
    /// A preset already at 120 fps offers no target, so switching on
    /// is a no-op there and the dialog disables the toggle.
    public var interpolationEnabled: Bool {
        get { interpolationTargetFps != nil }
        set {
            if newValue {
                if interpolationTargetFps == nil {
                    interpolationTargetFps = defaultInterpolationTarget
                }
            } else {
                interpolationTargetFps = nil
            }
        }
    }

    /// Upscale factors the dialog offers (2x/3x/4x).
    public static let upscaleScaleOptions: [Double] = [2, 3, 4]

    /// Toggle binding for the dialog: on picks 2x Lanczos; off
    /// clears the option (nil).
    public var upscaleEnabled: Bool {
        get { upscale != nil }
        set {
            if newValue {
                if upscale == nil { upscale = ExportUpscaleOptions(scale: 2, mode: .lanczos) }
            } else {
                upscale = nil
            }
        }
    }

    /// Scale picker binding (keeps the current mode; defaults to 2x
    /// Lanczos when upscale was off).
    public var upscaleScale: Double {
        get { upscale?.scale ?? 2 }
        set {
            var options = upscale ?? ExportUpscaleOptions(scale: 2, mode: .lanczos)
            options.scale = newValue
            upscale = options
        }
    }

    /// Mode picker binding (keeps the current scale; defaults to 2x
    /// Lanczos when upscale was off). AI mode has no bundled model:
    /// the exporter refuses it up front with
    /// `AIAutomationError.upscaleModelNotAvailable` instead of
    /// substituting Lanczos (see ExportUpscaler).
    public var upscaleMode: ExportUpscaleMode {
        get { upscale?.mode ?? .lanczos }
        set {
            var options = upscale ?? ExportUpscaleOptions(scale: 2, mode: .lanczos)
            options.mode = newValue
            upscale = options
        }
    }

    public func validate() -> String? {
        do {
            try settings.validate()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func loadCustomPresets(from directory: URL) {
        customPresets = (try? CustomPresetStore.loadAll(from: directory)) ?? []
    }

    public func saveCurrentAsCustom(name: String, id: String, to directory: URL) -> String? {
        var preset = self.preset
        preset.name = name
        preset.id = id
        preset.bitrateTier = bitrateTier
        do {
            try CustomPresetStore.save(preset, to: directory)
            loadCustomPresets(from: directory)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

// MARK: - Export dialog: frame-enhancement section (S9d)
//
// The interpolation + upscale toggles for the export dialog. The
// dialog itself (`ExportDialogView`) lives in AudioPanels.swift, so
// it renders this section with one line —
// `ExportFrameEnhancementOptionsView(model: model)` — placed after
// the Spherical toggle. Everything the toggles bind to already
// exists on `ExportViewModel` (interpolationTargetFps / upscale) and
// flows into `ExportSettings` via `model.settings`, which the
// background export hands to `Exporter.export`; the interpolation
// and upscale export paths themselves were wired in S8, so these
// toggles only switch them on. When on, the Exporter uses the
// interpolated frame loop and the upscaled writer size; when off
// (nil), the export is byte-identical to before.

public struct ExportFrameEnhancementOptionsView: View {
    @ObservedObject var model: ExportViewModel

    public init(model: ExportViewModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(
                "Interpolate frames to a higher frame rate",
                isOn: Binding(
                    get: { model.interpolationEnabled },
                    set: { model.interpolationEnabled = $0 }))
                .disabled(model.availableInterpolationTargets.isEmpty)
            if model.interpolationEnabled {
                Picker(
                    "Target frame rate",
                    selection: Binding(
                        get: { model.interpolationTargetFps ?? model.defaultInterpolationTarget ?? 60 },
                        set: { model.interpolationTargetFps = $0 })) {
                    ForEach(model.availableInterpolationTargets, id: \.self) { fps in
                        Text("\(Int(fps)) fps").tag(fps)
                    }
                }
                .pickerStyle(.segmented)
                Text("Motion-compensated blending. The frame count changes; duration and audio do not.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle(
                "Upscale at export",
                isOn: Binding(
                    get: { model.upscaleEnabled },
                    set: { model.upscaleEnabled = $0 }))
            if model.upscaleEnabled {
                Picker(
                    "Scale",
                    selection: Binding(
                        get: { model.upscaleScale },
                        set: { model.upscaleScale = $0 })) {
                    ForEach(ExportViewModel.upscaleScaleOptions, id: \.self) { scale in
                        Text("\(Int(scale))x").tag(scale)
                    }
                }
                .pickerStyle(.segmented)
                Picker(
                    "Mode",
                    selection: Binding(
                        get: { model.upscaleMode },
                        set: { model.upscaleMode = $0 })) {
                    Text("Lanczos").tag(ExportUpscaleMode.lanczos)
                    Text("AI").tag(ExportUpscaleMode.ai)
                }
                .pickerStyle(.segmented)
                if model.upscaleMode == .ai {
                    Text("AI upscale uses the bundled super-resolution model (4×, runs on device).")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Lanczos resampling: high-quality, not AI super-resolution.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - MP4 box editor (chapters + Spherical V2)
//
// AVFoundation cannot write MP4 chapters or Spherical V2 metadata, so
// S4 does it at the box level after AVAssetWriter finishes:
//  * Chapters: a QuickTime chapter text track (sample entry 'text',
//    one sample per chapter) + a `tref/chap` reference from the video
//    track — the mechanism Final Cut Pro uses. ffprobe and
//    AVAsset.chapterMetadataGroups both read this form.
//  * Spherical V2: the 106-byte `sv3d` box (built by S3) appended
//    inside the video sample entry, with every ancestor box size
//    updated — the form ffprobe reports as "Spherical Mapping".
// Chunk offsets (stco/co64) are patched whenever a moov edit shifts
// the mdat that follows it. `readChapters` / `sphericalPresent` are
// the read-back side (the ffprobe-equivalent check used by tests).

public enum MP4BoxEditor {
    public struct Box {
        public var offset: Int
        public var size: Int
        public var type: String
        public var headerSize: Int
        public var payloadOffset: Int { offset + headerSize }
        public var end: Int { offset + size }
    }

    public struct Chapter: Equatable {
        public var startSeconds: Double
        public var endSeconds: Double
        public var title: String
    }

    // MARK: Byte helpers (big-endian, MP4 order)

    static func be32(_ v: UInt32) -> Data {
        Data([UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    static func be16(_ v: UInt16) -> Data {
        Data([UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    static func be64(_ v: UInt64) -> Data {
        var out = Data()
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((v >> shift) & 0xFF))
        }
        return out
    }

    static func box(type: String, payload: Data) -> Data {
        var out = be32(UInt32(payload.count + 8))
        out.append(contentsOf: Array(type.utf8))
        out.append(payload)
        return out
    }

    static func readU32(_ data: Data, at offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        return data[offset..<offset + 4].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    static func readU16(_ data: Data, at offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        return data[offset..<offset + 2].reduce(0) { ($0 << 8) | UInt16($1) }
    }

    // MARK: Parsing

    /// Parses the boxes directly inside `range` of `data`.
    public static func parseBoxes(in data: Data, range: Range<Int>) -> [Box] {
        var boxes: [Box] = []
        var offset = range.lowerBound
        while offset + 8 <= range.upperBound, offset + 8 <= data.count {
            var size = Int(readU32(data, at: offset))
            var headerSize = 8
            let typeData = data[(offset + 4)..<min(offset + 8, data.count)]
            guard let type = String(bytes: typeData, encoding: .ascii), type.count == 4 else { break }
            if size == 1 {
                // 64-bit largesize.
                guard offset + 16 <= data.count else { break }
                var large: UInt64 = 0
                for i in 0..<8 { large = (large << 8) | UInt64(data[offset + 8 + i]) }
                size = Int(large)
                headerSize = 16
            } else if size == 0 {
                size = range.upperBound - offset
            }
            guard size >= headerSize, offset + size <= range.upperBound + 8 else { break }
            boxes.append(Box(offset: offset, size: size, type: type, headerSize: headerSize))
            offset += size
        }
        return boxes
    }

    static func children(of box: Box, in data: Data) -> [Box] {
        parseBoxes(in: data, range: box.payloadOffset..<min(box.end, data.count))
    }

    static func findChild(_ type: String, in box: Box, data: Data) -> Box? {
        children(of: box, in: data).first { $0.type == type }
    }

    /// Sample entries of an `stsd` box. The stsd payload starts with
    /// 4 bytes version/flags + 4 bytes entry_count — parsing children
    /// from the payload start (as `children(of:)` does) reads those 8
    /// bytes as a bogus box spanning the whole payload, so the "entry"
    /// found was never the real avc1 entry: sv3d landed after avc1
    /// instead of inside it, and the size patch corrupted the stsd
    /// header (that is why S4c's spherical test saw no sv3d and a
    /// 0x0 probe). Entries live after the 8-byte header.
    static func sampleEntries(in stsd: Box, data: Data) -> [Box] {
        let start = stsd.payloadOffset + 8
        guard start + 8 <= stsd.end else { return [] }
        return parseBoxes(in: data, range: start..<min(stsd.end, data.count))
    }

    /// Recursively collects every box of the given types under `box`.
    static func collect(_ types: Set<String>, under box: Box, in data: Data, into out: inout [Box]) {
        for child in children(of: box, in: data) {
            if types.contains(child.type) { out.append(child) }
            // Container boxes worth descending into.
            if ["moov", "trak", "mdia", "minf", "stbl", "edts", "dinf", "udta"].contains(child.type) {
                collect(types, under: child, in: data, into: &out)
            }
        }
    }

    // MARK: Movie info

    struct MovieInfo {
        var moov: Box
        var timescale: UInt32
        var duration: UInt64
        var videoTrack: Box
        var videoTrackID: UInt32
        var maxTrackID: UInt32
        var trackIDs: [UInt32]
    }

    static func movieInfo(data: Data) throws -> MovieInfo {
        let top = parseBoxes(in: data, range: 0..<data.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else {
            throw ExportError.chapterInjectionFailed("no moov box in file")
        }
        guard let mvhd = findChild("mvhd", in: moov, data: data) else {
            throw ExportError.chapterInjectionFailed("no mvhd box in file")
        }
        let version = data[mvhd.payloadOffset]
        let timescale: UInt32
        let duration: UInt64
        if version == 1 {
            timescale = readU32(data, at: mvhd.payloadOffset + 20)
            var d: UInt64 = 0
            for i in 0..<8 { d = (d << 8) | UInt64(data[mvhd.payloadOffset + 24 + i]) }
            duration = d
        } else {
            timescale = readU32(data, at: mvhd.payloadOffset + 12)
            duration = UInt64(readU32(data, at: mvhd.payloadOffset + 16))
        }
        var videoTrack: Box? = nil
        var videoTrackID: UInt32 = 0
        var maxID: UInt32 = 0
        var ids: [UInt32] = []
        for trak in children(of: moov, in: data).filter({ $0.type == "trak" }) {
            guard let tkhd = findChild("tkhd", in: trak, data: data),
                  let mdia = findChild("mdia", in: trak, data: data),
                  let hdlr = findChild("hdlr", in: mdia, data: data) else { continue }
            let trackID = readU32(data, at: tkhd.payloadOffset + 12)
            ids.append(trackID)
            maxID = max(maxID, trackID)
            let handler = String(bytes: data[(hdlr.payloadOffset + 8)..<min(hdlr.payloadOffset + 12, data.count)], encoding: .ascii) ?? ""
            if handler == "vide" {
                videoTrack = trak
                videoTrackID = trackID
            }
        }
        guard let videoTrack else {
            // Diagnostic detail: the chapter test hit this on a factory
            // file that AVFoundation reads fine, so report exactly what
            // the parser saw instead of a bare "no video track".
            let topTypes = parseBoxes(in: data, range: 0..<data.count).map { $0.type }
            let moovChildren = children(of: moov, in: data).map { $0.type }
            var trakInfo: [String] = []
            for trak in children(of: moov, in: data).filter({ $0.type == "trak" }) {
                let hasTkhd = findChild("tkhd", in: trak, data: data) != nil
                let mdia = findChild("mdia", in: trak, data: data)
                let hdlr = mdia.flatMap { findChild("hdlr", in: $0, data: data) }
                let handler = hdlr.map {
                    String(bytes: data[($0.payloadOffset + 8)..<min($0.payloadOffset + 12, data.count)], encoding: .ascii) ?? "?"
                } ?? "?"
                trakInfo.append("tkhd=\(hasTkhd) mdia=\(mdia != nil) hdlr=\(hdlr != nil) handler=\(handler)")
            }
            throw ExportError.chapterInjectionFailed(
                "no video track in file; top=\(topTypes) moovChildren=\(moovChildren) traks=[\(trakInfo.joined(separator: "; "))]")
        }
        return MovieInfo(
            moov: moov, timescale: timescale, duration: duration,
            videoTrack: videoTrack, videoTrackID: videoTrackID,
            maxTrackID: maxID, trackIDs: ids)
    }

    // MARK: Chapter injection

    /// Injects chapters (one per marker) into the MP4 at `url`.
    /// Markers are (time, title); the last chapter runs to the movie end.
    public static func injectChapters(url: URL, markers: [(timeSeconds: Double, title: String)]) throws {
        guard !markers.isEmpty else { return }
        let data = try Data(contentsOf: url)
        let info = try movieInfo(data: data)
        let timescale = max(1, info.timescale)
        let movieDurationSeconds = Double(info.duration) / Double(timescale)
        let sorted = markers.sorted { $0.timeSeconds < $1.timeSeconds }
        let newTrackID = info.maxTrackID + 1

        // Text samples: u16 length + UTF-8 title + an 'encd' box, one
        // per chapter. This is the layout ffmpeg writes (verified against
        // a reference file it produced) and the one AVFoundation
        // recognises; bare u16+title was not enough.
        var sampleBytes = Data()
        var sampleSizes: [Int] = []
        for marker in sorted {
            let title = marker.title.data(using: .utf8) ?? Data()
            sampleBytes.append(be16(UInt16(min(0xFFFF, title.count))))
            sampleBytes.append(title)
            sampleBytes.append(be32(12))
            sampleBytes.append(contentsOf: Array("encd".utf8))
            sampleBytes.append(be32(0x00000100))
            sampleSizes.append(2 + title.count + 12)
        }
        // Chapter durations in the movie timescale.
        var durations: [UInt32] = []
        for (i, marker) in sorted.enumerated() {
            let end = i + 1 < sorted.count ? sorted[i + 1].timeSeconds : movieDurationSeconds
            let delta = max(1, Int(((end - marker.timeSeconds) * Double(timescale)).rounded()))
            durations.append(UInt32(delta))
        }
        let movieDuration = UInt32(info.duration)

        // Build the text track (sizes computed after the moov delta is known
        // for the stco chunk offset — see below).
        let textTrakPlaceholder = buildTextTrack(
            trackID: newTrackID, movieDuration: movieDuration,
            movieTimescale: timescale, durations: durations,
            sampleSizes: sampleSizes, chunkOffset: 0)
        let trefPayload = box(type: "chap", payload: be32(newTrackID))
        let tref = box(type: "tref", payload: trefPayload)

        // Rebuild moov: insert tref after the video tkhd, append the text trak.
        let moovData = Data(data[info.moov.offset..<info.moov.end])
        var newMoov = Data()
        // moov header is rewritten at the end; work on the payload.
        var payload = Data(moovData.dropFirst(info.moov.headerSize))
        // 1) Insert tref into the video trak (after its tkhd box).
        // Children live AFTER the trak's own header: parsing from offset
        // 0 returns the trak itself as the first "child", so the old code
        // never found tkhd, prepended tref, and the size rewrite below
        // turned the whole video trak into a fake "tref" box — the
        // chapter test's file came back with moov children
        // [mvhd, tref, trak(text)] and no video track at all.
        let videoRelOffset = info.videoTrack.offset - info.moov.offset - info.moov.headerSize
        let videoTrakData = Data(payload[videoRelOffset..<(videoRelOffset + info.videoTrack.size)])
        var newVideoTrakPayload = Data()
        let trakChildren = parseBoxes(in: videoTrakData, range: info.videoTrack.headerSize..<videoTrakData.count)
        var insertedTref = false
        for child in trakChildren {
            newVideoTrakPayload.append(videoTrakData[child.offset..<child.end])
            if child.type == "tkhd", !insertedTref {
                newVideoTrakPayload.append(tref)
                insertedTref = true
            }
        }
        if !insertedTref {
            // No tkhd found (should not happen): prepend tref.
            newVideoTrakPayload = tref + newVideoTrakPayload
        }
        // Rebuild the trak box properly (size + "trak" + children) —
        // the old be32(count) + dropFirst(4) rewrite kept the first
        // child's type ("tkhd") as the box type.
        let newVideoTrak = box(type: "trak", payload: newVideoTrakPayload)
        payload.replaceSubrange(videoRelOffset..<(videoRelOffset + info.videoTrack.size), with: newVideoTrak)
        // 2) Append the text trak at the end of the moov payload.
        payload.append(textTrakPlaceholder)
        let moovDelta = payload.count + 8 - info.moov.size
        newMoov.append(be32(UInt32(payload.count + 8)))
        newMoov.append(contentsOf: Array("moov".utf8))
        newMoov.append(payload)

        // Chunk-offset patching: if any mdat follows the moov, every
        // stco/co64 entry shifts by the moov delta.
        let top = parseBoxes(in: data, range: 0..<data.count)
        let moovBeforeMdat = top.contains { $0.type == "mdat" && $0.offset > info.moov.offset }
        // The text track's chunk is the mdat appended at the end of the file.
        let newMdatOffset = data.count + moovDelta
        let chunkOffset = UInt32(newMdatOffset + 8)
        // Rebuild the text trak with the real chunk offset, then rebuild moov.
        let textTrak = buildTextTrack(
            trackID: newTrackID, movieDuration: movieDuration,
            movieTimescale: timescale, durations: durations,
            sampleSizes: sampleSizes, chunkOffset: chunkOffset)
        payload = Data(moovData.dropFirst(info.moov.headerSize))
        payload.replaceSubrange(videoRelOffset..<(videoRelOffset + info.videoTrack.size), with: newVideoTrak)
        payload.append(textTrak)
        newMoov = be32(UInt32(payload.count + 8)) + Data("moov".utf8) + payload
        if moovBeforeMdat, moovDelta != 0 {
            patchChunkOffsets(in: &newMoov, delta: moovDelta)
            // The text track's own stco must NOT be patched (its chunk is
            // at the end of the file, already absolute) — but patching
            // added the delta to it too; correct it back.
            correctTextTrackStco(in: &newMoov, trackID: newTrackID, chunkOffset: chunkOffset)
        }

        // Assemble: everything before moov + new moov + everything after
        // the old moov + the new mdat with the text samples.
        var out = Data()
        out.append(data[0..<info.moov.offset])
        out.append(newMoov)
        out.append(data[info.moov.end...])
        var mdat = be32(UInt32(sampleBytes.count + 8))
        mdat.append(contentsOf: Array("mdat".utf8))
        mdat.append(sampleBytes)
        out.append(mdat)
        try out.write(to: url, options: .atomic)
    }

    /// Builds the chapter text track. `chunkOffset` is the absolute file
    /// offset of the appended mdat's payload.
    static func buildTextTrack(
        trackID: UInt32, movieDuration: UInt32, movieTimescale: UInt32,
        durations: [UInt32], sampleSizes: [Int], chunkOffset: UInt32
    ) -> Data {
        // tkhd (v0). Flags 0x2 (in_movie, not enabled): this is what
        // ffmpeg writes for chapter tracks (verified against a reference
        // file). Flags 0x7 surfaced 0 chapter groups (run 46234875312)
        // and flags 0x0 left the track invisible to AVFoundation entirely
        // (run 46235507490: text=0 tracks).
        var tkhdPayload = Data()
        tkhdPayload.append(be32(0x00000002))
        tkhdPayload.append(be32(0)); tkhdPayload.append(be32(0))
        tkhdPayload.append(be32(trackID))
        tkhdPayload.append(be32(0))
        tkhdPayload.append(be32(movieDuration))
        tkhdPayload.append(Data(count: 8))
        tkhdPayload.append(be16(0)); tkhdPayload.append(be16(0)); tkhdPayload.append(be16(0)); tkhdPayload.append(be16(0))
        tkhdPayload.append(be32(0x00010000)); tkhdPayload.append(be32(0)); tkhdPayload.append(be32(0))
        tkhdPayload.append(be32(0)); tkhdPayload.append(be32(0x00010000)); tkhdPayload.append(be32(0))
        tkhdPayload.append(be32(0)); tkhdPayload.append(be32(0)); tkhdPayload.append(be32(0x40000000))
        tkhdPayload.append(be32(0)); tkhdPayload.append(be32(0))
        let tkhd = box(type: "tkhd", payload: tkhdPayload)
        // edts/elst (v0): one entry, whole movie, media_time 0 — ffmpeg
        // writes this for chapter tracks.
        var elstPayload = Data()
        elstPayload.append(be32(0))
        elstPayload.append(be32(1))
        elstPayload.append(be32(movieDuration))
        elstPayload.append(be32(0))
        elstPayload.append(be16(1)); elstPayload.append(be16(0))
        let edts = box(type: "edts", payload: box(type: "elst", payload: elstPayload))
        // mdhd (v0).
        var mdhdPayload = Data()
        mdhdPayload.append(be32(0))
        mdhdPayload.append(be32(0)); mdhdPayload.append(be32(0))
        mdhdPayload.append(be32(movieTimescale))
        mdhdPayload.append(be32(movieDuration))
        mdhdPayload.append(be16(0x55C4)) // language: und
        mdhdPayload.append(be16(0))
        let mdhd = box(type: "mdhd", payload: mdhdPayload)
        // hdlr ('text').
        var hdlrPayload = Data()
        hdlrPayload.append(be32(0))
        hdlrPayload.append(be32(0))
        hdlrPayload.append(contentsOf: Array("text".utf8))
        hdlrPayload.append(Data(count: 12))
        hdlrPayload.append(0) // empty name
        let hdlr = box(type: "hdlr", payload: hdlrPayload)
        // gmin + gmhd.
        var gminPayload = Data()
        gminPayload.append(be32(0))
        gminPayload.append(be16(0x0040)) // graphicsmode: ditherCopy
        gminPayload.append(be16(0)); gminPayload.append(be16(0)); gminPayload.append(be16(0))
        // gmhd: gmin + a 'text' box holding the unity matrix — ffmpeg
        // writes both for text tracks; gmin alone was not enough.
        var textHeaderPayload = Data()
        textHeaderPayload.append(be32(0x00010000)); textHeaderPayload.append(be32(0)); textHeaderPayload.append(be32(0))
        textHeaderPayload.append(be32(0)); textHeaderPayload.append(be32(0x00010000)); textHeaderPayload.append(be32(0))
        textHeaderPayload.append(be32(0)); textHeaderPayload.append(be32(0)); textHeaderPayload.append(be32(0x40000000))
        let gmhd = box(type: "gmhd", payload: box(type: "gmin", payload: gminPayload) + box(type: "text", payload: textHeaderPayload))
        // dinf/dref with a self-contained 'url ' entry.
        var urlPayload = Data()
        urlPayload.append(be32(0x00000001))
        let urlBox = box(type: "url ", payload: urlPayload)
        var drefPayload = Data()
        drefPayload.append(be32(0))
        drefPayload.append(be32(1))
        drefPayload.append(urlBox)
        let dinf = box(type: "dinf", payload: box(type: "dref", payload: drefPayload))
        // stsd: one 'text' sample entry. Layout verified against a
        // reference file ffmpeg produces (and the one AVFoundation
        // recognises): the base entry ends after fontNumber (38 bytes),
        // followed by an 'ftab' box and a 'btrt' box. My original 47-byte
        // entry (extra fontFace/fontSize/foreground fields, no ftab) left
        // the track invisible to AVFoundation (run 46235507490: text=0).
        var entry = Data()
        entry.append(Data(count: 6)); entry.append(be16(1)) // data_reference_index
        entry.append(be32(0x00000001)) // displayFlags
        entry.append(0) // horizontal justification: left
        entry.append(0) // vertical justification: top
        entry.append(be16(0)); entry.append(be16(0)); entry.append(be16(0)) // background colour
        entry.append(be16(0)); entry.append(be16(0)); entry.append(be16(0)); entry.append(be16(0)) // default text box
        entry.append(Data(count: 8)) // reserved
        entry.append(be16(0)) // fontNumber
        // 'ftab' box: one font entry, id 1, empty name.
        var ftabPayload = Data()
        ftabPayload.append(be16(1))
        ftabPayload.append(be16(1))
        ftabPayload.append(0)
        entry.append(box(type: "ftab", payload: ftabPayload))
        // 'btrt' box: bitrate info (0 for text).
        var btrtPayload = Data()
        btrtPayload.append(be32(0)); btrtPayload.append(be32(0)); btrtPayload.append(be32(0))
        entry.append(box(type: "btrt", payload: btrtPayload))
        let stsdEntry = box(type: "text", payload: entry)
        var stsdPayload = Data()
        stsdPayload.append(be32(0))
        stsdPayload.append(be32(1))
        stsdPayload.append(stsdEntry)
        let stsd = box(type: "stsd", payload: stsdPayload)
        // stts: one entry per chapter (count 1, delta = chapter duration).
        var sttsPayload = Data()
        sttsPayload.append(be32(0))
        sttsPayload.append(be32(UInt32(durations.count)))
        for d in durations {
            sttsPayload.append(be32(1))
            sttsPayload.append(be32(d))
        }
        let stts = box(type: "stts", payload: sttsPayload)
        // stsc: one chunk holding all samples.
        var stscPayload = Data()
        stscPayload.append(be32(0))
        stscPayload.append(be32(1))
        stscPayload.append(be32(1)); stscPayload.append(be32(UInt32(durations.count))); stscPayload.append(be32(1))
        let stsc = box(type: "stsc", payload: stscPayload)
        // stsz: explicit sample sizes.
        var stszPayload = Data()
        stszPayload.append(be32(0))
        stszPayload.append(be32(0))
        stszPayload.append(be32(UInt32(sampleSizes.count)))
        for s in sampleSizes { stszPayload.append(be32(UInt32(s))) }
        let stsz = box(type: "stsz", payload: stszPayload)
        // stco: the appended mdat's payload offset.
        var stcoPayload = Data()
        stcoPayload.append(be32(0))
        stcoPayload.append(be32(1))
        stcoPayload.append(be32(chunkOffset))
        let stco = box(type: "stco", payload: stcoPayload)
        let stbl = box(type: "stbl", payload: stsd + stts + stsc + stsz + stco)
        let minf = box(type: "minf", payload: gmhd + dinf + stbl)
        let mdia = box(type: "mdia", payload: mdhd + hdlr + minf)
        return box(type: "trak", payload: tkhd + edts + mdia)
    }

    /// Adds `delta` to every stco/co64 entry inside `moov` (used when a
    /// moov edit shifts the mdat that follows it).
    static func patchChunkOffsets(in moov: inout Data, delta: Int) {
        var stcoBoxes: [Box] = []
        let moovBox = Box(offset: 0, size: moov.count, type: "moov", headerSize: 8)
        collect(["stco", "co64"], under: moovBox, in: moov, into: &stcoBoxes)
        for b in stcoBoxes {
            let countOffset = b.payloadOffset + 4
            let count = Int(readU32(moov, at: countOffset))
            if b.type == "stco" {
                for i in 0..<count {
                    let at = countOffset + 4 + i * 4
                    let v = Int(readU32(moov, at: at)) + delta
                    moov.replaceSubrange(at..<(at + 4), with: be32(UInt32(v)))
                }
            } else {
                for i in 0..<count {
                    let at = countOffset + 4 + i * 8
                    var v: UInt64 = 0
                    for k in 0..<8 { v = (v << 8) | UInt64(moov[at + k]) }
                    let patched = v + UInt64(delta)
                    moov.replaceSubrange(at..<(at + 8), with: be64(patched))
                }
            }
        }
    }

    /// Restores the chapter text track's stco to `chunkOffset` after a
    /// blanket patch (its chunk is appended at the end of the file, so
    /// the moov delta does not apply to it).
    static func correctTextTrackStco(in moov: inout Data, trackID: UInt32, chunkOffset: UInt32) {
        let moovBox = Box(offset: 0, size: moov.count, type: "moov", headerSize: 8)
        for trak in children(of: moovBox, in: moov).filter({ $0.type == "trak" }) {
            guard let tkhd = findChild("tkhd", in: trak, data: moov),
                  readU32(moov, at: tkhd.payloadOffset + 12) == trackID,
                  let mdia = findChild("mdia", in: trak, data: moov),
                  let minf = findChild("minf", in: mdia, data: moov),
                  let stbl = findChild("stbl", in: minf, data: moov),
                  let stco = findChild("stco", in: stbl, data: moov) else { continue }
            let at = stco.payloadOffset + 8
            moov.replaceSubrange(at..<(at + 4), with: be32(chunkOffset))
        }
    }

    // MARK: Chapter read-back (verification)

    /// Reads chapters back from a muxed file: follows the video track's
    /// `tref/chap` to the text track, decodes its samples. Returns []
    /// when the file has no chapter track.
    public static func readChapters(url: URL) throws -> [Chapter] {
        let data = try Data(contentsOf: url)
        let info = try movieInfo(data: data)
        // Find the chap-referenced track id.
        guard let tref = findChild("tref", in: info.videoTrack, data: data),
              let chap = findChild("chap", in: tref, data: data) else { return [] }
        let chapterTrackID = readU32(data, at: chap.payloadOffset)
        // Find that track.
        let moovBox = info.moov
        var chapterTrack: Box? = nil
        for trak in children(of: moovBox, in: data).filter({ $0.type == "trak" }) {
            guard let tkhd = findChild("tkhd", in: trak, data: data),
                  readU32(data, at: tkhd.payloadOffset + 12) == chapterTrackID else { continue }
            chapterTrack = trak
        }
        guard let chapterTrack,
              let mdia = findChild("mdia", in: chapterTrack, data: data),
              let mdhd = findChild("mdhd", in: mdia, data: data),
              let minf = findChild("minf", in: mdia, data: data),
              let stbl = findChild("stbl", in: minf, data: data),
              let stts = findChild("stts", in: stbl, data: data),
              let stsz = findChild("stsz", in: stbl, data: data),
              let stco = findChild("stco", in: stbl, data: data) else { return [] }
        let timescale = Double(max(1, readU32(data, at: mdhd.payloadOffset + 12)))
        // stts deltas.
        let sttsCount = Int(readU32(data, at: stts.payloadOffset + 4))
        var durations: [Double] = []
        for i in 0..<sttsCount {
            let at = stts.payloadOffset + 8 + i * 8
            let count = Int(readU32(data, at: at))
            let delta = Double(readU32(data, at: at + 4)) / timescale
            for _ in 0..<count { durations.append(delta) }
        }
        // stsz sizes.
        let sampleSize = Int(readU32(data, at: stsz.payloadOffset + 4))
        let sampleCount = Int(readU32(data, at: stsz.payloadOffset + 8))
        var sizes: [Int] = []
        if sampleSize == 0 {
            for i in 0..<sampleCount {
                sizes.append(Int(readU32(data, at: stsz.payloadOffset + 12 + i * 4)))
            }
        } else {
            sizes = [Int](repeating: sampleSize, count: sampleCount)
        }
        // stco chunk offset.
        let chunkOffset = Int(readU32(data, at: stco.payloadOffset + 8))
        var chapters: [Chapter] = []
        var cursor = chunkOffset
        var start = 0.0
        for i in 0..<min(durations.count, sizes.count) {
            let size = sizes[i]
            guard cursor + size <= data.count, size >= 2 else { break }
            let textLength = Int(readU16(data, at: cursor))
            let textStart = cursor + 2
            let textEnd = min(cursor + size, textStart + textLength)
            let title = String(bytes: data[textStart..<textEnd], encoding: .utf8) ?? ""
            let end = start + durations[i]
            chapters.append(Chapter(startSeconds: start, endSeconds: end, title: title))
            start = end
            cursor += size
        }
        return chapters
    }

    // MARK: Spherical V2 injection + read-back

    /// Appends the S3 106-byte `sv3d` box inside the video sample entry
    /// (the form ffprobe reports as Spherical Mapping) and updates
    /// every ancestor box size. Chunk offsets are patched when the
    /// moov edit shifts a following mdat.
    public static func injectSpherical(url: URL) throws {
        var data = try Data(contentsOf: url)
        let info = try movieInfo(data: data)
        guard let mdia = findChild("mdia", in: info.videoTrack, data: data),
              let minf = findChild("minf", in: mdia, data: data),
              let stbl = findChild("stbl", in: minf, data: data),
              let stsd = findChild("stsd", in: stbl, data: data) else {
            throw ExportError.sphericalInjectionFailed("video sample table not found")
        }
        let entries = sampleEntries(in: stsd, data: data)
        guard let entry = entries.first else {
            throw ExportError.sphericalInjectionFailed("no sample entry in stsd")
        }
        // Refuse a second injection (idempotent, like the v1 spec).
        let entryPayload = data[entry.payloadOffset..<entry.end]
        if entryPayload.count >= 106, entryPayload.contains(Data("sv3d".utf8)) {
            return
        }
        let sv3d = sphericalV2Box()
        let insertAt = entry.end
        data.insert(contentsOf: sv3d, at: insertAt)
        // Grow the entry size and every ancestor box size by 106.
        let ancestors: [Box] = [info.moov, info.videoTrack, mdia, minf, stbl, stsd, entry]
        for ancestor in ancestors {
            let at = ancestor.offset
            let size = Int(readU32(data, at: at)) + sv3d.count
            data.replaceSubrange(at..<(at + 4), with: be32(UInt32(size)))
        }
        // Patch chunk offsets when the moov precedes the mdat.
        let top = parseBoxes(in: data, range: 0..<data.count)
        if top.contains(where: { $0.type == "mdat" && $0.offset > info.moov.offset }) {
            var moovData = Data(data[info.moov.offset..<(info.moov.offset + info.moov.size + sv3d.count)])
            patchChunkOffsets(in: &moovData, delta: sv3d.count)
            data.replaceSubrange(info.moov.offset..<(info.moov.offset + info.moov.size + sv3d.count), with: moovData)
        }
        try data.write(to: url, options: .atomic)
    }

    /// True when the muxed file's video sample entry contains an `sv3d`
    /// box of the right size with svhd/proj/equi inside.
    public static func sphericalPresent(url: URL) throws -> Bool {
        let data = try Data(contentsOf: url)
        let info = try movieInfo(data: data)
        guard let mdia = findChild("mdia", in: info.videoTrack, data: data),
              let minf = findChild("minf", in: mdia, data: data),
              let stbl = findChild("stbl", in: minf, data: data),
              let stsd = findChild("stsd", in: stbl, data: data),
              let entry = sampleEntries(in: stsd, data: data).first else { return false }
        let payload = data[entry.payloadOffset..<entry.end]
        guard let range = payload.range(of: Data("sv3d".utf8)) else { return false }
        // The 4 bytes before the type are the box size; expect 106.
        let sizeOffset = range.lowerBound - 4
        guard sizeOffset >= 0 else { return false }
        var size: UInt32 = 0
        for i in 0..<4 { size = (size << 8) | UInt32(payload[sizeOffset + i]) }
        guard size == 106 else { return false }
        let sv3dPayload = payload[range.lowerBound..<payload.endIndex]
        return sv3dPayload.contains(Data("svhd".utf8))
            && sv3dPayload.contains(Data("proj".utf8))
            && sv3dPayload.contains(Data("equi".utf8))
    }
}

// MARK: - Export report

public struct ExportReport: Equatable {
    public var outputURL: URL
    public var durationSeconds: Double
    public var videoCodec: String
    public var encoderUsed: EncoderKind
    public var encoderNote: String
    public var loudnessBeforeLufs: Double?
    public var loudnessAfterLufs: Double?
    public var appliedGainDb: Double?
    public var chaptersWritten: Int
    public var sphericalWritten: Bool
    public var fileSizeBytes: Int
    /// S8: how many emitted frames were genuine blends (§1.7-5); 0 when
    /// interpolation was off.
    public var interpolatedFrames: Int
    /// S8: upscale factor applied (§1.7-6); nil when upscale was off.
    public var upscaleScale: Double?
    public var warnings: [String]

    public init(outputURL: URL, durationSeconds: Double, videoCodec: String, encoderUsed: EncoderKind, encoderNote: String, loudnessBeforeLufs: Double? = nil, loudnessAfterLufs: Double? = nil, appliedGainDb: Double? = nil, chaptersWritten: Int = 0, sphericalWritten: Bool = false, fileSizeBytes: Int = 0, warnings: [String] = [], interpolatedFrames: Int = 0, upscaleScale: Double? = nil) {
        self.outputURL = outputURL
        self.durationSeconds = durationSeconds
        self.videoCodec = videoCodec
        self.encoderUsed = encoderUsed
        self.encoderNote = encoderNote
        self.loudnessBeforeLufs = loudnessBeforeLufs
        self.loudnessAfterLufs = loudnessAfterLufs
        self.appliedGainDb = appliedGainDb
        self.chaptersWritten = chaptersWritten
        self.sphericalWritten = sphericalWritten
        self.fileSizeBytes = fileSizeBytes
        self.interpolatedFrames = interpolatedFrames
        self.upscaleScale = upscaleScale
        self.warnings = warnings
    }
}

// MARK: - Exporter

/// Writes a timeline to disk with AVAssetWriter. Video frames come
/// from the shared S2 render path (export re-links to originals);
/// audio is decoded to PCM, run through the S4 DSP mixer (role gains,
/// clip chains, ducking, loudness normalization), and written as AAC
/// (or AC-3 for 5.1). Progress is reported 0…1; cancellation is via
/// Task cancellation and removes the partial file.
public enum Exporter {
    public struct Context {
        public var document: TimelineDocument
        public var mediaItems: [UUID: MediaItem]
        public var proxyManager: ProxyManager
        public var cacheDir: URL
        public var preferMetal: Bool

        public init(document: TimelineDocument, mediaItems: [UUID: MediaItem], proxyManager: ProxyManager, cacheDir: URL, preferMetal: Bool = true) {
            self.document = document
            self.mediaItems = mediaItems
            self.proxyManager = proxyManager
            self.cacheDir = cacheDir
            self.preferMetal = preferMetal
        }
    }

    /// Stage diagnostics to stderr (unbuffered). XCTest stdout is
    /// block-buffered through `tee`, so a hung export leaves no trace in
    /// the job log — stderr lines survive a step-timeout kill.
    private static func log(_ message: String) {
        if let data = "[Export] \(message)\n".data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    /// Waits for a writer input to accept data, with a hard deadline.
    /// The old code spun `while !isReadyForMoreMediaData` forever: on the
    /// virtualised runner an input that never becomes ready (encoder
    /// unavailable for the requested settings) hung the whole suite for
    /// the full step timeout with zero output (run 46236007900, S4d).
    /// The deadline is longer for 4K/8K, where software-encoder
    /// backpressure legitimately lasts longer.
    private static func waitUntilReady(_ input: AVAssetWriterInput, writer: AVAssetWriter, timeoutSeconds: Double, what: String) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !input.isReadyForMoreMediaData {
            if writer.status == .failed {
                log("\(what) input failed while waiting: \(writer.error?.localizedDescription ?? "unknown")")
                throw ExportError.exportFailed("\(what) input failed while waiting: \(writer.error?.localizedDescription ?? "unknown")")
            }
            if Date() > deadline {
                log("\(what) input never became ready within \(Int(timeoutSeconds))s (writer status: \(writer.status.rawValue), error: \(writer.error?.localizedDescription ?? "none"))")
                throw ExportError.encoderNotReady("\(what) input never became ready within \(Int(timeoutSeconds))s (writer status: \(writer.status.rawValue), error: \(writer.error?.localizedDescription ?? "none"))")
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    public static func export(
        context: Context,
        settings: ExportSettings,
        progress: @escaping (Double) -> Void = { _ in }
    ) async throws -> ExportReport {
        // The virtualised runner's software encoder intermittently never
        // signals writer-input readiness (writer stays .writing, no
        // error) — run 46237385935: the chapters export stalled 20s and
        // the loudness test's factory video stalled twice in the same
        // window, while the exports before and after both passed. The S1
        // factory works around the same stall by retrying once. Retry
        // the whole export with a fresh writer session on that transient
        // failure only; every other error fails immediately.
        // Few sessions, long gap. The stall is a contiguous window in
        // which NO encoder session becomes ready — and stalled sessions
        // appear to EXTEND it: run 46237385935 (1 attempt) stalled ~40s,
        // run 46238318584 (3 attempts) ~90-120s, run 46239143058 (4
        // attempts + 20s gaps, plus 4 factory attempts) ~215s, while the
        // exports before and after the window passed every time. So: one
        // attempt, then a long wait WITHOUT creating a session (letting
        // the stuck session be reaped), then a single retry. Creating
        // more stuck sessions only makes the window longer.
        let maxAttempts = 2
        var lastError: Error?
        for attempt in 1...maxAttempts {
            do {
                return try await exportOnce(context: context, settings: settings, progress: progress)
            } catch ExportError.encoderNotReady(let message) {
                lastError = ExportError.encoderNotReady(message)
                try? FileManager.default.removeItem(at: settings.outputURL)
                if attempt < maxAttempts {
                    log("export attempt \(attempt) hit encoder stall; waiting 150s with no encoder session so the stall can clear, then retrying once")
                    try await Task.sleep(nanoseconds: 150_000_000_000)
                } else {
                    log("export attempt \(attempt) hit encoder stall; no attempts left")
                }
            }
        }
        throw lastError ?? ExportError.exportFailed("export failed")
    }

    private static func exportOnce(
        context: Context,
        settings: ExportSettings,
        progress: @escaping (Double) -> Void = { _ in }
    ) async throws -> ExportReport {
        try settings.validate()
        // S10: AI upscale runs on the bundled super-resolution model.
        // Refuse up front (before any encoder session or output file
        // exists) only when the model is not bundled — never
        // substitute Lanczos for an AI request.
        if settings.upscale?.mode == .ai && !SuperResolution.bundledModelAvailable {
            throw AIAutomationError.upscaleModelNotAvailable
        }
        let document = context.document
        let duration = document.durationSeconds
        guard duration > 0, !document.mainStoryline.isEmpty || !document.connectedClips.isEmpty else {
            throw ExportError.noTimelineContent
        }
        if settings.mode == .subtitleOnly {
            return try await exportSubtitleOnly(document: document, settings: settings)
        }
        let preset = settings.preset
        let hardwareAvailable = VideoToolboxCapabilities.hardwareEncoderAvailable(codec: preset.codec)
        var encoderUsed: EncoderKind = hardwareAvailable ? .hardware : .software
        var warnings: [String] = []
        var effectiveCodec = preset.codec
        if !hardwareAvailable, preset.codec == .hevc {
            // No hardware HEVC encoder on this machine: fall back to
            // H.264 and say so (there is no software HEVC encoder in
            // the macOS SDK to fall back to).
            effectiveCodec = .h264
            encoderUsed = .software
            warnings.append("No hardware HEVC encoder on this Mac; fell back to H.264 (software path).")
        } else if !hardwareAvailable {
            warnings.append("No hardware encoder for \(preset.codec.displayName) on this Mac; using the software path.")
        }
        try FileManager.default.createDirectory(
            at: settings.outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: settings.outputURL.path) {
            try FileManager.default.removeItem(at: settings.outputURL)
        }
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: settings.outputURL, fileType: preset.container.fileType)
        } catch {
            throw ExportError.exportFailed("could not create writer: \(error.localizedDescription)")
        }
        let fps = preset.frameRate
        // S8: effective output geometry — interpolation changes the
        // frame rate, upscale changes the frame size; the writer is
        // configured for the EFFECTIVE size/rate, not the preset's.
        let outputFps = settings.interpolationTargetFps ?? fps
        let outputSize = settings.upscale?.outputSize(forWidth: preset.width, height: preset.height)
            ?? (width: preset.width, height: preset.height)
        let outputWidth = outputSize.width
        let outputHeight = outputSize.height
        let bitrate = try settings.bitrateTier.bitsPerSecond(width: outputWidth, height: outputHeight, frameRate: outputFps)

        // --- Video input (skipped for audio-only) ---
        var videoInput: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        if settings.mode != .audioOnly {
            var videoSettings: [String: Any] = [
                AVVideoCodecKey: effectiveCodec.avCodec,
                AVVideoWidthKey: outputWidth,
                AVVideoHeightKey: outputHeight,
            ]
            if effectiveCodec != .proRes {
                var props: [String: Any] = [AVVideoAverageBitRateKey: bitrate]
                if preset.isHDR {
                    // AVVideoColorPropertiesKey is a TOP-LEVEL video-settings
                    // key, not a compression property: nested inside
                    // AVVideoCompressionPropertiesKey it throws an
                    // NSInvalidArgumentException ("not supported for video
                    // codec type hvc1") at AVAssetWriterInput creation and
                    // crashes the test process (run 46240800114, S4e).
                    videoSettings[AVVideoColorPropertiesKey] = [
                        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                        AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
                    ]
                    props[AVVideoAllowFrameReorderingKey] = false
                }
                videoSettings[AVVideoCompressionPropertiesKey] = props
            }
            if preset.isHDR {
                // 10-bit pixel format for the HDR preset (see the
                // pixel-buffer adaptor attributes below).
            }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw ExportError.exportFailed("video input not supported for \(effectiveCodec.displayName)")
            }
            writer.add(input)
            videoInput = input
            adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: preset.isHDR
                        ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                        : kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: outputWidth,
                    kCVPixelBufferHeightKey as String: outputHeight,
                ])
        }

        // --- Audio input (skipped for video-only) ---
        var audioInput: AVAssetWriterInput?
        var mixedAudio: PCMBuffer? = nil
        var loudnessBefore: Double? = nil
        var loudnessAfter: Double? = nil
        var appliedGain: Double? = nil
        if settings.mode != .videoOnly {
            let layout: ChannelLayout = .stereo
            log("mixTimelineAudio start")
            let (mix, _, loudBefore, loudAfter, gain) = try await mixTimelineAudio(context: context, layout: layout, settings: settings)
            log("mixTimelineAudio done")
            mixedAudio = mix
            loudnessBefore = loudBefore
            loudnessAfter = loudAfter
            appliedGain = gain
            let channelCount = layout.channelCount
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: channelCount,
                AVEncoderBitRateKey: 128_000 * channelCount,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw ExportError.exportFailed("audio input not supported")
            }
            writer.add(input)
            audioInput = input
        }

        // --- Write ---
        guard writer.startWriting() else {
            throw ExportError.exportFailed("writer would not start: \(writer.error?.localizedDescription ?? "unknown")")
        }
        writer.startSession(atSourceTime: .zero)
        log("writer started (\(preset.width)x\(preset.height) \(effectiveCodec.displayName))")
        let readyTimeout: Double = preset.width * preset.height > 8_000_000 ? 120 : 20
        let totalFrames = max(1, Int((duration * outputFps).rounded()))
        let ciContext = CIContext(options: nil)
        do {
            if let videoInput, let adaptor {
                for frameIndex in 0..<totalFrames {
                    try Task.checkCancellation()
                    let time = Double(frameIndex) / outputFps
                    try await waitUntilReady(videoInput, writer: writer, timeoutSeconds: readyTimeout, what: "video")
                    // S8 §1.7-5: with interpolation on, this output frame
                    // is rendered from its two bracketing source frames
                    // and blended; otherwise it is the plain shared-path
                    // frame, exactly as before.
                    var cgImage: CGImage?
                    if let targetFps = settings.interpolationTargetFps {
                        cgImage = await ExportFrameInterpolator.renderOutputFrame(
                            document: document, at: time, sourceFps: fps, targetFps: targetFps,
                            canvasSize: CGSize(width: preset.width, height: preset.height),
                            mediaItems: context.mediaItems,
                            proxyManager: context.proxyManager,
                            cacheDir: context.cacheDir,
                            preferMetal: context.preferMetal)
                    } else {
                        let rendered = await TimelineRenderer.export(
                            document: document, at: time,
                            canvasSize: CGSize(width: preset.width, height: preset.height),
                            mediaItems: context.mediaItems,
                            proxyManager: context.proxyManager,
                            cacheDir: context.cacheDir,
                            preferMetal: context.preferMetal)
                        cgImage = rendered.image
                    }
                    if let subtitles = document.subtitles, subtitles.mode == .burnIn,
                       let drawn = SubtitleBurnIn.draw(track: subtitles, at: time, onto: cgImage ?? blankImage(width: preset.width, height: preset.height)) {
                        cgImage = drawn
                    }
                    // S8 §1.7-6: upscale last, after burn-in, so burned-in
                    // text upscales too; the writer is already sized for it.
                    if let upscale = settings.upscale, let source = cgImage {
                        cgImage = try ExportUpscaler.upscaleFrame(source, options: upscale)
                    }
                    guard let image = cgImage,
                          let pixelBuffer = pixelBuffer(from: image, width: outputWidth, height: outputHeight, ciContext: ciContext, hdr10Bit: preset.isHDR) else {
                        warnings.append("Frame \(frameIndex) could not be rendered; wrote a blank frame instead.")
                        guard let blank = blankPixelBuffer(width: outputWidth, height: outputHeight, hdr10Bit: preset.isHDR) else { continue }
                        let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(outputFps))
                        adaptor.append(blank, withPresentationTime: pts)
                        continue
                    }
                    let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(outputFps))
                    guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                        throw ExportError.exportFailed("video frame \(frameIndex) append failed: \(writer.error?.localizedDescription ?? "unknown")")
                    }
                    progress(0.8 * Double(frameIndex + 1) / Double(totalFrames))
                }
                videoInput.markAsFinished()
                log("video frames done (\(totalFrames))")
            }
            if let audioInput, let mixedAudio {
                log("writeAudio start")
                try await writeAudio(mixedAudio, to: audioInput, writer: writer, readyTimeout: readyTimeout, progress: { p in progress(0.8 + 0.2 * p) })
                log("writeAudio done")
                audioInput.markAsFinished()
            } else if let audioInput {
                audioInput.markAsFinished()
            }
        } catch is CancellationError {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: settings.outputURL)
            throw ExportError.cancelled
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: settings.outputURL)
            throw error
        }
        log("finishWriting start")
        let ok = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    writer.finishWriting { cont.resume(returning: writer.status == .completed) }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 60_000_000_000)
                // cancelWriting forces the pending finishWriting
                // completion handler to fire, so the group can exit.
                writer.cancelWriting()
                log("finishWriting timed out after 60s")
                throw ExportError.exportFailed("finishWriting timed out after 60s")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
        log("finishWriting done ok=\(ok)")
        guard ok else {
            try? FileManager.default.removeItem(at: settings.outputURL)
            throw ExportError.exportFailed(writer.error?.localizedDescription ?? "writer failed for unknown reasons")
        }
        progress(1.0)

        // --- Post-mux injections ---
        var chaptersWritten = 0
        if settings.includeChapters, !document.markers.isEmpty, settings.mode != .audioOnly {
            let markers = document.markers.map { (timeSeconds: $0.timeSeconds, title: $0.text.isEmpty ? "Chapter" : $0.text) }
            do {
                try MP4BoxEditor.injectChapters(url: settings.outputURL, markers: markers)
                chaptersWritten = markers.count
            } catch {
                warnings.append("Chapters could not be muxed: \(error.localizedDescription)")
            }
        }
        var sphericalWritten = false
        if settings.includeSpherical, settings.mode != .audioOnly {
            do {
                try MP4BoxEditor.injectSpherical(url: settings.outputURL)
                sphericalWritten = (try? MP4BoxEditor.sphericalPresent(url: settings.outputURL)) ?? false
            } catch {
                warnings.append("Spherical metadata could not be injected: \(error.localizedDescription)")
            }
        }
        // Sidecar subtitles for normal/video-only exports.
        if settings.subtitleMode == .sidecar, let subtitles = document.subtitles, !subtitles.cues.isEmpty, settings.mode != .audioOnly {
            let sidecarURL = settings.outputURL.deletingPathExtension().appendingPathExtension(settings.sidecarFormat.rawValue)
            try? SubtitleSidecar.write(subtitles, format: settings.sidecarFormat, to: sidecarURL)
        }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: settings.outputURL.path)[.size] as? Int) ?? 0
        return ExportReport(
            outputURL: settings.outputURL,
            durationSeconds: duration,
            videoCodec: effectiveCodec.displayName,
            encoderUsed: encoderUsed,
            encoderNote: hardwareAvailable
                ? "Hardware encoder used (VideoToolbox)."
                : "Hardware encoder unavailable; software fallback path used.",
            loudnessBeforeLufs: loudnessBefore,
            loudnessAfterLufs: loudnessAfter,
            appliedGainDb: appliedGain,
            chaptersWritten: chaptersWritten,
            sphericalWritten: sphericalWritten,
            fileSizeBytes: fileSize,
            warnings: warnings,
            interpolatedFrames: settings.interpolationTargetFps == nil ? 0 : ExportInterpolationPlan(
                durationSeconds: duration, sourceFps: fps, targetFps: outputFps).interpolatedFrameCount,
            upscaleScale: settings.upscale?.scale)
    }

    // MARK: Subtitle-only export

    private static func exportSubtitleOnly(document: TimelineDocument, settings: ExportSettings) async throws -> ExportReport {
        guard let subtitles = document.subtitles, !subtitles.cues.isEmpty else {
            throw ExportError.exportFailed("subtitle-only export needs at least one subtitle cue")
        }
        let sidecarURL = settings.outputURL.deletingPathExtension().appendingPathExtension(settings.sidecarFormat.rawValue)
        _ = try SubtitleSidecar.write(subtitles, format: settings.sidecarFormat, to: sidecarURL)
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: sidecarURL.path)[.size] as? Int) ?? 0
        return ExportReport(
            outputURL: sidecarURL,
            durationSeconds: document.durationSeconds,
            videoCodec: "—",
            encoderUsed: .software,
            encoderNote: "Subtitle-only export writes no media.",
            chaptersWritten: 0,
            sphericalWritten: false,
            fileSizeBytes: fileSize,
            warnings: [])
    }

    // MARK: Timeline audio mix

    /// Decodes every audio-bearing clip, runs clip chains, mixes by
    /// role, ducks music under voice, and normalizes to the target.
    /// Returns the stereo mix plus loudness before/after and the gain.
    static func mixTimelineAudio(
        context: Context,
        layout: ChannelLayout,
        settings: ExportSettings
    ) async throws -> (mix: PCMBuffer, stems: [String: PCMBuffer], loudnessBefore: Double?, loudnessAfter: Double?, appliedGainDb: Double?) {
        let document = context.document
        let sampleRate = 48000.0
        let duration = document.durationSeconds
        let frameCount = max(1, Int((duration * sampleRate).rounded()))
        // Collect clips with audio: main storyline + connected + secondary.
        var clips: [(clip: S2Clip, start: Double)] = []
        for clip in document.mainStoryline { clips.append((clip, clip.startSeconds)) }
        for connected in document.connectedClips {
            clips.append((connected.clip, connected.absoluteStart(in: document)))
        }
        for story in document.secondaryStorylines {
            for clip in story.clips { clips.append((clip, clip.startSeconds)) }
        }
        // Per-role mono sums (voice/music tracked separately for ducking).
        var roleSamples: [String: [Float]] = [:]
        var voiceSamples = [Float](repeating: 0, count: frameCount)
        var musicSamples = [Float](repeating: 0, count: frameCount)
        let mixSettings = document.audioMix ?? AudioMixSettings()
        for (clip, start) in clips {
            guard clip.enabled, let mediaId = clip.activeMediaId,
                  let item = context.mediaItems[mediaId] else { continue }
            let url = context.proxyManager.originalURL(for: item)
            let decoded: PCMBuffer
            do {
                decoded = try await PCMDecoder.decode(url: url, sampleRate: sampleRate)
            } catch {
                continue // Undecodable clip audio is skipped, not fatal.
            }
            var mono = decoded.monoMix
            // Source window (J/L audio window when set).
            let sourceStart = Int(((clip.effectiveAudioIn) * sampleRate).rounded())
            let sourceFrames = Int((clip.durationSeconds * sampleRate).rounded())
            if sourceStart > 0, sourceStart < mono.count {
                mono = Array(mono.dropFirst(sourceStart))
            }
            mono = Array(mono.prefix(sourceFrames))
            if let audio = clip.audio {
                mono = audio.apply(to: mono, sampleRate: sampleRate, clipDurationSeconds: clip.durationSeconds)
            }
            let destStart = Int((start * sampleRate).rounded())
            var role = roleSamples[clip.role] ?? [Float](repeating: 0, count: frameCount)
            for i in 0..<mono.count where destStart + i < frameCount {
                role[destStart + i] += mono[i]
            }
            roleSamples[clip.role] = role
            let isVoice = clip.audio?.isVoiceForDucking ?? (clip.role == "dialogue" || clip.role == "narration")
            if isVoice {
                for i in 0..<mono.count where destStart + i < frameCount {
                    voiceSamples[destStart + i] += mono[i]
                }
            } else if clip.role == "music" {
                for i in 0..<mono.count where destStart + i < frameCount {
                    musicSamples[destStart + i] += mono[i]
                }
            }
        }
        // Ducking: voice lowers the music role before the role mix.
        if mixSettings.ducking.enabled, let music = roleSamples["music"] {
            roleSamples["music"] = Ducker.process(
                music: music, voice: voiceSamples, sampleRate: sampleRate, settings: mixSettings.ducking)
        }
        // Role mix to stereo (+ stems).
        let inputs = roleSamples.map { role, samples in
            RoleInput(role: role, samples: samples, settings: mixSettings.settings(for: role))
        }
        let (mixed, stems) = RoleMixer.mix(inputs, sampleRate: sampleRate)
        // Master gain.
        var final = mixed
        if mixSettings.master.gainDb != 0 {
            let g = dbToGain(mixSettings.master.gainDb)
            final = PCMBuffer(
                channels: final.channels.map { $0.map { Float(Double($0) * g) } },
                sampleRate: sampleRate)
        }
        var loudBefore: Double? = nil
        var loudAfter: Double? = nil
        var appliedGain: Double? = nil
        if settings.normalizeLoudness, !final.isEmpty {
            loudBefore = LoudnessMeter.integratedLoudness(final)
            let normalized = LoudnessMeter.normalize(final, targetLufs: settings.loudnessTargetLufs)
            final = normalized.buffer
            loudAfter = normalized.measuredAfterLufs
            appliedGain = normalized.appliedGainDb
        }
        return (final, stems, loudBefore, loudAfter, appliedGain)
    }

    // MARK: Audio writing

    private static func writeAudio(_ buffer: PCMBuffer, to input: AVAssetWriterInput, writer: AVAssetWriter, readyTimeout: Double, progress: (Double) -> Void) async throws {
        guard buffer.channelCount >= 2 else { return }
        let sampleRate = buffer.sampleRate
        let left = buffer.channel(0)
        let right = buffer.channel(1)
        let total = left.count
        var written = 0
        let chunk = 4096
        while written < total {
            try Task.checkCancellation()
            try await waitUntilReady(input, writer: writer, timeoutSeconds: readyTimeout, what: "audio")
            let end = min(total, written + chunk)
            var asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 8,
                mFramesPerPacket: 1,
                mBytesPerFrame: 8,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 32,
                mReserved: 0)
            var formatDescription: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &formatDescription) == noErr,
                let fmt = formatDescription else {
                throw ExportError.exportFailed("could not create audio format description")
            }
            let frameCount = end - written
            var interleaved = [Float](repeating: 0, count: frameCount * 2)
            for i in 0..<frameCount {
                interleaved[i * 2] = left[written + i]
                interleaved[i * 2 + 1] = right[written + i]
            }
            var blockBuffer: CMBlockBuffer?
            let byteCount = interleaved.count * MemoryLayout<Float>.size
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: byteCount, flags: 0, blockBufferOut: &blockBuffer) == noErr,
                let bb = blockBuffer else {
                throw ExportError.exportFailed("could not allocate audio block buffer")
            }
            let copyStatus: OSStatus = interleaved.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount)
            }
            guard copyStatus == noErr else {
                throw ExportError.exportFailed("could not fill audio block buffer")
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: CMTimeValue(frameCount), timescale: CMTimeScale(sampleRate)),
                presentationTimeStamp: CMTime(value: CMTimeValue(written), timescale: CMTimeScale(sampleRate)),
                decodeTimeStamp: .invalid)
            var sampleBuffer: CMSampleBuffer?
            let status = CMSampleBufferCreate(
                allocator: kCFAllocatorDefault, dataBuffer: bb, dataReady: true,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt,
                sampleCount: CMItemCount(frameCount), sampleTimingEntryCount: 1,
                sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
                sampleBufferOut: &sampleBuffer)
            guard status == noErr, let sb = sampleBuffer else {
                throw ExportError.exportFailed("could not create audio sample buffer")
            }
            guard input.append(sb) else {
                throw ExportError.exportFailed("audio append failed")
            }
            written = end
            progress(Double(written) / Double(max(1, total)))
        }
    }

    // MARK: Frame → pixel buffer

    static func pixelBuffer(from image: CGImage, width: Int, height: Int, ciContext: CIContext, hdr10Bit: Bool) -> CVPixelBuffer? {
        if hdr10Bit {
            // 10-bit path: draw through CoreImage into a 10-bit buffer.
            var buffer: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            ]
            guard CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                attrs as CFDictionary, &buffer) == kCVReturnSuccess,
                let pb = buffer else { return nil }
            let ciImage = CIImage(cgImage: image)
            ciContext.render(ciImage, to: pb)
            return pb
        }
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &buffer) == kCVReturnSuccess,
            let pb = buffer else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let context = CGContext(
            data: base, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pb
    }

    static func blankImage(width: Int, height: Int) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue)!
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    static func blankPixelBuffer(width: Int, height: Int, hdr10Bit: Bool) -> CVPixelBuffer? {
        pixelBuffer(from: blankImage(width: width, height: height), width: width, height: height, ciContext: CIContext(options: nil), hdr10Bit: hdr10Bit)
    }
}
