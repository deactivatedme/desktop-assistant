import CoreGraphics
import Foundation
import Network
import Synchronization
@testable import AssistantCore

/// Serves canned responses for a unique fake host, and records what was sent to it.
final class StubServer: Sendable {
    struct Reply: Sendable {
        var status = 200
        var body = ""
        static func json(_ value: JSONValue, status: Int = 200) -> Reply { Reply(status: status, body: String(decoding: try! value.data(), as: UTF8.self)) }
        static func events(_ values: [JSONValue]) -> Reply {
            Reply(body: values.map { "event: \($0["type"]?.stringValue ?? "message")\ndata: \(String(decoding: try! $0.data(), as: UTF8.self))\n\n" }.joined())
        }
    }

    struct Request: Sendable {
        let url: URL
        let headers: [String: String]
        let body: Data
        var json: JSONValue { (try? JSONValue(parsing: body)) ?? .null }
        var form: [String: String] {
            let items = URLComponents(string: "?" + String(decoding: body, as: UTF8.self))?.queryItems ?? []
            return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        }
    }

    static let registry = Mutex<[String: StubServer]>([:])

    let host = UUID().uuidString.lowercased() + ".test"
    private let state: Mutex<[Request]> = Mutex([])
    private let handler: @Sendable (Request, Int) -> Reply

    init(handler: @escaping @Sendable (Request, Int) -> Reply) {
        self.handler = handler
        Self.registry.withLock { $0[host] = self }
    }

    var baseURL: URL { URL(string: "https://\(host)")! }
    var requests: [Request] { state.withLock { $0 } }

    var client: HTTPClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return HTTPClient(configuration: configuration)
    }

    func respond(to request: Request) -> Reply {
        let index = state.withLock { $0.append(request); return $0.count - 1 }
        return handler(request, index)
    }
}

final class StubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host()?.hasSuffix(".test") ?? false }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        let server = StubServer.registry.withLock { $0[request.url!.host()!] }!
        let reply = server.respond(to: .init(url: request.url!, headers: request.allHTTPHeaderFields ?? [:], body: body))
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// A real WebSocket server on 127.0.0.1.
final class SocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.websocket")
    private let received: Mutex<[JSONValue]> = Mutex([])
    private let connections: Mutex<Int> = Mutex(0)
    private let handler: @Sendable (JSONValue, Int) -> [JSONValue]?

    var messages: [JSONValue] { received.withLock { $0 } }
    var connectionCount: Int { connections.withLock { $0 } }
    var baseURL: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/v1")! }

    /// Returning nil closes the connection without answering.
    init(handler: @escaping @Sendable (JSONValue, Int) -> [JSONValue]?) async throws {
        self.handler = handler
        let parameters = NWParameters.tcp
        let socket = NWProtocolWebSocket.Options()
        socket.maximumMessageSize = 64 * 1024 * 1024
        parameters.defaultProtocolStack.applicationProtocols.insert(socket, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            nonisolated(unsafe) var pending: CheckedContinuation<Void, Never>? = ready
            listener.stateUpdateHandler = { if case .ready = $0 { pending?.resume(); pending = nil } }
            listener.newConnectionHandler = { [weak self] connection in
                self?.connections.withLock { $0 += 1 }
                connection.start(queue: self!.queue)
                self?.receive(connection)
            }
            listener.start(queue: queue)
        }
    }

    deinit { listener.cancel() }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil, let data, let message = try? JSONValue(parsing: data) else { return connection.cancel() }
            let index = received.withLock { $0.append(message); return $0.count - 1 }
            guard let replies = handler(message, index) else { return connection.cancel() }
            for reply in replies {
                let context = NWConnection.ContentContext(identifier: "reply", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
                connection.send(content: try! reply.data(), contentContext: context, completion: .idempotent)
            }
            receive(connection)
        }
    }
}

final class Recorder: Sendable {
    private let values: Mutex<[StreamEvent]> = Mutex([])
    var onEvent: @Sendable (StreamEvent) -> Void { { event in self.values.withLock { $0.append(event) } } }
    var text: String { values.withLock { $0.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined() } }
    var notices: [String] { values.withLock { $0.compactMap { if case .notice(let t) = $0 { t } else { nil } } } }
}

final class MemoryStore: SecretStore {
    let values: Mutex<[String: Data]> = Mutex([:])
    func read(_ name: String) throws -> Data? { values.withLock { $0[name] } }
    func write(_ data: Data?, name: String) throws { values.withLock { $0[name] = data } }
}

enum OpenAI {
    static func completed(_ output: [JSONValue], id: String = "resp_1", tier: String = "default") -> JSONValue {
        ["type": "response.completed", "response": ["id": .string(id), "service_tier": .string(tier), "output": .array(output), "usage": ["input_tokens": 1200, "output_tokens": 40]]]
    }

    static func message(_ text: String, phase: String = "final_answer") -> JSONValue {
        ["type": "message", "role": "assistant", "phase": .string(phase), "content": [["type": "output_text", "text": .string(text)]]]
    }

    static func computer(_ arguments: String, call: String = "call_1") -> JSONValue {
        ["type": "function_call", "id": "fc_1", "call_id": .string(call), "namespace": "desktop", "name": "computer", "arguments": .string(arguments)]
    }
}

func eventually(timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}
