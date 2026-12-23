import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// The loop around the open planner
//
// What it proposes is a wish. A click has to be found again by the picker,
// twice, at 0.9; risky steps go to the person; and the screen is read again
// right before anything happens.
//
// A step that fails does not end the run. The screen is read anew, the
// planner hears what went wrong and picks its next step; the failed one is
// not sent again while the screen is as it was. What does end a run: prompts,
// a lost model, the person's no, and too many failures.
// ---------------------------------------------------------------------------

extension Agent {
    /// How many proposals in a row may fail their check before it stops.
    static let maxRejected = 4
    /// How many steps in one run may fail while being carried out.
    static let maxFailed = 8
    /// Tokens to think with after a step went wrong, a few seconds' worth.
    static let thinking = 600

    /// `answer` gets the person's reply to a question; nil when nobody is
    /// there.
    public func run(_ goal: String, planner: any PlannerModel, answer: (String) -> String?) -> Outcome {
        do {
            let apps = desktop.apps().filter { !isTerminalApp($0.name) && !isTerminalApp($0.bundleId) }
            // Browsers fill in their tree only once somebody asks for it.
            var screen = try settled(after: nil, mayLeave: true)
            var history: [String] = [], notes: [String] = []
            var stumbled = false
            var steps = 0, rejected = 0, failed = 0
            /// Steps that did nothing on the screen as it still is.
            var futile: Set<String> = []
            /// Steps that failed on the way and may have happened all the same.
            var unclear: Set<String> = []
            /// Apps this run opened. One of them may come up late.
            var opened: Set<String> = []
            /// The step is not taken; the planner hears why.
            func reject(_ reason: String) -> Bool {
                history.append("NOT DONE: \(reason)")
                log("   not done: \(reason)")
                rejected += 1
                return rejected <= Self.maxRejected
            }
            while true {
                guard steps < options.maxSteps else { return .stopped("That was \(steps) steps, the most I take.") }
                let reply = try planner.plan(
                    system: PlannerPrompt.system,
                    user: PlannerPrompt.user(
                        goal: goal, history: history, notes: notes, screen: screen,
                        windows: try desktop.windowTitles(), apps: apps.map(\.name)
                    ), schema: Proposal.schema,
                    // Quick while all goes well; it thinks once something did not.
                    thinking: rejected > 0 || stumbled ? Self.thinking : 0
                )
                stumbled = false
                guard let step = try? Proposal(json: reply) else {
                    guard reject("that reply was not a step: \(reply.suffix(160))") else { return .stopped("The planner gives no usable step.") }
                    continue
                }
                if !step.thought.isEmpty { log("   \(step.thought)") }
                if !step.note.isEmpty, !notes.contains(step.note) { notes.append(step.note) }

                switch step.kind {
                case .done: return .answered(step.text)
                case .ask:
                    guard options.live, let reply = answer(step.text), !reply.isEmpty else { return .stopped(step.text) }
                    history.append("asked \"\(step.text)\", the person said \"\(reply)\"")
                    screen = try look()
                    continue
                case .wait:
                    rejected += 1
                    guard rejected <= Self.maxRejected else { return .stopped("The screen does not finish loading.") }
                    guard options.live else { return .preview("wait") }
                    Thread.sleep(forTimeInterval: 1)
                    screen = try look()
                    history.append("waited")
                    continue
                default: break
                }

                // Whatever happens in a terminal is a command.
                if isTerminalApp(screen.appNames), step.kind != .open {
                    guard reject("terminals are off limits, go back to another app") else {
                        return .stopped("I don't work in terminals.")
                    }
                    continue
                }
                guard let action = try plannedAction(step, on: screen, apps: apps) else {
                    let what = step.kind == .open ? "no app called \"\(step.text)\"" : "\(step.kind.rawValue) \"\(step.target)\(step.text)\" does not fit the list"
                    guard reject(what) else { return .stopped("I can't find a next step that works.") }
                    continue
                }
                var sure = ""
                if case .click(let element, _, _) = action {
                    let twins = screen.elements.filter {
                        $0.enabled && $0.role == element.role && $0.label == element.label && $0.node?.row == element.node?.row
                    }
                    let p = twins.count == 1 ? try checkedPick(element, as: step.target, on: screen) : nil
                    guard let p else {
                        let why = twins.count > 1
                            ? "there are \(twins.count) of \"\(element.label)\" that look the same to me"
                            : "[\(step.id ?? -1)] is \"\(element.label)\", which does not clearly match \"\(step.target)\""
                        guard reject(why) else {
                            return .stopped("I'm not sure enough which control is \(step.target).")
                        }
                        continue
                    }
                    sure = String(format: " (p = %.2f)", p)
                }
                let done = step.kind.prefix + summary(action) + (step.submit ? " and press Enter" : "")
                if futile.contains(done) {
                    guard reject("\(done) again, which did not work on this same screen") else { return .stopped("I'm going round in circles.") }
                    continue
                }
                let risky = isRiskyStep(action, step, goal: goal, on: screen)
                guard options.live else { return .preview(done + sure + (risky ? ", after asking you" : "")) }
                var question = done
                if step.kind == .type, case .type(let text, .some(let field)) = action, let old = field.node?.value, !old.isEmpty {
                    question = "replace the text \"\(old.prefix(80))\" in \(screen.title) with \"\(text)\""
                }
                if risky, !confirm(question + (unclear.contains(done) ? " (it failed before and may have happened already)" : "")) { return .stopped("Not confirmed: \(done)") }

                let now = try look()
                guard now.pid == screen.pid || opened.contains(DesktopEntries.bareId(now.appId)) else {
                    // The person may have taken over.
                    return .stopped("Another app came to the front.")
                }
                /// Why the step no longer fits what is there now.
                var stale: String?
                var current = action
                if now.windowId != screen.windowId {
                    stale = "another window is in front now"
                } else if case .clickPoint = action, now.state != screen.state {
                    stale = "the screen changed since the picture was taken"
                } else {
                    do { current = try retarget(action, on: now) } catch { stale = "\(error)" }
                    if stale == nil, !risky, isRiskyStep(current, step, goal: goal, on: now) { stale = "the screen changed" }
                }
                if let stale {
                    screen = now
                    guard reject("\(done): \(stale)") else { return .stopped("The screen keeps changing: \(stale)") }
                    continue
                }
                log("\(steps + 1). \(done)\(sure)")
                steps += 1
                if case .open(let app) = current { opened.insert(DesktopEntries.bareId(app.bundleId)) }
                do {
                    try performOpen(current, step.kind, on: now)
                    if step.submit { try submitTyped(current, after: now) }
                } catch let stop as HardStop {
                    throw stop
                } catch {
                    failed += 1
                    guard failed <= Self.maxFailed else { return .stopped("Too many steps failed, the last with: \(error)") }
                    log("   failed: \(error)")
                    history.append("FAILED: \(done): \(error)")
                    unclear.insert(done)
                    stumbled = true
                    screen = try settled(after: now, mayLeave: true)
                    if screen.state != now.state { futile = [] }
                    futile.insert(done)
                    continue
                }
                rejected = 0
                screen = try settled(after: now, mayLeave: true)
                var outcome = done
                if screen.windowId != now.windowId {
                    outcome += " -> now in front: \(screen.appName) - \(screen.title)"
                } else if screen.state == now.state {
                    // Copying, or moving the cursor, is not to be seen.
                    if case .press = action { outcome += " -> sent, nothing to see, as is normal for copy, cut and moving the cursor" } else {
                        outcome += " -> nothing changed"
                        stumbled = true
                    }
                    futile.insert(done)
                }
                if screen.state != now.state { futile = [] }
                history.append(outcome)
            }
        } catch {
            return .stopped("\(error)")
        }
    }

