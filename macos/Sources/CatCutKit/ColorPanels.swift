// MARK: - Colour / mask & keying / camera panels (S3)
//
// SwiftUI panels wired into the S0 docking shell (see Panels.swift).
// The view models are headless-testable: grade state, LUT import,
// preset application and scope numbers live in plain Swift, SwiftUI
// only renders them.

import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Colour panel view model

/// Face-detection state for the beauty section: idle, detecting,
/// found (with the detected count), none-found, or failed. The
/// `.noneFound` case is a real result, not an error — it means the
/// detector ran cleanly and saw nobody, so beauty applies nowhere.
public enum BeautyDetectionState: Equatable, Sendable {
    case idle
    case detecting
    case found(count: Int)
    case noneFound
    case failed(String)
}

public final class ColorPanelViewModel: ObservableObject {
    @Published public var grade: AdvancedColor = AdvancedColor()
    @Published public var library: LUTLibrary = LUTLibrary()
    @Published public var stills: ReferenceStillLibrary = ReferenceStillLibrary()
    @Published public var beforeAfter: BeforeAfterCompare = BeforeAfterCompare()
    @Published public var compareOn: Bool = false
    @Published public var lutError: String? = nil
    @Published public var scopes: ScopeNumbers? = nil
    @Published public var workingSpace: ColorSpace = .rec709
    @Published public var inputSpace: ColorSpace = .sRGB
    @Published public var outputSpace: ColorSpace = .rec709

    public init() {}

    /// Imports a .cube file's text into the library (17/33 only).
    @discardableResult
    public func importLUT(name: String, category: String, cubeText: String) -> Bool {
        do {
            _ = try parseCube(cubeText)
            library.entries.append(LUTLibraryEntry(name: name, category: category, cubeText: cubeText))
            lutError = nil
            return true
        } catch {
            lutError = error.localizedDescription
            return false
        }
    }

    /// Applies a library LUT on top of the current grade (bakes the
    /// imported LUT into the grade's master curve path by storing it as
    /// the grade's LUT: the renderer bakes grade first, then the LUT).
    /// Here we record the choice; the render path composes them.
    public func applyLUTEntry(_ entry: LUTLibraryEntry) {
        // The entry's cube is applied by the renderer after the grade;
        // the panel keeps the selection so before/after can show it.
        selectedLUT = entry
    }

    @Published public var selectedLUT: LUTLibraryEntry? = nil

    public func applyPreset(_ preset: TalkPreset) {
        if let mask = preset.mask {
            pendingMask = mask
        }
        pendingZoomAmplitude = preset.zoomAmplitude
    }

    @Published public var selectedFilterPreset: FilterPreset? = nil

    /// S8 §1.3-1: applies one of the twelve filter presets — the
    /// preset's grade parameter set replaces the panel grade.
    public func applyFilterPreset(_ preset: FilterPreset) {
        grade = preset.grade
        selectedFilterPreset = preset
    }

    // MARK: - S9c: preset selector, local colour windows, beauty tracking
    //
    // The panel is the grade state holder: presets replace `grade`,
    // windows and the tracked beauty plan are stored here and exported
    // as a `ColorLayerSettings` (grade + windows + tracked beauty) for
    // the clip. The render pre-pass (`S3LayerPrepass`) already applies
    // both — windows at their held centre, beauty inside the tracked
    // face mask — so this panel only creates and lists them; it never
    // renders. (No panel currently writes back to the selected clip,
    // same as the existing LUT / still / pending-mask state; the host
    // applies `colorLayerSettings()` to the clip, as it does for the
    // AI panel's `aiEffects`.)

    /// Categories of `FilterPresets.all`, in first-appearance order.
    public var filterPresetCategories: [String] { FilterPresets.categories }

    /// The presets in one category, for the grouped selector.
    public func filterPresets(in category: String) -> [FilterPreset] {
        FilterPresets.presets(in: category)
    }

    /// Clears the active-preset marker without touching the grade
    /// (the grade stays as the preset left it, now manual).
    public func clearSelectedFilterPreset() {
        selectedFilterPreset = nil
    }

    // MARK: Local colour windows (S9c item 9)

    @Published public var localColourWindowPlans: [LocalColourWindowPlan] = []
    @Published public var selectedWindowID: UUID? = nil

    /// Tracking sample rate for windows created from this panel.
    public static let windowFrameRate: Double = 30

    public var selectedWindowPlan: LocalColourWindowPlan? {
        guard let id = selectedWindowID else { return nil }
        return localColourWindowPlans.first { $0.window.id == id }
    }

