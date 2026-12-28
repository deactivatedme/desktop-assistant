import Foundation

public enum TurnInput: Sendable {
    case user(text: String, image: Data?)
    case toolResult(callID: String, text: String, images: [Data], isError: Bool)
}

public enum FinishStatus: String, Sendable, CaseIterable { case done, blocked }

public struct ToolCall: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case computer([ComputerAction], note: String?)
        case draw(Sketch)
        case finish(FinishStatus, message: String)
        case askUser(question: String, isConfirmation: Bool)
        case invalid(String)
    }

    public let id: String
    public let kind: Kind

    public init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }
}

public struct TurnMetrics: Sendable, Equatable {
    public var requestedSpeed: SpeedTier = .standard
    /// The tier named by the server. ChatGPT-plan responses have been observed to say "default" even when accelerated.
    public var reportedTier: String?
    public var transport = "HTTP"
    public var firstEvent: TimeInterval = 0
    public var total: TimeInterval = 0
    public var inputTokens = 0
    public var outputTokens = 0

    public init() {}
}

public struct TurnResult: Sendable {
    public var text: String
    public var toolCalls: [ToolCall]
    /// False when the model only sent a progress remark and expects to continue.
    public var isFinal: Bool
    public var metrics: TurnMetrics

    public init(text: String, toolCalls: [ToolCall], isFinal: Bool = true, metrics: TurnMetrics = TurnMetrics()) {
        self.text = text
        self.toolCalls = toolCalls
        self.isFinal = isFinal
        self.metrics = metrics
    }
}

public enum StreamEvent: Sendable {
    case textDelta(String)
    case notice(String)
}

/// One conversation with a model. Input is recorded before the request is made, so a cancelled or failed turn
/// can be retried with `send([])` or continued with additional input.
public protocol ModelSession: Sendable {
    var coordinateSpace: CoordinateSpace { get }
    func send(_ input: [TurnInput], onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws -> TurnResult
    func prepare() async
    /// Forgets the conversation, so a long task can continue from a short summary.
    func reset() async
    /// Hands over the last results when a task ends. Returns false if they should lead the next request instead.
    func conclude(_ results: [TurnInput]) async -> Bool
    func close() async
}

extension ModelSession {
    public func prepare() async {}
    public func conclude(_ results: [TurnInput]) async -> Bool { false }
}

public struct ProviderError: Error, LocalizedError, Sendable, Equatable {
    public enum Recovery: Sendable { case none, manageUsage, signIn, checkKey }

    public var code: String?
    public var message: String
    public var status: Int?
    public var param: String?
    public var requestID: String?
    public var retryable: Bool
    public var recovery: Recovery

    public init(code: String? = nil, message: String, status: Int? = nil, param: String? = nil, requestID: String? = nil, retryable: Bool = false, recovery: Recovery = .none) {
        self.code = code
        self.message = message
        self.status = status
        self.param = param
        self.requestID = requestID
        self.retryable = retryable
        self.recovery = recovery
    }

    public var errorDescription: String? { message }

    private static let planMessages: [String: (String, Bool, Recovery)] = [
        "subscription_sharing_user_not_eligible": ("Your ChatGPT account or workspace can’t share its plan with apps. Use an API key instead.", false, .none),
        "subscription_sharing_usage_limit_exceeded": ("A ChatGPT usage limit was reached. It may be your plan’s limit or the one set for this app.", false, .manageUsage),
        "subscription_sharing_usage_unavailable": ("ChatGPT couldn’t check your usage. Try again shortly.", true, .none),
        "subscription_sharing_route_not_supported": ("ChatGPT plan usage doesn’t support this request.", false, .none),
        "subscription_sharing_invalid_user": ("ChatGPT couldn’t validate this account. Sign in again.", false, .signIn),
        "subscription_sharing_user_unavailable": ("Your ChatGPT account is temporarily unavailable. Try again shortly.", true, .none),
        "chatpass_v2_scope_not_authorized": ("ChatGPT plan usage wasn’t granted to this app. Sign in again and allow it.", false, .signIn),
        "chatpass_v2_invalid_authorization_context": ("ChatGPT plan usage wasn’t granted to this app. Sign in again and allow it.", false, .signIn),
    ]

