import CoreGraphics
import Foundation
import XCTest
@testable import CatCutKit

// MARK: - S9d text + export tests (last-mile wiring)
//
// (11) Burn-in reads cue.style: a preset applied to a cue must change
// the burned pixels (fill colour, position, size, background-bar
// colour) and the ASS sidecar (per-cue style line + Dialogue style,
// round-tripped back into cue.style). Karaoke is the honest
// exception: a SubtitleCue carries no word timestamps, so the
// burn-in path cannot highlight word-by-word — a karaoke cue draws
// in its plain fill colour and the highlight survives only as the
// style's SecondaryColour in the ASS line.
// (13)/(14) The export dialog toggles bind through ExportViewModel:
// enabling the interpolation toggle sets interpolationTargetFps and
// the settings handed downstream carry it; same for upscale
// scale/mode. The AI mode keeps its honest no-model error. The
// SwiftUI section itself (`ExportFrameEnhancementOptionsView`) binds
// directly to these view-model properties; the one-line insertion
// into `ExportDialogView` (AudioPanels.swift) is a coordinator step.

final class S9TextExportTests: XCTestCase {

    // MARK: Helpers

    /// 1280x720 black frame (preset sizes are 1080p points, scaled).
    private func blankFrame() -> CGImage {
        Exporter.blankImage(width: 1280, height: 720)
    }

    private func trackWithCue(styleId: String?, text: String = "HELLO WORLD") -> SubtitleTrack {
        var track = SubtitleTrack()
        track.mode = .burnIn
        var cue = SubtitleCue(startSeconds: 0.5, endSeconds: 1.5, primary: text)
        cue.style = styleId
        track.cues = [cue]
        return track
    }

    private func burn(_ track: SubtitleTrack) -> CGImage {
        let burned = SubtitleBurnIn.draw(track: track, at: 1.0, onto: blankFrame())
        XCTAssertNotNil(burned, "burn-in must return a frame")
        return burned!
    }

    /// Bright-pixel stats over `rows` (top-origin rows): a pixel is
    /// "bright" when its channels sum above 300/765 — i.e. text, not
    /// the black frame or a dark background bar.
    private func brightStats(image: CGImage, rows: Range<Int>) -> (count: Int, meanR: Double, meanG: Double, meanB: Double) {
        guard let rgba = ColorRender.rgbaBytes(of: image) else { return (0, 0, 0, 0) }
        var count = 0
        var sumR = 0.0, sumG = 0.0, sumB = 0.0
        let lo = max(0, rows.lowerBound), hi = min(rgba.height, rows.upperBound)
        for y in lo..<hi {
            for x in 0..<rgba.width {
                let o = (y * rgba.width + x) * 4
                let r = Int(rgba.bytes[o]), g = Int(rgba.bytes[o + 1]), b = Int(rgba.bytes[o + 2])
                guard r + g + b > 300 else { continue }
                count += 1
                sumR += Double(r); sumG += Double(g); sumB += Double(b)
            }
        }
        guard count > 0 else { return (0, 0, 0, 0) }
        return (count, sumR / Double(count), sumG / Double(count), sumB / Double(count))
    }

    /// Pixels of the news-bar red (dark-red bar over black): r in
    /// 80...150 with g and b below 45.
    private func redBarPixelCount(image: CGImage, rows: Range<Int>) -> Int {
        guard let rgba = ColorRender.rgbaBytes(of: image) else { return 0 }
        var count = 0
        let lo = max(0, rows.lowerBound), hi = min(rgba.height, rows.upperBound)
        for y in lo..<hi {
            for x in 0..<rgba.width {
                let o = (y * rgba.width + x) * 4
                let r = Int(rgba.bytes[o]), g = Int(rgba.bytes[o + 1]), b = Int(rgba.bytes[o + 2])
                if (80...150).contains(r) && g < 45 && b < 45 { count += 1 }
            }
        }
        return count
    }

    // MARK: (11) Burn-in honours the preset fill colour

    func testBurnInStyledFillColourIsYellowNotWhite() {
        let styled = burn(trackWithCue(styleId: "headline-pop"))
        let plain = burn(trackWithCue(styleId: nil))
        let styledStats = brightStats(image: styled, rows: 0..<720)
        let plainStats = brightStats(image: plain, rows: 0..<720)
        XCTAssertGreaterThan(styledStats.count, 200, "styled burn-in must draw visible text")
        XCTAssertGreaterThan(plainStats.count, 200, "unstyled burn-in must draw visible text")
        // Headline Pop fill is yellow (1, 0.85, 0): blue far below red.
        XCTAssertLessThan(styledStats.meanB, 0.45 * styledStats.meanR,
                          "headline-pop fill must be yellow, not white (meanB \(styledStats.meanB), meanR \(styledStats.meanR))")
        XCTAssertGreaterThan(styledStats.meanG, 0.6 * styledStats.meanR,
                             "yellow fill keeps a strong green channel")
        // Unstyled fill is white: all three channels near equal.
        XCTAssertGreaterThan(plainStats.meanB, 0.75 * plainStats.meanR,
                             "unstyled fill must stay white (meanB \(plainStats.meanB), meanR \(plainStats.meanR))")
        XCTAssertGreaterThan(plainStats.meanG, 0.75 * plainStats.meanR)
    }

