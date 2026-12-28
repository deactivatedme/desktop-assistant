import Foundation
import Network

/// Receives the browser's OAuth redirect on 127.0.0.1. Only one request carrying the expected state is accepted.
final class LoopbackListener: @unchecked Sendable {
    static let path = "/auth/callback"

    private let listener: NWListener
    private let queue = DispatchQueue(label: "desktop-assistant.oauth-callback")
    private let state: String
    private var result: Result<[String: String], Error>?
    private var waiter: CheckedContinuation<[String: String], Error>?
    private(set) var port: UInt16 = 0

    var redirectURI: String { "http://127.0.0.1:\(port)\(Self.path)" }

    init(state: String) throws {
        self.state = state
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            nonisolated(unsafe) var pending: CheckedContinuation<Void, Error>? = ready
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.port = self?.listener.port?.rawValue ?? 0
                    pending?.resume()
                    pending = nil
                case .failed(let error):
                    pending?.resume(throwing: error)
                    pending = nil
                    self?.finish(.failure(error))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.start(queue: queue)
        }
    }

    /// The query parameters of the accepted callback.
    func callback() async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let result = self.result { continuation.resume(with: result) } else { self.waiter = continuation }
                }
            }
        } onCancel: {
            queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    func stop() {
        // Let the confirmation page finish sending before the listener goes away.
        queue.asyncAfter(deadline: .now() + 1) { [listener] in listener.cancel() }
    }

    private func finish(_ value: Result<[String: String], Error>) {
        guard result == nil else { return }
        result = value
        waiter?.resume(with: value)
        waiter = nil
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
        queue.asyncAfter(deadline: .now() + 15) { connection.cancel() }
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let buffer = buffer + (data ?? Data())
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                respond(to: String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection)
            } else if isComplete || error != nil || buffer.count > 32_768 {
                connection.cancel()
            } else {
                read(connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        let host = lines.dropFirst().first { $0.lowercased().hasPrefix("host:") }?.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard request.count == 3, request[0] == "GET", host == "127.0.0.1:\(port)", result == nil,
              let components = URLComponents(string: "http://127.0.0.1:\(port)\(request[1])"), components.path == Self.path else {
            return reply("404 Not Found", "Not found", on: connection)
        }
        let items = components.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        // Repeated parameters and foreign states never complete the pending sign-in.
        guard Set(items.map(\.name)).count == items.count, constantTimeEqual(query["state"] ?? "", state) else {
            return reply("400 Bad Request", "This sign-in link doesn’t match. Return to Desktop Assistant and start again.", on: connection)
        }
        reply("200 OK", "You can close this tab and return to Desktop Assistant.", on: connection)
        finish(.success(query))
    }

    private func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        return a.count == b.count && zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func reply(_ status: String, _ message: String, on connection: NWConnection) {
        let body = "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><title>Desktop Assistant</title><style>body{font:17px system-ui;max-width:32rem;margin:20vh auto;padding:24px;color-scheme:light dark}</style><p>\(message)</p></html>"
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
