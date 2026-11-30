import Foundation

// MARK: - Errors

public enum ProjectError: Error, LocalizedError {
    case invalidFormat(found: String?)
    case tooOld(version: Int)
    case tooNew(version: Int)
    case writeRefusedFuture(version: Int)
    case encodingFailed
    case atomicSaveFailed(underlying: Error)

    public var errorDescription: String? {
        switch self {
        case .invalidFormat(let found):
            return "Not a .catcut project (format: \(found ?? "missing"))."
        case .tooOld(let version):
            return "Project version \(version) is too old to read (minimum supported: \(CatCutProject.minimumSupportedVersion))."
        case .tooNew(let version):
            return "Project version \(version) is newer than this build supports (current: \(CatCutProject.currentVersion)). Refusing to read."
        case .writeRefusedFuture(let version):
            return "Refusing to write project version \(version): newer than current \(CatCutProject.currentVersion). Saving would risk corrupting a newer project."
        case .encodingFailed:
            return "Failed to encode project JSON."
        case .atomicSaveFailed(let underlying):
            return "Atomic save failed: \(underlying.localizedDescription)"
        }
    }
}

// MARK: - Lenient decoding
//
// Swift's synthesized Decodable does NOT fall back to a property's default
// value when a key is missing (only Optional properties get that treatment).
// A .catcut file written by an older build — or hand-edited — must still
// load, so every model struct below decodes each key with
// `decodeOrDefault`, falling back to the field default when the key is
// absent or mistyped. Encoding stays synthesized.

extension KeyedDecodingContainer {
    func decodeOrDefault<T: Decodable>(_ type: T.Type, forKey key: Key, default defaultValue: @autoclosure () -> T) -> T {
        guard contains(key) else { return defaultValue() }
        return (try? decode(T.self, forKey: key)) ?? defaultValue()
    }
}

// MARK: - Project model (.catcut JSON v1, same format as v2)

/// Top-level .catcut project. Single-file JSON, `format: "catcut-editor"`,
/// versioned. Unknown fields are ignored with a warning at load time
/// (see `ProjectStore.LoadedProject.warnings`).
public struct CatCutProject: Codable, Equatable {
    public static let formatName = "catcut-editor"
    public static let currentVersion = 1
    public static let minimumSupportedVersion = 1

    public var format: String = formatName
    public var version: Int = currentVersion
    public var name: String = "Untitled"
    public var canvas: Canvas = Canvas()
    public var media: [MediaItem] = []
    public var timeline: Timeline = Timeline()
    public var color: ColorSettings = ColorSettings()
    public var audio: AudioSettings = AudioSettings()
    public var subtitles: SubtitleSettings = SubtitleSettings()
    public var proxy: ProxySettings = ProxySettings()
    public var settings: ProjectSettings = ProjectSettings()
    /// macOS-only fields live under this namespace; shared fields are never polluted.
    public var macos: MacOSSettings = MacOSSettings()

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = c.decodeOrDefault(String.self, forKey: .format, default: Self.formatName)
        version = c.decodeOrDefault(Int.self, forKey: .version, default: Self.currentVersion)
        name = c.decodeOrDefault(String.self, forKey: .name, default: "Untitled")
        canvas = c.decodeOrDefault(Canvas.self, forKey: .canvas, default: Canvas())
        media = c.decodeOrDefault([MediaItem].self, forKey: .media, default: [])
        timeline = c.decodeOrDefault(Timeline.self, forKey: .timeline, default: Timeline())
        color = c.decodeOrDefault(ColorSettings.self, forKey: .color, default: ColorSettings())
        audio = c.decodeOrDefault(AudioSettings.self, forKey: .audio, default: AudioSettings())
        subtitles = c.decodeOrDefault(SubtitleSettings.self, forKey: .subtitles, default: SubtitleSettings())
        proxy = c.decodeOrDefault(ProxySettings.self, forKey: .proxy, default: ProxySettings())
        settings = c.decodeOrDefault(ProjectSettings.self, forKey: .settings, default: ProjectSettings())
        macos = c.decodeOrDefault(MacOSSettings.self, forKey: .macos, default: MacOSSettings())
    }
}

