import Foundation
import SkyfallCore
import Testing

@testable import SkyfallLinux

/// Says where the person wants it done, or fails.
private final class PlacePlanner: PlannerModel {
    let reply: String?
    var prompts: [String] = []
    init(_ reply: String?) { self.reply = reply }
    func plan(system: String, past: [OpenAIModel.Turn], user: String, image: URL?, schema: JSONValue, thinking: Int) throws -> OpenAIModel.Turn {
        prompts.append(user)
        guard let reply else { throw SkyfallError("no server") }
        return OpenAIModel.Turn(user: user, reply: reply, reasoning: "")
    }
}

/// A stand-in for linux/own-desktop that prints `lines` at its start, and notes what it is asked for.
private func fakeProgram(_ lines: String, windows: String = "", exit code: Int = 0) throws -> (program: String, asked: () -> String) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("own-desktop-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let program = folder.appendingPathComponent("own-desktop").path, log = folder.appendingPathComponent("log").path
    try """
        #!/bin/bash
        echo "$@" >> '\(log)'
        case $1 in
        start) cat <<'LINES'
        \(lines.replacingOccurrences(of: "\n", with: "\n        "))
        LINES
        [ \(code) = 0 ] || echo 'no shell' >&2; exit \(code);;
        windows) printf '\(windows)';;
        esac
        """.replacingOccurrences(of: "\n        ", with: "\n").write(toFile: program, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program)
    return (program, { (try? String(contentsOfFile: log, encoding: .utf8)) ?? "" })
}

private let theirs = [
    "DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1/bus", "WAYLAND_DISPLAY": "wayland-0", "DISPLAY": ":0", "XDG_RUNTIME_DIR": "/run/user/1",
]
private let ours = [
    "DBUS_SESSION_BUS_ADDRESS": "unix:abstract=/tmp/x", "WAYLAND_DISPLAY": "wayland-77", "DISPLAY": ":2", "XAUTHORITY": "/x",
    "XDG_RUNTIME_DIR": "/run/user/1/own", "AT_SPI_BUS_ADDRESS": "unix:path=/b", "XDG_CURRENT_DESKTOP": "GNOME", "XDG_SESSION_TYPE": "wayland",
    "XDG_SESSION_DESKTOP": "ubuntu", "DESKTOP_SESSION": "ubuntu", "XDG_CONFIG_HOME": "/c", "XDG_DATA_HOME": "/d",
]
private func lines(_ environment: [String: String]) -> String { environment.map { "\($0)=\($1)" }.joined(separator: "\n") }

struct OwnDesktopTests {
    @Test("Half of a desktop, or the person's, is none: the helper would fill it up from their session")
    func needsAll() throws {
        let whole = try OwnDesktop.checked(lines(ours), theirs: theirs)
        #expect(whole["DBUS_SESSION_BUS_ADDRESS"] == "unix:abstract=/tmp/x")
        // The helper's own pointer is one for the whole computer.
        #expect(whole["CU_DISABLE_ABS_POINTER"] == "1")
        for name in ours.keys {
            #expect(throws: SkyfallError.self) { try OwnDesktop.checked(lines(ours.filter { $0.key != name }), theirs: theirs) }
            #expect(throws: SkyfallError.self) { try OwnDesktop.checked(lines(ours.merging([name: ""]) { $1 }), theirs: theirs) }
        }
        // Also the runtime folder: whatever puts a socket there would replace theirs.
        for (name, value) in theirs {
            #expect(throws: SkyfallError.self) { try OwnDesktop.checked(lines(ours.merging([name: value]) { $1 }), theirs: theirs) }
        }
    }

    @Test("One that does not start says why, and nothing goes on")
    func doesNotStart() throws {
        let (program, _) = try fakeProgram(lines(ours), exit: 1)
        #expect { try OwnDesktop(program: program, theirs: theirs) } throws: { "\($0)".contains("no shell") }
    }

