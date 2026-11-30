import Foundation
import SwiftUI

// MARK: - Text style presets (S8, plan §1.5-1)
//
// Ten named text styles built on the existing text model: a
// `SubtitleCue` carries its style as `cue.style` (a preset id —
// the S3/S4 field), and a `TextStyle` is the parameter set behind
// that id: font, fill, stroke, shadow, background bar, karaoke
// highlight, position. Applying a preset only writes the id onto
// the cue; the values live here, so a preset can be retuned without
// touching saved projects. All names and values are our own.
// `assStyleLine()` renders the same values as an ASS V4+ Style line
// for the dual-subtitle sidecar path.

// MARK: - Colour

/// RGBA colour, components 0...1, clamped on init and on decode.
public struct TextColor: Codable, Equatable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = min(1, max(0, r))
        self.g = min(1, max(0, g))
        self.b = min(1, max(0, b))
        self.a = min(1, max(0, a))
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        r = min(1, max(0, c.decodeOrDefault(Double.self, forKey: .r, default: 0)))
        g = min(1, max(0, c.decodeOrDefault(Double.self, forKey: .g, default: 0)))
        b = min(1, max(0, c.decodeOrDefault(Double.self, forKey: .b, default: 0)))
        a = min(1, max(0, c.decodeOrDefault(Double.self, forKey: .a, default: 1)))
    }

    public static let white = TextColor(r: 1, g: 1, b: 1)
    public static let black = TextColor(r: 0, g: 0, b: 0)
    public static let yellow = TextColor(r: 1, g: 0.85, b: 0)
    public static let warmWhite = TextColor(r: 1, g: 0.95, b: 0.8)

    /// ASS colour "&HAABBGGRR" (alpha byte is inverse opacity).
    public var assColour: String {
        let alpha = Int((1 - a) * 255)
        return String(format: "&H%02X%02X%02X%02X",
                      alpha, Int(b * 255), Int(g * 255), Int(r * 255))
    }
}

// MARK: - Style