    /// Understands `{"error": {...}}`, `{"detail": "..."}`, OAuth's `{"error": "code"}` and Gemini's `[{"error": {...}}]`.
    public static func from(body: JSONValue?, status: Int?, requestID: String? = nil, isPlan: Bool = false) -> ProviderError {
        let root = body?.arrayValue?.first ?? body
        let error = root?["error"]
        let detail = error?.objectValue != nil ? error : root
        let code = detail?["code"]?.stringValue ?? error?.stringValue ?? detail?["type"]?.stringValue
        let text = detail?["message"]?.stringValue ?? root?["error_description"]?.stringValue ?? root?["detail"]?.stringValue
        var result = ProviderError(code: code, message: "", status: status, param: detail?["param"]?.stringValue, requestID: requestID)
        if let code, let known = planMessages[code] {
            (result.message, result.retryable, result.recovery) = known
            return result
        }
        let quota = code == "insufficient_quota" || code == "billing_hard_limit_reached"
        result.retryable = (status == 408 || status == 409 || status == 429 || (status ?? 0) >= 500 || code == "overloaded_error" || code == "server_error" || code == "rate_limit_exceeded") && !quota
        if status == 401 { result.recovery = isPlan ? .signIn : .checkKey }
        let fallback = switch status {
        case 401: isPlan ? "ChatGPT didn’t accept this sign-in. Sign in again." : "The provider rejected this API key."
        case 403: "The provider refused this request (permission or region policy)."
        case 404: "This model or endpoint isn’t available to your account."
        case 429: "Too many requests. Wait a moment and try again."
        case .some(500...): "The provider is temporarily unavailable."
        default: "The provider couldn’t complete the request."
        }
        result.message = text.map { "\(fallback) \($0)" } ?? fallback
        return result
    }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate {
    /// A redirect could forward a bearer token or screenshot to another host.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
}

public struct HTTPClient: Sendable {
    let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 1800
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    public func json(_ request: URLRequest, isPlan: Bool = false) async throws -> JSONValue {
        let (data, response) = try await mapNetworkErrors { try await session.data(for: request) }
        let http = response as? HTTPURLResponse
        let body = try? JSONValue(parsing: data)
        guard let http, http.statusCode == 200 else {
            throw ProviderError.from(body: body, status: http?.statusCode, requestID: http?.value(forHTTPHeaderField: "x-request-id"), isPlan: isPlan)
        }
        guard let body else { throw ProviderError(message: "The server returned an unreadable response.", retryable: true) }
        return body
    }

    /// Streams the JSON payload of each server-sent event until the handler returns true or the stream ends.
    nonisolated(nonsending) func stream(_ request: URLRequest, isPlan: Bool = false, handle: (JSONValue) throws -> Bool) async throws {
        let (bytes, response) = try await mapNetworkErrors { try await session.bytes(for: request) }
        let http = response as? HTTPURLResponse
        guard http?.statusCode == 200 else {
            var data = Data()
            for try await byte in bytes.prefix(65_536) { data.append(byte) }
            throw ProviderError.from(body: try? JSONValue(parsing: data), status: http?.statusCode, requestID: http?.value(forHTTPHeaderField: "x-request-id"), isPlan: isPlan)
        }
        var parser = SSEParser()
        try await mapNetworkErrors {
            for try await byte in bytes {
                guard let payload = parser.append(byte) else { continue }
                guard payload != Data("[DONE]".utf8) else { return }
                guard let event = try? JSONValue(parsing: payload) else {
                    throw ProviderError(message: "The response stream contained an unreadable event.", retryable: true)
                }
                if try handle(event) { return }
            }
        }
        try Task.checkCancellation()
    }

    private nonisolated(nonsending) func mapNetworkErrors<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            throw ProviderError(code: "network_error", message: "Couldn’t reach the provider: \(error.localizedDescription)", retryable: true)
        }
    }
}

/// Splits on LF bytes only. `URLSession.AsyncBytes.lines` also splits on U+2028, which is legal inside JSON strings.
struct SSEParser {
    private var line = Data()
    private var payload = Data()

    mutating func append(_ byte: UInt8) -> Data? {
        guard byte == 0x0A else {
            line.append(byte)
            return nil
        }
        defer { line.removeAll(keepingCapacity: true) }
        if line.last == 0x0D { line.removeLast() }
        if line.isEmpty {
            defer { payload.removeAll(keepingCapacity: true) }
            return payload.isEmpty ? nil : payload
        }
        if line.starts(with: Data("data:".utf8)) {
            var value = line.dropFirst(5)
            if value.first == 0x20 { value = value.dropFirst() }
            if !payload.isEmpty { payload.append(0x0A) }
            payload.append(value)
        }
        return nil
    }
}

extension URLRequest {
    static func post(_ url: URL, body: JSONValue, headers: [String: String]) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try body.data()
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }
}

func dataURL(_ jpeg: Data) -> JSONValue { .string("data:image/jpeg;base64," + jpeg.base64EncodedString()) }
