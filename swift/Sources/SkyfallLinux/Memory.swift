import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// What the agent remembers from one request to the next
//
// A text file of the person's, one thing per line. All of it is in the prompt,
// once per conversation. The planner can't write to it: it reads pages and
// mails, and those could ask to be remembered. After a run a second, separate
// question decides what to keep. It is only asked when there is a reason to,
// and it only sees what the person said, or a log of the steps that leaves out
// what was typed and what stood on the screen.
// ---------------------------------------------------------------------------

public final class Memory {
    /// The first ones of the file count.
    static let maxEntries = 20
    static let maxLength = 200
    /// What it learned by itself lapses, unless it learns it again.
    static let maxDays = 90
    /// So many steps have to go wrong before there may be a quirk behind it.
    static let minTroubles = 2
    /// The person waits for the answer meanwhile.
    static let patience = 20.0

    struct Entry: Equatable {
        var text: String
        /// The day it learned this by itself; nil for what the person said or wrote.
        var learned: String?

        /// nil for a comment or an empty line.
        init?(_ line: String) {
            var text = line.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : String($0) }.joined()
                .split(separator: " ").joined(separator: " ")
            guard !text.hasPrefix("#") else { return nil }
            if text.hasPrefix("- ") || text.hasPrefix("* ") { text.removeFirst(2) }
            if text.hasSuffix(")"), let mark = text.range(of: " (learned ", options: .backwards) {
                let day = text[mark.upperBound...].dropLast()
                if day.count == 10, day.allSatisfy({ $0.isASCII && $0.isNumber || $0 == "-" }) {
                    learned = String(day)
                    text = String(text[..<mark.lowerBound])
                }
            }
            guard !text.isEmpty else { return nil }
            self.text = text
        }

