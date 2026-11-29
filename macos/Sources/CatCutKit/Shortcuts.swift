import AppKit
import Foundation

// MARK: - Keyboard shortcuts (S8, plan §1.0-3)
//
// Full shortcut system: I/O mark in/out, J/K/L shuttle playback, Cmd+B
// blade, plus Space, arrows, Q/W trims, M marker and the rest as
// sensible defaults; a customizable, rebindable table with conflict
// detection; persistence as Codable JSON in UserDefaults (or any
// ShortcutStore — tests use the in-memory one).
//
// Dispatch is headless: ShortcutManager + ShortcutDispatcher know
// nothing about NSEvent or SwiftUI. The only AppKit surface is
// ShortcutKey(event:) and ShortcutMonitor, a thin local-monitor shell
// around the dispatcher. TimelineViewModel owns the playback/mark
// state the dispatcher writes to (see the S8 wiring edit there).

// MARK: - Keys

/// One modifier key. Raw values are stable: they are persisted in JSON.
public enum ShortcutModifier: String, Codable, CaseIterable, Hashable {
    case command, control, option, shift

    public var symbol: String {
        switch self {
        case .command: return "⌘"
        case .control: return "⌃"
        case .option: return "⌥"
        case .shift: return "⇧"
        }
    }
}

/// One key combination: a key plus a set of modifiers.
///
/// `key` is either a single lowercased character ("i", "b", "q") or a
/// named key: "space", "leftArrow", "rightArrow", "upArrow",
/// "downArrow", "home", "end", "return", "delete", "escape", "tab",
/// "comma", "period".
public struct ShortcutKey: Codable, Equatable, Hashable {
    public var key: String
    public var modifiers: Set<ShortcutModifier>

    public init(key: String, modifiers: Set<ShortcutModifier> = []) {
        // Single-character keys are case-insensitive ("B" == "b");
        // named keys keep their camelCase form ("leftArrow") so the
        // display switch and the key-code table agree on the spelling.
        self.key = key.count == 1 ? key.lowercased() : key
        self.modifiers = modifiers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawKey = c.decodeOrDefault(String.self, forKey: .key, default: "")
        key = rawKey.count == 1 ? rawKey.lowercased() : rawKey
        modifiers = c.decodeOrDefault(Set<ShortcutModifier>.self, forKey: .modifiers, default: [])
    }

    /// Human-readable form, e.g. "⌘B", "J", "⇧←", "Space".
    public var displayString: String {
        let ordered: [ShortcutModifier] = [.control, .option, .shift, .command]
        let prefix = ordered.filter { modifiers.contains($0) }.map { $0.symbol }.joined()
        let label: String
        switch key {
        case "space": label = "Space"
        case "leftArrow": label = "←"
        case "rightArrow": label = "→"
        case "upArrow": label = "↑"
        case "downArrow": label = "↓"
        case "home": label = "Home"
        case "end": label = "End"
        case "return": label = "⏎"
        case "delete": label = "⌫"
        case "escape": label = "Esc"
        case "tab": label = "⇧Tab"
        case "comma": label = ","
        case "period": label = "."
        default: label = key.uppercased()
        }
        // Tab already carries its shift in the label; drop a duplicate.
        if key == "tab", modifiers.contains(.shift) {
            return prefix.replacingOccurrences(of: "⇧", with: "") + label
        }
        return prefix + label
    }

    /// macOS virtual key codes for the named (non-character) keys.
    private static let keyCodeNames: [UInt16: String] = [
        123: "leftArrow", 124: "rightArrow", 125: "downArrow", 126: "upArrow",
        115: "home", 119: "end", 49: "space", 36: "return",
        51: "delete", 53: "escape", 48: "tab", 43: "comma", 47: "period",
    ]

    /// Builds a ShortcutKey from a key-down event, or nil for keys this
    /// system does not bind (function keys, bare modifiers, dead keys).
    public init?(event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        var modifiers = Set<ShortcutModifier>()
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if let named = Self.keyCodeNames[event.keyCode] {
            self.init(key: named, modifiers: modifiers)
            return
        }
        guard let chars = event.charactersIgnoringModifiers?.lowercased(),
              chars.count == 1,
              let scalar = chars.unicodeScalars.first,
              !CharacterSet.controlCharacters.contains(scalar) else { return nil }
        self.init(key: chars, modifiers: modifiers)
    }
}

// MARK: - Actions

