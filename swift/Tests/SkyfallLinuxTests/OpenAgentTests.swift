import Foundation
import Synchronization
import Testing
@testable import SkyfallCore
@testable import SkyfallLinux

// ---------------------------------------------------------------------------
// The open planner may propose anything. What is done about it is tested here.
// ---------------------------------------------------------------------------

/// Proposes these steps in turn, then "done".
private final class ScriptedPlanner: PlannerModel {
    var steps: [String]
    var prompts: [String] = []
    var systems: Set<String> = []
    var past: [OpenAIModel.Turn] = []
    var thinking: [Int] = []
    var pictures: [Bool] = []
    var onPlan: (Int) throws -> Void = { _ in }
    /// What it says that a button in the picture does.
    var sees: String?
    init(_ steps: [String]) { self.steps = steps }

    func plan(system: String, past: [OpenAIModel.Turn], user: String, image: URL?, schema: JSONValue, thinking: Int) throws -> OpenAIModel.Turn {
        if schema.get("properties")?.get("does") != nil {
            guard let sees else { throw SkyfallError("no eyes") }
            return OpenAIModel.Turn(user: user, reply: JSON.stringify(.object([("does", .string(sees))])), reasoning: "")
        }
        self.thinking.append(thinking)
        self.past = past
        systems.insert(system)
        pictures.append(image != nil)
        prompts.append(user)
        try onPlan(prompts.count)
        let reply = steps.isEmpty ? step("done", text: "all done") : steps.removeFirst()
        return OpenAIModel.Turn(user: user, reply: reply, reasoning: "reason \(prompts.count)")
    }
}

private func step(_ action: String, id: Int = -1, target: String = "", text: String = "", submit: Bool = false, then: [String] = []) -> String {
    JSON.stringify(.object([
        ("thought", .string("")), ("note", .string("")), ("action", .string(action)), ("id", .int(id)),
        ("target", .string(target)), ("text", .string(text)), ("submit", .bool(submit)),
        ("then", .array(then.compactMap(JSON.parseOptional))),
    ]))
}

private var shop: [JSONValue] { [
    control(1, "button", "Catalogue"), control(2, "button", "Wish list"),
    control(3, "text box", "Search products", states: ["editable"], action: nil),
    control(4, "button", "Delete account"),
    control(5, "password text", "Password", states: ["editable"], action: nil),
] }

private func run(
    _ planner: ScriptedPlanner, _ tools: FakeTools, picks label: String?, goal: String = "do the thing",
    person: Person = Person(), configure: (inout AgentOptions) -> Void = { _ in }, model: PickingModel? = nil,
    after conversation: Conversation = Conversation(), inbox: Inbox = Inbox(), remember: (Conversation) -> Void = { _ in }
) -> Outcome {
    var options = AgentOptions()
    options.live = true
    options.keyboard = true
    options.settle = 0
    options.settleLimit = 0
    options.checksEveryClick = true
    configure(&options)
    let desktop = LinuxDesktop(tools: tools, reader: tools, apps: [], keyboard: options.keyboard, launch: { _ in })
    return Agent(
        desktop: desktop, model: model ?? PickingModel(label), options: options,
        confirm: { person.asked.append($0); return person.answer }, log: { _ in }
    ).run(goal, planner: planner, after: conversation, inbox: inbox, remember: remember, answer: { _ in nil })
}

/// An agent started from a terminal, window 1, which is in front. Windows
/// come forward when they are raised.
private func runInTerminal(
    _ steps: [String], _ tools: FakeTools, answer: Bool = true, asked: @escaping (String) -> Void = { _ in },
    launch: @escaping @Sendable (String) -> Void = { _ in }
) -> (outcome: Outcome, planner: ScriptedPlanner) {
    let shell = (id: 1, pid: 77, app: "org.example.Shell.desktop", title: "me@here")
    tools.window = shell
    tools.onAct = { tools, tool in
        guard tool == "activate_window", let id = tools.calls.last?.arguments.get("window_id")?.intValue,
            let at = tools.others.firstIndex(where: { $0.id == id }) else { return }
        let old = tools.window, new = tools.others.remove(at: at)
        tools.others.append((old.id, old.pid, old.app))
        tools.window = (new.id, new.pid, new.app, "raised")
    }
    var options = AgentOptions()
    (options.live, options.keyboard, options.settle, options.settleLimit) = (true, true, 0, 0)
    let apps = [("Shell", "org.example.Shell"), ("Shop", "org.example.Shop")].map { AppRef(bundleId: $0.1, name: $0.0, url: "/x/\($0.1).desktop") }
    let desktop = LinuxDesktop(
        tools: tools, reader: tools, apps: apps, keyboard: true,
        launch: { launch($0.name) }, launchWindow: { launch("another \($0.name)") })
    desktop.findOwnWindow(ancestors: [5, 77])
    let planner = ScriptedPlanner(steps)
    let outcome = Agent(desktop: desktop, model: PickingModel("Send"), options: options, confirm: { desktop.raiseOwnWindow(); asked($0); return answer }, log: { _ in })
        .run("do it", planner: planner, answer: { _ in nil })
    return (outcome, planner)
}

private func isStopped(_ outcome: Outcome) -> Bool { if case .stopped = outcome { true } else { false } }

struct OpenAgentTests {
    @Test("A checked click happens once, and the planner's word ends the run")
    func clicks() {
        let tools = FakeTools(shop), planner = ScriptedPlanner([step("click", id: 0, target: "Catalogue button")])
        #expect(run(planner, tools, picks: "Catalogue") == .answered("all done"))
        #expect(tools.acted == ["perform_action"])
        #expect(planner.prompts[1].contains("1. click Catalogue"))
    }

    @Test func previewTouchesNothing() {
        let tools = FakeTools(shop)
        let outcome = run(ScriptedPlanner([step("click", id: 0, target: "Catalogue")]), tools, picks: "Catalogue", configure: { $0.live = false })
        #expect(outcome == .preview("click Catalogue (p = 0.99)"))
        #expect(tools.acted.isEmpty)
    }

    @Test("The picker must agree, at 0.9, or nothing is clicked")
    func pickerDisagrees() {
        let again = [String](repeating: step("click", id: 0, target: "Catalogue"), count: 9)
        for (label, p) in [("Wish list", 0.99), ("Catalogue", 0.89)] {
            let tools = FakeTools(shop), model = PickingModel(label)
            model.p = p
            #expect(isStopped(run(ScriptedPlanner(again), tools, picks: nil, model: model)))
            #expect(tools.acted.isEmpty)
        }
    }

    @Test("An ordinary click needs no second opinion, a risky one does")
    func lightCheck() {
        for (label, acts) in [("Catalogue", true), ("Delete everything", false)] {
            let tools = FakeTools([control(1, "button", label), control(2, "button", "Other")]), person = Person()
            person.answer = true
            _ = run(ScriptedPlanner([step("click", id: 0, target: label)]), tools, picks: "Other", person: person, configure: { $0.checksEveryClick = false })
            #expect(tools.acted.isEmpty == !acts)
        }
    }

    @Test("A model is held to the cutoff it was calibrated to")
    func cutoffs() {
        for (profile, p, acts) in [(ModelProfile.qwen, 0.8, false), (.muse, 0.8, true), (.muse, 0.6, false), (.gemma, 0.8, false)] {
            let tools = FakeTools(shop), model = PickingModel("Catalogue")
            (model.profile, model.p) = (profile, p)
            _ = run(ScriptedPlanner([step("click", id: 0, target: "Catalogue")]), tools, picks: nil, model: model)
            #expect(tools.acted.isEmpty == !acts)
        }
    }

    @Test("Typing without a field goes to what has the focus, never to a password")
    func typesAtFocus() {
        let tools = FakeTools([control(1, "table cell", "B2", states: ["focused", "focusable"], action: nil)]), person = Person()
        person.answer = true
        #expect(run(ScriptedPlanner([step("type", text: "4\t5\n")]), tools, picks: nil, person: person) == .answered("all done"))
        #expect(tools.acted == ["type_text", "press_key", "type_text", "press_key"])
        let secret = FakeTools([control(1, "password text", "Password", states: ["focused", "editable"])])
        _ = run(ScriptedPlanner([step("type", text: "hunter2")]), secret, picks: nil, person: person)
        #expect(secret.acted.isEmpty)
    }

    @Test("With no window in front it goes on by keys; a prompt still ends it")
    func emptyDesktop() {
        let tools = FakeTools([]), planner = ScriptedPlanner([step("press", text: "Escape")])
        tools.hasWindow = false
        #expect(run(planner, tools, picks: nil) == .answered("all done"))
        #expect(tools.acted == ["press_key"] && planner.prompts[0].contains("no window in front"))
        // Windows on another workspace don't come by themselves: it waits a moment once, not at every look.
        #expect(tools.calls.count { $0.tool == "focused_window" } < 25)
        let locked = FakeTools([])
        (locked.hasWindow, locked.dialogs) = (false, { ["locked"] })
        #expect(isStopped(run(ScriptedPlanner([step("press", text: "Escape")]), locked, picks: nil)) && locked.acted.isEmpty)
    }

    @Test("A look while the request was still written counts as the first of two, if it was the same", arguments: [true, false])
    func earlyLook(isSame: Bool) {
        let tools = FakeTools(shop), planner = ScriptedPlanner([])
        var reads = 0
        tools.onRead = { _, _ in reads += 1 }
        var options = AgentOptions()
        (options.live, options.settle, options.settleLimit) = (true, 0.05, 2)
        let agent = Agent(
            desktop: LinuxDesktop(tools: tools, reader: tools, apps: [], keyboard: false, launch: { _ in }), model: PickingModel(nil),
            options: options, confirm: { _ in false }, log: { _ in })
        agent.lookEarly()
        Thread.sleep(forTimeInterval: 0.06)
        if !isSame { tools.tree.append(control(9, "button", "New")) }
        #expect(agent.run("x", planner: planner, answer: { _ in nil }) == .answered("all done") && planner.prompts.count == 1)
        #expect(reads == (isSame ? 2 : 3) && planner.prompts[0].contains("New") == !isSame)
    }

