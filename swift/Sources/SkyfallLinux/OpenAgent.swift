import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// The loop around the open planner
//
// What it proposes is a wish. The screen is read again right before anything
// happens. A risky click has to be found again by the picker, and risky steps
// go to the person.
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
    /// How often it takes the same step on the same screen.
    static let maxRepeats = 2
    /// So many seconds after a look nobody can have done anything yet.
    static let isJustNow = 0.03
    /// Tokens to think with after a step went wrong, a few seconds' worth.
    static let thinking = 600
    /// Tokens for the thoughts that a careful run starts and ends with.
    static let hardThinking = 3000
    /// After as many steps the result is checked before it counts as done. On
    /// a short request that would take as long as the request.
    static let worthChecking = 8

    /// `answer` gets the person's reply to a question; nil when nobody is
    /// there. `conversation` is what went before; it is kept up to date in
    /// `remember` all the time, since a run may be ended at any moment.
    /// `memory` is what it knows for longer than that.
    public func run(
        _ request: String, planner: any PlannerModel, after conversation: Conversation = Conversation(), inbox: Inbox = Inbox(),
        memory: Memory? = nil, remember: (Conversation) -> Void = { _ in }, answer: (String) -> String?
    ) -> Outcome {
        var latest = conversation
        let outcome = work(request, planner: planner, after: conversation, inbox: inbox, memory: memory, remember: { latest = $0; remember($0) }, answer: answer)
        // Until here it stood for being cut off in the middle of a step.
        latest.news = if case .stopped(let reason) = outcome { ["That request ended without being finished: \(reason)"] } else { [] }
        remember(latest)
        // Who said something meanwhile does not wait for this.
        guard let memory, options.live, !inbox.hasWords else { return outcome }
        return memory.heed(outcome, planner: planner)
    }

    /// Whether these clicks write something, such as a sum, on buttons for
    /// single characters, although there is a field for it.
    static func spells(_ clicks: [(kind: Proposal.Kind, id: Int?)], on screen: Screen) -> Bool {
        let characters = clicks.prefix { click in
            guard click.kind == .click, let id = click.id, screen.elements.indices.contains(id), screen.elements[id].role == "AXButton" else { return false }
            return screen.elements[id].label.count == 1
        }
        return characters.count > 2 && screen.elements.contains {
            ["AXTextField", "AXTextArea"].contains($0.role) && $0.enabled && $0.node?.isTerminal != true
        }
    }

    /// What it may open.
    private var plannerApps: [AppRef] {
        desktop.apps().filter { options.terminal || !isTerminalApp($0.name) && !isTerminalApp($0.bundleId) }
    }

    private var systemPrompt: String {
        PlannerPrompt.system(terminal: options.terminal, sees: options.sight != .never, apps: plannerApps.map(\.name))
    }

    /// For while the person still types or speaks: lets the model server read ahead. Nothing of the screen is in that.
    public func prepare(_ model: OpenAIModel, after conversation: Conversation) -> @Sendable () -> Void {
        let (system, past, sees, thinking) = (systemPrompt, conversation.past, options.sight != .never, options.thinking)
        return { try? model.warmUp(system: system, past: past, schema: Proposal.schema(sees: sees), thinking: thinking) }
    }

    private func work(
        _ request: String, planner: any PlannerModel, after conversation: Conversation, inbox: Inbox, memory: Memory?,
        remember: (Conversation) -> Void, answer: (String) -> String?
    ) -> Outcome {
        do {
            desktop.noteTerminals(ours: conversation.terminals)
            var goal = request
            let apps = plannerApps, system = systemPrompt
            // Browsers fill in their tree only once somebody asks for it.
            var screen = try settled(after: nil, mayLeave: true, isStart: true)
            // Goes on while the model thinks about the first step.
            if options.live, !desktop.isApart { desktop.preparePointer() }
            var past = conversation.past, notes = conversation.notes
            /// What happened since the planner was last asked.
            var history = conversation.news
                + [past.isEmpty ? PlannerPrompt.opening(goal: goal) : PlannerPrompt.next(goal: goal)]
                + PlannerPrompt.place(isApart: desktop.isApart, after: past)
                + (memory?.begin(goal, after: past) ?? [])
            func keep(_ news: [String]) {
                var now = conversation.emptied()
                (now.past, now.notes, now.news, now.terminals) = (past, notes, news, desktop.ours)
                remember(now)
            }
            var stumbled = false, asksToSee = false
            /// Think hard about the next step: at the start, and when it wants to finish.
            var ponders = options.careful, checked = false
            var spelled = false
            if ponders { history.append(PlannerPrompt.beforeStart) }
            let sees = options.sight != .never
            var steps = 0, rejected = 0, failed = 0
            /// Steps that did nothing on the screen as it still is.
            var futile: Set<String> = []
            /// How often each step was taken on each screen: going back and
            /// forth changes the screen every time and still leads nowhere.
            var taken: [String: Int] = [:], seen: [String: Int] = [:]
            /// Steps that failed on the way and may have happened all the same.
            var unclear: Set<String> = []
            /// What buttons without a name do, going by the picture; nil when it can't tell.
            var looks: [String: String?] = [:]
            /// The microphone beside an empty message is the button that sends a written one.
            func moment(of element: Element, on screen: Screen) -> String {
                ([element.node?.ref ?? "", screen.title] + screen.elements.filter { isTextField($0.role) }.map { $0.node?.value ?? "" })
                    .joined(separator: "\u{1f}")
            }
            /// Whether this is a text it typed in this conversation, to the letter.
            func isOwn(_ text: String) -> Bool {
                func bare(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
                return past.contains { turn in
                    guard let step = try? Proposal(json: turn.reply) else { return false }
                    return ([step] + step.then).contains { $0.kind == .type && bare($0.text) == bare(text) }
                }
            }
            func isRisky(_ action: PlannedAction, _ step: Proposal, on screen: Screen) -> Bool {
                if step.kind == .type, case .type(_, let field) = action, let old = field?.node?.value, isOwn(old) {
                    // Nothing of the person's is lost.
                    var step = step
                    step.kind = .add
                    return isRiskyStep(action, step, goal: goal, on: screen)
                }
                guard case .click(var element, let x, let y) = action, let seen = looks[moment(of: element, on: screen)] ?? nil
                else { return isRiskyStep(action, step, goal: goal, on: screen) }
                element.node?.isNameless = false
                // "Sends the message" is to send it.
                var said = words(seen), wordings = [seen]
                if let verb = said.first, verb.hasSuffix("s") {
                    for ending in [1, 2] {
                        said[0] = String(verb.dropLast(ending))
                        wordings.append(said.joined(separator: " "))
                    }
                }
                return wordings.contains {
                    element.label = $0
                    return isRiskyStep(.click(element: element, x: x, y: y), step, goal: goal, on: screen)
                }
            }
            /// Steps the person agreed to that could not be taken yet, and when.
            var agreed: [String: Int] = [:]
            /// Names it has seen, and those it was told about.
            var names = Names(), doubted: Set<String> = []
            /// How the prompt of each terminal window ends.
            var prompts: [Int: Character] = [:]
            /// What the commands so far may be about to change.
            var copies: [Before] = []
            /// The terminal before a command that still ran at the last look.
            var running: Screen?
            /// What the command has to tell when it is through; nil when it isn't.
            func commandNews(since before: Screen) -> String? {
                let prompt = prompts[before.windowId] ?? LinuxDesktop.prompt(before)
                prompts[before.windowId] = prompt
                guard screen.windowId == before.windowId, prompt == nil || LinuxDesktop.prompt(screen) == prompt else { return nil }
                defer { copies = [] }
                return copies.map { $0.news() }.joined()
            }
            names.learn(goal)
            for turn in past { names.learn(turn.user) }
            /// What to tell the planner about a name it seems to have made up.
            func doubt(_ text: String) -> String? {
                guard let name = names.mixedUp(in: text), doubted.insert(name.said).inserted else { return nil }
                return "you wrote \"\(name.said)\", which was nowhere on the screens; \"\(name.seen.joined(separator: "\", \""))\" was. Correct it, or repeat the step if you are sure"
            }
            /// Nothing was to be seen of the last step. It may still come.
            var isUnseen = false
            /// Steps the planner decided ahead, each with the control it is about.
            var queue: [(step: Proposal, element: Element?)] = []
            /// When the screen was read between two of them.
            var lookedBetween = Date.distantPast
            /// The first step of such a row, and the screen before it.
            var began = (key: "", state: "")
            func dropQueue() -> String {
                defer { queue = [] }
                return queue.isEmpty ? "" : ". The \(queue.count) after it were NOT DONE either"
            }
            /// The step is not taken; the planner hears why.
            func reject(_ reason: String) -> Bool {
                history.append("NOT DONE: \(reason)\(dropQueue())")
                log("   not done: \(reason)")
                rejected += 1
                return rejected <= Self.maxRejected
            }
            func reject(_ reason: String, orStop message: String) throws {
                if !reject(reason) { throw HardStop(message) }
            }
            while true {
                inbox.waitWhilePaused()
                let words = inbox.take()
                if !words.isEmpty {
                    let said = words.joined(separator: "\n")
                    log("   you said: \(said)")
                    history.append(PlannerPrompt.interrupted(said) + dropQueue())
                    history += memory?.hear(said) ?? []
                    goal += "\", and since then: \"\(said)"
                    names.learn(said)
                    // What was agreed to or did not work before may be different now.
                    (agreed, futile, taken, seen, rejected, stumbled) = ([:], [], [:], [:], 0, false)
                    screen = try look()
                }
                guard steps < options.maxSteps else { return .stopped("That was \(steps) steps, the most I take.") }
                var step: Proposal, hadPicture = false
                let follows = !queue.isEmpty
                if follows {
                    let next = queue.removeFirst()
                    step = next.step
                    if let element = next.element {
                        // Its number is from the list as it was then.
                        step.id = screen.elements.firstIndex {
                            $0.node?.ref == element.node?.ref && $0.role == element.role && $0.label == element.label && $0.enabled
                        }
                        guard step.id != nil else {
                            try reject("\(step.kind.rawValue) \"\(element.label)\", which is gone or changed", orStop: "The screen keeps changing.")
                            screen = try settled(after: nil, mayLeave: true)
                            continue
                        }
                    }
                } else {
                    seen[screen.state, default: 0] += 1
                    names.learn(screen)
                    PlannerPrompt.trim(&past)
                    keep(history)
                    let news = history.joined(separator: "\n")
                    let sight = options.sight == .always
                        || sees && (asksToSee || stumbled || rejected > 0 || screen.windowId != 0 && PlannerPrompt.saysLittle(screen))
                    // Without a picture it still has the list.
                    let picture = sight ? try? desktop.screenshot().file : nil
                    defer { if let picture { try? FileManager.default.removeItem(at: picture) } }
                    asksToSee = false
                    let windows = try desktop.windowTitles()
                    var turn: OpenAIModel.Turn
                    desktop.bar?.send("thinking")
                    do {
                        turn = try planner.plan(
                            system: system, past: past,
                            user: PlannerPrompt.user(
                                goal: goal, news: news, notes: notes, screen: screen, windows: windows,
                                sees: sees, picture: picture != nil),
                            image: picture, schema: Proposal.schema(sees: sees),
                            // Quick while all goes well; it thinks once something did not.
                            thinking: ponders ? Self.hardThinking : rejected > 0 || stumbled || seen[screen.state]! > Self.maxRepeats
                                ? max(Self.thinking, options.thinking) : options.thinking
                        )
                    } catch where inbox.hasWords { continue }
                    // It did not know yet what the person has said since.
                    if inbox.hasWords { continue }
                    (stumbled, ponders) = (false, false)
                    guard let planned = try? Proposal(json: turn.reply) else {
                        try reject("that reply was not a step: \(turn.reply.suffix(160))", orStop: "The planner gives no usable step.")
                        continue
                    }
                    (step, hadPicture) = (planned, picture != nil)
                    // Its list would be out of date by the next step.
                    turn.user = "\(news)\nFront window then: \(screen.appName) - \(screen.title)"
                    past.append(turn)
                    history = []
                    if !step.thought.isEmpty { log("   \(step.thought)") }
                    if !step.note.isEmpty, !notes.contains(step.note) { notes.append(step.note) }
                    keep(["The person stopped you during that step. All of it, a part or nothing may have been done"])
                    for (index, next) in step.then.enumerated() {
                        let id = next.id ?? -1
                        guard id < 0 || screen.elements.indices.contains(id) else {
                            history.append("NOT DONE: the last \(step.then.count - index) of those steps, since there is no [\(id)] in that list")
                            break
                        }
                        queue.append((next, id < 0 ? nil : screen.elements[id]))
                    }
                    let clicks = [(step.kind, step.id)] + queue.map { ($0.step.kind, $0.step.id) }
                    if !spelled, Self.spells(clicks, on: screen) {
                        spelled = true
                        queue = []
                        history.append("NOT DONE: clicking single characters one by one, which is slow. This window takes them from the keyboard: put them all into one \"type\"")
                        log("   not done: single characters are typed, not clicked")
                        continue
                    }
                }

                if step.kind == .done, isUnseen {
                    isUnseen = false
                    let now = try look()
                    guard now.windowId == screen.windowId, now.content == screen.content else {
                        history.append("NOT DONE: done: only now something came of the last step, see the screen")
                        log("   the screen changed after all")
                        screen = try settled(after: nil, mayLeave: true)
                        continue
                    }
                }
                switch step.kind {
                case .done where !checked && options.live && steps >= (options.careful ? 1 : Self.worthChecking):
                    (checked, ponders, asksToSee) = (true, options.careful, sees)
                    history.append(PlannerPrompt.beforeDone(step.text))
                    log("   checking the result")
                    screen = try look()
                    continue
                case .done where doubt(step.text).map({ !reject($0) }) == false: continue
                case .done:
                    if !step.text.isEmpty { return .answered(step.text) }
                    guard reject("done needs the answer or a summary in \"text\"") else { return .answered(step.thought) }
                    continue
                case .ask:
                    guard options.live, let reply = desktop.whileAsking({ answer(step.text) }), !reply.isEmpty else {
                        if inbox.hasWords { continue }
                        return .stopped(step.text)
                    }
                    history.append("asked \"\(step.text)\", the person said \"\(reply)\"")
                    history += memory?.hear(reply) ?? []
                    names.learn(reply)
                    screen = try look()
                    continue
                case .see:
                    guard !hadPicture else {
                        try reject("the picture was there already", orStop: "I can't find a next step that works.")
                        continue
                    }
                    guard options.live else { return .preview("see") }
                    asksToSee = true
                    history.append("asked for a picture")
                    screen = try look()
                    continue
                case .wait:
                    rejected += 1
                    guard rejected <= Self.maxRejected else { return .stopped("The screen does not finish loading.") }
                    guard options.live else { return .preview("wait") }
                    let windows = try desktop.windowTitles(), before = screen
                    for _ in 0..<5 {
                        Thread.sleep(forTimeInterval: 1)
                        screen = try look()
                        if try screen.state != before.state || desktop.windowTitles() != windows { break }
                    }
                    var outcome = screen.state == before.state ? "waited, nothing changed" : "waited"
                    if let since = running, let news = commandNews(since: since) {
                        running = nil
                        outcome += " -> the command is through\(news)"
                        do { screen = try desktop.readBack(screen, to: typedCommand, after: since) } catch let stop as HardStop { throw stop } catch {}
                    }
                    history.append(outcome)
                    memory?.note(nil, step, on: before, screen.state == before.state ? .nothing : .worked)
                    continue
                default: break
                }

                if screen.isOwn, [.click, .doubleClick, .rightClick, .type, .add, .press, .scroll].contains(step.kind) {
                    try reject(
                        "this is the terminal you run in, it takes no input. Open the app you need; opening a terminal gives a new window",
                        orStop: "I can't use the terminal I run in.")
                    continue
                }
                // Something may be running in there, or half typed.
                if screen.isTheirs, options.terminal, [.type, .add, .press].contains(step.kind) {
                    try reject(
                        "this terminal is the person's own, you can read it but not type here. \"open\" a terminal, which gets you a window of your own",
                        orStop: "I only type into terminals that I opened myself.")
                    continue
                }
                if [.type, .add].contains(step.kind), step.id.map(screen.elements.indices.contains) != true, screen.focused?.node?.isTerminal == true {
                    step.id = screen.elements.firstIndex { $0.node?.ref == screen.focused?.node?.ref }
                }
                let shell = step.id.flatMap { screen.elements.indices.contains($0) ? screen.elements[$0] : nil }?.node?.isTerminal == true
                if [.type, .add].contains(step.kind), shell {
                    // None waits half typed.
                    (step.kind, step.submit) = (.type, true)
                    while step.text.last?.isNewline == true { step.text.removeLast() }
                    let denied = isDeniedTypedText(step.text)
                    if denied || step.text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" || $0.value == 127 }) {
                        try reject(denied ? "that command was not run, so there is no output of it. None with sudo, rm -rf or the like is. Do without; files of your own that are only temporary may stay"
                            : "a shell takes a tab or another control character for a key: write it another way, such as with printf", orStop: "I won't type that command.")
                        continue
                    }
                }
                if [.type, .add].contains(step.kind), Memory.isNamed(in: step.text) {
                    try reject("what you remember is only for the person to change: they can say so, or edit that file", orStop: "I don't touch my own memory.")
                    continue
                }
                // A shell says by itself that there is no such file.
                if [.type, .add].contains(step.kind), !shell, let why = doubt(step.text) {
                    try reject(why, orStop: "I can't find a next step that works.")
                    continue
                }
                if !options.terminal, isTerminalApp(screen.appNames), step.kind != .open {
                    try reject("terminals are off limits, go back to another app", orStop: "I don't work in terminals.")
                    continue
                }
                guard let action = try plannedAction(step, on: screen, apps: apps) else {
                    let what = step.kind == .open ? "no app called \"\(step.text)\""
                        : step.kind == .press ? "\"\(step.text)\" is no key or shortcut that you can press" : "\(step.kind.rawValue) \"\(step.target)\(step.text)\" does not fit the list"
                    try reject(what, orStop: "I can't find a next step that works.")
                    continue
                }
                var sure = ""
                // A button without a name may do anything: look at it, and ask only if that does not help.
                if sees, case .click(let element, _, _) = action, element.node?.isNameless == true, element.role != "AXPopUpButton",
                    case let key = moment(of: element, on: screen) {
                    if looks[key] == nil { looks[key] = .some(whatItDoes(element, on: screen, planner: planner)) }
                    log("   it looks like: \((looks[key] ?? nil) ?? "no idea")")
                }
                let risky = isRisky(action, step, on: screen)
                if risky || options.checksEveryClick, case .click(let element, _, _) = action {
                    let twins = screen.elements.filter {
                        $0.enabled && $0.role == element.role && $0.label == element.label && $0.node?.row == element.node?.row
                    }
                    let p: Double?
                    do { p = twins.count == 1 ? try checkedPick(element, as: step.target, on: screen) : nil } catch where inbox.hasWords {
                        history.append("NOT DONE: click \(element.label)")
                        continue
                    }
                    guard let p else {
                        let why = twins.count > 1
                            ? "there are \(twins.count) of \"\(element.label)\" that look the same to me"
                            : "[\(step.id ?? -1)] is \"\(element.label)\", which does not clearly match \"\(step.target)\""
                        try reject(why, orStop: "I'm not sure enough which control is \(step.target).")
                        continue
                    }
                    sure = String(format: " (p = %.2f)", p)
                }
                let done = step.kind.prefix + summary(action) + (step.submit ? " and press Enter" : "")
                if !follows {
                    began = (done + queue.map { ", \($0.step.kind.rawValue) \($0.element?.label ?? "") \($0.step.text)" }.joined(), screen.state)
                }
                if !follows, futile.contains(began.key) {
                    try reject("\(done) again, which did not work on this same screen", orStop: "I'm going round in circles.")
                    continue
                }
                guard follows || taken[began.key + screen.state, default: 0] < Self.maxRepeats else {
                    try reject("\(done): you did that \(Self.maxRepeats) times on this very screen and came back to it. If the goal is reached, or "
                        + "can't be, finish with done and say so; else go another way", orStop: "I'm going round in circles.")
                    continue
                }
                guard options.live else { return .preview(done + sure + (risky ? ", after asking you" : "")) }
                var hints: [String] = []
                if case .click(let element, _, _) = action, let seen = looks[moment(of: element, on: screen)] ?? nil {
                    hints.append("Going by the picture, it is for: \(seen.split(whereSeparator: \.isNewline).joined(separator: " "))")
                }
                let question = question(action, step, on: screen, notes: hints)
                // A yes is for this window as it is.
                let asked = "\(question)\u{1f}\(screen.windowId)\u{1f}\(screen.title)"
                if risky, agreed[asked].map({ steps - $0 <= 2 }) != true {
                    if unclear.contains(done) { hints.append("Computa tried this before and saw it fail, but it may have worked. Check before you say yes.") }
                    guard desktop.whileAsking({ confirm(self.question(action, step, on: screen, notes: hints)) }) else {
                        guard inbox.hasWords else { return .stopped("Not confirmed: \(done)") }
                        history.append("NOT DONE: \(done): the person did not agree to it")
                        continue
                    }
                    // Going to the terminal and back may close the menu it is in.
                    agreed[asked] = steps
                    lookedBetween = .distantPast
                }

                inbox.waitWhilePaused()
                // Between two steps in a row it was read just now, after the one before.
                let now = try Date().timeIntervalSince(lookedBetween) < Self.isJustNow ? screen : look()
                let closed = now.pid != screen.pid && screen.windowId != 0 && !desktop.isWindowOpen(screen.windowId)
                /// Why the step no longer fits what is there now.
                var stale: String?
                var current = action
                if now.windowId != screen.windowId {
                    // One that it opened and that took a while, or the person's doing. Either way the step was not meant for it.
                    stale = closed ? "that window closed" : "another window is in front now"
                } else if isUnseen, now.content != screen.content {
                    stale = "only now something came of the step before it, see the screen"
                } else if case .clickPoint = action, now.state != screen.state {
                    stale = "the screen changed since the picture was taken"
                } else {
                    do { current = try retarget(action, on: now) } catch { stale = "\(error)" }
                    if stale == nil, !risky, isRisky(current, step, on: now) { stale = "the screen changed" }
                }
                isUnseen = false
                if let stale {
                    screen = now
                    try reject("\(done): \(stale)", orStop: "The screen keeps changing: \(stale)")
                    continue
                }
                do {
                    if shell, step.kind == .type, let store = options.copies {
                        copies.append(Before(step.text, in: store, from: Before.shellFolders(), home: FileManager.default.homeDirectoryForCurrentUser))
                    }
                    let acted: Void? = try inbox.act {
                        log("\(steps + 1). \(done)\(sure)")
                        steps += 1
                        agreed[asked] = nil
                        if !follows { taken[began.key + screen.state, default: 0] += 1 }
                        if case .open(let app) = current {
                            try desktop.open(app, listed: step.text)
                        } else {
                            try performOpen(current, step.kind, submit: step.submit, on: now)
                        }
                        if step.submit { try submitTyped(current, after: now) }
                    }
                    guard acted != nil else {
                        history.append("NOT DONE: \(done), because the person had something to say\(dropQueue())")
                        inbox.waitWhilePaused()
                        screen = try look()
                        continue
                    }
                } catch let stop as HardStop {
                    throw stop
                } catch is Interrupted {
                    // No fault of the step.
                    history.append("INTERRUPTED: \(done): the person began to type, so all, a part or nothing of it was done\(dropQueue())")
                    inbox.waitWhilePaused()
                    screen = try look()
                    continue
                } catch {
                    failed += 1
                    guard failed <= Self.maxFailed else { return .stopped("Too many steps failed, the last with: \(error)") }
                    log("   failed: \(error)")
                    memory?.note(current, step, on: now, .failed)
                    history.append("FAILED: \(done): \(error)\(dropQueue())")
                    unclear.insert(done)
                    stumbled = true
                    screen = try settled(after: now, mayLeave: true)
                    if screen.state != now.state { futile = [] }
                    futile.insert(follows ? done : began.key)
                    continue
                }
                rejected = 0
                if !queue.isEmpty {
                    // The next one was decided without waiting for this one to show.
                    Thread.sleep(forTimeInterval: options.settle / 2)
                    let next = try look()
                    history.append("\(steps). \(done)")
                    memory?.note(current, step, on: now, .worked)
                    if next.windowId == now.windowId, !next.busy {
                        (screen, lookedBetween) = (next, Date())
                        continue
                    }
                    screen = try settled(after: now, mayLeave: true)
                    if screen.windowId != now.windowId {
                        history[history.count - 1] += " -> now in front: \(screen.appName) - \(screen.title)\(dropQueue())"
                    }
                    continue
                }
                screen = try settled(after: now, mayLeave: true)
                if shell, step.kind == .type, screen.windowId == now.windowId {
                    do { screen = try desktop.readBack(screen, to: typedCommand, after: now) } catch let stop as HardStop { throw stop } catch {}
                }
                var outcome = "\(steps). \(done)"
                if shell, step.kind == .type, screen.windowId == now.windowId {
                    let news = commandNews(since: now)
                    running = news == nil ? now : nil
                    if let news { outcome += news } else {
                        outcome += " -> no new prompt yet: it still runs, or waits for an answer, and gets whatever you type next. A program with a window of its own needs & at the end"
                    }
                }
                if case .open(let app) = current, DesktopEntries.bareId(screen.appId) != DesktopEntries.bareId(app.bundleId) || screen.isOwn {
                    // Not futile: opening it again may be what it takes.
                    outcome += " -> a window came up and closed again, so it may still be starting: wait, then open it again"
                    history.append(outcome)
                    memory?.note(current, step, on: now, .closed)
                    continue
                }
                if screen.windowId != now.windowId {
                    outcome += " -> now in front: \(screen.appName) - \(screen.title)"
                } else if screen.state == (follows ? began.state : now.state) {
                    isUnseen = true
                    // Copying, or moving the cursor, is not to be seen.
                    if case .press = action { outcome += " -> sent, nothing to see, as is normal for save, copy, cut and moving the cursor" } else {
                        outcome += " -> nothing changed"
                        stumbled = true
                    }
                    futile.insert(began.key)
                }
                if screen.state != (follows ? began.state : now.state) { futile = [] }
                history.append(outcome)
                memory?.note(current, step, on: now, stumbled ? .nothing : .worked)
            }
        } catch {
            return .stopped("\(error)")
        }
    }

    // MARK: Checks

    /// What the person is asked: what will happen and in which app on the
    /// first line, and below it what helps to decide, long texts last.
    private func question(_ action: PlannedAction, _ step: Proposal, on screen: Screen, notes: [String]) -> String {
        /// Words of an app or a page. A line break would let them pass for ours.
        func quoted(_ text: String, _ limit: Int = 80) -> String {
            let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return "“\(line.prefix(limit))\(line.count > limit ? "…" : "")”"
        }
        var first: String, more: [String] = []
        switch action {
        case .click(let element, _, _):
            let verb = step.kind == .doubleClick ? "Double-click" : step.kind == .rightClick ? "Right-click" : "Click"
            first = "\(verb) \(element.node?.isNameless == true ? "a button without a name" : quoted(element.label))" + switchNote(element)
            if let row = element.context, row != element.label { more.append("Next to: \(quoted(row))") }
        case .clickPoint(_, _, let target):
            first = "Click \(quoted(target))"
            more.append("Computa found it by looking at the screen.")
        case .type(let text, let field):
            if (field ?? screen.focused)?.node?.isTerminal == true, let recipient = Commands.recipient(text) {
                first = "Run a command that sends something to \(quoted(recipient))"
                more = ["Command: \(quoted(text, 1500))"]
            } else if (field ?? screen.focused)?.node?.isTerminal == true, let program = Commands.ends(text, since: began) {
                first = "Run a command that ends \(program == "another program" ? "a program Computa may not have started" : quoted(program))"
                more = ["Command: \(quoted(text, 1500))"]
            } else if step.kind == .type, field?.node?.isTerminal != true, let old = field?.node?.value, !old.isEmpty {
                first = "Replace the text"
                more = ["Now: \(quoted(old))", "New: \(quoted(text, .max))"]
            } else {
                first = field.map { "Type into \(quoted($0.label))" } ?? "Type"
                more = ["Text: \(quoted(text, .max))"]
            }
            if step.submit, (field ?? screen.focused)?.node?.isTerminal != true { first += " and press Enter" }
        case .press(let combo):
            let keys = linuxKeys(combo)
            first = "Press \(combo.key.count == 1 ? String(keys.dropLast()) + keys.suffix(1).uppercased() : keys)"
            switch keys {
            case "Ctrl+w": more.append("This usually closes the tab or window.")
            case "Ctrl+q": more.append("This usually closes the app.")
            case "Delete", "BackSpace": more.append("This deletes what is selected.")
            case "Enter", "space": if let focused = screen.focused { more.append("This is like clicking \(quoted(focused.label))") }
            default: break
            }
        default: first = summary(action)
        }
        if screen.windowId != 0 {
            first += " in \(screen.appName)"
            more.insert("Window: \(quoted(screen.title))", at: 0)
        }
        return (["\(first)?"] + notes + more).joined(separator: "\n")
    }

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
            // Elsewhere those are words like any other.
            if isTerminalApp(screen.appNames), isDeniedTypedText(step.text) { throw HardStop("I won't type that command.") }
            guard !step.text.isEmpty else { return nil }
            // No field: the keys go to whatever has the focus.
            if step.id.map({ $0 < 0 }) != false { return .type(text: step.text, into: nil) }
            guard let field = element({ isTextField($0.role) || $0.role == "AXSlider" && Double(step.text) != nil })
            else { return nil }
            return .type(text: step.text, into: field)
        case .press:
            guard let combo = linuxCombo(step.text) else { return nil }
            return .press(combo)
        case .scroll:
            guard let direction = Direction(rawValue: step.text.lowercased()) else { return nil }
            return .scroll(direction: direction, amount: 1, at: nil)
        case .open:
            // The windows are listed as "app - title".
            let wanted = words(step.text.components(separatedBy: " - ")[0])
            let exact = apps.filter { words($0.name) == wanted }
            // Several of one name are as good as each other; one that is open is meant.
            if let app = exact.first(where: desktop.isOpen) ?? exact.first { return .open(app: app) }
            return AppIndex.shared.resolve(step.text.components(separatedBy: " - ")[0]).singleApp.map { .open(app: $0) }
        case .look:
            guard !step.target.isEmpty else { return nil }
            let image = try desktop.screenshot()
            defer { try? FileManager.default.removeItem(at: image.file) }
            // Not finding it is an answer; the planner may know another way.
            guard let point = try? model.ground(image: image.file, target: step.target) else { return nil }
            return .clickPoint(
                x: (Double(point.x) / 1000 * image.width).rounded(), y: (Double(point.y) / 1000 * image.height).rounded(),
                target: step.target
            )
        case .ask, .done, .wait, .see: return nil
        }
    }

    /// The picker has to choose the same control from the planner's words. Its
    /// probability, or nil when it does not.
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
        let pick = try model.decide(choices, task: task, shortlist: nil)
        guard pick.index == index, pick.p >= cutoff else {
            log(String(format: "   the check picked \"%@\" at %.2f", pick.index.map { choices[$0].label } ?? "nothing", pick.p))
            return nil
        }
        return pick.p
    }

    /// What a click on this control does, going by the picture.
    private func whatItDoes(_ element: Element, on screen: Screen, planner: any PlannerModel) -> String? {
        guard let place = desktop.place(of: element, on: screen), let image = try? desktop.screenshot() else { return nil }
        defer { try? FileManager.default.removeItem(at: image.file) }
        let question = """
            Look at the control at x = \(Int(place.x / image.width * 1000)), y = \(Int(place.y / image.height * 1000)) in this screenshot. Both run from 0 to 1000, \
            from the top left corner. What does a click on it do? Reply with JSON: "does" is a verb and its object, in at most \
            eight words, such as "Send the message" or "Open the main menu", or "unknown" when you can't tell for sure.
            """
        let shape: JSONValue = .object([
            ("type", .string("object")), ("required", .array([.string("does")])), ("additionalProperties", .bool(false)),
            ("properties", .object([("does", .object([("type", .string("string")), ("maxLength", .int(80))]))])),
        ])
        // A small icon takes some thought.
        guard let turn = try? planner.plan(
                system: "You read screenshots of a Linux desktop.", past: [], user: question, image: image.file, schema: shape, thinking: 300),
            let said = JSON.parseOptional(turn.reply)?.get("does")?.stringValue, !said.isEmpty, !said.lowercased().contains("unknown")
        else { return nil }
        return said
    }

    /// Beyond the core's list: what menus and settings of a whole desktop offer.
    private static let alsoRisky = [
        "move to trash", "permanently", "install", "restart", "reboot", "shut down", "power off", "suspend", "share",
        "replace", "wipe", "clear", "revoke", "deactivate", "unsubscribe", "donate", "subscribe", "upload", "call",
    ]
    /// Buttons that start with these commit the person. Elsewhere the same words are things: an address book, a bid that someone made.
    private static let commits: Set<String> = ["book", "reserve", "bid"]
    private static func commits(_ element: Element) -> Bool {
        element.role == "AXButton" && words(element.label).first.map(commits.contains) == true
    }
    private static func isAlsoRisky(_ label: String) -> Bool { alsoRisky.contains { containsPhrase(haystack: label, needle: $0) } }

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
                || Self.isAlsoRisky(element.label) || Self.commits(element)
                || isUnaskedChange(task: goal, element: element) || agreesToRiskyDialog(element)
                // Closing a dialog, such as a welcome, only puts it away.
                || words(element.label).first == "close" && element.node?.inPage != true && (element.dialog == nil || isRiskyDialog(element.dialog))
                // A button without a name may do anything; a list only opens.
                || element.node?.isNameless == true && element.role != "AXPopUpButton"
        // With terminals allowed, working in one is not a question each time. Sending something from there is, and ending what it didn't start.
        case .type(let text, let into) where (into ?? screen.focused)?.node?.isTerminal == true:
            return Commands.recipient(text) != nil || Commands.ends(text, since: began) != nil
        // Enter on the way does what Enter does.
        case .type(let text, .none):
            return (step.submit || text.contains(where: \.isNewline))
                && isRiskyStep(.press(KeyCombo(modifiers: [], key: "return")), step, goal: goal, on: screen)
        case .press where screen.focused?.node?.isTerminal == true: return false
        case .type(_, let into):
            let field = into.map { FocusedField(role: $0.role, label: $0.label, inPage: $0.node?.inPage == true) }
            // Writing over a longer text loses it.
            if step.kind == .type, into?.role == "AXTextArea", let old = into?.node?.value, !old.isEmpty,
                old.count >= Roles.maxValue || !step.text.hasPrefix(old) { return true }
            return needsConfirmation(task: "", label: into?.label ?? "")
                // In a field of one line, a line break is Enter.
                || (step.submit || into?.role == "AXTextField" && step.text.contains(where: \.isNewline)) && answersDialog("return", field)
        case .press(let combo):
            // Outside a text these delete what is selected: files, mails.
            let inText = screen.focused.map { isTextField($0.role) } ?? false
            if ["del", "delete"].contains(combo.key), !inText { return true }
            if ["space", "return"].contains(combo.key), let focused = screen.focused, !inText,
                needsConfirmation(task: "", label: focused.label) || isHighRisk(focused) || focused.node?.isNameless == true
                    || Self.isAlsoRisky(focused.label) || Self.commits(focused) { return true }
            return needsConfirmationAction(
                task: "", action: action, frontAppName: screen.appNames, focused: screen.focusedField,
                displays: [], dialog: dialog
            )
        // What it takes the thing for decides, as with a button's name.
        case .clickPoint(let x, let y, let target):
            return isRiskyStep(.click(element: Element(id: "", role: "AXButton", label: target, x: 0, y: 0, width: 0, height: 0, enabled: true), x: x, y: y), step, goal: goal, on: screen)
        default: return false
        }
    }

    // MARK: Acting

    private func performOpen(_ action: PlannedAction, _ kind: Proposal.Kind, submit: Bool, on screen: Screen) throws {
        if !options.terminal, isTerminalApp(screen.appNames) {
            switch action {
            case .type, .press: throw HardStop("I don't type into terminals.")
            default: break
            }
        }
        switch action {
        case .click(let element, _, _) where kind == .doubleClick: try desktop.point(at: element, on: screen, count: 2)
        case .click(let element, _, _) where kind == .rightClick: try desktop.point(at: element, on: screen, button: "right")
        case .click(let element, _, _): try desktop.click(element, on: screen)
        case .type(let text, .some(let element)) where element.node?.isTerminal == true:
            typedCommand = try desktop.typeCommand(text, on: screen, allowKeyboard: options.keyboard)
        case .type(let text, .some(let element)): try desktop.type(text, into: element, on: screen, how: kind == .add ? .add : .replace)
        case .type(let text, .none):
            guard screen.focused?.node?.isSecure != true else { throw HardStop("Type passwords yourself.") }
            try desktop.typeAtFocus(text + (kind == .type && submit ? "\n" : ""), on: screen, allowKeyboard: options.keyboard)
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
        guard case .type(let text, .some(let field)) = action, field.node?.isTerminal != true else { return }
        let now = try desktop.read()
        // Some pages put a new field in its place once there is text in it.
        guard now.windowId == before.windowId,
            let same = now.elements.first(where: { $0.node?.ref == field.node?.ref })
                ?? now.focused.flatMap({ isTextField($0.role) && $0.node?.value == text ? $0 : nil }), same.enabled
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
        "right": "right", "home": "home", "end": "end", "pageup": "pageup", "pgup": "pageup",
        "pagedown": "pagedown", "pgdown": "pagedown", "pgdn": "pagedown",
    ]
    // "Page Down", "Page_Down" and "page-down" are the same key.
    let plain = key.count > 1 ? key.filter { !" _-".contains($0) } : key
    let isFunctionKey = key.first == "f" && Int(key.dropFirst()).map { (1...12).contains($0) } == true
    guard let name = keys[plain] ?? (key.count == 1 || isFunctionKey ? key : nil) else { return nil }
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
