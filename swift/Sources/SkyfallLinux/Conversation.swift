import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// A conversation: requests that follow each other, and words in between
// ---------------------------------------------------------------------------

/// What a later request has to know of the earlier ones.
public struct Conversation: Equatable, Sendable {
    /// The steps with what the planner thought, oldest first.
    var past: [OpenAIModel.Turn] = []
    var notes: [String] = []
    /// What the planner has not heard yet.
    var news: [String] = []
    /// Windows of the terminals it opened, the only ones it types into.
    var terminals: Set<Int> = []
    /// The desktop that the person asked for, if they did.
    var asked: Place?
    /// The one it was on last.
    private(set) var isApart = false

    /// Where it goes on: what the person says now counts, then what they said
    /// before, then the setting.
    public mutating func move(asked now: Place?, isUsuallyApart: Bool) -> Place {
        asked = now ?? asked
        let place = asked ?? (isUsuallyApart ? .own : .theirs)
        // They are on the other one.
        if isApart != (place == .own) { terminals = [] }
        isApart = place == .own
        return place
    }

    /// The same place, with nothing in it yet.
    func emptied() -> Conversation {
        var new = Conversation()
        (new.asked, new.isApart) = (asked, isApart)
        return new
    }

    public init() {}

    /// Nothing when there is no such file, or it is older than `minutes`.
    public init?(file: URL, notOlderThan minutes: Double) {
        guard let changed = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
            Date().timeIntervalSince(changed) < minutes * 60,
            let json = (try? String(contentsOf: file, encoding: .utf8)).flatMap(JSON.parseOptional),
            let turns = json.get("past")?.arrayValue
        else { return nil }
        func strings(_ key: String) -> [String] { json.get(key)?.arrayValue?.compactMap(\.stringValue) ?? [] }
        past = turns.map {
            OpenAIModel.Turn(user: $0[0]?.stringValue ?? "", reply: $0[1]?.stringValue ?? "", reasoning: $0[2]?.stringValue ?? "")
        }
        (notes, news) = (strings("notes"), strings("news"))
        terminals = Set(json.get("terminals")?.arrayValue?.compactMap(\.intValue) ?? [])
        (asked, isApart) = (json.get("asked")?.stringValue.flatMap(Place.init), json.get("apart")?.boolValue == true)
    }

    /// For this user's eyes only, and never half written.
    public func save(to file: URL) {
        let json = JSON.stringify(.object([
            ("past", .array(past.map { .array([.string($0.user), .string($0.reply), .string($0.reasoning)]) })),
            ("notes", .array(notes.map { .string($0) })), ("news", .array(news.map { .string($0) })),
            ("terminals", .array(terminals.sorted().map { .int($0) })),
            ("apart", .bool(isApart)), ("asked", asked.map { .string($0.rawValue) } ?? .null),
        ]))
        let draft = file.path + ".new"
        guard FileManager.default.createFile(atPath: draft, contents: Data(json.utf8), attributes: [.posixPermissions: 0o600]) else { return }
        rename(draft, file.path)
    }
}

/// What the person says while a run is going on, and whether it has to hold
/// still meanwhile. Filled from another thread than the run's.
public final class Inbox: @unchecked Sendable {
    private let state = NSCondition()
    private var words: [String] = []
    private var isPaused = false, isSending = false
    private let interrupt: @Sendable () -> Void

    /// `interrupt` cuts off whatever the run is waiting for.
    public init(interrupt: @escaping @Sendable () -> Void = {}) { self.interrupt = interrupt }

    public func say(_ text: String) {
        state.withLock { words.append(text) }
        interrupt()
    }

    /// Returns once the click or key under way is done; the next one of the
    /// same step doesn't come any more.
    public func pause() {
        state.withLock {
            isPaused = true
            while isSending { state.wait() }
        }
    }

    public func resume() { state.withLock { isPaused = false; state.broadcast() } }

    var hasWords: Bool { state.withLock { !words.isEmpty } }

    /// All that was said since the last time.
    public func take() -> [String] { state.withLock { defer { words = [] }; return words } }

    func waitWhilePaused() { state.withLock { while isPaused { state.wait() } } }

    /// Do it, unless the person wants something first: nil then.
    func act<T>(_ action: () throws -> T) rethrows -> T? {
        guard state.withLock({ !isPaused && words.isEmpty }) else { return nil }
        return try action()
    }

    /// One click or some keys. The keys are the person's while they type.
    func send<T>(_ action: () throws -> T) throws -> T {
        guard state.withLock({ isSending = !isPaused; return isSending }) else {
            throw Interrupted()
        }
        defer { state.withLock { isSending = false; state.broadcast() } }
        return try action()
    }
}

/// The person took the keyboard in the middle of a step.
struct Interrupted: Error {}

/// The bar at the top of the screen, spoken to in lines of JSON.
public final class Bar: @unchecked Sendable {
    public let inbox: Inbox
    private let state = NSCondition()
    private let write: @Sendable (String) -> Void
    private var question = 0
    private var reply: (agreed: Bool, text: String)?
    private var isAsking = false, isCleared = false

    public init(inbox: Inbox, write: @escaping @Sendable (String) -> Void) { (self.inbox, self.write) = (inbox, write) }

    public func send(_ event: String, _ fields: [(String, JSONValue)] = []) {
        write(JSON.stringify(.object([("event", .string(event))] + fields)))
    }

    /// One line from the bar.
    public func receive(_ line: String) {
        guard let message = JSON.parseOptional(line) else { return }
        if let number = message.get("answer")?.intValue {
            // An answer to an earlier question is not one to this.
            state.withLock {
                guard isAsking, number == question else { return }
                reply = (message.get("agreed")?.boolValue == true, message.get("text")?.stringValue ?? "")
                state.broadcast()
            }
        } else if let text = message.get("say")?.stringValue, !text.isEmpty {
            inbox.say(text)
            // Saying something else is not a yes.
            state.withLock { if isAsking { reply = (false, ""); state.broadcast() } }
        } else if message.get("cleared") != nil {
            state.withLock { isCleared = true; state.broadcast() }
        } else if let pause = message.get("pause")?.boolValue {
            if pause { inbox.pause(); send("paused") } else { inbox.resume() }
        }
    }

    /// It floats over the windows: let a click through to what is below, or
    /// keep it out of a picture.
    public func outOfTheWay<T>(for what: String, _ action: () throws -> T) rethrows -> T {
        state.withLock { isCleared = false }
        send("clear", [("what", .string(what))])
        state.withLock {
            let deadline = Date().addingTimeInterval(0.5)
            while !isCleared, state.wait(until: deadline) {}
        }
        defer { send("clear", [("what", .string("no"))]) }
        return try action()
    }

    /// Waits for the person, however long it takes.
    public func ask(_ text: String, wantsText: Bool = false) -> (agreed: Bool, text: String) {
        let lines = text.components(separatedBy: "\n")
        let number = state.withLock { question += 1; reply = nil; isAsking = true; return question }
        send("ask", [
            ("id", .int(number)), ("question", .string(lines[0])), ("details", .array(lines.dropFirst().map { .string($0) })),
            ("wants_text", .bool(wantsText)),
        ])
        return state.withLock {
            while true {
                if let reply { isAsking = false; return reply }
                state.wait()
            }
        }
    }
}
