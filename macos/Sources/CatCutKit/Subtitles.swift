import CoreGraphics
import CoreText
import Foundation

// MARK: - Subtitles (S4)
//
// SRT / VTT / ASS sidecar round-trips, sidecar-vs-burn-in switch, dual
// subtitles (primary + second language), word-level timestamps for
// text-based cutting, and the auto-subtitle HOOK — which honestly
// errors (no transcriber model is bundled; same parity as the v2 demo).
// Burn-in draws onto rendered frames with CoreGraphics.

public enum SubtitleError: Error, LocalizedError, Equatable {
    case parseFailed(String)
    case emptyTrack
    case transcriberNotInstalled

    public var errorDescription: String? {
        switch self {
        case .parseFailed(let m): return "Subtitle parse failed: \(m)."
        case .emptyTrack: return "Subtitle track has no cues."
        case .transcriberNotInstalled:
            return "Auto-subtitle is not available: no transcription model is installed in this build. (Whisper.cpp vendored model — Chinese small or larger — is a later item; the hook is here and reports this instead of faking a transcript.)"
        }
    }
}

/// One subtitle cue. `secondary` is the second-language line for dual
/// subtitles; nil means single-language.
public struct SubtitleCue: Codable, Equatable {
    public var id: UUID = UUID()
    public var startSeconds: Double
    public var endSeconds: Double
    public var primary: String
    public var secondary: String?

    public init(startSeconds: Double, endSeconds: Double, primary: String, secondary: String? = nil) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.primary = primary
        self.secondary = secondary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decodeOrDefault(UUID.self, forKey: .id, default: UUID())
        startSeconds = c.decodeOrDefault(Double.self, forKey: .startSeconds, default: 0)
        endSeconds = c.decodeOrDefault(Double.self, forKey: .endSeconds, default: 0)
        primary = c.decodeOrDefault(String.self, forKey: .primary, default: "")
        secondary = try c.decodeIfPresent(String.self, forKey: .secondary)
    }

    public var durationSeconds: Double { max(0, endSeconds - startSeconds) }
    public func contains(_ time: Double) -> Bool { time >= startSeconds && time < endSeconds }
}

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
        return String(format: "%02d:%02d:%02d%c%03d", h, m, s, separator, ms)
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
        for cue in track.cues {
            let primary = cue.primary.replacingOccurrences(of: "\n", with: "\\N")
            lines.append("Dialogue: 0,\(SubtitleTimecode.formatASS(cue.startSeconds)),\(SubtitleTimecode.formatASS(cue.endSeconds)),Sub,,0,0,0,,\(primary)")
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
            if var existing = byRange[key] {
                if style == "Sub2" { existing.secondary = text } else { existing.primary = text }
                byRange[key] = existing
            } else {
                order.append(key)
                byRange[key] = SubtitleCue(
                    startSeconds: start, endSeconds: end,
                    primary: style == "Sub2" ? "" : text,
                    secondary: style == "Sub2" ? text : nil)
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
        // CGContext is bottom-origin: the subtitle band sits near the
        // bottom of the frame (y ≈ 8% from the bottom edge).
        for cue in active {
            let lines: [(String, CGFloat, CGFloat)] = cue.secondary.map {
                [($0, CGFloat(height) * 0.055, CGFloat(height) * 0.035),
                 (cue.primary, CGFloat(height) * 0.10, CGFloat(height) * 0.05)]
            } ?? [(cue.primary, CGFloat(height) * 0.10, CGFloat(height) * 0.05)]
            for (text, yFromBottom, fontSize) in lines {
                let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
                let attributes: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
                ]
                let attributed = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)
                let line = CTLineCreateWithAttributedString(attributed!)
                let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                // Background bar behind the text.
                let barRect = CGRect(
                    x: (CGFloat(width) - bounds.width) / 2 - 16,
                    y: yFromBottom - 6,
                    width: bounds.width + 32,
                    height: bounds.height + 12)
                context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.6))
                context.fill(barRect)
                context.textPosition = CGPoint(x: (CGFloat(width) - bounds.width) / 2, y: yFromBottom)
                CTLineDraw(line, context)
            }
        }
        return context.makeImage()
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

// MARK: - Auto-subtitle hook (honest error, v2 parity)

/// Auto-subtitle hook only: no transcriber model is bundled in this
/// build, so every call throws `transcriberNotInstalled` with a
/// readable message instead of faking a transcript. The hook is where
/// the vendored whisper.cpp model will plug in (S6).
public enum AutoSubtitleService {
    public static var isAvailable: Bool { false }

    public static func transcribe(audioURL: URL) async throws -> [SubtitleCue] {
        throw SubtitleError.transcriberNotInstalled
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
