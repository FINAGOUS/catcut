import SwiftUI

// MARK: - Four-zone shell (S0 placeholders; real panels land in S1–S4)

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

public struct MediaLibraryPanelView: View {
    @EnvironmentObject var docking: DockingManager
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Media Library", panel: .mediaLibrary)
            Text("No media yet.")
                .foregroundStyle(.secondary)
            Text("Import (AVFoundation probe, proxy generation, thumbnails) arrives in S1. Drag-and-drop and file pickers are not wired in this scaffold.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text("Bins · keywords · ratings · smart selects — S1")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
    }
}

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
                    Text("Metal preview renderer arrives in S3; AVFoundation playback in S1.")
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

public struct InspectorPanelView: View {
    @EnvironmentObject var docking: DockingManager
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Inspector", panel: .inspector)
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
        .padding(12)
    }
}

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