    /// Creates a window placed by hand at `centre` and persists it.
    /// The window's grade is the panel grade when that grade is
    /// non-identity, otherwise a gentle +0.25 brightness lift — an
    /// identity grade would make the window invisible (the render
    /// path skips identity window grades), so a fresh window must
    /// visibly change pixels out of the box. Pass `grade` to override.
    @discardableResult
    public func addLocalColourWindow(
        name: String, shape: LocalColourWindowShape,
        centre: CGPoint, size: CGSize = CGSize(width: 0.4, height: 0.4),
        grade: AdvancedColor? = nil, frameRate: Double = ColorPanelViewModel.windowFrameRate
    ) -> LocalColourWindowPlan {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let windowGrade = grade ?? (self.grade.isIdentity ? AdvancedColor(brightness: 0.25) : self.grade)
        let window = LocalColourWindow(
            name: trimmed.isEmpty ? "Window \(localColourWindowPlans.count + 1)" : trimmed,
            shape: shape, size: size, grade: windowGrade)
        let plan = LocalColourWindowPlan.placed(window: window, centre: centre, frameRate: frameRate)
        localColourWindowPlans.append(plan)
        selectedWindowID = window.id
        return plan
    }

    public func removeLocalColourWindow(id: UUID) {
        localColourWindowPlans.removeAll { $0.window.id == id }
        if selectedWindowID == id { selectedWindowID = nil }
    }

    public func selectLocalColourWindow(id: UUID?) {
        selectedWindowID = id
    }

    /// Moves the selected window to a new placed centre (the plan is
    /// rebuilt as a placed plan; the window definition is preserved).
    public func moveSelectedWindow(to centre: CGPoint) {
        guard let id = selectedWindowID,
              let i = localColourWindowPlans.firstIndex(where: { $0.window.id == id })
        else { return }
        let plan = localColourWindowPlans[i]
        localColourWindowPlans[i] = LocalColourWindowPlan.placed(
            window: plan.window, centre: centre, frameRate: plan.frameRate)
    }

    /// Re-grades the selected window with the panel's current grade.
    public func applyCurrentGradeToSelectedWindow() {
        guard let id = selectedWindowID,
              let i = localColourWindowPlans.firstIndex(where: { $0.window.id == id })
        else { return }
        localColourWindowPlans[i].window.grade = grade
    }

    /// Sets one window's strength, clamped to 0...1.
    public func setWindowOpacity(id: UUID, opacity: Double) {
        guard let i = localColourWindowPlans.firstIndex(where: { $0.window.id == id }) else { return }
        localColourWindowPlans[i].window.opacity = clamp01(opacity)
    }

    // MARK: Beauty tracking (S9c item 10)

    @Published public var beautyDetectionState: BeautyDetectionState = .idle
    @Published public var detectedFaces: [FaceRect] = []
    @Published public var trackedBeauty: TrackedBeautyPlan? = nil
    @Published public var beautySettings: BeautySettings = BeautySettings()
    /// The current preview frame, set by the host when one is loaded.
    /// Nil until then; the Detect button stays disabled and detection
    /// is never run on a made-up frame.
    @Published public var currentFrame: CGImage? = nil

    /// Tracking sample rate for beauty plans created from this panel.
    public static let beautyFrameRate: Double = 30

    /// One-line status for the beauty section, derived from state.
    public var beautyDetectionStatusText: String {
        switch beautyDetectionState {
        case .idle: return "Face detection not run yet."
        case .detecting: return "Detecting faces…"
        case .found(let count):
            return count == 1
                ? "1 face found — beauty follows the largest face."
                : "\(count) faces found — beauty follows the largest face."
        case .noneFound: return "No face detected in this frame — beauty is not applied."
        case .failed(let message): return "Face detection failed: \(message)"
        }
    }

    /// Runs `detector` on one frame and builds the tracked beauty
    /// plan from the largest detected face (largest first, matching
    /// `BeautyFaceTracker.plan(from:detector:frames:)`). No face
    /// means an honest empty result: the plan is cleared and beauty
    /// applies nowhere — rects are never invented.
    public func detectFaces(on image: CGImage, detector: any FaceDetector, frameRate: Double = ColorPanelViewModel.beautyFrameRate) async {
        beautyDetectionState = .detecting
        do {
            let faces = try await detector.detectFaces(in: image)
                .filter { !$0.isEmpty }
                .sorted { $0.width * $0.height > $1.width * $1.height }
            detectedFaces = faces
            if let largest = faces.first {
                trackedBeauty = TrackedBeautyPlan(singleFace: largest, frameRate: frameRate, settings: beautySettings)
                beautyDetectionState = .found(count: faces.count)
            } else {
                trackedBeauty = nil
                beautyDetectionState = .noneFound
            }
        } catch {
            detectedFaces = []
            trackedBeauty = nil
            beautyDetectionState = .failed(error.localizedDescription)
        }
    }

