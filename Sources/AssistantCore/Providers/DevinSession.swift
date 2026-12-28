import Foundation

/// Uses a Devin API key through the Devin CLI, with models from the user's Devin account.
///
/// Devin's REST API starts cloud agents and offers no direct access to models. The documented way for another app to
/// drive Devin on this Mac is the CLI's Agent Client Protocol server. There Devin runs its own loop and calls the
/// assistant's tools, so this session holds each tool call open until the app has carried it out.
public actor DevinSession: ModelSession {
    public struct Configuration: Sendable {
        public var executable: URL
        public var profile: URL
        public var model: String
        public var instructions: String

        public init(executable: URL, profile: URL, model: String, instructions: String) {
            self.executable = executable
            self.profile = profile
            self.model = model
            self.instructions = instructions
        }
    }

    public static let keyHelpURL = URL(string: "https://docs.devin.ai/api-reference/personal-access-tokens")!

    public nonisolated let coordinateSpace = CoordinateSpace.pixels
    private let configuration: Configuration
    private let apiKey: @Sendable () async throws -> String
    private let makeLink: @Sendable (Configuration, _ workspace: URL, _ key: String) -> any AgentLink

    private var link: (any AgentLink)?
    private var server: MCPToolServer?
    private var connecting: Task<Void, Error>?
    private var sessionID: String?
    private var isBriefed = false
    private var stepsSinceBriefing = 0
    private var modelOptions: [ModelInfo] = []

    private var nextID = 0
    private var replies: [Int: CheckedContinuation<JSONValue, Error>] = [:]

    /// The agent's current turn: calls waiting for an answer, words so far, and how it ended.
    private var isTurnActive = false
    /// The app has accepted the end of the task, so anything further the agent tries is turned away.
    private var isConcluded = false
    private var turnEnd: Result<String, ProviderError>?
    private var openCalls: [String: @Sendable (MCPToolServer.Reply) -> Void] = [:]
    private var arrived: [ToolCall] = []
    private var text = ""
    private var firstEvent: ContinuousClock.Instant?
    private var onEvent: @Sendable (StreamEvent) -> Void = { _ in }
    private var waiter: CheckedContinuation<Void, Never>?

    public init(configuration: Configuration, apiKey: @escaping @Sendable () async throws -> String) {
        self.init(configuration: configuration, apiKey: apiKey) { DevinProcess(executable: $0.executable, profile: $0.profile, workspace: $1, model: $0.model, apiKey: $2) }
    }

    init(configuration: Configuration, apiKey: @escaping @Sendable () async throws -> String, makeLink: @escaping @Sendable (Configuration, URL, String) -> any AgentLink) {
        self.configuration = configuration
        self.apiKey = apiKey
        self.makeLink = makeLink
    }

    /// Where the Devin CLI usually lives, including the copy inside Devin Desktop.
    public static func findExecutable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/devin", "/opt/homebrew/bin/devin", "/usr/local/bin/devin", "/Applications/Devin.app/Contents/Resources/app/extensions/windsurf/devin/bin/devin"]
            .first(where: FileManager.default.isExecutableFile).map { URL(fileURLWithPath: $0) }
    }

    // MARK: Session

    public func prepare() async { try? await connect() }

    /// The models this account offers, as reported by Devin.
    public func models() async throws -> [ModelInfo] {
        try await connect()
        return modelOptions
    }

    public func reset() async {
        await cancelTurn()
        sessionID = nil
        isBriefed = false
    }

    public func close() {
        for respond in openCalls.values { respond(.init(text: "The session was closed.", isError: true)) }
        openCalls = [:]
        link?.stop()
        link = nil
        server?.stop()
        server = nil
        sessionID = nil
        isBriefed = false
        isTurnActive = false
        failReplies(CancellationError())
    }

    public func send(_ input: [TurnInput], onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws -> TurnResult {
        let start = ContinuousClock.now
        self.onEvent = onEvent
        (text, arrived, firstEvent) = ("", [], nil)
        try await connect()

        var results: [(id: String, reply: MCPToolServer.Reply)] = [], words: [String] = [], pictures: [Data] = []
        for item in input {
            switch item {
            case .toolResult(let id, let text, let images, let isError): results.append((id, .init(text: text, images: images, isError: isError)))
            case .user(let text, let image):
                words.append(text)
                if let image { pictures.append(image) }
            }
        }
        if isTurnActive, results.contains(where: { openCalls[$0.id] != nil }) {
            // The agent is mid-turn, so anything the user said travels with the last result.
            if let last = results.indices.last {
                results[last].reply.text += words.map { "\n\nMessage from the user:\n\($0)" }.joined()
                results[last].reply.images += pictures
                // Devin condenses long conversations by itself, which could drop the user's instructions.
                stepsSinceBriefing += 1
                if stepsSinceBriefing >= 25 {
                    stepsSinceBriefing = 0
                    results[last].reply.text += "\n\nReminder of your standing instructions:\n\(configuration.instructions)"
                }
            }
            answer(results)
        } else if !isTurnActive || !input.isEmpty {
            if isTurnActive { await cancelTurn() }
            // Results whose turn is already over are passed on as plain context.
            words = results.map { "Result of your last step: \($0.reply.text)" } + words
            try await prompt(words.isEmpty ? ["Continue."] : words, pictures)
        }

        await withTaskCancellationHandler {
            await waitForNews()
        } onCancel: {
            Task { await self.interrupt() }
        }
        if Task.isCancelled {
            await cancelTurn()
            throw CancellationError()
        }
        if !arrived.isEmpty { try? await Task.sleep(for: .milliseconds(30)) } // Lets parallel calls arrive together.
        if arrived.isEmpty, case .failure(let error)? = turnEnd { throw error }

        var metrics = TurnMetrics()
        metrics.transport = "Devin CLI"
        metrics.total = start.duration(to: .now).seconds
        metrics.firstEvent = firstEvent.map { start.duration(to: $0).seconds } ?? metrics.total
        defer { arrived = [] }
        return TurnResult(text: text.trimmingCharacters(in: .whitespacesAndNewlines), toolCalls: arrived, metrics: metrics)
    }

    /// Lets the agent end its turn once the app has accepted that the task is over.
    public func conclude(_ results: [TurnInput]) async -> Bool {
        isConcluded = true
        answer(results.compactMap { if case .toolResult(let id, let text, let images, let isError) = $0 { (id, .init(text: text, images: images, isError: isError)) } else { nil } })
        return true
    }

    private func answer(_ results: [(id: String, reply: MCPToolServer.Reply)]) {
        for (id, reply) in results { openCalls.removeValue(forKey: id)?(reply) }
    }

    private func prompt(_ words: [String], _ pictures: [Data]) async throws {
        guard let sessionID else { throw ProviderError(message: "Devin isn’t connected.", retryable: true) }
        var blocks: [JSONValue] = []
        if !isBriefed {
            blocks.append(["type": "text", "text": .string("""
                You are working inside another app, Desktop Assistant, on the user's Mac. Use only its tools: computer, draw, ask_user and finish (from the "desktop" MCP server). \
                Do not use a shell, files, the web or subagents; they are switched off. Every tool result includes a current screenshot when one is needed.

                \(configuration.instructions)
                """)])
            isBriefed = true
            stepsSinceBriefing = 0
        }
        blocks += words.map { ["type": "text", "text": .string($0)] }
        blocks += pictures.map { ["type": "image", "mimeType": "image/jpeg", "data": .string($0.base64EncodedString())] }
        isTurnActive = true
        isConcluded = false
        turnEnd = nil
        let request: JSONValue = ["sessionId": .string(sessionID), "prompt": .array(blocks)]
        Task {
            do {
                let response = try await call("session/prompt", request)
                endTurn(response["stopReason"]?.stringValue == "refusal" ? .failure(ProviderError(code: "refusal", message: "The model declined this request.")) : .success(response["stopReason"]?.stringValue ?? "end_turn"))
            } catch {
                endTurn(.failure(error as? ProviderError ?? ProviderError(code: "devin_stopped", message: "Devin stopped unexpectedly.")))
            }
        }
    }

    private func endTurn(_ result: Result<String, ProviderError>) {
        isTurnActive = false
        turnEnd = result
        openCalls = [:]
        wake()
    }

    /// Stops the agent's turn and waits briefly for it to acknowledge.
    private func cancelTurn() async {
        guard isTurnActive, let sessionID else { return }
        for respond in openCalls.values { respond(.init(text: "Stopped by the user.", isError: true)) }
        openCalls = [:]
        try? link?.send(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": .string(sessionID)]])
        for _ in 0..<60 where isTurnActive { try? await Task.sleep(for: .milliseconds(50)) }
        // An agent that won't stop is replaced.
        if isTurnActive { close() }
    }

    private func waitForNews() async {
        while arrived.isEmpty, isTurnActive, !Task.isCancelled { await withCheckedContinuation { waiter = $0 } }
    }

    private func wake() {
        waiter?.resume()
        waiter = nil
    }

    private func interrupt() { wake() }

    // MARK: Connection

    private func connect() async throws {
        if link != nil, sessionID != nil { return }
        if let connecting { return try await connecting.value }
        let task = Task { try await open() }
        connecting = task
        defer { connecting = nil }
        do { try await task.value } catch {
            close()
            throw error
        }
    }

    private func open() async throws {
        let key = try await apiKey()
        let workspace = configuration.profile.appending(path: "workspace")
        if link == nil {
            try writeProfile(workspace)
            let server = try MCPToolServer { [weak self] call in Task { await self?.received(call) } }
            self.server = server
            let link = makeLink(configuration, workspace, key)
            self.link = link
            // Kept in order: a turn's last words must not overtake the end of the turn.
            let (messages, continuation) = AsyncStream.makeStream(of: JSONValue.self)
            Task { [weak self] in for await message in messages { await self?.received(message) } }
            do {
                try link.start(onMessage: { continuation.yield($0) }, onExit: { [weak self] in
                    continuation.finish()
                    Task { await self?.exited() }
                })
            } catch {
                throw ProviderError(code: "devin_missing", message: "The Devin CLI couldn’t be started: \(error.localizedDescription)")
            }
            _ = try await call("initialize", [
                "protocolVersion": 1,
                "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false],
                "clientInfo": ["name": "desktop-assistant", "title": "Desktop Assistant", "version": "1.0"],
            ])
        }
        guard let server else { return }
        let address = try await server.address()
        let session = try await call("session/new", ["cwd": .string(workspace.path), "mcpServers": [[
            "type": "http", "name": "desktop", "url": .string(address), "headers": [["name": "Authorization", "value": .string("Bearer \(server.secret)")]],
        ]]])
        guard let id = session["sessionId"]?.stringValue else { throw ProviderError(message: "Devin didn’t start a session.", retryable: true) }
        sessionID = id
        let option = session["configOptions"]?.arrayValue?.first { $0["category"]?.stringValue == "model" || $0["id"]?.stringValue == "model" }
        let listed = (option?["options"]?.arrayValue ?? []).flatMap { $0["options"]?.arrayValue ?? [$0] }
        modelOptions = listed.compactMap { item in item["value"]?.stringValue.map { ModelInfo(id: $0, name: item["name"]?.stringValue ?? $0, note: item["description"]?.stringValue) } }
        // Short names such as "opus" were resolved when the CLI started; exact choices are set here.
        if let option = option?["id"]?.stringValue, modelOptions.contains(where: { $0.id == configuration.model }) {
            _ = try await call("session/set_config_option", ["sessionId": .string(id), "configId": .string(option), "value": .string(configuration.model)])
        }
    }

    /// Switches off everything except the assistant's own tools, and all importing of the user's other setups.
    private func writeProfile(_ workspace: URL) throws {
        let folder = configuration.profile.appending(path: "devin")
        for url in [folder, workspace] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        let sources = ["agents_standard", "cursor", "windsurf", "claude", "copilot", "codex", "kiro", "opencode", "zed", "cloud"]
        let settings: JSONValue = [
            "read_config_from": .object(Dictionary(uniqueKeysWithValues: sources.map { ($0, .bool(false)) })),
            "permissions": ["allow": ["mcp__desktop__*"], "deny": ["read", "edit", "grep", "glob", "exec", "Fetch(*)"]],
            "subagents_enabled": false,
        ]
        try settings.data().write(to: folder.appending(path: "config.json"), options: .atomic)
    }

    // MARK: Messages

    private func call(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        guard let link else { throw ProviderError(code: "devin_stopped", message: "Devin stopped unexpectedly.") }
        nextID += 1
        let id = nextID
        return try await withCheckedThrowingContinuation { continuation in
            replies[id] = continuation
            do {
                try link.send(["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": params])
            } catch {
                replies.removeValue(forKey: id)?.resume(throwing: ProviderError(code: "devin_stopped", message: "Devin stopped unexpectedly."))
            }
        }
    }

    private func received(_ message: JSONValue) {
        guard let method = message["method"]?.stringValue else {
            guard let id = message["id"]?.intValue, let continuation = replies.removeValue(forKey: id) else { return }
            if let error = message["error"] { continuation.resume(throwing: Self.error(error)) } else { continuation.resume(returning: message["result"] ?? [:]) }
            return
        }
        if let id = message["id"] {
            // The assistant's own tools are pre-approved, so any request here is for something that is switched off.
            let reject = message["params"]?["options"]?.arrayValue?.first { $0["kind"]?.stringValue == "reject_once" }?["optionId"]
            let body: (String, JSONValue) = method == "session/request_permission"
                ? ("result", ["outcome": reject.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]])
                : ("error", ["code": -32601, "message": "Not supported"])
            try? link?.send(.object(["jsonrpc": "2.0", "id": id, body.0: body.1]))
            return
        }
        guard method == "session/update", message["params"]?["sessionId"]?.stringValue == sessionID, let update = message["params"]?["update"],
              update["sessionUpdate"]?.stringValue == "agent_message_chunk", let piece = update["content"]?["text"]?.stringValue else { return }
        firstEvent = firstEvent ?? .now
        text += piece
        onEvent(.textDelta(piece))
    }

    private func received(_ call: MCPToolServer.Call) {
        guard isTurnActive, !isConcluded else { return call.respond(.init(text: "The task has ended. Do nothing more.", isError: true)) }
        firstEvent = firstEvent ?? .now
        let id = UUID().uuidString
        openCalls[id] = call.respond
        arrived.append(ToolCall(id: id, kind: AssistantTools.decode(name: call.name, arguments: call.arguments)))
        wake()
    }

    private func exited() {
        guard link != nil else { return }
        link = nil
        sessionID = nil
        isBriefed = false
        server?.stop()
        server = nil
        failReplies(ProviderError(code: "devin_stopped", message: "Devin stopped unexpectedly."))
    }

    private func failReplies(_ error: any Error) {
        let waiting = replies.values
        replies = [:]
        for continuation in waiting { continuation.resume(throwing: error) }
    }

    static func error(_ json: JSONValue) -> ProviderError {
        let text = json["message"]?.stringValue ?? "Devin couldn’t complete the request.", lower = text.lowercased()
        if json["code"]?.intValue == -32000 || lower.contains("authentication") || lower.contains("api key") {
            return ProviderError(code: "devin_auth", message: "Devin rejected this API key. Use a personal access token or service user key that starts with cog_.", recovery: .checkKey)
        }
        let isBusy = ["rate limit", "overloaded", "timed out", "timeout", "unavailable", "connection"].contains(where: lower.contains)
        return ProviderError(code: "devin_error", message: "Devin: \(text.prefix(300))", retryable: isBusy)
    }
}
