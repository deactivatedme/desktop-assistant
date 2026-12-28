import AppKit
import AssistantCore
import Carbon.HIToolbox

/// Posts mouse and keyboard events. Every event is tagged so the app can tell its own input from the user's.
///
/// macOS has one real pointer, and apps only accept clicks from it. The assistant's visible cursor glides separately;
/// the real pointer is borrowed for the instant of a click, drag or scroll and then put back.
struct InputDriver: Sendable {
    static let tag: Int64 = 0x4465_736B
    let stage: PointerStage

    // A private source keeps modifier keys the user is holding out of the assistant's events, and zero suppression
    // keeps the user's own mouse from freezing after each one.
    private var source: CGEventSource? {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        return source
    }

    // MARK: Mouse

    static var realPointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func pause(_ milliseconds: Int) async throws { try await Task.sleep(for: .milliseconds(milliseconds), tolerance: .zero) }

    private func borrow(at point: CGPoint) async -> CGPoint {
        let home = Self.realPointer
        mouse(.mouseMoved, at: point, button: .left)
        // Apps need a moment to notice what is under the pointer before it is pressed.
        try? await pause(12)
        return home
    }

    /// Leaves the pointer alone if the user has moved it in the meantime.
    private func giveBack(_ home: CGPoint, from point: CGPoint) {
        let now = Self.realPointer
        if hypot(now.x - point.x, now.y - point.y) < 8 { mouse(.mouseMoved, at: home, button: .left) }
    }

    /// Hovering needs the real pointer to stay, so this is the one action that keeps it.
    func hover(at point: CGPoint) async throws {
        try await stage.glide(to: point)
        mouse(.mouseMoved, at: point, button: .left)
    }

    func click(at point: CGPoint, button: MouseButton, count: Int, modifiers: Set<KeyModifier>) async throws {
        try await stage.glide(to: point)
        let home = await borrow(at: point)
        defer { giveBack(home, from: point) }
        await stage.press()
        let (down, up, code) = button.events
        for click in 1...max(count, 1) {
            try Task.checkCancellation()
            mouse(down, at: point, button: code, click: click, modifiers: modifiers)
            // The release is unconditional: a cancelled click must not leave the button down.
            try? await pause(18)
            mouse(up, at: point, button: code, click: click, modifiers: modifiers)
            try? await pause(click < count ? 40 : 12)
        }
    }

    func drag(along path: [CGPoint], button: MouseButton, modifiers: Set<KeyModifier>) async throws {
        guard let first = path.first else { return }
        try await stage.glide(to: first)
        let home = await borrow(at: first)
        let (down, up, code) = button.events
        let dragged: CGEventType = button == .left ? .leftMouseDragged : button == .right ? .rightMouseDragged : .otherMouseDragged
        mouse(down, at: first, button: code, modifiers: modifiers)
        var position = first
        defer {
            mouse(up, at: position, button: code, modifiers: modifiers)
            giveBack(home, from: position)
        }
        try await pause(60)
        // At least a few steps, or apps read the drag as a click.
        let speed = await stage.speed
        for target in path.dropFirst() {
            let start = position, distance = hypot(target.x - start.x, target.y - start.y)
            let steps = max(path.count > 8 ? 1 : 6, Int((max(PointerMotion.duration(distance: distance, speed: min(speed, 0.85)), distance / 9000) / 0.008).rounded()))
            for step in 1...steps {
                let t = Double(step) / Double(steps)
                position = CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
                mouse(dragged, at: position, button: code, modifiers: modifiers)
                await stage.place(at: position)
                try await pause(8)
            }
        }
        try await pause(60)
    }