    // MARK: Checks

    /// The proposal as an action on this screen; nil when it does not fit.
    private func plannedAction(_ step: Proposal, on screen: Screen, apps: [AppRef]) throws -> PlannedAction? {
        func element(_ allowed: (Element) -> Bool) -> Element? {
            guard let id = step.id, screen.elements.indices.contains(id) else { return nil }
            let element = screen.elements[id]
            return element.enabled && allowed(element) ? element : nil
        }
        switch step.kind {
        case .click, .doubleClick, .rightClick:
            guard var target = element({ _ in true }) else { return nil }
            target.context = target.node?.row
            return .click(element: target, x: 0, y: 0)
        case .type, .add:
            if isDeniedTypedText(step.text) { throw HardStop("I won't type that command.") }
            guard !step.text.isEmpty, let field = element({ isTextField($0.role) || $0.role == "AXSlider" && Double(step.text) != nil })
            else { return nil }
            return .type(text: step.text, into: field)
        case .press:
            guard let combo = linuxCombo(step.text) else { return nil }
            return .press(combo)
        case .scroll:
            guard let direction = Direction(rawValue: step.text.lowercased()) else { return nil }
            return .scroll(direction: direction, amount: 1, at: nil)
        case .open:
            let wanted = words(step.text)
            let exact = apps.filter { words($0.name) == wanted }
            if exact.count == 1 { return .open(app: exact[0]) }
            return AppIndex.shared.resolve(step.text).singleApp.map { .open(app: $0) }
        case .look:
            guard !step.target.isEmpty else { return nil }
            let image = try desktop.screenshot()
            defer { try? FileManager.default.removeItem(at: image) }
            // Not finding it is an answer; the planner may know another way.
            guard let point = try? model.ground(image: image, target: step.target) else { return nil }
            let size = try imagePixelSize(image)
            return .clickPoint(
                x: (Double(point.x) / 1000 * size.0).rounded(), y: (Double(point.y) / 1000 * size.1).rounded(),
                target: step.target
            )
        case .ask, .done, .wait: return nil
        }
    }