/// One text style: every parameter a title/subtitle clip can carry.
/// Stroke, shadow and background bar are the S3 text-model features;
/// karaoke is the ASS word-highlight flag from S4.
public struct TextStyle: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// System font family name only — no bundled or copied fonts.
    public var fontName: String
    public var fontSize: Double
    public var bold: Bool
    public var italic: Bool
    public var fill: TextColor
    /// Outline width in points (0 = no stroke).
    public var strokeWidth: Double
    public var stroke: TextColor
    /// Shadow blur radius in points (0 = no shadow).
    public var shadowBlur: Double
    public var shadowOffsetX: Double
    public var shadowOffsetY: Double
    public var shadow: TextColor
    /// Opaque bar behind the text (the S3 background bar).
    public var backgroundBar: Bool
    public var background: TextColor
    /// Bar padding in points around the text.
    public var backgroundPadding: Double
    /// Word-by-word highlight (ASS karaoke).
    public var karaoke: Bool
    public var karaokeHighlight: TextColor
    /// Vertical anchor of the text block, 0 = top, 1 = bottom.
    public var positionY: Double
    /// Letter spacing in points.
    public var tracking: Double
    public var alignment: TextAlignment

    public enum TextAlignment: String, Codable {
        case left, center, right

        var assCode: Int {
            switch self {
            case .left: return 1
            case .center: return 2
            case .right: return 3
            }
        }
    }

    public init(
        id: String, name: String, fontName: String = "Helvetica", fontSize: Double,
        bold: Bool = false, italic: Bool = false,
        fill: TextColor = .white,
        strokeWidth: Double = 0, stroke: TextColor = .black,
        shadowBlur: Double = 0, shadowOffsetX: Double = 0, shadowOffsetY: Double = 0,
        shadow: TextColor = TextColor(r: 0, g: 0, b: 0, a: 0.6),
        backgroundBar: Bool = false, background: TextColor = TextColor(r: 0, g: 0, b: 0, a: 0.6),
        backgroundPadding: Double = 12,
        karaoke: Bool = false, karaokeHighlight: TextColor = .yellow,
        positionY: Double = 0.85, tracking: Double = 0, alignment: TextAlignment = .center
    ) {
        self.id = id
        self.name = name
        self.fontName = fontName
        self.fontSize = max(8, fontSize)
        self.bold = bold
        self.italic = italic
        self.fill = fill
        self.strokeWidth = max(0, strokeWidth)
        self.stroke = stroke
        self.shadowBlur = max(0, shadowBlur)
        self.shadowOffsetX = shadowOffsetX
        self.shadowOffsetY = shadowOffsetY
        self.shadow = shadow
        self.backgroundBar = backgroundBar
        self.background = background
        self.backgroundPadding = max(0, backgroundPadding)
        self.karaoke = karaoke
        self.karaokeHighlight = karaokeHighlight
        self.positionY = min(1, max(0, positionY))
        self.tracking = tracking
        self.alignment = alignment
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decodeOrDefault(String.self, forKey: .id, default: "")
        name = c.decodeOrDefault(String.self, forKey: .name, default: "")
        fontName = c.decodeOrDefault(String.self, forKey: .fontName, default: "Helvetica")
        fontSize = max(8, c.decodeOrDefault(Double.self, forKey: .fontSize, default: 36))
        bold = c.decodeOrDefault(Bool.self, forKey: .bold, default: false)
        italic = c.decodeOrDefault(Bool.self, forKey: .italic, default: false)
        fill = c.decodeOrDefault(TextColor.self, forKey: .fill, default: .white)
        strokeWidth = max(0, c.decodeOrDefault(Double.self, forKey: .strokeWidth, default: 0))
        stroke = c.decodeOrDefault(TextColor.self, forKey: .stroke, default: .black)
        shadowBlur = max(0, c.decodeOrDefault(Double.self, forKey: .shadowBlur, default: 0))
        shadowOffsetX = c.decodeOrDefault(Double.self, forKey: .shadowOffsetX, default: 0)
        shadowOffsetY = c.decodeOrDefault(Double.self, forKey: .shadowOffsetY, default: 0)
        shadow = c.decodeOrDefault(TextColor.self, forKey: .shadow, default: TextColor(r: 0, g: 0, b: 0, a: 0.6))
        backgroundBar = c.decodeOrDefault(Bool.self, forKey: .backgroundBar, default: false)
        background = c.decodeOrDefault(TextColor.self, forKey: .background, default: TextColor(r: 0, g: 0, b: 0, a: 0.6))
        backgroundPadding = max(0, c.decodeOrDefault(Double.self, forKey: .backgroundPadding, default: 12))
        karaoke = c.decodeOrDefault(Bool.self, forKey: .karaoke, default: false)
        karaokeHighlight = c.decodeOrDefault(TextColor.self, forKey: .karaokeHighlight, default: .yellow)
        positionY = min(1, max(0, c.decodeOrDefault(Double.self, forKey: .positionY, default: 0.85)))
        tracking = c.decodeOrDefault(Double.self, forKey: .tracking, default: 0)
        alignment = c.decodeOrDefault(TextAlignment.self, forKey: .alignment, default: .center)
    }

    /// ASS V4+ Styles line for this preset (same field order as the
    /// S4 ASSCodec header). MarginV is derived from `positionY` on a
    /// 1080-line frame: 0 = top of frame, 1000 ≈ bottom.
    public func assStyleLine() -> String {
        let marginV = Int(((1 - positionY) * 1000).rounded())
        let styleName = "CatCut_\(id)"
        return "Style: \(styleName),\(fontName),\(Int(fontSize)),\(fill.assColour),\(karaokeHighlight.assColour),\(stroke.assColour),\(background.assColour),\(bold ? 1 : 0),\(italic ? 1 : 0),0,0,100,100,\(tracking),0,\(backgroundBar ? 1 : 3),\(strokeWidth),\(shadowBlur),\(alignment.assCode),20,20,\(marginV),1"
    }
}

// MARK: - The ten presets

