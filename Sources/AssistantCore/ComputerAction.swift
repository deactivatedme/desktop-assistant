import CoreGraphics
import Foundation

public enum MouseButton: String, Sendable { case left, right, middle }

public enum WindowCommand: String, Sendable, CaseIterable {
    case fullscreen
    case exitFullscreen = "exit_fullscreen"
    case fill
    case minimize
}

public enum KeyModifier: String, Sendable, CaseIterable, Comparable {
    case control, option, shift, command, function

    public static func < (a: Self, b: Self) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }

    public var symbol: String {
        switch self {
        case .control: "⌃"
        case .option: "⌥"
        case .shift: "⇧"
        case .command: "⌘"
        case .function: "fn "
        }
    }

    init?(name: String) {
        switch name.lowercased() {
        case "cmd", "command", "meta", "super", "win", "super_l", "super_r", "meta_l", "meta_r", "⌘": self = .command
        case "ctrl", "control", "control_l", "control_r", "⌃": self = .control
        case "alt", "option", "opt", "alt_l", "alt_r", "⌥": self = .option
        case "shift", "shift_l", "shift_r", "⇧": self = .shift
        case "fn", "function": self = .function
        default: return nil
        }
    }
}

public struct KeyChord: Sendable, Equatable {
    public var modifiers: Set<KeyModifier>
    /// Canonical lowercase key name such as "return", "left", "f5" or a single character. Nil for a bare modifier.
    public var key: String?

    public init(modifiers: Set<KeyModifier> = [], key: String?) {
        self.modifiers = modifiers
        self.key = key
    }

    /// Accepts `["CMD", "L"]`, `["cmd+l"]` and xdotool-style `"super+shift+Return"`.
    public init?(names: [String]) {
        var modifiers: Set<KeyModifier> = []
        var key: String?
        for name in names.flatMap(Self.split) {
            if let modifier = KeyModifier(name: name) {
                modifiers.insert(modifier)
            } else if key == nil {
                key = Self.canonical(name)
            } else {
                return nil
            }
        }
        guard key != nil || !modifiers.isEmpty else { return nil }
        self.init(modifiers: modifiers, key: key)
    }

    private static func split(_ text: String) -> [String] {
        if text == "+" || text == " " { return [text == " " ? "space" : "+"] }
        var parts = text.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if text.hasSuffix("++") { parts.append("+") }
        return parts
    }

    private static let aliases: [String: String] = [
        "enter": "return", "kp_enter": "return", "\n": "return", "esc": "escape", "del": "delete", "backspace": "delete",
        "back_space": "delete", "forwarddelete": "forward_delete", "arrowleft": "left", "arrowright": "right",
        "arrowup": "up", "arrowdown": "down", "left_arrow": "left", "right_arrow": "right", "up_arrow": "up",
        "down_arrow": "down", "page_up": "pageup", "pgup": "pageup", "prior": "pageup", "page_down": "pagedown",
        "pgdn": "pagedown", "next": "pagedown", "spacebar": "space", "minus": "-", "equal": "=", "plus": "+",
        "comma": ",", "period": ".", "slash": "/", "backslash": "\\", "semicolon": ";", "apostrophe": "'",
        "grave": "`", "bracketleft": "[", "bracketright": "]",
    ]

    private static func canonical(_ name: String) -> String {
        let lower = name.lowercased()
        return aliases[lower] ?? lower
    }

    public var description: String {
        let name = key.map { $0.count == 1 ? $0.uppercased() : $0.capitalized } ?? ""
        return modifiers.sorted().map(\.symbol).joined() + name
    }
}

/// Every coordinate is in the pixel space of the screenshot most recently sent to the model.
public enum ComputerAction: Sendable, Equatable {
    case screenshot
    case zoom(CGRect)
    case click(CGPoint?, button: MouseButton, count: Int, modifiers: Set<KeyModifier>)
    case move(CGPoint)
    case drag([CGPoint], button: MouseButton = .left, modifiers: Set<KeyModifier>)
    /// Pixel deltas; positive `dy` reveals content further down the page.
    case scroll(CGPoint?, dx: Double, dy: Double, modifiers: Set<KeyModifier>)
    case type(String)
    case key(KeyChord, repeats: Int)
    /// Returns as soon as the screen, or one region of it, changes and settles. The number is the longest to watch, in seconds.
    case watch(CGRect?, limit: Double)
    case cursorPosition
    case openApp(String)
    case openURL(URL)
    case window(WindowCommand)

    public var changesScreen: Bool {
        switch self {
        case .screenshot, .zoom, .cursorPosition, .watch: false
        default: true
        }
    }

    public var point: CGPoint? {
        switch self {
        case .click(let point, _, _, _), .scroll(let point, _, _, _): point
        case .move(let point): point
        case .drag(let path, _, _): path.last
        default: nil
        }
    }

