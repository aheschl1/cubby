import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// ---------------------------------------------------------------------------
// OpenAI-compatible backend: a model server on this machine
//
// Built for llama-server. A pick is the first reply token's probability over
// the allowed answers, so the server has to return `top_logprobs`. The
// endpoint is loopback, or a host this fork is told to allow; redirects are refused, proxies are
// off, and a failed request is reported, never sent again.
// ---------------------------------------------------------------------------

public final class OpenAIModel: Model, @unchecked Sendable {
    /// More than the 51 ids and `none`, so that other spellings of the same
    /// answer (" A") are counted too.
    static let topLogprobs = 200

    public let name = "openai"
    public let profile: ModelProfile
    public let loadMs: Double

    private let endpoint: String
    private let apiKey: String?
    private let session: URLSession
    private let timeout: Double
    private let lock = NSLock()
    /// Held during a request. Two at a time would get in each other's way.
    private let oneAtATime = NSLock()
    private var cancels = 0
    private let modelId: String
    private var router: (appName: String?, summary: String) = (nil, "")

    /// `modelId` nil asks the server which model it runs.
    public init(
        endpoint: String, profile: ModelProfile? = nil, modelId: String? = nil,
        apiKey: String? = nil, timeout: Double = 120
    ) throws {
        // Reject a bad endpoint here, before anything is sent.
        let models = try localURL(endpoint: endpoint, suffix: "models", allowedHosts: allowedModelHosts())
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.timeout = timeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        #if canImport(FoundationNetworking)
        // Foundation ignores that setting on Linux; curl under it reads this.
        setenv("no_proxy", "*", 1)
        #endif
        configuration.timeoutIntervalForRequest = timeout
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)

