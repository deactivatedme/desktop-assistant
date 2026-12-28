import Foundation
import Testing
@testable import AssistantCore

private let click = #"{"note":"Opening it","actions":[{"type":"click","x":10,"y":20}]}"#
private let jpeg = Data([0xFF, 0xD8, 0xFF])

struct ResponsesTests {
    private func session(_ base: URL, _ http: HTTPClient, speed: SpeedTier = .standard, plan: Bool = true, socket: Bool = false) -> ResponsesSession {
        ResponsesSession(configuration: .init(model: "gpt-6.2-sol", effort: .low, speed: speed, instructions: "Be quick", isPlan: plan, baseURL: base, useWebSocket: socket), http: http) { "token-123" }
    }

    @Test func planRequestsFollowTheDocumentedContract() async throws {
        let server = StubServer { _, index in
            index == 0
                ? .events([["type": "response.output_text.delta", "delta": "On it"], OpenAI.completed([["type": "reasoning", "encrypted_content": "abc"], OpenAI.computer(click)])])
                : .events([OpenAI.completed([OpenAI.message("Done.")])])
        }
        let session = session(server.baseURL, server.client), recorder = Recorder()
        let first = try await session.send([.user(text: "Click it", image: jpeg)], onEvent: recorder.onEvent)
        #expect(first.toolCalls == [ToolCall(id: "call_1", kind: .computer([.click(CGPoint(x: 10, y: 20), button: .left, count: 1, modifiers: [])], note: "Opening it"))])
        #expect(recorder.text == "On it")
        #expect(first.metrics.inputTokens == 1200)

        let second = try await session.send([.toolResult(callID: "call_1", text: "OK", images: [jpeg], isError: false)], onEvent: { _ in })
        #expect(second.text == "Done." && second.isFinal && second.toolCalls.isEmpty)

        let request = server.requests[0]
        #expect(request.url.path() == "/responses")
        #expect(request.headers["Authorization"] == "Bearer token-123")
        let body = request.json
        #expect(body["store"] == false && body["stream"] == true && body["reasoning"]?["effort"] == "low")
        // Fields the plan route rejects, and native tools it doesn't support.
        for field in ["previous_response_id", "max_output_tokens", "temperature", "truncation", "metadata", "background", "user", "service_tier"] { #expect(body[field] == nil) }
        #expect(body["tools"]?.arrayValue?.map { $0["type"] } == ["namespace"])
        #expect(body["input"]?.arrayValue?.contains { $0["role"] == "system" } == false)

        // History is replayed in full, including encrypted reasoning, followed by the screenshot.
        let replay = try #require(server.requests[1].json["input"]?.arrayValue)
        #expect(replay.map { $0["type"]?.stringValue } == ["message", "reasoning", "function_call", "function_call_output"])
        #expect(replay[1]["encrypted_content"] == "abc")
        #expect(replay[3]["output"]?.arrayValue?.last?["image_url"]?.stringValue?.hasPrefix("data:image/jpeg;base64,") == true)
        #expect(replay[3]["output"]?.arrayValue?.last?["detail"] == "original")
    }

    @Test(arguments: [(SpeedTier.fast, "priority"), (.ultrafast, "ultrafast")])
    func requestsSpeedTiers(_ speed: SpeedTier, _ wire: String) async throws {
        let server = StubServer { _, _ in .events([OpenAI.completed([OpenAI.message("Hi")], tier: "ultrafast")]) }
        let result = try await session(server.baseURL, server.client, speed: speed).send([.user(text: "Hi", image: nil)], onEvent: { _ in })
        #expect(server.requests[0].json["service_tier"]?.stringValue == wire)
        #expect(result.metrics.requestedSpeed == speed && result.metrics.reportedTier == "ultrafast")
    }

    @Test func refusedTierFallsBackVisibly() async throws {
        let server = StubServer { request, _ in
            request.json["service_tier"] == nil
                ? .events([OpenAI.completed([OpenAI.message("Hi")])])
                : .json(["error": ["code": "subscription_sharing_unsupported_capability", "param": "service_tier", "message": "Unsupported"]], status: 400)
        }
        let recorder = Recorder()
        let result = try await session(server.baseURL, server.client, speed: .ultrafast).send([.user(text: "Hi", image: nil)], onEvent: recorder.onEvent)
        #expect(result.metrics.requestedSpeed == .standard)
        #expect(recorder.notices.count == 1 && recorder.notices[0].contains("Standard speed"))
        #expect(server.requests.count == 2)
    }

    @Test func usageLimitIsReportedNotRetried() async throws {
        let server = StubServer { _, _ in .events([["type": "response.failed", "response": ["error": ["code": "subscription_sharing_usage_limit_exceeded", "message": "limit"]]]]) }
        let error = await #expect(throws: ProviderError.self) { try await session(server.baseURL, server.client).send([.user(text: "Hi", image: nil)], onEvent: { _ in }) }
        #expect(error?.recovery == .manageUsage && error?.retryable == false)
    }

    @Test func truncatedStreamIsAnError() async throws {
        let server = StubServer { _, _ in .events([["type": "response.output_text.delta", "delta": "par"]]) }
        let error = await #expect(throws: ProviderError.self) { try await session(server.baseURL, server.client).send([.user(text: "Hi", image: nil)], onEvent: { _ in }) }
        #expect(error?.code == "stream_interrupted" && error?.retryable == true)
    }

    @Test func webSocketSendsOnlyNewInput() async throws {
        let server = try await SocketServer { _, index in
            index == 0 ? [OpenAI.completed([OpenAI.computer(click)], id: "resp_a")] : [OpenAI.completed([OpenAI.message("Done.")], id: "resp_b")]
        }
        let session = session(server.baseURL, HTTPClient(), speed: .ultrafast, socket: true)
        let first = try await session.send([.user(text: "Go", image: jpeg)], onEvent: { _ in })
        #expect(first.toolCalls.count == 1 && first.metrics.transport == "WebSocket")
        let second = try await session.send([.toolResult(callID: "call_1", text: "OK", images: [jpeg], isError: false)], onEvent: { _ in })
        #expect(second.text == "Done.")

        let messages = server.messages
        #expect(server.connectionCount == 1)
        #expect(messages[0]["type"] == "response.create" && messages[0]["service_tier"] == "ultrafast" && messages[0]["stream"] == nil)
        #expect(messages[0]["previous_response_id"] == nil)
        #expect(messages[1]["previous_response_id"] == "resp_a")
        #expect(messages[1]["input"]?.arrayValue?.count == 1)
        await session.close()
    }

    @Test func webSocketRecoversLostStateWithFullHistory() async throws {
        let server = try await SocketServer { message, index in
            switch index {
            case 0: [OpenAI.completed([OpenAI.computer(click)], id: "resp_a")]
            case 1: [["type": "error", "status": 400, "error": ["code": "previous_response_not_found", "message": "gone"]]]
            default: [OpenAI.completed([OpenAI.message("Recovered")], id: "resp_b")]
            }
        }
        let session = session(server.baseURL, HTTPClient(), socket: true)
        _ = try await session.send([.user(text: "Go", image: nil)], onEvent: { _ in })
        let result = try await session.send([.toolResult(callID: "call_1", text: "OK", images: [], isError: false)], onEvent: { _ in })
        #expect(result.text == "Recovered")
        #expect(server.messages[2]["previous_response_id"] == nil)
        #expect(server.messages[2]["input"]?.arrayValue?.count == 3)
        await session.close()
    }

    @Test func webSocketReopensAfterAnIdleDisconnect() async throws {
        let server = try await SocketServer { _, index in index == 1 ? nil : [OpenAI.completed([OpenAI.message("ok \(index)")], id: "resp_\(index)")] }
        let session = session(server.baseURL, HTTPClient(), socket: true)
        _ = try await session.send([.user(text: "One", image: nil)], onEvent: { _ in })
        let result = try await session.send([.user(text: "Two", image: nil)], onEvent: { _ in })
        #expect(result.text == "ok 2" && server.connectionCount == 2)
        await session.close()
    }

    @Test func fallsBackToHTTPWhenTheSocketCannotOpen() async throws {
        // Nothing accepts WebSockets on the stub host, so the upgrade fails before any event arrives.
        let server = StubServer { _, _ in .events([OpenAI.completed([OpenAI.message("Over HTTP")])]) }
        let recorder = Recorder()
        let result = try await session(server.baseURL, server.client, socket: true).send([.user(text: "Hi", image: nil)], onEvent: recorder.onEvent)
        #expect(result.text == "Over HTTP" && result.metrics.transport == "HTTP")
        #expect(recorder.notices.contains { $0.contains("HTTP") })
    }

    @Test func cancellationKeepsHistoryUsable() async throws {
        let server = try await SocketServer { _, index in index == 0 ? [] : [OpenAI.completed([OpenAI.message("ok")])] }
        let session = session(server.baseURL, HTTPClient(), socket: true)
        let task = Task { try await session.send([.user(text: "One", image: nil)], onEvent: { _ in }) }
        #expect(await eventually { server.messages.count == 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        _ = try await session.send([.user(text: "Two", image: nil)], onEvent: { _ in })
        #expect(server.messages.last?["input"]?.arrayValue?.count == 2)
        await session.close()
    }

    @Test func oldScreenshotsArePrunedInBulk() async throws {
        let server = StubServer { _, _ in .events([OpenAI.completed([OpenAI.message("ok")])]) }
        let session = session(server.baseURL, server.client)
        for _ in 0..<25 { _ = try await session.send([.user(text: "x", image: jpeg)], onEvent: { _ in }) }
        func images(_ request: StubServer.Request) -> Int { String(decoding: request.body, as: UTF8.self).components(separatedBy: "\"input_image\"").count - 1 }
        #expect(images(server.requests[23]) == 24)
        #expect(images(server.requests[24]) == 4)
    }
}

struct AnthropicTests {
    private static let turn: [JSONValue] = [
        ["type": "message_start", "message": ["usage": ["input_tokens": 100, "cache_read_input_tokens": 900]]],
        ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": "", "signature": ""]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "hmm"]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "sig=="]],
        ["type": "content_block_stop", "index": 0],
        ["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]],
        ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "Clicking"]],
        ["type": "content_block_stop", "index": 1],
        ["type": "content_block_start", "index": 2, "content_block": ["type": "tool_use", "id": "t1", "name": "left_click", "toolset_name": "computer", "input": [:]]],
        ["type": "content_block_delta", "index": 2, "delta": ["type": "input_json_delta", "partial_json": "{\"coordinate\":"]],
        ["type": "content_block_delta", "index": 2, "delta": ["type": "input_json_delta", "partial_json": "[640,60]}"]],
        ["type": "content_block_stop", "index": 2],
        ["type": "content_block_start", "index": 3, "content_block": ["type": "tool_use", "id": "t2", "name": "open_app", "input": [:]]],
        ["type": "content_block_delta", "index": 3, "delta": ["type": "input_json_delta", "partial_json": "{\"app\":\"Notes\"}"]],
        ["type": "content_block_stop", "index": 3],
        ["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 55, "speed": "fast"]],
        ["type": "message_stop"],
    ]

