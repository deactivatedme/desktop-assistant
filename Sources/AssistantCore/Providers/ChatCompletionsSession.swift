import Foundation

/// OpenAI-compatible Chat Completions: Gemini's compatibility endpoint, local servers and other gateways.
public actor ChatCompletionsSession: ModelSession {
    public struct Configuration: Sendable {
        public var model: String
        public var baseURL: URL
        public var instructions: String
        public var coordinateSpace: CoordinateSpace
        /// Omitted from the request when nil, since many compatible servers reject it.
        public var effort: ReasoningEffort?
        public var speed: SpeedTier

        public init(model: String, baseURL: URL, instructions: String, coordinateSpace: CoordinateSpace, effort: ReasoningEffort? = nil, speed: SpeedTier = .standard) {
            self.model = model
            self.baseURL = baseURL
            self.instructions = instructions
            self.coordinateSpace = coordinateSpace
            self.effort = effort
            self.speed = speed
        }
    }

    public static let geminiBaseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")!

    public nonisolated let coordinateSpace: CoordinateSpace
    private let configuration: Configuration
    private let http: HTTPClient
    private let apiKey: @Sendable () async throws -> String
    private var messages: [JSONValue] = []

    public init(configuration: Configuration, http: HTTPClient = HTTPClient(), apiKey: @escaping @Sendable () async throws -> String) {
        self.configuration = configuration
        self.http = http
        self.apiKey = apiKey
        coordinateSpace = configuration.coordinateSpace
    }

    public func close() {}
    public func reset() { messages = [] }

    public func send(_ input: [TurnInput], onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws -> TurnResult {
        append(input)
        messages = prunedImages(in: messages, max: 16, keep: 4, isImage: { $0["type"]?.stringValue == "image_url" }, replacement: ["type": "text", "text": .string(AssistantTools.olderScreenshot)])

        var body: JSONValue = [
            "model": .string(configuration.model),
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": .array([["role": "system", "content": .string(configuration.instructions)]] + messages),
            "tools": [
                ["type": "function", "function": ["name": "computer", "description": .string(AssistantTools.computerDescription(coordinateSpace)), "parameters": AssistantTools.computerParameters(coordinateSpace)]],
                ["type": "function", "function": ["name": "draw", "description": .string(AssistantTools.drawDescription(coordinateSpace)), "parameters": AssistantTools.drawParameters]],
                ["type": "function", "function": ["name": "finish", "description": .string(AssistantTools.finishDescription), "parameters": AssistantTools.finishParameters]],
                ["type": "function", "function": ["name": "ask_user", "description": .string(AssistantTools.askDescription), "parameters": AssistantTools.askParameters]],
            ],
        ]
        if let effort = configuration.effort { body["reasoning_effort"] = .string(effort.rawValue) }
        if configuration.speed == .fast { body["service_tier"] = "priority" }

        var headers = ["Accept": "text/event-stream"]
        let key = try await apiKey()
        if !key.isEmpty { headers["Authorization"] = "Bearer \(key)" }
        let request = try URLRequest.post(configuration.baseURL.appending(path: "chat/completions"), body: body, headers: headers)

        let start = ContinuousClock.now
        var metrics = TurnMetrics()
        metrics.requestedSpeed = configuration.speed
        var text = "", calls: [JSONValue] = [], finishReason: String?
        try await http.stream(request) { event in
            if event["error"] != nil { throw ProviderError.from(body: event, status: event["error"]?["code"]?.intValue) }
            metrics.reportedTier = event["service_tier"]?.stringValue ?? metrics.reportedTier
            if let usage = event["usage"], usage != .null {
                metrics.inputTokens = usage["prompt_tokens"]?.intValue ?? 0
                metrics.outputTokens = usage["completion_tokens"]?.intValue ?? 0
            }
            guard let choice = event["choices"]?.arrayValue?.first else { return false }
            finishReason = choice["finish_reason"]?.stringValue ?? finishReason
            guard let delta = choice["delta"] else { return false }
            if metrics.firstEvent == 0 { metrics.firstEvent = start.duration(to: .now).seconds }
            if let piece = delta["content"]?.stringValue, !piece.isEmpty {
                text += piece
                onEvent(.textDelta(piece))
            }
            for piece in delta["tool_calls"]?.arrayValue ?? [] { Self.merge(piece, into: &calls) }
            return false
        }
        guard finishReason != nil else { throw ProviderError(code: "stream_interrupted", message: "The response ended early.", retryable: true) }
        guard finishReason != "length" else { throw ProviderError(code: "response_incomplete", message: "The model ran out of room before finishing.") }
        metrics.total = start.duration(to: .now).seconds

        for index in calls.indices where calls[index]["id"]?.stringValue?.isEmpty ?? true { calls[index]["id"] = .string("call_\(UUID().uuidString.prefix(12))") }
        var message: JSONValue = ["role": "assistant", "content": text.isEmpty ? .null : .string(text)]
        if !calls.isEmpty { message["tool_calls"] = .array(calls) }
        messages.append(message)

        return TurnResult(text: text, toolCalls: calls.map { call in
            let arguments = call["function"]?["arguments"]?.stringValue.flatMap { try? JSONValue(parsing: $0) }
            return ToolCall(
                id: call["id"]?.stringValue ?? "",
                kind: arguments.map { AssistantTools.decode(name: call["function"]?["name"]?.stringValue ?? "", arguments: $0) } ?? .invalid("The arguments were not valid JSON.")
            )
        }, metrics: metrics)
    }

    /// Tool messages may only carry text here, so screenshots follow in a user message.
    private func append(_ input: [TurnInput]) {
        func user(_ text: String, _ images: [Data]) -> JSONValue {
            ["role": "user", "content": .array([["type": "text", "text": .string(text)]] + images.map { ["type": "image_url", "image_url": ["url": dataURL($0)]] })]
        }
        var screenshots: [Data] = [], users: [JSONValue] = []
        for item in input {
            switch item {
            case .user(let text, let image): users.append(user(text, image.map { [$0] } ?? []))
            case .toolResult(let id, let text, let images, _):
                messages.append(["role": "tool", "tool_call_id": .string(id), "content": .string(text)])
                screenshots += images
            }
        }
        if !screenshots.isEmpty { messages.append(user("Screen after those actions:", screenshots)) }
        messages += users
    }

    /// Unknown fields (Gemini's thought signatures in `extra_content`) are kept, because they must be sent back.
    private static func merge(_ piece: JSONValue, into calls: inout [JSONValue]) {
        let index = piece["index"]?.intValue ?? (piece["id"] == nil ? max(calls.count - 1, 0) : calls.count)
        guard index >= 0, index <= calls.count else { return }
        if index == calls.count { calls.append(["type": "function", "function": ["name": "", "arguments": ""]]) }
        for (key, value) in piece.objectValue ?? [:] where key != "index" && value != .null {
            guard key == "function" else {
                calls[index][key] = value
                continue
            }
            var function = calls[index]["function"] ?? .object([:])
            if let name = value["name"]?.stringValue, !name.isEmpty { function["name"] = .string(name) }
            if let arguments = value["arguments"]?.stringValue { function["arguments"] = .string((function["arguments"]?.stringValue ?? "") + arguments) }
            calls[index]["function"] = function
        }
    }
}