/// Every bindable editing action. Raw values are stable: persisted in JSON.
public enum ShortcutAction: String, Codable, CaseIterable {
    case markIn, markOut
    case playPause
    case blade
    case shuttleReverse, shuttleStop, shuttleForward
    case stepFrameBack, stepFrameForward
    case goToStart, goToEnd
    case rippleDelete
    case trimStart, trimEnd
    case addMarker
    case zoomTimelineIn, zoomTimelineOut
    case selectNextClip, selectPreviousClip

    public var displayName: String {
        switch self {
        case .markIn: return "Mark In (I)"
        case .markOut: return "Mark Out (O)"
        case .playPause: return "Play / Pause"
        case .blade: return "Blade (split at playhead)"
        case .shuttleReverse: return "Shuttle reverse (J)"
        case .shuttleStop: return "Shuttle stop (K)"
        case .shuttleForward: return "Shuttle forward (L)"
        case .stepFrameBack: return "Step one frame back"
        case .stepFrameForward: return "Step one frame forward"
        case .goToStart: return "Go to start"
        case .goToEnd: return "Go to end"
        case .rippleDelete: return "Ripple delete selection"
        case .trimStart: return "Trim start to playhead (Q)"
        case .trimEnd: return "Trim end to playhead (W)"
        case .addMarker: return "Add marker at playhead"
        case .zoomTimelineIn: return "Zoom timeline in"
        case .zoomTimelineOut: return "Zoom timeline out"
        case .selectNextClip: return "Select next clip"
        case .selectPreviousClip: return "Select previous clip"
        }
    }

    /// Factory default binding. Mirrors FCP/CapCut habits where they
    /// agree (I/O, J/K/L, ⌘B, Q/W, M, Space, arrows, Home/End).
    public var defaultKey: ShortcutKey {
        switch self {
        case .markIn: return ShortcutKey(key: "i")
        case .markOut: return ShortcutKey(key: "o")
        case .playPause: return ShortcutKey(key: "space")
        case .blade: return ShortcutKey(key: "b", modifiers: [.command])
        case .shuttleReverse: return ShortcutKey(key: "j")
        case .shuttleStop: return ShortcutKey(key: "k")
        case .shuttleForward: return ShortcutKey(key: "l")
        case .stepFrameBack: return ShortcutKey(key: "leftArrow")
        case .stepFrameForward: return ShortcutKey(key: "rightArrow")
        case .goToStart: return ShortcutKey(key: "home")
        case .goToEnd: return ShortcutKey(key: "end")
        case .rippleDelete: return ShortcutKey(key: "delete")
        case .trimStart: return ShortcutKey(key: "q")
        case .trimEnd: return ShortcutKey(key: "w")
        case .addMarker: return ShortcutKey(key: "m")
        case .zoomTimelineIn: return ShortcutKey(key: "=", modifiers: [.command])
        case .zoomTimelineOut: return ShortcutKey(key: "-", modifiers: [.command])
        case .selectNextClip: return ShortcutKey(key: "tab")
        case .selectPreviousClip: return ShortcutKey(key: "tab", modifiers: [.shift])
        }
    }
}

/// A rebind that would collide with another action's binding.
public struct ShortcutConflict: Equatable {
    public var action: ShortcutAction
    public var conflictingAction: ShortcutAction
    public var key: ShortcutKey

    public init(action: ShortcutAction, conflictingAction: ShortcutAction, key: ShortcutKey) {
        self.action = action
        self.conflictingAction = conflictingAction
        self.key = key
    }
}

public enum ShortcutError: Error, LocalizedError, Equatable {
    case unknownAction(String)
    case duplicateKey(ShortcutKey, ShortcutAction, ShortcutAction)
    case invalidJSON(String)

    public var errorDescription: String? {
        switch self {
        case .unknownAction(let raw):
            return "Unknown shortcut action “\(raw)”."
        case .duplicateKey(let key, let first, let second):
            return "Key \(key.displayString) is bound to both \(first.displayName) and \(second.displayName)."
        case .invalidJSON(let message):
            return "Invalid shortcut JSON: \(message)."
        }
    }
}

// MARK: - Persistence

/// Storage behind ShortcutManager. Production uses UserDefaults;
/// tests use the in-memory store. Nothing here touches the UI.
public protocol ShortcutStore: AnyObject {
    func load() -> Data?
    func save(_ data: Data)
    func clear()
}