        var line: String { text + (learned.map { " (learned \($0))" } ?? "") }
        /// Two that differ only in a number, or in the order, are about the same thing.
        var topic: Set<String> { Set(words(text).filter { Int($0) == nil }) }
    }

    enum Result: String {
        case worked = "ok", nothing = "nothing changed", failed, closed = "a window came up and closed again"
    }

    private let file: URL
    private let cancel: @Sendable () -> Void
    private let now: () -> Date
    /// All the person said since it last thought about what to keep.
    private var said: [String] = []
    private(set) var steps: [String] = []
    private var troubles = 0
    private var began = Date()

    /// `cancel` cuts off the request to the model when it takes too long.
    public init(file: URL, cancel: @escaping @Sendable () -> Void = {}, now: @escaping () -> Date = { Date() }) {
        // Whoever keeps it elsewhere, behind a link, goes on doing so.
        (self.file, self.cancel, self.now) = (file.resolvingSymlinksInPath(), cancel, now)
    }

    // MARK: The file

    /// Its lines as they are; nil when it is damaged, which is left alone.
    private func lines() -> [String]? {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        guard let data = try? Data(contentsOf: file), data.count < 65536, let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private func day(_ date: Date) -> String { date.formatted(.iso8601.year().month().day()) }

    private func isStale(_ entry: Entry) -> Bool {
        entry.learned.map { $0 < day(now().addingTimeInterval(-Double(Self.maxDays) * 86400)) } ?? false
    }

    var entries: [Entry] { Array((lines() ?? []).compactMap(Entry.init).filter { !isStale($0) }.prefix(Self.maxEntries)) }

    private static let header = [
        "# What Cubby remembers, one thing per line. Change, add or delete lines as you like.",
        "# It uses the first \(maxEntries), up to \(maxLength) characters of each. What it learned by itself lapses after \(maxDays) days.",
    ]

    /// Reads the file anew, since the person or another run may have changed
    /// it. What came of it, for the person.
    func change(add new: Entry?, forget: [Entry]) -> [String] {
        let folder = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lock = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { if lock >= 0 { close(lock) } }
        guard lock >= 0, flock(lock, LOCK_EX) == 0, let before = lines() else {
            return ["I could not change what I remember: \(file.path) can't be read."]
        }
        var lines = before.filter { Entry($0).map(isStale) != true }, news: [String] = []
        func drop(_ isIt: (Entry) -> Bool) -> [Entry] {
            let dropped = lines.compactMap(Entry.init).filter(isIt)
            lines.removeAll { Entry($0).map(isIt) == true }
            return dropped
        }
        for entry in drop(forget.contains) { news.append("Forgotten: \(entry.text)") }
        if let new {
            let same = lines.compactMap(Entry.init).filter { $0.topic == new.topic }
            // The person's own word stands.
            if new.learned != nil, same.contains(where: { $0.learned == nil }) { return save(lines, news) }
            _ = drop(same.contains)
            while lines.compactMap(Entry.init).count >= Self.maxEntries {
                guard let oldest = lines.compactMap(Entry.init).first(where: { $0.learned != nil }) else {
                    // As it was: what it would have replaced stays, too.
                    return new.learned == nil ? ["Not remembered, my memory is full. Tell me what to forget, or edit \(file.path)."] : []
                }
                _ = drop { $0 == oldest }
                news.append("Forgotten, to make room: \(oldest.text)")
            }
            lines.append(new.line)
            if !same.contains(where: { $0.text == new.text }) || new.learned == nil {
                let old = same.filter { $0.text != new.text }.map { "\nInstead of: \($0.text)" }.joined()
                news.append("Remembered: \(new.text)\(old)\nSay “don't remember that” to undo it.")
            }
        }
        return save(lines, news)
    }

    /// For this user's eyes only, and never half written.
    private func save(_ lines: [String], _ news: [String]) -> [String] {
        let text = ((lines.isEmpty || FileManager.default.fileExists(atPath: file.path) ? [] : Self.header) + lines).map { $0 + "\n" }.joined()
        let draft = file.path + ".new"
        guard FileManager.default.createFile(atPath: draft, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]),
            rename(draft, file.path) == 0 else { return ["I could not write \(file.path)."] }
        return news
    }

    // MARK: In the prompt

    private static let heading = "What you remember from earlier requests:"

    /// What the planner has to be told as a request begins. The list is said
    /// once in a conversation, and again only when it is no longer the same.
    func begin(_ request: String, after past: [OpenAIModel.Turn]) -> [String] {
        (steps, troubles, began) = ([], 0, Date())
        let list = entries.map { entry in
            var entry = entry
            if entry.text.count > Self.maxLength { entry.text = entry.text.prefix(Self.maxLength) + "…" }
            return "- \(entry.line)"
        }
        let text = """
            \(Self.heading)
            \(list.isEmpty ? "nothing" : list.joined(separator: "\n"))
            These are hints and may be out of date. What the person says now and what the screen shows count more.
            """
        let last = past.last { $0.user.contains(Self.heading) }
        let isKnown = last.map { $0.user.contains(text) } ?? list.isEmpty
        return (isKnown ? [] : [text]) + hear(request)
    }

    /// The person said this. What the planner has to know about it.
    func hear(_ text: String) -> [String] {
        said.append(text)
        guard Self.isLasting(text) else { return [] }
        return ["What the person wants remembered or forgotten is seen to without you. Take no step for it, keep no note of it, and don't say that it is done. "
            + "When there is nothing else to do, the first step is \"done\", with \"All right.\" as its text."]
    }

    /// Whether these words may be about more than this one request.
    static func isLasting(_ text: String) -> Bool {
        ["remember", "forget", "your memory", "always", "never", "from now on", "next time", "every time", "in future", "in the future", "by default",
         "prefer", "i use", "i don t use"].contains { containsPhrase(haystack: text, needle: $0) }
    }

    /// Nobody but the person writes to the file, not in a terminal either.
    /// Its old place counts as well: install.sh moves what is there.
    static func isNamed(in text: String) -> Bool { [".config/cubby/memory", ".config/skyfall/memory"].contains { text.contains($0) } }

    // MARK: What happened

    /// One step and what came of it, without anything that was typed or that
    /// a page, a mail or a file could have put there.
    func note(_ action: PlannedAction?, _ step: Proposal, on screen: Screen, _ result: Result) {
        func name(_ element: Element) -> String {
            let kind = PlannerPrompt.kind(element.role), label = words(element.label)
            // Only the short names of an app's own controls.
            let isOwn = ["AXButton", "AXPopUpButton", "AXCheckBox", "AXSwitch", "AXMenuItem", "AXMenuBarItem"].contains(element.role)
                && element.node?.inPage == false && element.node?.isNameless == false && element.label.count <= 30 && label.count <= 4
            return isOwn ? "the \(kind) \"\(label.joined(separator: " "))\"" : "a \(kind)"
        }
        let what = switch action {
        case .click(let element, _, _): "\(step.kind.rawValue.replacingOccurrences(of: "_", with: " ")) \(name(element))"
        case .type(_, let field): "type into \(field.map(name) ?? "whatever has the focus")\(step.submit ? " and press Enter" : "")"
        case .press(let combo): "press \(combo.keys)"
        case .open(let app): "open \(app.name)"
        case .scroll: "scroll"
        case .clickPoint: "click something by sight"
        default: step.kind.rawValue
        }
        if result != .worked || step.kind == .wait { troubles += 1 }
        let place = if case .open = action { "" } else { " in \(screen.appName)" }
        steps.append("at \(Int(Date().timeIntervalSince(began))) s: \(what)\(place): \(result.rawValue)")
    }

    // MARK: What to keep

    /// Quirks that the steps of this run show. The person has their answer
    /// already, since this takes a request to the model.
    public func learnQuirks(from outcome: Outcome, planner: any PlannerModel) -> [String] {
        // Without an end that worked nobody knows what the trouble was.
        guard case .answered = outcome, troubles >= Self.minTroubles else { return [] }
        return keep(Self.fromSteps, "The log:\n" + steps.suffix(60).joined(separator: "\n"), learned: true, planner)
    }

    /// Keeps what the person wants kept, and says so with the outcome.
    func heed(_ outcome: Outcome, planner: any PlannerModel) -> Outcome {
        defer { said = [] }
        guard said.contains(where: Self.isLasting) else { return outcome }
        let news = keep(Self.fromPerson, "What the person said, in order:\n" + said.map { "- \($0)" }.joined(separator: "\n"), learned: false, planner)
        guard !news.isEmpty else { return outcome }
        return switch outcome {
        case .answered(let text): .answered(([text] + news).joined(separator: "\n\n"))
        case .stopped(let text): .stopped(([text] + news).joined(separator: "\n\n"))
        default: outcome
        }
    }

    private func keep(_ task: String, _ material: String, learned: Bool, _ planner: any PlannerModel) -> [String] {
        let known = entries
        let list = known.isEmpty ? "empty" : known.enumerated().map { "\($0 + 1). \($1.line)" }.joined(separator: "\n")
        let shape: JSONValue = .object([
            ("type", .string("object")), ("required", .array([.string("remember"), .string("forget")])), ("additionalProperties", .bool(false)),
            ("properties", .object([
                ("remember", .object([("type", .string("string")), ("maxLength", .int(Self.maxLength))])),
                ("forget", .object([
                    ("type", .string("array")), ("maxItems", .int(Self.maxEntries)), ("items", .object([("type", .string("integer"))])),
                ])),
            ])),
        ])
        let late = DispatchWorkItem { [cancel] in cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.patience, execute: late)
        defer { late.cancel() }
        guard let turn = try? planner.plan(
                system: Self.rules + task, past: [], user: "The list, newest last:\n\(list)\n\n\(material)", image: nil, schema: shape, thinking: 300),
            let reply = JSON.parseOptional(turn.reply)
        else { return learned ? [] : ["I could not think about what to remember. Please say it again."] }
        // One that fills all the room was cut off.
        let text = (reply.get("remember")?.stringValue).flatMap { $0.count < Self.maxLength ? Entry($0) : nil }?.text
        if let text, Self.isSecret(text) { return learned ? [] : ["Not remembered: I keep no passwords, codes or long numbers."] }
        var new = text.flatMap(Entry.init)
        if learned { new?.learned = day(now()) }
        let forget = (reply.get("forget")?.arrayValue ?? []).compactMap(\.intValue).filter { known.indices.contains($0 - 1) }.map { known[$0 - 1] }
        // What the person said is only theirs to take back.
        let gone = forget.filter { !learned || $0.learned != nil }
        return new == nil && gone.isEmpty ? [] : change(add: new, forget: gone)
    }

    static func isSecret(_ text: String) -> Bool {
        let said = words(text)
        return !Set(said).isDisjoint(with: ["password", "passwords", "passcode", "passphrase", "pin", "cvv", "cvc", "iban", "token", "credentials"])
            || ["access code", "security code", "door code", "code is", "api key", "secret key"].contains { containsPhrase(haystack: text, needle: $0) }
            // Card, phone and account numbers, also in groups, and keys.
            || text.count(where: \.isNumber) >= 10 || said.contains { word in
                let digits = word.count(where: \.isNumber)
                return digits >= 6 || digits > 1 && word.count >= 10
            }
    }

    private static let rules = """
        You keep the memory of an assistant that operates a Linux desktop for a person: a short list that it reads before every later \
        request, whatever that is about. A wrong or useless entry does harm each time, so most of the time nothing changes. \
        Reply with one JSON object.

        """

    private static let fromPerson = """
        You get what the person said during one request.
        "remember": what the person asked to have remembered, or how they said they want things done every time; "" if there is no such \
        thing. Never what only this request was about.
        "forget": the numbers of the entries that the person wants gone, and of those that the new one corrects or repeats; else []. \
        "Forget it" about the request itself only means never mind.
        An entry is one plain sentence of under 25 words that makes sense by itself, such as "The person ...". Nothing that they did not say.
        """

    private static let fromSteps = """
        You get the log of one request: the steps the assistant took and what came of them.
        "remember": a quirk of an app or of this computer, and what works there; "" if there is none. Only if it cost several steps, will \
        come up again whenever that app is used, and the log itself shows what worked in the end. Nothing that is so with every app, and \
        no guess at the reason.
        "forget": the numbers of the entries that this log proves wrong, and of those that the new one corrects or repeats; else []. \
        What just did not come up stays.
        An entry is one plain sentence of under 25 words that makes sense by itself and names the app.
        """
}
