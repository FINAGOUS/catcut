import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - First-launch onboarding (S10)
//
// Shown once, on first launch. Skippable; re-openable from the
// Workspace menu. Four pages: welcome -> import your first media ->
// timeline basics -> export. Copy is finished-product language;
// no stage/internal wording anywhere.

// MARK: Completion flag

public enum OnboardingState {
    public static let completedKey = "CatCut.OnboardingCompleted.v1"

    public static func isCompleted(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: completedKey)
    }

    public static func markCompleted(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: completedKey)
    }

    public static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: completedKey)
    }
}

// MARK: Copy (kept in one place so tests can scan it)

public enum OnboardingCopy {
    public struct Page: Equatable {
        public var title: String
        public var body: String
    }

    public static let pages: [Page] = [
        Page(
            title: "Welcome to CatCut",
            body: "Edit video the way you shoot it: import, cut on the timeline, colour, mix, export — all in one window."),
        Page(
            title: "Import your first media",
            body: "Bring in a video, audio or image file — or load the built-in demo clips and try the timeline right away."),
        Page(
            title: "Cut on the timeline",
            body: "Drag clips from the Media Library onto the timeline. Cmd+B splits at the playhead. I and O mark in and out. J, K and L shuttle."),
        Page(
            title: "Ready when you are",
            body: "Proxy previews are on, so editing stays smooth even on big files. Exports always use your original files, never the proxies."),
    ]

    public static var allText: [String] {
        pages.flatMap { [$0.title, $0.body] }
    }
}

// MARK: View

public struct OnboardingView: View {
    @EnvironmentObject var docking: DockingManager
    @State private var page = 0
    @State private var status: String? = nil
    @State private var didImport = false

    /// Called when the user finishes or skips: the caller marks the
    /// onboarding completed and dismisses the sheet.
    public var onDone: () -> Void

    public init(onDone: @escaping () -> Void) {
        self.onDone = onDone
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(OnboardingCopy.pages[page].title)
                .font(.largeTitle).bold()
            Text(OnboardingCopy.pages[page].body)
                .foregroundStyle(.secondary)
            if page == 1 { importActions }
            Spacer()
            if let status {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Skip") { finish() }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                Text("\(page + 1) of \(OnboardingCopy.pages.count)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if page > 0 { Button("Back") { page -= 1 } }
                if page < OnboardingCopy.pages.count - 1 {
                    Button("Next") { page += 1 }.buttonStyle(.borderedProminent)
                } else {
                    Button("Start editing") { finish() }.buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(24)
        .frame(width: 560, height: 420)
    }

    private func finish() { onDone() }

    private var importActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Import media…") { importMedia() }
                .buttonStyle(.borderedProminent)
            Button("Load built-in demo clips") { loadDemoClips() }
                .buttonStyle(.bordered)
            if didImport {
                Text("Clips are in your Media Library — drag one onto the timeline.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func importMedia() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MediaLibraryPanelView.importableExtensions
            .compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose video, audio or image files to import."
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task {
            var imported = 0
            for url in urls {
                await docking.mediaLibrary.importFile(url: url)
                imported += 1
            }
            status = imported == 1
                ? "Imported 1 file."
                : "Imported \(imported) files."
            didImport = imported > 0
        }
    }

    /// Loads the built-in demo clips into the Media Library: the two
    /// committed sample clips plus one chord pad and one drum loop.
    /// The 4K ProRes clips are in the bundle too, for manual import.
    private func loadDemoClips() {
        Task {
            var names: [String] = []
            for name in BundledLUTs.demoMediaFiles {
                if let url = BundledLUTs.demoMediaURL(named: name) {
                    await docking.mediaLibrary.importFile(url: url)
                    names.append(name)
                }
            }
            for kind in ["pad", "loop"] {
                if let file = BundledAudio.files.first(where: { $0.kind == kind }),
                   let url = BundledAudio.url(for: file) {
                    await docking.mediaLibrary.importFile(url: url)
                    names.append(file.resourceName)
                }
            }
            if names.isEmpty {
                status = "Demo clips are not in this build."
            } else {
                status = "Loaded \(names.count) demo clips."
                didImport = true
            }
        }
    }
}