/// UserDefaults-backed store. One key, one JSON blob.
public final class UserDefaultsShortcutStore: ShortcutStore {
    public static let key = "catcut.shortcuts.v1"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> Data? { defaults.data(forKey: Self.key) }
    public func save(_ data: Data) { defaults.set(data, forKey: Self.key) }
    public func clear() { defaults.removeObject(forKey: Self.key) }
}

/// In-memory store for tests (and for previews).
public final class InMemoryShortcutStore: ShortcutStore {
    public var data: Data? = nil
    public init() {}
    public func load() -> Data? { data }
    public func save(_ data: Data) { self.data = data }
    public func clear() { data = nil }
}

// MARK: - Manager

/// The rebindable shortcut table. Owns the bindings, conflict
/// detection and persistence; knows nothing about events or views.
public final class ShortcutManager {
    public private(set) var bindings: [ShortcutAction: ShortcutKey]
    private let store: ShortcutStore

    public init(store: ShortcutStore = UserDefaultsShortcutStore()) {
        self.store = store
        self.bindings = ShortcutManager.defaults
        if let data = store.load(),
           let loaded = try? ShortcutManager.decode(data) {
            self.bindings = loaded
        }
    }

    public static var defaults: [ShortcutAction: ShortcutKey] {
        Dictionary(uniqueKeysWithValues: ShortcutAction.allCases.map { ($0, $0.defaultKey) })
    }

    public func key(for action: ShortcutAction) -> ShortcutKey? {
        bindings[action]
    }

    public func action(for key: ShortcutKey) -> ShortcutAction? {
        bindings.first { $0.value == key }?.key
    }

    /// Rebinds `action` to `key`. If another action already uses the
    /// key, returns the conflict and leaves the table unchanged — pass
    /// `force: true` to steal the key (the other action becomes unbound).
    @discardableResult
    public func rebind(_ action: ShortcutAction, to key: ShortcutKey, force: Bool = false) -> ShortcutConflict? {
        var stolen: ShortcutConflict?
        if let other = bindings.first(where: { $0.key != action && $0.value == key })?.key {
            stolen = ShortcutConflict(action: action, conflictingAction: other, key: key)
            guard force else { return stolen }
            bindings.removeValue(forKey: other)
        }
        bindings[action] = key
        save()
        return stolen
    }

    /// Removes the binding for `action` (the action becomes unbound).
    public func unbind(_ action: ShortcutAction) {
        bindings.removeValue(forKey: action)
        save()
    }

    public func resetToDefaults() {
        bindings = Self.defaults
        save()
    }

