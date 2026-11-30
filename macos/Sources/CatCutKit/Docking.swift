import AppKit
import SwiftUI

// MARK: - Panel identity

public enum PanelID: String, Codable, CaseIterable, Hashable, Identifiable {
    case mediaLibrary, preview, inspector, timeline
    /// S3 panels: colour, mask & keying, camera. They dock in the
    /// inspector column as tabs (see ContentView) and can float.
    case color, maskKeying, camera
    /// S4 panels: mixer, audio effects, subtitles. Same tab column.
    case mixer, audioEffects, subtitles
    /// S5 panel: recording. Same tab column.
    case recording
    /// S6 panel: AI automation. Same tab column.
    case automation

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mediaLibrary: return "Media Library"
        case .preview: return "Preview"
        case .inspector: return "Inspector"
        case .timeline: return "Timeline"
        case .color: return "Color"
        case .maskKeying: return "Mask & Keying"
        case .camera: return "Camera"
        case .mixer: return "Mixer"
        case .audioEffects: return "Audio Effects"
        case .subtitles: return "Subtitles"
        case .recording: return "Recording"
        case .automation: return "AI Automation"
        }
    }
}

// MARK: - Codable geometry (CGRect itself is Codable, but an explicit
// x/y/w/h struct keeps the workspace JSON stable and human-readable)

public struct CodableRect: Codable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

public struct PanelState: Codable, Equatable {
    public var docked: Bool
    public var frame: CodableRect

    public init(docked: Bool, frame: CodableRect) {
        self.docked = docked
        self.frame = frame
    }
}

public struct WorkspaceState: Codable, Equatable {
    public var panels: [PanelID: PanelState]
    public var activePreset: String?
    /// The main window's frame (used by the dual-screen preset).
    public var mainWindowFrame: CodableRect?
    /// True when the dual-screen preset was requested but only one screen exists.
    public var dualScreenDegraded: Bool

    public init(
        panels: [PanelID: PanelState],
        activePreset: String? = nil,
        mainWindowFrame: CodableRect? = nil,
        dualScreenDegraded: Bool = false
    ) {
        self.panels = panels
        self.activePreset = activePreset
        self.mainWindowFrame = mainWindowFrame
        self.dualScreenDegraded = dualScreenDegraded
    }

    public static func `default`() -> WorkspaceState {
        WorkspaceState(
            panels: [
                .mediaLibrary: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 280, height: 600)),
                .preview: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 960, height: 540)),
                .inspector: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 300, height: 600)),
                .timeline: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 1280, height: 240)),
                .color: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 320, height: 600)),
                .maskKeying: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 320, height: 600)),
                .camera: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 320, height: 600)),
                .mixer: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 320, height: 600)),
                .audioEffects: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 320, height: 600)),
                .subtitles: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 320, height: 600)),
                .recording: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 320, height: 600)),
                .automation: PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 320, height: 600)),
            ],
            activePreset: "edit",
            mainWindowFrame: nil,
            dualScreenDegraded: false
        )
    }
}

// MARK: - Workspace presets (pure geometry — testable without a display)

public enum WorkspacePreset: String, CaseIterable, Codable {
    case edit, color, audio, dualScreen

    public var displayName: String {
        switch self {
        case .edit: return "Edit"
        case .color: return "Color"
        case .audio: return "Audio"
        case .dualScreen: return "Dual-screen"
        }
    }

    /// Computes the workspace layout for a preset from the given screen frames.
    /// Pure function: no AppKit calls, so XCTest can drive it with fake screens.
    public static func layout(for preset: WorkspacePreset, screens: [CGRect]) -> WorkspaceState {
        switch preset {
        case .edit, .color, .audio:
            // S0: all three presets dock all four panels. Later stages change
            // panel widths / which inspector tab is frontmost; the docked
            // geometry is identical for now.
            var state = WorkspaceState.default()
            state.activePreset = preset.rawValue
            return state
        case .dualScreen:
            return dualScreenLayout(screens: screens)
        }
    }