    /// The picker has to choose the same control from the planner's words, in
    /// both orders. Its probability, or nil when it does not.
    private func checkedPick(_ element: Element, as target: String, on screen: Screen) throws -> Double? {
        let task = "click \(target)"
        /// With its row, so that two controls of one name read differently.
        func named(_ element: Element) -> String {
            guard let row = element.node?.row, row != element.label else { return element.label }
            return "\(element.label) (\(row))"
        }
        let usable = screen.elements.filter(\.enabled)
        var offered = screenCandidates(usable.map { var it = $0; it.label = named($0); return it }, task: task).top
        if !offered.contains(where: { $0.node?.ref == element.node?.ref }) {
            var wanted = element
            wanted.label = named(element)
            offered[offered.count - 1] = wanted
        }
        let choices = offered.map { ModelElement(role: $0.role, label: $0.label) }
        let index = offered.firstIndex { $0.node?.ref == element.node?.ref }
        let first = try model.decide(choices, task: task, shortlist: nil)
        defer {
            if first.index != index || first.p < Self.confidence {
                let picked = first.index.map { choices[$0].label } ?? "nothing"
                log(String(format: "   the check picked \"%@\" at %.2f", picked, first.p))
            }
        }
        guard first.index == index, first.p >= Self.confidence else { return nil }
        let second = try model.decideShuffled(choices, task: task, shortlist: nil)
        guard second.index == index, second.p >= Self.confidence else { return nil }
        return min(first.p, second.p)
    }

    /// Beyond the core's list: what menus and settings of a whole desktop offer.
    private static let alsoRisky = [
        "move to trash", "permanently", "install", "restart", "reboot", "shut down", "power off", "suspend", "share",
        "replace", "wipe", "clear", "revoke", "deactivate", "unsubscribe", "donate", "subscribe", "upload",
    ]

    /// The goal of a long task may well say "send" or "delete", which must
    /// not make a question of every step on the way. So the step's own
    /// control, words and dialog are what count here.
    private func isRiskyStep(_ action: PlannedAction, _ step: Proposal, goal: String, on screen: Screen) -> Bool {
        let dialog = screen.elements.lazy.compactMap(\.dialog).first
        func answersDialog(_ key: String, _ field: FocusedField?) -> Bool {
            needsConfirmationAction(
                task: "", action: .press(KeyCombo(modifiers: [], key: key)), frontAppName: screen.appNames,
                focused: field, displays: [], dialog: dialog
            )
        }
        switch action {
        case .click(let element, _, _):
            return needsConfirmation(task: step.target, label: element.label) || isHighRisk(element)
                || Self.alsoRisky.contains { containsPhrase(haystack: element.label, needle: $0) }
                || isUnaskedChange(task: goal, element: element) || agreesToRiskyDialog(element)
                || words(element.label).first == "close" && element.node?.inPage != true
                // A button without a name may do anything.
                || element.node?.isNameless == true
        case .type(_, let into):
            let field = into.map { FocusedField(role: $0.role, label: $0.label, inPage: $0.node?.inPage == true) }
            // Writing over a longer text loses it.
            if step.kind == .type, into?.role == "AXTextArea", let old = into?.node?.value, !old.isEmpty,
                old.count >= Roles.maxValue || !step.text.hasPrefix(old) { return true }
            return needsConfirmation(task: "", label: into?.label ?? "") || step.submit && answersDialog("return", field)
        case .press(let combo):
            // Outside a text these delete what is selected: files, mails.
            let inText = screen.focused.map { isTextField($0.role) } ?? false
            if ["del", "delete"].contains(combo.key), !inText { return true }
            if ["space", "return"].contains(combo.key), let focused = screen.focused, !inText,
                needsConfirmation(task: "", label: focused.label) || isHighRisk(focused)
                    || Self.alsoRisky.contains(where: { containsPhrase(haystack: focused.label, needle: $0) }) { return true }
            return needsConfirmationAction(
                task: "", action: action, frontAppName: screen.appNames, focused: screen.focusedField,
                displays: [], dialog: dialog
            )
        // Nothing but the model's eyes says what is at a point.
        case .clickPoint: return true
        default: return false
        }
    }

