import XCTest
@testable import CatCutKit

// MARK: - Text style preset tests (S8, plan §1.5-1)
//
// Fourteen named presets on the existing text model (cue.style =
// preset id): the ten S8 originals plus four S10 title styles.
// Every assertion is quantitative: counts, sizes, widths,
// colours, ASS field positions.

final class TextStylePresetTests: XCTestCase {

    // MARK: The table

    func testExactlyFourteenPresetsWithUniqueIdsAndNames() {
        XCTAssertEqual(TextStylePresets.all.count, 14)
        XCTAssertEqual(Set(TextStylePresets.all.map { $0.id }).count, 14)
        XCTAssertEqual(Set(TextStylePresets.all.map { $0.name }).count, 14)
    }

    func testPresetIdsAndNamesAreTheShippedSet() {
        let ids = Set(TextStylePresets.all.map { $0.id })
        XCTAssertEqual(ids, [
            "headline-pop", "clean-lower-third", "bold-outline",
            "soft-shadow", "news-bar", "karaoke-pop", "cinema-title",
            "neon-night", "minimal-caption", "warm-highlight",
            "title-card", "top-banner", "quote-italic", "caption-bold",
        ])
        XCTAssertEqual(TextStylePresets.preset(id: "headline-pop")?.name, "Headline Pop")
        XCTAssertEqual(TextStylePresets.preset(named: "karaoke pop")?.id, "karaoke-pop")
        XCTAssertNil(TextStylePresets.preset(id: "no-such-style"))
        XCTAssertNil(TextStylePresets.preset(named: "No Such Style"))
    }

    func testEveryPresetHasDistinctSizeAndValidGeometry() {
        // Twelve distinct font sizes (28–88 pt); 40 pt is shared by
        // three presets (news-bar, top-banner, quote-italic).
        XCTAssertEqual(Set(TextStylePresets.all.map { $0.fontSize }).count, 12)
        XCTAssertEqual(TextStylePresets.all.map { $0.fontSize }.min(), 28)
        XCTAssertEqual(TextStylePresets.all.map { $0.fontSize }.max(), 88)
        for style in TextStylePresets.all {
            XCTAssertTrue((0...1).contains(style.positionY), "\(style.id) positionY \(style.positionY)")
            XCTAssertGreaterThanOrEqual(style.strokeWidth, 0)
            XCTAssertGreaterThanOrEqual(style.shadowBlur, 0)
            XCTAssertGreaterThanOrEqual(style.backgroundPadding, 0)
            XCTAssertFalse(style.fontName.isEmpty)
        }
    }

    func testFeatureSpreadAcrossPresets() {
        // Exactly one karaoke preset, five background-bar presets.
        XCTAssertEqual(TextStylePresets.all.filter { $0.karaoke }.count, 1)
        XCTAssertEqual(TextStylePresets.all.filter { $0.karaoke }.first?.id, "karaoke-pop")
        XCTAssertEqual(TextStylePresets.all.filter { $0.backgroundBar }.count, 5)
        XCTAssertEqual(
            Set(TextStylePresets.all.filter { $0.backgroundBar }.map { $0.id }),
            ["clean-lower-third", "news-bar", "minimal-caption", "warm-highlight", "top-banner"])
        // Stroke extremes: bold outline is the heaviest (6 pt),
        // minimal caption has none (0 pt).
        XCTAssertEqual(TextStylePresets.preset(id: "bold-outline")?.strokeWidth, 6)
        XCTAssertEqual(TextStylePresets.preset(id: "minimal-caption")?.strokeWidth, 0)
        XCTAssertEqual(TextStylePresets.preset(id: "cinema-title")?.tracking, 4)
        XCTAssertEqual(TextStylePresets.preset(id: "neon-night")?.shadowBlur, 12)
    }

    func testDefaultStyleIsCleanLowerThird() {
        XCTAssertEqual(TextStylePresets.defaultStyle.id, "clean-lower-third")
        XCTAssertEqual(TextStylePresets.defaultStyle.fontSize, 36)
        XCTAssertTrue(TextStylePresets.defaultStyle.backgroundBar)
    }

    // MARK: Applying presets to cues

    func testApplyToCueWritesPresetIdOnly() {
        var cue = SubtitleCue(startSeconds: 0, endSeconds: 2, primary: "Hello")
        XCTAssertNil(cue.style)
        TextStylePresets.apply(TextStylePresets.preset(id: "headline-pop")!, to: &cue)
        XCTAssertEqual(cue.style, "headline-pop")
        XCTAssertEqual(cue.primary, "Hello", "applying a style must not touch the text")
        XCTAssertEqual(cue.startSeconds, 0, accuracy: 1e-9)
        XCTAssertEqual(TextStylePresets.style(for: cue)?.fontSize, 64)
        XCTAssertNil(TextStylePresets.style(for: SubtitleCue(startSeconds: 0, endSeconds: 1, primary: "x")))
    }

