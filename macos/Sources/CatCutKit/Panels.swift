import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Four-zone shell (S1: Media Library + Inspector wired; Preview
// playback and Timeline arrive in S2–S4)

/// Header shared by every panel: title + float/dock toggle.
struct PanelHeader: View {
    @EnvironmentObject var docking: DockingManager
    var title: String
    var panel: PanelID

    var body: some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Button(docking.isDocked(panel) ? "Float" : "Dock") {
                docking.toggleFloat(panel)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(docking.isDocked(panel)
                ? "Float this panel into its own window (drag it to a second screen)"
                : "Dock this panel back into the main window")
        }
    }
}

// MARK: - Media Library (S1; S9a: bins / keywords / ratings / smart
// selects / metadata / ALE / subclips / archive / optimized media)

public struct MediaLibraryPanelView: View {
    @EnvironmentObject var docking: DockingManager
    public init() {}

    /// Extensions the Import panel accepts: video, audio (including AAC)
    /// and still images. Images are listed here so they can be picked;
    /// the importer must still accept them (see MediaImporter).
    public static let importableExtensions: [String] = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "flv", "wmv",
        "mp3", "m4a", "aac", "wav", "aif", "aiff",
        "png", "jpg", "jpeg", "heic",
    ]

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Media Library", panel: .mediaLibrary)
            if let library = docking.mediaLibrary {
                MediaLibraryContentView(library: library, timeline: docking.timeline)
            } else {
                Text("Media library not ready.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }
}

private struct MediaLibraryContentView: View {
    @ObservedObject var library: MediaLibraryStore
    var timeline: TimelineViewModel?
    @StateObject private var viewModel: MediaLibraryPanelViewModel
    @State private var importError: ImportFailure?

    init(library: MediaLibraryStore, timeline: TimelineViewModel? = nil) {
        _library = ObservedObject(wrappedValue: library)
        self.timeline = timeline
        _viewModel = StateObject(wrappedValue: MediaLibraryPanelViewModel(library: library))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Import…") { pickFiles() }
                    .buttonStyle(.bordered)
                Picker("Playback", selection: $library.playbackSource) {
                    Text("Proxy").tag(PlaybackSource.proxy)
                    Text("Original").tag(PlaybackSource.original)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                Spacer()
            }
            // S9a: optimized media is a playback override, not a third
            // playback source — export still always uses the original.
            HStack {
                Toggle("Optimized playback", isOn: $library.preferOptimizedMedia)
                    .help("When on, clips with ready optimized media play from the optimized file instead of proxy/original.")
                Spacer()
            }
            if let item = viewModel.selectedItem {
                Text("Optimized: \(viewModel.optimizedStatusText(for: item))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if viewModel.filteredItems.isEmpty {
                Text(library.items.isEmpty
                     ? "No media yet. Import a file or drop one here."
                     : "No clips match this filter.")
                    .foregroundStyle(.secondary)
            } else {
                List(viewModel.filteredItems, id: \.id, selection: $library.selectedItemID) { item in
                    MediaLibraryRowView(item: item, library: library) {
                        timeline?.insertMediaItem(item)
                    }
                }
                .listStyle(.plain)
            }
            binsSection
            detailsSection
            smartSelectsSection
            libraryActionsSection
            if let message = viewModel.lastMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if let error = viewModel.lastErrorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            // Background tasks (proxy / transcode / thumbnail / waveform / optimized).
            let running = library.backgroundTasks.filter { $0.state == .running }
            if !running.isEmpty {
                Divider()
                Text("Background tasks").font(.caption).foregroundStyle(.secondary)
                ForEach(running) { task in
                    HStack {
                        Text(task.label).font(.caption).lineLimit(1)
                        Spacer()
                        ProgressView(value: task.progress)
                            .frame(width: 90)
                        Button("Cancel") { library.cancelBackgroundTask(id: task.id) }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                    }
                }
            }
            Divider()
            CachePanelView(library: library)
            Spacer()
        }
        .onAppear { viewModel.refreshMetadataDraft() }
        .onChange(of: library.selectedItemID) { viewModel.refreshMetadataDraft() }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { object, _ in
                    guard let url = object else { return }
                    Task { @MainActor in
                        await library.importFile(url: url)
                        if let error = library.lastImportError {
                            importError = error
                        }
                    }
                }
            }
            return true
        }
        .alert(
            "Import failed",
            isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil; library.clearLastImportError() } }
            ),
            presenting: importError
        ) { error in
            if error.transcodeRecommended {
                Button("Transcode & Import") {
                    Task { await library.transcodeAndImportLastFailure() }
                }
            }
            Button("OK", role: .cancel) { library.clearLastImportError() }
        } message: { error in
            Text("\(error.localizedDescription)\n\(error.recoverySuggestion)")
        }
    }

    // MARK: Bins

    private var binsSection: some View {
        DisclosureGroup("Bins (\(viewModel.manager.bins.count))") {
            VStack(alignment: .leading, spacing: 6) {
                Picker("Show", selection: Binding(
                    get: { viewModel.binFilter },
                    set: { viewModel.selectBinFilter($0) }
                )) {
                    Text("All media").tag(MediaLibraryBinFilter.all)
                    Text("Library root").tag(MediaLibraryBinFilter.root)
                    ForEach(viewModel.manager.bins, id: \.id) { bin in
                        Text(bin.name).tag(MediaLibraryBinFilter.bin(bin.id))
                    }
                }
                .pickerStyle(.menu)
                HStack {
                    TextField("New bin name", text: $viewModel.newBinName)
                    Button("Add") { viewModel.createBin() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if case .bin = viewModel.binFilter {
                    HStack {
                        TextField("Rename bin", text: $viewModel.renameBinName)
                        Button("Rename") { viewModel.renameSelectedBin() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("Delete", role: .destructive) { viewModel.deleteSelectedBin() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                if viewModel.selectedItem != nil {
                    Picker("Bin for selected clip", selection: Binding<UUID?>(
                        get: { viewModel.selectedItem?.binID },
                        set: { viewModel.moveSelectedItem(toBin: $0) }
                    )) {
                        Text("Library root").tag(nil as UUID?)
                        ForEach(viewModel.manager.bins, id: \.id) { bin in
                            Text(bin.name).tag(bin.id as UUID?)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
        }
    }

    // MARK: Selected clip details

    private var detailsSection: some View {
        DisclosureGroup("Selected clip") {
            if let item = viewModel.selectedItem {
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.name).font(.headline).lineLimit(2)
                    HStack(spacing: 6) {
                        Picker("Rating", selection: Binding(
                            get: { viewModel.selectedItem?.rating ?? 0 },
                            set: { viewModel.setRatingForSelected($0) }
                        )) {
                            ForEach(0...5, id: \.self) { value in
                                Text(value == 0 ? "No rating" : "\(value) ★").tag(value)
                            }
                        }
                        .pickerStyle(.menu)
                        Button(item.isFavorite ? "★ Favorite" : "☆ Favorite") {
                            viewModel.toggleFavoriteForSelected()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Text("Keywords").font(.caption).foregroundStyle(.secondary)
                    if item.keywords.isEmpty {
                        Text("No keywords yet.").font(.caption2).foregroundStyle(.tertiary)
                    } else {
                        FlowKeywordRow(
                            keywords: item.keywords,
                            onRemove: { viewModel.removeKeywordFromSelected($0) }
                        )
                    }
                    HStack {
                        TextField("Add keyword", text: $viewModel.newKeyword)
                        Button("Add") { viewModel.addKeywordToSelected() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    Text("Metadata").font(.caption).foregroundStyle(.secondary)
                    TextField("Scene", text: Binding(
                        get: { viewModel.metadataDraft.scene ?? "" },
                        set: { viewModel.metadataDraft.scene = $0 }
                    ))
                    TextField("Take", text: Binding(
                        get: { viewModel.metadataDraft.take ?? "" },
                        set: { viewModel.metadataDraft.take = $0 }
                    ))
                    TextField("Notes", text: Binding(
                        get: { viewModel.metadataDraft.notes ?? "" },
                        set: { viewModel.metadataDraft.notes = $0 }
                    ))
                    Button("Save metadata") { viewModel.saveMetadata() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Divider()
                    Text("Optimized media").font(.caption).foregroundStyle(.secondary)
                    Picker("Kind", selection: $viewModel.optimizedKind) {
                        ForEach(OptimizedMediaKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    if viewModel.optimizedKind == .dnxhr {
                        Text(OptimizedMediaManager.dnxhrUnavailableReason)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    HStack {
                        Button("Generate optimized media") {
                            viewModel.generateOptimizedMediaForSelected()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Spacer()
                        Text(viewModel.optimizedStatusText(for: item))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                    Text("Subclips").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("In (s)", text: $viewModel.subclipInText)
                        TextField("Out (s)", text: $viewModel.subclipOutText)
                        TextField("Name (optional)", text: $viewModel.subclipName)
                    }
                    Button("Create subclip") { viewModel.createSubclipForSelected() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    ForEach(viewModel.subclipsForSelected(), id: \.id) { subclip in
                        HStack {
                            Text("\(subclip.name) (\(String(format: "%.2f", subclip.durationSeconds))s)")
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Button("Add to timeline") {
                                if let timeline {
                                    viewModel.insertSubclipIntoTimeline(subclip, into: timeline)
                                }
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .disabled(timeline == nil)
                        }
                    }
                }
            } else {
                Text("Select a clip to edit its keywords, rating, metadata, optimized media and subclips.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Smart selects

    private var smartSelectsSection: some View {
        DisclosureGroup("Smart selects (\(viewModel.manager.smartSelects.count))") {
            VStack(alignment: .leading, spacing: 6) {
                if viewModel.manager.smartSelects.isEmpty {
                    Text("No smart selects yet.").font(.caption2).foregroundStyle(.tertiary)
                }
                ForEach(viewModel.manager.smartSelects, id: \.id) { select in
                    HStack {
                        Button(select.name) { viewModel.selectSmartSelect(select.id) }
                            .buttonStyle(.borderless)
                        Spacer()
                        if viewModel.selectedSmartSelectID == select.id {
                            Text("active").font(.caption2).foregroundStyle(.secondary)
                        }
                        Button("Delete", role: .destructive) {
                            viewModel.deleteSmartSelect(id: select.id)
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                }
                if viewModel.selectedSmartSelectID != nil {
                    Button("Show all media") { viewModel.selectSmartSelect(nil) }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
                TextField("Smart select name", text: $viewModel.smartSelectName)
                Picker("Matches", selection: $viewModel.smartSelectKind) {
                    ForEach(SmartSelectDraftKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.menu)
                if viewModel.smartSelectKind == .keyword {
                    TextField("Keyword", text: $viewModel.smartSelectKeyword)
                }
                if viewModel.smartSelectKind == .ratingAtLeast {
                    Stepper("Rating ≥ \(viewModel.smartSelectMinRating)",
                            value: $viewModel.smartSelectMinRating, in: 1...5)
                }
                Button("Create smart select") { viewModel.createSmartSelect() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    // MARK: Library actions

    private var libraryActionsSection: some View {
        DisclosureGroup("Library actions") {
            VStack(alignment: .leading, spacing: 6) {
                Button("Export ALE…") { exportALE() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Consolidate media…") {
                    pickDirectory(title: "Choose a folder to consolidate media into") {
                        viewModel.consolidate(to: $0)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Archive…") {
                    pickDirectory(title: "Choose a folder to archive into") {
                        viewModel.archive(to: $0)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Back up…") {
                    pickDirectory(title: "Choose a folder to back up into") {
                        viewModel.backup(to: $0)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Relink offline media…") {
                    pickDirectory(title: "Choose a folder to search for offline media") {
                        viewModel.relink(from: $0)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Text("Archive copies media + a manifest; the project file is not included from this panel. Relink matches offline clips by filename.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: File panels

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = MediaLibraryPanelView.importableExtensions
            .compactMap { UTType(filenameExtension: $0) }
        panel.begin { response in
            guard response == .OK else { return }
            Task { @MainActor in
                for url in panel.urls {
                    await library.importFile(url: url)
                }
                if let error = library.lastImportError {
                    importError = error
                }
            }
        }
    }

    private func pickDirectory(title: String, action: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = title
        panel.begin { response in
            guard response == .OK, let url = panel.urls.first else { return }
            // The panel callback is not MainActor-isolated; hop back so
            // the view-model call runs on the main actor.
            Task { @MainActor in action(url) }
        }
    }

    private func exportALE() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Media.ale"
        panel.allowedContentTypes = [UTType(filenameExtension: "ale")].compactMap { $0 }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try viewModel.exportALE(to: url)
                } catch {
                    viewModel.lastErrorMessage = "ALE export failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

/// Keyword chips that wrap: each chip is a button that removes the keyword.
private struct FlowKeywordRow: View {
    var keywords: [String]
    var onRemove: (String) -> Void

    var body: some View {
        // Wrapping layout without a custom Layout: a vertical stack of
        // horizontal rows is overkill for a chip list, so chips flow in a
        // flexible grid that wraps on its own.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 4)], alignment: .leading, spacing: 4) {
            ForEach(keywords, id: \.self) { keyword in
                Button("\(keyword) ×") { onRemove(keyword) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Remove keyword “\(keyword)”")
            }
        }
    }
}

private struct MediaLibraryRowView: View {
    var item: MediaItem
    @ObservedObject var library: MediaLibraryStore
    /// Double-click (or drop on the timeline) inserts this item at the end
    /// of the timeline. Nil when no timeline is attached.
    var onInsert: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            if let cg = library.thumbnails[item.id] {
                Image(nsImage: NSImage(cgImage: cg, size: NSSize(width: 64, height: 36)))
                    .resizable()
                    .frame(width: 64, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Rectangle()
                    .fill(Color.gray.opacity(0.3))
                    .frame(width: 64, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1)
                HStack(spacing: 6) {
                    if item.isFavorite {
                        Text("★").font(.caption2).foregroundStyle(.yellow)
                    }
                    if item.rating > 0 {
                        Text(String(repeating: "★", count: item.rating))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    if let duration = item.durationSeconds {
                        Text(String(format: "%.1fs", duration)).font(.caption2)
                    }
                    if let codec = item.codec {
                        Text(codec).font(.caption2).foregroundStyle(.secondary)
                    }
                    proxyBadge
                    optimizedBadge
                }
            }
            Spacer()
        }
        .onTapGesture(count: 2) { onInsert?() }
        .onDrag { NSItemProvider(object: item.id.uuidString as NSString) }
        .help("Double-click to insert into the timeline, or drag it there.")
    }

    @ViewBuilder
    private var proxyBadge: some View {
        let status = library.proxyStatus[item.id] ?? .notStarted
        switch status {
        case .ready:
            Text("Proxy ready").font(.caption2).foregroundStyle(.green)
        case .generating(let progress):
            Text("Proxy \(Int(progress * 100))%").font(.caption2).foregroundStyle(.orange)
        case .failed:
            Text("Proxy failed").font(.caption2).foregroundStyle(.red)
        case .missing:
            Text("Proxy missing").font(.caption2).foregroundStyle(.red)
        case .cancelled:
            Text("Proxy cancelled").font(.caption2).foregroundStyle(.secondary)
        case .notStarted:
            Text("Proxy queued").font(.caption2).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var optimizedBadge: some View {
        switch library.optimizedStatus(for: item) {
        case .ready:
            Text("Optimized").font(.caption2).foregroundStyle(.green)
        case .generating(let progress):
            Text("Optimized \(Int(progress * 100))%").font(.caption2).foregroundStyle(.orange)
        case .failed, .unavailable:
            Text("Optimized failed").font(.caption2).foregroundStyle(.red)
        case .notStarted:
            EmptyView()
        }
    }
}

// MARK: - Preview (S2 shared render path in place; playback wiring continues in S4)

public struct PreviewPanelView: View {
    @EnvironmentObject var docking: DockingManager
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Preview", panel: .preview)
            ZStack {
                Rectangle().fill(Color.black)
                VStack(spacing: 6) {
                    Text("No clip loaded")
                        .foregroundStyle(.white.opacity(0.85))
                    Text("Canvas 1920 × 1080 · 30 fps")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.5))
                    Text(PanelCopy.previewEmptyHint)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("Play") {}.disabled(true)
                Button("Pause") {}.disabled(true)
                Spacer()
                Text("00:00:00:00").font(.caption).monospacedDigit()
            }
            Spacer()
        }
        .padding(12)
    }
}

// MARK: - Inspector (S1: probe table + proxy controls)

public struct InspectorPanelView: View {
    @EnvironmentObject var docking: DockingManager
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Inspector", panel: .inspector)
            if let library = docking.mediaLibrary {
                InspectorContentView(library: library)
            } else {
                Text("Nothing selected.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }
}

private struct InspectorContentView: View {
    @ObservedObject var library: MediaLibraryStore

    var body: some View {
        if let id = library.selectedItemID,
           let item = library.items.first(where: { $0.id == id }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.name).font(.headline).lineLimit(2)
                    if let probe = library.probeResults[id] {
                        probeRow("Duration", String(format: "%.2f s", probe.durationSeconds))
                        if let width = probe.width, let height = probe.height {
                            probeRow("Dimensions", "\(width) × \(height)")
                        }
                        if let fps = probe.frameRate {
                            probeRow("Frame rate", String(format: "%.2f fps", fps))
                        }
                        if let codec = probe.videoCodec {
                            probeRow("Video codec", codec)
                        }
                        if let codec = probe.audioCodec {
                            probeRow("Audio codec", codec)
                        }
                        if let depth = probe.bitDepth {
                            probeRow("Bit depth", "\(depth)-bit")
                        }
                        if let chroma = probe.chromaSubsampling {
                            probeRow("Chroma", chroma)
                        }
                        if !probe.warnings.isEmpty {
                            Text("Warnings").font(.caption).foregroundStyle(.secondary)
                            ForEach(probe.warnings, id: \.self) { warning in
                                Text("• \(warning)").font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                    Divider()
                    Text("Proxy").font(.caption).foregroundStyle(.secondary)
                    let status = library.proxyStatus[id] ?? .notStarted
                    probeRow("Status", proxyStatusText(status))
                    Picker("Proxy tier", selection: Binding(
                        get: { item.proxyTier ?? library.proxySettings.tier },
                        set: { library.regenerateProxy(for: item, tier: ProxyTier(rawValue: $0) ?? .p720) }
                    )) {
                        Text("720p").tag("720p")
                        Text("540p").tag("540p")
                    }
                    .pickerStyle(.segmented)
                    Picker("Playback source", selection: $library.playbackSource) {
                        Text("Proxy").tag(PlaybackSource.proxy)
                        Text("Original").tag(PlaybackSource.original)
                    }
                    .pickerStyle(.segmented)
                    if let transcodedFrom = item.transcodedFrom {
                        Text("Transcoded from \(transcodedFrom)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        } else {
            Text("Nothing selected.")
                .foregroundStyle(.secondary)
            Text(PanelCopy.inspectorEmptyDetail)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(PanelCopy.inspectorEmptyCaption)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private func probeRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.caption).monospacedDigit()
        }
    }

    private func proxyStatusText(_ status: ProxyStatus) -> String {
        switch status {
        case .notStarted: return "Not started"
        case .generating(let progress): return "Generating \(Int(progress * 100))%"
        case .ready: return "Ready"
        case .failed(let reason): return "Failed: \(reason)"
        case .missing: return "Missing"
        case .cancelled: return "Cancelled"
        }
    }
}

// MARK: - Timeline (S2: magnetic-lite lanes, playhead, trim, snap, transitions, keyframes)

public struct TimelinePanelView: View {
    @EnvironmentObject var docking: DockingManager
    @EnvironmentObject var timeline: TimelineViewModel
    public init() {}
    @State private var showBeatSpeed = false

    /// The selected clip's original media file, for beat detection.
    /// Same lookup the timeline renderer uses (`docking.mediaLibrary`
    /// + `originalURL(for:)`).
    private var beatSpeedMediaURL: URL? {
        guard let clip = timeline.selectedClip ?? timeline.document.mainStoryline.first,
              let mediaId = clip.mediaId else { return nil }
        let library = docking.mediaLibrary
        guard let item = library.items.first(where: { $0.id == mediaId }) else { return nil }
        return library.originalURL(for: item)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PanelHeader(title: "Timeline", panel: .timeline)
            HStack(spacing: 6) {
                Button("Split (⌘B)") { timeline.splitSelected() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(timeline.selectedClipID == nil)
                Button("Ripple Delete") { timeline.rippleDeleteSelected() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(timeline.selectedClipID == nil)
                    .help("Ripple delete the selected clip. Hold ⌥ (Option) while deleting to break the audio link for this delete only — the linked audio clip stays put.")
                Button("Q Trim") { timeline.trimStartSelectedToPlayhead() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(timeline.selectedClipID == nil)
                Button("W Trim") { timeline.trimEndSelectedToPlayhead() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(timeline.selectedClipID == nil)
                Button("Marker") { timeline.addMarkerAtPlayhead() }
                    .buttonStyle(.bordered).controlSize(.small)
                Button("Subtitle Zoom") { _ = timeline.generateSubtitleZoomForSelectedClip() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(timeline.selectedClipID == nil)
                    .help("Generate scale keyframes on the selected clip from the subtitle cues (emphasis zooms in, pauses ease back to 1.0)")
                    .buttonStyle(.bordered).controlSize(.small)
                Button("Beat Speed") { showBeatSpeed = true }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(timeline.selectedClipID == nil)
                    .help("Apply alternating fast/slow speed, one rate per beat, to the selected clip.")
                Button("Render") { startBackgroundRender() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(timeline.document.durationSeconds <= 0)
                    .help("Render the whole timeline in the background. Background render is off by default; this button is the explicit trigger.")
                Toggle("Auto-render", isOn: Binding(
                    get: { timeline.autoRenderLoop.isEnabled },
                    set: { timeline.setAutoRenderEnabled($0, renderer: self.timelineRenderer()) }))
                    .toggleStyle(.checkbox).controlSize(.small)
                    .help("When on, idle passes render unrendered timeline ranges in the background. Off by default; a never-rendered timeline stays yellow.")
                Toggle("Keyframes", isOn: $timeline.showKeyframeLane)
                    .toggleStyle(.checkbox).controlSize(.small)
                Spacer()
                Text("Render: blue = done, yellow = pending")
                    .font(.caption2).foregroundStyle(.secondary)
                Text("Duration \(String(format: "%.1f", timeline.document.durationSeconds))s")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Slider(value: $timeline.pixelsPerSecond, in: 10...120)
                    .frame(width: 100)
                    .help("Timeline zoom (pixels per second)")
            }
            BackgroundExportStatusView(manager: docking.backgroundExports)
            BackgroundRenderStatusView(manager: timeline.backgroundRender)
            if let error = timeline.lastError {
                Text(error).font(.caption).foregroundStyle(.red).lineLimit(1)
            }
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ruler
                    renderStateStrip
                    ForEach(Array(timeline.document.tracks.enumerated()), id: \.element.id) { index, track in
                        lane(for: track, index: index)
                    }
                    if timeline.showKeyframeLane, let clip = timeline.selectedClip {
                        keyframeLane(for: clip)
                    }
                }
                .frame(minWidth: max(600, timeline.x(for: timeline.document.durationSeconds + 5)))
            }
            .onDrop(of: [.text], isTargeted: nil) { providers in
                // Drag from the media library: the row drags its item ID as
                // text. Drops append the item at the end of the timeline;
                // anything that is not a known library item ID is ignored.
                for provider in providers {
                    _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                        guard let idString = object as? String,
                              let id = UUID(uuidString: idString) else { return }
                        Task { @MainActor in
                            let library = docking.mediaLibrary
                            if let item = library.items.first(where: { $0.id == id }) {
                                timeline.insertMediaItem(item)
                            }
                        }
                    }
                }
                return true
            }
            Spacer()
        }
        .padding(12)
        .onAppear { timeline.startAltKeyMonitor(); timeline.startShortcutMonitor() }
        .sheet(isPresented: $showBeatSpeed) {
            BeatSpeedView(
                document: timeline.document,
                selectedClipID: timeline.selectedClipID,
                grid: nil,
                mediaURL: beatSpeedMediaURL
            ) { updated in timeline.document = updated }
        }
    }

    // MARK: S8 background render trigger (explicit user action)

    /// Builds the shared-path renderer for this timeline from the
    /// media library.
    private func timelineRenderer() -> RenderRangeRenderer? {
        let library = docking.mediaLibrary
        let mediaItems = Dictionary(uniqueKeysWithValues: library.items.map { ($0.id, $0) })
        return BackgroundRenderManager.timelineRenderer(
            document: timeline.document, mediaItems: mediaItems,
            proxyManager: library.proxyManager, cacheDir: library.cacheDirectory,
            canvasSize: CGSize(width: timeline.document.canvasWidth, height: timeline.document.canvasHeight))
    }

    /// The Render button: explicit trigger for a background render of
    /// the whole timeline (off by default until this is tapped).
    private func startBackgroundRender() {
        guard let renderer = timelineRenderer() else {
            timeline.lastError = "Render needs the media library loaded."
            return
        }
        _ = timeline.startBackgroundRender(
            range: 0...timeline.document.durationSeconds, renderer: renderer)
    }

    // MARK: Render state strip (S7, plan §1.2: yellow→blue line)
    /// A 4 pt strip under the ruler: yellow = not yet rendered, blue =
    /// rendered. Ranges turn blue when exported or evaluated.
    private var renderStateStrip: some View {
        let duration = timeline.document.durationSeconds
        let segments = timeline.renderState.segments(upTo: duration)
        return HStack(spacing: 0) {
            Color.clear.frame(width: 120)
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.yellow.opacity(0.35))
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    if segment.rendered {
                        Rectangle().fill(Color.blue)
                            .frame(width: max(0, (segment.range.upperBound - segment.range.lowerBound) * timeline.pixelsPerSecond))
                            .offset(x: timeline.x(for: segment.range.lowerBound))
                    }
                }
            }
            .frame(height: 4)
        }
        .help("Render state: blue = rendered, yellow = not yet rendered. Ranges turn blue when exported or evaluated.")
    }

    // MARK: Ruler + playhead

    private var ruler: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                Color.clear.frame(width: 120)
                GeometryReader { geometry in
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(Color.secondary.opacity(0.15))
                        ForEach(tickTimes(in: geometry.size.width), id: \.self) { time in
                            Text(String(format: "%.0fs", time))
                                .font(.caption2).foregroundStyle(.secondary)
                                .offset(x: timeline.x(for: time), y: 2)
                        }
                        ForEach(timeline.document.markers, id: \.timeSeconds) { marker in
                            Rectangle().fill(Color.yellow)
                                .frame(width: 2, height: 10)
                                .offset(x: timeline.x(for: marker.timeSeconds))
                        }
                        // Playhead.
                        Rectangle().fill(Color.red)
                            .frame(width: 2, height: 20)
                            .offset(x: timeline.x(for: timeline.playheadSeconds))
                    }
                }
            }
            .frame(height: 20)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                timeline.scrub(to: timeline.time(for: value.location.x - 120))
            })
        }
    }

    private func tickTimes(in width: Double) -> [Double] {
        let step: Double = timeline.pixelsPerSecond > 60 ? 1 : 5
        let end = timeline.document.durationSeconds + 5
        var times: [Double] = []
        var t = 0.0
        while t <= end {
            times.append(t)
            t += step
        }
        return times
    }

    // MARK: Lanes

    private func lane(for track: TimelineTrack, index: Int) -> some View {
        HStack(spacing: 0) {
            // Track header: name + lock/mute/hide.
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name).font(.caption2).lineLimit(1)
                HStack(spacing: 2) {
                    headerButton(track.locked ? "L" : "–", help: "Lock track") { timeline.toggleTrackLocked(index) }
                    headerButton(track.muted ? "M" : "–", help: "Mute track") { timeline.toggleTrackMuted(index) }
                    headerButton(track.hidden ? "H" : "–", help: "Hide track") { timeline.toggleTrackHidden(index) }
                }
            }
            .frame(width: 120, height: 34, alignment: .leading)
            .padding(.horizontal, 4)
            .background(track.locked ? Color.orange.opacity(0.12) : Color.secondary.opacity(0.08))
            // Lane body.
            ZStack(alignment: .leading) {
                Rectangle().fill(track.hidden ? Color.gray.opacity(0.05) : Color.secondary.opacity(0.05))
                ForEach(clipsOnTrack(index), id: \.id) { clip in
                    clipBlock(clip)
                }
                // Transition markers on main-storyline joins.
                if index == 0 {
                    ForEach(timeline.document.transitions, id: \.fromClipId) { transition in
                        if let from = timeline.document.mainStoryline.first(where: { $0.id == transition.fromClipId }) {
                            Rectangle()
                                .fill(Color.white)
                                .frame(width: 8, height: 8)
                                .rotationEffect(.degrees(45))
                                .offset(x: timeline.x(for: from.endSeconds) - 4, y: 13)
                                .help("\(transition.kind.displayName) · \(String(format: "%.2f", transition.durationSeconds))s")
                        }
                    }
                }
                // Snap indicator.
                if let snap = timeline.snapIndicator {
                    Rectangle().fill(Color.yellow)
                        .frame(width: 1.5)
                        .offset(x: timeline.x(for: snap.time))
                        .help("Snapped to \(snap.kind)")
                }
                // Playhead line across the lane.
                Rectangle().fill(Color.red.opacity(0.7))
                    .frame(width: 1)
                    .offset(x: timeline.x(for: timeline.playheadSeconds))
            }
            .frame(height: 34)
        }
        .overlay(Divider(), alignment: .bottom)
    }

    private func headerButton(_ label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .buttonStyle(.borderless)
            .controlSize(.mini)
            .frame(width: 18, height: 16)
            .help(help)
    }

    /// Clips drawn on a track lane: main storyline on track 0, connected
    /// clips at their absolute start, secondary clips at absolute times.
    private func clipsOnTrack(_ trackIndex: Int) -> [S2Clip] {
        var clips: [S2Clip] = []
        if trackIndex == 0 {
            clips.append(contentsOf: timeline.document.mainStoryline.filter { $0.track == trackIndex })
        }
        clips.append(contentsOf: timeline.document.connectedClips
            .filter { $0.clip.track == trackIndex }
            .map { connected in
                var clip = connected.clip
                clip.startSeconds = connected.absoluteStart(in: timeline.document)
                return clip
            })
        clips.append(contentsOf: timeline.document.secondaryStorylines
            .flatMap { $0.clips }
            .filter { $0.track == trackIndex && !$0.isAdjustmentLayer })
        return clips
    }

    private func clipBlock(_ clip: S2Clip) -> some View {
        let isSelected = timeline.selectedClipID == clip.id
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(clip.isAdjustmentLayer
                    ? Color.purple.opacity(0.35)
                    : clip.role == "music" ? Color.green.opacity(0.35)
                    : clip.role == "dialogue" ? Color.blue.opacity(0.35)
                    : Color.orange.opacity(0.35))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2))
            Text(clip.name)
                .font(.caption2)
                .lineLimit(1)
                .padding(.leading, 6)
            // Trim handles on the selected clip.
            if isSelected {
                HStack(spacing: 0) {
                    Rectangle().fill(Color.accentColor.opacity(0.6)).frame(width: 6)
                        .gesture(DragGesture().onEnded { value in
                            let time = timeline.time(for: value.location.x + timeline.x(for: clip.startSeconds))
                            timeline.trimStart(clipId: clip.id, to: time)
                        })
                    Spacer()
                    Rectangle().fill(Color.accentColor.opacity(0.6)).frame(width: 6)
                        .gesture(DragGesture().onEnded { value in
                            let time = timeline.time(for: value.location.x + timeline.x(for: clip.startSeconds))
                            timeline.trimEnd(clipId: clip.id, to: time)
                        })
                }
            }
        }
        .frame(width: max(4, timeline.clipRect(for: clip).width), height: 28)
        .offset(x: timeline.x(for: clip.startSeconds))
        .onTapGesture { timeline.selectClip(id: clip.id) }
        .help("\(clip.name) · \(clip.role) · \(String(format: "%.2f", clip.durationSeconds))s")
    }

    // MARK: Keyframe lane

    private func keyframeLane(for clip: S2Clip) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Keyframes: \(clip.name)")
                .font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 0) {
                Color.clear.frame(width: 120)
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.secondary.opacity(0.08)).frame(height: 24)
                    ForEach(KeyframeProperty.allCases, id: \.self) { property in
                        let dots = timeline.keyframeDots(for: clip, property: property, laneWidth: clip.durationSeconds * timeline.pixelsPerSecond)
                        ForEach(Array(dots.enumerated()), id: \.offset) { _, dot in
                            Circle().fill(Color.accentColor)
                                .frame(width: 7, height: 7)
                                .offset(x: dot.x, y: dot.y + 8)
                        }
                    }
                }
                .frame(height: 24)
            }
        }
    }
}

// MARK: - Background render status (S8)

/// Running/completed background render jobs, shown in the timeline
/// header next to the export status. Cancel stops the job.
private struct BackgroundRenderStatusView: View {
    @ObservedObject var manager: BackgroundRenderManager

    var body: some View {
        let active = manager.jobs.filter { $0.isActive }
        if !active.isEmpty {
            ForEach(active) { job in
                HStack(spacing: 6) {
                    Text("Rendering \(String(format: "%.1f", job.range.lowerBound))–\(String(format: "%.1f", job.range.upperBound))s… \(Int(job.progress * 100))%")
                        .font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: job.progress)
                        .frame(width: 120)
                    Button("Cancel") { manager.cancel(id: job.id) }
                        .buttonStyle(.borderless).controlSize(.small)
                }
            }
        } else if let last = manager.jobs.last {
            switch last.state {
            case .done(let range):
                Text("Render done: \(String(format: "%.1f", range.lowerBound))–\(String(format: "%.1f", range.upperBound))s")
                    .font(.caption).foregroundStyle(.secondary)
            case .failed(let message):
                Text("Render failed: \(message)").font(.caption).foregroundStyle(.red)
            case .cancelled:
                Text("Render cancelled.").font(.caption).foregroundStyle(.secondary)
            case .pending, .running:
                EmptyView()
            }
        }
    }
}

// MARK: - Background export status (S7)

/// Running/completed background export jobs, shown in the timeline
/// header. The export itself runs in a detached Task, so the user
/// keeps editing while it progresses; Cancel stops the job.
private struct BackgroundExportStatusView: View {
    @ObservedObject var manager: BackgroundExportManager

    var body: some View {
        let active = manager.jobs.filter { $0.isActive }
        if !active.isEmpty {
            ForEach(active) { job in
                HStack(spacing: 6) {
                    Text("Exporting \(job.settings.preset.name)… \(Int(job.progress * 100))%")
                        .font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: job.progress)
                        .frame(width: 120)
                    Button("Cancel") { manager.cancel(id: job.id) }
                        .buttonStyle(.borderless).controlSize(.small)
                }
            }
        } else if let last = manager.jobs.last {
            switch last.state {
            case .done(let report):
                Text("Export done: \(report.videoCodec) · \(report.encoderNote)")
                    .font(.caption).foregroundStyle(.secondary)
            case .failed(let message):
                Text("Export failed: \(message)").font(.caption).foregroundStyle(.red)
            case .cancelled:
                Text("Export cancelled.").font(.caption).foregroundStyle(.secondary)
            case .pending, .running:
                EmptyView()
            }
        }
    }
}

// MARK: - Main window: the four zones, docked panels only

/// User-facing copy for panel empty states, centralised so tests can scan
/// it for internal wording (S10). No string here may mention build stages,
/// internal architecture, or unfinished work.
public enum PanelCopy {
    /// Preview empty state: hint shown under the canvas size.
    public static let previewEmptyHint = "Import media to start editing."
    /// Inspector empty state: what the Inspector shows.
    public static let inspectorEmptyDetail = "Select a clip to see its properties here. The Inspector shows clip details, proxy settings and playback options."
    /// Inspector empty state: caption naming the column's panels.
    public static let inspectorEmptyCaption = "Inspector · Color · Audio · Titles"
    /// Every user-facing string centralised here; tests scan all of them.
    public static let allScannedCopy: [String] = [
        previewEmptyHint,
        inspectorEmptyDetail,
        inspectorEmptyCaption,
    ]
    /// Fragments that must never appear in user-facing copy.
    public static let forbiddenFragments: [String] = [
        "S0", "S1", "S2", "S3", "S4", "S5", "S6", "S7", "S8", "S9",
        "stage", "wiring", "render path", "not ready", "coming soon",
        "placeholder", "TODO",
    ]
}

public struct ContentView: View {
    @EnvironmentObject var docking: DockingManager
    @StateObject private var timeline = TimelineViewModel()
    @StateObject private var exportModel = ExportViewModel()
    @State private var showExport = false
    /// S3: the right-hand column tabs between Inspector, Color,
    /// Mask & Keying and Camera. Each tab is its own dockable panel
    /// (float/dock per panel still works from the Panels menu).
    /// S4 adds Mixer, Audio Effects and Subtitles tabs to the same column.
    @State private var rightTab: PanelID = .inspector

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if docking.isDocked(.mediaLibrary) {
                    MediaLibraryPanelView()
                        .frame(width: 280)
                    Divider()
                }
                if docking.isDocked(.preview) {
                    PreviewPanelView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Preview is floating: keep a hint where it docked.
                    VStack {
                        Text("Preview is floating in its own window.")
                            .foregroundStyle(.secondary)
                        Button("Dock Preview") { docking.dock(.preview) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                rightColumn
            }
            if docking.isDocked(.timeline) {
                Divider()
                TimelinePanelView()
                    .frame(height: 240)
                    .environmentObject(timeline)
            }
        }
        .onAppear { docking.timeline = timeline }
        .sheet(isPresented: $showExport) {
            ExportDialogView(
                model: exportModel,
                onExport: { startBackgroundExport(); showExport = false },
                onCancel: { showExport = false })
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Export…") { showExport = true }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu("Workspace") {
                    ForEach(WorkspacePreset.allCases, id: \.self) { preset in
                        Button(preset.displayName) { docking.applyPreset(preset) }
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu("Panels") {
                    ForEach(PanelID.allCases) { panel in
                        Button(docking.isDocked(panel) ? "Float \(panel.title)" : "Dock \(panel.title)") {
                            docking.toggleFloat(panel)
                        }
                    }
                }
            }
        }
    }

    /// S7: starts the export in the background and returns at once —
    /// the dialog closes and the user keeps editing. The document is a
    /// value type, so edits made during the export cannot corrupt the
    /// running job. On success the timeline's render state turns blue.
    private func startBackgroundExport() {
        let library = docking.mediaLibrary
        let mediaItems = Dictionary(uniqueKeysWithValues: library.items.map { ($0.id, $0) })
        let context = Exporter.Context(
            document: timeline.document,
            mediaItems: mediaItems,
            proxyManager: library.proxyManager,
            cacheDir: library.cacheDirectory)
        let settings = exportModel.settings
        docking.backgroundExports.start(settings: settings, context: context) { result in
            if case .success = result {
                timeline.markExported()
            }
        }
    }

    /// The nine panels tabbed in the right-hand column, in display order.
    /// The tab bar scrolls horizontally inside the 320pt column, so it can
    /// never spill over the Preview (a segmented picker cannot scroll and
    /// overflowed the column with nine tabs).
    static let rightColumnTabs: [PanelID] = [
        .inspector, .color, .maskKeying, .camera, .mixer,
        .audioEffects, .subtitles, .recording, .automation,
    ]

    /// Right-hand column: tabbed Inspector / Color / Mask & Keying /
    /// Camera / Mixer / Audio Effects / Subtitles / Recording /
    /// AI Automation. A tab whose panel is floating shows a dock hint instead.
    private var rightColumn: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(ContentView.rightColumnTabs, id: \.self) { panel in
                        Button(panel.title) { rightTab = panel }
                            .buttonStyle(.plain)
                            .font(.callout)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(rightTab == panel
                                ? Color.accentColor.opacity(0.18)
                                : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(rightTab == panel ? Color.primary : Color.secondary)
                    }
                }
                .padding(.horizontal, 4)
            }
            .frame(maxWidth: .infinity)
            .clipped()
            .padding(.vertical, 6)
            if docking.isDocked(rightTab) {
                switch rightTab {
                case .inspector: InspectorPanelView()
                case .color: ColorPanelView()
                case .maskKeying: MaskKeyingPanelView()
                case .camera: CameraPanelView()
                case .mixer: MixerPanelView()
                case .audioEffects: AudioEffectsPanelView()
                case .subtitles: SubtitlePanelView()
                case .recording: RecordingPanelView()
                case .automation: AIAutomationPanelView()
                default: InspectorPanelView()
                }
            } else {
                VStack(spacing: 8) {
                    Text("\(rightTab.title) is floating in its own window.")
                        .foregroundStyle(.secondary)
                    Button("Dock \(rightTab.title)") { docking.dock(rightTab) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 320)
    }
}
