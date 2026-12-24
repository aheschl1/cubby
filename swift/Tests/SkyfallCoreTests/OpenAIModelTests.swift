import Foundation
import Testing

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

@testable import SkyfallCore

/// A tiny HTTP server on a free loopback port. `reply` maps a path and body to
/// a status, extra header lines and a body.
private final class FakeServer: @unchecked Sendable {
    typealias Reply = (status: Int, headers: [String], body: String)
    let port: UInt16
    private let descriptor: Int32
    private let lock = NSLock()
    private var seen: [(path: String, head: String, body: String)] = []

    var requests: [(path: String, head: String, body: String)] { lock.withLock { seen } }
    var endpoint: String { "http://127.0.0.1:\(port)/v1" }

    init(_ reply: @escaping @Sendable (_ path: String, _ body: String) -> Reply) throws {
        #if canImport(Glibc)
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, size) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, $0, &size) == 0
            }
        }
        guard ready else { throw SkyfallError("the fake server could not listen") }
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
        Thread { [weak self] in
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                self?.serve(client, reply)
                close(client)
            }
        }.start()
    }

    /// `shutdown` wakes the thread in `accept`; `close` alone does not on Linux.
    func stop() {
        _ = shutdown(descriptor, Int32(2))
        close(descriptor)
    }

    private func serve(_ client: Int32, _ reply: (String, String) -> Reply) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        var head = ""
        var bodyStart = 0
        var length = 0
        while true {
            let count = recv(client, &buffer, buffer.count, 0)
            guard count > 0 else { return }
            data.append(contentsOf: buffer[0..<count])
            if head.isEmpty, let end = data.range(of: Data("\r\n\r\n".utf8)) {
                head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
                bodyStart = end.upperBound
                length = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            }
            if !head.isEmpty, data.count >= bodyStart + length { break }
        }
        let path = String(head.split(separator: " ")[1])
        let body = String(decoding: data[bodyStart...], as: UTF8.self)
        lock.withLock { seen.append((path, head, body)) }
        let answer = reply(path, body)
        let lines = ["HTTP/1.1 \(answer.status) X", "Content-Length: \(answer.body.utf8.count)", "Connection: close"]
        let out = Array(((lines + answer.headers).joined(separator: "\r\n") + "\r\n\r\n" + answer.body).utf8)
        #if canImport(Glibc)
        _ = send(client, out, out.count, Int32(MSG_NOSIGNAL))
        #else
        _ = send(client, out, out.count, 0)
        #endif
    }
}

private let models = #"{"data":[{"id":"/models/Qwen4-test.gguf"}]}"#

/// A completion whose first token has these probabilities, padded with others.
private func scored(_ tokens: [(String, Double)], padding: Int = 100) -> String {
    let all = tokens.map { ($0.0, log($0.1)) } + (0..<padding).map { ("filler\($0)", -20.0) }
    let top = all.map { "{\"token\":\"\($0.0)\",\"logprob\":\($0.1)}" }.joined(separator: ",")
    return "{\"choices\":[{\"message\":{\"content\":\"x\"},\"logprobs\":{\"content\":[{\"top_logprobs\":[\(top)]}]}}]}"
}

private func said(_ text: String) -> String {
    JSON.stringify(.object([("choices", .array([.object([("message", .object([("content", .string(text))]))])]))]))
}

private func withServer(
    named models: String = models, _ chat: @escaping @Sendable (_ body: String) -> (Int, [String], String),
    _ body: (FakeServer, OpenAIModel) throws -> Void
) throws {
    let server = try FakeServer { path, text in path.hasSuffix("/models") ? (200, [], models) : chat(text) }
    defer { server.stop() }
    try body(server, try OpenAIModel(endpoint: server.endpoint, apiKey: "secret", timeout: 5))
}

private var elements: [ModelElement] {
    [
        ModelElement(role: "AXButton", label: "Reply"), ModelElement(role: "AXButton", label: "Forward"),
        ModelElement(role: "AXTextField", label: "Search"),
    ]
}

private func message(_ body: () throws -> Void) -> String {
    do { try body() } catch { return "\(error)" }
    return "no error"
}

