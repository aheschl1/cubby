import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// The Linux desktop, read and driven through computer-use-linux
// ---------------------------------------------------------------------------

/// The front window as it was at one moment.
public struct Screen: Sendable {
    public var windowId: Int
    public var pid: Int32
    public var appId: String
    public var appName: String
    public var title: String
    public var elements: [Element]

    /// Enough of the names to tell a terminal or mail app by any of them.
    var appNames: String { "\(appName) \(appId)" }

    var focused: Element? {
        let focused = elements.filter { $0.node?.states.contains("focused") == true }
        return focused.first { isTextField($0.role) || $0.node?.isSecure == true } ?? focused.first
    }

    var focusedField: FocusedField? {
        focused.map {
            FocusedField(role: $0.role, label: $0.label, secure: $0.node?.isSecure == true, inPage: $0.node?.inPage == true)
        }
    }
}

public final class LinuxDesktop: Desktop, @unchecked Sendable {
    private let tools: any ToolServer
    private let reader: any TreeReader
    private let installed: [AppRef]
    private let launch: @Sendable (AppRef) throws -> Void

    /// The closures are what tests replace.
    public init(
        tools: any ToolServer, reader: any TreeReader, apps: [AppRef] = DesktopEntries.installed(),
        launch: @escaping @Sendable (AppRef) throws -> Void = DesktopEntries.launch
    ) {
        (self.tools, self.reader, self.installed, self.launch) = (tools, reader, apps, launch)
    }

    // MARK: Reading

    /// Throws while a password or permission prompt is open.
    private func requireNoPrompt(_ dialogs: [String]) throws {
        guard dialogs.isEmpty else {
            throw SkyfallError(dialogs.contains("locked")
                ? "The screen is locked." : "A system prompt is open. Passwords and permissions are yours to give.")
        }
        let windows = try tools.call("list_windows", []).get("windows")?.arrayValue ?? []
        for window in windows where window.get("hidden")?.boolValue != true {
            let pid = Int32(truncatingIfNeeded: window.get("pid")?.intValue ?? 0)
            if Prompts.isPromptOwner([
                window.get("app_id")?.stringValue, window.get("wm_class")?.stringValue, Prompts.processName(pid),
            ]) { throw SkyfallError("A system prompt is open. Passwords and permissions are yours to give.") }
        }
    }

    private func frontWindow() throws -> JSONValue {
        guard let window = try tools.call("focused_window", []).get("focused_window"),
            window.get("window_id")?.intValue != nil, window.get("pid")?.intValue != nil
        else { throw SkyfallError("No window is in front.") }
        return window
    }

    /// Read the front window. The prompt check and a second look at which
    /// window is in front come last, right before whatever the caller does.
    public func read() throws -> Screen {
        let window = try frontWindow()
        let id = window.get("window_id")!.intValue!, pid = window.get("pid")!.intValue!
        let reading = try reader.read(pid: Int32(truncatingIfNeeded: pid), title: window.get("title")?.stringValue ?? "")
        try requireNoPrompt(reading.dialogs)
        guard try frontWindow().get("window_id")?.intValue == id else {
            throw SkyfallError("Another window came to the front.")
        }
        let appId = window.get("app_id")?.stringValue ?? window.get("wm_class")?.stringValue ?? ""
        return Screen(
            windowId: id, pid: Int32(truncatingIfNeeded: pid), appId: appId, appName: name(appId),
            title: window.get("title")?.stringValue ?? "", elements: Roles.elements(reading.tree)
        )
    }

    private func name(_ appId: String) -> String {
        let id = DesktopEntries.bareId(appId)
        return installed.first { DesktopEntries.bareId($0.bundleId) == id }?.name ?? appId
    }

    // MARK: Acting

    /// Tool answers with `ok: false` did nothing, or cannot say.
    private func act(_ tool: String, _ arguments: [(String, JSONValue)]) throws {
        let reply = try tools.call(tool, arguments)
        guard reply.get("ok")?.boolValue == true else {
            throw SkyfallError("\(tool): \(reply.get("message")?.stringValue?.prefix(300) ?? "no confirmation that it worked")")
        }
    }

    private func target(_ element: Element, _ screen: Screen) throws -> [(String, JSONValue)] {
        guard let node = element.node else { throw SkyfallError("\(element.label) is not a live control.") }
        return [("element_identifier", .string(node.ref)), ("pid", .int(Int(screen.pid)))]
    }

    func click(_ element: Element, on screen: Screen) throws {
        guard let action = element.node?.clickAction else {
            throw SkyfallError("\(element.label) offers no click to accessibility tools.")
        }
        try act("perform_action", target(element, screen) + [("action", .string(action))])
    }