public enum TextStylePresets {
    public static let all: [TextStyle] = [
        TextStyle(
            id: "headline-pop", name: "Headline Pop",
            fontName: "Helvetica-Bold", fontSize: 64, bold: true,
            fill: .yellow, strokeWidth: 3, stroke: .black,
            shadowBlur: 4, shadowOffsetX: 2, shadowOffsetY: 2,
            positionY: 0.5),
        TextStyle(
            id: "clean-lower-third", name: "Clean Lower Third",
            fontName: "Helvetica", fontSize: 36,
            fill: .white, shadowBlur: 3, shadowOffsetX: 1, shadowOffsetY: 1,
            backgroundBar: true, background: TextColor(r: 0, g: 0, b: 0, a: 0.6),
            backgroundPadding: 14, positionY: 0.85),
        TextStyle(
            id: "bold-outline", name: "Bold Outline",
            fontName: "Helvetica-Bold", fontSize: 56, bold: true,
            fill: .white, strokeWidth: 6, stroke: .black,
            positionY: 0.5),
        TextStyle(
            id: "soft-shadow", name: "Soft Shadow",
            fontName: "Helvetica", fontSize: 44,
            fill: .white, strokeWidth: 1.5, stroke: .black,
            shadowBlur: 8, shadowOffsetX: 2, shadowOffsetY: 2,
            positionY: 0.82),
        TextStyle(
            id: "news-bar", name: "News Bar",
            fontName: "Helvetica-Bold", fontSize: 40, bold: true,
            fill: .white,
            backgroundBar: true, background: TextColor(r: 0.55, g: 0.05, b: 0.05, a: 0.85),
            backgroundPadding: 10, positionY: 0.88),
        TextStyle(
            id: "karaoke-pop", name: "Karaoke Pop",
            fontName: "Helvetica-Bold", fontSize: 48, bold: true,
            fill: .white, strokeWidth: 2, stroke: .black,
            shadowBlur: 2, shadowOffsetX: 1, shadowOffsetY: 1,
            karaoke: true, karaokeHighlight: .yellow,
            positionY: 0.8),
        TextStyle(
            id: "cinema-title", name: "Cinema Title",
            fontName: "Helvetica-Light", fontSize: 72,
            fill: .white,
            shadowBlur: 2, shadowOffsetX: 0, shadowOffsetY: 2,
            positionY: 0.42, tracking: 4),
        TextStyle(
            id: "neon-night", name: "Neon Night",
            fontName: "Helvetica-Bold", fontSize: 52, bold: true,
            fill: TextColor(r: 0.4, g: 1, b: 0.9),
            strokeWidth: 1, stroke: TextColor(r: 0.02, g: 0.1, b: 0.08),
            shadowBlur: 12, shadowOffsetX: 0, shadowOffsetY: 0,
            shadow: TextColor(r: 0.4, g: 1, b: 0.9, a: 0.9),
            positionY: 0.5),
        TextStyle(
            id: "minimal-caption", name: "Minimal Caption",
            fontName: "Helvetica", fontSize: 28,
            fill: TextColor(r: 1, g: 1, b: 1, a: 0.95),
            backgroundBar: true, background: TextColor(r: 0, g: 0, b: 0, a: 0.45),
            backgroundPadding: 8, positionY: 0.9),
        TextStyle(
            id: "warm-highlight", name: "Warm Highlight",
            fontName: "Helvetica-Bold", fontSize: 46, bold: true,
            fill: .warmWhite, strokeWidth: 1, stroke: .black,
            shadowBlur: 3, shadowOffsetX: 1, shadowOffsetY: 1,
            backgroundBar: true, background: TextColor(r: 0.1, g: 0.1, b: 0.1, a: 0.55),
            backgroundPadding: 12, positionY: 0.78),
        // S10: four more title styles, built only by combining the
        // existing parameters (font size, fill, stroke, shadow,
        // background bar, tracking, position) — no copied fonts or designs.
        TextStyle(
            id: "title-card", name: "Title Card",
            fontName: "Helvetica-Bold", fontSize: 88, bold: true,
            fill: .white, strokeWidth: 2, stroke: .black,
            shadowBlur: 6, shadowOffsetX: 0, shadowOffsetY: 3,
            positionY: 0.5, tracking: 6),
        TextStyle(
            id: "top-banner", name: "Top Banner",
            fontName: "Helvetica-Bold", fontSize: 40, bold: true,
            fill: .white,
            backgroundBar: true, background: TextColor(r: 0.05, g: 0.1, b: 0.25, a: 0.9),
            backgroundPadding: 12, positionY: 0.08),
        TextStyle(
            id: "quote-italic", name: "Quote Italic",
            fontName: "Helvetica", fontSize: 40, italic: true,
            fill: .warmWhite, strokeWidth: 1, stroke: .black,
            shadowBlur: 4, shadowOffsetX: 1, shadowOffsetY: 1,
            positionY: 0.5, tracking: 1),
        TextStyle(
            id: "caption-bold", name: "Caption Bold",
            fontName: "Helvetica-Bold", fontSize: 32, bold: true,
            fill: .yellow, strokeWidth: 2, stroke: .black,
            shadowBlur: 2, shadowOffsetX: 1, shadowOffsetY: 1,
            positionY: 0.92),
    ]

