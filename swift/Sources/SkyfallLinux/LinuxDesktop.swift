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
    /// A page in it is still loading.
    var busy = false
    /// What tools call the window; nothing when none is in front.
    var window: [(String, JSONValue)] { windowId == 0 ? [] : [("window_id", .int(windowId))] }

    /// Enough of the names to tell a terminal or mail app by any of them.
    /// Everything that tells whether a step had an effect.
    var state: String {
        (focused?.node?.ref ?? "") + "\u{1d}" + content
    }

    /// The same without the focus, which moves before anything else does.
    var content: String {
        title + "\u{1d}" + elements.map { "\($0.role)\u{1f}\($0.label)\u{1f}\($0.on.map(String.init) ?? "")\u{1f}\($0.enabled)\u{1f}\($0.node?.value ?? "")\u{1f}\($0.node?.fullText ?? "")\u{1f}\($0.node?.states.contains("selected") == true)\u{1f}\($0.node?.isShowing == true)" }
            .joined(separator: "\u{1e}")
    }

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

/// What ends a run for good: prompts that are the person's to answer, and
/// things the agent never does. Any other error is one step that failed.
struct HardStop: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

public final class LinuxDesktop: Desktop, @unchecked Sendable {
    private let tools: any ToolServer
    private let reader: any TreeReader
    private let installed: [AppRef]
    /// Whether it may use the pointer and the keyboard themselves.
    private let keyboard: Bool
    private let launch: @Sendable (AppRef) throws -> Void

    /// The closures are what tests replace.
    public init(
        tools: any ToolServer, reader: any TreeReader, apps: [AppRef] = DesktopEntries.installed(),
        keyboard: Bool = false,
        launch: @escaping @Sendable (AppRef) throws -> Void = DesktopEntries.launch
    ) {
        (self.tools, self.reader, self.installed, self.keyboard, self.launch) = (tools, reader, apps, keyboard, launch)
    }

    // MARK: Reading

    /// Throws while a password or permission prompt is open.
    private func requireNoPrompt(_ dialogs: [String]) throws {
        guard dialogs.isEmpty else {
            throw HardStop(dialogs.contains("locked")
                ? "The screen is locked." : "A system prompt is open. Passwords and permissions are yours to give.")
        }
        let windows = try tools.call("list_windows", []).get("windows")?.arrayValue ?? []
        for window in windows where window.get("hidden")?.boolValue != true {
            let pid = Int32(truncatingIfNeeded: window.get("pid")?.intValue ?? 0)
            if Prompts.isPromptOwner([
                window.get("app_id")?.stringValue, window.get("wm_class")?.stringValue, Prompts.processName(pid),
            ]) { throw HardStop("A system prompt is open. Passwords and permissions are yours to give.") }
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
            title: window.get("title")?.stringValue ?? "", elements: Roles.elements(reading.tree, keyboard: keyboard),
            busy: reading.tree.contains { $0.get("states")?.arrayValue?.contains(.string("busy")) == true }
        )
    }

    /// The desktop with no window in front, as after login or in the overview.
    func readEmpty() throws -> Screen {
        try requireNoPrompt(reader.read(pid: 0, title: "").dialogs)
        guard (try? frontWindow()) == nil else { throw SkyfallError("A window came to the front.") }
        return Screen(windowId: 0, pid: 0, appId: "", appName: "none", title: "the desktop, with no window in front", elements: [])
    }

    func isOpen(_ app: AppRef) -> Bool {
        let id = DesktopEntries.bareId(app.bundleId)
        return ((try? tools.call("list_windows", []))?.get("windows")?.arrayValue ?? []).contains {
            $0.get("app_id")?.stringValue.map(DesktopEntries.bareId) == id
        }
    }

    private func name(_ appId: String) -> String {
        let id = DesktopEntries.bareId(appId)
        return installed.first { DesktopEntries.bareId($0.bundleId) == id }?.name ?? appId
    }

    // MARK: Acting

