import CoreGraphics
import Foundation
import Testing
@testable import AssistantCore

struct ActionTests {
    @Test func parsesFunctionActions() throws {
        func parse(_ json: String) throws -> ComputerAction { try ComputerAction(functionJSON: JSONValue(parsing: json)) }
        #expect(try parse(#"{"type":"click","x":10,"y":20.5}"#) == .click(CGPoint(x: 10, y: 20.5), button: .left, count: 1, modifiers: []))
        #expect(try parse(#"{"type":"right_click","x":"10","y":"20"}"#) == .click(CGPoint(x: 10, y: 20), button: .right, count: 1, modifiers: []))
        #expect(try parse(#"{"type":"click","x":1,"y":2,"modifiers":["CMD","SHIFT"]}"#) == .click(CGPoint(x: 1, y: 2), button: .left, count: 1, modifiers: [.command, .shift]))
        #expect(try parse(#"{"type":"drag","path":[{"x":1,"y":2},{"x":3,"y":4}]}"#) == .drag([CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)], modifiers: []))
        #expect(try parse(#"{"type":"scroll","x":5,"y":6,"scroll_y":300}"#) == .scroll(CGPoint(x: 5, y: 6), dx: 0, dy: 300, modifiers: []))
        #expect(try parse(#"{"type":"keypress","keys":["CMD","L"]}"#) == .key(KeyChord(modifiers: [.command], key: "l"), repeats: 1))
        #expect(try parse(#"{"type":"window","command":"fullscreen"}"#) == .window(.fullscreen))
        #expect(try parse(#"{"type":"open_url","url":"example.com/a"}"#) == .openURL(URL(string: "https://example.com/a")!))
        #expect(try parse(#"{"type":"watch","seconds":900}"#) == .watch(nil, limit: 120))
        #expect(try parse(#"{"type":"watch","x":1,"y":2,"width":3,"height":4}"#) == .watch(CGRect(x: 1, y: 2, width: 3, height: 4), limit: 10))
    }

    @Test(arguments: [
        #"{"x":1}"#, #"{"type":"click"}"#, #"{"type":"drag","path":[{"x":1,"y":2}]}"#, #"{"type":"scroll"}"#, #"{"type":"type","text":""}"#,
        #"{"type":"keypress","keys":["A","B"]}"#, #"{"type":"window","command":"explode"}"#, #"{"type":"launch_missiles"}"#,
        #"{"type":"open_url","url":"file:///etc/passwd"}"#, #"{"type":"open_url","url":"javascript:alert(1)"}"#, #"{"type":"open_url","url":"https://user:pw@example.com"}"#,
    ])
    func rejectsBadActions(_ json: String) {
        #expect(throws: ActionError.self) { try ComputerAction(functionJSON: JSONValue(parsing: json)) }
    }

    @Test func parsesClaudeMembers() throws {
        func parse(_ name: String, _ json: String) throws -> ComputerAction { try ComputerAction(claudeMember: name, input: JSONValue(parsing: json)) }
        #expect(try parse("left_click", #"{"coordinate":[500,300],"text":"ctrl+shift"}"#) == .click(CGPoint(x: 500, y: 300), button: .left, count: 1, modifiers: [.control, .shift]))
        #expect(try parse("left_click", "{}") == .click(nil, button: .left, count: 1, modifiers: []))
        #expect(try parse("left_click_drag", #"{"start_coordinate":[1,2],"coordinate":[3,4]}"#) == .drag([CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)], modifiers: []))
        #expect(try parse("scroll", #"{"scroll_direction":"up","scroll_amount":2}"#) == .scroll(nil, dx: 0, dy: -80, modifiers: []))
        #expect(try parse("key", #"{"text":"super+shift+Return","repeat":3}"#) == .key(KeyChord(modifiers: [.command, .shift], key: "return"), repeats: 3))
        #expect(try parse("zoom", #"{"region":[100,200,400,350]}"#) == .zoom(CGRect(x: 100, y: 200, width: 300, height: 150)))
        #expect(try parse("type", #"{"text":"ctrl"}"#) == .type("ctrl"))
        #expect(throws: ActionError.self) { try parse("left_mouse_down", "{}") }
    }

    @Test func parsesKeyNames() {
        #expect(KeyChord(names: ["ENTER"])?.key == "return")
        #expect(KeyChord(names: ["ArrowLeft"])?.key == "left")
        #expect(KeyChord(names: ["Page_Down"])?.key == "pagedown")
        #expect(KeyChord(names: ["cmd++"]) == KeyChord(modifiers: [.command], key: "+"))
        #expect(KeyChord(names: ["+"])?.key == "+")
        #expect(KeyChord(names: [" "])?.key == "space")
        #expect(KeyChord(names: ["Super_L"]) == KeyChord(modifiers: [.command], key: nil))
        #expect(KeyChord(names: []) == nil)
        #expect(KeyChord(modifiers: [.command, .shift], key: "p").description == "⇧⌘P")
    }

