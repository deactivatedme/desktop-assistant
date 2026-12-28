import Foundation
import Synchronization
import Testing
@testable import AssistantCore

/// Plays the Devin CLI: speaks JSON-RPC to the app and calls its tools over real local HTTP.
private final class FakeDevin: AgentLink, @unchecked Sendable {
    typealias Turn = @Sendable (FakeDevin, _ prompt: JSONValue) async -> String
    let received = Mutex<[JSONValue]>([])
    let replies = Mutex<[JSONValue]>([])
    private let turns: Mutex<[Turn]>
    private let loginError: JSONValue?
    private var onMessage: @Sendable (JSONValue) -> Void = { _ in }
    private var onExit: @Sendable () -> Void = {}
    private(set) var url = "", secret = ""

    init(loginError: JSONValue? = nil, turns: [Turn] = []) {
        self.loginError = loginError
        self.turns = Mutex(turns)
    }

    func start(onMessage: @escaping @Sendable (JSONValue) -> Void, onExit: @escaping @Sendable () -> Void) throws { (self.onMessage, self.onExit) = (onMessage, onExit) }
    func stop() {}
    func crash() { onExit() }

    func send(_ message: JSONValue) throws {
        received.withLock { $0.append(message) }
        guard let id = message["id"], let method = message["method"]?.stringValue else { return }
        let params = message["params"] ?? [:]
        func reply(_ result: JSONValue) { onMessage(["jsonrpc": "2.0", "id": id, "result": result]) }
        switch method {
        case "session/new":
            if let loginError { return onMessage(["jsonrpc": "2.0", "id": id, "error": loginError]) }
            let server = params["mcpServers"]?.arrayValue?.first
            (url, secret) = (server?["url"]?.stringValue ?? "", server?["headers"]?.arrayValue?.first?["value"]?.stringValue ?? "")
            reply(["sessionId": "s1", "configOptions": [["id": "mode", "options": [["value": "ask", "name": "Ask"]]], ["id": "model", "category": "model", "options": [["value": "model-a", "name": "Model A"], ["value": "model-b", "name": "Model B"]]]]])
        case "session/prompt":
            let turn = turns.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            Task { reply(["stopReason": .string(await turn?(self, params) ?? "end_turn")]) }
        default: reply([:])
        }
    }

    func say(_ text: String) { onMessage(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "s1", "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]]]]) }
    func ask(_ request: JSONValue) { onMessage(request) }

    @discardableResult
    func post(_ body: JSONValue, authorization: String? = nil) async -> (status: Int, json: JSONValue?) {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.httpBody = try! body.data()
        request.setValue(authorization ?? secret, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return (0, nil) }
        return ((response as! HTTPURLResponse).statusCode, try? JSONValue(parsing: data))
    }

    @discardableResult
    func use(_ tool: String, _ arguments: JSONValue) async -> JSONValue? {
        let result = await post(["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": .string(tool), "arguments": arguments]]).json?["result"]
        if let result { replies.withLock { $0.append(result) } }
        return result
    }
}

struct DevinTests {
    private func session(_ agent: FakeDevin, model: String = "model-b") -> DevinSession {
        let profile = FileManager.default.temporaryDirectory.appending(path: "devin-test-\(UUID().uuidString)")
        return DevinSession(configuration: .init(executable: URL(fileURLWithPath: "/none"), profile: profile, model: model, instructions: "Be quick"), apiKey: { "cog_x" }) { _, _, _ in agent }
    }

    private static let click: JSONValue = ["actions": [["type": "click", "x": 5, "y": 6]]]

    @Test func bridgesToolCallsAndResults() async throws {
        let agent = FakeDevin(turns: [{ agent, _ in
            agent.say("On it")
            await agent.use("computer", Self.click)
            await agent.use("finish", ["status": "done", "message": "All set"])
            return "end_turn"
        }])
        let session = session(agent)
        let first = try await session.send([.user(text: "Click it", image: Data([1, 2]))], onEvent: { _ in })
        #expect(first.toolCalls.map(\.kind) == [.computer([.click(CGPoint(x: 5, y: 6), button: .left, count: 1, modifiers: [])], note: nil)] && first.text == "On it")

        let second = try await session.send([.toolResult(callID: first.toolCalls[0].id, text: "Done that", images: [Data([9])], isError: false), .user(text: "Hurry", image: nil)], onEvent: { _ in })
        #expect(second.toolCalls.map(\.kind) == [.finish(.done, message: "All set")])
        let reply = try #require(agent.replies.withLock { $0.first })
        #expect(reply["isError"] == false && reply["content"]?.arrayValue?.map { $0["type"] } == ["text", "image"])
        #expect(reply["content"]?.arrayValue?[0]["text"]?.stringValue?.contains("Hurry") == true)
        #expect(await session.conclude([.toolResult(callID: second.toolCalls[0].id, text: "The task has ended.", images: [], isError: false)]))
        #expect(await eventually { agent.replies.withLock { $0.count } == 2 })

        let sent = agent.received.withLock { $0 }
        #expect(sent.compactMap { $0["method"]?.stringValue } == ["initialize", "session/new", "session/set_config_option", "session/prompt"])
        #expect(sent[2]["params"]?["value"] == "model-b")
        let blocks = try #require(sent[3]["params"]?["prompt"]?.arrayValue)
        #expect(blocks.map { $0["type"]?.stringValue } == ["text", "text", "image"] && blocks[0]["text"]?.stringValue?.contains("Be quick") == true)
        #expect(try await session.models().map(\.id) == ["model-a", "model-b"])
        await session.close()
    }

