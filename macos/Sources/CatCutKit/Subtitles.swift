import CoreGraphics
import CoreText
import Foundation
import Speech

// MARK: - Subtitles (S4; auto-subtitle + karaoke completed in S10)
//
// SRT / VTT / ASS sidecar round-trips, sidecar-vs-burn-in switch, dual
// subtitles (primary + second language), word-level timestamps for
// text-based cutting, and auto-subtitles via Apple's on-device Speech
// framework (`SpeechTranscriber.swift`) — the S4–S9 hook that honestly
// errored is now a real transcriber; the honest error survives only
// for the paths that genuinely cannot run (no permission, unsupported
// language, recognition failure). Burn-in draws onto rendered frames
// with CoreGraphics, including per-word karaoke highlighting when a
// cue carries word timestamps.

public enum SubtitleError: Error, LocalizedError, Equatable {
    case parseFailed(String)
    case emptyTrack
    case transcriberNotInstalled
    case speechAuthorizationDenied
    case speechRecognizerUnavailable(language: String)
    case speechRecognitionFailed(detail: String)

    public var errorDescription: String? {
        switch self {
        case .parseFailed(let m): return "Subtitle parse failed: \(m)."
        case .emptyTrack: return "Subtitle track has no cues."
        case .transcriberNotInstalled:
            // Retained for compatibility: nothing throws this anymore
            // — auto-subtitle now runs on the Speech framework (S10).
            return "Auto-subtitle is not available: no transcription model is installed in this build."
        case .speechAuthorizationDenied:
            return "Auto-subtitle needs speech-recognition permission: it was denied or restricted. Allow it in System Settings → Privacy & Security → Speech Recognition, then try again."
        case .speechRecognizerUnavailable(let language):
            return "Auto-subtitle is not available: no speech recognizer is installed for “\(language)” on this Mac."
        case .speechRecognitionFailed(let detail):
            return "Auto-subtitle failed: \(detail)"
        }
    }
}

// NOTE: the canonical `SubtitleCue` lives in ProjectModel.swift (S3's
// `text`/`style` cue, extended in S4 with `secondary` + the `primary`
// alias and the dual-subtitle convenience init). Do NOT redeclare it here.

public enum SidecarFormat: String, Codable, CaseIterable {
    case srt, vtt, ass
}

/// Sidecar file vs burn-in: the same cues feed both, the switch only
/// changes where the text ends up.
public enum SubtitleOutputMode: String, Codable {
    case sidecar, burnIn
}

public struct SubtitleTrack: Codable, Equatable {
    public var cues: [SubtitleCue] = []
    public var primaryLanguage: String = "zh-CN"
    public var secondaryLanguage: String? = nil
    public var mode: SubtitleOutputMode = .sidecar
    public var sidecarFormat: SidecarFormat = .srt

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cues = c.decodeOrDefault([SubtitleCue].self, forKey: .cues, default: [])
        primaryLanguage = c.decodeOrDefault(String.self, forKey: .primaryLanguage, default: "zh-CN")
        secondaryLanguage = try c.decodeIfPresent(String.self, forKey: .secondaryLanguage)
        mode = c.decodeOrDefault(SubtitleOutputMode.self, forKey: .mode, default: .sidecar)
        sidecarFormat = c.decodeOrDefault(SidecarFormat.self, forKey: .sidecarFormat, default: .srt)
    }

    public var hasDual: Bool { secondaryLanguage != nil && cues.contains { $0.secondary != nil } }

    public func cues(at time: Double) -> [SubtitleCue] {
        cues.filter { $0.contains(time) }
    }
}

// MARK: - Timecode formatting

public enum SubtitleTimecode {
    /// SRT/VTT: HH:MM:SS,mmm (SRT) or HH:MM:SS.mmm (VTT).
    public static func format(_ seconds: Double, separator: Character) -> String {
        let totalMs = max(0, Int((seconds * 1000).rounded()))
        let ms = totalMs % 1000
        let s = (totalMs / 1000) % 60
        let m = (totalMs / 60000) % 60
        let h = totalMs / 3600000
        return String(format: "%02d:%02d:%02d%@%03d", h, m, s, String(separator), ms)
    }

