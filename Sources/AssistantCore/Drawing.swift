import CoreGraphics
import Foundation

public enum Ink: String, Sendable, CaseIterable { case green, red, yellow, blue, orange, purple, white }

/// Something the assistant draws over the screen for the user. It never touches the app underneath.
public struct Drawing: Sendable, Equatable {
    public enum Shape: Sendable, Equatable {
        case ellipse(CGRect)
        case rectangle(CGRect)
        case highlight(CGRect)
        case arrow(CGPoint, CGPoint)
        case path([CGPoint])
        case text(String, CGPoint)
    }

    public var shape: Shape
    public var ink: Ink

    public init(_ shape: Shape, ink: Ink = .green) {
        self.shape = shape
        self.ink = ink
    }
}

/// One call of the `draw` tool.
public struct Sketch: Sendable, Equatable {
    public var clearsFirst: Bool
    public var drawings: [Drawing]
    /// Set when the drawing completes the request, so no further step is needed.
    public var finalMessage: String?

    public init(clearsFirst: Bool = false, drawings: [Drawing], finalMessage: String? = nil) {
        self.clearsFirst = clearsFirst
        self.drawings = drawings
        self.finalMessage = finalMessage
    }

    init(json: JSONValue) throws {
        let shapes = json["shapes"]?.arrayValue ?? []
        guard shapes.count <= 100 else { throw ActionError("Draw at most 100 shapes at a time.") }
        clearsFirst = json["clear"]?.boolValue ?? false
        drawings = try shapes.flatMap(Drawing.parse)
        finalMessage = json["final_message"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        guard clearsFirst || !drawings.isEmpty || finalMessage != nil else { throw ActionError("draw needs shapes, or clear: true.") }
    }
}

extension Drawing {
    /// The shapes in one `draw` call, in the coordinates they were given.
    public static func shapes(from json: JSONValue) throws -> [Drawing] { try Sketch(json: json).drawings }

    static func parse(_ json: JSONValue) throws -> [Drawing] {
        let type = json["type"]?.stringValue ?? ""
        let ink = json["color"]?.stringValue.flatMap { Ink(rawValue: $0.lowercased()) } ?? .green
        func number(_ key: String) throws -> Double {
            guard let value = json[key]?.doubleValue, value.isFinite else { throw ActionError("\(type) needs a numeric \(key).") }
            return value
        }
        func rect() throws -> CGRect {
            let rect = CGRect(x: try number("x"), y: try number("y"), width: try number("width"), height: try number("height"))
            guard rect.width > 0, rect.height > 0 else { throw ActionError("\(type) needs a positive width and height.") }
            return rect
        }
        switch type {
        case "circle":
            let radius = try number("radius")
            guard radius > 0 else { throw ActionError("circle needs a positive radius.") }
            return [Drawing(.ellipse(CGRect(x: try number("x") - radius, y: try number("y") - radius, width: radius * 2, height: radius * 2)), ink: ink)]
        case "ellipse": return [Drawing(.ellipse(try rect()), ink: ink)]
        case "rectangle": return [Drawing(.rectangle(try rect()), ink: ink)]
        case "highlight": return [Drawing(.highlight(try rect()), ink: ink)]
        case "arrow": return [Drawing(.arrow(CGPoint(x: try number("x"), y: try number("y")), CGPoint(x: try number("x2"), y: try number("y2"))), ink: ink)]
        case "path":
            let points = (json["points"]?.arrayValue ?? []).compactMap { point in
                point["x"]?.doubleValue.flatMap { x in point["y"]?.doubleValue.map { CGPoint(x: x, y: $0) } }
            }
            guard points.count >= 2 else { throw ActionError("path needs at least two {x, y} points.") }
            return [Drawing(.path(points), ink: ink)]
        case "text":
            guard let text = json["text"]?.stringValue, !text.isEmpty, text.count <= 200 else { throw ActionError("text needs 1 to 200 characters.") }
            return [Drawing(.text(text, CGPoint(x: try number("x"), y: try number("y"))), ink: ink)]
        case "chess":
            let board = ChessBoard(frame: try rect(), isFlipped: json["orientation"]?.stringValue == "black")
            func names(_ key: String) -> [String] { json[key]?.arrayValue?.compactMap(\.stringValue) ?? [] }
            let circles = try names("circles").map { Drawing(.ellipse(try board.square($0).insetBy(dx: board.frame.width / 200, dy: board.frame.height / 200)), ink: ink) }
            let highlights = try names("highlights").map { Drawing(.highlight(try board.square($0)), ink: ink) }
            let arrows = try names("arrows").map { move -> Drawing in
                let (from, to) = try board.move(move)
                return Drawing(.arrow(from, to), ink: ink)
            }
            guard !(circles + highlights + arrows).isEmpty else { throw ActionError("chess needs circles, highlights or arrows.") }
            return highlights + circles + arrows
        default: throw ActionError("Unknown shape \"\(type)\".")
        }
    }

