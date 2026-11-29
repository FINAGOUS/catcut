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

// MARK: - Media Library (S1)

public struct MediaLibraryPanelView: View {
    @EnvironmentObject var docking: DockingManager
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Media Library", panel: .mediaLibrary)
            if let library = docking.mediaLibrary {
                MediaLibraryContentView(library: library)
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
    @State private var importError: ImportFailure?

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
            if library.items.isEmpty {
                Text("No media yet. Import a file or drop one here.")
                    .foregroundStyle(.secondary)
            } else {
                List(library.items, id: \.id, selection: $library.selectedItemID) { item in
                    MediaLibraryRowView(item: item, library: library)
                }
                .listStyle(.plain)
            }
            // Background tasks (proxy / transcode / thumbnail / waveform).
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
            Spacer()
            Text("Bins · keywords · ratings · smart selects — S1 scope is import/probe/proxy; bins arrive later")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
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

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [
            "mp4", "mov", "m4v", "mkv", "webm", "avi", "flv", "wmv",
            "mp3", "m4a", "wav", "aif", "aiff",
        ].compactMap { UTType(filenameExtension: $0) }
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
}

private struct MediaLibraryRowView: View {
    var item: MediaItem
    @ObservedObject var library: MediaLibraryStore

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
                    if let duration = item.durationSeconds {
                        Text(String(format: "%.1fs", duration)).font(.caption2)
                    }
                    if let codec = item.codec {
                        Text(codec).font(.caption2).foregroundStyle(.secondary)
                    }
                    proxyBadge
                }
            }
            Spacer()
        }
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
}

// MARK: - Preview (playback arrives with S1 player wiring in S2; S1 keeps the shell)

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
                    Text("Metal preview renderer arrives in S3; AVFoundation playback in S1/S2.")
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
            Text("Select a clip to see its properties here. Color wheels, curves, HSL and scopes arrive in S3; audio roles and mix in S4.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text("Context inspector: clip · color · audio · titles — S3/S4")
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
        case .missing: return "Missing (hard error in proxy playback)"
        case .cancelled: return "Cancelled"
        }
    }
}

// MARK: - Timeline (S2)

public struct TimelinePanelView: View {
    @EnvironmentObject var docking: DockingManager
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PanelHeader(title: "Timeline", panel: .timeline)
            // Ruler placeholder.
            HStack(spacing: 0) {
                ForEach(0..<12, id: \.self) { second in
                    Text("00:\(String(format: "%02d", second))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            // Track placeholders: V1 / A1 / A2.
            ForEach(["V1", "A1", "A2"], id: \.self) { track in
                HStack(spacing: 6) {
                    Text(track)
                        .font(.caption2)
                        .frame(width: 28, alignment: .leading)
                        .foregroundStyle(.secondary)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(track == "V1" ? Color.blue.opacity(0.25) : Color.green.opacity(0.2))
                        .frame(height: 28)
                        .overlay(alignment: .leading) {
                            Text(track == "V1" ? "Main storyline — empty" : "Role lane — empty")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 8)
                        }
                }
            }
            Spacer()
            Text("Magnetic timeline, Roles, transitions, keyframes — S2")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
    }
}

// MARK: - Main window: the four zones, docked panels only

public struct ContentView: View {
    @EnvironmentObject var docking: DockingManager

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
                if docking.isDocked(.inspector) {
                    Divider()
                    InspectorPanelView()
                        .frame(width: 300)
                }
            }
            if docking.isDocked(.timeline) {
                Divider()
                TimelinePanelView()
                    .frame(height: 240)
            }
        }
        .toolbar {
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
}
