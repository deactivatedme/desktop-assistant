import Foundation

/// OpenAI Responses API, used both with an API key and with a Sign in with ChatGPT access token.
///
/// The plan route rejects the native `computer` tool, so both use the same namespaced function tools.
public actor ResponsesSession: ModelSession {
    public struct Configuration: Sendable {
        public var model: String
        public var effort: ReasoningEffort
        public var speed: SpeedTier
        public var instructions: String
        public var isPlan: Bool
        public var baseURL: URL
        /// A persistent WebSocket avoids resending history each step. HTTP is used if the socket can't open.
        public var useWebSocket: Bool

        public init(model: String, effort: ReasoningEffort, speed: SpeedTier, instructions: String, isPlan: Bool, baseURL: URL = URL(string: "https://api.openai.com/v1")!, useWebSocket: Bool) {
            self.model = model
            self.effort = effort
            self.speed = speed
            self.instructions = instructions
            self.isPlan = isPlan
            self.baseURL = baseURL
            self.useWebSocket = useWebSocket
        }
    }

    public nonisolated let coordinateSpace = CoordinateSpace.pixels
    private var configuration: Configuration
    private let http: HTTPClient
    private let credential: @Sendable () async throws -> String
    private var history: [JSONValue] = []

    private var socket: URLSessionWebSocketTask?
    private var previousResponseID: String?
    /// How much of `history` the open socket's previous response already covers.
    private var coveredCount = 0

    private static let maxImages = 24
    private static let keptImages = 4

    public init(configuration: Configuration, http: HTTPClient = HTTPClient(), credential: @escaping @Sendable () async throws -> String) {
        self.configuration = configuration
        self.http = http
        self.credential = credential
    }

    public func send(_ input: [TurnInput], onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws -> TurnResult {
        history += input.map { Self.wire($0, model: configuration.model) }
        do {
            return try await perform(onEvent)
        } catch let error as ProviderError where configuration.speed != .standard && Self.rejectsTier(error) {
            onEvent(.notice("\(configuration.speed.title) isn’t accepted for \(configuration.model) on this account, so this task continues at Standard speed."))
            configuration.speed = .standard
            return try await perform(onEvent)
        }
    }

    public func close() {
        dropSocket()
    }

    public func reset() {
        history = []
        previousResponseID = nil
        coveredCount = 0
    }

    public func prepare() async {
        if configuration.useWebSocket { _ = try? await openSocket() }
    }

    private func perform(_ onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws -> TurnResult {
        var collector = Collector(onEvent: onEvent)
        if configuration.useWebSocket {
            do {
                try await overSocket(&collector)
            } catch is SocketUnavailable {
                configuration.useWebSocket = false
                onEvent(.notice("The low-latency connection couldn’t open; using HTTP instead."))
                collector = Collector(onEvent: onEvent)
                try await overHTTP(&collector)
            }
        } else {
            try await overHTTP(&collector)
        }
        guard let response = collector.completed else {
            dropSocket()
            throw ProviderError(code: "stream_interrupted", message: "The response ended early.", retryable: true)
        }
        // Some routes leave `output` empty in the final event when nothing is stored.
        let finalOutput = response["output"]?.arrayValue ?? []
        let output = finalOutput.isEmpty ? collector.items : finalOutput
        history += output
        coveredCount = history.count
        previousResponseID = socket == nil ? nil : response["id"]?.stringValue
        return result(output, response, collector)
    }

    // MARK: Transports

    private func body(input: [JSONValue]) -> JSONValue {
        var body: JSONValue = [
            "model": .string(configuration.model),
            "instructions": .string(configuration.instructions),
            "input": .array(input),
            "tools": [[
                "type": "namespace",
                "name": .string(AssistantTools.namespace),
                "description": "See and operate the user's Mac, and ask the user questions.",
                "tools": [
                    ["type": "function", "name": "computer", "description": .string(AssistantTools.computerDescription(coordinateSpace)), "parameters": AssistantTools.computerParameters(coordinateSpace), "strict": false],
                    ["type": "function", "name": "draw", "description": .string(AssistantTools.drawDescription(coordinateSpace)), "parameters": AssistantTools.drawParameters, "strict": false],
                    ["type": "function", "name": "finish", "description": .string(AssistantTools.finishDescription), "parameters": AssistantTools.finishParameters, "strict": false],
                    ["type": "function", "name": "ask_user", "description": .string(AssistantTools.askDescription), "parameters": AssistantTools.askParameters, "strict": false],
                ],
            ]],
            "parallel_tool_calls": false,
            "reasoning": ["effort": .string(configuration.effort.rawValue)],
            "store": false,
        ]
        switch configuration.speed {
        case .standard: break
        // The plan route accepts "priority" but has been reported to refuse its alias "fast".
        case .fast: body["service_tier"] = "priority"
        case .ultrafast: body["service_tier"] = "ultrafast"
        }
        return body
    }

    private func overHTTP(_ collector: inout Collector) async throws {
        pruneImages()
        var body = body(input: history)
        body["stream"] = true
        let request = try URLRequest.post(configuration.baseURL.appending(path: "responses"), body: body, headers: [
            "Authorization": "Bearer \(try await credential())", "Accept": "text/event-stream",
        ])
        var local = collector
        try await http.stream(request, isPlan: configuration.isPlan) { try local.consume($0, isPlan: configuration.isPlan) }
        collector = local
    }

    private struct SocketUnavailable: Error {}

    private func overSocket(_ collector: inout Collector) async throws {
        for attempt in 0... {
            let reused = socket != nil
            let task = try await openSocket()
            do {
                try await exchange(task, &collector)
                collector.metrics.transport = "WebSocket"
                return
            } catch {
                dropSocket()
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                let provider = error as? ProviderError
                let lostState = ["previous_response_not_found", "websocket_connection_limit_reached"].contains(provider?.code)
                // An idle socket may have been closed by the server; reopening replays the full history once.
                if attempt == 0, lostState || (reused && provider == nil && !collector.receivedAny) { continue }
                if let provider { throw provider }
                if !collector.receivedAny { throw SocketUnavailable() }
                throw ProviderError(code: "stream_interrupted", message: "The connection was interrupted.", retryable: true)
            }
        }
    }

    private func openSocket() async throws -> URLSessionWebSocketTask {
        if let socket, socket.state == .running { return socket }
        dropSocket()
        var components = URLComponents(url: configuration.baseURL.appending(path: "responses"), resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(try await credential())", forHTTPHeaderField: "Authorization")
        let task = http.session.webSocketTask(with: request)
        task.maximumMessageSize = 64 * 1024 * 1024
        task.resume()
        socket = task
        return task
    }

    private func exchange(_ task: URLSessionWebSocketTask, _ collector: inout Collector) async throws {
        if previousResponseID == nil { pruneImages() }
        var message = body(input: previousResponseID == nil ? history : Array(history[coveredCount...]))
        message["type"] = "response.create"
        if let previousResponseID { message["previous_response_id"] = .string(previousResponseID) }
        let text = String(decoding: try message.data(), as: UTF8.self)
        var local = collector
        defer { collector = local }
        try await withTaskCancellationHandler {
            try await task.send(.string(text))
            while true {
                let data = switch try await task.receive() {
                case .string(let text): Data(text.utf8)
                case .data(let data): data
                @unknown default: Data()
                }
                if try local.consume(try JSONValue(parsing: data), isPlan: configuration.isPlan) { return }
            }
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    private func dropSocket() {
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        previousResponseID = nil
        coveredCount = 0
    }

    // MARK: Translation

    private struct Collector {
        let onEvent: @Sendable (StreamEvent) -> Void
        let start = ContinuousClock.now
        var metrics = TurnMetrics()
        var items: [JSONValue] = []
        var completed: JSONValue?
        var receivedAny = false

        init(onEvent: @escaping @Sendable (StreamEvent) -> Void) { self.onEvent = onEvent }

        /// Returns true once the response is complete.
        mutating func consume(_ event: JSONValue, isPlan: Bool) throws -> Bool {
            receivedAny = true
            switch event["type"]?.stringValue {
            case "response.output_text.delta":
                markFirst()
                if let delta = event["delta"]?.stringValue { onEvent(.textDelta(delta)) }
            case "response.function_call_arguments.delta", "response.output_item.added": markFirst()
            case "response.output_item.done":
                if let item = event["item"] { items.append(item) }
            case "response.completed":
                completed = event["response"] ?? .object([:])
                metrics.total = start.duration(to: .now).seconds
                return true
            case "response.failed":
                throw ProviderError.from(body: event["response"], status: event["response"]?["status_code"]?.intValue, isPlan: isPlan)
            case "error":
                throw ProviderError.from(body: event, status: event["status"]?.intValue, isPlan: isPlan)
            case "response.incomplete":
                let reason = event["response"]?["incomplete_details"]?["reason"]?.stringValue ?? "unknown reason"
                throw ProviderError(code: "response_incomplete", message: "The model stopped before finishing (\(reason)).")
            default: break
            }
            return false
        }

        private mutating func markFirst() {
            if metrics.firstEvent == 0 { metrics.firstEvent = start.duration(to: .now).seconds }
        }
    }

    private func result(_ output: [JSONValue], _ response: JSONValue, _ collector: Collector) -> TurnResult {
        var metrics = collector.metrics
        metrics.requestedSpeed = configuration.speed
        metrics.reportedTier = response["service_tier"]?.stringValue
        metrics.inputTokens = response["usage"]?["input_tokens"]?.intValue ?? 0
        metrics.outputTokens = response["usage"]?["output_tokens"]?.intValue ?? 0
        var text: [String] = [], calls: [ToolCall] = [], isFinal = false
        for item in output {
            switch item["type"]?.stringValue {
            case "message":
                text += (item["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue ?? $0["refusal"]?.stringValue }
                if item["phase"]?.stringValue != "commentary" { isFinal = true }
            case "function_call":
                let arguments = item["arguments"]?.stringValue.flatMap { try? JSONValue(parsing: $0) }
                calls.append(ToolCall(
                    id: item["call_id"]?.stringValue ?? "",
                    kind: arguments.map { AssistantTools.decode(name: item["name"]?.stringValue ?? "", arguments: $0) } ?? .invalid("The arguments were not valid JSON.")
                ))
            default: break
            }
        }
        return TurnResult(text: text.joined(separator: "\n"), toolCalls: calls, isFinal: isFinal, metrics: metrics)
    }

    private static func wire(_ input: TurnInput, model: String) -> JSONValue {
        func image(_ jpeg: Data) -> JSONValue {
            ["type": "input_image", "image_url": dataURL(jpeg), "detail": ModelCatalog.supportsOriginalDetail(model) ? "original" : "auto"]
        }
        switch input {
        case .user(let text, let jpeg):
            return ["type": "message", "role": "user", "content": .array([["type": "input_text", "text": .string(text)]] + (jpeg.map { [image($0)] } ?? []))]
        case .toolResult(let id, let text, let images, _):
            return ["type": "function_call_output", "call_id": .string(id), "output": .array([["type": "input_text", "text": .string(text)]] + images.map(image))]
        }
    }

    /// Drops old screenshots in bulk, since each edit to earlier history costs prompt-cache reuse.
    private func pruneImages() {
        history = prunedImages(in: history, max: Self.maxImages, keep: Self.keptImages, isImage: { $0["type"]?.stringValue == "input_image" }, replacement: ["type": "input_text", "text": .string(AssistantTools.olderScreenshot)])
    }

    private static func rejectsTier(_ error: ProviderError) -> Bool {
        guard error.status == nil || error.status == 400 || error.status == 403 else { return false }
        return error.param == "service_tier" || error.message.contains("service_tier")
    }
}

extension Duration {
    var seconds: TimeInterval { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

/// Replaces all but the newest images once there are more than `max`, at any nesting depth.
func prunedImages(in items: [JSONValue], max: Int, keep: Int, isImage: (JSONValue) -> Bool, replacement: JSONValue) -> [JSONValue] {
    func count(_ value: JSONValue) -> Int {
        if isImage(value) { return 1 }
        switch value {
        case .array(let values): return values.reduce(0) { $0 + count($1) }
        case .object(let values): return values.values.reduce(0) { $0 + count($1) }
        default: return 0
        }
    }
    let total = items.reduce(0) { $0 + count($1) }
    guard total > max else { return items }
    var remaining = total - keep
    func strip(_ value: JSONValue) -> JSONValue {
        guard remaining > 0 else { return value }
        if isImage(value) {
            remaining -= 1
            return replacement
        }
        switch value {
        case .array(let values): return .array(values.map(strip))
        case .object(let values):
            // Only containers that can hold content need rewriting.
            var copy = values
            for key in ["content", "output"] { if let child = values[key] { copy[key] = strip(child) } }
            return .object(copy)
        default: return value
        }
    }
    return items.map(strip)
}