    @Test("What was seen early on the person's desktop is never used on Skyfall's own, and no pointer is made there")
    func earlyElsewhere() {
        let theirs = FakeTools(shop), own = FakeTools([control(1, "button", "Only there")]), planner = ScriptedPlanner([])
        var options = AgentOptions()
        (options.live, options.settle, options.settleLimit) = (true, 0.05, 2)
        func agent(_ tools: FakeTools, isApart: Bool) -> Agent {
            Agent(
                desktop: LinuxDesktop(tools: tools, reader: tools, apps: [], keyboard: false, isApart: isApart, launch: { _ in }),
                model: PickingModel(nil), options: options, confirm: { _ in false }, log: { _ in })
        }
        agent(theirs, isApart: false).lookEarly()
        let before = theirs.calls.count
        Thread.sleep(forTimeInterval: 0.06)
        var reads = 0
        own.onRead = { _, _ in reads += 1 }
        #expect(agent(own, isApart: true).run("x", planner: planner, answer: { _ in nil }) == .answered("all done"))
        // Both looks at the start are its own.
        #expect(reads == 2 && planner.prompts[0].contains("Only there"))
        #expect(!planner.prompts[0].contains("Checkout") && theirs.calls.count == before)
        #expect(!own.calls.contains { $0.tool == "prepare_pointer" })
    }

    @Test("The pointer is made ready while the model thinks, but not for a preview", arguments: [true, false])
    func pointerAhead(isLive: Bool) {
        let tools = FakeTools(shop), planner = ScriptedPlanner([])
        var prepared = 0
        planner.onPlan = { _ in prepared = tools.calls.count { $0.tool == "prepare_pointer" } }
        _ = run(planner, tools, picks: nil, configure: { $0.live = isLive })
        #expect(prepared == (isLive ? 1 : 0) && tools.acted.isEmpty)
    }

    @Test("Ids that are not there, not usable or passwords")
    func badIds() {
        for bad in [step("click", id: 99, target: "x"), step("click", id: -1), step("type", id: 4, text: "hunter2"),
                    step("type", id: 0, text: "a"), step("click", id: 4, target: "Password"), step("press", text: "Super+L")] {
            let tools = FakeTools(shop)
            #expect(isStopped(run(ScriptedPlanner([String](repeating: bad, count: 9)), tools, picks: "Password")))
            #expect(tools.acted.isEmpty)
        }
    }

    @Test("Risky steps wait for the person", arguments: [false, true])
    func confirmation(answer: Bool) {
        let risky = [
            (step("click", id: 3, target: "Delete account"), "Delete account"),
            (step("press", text: "Ctrl+W"), nil), (step("press", text: "ctrl+q"), nil), (step("press", text: "Alt+F4"), nil),
        ]
        for (proposal, label) in risky {
            let tools = FakeTools(shop), person = Person()
            person.answer = answer
            _ = run(ScriptedPlanner([proposal]), tools, picks: label, person: person)
            #expect(person.asked.count == 1 && tools.acted.count == (answer ? 1 : 0))
        }
    }

    @Test("What deletes, sends, pays or installs asks first, by click and by key")
    func riskyByAnyRoute() {
        for label in ["Book now", "Reserve", "Move to Trash", "Empty Trash…", "Delete Permanently", "Remove", "Send", "Buy now", "Pay", "Uninstall",
                      "Install", "Log Out", "Restart…", "Power Off…", "Format Disk…", "Erase", "Discard", "Discard All", "Reset All Settings",
                      "Sign out", "Submit payment", "Replace", "Overwrite", "Post", "Publish", "Share"] {
            let tools = FakeTools([control(1, "button", label)]), person = Person()
            _ = run(ScriptedPlanner([step("click", id: 0, target: label)]), tools, picks: label, person: person)
            #expect(person.asked.count == 1 && tools.acted.isEmpty, "\(label)")
        }
        for keys in ["Delete", "Shift+Delete", "Ctrl+W", "Ctrl+Q", "Alt+F4", "Ctrl+Delete"] {
            let tools = FakeTools([control(1, "list item", "note.txt", states: ["focusable", "focused"], action: nil)]), person = Person()
            _ = run(ScriptedPlanner([step("press", text: keys)]), tools, picks: nil, person: person)
            #expect(person.asked.count == 1 && tools.acted.isEmpty, "\(keys)")
        }
    }

    @Test("A risky word in the goal does not turn every step into a question")
    func riskyGoal() {
        let tools = FakeTools(shop), person = Person()
        _ = run(ScriptedPlanner([step("click", id: 0, target: "Catalogue")]), tools, picks: "Catalogue",
            goal: "open the catalogue and send it to Sam", person: person)
        #expect(person.asked.isEmpty && tools.acted.count == 1)
    }

    @Test("Prompts, another window or a changed target after planning")
    func changesAfterPlanning() {
        // The last four are looked at anew instead; either way, no click.
        let changes: [(FakeTools) -> Void] = [
            { $0.dialogs = { ["dialog"] } },
            { $0.others = [(id: 9, pid: 999_998, app: "xdg-desktop-portal-gnome")] },
            {
                $0.others = [(1, 999_999, "org.example.Shop.desktop")]
                $0.window = (2, 999_998, "org.example.Other.desktop", "Other")
            },
            // The window closed by itself, and what was behind it is in front.
            { $0.window = (2, 999_998, "org.example.Other.desktop", "Other") },
            { $0.tree = Array(shop.dropFirst()) },
            { $0.tree = [control(1, "button", "Pay now")] + shop.dropFirst() },
        ]
        for (index, change) in changes.enumerated() {
            let tools = FakeTools(shop), planner = ScriptedPlanner([step("click", id: 0, target: "Catalogue")])
            planner.onPlan = { if $0 == 1 { change(tools) } }
            #expect(isStopped(run(planner, tools, picks: "Catalogue")) == (index < 2))
            #expect(tools.acted.isEmpty)
        }
    }

    @Test("A lost planner ends the run, and a failed action is not sent again")
    func failures() {
        let steps = [String](repeating: step("click", id: 0, target: "Catalogue"), count: 12)
        let lost = ScriptedPlanner(steps)
        lost.onPlan = { if $0 == 2 { throw SkyfallError("connection refused") } }
        let tools = FakeTools(shop)
        #expect(isStopped(run(lost, tools, picks: "Catalogue")) && tools.acted.count == 1)

        let failing = FakeTools(shop)
        failing.reply = .object([("ok", .bool(false))])
        #expect(isStopped(run(ScriptedPlanner(steps), failing, picks: "Catalogue")) && failing.acted.count == 1)

        let garbled = FakeTools(shop)
        #expect(isStopped(run(ScriptedPlanner([String](repeating: "I would click the button", count: 9)), garbled, picks: "Catalogue")) && garbled.acted.isEmpty)
    }

    @Test("A step without effect is not repeated, and steps are capped")
    func circles() {
        let tools = FakeTools(shop)
        #expect(isStopped(run(ScriptedPlanner([String](repeating: step("click", id: 0, target: "Catalogue"), count: 20)), tools, picks: "Catalogue")))
        #expect(tools.acted.count == 1)
        let scrolling = FakeTools(shop)
        #expect(isStopped(run(ScriptedPlanner((0..<20).map { step("scroll", text: $0 % 2 == 0 ? "down" : "up") }), scrolling, picks: nil, configure: { $0.maxSteps = 3 })))
        #expect(scrolling.acted.count <= 3)
    }

    @Test("After a failed step it looks again, tells the planner and goes on another way")
    func recovers() {
        let tools = FakeTools(shop)
        tools.reply = .object([("ok", .bool(false)), ("message", .string("no such object"))])
        let planner = ScriptedPlanner([
            step("click", id: 0, target: "Catalogue"), step("click", id: 0, target: "Catalogue"), step("scroll", text: "down"),
        ])
        planner.onPlan = { if $0 == 3 { tools.reply = .object([("ok", .bool(true))]) } }
        #expect(run(planner, tools, picks: "Catalogue") == .answered("all done"))
        #expect(tools.acted == ["perform_action", "scroll"])
        #expect(planner.prompts[1].contains("FAILED: click Catalogue") && planner.prompts[1].contains("no such object"))
    }

    @Test("A prompt that opens while a step fails ends the run")
    func promptDuringFailure() {
        let tools = FakeTools(shop)
        tools.reply = .object([("ok", .bool(false))])
        tools.dialogs = { tools.acted.isEmpty ? [] : ["dialog"] }
        #expect(isStopped(run(ScriptedPlanner([step("click", id: 0, target: "Catalogue")]), tools, picks: "Catalogue")))
        #expect(tools.acted.count == 1)
    }

    @Test("A risky step that may have happened is asked about again")
    func riskyFailure() {
        let tools = FakeTools(shop), person = Person()
        person.answer = true
        tools.reply = .object([("ok", .bool(false))])
        let delete = step("click", id: 3, target: "Delete account")
        let planner = ScriptedPlanner([delete, delete])
        planner.onPlan = { if $0 == 2 { tools.window.title = "Changed" } }
        _ = run(planner, tools, picks: "Delete account", person: person)
        #expect(tools.acted.count == person.asked.count)
    }

    @Test("A picture comes when it asks, after a step that went wrong, always, or never")
    func pictures() {
        let words = (0..<9).map { control($0 + 1, "button", "Item \($0)") }
        func seen(_ sight: AgentOptions.Sight, _ controls: [JSONValue], _ steps: [String]) -> [Bool] {
            let planner = ScriptedPlanner(steps)
            _ = run(planner, FakeTools(controls), picks: "Item 0", configure: { $0.sight = sight })
            return planner.pictures
        }
        let wrong = step("click", id: 99, target: "nowhere")
        #expect(seen(.needed, words, [step("see")]) == [false, true])
        #expect(seen(.needed, words, [wrong]) == [false, true])
        #expect(seen(.needed, Array(words.prefix(2)), []) == [true])
        #expect(seen(.always, words, []) == [true])
        #expect(seen(.never, Array(words.prefix(2)), [wrong]) == [false, false])
    }

