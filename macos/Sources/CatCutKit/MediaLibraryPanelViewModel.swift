import Combine
import Foundation

// MARK: - Media library panel view model (S9a, plan §1.0-7 + §1.1-3)
//
// Thin UI state over MediaLibraryStore + MediaLibraryManager: the store
// owns the items, the manager owns the organization around them, and this
// object only translates panel gestures into manager calls and keeps the
// panel's drafts (new bin name, metadata edits, subclip range, smart
// select draft). All file effects (ALE/consolidate/archive/backup/relink)
// go through the manager and report a one-line summary; nothing here
// invents media state. Optimized-media generation is delegated to the
// store, which runs the OptimizedMediaManager in the background — DNxHR
// is not special-cased here, so its honest codec error surfaces through
// the background task and the item status, exactly as the engine reports
// it.

public enum MediaLibraryBinFilter: Hashable {
    case all
    case root
    case bin(UUID)
}

public enum SmartSelectDraftKind: String, CaseIterable {
    case favorites
    case keyword
    case ratingAtLeast

    public var displayName: String {
        switch self {
        case .favorites: return "Favorites"
        case .keyword: return "Has keyword"
        case .ratingAtLeast: return "Rating at least"
        }
    }
}

@MainActor
public final class MediaLibraryPanelViewModel: ObservableObject {
    public let library: MediaLibraryStore
    public var manager: MediaLibraryManager { library.libraryManager }

    @Published public var binFilter: MediaLibraryBinFilter = .all
    @Published public var selectedSmartSelectID: UUID?
    @Published public var newBinName = ""
    @Published public var renameBinName = ""
    @Published public var newKeyword = ""
    @Published public var smartSelectName = ""
    @Published public var smartSelectKeyword = ""
    @Published public var smartSelectMinRating = 4
    @Published public var smartSelectKind: SmartSelectDraftKind = .favorites
    @Published public var metadataDraft = MediaMetadata()
    @Published public var subclipName = ""
    @Published public var subclipInText = ""
    @Published public var subclipOutText = ""
    @Published public var optimizedKind: OptimizedMediaKind = .proResProxy
    @Published public var lastMessage: String?
    @Published public var lastErrorMessage: String?

    public init(library: MediaLibraryStore) {
        self.library = library
    }

    // MARK: Selection + filtering

    public var selectedItem: MediaItem? {
        guard let id = library.selectedItemID else { return nil }
        return library.items.first(where: { $0.id == id })
    }

    /// Items under the active filter: a smart select wins over the bin
    /// filter; otherwise the bin filter applies (all / root / one bin).
    public var filteredItems: [MediaItem] {
        if let selectID = selectedSmartSelectID,
           let select = manager.smartSelects.first(where: { $0.id == selectID }) {
            return manager.items(matching: select, from: library.items)
        }
        switch binFilter {
        case .all:
            return library.items
        case .root:
            return manager.items(inBin: nil, from: library.items)
        case .bin(let id):
            return manager.items(inBin: id, from: library.items)
        }
    }

    public func selectBinFilter(_ filter: MediaLibraryBinFilter) {
        binFilter = filter
        selectedSmartSelectID = nil
    }

    public func selectSmartSelect(_ id: UUID?) {
        selectedSmartSelectID = id
        if id != nil {
            binFilter = .all
        }
    }

    private func updateItem(_ item: MediaItem) {
        guard let idx = library.items.firstIndex(where: { $0.id == item.id }) else { return }
        library.items[idx] = item
    }

    // MARK: Bins