    public var summary: String {
        switch self {
        case .screenshot: "Looking at the screen"
        case .zoom: "Zooming in to read detail"
        case .click(_, let button, let count, let modifiers):
            modifiers.sorted().map(\.symbol).joined()
                + (count == 3 ? "Triple-click" : count == 2 ? "Double-click" : button == .right ? "Right-click" : button == .middle ? "Middle-click" : "Click")
        case .move: "Move pointer"
        case .drag(let path, _, _): path.count > 8 ? "Draw" : "Drag"
        case .scroll(_, let dx, let dy, _): abs(dx) > abs(dy) ? (dx > 0 ? "Scroll right" : "Scroll left") : (dy >= 0 ? "Scroll down" : "Scroll up")
        case .type(let text): "Type “\(text.count > 60 ? text.prefix(57) + "…" : text[...])”"
        case .key(let chord, let repeats): "Press \(chord.description)" + (repeats > 1 ? " ×\(repeats)" : "")
        case .watch: "Watching the screen"
        case .cursorPosition: "Check pointer position"
        case .openApp(let name): "Open \(name)"
        case .openURL(let url): "Go to \(url.host() ?? url.absoluteString)"
        case .window(.fullscreen): "Enter full screen"
        case .window(.exitFullscreen): "Exit full screen"
        case .window(.fill): "Fill the screen"
        case .window(.minimize): "Minimize window"
        }
    }
}

public struct ActionError: Error, Equatable, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

extension ComputerAction {
    static let maxTypedCharacters = 10_000