        let started = DispatchTime.now()
        let id: String
        if let modelId {
            id = modelId
        } else {
            let reply = try Self.send(Self.request(models, apiKey: apiKey), on: session, timeout: min(timeout, 25))
            guard let reported = reply.get("data")?[0]?.get("id")?.stringValue else {
                throw SkyfallError("the model server lists no model at /models")
            }
            id = reported
        }
        self.modelId = id
        guard let profile = profile ?? ModelProfile.named(in: id) else {
            throw SkyfallError("no profile for the model \(id); set SKYFALL_MODEL_PROFILE to qwen, muse or gemma")
        }
        self.profile = profile
        loadMs = elapsedMsPublic(started)
    }

    deinit { session.invalidateAndCancel() }

    /// End the request that is under way, and those that wait for it; their callers get an error.
    public func cancel() {
        lock.withLock { cancels += 1 }
        session.getAllTasks { $0.forEach { $0.cancel() } }
    }

    // MARK: Model

    public func ensureReady() throws -> Double { loadMs }

    /// The server caches prompts itself; asking twice would only cost time.
    public func prepare(_ elements: [ModelElement]) throws -> Double { 0 }
    public func prepareShuffled(_ elements: [ModelElement]) throws -> Double { 0 }

    public func decide(_ elements: [ModelElement], task: String, shortlist: Int?) throws -> ModelDecision {
        let (indices, candidates) = selection(elements, task: task, shortlist: shortlist)
        guard candidates.count <= modelIds().count else {
            throw SkyfallError("\(candidates.count) elements are more than one pick can address")
        }
        let started = DispatchTime.now()
        let (best, p) = try score(
            system: pickSystemText(prefixLines(candidates)), user: profile.pickTurn(task),
            targets: candidates.map(\.id) + ["none"]
        )
        return ModelDecision(
            index: best == candidates.count ? nil : indices[best], p: p, decideMs: elapsedMsPublic(started)
        )
    }

    public func decideShuffled(_ elements: [ModelElement], task: String, shortlist: Int?) throws -> ModelDecision {
        let permutation = shufflePermutation(elements)
        var decision = try decide(permutation.map { elements[$0] }, task: task, shortlist: shortlist)
        decision.index = decision.index.map { permutation[$0] }
        return decision
    }

    public func prepareRouter(appName: String?, summary: String) throws -> Double {
        lock.withLock { router = (appName, summary) }
        return 0
    }

    public func route(_ task: String) throws -> RouteDecision {
        let (appName, summary) = lock.withLock { router }
        let useLetters = profile.routesUseLetters
        let targets = routerTargets(useLetters: useLetters)
        let started = DispatchTime.now()
        let (best, p) = try score(
            system: routerSystemText(appName: appName, summary: summary, useLetters: useLetters),
            user: task, targets: targets
        )
        return RouteDecision(
            route: routeFromTarget(targets[best], useLetters: useLetters), p: p, routeMs: elapsedMsPublic(started)
        )
    }

    public func verify(label: String, role: String, task: String) throws -> VerifyResult {
        let started = DispatchTime.now()
        let (best, p) = try score(
            system: "You check one step of a computer task.",
            user: verifyTurn(task: task, label: label, role: role), targets: ["yes", "no"]
        )
        let ms = elapsedMsPublic(started)
        return VerifyResult(text: best == 0 ? "yes" : "no", pYes: best == 0 ? p : 1 - p, firstTokenMs: ms, totalMs: ms)
    }

    public func ground(image: URL, target: String) throws -> GroundPoint {
        let raw = try converse(profile.pointPrompt(target), image: image, maxTokens: 64)
        guard let (y, x) = groundPoint(raw, order: profile.coordinateOrder), y <= 1000, x <= 1000 else {
            throw SkyfallError("the model did not find \(target) on the screen: \(raw.prefix(200))")
        }
        return GroundPoint(y: y, x: x, raw: raw)
    }

    public func generate(_ prompt: String, maxTokens: Int) throws -> String {
        try converse(Self.withoutTurnMarkers(prompt), image: nil, maxTokens: maxTokens)
    }

    public func answer(image: URL, question: String) throws -> AnswerResult {
        let started = DispatchTime.now()
        let text = try converse(question, image: image, maxTokens: Int(ANSWER_MAX_OUTPUT_TOKENS))
        let ms = elapsedMsPublic(started)
        return AnswerResult(text: text, firstTokenMs: ms, totalMs: ms)
    }

    /// The cascade writes Gemma's turn markers into its free-form prompts;
    /// here the server adds its model's own.
    static func withoutTurnMarkers(_ prompt: String) -> String {
        ["<|turn>system\n", "<|turn>user\n", "<|turn>model\n", "<turn|>"].reduce(prompt) {
            $0.replacingOccurrences(of: $1, with: "")
        }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One question and its answer, with what the model thought before it.
    public struct Turn: Sendable, Equatable {
        public var user: String, reply: String, reasoning: String
        public init(user: String, reply: String, reasoning: String = "") {
            (self.user, self.reply, self.reasoning) = (user, reply, reasoning)
        }
    }

    /// A reply in JSON of this shape, in a conversation that already has the
    /// turns in `past`. `thinking` is how many tokens it may think first. An
    /// image goes with this turn only.
    public func complete(
        system: String, past: [Turn] = [], user: String, image: URL? = nil, schema: JSONValue, maxTokens: Int, thinking: Int = 0
    ) throws -> Turn {
        let earlier = past.flatMap { turn -> [JSONValue] in
            [message("user", .string(turn.user)), .object([
                ("role", .string("assistant")), ("reasoning_content", .string(turn.reasoning)), ("content", .string(turn.reply)),
            ])]
        }
        let reply = try chat(
            [message("system", .string(system))] + earlier + [message("user", image == nil ? .string(user) : content(user, image: image))], maxTokens: maxTokens, thinking: thinking,
            extra: [("response_format", .object([
                ("type", .string("json_schema")),
                ("json_schema", .object([("name", .string("reply")), ("strict", .bool(true)), ("schema", schema)])),
            ]))]
        )
        let said = reply.get("message")
        return Turn(user: user, reply: said?.get("content")?.stringValue ?? "", reasoning: said?.get("reasoning_content")?.stringValue ?? "")
    }

    /// Lets the server read what the next `complete` with the same `system`, `past` and kind of thinking begins with, so
    /// that this one only has to wait for the rest. It keeps what it knows up to where the last user message begins.
    public func warmUp(system: String, past: [Turn] = [], schema: JSONValue, thinking: Int = 0) throws {
        // One token in all, since that is the least it can be asked for.
        _ = try complete(system: system, past: past, user: "Ready?", schema: schema, maxTokens: 1 - thinking, thinking: thinking)
    }

    // MARK: Requests

    /// The best target and the model's own probability of answering it. Not
    /// scaled up to the targets' share: when the model wants to say something
    /// else entirely, no target is likely.
    private func score(system: String, user: String, targets: [String]) throws -> (best: Int, p: Double) {
        let reply = try chat(
            [message("system", .string(system)), message("user", .string(user))]
                + (profile.beginsAnswers ? [message("assistant", .string("Answer:"))] : []), maxTokens: 1,
            extra: [("logprobs", .bool(true)), ("top_logprobs", .int(Self.topLogprobs))]
        )
        guard let top = reply.get("logprobs")?.get("content")?[0]?.get("top_logprobs")?.arrayValue, !top.isEmpty
        else {
            throw SkyfallError("the model server returned no top_logprobs, which picks are scored from; use llama-server, and check that no proxy removes them")
        }
        guard top.count > targets.count else {
            throw SkyfallError("the model server returned only \(top.count) top_logprobs for \(targets.count) possible answers; a proxy or server limit caps them")
        }
        var mass = [Double](repeating: 0, count: targets.count)
        for entry in top {
            guard let token = entry.get("token")?.stringValue, let logprob = entry.get("logprob")?.doubleValue,
                let index = targets.firstIndex(of: token.trimmingCharacters(in: .whitespacesAndNewlines))
            else { continue }
            mass[index] += exp(logprob)
        }
        var best = 0
        for index in mass.indices where mass[index] > mass[best] { best = index }
        return (best, min(1, mass[best]))
    }

    private func content(_ text: String, image: URL?) throws -> JSONValue {
        var content: [JSONValue] = []
        if let image {
            let data = try Data(contentsOf: image).base64EncodedString()
            content.append(.object([
                ("type", .string("image_url")),
                ("image_url", .object([("url", .string("data:\(mimeGuess(image));base64,\(data)"))])),
            ]))
        }
        content.append(.object([("type", .string("text")), ("text", .string(text))]))
        return .array(content)
    }

    private func converse(_ text: String, image: URL?, maxTokens: Int) throws -> String {
        let reply = try chat([message("user", content(text, image: image))], maxTokens: maxTokens)
        guard let answer = reply.get("message")?.get("content")?.stringValue else {
            throw SkyfallError("the model server returned no text")
        }
        return answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func message(_ role: String, _ content: JSONValue) -> JSONValue {
        .object([("role", .string(role)), ("content", content)])
    }

    /// With more room than this it is asked to think hard.
    public static let quickThinking = 2000

    /// One completion, greedy when it does not think; returns its first choice.
    private func chat(
        _ messages: [JSONValue], maxTokens: Int, thinking: Int = 0, extra: [(String, JSONValue)] = []
    ) throws -> JSONValue {
        let body: JSONValue = .object([
            ("model", .string(modelId)),
            ("messages", .array(messages)),
            ("max_tokens", .int(maxTokens + thinking)),
        ] + (thinking > 0 ? [
            // Sampled as the server is set up to: thoughts at temperature 0
            // tend to repeat themselves.
            ("reasoning_effort", .string(thinking > Self.quickThinking ? "high" : "low")),
            ("chat_template_kwargs", .object([("enable_thinking", .bool(true))])),
            ("thinking_budget_tokens", .int(thinking)),
        ] : [
            ("temperature", .int(0)),
        ] + (profile.beginsAnswers ? [("reasoning_effort", .string("low")), ("thinking_budget_tokens", .int(0))] : [
            // Both: a server started with a reasoning effort rejects the
            // template switch on its own.
            ("reasoning_effort", .string("off")),
            ("chat_template_kwargs", .object([("enable_thinking", .bool(false))])),
        ])) + extra)
        var request = Self.request(try localURL(endpoint: endpoint, suffix: "chat/completions", allowedHosts: allowedModelHosts()), apiKey: apiKey)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(JSON.stringify(body).utf8)
        let before = lock.withLock { cancels }
        let reply = try oneAtATime.withLock {
            guard lock.withLock({ cancels }) == before else { throw SkyfallError("cannot reach the model server: cancelled") }
            return try Self.send(request, on: session, timeout: timeout)
        }
        guard let choice = reply.get("choices")?[0] else {
            throw SkyfallError("the model server returned no reply")
        }
        return choice
    }

    private static func request(_ url: URL, apiKey: String?) -> URLRequest {
        var request = URLRequest(url: url)
        if let apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        return request
    }

    /// Send once and wait: `Model` calls are blocking.
    private static func send(_ request: URLRequest, on session: URLSession, timeout: Double) throws -> JSONValue {
        let box = ReplyBox()
        let task = session.dataTask(with: request) { data, response, error in
            box.finish(data, (response as? HTTPURLResponse)?.statusCode, error?.localizedDescription)
        }
        task.resume()
        guard let reply = box.wait(seconds: timeout + 5) else {
            task.cancel()
            throw SkyfallError("the model server did not answer in time")
        }
        if let error = reply.error { throw SkyfallError("cannot reach the model server: \(error)") }
        let body = String(decoding: reply.data ?? Data(), as: UTF8.self)
        guard let status = reply.status, (200..<300).contains(status) else {
            if let status = reply.status, (300..<400).contains(status) {
                throw SkyfallError("the model server answered with a redirect (\(status)), which Skyfall does not follow")
            }
            throw SkyfallError("the model server returned \(reply.status ?? 0): \(body.prefix(300))")
        }
        guard let value = JSON.parseOptional(body) else {
            throw SkyfallError("the model server's reply is not JSON")
        }
        return value
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }
}

private final class ReplyBox: @unchecked Sendable {
    typealias Reply = (data: Data?, status: Int?, error: String?)
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var reply: Reply?

    func finish(_ data: Data?, _ status: Int?, _ error: String?) {
        lock.withLock { reply = (data, status, error) }
        done.signal()
    }

    func wait(seconds: Double) -> Reply? {
        guard done.wait(timeout: .now() + seconds) == .success else { return nil }
        return lock.withLock { reply }
    }
}
