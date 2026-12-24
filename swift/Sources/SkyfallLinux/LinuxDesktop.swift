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
    /// The terminal this program runs in. It takes no input while it does.
    var isOwn = false
    /// A terminal that was open before the person asked for anything.
    var isTheirs = false
    /// A page too large to read whole: this is what is around the view.
    var isCut = false
    /// What tools call the window; nothing when none is in front.
    var window: [(String, JSONValue)] { windowId == 0 ? [] : [("window_id", .int(windowId))] }

    /// Everything that tells whether a step had an effect.
    var state: String {
        isOwn ? content : (focused?.node?.ref ?? "") + "\u{1d}" + content
    }

    /// The same without the focus, which moves before anything else does.
    var content: String {
        // Every line this program logs shows up there.
        isOwn ? "own" : title + "\u{1d}" + elements.map { "\($0.role)\u{1f}\($0.label)\u{1f}\($0.on.map(String.init) ?? "")\u{1f}\($0.enabled)\u{1f}\($0.node?.value ?? "")\u{1f}\($0.node?.fullText ?? "")\u{1f}\($0.node?.states.contains("selected") == true)\u{1f}\($0.node?.isShowing == true)" }
            .joined(separator: "\u{1e}")
    }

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

/// What ends a run for good: prompts that are the person's to answer, and
/// things the agent never does. Any other error is one step that failed.
struct HardStop: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// No window has the focus, unlike one that can't be read.
struct NoWindow: Error, CustomStringConvertible { let description = "No window is in front." }

/// A window as computer-use-linux lists it.
private extension JSONValue {
    var windowId: Int? { self.get("window_id")?.intValue }
    var windowPid: Int? { self.get("pid")?.intValue }
    var windowTitle: String { self.get("title")?.stringValue ?? "" }
    var windowApp: String? { self.get("app_id")?.stringValue }
    var windowClass: String? { self.get("wm_class")?.stringValue }
}

public final class LinuxDesktop: Desktop, @unchecked Sendable {
    private let tools: any ToolServer
    private let reader: any TreeReader
    private let installed: [AppRef]
    /// Whether it may use the pointer and the keyboard themselves.
    private let keyboard: Bool
    /// A desktop of its own, where the person is not.
    let isApart: Bool
    /// What was there while the person still wrote the request. Kept here, so that it can never pass for another desktop.
    var early: (screen: Screen, at: Date)?
    /// For long commands. It is empty again after the next login.
    var scriptFolder = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"].map { URL(fileURLWithPath: $0) }
    private let launch: @Sendable (AppRef) throws -> Void
    private let launchWindow: @Sendable (AppRef) throws -> Void
    /// The window of the terminal this program was started in.
    private var own: Int?
    /// That terminal has several windows, and any of them may be the one.
    private var isOneOfSeveral = false
    /// Terminal windows: the person's, in which anything may be going on, and
    /// those that came up while the agent worked.
    private var theirs: Set<Int> = []
    private(set) var ours: Set<Int> = []
    /// What this program itself shows on the screen, for as long as it runs.
    public var bar: Bar?

    /// The closures are what tests replace.
    public init(
        tools: any ToolServer, reader: any TreeReader, apps: [AppRef] = DesktopEntries.installed(),
        keyboard: Bool = false, isApart: Bool = false,
        launch: @escaping @Sendable (AppRef) throws -> Void = DesktopEntries.launch,
        launchWindow: @escaping @Sendable (AppRef) throws -> Void = DesktopEntries.launchWindow
    ) {
        (self.launchWindow, self.isApart) = (launchWindow, isApart)
        (self.tools, self.reader, self.installed, self.keyboard, self.launch) = (tools, reader, apps, keyboard, launch)
    }

    // MARK: The terminal it runs in

    /// Call it at the start, while that window is still in front. `ancestors`
    /// are the processes this one was started by.
    /// Under tmux or screen none of them is the terminal: `hidden`.
    public func findOwnWindow(ancestors: [Int32], hidden: Bool = false) {
        func isOwn(_ window: JSONValue) -> Bool {
            window.windowPid.map { ancestors.contains(Int32(truncatingIfNeeded: $0)) } == true
        }
        let terminals = ((try? windows()) ?? []).filter(isOwn), front = try? frontWindow()
        if let front, isOwn(front) || terminals.count != 1 && hidden && isTerminalApp(front.windowApp ?? front.windowClass) {
            own = front.windowId
        } else {
            own = terminals.count == 1 ? terminals[0].windowId : nil
        }
        isOneOfSeveral = own == nil && !terminals.isEmpty
    }