    /// ASS: H:MM:SS.cc (centiseconds).
    public static func formatASS(_ seconds: Double) -> String {
        let totalCs = max(0, Int((seconds * 100).rounded()))
        let cs = totalCs % 100
        let s = (totalCs / 100) % 60
        let m = (totalCs / 6000) % 60
        let h = totalCs / 360000
        return String(format: "%d:%02d:%02d.%02d", h, m, s, cs)
    }

    public static func parse(_ text: String) -> Double? {
        // Accepts HH:MM:SS,mmm / HH:MM:SS.mmm / H:MM:SS.cc.
        let cleaned = text.trimmingCharacters(in: .whitespaces)
        let parts = cleaned.split(separator: ":")
        guard parts.count == 3 else { return nil }
        guard let h = Double(parts[0]), let m = Double(parts[1]) else { return nil }
        let secPart = parts[2].replacingOccurrences(of: ",", with: ".")
        guard let s = Double(secPart) else { return nil }
        return h * 3600 + m * 60 + s
    }
}

// MARK: - SRT

public enum SRTCodec {
    public static func serialize(_ track: SubtitleTrack) -> String {
        var lines: [String] = []
        for (i, cue) in track.cues.enumerated() {
            lines.append("\(i + 1)")
            lines.append("\(SubtitleTimecode.format(cue.startSeconds, separator: ",")) --> \(SubtitleTimecode.format(cue.endSeconds, separator: ","))")
            lines.append(cue.primary)
            if let secondary = cue.secondary { lines.append(secondary) }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    public static func parse(_ text: String) throws -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let blocks = text.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.components(separatedBy: .newlines).filter { !$0.isEmpty }
            guard lines.count >= 2 else { continue }
            // Optional numeric index line.
            let timeLine = lines[0].contains("-->") ? lines[0] : (lines.count >= 2 ? lines[1] : nil)
            guard let timeLine else { continue }
            let sides = timeLine.components(separatedBy: "-->")
            guard sides.count == 2,
                  let start = SubtitleTimecode.parse(sides[0]),
                  let end = SubtitleTimecode.parse(sides[1]) else {
                throw SubtitleError.parseFailed("bad timecode line: \(timeLine)")
            }
            let textLines = Array(lines.dropFirst(lines[0].contains("-->") ? 1 : 2))
            guard !textLines.isEmpty else { continue }
            cues.append(SubtitleCue(
                startSeconds: start, endSeconds: end,
                primary: textLines[0],
                secondary: textLines.count > 1 ? textLines[1] : nil))
        }
        guard !cues.isEmpty else { throw SubtitleError.parseFailed("no cues found") }
        return cues.sorted { $0.startSeconds < $1.startSeconds }
    }
}

// MARK: - VTT