    /// Dual-screen (user's spec): preview on the big screen, timeline on the
    /// long bottom screen, media library + inspector docked in the main window
    /// on that second screen above the timeline. (The dedicated Audio panel
    /// arrives in S4; until then the Inspector stands in for color/audio.)
    private static func dualScreenLayout(screens: [CGRect]) -> WorkspaceState {
        var state = WorkspaceState.default()
        state.activePreset = "dualScreen"
        guard screens.count >= 2 else {
            // Degraded fallback: one screen cannot show the dual-screen layout.
            // Fall back to the Edit layout and say so, rather than floating
            // panels on top of each other.
            state.dualScreenDegraded = true
            return state
        }
        let sorted = screens.sorted { $0.width * $0.height > $1.width * $1.height }
        let big = sorted[0]
        let second = sorted[1]
        let inset: CGFloat = 24
        let timelineHeight: CGFloat = 300

        state.panels[.preview] = PanelState(
            docked: false,
            frame: CodableRect(big.insetBy(dx: inset, dy: inset))
        )
        state.panels[.timeline] = PanelState(
            docked: false,
            frame: CodableRect(CGRect(
                x: second.minX + inset,
                y: second.minY + inset,
                width: second.width - inset * 2,
                height: timelineHeight
            ))
        )
        state.panels[.mediaLibrary] = PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 280, height: 600))
        state.panels[.inspector] = PanelState(docked: true, frame: CodableRect(x: 0, y: 0, width: 300, height: 600))
        // Main window sits on the second screen, above the floating timeline.
        state.mainWindowFrame = CodableRect(CGRect(
            x: second.minX + inset,
            y: second.minY + inset + timelineHeight + 12,
            width: second.width - inset * 2,
            height: second.height - timelineHeight - inset * 2 - 12
        ))
        return state
    }
}

// MARK: - Docking manager (AppKit-backed; SwiftUI has no QDockWidget equivalent)

/// Each panel lives either docked inside the main window (rendered by
/// `ContentView` from `state`) or floating in its own `NSWindow`, which the
/// user can drag to any screen — including a second display — like any
/// normal macOS window. The state machine (dock/float/preset/save/restore)
/// is fully testable with `windowsEnabled == false`; real windows are only
/// created when the app sets `windowsEnabled = true` on launch.
@MainActor
public final class DockingManager: NSObject, ObservableObject, NSWindowDelegate {
    public static let userDefaultsKey = "CatCut.Workspace.v1"

    @Published public private(set) var state: WorkspaceState

    /// False in tests / headless runs: state changes happen, no NSWindow is made.
    public var windowsEnabled = false

    /// The S1 media library store. Owned here (not via .environmentObject)
    /// because floating panels are hosted with only the DockingManager in
    /// their environment. It always exists — created in init — so panels
    /// never see a nil library.
    public var mediaLibrary: MediaLibraryStore

    /// The timeline view model, for panels that insert into the timeline
    /// (S5 recording). Set by ContentView on appear; mirrors mediaLibrary.
    public var timeline: TimelineViewModel? = nil

    /// S7: non-modal background exports. Owned here so every panel
    /// (timeline status, export sheet) sees the same jobs.
    public var backgroundExports = BackgroundExportManager()

