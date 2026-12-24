import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// The loop: read, plan, check again, act
//
// Any doubt ends the run. Nothing is retried: after a failed action nobody
// knows whether it happened.
// ---------------------------------------------------------------------------

public struct AgentOptions: Sendable {
    /// Off: say what the next step would be and stop.
    public var live = false
    public var maxSteps = 15
    /// The picker has to agree with every click the open planner wants, not
    /// only with the risky ones.
    public var checksEveryClick = false
    /// Whether the open planner may work in terminals.
    public var terminal = true
    /// When the open planner gets a picture of the screen beside the list.
    /// `needed`: it asked, the last step went wrong, or the window says little.
    public enum Sight: String, Sendable { case never, needed, always }
    public var sight = Sight.never
    /// Tokens the open planner may think with on every step.
    public var thinking = 0
    /// The open planner thinks hard about what the goal needs before its first
    /// step, and once more, against the source, before it may call it done.
    public var careful = false
    /// Let keys go through the desktop's keyboard portal.
    public var keyboard = false
    /// How long a screen has to hold still, and how long to wait for that.
    public var settle = 0.25
    public var settleLimit = 4.0
    /// Seconds for a window that does not answer, such as one at work on a large file.
    public var answerLimit = 30.0
    /// Where files that a command names are copied to before it runs.
    public var copies: URL?

    public init() {}
}

public enum Outcome: Equatable, Sendable {
    case finished
    /// The open planner's own word that it is done, with its answer.
    case answered(String)
    /// Preview: the step that would be next.
    case preview(String)
    case stopped(String)
}

/// Live input only on the machine it was allowed on, by exact name.
public func requireLiveHost(allowed: String?, actual: String = ProcessInfo.processInfo.hostName) throws {
    guard let allowed, !allowed.isEmpty else {
        throw SkyfallError("--live needs SKYFALL_LIVE_HOST set to the name of the machine it may click and type on.")
    }
    guard allowed == actual else {
        throw SkyfallError("This machine is \(actual), not \(allowed). I won't click or type here.")
    }
}

/// "open the calculator" -> "open Calculator", which the planner takes as an
/// app. Only when the rest is exactly an app's name: "open the help page"
/// stays as it is.
func withoutArticle(_ request: String, apps: [AppRef]) -> String {
    let said = words(request)
    guard said.count >= 3, ["open", "launch", "start"].contains(said[0]), ["the", "my"].contains(said[1]) else { return request }
    var name = Array(said.dropFirst(2))
    if name.count > 1, name.last == "app" { name.removeLast() }
    let hits = apps.filter { words($0.name) == name }
    return hits.count == 1 ? "open \(hits[0].name)" : request
}

public final class Agent {
    /// No pick below this is acted on, first step or not.
    static let confidence = 0.9
    /// The one its model was calibrated to, else that.
    var cutoff: Double { model.profile.minimumConfidence > 0 ? model.profile.minimumConfidence : Self.confidence }

    let desktop: LinuxDesktop
    let model: any Model
    let options: AgentOptions
    let confirm: (String) -> Bool
    let log: (String) -> Void
    private var done: [String] = []
    private var lastField: Element?
    /// What the last command looks like in the terminal.
    var typedCommand = ""
    /// When it began: what runs since may be its own.
    let began = Commands.uptime()
    /// The last look found no window with the focus.
    private var isBare = false

    /// `confirm` asks the person about a risky step.
    public init(
        desktop: LinuxDesktop, model: any Model, options: AgentOptions,
        confirm: @escaping (String) -> Bool, log: @escaping (String) -> Void
    ) {
        (self.desktop, self.model, self.options, self.confirm, self.log) = (desktop, model, options, confirm, log)
    }

