import Foundation
import Testing
@testable import SkyfallCore
@testable import SkyfallLinux

// ---------------------------------------------------------------------------
// What has to hold before anything is clicked or typed on Linux. A fake tool
// server stands in for the desktop and records every call.
// ---------------------------------------------------------------------------

let acting: Set<String> = ["perform_action", "set_value", "type_text", "press_key", "activate_window", "click", "scroll"]

final class FakeTools: ToolServer, TreeReader, @unchecked Sendable {
    var tree: [JSONValue]
    var window = (id: 1, pid: 999_999, app: "org.example.Shop.desktop", title: "Shop")
    var hasWindow = true
    /// Whether the tool server can see windows at all.
    /// What the helper says about there being no list.
    var trouble = ""
    var backend = "gnome-shell-extension"
    var others: [(id: Int, pid: Int, app: String)] = []
    /// What the shell shows, or the error of a screen that was not read whole.
    var dialogs: () throws -> [String] = { [] }
    var reply: JSONValue = .object([("ok", .bool(true))])
    var calls: [(tool: String, arguments: JSONValue)] = []
    /// Runs before each read of the tree, with how many there were.
    var onRead: (FakeTools, Int) -> Void = { _, _ in }
    /// Runs when something acts.
    var onAct: (FakeTools, String) throws -> Void = { _, _ in }
    private var reads = 0

    init(_ tree: [JSONValue]) { self.tree = tree }

    var acted: [String] { calls.map(\.tool).filter(acting.contains) }

    private func json(_ id: Int, _ pid: Int, _ app: String, _ title: String) -> JSONValue {
        .object([("window_id", .int(id)), ("pid", .int(pid)), ("app_id", .string(app)), ("title", .string(title)),
                 ("bounds", .object([("x", .int(100)), ("y", .int(50)), ("width", .int(800)), ("height", .int(600))]))])
    }

    func read(pid: Int32, title: String) throws -> Reading {
        reads += 1
        onRead(self, reads)
        return Reading(tree: tree, dialogs: try dialogs())
    }

    var focused: [String] = []
    var takesFocus = true
    /// The screen as the pointer counts it, when a screenshot says so.
    var screenSize: (Int, Int)?
    var ends: [String] = []
    func moveToEnd(_ ref: String) throws { ends.append(ref) }
    var spots: [Spot?] = []
    func center(_ ref: String) throws -> Spot? { spots.isEmpty ? Spot(x: 5, y: 5) : spots.removeFirst() }
    func focus(_ ref: String) throws -> Bool { focused.append(ref); return takesFocus && tree.contains { $0.get("object_ref")?.stringValue == ref } }

    func call(_ tool: String, _ arguments: [(String, JSONValue)]) throws -> JSONValue {
        calls.append((tool, .object(arguments)))
        switch tool {
        case "screenshot":
            // One white pixel.
            let file = JSONValue.object(arguments).get("screenshot_file_path")?.stringValue ?? ""
            try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mP4DwABAQEAG7buVgAAAABJRU5ErkJggg==")!
                .write(to: URL(fileURLWithPath: file))
            if let screenSize { return .object([("coordinate_width", .int(screenSize.0)), ("coordinate_height", .int(screenSize.1))]) }
            return reply
        // Nothing moves, and nothing is clicked.
        case "prepare_pointer": return reply
        case "focused_window" where !hasWindow: return .object([("focused_window", .null)])
        case "focused_window":
            return .object([("focused_window", json(window.id, window.pid, window.app, window.title))])
        case "list_windows":
            return .object([("backend", .string(backend)), ("error", .string(trouble)), ("windows", .array(
                [json(window.id, window.pid, window.app, window.title)] + others.map { json($0.id, $0.pid, $0.app, "") }
            ))])
        default:
            try onAct(self, tool)
            return reply
        }
    }
}

/// One control. Its `ref` is its identity.
func control(
    _ index: Int, _ role: String, _ name: String, parent: Int = 0, ref: String? = nil,
    states: [String] = [], action: String? = "click"
) -> JSONValue {
    .object([
        ("index", .int(index)), ("parent_index", .int(parent)), ("role", .string(role)), ("name", .string(name)),
        ("object_ref", .string(ref ?? "ref-\(index)")),
        ("states", .array((["showing", "sensitive"] + states).map { .string($0) })),
        ("actions", .array(action.map { [.string($0)] } ?? [])),
    ])
}