    @Test func usesTheComputerToolset() async throws {
        let server = StubServer { _, index in
            index == 0 ? .events(Self.turn) : .events([
                ["type": "message_start", "message": [:]], ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": "Done"]],
                ["type": "message_delta", "delta": ["stop_reason": "end_turn"]], ["type": "message_stop"],
            ])
        }
        let session = AnthropicSession(model: "claude-opus-5-5", effort: .low, speed: .fast, instructions: "Hi", baseURL: server.baseURL, http: server.client) { "key" }
        let first = try await session.send([.user(text: "Go", image: jpeg)], onEvent: { _ in })
        #expect(first.toolCalls == [
            ToolCall(id: "t1", kind: .computer([.click(CGPoint(x: 640, y: 60), button: .left, count: 1, modifiers: [])], note: nil)),
            ToolCall(id: "t2", kind: .computer([.openApp("Notes")], note: nil)),
        ])
        #expect(first.metrics.inputTokens == 1000 && first.metrics.outputTokens == 55 && first.metrics.reportedTier == "fast")
        let second = try await session.send([.toolResult(callID: "t1", text: "OK", images: [], isError: false), .toolResult(callID: "t2", text: "OK", images: [jpeg], isError: true)], onEvent: { _ in })
        #expect(second.text == "Done" && second.isFinal)

