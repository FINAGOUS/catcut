import UniformTypeIdentifiers
import XCTest
@testable import CatCutKit

/// S10 layout/copy tests: the right-column tab bar must offer exactly the
/// nine panels in order, and centralised user-facing copy must never mention
/// internal stages or architecture. Pure model/copy checks — no window, no
/// encoder — so they run on CI.
final class S10LayoutTests: XCTestCase {

    func testRightColumnTabsAreExactlyTheNinePanelsInOrder() {
        XCTAssertEqual(ContentView.rightColumnTabs, [
            .inspector, .color, .maskKeying, .camera, .mixer,
            .audioEffects, .subtitles, .recording, .automation,
        ])
    }

    func testRightColumnTabCountIsNine() {
        XCTAssertEqual(ContentView.rightColumnTabs.count, 9)
    }

    func testRightColumnTabTitlesAreUniqueAndMatchExpectedOrder() {
        let titles = ContentView.rightColumnTabs.map(\.title)
        XCTAssertEqual(Set(titles).count, titles.count, "Tab titles must be unique")
        XCTAssertTrue(titles.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(titles, [
            "Inspector", "Color", "Mask & Keying", "Camera", "Mixer",
            "Audio Effects", "Subtitles", "Recording", "AI Automation",
        ])
    }

    func testRightColumnTabTitlesContainNoForbiddenFragments() {
        for title in ContentView.rightColumnTabs.map(\.title) {
            for fragment in PanelCopy.forbiddenFragments {
                XCTAssertFalse(title.contains(fragment),
                               "Tab title '\(title)' contains forbidden fragment '\(fragment)'")
            }
        }
    }

    func testPanelCopyContainsNoForbiddenFragments() {
        XCTAssertFalse(PanelCopy.allScannedCopy.isEmpty)
        for copy in PanelCopy.allScannedCopy {
            XCTAssertFalse(copy.isEmpty)
            for fragment in PanelCopy.forbiddenFragments {
                XCTAssertFalse(copy.contains(fragment),
                               "User-facing copy '\(copy)' contains forbidden fragment '\(fragment)'")
            }
        }
    }

    func testPreviewEmptyHintIsHonestFinishedCopy() {
        XCTAssertEqual(PanelCopy.previewEmptyHint, "Import media to start editing.")
    }

    func testInspectorEmptyCopyNamesNoStages() {
        XCTAssertTrue(PanelCopy.inspectorEmptyDetail.hasPrefix("Select a clip to see its properties here."))
        XCTAssertFalse(PanelCopy.inspectorEmptyDetail.contains("S3"))
        XCTAssertFalse(PanelCopy.inspectorEmptyDetail.contains("S4"))
        XCTAssertFalse(PanelCopy.inspectorEmptyCaption.contains("S3"))
        XCTAssertFalse(PanelCopy.inspectorEmptyCaption.contains("S4"))
    }

    func testForbiddenFragmentsListCoversEveryStage() {
        // Guard against the list itself going stale: every stage S0–S9 must be covered.
        for stage in (0...9).map({ "S\($0)" }) {
            XCTAssertTrue(PanelCopy.forbiddenFragments.contains(stage),
                          "Forbidden list must cover \(stage)")
        }
        for marker in ["stage", "wiring", "render path", "not ready", "coming soon", "placeholder", "TODO"] {
            XCTAssertTrue(PanelCopy.forbiddenFragments.contains(marker),
                          "Forbidden list must cover '\(marker)'")
        }
    }

    // MARK: - S10 addition: import formats (picker)

    func testImportableExtensionsIncludeAACAndStillImages() {
        let extensions = MediaLibraryPanelView.importableExtensions
        for required in ["aac", "png", "jpg", "jpeg", "heic"] {
            XCTAssertTrue(extensions.contains(required),
                          "Import panel must accept .\(required)")
        }
        // Previously supported formats must not regress.
        for required in ["mp4", "mov", "mkv", "mp3", "m4a", "wav"] {
            XCTAssertTrue(extensions.contains(required),
                          "Import panel must still accept .\(required)")
        }
    }

    func testEveryImportableExtensionResolvesToAUTType() {
        // A listed extension that UTType cannot resolve would be silently
        // dropped from the open panel, so every entry must resolve.
        for ext in MediaLibraryPanelView.importableExtensions {
            XCTAssertNotNil(UTType(filenameExtension: ext),
                            "No UTType for extension .\(ext)")
        }
    }

    // MARK: - S10 addition: library -> timeline insert

    func testInsertMediaItemAppendsClipToTimeline() {
        let timeline = TimelineViewModel()
        var item = MediaItem()
        item.name = "Clip A"
        item.durationSeconds = 5
        timeline.insertMediaItem(item)
        XCTAssertNil(timeline.lastError)
        XCTAssertEqual(timeline.document.mainStoryline.count, 1)
        let clip = timeline.document.mainStoryline[0]
        XCTAssertEqual(clip.mediaId, item.id)
        XCTAssertEqual(clip.name, "Clip A")
        XCTAssertEqual(clip.durationSeconds, 5, accuracy: 1e-9)
    }

    func testInsertMediaItemRejectsItemWithNoDuration() {
        // Still images get no duration from the prober today, so the insert
        // must fail loudly instead of adding a zero-length clip.
        let timeline = TimelineViewModel()
        var item = MediaItem()
        item.name = "Still"
        item.durationSeconds = nil
        timeline.insertMediaItem(item)
        XCTAssertEqual(timeline.document.mainStoryline.count, 0)
        XCTAssertNotNil(timeline.lastError)
        XCTAssertTrue(timeline.lastError?.contains("Still") ?? false)
    }

    func testLibraryDragPayloadRoundTripsThroughUUIDString() {
        // The library row drags its item ID as text; the timeline drop
        // parses it back. The contract is the UUID string itself.
        let item = MediaItem()
        XCTAssertEqual(UUID(uuidString: item.id.uuidString), item.id)
    }
}