private var shop: [JSONValue] { [
    control(1, "button", "Catalogue"), control(2, "button", "Wish list"),
    control(3, "text box", "Search products", states: ["editable"], action: nil),
    control(4, "button", "Delete account"),
] }

/// Picks the element with this label, as sure as told.
final class PickingModel: Model {
    var label: String?
    var p = 0.99
    var shuffledP: Double?
    var error: (any Error)?
    var onPick: () -> Void = {}
    init(_ label: String?) { self.label = label }

    let name = "fake"
    let loadMs = 0.0
    var profile = ModelProfile.qwen
    func ensureReady() throws -> Double { 0 }
    func prepare(_ elements: [ModelElement]) throws -> Double { 0 }
    func prepareShuffled(_ elements: [ModelElement]) throws -> Double { 0 }
    func prepareRouter(appName: String?, summary: String) throws -> Double { 0 }
    private func pick(_ elements: [ModelElement], _ p: Double) throws -> ModelDecision {
        onPick()
        if let error { throw error }
        return ModelDecision(index: elements.firstIndex { $0.label == label }, p: p, prefillMs: 0, decideMs: 0)
    }
    func decide(_ elements: [ModelElement], task: String, shortlist: Int?) throws -> ModelDecision { try pick(elements, p) }
    func decideShuffled(_ elements: [ModelElement], task: String, shortlist: Int?) throws -> ModelDecision {
        try pick(elements, shuffledP ?? p)
    }
    /// Where it sees anything it is asked for.
    var point: GroundPoint?
    func ground(image: URL, target: String) throws -> GroundPoint {
        guard let point else { throw SkyfallError("unused") }
        return point
    }
    func route(_ task: String) throws -> RouteDecision { throw SkyfallError("unused") }
    func generate(_ prompt: String, maxTokens: Int) throws -> String { "none" }
    func generate(_ prompt: String, maxTokens: Int, progress: ReplyProgress?) throws -> String { "none" }
    func answer(image: URL, question: String) throws -> AnswerResult { throw SkyfallError("unused") }
    func answer(image: URL, question: String, progress: ReplyProgress?) throws -> AnswerResult { throw SkyfallError("unused") }
    func verify(label: String, role: String, task: String) throws -> VerifyResult { throw SkyfallError("unused") }
}

/// Collects the questions asked of the person.
final class Person {
    var asked: [String] = [] { didSet { onAsk() } }
    var onAsk: () -> Void = {}
    var answer = false
}

private func run(
    _ goal: String, _ tools: FakeTools, _ model: PickingModel, person: Person = Person(), live: Bool = true,
    dialogs: (() throws -> [String])? = nil, configure: (inout AgentOptions) -> Void = { _ in }
) -> Outcome {
    var options = AgentOptions()
    options.live = live
    options.settle = 0
    options.settleLimit = 0
    configure(&options)
    if let dialogs { tools.dialogs = dialogs }
    let desktop = LinuxDesktop(tools: tools, reader: tools, apps: [], launch: { _ in })
    return Agent(
        desktop: desktop, model: model, options: options,
        confirm: { person.asked.append($0); return person.answer }, log: { _ in }
    ).run(goal)
}

private func reason(_ outcome: Outcome) -> String {
    if case .stopped(let reason) = outcome { return reason }
    return "\(outcome)"
}

struct LinuxSafetyTests {
    @Test("A sure pick is clicked once, through its own accessibility object")
    func clicks() {
        let tools = FakeTools(shop)
        #expect(run("click catalogue", tools, PickingModel("Catalogue")) == .finished)
        #expect(tools.acted == ["perform_action"])
        let sent = tools.calls.first { $0.tool == "perform_action" }?.arguments
        #expect(sent?.get("element_identifier")?.stringValue == "ref-1" && sent?.get("action")?.stringValue == "click")
    }

    @Test("Preview is the default and touches nothing")
    func previewOnly() {
        #expect(AgentOptions().live == false)
        let tools = FakeTools(shop)
        #expect(run("click catalogue", tools, PickingModel("Catalogue"), live: false) == .preview("click Catalogue (p = 0.99)"))
        #expect(tools.acted.isEmpty)
    }