public enum VTTCodec {
    public static func serialize(_ track: SubtitleTrack) -> String {
        var lines: [String] = ["WEBVTT", ""]
        for cue in track.cues {
            lines.append("\(SubtitleTimecode.format(cue.startSeconds, separator: ".")) --> \(SubtitleTimecode.format(cue.endSeconds, separator: "."))")
            lines.append(cue.primary)
            if let secondary = cue.secondary { lines.append(secondary) }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    public static func parse(_ text: String) throws -> [SubtitleCue] {
        let body = text.replacingOccurrences(of: "WEBVTT", with: "")
        return try SRTCodec.parse(body)
    }
}

// MARK: - ASS (dual styles: Sub primary + Sub2 secondary)

public enum ASSCodec {
    public static func serialize(_ track: SubtitleTrack) -> String {
        var lines: [String] = [
            "[Script Info]",
            "ScriptType: v4.00+",
            "PlayResX: 1920",
            "PlayResY: 1080",
            "",
            "[V4+ Styles]",
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
            "Style: Sub,Arial,64,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,0,2,20,20,40,1",
            "Style: Sub2,Arial,48,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,0,2,20,20,100,1",
            "",
            "[Events]",
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
        ]
        // S9d: one ASS style line per preset actually used by a cue
        // (deduplicated, in first-use order), so a preset applied to
        // a cue survives the sidecar round-trip. Unstyled cues keep
        // the legacy "Sub" style, so old output is unchanged.
        var seenPresetIds: [String] = []
        for cue in track.cues {
            if let id = cue.style, TextStylePresets.preset(id: id) != nil,
               !seenPresetIds.contains(id) {
                seenPresetIds.append(id)
            }
        }
        // Style lines live inside the [V4+ Styles] section (right
        // after the Sub2 line), so ASS readers pick them up; they
        // must precede the events that reference them.
        if !seenPresetIds.isEmpty {
            var styleLines: [String] = []
            for id in seenPresetIds {
                if let style = TextStylePresets.preset(id: id) {
                    styleLines.append(style.assStyleLine())
                }
            }
            if let sub2Index = lines.firstIndex(where: { $0.hasPrefix("Style: Sub2,") }) {
                lines.insert(contentsOf: styleLines, at: sub2Index + 1)
            }
        }
        for cue in track.cues {
            let primary = cue.primary.replacingOccurrences(of: "\n", with: "\\N")
            let dialogueStyle: String
            if let id = cue.style, TextStylePresets.preset(id: id) != nil {
                dialogueStyle = "CatCut_\(id)"
            } else {
                dialogueStyle = "Sub"
            }
            lines.append("Dialogue: 0,\(SubtitleTimecode.formatASS(cue.startSeconds)),\(SubtitleTimecode.formatASS(cue.endSeconds)),\(dialogueStyle),,0,0,0,,\(primary)")
            if let secondary = cue.secondary {
                let second = secondary.replacingOccurrences(of: "\n", with: "\\N")
                lines.append("Dialogue: 0,\(SubtitleTimecode.formatASS(cue.startSeconds)),\(SubtitleTimecode.formatASS(cue.endSeconds)),Sub2,,0,0,0,,\(second)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func parse(_ text: String) throws -> [SubtitleCue] {
        // Merge Sub + Sub2 dialogue lines sharing a time range into one cue.
        var byRange: [String: SubtitleCue] = [:]
        var order: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("Dialogue:") else { continue }
            let fields = line.dropFirst("Dialogue:".count).split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == 10,
                  let start = SubtitleTimecode.parse(fields[1]),
                  let end = SubtitleTimecode.parse(fields[2]) else {
                throw SubtitleError.parseFailed("bad ASS dialogue line: \(line)")
            }
            let style = fields[3]
            let text = fields[9].replacingOccurrences(of: "\\N", with: "\n")
            let key = "\(start)-\(end)"
            // S9d: a "CatCut_<preset-id>" dialogue style round-trips
            // into cue.style; Sub/Sub2 and anything else leave it nil.
            let presetStyle: String? = style.hasPrefix("CatCut_")
                ? String(style.dropFirst("CatCut_".count)) : nil
            if var existing = byRange[key] {
                if style == "Sub2" { existing.secondary = text } else {
                    existing.primary = text
                    if let presetStyle { existing.style = presetStyle }
                }
                byRange[key] = existing
            } else {
                order.append(key)
                var cue = SubtitleCue(
                    startSeconds: start, endSeconds: end,
                    primary: style == "Sub2" ? "" : text,
                    secondary: style == "Sub2" ? text : nil)
                cue.style = presetStyle
                byRange[key] = cue
            }
        }
        let cues = order.compactMap { byRange[$0] }
        guard !cues.isEmpty else { throw SubtitleError.parseFailed("no ASS dialogue lines found") }
        return cues.sorted { $0.startSeconds < $1.startSeconds }
    }
}

// MARK: - Sidecar read/write

public enum SubtitleSidecar {
    public static func serialize(_ track: SubtitleTrack, format: SidecarFormat) -> String {
        switch format {
        case .srt: return SRTCodec.serialize(track)
        case .vtt: return VTTCodec.serialize(track)
        case .ass: return ASSCodec.serialize(track)
        }
    }

    public static func parse(_ text: String, format: SidecarFormat) throws -> [SubtitleCue] {
        switch format {
        case .srt: return try SRTCodec.parse(text)
        case .vtt: return try VTTCodec.parse(text)
        case .ass: return try ASSCodec.parse(text)
        }
    }

    public static func write(_ track: SubtitleTrack, format: SidecarFormat, to url: URL) throws -> URL {
        let text = serialize(track, format: format)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

// MARK: - Burn-in (draws cues onto a rendered frame)

/// Draws the active cue(s) onto a frame: primary bottom-centre, second
/// language directly above it. Pure CoreGraphics — the same code the
/// export path uses, so preview and export burn-in match.
public enum SubtitleBurnIn {
    /// Resolves the style a cue points at, or nil for an unstyled
    /// cue. An unknown preset id also resolves to nil, so a cue that
    /// names a deleted preset draws the legacy look instead of
    /// failing the export.
    public static func style(for cue: SubtitleCue) -> TextStyle? {
        TextStylePresets.style(for: cue)
    }

    public static func draw(track: SubtitleTrack, at time: Double, onto image: CGImage) -> CGImage? {
        let active = track.cues(at: time)
        guard !active.isEmpty else { return image }
        let width = image.width
        let height = image.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: bitmapInfo.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // CGContext is bottom-origin: baselines below are measured
        // from the bottom edge of the frame.
        // Preset sizes/positions are in 1080p points (the ASS
        // reference), so they scale with the frame height.
        let scale = CGFloat(height) / 1080
        for cue in active {
            let style = style(for: cue)
            // Styled cues use the preset's geometry (font size,
            // positionY anchor); unstyled cues keep the legacy
            // geometry exactly (primary baseline 10% up, secondary
            // 5.5% up, sizes 5% / 3.5% of the frame height) so old
            // projects render unchanged.
            let primarySize: CGFloat
            let secondarySize: CGFloat
            let primaryBaseline: CGFloat
            let secondaryBaseline: CGFloat
            if let style {
                primarySize = CGFloat(style.fontSize) * scale
                secondarySize = primarySize * 0.7
                primaryBaseline = CGFloat(1 - style.positionY) * CGFloat(height)
                secondaryBaseline = primaryBaseline - secondarySize * 1.6
            } else {
                primarySize = CGFloat(height) * 0.05
                secondarySize = CGFloat(height) * 0.035
                primaryBaseline = CGFloat(height) * 0.10
                secondaryBaseline = CGFloat(height) * 0.055
            }
            let lines: [(text: String, baseline: CGFloat, fontSize: CGFloat, words: [WordTimestamp]?)] =
                cue.secondary.map {
                    [($0, secondaryBaseline, secondarySize, nil),
                     (cue.primary, primaryBaseline, primarySize, cue.words)]
                } ?? [(cue.primary, primaryBaseline, primarySize, cue.words)]
            for line in lines {
                if let style, style.karaoke, let words = line.words, !words.isEmpty {
                    drawKaraokeLine(
                        words: words, at: time, style: style, fontSize: line.fontSize,
                        baseline: line.baseline, frameWidth: CGFloat(width), scale: scale, in: context)
                } else {
                    drawLine(
                        line.text, style: style, fontSize: line.fontSize, baseline: line.baseline,
                        frameWidth: CGFloat(width), scale: scale, in: context)
                }
            }
        }
        return context.makeImage()
    }

    /// Draws one line honouring `style`: font + bold/italic traits,
    /// fill, stroke, shadow, background bar, tracking, alignment.
    /// `style == nil` draws the legacy look (Helvetica-Bold, white,
    /// always-on black bar). Karaoke is NOT rendered here: a cue whose
    /// style has `karaoke == true` and which carries word timestamps
    /// is drawn by `drawKaraokeLine` instead; a karaoke cue without
    /// word timestamps falls back to this plain-fill draw (the caller
    /// only routes cues with words to the karaoke path).
    private static func drawLine(
        _ text: String, style: TextStyle?, fontSize: CGFloat, baseline: CGFloat,
        frameWidth: CGFloat, scale: CGFloat, in context: CGContext
    ) {
        let font = styledFont(style: style, size: fontSize)
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): cgColor(style?.fill ?? .white),
        ]
        if let style, style.tracking != 0 {
            attributes[.kern] = CGFloat(style.tracking) * scale
        }
        if let style, style.strokeWidth > 0 {
            // CoreText stroke width is a percentage of the font size
            // (negative = fill + stroke); the preset stores 1080p
            // points, so it scales with the frame like fontSize does.
            // Without the scale the absolute stroke stays 2pt at any
            // frame size and swallows 16pt glyphs whole (run #21:
            // plain karaoke-pop at 640x360 read 0 bright pixels,
            // 1280x720 read 1221).
            attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] =
                -CGFloat(style.strokeWidth) * scale / fontSize * 100
            attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = cgColor(style.stroke)
        }
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attributed)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let x: CGFloat
        switch style?.alignment ?? .center {
        case .left: x = 20
        case .right: x = frameWidth - bounds.width - 20
        case .center: x = (frameWidth - bounds.width) / 2
        }
        context.saveGState()
        if let style, style.shadowBlur > 0 || style.shadowOffsetX != 0 || style.shadowOffsetY != 0 {
            // CoreGraphics y runs upwards: a visually downward shadow
            // offset is a negative dy here.
            context.setShadow(
                offset: CGSize(
                    width: CGFloat(style.shadowOffsetX) * scale,
                    height: -CGFloat(style.shadowOffsetY) * scale),
                blur: CGFloat(style.shadowBlur) * scale,
                color: cgColor(style.shadow))
        }
        if style?.backgroundBar ?? true {
            let pad: CGFloat
            let barColor: CGColor
            if let style {
                pad = CGFloat(style.backgroundPadding) * scale
                barColor = cgColor(style.background)
            } else {
                pad = 16
                barColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0.6)
            }
            let barRect = CGRect(
                x: x - pad,
                y: baseline + bounds.origin.y - pad,
                width: bounds.width + pad * 2,
                height: bounds.height + pad * 2)
            context.setFillColor(barColor)
            context.fill(barRect)
        }
        context.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// Draws a karaoke line word by word: words fully sung by `time`
    /// render in the style's highlight colour, unsung words in the
    /// fill colour, and the word being sung is split — its sung
    /// fraction in highlight, the rest in fill. Words come from the
    /// cue's `words` (real timestamps from transcription, or
    /// hand-entered). Two passes keep the shadow honest: pass 1 draws
    /// every word in fill (with the style's shadow), pass 2 draws only
    /// the sung parts in highlight with the shadow cleared, so no
    /// shadow is ever painted twice.
    private static func drawKaraokeLine(
        words: [WordTimestamp], at time: Double, style: TextStyle,
        fontSize: CGFloat, baseline: CGFloat,
        frameWidth: CGFloat, scale: CGFloat, in context: CGContext
    ) {
        let font = styledFont(style: style, size: fontSize)
        func attributes(fill: TextColor) -> [NSAttributedString.Key: Any] {
            var attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): cgColor(fill),
            ]
            if style.tracking != 0 {
                attrs[.kern] = CGFloat(style.tracking) * scale
            }
            if style.strokeWidth > 0 {
                // Stroke scales with the frame (see drawLine): an
                // unscaled 2pt stroke swallows 16pt glyphs whole.
                attrs[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] =
                    -CGFloat(style.strokeWidth) * scale / fontSize * 100
                attrs[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = cgColor(style.stroke)
            }
            return attrs
        }
        // Word widths are for the highlight pass only (each word's
        // x offset); the base text below is drawn as one line, exactly
        // like drawLine. A trailing space has no glyph path, so its
        // advance comes from the font itself — otherwise the words
        // would run together.
        let spaceAdvance = spaceAdvanceWidth(font: font)
        let fillAttrs = attributes(fill: style.fill)
        var layouts: [(text: String, width: CGFloat)] = []
        var totalWidth: CGFloat = 0
        for (index, word) in words.enumerated() {
            let text = word.word + (index < words.count - 1 ? " " : "")
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: fillAttrs))
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let width = bounds.width + (index < words.count - 1 ? spaceAdvance : 0)
            layouts.append((text: text, width: width))
            totalWidth += width
        }
        guard totalWidth > 0 else { return }
        // The full line, measured and positioned exactly like
        // drawLine does — run #19 proved the per-word CTLines in
        // pass 1 drew no bright pixels (0, while the identical
        // single-line draw in drawLine does), and the per-word lines
        // are the only structural difference between the two paths.
        let fullText = words.map { $0.word }.joined(separator: " ")
        let fullLine = CTLineCreateWithAttributedString(
            NSAttributedString(string: fullText, attributes: fillAttrs))
        let fullBounds = CTLineGetBoundsWithOptions(fullLine, .useGlyphPathBounds)
        let x: CGFloat
        switch style.alignment {
        case .left: x = 20
        case .right: x = frameWidth - fullBounds.width - 20
        case .center: x = (frameWidth - fullBounds.width) / 2
        }
        let lineHeight = CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
        context.saveGState()
        if style.shadowBlur > 0 || style.shadowOffsetX != 0 || style.shadowOffsetY != 0 {
            context.setShadow(
                offset: CGSize(
                    width: CGFloat(style.shadowOffsetX) * scale,
                    height: -CGFloat(style.shadowOffsetY) * scale),
                blur: CGFloat(style.shadowBlur) * scale,
                color: cgColor(style.shadow))
        }
        if style.backgroundBar {
            let pad = CGFloat(style.backgroundPadding) * scale
            let barRect = CGRect(
                x: x - pad,
                y: baseline - CTFontGetDescent(font) - pad,
                width: fullBounds.width + pad * 2,
                height: lineHeight + pad * 2)
            context.setFillColor(cgColor(style.background))
            context.fill(barRect)
        }
        // Pass 1: the whole line in fill, as one line (see above).
        context.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(fullLine, context)
        // Pass 2: sung parts in highlight, shadow cleared.
        context.setShadow(offset: .zero, blur: 0, color: nil)
        let highlightAttrs = attributes(fill: style.karaokeHighlight)
        var cursor = x
        for (index, layout) in layouts.enumerated() {
            let word = words[index]
            if time >= word.endSeconds {
                let line = CTLineCreateWithAttributedString(
                    NSAttributedString(string: layout.text, attributes: highlightAttrs))
                context.textPosition = CGPoint(x: cursor, y: baseline)
                CTLineDraw(line, context)
            } else if time > word.startSeconds, word.endSeconds > word.startSeconds {
                let fraction = CGFloat((time - word.startSeconds) / (word.endSeconds - word.startSeconds))
                let clipWidth = layout.width * min(1, max(0, fraction))
                if clipWidth > 0 {
                    context.saveGState()
                    context.clip(to: CGRect(
                        x: cursor, y: baseline - CTFontGetDescent(font),
                        width: clipWidth, height: lineHeight))
                    let line = CTLineCreateWithAttributedString(
                        NSAttributedString(string: layout.text, attributes: highlightAttrs))
                    context.textPosition = CGPoint(x: cursor, y: baseline)
                    CTLineDraw(line, context)
                    context.restoreGState()
                }
            }
            cursor += layout.width
        }
        context.restoreGState()
    }

    /// Preset font with bold/italic traits applied (a font name that
    /// already carries the weight, e.g. "Helvetica-Bold", is left
    /// alone; a family with no such variant falls back to the base).
    private static func styledFont(style: TextStyle?, size: CGFloat) -> CTFont {
        guard let style else {
            return CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        }
        let base = CTFontCreateWithName(style.fontName as CFString, size, nil)
        var traits = CTFontSymbolicTraits()
        if style.bold { traits.insert(.boldTrait) }
        if style.italic { traits.insert(.italicTrait) }
        guard !traits.isEmpty else { return base }
        return CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) ?? base
    }

    /// Advance width of a single space in `font` (CoreText glyph
    /// advance). Glyph-path bounds exclude trailing whitespace, so
    /// the inter-word gap is measured from the font; falls back to a
    /// quarter-em when the font has no space glyph.
    private static func spaceAdvanceWidth(font: CTFont) -> CGFloat {
        var glyph = CGGlyph()
        var scalar: UniChar = 0x20 // space
        guard CTFontGetGlyphsForCharacters(font, &scalar, &glyph, 1) else {
            return CTFontGetSize(font) * 0.25
        }
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(font, .default, &glyph, &advance, 1)
        return advance.width > 0 ? advance.width : CTFontGetSize(font) * 0.25
    }

    private static func cgColor(_ color: TextColor) -> CGColor {
        CGColor(
            red: CGFloat(color.r), green: CGFloat(color.g),
            blue: CGFloat(color.b), alpha: CGFloat(color.a))
    }

    /// Mean brightness of the bottom subtitle band (0…1) — used by
    /// tests to prove burn-in actually drew something.
    public static func bottomBandBrightness(image: CGImage) -> Double {
        let width = image.width
        let height = image.height
        guard let data = image.dataProvider?.data as Data?,
              width > 0, height > 0 else { return 0 }
        let bytesPerRow = image.bytesPerRow
        let bandStart = Int(Double(height) * 0.80)
        var sum = 0.0
        var count = 0
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            for y in bandStart..<height {
                for x in stride(from: 0, to: width, by: 4) {
                    let offset = y * bytesPerRow + x * 4
                    guard offset + 2 < data.count else { continue }
                    // BGRA (premultipliedFirst, little-endian).
                    let b = Double(base.load(fromByteOffset: offset, as: UInt8.self))
                    let g = Double(base.load(fromByteOffset: offset + 1, as: UInt8.self))
                    let r = Double(base.load(fromByteOffset: offset + 2, as: UInt8.self))
                    sum += (r + g + b) / 3 / 255
                    count += 1
                }
            }
        }
        return count > 0 ? sum / Double(count) : 0
    }
}

