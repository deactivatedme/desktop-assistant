import CoreGraphics
import Foundation

public enum CoordinateSpace: String, Sendable, Codable, CaseIterable {
    case pixels
    /// 0–1000 on both axes, which Gemini models use natively.
    case normalized1000
}

/// Maps model coordinates to global display points (origin at the top left of the main display).
public struct ScreenGeometry: Sendable, Equatable {
    public let display: CGRect
    public let imageSize: CGSize

    public init(display: CGRect, imageSize: CGSize) {
        self.display = display
        self.imageSize = imageSize
    }

    /// Fits a display into a pixel budget without distorting or enlarging it.
    public static func fittedSize(for display: CGSize, scale: CGFloat, maxLongEdge: CGFloat) -> CGSize {
        let native = CGSize(width: display.width * scale, height: display.height * scale)
        let ratio = min(1, maxLongEdge / max(native.width, native.height))
        return CGSize(width: (native.width * ratio).rounded(), height: (native.height * ratio).rounded())
    }

    public func globalPoint(_ point: CGPoint, in space: CoordinateSpace) throws -> CGPoint {
        let extent = space == .pixels ? imageSize : CGSize(width: 1000, height: 1000)
        guard point.x.isFinite, point.y.isFinite, point.x >= 0, point.y >= 0, point.x <= extent.width, point.y <= extent.height else {
            throw ActionError("(\(Int(point.x.isFinite ? point.x : -1)), \(Int(point.y.isFinite ? point.y : -1))) is outside the \(Int(extent.width))×\(Int(extent.height)) screenshot.")
        }
        // The far edge belongs to the neighbouring display (or nothing), so stay one point inside.
        return CGPoint(
            x: display.minX + min(point.x / extent.width * display.width, display.width - 1),
            y: display.minY + min(point.y / extent.height * display.height, display.height - 1)
        )
    }

    public func globalRect(_ rect: CGRect, in space: CoordinateSpace) throws -> CGRect {
        let a = try globalPoint(rect.origin, in: space)
        let b = try globalPoint(CGPoint(x: rect.maxX, y: rect.maxY), in: space)
        return CGRect(x: a.x, y: a.y, width: max(b.x - a.x, 1), height: max(b.y - a.y, 1))
    }

    public func modelPoint(_ global: CGPoint, in space: CoordinateSpace) -> CGPoint {
        let extent = space == .pixels ? imageSize : CGSize(width: 1000, height: 1000)
        return CGPoint(
            x: ((global.x - display.minX) / display.width * extent.width).rounded(),
            y: ((global.y - display.minY) / display.height * extent.height).rounded()
        )
    }
}

public struct Screenshot: Sendable {
    public let jpeg: Data
    public let geometry: ScreenGeometry

    public init(jpeg: Data, geometry: ScreenGeometry) {
        self.jpeg = jpeg
        self.geometry = geometry
    }
}
