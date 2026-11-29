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
                    colorManagementSection
                    if showScopes { scopeSection }
                    beforeAfterSection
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