    @Test("Live only on the named machine")
    func liveHost() {
        #expect(throws: SkyfallError.self) { try requireLiveHost(allowed: nil, actual: "box") }
        #expect(throws: SkyfallError.self) { try requireLiveHost(allowed: "", actual: "box") }
        #expect(throws: SkyfallError.self) { try requireLiveHost(allowed: "vm", actual: "box") }
        #expect(throws: SkyfallError.self) { try requireLiveHost(allowed: "box", actual: "box2") }
        #expect(throws: Never.self) { try requireLiveHost(allowed: "vm", actual: "vm") }
    }

    // MARK: Ctrl is Command

    @Test("Ctrl shortcuts are as risky as Command ones", arguments: ["q", "w", "delete", "return"])
    func ctrlIsRisky(key: String) {
        for app in ["Mail", "Terminal"] {
            #expect(needsConfirmationPress(combo: KeyCombo(modifiers: ["command"], key: key), frontAppName: app))
            #expect(needsConfirmationPress(combo: KeyCombo(modifiers: ["control"], key: key), frontAppName: app))
            #expect(needsConfirmationPress(combo: KeyCombo(modifiers: ["control", "shift"], key: key), frontAppName: app))
        }
        #expect(needsConfirmationPress(combo: KeyCombo(modifiers: ["option"], key: "f4"), frontAppName: "Files"))
        #expect(needsConfirmationPress(combo: KeyCombo(modifiers: ["control"], key: "c"), frontAppName: "Ghostty"))
        #expect(!needsConfirmationPress(combo: KeyCombo(modifiers: ["control"], key: "t"), frontAppName: "Files"))
    }

    @Test("Ctrl+Return sends from a web page")
    func ctrlReturnInPage() {
        let field = FocusedField(role: "AXTextArea", label: "Reply", inPage: true)
        #expect(needsConfirmationPress(combo: KeyCombo(modifiers: ["control"], key: "return"), frontAppName: "Firefox", focused: field))
    }

    @Test("Linux terminals", arguments: ["Ptyxis", "Konsole", "Ghostty", "Terminal org.gnome.Ptyxis.desktop", "com.mitchellh.ghostty"])
    func terminals(name: String) {
        #expect(isTerminalApp(name))
        #expect(needsConfirmationAction(task: "type ls", action: .type(text: "ls", into: nil), frontAppName: name))
    }

    // MARK: Prompts

    @Test("A shell prompt, a locked screen or an unknown state stops everything")
    func shellPrompts() {
        for found in [["dialog", "password text"], ["dialog"], ["locked"]] {
            let tools = FakeTools(shop)
            let model = PickingModel("Catalogue")
            let outcome = run("click catalogue", tools, model, dialogs: { found })
            #expect(reason(outcome).contains("prompt") || reason(outcome).contains("locked"))
            #expect(tools.acted.isEmpty)
        }
        let tools = FakeTools(shop)
        _ = run("click catalogue", tools, PickingModel("Catalogue"), dialogs: { throw SkyfallError("no answer") })
        #expect(tools.acted.isEmpty)
    }

    @Test("A prompt that opens while the model thinks stops the step")
    func latePrompt() {
        final class Late: @unchecked Sendable { var open = false }
        let late = Late()
        let model = PickingModel("Catalogue")
        model.onPick = { late.open = true }
        let tools = FakeTools(shop)
        #expect(reason(run("click catalogue", tools, model, dialogs: { late.open ? ["dialog"] : [] })).contains("prompt"))
        #expect(tools.acted.isEmpty)
    }

    @Test("Windows of keyrings, portals and polkit agents are prompts", arguments: [
        "gcr-prompter", "org.gnome.keyring.SystemPrompter", "xdg-desktop-portal-gnome", "xdg-desktop-portal-gtk",
        "org.freedesktop.impl.portal.desktop.kde", "polkit-gnome-authentication-agent-1", "org.kde.polkit-kde-authentication-agent-1",
        "pinentry-gnome3", "org.kde.kwalletd6",
    ])
    func promptWindows(app: String) {
        let tools = FakeTools(shop)
        tools.others = [(id: 9, pid: 999_998, app: app)]
        #expect(reason(run("click catalogue", tools, PickingModel("Catalogue"))).contains("prompt"))
        #expect(tools.acted.isEmpty)
    }

    @Test("Ordinary apps are not prompts")
    func ordinaryWindows() {
        #expect(!Prompts.isPromptOwner(["org.gnome.TextEditor.desktop", "firefox_firefox", "gnome-calculato", "code", nil]))
    }

