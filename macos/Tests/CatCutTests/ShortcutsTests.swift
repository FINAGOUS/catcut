import XCTest
@testable import CatCutKit

// MARK: - Shortcuts tests (S8, plan §1.0-3)
//
// Headless only: manager / shuttle / dispatcher against a
// TimelineViewModel. No NSEvent is synthesized (the monitor is a
// thin AppKit shell); key parsing from events is covered by
// constructing ShortcutKey values directly.

final class ShortcutsTests: XCTestCase {

    // MARK: Defaults

    func testDefaultsCoverEveryActionWithUniqueKeys() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        XCTAssertEqual(manager.bindings.count, ShortcutAction.allCases.count)
        XCTAssertEqual(manager.bindings.count, 19)
        let keys = Set(manager.bindings.values)
        XCTAssertEqual(keys.count, 19, "two actions must never share a default key")
    }

    func testDefaultBindingsMatchPlan() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        XCTAssertEqual(manager.key(for: .markIn), ShortcutKey(key: "i"))
        XCTAssertEqual(manager.key(for: .markOut), ShortcutKey(key: "o"))
        XCTAssertEqual(manager.key(for: .playPause), ShortcutKey(key: "space"))
        XCTAssertEqual(manager.key(for: .blade), ShortcutKey(key: "b", modifiers: [.command]))
        XCTAssertEqual(manager.key(for: .shuttleReverse), ShortcutKey(key: "j"))
        XCTAssertEqual(manager.key(for: .shuttleStop), ShortcutKey(key: "k"))
        XCTAssertEqual(manager.key(for: .shuttleForward), ShortcutKey(key: "l"))
        XCTAssertEqual(manager.key(for: .trimStart), ShortcutKey(key: "q"))
        XCTAssertEqual(manager.key(for: .trimEnd), ShortcutKey(key: "w"))
        XCTAssertEqual(manager.key(for: .addMarker), ShortcutKey(key: "m"))
        XCTAssertEqual(manager.key(for: .stepFrameBack), ShortcutKey(key: "leftArrow"))
        XCTAssertEqual(manager.key(for: .stepFrameForward), ShortcutKey(key: "rightArrow"))
    }

    func testDisplayStrings() {
        XCTAssertEqual(ShortcutKey(key: "b", modifiers: [.command]).displayString, "⌘B")
        XCTAssertEqual(ShortcutKey(key: "space").displayString, "Space")
        XCTAssertEqual(ShortcutKey(key: "leftArrow").displayString, "←")
        XCTAssertEqual(ShortcutKey(key: "j").displayString, "J")
        XCTAssertEqual(ShortcutKey(key: "=", modifiers: [.command]).displayString, "⌘=")
    }

    func testReverseLookup() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        XCTAssertEqual(manager.action(for: ShortcutKey(key: "i")), .markIn)
        XCTAssertEqual(manager.action(for: ShortcutKey(key: "b", modifiers: [.command])), .blade)
        XCTAssertNil(manager.action(for: ShortcutKey(key: "z")))
    }

    // MARK: Rebind + conflicts

    func testRebindConflictIsReportedAndTableUnchanged() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        let conflict = manager.rebind(.blade, to: ShortcutKey(key: "j"))
        XCTAssertNotNil(conflict)
        XCTAssertEqual(conflict?.conflictingAction, .shuttleReverse)
        XCTAssertEqual(conflict?.action, .blade)
        // Table untouched by a refused rebind.
        XCTAssertEqual(manager.key(for: .blade), ShortcutKey(key: "b", modifiers: [.command]))
        XCTAssertEqual(manager.key(for: .shuttleReverse), ShortcutKey(key: "j"))
    }

    func testForceRebindStealsKeyAndUnbindsOther() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        let conflict = manager.rebind(.blade, to: ShortcutKey(key: "j"), force: true)
        XCTAssertNotNil(conflict)
        XCTAssertEqual(manager.key(for: .blade), ShortcutKey(key: "j"))
        XCTAssertNil(manager.key(for: .shuttleReverse))
        XCTAssertEqual(manager.action(for: ShortcutKey(key: "j")), .blade)
    }

    func testUnbindAndReset() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        manager.unbind(.addMarker)
        XCTAssertNil(manager.key(for: .addMarker))
        XCTAssertNil(manager.action(for: ShortcutKey(key: "m")))
        manager.resetToDefaults()
        XCTAssertEqual(manager.key(for: .addMarker), ShortcutKey(key: "m"))
        XCTAssertEqual(manager.bindings.count, 19)
    }

    // MARK: Persistence

    func testPersistenceRoundTripThroughStore() throws {
        let store = InMemoryShortcutStore()
        let first = ShortcutManager(store: store)
        _ = first.rebind(.markIn, to: ShortcutKey(key: "x"), force: true)
        XCTAssertEqual(first.key(for: .markIn), ShortcutKey(key: "x"))
        // A fresh manager on the same store loads the saved table.
        let second = ShortcutManager(store: store)
        XCTAssertEqual(second.key(for: .markIn), ShortcutKey(key: "x"))
        XCTAssertEqual(second.key(for: .blade), ShortcutKey(key: "b", modifiers: [.command]))
    }

    func testExportImportJSONRoundTrip() throws {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        _ = manager.rebind(.markIn, to: ShortcutKey(key: "x"), force: true)
        let data = try manager.exportJSON()
        let other = ShortcutManager(store: InMemoryShortcutStore())
        try other.importJSON(data)
        XCTAssertEqual(other.bindings, manager.bindings)
        XCTAssertEqual(other.key(for: .markIn), ShortcutKey(key: "x"))
    }

    func testImportRejectsUnknownActionAndDuplicateKeys() {
        let manager = ShortcutManager(store: InMemoryShortcutStore())
        let unknown = #"{"noSuchAction": {"key": "z", "modifiers": []}}"#.data(using: .utf8)!
        XCTAssertThrowsError(try manager.importJSON(unknown)) { error in
            XCTAssertEqual(error as? ShortcutError, .unknownAction("noSuchAction"))
        }
        let duplicate = #"{"markIn": {"key": "i", "modifiers": []}, "markOut": {"key": "i", "modifiers": []}}"#.data(using: .utf8)!
        XCTAssertThrowsError(try manager.importJSON(duplicate)) { error in
            guard case .duplicateKey = error as? ShortcutError else {
                return XCTFail("expected duplicateKey, got \(error)")
            }
        }
        // A rejected import leaves the table untouched.
        XCTAssertEqual(manager.key(for: .markIn), ShortcutKey(key: "i"))
    }

    // MARK: J/K/L shuttle

    func testShuttleForwardDoublesToEight() {
        var shuttle = ShuttleState()
        XCTAssertEqual(shuttle.press(.shuttleForward), 1)
        XCTAssertEqual(shuttle.press(.shuttleForward), 2)
        XCTAssertEqual(shuttle.press(.shuttleForward), 4)
        XCTAssertEqual(shuttle.press(.shuttleForward), 8)
        XCTAssertEqual(shuttle.press(.shuttleForward), 8, "rate clamps at 8x")
        XCTAssertTrue(shuttle.isPlaying)
    }

    func testShuttleReverseDoublesToMinusEight() {
        var shuttle = ShuttleState()
        XCTAssertEqual(shuttle.press(.shuttleReverse), -1)
        XCTAssertEqual(shuttle.press(.shuttleReverse), -2)
        XCTAssertEqual(shuttle.press(.shuttleReverse), -4)
        XCTAssertEqual(shuttle.press(.shuttleReverse), -8)
        XCTAssertEqual(shuttle.press(.shuttleReverse), -8, "rate clamps at -8x")
    }

    func testShuttleDirectionFlipAndStop() {
        var shuttle = ShuttleState(rate: 4)
        XCTAssertEqual(shuttle.press(.shuttleReverse), -1, "J while forwarding flips to -1x, not -8x")
        XCTAssertEqual(shuttle.press(.shuttleForward), 1, "L while reversing flips to 1x, not 8x")
        XCTAssertEqual(shuttle.press(.shuttleStop), 0)
        XCTAssertFalse(shuttle.isPlaying)
        XCTAssertEqual(shuttle.press(.shuttleStop), 0)
    }

    // MARK: Dispatcher on a real view model

    private func twoClipViewModel() throws -> TimelineViewModel {
        var document = TimelineDocument()
        document.frameRate = 30
        try document.appendMain(makeClip(name: "A", duration: 2, mediaId: UUID()))
        try document.appendMain(makeClip(name: "B", duration: 2, mediaId: UUID()))
        let viewModel = TimelineViewModel(document: document)
        viewModel.shortcutManager.resetToDefaults()
        return viewModel
    }

    func testDispatchMarkInOutAndSwap() throws {
        let viewModel = try twoClipViewModel()
        var dispatcher = ShortcutDispatcher(manager: viewModel.shortcutManager)
        viewModel.playheadSeconds = 1.0
        XCTAssertEqual(dispatcher.dispatch(key: ShortcutKey(key: "i"), on: viewModel), .markIn)
        XCTAssertEqual(viewModel.markInSeconds, 1.0)
        viewModel.playheadSeconds = 3.0
        XCTAssertEqual(dispatcher.dispatch(key: ShortcutKey(key: "o"), on: viewModel), .markOut)
        XCTAssertEqual(viewModel.markOutSeconds, 3.0)
        XCTAssertEqual(viewModel.markRange?.start, 1.0)
        XCTAssertEqual(viewModel.markRange?.end, 3.0)
        // Out before in swaps so in <= out always holds.
        viewModel.playheadSeconds = 0.5
        _ = dispatcher.dispatch(key: ShortcutKey(key: "o"), on: viewModel)
        XCTAssertEqual(viewModel.markInSeconds, 0.5)
        XCTAssertEqual(viewModel.markOutSeconds, 1.0)
        XCTAssertNil(dispatcher.dispatch(key: ShortcutKey(key: "z"), on: viewModel))
    }

    func testDispatchBladeSplitsAtPlayhead() throws {
        let viewModel = try twoClipViewModel()
        var dispatcher = ShortcutDispatcher(manager: viewModel.shortcutManager)
        viewModel.selectClip(id: viewModel.document.mainStoryline[0].id)
        viewModel.playheadSeconds = 1.0
        XCTAssertEqual(dispatcher.dispatch(key: ShortcutKey(key: "b", modifiers: [.command]), on: viewModel), .blade)
        XCTAssertNil(viewModel.lastError)
        XCTAssertEqual(viewModel.document.mainStoryline.count, 3)
        XCTAssertEqual(viewModel.document.mainStoryline[1].startSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(viewModel.document.mainStoryline[1].durationSeconds, 1.0, accuracy: 1e-9)
    }

    func testDispatchFrameStepAndGoTo() throws {
        let viewModel = try twoClipViewModel()
        var dispatcher = ShortcutDispatcher(manager: viewModel.shortcutManager)
        viewModel.playheadSeconds = 1.0
        _ = dispatcher.dispatch(key: ShortcutKey(key: "rightArrow"), on: viewModel)
        XCTAssertEqual(viewModel.playheadSeconds, 1.0 + 1.0 / 30.0, accuracy: 1e-9)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "leftArrow"), on: viewModel)
        XCTAssertEqual(viewModel.playheadSeconds, 1.0, accuracy: 1e-9)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "end"), on: viewModel)
        XCTAssertEqual(viewModel.playheadSeconds, 4.0, accuracy: 1e-9)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "home"), on: viewModel)
        XCTAssertEqual(viewModel.playheadSeconds, 0.0, accuracy: 1e-9)
        // Step back clamps at 0.
        _ = dispatcher.dispatch(key: ShortcutKey(key: "leftArrow"), on: viewModel)
        XCTAssertEqual(viewModel.playheadSeconds, 0.0, accuracy: 1e-9)
    }

    func testDispatchPlayPauseAndShuttle() throws {
        let viewModel = try twoClipViewModel()
        var dispatcher = ShortcutDispatcher(manager: viewModel.shortcutManager)
        XCTAssertFalse(viewModel.isPlaying)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "space"), on: viewModel)
        XCTAssertTrue(viewModel.isPlaying)
        XCTAssertEqual(viewModel.playbackRate, 1.0, accuracy: 1e-9)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "space"), on: viewModel)
        XCTAssertFalse(viewModel.isPlaying)
        XCTAssertEqual(viewModel.playbackRate, 0.0, accuracy: 1e-9)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "l"), on: viewModel)
        XCTAssertEqual(viewModel.playbackRate, 1.0, accuracy: 1e-9)
        XCTAssertTrue(viewModel.isPlaying)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "l"), on: viewModel)
        XCTAssertEqual(viewModel.playbackRate, 2.0, accuracy: 1e-9)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "k"), on: viewModel)
        XCTAssertEqual(viewModel.playbackRate, 0.0, accuracy: 1e-9)
        XCTAssertFalse(viewModel.isPlaying)
    }

    func testDispatchMarkerTrimZoomAndClipSelection() throws {
        let viewModel = try twoClipViewModel()
        var dispatcher = ShortcutDispatcher(manager: viewModel.shortcutManager)
        viewModel.playheadSeconds = 1.5
        _ = dispatcher.dispatch(key: ShortcutKey(key: "m"), on: viewModel)
        XCTAssertEqual(viewModel.document.markers.count, 1)
        XCTAssertEqual(viewModel.document.markers[0].timeSeconds, 1.5, accuracy: 1e-9)
        XCTAssertEqual(viewModel.pixelsPerSecond, 40.0, accuracy: 1e-9)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "=", modifiers: [.command]), on: viewModel)
        XCTAssertEqual(viewModel.pixelsPerSecond, 50.0, accuracy: 1e-9)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "-", modifiers: [.command]), on: viewModel)
        XCTAssertEqual(viewModel.pixelsPerSecond, 40.0, accuracy: 1e-9)
        // Tab walks the selection forward through the main storyline.
        let first = viewModel.document.mainStoryline[0].id
        let second = viewModel.document.mainStoryline[1].id
        _ = dispatcher.dispatch(key: ShortcutKey(key: "tab"), on: viewModel)
        XCTAssertEqual(viewModel.selectedClipID, first)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "tab"), on: viewModel)
        XCTAssertEqual(viewModel.selectedClipID, second)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "tab", modifiers: [.shift]), on: viewModel)
        XCTAssertEqual(viewModel.selectedClipID, first)
    }

    func testDispatchRippleDelete() throws {
        let viewModel = try twoClipViewModel()
        var dispatcher = ShortcutDispatcher(manager: viewModel.shortcutManager)
        viewModel.selectClip(id: viewModel.document.mainStoryline[0].id)
        _ = dispatcher.dispatch(key: ShortcutKey(key: "delete"), on: viewModel)
        XCTAssertNil(viewModel.lastError)
        XCTAssertEqual(viewModel.document.mainStoryline.count, 1)
        XCTAssertEqual(viewModel.document.mainStoryline[0].name, "B")
        XCTAssertEqual(viewModel.document.mainStoryline[0].startSeconds, 0.0, accuracy: 1e-9)
    }
}