    @Test func laterMessagesStartNewTurnsWithoutRepeatingTheBriefing() async throws {
        let agent = FakeDevin(turns: [{ agent, _ in agent.say("One"); return "end_turn" }, { agent, _ in agent.say("Two"); return "end_turn" }])
        let session = session(agent)
        #expect(try await session.send([.user(text: "a", image: nil)], onEvent: { _ in }).text == "One")
        #expect(try await session.send([.user(text: "b", image: nil)], onEvent: { _ in }).text == "Two")
        let prompts = agent.received.withLock { $0 }.filter { $0["method"] == "session/prompt" }.map { $0["params"]?["prompt"]?.arrayValue?.count }
        #expect(prompts == [2, 1])
        await session.close()
    }

    @Test func cancellingStopsTheAgent() async throws {
        let agent = FakeDevin(turns: [{ agent, _ in
            while !agent.received.withLock({ $0.contains { $0["method"] == "session/cancel" } }) { try? await Task.sleep(for: .milliseconds(5)) }
            return "cancelled"
        }])
        let session = session(agent)
        let task = Task { try await session.send([.user(text: "a", image: nil)], onEvent: { _ in }) }
        #expect(await eventually { agent.received.withLock { $0.contains { $0["method"] == "session/prompt" } } })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(agent.received.withLock { $0.contains { $0["method"] == "session/cancel" } })
        await session.close()
    }

    @Test func turnsAwayStrangersAndOtherTools() async throws {
        let agent = FakeDevin(turns: [{ agent, _ in
            #expect(await agent.post(["jsonrpc": "2.0", "id": 1, "method": "tools/list"], authorization: "Bearer wrong").status == 401)
            let tools = await agent.post(["jsonrpc": "2.0", "id": 1, "method": "tools/list"]).json?["result"]?["tools"]?.arrayValue
            #expect(tools?.compactMap { $0["name"]?.stringValue } == ["computer", "draw", "finish", "ask_user"])
            agent.ask(["jsonrpc": "2.0", "id": 99, "method": "session/request_permission", "params": ["sessionId": "s1", "toolCall": ["title": "rm -rf"], "options": [["optionId": "yes", "kind": "allow_once"], ["optionId": "no", "kind": "reject_once"]]]])
            _ = await eventually { agent.received.withLock { $0.contains { $0["id"] == 99 } } }
            return "end_turn"
        }])
        let session = session(agent)
        _ = try await session.send([.user(text: "a", image: nil)], onEvent: { _ in })
        let answer = agent.received.withLock { $0.first { $0["id"] == 99 } }
        #expect(answer?["result"]?["outcome"]?["optionId"] == "no")
        await session.close()
    }

    @Test func explainsABadKeyAndACrash() async throws {
        // The wording the real CLI returned for a made-up key.
        let bad = FakeDevin(loginError: ["code": -32000, "message": "Authentication failed: that API key was rejected by the Windsurf API server"])
        let error = await #expect(throws: ProviderError.self) { try await session(bad).send([.user(text: "a", image: nil)], onEvent: { _ in }) }
        #expect(error?.recovery == .checkKey && error?.retryable == false)

        let fragile = FakeDevin(turns: [{ agent, _ in agent.crash(); try? await Task.sleep(for: .seconds(1)); return "end_turn" }])
        let crash = await #expect(throws: ProviderError.self) { try await session(fragile).send([.user(text: "a", image: nil)], onEvent: { _ in }) }
        #expect(crash?.code == "devin_stopped")
    }

    @Test func writesALockedDownProfile() async throws {
        let agent = FakeDevin(), profile = FileManager.default.temporaryDirectory.appending(path: "devin-test-\(UUID().uuidString)")
        let session = DevinSession(configuration: .init(executable: URL(fileURLWithPath: "/none"), profile: profile, model: "", instructions: ""), apiKey: { "cog_secret" }) { _, _, _ in agent }
        _ = try await session.models()
        let data = try Data(contentsOf: profile.appending(path: "devin/config.json")), settings = try JSONValue(parsing: data)
        #expect(settings["permissions"]?["allow"] == ["mcp__desktop__*"] && settings["permissions"]?["deny"]?.arrayValue?.contains("exec") == true)
        #expect(settings["read_config_from"]?.objectValue?.values.allSatisfy { $0 == false } == true)
        #expect(!String(decoding: data, as: UTF8.self).contains("cog_secret"))
        await session.close()
    }
}