    public func run(_ request: String) -> Outcome {
        let goal = withoutArticle(request, apps: desktop.apps())
        do {
            var screen = try desktop.read()
            var steps = 0
            while true {
                let planned = try planNextStep(
                    goal: goal, done: done, elements: screen.elements, appName: screen.appName,
                    model: model, threshold: cutoff
                )
                if let p = planned.p, p < cutoff, !isEnd(planned.step) {
                    return .stopped("I'm not sure enough about the next step.")
                }
                let action: PlannedAction
                switch planned.step {
                case .complete: return .finished
                case .stuck:
                    return .stopped("I can't tell what comes next." + (done.isEmpty ? "" : " Check whether it is finished."))
                case .ask(let question): return .stopped(question)
                case .scroll: return .stopped("I would have to scroll, which I can't do here.")
                case .click(let element): action = .click(element: element, x: element.center.x, y: element.center.y)
                case .press(let combo): action = .press(combo)
                case .open(let app): action = .open(app: app)
                case .type(let text, let into):
                    if isDeniedTypedText(text) { return .stopped("I won't type that command.") }
                    guard let field = into ?? field(for: goal, on: screen) else {
                        return .stopped("I don't see one field to type in.")
                    }
                    action = .type(text: text, into: field)
                }
                let summary = summary(action)
                let risky = isRisky(action, goal: goal, screen: screen)
                let sure = planned.p.map { String(format: " (p = %.2f)", $0) } ?? ""
                guard options.live else {
                    return .preview(summary + sure + (risky ? ", after asking you" : ""))
                }
                guard steps < options.maxSteps else { return .stopped("That was \(steps) steps, the most I take.") }
                guard summary != done.last else { return .stopped("The last step changed nothing.") }
                if risky, !confirm(summary) { return .stopped("Not confirmed: \(summary)") }

                // Seconds may have passed: look again, and act only on the
                // very same control of the very same window.
                let now = try desktop.read()
                guard now.windowId == screen.windowId, now.pid == screen.pid else {
                    return .stopped("Another window came to the front.")
                }
                let current = try retarget(action, on: now)
                if !risky, isRisky(current, goal: goal, screen: now) {
                    return .stopped("The screen changed: \(summary) is risky now.")
                }
                log("\(steps + 1). \(summary)\(sure)")
                try perform(current, on: now)
                steps += 1
                done.append(summary)
                if case .open = action { screen = try settled(after: now, mayLeave: true) } else {
                    screen = try settled(after: now, mayLeave: false)
                }
                if case .press = action, lastField?.node?.inPage != true, screen.title == now.title,
                    treeFingerprint(screen.elements) == treeFingerprint(now.elements) {
                    return .stopped("I sent \(summary), but nothing changed that I can see.")
                }
            }
        } catch {
            return .stopped("\(error)")
        }
    }

    private func isEnd(_ step: NextStep) -> Bool {
        switch step {
        case .complete, .stuck, .ask: true
        default: false
        }
    }

    // MARK: Deciding

    private func isRisky(_ action: PlannedAction, goal: String, screen: Screen) -> Bool {
        if case .click(let element, _, _) = action {
            if isHighRisk(element), !requestNamesElement(task: goal, element: element) { return true }
            // Closing a window is confirmed as a shortcut, so also as a click.
            if words(element.label).first == "close" { return true }
        }
        return needsConfirmationAction(
            task: goal, action: action, frontAppName: screen.appNames, focused: screen.focusedField ?? lastTyped,
            displays: [], dialog: screen.elements.lazy.compactMap(\.dialog).first
        )
    }

    /// Return goes to the field typed into last, whatever has the focus.
    private var lastTyped: FocusedField? {
        lastField.map { FocusedField(role: $0.role, label: $0.label, inPage: $0.node?.inPage == true) }
    }

    /// Where text goes when the request names no field.
    private func field(for goal: String, on screen: Screen) -> Element? {
        if screen.focused?.node?.isSecure == true { return nil }
        let fields = screen.elements.filter { $0.enabled && isTextField($0.role) }
        let searches = !Set(words(goal)).isDisjoint(with: ["search", "find", "look"])
        if searches, let search = searchFieldTarget(fields) { return search }
        if let focused = screen.focused, isTextField(focused.role), focused.enabled { return focused }
        if let last = lastField, let same = fields.first(where: { $0.node?.ref == last.node?.ref }) { return same }
        return fields.count == 1 ? fields[0] : nil
    }

    /// The same action on the control as it is now. The identical object must
    /// still be there with the same role, name and state.
    func retarget(_ action: PlannedAction, on screen: Screen) throws -> PlannedAction {
        guard let target = action.targetElement else { return action }
        let same = screen.elements.filter {
            $0.node?.ref == target.node?.ref && $0.role == target.role && $0.label == target.label && $0.on == target.on
        }
        guard same.count == 1, same[0].enabled else {
            throw SkyfallError(same.count > 1 ? "\(target.label) is there more than once." : "\(target.label) is gone.")
        }
        var element = same[0]
        element.context = target.context
        return action.retargeted(to: element)
    }

    // MARK: Acting

    private func perform(_ action: PlannedAction, on screen: Screen) throws {
        switch action {
        case .click(let element, _, _):
            // Text goes to a field by name, so there is nothing to click.
            if isTextField(element.role) { lastField = element } else { try desktop.click(element, on: screen) }
        case .type(let text, .some(let element)):
            guard !isTerminalApp(screen.appNames) || element.role != "AXTextArea" else {
                throw SkyfallError("I don't type into terminals.")
            }
            try desktop.type(text, into: element, on: screen)
            lastField = element
        case .press(let combo):
            if combo.modifiers.isEmpty, combo.key == "return", let last = lastField,
                let field = screen.elements.first(where: { $0.node?.ref == last.node?.ref }) {
                // Browsers accept a field's "activate" and do nothing.
                if field.node?.inPage == true {
                    guard let button = searchButton(on: screen), searchFieldTarget([field]) != nil else {
                        throw SkyfallError("I typed it, but can't press Return in a web page. Submit it yourself.")
                    }
                    try desktop.click(button, on: screen)
                } else {
                    try desktop.submit(field, on: screen)
                }
            } else {
                guard screen.focused?.node?.isSecure != true else { throw SkyfallError("Type passwords yourself.") }
                try desktop.press(combo, on: screen, allowKeyboard: options.keyboard)
            }
        case .open(let app):
            try desktop.open(app)
            lastField = nil
        default:
            throw SkyfallError("I can't do that here.")
        }
    }