    @Test func mapsCoordinates() throws {
        // A second display to the left of the main one, captured at reduced size.
        let geometry = ScreenGeometry(display: CGRect(x: -1920, y: 100, width: 1920, height: 1080), imageSize: CGSize(width: 1280, height: 720))
        #expect(try geometry.globalPoint(CGPoint(x: 640, y: 360), in: .pixels) == CGPoint(x: -960, y: 640))
        #expect(try geometry.globalPoint(CGPoint(x: 500, y: 500), in: .normalized1000) == CGPoint(x: -960, y: 640))
        #expect(try geometry.globalPoint(CGPoint(x: 1280, y: 720), in: .pixels) == CGPoint(x: -1, y: 1179))
        #expect(geometry.modelPoint(CGPoint(x: -960, y: 640), in: .pixels) == CGPoint(x: 640, y: 360))
        #expect(throws: ActionError.self) { try geometry.globalPoint(CGPoint(x: 1281, y: 10), in: .pixels) }
        #expect(throws: ActionError.self) { try geometry.globalPoint(CGPoint(x: -1, y: 10), in: .pixels) }
        #expect(throws: ActionError.self) { try geometry.globalPoint(CGPoint(x: Double.nan, y: 10), in: .pixels) }
    }

    @Test func fitsScreenshots() {
        #expect(ScreenGeometry.fittedSize(for: CGSize(width: 1440, height: 900), scale: 2, maxLongEdge: 1440) == CGSize(width: 1440, height: 900))
        #expect(ScreenGeometry.fittedSize(for: CGSize(width: 1000, height: 800), scale: 1, maxLongEdge: 1440) == CGSize(width: 1000, height: 800))
    }

    @Test func recognizesSpokenCommands() {
        #expect(VoiceCommand(utterance: "Stop.") == .stop)
        #expect(VoiceCommand(utterance: "Hold on!") == .pause)
        #expect(VoiceCommand(utterance: "keep going") == .resume)
        #expect(VoiceCommand(utterance: "Stop the music") == nil)
        #expect(VoiceCommand(utterance: "") == nil)
    }

    @Test func jsonRoundTripsNumbersAndBooleans() throws {
        let text = #"{"a":true,"b":1,"c":1.5,"d":null,"e":["x",false]}"#
        #expect(String(decoding: try JSONValue(parsing: text).data(), as: UTF8.self) == text)
    }

    @Test func parsesEventStreams() {
        var parser = SSEParser()
        let stream = "event: x\r\ndata: {\"t\":\"a\u{2028}b\"}\r\n\r\n: ping\n\ndata: 1\ndata: 2\n\n"
        let payloads = stream.utf8.compactMap { parser.append($0) }.map { String(decoding: $0, as: UTF8.self) }
        #expect(payloads == ["{\"t\":\"a\u{2028}b\"}", "1\n2"])
    }
}

struct PromptTests {
    @Test func addsCustomInstructionsBetweenTheRulesAndTheEnding() throws {
        #expect(!AssistantTools.instructions(customInstructions: " \n").contains("custom instructions"))
        let text = AssistantTools.instructions(customInstructions: "Start with [hi]")
        let custom = try #require(text.range(of: "Start with [hi]")), rules = try #require(text.range(of: "Never type passwords")), ending = try #require(text.range(of: "only when you call finish"))
        #expect(rules.lowerBound < custom.lowerBound && custom.lowerBound < ending.lowerBound)
    }

    @Test func decodesFinish() {
        #expect(AssistantTools.decode(name: "finish", arguments: ["status": "blocked", "message": "x"]) == .finish(.blocked, message: "x"))
        #expect(AssistantTools.decode(name: "finish", arguments: [:]) == .finish(.done, message: ""))
    }
}

struct SafetyTests {
    private let click = ComputerAction.click(.zero, button: .left, count: 1, modifiers: [])
    private let enter = ComputerAction.key(KeyChord(key: "return"), repeats: 1)

    private func verdict(_ action: ComputerAction, _ mode: ApprovalMode = .risky, app: String = "", label: String = "", role: String = "AXButton", window: String = "", secure: Bool = false) -> SafetyVerdict {
        SafetyPolicy.assess(action, context: ActionContext(bundleID: app, appName: "App", windowTitle: window, targetLabel: label, targetRole: role, focusIsSecure: secure), mode: mode)
    }

    private func asks(_ verdict: SafetyVerdict) -> Bool { if case .confirm = verdict { true } else { false } }

    @Test(arguments: ["Send", "Send to Alex", "Delete", "Don’t Save", "Post", "Install…", "Allow"])
    func confirmsRiskyControls(_ label: String) {
        #expect(asks(verdict(click, label: label)))
        #expect(verdict(click, .modelDecides, label: label) == .allow)
    }

