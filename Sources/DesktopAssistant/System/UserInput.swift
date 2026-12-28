import AppKit
import Carbon.HIToolbox

/// Notices what the person at the computer does, ignoring the assistant's own events. Deliberate clicks and keystrokes
/// are reported separately from moving and scrolling.
@MainActor
final class UserInputMonitor {
    var onInput: @MainActor () -> Void = {}
    var onMove: @MainActor () -> Void = {}
    var onEscape: @MainActor () -> Void = {}
    /// Esc while typing in the bar only leaves the bar.
    var onEscapeInBar: @MainActor () -> Void = {}
    private var monitors: [Any] = []

    func start() {
        guard monitors.isEmpty else { return }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .mouseMoved, .scrollWheel]) { [weak self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != InputDriver.tag else { return }
            let isMove = event.type == .mouseMoved || event.type == .scrollWheel
            let isEscape = event.type == .keyDown && Int(event.keyCode) == kVK_Escape
            MainActor.assumeIsolated {
                if isMove { self?.onMove() } else if isEscape { self?.onEscape() } else { self?.onInput() }
            }
        }
        // Global monitors don't see keys typed into the assistant's own bar.
        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard Int(event.keyCode) == kVK_Escape else { return event }
            MainActor.assumeIsolated { self?.onEscapeInBar() }
            return nil
        }
        monitors = [global, local].compactMap { $0 }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }
}

/// System-wide shortcuts that work in every app and need no permission.
@MainActor
final class HotKeys {
    enum Key: UInt32, CaseIterable {
        case panel = 1, talk, stop

        var code: Int {
            switch self {
            case .panel: kVK_Space
            case .talk: kVK_ANSI_V
            case .stop: kVK_Escape
            }
        }

        var label: String {
            switch self {
            case .panel: "⌃⌥Space"
            case .talk: "⌃⌥V"
            case .stop: "⌃⌥Esc"
            }
        }
    }

    private var references: [EventHotKeyRef?] = []
    private let handler: (Key, _ pressed: Bool) -> Void
    /// Shortcuts another app already owns.
    private(set) var unavailable: [Key] = []

    init(handler: @escaping (Key, Bool) -> Void) {
        self.handler = handler
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated {
                if let key = Key(rawValue: id.id) { Unmanaged<HotKeys>.fromOpaque(context!).takeUnretainedValue().handler(key, pressed) }
            }
            return noErr
        }, types.count, &types, Unmanaged.passUnretained(self).toOpaque(), nil)
        for key in Key.allCases {
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(key.code), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x4441_5354, id: key.rawValue), GetApplicationEventTarget(), 0, &reference)
            if status == noErr { references.append(reference) } else { unavailable.append(key) }
        }
    }
}