    /// The page's one button that runs a search.
    private func searchButton(on screen: Screen) -> Element? {
        let buttons = screen.elements.filter {
            $0.enabled && $0.role == "AXButton" && $0.node?.inPage == true
                && [["search"], ["go"], ["find"]].contains(words($0.label))
        }
        return buttons.count == 1 ? buttons[0] : nil
    }

    /// The history form `planNextStep` reads.
    func summary(_ action: PlannedAction) -> String {
        switch action {
        case .click(let element, _, _):
            return "click \(element.label)" + (element.context.map { " (\($0))" } ?? "") + switchNote(element)
        case .type(let text, let into): return "type \"\(text)\"" + (into.map { " into \($0.label)" } ?? "")
        case .press(let combo): return "press \(combo.keys)"
        case .open(let app): return "open \(app.name)"
        case .scroll(let direction, _, _): return "scroll \(direction.rawValue)"
        case .clickPoint(let x, let y, let target): return "click on \(target) by sight, at \(Int(x)), \(Int(y))"
        default: return "\(action)"
        }
    }

    /// The screen, with patience for a window that is just closing or loading.
    /// Prompts are never waited out.
    func look() throws -> Screen {
        let began = Date()
        var tries = 0, isStuck = false
        while tries < 8 {
            do {
                let screen = try desktop.read()
                isBare = false
                return screen
            } catch let stop as HardStop { throw stop } catch {
                if "\(error)".contains(ScreenReader.unanswered), Date().timeIntervalSince(began) < options.answerLimit {
                    if !isStuck { log("   a window does not answer, waiting for it") }
                    isStuck = true
                } else { tries += 1 }
                // Nothing can come to the front of an empty desktop by itself.
                if desktop.isEmpty { break }
                // The windows there are may be on another workspace. When one closes, the next has the focus at once.
                if error is NoWindow, isBare || tries >= 3 { break }
                Thread.sleep(forTimeInterval: options.settle)
            }
        }
        do { return try desktop.read() } catch let stop as HardStop { throw stop } catch {
            do {
                let screen = try desktop.readEmpty()
                isBare = true
                return screen
            } catch let stop as HardStop { throw stop } catch _ { throw error }
        }
    }

    /// To be called before a request, if there is time: browsers fill in their tree only once somebody asks for it.
    /// Once and without patience, since the request may come at any moment, and be for another desktop.
    public func lookEarly() {
        let began = Date()
        desktop.early = (try? desktop.read()).map { ($0, began) }
    }

    /// How long "loading" counts when nothing on the screen changes any more.
    static let loadingLimit = 1.5

    /// How long it waits for something to show an effect. For keys, too: 1.2 s made the model believe that they had none.
    static let patience = 2.5

    /// The screen once it holds still. Only opening an app may change which
    /// app is in front.
    func settled(after before: Screen?, mayLeave: Bool, isStart: Bool = false) throws -> Screen {
        let deadline = Date().addingTimeInterval(options.settleLimit)
        let patience = Date().addingTimeInterval(min(Self.patience, options.settleLimit))
        // Many a page says it is loading for as long as it is open.
        let loading = Date().addingTimeInterval(min(Self.loadingLimit, options.settleLimit))
        // What was there before the first step stands still already: look at once, and again to be sure.
        var last: Screen?, looked = isStart ? .distantPast : Date()
        if isStart, let early = desktop.early { (last, looked) = (early.screen, early.at) }
        desktop.early = nil
        while true {
            // A look at a large page takes longer than that by itself.
            Thread.sleep(forTimeInterval: max(0, options.settle - Date().timeIntervalSince(looked)))
            looked = Date()
            let next = try mayLeave ? look() : desktop.read()
            if !mayLeave, let before, next.pid != before.pid {
                throw SkyfallError("Another app came to the front.")
            }
            // Nothing to see yet may only mean that it takes a moment.
            let isEmpty = next.windowId == 0
            let waiting = next.busy && Date() < loading
                || next.elements.isEmpty && !(isEmpty && before == nil) && Date() < patience
                || before?.content == next.content && Date() < patience
                // The first app on an empty desktop shows nothing until it is there.
                || isEmpty && before?.windowId == 0 && Date() < patience.addingTimeInterval(2.5)
            if let last, last.windowId == next.windowId,
                !waiting && last.state == next.state || Date() > deadline {
                return next
            }
            last = next
        }
    }
}
