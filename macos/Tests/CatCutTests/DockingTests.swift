import XCTest
@testable import CatCutKit

@MainActor
final class DockingTests: XCTestCase {
    private func freshManager() -> DockingManager {
        DockingManager(userDefaults: UserDefaults(suiteName: "CatCutTests-\(UUID().uuidString)")!)
    }

    func testInitialStateAllDocked() {
        let manager = freshManager()
        for panel in PanelID.allCases {
            XCTAssertTrue(manager.isDocked(panel), "\(panel) should start docked")
        }
        XCTAssertEqual(manager.state.activePreset, "edit")
    }

    func testFloatAndDock() {
        let manager = freshManager()
        manager.float(.preview)
        XCTAssertFalse(manager.isDocked(.preview))
        XCTAssertTrue(manager.isDocked(.timeline), "Floating one panel must not affect the others")
        manager.dock(.preview)
        XCTAssertTrue(manager.isDocked(.preview))
    }

    func testToggleFloatRoundTrips() {
        let manager = freshManager()
        manager.toggleFloat(.timeline)
        XCTAssertFalse(manager.isDocked(.timeline))
        manager.toggleFloat(.timeline)
        XCTAssertTrue(manager.isDocked(.timeline))
    }

    func testFloatStoresExplicitFrame() {
        let manager = freshManager()
        let frame = CGRect(x: 50, y: 60, width: 800, height: 500)
        manager.float(.inspector, frame: frame)
        XCTAssertEqual(manager.state.panels[.inspector]?.frame.cgRect, frame)
    }

    func testEditPresetDocksEverything() {
        let manager = freshManager()
        manager.float(.preview)
        manager.float(.timeline)
        manager.applyPreset(.edit, screens: [CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        for panel in PanelID.allCases {
            XCTAssertTrue(manager.isDocked(panel))
        }
        XCTAssertEqual(manager.state.activePreset, "edit")
        XCTAssertFalse(manager.state.dualScreenDegraded)
    }

    func testDualScreenPresetTwoScreens() {
        let manager = freshManager()
        // Big screen + long bottom screen (user's setup).
        let big = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let bottom = CGRect(x: 2560, y: 0, width: 1920, height: 1080)
        manager.applyPreset(.dualScreen, screens: [bottom, big])

        XCTAssertEqual(manager.state.activePreset, "dualScreen")
        XCTAssertFalse(manager.state.dualScreenDegraded)
        // Preview floats on the big screen.
        XCTAssertFalse(manager.isDocked(.preview))
        XCTAssertEqual(manager.state.panels[.preview]?.frame.cgRect,
                       CGRect(x: 24, y: 24, width: 2512, height: 1392))
        // Timeline floats on the second screen, bottom-anchored, 300pt tall.
        XCTAssertFalse(manager.isDocked(.timeline))
        XCTAssertEqual(manager.state.panels[.timeline]?.frame.cgRect,
                       CGRect(x: 2584, y: 24, width: 1872, height: 300))
        // Media library + inspector stay docked in the main window...
        XCTAssertTrue(manager.isDocked(.mediaLibrary))
        XCTAssertTrue(manager.isDocked(.inspector))
        // ...which sits on the second screen above the timeline.
        XCTAssertEqual(manager.state.mainWindowFrame?.cgRect,
                       CGRect(x: 2584, y: 336, width: 1872, height: 720))
    }

    func testDualScreenPresetOneScreenDegradesToEdit() {
        let manager = freshManager()
        manager.applyPreset(.dualScreen, screens: [CGRect(x: 0, y: 0, width: 1440, height: 900)])
        XCTAssertTrue(manager.state.dualScreenDegraded)
        for panel in PanelID.allCases {
            XCTAssertTrue(manager.isDocked(panel), "\(panel) should stay docked with one screen")
        }
    }

    func testWorkspaceSaveAndRestore() {
        let defaults = UserDefaults(suiteName: "CatCutTests-\(UUID().uuidString)")!
        let manager = DockingManager(userDefaults: defaults)
        manager.float(.preview, frame: CGRect(x: 10, y: 20, width: 700, height: 450))
        manager.saveWorkspace()

        let restored = DockingManager(userDefaults: defaults)
        XCTAssertFalse(restored.isDocked(.preview))
        XCTAssertEqual(restored.state.panels[.preview]?.frame.cgRect,
                       CGRect(x: 10, y: 20, width: 700, height: 450))
        XCTAssertTrue(restored.isDocked(.timeline))
    }

    func testWorkspaceStateJSONRoundTrip() throws {
        var state = WorkspaceState.default()
        state.panels[.preview] = PanelState(docked: false, frame: CodableRect(x: 1, y: 2, width: 3, height: 4))
        state.activePreset = "dualScreen"
        state.mainWindowFrame = CodableRect(x: 5, y: 6, width: 7, height: 8)
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(WorkspaceState.self, from: data)
        XCTAssertEqual(decoded, state)
    }
}
