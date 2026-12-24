import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// A desktop of its own, so that the person can go on working on theirs
//
// linux/own-desktop starts a second GNOME Shell without a screen. All that
// makes it another desktop is the environment that a program is given, so
// that decides whose windows and whose keyboard it gets. A half of one would
// be filled up from the person's session: all of it or nothing.
// ---------------------------------------------------------------------------

public struct OwnDesktop: Sendable {
    private let program: String
    /// What a program needs to be on that desktop.
    public let environment: [String: String]

    /// Starts it, unless it runs. Throws rather than fall back on the desktop
    /// of the person.
    public init(program: String, theirs: [String: String] = ProcessInfo.processInfo.environment) throws {
        self.program = program
        environment = try Self.checked(Self.run(program, ["start"]), theirs: theirs)
    }

    /// The names without which a program would end up on the person's desktop.
    private static let needed = [
        "DBUS_SESSION_BUS_ADDRESS", "WAYLAND_DISPLAY", "DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR", "AT_SPI_BUS_ADDRESS",
        "XDG_CURRENT_DESKTOP", "XDG_SESSION_TYPE", "XDG_SESSION_DESKTOP", "DESKTOP_SESSION", "XDG_CONFIG_HOME", "XDG_DATA_HOME",
    ]
    private static let different = ["DBUS_SESSION_BUS_ADDRESS", "WAYLAND_DISPLAY", "DISPLAY", "XDG_RUNTIME_DIR"]

    static func checked(_ lines: String, theirs: [String: String]) throws -> [String: String] {
        var found: [String: String] = [:]
        for line in lines.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            found[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        for name in needed where found[name]?.isEmpty != false { throw SkyfallError("my own workspace has no \(name)") }
        for name in different where found[name] == theirs[name] { throw SkyfallError("my own workspace has the \(name) of yours") }
        // The pointer that the helper makes itself is one for the whole
        // computer. Its marks are for a person to see. What it was allowed on
        // the person's desktop is no business of this one.
        found["CU_DISABLE_ABS_POINTER"] = "1"
        found["COMPUTER_USE_LINUX_INDICATOR"] = "off"
        found["COMPUTER_USE_LINUX_PERSIST_REMOTE_DESKTOP"] = "0"
        return found
    }

    /// Start an app there, or another window of one.
    public func open(_ app: AppRef, newWindow: Bool = false) throws {
        guard let file = app.url else { throw SkyfallError("\(app.name) has no launcher.") }
        _ = try Self.run(program, ["open", file] + (newWindow ? ["new"] : []))
    }

    /// The titles of its windows; nil when it is no longer there.
    public func windows() -> [String]? {
        (try? Self.run(program, ["windows"])).map { $0.split(separator: "\n").map(String.init) }
    }

    /// Ends it when nothing is open there. Windows stay, since they may hold
    /// something unsaved, and the next request may be about them.
    public func closeIfEmpty() {
        if windows()?.isEmpty == true { _ = try? Self.run(program, ["close"]) }
    }

    private static func run(_ program: String, _ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        (process.standardInput, process.standardOutput, process.standardError) = (FileHandle.nullDevice, output, errors)
        try process.run()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let trouble = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SkyfallError(trouble.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return said
    }
}

/// Whose desktop a request is carried out on.
public enum Place: String, Sendable {
    case own, theirs

    /// What the person's own words say about it; nil when they say nothing.
    /// A question by itself, before anything is read from a screen: no page or
    /// mail can have a say in it.
    public static func asked(for request: String, planner: any PlannerModel) -> Place? {
        guard mayTell(request) else { return nil }
        let shape: JSONValue = .object([
            ("type", .string("object")), ("required", .array([.string("where")])), ("additionalProperties", .bool(false)),
            ("properties", .object([("where", .object([
                ("type", .string("string")), ("enum", .array(["own", "theirs", "unsaid"].map { .string($0) })),
            ]))])),
        ])
        guard let turn = try? planner.plan(system: rules, past: [], user: "The request:\n\(request)", image: nil, schema: shape, thinking: 0)
        else { return nil }
        return JSON.parseOptional(turn.reply)?.get("where")?.stringValue.flatMap(Place.init)
    }

    /// Whether these words may be about where to work. Asking takes a second,
    /// which most requests need not wait for. Rather once too often: the
    /// model then tells a wallpaper from a wish.
    static func mayTell(_ request: String) -> Bool {
        let said = Set(words(request))
        return !said.isDisjoint(with: [
            "background", "desktop", "desktops", "workspace", "workspaces", "screen", "here", "meanwhile", "parallel", "hidden", "invisible", "invisibly", "unseen", "apart",
            "separate", "separately", "yourself", "silently", "quietly", "watch", "disturb", "disturbing", "interrupt", "interrupting", "bother", "bothering",
        ]) || ["while i", "while we", "your own", "my way", "out of the way", "so i can", "taking over", "keep working", "go on working", "in front of me", "show me how", "let me see"]
            .contains { containsPhrase(haystack: request, needle: $0) }
    }

    private static let rules = """
        An assistant operates a Linux computer for a person. It can work on the person's desktop, where they see it and share the mouse \
        and keyboard with it, or out of their way on a hidden desktop of its own. You get a request. Say where the person wants it \
        done. Reply with one JSON object.
        "where":
          own     they say that the assistant should work out of their way: apart from them, unseen, or while they do something else, \
        also on a workspace or desktop of its own.
          theirs  they say that it should work where they are: on their desktop or screen, before their eyes, or in a window or page \
        that they have open now.
          unsaid  neither. Most requests are only about what to do.
        Judge only how the assistant should work. Words such as background, desktop, workspace, screen or window are often what the task is about: a \
        picture for the desktop background, a file on the desktop, music in the background, a window to close. Those say nothing \
        about where to work.
        """
}