        let request = server.requests[0]
        #expect(request.url.path() == "/messages" && request.headers["x-api-key"] == "key" && request.headers["anthropic-version"] == "2026-10-21")
        #expect(request.json["speed"] == "fast" && request.json["temperature"] == nil)
        #expect(request.json["tools"]?.arrayValue?.first?["type"] == "computer_toolset_20260801")
        #expect(request.json["tools"]?.arrayValue?.contains { $0["name"] == "computer" } == false)

        let messages = try #require(server.requests[1].json["messages"]?.arrayValue)
        #expect(messages[1]["content"]?.arrayValue?[0]["signature"] == "sig==")
        #expect(messages[1]["content"]?.arrayValue?[2]["input"] == ["coordinate": [640, 60]])
        let results = try #require(messages[2]["content"]?.arrayValue)
        #expect(results[0]["toolset_name"] == "computer" && results[1]["toolset_name"] == nil)
        #expect(results[1]["is_error"] == true)
    }

    @Test(arguments: [(429, "rate limit"), (400, "speed: not supported for this model")])
    func fastModeFallsBackToStandard(_ status: Int, _ message: String) async throws {
        let server = StubServer { request, _ in
            request.json["speed"] == nil ? .events(Self.turn) : .json(["type": "error", "error": ["type": "x", "message": .string(message)]], status: status)
        }
        let session = AnthropicSession(model: "claude-opus-5-5", effort: .low, speed: .fast, instructions: "Hi", baseURL: server.baseURL, http: server.client) { "key" }
        let recorder = Recorder()
        let result = try await session.send([.user(text: "Go", image: nil)], onEvent: recorder.onEvent)
        #expect(result.metrics.requestedSpeed == .standard && recorder.notices.count == 1 && server.requests.count == 2)
        // It doesn't run into the same wall on the next step.
        _ = try await session.send([.toolResult(callID: "t1", text: "OK", images: [], isError: false), .toolResult(callID: "t2", text: "OK", images: [], isError: false)], onEvent: recorder.onEvent)
        #expect(server.requests.count == 3 && recorder.notices.count == 1)
    }

    /// Regression: the API rejects a failed tool result that contains an image, and because history is replayed, every
    /// later request in that conversation then failed too.
    @Test func screenshotsOfFailedStepsStayOutsideTheToolResults() async throws {
        let server = StubServer { _, _ in .events(Self.turn) }
        let session = AnthropicSession(model: "claude-opus-5-5", effort: .low, speed: .standard, instructions: "Hi", baseURL: server.baseURL, http: server.client) { "key" }
        _ = try await session.send([.user(text: "Go", image: nil)], onEvent: { _ in })
        _ = try await session.send([
            .toolResult(callID: "t1", text: "failed", images: [jpeg], isError: true),
            .toolResult(callID: "t2", text: "Not executed", images: [jpeg], isError: true),
            .user(text: "Try the other one", image: nil),
        ], onEvent: { _ in })
        let content = try #require(server.requests[1].json["messages"]?.arrayValue?.last?["content"]?.arrayValue)
        // Results first, as the API requires, then the pictures, then what the user said.
        #expect(content.map { $0["type"]?.stringValue } == ["tool_result", "tool_result", "text", "image", "image", "text"])
        for result in content.prefix(2) { #expect(result["content"]?.arrayValue?.allSatisfy { $0["type"] == "text" } == true) }
        #expect(content.last?["text"] == "Try the other one" && content.last?["cache_control"] != nil)
    }
}

