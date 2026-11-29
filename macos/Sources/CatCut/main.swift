import Foundation
import SwiftUI
import CatCutKit

/// CatCut macOS — S4 audio, subtitles & export entry point.
/// `--smoke-test` prints a line and exits 0 (used by CI, no windows opened).
/// `--version` prints the version and exits 0.
@main
struct CatCutMain: App {
    @StateObject private var docking = DockingManager()

    init() {
        docking.mediaLibrary = MediaLibraryStore()
        let args = CommandLine.arguments
        if args.contains("--smoke-test") {
            print("CatCut macOS smoke OK")
            exit(0)
        }
        if args.contains("--version") {
            print("CatCut macOS 0.5.0 (S4 audio, subtitles & export)")
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(docking)
                .onAppear { docking.windowsEnabled = true }
                .frame(minWidth: 900, minHeight: 600)
        }
        .commands {
            CommandMenu("Workspace") {
                ForEach(WorkspacePreset.allCases, id: \.self) { preset in
                    Button(preset.displayName) { docking.applyPreset(preset) }
                }
                Divider()
                ForEach(PanelID.allCases) { panel in
                    Button(docking.isDocked(panel) ? "Float \(panel.title)" : "Dock \(panel.title)") {
                        docking.toggleFloat(panel)
                    }
                }
            }
        }
    }
}
