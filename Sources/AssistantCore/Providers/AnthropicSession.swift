import Foundation

/// Anthropic Messages API with the `computer_toolset_20260801` client toolset.
public actor AnthropicSession: ModelSession {
    public nonisolated let coordinateSpace = CoordinateSpace.pixels
    private let model: String
    private let effort: ReasoningEffort
    private var speed: SpeedTier
    /// Fast mode has its own rate limit. When it runs out, requests use Standard until this time.
    private var fastPausedUntil = Date.distantPast
    private let instructions: String
    private let baseURL: URL
    private let http: HTTPClient
    private let apiKey: @Sendable () async throws -> String
    private var messages: [JSONValue] = []
    /// Tool calls that came from the toolset, whose results must echo `toolset_name`.
    private var toolsetCalls: Set<String> = []

    static let version = "2026-10-21"

    public init(model: String, effort: ReasoningEffort, speed: SpeedTier, instructions: String, baseURL: URL = URL(string: "https://api.anthropic.com/v1")!, http: HTTPClient = HTTPClient(), apiKey: @escaping @Sendable () async throws -> String) {
        self.model = model
        self.effort = effort
        self.speed = speed
        self.instructions = instructions
        self.baseURL = baseURL
        self.http = http
        self.apiKey = apiKey
    }

    public func close() {}

    public func reset() {
        messages = []
        toolsetCalls = []
    }

    public func send(_ input: [TurnInput], onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws -> TurnResult {
        if !input.isEmpty { messages.append(["role": "user", "content": .array(content(input))]) }
        pruneImages()
        let isFast = speed == .fast && Date() > fastPausedUntil
        do {
            return try await request(isFast: isFast, onEvent: onEvent)
        } catch let error as ProviderError where isFast && (error.status == 429 || (error.status == 400 && error.message.lowercased().contains("speed"))) {
            if error.status == 429 {
                fastPausedUntil = Date().addingTimeInterval(60)
                onEvent(.notice("Fast mode’s limit is used up for the moment, so the next minute runs at Standard speed."))
            } else {
                speed = .standard
                onEvent(.notice("Fast isn’t accepted for \(model) with this key, so this task continues at Standard speed."))
            }
            return try await request(isFast: false, onEvent: onEvent)
        }
    }

    private func request(isFast: Bool, onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws -> TurnResult {
        var body: JSONValue = [
            "model": .string(model),
            "max_tokens": 8192,
            "stream": true,
            "system": [["type": "text", "text": .string(instructions), "cache_control": ["type": "ephemeral"]]],
            "tools": [
                ["type": "computer_toolset_20260801", "configs": ["left_mouse_down": ["enabled": false], "left_mouse_up": ["enabled": false], "hold_key": ["enabled": false]]],
                ["name": "open_app", "description": "Open or switch to a Mac app by name.", "input_schema": ["type": "object", "properties": ["app": ["type": "string"]], "required": ["app"]]],
                ["name": "open_url", "description": "Open an http or https address in the default browser.", "input_schema": ["type": "object", "properties": ["url": ["type": "string"]], "required": ["url"]]],
                ["name": "window", "description": "Change the front window.", "input_schema": ["type": "object", "properties": ["command": ["type": "string", "enum": .array(WindowCommand.allCases.map { .string($0.rawValue) })]], "required": ["command"]]],
                ["name": "draw", "description": .string(AssistantTools.drawDescription(coordinateSpace)), "input_schema": AssistantTools.drawParameters],
                ["name": "finish", "description": .string(AssistantTools.finishDescription), "input_schema": AssistantTools.finishParameters],
                ["name": "ask_user", "description": .string(AssistantTools.askDescription), "input_schema": AssistantTools.askParameters],
            ],
            "messages": .array(withCacheBreakpoints(messages)),
            "output_config": ["effort": .string(effort.rawValue)],
        ]
        if isFast { body["speed"] = "fast" }

        let request = try URLRequest.post(baseURL.appending(path: "messages"), body: body, headers: ["x-api-key": try await apiKey(), "anthropic-version": Self.version])
        let start = ContinuousClock.now
        var assembler = Assembler()
        var metrics = TurnMetrics()
        metrics.requestedSpeed = isFast ? .fast : .standard
        try await http.stream(request) { event in
            if metrics.firstEvent == 0, event["type"]?.stringValue == "content_block_start" { metrics.firstEvent = start.duration(to: .now).seconds }
            return try assembler.consume(event, onEvent: onEvent)
        }
        guard assembler.finished else { throw ProviderError(code: "stream_interrupted", message: "The response ended early.", retryable: true) }
        metrics.total = start.duration(to: .now).seconds
        metrics.reportedTier = assembler.usage["speed"]?.stringValue
        metrics.inputTokens = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"].reduce(0) { $0 + (assembler.usage[$1]?.intValue ?? 0) }
        metrics.outputTokens = assembler.usage["output_tokens"]?.intValue ?? 0
        if !assembler.blocks.isEmpty { messages.append(["role": "assistant", "content": .array(assembler.blocks)]) }

        switch assembler.stopReason {
        case "refusal": throw ProviderError(code: "refusal", message: "Claude declined this request.")
        case "max_tokens", "model_context_window_exceeded": throw ProviderError(code: "response_incomplete", message: "Claude ran out of room before finishing. Start a new task.")
        default: break
        }
        let calls = assembler.blocks.filter { $0["type"]?.stringValue == "tool_use" }.map(decode)
        let text = assembler.blocks.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }.joined(separator: "\n")
        return TurnResult(text: text, toolCalls: calls, metrics: metrics)
    }

    private func decode(_ block: JSONValue) -> ToolCall {
        let id = block["id"]?.stringValue ?? "", name = block["name"]?.stringValue ?? "", input = block["input"] ?? .object([:])
        do {
            if block["toolset_name"]?.stringValue == "computer" {
                toolsetCalls.insert(id)
                return ToolCall(id: id, kind: .computer([try ComputerAction(claudeMember: name, input: input)], note: nil))
            }
            if ["open_app", "open_url", "window"].contains(name) {
                var action = input
                action["type"] = .string(name)
                return ToolCall(id: id, kind: .computer([try ComputerAction(functionJSON: action)], note: nil))
            }
            return ToolCall(id: id, kind: AssistantTools.decode(name: name, arguments: input))
        } catch {
            return ToolCall(id: id, kind: .invalid(error.localizedDescription))
        }
    }

    /// Builds one user turn: tool results first, which the API requires, then pictures, then the user's words.
    private func content(_ input: [TurnInput]) -> [JSONValue] {
        func image(_ jpeg: Data) -> JSONValue {
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": .string(jpeg.base64EncodedString())]]
        }
        var results: [JSONValue] = [], loose: [JSONValue] = [], words: [JSONValue] = []
        for item in input {
            switch item {
            case .user(let text, let jpeg): words += [["type": "text", "text": .string(text)]] + (jpeg.map { [image($0)] } ?? [])
            case .toolResult(let id, let text, let images, let isError):
                // A failed result may hold only text, so its pictures go next to it instead.
                var block: JSONValue = ["type": "tool_result", "tool_use_id": .string(id), "content": .array([["type": "text", "text": .string(text)]] + (isError ? [] : images.map(image)))]
                if isError {
                    block["is_error"] = true
                    loose += images.map(image)
                }
                if toolsetCalls.contains(id) { block["toolset_name"] = "computer" }
                results.append(block)
            }
        }
        if !loose.isEmpty { loose.insert(["type": "text", "text": "The screen after those steps:"], at: 0) }
        return results + loose + words
    }

    /// Marks the latest two user turns so each step reuses the cached prefix of the previous one.
    private func withCacheBreakpoints(_ messages: [JSONValue]) -> [JSONValue] {
        var result = messages
        for index in messages.indices.filter({ messages[$0]["role"]?.stringValue == "user" }).suffix(2) {
            guard var content = result[index]["content"]?.arrayValue, !content.isEmpty else { continue }
            content[content.count - 1]["cache_control"] = ["type": "ephemeral"]
            result[index]["content"] = .array(content)
        }
        return result
    }

    /// Editing history invalidates later thinking blocks, so they are removed together with the old screenshots.
    private func pruneImages() {
        let pruned = prunedImages(in: messages, max: 60, keep: 4, isImage: { $0["type"]?.stringValue == "image" }, replacement: ["type": "text", "text": .string(AssistantTools.olderScreenshot)])
        guard pruned != messages else { return }
        messages = pruned.map { message in
            guard message["role"]?.stringValue == "assistant", let content = message["content"]?.arrayValue else { return message }
            var copy = message
            let kept = content.filter { !["thinking", "redacted_thinking"].contains($0["type"]?.stringValue) }
            copy["content"] = .array(kept.isEmpty ? [["type": "text", "text": "…"]] : kept)
            return copy
        }
    }

    /// Rebuilds complete content blocks from streaming deltas so thinking signatures survive replay.
    private struct Assembler {
        var blocks: [JSONValue] = []
        var usage: JSONValue = .object([:])
        var stopReason: String?
        var finished = false
        private var partialJSON: [Int: String] = [:]

        mutating func consume(_ event: JSONValue, onEvent: @Sendable (StreamEvent) -> Void) throws -> Bool {
            let index = event["index"]?.intValue ?? 0
            switch event["type"]?.stringValue {
            case "message_start": merge(event["message"]?["usage"])
            case "content_block_start":
                if let block = event["content_block"], index == blocks.count { blocks.append(block) }
            case "content_block_delta":
                guard blocks.indices.contains(index), let delta = event["delta"] else { break }
                switch delta["type"]?.stringValue {
                case "text_delta":
                    append("text", delta, index)
                    if let text = delta["text"]?.stringValue { onEvent(.textDelta(text)) }
                case "thinking_delta": append("thinking", delta, index)
                case "signature_delta": append("signature", delta, index)
                case "input_json_delta": partialJSON[index, default: ""] += delta["partial_json"]?.stringValue ?? ""
                default: break
                }
            case "content_block_stop":
                if let json = partialJSON.removeValue(forKey: index), !json.isEmpty {
                    guard let input = try? JSONValue(parsing: json) else { throw ProviderError(message: "Claude sent an unreadable tool call.", retryable: true) }
                    blocks[index]["input"] = input
                }
            case "message_delta":
                stopReason = event["delta"]?["stop_reason"]?.stringValue ?? stopReason
                merge(event["usage"])
            case "message_stop":
                finished = true
                return true
            case "error": throw ProviderError.from(body: event, status: nil)
            default: break
            }
            return false
        }

        private mutating func append(_ key: String, _ delta: JSONValue, _ index: Int) {
            blocks[index][key] = .string((blocks[index][key]?.stringValue ?? "") + (delta[key]?.stringValue ?? ""))
        }

        private mutating func merge(_ values: JSONValue?) {
            for (key, value) in values?.objectValue ?? [:] { usage[key] = value }
        }
    }
}