public struct Canvas: Codable, Equatable {
    public var width: Int = 1920
    public var height: Int = 1080
    public var frameRate: Double = 30
    public var background: String = "#000000"
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = c.decodeOrDefault(Int.self, forKey: .width, default: 1920)
        height = c.decodeOrDefault(Int.self, forKey: .height, default: 1080)
        frameRate = c.decodeOrDefault(Double.self, forKey: .frameRate, default: 30)
        background = c.decodeOrDefault(String.self, forKey: .background, default: "#000000")
    }
}

public enum MediaKind: String, Codable {
    case video, audio, image, other
}

public struct MediaItem: Codable, Equatable {
    public var id: UUID = UUID()
    public var name: String = ""
    /// External reference: absolute path, or path relative to the project file.
    public var path: String = ""
    public var kind: MediaKind = .video
    public var durationSeconds: Double?
    public var width: Int?
    public var height: Int?
    public var frameRate: Double?
    public var codec: String?
    public var fileSize: Int64?
    /// SHA-256 hex of the file contents (see `MediaHash`).
    public var fileHash: String?
    /// Small assets may be embedded instead of referenced.
    public var embedded: Bool = false
    // S1 media-pipeline fields (all optional/defaulted; v1 format unchanged).
    /// Warnings recorded at probe time (missing metadata, estimates used).
    public var probeWarnings: [String] = []
    /// Proxy tier used for this item ("720p" / "540p"), nil if no proxy yet.
    public var proxyTier: String? = nil
    /// Absolute path of the generated proxy file, if any.
    public var proxyPath: String? = nil
    /// ProxyStatus.rawValue ("notStarted" / "generating" / "ready" / ...).
    public var proxyStatusRaw: String = "notStarted"
    public var thumbnailCached: Bool = false
    public var waveformCached: Bool = false
    /// Original path when this item came from a transcode.
    public var transcodedFrom: String? = nil
    // S8 media-library fields (all optional/defaulted; v1 format unchanged).
    /// Bin (folder) this item belongs to, nil = library root.
    public var binID: UUID? = nil
    /// Normalized keywords (lowercased, trimmed, deduplicated).
    public var keywords: [String] = []
    /// Star rating, 0...5.
    public var rating: Int = 0
    public var isFavorite: Bool = false
    /// Metadata panel fields: scene / take / free-text notes.
    public var scene: String? = nil
    public var take: String? = nil
    public var notes: String? = nil
    /// Absolute path of the generated optimized-media file, if any.
    public var optimizedMediaPath: String? = nil
    /// Optimized-media kind display name ("ProRes Proxy" / "ProRes 422").
    public var optimizedMediaKind: String? = nil
    /// OptimizedMediaStatus.rawValue ("notStarted" / "generating" / "ready" / "failed" / "unavailable").
    public var optimizedMediaStatusRaw: String = "notStarted"

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decodeOrDefault(UUID.self, forKey: .id, default: UUID())
        name = c.decodeOrDefault(String.self, forKey: .name, default: "")
        path = c.decodeOrDefault(String.self, forKey: .path, default: "")
        kind = c.decodeOrDefault(MediaKind.self, forKey: .kind, default: .video)
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        frameRate = try c.decodeIfPresent(Double.self, forKey: .frameRate)
        codec = try c.decodeIfPresent(String.self, forKey: .codec)
        fileSize = try c.decodeIfPresent(Int64.self, forKey: .fileSize)
        fileHash = try c.decodeIfPresent(String.self, forKey: .fileHash)
        embedded = c.decodeOrDefault(Bool.self, forKey: .embedded, default: false)
        probeWarnings = c.decodeOrDefault([String].self, forKey: .probeWarnings, default: [])
        proxyTier = try c.decodeIfPresent(String.self, forKey: .proxyTier)
        proxyPath = try c.decodeIfPresent(String.self, forKey: .proxyPath)
        proxyStatusRaw = c.decodeOrDefault(String.self, forKey: .proxyStatusRaw, default: "notStarted")
        thumbnailCached = c.decodeOrDefault(Bool.self, forKey: .thumbnailCached, default: false)
        waveformCached = c.decodeOrDefault(Bool.self, forKey: .waveformCached, default: false)
        transcodedFrom = try c.decodeIfPresent(String.self, forKey: .transcodedFrom)
        binID = try c.decodeIfPresent(UUID.self, forKey: .binID)
        keywords = c.decodeOrDefault([String].self, forKey: .keywords, default: [])
        rating = c.decodeOrDefault(Int.self, forKey: .rating, default: 0)
        isFavorite = c.decodeOrDefault(Bool.self, forKey: .isFavorite, default: false)
        scene = try c.decodeIfPresent(String.self, forKey: .scene)
        take = try c.decodeIfPresent(String.self, forKey: .take)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        optimizedMediaPath = try c.decodeIfPresent(String.self, forKey: .optimizedMediaPath)
        optimizedMediaKind = try c.decodeIfPresent(String.self, forKey: .optimizedMediaKind)
        optimizedMediaStatusRaw = c.decodeOrDefault(String.self, forKey: .optimizedMediaStatusRaw, default: "notStarted")
    }

    /// Resolves `path` against the project directory for relative paths.
    public func resolvedURL(projectDirectory: URL) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return projectDirectory.appendingPathComponent(path)
    }
}

