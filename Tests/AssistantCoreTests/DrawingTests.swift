import CoreGraphics
import Foundation
import Testing
@testable import AssistantCore

struct DrawingTests {
    private func shapes(_ json: String) throws -> [Drawing] { try Drawing.parse(JSONValue(parsing: json)) }

    @Test func parsesShapes() throws {
        #expect(try shapes(#"{"type":"circle","x":50,"y":60,"radius":10,"color":"red"}"#) == [Drawing(.ellipse(CGRect(x: 40, y: 50, width: 20, height: 20)), ink: .red)])
        #expect(try shapes(#"{"type":"arrow","x":1,"y":2,"x2":3,"y2":4}"#) == [Drawing(.arrow(CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)))])
        #expect(try shapes(#"{"type":"path","points":[{"x":1,"y":2},{"x":3,"y":4}]}"#) == [Drawing(.path([CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)]))])
        #expect(try shapes(#"{"type":"text","x":1,"y":2,"text":"Here","color":"mauve"}"#) == [Drawing(.text("Here", CGPoint(x: 1, y: 2)))])
    }

    @Test(arguments: [#"{"type":"circle","x":1,"y":1}"#, #"{"type":"circle","x":1,"y":1,"radius":-4}"#, #"{"type":"path","points":[{"x":1,"y":1}]}"#, #"{"type":"star"}"#,
                      #"{"type":"chess","x":0,"y":0,"width":80,"height":80}"#, #"{"type":"chess","x":0,"y":0,"width":80,"height":80,"circles":["i9"]}"#, #"{"type":"chess","x":0,"y":0,"width":80,"height":80,"arrows":["e2"]}"#])
    func rejectsBadShapes(_ json: String) { #expect(throws: ActionError.self) { try shapes(json) } }

    @Test func placesChessSquaresForEitherSide() throws {
        let white = ChessBoard(frame: CGRect(x: 100, y: 200, width: 800, height: 800), isFlipped: false)
        #expect(try white.square("a1") == CGRect(x: 100, y: 900, width: 100, height: 100))
        #expect(try white.square("h8") == CGRect(x: 800, y: 200, width: 100, height: 100))
        #expect(try white.square("E4") == CGRect(x: 500, y: 600, width: 100, height: 100))
        let black = ChessBoard(frame: white.frame, isFlipped: true)
        #expect(try black.square("a1") == CGRect(x: 800, y: 200, width: 100, height: 100))
        #expect(try black.square("h8") == CGRect(x: 100, y: 900, width: 100, height: 100))
        let move = try white.move("g1-f3")
        #expect(move == (CGPoint(x: 750, y: 950), CGPoint(x: 650, y: 750)))
    }

    @Test func expandsAChessShape() throws {
        let result = try shapes(#"{"type":"chess","x":0,"y":0,"width":800,"height":800,"orientation":"white","circles":["f7"],"highlights":["e5"],"arrows":["c4f7"],"color":"yellow"}"#)
        #expect(result.count == 3 && result.allSatisfy { $0.ink == .yellow })
        #expect(result[2].shape == .arrow(CGPoint(x: 250, y: 450), CGPoint(x: 550, y: 150)))
    }

    @Test func mapsDrawingsToTheDisplayAndKeepsCirclesRound() {
        let geometry = ScreenGeometry(display: CGRect(x: 1440, y: 0, width: 2880, height: 1800), imageSize: CGSize(width: 1440, height: 900))
        let drawing = Drawing(.ellipse(CGRect(x: 10, y: 20, width: 30, height: 30))).resolved(in: geometry, space: .pixels)
        #expect(drawing.shape == .ellipse(CGRect(x: 1460, y: 40, width: 60, height: 60)))
        #expect(Drawing(.text("x", CGPoint(x: 500, y: 500))).resolved(in: geometry, space: .normalized1000).shape == .text("x", CGPoint(x: 2880, y: 900)))
    }

    @Test func decodesTheDrawTool() throws {
        let call = AssistantTools.decode(name: "draw", arguments: try JSONValue(parsing: #"{"clear":true,"shapes":[],"final_message":"Done"}"#))
        #expect(call == .draw(Sketch(clearsFirst: true, drawings: [], finalMessage: "Done")))
        guard case .invalid = AssistantTools.decode(name: "draw", arguments: ["shapes": []]) else { return #expect(Bool(false)) }
    }

    @Test func tracesCirclesAndRightDrags() throws {
        guard case .drag(let path, .left, _) = try ComputerAction(functionJSON: JSONValue(parsing: #"{"type":"trace_circle","x":100,"y":100,"radius":50}"#)) else { return #expect(Bool(false)) }
        #expect(path.count == 49 && path.allSatisfy { abs(hypot($0.x - 100, $0.y - 100) - 50) < 0.001 })
        #expect(abs(path[0].x - path[48].x) < 0.001 && abs(path[0].y - path[48].y) < 0.001)
        guard case .drag(_, .right, _) = try ComputerAction(functionJSON: JSONValue(parsing: #"{"type":"drag","button":"right","path":[{"x":1,"y":1},{"x":2,"y":2}]}"#)) else { return #expect(Bool(false)) }
    }

    @Test func pointerSpeedIsAdjustable() {
        let times = [0, 0.25, 0.5, 0.75, 1].map { PointerMotion.duration(distance: 800, speed: $0) }
        #expect(zip(times, times.dropFirst()).allSatisfy { $0 > $1 })
        #expect(times[0] <= 0.9 && times[3] < 0.2 && times[4] == 0)
        #expect(PointerMotion.duration(distance: 0, speed: 0) == 0)
        let middle = PointerMotion.control(from: .zero, to: CGPoint(x: 1000, y: 0))
        #expect(middle.x == 500 && abs(middle.y) <= 36 && middle.y != 0)
    }
}