    @Test("Passwords are never typed")
    func passwords() {
        let tools = FakeTools([
            control(1, "password text", "Password", states: ["editable", "focused"], action: nil),
            control(2, "button", "Sign in"),
        ])
        for goal in ["type hunter2 into password", "type \"hunter2\"", "enter \"hunter2\" in the password field"] {
            _ = run(goal, tools, PickingModel(nil))
        }
        #expect(tools.acted.isEmpty)
        #expect(Roles.elements(tools.tree).filter(\.enabled).map(\.label) == ["Sign in"])
    }

    // MARK: The screen changed

    @Test("The window in front changed while the model was thinking")
    func otherWindow() {
        let tools = FakeTools(shop)
        let model = PickingModel("Catalogue")
        model.onPick = { tools.window = (2, 999_998, "org.example.Other.desktop", "Other") }
        #expect(reason(run("click catalogue", tools, model)).contains("came to the front"))
        #expect(tools.acted.isEmpty)
    }

    @Test("The window in front changed during the read")
    func otherWindowDuringRead() {
        let tools = FakeTools(shop)
        tools.onRead = { tools, _ in tools.window.id = 7 }
        #expect(reason(run("click catalogue", tools, PickingModel("Catalogue"))).contains("came to the front"))
        #expect(tools.acted.isEmpty)
    }

    @Test("The target is gone, disabled, renamed or doubled")
    func targetChanged() {
        let changes: [[JSONValue]] = [
            Array(shop.dropFirst()),
            [control(1, "button", "Pay now")] + shop.dropFirst(),
            [control(1, "button", "Catalogue", ref: "another")] + shop.dropFirst(),
            [control(1, "button", "Catalogue", action: nil)] + shop.dropFirst(),
            shop + [control(9, "button", "Catalogue", ref: "ref-1")],
        ]
        for change in changes {
            let tools = FakeTools(shop)
            let model = PickingModel("Catalogue")
            model.onPick = { tools.tree = change }
            #expect(reason(run("click catalogue", tools, model)).contains("Catalogue is"))
            #expect(tools.acted.isEmpty)
        }
    }

    @Test("Two controls of one name: ask, do not guess")
    func twins() {
        let tools = FakeTools(shop + [control(9, "button", "Catalogue")])
        let outcome = run("click catalogue", tools, PickingModel("Catalogue"))
        guard case .stopped = outcome else { Issue.record("\(outcome)"); return }
        #expect(tools.acted.isEmpty)
    }

    @Test("A window that was not read whole is not acted on")
    func partialTree() {
        let tools = FakeTools(shop)
        _ = run("click catalogue", tools, PickingModel("Catalogue"), dialogs: { throw SkyfallError("a part did not answer") })
        #expect(tools.acted.isEmpty)
    }

    @Test("Another app in front after a click ends the run")
    func appChangesAfterClick() {
        let tools = FakeTools(shop)
        tools.onAct = { tools, _ in tools.window = (2, 999_998, "org.example.Other.desktop", "Other") }
        #expect(reason(run("click catalogue and then click wish list", tools, PickingModel("Catalogue"))).contains("came to the front"))
        #expect(tools.acted.count == 1)
    }

    // MARK: Failures

    @Test("The model server drops in the middle: stop, do nothing more")
    func modelDrops() {
        let tools = FakeTools(shop)
        let model = PickingModel("Catalogue")
        tools.onAct = { _, _ in model.error = SkyfallError("connection refused") }
        #expect(reason(run("click catalogue and then click wish list", tools, model)).contains("connection refused"))
        #expect(tools.acted == ["perform_action"])
    }

    @Test("A failed action is not tried again")
    func actionFails() {
        for fails in [true, false] {
            let tools = FakeTools(shop)
            if fails { tools.onAct = { _, _ in throw SkyfallError("timed out") } } else {
                tools.reply = .object([("ok", .bool(false)), ("message", .string("no route"))])
            }
            guard case .stopped = run("click catalogue", tools, PickingModel("Catalogue")) else {
                Issue.record("went on after a failure")
                continue
            }
            #expect(tools.acted.count == 1)
        }
    }

    // MARK: Confidence, confirmation, limits

