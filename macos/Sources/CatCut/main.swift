import Foundation
import SwiftUI
import CatCutKit

/// CatCut macOS — S10 entry point.
/// `--smoke-test` prints a line and exits 0 (used by CI, no windows opened).
/// `--version` prints the version and exits 0.
@main
struct CatCutMain: App {
    @StateObject private var docking = DockingManager()
    @State private var showOnboarding = false

    init() {
        let args = CommandLine.arguments
        if args.contains("--smoke-test") {
            print("CatCut macOS smoke OK")
            exit(0)
        }
        if args.contains("--version") {
            print("CatCut macOS 0.11.0 (S10)")
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(docking)
                .onAppear {
                    docking.windowsEnabled = true
                    if !OnboardingState.isCompleted() { showOnboarding = true }
                }
                .frame(minWidth: 900, minHeight: 600)
                .sheet(isPresented: $showOnboarding) {
                    OnboardingView(onDone: {
                        OnboardingState.markCompleted()
                        showOnboarding = false
                    })
                    .environmentObject(docking)
                }
        }
        .commands {
            CommandMenu("Workspace") {
                Button("Show Onboarding…") { showOnboarding = true }
                Divider()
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