    /// Encodes the table as sorted, deterministic JSON.
    public func exportJSON() throws -> Data {
        let raw: [String: ShortcutKey] = Dictionary(
            uniqueKeysWithValues: bindings.map { ($0.key.rawValue, $0.value) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(raw)
    }

    /// Decodes a table exported by `exportJSON` (or hand-written in the
    /// same shape). Unknown actions and duplicate keys are rejected.
    public static func decode(_ data: Data) throws -> [ShortcutAction: ShortcutKey] {
        let raw: [String: ShortcutKey]
        do {
            raw = try JSONDecoder().decode([String: ShortcutKey].self, from: data)
        } catch {
            throw ShortcutError.invalidJSON(error.localizedDescription)
        }
        var out: [ShortcutAction: ShortcutKey] = [:]
        for (name, key) in raw {
            guard let action = ShortcutAction(rawValue: name) else {
                throw ShortcutError.unknownAction(name)
            }
            if let other = out.first(where: { $0.value == key })?.key {
                throw ShortcutError.duplicateKey(key, other, action)
            }
            out[action] = key
        }
        return out
    }

    /// Replaces the whole table from JSON (validates first, then saves).
    public func importJSON(_ data: Data) throws {
        bindings = try Self.decode(data)
        save()
    }

    public func save() {
        guard let data = try? exportJSON() else { return }
        store.save(data)
    }
}

// MARK: - J/K/L shuttle (headless state machine)

/// Shuttle playback state. J steps the reverse rate −1 → −2 → −4 → −8
/// (pressing J while already reversing doubles the speed; pressing J
/// while forwarding flips to −1). L mirrors it forward. K stops.
/// Space toggles play/pause through the dispatcher, not here.
public struct ShuttleState: Equatable {
    /// Signed playback rate: 0 = stopped, 1 = normal forward.
    public var rate: Double = 0

    public init(rate: Double = 0) {
        self.rate = rate
    }

    public var isPlaying: Bool { rate != 0 }

    /// Applies one J/K/L press and returns the new rate.
    @discardableResult
    public mutating func press(_ action: ShortcutAction) -> Double {
        switch action {
        case .shuttleReverse:
            if rate > 0 { rate = -1 }
            else if rate == 0 { rate = -1 }
            else { rate = max(-8, rate * 2) }
        case .shuttleForward:
            if rate < 0 { rate = 1 }
            else if rate == 0 { rate = 1 }
            else { rate = min(8, rate * 2) }
        case .shuttleStop:
            rate = 0
        default:
            break
        }
        return rate
    }
}

// MARK: - Dispatcher (headless: action -> TimelineViewModel)

/// Turns shortcut actions into timeline edits. Holds the shuttle
/// state; the view model holds playhead / selection / marks.
public struct ShortcutDispatcher {
    public var manager: ShortcutManager
    public var shuttle = ShuttleState()

    public init(manager: ShortcutManager) {
        self.manager = manager
    }

    /// Looks the key up in the table and applies the action.
    /// Returns the action applied, or nil when the key is unbound.
    @discardableResult
    public mutating func dispatch(key: ShortcutKey, on viewModel: TimelineViewModel) -> ShortcutAction? {
        guard let action = manager.action(for: key) else { return nil }
        dispatch(action, on: viewModel)
        return action
    }

    /// Applies one action to the view model.
    public mutating func dispatch(_ action: ShortcutAction, on viewModel: TimelineViewModel) {
        switch action {
        case .markIn:
            viewModel.markIn()
        case .markOut:
            viewModel.markOut()
        case .playPause:
            viewModel.togglePlayPause()
            shuttle.rate = viewModel.isPlaying ? 1 : 0
        case .blade:
            viewModel.splitSelected()
        case .shuttleReverse, .shuttleForward, .shuttleStop:
            let rate = shuttle.press(action)
            viewModel.setShuttleRate(rate)
        case .stepFrameBack:
            viewModel.playheadSeconds = max(0, viewModel.playheadSeconds - 1 / max(1, viewModel.document.frameRate))
        case .stepFrameForward:
            viewModel.playheadSeconds = min(
                viewModel.document.durationSeconds,
                viewModel.playheadSeconds + 1 / max(1, viewModel.document.frameRate))
        case .goToStart:
            viewModel.playheadSeconds = 0
        case .goToEnd:
            viewModel.playheadSeconds = viewModel.document.durationSeconds
        case .rippleDelete:
            viewModel.rippleDeleteSelected()
        case .trimStart:
            viewModel.trimStartSelectedToPlayhead()
        case .trimEnd:
            viewModel.trimEndSelectedToPlayhead()
        case .addMarker:
            viewModel.addMarkerAtPlayhead()
        case .zoomTimelineIn:
            viewModel.pixelsPerSecond = min(120, viewModel.pixelsPerSecond * 1.25)
        case .zoomTimelineOut:
            viewModel.pixelsPerSecond = max(10, viewModel.pixelsPerSecond / 1.25)
        case .selectNextClip:
            selectClip(on: viewModel, direction: 1)
        case .selectPreviousClip:
            selectClip(on: viewModel, direction: -1)
        }
    }

    private func selectClip(on viewModel: TimelineViewModel, direction: Int) {
        let clips = viewModel.document.mainStoryline.sorted { $0.startSeconds < $1.startSeconds }
        guard !clips.isEmpty else { return }
        guard let current = viewModel.selectedClipID,
              let index = clips.firstIndex(where: { $0.id == current }) else {
            viewModel.selectClip(id: clips[0].id)
            return
        }
        let next = min(max(0, index + direction), clips.count - 1)
        viewModel.selectClip(id: clips[next].id)
    }
}

// MARK: - AppKit hook (thin shell around the dispatcher)

/// Installs a local key-down monitor that feeds the dispatcher. A
/// handled key is swallowed (returns nil) so it cannot also trigger a
/// focused button or insert text; every other key passes through.
public final class ShortcutMonitor {
    private var monitor: Any? = nil
    private var dispatcher: ShortcutDispatcher
    private weak var viewModel: TimelineViewModel?

    public init(manager: ShortcutManager, viewModel: TimelineViewModel) {
        self.dispatcher = ShortcutDispatcher(manager: manager)
        self.viewModel = viewModel
    }

    public func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let viewModel = self.viewModel else { return event }
            guard let key = ShortcutKey(event: event) else { return event }
            if self.dispatcher.dispatch(key: key, on: viewModel) != nil {
                return nil
            }
            return event
        }
    }

    public func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