// MARK: - Subtitle track <-> document glue (S9d)
//
// The subtitle panel owns its track locally (SubtitlePanelViewModel),
// but the exporter only burns in `TimelineDocument.subtitles`. Until
// the panel commits its track, a preset applied in the panel never
// reaches the burn-in path. These two calls are that commit: the
// panel calls `commitSubtitleTrack` (e.g. when applying a style or
// before export), and the document's cues then carry their preset
// ids into `SubtitleBurnIn.draw` and the ASS sidecar.

public extension TimelineDocument {
    /// Commits a subtitle track — including per-cue preset ids
    /// written by `TextStylePresets.apply` — to the document the
    /// exporter reads. Replaces any previous subtitle track.
    public mutating func commitSubtitleTrack(_ track: SubtitleTrack) {
        subtitles = track
    }

    /// Applies a text preset to every cue of the document's subtitle
    /// track. Returns the number of cues set (0 when the document has
    /// no subtitle track yet).
    @discardableResult
    public mutating func applyTextStylePreset(_ style: TextStyle) -> Int {
        guard var track = subtitles else { return 0 }
        let count = TextStylePresets.apply(style, to: &track)
        subtitles = track
        return count
    }
}

// MARK: - Auto-subtitle (S10: Speech framework, on-device first)

/// Auto-subtitle via Apple's Speech framework (see
/// `SpeechTranscriber.swift`): on-device recognition when the Mac
/// supports it for the locale, Apple's server route as fallback, and
/// an honest error only when neither can run. The returned cues carry
/// their word timestamps, so karaoke burn-in and text-based cutting
/// get real word timings.
public enum AutoSubtitleService {
    /// True when a recognizer exists for Mandarin and speech
    /// recognition is not denied/restricted on this Mac.
    public static var isAvailable: Bool {
        let locale = Locale(identifier: "zh-CN")
        guard SFSpeechRecognizer.supportedLocales().contains(where: { $0.identifier == locale.identifier }),
              SFSpeechRecognizer(locale: locale) != nil else { return false }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized, .notDetermined: return true
        case .denied, .restricted: return false
        @unknown default: return false
        }
    }

    /// Transcribes `audioURL` (any AVFoundation-readable audio or
    /// video file) into subtitle cues in `locale`. `recognizer` is
    /// injectable so tests can use a deterministic stub with no
    /// microphone, authorization prompt, or network.
    public static func transcribe(
        audioURL: URL,
        locale: Locale = Locale(identifier: "zh-CN"),
        recognizer: SpeechRecognizing = SystemSpeechRecognizer()
    ) async throws -> [SubtitleCue] {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw SubtitleError.speechRecognitionFailed(
                detail: "audio file not found: \(audioURL.lastPathComponent)")
        }
        let segments = try await recognizer.recognize(url: audioURL, locale: locale)
        return SpeechCueBuilder.cues(from: segments)
    }
}

