import CoreGraphics
import Foundation

/// A coarse brightness map of the screen, cheap enough to compare on every frame.
public struct ScreenGrid: Sendable, Equatable {
    public let columns: Int
    public let rows: Int
    public let values: [UInt8]

    /// A blinking text cursor touches a few samples; anything the model should see touches more.
    public static let noise = 4

    public init(columns: Int, rows: Int, values: [UInt8]) {
        precondition(values.count == columns * rows)
        self.columns = columns
        self.rows = rows
        self.values = values
    }

    /// Samples 32-bit BGRA pixels, as delivered by ScreenCaptureKit.
    public init(bgra base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, columns: Int = 240, rows: Int = 150) {
        var values = [UInt8](repeating: 0, count: columns * rows)
        for row in 0..<rows {
            let line = base + (row * 2 + 1) * height / (rows * 2) * bytesPerRow
            for column in 0..<columns {
                let pixel = (line + (column * 2 + 1) * width / (columns * 2) * 4).assumingMemoryBound(to: UInt8.self)
                values[row * columns + column] = UInt8((Int(pixel[0]) + Int(pixel[1]) * 2 + Int(pixel[2])) / 4)
            }
        }
        self.init(columns: columns, rows: rows, values: values)
    }

    /// How many samples differ, optionally only inside a region given as fractions of the screen.
    public func changes(from other: ScreenGrid, in region: CGRect? = nil) -> Int {
        guard columns == other.columns, rows == other.rows else { return .max }
        let area = (region ?? CGRect(x: 0, y: 0, width: 1, height: 1)).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !area.isNull, !area.isEmpty else { return 0 }
        let columnRange = min(Int(area.minX * Double(columns)), columns - 1)..<min(max(Int((area.maxX * Double(columns)).rounded(.up)), 1), columns)
        let rowRange = min(Int(area.minY * Double(rows)), rows - 1)..<min(max(Int((area.maxY * Double(rows)).rounded(.up)), 1), rows)
        var count = 0
        for row in rowRange {
            for index in (row * columns + columnRange.lowerBound)..<(row * columns + columnRange.upperBound) where abs(Int(values[index]) - Int(other.values[index])) > 12 { count += 1 }
        }
        return count
    }

    public func differs(from other: ScreenGrid, in region: CGRect? = nil) -> Bool { changes(from: other, in: region) > Self.noise }
}

/// Where the bar rests on a screen.
public enum BarDock: String, Sendable, Codable, CaseIterable, Identifiable {
    case topLeft, topCenter, topRight, bottomLeft, bottomCenter, bottomRight

    public var id: String { rawValue }
    public var isBottom: Bool { self == .bottomLeft || self == .bottomCenter || self == .bottomRight }
    public var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    public var isRight: Bool { self == .topRight || self == .bottomRight }

    public var title: String {
        switch self {
        case .topLeft: "Top Left"
        case .topCenter: "Top Center"
        case .topRight: "Top Right"
        case .bottomLeft: "Bottom Left"
        case .bottomCenter: "Bottom Center"
        case .bottomRight: "Bottom Right"
        }
    }

    /// The bar's frame in AppKit coordinates (origin at the bottom left), growing away from the edge it rests on.
    public func frame(for size: CGSize, in area: CGRect, margin: CGFloat = 12) -> CGRect {
        let x = isLeft ? area.minX + margin : isRight ? area.maxX - margin - size.width : area.midX - size.width / 2
        let y = isBottom ? area.minY + margin : area.maxY - margin - size.height
        return CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    public static func nearest(to point: CGPoint, size: CGSize, in area: CGRect) -> BarDock {
        func distance(_ dock: BarDock) -> CGFloat {
            let frame = dock.frame(for: size, in: area)
            return hypot(frame.midX - point.x, frame.midY - point.y)
        }
        return allCases.min { distance($0) < distance($1) }!
    }
}