public struct TimelineClip: Codable, Equatable {
    public var id: UUID = UUID()
    public var mediaId: UUID?
    public var name: String = ""
    public var track: Int = 0
    /// Role: dialogue / music / effects / voiceover (custom roles allowed).
    public var role: String = "dialogue"
    public var startSeconds: Double = 0
    public var durationSeconds: Double = 0
    public var inSeconds: Double = 0
    public var outSeconds: Double = 0
    public var enabled: Bool = true
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decodeOrDefault(UUID.self, forKey: .id, default: UUID())
        mediaId = try c.decodeIfPresent(UUID.self, forKey: .mediaId)
        name = c.decodeOrDefault(String.self, forKey: .name, default: "")
        track = c.decodeOrDefault(Int.self, forKey: .track, default: 0)
        role = c.decodeOrDefault(String.self, forKey: .role, default: "dialogue")
        startSeconds = c.decodeOrDefault(Double.self, forKey: .startSeconds, default: 0)
        durationSeconds = c.decodeOrDefault(Double.self, forKey: .durationSeconds, default: 0)
        inSeconds = c.decodeOrDefault(Double.self, forKey: .inSeconds, default: 0)
        outSeconds = c.decodeOrDefault(Double.self, forKey: .outSeconds, default: 0)
        enabled = c.decodeOrDefault(Bool.self, forKey: .enabled, default: true)
    }
}

public struct TimelineMarker: Codable, Equatable {
    public var timeSeconds: Double = 0
    public var color: String = "#FFD60A"
    public var text: String = ""

    public init(timeSeconds: Double = 0, color: String = "#FFD60A", text: String = "") {
        self.timeSeconds = timeSeconds
        self.color = color
        self.text = text
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        timeSeconds = c.decodeOrDefault(Double.self, forKey: .timeSeconds, default: 0)
        color = c.decodeOrDefault(String.self, forKey: .color, default: "#FFD60A")
        text = c.decodeOrDefault(String.self, forKey: .text, default: "")
    }
}

public struct Timeline: Codable, Equatable {
    /// Magnetic main storyline: clips abut, no gaps.
    public var mainStoryline: [TimelineClip] = []
    /// Connected clips anchored to a main-storyline frame.
    public var connectedClips: [TimelineClip] = []
    public var roles: [String] = ["dialogue", "music", "effects", "voiceover"]
    public var markers: [TimelineMarker] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mainStoryline = c.decodeOrDefault([TimelineClip].self, forKey: .mainStoryline, default: [])
        connectedClips = c.decodeOrDefault([TimelineClip].self, forKey: .connectedClips, default: [])
        roles = c.decodeOrDefault([String].self, forKey: .roles, default: ["dialogue", "music", "effects", "voiceover"])
        markers = c.decodeOrDefault([TimelineMarker].self, forKey: .markers, default: [])
    }

    /// Main-storyline clips abut, so total duration is the sum.
    public var mainStorylineDurationSeconds: Double {
        mainStoryline.reduce(0) { $0 + $1.durationSeconds }
    }
}