    /// Tool answers with `ok: false` did nothing, or cannot say.
    private func act(_ tool: String, _ arguments: [(String, JSONValue)]) throws {
        var reply = try tools.call(tool, arguments)
        // The first text for an app without such a route: nothing was sent,
        // and the same call again goes through the keyboard.
        if keyboard, let background = reply.get("background"), background.get("retry_to_continue")?.boolValue == true,
            background.get("delivered")?.boolValue == false {
            reply = try tools.call(tool, arguments)
        }
        guard reply.get("ok")?.boolValue == true else {
            throw SkyfallError("\(tool): \(reply.get("message")?.stringValue?.prefix(300) ?? "no confirmation that it worked")")
        }
    }

    private func target(_ element: Element, _ screen: Screen) throws -> [(String, JSONValue)] {
        guard let node = element.node else { throw SkyfallError("\(element.label) is not a live control.") }
        return [("element_identifier", .string(node.ref)), ("pid", .int(Int(screen.pid)))]
    }

    func click(_ element: Element, on screen: Screen) throws {
        guard let node = element.node, let action = node.clickAction else {
            if keyboard, element.node?.needsPointer == true { return try point(at: element, on: screen) }
            throw SkyfallError("\(element.label) offers no click to accessibility tools.")
        }
        try act("perform_action", target(element, screen) + [("action", .string(action))])
    }

    enum Typing { case asBefore, replace, add }

    /// Search and address fields take the text in place of what they hold;
    /// anything else keeps its content.
    func type(_ text: String, into element: Element, on screen: Screen, how: Typing = .asBefore) throws {
        if element.role == "AXSlider" {
            return try act("set_value", target(element, screen) + [("value", .string(text))])
        }
        guard isTextField(element.role), element.node?.isSecure == false else {
            throw SkyfallError("\(element.label) is not a field I type into.")
        }
        let field = FocusedField(role: element.role, label: element.label, inPage: element.node?.inPage == true)
        // `set_value` reads a number as a slider position only on sliders.
        let holds = element.node?.value?.isEmpty == false
        let isLine = element.role == "AXTextField"
        let replaces = switch how {
        case .replace: holds || isLine
        case .add: false
        case .asBefore: isLine && field.isSearchOrAddress
        }
        if replaces {
            try act("set_value", target(element, screen) + [("value", .string(text))])
        } else {
            if how == .add, holds, let ref = element.node?.ref { try reader.moveToEnd(ref) }
            try act("type_text", target(element, screen) + [("text", .string(text)), ("delivery", .string("background"))])
        }
    }

    /// A command line and Enter, in the terminal that has the focus.
    func typeCommand(_ line: String, on screen: Screen, allowKeyboard: Bool) throws {
        guard screen.focused?.node?.isTerminal == true else { throw SkyfallError("The terminal does not have the focus. Click into it first.") }
        try typeAtFocus(line + "\n", on: screen, allowKeyboard: allowKeyboard)
    }

    /// Keys for whatever has the focus, such as a cell of a sheet or a
    /// drawing. Line breaks and tabs are the keys themselves.
    func typeAtFocus(_ text: String, on screen: Screen, allowKeyboard: Bool) throws {
        guard allowKeyboard else { throw HardStop("Typing without a field needs keyboard access. Run again with --keyboard; GNOME will ask you.") }
        var run = ""
        func flush() throws {
            if !run.isEmpty { try act("type_text", [("text", .string(run))] + screen.window) }
            run = ""
        }
        for character in text {
            guard character.isNewline || character == "\t" else { run.append(character); continue }
            try flush()
            try act("press_key", [("key", .string(character == "\t" ? "Tab" : "Enter"))] + screen.window)
        }
        try flush()
    }

    /// Return goes to the field itself. Every other key needs the desktop's
    /// permission to act as a keyboard, which only the person can give.
    func press(_ combo: KeyCombo, on screen: Screen, allowKeyboard: Bool) throws {
        if combo.modifiers.isEmpty, combo.key == "return", let focused = screen.elements.first(where: { $0.role == "AXTextField" && $0.node?.states.contains("focused") == true }) {
            return try act("press_key", target(focused, screen) + [("key", .string("Enter")), ("delivery", .string("background"))])
        }
        guard allowKeyboard else {
            throw HardStop("Pressing \(linuxKeys(combo)) needs keyboard access. Run again with --keyboard; GNOME will ask you.")
        }
        try act("press_key", [("key", .string(linuxKeys(combo)))] + screen.window)
    }