    /// Search and address fields take the text in place of what they hold;
    /// anything else keeps its content.
    func type(_ text: String, into element: Element, on screen: Screen) throws {
        guard isTextField(element.role), element.node?.isSecure == false else {
            throw SkyfallError("\(element.label) is not a field I type into.")
        }
        let field = FocusedField(role: element.role, label: element.label, inPage: element.node?.inPage == true)
        // `set_value` reads a number as a slider position only on sliders.
        if element.role == "AXTextField", field.isSearchOrAddress {
            try act("set_value", target(element, screen) + [("value", .string(text))])
        } else {
            try act("type_text", target(element, screen) + [("text", .string(text)), ("delivery", .string("background"))])
        }
    }

    /// Return goes to the field itself. Every other key needs the desktop's
    /// permission to act as a keyboard, which only the person can give.
    func press(_ combo: KeyCombo, on screen: Screen, allowKeyboard: Bool) throws {
        if combo.modifiers.isEmpty, combo.key == "return", let focused = screen.elements.first(where: { $0.role == "AXTextField" && $0.node?.states.contains("focused") == true }) {
            return try act("press_key", target(focused, screen) + [("key", .string("Enter")), ("delivery", .string("background"))])
        }
        guard allowKeyboard else {
            throw SkyfallError("Pressing \(linuxKeys(combo)) needs keyboard access. Run again with --keyboard; GNOME will ask you.")
        }
        try act("press_key", [("key", .string(linuxKeys(combo))), ("window_id", .int(screen.windowId))])
    }

    /// Return in the field that was just typed into, focused or not.
    func submit(_ element: Element, on screen: Screen) throws {
        try act("press_key", target(element, screen) + [("key", .string("Enter")), ("delivery", .string("background"))])
    }

    /// Start an app, or raise its window when it has one, and wait until it is
    /// in front.
    public func open(_ app: AppRef) throws {
        let id = DesktopEntries.bareId(app.bundleId)
        func isIt(_ window: JSONValue) -> Bool {
            [window.get("app_id")?.stringValue, window.get("wm_class")?.stringValue]
                .contains { $0.map(DesktopEntries.bareId) == id }
        }
        func window() throws -> JSONValue? {
            try tools.call("list_windows", []).get("windows")?.arrayValue?.first(where: isIt)
        }
        var found = try window()
        if found == nil { try launch(app) }
        let deadline = Date().addingTimeInterval(20)
        var raised = false
        while Date() < deadline {
            if let front = try? frontWindow(), isIt(front) { return }
            found = try window()
            if let windowId = found?.get("window_id"), !raised {
                raised = true
                try act("activate_window", [("window_id", windowId)])
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        throw SkyfallError("\(app.name) did not come to the front.")
    }

    // MARK: Desktop

    public func frontApp() -> DesktopApp? {
        guard let window = try? frontWindow() else { return nil }
        let id = window.get("app_id")?.stringValue ?? ""
        return DesktopApp(name: name(id), bundleId: id, pid: Int32(truncatingIfNeeded: window.get("pid")?.intValue ?? 0))
    }

    public func app(pid: Int32) -> DesktopApp? { frontApp().flatMap { $0.pid == pid ? $0 : nil } }

    public func tree(frontPid: Int32?) throws -> LiveTree {
        let started = Date()
        let screen = try read()
        guard frontPid == nil || frontPid == screen.pid else { throw SkyfallError("Another app came to the front.") }
        return LiveTree(
            app: (screen.appName, screen.pid), elements: screen.elements,
            walkMs: Date().timeIntervalSince(started) * 1000
        )
    }

    public func displays() -> [DisplayGeometry] { [] }
    /// Clicks go to accessibility elements only, so nothing looks at pixels.
    public func capture(maxWidth: UInt32) throws -> DesktopCapture { throw SkyfallError("screenshots are not used on Linux") }
    public func focusedField(pid: Int32?) -> FocusedField? { (try? read())?.focusedField }
    public func openDialogText() -> String? { (try? read())?.elements.lazy.compactMap(\.dialog).first }
    public func apps() -> [AppRef] { installed }
    public var appAliases: [String: String] { DesktopEntries.aliases(installed) }
}

/// The keys as computer-use-linux writes them. Command is Ctrl here.
func linuxKeys(_ combo: KeyCombo) -> String {
    let modifiers = combo.modifiers.map { ["command": "Ctrl", "control": "Ctrl", "option": "Alt", "shift": "Shift"][$0] ?? $0 }
    let names = ["return": "Enter", "escape": "Escape", "delete": "BackSpace", "space": "space", "tab": "Tab",
        "up": "Up", "down": "Down", "left": "Left", "right": "Right"]
    var unique: [String] = []
    for name in modifiers where !unique.contains(name) { unique.append(name) }
    return (unique + [names[combo.key] ?? combo.key]).joined(separator: "+")
}