    func testApplyToTrackSetsEveryCueAndReturnsCount() {
        var track = SubtitleTrack()
        track.cues = [
            SubtitleCue(startSeconds: 0, endSeconds: 1, primary: "one"),
            SubtitleCue(startSeconds: 1, endSeconds: 2, primary: "two"),
            SubtitleCue(startSeconds: 2, endSeconds: 3, primary: "three"),
        ]
        let style = TextStylePresets.preset(id: "news-bar")!
        XCTAssertEqual(TextStylePresets.apply(style, to: &track), 3)
        XCTAssertTrue(track.cues.allSatisfy { $0.style == "news-bar" })
        var empty = SubtitleTrack()
        XCTAssertEqual(TextStylePresets.apply(style, to: &empty), 0)
    }

    func testPresetSurvivesCueJSONRoundTrip() throws {
        var cue = SubtitleCue(startSeconds: 1, endSeconds: 3, primary: "Styled")
        TextStylePresets.apply(TextStylePresets.preset(id: "soft-shadow")!, to: &cue)
        let decoded = try JSONDecoder().decode(SubtitleCue.self, from: JSONEncoder().encode(cue))
        XCTAssertEqual(decoded, cue)
        XCTAssertEqual(decoded.style, "soft-shadow")
        XCTAssertEqual(TextStylePresets.style(for: decoded)?.shadowBlur, 8)
    }

    func testPresetsJSONRoundTrip() throws {
        let decoded = try JSONDecoder().decode([TextStyle].self, from: JSONEncoder().encode(TextStylePresets.all))
        XCTAssertEqual(decoded, TextStylePresets.all)
        XCTAssertEqual(decoded.count, 14)
    }

    // MARK: Colours + ASS rendering

    func testTextColorClampingAndASSColours() {
        let clamped = TextColor(r: 2, g: -1, b: 0.5, a: 3)
        XCTAssertEqual(clamped.r, 1)
        XCTAssertEqual(clamped.g, 0)
        XCTAssertEqual(clamped.b, 0.5)
        XCTAssertEqual(clamped.a, 1)
        XCTAssertEqual(TextColor.white.assColour, "&H00FFFFFF")
        XCTAssertEqual(TextColor.black.assColour, "&H00000000")
        // 60% opaque black: alpha byte = (1 - 0.6) * 255 = 102 = 0x66.
        XCTAssertEqual(TextColor(r: 0, g: 0, b: 0, a: 0.6).assColour, "&H66000000")
        XCTAssertEqual(TextColor.yellow.assColour, "&H0000D8FF")
    }

    func testASSStyleLineFieldLayout() {
        let style = TextStylePresets.preset(id: "headline-pop")!
        let line = style.assStyleLine()
        // "Style: CatCut_headline-pop,Helvetica-Bold,64,..." — 23
        // comma-separated fields, matching the S4 ASS header order.
        let fields = line.split(separator: ",", omittingEmptySubsequences: false)
        XCTAssertEqual(fields.count, 23, "ASS style line: \(line)")
        XCTAssertEqual(String(fields[0]), "Style: CatCut_headline-pop")
        XCTAssertEqual(String(fields[1]), "Helvetica-Bold")
        XCTAssertEqual(String(fields[2]), "64")
        XCTAssertEqual(String(fields[3]), "&H0000D8FF", "primary = yellow fill")
        XCTAssertEqual(String(fields[7]), "1", "bold flag")
        XCTAssertEqual(String(fields[16]), "3.0", "outline width = stroke 3 pt")
        XCTAssertEqual(String(fields[17]), "4.0", "shadow blur 4 pt")
        XCTAssertEqual(String(fields[18]), "2", "centre alignment")
        // positionY 0.5 -> marginV (1 - 0.5) * 1000 = 500.
        XCTAssertEqual(String(fields[21]), "500")
        XCTAssertEqual(String(fields[22]), "1")
        // Bottom-anchored preset: minimal caption, positionY 0.9 -> 100.
        let caption = TextStylePresets.preset(id: "minimal-caption")!
        XCTAssertEqual(caption.assStyleLine().split(separator: ",")[21], "100")
    }

    func testASSStyleLineCarriesKaraokeSecondaryColour() {
        let style = TextStylePresets.preset(id: "karaoke-pop")!
        let fields = style.assStyleLine().split(separator: ",")
        // Secondary colour (field 4) is the karaoke highlight: yellow.
        XCTAssertEqual(String(fields[4]), "&H0000D8FF")
        XCTAssertTrue(style.karaoke)
    }
}