    /// The pointer, on the middle of a control. For those without an action of
    /// their own, and for double and right clicks, which have none.
    func point(at element: Element, on screen: Screen, count: Int = 1, button: String = "left") throws {
        guard let ref = element.node?.ref else { throw SkyfallError("\(element.label) is not a live control.") }
        for _ in 0..<Self.maxScrolls {
            guard let spot = try reader.center(ref) else { throw SkyfallError("\(element.label) has no place on the screen.") }
            let place = try onScreen(spot, of: element, on: screen)
            guard let way = spot.scroll else {
                return try act("click", place + [("button", .string(button)), ("click_count", .int(count))])
            }
            try act("scroll", place + [("direction", .string(way)), ("pages", .number(0.6))])
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw SkyfallError("\(element.label) does not scroll into view.")
    }

    /// How often it scrolls a pane to get to a control.
    static let maxScrolls = 25

    private func onScreen(_ spot: Spot, of element: Element, on screen: Screen) throws -> [(String, JSONValue)] {
        let window = try frontWindow(), bounds = window.get("bounds")
        guard window.get("window_id")?.intValue == screen.windowId else { throw SkyfallError("Another window came to the front.") }
        guard let x = bounds?.get("x")?.intValue, let y = bounds?.get("y")?.intValue,
            let width = bounds?.get("width")?.intValue, let height = bounds?.get("height")?.intValue,
            (0..<width).contains(spot.x), (0..<height).contains(spot.y)
        else { throw SkyfallError("\(element.label) is outside its window.") }
        return [("x", .int(x + spot.x)), ("y", .int(y + spot.y))]
    }

    private func focus(_ element: Element) throws {
        guard let ref = element.node?.ref, try reader.focus(ref) else {
            throw SkyfallError("\(element.label) does not take the focus.")
        }
    }

    /// Enter in this field: with the keyboard where that is allowed, since a
    /// browser ignores the field's own action.
    func pressEnter(in element: Element, on screen: Screen, allowKeyboard: Bool) throws {
        guard allowKeyboard else { return try submit(element, on: screen) }
        try focus(element)
        try act("press_key", [("key", .string("Enter")), ("window_id", .int(screen.windowId))])
    }

    func scroll(_ direction: Direction, on screen: Screen) throws {
        try act("scroll", screen.window + [("direction", .string(direction.rawValue)), ("pages", .int(1))])
    }

    /// The whole screen, for a look at what has no accessibility.
    func screenshot() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("skyfall-\(UUID().uuidString).png")
        _ = try tools.call("screenshot", [("screenshot_file_path", .string(file.path))])
        return file
    }

    /// Click at a pixel of the screenshot.
    func clickPoint(x: Double, y: Double) throws { try act("click", [("x", .int(Int(x))), ("y", .int(Int(y)))]) }

    /// The windows that are open, for the planner.
    func windowTitles() throws -> [String] {
        try (tools.call("list_windows", []).get("windows")?.arrayValue ?? []).map {
            "\(name($0.get("app_id")?.stringValue ?? "")) - \($0.get("title")?.stringValue ?? "")"
        }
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
        let started = Date(), deadline = started.addingTimeInterval(20)
        var raised = false, again = false
        while Date() < deadline {
            if let front = try? frontWindow(), isIt(front) { return }
            found = try window()
            if let windowId = found?.get("window_id"), !raised {
                raised = true
                try act("activate_window", [("window_id", windowId)])
            }
            // Some apps end their very first start without a window.
            if found == nil, !again, Date().timeIntervalSince(started) > 5 {
                again = true
                try launch(app)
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
        "up": "Up", "down": "Down", "left": "Left", "right": "Right", "del": "Delete", "home": "Home", "end": "End",
        "pageup": "Page_Up", "pagedown": "Page_Down"]
    var unique: [String] = []
    for name in modifiers where !unique.contains(name) { unique.append(name) }
    return (unique + [names[combo.key] ?? combo.key]).joined(separator: "+")
}
