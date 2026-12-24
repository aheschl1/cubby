import Foundation
import Testing
@testable import SkyfallCore
@testable import SkyfallLinux

private func tree(_ name: String) throws -> [Element] {
    let file = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Trees"))
    return Roles.elements(try #require(try JSON.parse(String(contentsOf: file, encoding: .utf8)).arrayValue))
}

/// Trees recorded on Ubuntu 26.04 from real apps.
struct RecordedTreeTests {
    @Test func calculator() throws {
        let usable = try tree("calculator").filter(\.enabled)
        #expect(usable.contains { $0.role == "AXButton" && $0.label == "7" && $0.node?.clickAction == "click" })
        #expect(usable.filter { $0.label == "Main Menu" }.count == 1, "the button without an action is no twin")
        #expect(usable.contains { $0.role == "AXTextArea" })
        #expect(!usable.contains { $0.role == "AXStaticText" })
    }

    @Test func firefox() throws {
        let elements = try tree("firefox"), usable = elements.filter(\.enabled)
        func one(_ label: String) -> Element? { usable.filter { $0.label == label }.count == 1 ? usable.first { $0.label == label } : nil }
        #expect(one("Search products")?.role == "AXTextField" && one("Search products")?.node?.inPage == true)
        #expect(one("Search with Google or enter address")?.node?.inPage == false)
        #expect(one("Help")?.node?.clickAction == "jump")
        #expect(one("Subscribe to news")?.on == false)
        let password = try #require(elements.first { $0.role == "AXSecureTextField" })
        #expect(!password.enabled && password.node?.isSecure == true)
        // The row says which of two buttons of the same name is meant.
        let cart = try #require(usable.first { $0.label == "Add to cart" })
        guard case .settled(let blue) = settleTwin(cart, in: elements, task: "add the blue shoes to the cart") else {
            Issue.record("could not tell the buttons apart")
            return
        }
        #expect(blue.y > cart.y)
        guard case .ambiguous = settleTwin(cart, in: elements, task: "click add to cart") else {
            Issue.record("guessed one of two buttons")
            return
        }
    }

    @Test("Rows without an action are shown to nobody")
    func settings() throws {
        let elements = try tree("settings")
        #expect(elements.contains { $0.label == "Bluetooth" } && !elements.contains { $0.label == "Bluetooth" && $0.enabled })
    }

    @Test func dialogText() {
        let elements = Roles.elements([
            control(1, "dialog", "Empty Trash?"), control(2, "label", "All items will be permanently deleted.", parent: 1),
            control(3, "button", "OK", parent: 1), control(4, "button", "Other"),
        ])
        let ok = elements.first { $0.label == "OK" }
        #expect(ok?.dialog?.contains("permanently deleted") == true && agreesToRiskyDialog(ok!))
        #expect(elements.first { $0.label == "Other" }?.dialog == nil)
    }
}

struct DesktopEntryTests {
    private let files = """
        [Desktop Entry]
        Type=Application
        Name=Files
        Name[de]=Dateien

        [Desktop Action new]
        Name=New Window
        """

    @Test func names() {
        #expect(DesktopEntries.visibleName(files, desktop: "ubuntu:GNOME") == "Files")
        #expect(DesktopEntries.visibleName(files + "\n[Desktop Entry]\nNoDisplay=true", desktop: "GNOME") == nil)
        #expect(DesktopEntries.visibleName("[Desktop Entry]\nType=Application\nName=X\nOnlyShowIn=KDE;", desktop: "ubuntu:GNOME") == nil)
        #expect(DesktopEntries.visibleName("[Desktop Entry]\nType=Link\nName=X", desktop: "GNOME") == nil)
    }

    @Test func aliasesNameInstalledApps() {
        let apps = [AppRef(bundleId: "firefox.desktop", name: "Firefox")]
        #expect(DesktopEntries.aliases(apps) == ["browser": "firefox"])
        #expect(DesktopEntries.aliases([]).isEmpty)
    }

    @Test func articles() {
        let apps = [AppRef(bundleId: "a", name: "Calculator"), AppRef(bundleId: "b", name: "Help")]
        #expect(withoutArticle("Open the calculator", apps: apps) == "open Calculator")
        #expect(withoutArticle("open the calculator app", apps: apps) == "open Calculator")
        #expect(withoutArticle("open the help page", apps: apps) == "open the help page")
        #expect(withoutArticle("open the calculator and click 7", apps: apps) == "open the calculator and click 7")
    }

    @Test func keys() {
        #expect(linuxKeys(KeyCombo(modifiers: ["command", "shift"], key: "t")) == "Ctrl+Shift+t")
        #expect(linuxKeys(KeyCombo(modifiers: ["command", "control"], key: "return")) == "Ctrl+Enter")
    }
}

/// A shell script that speaks just enough MCP.
struct MCPClientTests {
    private func client(_ answer: String, timeout: Double = 5) throws -> MCPClient {
        try MCPClient(command: "sh", arguments: ["-c", """
            read -r _; echo '{"jsonrpc":"2.0","id":1,"result":{}}'; read -r _; read -r _
            \(answer)
            """], timeout: timeout)
    }

    @Test func readsTheReply() throws {
        let client = try client(#"""
            echo '{"jsonrpc":"2.0","method":"notifications/message","params":{}}'
            echo '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"{\"ok\":true}"}]}}'; exec sleep 5
            """#)
        defer { client.close() }
        #expect(try client.call("x", []).get("ok")?.boolValue == true)
    }

    @Test("After no answer, nothing more is sent")
    func timesOut() throws {
        let client = try client("exec sleep 30", timeout: 0.3)
        defer { client.close() }
        #expect(throws: SkyfallError.self) { try client.call("click", []) }
        let started = Date()
        #expect(throws: SkyfallError.self) { try client.call("click", []) }
        #expect(Date().timeIntervalSince(started) < 0.2)
    }

    @Test func toolErrorsThrow() throws {
        let client = try client(#"""
            echo '{"jsonrpc":"2.0","id":2,"result":{"isError":true,"content":[{"type":"text","text":"stale"}]}}'; exec sleep 5
            """#)
        defer { client.close() }
        #expect(throws: SkyfallError.self) { try client.call("x", []) }
    }

    @Test("Closing does not wait for what the server started")
    func closesAtOnce() throws {
        let client = try client("sleep 4 & sleep 4")
        let started = Date()
        client.close()
        #expect(Date().timeIntervalSince(started) < 1)
    }

    @Test func serverEnds() throws {
        let client = try client("exit 0")
        #expect(throws: SkyfallError.self) { try client.call("x", []) }
    }
}

/// The reader's own D-Bus, held against GLib's and against a bus made up here.
struct WireTests {
    private func python(_ test: String) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-c", """
            import functools, os, select, socket, struct, threading, time
            from gi.repository import Gio, GLib
            missed = []
            \(ScreenReader.wire)
            bus, far = socket.socketpair()
            bus.setblocking(False)
            def messages(data):
                while data:
                    size = Gio.DBusMessage.bytes_needed(data)
                    yield Gio.DBusMessage.new_from_blob(data[:size], 0)
                    data = data[size:]
            def answer(message, body, serial=7):
                reply = message.new_method_reply()
                reply.set_body(GLib.Variant.new_tuple(*body))
                reply.set_serial(serial)
                return bytes(reply.to_blob(0))
            at = (":1.5", "/org/a11y/atspi/accessible/12")
            \(test)
            """]
        (process.standardOutput, process.standardError) = (output, output)
        try process.run()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return said
    }

    @Test("GLib understands what is asked, and what GLib answers is understood")
    func speaks() throws {
        #expect(try python("""
            bodies = [[GLib.Variant("au", [1, 2])], [GLib.Variant("s", "Größe")], [GLib.Variant("v", GLib.Variant("(so)", (":1.5", "/a/b")))],
                      [GLib.Variant("a(so)", [(":1.5", "/a"), (":1.60", "/bcd")])], [GLib.Variant("(iiii)", (-3, 4, 500, 6))],
                      [GLib.Variant("v", GLib.Variant("d", 0.5))], [GLib.Variant("a{ss}", {"valuetext": "Low", "x": ""})],
                      [GLib.Variant("a(ua(so))", [(2, [(":1.5", "/l")]), (5, [])])], [GLib.Variant("as", [])], [GLib.Variant("b", True)], []]
            asked = [None, strings("a.b", "Name"), number("i", 0, -1), number("u", 1)]
            calls = [(at, "org.a11y.atspi.Text", "GetText", asked[i % 4]) for i in range(len(bodies))]
            def serve():
                got, data = [], b""
                while len(got) < len(calls):
                    data += far.recv(65536)
                    got = list(messages(data))
                for i, m in enumerate(got):
                    args = m.get_body().unpack() if m.get_body() else ()
                    if (m.get_destination(), m.get_path(), m.get_interface(), m.get_member()) != (*at, "org.a11y.atspi.Text", "GetText") \\
                            or args != [(), ("a.b", "Name"), (0, -1), (1,)][i % 4]: print("asked wrongly", i, args)
                # The last first, and in pieces.
                data = b"".join(answer(m, b) for m, b in reversed(list(zip(got, bodies))))
                for i in range(0, len(data), 13): far.sendall(data[i:i + 13])
            threading.Thread(target=serve).start()
            found = batch(calls)
            for one_, body in zip(found, bodies):
                if one_ != GLib.Variant.new_tuple(*body).unpack(): print("read wrongly", one_, body)
            print("done", missed)
            """) == "done []\n")
    }

    @Test("An app that does not answer is missed, and its late reply is nobody else's")
    func waits() throws {
        #expect(try python("""
            def serve():
                global late
                asked = list(messages(far.recv(65536)))
                late = answer(asked[1], [GLib.Variant("s", "late")])
                error = asked[0].new_method_error_literal("org.x.Gone", "gone")
                error.set_serial(9)
                far.sendall(bytes(error.to_blob(0)))
            threading.Thread(target=serve).start()
            print(batch([(at, "a.b", "First", None), (at, "a.b", "Second", None)]), missed)
            def again(): far.sendall(late + answer(next(messages(far.recv(65536))), [GLib.Variant("s", "mine")]))
            threading.Thread(target=again).start()
            print(batch([(at, "a.b", "Third", None)]))
            """) == "[None, None] ['Second']\n[('mine',)]\n")
    }

    @Test("A bus that stops taking requests gets the rest of a message later")
    func resumes() throws {
        #expect(try python("""
            many = [(at, "a.b", "Many", strings("x" * 900))] * 3000
            batch(many)
            print(len(missed), len(unsent) > 0)
            count = 0
            def serve():
                data = b""
                while True:
                    data += far.recv(1 << 20)
                    size = Gio.DBusMessage.bytes_needed(data) if len(data) >= 16 else 0
                    while 16 <= size <= len(data):
                        m, data = Gio.DBusMessage.new_from_blob(data[:size], 0), data[size:]
                        if m.get_member() == "Last": far.sendall(answer(m, [GLib.Variant("i", 5)]))
                        size = Gio.DBusMessage.bytes_needed(data) if len(data) >= 16 else 0
            threading.Thread(target=serve, daemon=True).start()
            print(batch([(at, "a.b", "Last", None)]))
            """) == "3000 True\n[(5,)]\n")
    }
}