    private var floatingWindows: [PanelID: NSWindow] = [:]
    /// Panels being closed programmatically (dock/preset), so `windowWillClose`
    /// does not re-enter and dock them a second time.
    private var programmaticClose: Set<PanelID> = []
    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.mediaLibrary = MediaLibraryStore()
        if let data = userDefaults.data(forKey: Self.userDefaultsKey),
           let saved = try? JSONDecoder().decode(WorkspaceState.self, from: data) {
            self.state = saved
        } else {
            self.state = WorkspaceState.default()
        }
        super.init()
    }

    // MARK: State machine

    public func isDocked(_ panel: PanelID) -> Bool {
        state.panels[panel]?.docked ?? true
    }

    public func float(_ panel: PanelID, frame: CGRect? = nil) {
        var panelState = state.panels[panel] ?? PanelState(
            docked: true,
            frame: CodableRect(x: 100, y: 100, width: 640, height: 400)
        )
        panelState.docked = false
        if let frame {
            panelState.frame = CodableRect(frame)
        } else if windowsEnabled, let main = NSScreen.main {
            // Center a sensible default floating frame on the main screen.
            let size = CGSize(width: 640, height: 400)
            panelState.frame = CodableRect(CGRect(
                x: main.frame.midX - size.width / 2,
                y: main.frame.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
        }
        state.panels[panel] = panelState
        if windowsEnabled { openFloatingWindow(for: panel) }
        saveWorkspace()
    }

    public func dock(_ panel: PanelID) {
        var panelState = state.panels[panel] ?? PanelState(
            docked: false,
            frame: CodableRect(x: 100, y: 100, width: 640, height: 400)
        )
        panelState.docked = true
        state.panels[panel] = panelState
        closeFloatingWindow(for: panel)
        saveWorkspace()
    }

    public func toggleFloat(_ panel: PanelID) {
        isDocked(panel) ? float(panel) : dock(panel)
    }

    /// Applies a preset. Pass explicit `screens` in tests; the app passes nil
    /// and the real screens (`NSScreen.screens`) are used.
    public func applyPreset(_ preset: WorkspacePreset, screens: [CGRect]? = nil) {
        let screenFrames = screens ?? NSScreen.screens.map(\.frame)
        state = WorkspacePreset.layout(for: preset, screens: screenFrames)
        if windowsEnabled { syncWindows() }
        saveWorkspace()
    }

    public func resetToDefault() {
        state = WorkspaceState.default()
        if windowsEnabled { syncWindows() }
        saveWorkspace()
    }

    // MARK: Persistence

    public func saveWorkspace() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        userDefaults.set(data, forKey: Self.userDefaultsKey)
    }

    public func restoreWorkspace() {
        guard let data = userDefaults.data(forKey: Self.userDefaultsKey),
              let saved = try? JSONDecoder().decode(WorkspaceState.self, from: data) else { return }
        state = saved
        if windowsEnabled { syncWindows() }
    }

    // MARK: Floating windows (AppKit)

    public func panelView(for panel: PanelID) -> AnyView {
        switch panel {
        case .mediaLibrary: return AnyView(MediaLibraryPanelView())
        case .preview: return AnyView(PreviewPanelView())
        case .inspector: return AnyView(InspectorPanelView())
        case .timeline: return AnyView(TimelinePanelView())
        case .color: return AnyView(ColorPanelView())
        case .maskKeying: return AnyView(MaskKeyingPanelView())
        case .camera: return AnyView(CameraPanelView())
        case .mixer: return AnyView(MixerPanelView())
        case .audioEffects: return AnyView(AudioEffectsPanelView())
        case .subtitles: return AnyView(SubtitlePanelView())
        case .recording: return AnyView(RecordingPanelView())
        case .automation: return AnyView(AIAutomationPanelView())
        }
    }

    /// Minimum size of a floating panel window. A floated panel must
    /// always render as a normal window: without an explicit content
    /// size the hosted SwiftUI view can collapse the window to a
    /// narrow pill (S10 screenshot: the mixer floated as a vertical
    /// strip with the traffic lights stacked over the Preview).
    public static let floatingMinSize = CGSize(width: 320, height: 300)

    /// Sanitizes a restored/saved floating frame: never smaller than
    /// the minimum, never zero-sized, never fully off-screen.
    static func sanitizedFloatingFrame(_ frame: CGRect) -> CGRect {
        var rect = frame
        rect.size.width = max(rect.size.width, floatingMinSize.width)
        rect.size.height = max(rect.size.height, floatingMinSize.height)
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            if !visible.intersects(rect) {
                rect.origin = CGPoint(
                    x: visible.midX - rect.width / 2,
                    y: visible.midY - rect.height / 2)
            }
        }
        return rect
    }

    private func openFloatingWindow(for panel: PanelID) {
        if floatingWindows[panel] != nil { return }
        guard let frame = state.panels[panel]?.frame.cgRect else { return }
        let rect = Self.sanitizedFloatingFrame(frame)
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = panel.title
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = Self.floatingMinSize
        // Pin the hosted view to a usable minimum size so the window
        // can never collapse to a pill around its content.
        let host = NSHostingController(rootView:
            panelView(for: panel)
                .frame(minWidth: Self.floatingMinSize.width, minHeight: Self.floatingMinSize.height)
                .environmentObject(self))
        window.contentViewController = host
        // Set the content size explicitly AFTER installing the hosting
        // controller: the hosting view's fitting size must not shrink
        // the window below the frame we opened it with.
        window.setContentSize(rect.size)
        floatingWindows[panel] = window
        window.makeKeyAndOrderFront(nil)
    }

    private func closeFloatingWindow(for panel: PanelID) {
        guard let window = floatingWindows[panel] else { return }
        floatingWindows[panel] = nil
        programmaticClose.insert(panel)
        // Unbind the hosted SwiftUI content BEFORE releasing the window:
        // the NSHostingController must not outlive (or be torn down with)
        // a window that still points at it.
        window.contentViewController = nil
        window.close()
        programmaticClose.remove(panel)
    }

    private func syncWindows() {
        for panel in PanelID.allCases {
            if isDocked(panel) {
                closeFloatingWindow(for: panel)
            } else if floatingWindows[panel] == nil {
                openFloatingWindow(for: panel)
            }
        }
    }

    // MARK: NSWindowDelegate

    public func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let panel = floatingWindows.first(where: { $0.value === window })?.key else { return }
        if programmaticClose.contains(panel) { return }
        // User closed the floating window with the red button: dock the panel
        // back instead of losing it.
        floatingWindows[panel] = nil
        window.contentViewController = nil
        var panelState = state.panels[panel] ?? PanelState(
            docked: false,
            frame: CodableRect(window.frame)
        )
        panelState.docked = true
        state.panels[panel] = panelState
        saveWorkspace()
    }

    public func windowDidMove(_ notification: Notification) {
        recordFloatingFrame(from: notification)
    }

    public func windowDidResize(_ notification: Notification) {
        recordFloatingFrame(from: notification)
    }

    private func recordFloatingFrame(from notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let panel = floatingWindows.first(where: { $0.value === window })?.key,
              var panelState = state.panels[panel] else { return }
        panelState.frame = CodableRect(window.frame)
        state.panels[panel] = panelState
        saveWorkspace()
    }
}