// MARK: - Text-based cutting

/// One word with its timestamp (from a transcript when available).
public struct WordTimestamp: Codable, Equatable {
    public var word: String
    public var startSeconds: Double
    public var endSeconds: Double

    public init(word: String, startSeconds: Double, endSeconds: Double) {
        self.word = word
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// A text-cut plan: time ranges to delete + the resulting timeline
/// duration. When word timestamps are missing, the plan falls back to
/// cue-level ranges and reports `precision: .cueLevel` instead of
/// inventing word timings.
public struct TextCutPlan: Equatable {
    public enum Precision: String, Equatable { case wordLevel, cueLevel }
    public var deletions: [(start: Double, end: Double)]
    public var resultingDurationSeconds: Double
    public var precision: Precision

    public init(deletions: [(start: Double, end: Double)], resultingDurationSeconds: Double, precision: Precision) {
        self.deletions = deletions
        self.resultingDurationSeconds = resultingDurationSeconds
        self.precision = precision
    }

    public static func == (lhs: TextCutPlan, rhs: TextCutPlan) -> Bool {
        lhs.resultingDurationSeconds == rhs.resultingDurationSeconds
            && lhs.precision == rhs.precision
            && lhs.deletions.count == rhs.deletions.count
            && zip(lhs.deletions, rhs.deletions).allSatisfy { abs($0.0.start - $0.1.start) < 1e-9 && abs($0.0.end - $0.1.end) < 1e-9 }
    }
}

public enum TextCutter {
    /// Deletes `wordsToDelete` (matched case-insensitively, first
    /// occurrence each) from a word-timestamped transcript.
    public static func plan(
        words: [WordTimestamp],
        wordsToDelete: [String],
        timelineDurationSeconds: Double
    ) -> TextCutPlan {
        var deletions: [(Double, Double)] = []
        var remaining = wordsToDelete.map { $0.lowercased() }
        for word in words where !remaining.isEmpty {
            if let index = remaining.firstIndex(of: word.word.lowercased()) {
                remaining.remove(at: index)
                deletions.append((word.startSeconds, word.endSeconds))
            }
        }
        deletions.sort { $0.0 < $1.0 }
        let removed = deletions.reduce(0.0) { $0 + max(0, $1.1 - $1.0) }
        return TextCutPlan(
            deletions: deletions,
            resultingDurationSeconds: max(0, timelineDurationSeconds - removed),
            precision: .wordLevel)
    }

    /// Cue-level fallback: deletes whole cues whose primary text
    /// contains any of `wordsToDelete`.
    public static func planFromCues(
        cues: [SubtitleCue],
        wordsToDelete: [String],
        timelineDurationSeconds: Double
    ) -> TextCutPlan {
        let needles = wordsToDelete.map { $0.lowercased() }
        var deletions: [(Double, Double)] = []
        for cue in cues {
            let text = cue.primary.lowercased()
            if needles.contains(where: { text.contains($0) }) {
                deletions.append((cue.startSeconds, cue.endSeconds))
            }
        }
        deletions.sort { $0.0 < $1.0 }
        let removed = deletions.reduce(0.0) { $0 + max(0, $1.1 - $1.0) }
        return TextCutPlan(
            deletions: deletions,
            resultingDurationSeconds: max(0, timelineDurationSeconds - removed),
            precision: .cueLevel)
    }

    /// Applies a plan to a timeline document: splits at every deletion
    /// boundary and ripple-deletes the deleted spans. Returns the new
    /// document; the deleted words' segments are gone, the rest is
    /// contiguous.
    public static func apply(_ plan: TextCutPlan, to document: TimelineDocument) throws -> TimelineDocument {
        var doc = document
        // Delete latest-first so earlier split times stay valid.
        for deletion in plan.deletions.sorted(by: { $0.start > $1.start }) {
            doc = try deleteRange(deletion, from: doc)
        }
        return doc
    }

    private static func deleteRange(_ range: (start: Double, end: Double), from document: TimelineDocument) throws -> TimelineDocument {
        var doc = document
        let (start, end) = range
        guard end > start else { return doc }
        // Split at the boundaries so the deleted span is whole clips.
        for boundary in [end, start] {
            if let clip = doc.mainStoryline.first(where: { boundary > $0.startSeconds && boundary < $0.endSeconds }) {
                _ = try doc.splitMain(id: clip.id, at: boundary)
            }
        }
        // Ripple-delete every clip fully inside the range.
        let doomed = doc.mainStoryline.filter { $0.startSeconds >= start - 1e-9 && $0.endSeconds <= end + 1e-9 }
        for clip in doomed {
            try doc.deleteMain(id: clip.id, ripple: true)
        }
        return doc
    }
}