    @Test("It is closed when nothing is open there, and stays for what is", arguments: [("", true), ("Draft - Text Editor\\n", false)])
    func closes(windows: String, isClosed: Bool) throws {
        let (program, asked) = try fakeProgram(lines(ours), windows: windows)
        let own = try OwnDesktop(program: program, theirs: theirs)
        #expect(own.windows() == (isClosed ? [] : ["Draft - Text Editor"]))
        own.closeIfEmpty()
        #expect(asked().contains("close") == isClosed)
        // Never what would lose something.
        #expect(!asked().contains("anyway"))
    }

    @Test("Apps are started there")
    func opens() throws {
        let (program, asked) = try fakeProgram(lines(ours))
        let own = try OwnDesktop(program: program, theirs: theirs), app = AppRef(bundleId: "x", name: "X", url: "/x y.desktop")
        try own.open(app)
        try own.open(app, newWindow: true)
        #expect(asked().contains("open /x y.desktop\nopen /x y.desktop new\n"))
    }

    @Test("The environment reaches a helper, without what is only Skyfall's own")
    func environment() throws {
        let pipe = try LinePipe("/bin/sh", ["-c", "echo $WAYLAND_DISPLAY $SKYFALL_DESKTOP_ID."], timeout: 5,
            environment: ["WAYLAND_DISPLAY": "wayland-77", "SKYFALL_DESKTOP_ID": "1"])
        defer { pipe.close() }
        #expect(try pipe.line(until: Date().addingTimeInterval(5)) == "wayland-77 .")
    }

    @Test("Only the person's words decide the place", arguments: [
        (#"{"where": "own"}"#, Place.own), (#"{"where": "theirs"}"#, .theirs), (#"{"where": "unsaid"}"#, nil), ("what?", nil), (nil, nil),
    ] as [(String?, Place?)])
    func asked(reply: String?, place: Place?) {
        let planner = PlacePlanner(reply)
        #expect(Place.asked(for: "do it on your desktop", planner: planner) == place)
        #expect(planner.prompts == ["The request:\ndo it on your desktop"])
    }

    @Test("Most requests are not held up by that question")
    func notAsked() {
        let planner = PlacePlanner(#"{"where": "own"}"#)
        for request in ["open the calculator", "message Sam that I am late", "find a cheap motor and put it into the cart", "rename the photos in Downloads"] {
            #expect(Place.asked(for: request, planner: planner) == nil)
        }
        #expect(planner.prompts.isEmpty)
        for request in ["do it in the background", "Fill in the form while I write", "tidy up, but stay out of my way", "do that here on my screen", "set a new desktop background"] {
            #expect(Place.asked(for: request, planner: planner) == .own)
        }
        #expect(planner.prompts.count == 5)
    }

    @Test("What they said now counts, then what they said before, then the setting")
    func order() {
        var it = Conversation()
        #expect(it.move(asked: nil, isUsuallyApart: false) == .theirs)
        #expect(it.move(asked: nil, isUsuallyApart: true) == .own)
        it.terminals = [7]
        #expect(it.move(asked: .own, isUsuallyApart: false) == .own)
        #expect(it.terminals == [7])
        // The next request goes on there, although nothing says so.
        #expect(it.move(asked: nil, isUsuallyApart: false) == .own)
        #expect(it.emptied().asked == .own)
        #expect(it.move(asked: .theirs, isUsuallyApart: true) == .theirs)
        #expect(it.terminals.isEmpty)
        #expect(it.move(asked: nil, isUsuallyApart: true) == .theirs)
    }

    @Test("The place survives the file of the conversation")
    func isSaved() {
        var it = Conversation()
        it.past = [OpenAIModel.Turn(user: "a", reply: "{}", reasoning: "")]
        _ = it.move(asked: .own, isUsuallyApart: false)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("conversation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        it.save(to: file)
        #expect(Conversation(file: file, notOlderThan: 60) == it)
    }

    @Test("The planner hears of the place when it is another than last time")
    func isTold() {
        let first = PlannerPrompt.place(isApart: true, after: [])
        #expect(first.count == 1)
        let past = [OpenAIModel.Turn(user: first[0], reply: "{}", reasoning: "")]
        #expect(PlannerPrompt.place(isApart: true, after: past).isEmpty)
        #expect(PlannerPrompt.place(isApart: false, after: past).count == 1)
        #expect(PlannerPrompt.place(isApart: false, after: []).isEmpty)
    }
}