    /// A title template: one text style plus the role it is meant for
    /// and a suggested on-screen duration. The style values stay in
    /// `all`; this only groups the styles for the title picker, so the
    /// ten original styles and the four S10 additions are all reachable
    /// as named title templates.
    public struct TitleTemplate: Equatable {
        public var style: TextStyle
        public var role: String
        public var suggestedDurationSeconds: Double

        public init(style: TextStyle, role: String, suggestedDurationSeconds: Double) {
            self.style = style
            self.role = role
            self.suggestedDurationSeconds = max(0.5, suggestedDurationSeconds)
        }
    }

    /// Role + suggested duration per style id (S10 title templates).
    private static let templateRoles: [String: (role: String, duration: Double)] = [
        "headline-pop": ("Title", 4), "clean-lower-third": ("Lower third", 5),
        "bold-outline": ("Title", 4), "soft-shadow": ("Caption", 5),
        "news-bar": ("Banner", 5), "karaoke-pop": ("Karaoke", 6),
        "cinema-title": ("Title", 5), "neon-night": ("Title", 4),
        "minimal-caption": ("Caption", 5), "warm-highlight": ("Lower third", 5),
        "title-card": ("Title", 5), "top-banner": ("Banner", 5),
        "quote-italic": ("Title", 6), "caption-bold": ("Caption", 4),
    ]

    /// Every text style as a named title template, in catalogue order.
    public static var titleTemplates: [TitleTemplate] {
        all.map { style in
            let entry = templateRoles[style.id] ?? ("Title", 5)
            return TitleTemplate(style: style, role: entry.role, suggestedDurationSeconds: entry.duration)
        }
    }

    /// The title templates for one role ("Title", "Lower third",
    /// "Caption", "Banner", "Karaoke"), in catalogue order.
    public static func templates(forRole role: String) -> [TitleTemplate] {
        titleTemplates.filter { $0.role == role }
    }

    /// Roles of `titleTemplates`, in first-appearance order.
    public static var templateRolesList: [String] {
        var seen: [String] = []
        for template in titleTemplates where !seen.contains(template.role) {
            seen.append(template.role)
        }
        return seen
    }

    /// The default style for new text: clean lower third.
    public static var defaultStyle: TextStyle { all[1] }

    public static func preset(id: String) -> TextStyle? {
        all.first { $0.id == id }
    }

    public static func preset(named name: String) -> TextStyle? {
        all.first { $0.name.lowercased() == name.lowercased() }
    }

    /// Applies a preset to a text cue: writes the preset id into
    /// `cue.style` (the S3/S4 field). The values stay in the preset,
    /// so retuning a preset retunes every cue that uses it.
    public static func apply(_ style: TextStyle, to cue: inout SubtitleCue) {
        cue.style = style.id
    }

    /// Applies a preset to every cue of a track (e.g. the subtitle
    /// panel's "apply to all" action). Returns the number of cues set.
    @discardableResult
    public static func apply(_ style: TextStyle, to track: inout SubtitleTrack) -> Int {
        for i in track.cues.indices {
            track.cues[i].style = style.id
        }
        return track.cues.count
    }

    /// Resolves the style a cue points at, or nil for an unknown id.
    public static func style(for cue: SubtitleCue) -> TextStyle? {
        guard let id = cue.style else { return nil }
        return preset(id: id)
    }
}

// MARK: - Picker (subtitle panel hook)

/// Preset picker for the subtitle panel: a menu of the ten styles
/// plus the resolved values of the current one. The parent owns
/// `selectedStyleId` and applies it (see `TextStylePresets.apply`).
public struct TextStylePresetPickerView: View {
    @Binding public var selectedStyleId: String

    public init(selectedStyleId: Binding<String>) {
        self._selectedStyleId = selectedStyleId
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Text style").font(.caption)
                Picker("Text style", selection: $selectedStyleId) {
                    ForEach(TextStylePresets.all) { style in
                        Text(style.name).tag(style.id)
                    }
                }
                .pickerStyle(.menu)
            }
            if let style = TextStylePresets.preset(id: selectedStyleId) {
                Text("\(Int(style.fontSize))pt · stroke \(String(format: "%.1f", style.strokeWidth)) · shadow \(String(format: "%.0f", style.shadowBlur)) · \(style.backgroundBar ? "background bar" : "no bar") · \(style.karaoke ? "karaoke" : "no karaoke")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
