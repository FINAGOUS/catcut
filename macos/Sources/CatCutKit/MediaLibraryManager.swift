import Foundation

// MARK: - Media-library management (plan §1.0-7)
//
// Model-level library organization built on the existing MediaItem model
// (see ProjectModel.swift): bins, keywords, star ratings, favorites, smart
// selects, the metadata panel model, ALE export, subclips, and
// archive / consolidate / backup + offline-media relink.
//
// This manager is deliberately UI-free and takes `[MediaItem]` as input:
// the store owns the items, the manager owns the organization around them.
// Item fields (binID / keywords / rating / isFavorite / scene / take /
// notes) live on MediaItem so they persist in the .catcut project JSON.

public enum MediaLibraryError: Error, LocalizedError {
    case invalidSubclipRange(detail: String)
    case binNotFound(id: UUID)
    case smartSelectNotFound(id: UUID)

    public var errorDescription: String? {
        switch self {
        case .invalidSubclipRange(let detail):
            return "Invalid subclip range: \(detail)"
        case .binNotFound(let id):
            return "Bin not found: \(id.uuidString)"
        case .smartSelectNotFound(let id):
            return "Smart select not found: \(id.uuidString)"
        }
    }
}

// MARK: - Bins

public struct MediaBin: Codable, Equatable {
    public var id: UUID
    public var name: String
    /// Nil = top-level bin.
    public var parentID: UUID?

    public init(id: UUID = UUID(), name: String, parentID: UUID? = nil) {
        self.id = id
        self.name = name
        self.parentID = parentID
    }
}

// MARK: - Metadata panel model

/// What the metadata panel shows/edits for one item. Scene / take /
/// keywords / notes are stored on the MediaItem itself; this struct is the
/// panel's single read/write model so the panel never touches raw fields.
public struct MediaMetadata: Codable, Equatable {
    public var scene: String?
    public var take: String?
    public var keywords: [String]
    public var notes: String?

    public init(scene: String? = nil, take: String? = nil, keywords: [String] = [], notes: String? = nil) {
        self.scene = scene
        self.take = take
        self.keywords = keywords
        self.notes = notes
    }
}

// MARK: - Smart selects

