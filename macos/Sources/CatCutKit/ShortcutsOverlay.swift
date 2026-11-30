import AppKit
import SwiftUI

// MARK: - Keyboard shortcuts overlay (S10)
//
// A toolbar button opens this floating window. It lists every shortcut
// the app supports, grouped by area, from the same ShortcutManager
// table that dispatches them — so the list can never drift from the
// real bindings (including user rebinds).

/// Grouped shortcut rows, derived from one ShortcutManager. Pure data:
/// the view and the tests both read from here, never from a copy.
public enum ShortcutsOverlayData {
    public struct Row: Equatable {
        public var name: String
        public var key: String
    }

    public struct Group: Equatable {
        public var title: String
        public var rows: [Row]
    }

    public static let playback: [ShortcutAction] = [
        .playPause, .shuttleReverse, .shuttleStop, .shuttleForward,
        .stepFrameBack, .stepFrameForward, .goToStart, .goToEnd,
    ]

    public static let editing: [ShortcutAction] = [
        .markIn, .markOut, .blade, .rippleDelete, .trimStart, .trimEnd,
    ]

    public static let navigation: [ShortcutAction] = [
        .addMarker, .selectNextClip, .selectPreviousClip,
        .zoomTimelineIn, .zoomTimelineOut,
    ]

    /// Every action exactly once, in group order. The key shown is the
    /// manager's current binding (a rebind shows up here automatically).
    public static func groups(manager: ShortcutManager) -> [Group] {
        [
            ("Playback", playback),
            ("Editing", editing),
            ("Navigation", navigation),
        ].map { title, actions in
            Group(title: title, rows: actions.map { action in
                Row(
                    name: cleanName(action.displayName),
                    key: (manager.key(for: action) ?? action.defaultKey).displayString)
            })
        }
    }

    /// "Mark In (I)" -> "Mark In"; the key is shown in its own column.
    static func cleanName(_ displayName: String) -> String {
        if let range = displayName.range(of: " (", options: .backwards) {
            return String(displayName[..<range.lowerBound])
        }
        return displayName
    }
}

public struct ShortcutsOverlayView: View {
    public var manager: ShortcutManager

    public init(manager: ShortcutManager = ShortcutManager()) {
        self.manager = manager
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Keyboard Shortcuts").font(.headline)
                .padding([.top, .horizontal])
            Text("Every shortcut the app supports. Rebinds show up here automatically.")
                .font(.caption).foregroundStyle(.secondary)
                .padding([.bottom, .horizontal])
            List {
                ForEach(ShortcutsOverlayData.groups(manager: manager), id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.rows, id: \.name) { row in
                            HStack {
                                Text(row.name)
                                Spacer()
                                Text(row.key)
                                    .font(.caption).monospaced()
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.15))
                                    .cornerRadius(4)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
        .frame(minWidth: 360, minHeight: 400)
    }
}

/// The floating window behind the toolbar button. One window, reused:
/// closing it with the red button keeps it alive (not released), so
/// opening it again is instant.
public enum ShortcutsOverlayWindow {
    private static var window: NSWindow?

    public static func show(manager: ShortcutManager = ShortcutManager()) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: ShortcutsOverlayView(manager: manager))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Keyboard Shortcuts"
        window.isReleasedWhenClosed = false
        window.contentMinSize = CGSize(width: 360, height: 400)
        window.contentViewController = host
        window.setContentSize(NSSize(width: 420, height: 560))
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    public static func close() {
        window?.close()
        window = nil
    }
}

/// The toolbar button. Place it in ContentView's toolbar; one click
/// opens the floating shortcuts window.
public struct ShortcutsButton: View {
    public init() {}

    public var body: some View {
        Button("Shortcuts") { ShortcutsOverlayWindow.show() }
            .help("Show all keyboard shortcuts")
    }
}