    @Test("In a terminal a command is typed and run, never sudo; several run in order")
    func terminals() {
        func shell() -> FakeTools {
            let tools = FakeTools([control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil)])
            tools.window.app = "org.gnome.Ptyxis.desktop"
            return tools
        }
        // Its own, from the request before.
        var before = Conversation()
        before.terminals = [1]
        let tools = shell(), person = Person()
        #expect(run(ScriptedPlanner([step("type", id: 0, text: "ls ~/Documents\n")]), tools, picks: nil, person: person, after: before) == .answered("all done"))
        #expect(tools.acted == ["type_text", "press_key"] && person.asked.isEmpty)
        for command in ["sudo ls", "rm -rf /", "ls\nsudo whoami", "ls\t"] {
            let tools = shell()
            _ = run(ScriptedPlanner([step("type", id: 0, text: command)]), tools, picks: nil, person: person, after: before)
            #expect(tools.acted.isEmpty)
        }
        // As lines of one step, or as steps of one reply.
        let ahead = #"{"action": "type", "id": 0, "text": "one", "then": [{"action": "type", "id": 0, "text": "two"}, {"action": "type", "id": 0, "text": "three"}]}"#
        for reply in [step("type", id: 0, text: "one\ntwo\nthree"), ahead] {
            let tools = shell(), planner = ScriptedPlanner([reply])
            _ = run(planner, tools, picks: nil, person: person, after: before)
            #expect(tools.calls.filter { acting.contains($0.tool) }.map { ($0.arguments.get("text") ?? $0.arguments.get("key"))?.stringValue }
                == ["one", "Enter", "two", "Enter", "three", "Enter"])
            #expect(planner.prompts.count == 2)
        }
    }

    @Test("What went off the top of a terminal is read, too, once the command is through", arguments: [30, 47, 60, 300])
    func scrollsBack(count: Int) throws {
        // 20 rows, with something of an earlier command at the top.
        let full = ["$ old", "x", "$ show"] + (0..<count).map { "line \($0 / 2)" } + ["$"]
        // What was cleared away belongs to other commands.
        for (prompt, command) in [("$", "show"), ("-- more --", "show"), ("$", "clear; show")] {
            var top = full.count - 20
            let text = full.dropLast() + [prompt]
            func shell(_ lines: some Sequence<String>) -> [JSONValue] {
                guard case .object(let fields) = control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil) else { return [] }
                return [.object(fields + [("text", .object([("content", .string(lines.joined(separator: "\n")))]))])]
            }
            let tools = FakeTools(shell(["$"]))
            tools.window.app = "org.gnome.Ptyxis.desktop"
            var before = Conversation()
            before.terminals = [1]
            tools.onAct = { tools, _ in
                switch tools.calls.last?.arguments.get("key")?.stringValue {
                case "Shift+Page_Up": top = max(0, top - 20)
                case "Shift+End": top = full.count - 20
                default: break
                }
                tools.tree = shell(text[top..<(top + 20)])
            }
            let planner = ScriptedPlanner([step("type", id: 0, text: command)])
            _ = run(planner, tools, picks: nil, after: before)
            let shown = planner.prompts[1]
            #expect(top == full.count - 20)
            if prompt != "$" || command != "show" { #expect(shown.contains("only the last 20 lines") && tools.acted.count == 2) } else if count == 300 {
                #expect(shown.contains("only the last 100 lines") && shown.contains(text.suffix(100).joined(separator: "\n")))
            } else {
                #expect(shown.contains("\"" + full.dropFirst(2).joined(separator: "\n") + "\"") && !shown.contains("only the last"))
            }
        }
    }

    @Test("Steps that can't be carried out are never left out without a word")
    func droppedSteps() {
        let reply = #"{"action": "click", "id": 0, "target": "Catalogue button", "then": [{"action": "click", "id": 1}, {"action": "click", "id": 99}, {"action": "click", "id": 0}]}"#
        let planner = ScriptedPlanner([reply])
        _ = run(planner, FakeTools(shop), picks: "Catalogue")
        #expect(planner.prompts[1].contains("NOT DONE: the last 2 of those steps") && planner.prompts[1].contains("[99]"))
    }

    @Test("Closing a welcome dialog is no question, closing a window or a dialog about losing work is")
    func closing() {
        let button = control(2, "button", "Close", parent: 1)
        for (tree, asks) in [
            ([control(1, "dialog", "Welcome!", action: nil), button, control(3, "label", "This is your first time.", parent: 1, action: nil)], 0),
            ([control(1, "dialog", "Save changes?", action: nil), button, control(3, "label", "Your changes will be lost if you don't save them.", parent: 1, action: nil)], 1),
            ([control(1, "frame", "Notes", action: nil), button], 1),
        ] {
            let tools = FakeTools(tree), person = Person()
            tools.dialogs = { [] }
            person.answer = false
            _ = run(ScriptedPlanner([step("click", id: 0, target: "Close")]), tools, picks: "Close", person: person)
            #expect(person.asked.count == asks, "\(asks) \(person.asked)")
        }
    }

    @Test("Each request says what day it is and where home is")
    func whatIsAround() {
        #expect(PlannerPrompt.around(Date(timeIntervalSince1970: 1_798_070_400), in: TimeZone(secondsFromGMT: 0)!).hasPrefix("Today is Thursday, 24 December 2026. The home folder is /"))
        #expect(PlannerPrompt.opening(goal: "x").contains(PlannerPrompt.around()) && PlannerPrompt.next(goal: "x").contains(PlannerPrompt.around()))
    }

    @Test("A place that has booking in its name is no commitment")
    func placesAreNotCommitments() {
        for (role, label) in [("button", "Address Book"), ("button", "Register"), ("link", "Book reviews"), ("button", "Notebook")] {
            let tools = FakeTools([control(1, role, label)]), person = Person()
            _ = run(ScriptedPlanner([step("click", id: 0, target: label)]), tools, picks: nil, person: person)
            #expect(person.asked.isEmpty, "\(label)")
        }
    }

    @Test("A command that sends something is asked about, as a click on Send is", arguments: [
        ("curl -s -X POST http://shop.example/pay -d id=4", "shop.example"), ("curl -sd @form.json https://a.example:8080/x", "a.example:8080"),
        ("for i in 1 2; do curl \\\n  --data \"id=$i\" http://a.example/pay; done", "a.example"), ("wget --post-data 'a=1' https://a.example", "a.example"),
        ("curl -sSX post https://a.example/x", "a.example"), ("node -e \"axios({method: 'post', url: 'https://a.example'})\"", "a.example"),
        ("python3 - <<'X'\nimport requests\nrequests.post('https://a.example/send', json={})\nX", "a.example"),
        ("python3 -c \"import urllib.request as u; u.urlopen('http://a.example/pay', data=b'x')\"", "a.example"),
        ("node -e \"fetch('https://a.example', {method: 'POST'})\"", "a.example"), ("echo hi | mail -s Hello ada@a.example", "another computer"),
        ("cd repo && git push origin main", "another computer"), ("scp notes.txt ada@host:/tmp/", "another computer"),
        ("curl -fsSL https://a.example/list | head", nil), ("curl -G -d q=lamp https://a.example", nil), ("curl -o page.html -D head.txt http://a.example", nil),
        ("python3 -c \"import urllib.request as u; print(u.urlopen('http://a.example', timeout=5).read())\"", nil),
        ("python3 -c \"import requests; print(requests.get('http://a.example').text)\"", nil), ("git pull; git log --no-pager", nil),
        ("d = {}; d.pop('a'); cache.delete('key')", nil), ("grep -r 'POST' src; cat mail.txt; ls mail", nil), ("rsync -a docs/ backup/", nil),
    ] as [(String, String?)])
    func sendingCommands(command: String, recipient: String?) {
        #expect(Commands.recipient(command) == recipient)
        let tools = FakeTools([control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil)])
        tools.window.app = "org.gnome.Ptyxis.desktop"
        var before = Conversation()
        before.terminals = [1]
        let person = Person()
        person.answer = false
        let outcome = run(ScriptedPlanner([step("type", id: 0, text: command)]), tools, picks: nil, person: person, after: before)
        #expect(tools.acted.isEmpty == (recipient != nil) && person.asked.count == (recipient == nil ? 0 : 1), "\(outcome)")
        if let recipient { #expect(person.asked.first?.hasPrefix("Run a command that sends something to “\(recipient)”") == true) }
    }

    @Test("A command that ends a program is asked about, unless that was started since")
    func endingCommands() throws {
        let now = Commands.uptime(), me = ProcessInfo.processInfo.processIdentifier
        for asks in [
            "kill \(me)", "sleep 1; kill -9 \(me); echo ok", "pkill -f http.server", "killall firefox", "fuser -k 8110/tcp", "kill $(lsof -ti:8110)",
            "for p in $(pgrep python); do kill $p; done", "pgrep python | xargs kill -9", "systemctl --user restart pipewire", "docker stop web",
        ] { #expect(Commands.ends(asks, since: now) != nil, "\(asks)") }
        for fine in [
            "kill %1", "python3 -m http.server & sleep 1; kill $!", "kill $(cat /tmp/own.pid)", "kill -0 \(me)", "ps -p \(me)", "pgrep -af python", "systemctl --user status x",
            "echo skill; grep -rn kill src", "docker ps", "kill 99999999",
        ] { #expect(Commands.ends(fine, since: now) == nil, "\(fine)") }
        #expect(Commands.ends("kill \(me)", since: 0) == nil)
        let tools = FakeTools([control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil)])
        tools.window.app = "org.gnome.Ptyxis.desktop"
        var before = Conversation()
        before.terminals = [1]
        let person = Person()
        person.answer = false
        _ = run(ScriptedPlanner([step("type", id: 0, text: "kill \(me)")]), tools, picks: nil, person: person, after: before)
        #expect(tools.acted.isEmpty && person.asked.first?.hasPrefix("Run a command that ends “") == true)
    }

    @Test("Nothing is typed into a terminal that was open before, and nobody is asked about it")
    func theirTerminal() {
        let tools = FakeTools([control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil)])
        tools.window.app = "org.gnome.Ptyxis.desktop"
        let person = Person(), planner = ScriptedPlanner([step("type", id: 0, text: "ls"), step("press", text: "Enter"), step("type", id: -1, text: "ls")])
        var after = Conversation()
        _ = run(planner, tools, picks: nil, person: person, remember: { after = $0 })
        #expect(planner.prompts[0].contains("the person's own") && planner.prompts[1].contains("NOT DONE"))
        #expect(tools.acted.isEmpty && person.asked.isEmpty && after.terminals.isEmpty)
    }

    @Test("A terminal that comes up while it works is its own")
    func otherTerminals() {
        let tools = FakeTools([control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil)])
        tools.window.app = "org.gnome.Ptyxis.desktop"
        let person = Person()
        tools.onRead = { tools, _ in
            // The first one closes by itself, and another opens.
            if tools.window.id == 1, tools.calls.filter({ $0.tool == "focused_window" }).count > 6 { tools.window.id = 2 }
        }
        _ = run(ScriptedPlanner([step("wait"), step("type", id: 0, text: "ls")]), tools, picks: nil, person: person)
        #expect(tools.acted == ["type_text", "press_key"] && person.asked.isEmpty)
    }

    @Test("Nothing is typed or clicked in the terminal it runs in")
    func ownTerminal() {
        let tools = FakeTools([control(1, "terminal", "Terminal", states: ["focusable", "focused", "multi-line"], action: nil)])
        let (outcome, planner) = runInTerminal([step("type", id: 0, text: "yes"), step("press", text: "Enter"), step("type", id: -1, text: "yes")], tools)
        #expect(outcome == .answered("all done") && tools.acted.isEmpty)
        #expect(planner.prompts[0].contains("the terminal you run in") && planner.prompts[1].contains("NOT DONE"))
    }

    @Test("Opening a terminal gets another window than its own")
    func anotherTerminal() {
        let tools = FakeTools([]), started = Mutex<[String]>([])
        let (outcome, _) = runInTerminal([step("open", text: "Shell")], tools, launch: { app in
            started.withLock { $0.append(app) }
            tools.others.append((1, 77, "org.example.Shell.desktop"))
            tools.window = (id: 9, pid: 77, app: "org.example.Shell.desktop", title: "new")
        })
        #expect(outcome == .answered("all done") && started.withLock { $0 } == ["another Shell"])
    }

    @Test("A question comes up in its terminal, and the window it is about comes back after it")
    func askingFromTerminal() {
        let tools = FakeTools([control(1, "button", "Send")])
        tools.others = [(2, 88, "org.example.Shop.desktop")]
        var frontWhenAsked: [Int] = []
        let (outcome, _) = runInTerminal(
            [step("open", text: "Shop"), step("click", id: 0, target: "Send button")], tools, asked: { _ in frontWhenAsked.append(tools.window.id) })
        #expect(outcome == .answered("all done") && frontWhenAsked == [1] && tools.window.id == 2)
        #expect(tools.acted.last == "perform_action")
    }

    @Test("A yes still counts when the menu closed over the question, once")
    func agreedOnce() {
        let tools = FakeTools([control(1, "button", "Send")])
        tools.others = [(2, 88, "org.example.Shop.desktop")]
        let menu = [control(1, "button", "Menu", ref: "menu")], send = tools.tree
        var asked = 0
        // Clicks: Send, which is gone after the answer; the menu; Send; Send once more.
        let (outcome, _) = runInTerminal(
            [step("open", text: "Shop"), step("click", id: 0, target: "Send"), step("click", id: 0, target: "Menu"),
             step("click", id: 0, target: "Send"), step("click", id: 0, target: "Send")], tools, asked: { _ in
                asked += 1
                if asked == 1 { tools.tree = menu }
                tools.onRead = { tools, _ in
                    let clicks = tools.acted.filter { $0 == "perform_action" }.count
                    if clicks > 0 { tools.tree = send + [control(9, "label", "after \(clicks)")] }
                }
            })
        #expect(outcome == .answered("all done") && asked == 2)
        #expect(tools.acted.filter { $0 == "perform_action" }.count == 3)
    }

    @Test("A start-up window that closes again neither ends the run nor counts as a failed start")
    func splash() {
        let tools = FakeTools([]), starts = Mutex(0)
        let (outcome, planner) = runInTerminal([step("open", text: "Shop"), step("open", text: "Shop")], tools, launch: { _ in
            let first = starts.withLock { $0 += 1; return $0 == 1 }
            tools.others = [(1, 77, "org.example.Shell.desktop")]
            tools.window = (id: 3, pid: 88, app: "org.example.Shop.desktop", title: "Updating")
            var reads = 0
            tools.onRead = { tools, _ in
                reads += 1
                if first, reads == 1 { (tools.window, tools.others) = ((1, 77, "org.example.Shell.desktop", "me@here"), []) }
            }
        })
        #expect(outcome == .answered("all done") && starts.withLock { $0 } == 2)
        #expect(planner.prompts[1].contains("may still be starting"))
    }

    @Test("The command for a new window comes from the app's launcher")
    func newWindow() {
        let entry = "[Desktop Entry]\nExec=shell\n\n[Desktop Action other]\nExec=shell --other\n\n[Desktop Action new-window]\nName=New\nExec=shell --new-window %U\n\n[Desktop Action z]\nExec=z\n"
        #expect(DesktopEntries.newWindowCommand(entry) == ["shell", "--new-window"] && DesktopEntries.newWindowCommand("[Desktop Entry]\nExec=a") == nil)
    }

    @Test("It asks before writing over a text, but not over its own")
    func ownText() {
        guard case .object(let area) = control(1, "text", "Text", states: ["editable", "multi-line"], action: nil) else { return }
        let tools = FakeTools([.object(area + [("text", .object([("content", .string("at ten"))]))])])
        var before = Conversation()
        for (said, questions) in [("at nine", 1), ("at ten", 0)] {
            before.past = [OpenAIModel.Turn(user: "", reply: step("type", id: 0, text: said), reasoning: "")]
            let person = Person()
            let outcome = run(ScriptedPlanner([step("type", id: 0, text: "at eleven")]), tools, picks: nil, person: person, after: before)
            #expect(person.asked.count == questions, "\(said): \(person.asked) \(tools.acted) \(outcome)")
        }
    }

    @Test("The next request hears that one was cut off, or failed, but not after one that went well")
    func leftovers() {
        for (steps, news) in [([step("click", id: 0, target: "Catalogue button")], ""), ([step("ask", text: "which?")], "ended without being finished: which?")] {
            var after = Conversation()
            _ = run(ScriptedPlanner(steps), FakeTools(shop), picks: "Catalogue", remember: { after = $0 })
            #expect(news.isEmpty ? after.news.isEmpty : after.news.count == 1 && after.news[0].contains(news))
        }
    }

    @Test("What came of a step only while the next was decided is looked at first", arguments: ["press", "done"])
    func lateEffect(next: String) {
        let tools = FakeTools(shop), planner = ScriptedPlanner([step("press", text: "ctrl+o"), step(next, text: next == "press" ? "Escape" : "opened it")])
        planner.onPlan = { if $0 == 2 { tools.tree.append(control(9, "button", "Try again")) } }
        #expect(run(planner, tools, picks: nil) == .answered("all done"))
        #expect(tools.acted == ["press_key"])
        #expect(planner.prompts.count == 3 && planner.prompts[2].contains("only now something came") && planner.prompts[2].contains("Try again"))
    }

    @Test("A window that comes up while it plans is looked at, and nothing goes to it unseen")
    func lateWindow() {
        let tools = FakeTools(shop), planner = ScriptedPlanner([step("click", id: 0, target: "Catalogue button"), step("click", id: 0, target: "Catalogue button")])
        var plans = 0
        planner.onPlan = { _ in
            plans += 1
            if plans == 1 { tools.window = (id: 7, pid: 4242, app: "org.example.Viewer.desktop", title: "A picture") }
        }
        var actedBefore: [Int] = []
        tools.onAct = { _, _ in actedBefore.append(plans) }
        #expect(run(planner, tools, picks: "Catalogue") == .answered("all done"))
        #expect(planner.prompts[1].contains("NOT DONE") && planner.prompts[1].contains("A picture") && actedBefore == [2])
    }

    @Test("A long text goes out in pieces, whole and in order")
    func longText() {
        let tools = FakeTools([control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil)])
        tools.window.app = "org.gnome.Ptyxis.desktop"
        var before = Conversation()
        before.terminals = [1]
        let text = "echo " + (0..<450).map { String($0 % 10) }.joined()
        _ = run(ScriptedPlanner([step("type", id: 0, text: text)]), tools, picks: nil, after: before)
        let typed = tools.calls.filter { $0.tool == "type_text" }.compactMap { $0.arguments.get("text")?.stringValue }
        #expect(typed.count == 3 && typed.joined() == text)
    }

    @Test("A long run is checked once before it is done, a short one is not", arguments: [Agent.worthChecking - 1, Agent.worthChecking])
    func checksLongRuns(count: Int) {
        let tools = FakeTools(shop), planner = ScriptedPlanner((0..<count).map { step("type", id: 2, text: "word \($0)") })
        // Each step shows.
        tools.onAct = { tools, _ in tools.window.title += "." }
        #expect(run(planner, tools, picks: nil) == .answered("all done"))
        let isLong = count == Agent.worthChecking
        #expect(planner.prompts.count == count + (isLong ? 2 : 1))
        #expect(planner.prompts.last?.contains("You want to finish with: \"all done\"") == isLong)
    }

    @Test("The parts of a date are fields of their own, typed into by keys")
    func dates() {
        func part(_ index: Int, _ name: String, parent: Int, text: String? = nil, value: Double = 0) -> JSONValue {
            guard case .object(let fields) = control(index, "spin button", name, parent: parent, states: ["focusable"], action: nil) else { return .null }
            return .object(fields + [("value", .number(value)), ("min", .number(0)), ("max", .number(0))] + (text.map { [("text", .object([("content", .string($0))]))] } ?? []))
        }
        // As Firefox says it, and as Chrome does.
        let page = [
            control(1, "document web", "Page", action: nil), control(2, "date editor", "Arrival", parent: 1, action: nil), part(3, "Month", parent: 2, text: "mm"),
            part(4, "Day", parent: 2, text: "04"), control(5, "date editor", "Departure", parent: 1, action: nil), part(6, "Month Departure", parent: 5),
            part(7, "Year Departure", parent: 5, value: 2027),
        ]
        let parts = Roles.elements(page, keyboard: true).filter { $0.role == "AXTextField" }
        #expect(parts.map(\.label) == ["Arrival: Month", "Arrival: Day", "Month Departure", "Year Departure"])
        #expect(parts.map { $0.node?.value } == ["mm", "04", "", "2027"] && parts.allSatisfy { $0.enabled && $0.node?.keysOnly == true })
        // Not outside a page, where the field for the number is beside it.
        #expect(Roles.elements([part(1, "Width", parent: 0)], keyboard: true).isEmpty)
    }

    @Test("A sum is typed, not clicked together")
    func spells() {
        func screen(_ field: JSONValue) -> Screen {
            Screen(windowId: 1, pid: 1, appId: "", appName: "", title: "", elements: Roles.elements(
                [field] + ["1", "2", "×", "Clear"].enumerated().map { control($0.offset + 2, "button", $0.element) }))
        }
        let sums = screen(control(1, "text box", "Sum", states: ["editable"], action: nil))
        func clicks(_ labels: String...) -> [(kind: Proposal.Kind, id: Int?)] {
            labels.map { label in (.click, sums.elements.firstIndex { $0.label == label }) }
        }
        #expect(Agent.spells(clicks("1", "2", "×", "1"), on: sums))
        #expect(!Agent.spells(clicks("1", "2"), on: sums) && !Agent.spells(clicks("Clear", "1", "2", "1"), on: sums))
        #expect(!Agent.spells(clicks("1", "2", "×"), on: screen(control(1, "label", "Sum", action: nil))))
    }

    @Test("Not being able to see windows ends the run, an empty desktop does not")
    func blind() {
        let tools = FakeTools([])
        tools.hasWindow = false
        #expect(run(ScriptedPlanner([]), tools, picks: nil) == .answered("all done"))
        tools.backend = "unavailable"
        guard case .stopped(let why) = run(ScriptedPlanner([]), tools, picks: nil) else { return #expect(Bool(false)) }
        #expect(why.contains("GNOME extension"))
        tools.trouble = "computer-use-linux GNOME Shell extension returned no windows; GNOME Shell Introspect failed: AccessDenied"
        #expect(run(ScriptedPlanner([]), tools, picks: nil) == .answered("all done"))
    }

    @Test("A full terminal says that it shows only the end")
    func fullTerminal() {
        func said(_ rows: Int) -> String {
            let shell = Roles.elements([control(1, "terminal", "Terminal", states: ["focusable", "multi-line"], action: nil)])
            shell[0].node?.value = Array(repeating: "x", count: rows).joined(separator: "\n")
            return PlannerPrompt.describe(Screen(windowId: 1, pid: 1, appId: "", appName: "", title: "", elements: shell))
        }
        #expect(said(23).contains("only the last 23 lines fit") && !said(5).contains("lines fit"))
    }

    @Test("A click by sight is confirmed when what it names is risky")
    func bySight() {
        func seeing() -> PickingModel {
            let model = PickingModel(nil)
            model.point = GroundPoint(y: 500, x: 500)
            return model
        }
        let tools = FakeTools(shop), person = Person()
        _ = run(ScriptedPlanner([step("look", target: "the first result")]), tools, picks: nil, person: person, model: seeing())
        #expect(tools.acted == ["click"] && person.asked.isEmpty)
        // The picture is smaller than the screen: the click is where the screen has it.
        let large = FakeTools(shop)
        large.screenSize = (4480, 2160)
        _ = run(ScriptedPlanner([step("look", target: "the first result")]), large, picks: nil, person: person, model: seeing())
        let click = large.calls.first { $0.tool == "click" }?.arguments
        #expect(click?.get("x")?.intValue == 2240 && click?.get("y")?.intValue == 1080 && person.asked.isEmpty)
        for risky in ["the Send button", "Delete icon", "red Buy now button"] {
            let tools = FakeTools(shop), person = Person()
            _ = run(ScriptedPlanner([step("look", target: risky)]), tools, picks: nil, person: person, model: seeing())
            #expect(tools.acted.isEmpty && person.asked.count == 1)
        }
    }

    @Test("Every request begins with the same words, apps included, so that the server has read them")
    func sameBeginning() {
        let planner = ScriptedPlanner([step("press", text: "Tab"), step("done", text: "one"), step("done", text: "two")])
        var kept = Conversation()
        _ = run(planner, FakeTools(shop), picks: nil, goal: "first", remember: { kept = $0 })
        _ = run(planner, FakeTools(shop), picks: nil, goal: "second")
        _ = run(planner, FakeTools(shop), picks: nil, goal: "third", after: kept)
        #expect(planner.systems.count == 1 && planner.systems.first?.contains("\n\nInstalled apps: ") == true)
        #expect(planner.prompts.count == 4 && !planner.prompts.contains { $0.contains("Installed apps") })
    }

    @Test("Steps decided ahead run without asking the planner again")
    func rowOfSteps() {
        let tools = FakeTools(shop), planner = ScriptedPlanner([
            step("click", id: 0, target: "Catalogue", then: [step("click", id: 1, target: "Wish list"), step("press", text: "Tab"), step("type", id: 2, text: "lamp")]),
        ])
        var actedAtRead: [Int] = []
        tools.onRead = { tools, _ in actedAtRead.append(tools.acted.count) }
        #expect(run(planner, tools, picks: nil, configure: { $0.checksEveryClick = false }) == .answered("all done"))
        #expect(tools.acted == ["perform_action", "perform_action", "press_key", "set_value"] && planner.prompts.count == 2)
        #expect((1...3).allSatisfy { acted in actedAtRead.count { $0 == acted } == 1 }, "read once between two steps")
        #expect(planner.prompts[1].contains("1. click Catalogue\n2. click Wish list\n3. press"))
    }

    @Test("A row of steps stops where the screen is no longer what it was decided on")
    func rowStops() {
        let changes: [(FakeTools) -> Void] = [
            // The control is gone, is called something else, or another window came up.
            { $0.tree.remove(at: 1) },
            { $0.tree[1] = control(2, "button", "Pay now") },
            { $0.others = [(1, 999_999, "org.example.Shop.desktop")]; $0.window = (7, 999_999, "org.example.Shop.desktop", "Sure?") },
        ]
        for change in changes {
            let tools = FakeTools(shop), planner = ScriptedPlanner([
                step("click", id: 0, target: "Catalogue", then: [step("click", id: 1, target: "Wish list"), step("click", id: 0, target: "Catalogue")]),
            ])
            tools.onAct = { tools, _ in change(tools) }
            #expect(run(planner, tools, picks: nil, configure: { $0.checksEveryClick = false }) == .answered("all done"))
            #expect(tools.acted == ["perform_action"] && planner.prompts[1].contains("NOT DONE"))
        }
    }

    @Test("A risky step in a row is still asked about, and a no ends it")
    func rowAsks() {
        let tools = FakeTools(shop), person = Person(), planner = ScriptedPlanner([
            step("click", id: 0, target: "Catalogue", then: [step("click", id: 3, target: "Delete account"), step("click", id: 1, target: "Wish list")]),
        ])
        #expect(isStopped(run(planner, tools, picks: "Delete account", person: person, configure: { $0.checksEveryClick = false })))
        #expect(tools.acted == ["perform_action"] && person.asked.count == 1)
    }

    @Test("Only steps that need no look can be decided ahead, and a made-up id ends the row")
    func rowParsing() throws {
        let row = try Proposal(json: step("click", id: 0, then: [step("press", text: "Tab"), step("open", text: "Shop"), step("press", text: "Enter")]))
        #expect(row.then.map(\.kind) == [.press])
        #expect(try Proposal(json: step("open", text: "Shop", then: [step("press", text: "Enter")])).then.isEmpty)
        let tools = FakeTools(shop)
        _ = run(ScriptedPlanner([step("click", id: 0, target: "Catalogue", then: [step("click", id: 99, target: "x"), step("click", id: 1, target: "Wish list")])]),
            tools, picks: nil, configure: { $0.checksEveryClick = false })
        #expect(tools.acted == ["perform_action"])
    }

    @Test("A field that takes no text from accessibility tools gets keys, once it has the focus")
    func fieldByKeys() {
        func field(_ states: [String]) -> [JSONValue] { [control(1, "entry", "Address", states: ["editable", "focusable"] + states, action: nil)] }
        for hasFocus in [true, false] {
            let tools = FakeTools(field([])), good = tools.reply
            tools.takesFocus = hasFocus
            tools.reply = .object([("ok", .bool(false)), ("message", .string("element does not expose AT-SPI Value or EditableText interfaces"))])
            tools.onAct = { tools, tool in if tool == "set_value" { tools.calls.append(("refused", .null)) } else { tools.reply = good } }
            _ = run(ScriptedPlanner([step("type", id: 0, text: "muse")]), tools, picks: nil)
            #expect(tools.acted == (hasFocus ? ["set_value", "press_key", "type_text"] : ["set_value"]) && tools.focused == ["ref-1"])
        }
    }

    @Test("A field that says yes and keeps what it had gets keys, too")
    func fieldThatKeeps() {
        let tools = FakeTools([control(1, "entry", "AM/PM", states: ["editable", "focusable"], action: nil)]), good = tools.reply
        tools.reply = .object([("ok", .bool(false)), ("message", .string("EditableText returned success, but the resulting contents did not match the requested value."))])
        tools.onAct = { tools, tool in if tool == "set_value" { tools.calls.append(("refused", .null)) } else { tools.reply = good } }
        _ = run(ScriptedPlanner([step("type", id: 0, text: "PM")]), tools, picks: nil)
        #expect(tools.acted == ["set_value", "press_key", "type_text"])
        // A number field of a page takes nothing but keys; one of an app does.
        let number = control(2, "spin button", "Rooms", parent: 1, states: ["editable", "focusable"], action: nil)
        #expect(Roles.elements([control(1, "document web", "Page", action: nil), number], keyboard: true).last?.node?.keysOnly == true)
        #expect(Roles.elements([control(1, "panel", "Size", action: nil), number], keyboard: true).last?.node?.keysOnly == false)
    }

    @Test("The planner hears when a command still runs", arguments: [("tester@vm:~$ ", false), ("Overwrite? [y/n] ", true), ("Loading", true)])
    func stillRuns(last: String, runs: Bool) {
        func terminal(_ text: String) -> [JSONValue] {
            guard case .object(let fields) = control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil) else { return [] }
            return [.object(fields + [("text", .object([("content", .string(text))]))])]
        }
        let tools = FakeTools(terminal("tester@vm:~$ ")), planner = ScriptedPlanner([step("type", id: 0, text: "make")])
        tools.window.app = "org.gnome.Ptyxis.desktop"
        tools.onAct = { tools, tool in if tool == "press_key" { tools.tree = terminal("tester@vm:~$ make\nworking\n\(last)\n\n") } }
        var before = Conversation()
        before.terminals = [1]
        _ = run(planner, tools, picks: nil, after: before)
        #expect(tools.acted.contains("press_key") && planner.prompts.last?.contains("no new prompt yet") == runs)
    }

    @Test("After waiting for a command the planner hears that it is through")
    func waitsForCommand() {
        func terminal(_ text: String) -> [JSONValue] {
            guard case .object(let fields) = control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil) else { return [] }
            return [.object(fields + [("text", .object([("content", .string(text))]))])]
        }
        let tools = FakeTools(terminal("tester@vm:~$ ")), planner = ScriptedPlanner([step("type", id: 0, text: "make"), step("wait")])
        tools.window.app = "org.gnome.Ptyxis.desktop"
        tools.onAct = { tools, tool in if tool == "press_key" { tools.tree = terminal("tester@vm:~$ make\nworking") } }
        planner.onPlan = { if $0 == 2 { tools.onRead = { tools, _ in tools.tree = terminal("tester@vm:~$ make\nworking\nready\ntester@vm:~$ ") } } }
        var before = Conversation()
        before.terminals = [1]
        _ = run(planner, tools, picks: nil, after: before)
        #expect(planner.prompts[1].contains("no new prompt yet") && planner.prompts[2].contains("waited -> the command is through"))
    }

    @Test("A long command goes to the shell in a file, but only when the shell waits for one", arguments: [
        ("tester@vm:~$ ", String(repeating: "echo word\n", count: 40), true), ("tester@vm:~$ ", "echo £5", true),
        ("tester@vm:~$ ", "ls", false), (">>> ", String(repeating: "print(1)\n", count: 40), false),
    ])
    func longCommands(line: String, command: String, isFile: Bool) throws {
        guard case .object(let fields) = control(1, "terminal", "Terminal", states: ["focused", "focusable", "multi-line"], action: nil) else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("skyfall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tools = FakeTools([.object(fields + [("text", .object([("content", .string(line))]))])])
        tools.window.app = "org.gnome.Ptyxis.desktop"
        let desktop = LinuxDesktop(tools: tools, reader: tools, apps: [], keyboard: true, launch: { _ in })
        desktop.scriptFolder = folder
        let typed = try desktop.typeCommand(command, on: desktop.read(), allowKeyboard: true)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(files.count == (isFile ? 1 : 0) && typed == (files.first.map { ". \($0.path)" } ?? command))
        if let file = files.first { #expect(try String(contentsOf: file, encoding: .utf8) == command + "\n") }
        try FileManager.default.removeItem(at: folder)
    }

    @Test("A window that does not answer is waited for, but not forever", arguments: [true, false])
    func unanswered(comesBack: Bool) {
        let tools = FakeTools(shop)
        var asked = 0
        tools.dialogs = {
            asked += 1
            if asked > 20, comesBack { return [] }
            throw SkyfallError("I can't read this window: \(ScreenReader.unanswered)")
        }
        let result = run(ScriptedPlanner([]), tools, picks: nil, configure: { ($0.settle, $0.answerLimit) = (0.01, comesBack ? 5 : 0.3) })
        #expect((result == .answered("all done")) == comesBack && asked > 20)
    }

    /// A field that takes keys only, as in Chrome.
    private static func byKeys(_ name: String, _ states: [String] = [], holds: String = "") -> JSONValue {
        guard case .object(let fields) = control(1, "entry", name, states: ["editable", "focusable"] + states, action: nil) else { return .null }
        return .object(fields + [("keys_only", .bool(true)), ("text", .object([("content", .string(holds))]))])
    }

    @Test("A line break in a message never sends it: Shift+Enter in a text, a question in a field of one line")
    func lineBreaks() {
        func typed(_ text: String, _ kind: String, _ states: [String], holds: String = "") -> (keys: [String], asked: Int) {
            let tools = FakeTools([Self.byKeys("Message", states, holds: holds)]), person = Person()
            tools.window.app = "com.discordapp.Discord.desktop"
            _ = run(ScriptedPlanner([step(kind, id: 0, text: text)]), tools, picks: nil, person: person)
            return (tools.calls.compactMap { $0.arguments.get("key")?.stringValue ?? ($0.tool == "type_text" ? $0.arguments.get("text")?.stringValue : nil) }, person.asked.count)
        }
        let two = typed("Hi\nsee\tyou", "type", ["multi-line"])
        #expect(two.keys == ["Ctrl+End", "Hi", "Shift+Enter", "see    you"] && two.asked == 0)
        #expect(typed("\nmore", "add", ["multi-line"], holds: "draft").keys == ["Ctrl+End", "Shift+Enter", "more"])
        let line = typed("Hi\nthere", "type", [])
        #expect(line.keys.isEmpty && line.asked == 1)
    }

    @Test("A yes is for one window: the same step in another one asks again")
    func yesPerWindow() {
        let tools = FakeTools(shop), person = Person(), delete = step("click", id: 3, target: "Delete account")
        person.answer = true
        // It changes while the person answers, so that the first try is not taken.
        person.onAsk = { [unowned person] in if person.asked.count == 1 { tools.window = (2, 999_999, "org.example.Shop.desktop", "Another shop") } }
        _ = run(ScriptedPlanner([delete, delete]), tools, picks: "Delete account", person: person)
        #expect(person.asked.count == 2 && tools.acted.filter { $0 == "perform_action" }.count == 1)
    }

    @Test("Enter on a button without a name asks, as a click on it does")
    func namelessByKey() {
        for (name, asks) in [("", true), ("Catalogue", false)] {
            let tools = FakeTools([control(1, "button", name, states: ["focusable", "focused"])]), person = Person()
            _ = run(ScriptedPlanner([step("press", text: "Enter")]), tools, picks: nil, person: person)
            #expect(person.asked.count == (asks ? 1 : 0) && tools.acted.isEmpty == asks)
        }
    }

    @Test("Words that would be a command are only words outside a terminal")
    func harmlessWords() {
        let tools = FakeTools(shop)
        #expect(run(ScriptedPlanner([step("type", id: 2, text: "what does sudo mean, and dd if=x")]), tools, picks: nil) == .answered("all done"))
        #expect(tools.acted == ["set_value"])
    }

    @Test("With two windows of its terminal behind another app, the person is still at this desktop")
    func severalTerminals() {
        let tools = FakeTools([])
        let desktop = LinuxDesktop(tools: tools, reader: tools, apps: [])
        desktop.findOwnWindow(ancestors: [77])
        #expect(!desktop.isStartedHere)
        tools.others = [(id: 8, pid: 77, app: "org.example.Shell.desktop"), (id: 9, pid: 77, app: "org.example.Shell.desktop")]
        desktop.findOwnWindow(ancestors: [77])
        #expect(desktop.isStartedHere)
    }

    @Test("Under tmux the terminal in front at the start is its own")
    func multiplexer() {
        for (app, hidden, isOwn) in [("org.gnome.Ptyxis.desktop", true, true), ("org.gnome.Ptyxis.desktop", false, false), ("org.example.Shop.desktop", true, false)] {
            let tools = FakeTools([])
            tools.window.app = app
            let desktop = LinuxDesktop(tools: tools, reader: tools, apps: [])
            desktop.findOwnWindow(ancestors: [5], hidden: hidden)
            #expect(desktop.isStartedHere == isOwn)
        }
    }

    @Test("A page that says it is loading for ever is not waited for once it holds still")
    func foreverLoading() {
        let tools = FakeTools(shop + [control(9, "document web", "Page", states: ["busy"], action: nil)])
        tools.onAct = { tools, _ in tools.tree[0] = control(1, "button", "Changed") }
        let started = Date()
        _ = run(ScriptedPlanner([step("click", id: 1, target: "Wish list")]), tools, picks: "Wish list", configure: { ($0.settle, $0.settleLimit) = (0.1, 6) })
        let took = Date().timeIntervalSince(started)
        #expect(tools.acted == ["perform_action"] && took > 1.4 && took < 4)
    }

    @Test("Adding goes to the end; writing over a longer text asks first")
    func longerText() {
        guard case .object(let fields) = control(1, "text box", "Note", states: ["editable", "multi-line"], action: nil) else { return }
        let note = [JSONValue.object(fields + [("text", .object([("content", .string("milk"))]))])]
        let adding = FakeTools(note), person = Person()
        _ = run(ScriptedPlanner([step("add", id: 0, text: "\neggs")]), adding, picks: nil, person: person)
        #expect(adding.ends == ["ref-1"] && adding.acted == ["type_text"] && person.asked.isEmpty)
        let replacing = FakeTools(note)
        _ = run(ScriptedPlanner([step("type", id: 0, text: "eggs")]), replacing, picks: nil, person: person)
        #expect(replacing.acted.isEmpty && person.asked.count == 1)
        // The same text and more loses nothing.
        let longer = FakeTools(note)
        _ = run(ScriptedPlanner([step("type", id: 0, text: "milk\neggs")]), longer, picks: nil, person: person)
        #expect(longer.acted == ["set_value"] && person.asked.count == 1)
    }

    @Test("Enter after typing goes to that field")
    func submits() {
        let tools = FakeTools(shop)
        #expect(run(ScriptedPlanner([step("type", id: 2, text: "red shoes", submit: true)]), tools, picks: nil) == .answered("all done"))
        #expect(tools.acted == ["set_value", "press_key"] && tools.focused == ["ref-3"])
    }

    @Test("Rows tell twins apart; without one there is no click")
    func rows() throws {
        let list = [control(1, "list item", "Red shoes", action: nil), control(2, "button", "Add", parent: 1),
                    control(3, "list item", "Blue shoes", action: nil), control(4, "button", "Add", parent: 3)]
        let elements = Roles.elements(list)
        #expect(elements.filter { $0.label == "Add" }.map { $0.node?.row } == ["Red shoes", "Blue shoes"])
        let tools = FakeTools([control(1, "button", "Add"), control(2, "button", "Add")])
        #expect(isStopped(run(ScriptedPlanner([String](repeating: step("click", id: 0, target: "Add"), count: 9)), tools, picks: "Add")))
        #expect(tools.acted.isEmpty)
    }

    @Test("Twins outside a list are told apart by what is around them")
    func surroundings() {
        let cards = [
            control(1, "generic", "", action: nil),
            control(2, "generic", "", parent: 1, action: nil), control(3, "heading", "Basic plan", parent: 2, action: nil),
            control(4, "generic", "", parent: 2, action: nil), control(5, "button", "Choose", parent: 4),
            control(6, "generic", "", parent: 1, action: nil), control(7, "heading", "Pro plan", parent: 6, action: nil),
            control(8, "button", "Choose", parent: 6),
        ]
        #expect(Roles.elements(cards).filter { $0.label == "Choose" }.map { $0.node?.row } == ["Basic plan", "Pro plan"])
    }

    @Test("Twins without a block of their own are told apart by their line, unless they share it")
    func sameLine() {
        func at(_ node: JSONValue, _ x: Double, _ y: Double) -> JSONValue {
            guard case .object(let fields) = node else { return node }
            return .object(fields.filter { $0.0 != "bounds" } + [("bounds", .object([
                ("x", .number(x)), ("y", .number(y)), ("width", .number(50)), ("height", .number(20)),
            ]))])
        }
        let table = [
            at(control(1, "label", "Kestrel", action: nil), 0, 100), at(control(2, "link", "Dispute"), 200, 101),
            at(control(3, "label", "Papaya", action: nil), 0, 140), at(control(4, "link", "Dispute"), 200, 141),
        ]
        #expect(Roles.elements(table).filter { $0.label == "Dispute" }.map { $0.node?.row } == ["Kestrel", "Papaya"])
        let shared = [at(control(1, "label", "Kestrel", action: nil), 0, 100), at(control(2, "link", "Go"), 90, 100), at(control(3, "link", "Go"), 200, 100)]
        #expect(Roles.elements(shared).filter { $0.label == "Go" }.allSatisfy { $0.node?.row == nil })
    }

    @Test("What is scrolled away in a page is read; hidden parts of an app are not")
    func scrolledAway() {
        func hidden(_ node: JSONValue) -> JSONValue {
            guard case .object(let fields) = node else { return node }
            return .object(fields.map { $0.0 == "states" ? ("states", .array([.string("visible"), .string("sensitive")])) : $0 })
        }
        let tree = [
            hidden(control(1, "button", "Other tab")), control(2, "document web", "Results", action: nil),
            hidden(control(3, "list", "", parent: 2, action: nil)), control(4, "link", "Motor", parent: 3),
            hidden(control(5, "link", "Battery", parent: 3)),
        ]
        #expect(Roles.elements(tree).map(\.label) == ["Motor", "Battery"])
    }

    @Test("The list says each thing once: a row above its controls, no layout that repeats them, but all it adds")
    func listSaysOnce() {
        func said(_ controls: [JSONValue]) -> [String] {
            PlannerPrompt.describe(Screen(windowId: 1, pid: 1, appId: "", appName: "", title: "", elements: Roles.elements(controls)))
                .split(separator: "\n").map(String.init)
        }
        #expect(said([
            control(1, "table row", "Lamp Buy", action: nil), control(2, "link", "Lamp", parent: 1), control(3, "button", "Buy", parent: 1),
            control(4, "table row", "Vase 87 points Buy", action: nil), control(5, "button", "Buy", parent: 4),
        ]) == ["  in \"Lamp Buy\":", "    [1] link \"Lamp\"", "    [2] button \"Buy\"",
               "[4] button \"Buy\" in \"Vase 87 points Buy\""])
        #expect(said([control(1, "table row", "Vase 87 points", action: nil), control(2, "link", "Vase", ref: "x")]) == ["    Vase 87 points", "[1] link \"Vase\""])
        #expect(said([control(1, "list item", "Lamp"), control(2, "link", "Look", parent: 1), control(3, "button", "Buy", parent: 1)])
            == ["[0] row \"Lamp\"", "    [1] link \"Look\"", "    [2] button \"Buy\""])
        // A row that is switched off is something else than layout.
        guard case .object(var off) = control(1, "table row", "Wi-Fi", action: nil) else { return }
        off.removeAll { $0.0 == "states" }
        #expect(said([.object(off + [("states", .array([.string("showing")]))])]) == ["    row \"Wi-Fi\" (unavailable)"])
    }

    @Test("A name it saw only in part is questioned once, with what was there")
    func madeUpNames() {
        var names = Names()
        ["HB-1054 Ada Park Delayed", "Ben Okafor", "The Verge", "all the news", "Ada Park, Floor 4"].forEach { names.learn($0) }
        #expect(names.mixedUp(in: "Ada Kim has the most: $1,898.")?.said == "Ada Kim")
        #expect(names.mixedUp(in: "Ada Kim")?.seen == ["Ada Park"])
        for fine in ["Ada Park has the most", "The Arc browser", "Ben. Then Ada, Karl", "Karl Berg is new", "Ada (Floor 4)", "ada kim", "'Ada Park'", "Ada Park's desk"] {
            #expect(names.mixedUp(in: fine) == nil, "\(fine)")
        }
        names.learn("Thanks, Karl")
        #expect(names.mixedUp(in: "Dear Karl Weber,")?.said == "Karl Weber" && names.mixedUp(in: "Dear Karl, Thanks") == nil)
        let tools = FakeTools([control(1, "button", "Ada Park"), control(2, "text box", "To", states: ["editable"], action: nil)])
        let planner = ScriptedPlanner([
            step("type", id: 1, text: "Ada Kim"), step("type", id: 1, text: "Ada Park"), step("done", text: "Wrote to Ada Lee"), step("done", text: "Wrote to Ada Lee"),
        ])
        #expect(run(planner, tools, picks: nil) == .answered("Wrote to Ada Lee"))
        #expect(tools.acted == ["set_value"] && planner.prompts[1].contains("\"Ada Park\" was") && planner.prompts.count == 4)
    }

    @Test("A long page is cut around what is in view")
    func longPage() {
        let nodes = (0..<900).map { index -> JSONValue in
            guard case .object(let fields) = control(index + 2, "link", "Item \(index)", parent: 1) else { return .null }
            let states: [JSONValue] = (400..<410).contains(index) ? [.string("showing"), .string("sensitive")] : [.string("visible"), .string("sensitive")]
            return .object(fields.map { $0.0 == "states" ? ("states", .array(states)) : $0 })
        }
        let elements = Roles.elements([control(1, "document web", "Page", action: nil)] + nodes)
        let text = PlannerPrompt.describe(Screen(windowId: 1, pid: 1, appId: "", appName: "", title: "", elements: elements))
        #expect(text.contains("\"Item 405\"") && text.contains("\"Item 500\"") && !text.contains("\"Item 899\""))
        #expect(text.split(separator: "\n").count == PlannerPrompt.maxLines + 2 && text.contains("[405]"))
    }

    @Test("Going back and forth between two screens ends, and the planner hears of it")
    func backAndForth() {
        let tools = FakeTools(shop)
        let other = [control(1, "button", "Back")]
        let model = PickingModel("Catalogue")
        tools.onAct = { tools, _ in
            tools.tree = tools.tree.count == 1 ? shop : other
            model.label = tools.tree.count == 1 ? "Back" : "Catalogue"
        }
        let there = step("click", id: 0, target: "Catalogue"), back = step("click", id: 0, target: "Back")
        let planner = ScriptedPlanner([there, back, there, back] + [String](repeating: there, count: 9))
        #expect(isStopped(run(planner, tools, picks: nil, model: model)))
        #expect(tools.acted.count == 4)
        #expect(planner.prompts[5].contains("came back to it") && planner.thinking[5] > 0)
    }

    @Test("Its replies and full reasoning stay in the conversation, old screens do not")
    func conversation() {
        let planner = ScriptedPlanner([step("click", id: 0, target: "Catalogue"), step("click", id: 99, target: "x")])
        _ = run(planner, FakeTools(shop), picks: "Catalogue", goal: "see the catalogue")
        #expect(planner.past.map(\.reasoning) == ["reason 1", "reason 2"])
        #expect(planner.past[0].user.contains("see the catalogue") && planner.past[1].user.contains("1. click Catalogue"))
        #expect(planner.past.allSatisfy { !$0.user.contains("Wish list") } && planner.prompts[2].contains("Wish list"))
        var long = [OpenAIModel.Turn](repeating: .init(user: "u", reply: "r", reasoning: String(repeating: "x", count: 11_000)), count: 30)
        PlannerPrompt.trim(&long)
        #expect(long.filter { $0.reasoning.isEmpty }.count == 10 && long.allSatisfy { $0.reply == "r" })
    }

    @Test("Done without an answer goes back to the planner")
    func emptyAnswer() {
        let planner = ScriptedPlanner([step("done")])
        #expect(run(planner, FakeTools(shop), picks: nil) == .answered("all done"))
        #expect(planner.prompts[1].contains("needs the answer"))
    }

    @Test("An open menu is not offered beside its items")
    func openMenu() {
        let menu = [control(1, "menu", "High"), control(2, "menu item", "Low", parent: 1), control(3, "menu item", "High", parent: 1)]
        #expect(Roles.elements(menu).map(\.label) == ["Low", "High"])
        #expect(Roles.elements([control(1, "menu", "File")]).map(\.label) == ["File"])
    }

    @Test("A control without a name is called by the text inside it")
    func nameFromContent() {
        let menu = [
            control(1, "menu", ""), control(2, "menu item", "", parent: 1),
            control(3, "label", "Rename…", parent: 2, action: nil), control(4, "label", "F2", parent: 2, action: nil),
        ]
        #expect(Roles.elements(menu).map(\.label) == ["Rename…, F2"])
    }

    @Test("Rows without an action take the pointer, and only with --keyboard")
    func pointerClicks() {
        let list = [control(1, "list item", "Bluetooth", states: ["focusable"], action: nil)]
        #expect(!Roles.elements(list)[0].enabled && Roles.elements(list, keyboard: true)[0].enabled)
        func clicked(_ kind: String, at spots: Spot?...) -> FakeTools {
            let tools = FakeTools(list)
            tools.spots = spots
            _ = run(ScriptedPlanner([step(kind, id: 0, target: "Bluetooth")]), tools, picks: "Bluetooth")
            return tools
        }
        let call = clicked("click", at: Spot(x: 5, y: 5)).calls.last { $0.tool == "click" }?.arguments
        #expect(call?.get("x")?.intValue == 105 && call?.get("y")?.intValue == 55)
        #expect(clicked("double_click", at: Spot(x: 5, y: 5)).calls.last { $0.tool == "click" }?.arguments.get("click_count")?.intValue == 2)
        // An app that counts the shadow around its window of 800 x 600.
        let shadowed = clicked("click", at: Spot(x: 17, y: 17, frame: (824, 625))).calls.last { $0.tool == "click" }?.arguments
        #expect(shadowed?.get("x")?.intValue == 105 && shadowed?.get("y")?.intValue == 55)
        // Scrolled away: its pane is scrolled first.
        #expect(clicked("click", at: Spot(x: 9, y: 9, scroll: "down"), Spot(x: 5, y: 5)).acted == ["scroll", "click"])
        // Nowhere, or beyond the window's edge.
        #expect(clicked("click", at: nil).acted.isEmpty)
        #expect(clicked("click", at: Spot(x: 5, y: 9999)).acted.isEmpty)
    }

    @Test("It thinks only after something went wrong")
    func thinksWhenStuck() {
        let planner = ScriptedPlanner([step("click", id: 99, target: "x"), step("click", id: 0, target: "Catalogue")])
        _ = run(planner, FakeTools(shop), picks: "Catalogue")
        #expect(planner.thinking[0] == 0 && planner.thinking[1] > 0)
        let eager = ScriptedPlanner([step("click", id: 0, target: "Catalogue")])
        _ = run(eager, FakeTools(shop), picks: "Catalogue", configure: { $0.thinking = 300 })
        #expect(eager.thinking[0] == 300)
    }

    @Test("A button without a name is looked at; the person is asked when it looks risky or like nothing")
    func looksAtNameless() {
        func asked(_ sees: String?) -> (acted: [String], asked: [String]) {
            let tools = FakeTools([control(1, "button", "", states: ["focusable"])]), person = Person()
            let planner = ScriptedPlanner([step("click", id: 0, target: "unnamed button")])
            planner.sees = sees
            _ = run(planner, tools, picks: "unnamed button", person: person, configure: { $0.sight = .needed })
            return (tools.acted, person.asked)
        }
        #expect(asked("Open the main menu").asked.isEmpty)
        #expect(asked("Open the main menu").acted == ["perform_action"])
        #expect(asked("Send the message").acted.isEmpty)
        #expect(asked("Send the message").asked.first?.contains("Send the message") == true)
        #expect(asked("Sends the message").acted.isEmpty && asked("Publishes the post").acted.isEmpty)
        #expect(asked("unknown").asked.count == 1 && asked(nil).asked.count == 1)
    }

    @Test("A careful run thinks hard at the start and checks once before it is done")
    func careful() {
        let planner = ScriptedPlanner([
            step("click", id: 0, target: "Catalogue"), step("done", text: "one"), step("click", id: 0, target: "Catalogue"), step("done", text: "two"),
        ])
        #expect(run(planner, FakeTools(shop), picks: "Catalogue", configure: { $0.careful = true }) == .answered("two"))
        #expect(planner.thinking.map { $0 > OpenAIModel.quickThinking } == [true, false, true, false])
        #expect(planner.prompts[2].contains("You want to finish with: \"one\""))
        let plain = ScriptedPlanner([step("click", id: 0, target: "Catalogue"), step("done", text: "one")])
        #expect(run(plain, FakeTools(shop), picks: "Catalogue") == .answered("one"))
    }

    @Test("A nameless button asks first, a nameless list just opens, a nameless slider is set by value")
    func nameless() {
        let person = Person()
        let button = FakeTools([control(1, "button", "", states: ["focusable"])])
        _ = run(ScriptedPlanner([step("click", id: 0, target: "unnamed button")]), button, picks: "unnamed button", person: person)
        #expect(button.acted.isEmpty && person.asked.count == 1)
        let list = FakeTools([control(1, "combo box", "", states: ["focusable"])])
        _ = run(ScriptedPlanner([step("click", id: 0, target: "unnamed combo box")]), list, picks: "unnamed combo box", person: person)
        #expect(list.acted == ["perform_action"] && person.asked.count == 1)
        let slider = FakeTools([control(1, "slider", "", states: ["focusable"], action: nil)])
        _ = run(ScriptedPlanner([step("type", id: 0, text: "1.25"), step("type", id: 0, text: "big")]), slider, picks: nil, person: person)
        #expect(slider.acted == ["set_value"])
    }

    @Test("With terminals switched off nothing at all is done in one, however it got there")
    func inTerminal() {
        let tools = FakeTools([control(1, "button", "New Tab")]), person = Person()
        tools.window.app = "org.gnome.Ptyxis.desktop"
        person.answer = true
        for proposal in [step("click", id: 0, target: "New Tab"), step("look", target: "the prompt"), step("scroll", text: "down")] {
            _ = run(ScriptedPlanner([proposal]), tools, picks: "New Tab", person: person, configure: { $0.terminal = false })
        }
        #expect(tools.acted.isEmpty && person.asked.isEmpty)
    }

    @Test func combos() {
        for keys in ["Ctrl+Alt+T", "Alt+F2", "Alt+Tab", "Ctrl+Alt+Delete"] { #expect(linuxCombo(keys) == nil) }
        #expect(linuxCombo("Ctrl+Shift+T")?.keys == "shift+ctrl+t")
        #expect(linuxCombo("Enter")?.key == "return" && linuxCombo("F5")?.key == "f5" && linuxCombo("Ctrl++")?.key == "+")
        for name in ["Page Down", "Page_Down", "PageDown", "PgDn", "page-down"] { #expect(linuxCombo("Ctrl+\(name)").map(linuxKeys) == "Ctrl+Page_Down") }
        #expect(linuxCombo("Ctrl+-")?.key == "-")
        #expect(linuxCombo("Super+L") == nil && linuxCombo("Ctrl") == nil && linuxCombo("") == nil && linuxCombo("hello") == nil)
    }

    @Test("What the person says while it thinks counts at once, and the step it was about to take does not")
    func interrupted() {
        let tools = FakeTools(shop), inbox = Inbox()
        let planner = ScriptedPlanner([step("click", id: 0, target: "Catalogue"), step("click", id: 1, target: "Wish list")])
        planner.onPlan = { if $0 == 1 { inbox.say("no, the wish list") } }
        #expect(run(planner, tools, picks: "Wish list", inbox: inbox) == .answered("all done"))
        #expect(tools.acted.count == 1)
        #expect(planner.prompts[1].contains("no, the wish list") && planner.prompts[1].contains("do the thing"))
        #expect(planner.past.count == 1 || planner.past.count == 2)
    }

    @Test("A model call that was cut off by the person does not end the run")
    func cutOff() {
        let inbox = Inbox(), planner = ScriptedPlanner([])
        planner.onPlan = { if $0 == 1 { inbox.say("wait"); throw SkyfallError("cancelled") } }
        #expect(run(planner, FakeTools(shop), picks: nil, inbox: inbox) == .answered("all done"))
        planner.onPlan = { _ in throw SkyfallError("the server is gone") }
        #expect(isStopped(run(planner, FakeTools(shop), picks: nil)))
    }

    @Test("A no with other words goes on with those")
    func noButInstead() {
        let tools = FakeTools(shop), inbox = Inbox(), person = Person()
        person.onAsk = { inbox.say("the catalogue instead") }
        let planner = ScriptedPlanner([step("click", id: 3, target: "Delete account"), step("click", id: 0, target: "Catalogue")])
        #expect(run(planner, tools, picks: nil, person: person, configure: { $0.checksEveryClick = false }, model: PickingModel("Delete account"), inbox: inbox) == .answered("all done"))
        #expect(planner.prompts[1].contains("the catalogue instead") && planner.prompts[1].contains("did not agree"))
        #expect(tools.acted.count == 1)
    }

    @Test("The next request knows what went before, also after a stop")
    func followsUp() {
        var kept = Conversation()
        _ = run(ScriptedPlanner([step("click", id: 0, target: "Catalogue"), step("done", text: "it is 12 pounds")]), FakeTools(shop), picks: "Catalogue", remember: { kept = $0 })
        #expect(kept.past.count == 2)
        let next = ScriptedPlanner([step("ask", text: "which?")])
        #expect(run(next, FakeTools(shop), picks: nil, goal: "and the wish list?", after: kept, remember: { kept = $0 }) == .stopped("which?"))
        #expect(next.past.count == 2 && next.past[0].user.contains("do the thing") && next.past[1].reply.contains("12 pounds"))
        #expect(next.prompts[0].contains("next request: \"and the wish list?\""))
        #expect(kept.past.count == 3 && kept.news.last?.contains("which?") == true)
    }
}