    // MARK: (11) Burn-in honours positionY (and no-bar presets draw no bar)

    func testBurnInStyledPositionMovesTextOffBottomBand() {
        // Cinema Title anchors at positionY 0.42 (mid-frame), no bar.
        let styled = burn(trackWithCue(styleId: "cinema-title"))
        let plain = burn(trackWithCue(styleId: nil))
        let mid = 216..<432
        let bottom = 576..<720
        let styledMid = brightStats(image: styled, rows: mid)
        let styledBottom = brightStats(image: styled, rows: bottom)
        XCTAssertGreaterThan(styledMid.count, 200,
                            "cinema-title text must sit in the mid band, not the bottom")
        XCTAssertEqual(styledBottom.count, 0,
                       "cinema-title must draw nothing in the bottom band (no bar, text mid-frame)")
        XCTAssertLessThan(SubtitleBurnIn.bottomBandBrightness(image: styled), 0.005)
        let plainMid = brightStats(image: plain, rows: mid)
        let plainBottom = brightStats(image: plain, rows: bottom)
        XCTAssertEqual(plainMid.count, 0, "unstyled text must not reach the mid band")
        XCTAssertGreaterThan(plainBottom.count, 200, "unstyled text must sit in the bottom band")
        // Legacy look measures ~0.019 on the runner (same
        // rasterization-sensitive threshold as the S4b burn test).
        XCTAssertGreaterThan(SubtitleBurnIn.bottomBandBrightness(image: plain), 0.015)
    }

    // MARK: (11) Burn-in honours font size

    func testBurnInFontSizeChangesDrawnArea() {
        let big = burn(trackWithCue(styleId: "headline-pop")) // 64 pt
        let small = burn(trackWithCue(styleId: "minimal-caption")) // 28 pt
        let bigCount = brightStats(image: big, rows: 0..<720).count
        let smallCount = brightStats(image: small, rows: 0..<720).count
        XCTAssertGreaterThan(smallCount, 100, "28 pt text must still draw")
        // Headline Pop's black stroke + yellow fill + shadow reduce
        // its bright-pixel count (yellow edge pixels fall below the
        // bright threshold sooner than white ones), so the honest
        // check is "bigger covers more", not a 2x ratio.
        XCTAssertGreaterThan(bigCount, smallCount,
                            "64 pt text must cover more pixels than 28 pt (\(bigCount) vs \(smallCount))")
    }

    // MARK: (11) Burn-in honours the background-bar colour

    func testBurnInNewsBarDrawsRedBar() {
        // News Bar: dark-red bar (0.55, 0.05, 0.05, 0.85) over black.
        let styled = burn(trackWithCue(styleId: "news-bar"))
        let plain = burn(trackWithCue(styleId: nil))
        let bottom = 576..<720
        XCTAssertGreaterThan(redBarPixelCount(image: styled, rows: bottom), 500,
                            "news-bar must draw a wide dark-red background bar")
        XCTAssertEqual(redBarPixelCount(image: plain, rows: bottom), 0,
                       "the legacy black bar must contribute no red-bar pixels")
    }

    // MARK: (11) Karaoke: honest fallback (no word timings on the cue)

    func testBurnInKaraokeCueStillDrawsWithoutWordTimings() {
        XCTAssertEqual(TextStylePresets.preset(id: "karaoke-pop")?.karaoke, true)
        // No per-word highlight is possible in burn-in (the cue has
        // no word timestamps), so the cue draws in its plain fill and
        // must at least be visible — never a silent empty frame.
        let burned = burn(trackWithCue(styleId: "karaoke-pop"))
        // Karaoke Pop anchors at positionY 0.8, so its baseline sits
        // just above the bottom band — the band reads 0.0 even though
        // the text is drawn. Visibility is a full-frame property.
        XCTAssertGreaterThan(brightStats(image: burned, rows: 0..<720).count, 200,
                            "karaoke cue must draw visible text somewhere")
    }