struct ChatCompletionsTests {
    @Test func streamsToolCallsAndKeepsThoughtSignatures() async throws {
        let server = StubServer { _, index in
            index == 0 ? .events([
                ["choices": [["delta": ["tool_calls": [["index": 0, "id": "c1", "type": "function", "extra_content": ["google": ["thought_signature": "sig"]], "function": ["name": "computer", "arguments": "{\"note\":\"n\",\"actions\":[{\"type\":"]]]]]]],
                ["choices": [["delta": ["tool_calls": [["index": 0, "function": ["arguments": "\"click\",\"x\":500,\"y\":500}]}"]]]], "finish_reason": "tool_calls"]]],
                ["choices": [], "usage": ["prompt_tokens": 7, "completion_tokens": 3]],
            ]) : .events([["choices": [["delta": ["content": "Done"], "finish_reason": "stop"]]]])
        }
        let session = ChatCompletionsSession(configuration: .init(model: "gemini-helium", baseURL: server.baseURL, instructions: "Hi", coordinateSpace: .normalized1000, effort: .low, speed: .fast), http: server.client) { "key" }
        let first = try await session.send([.user(text: "Go", image: jpeg)], onEvent: { _ in })
        #expect(first.toolCalls == [ToolCall(id: "c1", kind: .computer([.click(CGPoint(x: 500, y: 500), button: .left, count: 1, modifiers: [])], note: "n"))])
        #expect(first.metrics.outputTokens == 3)
        let second = try await session.send([.toolResult(callID: "c1", text: "OK", images: [jpeg], isError: false)], onEvent: { _ in })
        #expect(second.text == "Done")

        #expect(server.requests[0].json["service_tier"] == "priority" && server.requests[0].json["reasoning_effort"] == "low")
        let messages = try #require(server.requests[1].json["messages"]?.arrayValue)
        #expect(messages.map { $0["role"]?.stringValue } == ["system", "user", "assistant", "tool", "user"])
        #expect(messages[2]["tool_calls"]?.arrayValue?[0]["extra_content"]?["google"]?["thought_signature"] == "sig")
        #expect(messages[2]["tool_calls"]?.arrayValue?[0]["index"] == nil)
        #expect(messages[4]["content"]?.arrayValue?.last?["type"] == "image_url")
    }

    @Test func omitsOptionalFieldsForCustomServers() async throws {
        let server = StubServer { _, _ in .events([["choices": [["delta": ["content": "Hi"], "finish_reason": "stop"]]]]) }
        let session = ChatCompletionsSession(configuration: .init(model: "local", baseURL: server.baseURL, instructions: "", coordinateSpace: .pixels), http: server.client) { "" }
        _ = try await session.send([.user(text: "Hi", image: nil)], onEvent: { _ in })
        let request = server.requests[0]
        #expect(request.headers["Authorization"] == nil && request.json["reasoning_effort"] == nil && request.json["service_tier"] == nil)
    }
}