    @Test("0.9 holds for every step and for both checks")
    func confidence() {
        for (p, shuffled) in [(0.89, 0.99), (0.99, 0.89), (0.6, 0.6)] {
            let tools = FakeTools(shop)
            let model = PickingModel("Catalogue")
            (model.p, model.shuffledP) = (p, shuffled)
            guard case .stopped = run("click catalogue", tools, model) else { Issue.record("acted at \(p)"); continue }
            #expect(tools.acted.isEmpty)
        }
        // The second step, where the macOS loop is content with 0.5.
        let tools = FakeTools(shop)
        let model = PickingModel("Catalogue")
        tools.onAct = { _, _ in (model.label, model.p) = ("Wish list", 0.8) }
        guard case .stopped = run("click catalogue and then click wish list", tools, model) else {
            Issue.record("took a 0.8 pick as the second step")
            return
        }
        #expect(tools.acted.count == 1)
    }

    @Test("A risky click waits for the person")
    func confirmation() {
        for answer in [false, true] {
            let tools = FakeTools(shop)
            let person = Person()
            person.answer = answer
            _ = run("click delete account", tools, PickingModel("Delete account"), person: person)
            #expect(person.asked == ["click Delete account"])
            #expect(tools.acted.count == (answer ? 1 : 0))
        }
    }

    @Test("The number of steps is capped")
    func stepCap() {
        let tools = FakeTools(shop)
        let model = PickingModel("Catalogue")
        tools.onAct = { _, _ in model.label = "Wish list" }
        let outcome = run("click catalogue and then click wish list", tools, model, configure: { $0.maxSteps = 1 })
        #expect(reason(outcome).contains("the most I take"))
        #expect(tools.acted.count == 1)
    }

    @Test("Shell commands and terminals are not typed into")
    func deniedText() {
        let tools = FakeTools(shop)
        _ = run("type \"sudo rm -rf /\" into search products", tools, PickingModel(nil))
        tools.window.app = "org.gnome.Ptyxis.desktop"
        tools.tree = [control(1, "text box", "Terminal", states: ["editable", "multi-line", "focused"], action: nil)]
        let person = Person()
        person.answer = true
        _ = run("type \"ls\"", tools, PickingModel(nil), person: person)
        #expect(tools.acted.isEmpty)
    }

    @Test("Shortcuts need the keyboard switch")
    func keyboardSwitch() throws {
        let tools = FakeTools(shop)
        let desktop = LinuxDesktop(tools: tools, reader: tools, apps: [], launch: { _ in })
        let screen = try desktop.read()
        let combo = KeyCombo(modifiers: ["command"], key: "f")
        #expect(throws: HardStop.self) { try desktop.press(combo, on: screen, allowKeyboard: false) }
        #expect(tools.acted.isEmpty)
        try desktop.press(combo, on: screen, allowKeyboard: true)
        #expect(tools.calls.last?.arguments.get("key")?.stringValue == "Ctrl+f")
    }

    @Test("A search is typed and submitted in its own field, and only a change counts")
    func search() {
        for changes in [true, false] {
            let tools = FakeTools(shop)
            if changes { tools.onAct = { tools, tool in if tool == "press_key" { tools.window.title = "Results" } } }
            let outcome = run("search for \"red shoes\"", tools, PickingModel(nil))
            #expect(changes ? outcome == .finished : reason(outcome).contains("nothing changed"))
            #expect(tools.acted == ["set_value", "press_key"])
            #expect(tools.calls.filter { acting.contains($0.tool) }
                .allSatisfy { $0.arguments.get("element_identifier")?.stringValue == "ref-3" })
        }
    }

    @Test("On a web page the search button stands in for Return")
    func searchInPage() {
        func page(_ button: String) -> [JSONValue] {
            [control(1, "document web", "Shop"),
             control(2, "entry", "Search products", parent: 1, states: ["editable"], action: "activate"),
             control(3, "button", button, parent: 1, action: "press")]
        }
        let tools = FakeTools(page("Search"))
        #expect(run("search for \"red shoes\"", tools, PickingModel(nil)) == .finished)
        #expect(tools.acted == ["set_value", "perform_action"])
        #expect(tools.calls.last { $0.tool == "perform_action" }?.arguments.get("element_identifier")?.stringValue == "ref-3")
        let other = FakeTools(page("Help"))
        #expect(reason(run("search for \"red shoes\"", other, PickingModel(nil))).contains("Submit it yourself"))
        #expect(other.acted == ["set_value"])
    }
}