    /// Converts model coordinates to global display points. Shapes may run past the edge of the screen.
    func resolved(in geometry: ScreenGeometry, space: CoordinateSpace) -> Drawing {
        let extent = space == .pixels ? geometry.imageSize : CGSize(width: 1000, height: 1000)
        let scale = CGSize(width: geometry.display.width / extent.width, height: geometry.display.height / extent.height)
        func map(_ point: CGPoint) -> CGPoint { CGPoint(x: geometry.display.minX + point.x * scale.width, y: geometry.display.minY + point.y * scale.height) }
        func map(_ rect: CGRect) -> CGRect { CGRect(origin: map(rect.origin), size: CGSize(width: rect.width * scale.width, height: rect.height * scale.height)) }
        let mapped: Shape = switch shape {
        case .ellipse(let rect): .ellipse(map(rect))
        case .rectangle(let rect): .rectangle(map(rect))
        case .highlight(let rect): .highlight(map(rect))
        case .arrow(let from, let to): .arrow(map(from), map(to))
        case .path(let points): .path(points.map(map))
        case .text(let text, let point): .text(text, map(point))
        }
        return Drawing(mapped, ink: ink)
    }
}

/// Turns square names into places, so the model only has to find the board's edges once.
struct ChessBoard {
    let frame: CGRect
    /// True when Black is at the bottom.
    let isFlipped: Bool

    func square(_ name: String) throws -> CGRect {
        let characters = Array(name.lowercased().utf8)
        guard characters.count == 2, (97...104).contains(characters[0]), (49...56).contains(characters[1]) else {
            throw ActionError("\"\(name)\" is not a square. Use names from a1 to h8.")
        }
        let file = Int(characters[0]) - 97, rank = Int(characters[1]) - 49
        let column = isFlipped ? 7 - file : file, row = isFlipped ? rank : 7 - rank
        let size = CGSize(width: frame.width / 8, height: frame.height / 8)
        return CGRect(x: frame.minX + CGFloat(column) * size.width, y: frame.minY + CGFloat(row) * size.height, width: size.width, height: size.height)
    }

    /// "e2e4" or "e2-e4".
    func move(_ text: String) throws -> (CGPoint, CGPoint) {
        let squares = text.filter { $0.isLetter || $0.isNumber }
        guard squares.count >= 4 else { throw ActionError("\"\(text)\" is not a move. Use the form e2e4.") }
        let from = try square(String(squares.prefix(2))), to = try square(String(squares.dropFirst(2).prefix(2)))
        return (CGPoint(x: from.midX, y: from.midY), CGPoint(x: to.midX, y: to.midY))
    }
}

public enum PointerMotion {
    /// Travel time in seconds. `speed` runs from 0 (easy to follow) to 1 (instant).
    public static func duration(distance: Double, speed: Double) -> TimeInterval {
        let speed = min(max(speed, 0), 1)
        guard speed < 0.99, distance > 1 else { return 0 }
        return min(0.025 + distance / (700 * pow(16, speed)), 0.9)
    }

    /// A gentle arc, which reads as a hand movement rather than a jump.
    public static func control(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let dx = end.x - start.x, dy = end.y - start.y, distance = hypot(dx, dy)
        guard distance > 1 else { return end }
        let bend = min(distance * 0.08, 36) * (dx >= 0 ? -1 : 1)
        return CGPoint(x: (start.x + end.x) / 2 - dy / distance * bend, y: (start.y + end.y) / 2 + dx / distance * bend)
    }
}