public struct ColorSettings: Codable, Equatable {
    public var brightness: Double = 0
    public var contrast: Double = 1
    public var saturation: Double = 1
    public var temperature: Double = 0
    public var lutPath: String?
    public var presetName: String?
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        brightness = c.decodeOrDefault(Double.self, forKey: .brightness, default: 0)
        contrast = c.decodeOrDefault(Double.self, forKey: .contrast, default: 1)
        saturation = c.decodeOrDefault(Double.self, forKey: .saturation, default: 1)
        temperature = c.decodeOrDefault(Double.self, forKey: .temperature, default: 0)
        lutPath = try c.decodeIfPresent(String.self, forKey: .lutPath)
        presetName = try c.decodeIfPresent(String.self, forKey: .presetName)
    }
}

public struct AudioSettings: Codable, Equatable {
    public var masterGainDb: Double = 0
    /// Loudness target, LUFS. S4 acceptance: finished loudness -16 LUFS (+/-0.5).
    public var loudnessTargetLUFS: Double = -16
    public var rolesGainDb: [String: Double] = [:]
    public var duckingEnabled: Bool = false
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        masterGainDb = c.decodeOrDefault(Double.self, forKey: .masterGainDb, default: 0)
        loudnessTargetLUFS = c.decodeOrDefault(Double.self, forKey: .loudnessTargetLUFS, default: -16)
        rolesGainDb = c.decodeOrDefault([String: Double].self, forKey: .rolesGainDb, default: [:])
        duckingEnabled = c.decodeOrDefault(Bool.self, forKey: .duckingEnabled, default: false)
    }
}

public struct SubtitleCue: Codable, Equatable {
    public var id: UUID = UUID()
    public var startSeconds: Double = 0
    public var endSeconds: Double = 0
    /// Primary-language text, stored under the S3 key `text` for backward
    /// compatibility with existing project JSON.
    public var text: String = ""
    public var style: String?
    /// Second-language line for dual subtitles; nil means single-language.
    public var secondary: String? = nil
    /// Word-level timestamps (S10): written by auto-subtitle
    /// transcription and hand editing; nil means the cue has no word
    /// timings (old projects, hand-typed cues). Karaoke burn-in and
    /// text-based cutting use these when present.
    public var words: [WordTimestamp]? = nil

    /// Dual-subtitle alias for `text`: the primary-language line.
    public var primary: String {
        get { text }
        set { text = newValue }
    }

    public init(
        id: UUID = UUID(),
        startSeconds: Double = 0,
        endSeconds: Double = 0,
        text: String = "",
        style: String? = nil,
        secondary: String? = nil,
        words: [WordTimestamp]? = nil
    ) {
        self.id = id
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
        self.style = style
        self.secondary = secondary
        self.words = words
    }

    /// Dual-subtitle convenience init: `primary` is the primary-language line.
    public init(startSeconds: Double, endSeconds: Double, primary: String, secondary: String? = nil) {
        self.init(startSeconds: startSeconds, endSeconds: endSeconds, text: primary, secondary: secondary)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decodeOrDefault(UUID.self, forKey: .id, default: UUID())
        startSeconds = c.decodeOrDefault(Double.self, forKey: .startSeconds, default: 0)
        endSeconds = c.decodeOrDefault(Double.self, forKey: .endSeconds, default: 0)
        text = c.decodeOrDefault(String.self, forKey: .text, default: "")
        style = try c.decodeIfPresent(String.self, forKey: .style)
        secondary = try c.decodeIfPresent(String.self, forKey: .secondary)
        words = try c.decodeIfPresent([WordTimestamp].self, forKey: .words)
    }

