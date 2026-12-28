import Foundation

/// A two-way JSON-RPC conversation with an agent, one message per line.
protocol AgentLink: AnyObject, Sendable {
    func start(onMessage: @escaping @Sendable (JSONValue) -> Void, onExit: @escaping @Sendable () -> Void) throws
    func send(_ message: JSONValue) throws
    func stop()
}

/// Runs `devin acp`, the Devin CLI's Agent Client Protocol server, as a child process.
final class DevinProcess: AgentLink, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()

    init(executable: URL, profile: URL, workspace: URL, model: String, apiKey: String) {
        process.executableURL = executable
        process.arguments = ["acp", "--process-model", "in-process"] + (model.isEmpty ? [] : ["--model", model])
        process.currentDirectoryURL = workspace
        // Its own profile, so it neither reads nor changes the user's Devin settings, login or MCP servers.
        let own = ProcessInfo.processInfo.environment
        var environment = own.filter { ["HOME", "PATH", "TMPDIR", "USER", "LOGNAME", "LANG", "SHELL"].contains($0.key) }
        for name in ["CONFIG", "DATA", "STATE", "CACHE"] { environment["XDG_\(name)_HOME"] = profile.path }
        environment["WINDSURF_API_KEY"] = apiKey
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    func start(onMessage: @escaping @Sendable (JSONValue) -> Void, onExit: @escaping @Sendable () -> Void) throws {
        // Writing to a process that has just quit must be an error, not a signal that ends this app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { return handle.readabilityHandler = nil }
            let lines = lock.withLock { () -> [Data] in
                buffer.append(data)
                var lines: [Data] = []
                while let end = buffer.firstIndex(of: 0x0A) {
                    lines.append(Data(buffer[buffer.startIndex..<end]))
                    buffer = Data(buffer[buffer.index(after: end)...])
                }
                return lines
            }
            for line in lines { if let message = try? JSONValue(parsing: line) { onMessage(message) } }
        }
        process.terminationHandler = { _ in onExit() }
        try process.run()
    }

    func send(_ message: JSONValue) throws {
        let line = try message.data() + Data([0x0A])
        try lock.withLock { try input.fileHandleForWriting.write(contentsOf: line) }
    }

    func stop() {
        process.terminationHandler = nil
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
    }
}