    /// Parses one entry of the `computer` function tool's `actions` array.
    public init(functionJSON json: JSONValue) throws {
        guard let type = json["type"]?.stringValue else { throw ActionError("Each action needs a string \"type\".") }
        let modifiers = try Self.modifiers(json["modifiers"])
        switch type {
        case "screenshot": self = .screenshot
        case "click", "double_click", "triple_click", "right_click":
            guard let button = type == "right_click" ? .right : MouseButton(rawValue: json["button"]?.stringValue ?? "left") else {
                throw ActionError("button must be left, right or middle.")
            }
            let count = type == "double_click" ? 2 : type == "triple_click" ? 3 : 1
            self = .click(try Self.requiredPoint(json, type), button: button, count: count, modifiers: modifiers)
        case "move": self = .move(try Self.requiredPoint(json, type))
        case "drag":
            let path = try (json["path"]?.arrayValue ?? []).map { try Self.requiredPoint($0, "drag path entry") }
            guard path.count >= 2 else { throw ActionError("drag needs a path of at least two {x, y} points.") }
            guard let button = MouseButton(rawValue: json["button"]?.stringValue ?? "left") else { throw ActionError("button must be left, right or middle.") }
            self = .drag(path, button: button, modifiers: modifiers)
        case "trace_circle":
            let center = try Self.requiredPoint(json, type)
            guard let radius = json["radius"]?.doubleValue, radius.isFinite, radius > 0 else { throw ActionError("trace_circle needs a positive radius.") }
            self = .drag((0...48).map { step in
                let angle = Double(step) / 48 * 2 * .pi - .pi / 2
                return CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
            }, modifiers: modifiers)
        case "scroll":
            let dx = json["scroll_x"]?.doubleValue ?? 0, dy = json["scroll_y"]?.doubleValue ?? 0
            guard dx != 0 || dy != 0 else { throw ActionError("scroll needs a non-zero scroll_x or scroll_y.") }
            self = .scroll(Self.optionalPoint(json), dx: dx, dy: dy, modifiers: modifiers)
        case "type": self = try Self.typing(json["text"]?.stringValue)
        case "keypress":
            let names = json["keys"]?.arrayValue?.compactMap(\.stringValue) ?? json["keys"]?.stringValue.map { [$0] } ?? []
            guard let chord = KeyChord(names: names) else { throw ActionError("keypress needs \"keys\" with at most one non-modifier key, for example [\"CMD\", \"L\"].") }
            self = .key(chord, repeats: min(max(json["repeat"]?.intValue ?? 1, 1), 100))
        case "watch", "wait": self = .watch(Self.optionalRect(json), limit: Self.watchLimit(json["seconds"]))
        case "zoom":
            guard let rect = Self.optionalRect(json) else { throw ActionError("zoom needs x, y, width and height.") }
            self = .zoom(rect)
        case "open_app":
            guard let app = json["app"]?.stringValue, !app.isEmpty else { throw ActionError("open_app needs \"app\".") }
            self = .openApp(app)
        case "open_url": self = .openURL(try Self.webURL(json["url"]?.stringValue))
        case "window":
            guard let command = json["command"]?.stringValue.flatMap(WindowCommand.init) else {
                throw ActionError("window needs command: \(WindowCommand.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            self = .window(command)
        default: throw ActionError("Unknown action type \"\(type)\".")
        }
    }

    /// Parses one member call of Anthropic's `computer_toolset_20260801`.
    public init(claudeMember name: String, input: JSONValue) throws {
        func point(_ key: String = "coordinate") throws -> CGPoint? {
            guard let value = input[key] else { return nil }
            guard let pair = value.arrayValue?.compactMap(\.doubleValue), pair.count == 2 else { throw ActionError("\(key) must be [x, y].") }
            return CGPoint(x: pair[0], y: pair[1])
        }
        func required(_ key: String = "coordinate") throws -> CGPoint {
            guard let value = try point(key) else { throw ActionError("\(name) needs \(key).") }
            return value
        }
        let held = ["key", "type"].contains(name) ? [] : try Self.modifiers(input["text"])
        switch name {
        case "screenshot": self = .screenshot
        case "zoom":
            guard let region = input["region"]?.arrayValue?.compactMap(\.doubleValue), region.count == 4, region[2] > region[0], region[3] > region[1] else {
                throw ActionError("zoom needs region [x0, y0, x1, y1].")
            }
            self = .zoom(CGRect(x: region[0], y: region[1], width: region[2] - region[0], height: region[3] - region[1]))
        case "left_click": self = .click(try point(), button: .left, count: 1, modifiers: held)
        case "right_click": self = .click(try point(), button: .right, count: 1, modifiers: held)
        case "middle_click": self = .click(try point(), button: .middle, count: 1, modifiers: held)
        case "double_click": self = .click(try point(), button: .left, count: 2, modifiers: held)
        case "triple_click": self = .click(try point(), button: .left, count: 3, modifiers: held)
        case "left_click_drag": self = .drag([try required("start_coordinate"), try required()], modifiers: held)
        case "mouse_move": self = .move(try required())
        case "cursor_position": self = .cursorPosition
        case "scroll":
            let amount = (input["scroll_amount"]?.doubleValue ?? 3) * 40
            let delta: (Double, Double)
            switch input["scroll_direction"]?.stringValue {
            case "up": delta = (0, -amount)
            case "down": delta = (0, amount)
            case "left": delta = (-amount, 0)
            case "right": delta = (amount, 0)
            default: throw ActionError("scroll_direction must be up, down, left or right.")
            }
            self = .scroll(try point(), dx: delta.0, dy: delta.1, modifiers: held)
        case "type": self = try Self.typing(input["text"]?.stringValue)
        case "key":
            guard let text = input["text"]?.stringValue, let chord = KeyChord(names: [text]) else { throw ActionError("key needs one key or a +-joined combination.") }
            self = .key(chord, repeats: min(max(input["repeat"]?.intValue ?? 1, 1), 100))
        case "wait": self = .watch(nil, limit: Self.watchLimit(input["duration"]))
        default: throw ActionError("\(name) is not supported by this app.")
        }
    }

    private static func typing(_ text: String?) throws -> ComputerAction {
        guard let text, !text.isEmpty else { throw ActionError("type needs non-empty text.") }
        guard text.count <= maxTypedCharacters else { throw ActionError("Type at most \(maxTypedCharacters) characters at a time.") }
        return .type(text)
    }

    /// Only web addresses: other schemes can launch arbitrary apps or read local files.
    static func webURL(_ text: String?) throws -> URL {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = URL(string: text.contains("://") ? text : "https://" + text),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil, url.user() == nil else {
            throw ActionError("open_url only accepts http or https addresses.")
        }
        return url
    }

    private static func modifiers(_ value: JSONValue?) throws -> Set<KeyModifier> {
        let names = value?.arrayValue?.compactMap(\.stringValue) ?? value?.stringValue?.split(separator: "+").map(String.init) ?? []
        return Set(try names.filter { !$0.isEmpty }.map {
            guard let modifier = KeyModifier(name: $0) else { throw ActionError("\"\($0)\" is not a modifier key.") }
            return modifier
        })
    }

    private static func watchLimit(_ value: JSONValue?) -> Double { min(max(value?.doubleValue ?? 10, 1), 120) }

    private static func optionalRect(_ json: JSONValue) -> CGRect? {
        guard let point = optionalPoint(json), let width = json["width"]?.doubleValue, let height = json["height"]?.doubleValue, width > 0, height > 0 else { return nil }
        return CGRect(x: point.x, y: point.y, width: width, height: height)
    }

    private static func optionalPoint(_ json: JSONValue) -> CGPoint? {
        guard let x = json["x"]?.doubleValue, let y = json["y"]?.doubleValue else { return nil }
        return CGPoint(x: x, y: y)
    }

    private static func requiredPoint(_ json: JSONValue, _ what: String) throws -> CGPoint {
        guard let point = optionalPoint(json) else { throw ActionError("\(what) needs numeric x and y.") }
        return point
    }
}
