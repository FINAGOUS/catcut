import SwiftUI

// MARK: - Recording panel (S5)
//
// Source picker (display / window / region) + camera / mic / system-audio
// toggles, start / pause / stop, live marker button, elapsed time.
// On stop the recording is imported into the S1 media library (probe +
// proxy + thumbnail + waveform run automatically) and can be inserted
// onto the timeline with its markers.

@MainActor
public final class RecordingViewModel: ObservableObject {
    @Published public var config = RecordingConfig()
    @Published public var displays: [RecordingSources.DisplayInfo] = []
    @Published public var windows: [RecordingSources.WindowInfo] = []
    @Published public var microphones: [String] = []
    @Published public var cameras: [String] = []
    @Published public var state: RecordingSession.State = .idle
    @Published public var elapsedSeconds: Double = 0
    @Published public var markers: [RecordingMarker] = []
    @Published public var errorMessage: String?
    @Published public var lastResult: RecordingResult?
    @Published public var lastImportedItem: MediaItem?
    @Published public var lastImportedAt: Date?

    private var engine: RecordingEngine?
    private var timer: Timer?
    private weak var docking: DockingManager?

    public init() {}

    public func attach(docking: DockingManager) {
        self.docking = docking
    }

    public func refreshSources() async {
        displays = await RecordingSources.displays()
        windows = await RecordingSources.windows()
        microphones = RecordingSources.microphones()
        cameras = RecordingSources.cameras()
        if config.source.kind == .display, config.source.displayID == 0,
           let first = displays.first {
            config.source.displayID = first.id
            config.source.displayName = first.name
        }
    }

    public func startRecording() async {
        errorMessage = nil
        lastResult = nil
        let engine = RecordingEngine()
        self.engine = engine
        do {
            _ = try await engine.start(config: config)
            state = .recording
            startTimer()
        } catch {
            self.engine = nil
            errorMessage = error.localizedDescription
        }
    }