    public var durationSeconds: Double { max(0, endSeconds - startSeconds) }
    public func contains(_ time: Double) -> Bool { time >= startSeconds && time < endSeconds }
}

public struct SubtitleSettings: Codable, Equatable {
    public var cues: [SubtitleCue] = []
    public var burnIn: Bool = false
    public var styleName: String?
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cues = c.decodeOrDefault([SubtitleCue].self, forKey: .cues, default: [])
        burnIn = c.decodeOrDefault(Bool.self, forKey: .burnIn, default: false)
        styleName = try c.decodeIfPresent(String.self, forKey: .styleName)
    }
}

public struct ProxySettings: Codable, Equatable {
    /// Proxy is ON by default; a missing proxy is a hard error, never a silent
    /// fallback to the original. Export always re-links to original media.
    public var enabled: Bool = true
    /// "720p" or "540p".
    public var tier: String = "720p"
    public var generateInBackground: Bool = true
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.decodeOrDefault(Bool.self, forKey: .enabled, default: true)
        tier = c.decodeOrDefault(String.self, forKey: .tier, default: "720p")
        generateInBackground = c.decodeOrDefault(Bool.self, forKey: .generateInBackground, default: true)
    }
}

public struct ProjectSettings: Codable, Equatable {
    public var autosaveIntervalSeconds: Double = 30
    public var cacheDirectory: String?
    public var defaultExportPreset: String?
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autosaveIntervalSeconds = c.decodeOrDefault(Double.self, forKey: .autosaveIntervalSeconds, default: 30)
        cacheDirectory = try c.decodeIfPresent(String.self, forKey: .cacheDirectory)
        defaultExportPreset = try c.decodeIfPresent(String.self, forKey: .defaultExportPreset)
    }
}

public struct MacOSSettings: Codable, Equatable {
    public var workspacePreset: String = "edit"
    public var workspace: WorkspaceState = WorkspaceState.default()
    /// AI effects registered on the document (reframe / sticker
    /// follow / clone / Morph Cut, S7). S10: the S0 project now
    /// carries them so saving a .catcut file no longer drops them —
    /// before this they lived only on the in-memory TimelineDocument.
    /// Nil means no AI effects; old projects decode to nil.
    public var aiEffects: AIEffects? = nil
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workspacePreset = c.decodeOrDefault(String.self, forKey: .workspacePreset, default: "edit")
        workspace = c.decodeOrDefault(WorkspaceState.self, forKey: .workspace, default: WorkspaceState.default())
        aiEffects = try c.decodeIfPresent(AIEffects.self, forKey: .aiEffects)
    }
}

// MARK: - Store: load / atomic save / autosave

public final class ProjectStore {
    public struct LoadedProject {
        public var project: CatCutProject
        public var warnings: [String]
    }

    private static let knownTopLevelKeys: Set<String> = [
        "format", "version", "name", "canvas", "media", "timeline",
        "color", "audio", "subtitles", "proxy", "settings", "macos",
    ]
    private static let knownMediaKeys: Set<String> = [
        "id", "name", "path", "kind", "durationSeconds", "width", "height",
        "frameRate", "codec", "fileSize", "fileHash", "embedded",
        "probeWarnings", "proxyTier", "proxyPath", "proxyStatusRaw",
        "thumbnailCached", "waveformCached", "transcodedFrom",
        "binID", "keywords", "rating", "isFavorite", "scene", "take", "notes",
        "optimizedMediaPath", "optimizedMediaKind", "optimizedMediaStatusRaw",
    ]

    public init() {}