    /// Call it before the first step. `ours` are the agent's own terminals of
    /// earlier requests.
    func noteTerminals(ours: Set<Int>) {
        let open = ((try? windows()) ?? []).filter { isTerminalApp("\($0.windowApp ?? "") \($0.windowClass ?? "")") }.compactMap(\.windowId)
        self.ours = isApart ? Set(open) : ours.intersection(open)
        theirs = Set(open).subtracting(self.ours)
    }

    /// Whoever started it sits at this desktop, and not at the far end of ssh.
    public var isStartedHere: Bool { own != nil || isOneOfSeveral }
    public func raiseOwnWindow() { if let own { raise(own) } }

    /// For a dialog of this program's own: new windows may come up behind.
    public func raiseWindow(of pid: Int32) {
        for _ in 0..<20 {
            if let id = (try? windows())?.first(where: { $0.windowPid == Int(pid) })?.windowId { return raise(id) }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// Ask the person something, then bring back the window that was in
    /// front: they had to leave it to answer.
    func whileAsking<T>(_ ask: () -> T) -> T {
        let front = (try? frontWindow())?.windowId
        let answer = ask()
        if let front { raise(front) }
        return answer
    }

    private func raise(_ window: Int) {
        func isThere() -> Bool { (try? frontWindow())?.windowId == window }
        guard !isThere() else { return }
        try? act("activate_window", [("window_id", .int(window))])
        for _ in 0..<20 where !isThere() { Thread.sleep(forTimeInterval: 0.1) }
    }

    func isWindowOpen(_ id: Int) -> Bool {
        ((try? windows()) ?? []).contains { $0.windowId == id }
    }

    // MARK: Reading

    /// No window at all, but for minimized ones.
    var isEmpty: Bool { (try? windows())?.allSatisfy { $0.get("hidden")?.boolValue == true } ?? false }

    private func windows() throws -> [JSONValue] { try tools.call("list_windows", []).get("windows")?.arrayValue ?? [] }

    /// Throws while a password or permission prompt is open. The windows there
    /// are otherwise.
    @discardableResult
    private func requireNoPrompt(_ dialogs: [String]) throws -> [JSONValue] {
        guard dialogs.isEmpty else {
            throw HardStop(dialogs.contains("locked")
                ? "The screen is locked." : "A system prompt is open. Passwords and permissions are yours to give.")
        }
        let windows = try windows()
        for window in windows where window.get("hidden")?.boolValue != true {
            let pid = Int32(truncatingIfNeeded: window.windowPid ?? 0)
            if Prompts.isPromptOwner([window.windowApp, window.windowClass, Prompts.processName(pid)]) { throw HardStop("A system prompt is open. Passwords and permissions are yours to give.") }
        }
        return windows
    }

    private func frontWindow() throws -> JSONValue {
        guard let window = try tools.call("focused_window", []).get("focused_window"),
            window.windowId != nil, window.windowPid != nil
        else { throw NoWindow() }
        return window
    }

    /// Read the front window. The prompt check and a second look at which
    /// window is in front come last, right before whatever the caller does.
    public func read() throws -> Screen {
        let window = try frontWindow()
        let id = window.windowId!, pid = Int32(truncatingIfNeeded: window.windowPid!)
        let reading = try reader.read(pid: pid, title: window.windowTitle)
        let windows = try requireNoPrompt(reading.dialogs)
        guard try (windows.first { $0.get("focused")?.boolValue == true } ?? frontWindow()).windowId == id else {
            throw SkyfallError("Another window came to the front.")
        }
        let appId = window.windowApp ?? window.windowClass ?? ""
        if id != own, !theirs.contains(id), isTerminalApp("\(name(appId)) \(appId)") { ours.insert(id) }
        return Screen(
            windowId: id, pid: pid, appId: appId, appName: name(appId),
            title: window.windowTitle, elements: Roles.elements(reading.tree, keyboard: keyboard),
            busy: reading.tree.contains { $0.get("states")?.arrayValue?.contains(.string("busy")) == true }, isOwn: id == own,
            isTheirs: theirs.contains(id), isCut: reading.tree.contains { $0.get("cut")?.boolValue == true }
        )
    }

    /// The desktop with no window in front, as after login or in the overview.
    func readEmpty() throws -> Screen {
        // Not seeing any window is something else than there being none.
        let list = try tools.call("list_windows", [])
        guard list.get("backend")?.stringValue != "unavailable"
            || list.get("error")?.stringValue?.contains("extension returned no windows") == true else {
            throw HardStop("I can't see any windows: the GNOME extension of computer-use-linux is not running. Log out and in again, then try once more.")
        }
        try requireNoPrompt(reader.read(pid: 0, title: "").dialogs)
        guard (try? frontWindow()) == nil else { throw SkyfallError("A window came to the front.") }
        return Screen(windowId: 0, pid: 0, appId: "", appName: "none", title: "the desktop, with no window in front", elements: [])
    }

    func isOpen(_ app: AppRef) -> Bool {
        let id = DesktopEntries.bareId(app.bundleId)
        return ((try? windows()) ?? []).contains { $0.windowApp.map(DesktopEntries.bareId) == id }
    }

    private func name(_ appId: String) -> String {
        let id = DesktopEntries.bareId(appId)
        return installed.first { DesktopEntries.bareId($0.bundleId) == id }?.name ?? appId
    }

    // MARK: Acting

    /// The first click or scroll with the pointer needs a device, which takes seconds to make. An older helper doesn't
    /// know this and makes it then.
    func preparePointer() { _ = try? tools.call("prepare_pointer", []) }

    /// Tool answers with `ok: false` did nothing, or cannot say.
    private func act(_ tool: String, _ arguments: [(String, JSONValue)]) throws {
        guard let bar else { return try send(tool, arguments) }
        try bar.inbox.send {
            guard ["click", "scroll"].contains(tool), !isApart else { return try send(tool, arguments) }
            try bar.outOfTheWay(for: "click") { try send(tool, arguments) }
        }
    }

    private func send(_ tool: String, _ arguments: [(String, JSONValue)]) throws {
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
        if keyboard, element.node?.keysOnly == true { return try typeByKeys(text, into: element, on: screen, replacing: replaces) }
        do {
            if replaces {
                try act("set_value", target(element, screen) + [("value", .string(text))])
            } else {
                if how == .add, holds, let ref = element.node?.ref { try reader.moveToEnd(ref) }
                try act("type_text", target(element, screen) + [("text", .string(text)), ("delivery", .string("background"))])
            }
        } catch let error as SkyfallError where keyboard && "\(error)".contains("does not expose") || replaces && "\(error)".contains("did not match") {
            // Chrome's fields take no text from accessibility tools, and say so
            // before anything happened. Others say yes and keep what they had. Keys work.
            try typeByKeys(text, into: element, on: screen, replacing: replaces)
        }
    }

    private func typeByKeys(_ text: String, into element: Element, on screen: Screen, replacing: Bool) throws {
        // The keys go to whatever has the focus: this waits until it is the field.
        try focus(element)
        guard try frontWindow().windowId == screen.windowId else { throw SkyfallError("Another window came to the front.") }
        try act("press_key", [("key", .string(replacing ? "Ctrl+A" : "Ctrl+End"))] + screen.window)
        // In a page, Enter sends and Tab leaves the field. Neither is meant by a text.
        let isLine = element.role == "AXTextField"
        try typeAtFocus(text.replacingOccurrences(of: "\t", with: "    "), on: screen, allowKeyboard: true, lineBreak: isLine ? "Enter" : "Shift+Enter")
    }

    /// Longer commands than this are not typed key by key, which takes some 14 ms each.
    static let maxTypedCommand = 300
    private var scripts = 0

    /// Command lines, each with Enter, in the terminal that has the focus.
    /// Long ones, and those with signs that the keyboard may not have, go into
    /// a file that the shell there reads. Returns what was typed.
    func typeCommand(_ lines: String, on screen: Screen, allowKeyboard: Bool) throws -> String {
        guard screen.focused?.node?.isTerminal == true else { throw SkyfallError("The terminal does not have the focus. Click into it first.") }
        var typed = lines
        // Only a shell that waits for a command would read it.
        if lines.count > Self.maxTypedCommand || !lines.utf8.allSatisfy({ $0 < 128 }), let scriptFolder, Self.prompt(screen).map("$#%".contains) == true {
            scripts += 1
            let file = scriptFolder.appendingPathComponent("skyfall-\(ProcessInfo.processInfo.processIdentifier)-\(scripts).sh")
            if FileManager.default.createFile(atPath: file.path, contents: Data((lines + "\n").utf8), attributes: [.posixPermissions: 0o600]) { typed = ". \(file.path)" }
        }
        try typeAtFocus(typed + "\n", on: screen, allowKeyboard: allowKeyboard)
        return typed
    }

    /// The end of the line that a terminal waits for a command with; nil when
    /// the last line doesn't look like one.
    static func prompt(_ screen: Screen) -> Character? {
        guard let node = screen.focused?.node, node.isTerminal, let end = node.value?.last(where: { !$0.isWhitespace }) else { return nil }
        return end.isLetter || end.isNumber ? nil : end
    }

    static let maxPages = 4

    /// The screen with all that the last command put out, also what went off
    /// the top of the terminal: scrolled back to, a page at a time.
    func readBack(_ screen: Screen, to command: String, after before: Screen) throws -> Screen {
        func lines(_ screen: Screen) -> [String]? {
            screen.focused?.node.flatMap { $0.isTerminal ? $0.value : nil }?.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        // Wide ones go on in the next line.
        let start = (command.split(separator: "\n").last ?? "").prefix(20)
        func isStart(_ line: String) -> Bool { line.contains(start) }
        // Without a new prompt it may still run, and would get the keys.
        // One that clears the terminal takes its own line away, and above it is what was there before.
        guard !start.isEmpty, Set(words(command)).isDisjoint(with: ["clear", "reset"]), var all = lines(screen), all.count >= 15, let mark = lines(before)?.last?.last, !mark.isLetter, !mark.isNumber,
            all.last?.last == mark, !all.contains(where: isStart), let index = screen.elements.firstIndex(where: { $0.node?.ref == screen.focused?.node?.ref })
        else { return screen }
        let rows = all.count
        func scroll(_ key: String) throws -> [String]? {
            try act("press_key", [("key", .string(key))] + screen.window)
            Thread.sleep(forTimeInterval: 0.1)
            guard let next = try? read(), next.windowId == screen.windowId, let page = lines(next) else { return nil }
            return page + Array(repeating: "", count: max(0, rows - page.count))
        }
        var page = try scroll("Shift+Page_Up")
        if page == all { page = nil }
        for count in 1...Self.maxPages {
            guard let current = page else { break }
            let isLast = count == Self.maxPages || current.contains(where: isStart)
            page = try scroll("Shift+Page_Up")
            var above = current[...]
            if page == current {
                // The top came before a whole page did, so some of it was there already.
                page = nil
                let shared = (1...rows).last { $0 <= all.count && Array(current.suffix($0)) == Array(all.prefix($0)) } ?? 0
                above = current.dropLast(shared)
            }
            all = above + all
            if isLast { break }
        }
        // Nobody looks before the planner is through with this.
        try act("press_key", [("key", .string("Shift+End"))] + screen.window)
        if let first = all.lastIndex(where: isStart) {
            all.removeFirst(first)
            screen.elements[index].node?.isWhole = true
        }
        screen.elements[index].node?.value = all.joined(separator: "\n")
        return screen
    }

    static let typedAtOnce = 200

    /// Keys for whatever has the focus, such as a cell of a sheet or a
    /// drawing. Line breaks and tabs are the keys themselves.
    func typeAtFocus(_ text: String, on screen: Screen, allowKeyboard: Bool, lineBreak: String = "Enter") throws {
        guard allowKeyboard else { throw HardStop("Typing without a field needs keyboard access. Run again with --keyboard; GNOME will ask you.") }
        var run = ""
        func flush() throws {
            if !run.isEmpty { try act("type_text", [("text", .string(run))] + screen.window) }
            run = ""
        }
        for character in text {
            guard character.isNewline || character == "\t" else {
                run.append(character)
                // One call has a time limit, however long the text, and can't be interrupted.
                if run.count == Self.typedAtOnce { try flush() }
                continue
            }
            try flush()
            try act("press_key", [("key", .string(character == "\t" ? "Tab" : lineBreak))] + screen.window)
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

    /// Where the middle of a control is on the screen; nil when it is not in view.
    func place(of element: Element, on screen: Screen) -> (x: Double, y: Double)? {
        guard let ref = element.node?.ref, let spot = try? reader.center(ref), spot.scroll == nil,
            let place = try? onScreen(spot, of: element, on: screen),
            let x = place[0].1.intValue, let y = place[1].1.intValue
        else { return nil }
        return (Double(x), Double(y))
    }

    /// How often it scrolls a pane to get to a control.
    static let maxScrolls = 25

    private func onScreen(_ spot: Spot, of element: Element, on screen: Screen) throws -> [(String, JSONValue)] {
        let window = try frontWindow(), bounds = window.get("bounds")
        guard window.windowId == screen.windowId else { throw SkyfallError("Another window came to the front.") }
        guard let x = bounds?.get("x")?.intValue, let y = bounds?.get("y")?.intValue,
            let width = bounds?.get("width")?.intValue, let height = bounds?.get("height")?.intValue
        else { throw SkyfallError("\(element.label) has no place on the screen.") }
        // What an app counts beyond its window is the shadow, half of it on each side.
        func inside(_ at: Int, _ says: Int?, _ size: Int) -> Int { at - max(0, (says ?? size) - size) / 2 }
        let left = inside(spot.x, spot.frame?.width, width), top = inside(spot.y, spot.frame?.height, height)
        guard (0..<width).contains(left), (0..<height).contains(top) else { throw SkyfallError("\(element.label) is outside its window.") }
        return [("x", .int(x + left)), ("y", .int(y + top))]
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
        try act("press_key", [("key", .string("Enter"))] + screen.window)
    }

    func scroll(_ direction: Direction, on screen: Screen) throws {
        try act("scroll", screen.window + [("direction", .string(direction.rawValue)), ("pages", .int(1))])
    }

    /// The whole screen, for a look at what has no accessibility, and how
    /// large that is for the pointer: the picture of a large screen is smaller.
    func screenshot() throws -> (file: URL, width: Double, height: Double) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("skyfall-\(UUID().uuidString).png")
        removeWhenStopped(file)
        func take() throws -> JSONValue { try tools.call("screenshot", [("screenshot_file_path", .string(file.path))]) }
        let reply = try isApart ? take() : bar?.outOfTheWay(for: "picture", take) ?? take()
        if let width = reply.get("coordinate_width")?.doubleValue, let height = reply.get("coordinate_height")?.doubleValue,
            width > 0, height > 0 { return (file, width, height) }
        let size = try imagePixelSize(file)
        return (file, size.0, size.1)
    }

    /// Click at a point of the screen.
    func clickPoint(x: Double, y: Double) throws { try act("click", [("x", .int(Int(x))), ("y", .int(Int(y)))]) }

    /// The windows that are open, for the planner.
    func windowTitles() throws -> [String] {
        try windows().map {
            "\(name($0.windowApp ?? "")) - \($0.windowTitle)"
                + ($0.windowId == own && own != nil ? " (the terminal you run in, not usable)"
                    : $0.windowId.map(theirs.contains) == true ? " (the person's own terminal)" : "")
        }
    }

    /// Return in the field that was just typed into, focused or not.
    func submit(_ element: Element, on screen: Screen) throws {
        try act("press_key", target(element, screen) + [("key", .string("Enter")), ("delivery", .string("background"))])
    }

    public func open(_ app: AppRef) throws { try open(app, listed: "") }

    /// Start an app, or raise its window when it has one, and wait until it is
    /// in front. A terminal of the person's is only meant when `listed` is
    /// that window, as `windowTitles` writes it.
    func open(_ app: AppRef, listed: String) throws {
        let id = DesktopEntries.bareId(app.bundleId)
        func isApp(_ window: JSONValue) -> Bool {
            [window.windowApp, window.windowClass].contains { $0.map(DesktopEntries.bareId) == id }
        }
        let named = try windows().filter { isApp($0) && !$0.windowTitle.isEmpty && listed.contains(" - \($0.windowTitle)") }.compactMap(\.windowId)
        // Two may have the same title. Its own is meant then, unless it says so.
        let meant = listed.contains("the person's") || !named.contains(where: ours.contains) ? named.first(where: theirs.contains) : nil
        /// The person's terminals, and the one it runs in, are no use: it needs
        /// another window of that app.
        func isIt(_ window: JSONValue) -> Bool {
            guard isApp(window), let id = window.windowId, id != own else { return false }
            return !theirs.contains(id) || id == meant
        }
        func window() throws -> JSONValue? { try windows().first(where: isIt) }
        var found = try window()
        if found == nil { try windows().contains(where: isApp) ? launchWindow(app) : launch(app) }
        let started = Date(), deadline = started.addingTimeInterval(20)
        var raised = 0, again = false
        while Date() < deadline {
            if let front = try? frontWindow(), isIt(front) { return }
            found = try window()
            // GNOME may take its time, or drop the first try.
            if let windowId = found?.windowId, Date().timeIntervalSince(started) >= Double(raised) {
                raised += 1
                try? act("activate_window", [("window_id", .int(windowId))])
            }
            // Some apps end their very first start without a window.
            if found == nil, !again, Date().timeIntervalSince(started) > 5, try !windows().contains(where: isApp) {
                again = true
                try launch(app)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw SkyfallError("\(app.name) did not come to the front.")
    }

    // MARK: Desktop

    public func frontApp() -> DesktopApp? {
        guard let window = try? frontWindow() else { return nil }
        let id = window.windowApp ?? ""
        return DesktopApp(name: name(id), bundleId: id, pid: Int32(truncatingIfNeeded: window.windowPid ?? 0))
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
    /// The Linux loop takes its pictures with `screenshot()`.
    public func capture(maxWidth: UInt32) throws -> DesktopCapture { throw SkyfallError("the core takes no pictures on Linux") }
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
