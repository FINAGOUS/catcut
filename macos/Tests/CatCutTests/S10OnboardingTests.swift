import XCTest
@testable import CatCutKit

/// S10 onboarding + shortcuts + floating-window tests. Pure state,
/// copy and geometry checks — no window — so they run on CI.
@MainActor
final class S10OnboardingTests: XCTestCase {

    // MARK: - Onboarding flag

    func testOnboardingFlagDefaultsToIncomplete() {
        let defaults = UserDefaults(suiteName: "S10OnboardingTests-\(UUID().uuidString)")!
        XCTAssertFalse(OnboardingState.isCompleted(defaults: defaults))
    }

    func testOnboardingFlagRoundTrips() {
        let defaults = UserDefaults(suiteName: "S10OnboardingTests-\(UUID().uuidString)")!
        OnboardingState.markCompleted(defaults: defaults)
        XCTAssertTrue(OnboardingState.isCompleted(defaults: defaults))
        OnboardingState.reset(defaults: defaults)
        XCTAssertFalse(OnboardingState.isCompleted(defaults: defaults))
    }

    func testOnboardingCopyHasFourPages() {
        XCTAssertEqual(OnboardingCopy.pages.count, 4)
        for page in OnboardingCopy.pages {
            XCTAssertFalse(page.title.isEmpty)
            XCTAssertFalse(page.body.isEmpty)
        }
    }

    func testOnboardingCopyContainsNoForbiddenFragments() {
        XCTAssertFalse(OnboardingCopy.allText.isEmpty)
        for text in OnboardingCopy.allText {
            for fragment in PanelCopy.forbiddenFragments {
                XCTAssertFalse(text.contains(fragment),
                               "Onboarding copy '\(text)' contains forbidden fragment '\(fragment)'")
            }
        }
    }

    // MARK: - Shortcuts overlay

    func testShortcutsListCoversEveryActionExactlyOnce() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        let groups = ShortcutsOverlayData.groups(manager: manager)
        XCTAssertEqual(groups.count, 3)
        let names = groups.flatMap { $0.rows.map { $0.name } }
        XCTAssertEqual(names.count, ShortcutAction.allCases.count,
                       "Every action must appear exactly once")
        XCTAssertEqual(Set(names).count, names.count, "No action may appear twice")
        XCTAssertFalse(names.contains { $0.isEmpty })
    }

    func testShortcutsListShowsBoundKeys() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        let groups = ShortcutsOverlayData.groups(manager: manager)
        let blade = groups.flatMap { $0.rows }.first { $0.name == "Blade" }
        XCTAssertEqual(blade?.key, ShortcutKey(key: "b", modifiers: [.command]).displayString)
    }

    func testShortcutsListReflectsRebinds() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        let newKey = ShortcutKey(key: "x", modifiers: [.command])
        XCTAssertNil(manager.rebind(.blade, to: newKey))
        let blade = ShortcutsOverlayData.groups(manager: manager)
            .flatMap { $0.rows }.first { $0.name == "Blade" }
        XCTAssertEqual(blade?.key, newKey.displayString)
    }

    func testShortcutsCopyContainsNoForbiddenFragments() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        for group in ShortcutsOverlayData.groups(manager: manager) {
            for fragment in PanelCopy.forbiddenFragments {
                XCTAssertFalse(group.title.contains(fragment))
                for row in group.rows {
                    XCTAssertFalse(row.name.contains(fragment),
                                   "Shortcut '\(row.name)' contains forbidden fragment '\(fragment)'")
                }
            }
        }
    }

    // MARK: - Floating windows (fix 4)

    func testFloatingFrameSanitizesTinyFrames() {
        let rect = DockingManager.sanitizedFloatingFrame(CGRect(x: 0, y: 0, width: 10, height: 10))
        XCTAssertGreaterThanOrEqual(rect.width, DockingManager.floatingMinSize.width)
        XCTAssertGreaterThanOrEqual(rect.height, DockingManager.floatingMinSize.height)
    }

    func testFloatingFrameSanitizesZeroSize() {
        let rect = DockingManager.sanitizedFloatingFrame(.zero)
        XCTAssertEqual(rect.width, DockingManager.floatingMinSize.width, accuracy: 1e-9)
        XCTAssertEqual(rect.height, DockingManager.floatingMinSize.height, accuracy: 1e-9)
    }

    func testFloatingFrameKeepsNormalFrames() {
        // No screen in CI (NSScreen.main is nil) means no repositioning:
        // a normal frame passes through unchanged.
        let rect = DockingManager.sanitizedFloatingFrame(CGRect(x: 100, y: 100, width: 640, height: 400))
        XCTAssertEqual(rect, CGRect(x: 100, y: 100, width: 640, height: 400))
    }
}
