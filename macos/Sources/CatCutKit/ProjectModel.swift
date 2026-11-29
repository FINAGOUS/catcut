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
}

public struct Canvas: Codable, Equatable {
    public var width: Int = 1920
    public var height: Int = 1080
    public var frameRate: Double = 30
    public var background: String = "#000000"
    public init() {}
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

    public init() {}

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
}

public struct TimelineMarker: Codable, Equatable {
    public var timeSeconds: Double = 0
    public var color: String = "#FFD60A"
    public var text: String = ""
    public init() {}
}

public struct Timeline: Codable, Equatable {
    /// Magnetic main storyline: clips abut, no gaps.
    public var mainStoryline: [TimelineClip] = []
    /// Connected clips anchored to a main-storyline frame.
    public var connectedClips: [TimelineClip] = []
    public var roles: [String] = ["dialogue", "music", "effects", "voiceover"]
    public var markers: [TimelineMarker] = []

    public init() {}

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
}

public struct AudioSettings: Codable, Equatable {
    public var masterGainDb: Double = 0
    /// Loudness target, LUFS. S4 acceptance: finished loudness -16 LUFS (+/-0.5).
    public var loudnessTargetLUFS: Double = -16
    public var rolesGainDb: [String: Double] = [:]
    public var duckingEnabled: Bool = false
    public init() {}
}

public struct SubtitleCue: Codable, Equatable {
    public var id: UUID = UUID()
    public var startSeconds: Double = 0
    public var endSeconds: Double = 0
    public var text: String = ""
    public var style: String?
    public init() {}
}

public struct SubtitleSettings: Codable, Equatable {
    public var cues: [SubtitleCue] = []
    public var burnIn: Bool = false
    public var styleName: String?
    public init() {}
}

public struct ProxySettings: Codable, Equatable {
    /// Proxy is ON by default; a missing proxy is a hard error, never a silent
    /// fallback to the original. Export always re-links to original media.
    public var enabled: Bool = true
    /// "720p" or "540p".
    public var tier: String = "720p"
    public var generateInBackground: Bool = true
    public init() {}
}

public struct ProjectSettings: Codable, Equatable {
    public var autosaveIntervalSeconds: Double = 30
    public var cacheDirectory: String?
    public var defaultExportPreset: String?
    public init() {}
}

public struct MacOSSettings: Codable, Equatable {
    public var workspacePreset: String = "edit"
    public var workspace: WorkspaceState = WorkspaceState.default()
    public init() {}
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

    /// Temp file in the same directory + replace/move, so the write is atomic
    /// and stays on the same volume. A previous version is kept as `<file>.bak`.
    private func atomicWrite(data: Data, to url: URL, keepBackup: Bool) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try data.write(to: temp)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.replaceItem(
                    at: url,
                    withItemAt: temp,
                    backupItemName: keepBackup ? url.lastPathComponent + ".bak" : nil,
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