    public func togglePause() {
        guard let engine else { return }
        do {
            if state == .recording {
                try engine.pause()
                state = .paused
            } else if state == .paused {
                try engine.resume()
                state = .recording
            }
            syncFromEngine()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func mark(label: String = "") {
        guard let engine else { return }
        do {
            _ = try engine.mark(label: label)
            syncFromEngine()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func stopRecording() async {
        guard let engine else { return }
        do {
            let result = try await engine.stop()
            lastResult = result
            state = .finished
            stopTimer()
            syncFromEngine()
            await importIntoLibrary(result)
        } catch {
            state = .finished
            stopTimer()
            errorMessage = error.localizedDescription
        }
        self.engine = nil
    }

    /// Inserts the last recording (with its markers) at the end of the
    /// timeline. The clip starts where the timeline currently ends, so
    /// the markers land at clip start + recorded time.
    public func insertLastRecordingIntoTimeline() {
        guard let item = lastImportedItem,
              let timeline = docking?.timeline else { return }
        let clipStart = timeline.document.durationSeconds
        timeline.insertMediaItem(item)
        guard let result = lastResult else { return }
        for marker in result.markers {
            timeline.document.addMarker(
                time: clipStart + marker.timeSeconds, text: marker.label)
        }
    }

    private func importIntoLibrary(_ result: RecordingResult) async {
        guard let docking else { return }
        let library = docking.mediaLibrary
        await library.importFile(url: result.outputURL)
        // importFile appends the item before it returns, so it is in the
        // store's items by the time this await resumes.
        if let item = library.items.first(where: { $0.path == result.outputURL.path }) {
            lastImportedItem = item
            lastImportedAt = Date()
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.syncFromEngine() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func syncFromEngine() {
        guard let engine else { return }
        let snapshot = engine.sessionSnapshot
        state = snapshot.state
        elapsedSeconds = snapshot.elapsedSeconds
        markers = snapshot.markers
    }
}

private func formatElapsed(_ seconds: Double) -> String {
    let total = Int(seconds)
    return String(format: "%02d:%02d", total / 60, total % 60)
}

public struct RecordingPanelView: View {
    @EnvironmentObject var docking: DockingManager
    @StateObject private var viewModel = RecordingViewModel()
    @State private var markerLabel = ""

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Record").font(.headline)
            Picker("Source", selection: $viewModel.config.source.kind) {
                Text("Display").tag(RecordingSourceKind.display)
                Text("Window").tag(RecordingSourceKind.window)
                Text("Region").tag(RecordingSourceKind.region)
            }
            .pickerStyle(.segmented)
            .disabled(viewModel.state == .recording || viewModel.state == .paused)

            switch viewModel.config.source.kind {
            case .display:
                if viewModel.displays.isEmpty {
                    Text("No display found. Grant Screen Recording permission in System Settings → Privacy & Security → Screen Recording, then reopen CatCut.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Display", selection: $viewModel.config.source.displayID) {
                        ForEach(viewModel.displays, id: \.id) { display in
                            Text("\(display.name) — \(display.width)×\(display.height)").tag(display.id)
                        }
                    }
                }
            case .window:
                if viewModel.windows.isEmpty {
                    Text("No shareable window found. Open a window and grant Screen Recording permission, then reopen CatCut.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Window", selection: $viewModel.config.source.windowID) {
                        ForEach(viewModel.windows, id: \.id) { window in
                            Text(window.title.isEmpty ? window.appName : "\(window.appName) — \(window.title)").tag(window.id)
                        }
                    }
                }
            case .region:
                HStack {
                    TextField("X", value: $viewModel.config.source.region.x, format: .number)
                        .textFieldStyle(.roundedBorder)
                    TextField("Y", value: $viewModel.config.source.region.y, format: .number)
                        .textFieldStyle(.roundedBorder)
                    TextField("W", value: $viewModel.config.source.region.width, format: .number)
                        .textFieldStyle(.roundedBorder)
                    TextField("H", value: $viewModel.config.source.region.height, format: .number)
                        .textFieldStyle(.roundedBorder)
                }
                Text("Region is captured from the selected display.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("Frame rate", selection: $viewModel.config.frameRate) {
                Text("30 fps").tag(30.0)
                Text("60 fps").tag(60.0)
            }
            .pickerStyle(.segmented)
            .disabled(viewModel.state == .recording || viewModel.state == .paused)

            Toggle("Camera overlay (picture-in-picture)", isOn: $viewModel.config.captureCamera)
                .disabled(viewModel.state == .recording || viewModel.state == .paused)
            if viewModel.config.captureCamera {
                Picker("Overlay corner", selection: $viewModel.config.cameraOverlay.position) {
                    ForEach(CameraOverlayPosition.allCases, id: \.self) { position in
                        Text(position.rawValue).tag(position)
                    }
                }
                if viewModel.cameras.isEmpty {
                    Text("No camera found on this Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle("Microphone", isOn: $viewModel.config.includeMicrophone)
                .disabled(viewModel.state == .recording || viewModel.state == .paused)
            if viewModel.config.includeMicrophone && viewModel.microphones.isEmpty {
                Text("No microphone found on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Toggle("System audio", isOn: $viewModel.config.includeSystemAudio)
                .disabled(viewModel.state == .recording || viewModel.state == .paused)

            HStack(spacing: 8) {
                Button(viewModel.state == .idle || viewModel.state == .finished ? "Start" : "Recording…") {
                    Task { await viewModel.startRecording() }
                }
                .disabled(viewModel.state == .recording || viewModel.state == .paused)
                Button(viewModel.state == .paused ? "Resume" : "Pause") {
                    viewModel.togglePause()
                }
                .disabled(viewModel.state != .recording && viewModel.state != .paused)
                Button("Stop") {
                    Task { await viewModel.stopRecording() }
                }
                .disabled(viewModel.state != .recording && viewModel.state != .paused)
            }

            HStack(spacing: 8) {
                Text(formatElapsed(viewModel.elapsedSeconds))
                    .font(.system(.title2, design: .monospaced))
                if viewModel.state == .recording {
                    Text("● REC").foregroundStyle(.red).font(.caption)
                } else if viewModel.state == .paused {
                    Text("❚❚ Paused").foregroundStyle(.secondary).font(.caption)
                }
            }

            HStack(spacing: 8) {
                TextField("Marker label (optional)", text: $markerLabel)
                    .textFieldStyle(.roundedBorder)
                Button("Mark") {
                    viewModel.mark(label: markerLabel)
                    markerLabel = ""
                }
                .disabled(viewModel.state != .recording && viewModel.state != .paused)
            }

            if !viewModel.markers.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(viewModel.markers.enumerated()), id: \.offset) { _, marker in
                        Text("\(formatElapsed(marker.timeSeconds)) — \(marker.label)")
                            .font(.caption)
                    }
                }
            }

            if let result = viewModel.lastResult {
                Divider()
                Text("Saved: \(result.outputURL.lastPathComponent)")
                    .font(.caption)
                Text(result.diagnostics.summaryLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if viewModel.lastImportedItem != nil {
                    Button("Insert into timeline (with markers)") {
                        viewModel.insertLastRecordingIntoTimeline()
                    }
                } else {
                    Text("Import into the media library is still running.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let error = viewModel.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Spacer()
        }
        .padding(10)
        .task {
            viewModel.attach(docking: docking)
            await viewModel.refreshSources()
        }
    }
}
