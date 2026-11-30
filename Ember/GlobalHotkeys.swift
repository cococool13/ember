import Carbon.HIToolbox
import Combine
import Foundation

/// Global keyboard shortcuts registered through Carbon so Ember requires zero
/// Accessibility permissions.
enum EmberHotkeyAction: String, CaseIterable, Identifiable, Sendable {
    case togglePause
    case toggleDarkroom
    case toggleNightNow
    case peekTrueColor
    case warmer
    case cooler

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .togglePause:
            return "Pause / Resume 1 hour"
        case .toggleDarkroom:
            return "Toggle Darkroom (Pure Red)"
        case .toggleNightNow:
            return "Start / End Night Light"
        case .peekTrueColor:
            return "Hold to Peek True Color"
        case .warmer:
            return "Warmer (-200 K)"
        case .cooler:
            return "Cooler (+200 K)"
        }
    }

    var shortcutLabel: String {
        switch self {
        case .togglePause:
            return "⌃⌥P"
        case .toggleDarkroom:
            return "⌃⌥D"
        case .toggleNightNow:
            return "⌃⌥N"
        case .peekTrueColor:
            return "⌃⌥L"
        case .warmer:
            return "⌃⌥["
        case .cooler:
            return "⌃⌥]"
        }
    }

    /// Carbon virtual key code.
    var keyCode: UInt32 {
        switch self {
        case .togglePause:
            return 35 // P
        case .toggleDarkroom:
            return 2 // D
        case .toggleNightNow:
            return 45 // N
        case .peekTrueColor:
            return 37 // L
        case .warmer:
            return 33 // [
        case .cooler:
            return 30 // ]
        }
    }

    var modifiers: UInt32 {
        UInt32(controlKey | optionKey)
    }

    fileprivate var hotKeyID: UInt32 {
        switch self {
        case .togglePause: return 1
        case .toggleDarkroom: return 2
        case .toggleNightNow: return 3
        case .peekTrueColor: return 4
        case .warmer: return 5
        case .cooler: return 6
        }
    }

    fileprivate static func from(hotKeyID: UInt32) -> EmberHotkeyAction? {
        allCases.first { $0.hotKeyID == hotKeyID }
    }
}

/// Manages system-wide Carbon hotkeys for Ember, including press-and-hold
/// true-color peek via both `kEventHotKeyPressed` and `kEventHotKeyReleased`.
@MainActor
final class GlobalHotkeys: ObservableObject {
    /// Four-character signature `"EMBR"` for Carbon `EventHotKeyID`.
    fileprivate nonisolated static let signature: OSType = 0x454D_4252

    private enum Keys {
        static let enabled = "globalHotkeysEnabled"
    }

    /// Boxed Carbon handles so `deinit` can unregister without crossing actor isolation.
    private final class CarbonHandles: @unchecked Sendable {
        var eventHandler: EventHandlerRef?
        var hotKeys: [EmberHotkeyAction: EventHotKeyRef] = [:]

        func unregisterAll() {
            for ref in hotKeys.values {
                UnregisterEventHotKey(ref)
            }
            hotKeys.removeAll()
            if let eventHandler {
                RemoveEventHandler(eventHandler)
                self.eventHandler = nil
            }
        }
    }

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Keys.enabled)
            guard started, !AppModel.isRunningTests else { return }
            if enabled {
                registerAll()
            } else {
                unregisterAll()
            }
        }
    }

    var onAction: ((EmberHotkeyAction) -> Void)?
    var onPeekChanged: ((Bool) -> Void)?

    private let defaults: UserDefaults
    private let handles = CarbonHandles()
    private var started = false
    private var isPeeking = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
    }

    deinit {
        handles.unregisterAll()
    }

    func start() {
        guard !AppModel.isRunningTests else { return }
        started = true
        guard enabled else { return }
        registerAll()
    }

    func stop() {
        started = false
        unregisterAll()
    }

    private func registerAll() {
        guard !AppModel.isRunningTests, handles.eventHandler == nil else { return }

        var eventTypes = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            ),
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyReleased)
            ),
        ]

        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            globalHotKeyEventCallback,
            eventTypes.count,
            &eventTypes,
            userData,
            &handlerRef
        )
        guard installStatus == noErr, let handlerRef else {
            return
        }
        handles.eventHandler = handlerRef

        for action in EmberHotkeyAction.allCases {
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.hotKeyID)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                action.keyCode,
                action.modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                handles.hotKeys[action] = ref
            }
        }
    }

    private func unregisterAll() {
        handles.unregisterAll()
        if isPeeking {
            isPeeking = false
            onPeekChanged?(false)
        }
    }

    fileprivate func handleHotKeyEvent(id: UInt32, kind: UInt32) {
        guard enabled, let action = EmberHotkeyAction.from(hotKeyID: id) else {
            return
        }

        if action == .peekTrueColor {
            if kind == UInt32(kEventHotKeyPressed) {
                if !isPeeking {
                    isPeeking = true
                    onPeekChanged?(true)
                }
            } else if kind == UInt32(kEventHotKeyReleased), isPeeking {
                isPeeking = false
                onPeekChanged?(false)
            }
            return
        }

        if kind == UInt32(kEventHotKeyPressed) {
            onAction?(action)
        }
    }
}

private func globalHotKeyEventCallback(
    _: EventHandlerCallRef?,
    _ eventRef: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let eventRef, let userData else {
        return OSStatus(eventNotHandledErr)
    }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        eventRef,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == GlobalHotkeys.signature else {
        return OSStatus(eventNotHandledErr)
    }

    let kind = GetEventKind(eventRef)
    let id = hotKeyID.id
    let instance = Unmanaged<GlobalHotkeys>.fromOpaque(userData).takeUnretainedValue()
    Task { @MainActor [weak instance] in
        instance?.handleHotKeyEvent(id: id, kind: kind)
    }
    return noErr
}