    /// Detect faces on the loaded preview frame with Vision (the
    /// production detector). No-op when no frame is loaded yet.
    public func detectFacesOnCurrentFrame(frameRate: Double = ColorPanelViewModel.beautyFrameRate) async {
        guard let frame = currentFrame else { return }
        await detectFaces(on: frame, detector: VisionFaceDetector(), frameRate: frameRate)
    }

    public func clearBeautyPlan() {
        trackedBeauty = nil
        detectedFaces = []
        beautyDetectionState = .idle
    }

    // MARK: Export to the render path

    /// The clip's colour settings from this panel: the grade, the
    /// persisted window plans (nil when there are none) and the
    /// tracked beauty plan with its beauty settings (nil when no face
    /// has been found, so the pre-pass applies beauty nowhere).
    /// `S3LayerPrepass` applies all three; the panel never renders.
    public func colorLayerSettings() -> ColorLayerSettings {
        ColorLayerSettings(
            grade: grade,
            beauty: trackedBeauty == nil ? nil : beautySettings,
            localColourWindows: localColourWindowPlans.isEmpty ? nil : localColourWindowPlans,
            trackedBeauty: trackedBeauty)
    }

    @Published public var pendingMask: ShapeMask? = nil
    @Published public var pendingZoomAmplitude: Double = 1.0

    public func saveReferenceStill(name: String) {
        stills.add(ReferenceStill(name: name, grade: grade))
    }

    public func applyReferenceStill(_ still: ReferenceStill) {
        grade = still.grade
    }

    /// Computes scope numbers for a test strip (used by the panel's
    /// live scope read-out; the real frame scopes come from the
    /// preview pipeline via `updateScopes`).
    public func updateScopes(rgba: [UInt8], width: Int, height: Int) {
        scopes = analyzePixels(rgba: rgba, width: width, height: height)
    }
}

// MARK: - Colour panel view

