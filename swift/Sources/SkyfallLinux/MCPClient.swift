import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// computer-use-linux as an MCP subprocess: JSON-RPC lines over stdio
// ---------------------------------------------------------------------------

/// What the Linux desktop needs from a tool server.
public protocol ToolServer: AnyObject, Sendable {
    /// The JSON a tool answers with. Throws on any failure and never repeats
    /// a call: after an action failed, nobody knows whether it happened.
    func call(_ tool: String, _ arguments: [(String, JSONValue)]) throws -> JSONValue
}

/// Processes to end when this one is stopped, read by the signal handler.
/// Two for each desktop: the person's, and its own.
private let mostChildren = 4
nonisolated(unsafe) private let childrenToKill = {
    let slots = UnsafeMutablePointer<pid_t>.allocate(capacity: mostChildren)
    slots.initialize(repeating: 0, count: mostChildren)
    return slots
}()

/// The last screenshot, which must not outlive a stop.
nonisolated(unsafe) private var lastPicture: UnsafeMutablePointer<CChar>?

func removeWhenStopped(_ file: URL) {
    let old = lastPicture
    lastPicture = strdup(file.path)
    free(old)
}

/// Ctrl+C and `skyfall-linux stop` end everything at once, also in the middle
/// of a call. Only async-signal-safe functions may run here.
public func installEmergencyStop() {
    // Set up now: the handler must not be the first to touch it.
    _ = childrenToKill
    for number in [SIGINT, SIGTERM, SIGHUP] {
        signal(number) { _ in
            for slot in 0..<mostChildren where childrenToKill[slot] > 0 { kill(childrenToKill[slot], SIGKILL) }
            if let lastPicture { unlink(lastPicture) }
            let message = "\nStopped.\n"
            _ = message.withCString { write(2, $0, strlen($0)) }
            _exit(130)
        }
    }
}

/// A subprocess that is spoken to in lines.
final class LinePipe: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let name: String
    private let timeout: Double
    private var buffer: [UInt8] = []

    /// `environment` goes before that of this program.
    init(_ command: String, _ arguments: [String], timeout: Double, environment: [String: String] = [:]) throws {
        (name, self.timeout) = (URL(fileURLWithPath: command).lastPathComponent, timeout)
        signal(SIGPIPE, SIG_IGN)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [command] + arguments
        // The model server's address and key are none of its business.
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }.filter { !$0.key.hasPrefix("SKYFALL_") }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        if let free = (0..<mostChildren).first(where: { childrenToKill[$0] == 0 }) { childrenToKill[free] = process.processIdentifier }
    }

    deinit { close() }

    func close() {
        // Not waited for: its own children may outlive it.
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        for slot in 0..<mostChildren where childrenToKill[slot] == process.processIdentifier { childrenToKill[slot] = 0 }
    }

    func send(_ line: String) throws {
        var bytes = Array((line + "\n").utf8)[...]
        while !bytes.isEmpty {
            let written = bytes.withUnsafeBytes { write(input.fileHandleForWriting.fileDescriptor, $0.baseAddress, $0.count) }
            guard written > 0 else { throw SkyfallError("\(name) is gone") }
            bytes = bytes.dropFirst(written)
        }
    }

    func line(until deadline: Date) throws -> String {
        let descriptor = output.fileHandleForReading.fileDescriptor
        var searched = 0
        while true {
            if let end = buffer[searched...].firstIndex(of: 10) {
                let line = String(decoding: buffer[..<end], as: UTF8.self)
                buffer.removeSubrange(...end)
                return line
            }
            searched = buffer.count
            let left = deadline.timeIntervalSinceNow
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard left > 0, poll(&poller, 1, Int32(left * 1000) + 1) > 0 else {
                throw SkyfallError("\(name) did not answer in \(Int(timeout)) s")
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = read(descriptor, &chunk, chunk.count)
            guard count > 0 else { throw SkyfallError("\(name) ended") }
            buffer += chunk[..<count]
        }
    }
}

public final class MCPClient: ToolServer, @unchecked Sendable {
    private let pipe: LinePipe
    private let lock = NSLock()
    private var nextId = 0
    private var failed = false
    private let timeout: Double

    public init(command: String, arguments: [String] = ["mcp"], timeout: Double = 20, environment: [String: String] = [:]) throws {
        self.timeout = timeout
        pipe = try LinePipe(command, arguments, timeout: timeout, environment: environment)
        _ = try request("initialize", [
            ("protocolVersion", .string("2025-06-18")), ("capabilities", .object([])),
            ("clientInfo", .object([("name", .string("skyfall")), ("version", .string("1"))])),
        ])
        try send(.object([("jsonrpc", .string("2.0")), ("method", .string("notifications/initialized"))]))
    }

    public func close() { pipe.close() }

    public func call(_ tool: String, _ arguments: [(String, JSONValue)]) throws -> JSONValue {
        let result = try lock.withLock {
            try request("tools/call", [("name", .string(tool)), ("arguments", .object(arguments))])
        }
        let text = result.get("content")?.arrayValue?.last?.get("text")?.stringValue ?? ""
        guard result.get("isError")?.boolValue != true else {
            // The rest of a reply in JSON is not for people.
            throw SkyfallError("\(tool): \((JSON.parseOptional(text)?.get("message")?.stringValue ?? text).prefix(300))")
        }
        guard let value = JSON.parseOptional(text) else { throw SkyfallError("\(tool): the reply is not JSON") }
        return value
    }

    private func send(_ message: JSONValue) throws { try pipe.send(JSON.stringify(message)) }

    private func request(_ method: String, _ params: [(String, JSONValue)]) throws -> JSONValue {
        guard !failed else { throw SkyfallError("computer-use-linux failed before") }
        // A late reply must not be read as the next one's.
        failed = true
        nextId += 1
        try send(.object([
            ("jsonrpc", .string("2.0")), ("id", .int(nextId)), ("method", .string(method)), ("params", .object(params)),
        ]))
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let line = try pipe.line(until: deadline)
            guard let reply = JSON.parseOptional(line), reply.get("id")?.intValue == nextId,
                reply.get("method") == nil
            else { continue }
            failed = false
            if let error = reply.get("error") {
                throw SkyfallError("computer-use-linux: \(error.get("message")?.stringValue ?? "error")")
            }
            return reply.get("result") ?? .null
        }
    }
}
