import CoreGraphics
import Testing
@testable import AssistantCore

struct ScreenTests {
    private func grid(_ edit: (inout [UInt8]) -> Void = { _ in }) -> ScreenGrid {
        var values = [UInt8](repeating: 100, count: 40 * 30)
        edit(&values)
        return ScreenGrid(columns: 40, rows: 30, values: values)
    }

    @Test func ignoresABlinkingCaretButNoticesAMovedPiece() {
        let still = grid()
        #expect(!grid { for row in 5..<8 { $0[row * 40 + 3] = 0 } }.differs(from: still))
        #expect(grid { for row in 5..<9 { for column in 10..<14 { $0[row * 40 + column] = 200 } } }.differs(from: still))
        #expect(!grid { for index in $0.indices { $0[index] = 108 } }.differs(from: still))
    }

    @Test func watchesOnlyTheRequestedRegion() {
        let changed = grid { for row in 0..<4 { for column in 0..<4 { $0[row * 40 + column] = 255 } } }
        #expect(changed.differs(from: grid(), in: CGRect(x: 0, y: 0, width: 0.2, height: 0.2)))
        #expect(!changed.differs(from: grid(), in: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)))
        #expect(changed.changes(from: grid(), in: CGRect(x: 2, y: 2, width: 1, height: 1)) == 0)
    }

    @Test func samplesPixels() {
        let width = 8, height = 4, stride = 40
        var pixels = [UInt8](repeating: 0, count: stride * height)
        for y in 0..<height { for x in 4..<8 { for channel in 0..<4 { pixels[y * stride + x * 4 + channel] = 255 } } }
        let grid = pixels.withUnsafeBytes { ScreenGrid(bgra: $0.baseAddress!, width: width, height: height, bytesPerRow: stride, columns: 4, rows: 2) }
        #expect(grid.values == [0, 0, 255, 255, 0, 0, 255, 255])
    }

    @Test func docksStayInsideTheScreenAndGrowInward() {
        let area = CGRect(x: 100, y: 50, width: 1440, height: 800), small = CGSize(width: 232, height: 40), large = CGSize(width: 440, height: 400)
        for dock in BarDock.allCases {
            let a = dock.frame(for: small, in: area), b = dock.frame(for: large, in: area)
            #expect(area.contains(a) && area.contains(b))
            #expect(dock.isBottom ? a.minY == b.minY : a.maxY == b.maxY)
            #expect(dock.isLeft ? a.minX == b.minX : dock.isRight ? a.maxX == b.maxX : a.midX == b.midX)
            #expect(BarDock.nearest(to: CGPoint(x: a.midX + 40, y: a.midY - 30), size: small, in: area) == dock)
        }
    }
}