    // MARK: Acting

    private func performOpen(_ action: PlannedAction, _ kind: Proposal.Kind, on screen: Screen) throws {
        if isTerminalApp(screen.appNames) {
            switch action {
            case .type, .press: throw HardStop("I don't type into terminals.")
            default: break
            }
        }
        switch action {
        case .click(let element, _, _) where kind == .doubleClick: try desktop.point(at: element, on: screen, count: 2)
        case .click(let element, _, _) where kind == .rightClick: try desktop.point(at: element, on: screen, button: "right")
        case .click(let element, _, _): try desktop.click(element, on: screen)
        case .type(let text, .some(let element)): try desktop.type(text, into: element, on: screen, how: kind == .add ? .add : .replace)
        case .press(let combo):
            guard screen.focused?.node?.isSecure != true else { throw HardStop("Type passwords yourself.") }
            try desktop.press(combo, on: screen, allowKeyboard: options.keyboard)
        case .scroll(let direction, _, _): try desktop.scroll(direction, on: screen)
        case .open(let app): try desktop.open(app)
        case .clickPoint(let x, let y, _): try desktop.clickPoint(x: x, y: y)
        default: throw SkyfallError("I can't do that here.")
        }
    }

    /// Enter for the field that was just typed into, on a screen read anew.
    private func submitTyped(_ action: PlannedAction, after before: Screen) throws {
        guard case .type(_, .some(let field)) = action else { return }
        let now = try desktop.read()
        guard now.windowId == before.windowId,
            let same = now.elements.first(where: { $0.node?.ref == field.node?.ref }), same.enabled
        else { throw SkyfallError("\(field.label) is gone after typing.") }
        try desktop.pressEnter(in: same, on: now, allowKeyboard: options.keyboard)
    }
}

/// "Ctrl+Shift+T", "Enter", "F5", "Page Down". Nothing with the Super key, or
/// that means the desktop itself.
func linuxCombo(_ text: String) -> KeyCombo? {
    let text = text.trimmingCharacters(in: .whitespaces).lowercased()
    guard !text.isEmpty, text != "+" else { return nil }
    var parts = text.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    if text.hasSuffix("++") { parts = parts.dropLast(2) + ["+"] }
    let names = ["ctrl": "control", "control": "control", "alt": "option", "shift": "shift"]
    let modifiers = parts.dropLast().map { names[$0] }
    guard let key = parts.last, !key.isEmpty, names[key] == nil, !modifiers.contains(nil) else { return nil }
    // Shortcuts of the desktop: a terminal, the command box, another window.
    if modifiers.contains("option"), modifiers.contains("control") || key == "tab" || key == "f1" || key == "f2" { return nil }
    let keys = [
        "enter": "return", "return": "return", "esc": "escape", "escape": "escape", "backspace": "delete",
        "delete": "del", "del": "del", "space": "space", "tab": "tab", "up": "up", "down": "down", "left": "left",
        "right": "right", "home": "home", "end": "end", "pageup": "pageup", "page up": "pageup",
        "pagedown": "pagedown", "page down": "pagedown",
    ]
    let isFunctionKey = key.first == "f" && Int(key.dropFirst()).map { (1...12).contains($0) } == true
    guard let name = keys[key] ?? (key.count == 1 || isFunctionKey ? key : nil) else { return nil }
    return KeyCombo(modifiers: modifiers.compactMap { $0 }, key: name)
}

private extension Proposal.Kind {
    var prefix: String {
        switch self {
        case .doubleClick: "double-"
        case .rightClick: "right-"
        case .add: "add: "
        default: ""
        }
    }
}