/// Predicate-based collection. Evaluated against a MediaItem; a smart
/// select never stores item IDs, so it stays correct as items change.
public indirect enum SmartSelectPredicate: Codable, Equatable {
    case keyword(String)
    case ratingAtLeast(Int)
    case favorite
    case kind(MediaKind)
    case bin(UUID)
    case durationLongerThan(Double)
    case durationShorterThan(Double)
    case nameContains(String)
    case and([SmartSelectPredicate])
    case or([SmartSelectPredicate])
    case not(SmartSelectPredicate)

    public func matches(_ item: MediaItem) -> Bool {
        switch self {
        case .keyword(let keyword):
            let wanted = SmartSelectPredicate.normalizedKeyword(keyword)
            return item.keywords.map(SmartSelectPredicate.normalizedKeyword).contains(wanted)
        case .ratingAtLeast(let minimum):
            return item.rating >= minimum
        case .favorite:
            return item.isFavorite
        case .kind(let kind):
            return item.kind == kind
        case .bin(let binID):
            return item.binID == binID
        case .durationLongerThan(let seconds):
            return (item.durationSeconds ?? 0) > seconds
        case .durationShorterThan(let seconds):
            return (item.durationSeconds ?? 0) < seconds
        case .nameContains(let text):
            return item.name.localizedCaseInsensitiveContains(text)
        case .and(let predicates):
            return predicates.allSatisfy { $0.matches(item) }
        case .or(let predicates):
            return predicates.contains { $0.matches(item) }
        case .not(let predicate):
            return !predicate.matches(item)
        }
    }

    public static func normalizedKeyword(_ keyword: String) -> String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

public struct SmartSelect: Codable, Equatable {
    public var id: UUID
    public var name: String
    public var predicate: SmartSelectPredicate

    public init(id: UUID = UUID(), name: String, predicate: SmartSelectPredicate) {
        self.id = id
        self.name = name
        self.predicate = predicate
    }
}

// MARK: - Subclips

/// A subclip is a reference-only range into a master clip: no media is
/// copied, only (masterItemID, in, out) is stored.
public struct SubClip: Codable, Equatable {
    public var id: UUID
    public var masterItemID: UUID
    public var name: String
    public var inSeconds: Double
    public var outSeconds: Double

    public init(id: UUID = UUID(), masterItemID: UUID, name: String, inSeconds: Double, outSeconds: Double) {
        self.id = id
        self.masterItemID = masterItemID
        self.name = name
        self.inSeconds = inSeconds
        self.outSeconds = outSeconds
    }

    public var durationSeconds: Double { max(0, outSeconds - inSeconds) }

    /// The timeline clip this subclip represents: same media, source
    /// window limited to [in, out].
    public func timelineClip(track: Int = 0, startSeconds: Double = 0) -> TimelineClip {
        var clip = TimelineClip()
        clip.mediaId = masterItemID
        clip.name = name
        clip.track = track
        clip.startSeconds = startSeconds
        clip.durationSeconds = durationSeconds
        clip.inSeconds = inSeconds
        clip.outSeconds = outSeconds
        return clip
    }
}

// MARK: - Archive / consolidate / backup / relink reports

public struct ConsolidateReport {
    public var copied: [(source: URL, destination: URL, bytes: Int64)]
    public var missing: [MediaItem]
    public var failed: [(item: MediaItem, reason: String)]
    public var totalBytesCopied: Int64 { copied.reduce(0) { $0 + $1.bytes } }
}

public struct ArchiveManifest: Codable {
    public var createdAt: Date
    public var itemCount: Int
    public var files: [String]
    public var totalBytes: Int64
}

public struct ArchiveReport {
    public var manifestURL: URL
    public var manifest: ArchiveManifest
    public var mediaCopied: Int
    public var mediaMissing: [MediaItem]
    public var projectCopied: Bool
}

public struct BackupReport {
    public var copiedFiles: Int
    public var totalBytesCopied: Int64
    public var missingOriginals: [MediaItem]
}

public struct RelinkCandidate {
    public var url: URL
    /// Probed duration; nil when the candidate has not been probed.
    public var durationSeconds: Double?

    public init(url: URL, durationSeconds: Double? = nil) {
        self.url = url
        self.durationSeconds = durationSeconds
    }
}

public struct RelinkMatch {
    public var itemID: UUID
    public var candidateURL: URL
    /// |candidate − item| duration in seconds; nil for a filename-only
    /// match (one side had no duration).
    public var durationDeltaSeconds: Double?
}

public struct RelinkReport {
    public var matched: [RelinkMatch]
    public var unmatched: [MediaItem]
}

// MARK: - Manager

public final class MediaLibraryManager {
    public private(set) var bins: [MediaBin] = []
    public private(set) var smartSelects: [SmartSelect] = []
    public private(set) var subclips: [SubClip] = []

    public init() {}

    // MARK: Bins

    @discardableResult
    public func createBin(name: String, parentID: UUID? = nil) throws -> MediaBin {
        if let parentID, !bins.contains(where: { $0.id == parentID }) {
            throw MediaLibraryError.binNotFound(id: parentID)
        }
        let bin = MediaBin(name: name, parentID: parentID)
        bins.append(bin)
        return bin
    }

    public func renameBin(id: UUID, to name: String) throws {
        guard let idx = bins.firstIndex(where: { $0.id == id }) else {
            throw MediaLibraryError.binNotFound(id: id)
        }
        bins[idx].name = name
    }

    /// Deletes a bin. Child bins are reparented to the deleted bin's parent
    /// (or top level); items in the bin are NOT deleted — their binID is
    /// cleared so they fall back to the library root. Returns the items
    /// that were unassigned.
    @discardableResult
    public func deleteBin(id: UUID, items: inout [MediaItem]) throws -> [MediaItem] {
        guard let idx = bins.firstIndex(where: { $0.id == id }) else {
            throw MediaLibraryError.binNotFound(id: id)
        }
        let parentID = bins[idx].parentID
        bins.remove(at: idx)
        for i in bins.indices where bins[i].parentID == id {
            bins[i].parentID = parentID
        }
        var unassigned: [MediaItem] = []
        for i in items.indices where items[i].binID == id {
            items[i].binID = nil
            unassigned.append(items[i])
        }
        return unassigned
    }

    public func items(inBin binID: UUID?, from items: [MediaItem]) -> [MediaItem] {
        items.filter { $0.binID == binID }
    }

    /// "Parent / Child / Grandchild" path for a bin, or nil when unknown.
    public func binPath(for binID: UUID) -> String? {
        var names: [String] = []
        var current: UUID? = binID
        var guardCount = 0
        while let id = current, guardCount < 64 {
            guardCount += 1
            guard let bin = bins.first(where: { $0.id == id }) else { return nil }
            names.insert(bin.name, at: 0)
            current = bin.parentID
        }
        return names.joined(separator: " / ")
    }

    // MARK: Keywords / ratings / favorites (item fields, normalized here)

    /// Adds a keyword to an item: trimmed, lowercased, deduplicated.
    /// Returns true when the keyword was actually added.
    @discardableResult
    public func addKeyword(_ keyword: String, to item: inout MediaItem) -> Bool {
        let normalized = SmartSelectPredicate.normalizedKeyword(keyword)
        guard !normalized.isEmpty,
              !item.keywords.map(SmartSelectPredicate.normalizedKeyword).contains(normalized) else {
            return false
        }
        item.keywords.append(normalized)
        return true
    }

    @discardableResult
    public func removeKeyword(_ keyword: String, from item: inout MediaItem) -> Bool {
        let normalized = SmartSelectPredicate.normalizedKeyword(keyword)
        let before = item.keywords.count
        item.keywords.removeAll { SmartSelectPredicate.normalizedKeyword($0) == normalized }
        return item.keywords.count < before
    }

    /// Star rating, clamped to 0...5.
    public func setRating(_ rating: Int, for item: inout MediaItem) {
        item.rating = min(5, max(0, rating))
    }

    public func toggleFavorite(for item: inout MediaItem) {
        item.isFavorite.toggle()
    }

    // MARK: Smart selects

    @discardableResult
    public func createSmartSelect(name: String, predicate: SmartSelectPredicate) -> SmartSelect {
        let select = SmartSelect(name: name, predicate: predicate)
        smartSelects.append(select)
        return select
    }

    public func deleteSmartSelect(id: UUID) throws {
        guard let idx = smartSelects.firstIndex(where: { $0.id == id }) else {
            throw MediaLibraryError.smartSelectNotFound(id: id)
        }
        smartSelects.remove(at: idx)
    }

    public func items(matching select: SmartSelect, from items: [MediaItem]) -> [MediaItem] {
        items.filter { select.predicate.matches($0) }
    }

    public func items(matching predicate: SmartSelectPredicate, from items: [MediaItem]) -> [MediaItem] {
        items.filter { predicate.matches($0) }
    }

    // MARK: Metadata panel model

    public func metadata(for item: MediaItem) -> MediaMetadata {
        MediaMetadata(scene: item.scene, take: item.take, keywords: item.keywords, notes: item.notes)
    }

    /// Writes a panel model back onto the item (keywords normalized +
    /// deduplicated, as in addKeyword).
    public func applyMetadata(_ metadata: MediaMetadata, to item: inout MediaItem) {
        item.scene = metadata.scene?.isEmpty == true ? nil : metadata.scene
        item.take = metadata.take?.isEmpty == true ? nil : metadata.take
        var seen = Set<String>()
        item.keywords = metadata.keywords
            .map(SmartSelectPredicate.normalizedKeyword)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        item.notes = metadata.notes?.isEmpty == true ? nil : metadata.notes
    }

    // MARK: ALE export (Avid Log Exchange)

    /// ALE text for `items`. Start timecode defaults to 01:00:00:00 (Avid
    /// convention); End = Start + duration; Duration is a timecode too.
    /// FPS comes from each item's frame rate, defaulting to 30.
    public func aleText(for items: [MediaItem]) -> String {
        let fields = ["Name", "Start", "End", "Duration", "Tracks", "Tape", "Scene", "Take", "FPS", "Keywords", "Notes"]
        var lines: [String] = []
        lines.append("Heading")
        for field in fields {
            lines.append("FIELD")
            lines.append(field)
        }
        lines.append("Column")
        lines.append(fields.joined(separator: "\t"))
        lines.append("Data")
        for item in items {
            let fps = item.frameRate ?? 30
            let duration = item.durationSeconds ?? 0
            let start = Self.timecode(seconds: 3600, fps: fps)
            let end = Self.timecode(seconds: 3600 + duration, fps: fps)
            let values: [String] = [
                Self.aleField(item.name),
                start,
                end,
                Self.timecode(seconds: duration, fps: fps),
                item.kind == .audio ? "A1" : "V1A1",
                Self.aleField(item.name),
                Self.aleField(item.scene ?? ""),
                Self.aleField(item.take ?? ""),
                String(format: "%g", fps),
                Self.aleField(item.keywords.joined(separator: ", ")),
                Self.aleField(item.notes ?? ""),
            ]
            lines.append(values.joined(separator: "\t"))
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// HH:MM:SS:FF at `fps` (frames rounded to the nearest frame).
    public static func timecode(seconds: Double, fps: Double) -> String {
        let fpsInt = max(1, Int(fps.rounded()))
        let totalFrames = Int((seconds * Double(fpsInt)).rounded())
        let frames = totalFrames % fpsInt
        let totalSeconds = totalFrames / fpsInt
        let s = totalSeconds % 60
        let m = (totalSeconds / 60) % 60
        let h = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d:%02d", h, m, s, frames)
    }

    private static func aleField(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    // MARK: Subclips

    /// Creates a reference-only subclip. The range must satisfy
    /// 0 ≤ in < out ≤ master duration (when the master duration is known).
    @discardableResult
    public func createSubclip(
        master: MediaItem, name: String, inSeconds: Double, outSeconds: Double
    ) throws -> SubClip {
        guard inSeconds >= 0 else {
            throw MediaLibraryError.invalidSubclipRange(detail: "in (\(inSeconds)s) is before 0")
        }
        guard outSeconds > inSeconds else {
            throw MediaLibraryError.invalidSubclipRange(
                detail: "out (\(outSeconds)s) must be after in (\(inSeconds)s)")
        }
        if let duration = master.durationSeconds, outSeconds > duration {
            throw MediaLibraryError.invalidSubclipRange(
                detail: "out (\(outSeconds)s) is past the master duration (\(duration)s)")
        }
        let subclip = SubClip(masterItemID: master.id, name: name, inSeconds: inSeconds, outSeconds: outSeconds)
        subclips.append(subclip)
        return subclip
    }

    public func subclips(forMaster masterID: UUID) -> [SubClip] {
        subclips.filter { $0.masterItemID == masterID }
    }

    // MARK: Consolidate / archive / backup

    /// Copies every existing original into `<directory>/Media/`, leaving
    /// the project untouched. Missing files are reported, never fatal.
    /// Name collisions get a numeric suffix so no file is overwritten.
    public func consolidate(items: [MediaItem], to directory: URL) -> ConsolidateReport {
        let mediaDir = directory.appendingPathComponent("Media")
        try? FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        var copied: [(source: URL, destination: URL, bytes: Int64)] = []
        var missing: [MediaItem] = []
        var failed: [(item: MediaItem, reason: String)] = []
        for item in items {
            let source = URL(fileURLWithPath: item.path)
            guard FileManager.default.fileExists(atPath: source.path) else {
                missing.append(item)
                continue
            }
            let dest = uniqueDestination(for: source.lastPathComponent, in: mediaDir)
            do {
                try FileManager.default.copyItem(at: source, to: dest)
                let bytes = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
                copied.append((source: source, destination: dest, bytes: bytes))
            } catch {
                failed.append((item: item, reason: error.localizedDescription))
            }
        }
        return ConsolidateReport(copied: copied, missing: missing, failed: failed)
    }

    /// Archive = consolidate + a manifest JSON + an optional copy of the
    /// project file bytes. The manifest is the paper trail of what was kept.
    public func archive(
        items: [MediaItem], projectData: Data?, to directory: URL
    ) -> ArchiveReport {
        let result = consolidate(items: items, to: directory)
        var projectCopied = false
        if let projectData {
            let projectURL = directory.appendingPathComponent("project.catcut")
            if (try? projectData.write(to: projectURL)) != nil {
                projectCopied = true
            }
        }
        let manifest = ArchiveManifest(
            createdAt: Date(),
            itemCount: items.count,
            files: result.copied.map { $0.destination.lastPathComponent },
            totalBytes: result.totalBytesCopied)
        let manifestURL = directory.appendingPathComponent("ArchiveManifest.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: manifestURL)
        }
        return ArchiveReport(
            manifestURL: manifestURL,
            manifest: manifest,
            mediaCopied: result.copied.count,
            mediaMissing: result.missing,
            projectCopied: projectCopied)
    }

    /// Backup copies originals plus any generated proxies and optimized
    /// media that exist on disk, into Media/ / Proxies/ / Optimized/.
    public func backup(items: [MediaItem], to directory: URL) -> BackupReport {
        var copiedFiles = 0
        var totalBytes: Int64 = 0
        var missingOriginals: [MediaItem] = []
        let mediaDir = directory.appendingPathComponent("Media")
        let proxiesDir = directory.appendingPathComponent("Proxies")
        let optimizedDir = directory.appendingPathComponent("Optimized")
        for dir in [mediaDir, proxiesDir, optimizedDir] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for item in items {
            let source = URL(fileURLWithPath: item.path)
            guard FileManager.default.fileExists(atPath: source.path) else {
                missingOriginals.append(item)
                continue
            }
            let dest = uniqueDestination(for: source.lastPathComponent, in: mediaDir)
            if (try? FileManager.default.copyItem(at: source, to: dest)) != nil {
                copiedFiles += 1
                totalBytes += (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
            }
            for extra in [item.proxyPath, item.optimizedMediaPath].compactMap({ $0 }) {
                let extraURL = URL(fileURLWithPath: extra)
                guard FileManager.default.fileExists(atPath: extraURL.path) else { continue }
                let targetDir = extra == item.proxyPath ? proxiesDir : optimizedDir
                let extraDest = uniqueDestination(for: extraURL.lastPathComponent, in: targetDir)
                if (try? FileManager.default.copyItem(at: extraURL, to: extraDest)) != nil {
                    copiedFiles += 1
                    totalBytes += (try? FileManager.default.attributesOfItem(atPath: extraDest.path)[.size] as? Int64) ?? 0
                }
            }
        }
        return BackupReport(copiedFiles: copiedFiles, totalBytesCopied: totalBytes, missingOriginals: missingOriginals)
    }

    private func uniqueDestination(for filename: String, in directory: URL) -> URL {
        var dest = directory.appendingPathComponent(filename)
        var counter = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            let stem = (filename as NSString).deletingPathExtension
            let ext = (filename as NSString).pathExtension
            let numbered = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            dest = directory.appendingPathComponent(numbered)
            counter += 1
        }
        return dest
    }

    // MARK: Offline-media relink

    /// Best match for one item: same filename (case-insensitive) AND
    /// duration within ±`tolerance` seconds when both durations are known.
    /// When either side has no duration the match is filename-only
    /// (durationDeltaSeconds is nil). Among several candidates the
    /// smallest duration delta wins.
    public static func relinkMatch(
        for item: MediaItem,
        candidates: [RelinkCandidate],
        tolerance: Double = 0.1
    ) -> RelinkMatch? {
        let wantedName = URL(fileURLWithPath: item.path).lastPathComponent.lowercased()
        var best: RelinkMatch?
        for candidate in candidates {
            guard candidate.url.lastPathComponent.lowercased() == wantedName else { continue }
            if let itemDuration = item.durationSeconds,
               let candidateDuration = candidate.durationSeconds {
                let delta = abs(candidateDuration - itemDuration)
                // 1e-9s epsilon: 2.1 - 2.0 is 0.10000000000000009 in
                // Double, so an exact-boundary delta must still match.
                guard delta <= tolerance + 1e-9 else { continue }
                if best?.durationDeltaSeconds == nil || delta < (best?.durationDeltaSeconds ?? .infinity) {
                    best = RelinkMatch(itemID: item.id, candidateURL: candidate.url, durationDeltaSeconds: delta)
                }
            } else if best == nil {
                // Filename-only fallback; a duration match below still wins.
                best = RelinkMatch(itemID: item.id, candidateURL: candidate.url, durationDeltaSeconds: nil)
            }
        }
        return best
    }

    /// Relinks every item that has a match; the rest are reported unmatched.
    public func relink(
        items: [MediaItem], candidates: [RelinkCandidate], tolerance: Double = 0.1
    ) -> RelinkReport {
        var matched: [RelinkMatch] = []
        var unmatched: [MediaItem] = []
        for item in items {
            if let match = Self.relinkMatch(for: item, candidates: candidates, tolerance: tolerance) {
                matched.append(match)
            } else {
                unmatched.append(item)
            }
        }
        return RelinkReport(matched: matched, unmatched: unmatched)
    }

    /// Filename-only candidate scan of a directory (non-recursive): every
    /// file whose name matches the item's filename. Durations are NOT
    /// probed here — the caller probes them (MediaProber) and feeds them
    /// into `relinkMatch` / `relink`.
    public static func relinkCandidates(for item: MediaItem, in directory: URL) -> [URL] {
        let wantedName = URL(fileURLWithPath: item.path).lastPathComponent.lowercased()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names
            .filter { $0.lowercased() == wantedName }
            .map { directory.appendingPathComponent($0) }
    }
}
