import Foundation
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
    var thinking: [Int] = []
    var onPlan: (Int) throws -> Void = { _ in }
    init(_ steps: [String]) { self.steps = steps }

    func plan(system: String, user: String, schema: JSONValue, thinking: Int) throws -> String {
        self.thinking.append(thinking)
        prompts.append(user)
        try onPlan(prompts.count)
        return steps.isEmpty ? step("done", text: "all done") : steps.removeFirst()
    }
}

private func step(_ action: String, id: Int = -1, target: String = "", text: String = "", submit: Bool = false) -> String {
    JSON.stringify(.object([
        ("thought", .string("")), ("note", .string("")), ("action", .string(action)), ("id", .int(id)),
        ("target", .string(target)), ("text", .string(text)), ("submit", .bool(submit)),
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
    person: Person = Person(), configure: (inout AgentOptions) -> Void = { _ in }, model: PickingModel? = nil
) -> Outcome {
    var options = AgentOptions()
    options.live = true
    options.keyboard = true
    options.settle = 0
    options.settleLimit = 0
    configure(&options)
    let desktop = LinuxDesktop(tools: tools, reader: tools, apps: [], keyboard: options.keyboard, launch: { _ in })
    return Agent(
        desktop: desktop, model: model ?? PickingModel(label), options: options,
        confirm: { person.asked.append($0); return person.answer }, log: { _ in }
    ).run(goal, planner: planner, answer: { _ in nil })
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

    @Test("The picker must agree, both times at 0.9, or nothing is clicked")
    func pickerDisagrees() {
        let again = [String](repeating: step("click", id: 0, target: "Catalogue"), count: 9)
        for (label, p, shuffled) in [("Wish list", 0.99, 0.99), ("Catalogue", 0.89, 0.99), ("Catalogue", 0.99, 0.89)] {
            let tools = FakeTools(shop), model = PickingModel(label)
            (model.p, model.shuffledP) = (p, shuffled)
            #expect(isStopped(run(ScriptedPlanner(again), tools, picks: nil, model: model)))
            #expect(tools.acted.isEmpty)
        }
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
        for label in ["Move to Trash", "Empty Trash…", "Delete Permanently", "Remove", "Send", "Buy now", "Pay", "Uninstall",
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
        // The last two are looked at anew instead; either way, no click.
        let changes: [(FakeTools) -> Void] = [
            { $0.dialogs = { ["dialog"] } },
            { $0.others = [(id: 9, pid: 999_998, app: "xdg-desktop-portal-gnome")] },
            { $0.window = (2, 999_998, "org.example.Other.desktop", "Other") },
            { $0.tree = Array(shop.dropFirst()) },
            { $0.tree = [control(1, "button", "Pay now")] + shop.dropFirst() },
        ]
        for (index, change) in changes.enumerated() {
            let tools = FakeTools(shop), planner = ScriptedPlanner([step("click", id: 0, target: "Catalogue")])
            planner.onPlan = { if $0 == 1 { change(tools) } }
            #expect(isStopped(run(planner, tools, picks: "Catalogue")) == (index < 3))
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

    @Test("Terminals and shell commands")
    func terminals() {
        let tools = FakeTools([control(1, "text box", "Terminal", states: ["editable", "multi-line", "focused"], action: nil)])
        tools.window.app = "org.gnome.Ptyxis.desktop"
        let person = Person()
        person.answer = true
        for proposal in [step("type", id: 0, text: "ls"), step("press", text: "Enter"), step("press", text: "l")] {
            #expect(isStopped(run(ScriptedPlanner([String](repeating: proposal, count: 9)), tools, picks: nil, person: person)))
        }
        #expect(isStopped(run(ScriptedPlanner([step("type", id: 2, text: "sudo rm -rf /")]), FakeTools(shop), picks: nil, person: person)))
        #expect(tools.acted.isEmpty)
    }

    @Test("A click by sight is always confirmed")
    func bySight() {
        let tools = FakeTools(shop), person = Person()
        _ = run(ScriptedPlanner([step("look", target: "the blue icon")]), tools, picks: nil, person: person)
        #expect(tools.acted.isEmpty)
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
    }

    @Test("A nameless button asks first, a nameless slider is set by value")
    func nameless() {
        let person = Person()
        let button = FakeTools([control(1, "button", "", states: ["focusable"])])
        _ = run(ScriptedPlanner([step("click", id: 0, target: "unnamed button")]), button, picks: "unnamed button", person: person)
        #expect(button.acted.isEmpty && person.asked.count == 1)
        let slider = FakeTools([control(1, "slider", "", states: ["focusable"], action: nil)])
        _ = run(ScriptedPlanner([step("type", id: 0, text: "1.25"), step("type", id: 0, text: "big")]), slider, picks: nil, person: person)
        #expect(slider.acted == ["set_value"])
    }

    @Test("Nothing at all is done in a terminal, however it got there")
    func inTerminal() {
        let tools = FakeTools([control(1, "button", "New Tab")]), person = Person()
        tools.window.app = "org.gnome.Ptyxis.desktop"
        person.answer = true
        for proposal in [step("click", id: 0, target: "New Tab"), step("look", target: "the prompt"), step("scroll", text: "down")] {
            _ = run(ScriptedPlanner([proposal]), tools, picks: "New Tab", person: person)
        }
        #expect(tools.acted.isEmpty && person.asked.isEmpty)
    }

    @Test func combos() {
        for keys in ["Ctrl+Alt+T", "Alt+F2", "Alt+Tab", "Ctrl+Alt+Delete"] { #expect(linuxCombo(keys) == nil) }
        #expect(linuxCombo("Ctrl+Shift+T")?.keys == "shift+ctrl+t")
        #expect(linuxCombo("Enter")?.key == "return" && linuxCombo("F5")?.key == "f5" && linuxCombo("Ctrl++")?.key == "+")
        #expect(linuxCombo("Super+L") == nil && linuxCombo("Ctrl") == nil && linuxCombo("") == nil && linuxCombo("hello") == nil)
    }
}
