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
