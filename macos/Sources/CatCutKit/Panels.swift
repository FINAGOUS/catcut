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
            Text("Bins · keywords · ratings · smart selects — managed by libraryManager; optimized media and cache quota run as background tasks")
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
                    Text("Shared Metal/software render path (S2) composites the timeline; playback wiring continues in S4.")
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

// MARK: - Timeline (S2: magnetic-lite lanes, playhead, trim, snap, transitions, keyframes)

public struct TimelinePanelView: View {
    @EnvironmentObject var docking: DockingManager
    @EnvironmentObject var timeline: TimelineViewModel
    public init() {}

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
            Spacer()
        }
        .padding(12)
        .onAppear { timeline.startAltKeyMonitor(); timeline.startShortcutMonitor() }
    }

    // MARK: S8 background render trigger (explicit user action)

    /// Builds the shared-path renderer for this timeline from the
    /// media library, or nil when the library is not loaded.
    private func timelineRenderer() -> RenderRangeRenderer? {
        guard let library = docking.mediaLibrary else { return nil }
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
        guard let library = docking.mediaLibrary else { return }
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

    /// S3 right-hand column: tabbed Inspector / Color / Mask & Keying /
    /// Camera. A tab whose panel is floating shows a dock hint instead.
    /// S4 adds Mixer / Audio Effects / Subtitles tabs.
    /// S5 adds the Recording tab.
    /// S6 adds the AI Automation tab.
    private var rightColumn: some View {
        VStack(spacing: 0) {
            Picker("Panel", selection: $rightTab) {
                ForEach([PanelID.inspector, .color, .maskKeying, .camera, .mixer, .audioEffects, .subtitles, .recording, .automation], id: \.self) { panel in
                    Text(panel.title).tag(panel)
                }
            }
            .pickerStyle(.segmented)
            .padding(6)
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
