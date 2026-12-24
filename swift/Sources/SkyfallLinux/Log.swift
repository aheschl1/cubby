import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// What happened in a request, for a person to read afterwards
// ---------------------------------------------------------------------------

/// One file for each run. They hold what was asked, typed and answered, so
/// they are for this user's eyes only, and only the newest are kept.
public final class Log: @unchecked Sendable {
    public static let most = 200
    private let lock = NSLock()
    private let file: FileHandle
    private let clock = DateFormatter()

    /// Nothing when it can't be written: a run does not depend on it.
    public init?(in folder: URL, now: Date = Date()) {
        let files = FileManager.default, name = DateFormatter()
        for it in [name, clock] { it.locale = Locale(identifier: "en_US_POSIX") }
        (name.dateFormat, clock.dateFormat) = ("yyyy-MM-dd_HH-mm-ss-SSS", "HH:mm:ss.SSS")
        try? files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Names sort by time. Other files in there are somebody else's.
        let old = ((try? files.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.range(of: #"^\d{4}-\d\d-\d\d_[\d-]+\.log$"#, options: .regularExpression) != nil }.sorted()
        for it in old.dropLast(Self.most - 1) { try? files.removeItem(at: folder.appendingPathComponent(it)) }
        let path = folder.appendingPathComponent(name.string(from: now) + ".log").path
        guard files.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]),
            let file = FileHandle(forWritingAtPath: path) else { return nil }
        self.file = file
    }

    public func write(_ text: String) {
        lock.withLock {
            let lines = text.replacingOccurrences(of: "\n", with: "\n             ")
            // A full disk must not end the run.
            try? file.write(contentsOf: Data("\(clock.string(from: Date())) \(lines)\n".utf8))
        }
    }
}

/// Notes what the planner answers and how long it takes, and with `whole` also
/// all it is shown.
public final class LoggedPlanner: PlannerModel {
    private let planner: any PlannerModel, log: Log, whole: Bool
    public init(_ planner: any PlannerModel, log: Log, whole: Bool) { (self.planner, self.log, self.whole) = (planner, log, whole) }

    public func plan(system: String, past: [OpenAIModel.Turn], user: String, image: URL?, schema: JSONValue, thinking: Int) throws -> OpenAIModel.Turn {
        if whole { log.write("shown to the model\(image == nil ? "" : ", with a picture"):\n\(past.isEmpty ? system + "\n\n" : "")\(user)") } else if let front = user.split(separator: "\n").first(where: { $0.hasPrefix("Front window: ") }) { log.write(String(front)) }
        let started = Date()
        func took() -> String { String(format: "%.1f s", Date().timeIntervalSince(started)) }
        do {
            let turn = try planner.plan(system: system, past: past, user: user, image: image, schema: schema, thinking: thinking)
            if whole, !turn.reasoning.isEmpty { log.write("it thought:\n\(turn.reasoning)") }
            log.write("model, \(took())\(image == nil ? "" : ", with a picture"): \(turn.reply)")
            return turn
        } catch {
            log.write("model, \(took()), failed: \(error)")
            throw error
        }
    }
}