    func scroll(at point: CGPoint?, dx: Double, dy: Double, modifiers: Set<KeyModifier>) async throws {
        let place: CGPoint
        if let point { place = point } else { place = await stage.location }
        try await stage.glide(to: place)
        let home = await borrow(at: place)
        defer { giveBack(home, from: place) }
        let steps = min(max(5, Int((max(abs(dx), abs(dy)) / 110).rounded(.up))), 150)
        var sent = CGPoint.zero
        for step in 1...steps {
            // Ease in and out, and carry rounding over so the total distance is exact.
            let t = Double(step) / Double(steps), eased = t * t * (3 - 2 * t)
            let next = CGPoint(x: (dx * eased).rounded(), y: (dy * eased).rounded())
            // Wheel deltas are positive when content moves down or right, the opposite of the action's meaning.
            let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(sent.y - next.y), wheel2: Int32(sent.x - next.x), wheel3: 0)
            event?.flags = modifiers.eventFlags
            event?.location = place
            post(event)
            sent = next
            try await pause(8)
        }
        try await pause(15)
    }

    private func mouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, click: Int = 1, modifiers: Set<KeyModifier> = []) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(click))
        event?.flags = modifiers.eventFlags
        post(event)
    }

    // MARK: Keyboard

    func type(_ text: String) async throws {
        for character in text.replacingOccurrences(of: "\r\n", with: "\n") {
            try Task.checkCancellation()
            switch character {
            case "\n", "\r": tap(CGKeyCode(kVK_Return))
            case "\t": tap(CGKeyCode(kVK_Tab))
            default:
                let units = Array(String(character).utf16)
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                    event?.flags = []
                    event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    post(event)
                }
            }
            // Apps drop characters that arrive faster than their event loop can take them.
            try await pause(1)
        }
    }

    func press(_ chord: KeyChord, repeats: Int) async throws {
        var code: CGKeyCode?
        if let key = chord.key {
            code = Self.namedKeys[key]
            if code == nil { code = await Self.keyCode(typing: key) }
            guard code != nil else { throw ActionError("“\(key)” is not a key on this keyboard.") }
        }
        for _ in 0..<repeats {
            try Task.checkCancellation()
            let modifiers = chord.modifiers.sorted()
            var flags: CGEventFlags = []
            for modifier in modifiers {
                flags.insert(modifier.eventFlag)
                key(modifier.keyCode, down: true, flags: flags)
            }
            if let code { tap(code, flags: flags) }
            for modifier in modifiers.reversed() {
                flags.remove(modifier.eventFlag)
                key(modifier.keyCode, down: false, flags: flags)
            }
            try await pause(repeats > 1 ? 18 : 8)
        }
    }

    private func tap(_ code: CGKeyCode, flags: CGEventFlags = []) {
        key(code, down: true, flags: flags)
        key(code, down: false, flags: flags)
    }

    private func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        event?.flags = flags
        post(event)
    }

    private func post(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: Self.tag)
        event?.post(tap: .cghidEventTap)
    }

    private static let namedKeys: [String: CGKeyCode] = [
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forward_delete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126, "capslock": 57,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]

    /// Finds the physical key that types a character on the current layout, so shortcuts work on non-US keyboards.
    @MainActor private static func keyCode(typing character: String) -> CGKeyCode? {
        guard let input = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buffer in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            for code in UInt16(0)..<128 {
                var dead: UInt32 = 0, length = 0, characters = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &length, &characters)
                if status == noErr, length > 0, String(utf16CodeUnits: characters, count: length) == character { return code }
            }
            return nil
        }
    }
}

private extension MouseButton {
    var events: (down: CGEventType, up: CGEventType, code: CGMouseButton) {
        switch self {
        case .left: (.leftMouseDown, .leftMouseUp, .left)
        case .right: (.rightMouseDown, .rightMouseUp, .right)
        case .middle: (.otherMouseDown, .otherMouseUp, .center)
        }
    }
}

private extension KeyModifier {
    var eventFlag: CGEventFlags {
        switch self {
        case .control: .maskControl
        case .option: .maskAlternate
        case .shift: .maskShift
        case .command: .maskCommand
        case .function: .maskSecondaryFn
        }
    }

    var keyCode: CGKeyCode {
        switch self {
        case .control: 59
        case .option: 58
        case .shift: 56
        case .command: 55
        case .function: 63
        }
    }
}

private extension Set<KeyModifier> {
    var eventFlags: CGEventFlags { reduce(into: []) { $0.insert($1.eventFlag) } }
}