    /// Loads a .catcut file. Too-old versions are refused, too-new versions are
    /// refused, unknown fields are ignored and reported in `warnings`.
    public func load(from url: URL) throws -> LoadedProject {
        let data = try Data(contentsOf: url)
        guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProjectError.invalidFormat(found: nil)
        }
        let format = raw["format"] as? String
        guard format == CatCutProject.formatName else {
            throw ProjectError.invalidFormat(found: format)
        }
        let version = raw["version"] as? Int ?? 0
        if version < CatCutProject.minimumSupportedVersion {
            throw ProjectError.tooOld(version: version)
        }
        if version > CatCutProject.currentVersion {
            throw ProjectError.tooNew(version: version)
        }
        var warnings: [String] = []
        for key in raw.keys where !Self.knownTopLevelKeys.contains(key) {
            warnings.append("Unknown top-level field ignored: \(key)")
        }
        if let mediaRaw = raw["media"] as? [[String: Any]] {
            for item in mediaRaw {
                for key in item.keys where !Self.knownMediaKeys.contains(key) {
                    warnings.append("Unknown media field ignored: \(key)")
                }
            }
        }
        let project = try JSONDecoder().decode(CatCutProject.self, from: data)
        return LoadedProject(project: project, warnings: warnings)
    }

    /// Saves atomically (temp file + move) with a previous-version backup.
    /// Refuses to write a future version.
    public func save(_ project: CatCutProject, to url: URL) throws {
        guard project.version <= CatCutProject.currentVersion else {
            throw ProjectError.writeRefusedFuture(version: project.version)
        }
        let data = try encode(project)
        try atomicWrite(data: data, to: url, keepBackup: true)
    }

    /// Document-aware save: stores the live AI-effects state (upscale
    /// mode, denoised segments, karaoke word timings) into the project
    /// before encoding, so S7 plans survive a save/load round-trip.
    public func save(_ project: CatCutProject, document: TimelineDocument, to url: URL) throws {
        var project = project
        project.storeAIEffects(from: document)
        try save(project, to: url)
    }

    /// Document-aware load: restores the AI-effects state saved by
    /// `save(_:document:to:)` into the live document.
    public func load(from url: URL, into document: inout TimelineDocument) throws -> LoadedProject {
        let loaded = try load(from: url)
        loaded.project.restoreAIEffects(to: &document)
        return loaded
    }

    /// Autosave writes a sidecar `<name>.autosave.catcut` next to the project.
    /// It never touches the main file or its backup chain.
    public func autosave(_ project: CatCutProject, for url: URL) throws {
        guard project.version <= CatCutProject.currentVersion else {
            throw ProjectError.writeRefusedFuture(version: project.version)
        }
        let data = try encode(project)
        try atomicWrite(data: data, to: autosaveURL(for: url), keepBackup: false)
    }

    public func autosaveURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("autosave.catcut")
    }

    /// Media items whose referenced file does not exist on disk.
    public func missingMedia(in project: CatCutProject, projectDirectory: URL) -> [MediaItem] {
        project.media.filter { item in
            !FileManager.default.fileExists(atPath: item.resolvedURL(projectDirectory: projectDirectory).path)
        }
    }

    private func encode(_ project: CatCutProject) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            return try encoder.encode(project)
        } catch {
            throw ProjectError.encodingFailed
        }
    }

    /// Temp file in the same directory + atomic replace, so the write stays on
    /// the same volume and a crash mid-save cannot corrupt the project.
    /// The previous version is kept as `<file>.bak` (copied explicitly before
    /// the replace — `replaceItem`'s own backup naming is not relied upon).
    private func atomicWrite(data: Data, to url: URL, keepBackup: Bool) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try data.write(to: temp)
            if FileManager.default.fileExists(atPath: url.path) {
                if keepBackup {
                    let backup = URL(fileURLWithPath: url.path + ".bak")
                    if FileManager.default.fileExists(atPath: backup.path) {
                        try FileManager.default.removeItem(at: backup)
                    }
                    try FileManager.default.copyItem(at: url, to: backup)
                }
                try FileManager.default.replaceItem(
                    at: url,
                    withItemAt: temp,
                    backupItemName: nil,
                    options: [],
                    resultingItemURL: nil
                )
            } else {
                try FileManager.default.moveItem(at: temp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw ProjectError.atomicSaveFailed(underlying: error)
        }
    }
}
