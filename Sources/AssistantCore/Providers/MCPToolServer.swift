import Foundation
import Network

/// Offers the assistant's tools to an agent running on this Mac, over the Model Context Protocol (Streamable HTTP).
/// It listens on 127.0.0.1 only, and every request must carry a secret made for this one session.
final class MCPToolServer: @unchecked Sendable {
    struct Reply: Sendable {
        var text: String
        var images: [Data] = []
        var isError = false
    }

    struct Call: Sendable {
        let name: String
        let arguments: JSONValue
        /// Answers the agent. The connection stays open until then, however long the user takes.
        let respond: @Sendable (Reply) -> Void
    }

    let secret = PKCE.randomToken()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "desktop-assistant.mcp")
    private let onCall: @Sendable (Call) -> Void
    private static let limit = 4 * 1024 * 1024

    init(onCall: @escaping @Sendable (Call) -> Void) throws {
        self.onCall = onCall
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// The address to hand to the agent. Starts listening on first use.
    func address() async throws -> String {
        if let port = listener.port, listener.state == .ready { return "http://127.0.0.1:\(port.rawValue)/mcp" }
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            nonisolated(unsafe) var pending: CheckedContinuation<Void, Error>? = ready
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: pending?.resume(); pending = nil
                case .failed(let error): pending?.resume(throwing: error); pending = nil
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return connection.cancel() }
                connection.start(queue: queue)
                read(connection, Data())
            }
            listener.start(queue: queue)
        }
        return "http://127.0.0.1:\(listener.port!.rawValue)/mcp"
    }

    func stop() { listener.cancel() }

    // MARK: HTTP

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            let buffer = buffer + (data ?? Data())
            if let head = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: buffer[..<head.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let headers = Dictionary(lines.dropFirst().compactMap { line -> (String, String)? in
                    guard let colon = line.firstIndex(of: ":") else { return nil }
                    return (line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                }, uniquingKeysWith: { first, _ in first })
                let length = Int(headers["content-length"] ?? "0") ?? 0
                guard length >= 0, length <= Self.limit else { return send(connection, "413 Payload Too Large") }
                let body = buffer[head.upperBound...]
                if body.count >= length { return handle(connection, request: lines[0], headers: headers, body: Data(body.prefix(length))) }
            }
            if isComplete || error != nil || buffer.count > Self.limit + 65_536 { connection.cancel() } else { read(connection, buffer) }
        }
    }

    private func handle(_ connection: NWConnection, request: String, headers: [String: String], body: Data) {
        guard headers["authorization"] == "Bearer \(secret)" else { return send(connection, "401 Unauthorized") }
        guard request.hasPrefix("POST ") else { return send(connection, request.hasPrefix("DELETE ") ? "200 OK" : "405 Method Not Allowed") }
        guard let message = try? JSONValue(parsing: body), let method = message["method"]?.stringValue else { return send(connection, "400 Bad Request") }
        guard let id = message["id"] else { return send(connection, "202 Accepted") }

        @Sendable func answer(_ key: String, _ value: JSONValue) {
            send(connection, "200 OK", (try? JSONValue.object(["jsonrpc": "2.0", "id": id, key: value]).data()) ?? Data())
        }
        switch method {
        case "initialize":
            answer("result", ["protocolVersion": message["params"]?["protocolVersion"] ?? "2025-11-25", "capabilities": ["tools": [:]], "serverInfo": ["name": "desktop", "title": "Desktop Assistant", "version": "1.0"]])
        case "ping": answer("result", [:])
        case "tools/list": answer("result", ["tools": AssistantTools.mcpTools])
        case "tools/call":
            onCall(Call(name: message["params"]?["name"]?.stringValue ?? "", arguments: message["params"]?["arguments"] ?? [:]) { reply in
                let images: [JSONValue] = reply.images.map { ["type": "image", "mimeType": "image/jpeg", "data": .string($0.base64EncodedString())] }
                answer("result", ["content": .array([["type": "text", "text": .string(reply.text)]] + images), "isError": .bool(reply.isError)])
            })
        default: answer("error", ["code": -32601, "message": "Method not found"])
        }
    }

    private func send(_ connection: NWConnection, _ status: String, _ body: Data = Data()) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }
}

extension AssistantTools {
    static let mcpTools: JSONValue = [
        ["name": "computer", "description": .string(computerDescription(.pixels)), "inputSchema": computerParameters(.pixels)],
        ["name": "draw", "description": .string(drawDescription(.pixels)), "inputSchema": drawParameters],
        ["name": "finish", "description": .string(finishDescription), "inputSchema": finishParameters],
        ["name": "ask_user", "description": .string(askDescription), "inputSchema": askParameters],
    ]
}