@Suite(.serialized) struct OpenAIModelTests {
    @Test("A model that always thinks gets its answer begun for it, and no room for thoughts")
    func beginsAnswers() throws {
        try withServer(named: #"{"data":[{"id":"/models/Muse-Glimmer-test.gguf"}]}"#, { _ in (200, [], scored([(" B", 0.95)])) }) { server, model in
            #expect(model.profile.name == "muse")
            #expect(try model.decide(elements, task: "send it on", shortlist: nil).index == 1)
            let body = try JSON.parse(try #require(server.requests.last).body)
            #expect(body.get("messages")?[2]?.get("content")?.stringValue == "Answer:")
            #expect(body.get("thinking_budget_tokens")?.intValue == 0 && body.get("chat_template_kwargs") == nil)
        }
    }

    @Test func picksFromTheFirstTokensProbabilities() throws {
        try withServer({ _ in (200, [], scored([("B", 0.6), (" B", 0.35), ("none", 0.01), ("Reply", 0.02)])) }) { server, model in
            #expect(model.profile.name == "qwen")
            let pick = try model.decide(elements, task: "send it on", shortlist: nil)
            #expect(pick.index == 1)
            #expect(abs(pick.p - 0.95) < 0.001)
            let request = try #require(server.requests.last)
            #expect(request.path == "/v1/chat/completions")
            #expect(request.head.contains("Bearer secret"))
            let body = try JSON.parse(request.body)
            #expect(body.get("model")?.stringValue == "/models/Qwen4-test.gguf")
            #expect(body.get("chat_template_kwargs")?.get("enable_thinking")?.boolValue == false)
            #expect(body.get("reasoning_effort")?.stringValue == "off")
            #expect(body.get("messages")?[0]?.get("content")?.stringValue?.contains("B AXButton \"Forward\"") == true)
            #expect(body.get("messages")?[1]?.get("content")?.stringValue == ModelProfile.qwen.pickTurn("send it on"))
        }
    }

    @Test("A model without an off switch for thinking gets a begun answer; a conversation keeps its reasoning")
    func thinking() throws {
        let server = try FakeServer { path, _ in path.hasSuffix("/models") ? (200, [], models) : (200, [], scored([("A", 0.99), ("B", 0.01)])) }
        defer { server.stop() }
        let model = try OpenAIModel(endpoint: server.endpoint, profile: ModelProfile.named(in: "Muse-Glimmer"), timeout: 5)
        _ = try model.decide(elements, task: "reply", shortlist: nil)
        let pick = try JSON.parse(try #require(server.requests.last).body)
        #expect(pick.get("messages")?.arrayValue?.last?.get("role")?.stringValue == "assistant")
        #expect(pick.get("reasoning_effort")?.stringValue == "low" && pick.get("chat_template_kwargs") == nil)
        let past = [OpenAIModel.Turn(user: "one", reply: "{}", reasoning: "because")]
        _ = try model.complete(system: "s", past: past, user: "two", schema: .object([]), maxTokens: 10, thinking: 300)
        let turn = try JSON.parse(try #require(server.requests.last).body)
        #expect(turn.get("messages")?.arrayValue?.compactMap { $0.get("role")?.stringValue } == ["system", "user", "assistant", "user"])
        #expect(turn.get("messages")?[2]?.get("reasoning_content")?.stringValue == "because")
        #expect(turn.get("max_tokens")?.intValue == 310 && turn.get("temperature") == nil)
        // Reading ahead: the same but for the last message, and next to nothing to write.
        try model.warmUp(system: "s", past: past, schema: .object([]), thinking: 300)
        let ahead = try JSON.parse(try #require(server.requests.last).body)
        #expect(ahead.get("messages")?.arrayValue?.dropLast() == turn.get("messages")?.arrayValue?.dropLast())
        #expect(ahead.get("max_tokens")?.intValue == 1)
        for key in ["reasoning_effort", "chat_template_kwargs", "response_format"] { #expect(ahead.get(key) == turn.get(key)) }
    }

    @Test("Cancelling also ends what waits for the request under way, and nothing after it")
    func cancelsWaiting() async throws {
        let server = try FakeServer { path, body in
            if body.contains("Ready?") { Thread.sleep(forTimeInterval: 1) }
            return path == "/v1/models" ? (200, [], #"{"data": [{"id": "qwen"}]}"#) : (200, [], #"{"choices": [{"message": {"content": "{}"}}]}"#)
        }
        let model = try OpenAIModel(endpoint: server.endpoint)
        @Sendable func isDone(_ user: String) -> Bool {
            (try? model.complete(system: "s", past: [], user: user, schema: .object([]), maxTokens: 5)) != nil
        }
        // A thread of its own: these calls block, and two of them would hold up all of Swift's on a computer with two cores.
        func onThread(_ user: String) async -> Bool {
            await withCheckedContinuation { result in Thread { result.resume(returning: isDone(user)) }.start() }
        }
        async let ahead = onThread("Ready?")
        while server.requests.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        async let waiting = onThread("waiting")
        try await Task.sleep(for: .milliseconds(200))
        model.cancel()
        #expect(await [ahead, waiting] == [false, false])
        #expect(!server.requests.contains { $0.body.contains("waiting") })
        #expect(isDone("next"))
    }

    @Test("Probability outside the allowed answers is doubt, not confidence")
    func lowMassIsLowConfidence() throws {
        try withServer({ _ in (200, [], scored([("The", 0.9), ("A", 0.01)])) }) { _, model in
            let pick = try model.decide(elements, task: "answer", shortlist: nil)
            #expect(pick.index == 0 && pick.p < 0.02)
        }
    }

    @Test func shuffledPicksMapBackToTheElement() throws {
        // Answers the letter that stands before "Forward" in the prompt.
        try withServer({ body in
            let line = body.components(separatedBy: "\\n").first { $0.contains("Forward") } ?? "?"
            return (200, [], scored([(String(line.prefix(1)), 0.97)]))
        }) { _, model in
            try #expect(model.decide(elements, task: "x", shortlist: nil).index == 1)
            try #expect(model.decideShuffled(elements, task: "x", shortlist: nil).index == 1)
        }
    }

    @Test func routesByLetter() throws {
        try withServer({ _ in (200, [], scored([("o", 0.98)])) }) { server, model in
            _ = try model.prepareRouter(appName: "Files", summary: "AXButton \"Back\"")
            let decision = try model.route("start the calculator")
            #expect(decision.route == .open && decision.p > 0.9)
            #expect(server.requests.last?.body.contains("o = open") == true)
        }
    }

    @Test func missingOrCappedLogprobsAreAClearError() throws {
        try withServer({ _ in (200, [], said("A")) }) { _, model in
            #expect(message { _ = try model.decide(elements, task: "x", shortlist: nil) }.contains("no top_logprobs"))
        }
        try withServer({ _ in (200, [], scored([("A", 0.9)], padding: 1)) }) { _, model in
            #expect(message { _ = try model.decide(elements, task: "x", shortlist: nil) }.contains("only 2 top_logprobs"))
        }
    }

    @Test func groundsInTheProfilesOrderAndCanFail() throws {
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("skyfall-\(UUID().uuidString).png")
        try Data([1, 2, 3]).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        try withServer({ body in (200, [], said(body.contains("Search") ? #"{"point_2d": [120, 640]}"# : #"{"point_2d": [-1, -1]}"#)) }) { server, model in
            let point = try model.ground(image: image, target: "Search")
            #expect(point.x == 120 && point.y == 640)
            #expect(server.requests.last?.body.contains("data:image/png;base64,AQID") == true)
            #expect(message { _ = try model.ground(image: image, target: "Trash") }.contains("did not find"))
        }
    }

    @Test func freePromptsLoseGemmasMarkers() throws {
        try withServer({ _ in (200, [], said(" scroll down\n")) }) { server, model in
            try #expect(model.generate(routePrompt(.scroll, task: "go on", summary: ""), maxTokens: 24) == "scroll down")
            #expect(server.requests.last?.body.contains("turn") == false)
        }
    }

    @Test("A failed request is reported and sent only once")
    func failsOnce() throws {
        try withServer({ _ in (500, [], "boom") }) { server, model in
            #expect(message { _ = try model.decide(elements, task: "x", shortlist: nil) }.contains("500: boom"))
            #expect(server.requests.filter { $0.path.hasSuffix("completions") }.count == 1)
        }
        let server = try FakeServer { _, _ in (200, [], models) }
        let model = try OpenAIModel(endpoint: server.endpoint, timeout: 3)
        server.stop()
        #expect(message { _ = try model.decide(elements, task: "x", shortlist: nil) }.contains("cannot reach the model server"))
    }

    @Test func redirectsAreRefused() throws {
        let other = try FakeServer { _, _ in (200, [], models) }
        defer { other.stop() }
        let location = "Location: \(other.endpoint)/models"
        let server = try FakeServer { _, _ in (302, [location], "") }
        defer { server.stop() }
        #expect(message { _ = try OpenAIModel(endpoint: server.endpoint, timeout: 5) }.contains("redirect"))
        #expect(other.requests.isEmpty)
    }

    @Test("A proxy in the environment never sees a prompt")
    func proxiesAreIgnored() throws {
        let proxy = try FakeServer { _, _ in (200, [], models) }
        setenv("http_proxy", "http://127.0.0.1:\(proxy.port)", 1)
        defer {
            unsetenv("http_proxy")
            proxy.stop()
        }
        try withServer({ _ in (200, [], scored([("A", 0.95)])) }) { _, model in
            try #expect(model.decide(elements, task: "x", shortlist: nil).index == 0)
        }
        #expect(proxy.requests.isEmpty)
    }

    @Test("A token may start with a combining mark")
    func combiningMarks() throws {
        #expect(try JSON.parse("{\"\u{301}a\":[\"\u{e34}\", 1.5e-3]}").objectValue?.first?.0 == "\u{301}a")
        try withServer({ _ in (200, [], scored([("A", 0.95), ("\u{301}", 0.01)])) }) { _, model in
            try #expect(model.decide(elements, task: "x", shortlist: nil).index == 0)
        }
    }

    @Test("Only this machine", arguments: [
        "https://example.com/v1", "http://10.0.0.2:8080/v1", "http://127.0.0.1.example.com/v1", "http://user:pw@127.0.0.1/v1",
    ])
    func remoteHostsAreRejected(endpoint: String) {
        #expect(throws: SkyfallError.self) { try OpenAIModel(endpoint: endpoint) }
    }
}

struct ModelBackendTests {
    @Test func theEnvironmentChoosesTheBackend() throws {
        #expect(try ModelBackend.fromEnvironment([:]) == nil)
        let backend = try ModelBackend.fromEnvironment([
            "SKYFALL_MODEL_ENDPOINT": "http://127.0.0.1:8080/v1", "SKYFALL_MODEL_PROFILE": "qwen",
        ])
        guard case .openAI(let endpoint, let profile, let key)? = backend else {
            Issue.record("expected the server backend")
            return
        }
        #expect(endpoint == "http://127.0.0.1:8080/v1" && profile?.name == "qwen" && key == nil)
        #expect(throws: SkyfallError.self) {
            _ = try ModelBackend.fromEnvironment(["SKYFALL_MODEL_ENDPOINT": "http://127.0.0.1/v1", "SKYFALL_MODEL_PROFILE": "x"])
        }
    }
}

struct AllowedHostTests {
    private let allowed: Set<String> = ["models.example.com"]

    private func accepts(_ endpoint: String) -> Bool {
        (try? localURL(endpoint: endpoint, suffix: "models", allowedHosts: allowed)) != nil
    }

    @Test func emptyByDefault() {
        #expect(allowedModelHosts([:]).isEmpty && allowedModelHosts(["SKYFALL_ALLOWED_HOSTS": " , "]).isEmpty)
        #expect(allowedModelHosts(["SKYFALL_ALLOWED_HOSTS": "a.example.com, B.example.com"]) == ["a.example.com", "b.example.com"])
    }

    @Test func exactNamesOverHTTPSOnly() {
        #expect(accepts("https://models.example.com/v1"))
        #expect(accepts("http://127.0.0.1:8080/v1"))
        #expect(!accepts("http://models.example.com/v1"))
        #expect(!accepts("https://x.models.example.com/v1"))
        #expect(!accepts("https://models.example.com.evil.net/v1"))
        #expect(!accepts("https://user@models.example.com/v1"))
        #expect(!accepts("https://example.com/v1"))
    }
}