public struct ColorPanelView: View {
    @EnvironmentObject var docking: DockingManager
    @StateObject private var model = ColorPanelViewModel()
    @State private var lutSearch = ""
    @State private var selectedWheel: WheelZone = .midtones
    @State private var showScopes = true
    @State private var colourApplyMessage: String? = nil
    @State private var newWindowName = ""
    @State private var newWindowShape: LocalColourWindowShape = .ellipse
    @State private var newWindowCentreX = 0.5
    @State private var newWindowCentreY = 0.5

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Color", panel: .color)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    wheelSection
                    curveSection
                    hslSection
                    whiteBalanceSection
                    lutSection
                    filterPresetSection
                    localColourWindowSection
                    beautyTrackingSection
                    colorManagementSection
                    if showScopes { scopeSection }
                    beforeAfterSection
                    applyToClipSection
                }
            }
        }
        .padding(12)
    }

    private var wheelSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Colour Wheels").font(.subheadline).bold()
            Picker("Zone", selection: $selectedWheel) {
                ForEach(WheelZone.allCases, id: \.self) { zone in
                    Text(zone.rawValue.capitalized).tag(zone)
                }
            }
            .pickerStyle(.segmented)
            ColorWheelDisc(
                hueShift: Binding(
                    get: { wheelValue.hueShift },
                    set: { setWheel(hueShift: $0) }),
                saturation: Binding(
                    get: { wheelValue.saturation },
                    set: { setWheel(saturation: $0) }))
            HStack {
                Text("Hue \(Int(wheelValue.hueShift))°")
                Spacer()
                Text("Sat ×\(wheelValue.saturation, specifier: "%.2f")")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var wheelValue: ColorWheelZone {
        switch selectedWheel {
        case .shadows: return model.grade.colorWheels.shadows
        case .midtones: return model.grade.colorWheels.midtones
        case .highlights: return model.grade.colorWheels.highlights
        }
    }

    private func setWheel(hueShift: Double? = nil, saturation: Double? = nil) {
        var wheels = model.grade.colorWheels
        switch selectedWheel {
        case .shadows:
            if let h = hueShift { wheels.shadows.hueShift = h }
            if let s = saturation { wheels.shadows.saturation = s }
        case .midtones:
            if let h = hueShift { wheels.midtones.hueShift = h }
            if let s = saturation { wheels.midtones.saturation = s }
        case .highlights:
            if let h = hueShift { wheels.highlights.hueShift = h }
            if let s = saturation { wheels.highlights.saturation = s }
        }
        model.grade.colorWheels = wheels
    }

    private var curveSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Curves").font(.subheadline).bold()
            CurveBoard(
                points: Binding(
                    get: { model.grade.curves.master },
                    set: { model.grade.curves.master = $0 }),
                label: "Master")
            HStack(spacing: 8) {
                Button("Reset") { model.grade.curves = RGBCurves() }
                Button("Lift blacks") {
                    model.grade.curves.master = [
                        CurvePoint(x: 0, y: 0.1), CurvePoint(x: 0.5, y: 0.5), CurvePoint(x: 1, y: 1),
                    ]
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var hslSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("HSL Zones").font(.subheadline).bold()
            ForEach(HueZone.allCases, id: \.self) { zone in
                HStack {
                    Text(zone.rawValue.capitalized).frame(width: 64, alignment: .leading)
                    Slider(value: Binding(
                        get: { hslValue(for: zone).saturation },
                        set: { setHSL(zone, saturation: $0) }),
                        in: 0...2)
                    Text("×\(hslValue(for: zone).saturation, specifier: "%.2f")")
                        .frame(width: 44, alignment: .trailing)
                        .font(.caption)
                }
            }
        }
    }

    private func hslValue(for zone: HueZone) -> HSLZoneAdjust {
        model.grade.hslZones.first { $0.hue == zone } ?? HSLZoneAdjust(hue: zone)
    }

    private func setHSL(_ zone: HueZone, saturation: Double) {
        var zones = model.grade.hslZones
        if let i = zones.firstIndex(where: { $0.hue == zone }) {
            zones[i].saturation = saturation
        } else {
            zones.append(HSLZoneAdjust(hue: zone, saturation: saturation))
        }
        model.grade.hslZones = zones
    }

    private var whiteBalanceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("White Balance").font(.subheadline).bold()
            HStack {
                Text("Temp")
                Slider(value: $model.grade.whiteBalance.temperature, in: -1...1)
                Text("\(model.grade.whiteBalance.temperature, specifier: "%+.2f")").font(.caption)
            }
            HStack {
                Text("Tint")
                Slider(value: $model.grade.whiteBalance.tint, in: -1...1)
                Text("\(model.grade.whiteBalance.tint, specifier: "%+.2f")").font(.caption)
            }
        }
    }

    private var lutSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("LUT Library").font(.subheadline).bold()
            TextField("Search LUTs", text: $lutSearch)
                .textFieldStyle(.roundedBorder)
            if let error = model.lutError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            ForEach(model.library.search(lutSearch), id: \.id) { entry in
                HStack {
                    Text(entry.name)
                    Spacer()
                    Button(entry.favorite ? "★" : "☆") {
                        model.library.toggleFavorite(id: entry.id)
                    }
                    .buttonStyle(.plain)
                    Button("Apply") { model.applyLUTEntry(entry) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            Text("Import a .cube file (17 or 33 grid) from the file menu in a later step; the parser rejects anything else.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - S9c sections

    private var filterPresetSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Filter Presets").font(.subheadline).bold()
            Text(model.selectedFilterPreset.map { "Active: \($0.name) — \($0.blurb)" } ?? "No preset applied — the grade is manual.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(model.filterPresetCategories, id: \.self) { category in
                Text(category).font(.caption).bold()
                ForEach(model.filterPresets(in: category), id: \.id) { preset in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.name)
                            Text(preset.blurb).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.selectedFilterPreset?.id == preset.id {
                            Text("Applied").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button("Apply") { model.applyFilterPreset(preset) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                }
            }
            Button("Clear preset (keep grade)") { model.clearSelectedFilterPreset() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.selectedFilterPreset == nil)
        }
    }

    private func windowSummary(_ plan: LocalColourWindowPlan) -> String {
        let centre = plan.centreHolding(at: 0) ?? CGPoint(x: 0.5, y: 0.5)
        return String(format: "%@ · %@ · (%.2f, %.2f)", plan.window.name, plan.window.shape.rawValue.capitalized, centre.x, centre.y)
    }

    private var localColourWindowSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Local Colour Windows").font(.subheadline).bold()
            Text("Place a window on the frame; its grade applies only inside the window, and the window follows its tracked centre. Windows are stored on the panel and applied by the render pre-pass.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Window name", text: $newWindowName)
                .textFieldStyle(.roundedBorder)
            Picker("Shape", selection: $newWindowShape) {
                ForEach(LocalColourWindowShape.allCases, id: \.self) { shape in
                    Text(shape.rawValue.capitalized).tag(shape)
                }
            }
            .pickerStyle(.segmented)
            HStack {
                Text("Centre X")
                Slider(value: $newWindowCentreX, in: 0...1)
                Text("\(newWindowCentreX, specifier: "%.2f")").font(.caption)
            }
            HStack {
                Text("Centre Y")
                Slider(value: $newWindowCentreY, in: 0...1)
                Text("\(newWindowCentreY, specifier: "%.2f")").font(.caption)
            }
            Button("Add window") {
                model.addLocalColourWindow(
                    name: newWindowName, shape: newWindowShape,
                    centre: CGPoint(x: newWindowCentreX, y: newWindowCentreY))
                newWindowName = ""
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if model.localColourWindowPlans.isEmpty {
                Text("No windows yet.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.localColourWindowPlans, id: \.window.id) { plan in
                HStack {
                    Button(windowSummary(plan)) {
                        model.selectLocalColourWindow(id: plan.window.id)
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    if model.selectedWindowID == plan.window.id {
                        Text("Selected").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Delete") { model.removeLocalColourWindow(id: plan.window.id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            if let selected = model.selectedWindowPlan {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Selected: \(selected.window.name)").font(.caption).bold()
                    HStack {
                        Text("Strength")
                        Slider(value: Binding(
                            get: { model.selectedWindowPlan?.window.opacity ?? 1 },
                            set: { if let id = model.selectedWindowID { model.setWindowOpacity(id: id, opacity: $0) } }),
                            in: 0...1)
                        Text("\(selected.window.opacity, specifier: "%.2f")").font(.caption)
                    }
                    HStack {
                        Text("Centre X")
                        Slider(value: Binding(
                            get: { model.selectedWindowPlan?.centreHolding(at: 0)?.x ?? 0.5 },
                            set: { let y = model.selectedWindowPlan?.centreHolding(at: 0)?.y ?? 0.5; model.moveSelectedWindow(to: CGPoint(x: $0, y: y)) }),
                            in: 0...1)
                    }
                    HStack {
                        Text("Centre Y")
                        Slider(value: Binding(
                            get: { model.selectedWindowPlan?.centreHolding(at: 0)?.y ?? 0.5 },
                            set: { let x = model.selectedWindowPlan?.centreHolding(at: 0)?.x ?? 0.5; model.moveSelectedWindow(to: CGPoint(x: x, y: $0)) }),
                            in: 0...1)
                    }
                    Button("Apply current grade to window") { model.applyCurrentGradeToSelectedWindow() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
    }

    private var beautyTrackingSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Beauty Tracking").font(.subheadline).bold()
            Text("Detects faces on the current frame with Vision and follows the largest face. Beauty applies only inside the tracked face mask in the render pre-pass; when no face is found, nothing is applied.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Detect faces") {
                    Task {
                        // S9 merge: no frame provider exists yet, so load
                        // the selected clip's first frame on demand.
                        if model.currentFrame == nil, let url = selectedClipMediaURL {
                            model.currentFrame = await ThumbnailGenerator.thumbnail(url: url, at: 0)
                        }
                        await model.detectFacesOnCurrentFrame()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled((model.currentFrame == nil && selectedClipMediaURL == nil) || model.beautyDetectionState == .detecting)
                if model.currentFrame == nil {
                    Text(selectedClipMediaURL == nil
                        ? "Select a clip on the timeline to load a frame."
                        : "Frame loads from the selected clip on Detect.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(model.beautyDetectionStatusText).font(.caption).foregroundStyle(.secondary)
            ForEach(model.detectedFaces.indices, id: \.self) { i in
                let face = model.detectedFaces[i]
                Text("Face \(i + 1): x \(face.x, specifier: "%.2f") · y \(face.y, specifier: "%.2f") · \(face.width, specifier: "%.2f") × \(face.height, specifier: "%.2f") · confidence \(face.confidence, specifier: "%.2f")")
                    .font(.caption)
            }
            if model.trackedBeauty != nil {
                HStack {
                    Text("Smoothing")
                    Slider(value: $model.beautySettings.smoothing, in: 0...1)
                    Text("\(model.beautySettings.smoothing, specifier: "%.2f")").font(.caption)
                }
                HStack {
                    Text("Brightening")
                    Slider(value: $model.beautySettings.brightening, in: 0...1)
                    Text("\(model.beautySettings.brightening, specifier: "%.2f")").font(.caption)
                }
                Button("Clear beauty plan") { model.clearBeautyPlan() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    /// The selected clip's original media file, for loading a
    /// detection frame. Follows the AI panel precedent
    /// (`docking.timeline` + `docking.mediaLibrary`).
    private var selectedClipMediaURL: URL? {
        guard let timeline = docking.timeline,
              let clip = timeline.selectedClip ?? timeline.document.mainStoryline.first,
              let mediaId = clip.mediaId,
              let library = docking.mediaLibrary,
              let item = library.items.first(where: { $0.id == mediaId }) else { return nil }
        return library.originalURL(for: item)
    }

    private var selectedClipForColour: S2Clip? {
        guard let timeline = docking.timeline else { return nil }
        return timeline.selectedClip ?? timeline.document.mainStoryline.first
    }

    private func applyColourToSelectedClip() {
        guard let timeline = docking.timeline, let clip = selectedClipForColour else { return }
        let applied = timeline.document.setColor(model.colorLayerSettings(), forClipId: clip.id)
        colourApplyMessage = applied
            ? "Colour applied to \(clip.name.isEmpty ? "clip" : clip.name)."
            : "Could not find the selected clip on the timeline."
    }

    /// S9 merge: explicit host wiring — the panel holds the grade,
    /// windows and beauty plan; this button writes them into the
    /// selected clip's `color` settings, which the shared render
    /// pre-pass (`S3LayerPrepass`) applies. Same explicit-trigger
    /// pattern as the AI panel's `aiEffects` registration.
    private var applyToClipSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Apply to Clip").font(.subheadline).bold()
            Text("Grade, windows and the tracked beauty plan apply to the selected clip when you press Apply. Changes in this panel do not alter the timeline until then.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Apply colour to selected clip") { applyColourToSelectedClip() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(selectedClipForColour == nil)
                if let clip = selectedClipForColour {
                    Text(clip.name.isEmpty ? "Untitled clip" : clip.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text("No clip selected.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let message = colourApplyMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var colorManagementSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Colour Management").font(.subheadline).bold()
            Picker("Input", selection: $model.inputSpace) {
                ForEach(ColorSpace.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            Picker("Working", selection: $model.workingSpace) {
                ForEach(ColorSpace.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            Picker("Output", selection: $model.outputSpace) {
                ForEach(ColorSpace.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.menu)
            Text("S-Log3 input is decoded with Sony's published curve; HDR output tags PQ/BT.2020 (SDR->HDR adds no dynamic range).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var scopeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Scopes").font(.subheadline).bold()
                Spacer()
                Button(showScopes ? "Hide" : "Show") { showScopes.toggle() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if let s = model.scopes {
                Text("Luma \(s.meanLuma, specifier: "%.3f") · Sat \(s.meanSaturation, specifier: "%.2f") · Hue \(s.dominantHueDegrees.map { String(format: "%.0f°", $0) } ?? "—") · Clip H \(s.highlightClip, specifier: "%.2f") / S \(s.shadowClip, specifier: "%.2f")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Scopes update from the preview frame.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var beforeAfterSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Before / After").font(.subheadline).bold()
            Toggle("Compare (before on the left)", isOn: $model.compareOn)
            HStack {
                Button("Save reference still") {
                    model.saveReferenceStill(name: "Still \(model.stills.stills.count + 1)")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                ForEach(model.stills.stills, id: \.id) { still in
                    Button(still.name) { model.applyReferenceStill(still) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
    }
}

/// A draggable colour-wheel disc: angle = hue shift, radius = saturation.
public struct ColorWheelDisc: View {
    @Binding var hueShift: Double
    @Binding var saturation: Double

    public init(hueShift: Binding<Double>, saturation: Binding<Double>) {
        self._hueShift = hueShift
        self._saturation = saturation
    }

    public var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, 160.0)
            let center = CGPoint(x: size / 2, y: size / 2)
            let radius = size / 2 - 6
            let angle = hueShift * Double.pi / 180
            let r = min(3, max(0, (saturation - 1) / 2)) * radius
            ZStack {
                Circle()
                    .stroke(Color.gray.opacity(0.4), lineWidth: 1)
                    .frame(width: size, height: size)
                Circle()
                    .fill(Color.red.opacity(0.25))
                    .frame(width: 10, height: 10)
                    .position(x: center.x + cos(angle) * r, y: center.y + sin(angle) * r)
            }
            .frame(width: size, height: size)
            .gesture(DragGesture().onChanged { value in
                let dx = value.location.x - center.x
                let dy = value.location.y - center.y
                hueShift = atan2(dy, dx) * 180 / Double.pi
                saturation = 1 + min(3, max(0, sqrt(dx * dx + dy * dy) / radius)) * 2
            })
        }
        .frame(height: 170)
    }
}

/// A draggable curve board (master curve; tap to add a point, drag to move).
public struct CurveBoard: View {
    @Binding var points: [CurvePoint]
    var label: String

    public init(points: Binding<[CurvePoint]>, label: String) {
        self._points = points
        self.label = label
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            GeometryReader { geo in
                let w = geo.size.width, h = geo.size.height
                ZStack {
                    Rectangle().fill(Color.gray.opacity(0.12))
                    Path { path in
                        let sorted = points.sorted { $0.x < $1.x }
                        for (i, p) in sorted.enumerated() {
                            let pt = CGPoint(x: p.x * w, y: (1 - p.y) * h)
                            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                        }
                    }
                    .stroke(Color.accentColor, lineWidth: 1.5)
                    ForEach(points.indices, id: \.self) { i in
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 10, height: 10)
                            .position(x: points[i].x * w, y: (1 - points[i].y) * h)
                    }
                }
                .gesture(DragGesture().onChanged { value in
                    // Drag moves the nearest point.
                    guard !points.isEmpty else { return }
                    let target = CGPoint(x: value.location.x / w, y: 1 - value.location.y / h)
                    var nearest = 0
                    var best = Double.infinity
                    for i in points.indices {
                        let d = abs(points[i].x - target.x) + abs(points[i].y - target.y)
                        if d < best { best = d; nearest = i }
                    }
                    points[nearest] = CurvePoint(x: target.x, y: target.y)
                    points.sort { $0.x < $1.x }
                })
            }
            .frame(height: 120)
        }
    }
}

// MARK: - Mask & keying panel

public final class MaskKeyingViewModel: ObservableObject {
    @Published public var shapeMask: ShapeMask = ShapeMask()
    @Published public var chroma: ChromaKeySettings = ChromaKeySettings()
    @Published public var background: KeyBackground = .color(r: 0, g: 0, b: 0)
    @Published public var outlineThickness: Int = 0
    @Published public var outlineColor: (r: Double, g: Double, b: Double) = (1, 1, 1)
    @Published public var segmentationState: String = "Not run"
    @Published public var lastMask: PortraitMask? = nil

    public init() {}

    /// Runs Vision person segmentation on a frame image. The mask is
    /// stored on the model (and, by the caller, on the clip) — the
    /// renderer only applies a stored mask, never runs Vision per frame.
    public func runPortraitSegmentation(on image: CGImage) async {
        segmentationState = "Running…"
        do {
            let mask = try await VisionPortraitSegmentation.segment(image)
            lastMask = mask
            segmentationState = mask.foundPerson
                ? "Person found (foreground \(String(format: "%.0f%%", portraitKeyMetrics(mask).foregroundShare * 100)))"
                : "No person found in this frame"
        } catch {
            segmentationState = "Segmentation failed: \(error.localizedDescription)"
        }
    }
}

public struct MaskKeyingPanelView: View {
    @EnvironmentObject var docking: DockingManager
    @StateObject private var model = MaskKeyingViewModel()

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Mask & Keying", panel: .maskKeying)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Shape Mask").font(.subheadline).bold()
                    Picker("Shape", selection: $model.shapeMask.kind) {
                        ForEach(ShapeMaskKind.allCases, id: \.self) { kind in
                            Text(kind.rawValue.capitalized).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    HStack {
                        Text("Feather")
                        Slider(value: $model.shapeMask.feather, in: 0...0.1)
                        Text("\(model.shapeMask.feather, specifier: "%.3f")").font(.caption)
                    }
                    HStack {
                        Text("Size")
                        Slider(value: $model.shapeMask.size.width, in: 0.05...1)
                    }
                    Text("Chroma Key").font(.subheadline).bold()
                    Picker("Key", selection: $model.chroma.keyColor) {
                        ForEach(ChromaKeyColor.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    HStack {
                        Text("Tolerance")
                        Slider(value: $model.chroma.similarity, in: 0...0.5)
                    }
                    HStack {
                        Text("Feather")
                        Slider(value: $model.chroma.feather, in: 0...0.5)
                    }
                    HStack {
                        Text("Despill")
                        Slider(value: $model.chroma.despill, in: 0...1)
                    }
                    Text("Portrait Keying (no green screen)").font(.subheadline).bold()
                    Text(model.segmentationState).font(.caption).foregroundStyle(.secondary)
                    Text("Runs Vision person segmentation on the current frame (system framework, no bundled model). The mask is stored on the clip; beauty and keying share it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Text("Outline")
                        Stepper("\(model.outlineThickness) px", value: $model.outlineThickness, in: 0...12)
                    }
                    Text("Background blur and per-layer crop are set on the clip (crop acts on the source frame, not the composited frame).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
    }
}

// MARK: - Camera panel

public final class CameraPanelViewModel: ObservableObject {
    @Published public var motion: MotionStyle = .v1Default
    @Published public var autoZoomEnabled: Bool = true
    @Published public var screen3D: Screen3DState = Screen3DState()
    @Published public var focusFollow: FocusFollow = FocusFollow()
    @Published public var cursorTrack: CursorTrack = CursorTrack()
    @Published public var zoomScale: Double = AutoZoomPlanner.defaultZoomScale

    public init() {}

    /// Builds auto-zoom clips from recorded clicks (space+time grouping).
    public func planAutoZoom(clicks: [PointerClick]) -> [ZoomAnimationClip] {
        AutoZoomPlanner.makeAnimations(for: clicks, zoomScale: zoomScale)
    }
}

public struct CameraPanelView: View {
    @EnvironmentObject var docking: DockingManager
    @StateObject private var model = CameraPanelViewModel()
    @State private var selectedPreset: String = TalkPresets.all[0].id

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Camera", panel: .camera)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Auto-Zoom").font(.subheadline).bold()
                    Toggle("Auto-zoom from clicks", isOn: $model.autoZoomEnabled)
                    HStack {
                        Text("Scale")
                        Slider(value: $model.zoomScale, in: 1...2)
                        Text("×\(model.zoomScale, specifier: "%.2f")").font(.caption)
                    }
                    Text("Clicks group by space + time into one stable focus, hold 0.9 s, under-damped spring in/out (screen spring 2.4 / 210 / 42).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Screen 3D").font(.subheadline).bold()
                    HStack {
                        Text("Tilt X")
                        Slider(value: $model.screen3D.rotationX, in: -45...45)
                        Text("\(Int(model.screen3D.rotationX))°").font(.caption)
                    }
                    HStack {
                        Text("Tilt Y")
                        Slider(value: $model.screen3D.rotationY, in: -45...45)
                        Text("\(Int(model.screen3D.rotationY))°").font(.caption)
                    }
                    HStack {
                        Text("Rotate Z")
                        Slider(value: $model.screen3D.rotationZ, in: -180...180)
                        Text("\(Int(model.screen3D.rotationZ))°").font(.caption)
                    }
                    HStack {
                        Text("Perspective")
                        Slider(value: $model.screen3D.perspective, in: 0...1)
                        Text("\(model.screen3D.perspective, specifier: "%.2f")").font(.caption)
                    }
                    Text("True perspective divide — not a cosine-shortening approximation.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Cursor Track").font(.subheadline).bold()
                    Picker("Style", selection: $model.cursorTrack.style) {
                        ForEach(CursorStyle.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    HStack {
                        Text("Size")
                        Slider(value: $model.cursorTrack.size, in: 0.25...6)
                    }
                    Toggle("Hide when still", isOn: $model.cursorTrack.hideWhenIdle)
                    Toggle("Click feedback", isOn: $model.cursorTrack.clickFeedback)
                    Text("The cursor track is stored separately from the video; its time offset calibrates it against the picture.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Soften / Spotlight").font(.subheadline).bold()
                    HStack {
                        Text("Strength")
                        Slider(value: $model.focusFollow.strength, in: 0...1)
                    }
                    HStack {
                        Text("Dimming")
                        Slider(value: $model.focusFollow.dimming, in: 0...1)
                    }
                    Text("One-Click Presets").font(.subheadline).bold()
                    Picker("Preset", selection: $selectedPreset) {
                        ForEach(TalkPresets.all, id: \.id) { preset in
                            Text(preset.name).tag(preset.id)
                        }
                    }
                    .pickerStyle(.menu)
                    if let preset = TalkPresets.preset(id: selectedPreset) {
                        Text("\(preset.name): zoom ×\(preset.zoomAmplitude, specifier: "%.2f"), \(preset.aspect), word highlight \(preset.wordHighlight ? "on" : "off"). Presets are JSON-exportable and individually editable after applying.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
    }
}