    func testBurnInUnknownPresetIdFallsBackToLegacy() {
        let burned = burn(trackWithCue(styleId: "no-such-style"))
        XCTAssertNil(TextStylePresets.preset(id: "no-such-style"))
        // Legacy look measures ~0.019 on the runner (same
        // rasterization-sensitive threshold as the S4b burn test).
        XCTAssertGreaterThan(SubtitleBurnIn.bottomBandBrightness(image: burned), 0.015,
                            "an unknown preset id must draw the legacy look, not fail")
        let stats = brightStats(image: burned, rows: 0..<720)
        XCTAssertGreaterThan(stats.meanB, 0.75 * stats.meanR, "fallback fill must be white")
    }

    // MARK: (11) ASS sidecar carries the per-cue preset style

    func testASSPerCuePresetStyleLineAndRoundTrip() throws {
        let track = trackWithCue(styleId: "headline-pop")
        let text = ASSCodec.serialize(track)
        XCTAssertTrue(text.contains("Style: Sub,"), "legacy primary style must stay")
        XCTAssertTrue(text.contains("Style: Sub2,"), "legacy second-language style must stay")
        XCTAssertTrue(text.contains("Style: CatCut_headline-pop,Helvetica-Bold,64,"),
                      "ASS must carry the preset's style line (font/size/colour)")
        XCTAssertTrue(text.contains(",CatCut_headline-pop,,"),
                      "the styled cue's Dialogue must reference its preset style")
        let parsed = try ASSCodec.parse(text)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].style, "headline-pop", "ASS round-trip must preserve cue.style")
        XCTAssertEqual(parsed[0].primary, "HELLO WORLD")
        // Unstyled tracks serialize exactly as before.
        let plainText = ASSCodec.serialize(trackWithCue(styleId: nil))
        XCTAssertFalse(plainText.contains("CatCut_"), "unstyled tracks must not emit preset styles")
        XCTAssertTrue(plainText.contains(",Sub,,"), "unstyled cues keep the Sub dialogue style")
    }

    func testASSStyleLineEncodesStrokeShadowTracking() {
        let headline = TextStylePresets.preset(id: "headline-pop")!
        let fields = headline.assStyleLine().split(separator: ",").map(String.init)
        XCTAssertEqual(fields[0], "Style: CatCut_headline-pop")
        XCTAssertEqual(fields[1], "Helvetica-Bold")
        XCTAssertEqual(fields[2], "64")
        XCTAssertEqual(fields[7], "1", "bold flag")
        XCTAssertEqual(Double(fields[16]) ?? -1, 3, accuracy: 0.01, "Outline = stroke width 3 pt")
        XCTAssertEqual(Double(fields[17]) ?? -1, 4, accuracy: 0.01, "Shadow = blur 4 pt")
        XCTAssertEqual(fields[18], "2", "centre alignment")
        XCTAssertEqual(fields[21], "500", "MarginV from positionY 0.5 on 1080 lines")
        let cinema = TextStylePresets.preset(id: "cinema-title")!
        let cinemaFields = cinema.assStyleLine().split(separator: ",").map(String.init)
        XCTAssertEqual(Double(cinemaFields[13]) ?? -1, 4, accuracy: 0.01, "Spacing = tracking 4 pt")
        XCTAssertEqual(cinemaFields[2], "72")
    }

    // MARK: (11) Panel track -> document glue (the burn-in binding)

    func testDocumentCommitSubtitleTrackCarriesPresetIntoBurnIn() {
        var doc = TimelineDocument()
        XCTAssertEqual(doc.applyTextStylePreset(TextStylePresets.defaultStyle), 0,
                       "no subtitle track yet: nothing to style")
        var track = trackWithCue(styleId: "headline-pop")
        track.mode = .burnIn
        doc.commitSubtitleTrack(track)
        XCTAssertEqual(doc.subtitles?.cues.first?.style, "headline-pop")
        XCTAssertEqual(doc.subtitles?.mode, .burnIn)
        // The committed track is what the exporter burns in from.
        let burned = SubtitleBurnIn.draw(track: doc.subtitles!, at: 1.0, onto: blankFrame())
        XCTAssertNotNil(burned)
        let stats = brightStats(image: burned!, rows: 0..<720)
        XCTAssertLessThan(stats.meanB, 0.45 * stats.meanR,
                          "burn-in from the committed document track must be yellow")
        // Applying a preset to the document's track rewrites cue.style.
        XCTAssertEqual(doc.applyTextStylePreset(TextStylePresets.preset(id: "minimal-caption")!), 1)
        XCTAssertEqual(doc.subtitles?.cues.first?.style, "minimal-caption")
    }

    // MARK: (13) Interpolation toggle binding

    func testInterpolationToggleSetsTargetFpsAndSettingsCarryIt() {
        let model = ExportViewModel() // default preset: bilibili, 30 fps
        XCTAssertNil(model.interpolationTargetFps)
        XCTAssertNil(model.settings.interpolationTargetFps)
        XCTAssertEqual(model.availableInterpolationTargets, [60, 120])
        XCTAssertEqual(model.defaultInterpolationTarget, 60)
        model.interpolationEnabled = true
        XCTAssertEqual(model.interpolationTargetFps, 60, "switching on picks 60 fps on a 30 fps preset")
        XCTAssertEqual(model.settings.interpolationTargetFps, 60,
                       "the settings handed downstream must carry the target")
        XCTAssertNil(model.validate(), "60 fps on a 30 fps preset must validate")
        model.interpolationTargetFps = 120
        XCTAssertEqual(model.settings.interpolationTargetFps, 120)
        XCTAssertNil(model.validate())
        model.interpolationEnabled = false
        XCTAssertNil(model.interpolationTargetFps)
        XCTAssertNil(model.settings.interpolationTargetFps)
    }

    func testInterpolationTargetsFollowPresetFrameRate() {
        let model = ExportViewModel()
        model.preset = ExportPreset(
            id: "t60", name: "T60", width: 320, height: 180, frameRate: 60,
            codec: .h264, container: .mp4, bitrateTier: .recommended)
        XCTAssertEqual(model.availableInterpolationTargets, [120])
        model.interpolationEnabled = true
        XCTAssertEqual(model.interpolationTargetFps, 120)
        XCTAssertEqual(model.settings.interpolationTargetFps, 120)
        model.preset = ExportPreset(
            id: "t25", name: "T25", width: 320, height: 180, frameRate: 25,
            codec: .h264, container: .mp4, bitrateTier: .recommended)
        XCTAssertEqual(model.availableInterpolationTargets, [30, 60, 120])
        XCTAssertEqual(model.defaultInterpolationTarget, 30)
    }

    // MARK: (14) Upscale toggle binding (+ honest AI error)

    func testUpscaleToggleSetsScaleAndModeAndSettingsCarryThem() throws {
        let model = ExportViewModel()
        XCTAssertNil(model.upscale)
        XCTAssertNil(model.settings.upscale)
        model.upscaleEnabled = true
        XCTAssertEqual(model.upscale, ExportUpscaleOptions(scale: 2, mode: .lanczos),
                       "switching on picks 2x Lanczos")
        XCTAssertEqual(model.settings.upscale, ExportUpscaleOptions(scale: 2, mode: .lanczos),
                       "the settings handed downstream must carry the upscale option")
        model.upscaleScale = 4
        XCTAssertEqual(model.settings.upscale?.scale, 4)
        XCTAssertEqual(model.settings.upscale?.mode, .lanczos)
        XCTAssertNil(model.validate(), "4x Lanczos must validate")
        // Lanczos through the view-model's own options doubles the frame.
        let red = ColorRender.cgImage(
            fromRGBA: solidRGBA(r: 255, g: 0, b: 0, width: 8, height: 8), width: 8, height: 8)!
        let upscaled = try ExportUpscaler.upscaleFrame(red, options: try XCTUnwrap(model.upscale))
        XCTAssertEqual(upscaled.width, 32)
        XCTAssertEqual(upscaled.height, 32)
        // AI mode: the dialog selection flows downstream. S10 bundles
        // the Real-ESRGAN model, so with it present the export path
        // runs it for real; without a model it still refuses honestly
        // — never a fake AI result either way.
        model.upscaleMode = .ai
        XCTAssertEqual(model.settings.upscale?.mode, .ai)
        XCTAssertEqual(model.settings.upscale?.scale, 4)
        XCTAssertNil(model.validate(), "AI mode is refused at export, not by settings validation")
        if SuperResolution.bundledModelAvailable {
            let aiUpscaled = try ExportUpscaler.upscaleFrame(red, options: try XCTUnwrap(model.upscale))
            XCTAssertEqual(aiUpscaled.width, 32)
            XCTAssertEqual(aiUpscaled.height, 32)
        } else {
            XCTAssertThrowsError(
                try ExportUpscaler.upscaleFrame(red, options: try XCTUnwrap(model.upscale))) { error in
                XCTAssertEqual(error as? AIAutomationError, .upscaleModelNotAvailable)
            }
        }
        model.upscaleEnabled = false
        XCTAssertNil(model.upscale)
        XCTAssertNil(model.settings.upscale)
    }

    func testBothEnhancementsTogetherValidate() {
        let model = ExportViewModel()
        model.interpolationEnabled = true
        model.upscaleEnabled = true
        XCTAssertEqual(model.settings.interpolationTargetFps, 60)
        XCTAssertEqual(model.settings.upscale, ExportUpscaleOptions(scale: 2, mode: .lanczos))
        XCTAssertNil(model.validate(), "60 fps + 2x Lanczos must validate together")
        XCTAssertNoThrow(try model.settings.validate())
    }
}