    public func createBin() {
        let name = newBinName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            lastErrorMessage = "Bin name cannot be empty."
            return
        }
        do {
            let bin = try manager.createBin(name: name)
            newBinName = ""
            lastErrorMessage = nil
            lastMessage = "Bin “\(bin.name)” created."
            binFilter = .bin(bin.id)
            selectedSmartSelectID = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func renameSelectedBin() {
        guard case .bin(let id) = binFilter else {
            lastErrorMessage = "Select a bin to rename."
            return
        }
        let name = renameBinName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            lastErrorMessage = "Bin name cannot be empty."
            return
        }
        do {
            try manager.renameBin(id: id, to: name)
            renameBinName = ""
            lastErrorMessage = nil
            lastMessage = "Bin renamed to “\(name)”."
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func deleteSelectedBin() {
        guard case .bin(let id) = binFilter else {
            lastErrorMessage = "Select a bin to delete."
            return
        }
        do {
            let unassigned = try manager.deleteBin(id: id, items: &library.items)
            binFilter = .all
            lastErrorMessage = nil
            lastMessage = "Bin deleted. \(unassigned.count) item(s) moved to the library root."
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func moveSelectedItem(toBin binID: UUID?) {
        guard var item = selectedItem else { return }
        item.binID = binID
        updateItem(item)
    }

    // MARK: Keywords / rating / favorite

    public func addKeywordToSelected() {
        guard var item = selectedItem else {
            lastErrorMessage = "Select a clip first."
            return
        }
        guard manager.addKeyword(newKeyword, to: &item) else {
            lastErrorMessage = "Keyword is empty or already on this clip."
            return
        }
        newKeyword = ""
        updateItem(item)
        refreshMetadataDraft()
        lastErrorMessage = nil
    }

    public func removeKeywordFromSelected(_ keyword: String) {
        guard var item = selectedItem else { return }
        if manager.removeKeyword(keyword, from: &item) {
            updateItem(item)
            refreshMetadataDraft()
        }
    }

    public func setRatingForSelected(_ rating: Int) {
        guard var item = selectedItem else { return }
        manager.setRating(rating, for: &item)
        updateItem(item)
    }

    public func toggleFavoriteForSelected() {
        guard var item = selectedItem else { return }
        manager.toggleFavorite(for: &item)
        updateItem(item)
    }

    // MARK: Smart selects

    public func createSmartSelect() {
        let name = smartSelectName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            lastErrorMessage = "Smart select needs a name."
            return
        }
        let predicate: SmartSelectPredicate
        switch smartSelectKind {
        case .favorites:
            predicate = .favorite
        case .ratingAtLeast:
            predicate = .ratingAtLeast(smartSelectMinRating)
        case .keyword:
            let keyword = smartSelectKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyword.isEmpty else {
                lastErrorMessage = "Enter a keyword for this smart select."
                return
            }
            predicate = .keyword(keyword)
        }
        let select = manager.createSmartSelect(name: name, predicate: predicate)
        smartSelectName = ""
        smartSelectKeyword = ""
        lastErrorMessage = nil
        lastMessage = "Smart select “\(select.name)” created."
        selectSmartSelect(select.id)
    }

    public func deleteSmartSelect(id: UUID) {
        do {
            try manager.deleteSmartSelect(id: id)
            if selectedSmartSelectID == id {
                selectedSmartSelectID = nil
            }
            lastErrorMessage = nil
            lastMessage = "Smart select deleted."
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: Metadata panel model

    public func refreshMetadataDraft() {
        guard let item = selectedItem else {
            metadataDraft = MediaMetadata()
            return
        }
        metadataDraft = manager.metadata(for: item)
    }

    public func saveMetadata() {
        guard var item = selectedItem else {
            lastErrorMessage = "Select a clip first."
            return
        }
        manager.applyMetadata(metadataDraft, to: &item)
        updateItem(item)
        lastErrorMessage = nil
        lastMessage = "Metadata saved for “\(item.name)”."
    }

    // MARK: ALE export

    public func aleText() -> String {
        manager.aleText(for: filteredItems)
    }

    public func exportALE(to url: URL) throws {
        try aleText().write(to: url, atomically: true, encoding: .utf8)
        lastErrorMessage = nil
        lastMessage = "ALE exported: \(filteredItems.count) row(s) to \(url.lastPathComponent)."
    }

    // MARK: Subclips

    public func createSubclipForSelected() {
        guard let master = selectedItem else {
            lastErrorMessage = "Select a clip first."
            return
        }
        guard let inSeconds = Double(subclipInText),
              let outSeconds = Double(subclipOutText) else {
            lastErrorMessage = "Subclip in/out must be numbers in seconds."
            return
        }
        let name = subclipName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = name.isEmpty
            ? "\(master.name) subclip \(manager.subclips(forMaster: master.id).count + 1)"
            : name
        do {
            let subclip = try manager.createSubclip(
                master: master, name: finalName, inSeconds: inSeconds, outSeconds: outSeconds)
            subclipName = ""
            lastErrorMessage = nil
            lastMessage = "Subclip “\(subclip.name)” created "
                + "(\(String(format: "%.2f", subclip.durationSeconds))s)."
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func subclipsForSelected() -> [SubClip] {
        guard let master = selectedItem else { return [] }
        return manager.subclips(forMaster: master.id)
    }

    /// The legacy timeline clip this subclip represents (same media,
    /// source window limited to [in, out]).
    public func timelineClip(for subclip: SubClip) -> TimelineClip {
        subclip.timelineClip()
    }

    /// The live-timeline clip for this subclip: same media, source window
    /// limited to [in, out], appended at the end of the main storyline.
    public func s2Clip(for subclip: SubClip) -> S2Clip {
        var clip = S2Clip()
        clip.mediaId = subclip.masterItemID
        clip.name = subclip.name
        clip.durationSeconds = subclip.durationSeconds
        clip.inSeconds = subclip.inSeconds
        clip.outSeconds = subclip.outSeconds
        return clip
    }

    public func insertSubclipIntoTimeline(_ subclip: SubClip, into timeline: TimelineViewModel) {
        do {
            try timeline.document.appendMain(s2Clip(for: subclip))
            lastErrorMessage = nil
            lastMessage = "“\(subclip.name)” added to the timeline."
        } catch {
            lastErrorMessage = "Could not add subclip to timeline: \(error.localizedDescription)"
        }
    }

    // MARK: Consolidate / archive / backup / relink

    public func consolidate(to directory: URL) {
        let report = manager.consolidate(items: library.items, to: directory)
        lastMessage = "Consolidate: \(report.copied.count) file(s) copied "
            + "(\(report.totalBytesCopied) bytes), \(report.missing.count) missing, "
            + "\(report.failed.count) failed."
        lastErrorMessage = report.failed.isEmpty
            ? nil
            : report.failed.map { "\($0.item.name): \($0.reason)" }.joined(separator: "; ")
    }

    public func archive(to directory: URL) {
        // This panel does not own the project file bytes, so the archive
        // manifest records the media only; the message says so.
        let report = manager.archive(items: library.items, projectData: nil, to: directory)
        lastMessage = "Archive: \(report.mediaCopied) file(s) copied, "
            + "\(report.mediaMissing.count) missing. Manifest: "
            + "\(report.manifestURL.lastPathComponent). Project file not included "
            + "(this panel does not own project data)."
        lastErrorMessage = nil
    }

    public func backup(to directory: URL) {
        let report = manager.backup(items: library.items, to: directory)
        lastMessage = "Backup: \(report.copiedFiles) file(s), "
            + "\(report.totalBytesCopied) bytes, \(report.missingOriginals.count) original(s) missing."
        lastErrorMessage = nil
    }

    /// Relinks every item whose original file is missing, by filename
    /// against the picked directory (durations are not probed here, so
    /// matches are filename-only). Matched items get their path rewritten
    /// to the candidate; the rest are reported, never silently dropped.
    public func relink(from directory: URL) {
        var applied = 0
        var alreadyOnline = 0
        var unmatched: [String] = []
        var updatedItems = library.items
        for i in updatedItems.indices {
            let item = updatedItems[i]
            guard !FileManager.default.fileExists(atPath: URL(fileURLWithPath: item.path).path) else {
                alreadyOnline += 1
                continue
            }
            let urls = MediaLibraryManager.relinkCandidates(for: item, in: directory)
            let candidates = urls.map { RelinkCandidate(url: $0) }
            if let match = MediaLibraryManager.relinkMatch(for: item, candidates: candidates) {
                updatedItems[i].path = match.candidateURL.path
                applied += 1
            } else {
                unmatched.append(item.name)
            }
        }
        library.items = updatedItems
        lastMessage = "Relink: \(applied) item(s) relinked, \(alreadyOnline) already online, "
            + "\(unmatched.count) unmatched."
        lastErrorMessage = unmatched.isEmpty
            ? nil
            : "Unmatched: \(unmatched.joined(separator: ", "))"
    }

    // MARK: Optimized media

    /// Starts background optimized-media generation for the selected clip
    /// (same pattern as proxy generation). DNxHR is deliberately NOT
    /// special-cased here: the engine fails it honestly with the codec
    /// error, which lands on the background task and the item status.
    public func generateOptimizedMediaForSelected() {
        guard let item = selectedItem else {
            lastErrorMessage = "Select a clip first."
            return
        }
        library.generateOptimizedMedia(for: item, kind: optimizedKind)
        lastErrorMessage = nil
        lastMessage = "Generating \(optimizedKind.displayName) for “\(item.name)”…"
    }

    public func optimizedStatus(for item: MediaItem) -> OptimizedMediaStatus {
        library.optimizedStatus(for: item)
    }

    public func optimizedStatusText(for item: MediaItem) -> String {
        switch library.optimizedStatus(for: item) {
        case .notStarted:
            return "Not generated"
        case .generating(let progress):
            return "Generating \(Int(progress * 100))%"
        case .ready:
            return "Ready (\(item.optimizedMediaKind ?? "optimized"))"
        case .failed(let reason):
            return reason.isEmpty ? "Failed" : "Failed: \(reason)"
        case .unavailable(let reason):
            return reason.isEmpty ? "Unavailable" : "Unavailable: \(reason)"
        }
    }
}