    @Test(arguments: ["Resend settings help", "Search", "Sent", "Postpone", "Next", "", "Payment methods"])
    func allowsOrdinaryControls(_ label: String) { #expect(verdict(click, label: label) == .allow) }

    @Test(arguments: ["Buy Now", "Place order", "Pay $12.00", "Start free trial", "Subscribe"], ApprovalMode.allCases)
    func alwaysConfirmsSpending(_ label: String, _ mode: ApprovalMode) { #expect(asks(verdict(click, mode, label: label))) }

    @Test(arguments: ApprovalMode.allCases)
    func neverTypesPasswords(_ mode: ApprovalMode) {
        guard case .refuse = verdict(.type("hunter2"), mode, secure: true) else {
            Issue.record("typing into a secure field must be refused")
            return
        }
    }

    @Test func confirmsReturnWhereItSendsOrRuns() {
        #expect(asks(verdict(enter, app: "com.tinyspeck.slackmacgap")))
        #expect(asks(verdict(enter, app: "com.apple.Terminal")))
        #expect(asks(verdict(.type("rm -rf x\n"), app: "com.apple.Terminal")))
        #expect(verdict(enter, app: "com.apple.Safari") == .allow)
    }

    @Test func confirmsSensitiveSettings() {
        #expect(asks(verdict(click, app: "com.apple.systempreferences", role: "AXCheckBox", window: "Privacy & Security")))
        #expect(verdict(click, app: "com.apple.systempreferences", role: "AXCheckBox", window: "Appearance") == .allow)
    }

    @Test func everyStepModeSkipsPassiveActions() {
        #expect(asks(verdict(.move(.zero), .everyStep)))
        #expect(verdict(.screenshot, .everyStep) == .allow)
    }
}

struct CatalogTests {
    @Test func ultrafastOnlyWhereDocumented() {
        let ultrafast = ProviderKind.allCases.flatMap(ModelCatalog.builtIn).filter { $0.supports(.ultrafast) }.map(\.id)
        #expect(Set(ultrafast) == ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-astra", "gpt-6.1-sol"])
        #expect(ProviderKind.allCases.flatMap(ModelCatalog.builtIn).allSatisfy { $0.supports(.standard) })
        #expect(ModelInfo(id: "x", name: "x", speeds: [.standard, .fast]).effectiveSpeed(for: .ultrafast) == .standard)
    }

    @Test func planCatalogUsesTheAccountsOwnTiers() throws {
        let models = try ModelCatalog.parsePlanCatalog(JSONValue(parsing: """
        {"models":[
          {"slug":"gpt-6.2-sol","display_name":"GPT-6.2 Sol","visibility":"list","input_modalities":["text","image"],"service_tiers":[{"id":"priority","name":"Fast","description":""},{"id":"ultrafast","name":"Ultrafast","description":""}]},
          {"slug":"gpt-6.1-terra","display_name":"GPT-6.1 Terra","visibility":"list","service_tiers":[]},
          {"slug":"internal","display_name":"Internal","visibility":"hide"},
          {"slug":"text-only","display_name":"Text","visibility":"list","input_modalities":["text"]}
        ]}
        """))
        #expect(models.map(\.id) == ["gpt-6.2-sol", "gpt-6.1-terra"])
        #expect(models[0].speeds == [.standard, .fast, .ultrafast])
        #expect(models[1].speeds == [.standard])
        #expect(throws: ProviderError.self) { try ModelCatalog.parsePlanCatalog(["data": []]) }
    }

    @Test func apiKeyListingFiltersCuratedModels() {
        #expect(ModelCatalog.available(.openAI, listing: ["data": [["id": "gpt-6.2-sol"], ["id": "whisper-1"]]]).map(\.id) == ["gpt-6.2-sol"])
        #expect(ModelCatalog.available(.gemini, listing: ["data": [["id": "models/gemini-helium"]]]).map(\.id) == ["gemini-helium"])
        #expect(ModelCatalog.available(.custom, listing: ["data": [["id": "local-vl"]]]).map(\.id) == ["local-vl"])
    }

    @Test func explainsErrors() {
        let limit = ProviderError.from(body: ["error": ["code": "subscription_sharing_usage_limit_exceeded", "message": "x"]], status: 429, isPlan: true)
        #expect(limit.recovery == .manageUsage && !limit.retryable)
        #expect(ProviderError.from(body: ["detail": "nope"], status: 401, isPlan: true).recovery == .signIn)
        #expect(ProviderError.from(body: ["error": ["code": "insufficient_quota", "message": "x"]], status: 429).retryable == false)
        #expect(ProviderError.from(body: [["error": ["code": 503, "message": "busy"]]], status: 503).message.contains("busy"))
        #expect(ProviderError.from(body: ["error": "invalid_grant"], status: 400).code == "invalid_grant")
    }
}
