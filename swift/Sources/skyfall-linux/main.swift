import Foundation
import SkyfallCore
import SkyfallLinux
import Synchronization

let usage = """
    Usage: skyfall-linux [--live] [--max-steps N] [--think N] [--keyboard] [--no-terminal] [--check-all] [--careful] [--see never|needed|always] [--rules] "request"
           skyfall-linux stop     end a running request now
           skyfall-linux screen   print what the front window offers
           skyfall-linux --bar    for the bar: requests and answers come as JSON lines;
                                  with --early it gets ready and waits for the request

    Without --live nothing is clicked or typed: it prints the next step.
    --live also needs SKYFALL_LIVE_HOST set to this machine's name.
    --keyboard allows shortcuts and lists that only answer to keys; GNOME asks
    for permission the first time.
    --continue goes on from the last request, if that was within the hour.
    --own-desktop works on a workspace of its own, --my-desktop on yours.
    Without them your words decide, then SKYFALL_OWN_DESKTOP=on.
    --rules plans with word rules instead of the model: quick, simple requests.
    The model comes from SKYFALL_MODEL_ENDPOINT (see README).
    """

/// The bar at the top of the screen, when that is what started this.
nonisolated(unsafe) var bar: Bar?
nonisolated(unsafe) var log: Log?

func fail(_ message: String) -> Never {
    log?.write("failed: \(message)")
    // `exit` would wait for the thread that reads what the bar says.
    if let bar { bar.send("end", [("how", .string("failed")), ("text", .string(message))]); _exit(1) }
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// Unbuffered: an emergency stop must not swallow the log.
func say(_ text: String, terminator: String = "\n") {
    log?.write(text)
    if let bar { return bar.send(text.hasPrefix(" ") ? "note" : "step", [("text", .string(text.trimmingCharacters(in: .whitespaces)))]) }
    FileHandle.standardOutput.write(Data((text + terminator).utf8))
}

/// Run a program that asks the person, since the terminal may be far behind.
/// What it said, or nil when there is no such program.
func helper(_ desktop: LinuxDesktop, _ command: [String], input: String = "", isWindow: Bool) -> (agreed: Bool, text: String)? {
    let process = Process(), output = Pipe(), question = Pipe()
    // It goes away with this program, also on an emergency stop.
    process.executableURL = URL(fileURLWithPath: "/usr/bin/setpriv")
    process.arguments = ["--pdeathsig", "TERM"] + command
    (process.standardOutput, process.standardError, process.standardInput) = (output, FileHandle.nullDevice, question)
    guard desktop.isStartedHere, FileManager.default.isExecutableFile(atPath: command[0]), (try? process.run()) != nil else { return nil }
    try? question.fileHandleForWriting.write(contentsOf: Data(input.utf8))
    try? question.fileHandleForWriting.close()
    if isWindow { desktop.raiseWindow(of: process.processIdentifier) }
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus == 0, text.trimmingCharacters(in: .newlines))
}

/// A plain window with the question.
func dialog(_ desktop: LinuxDesktop, _ arguments: [String]) -> (agreed: Bool, text: String)? {
    helper(desktop, ["/usr/bin/zenity", "--title=Computa", "--width=460"] + arguments, isWindow: true)
}

/// The question at the top of the screen, drawn by our GNOME extension. The
/// first line is the question, the others say more. nil when the extension is
/// not there or the question was taken away, which is never a yes.
func popup(_ desktop: LinuxDesktop, _ question: String, wantsText: Bool = false) -> (agreed: Bool, text: String)? {
    let lines = question.components(separatedBy: "\n")
    let input = JSON.stringify(.array([.string(lines[0]), .array(lines.dropFirst().map { .string($0) }), .bool(wantsText)]))
    guard let reply = helper(desktop, ["/usr/bin/python3", "-I", "-c", popupProgram], input: input, isWindow: false), reply.agreed,
        let answer = JSON.parseOptional(reply.text), let agreed = answer[0]?.boolValue, let text = answer[1]?.stringValue
    else { return nil }
    return (agreed, text)
}

let popupProgram = """
    import json, sys
    from gi.repository import Gio, GLib
    question, details, wants_text = json.load(sys.stdin)
    try:
        reply = Gio.bus_get_sync(Gio.BusType.SESSION, None).call_sync(
            "org.gnome.Shell", "/org/skyfall/Popup", "org.skyfall.Popup", "Ask",
            GLib.Variant("(sasb)", (question, details, wants_text)), GLib.VariantType("(bs)"),
            Gio.DBusCallFlags.NO_AUTO_START, GLib.MAXINT32, None)
    except GLib.Error:
        sys.exit(3)
    print(json.dumps(reply.unpack()))
    """

let environment = ProcessInfo.processInfo.environment
/// In the session's own folder, which is memory: it is gone after logging out.
let conversationFile = environment["XDG_RUNTIME_DIR"].map { URL(fileURLWithPath: "\($0)/skyfall-conversation.json") }
let settingsFolder = environment["HOME"].map { URL(fileURLWithPath: "\($0)/.config/skyfall") }
let lockPath = "\(environment["XDG_RUNTIME_DIR"] ?? "/tmp")/skyfall-linux.pid"
/// What an interruption has to cut off.
let openAIModels = Mutex<[OpenAIModel]>([])
var arguments = Array(CommandLine.arguments.dropFirst())

/// The running instance holds a lock on this file, so a stale number in it is
/// never signalled.
func stopRunning() -> Never {
    let file = open(lockPath, O_RDONLY | O_CLOEXEC)
    guard file >= 0, flock(file, LOCK_EX | LOCK_NB) != 0,
        let pid = (try? String(contentsOfFile: lockPath, encoding: .utf8)).flatMap({ pid_t($0) }), pid > 1
    else { say("Nothing is running."); exit(0) }
    kill(pid, SIGTERM)
    say("Stopped.")
    exit(0)
}

do {
    if arguments == ["stop"] { stopRunning() }
    var options = AgentOptions()
    var goal: [String] = []
    var rules = false, continues = false, isEarly = false, place: Place?
    options.maxSteps = 60
    options.sight = .needed
    options.thinking = 1500
    while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        switch argument {
        case "--live": options.live = true
        case "--keyboard": options.keyboard = true
        case "--rules": rules = true
        case "--continue": continues = true
        case "--own-desktop": place = .own
        case "--my-desktop": place = .theirs
        case "--bar":
            let inbox = Inbox(interrupt: { openAIModels.withLock { $0.forEach { $0.cancel() } } })
            bar = Bar(inbox: inbox) { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) }
        // The bar is open, and the request comes later or never.
        case "--early": isEarly = true
        case "--no-terminal": options.terminal = false
        case "--careful": options.careful = true
        case "--check-all": options.checksEveryClick = true
        case "--see":
            guard let sight = arguments.first.flatMap(AgentOptions.Sight.init) else { fail(usage) }
            options.sight = sight
            arguments.removeFirst()
        case "--max-steps":
            guard let count = arguments.first.flatMap(Int.init), (1...200).contains(count) else { fail(usage) }
            options.maxSteps = count
            arguments.removeFirst()
        // Normally it thinks only after a step went wrong.
        case "--think":
            guard let count = arguments.first.flatMap(Int.init), (0...4000).contains(count) else { fail(usage) }
            options.thinking = count
            arguments.removeFirst()
        case _ where argument.hasPrefix("-"): fail(usage)
        default: goal.append(argument)
        }
    }
    let logging = environment["SKYFALL_LOG"] ?? "on"
    var lock: Int32 = -1
    /// Takes the request from the bar, and the lock for it.
    func begin() {
        if let bar {
            guard let first = readLine().flatMap(JSON.parseOptional), let request = first.get("request")?.stringValue else { fail("The bar sent no request.") }
            (goal, continues) = ([request], first.get("continue")?.boolValue == true)
            Thread.detachNewThread {
                while let line = readLine() { bar.receive(line) }
                // The bar is gone, and with it the person's way to say stop.
                kill(getpid(), SIGTERM)
            }
        }
        guard !goal.isEmpty else { fail(usage) }
        lock = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { fail("Another request is running.") }
        ftruncate(lock, 0)
        _ = "\(getpid())".withCString { write(lock, $0, strlen($0)) }
        if options.live, logging != "off", let settingsFolder {
            log = Log(in: settingsFolder.appendingPathComponent("logs"))
            let built = (try? FileManager.default.attributesOfItem(atPath: Bundle.main.executablePath ?? ""))?[.modificationDate] as? Date
            log?.write("asked: \(goal.joined(separator: " "))")
            log?.write("\(bar == nil ? "from a terminal" : "from the bar")\(continues ? ", goes on from the last request" : ""), terminal "
                + "\(options.terminal ? "on" : "off"), careful \(options.careful ? "on" : "off"), program installed \(built.map { "\($0)" } ?? "?")")
        }
    }
    if options.live { try requireLiveHost(allowed: environment["SKYFALL_LIVE_HOST"]) }
    options.copies = environment["HOME"].map { URL(fileURLWithPath: "\($0)/.local/share/skyfall/before") }
    if !isEarly { begin() }

    var tools = try MCPClient(command: environment["SKYFALL_COMPUTER_USE"] ?? "computer-use-linux")
    installEmergencyStop()
    defer { tools.close() }
    var reader = try ScreenReader()
    defer { reader.close() }
    let desktop = LinuxDesktop(tools: tools, reader: reader, keyboard: options.keyboard)
    desktop.bar = bar
    Desktops.current = desktop
    // Before anything slow, while the terminal is still in front.
    if bar == nil, isatty(0) == 1 {
        desktop.findOwnWindow(
            ancestors: DesktopEntries.ancestors(),
            hidden: (environment["TMUX"] ?? environment["STY"]) != nil && environment["SSH_CONNECTION"] == nil)
    }
    if bar == nil, goal == ["screen"] {
        let screen = try desktop.read()
        say("\(screen.appName): \(screen.title)")
        for element in screen.elements where element.enabled { say("  \(element.role) \"\(element.label)\"") }
        exit(0)
    }
    guard let backend = try ModelBackend.fromEnvironment() else { fail("Set SKYFALL_MODEL_ENDPOINT. See README.") }
    let model = try backend.makeModel()
    _ = try model.ensureReady()
    // Another server may plan: SKYFALL_PLANNER_ENDPOINT, under the same rules
    // about hosts. Picks and points stay with the first one.
    let planner: (any PlannerModel)? = try environment["SKYFALL_PLANNER_ENDPOINT"].map {
        try OpenAIModel(endpoint: $0, profile: .qwen, modelId: environment["SKYFALL_PLANNER_MODEL"],
            apiKey: environment["SKYFALL_PLANNER_API_KEY"], timeout: 120)
    } ?? (model as? OpenAIModel)
    openAIModels.withLock { $0 = [model as? OpenAIModel, planner as? OpenAIModel].compactMap { $0 } }
    func lastConversation() -> Conversation {
        continues ? conversationFile.flatMap { Conversation(file: $0, notOlderThan: 60) } ?? Conversation() : Conversation()
    }
    let isUsuallyApart = environment["SKYFALL_OWN_DESKTOP"] == "on"
    if isEarly {
        if !rules, let planner = planner as? OpenAIModel {
            var last = lastConversation()
            let agent = Agent(desktop: desktop, model: model, options: options, confirm: { _ in false }, log: { _ in })
            // The first question to the model waits until this is through, and would have had to read the same.
            Thread.detachNewThread(agent.prepare(planner, after: last))
            // Kept with this desktop. If the request is for the other one, that starts afresh.
            if last.move(asked: place, isUsuallyApart: isUsuallyApart) == .theirs { agent.lookEarly() }
        }
        begin()
    }
    let watched = log.flatMap { log in planner.map { LoggedPlanner($0, log: log, whole: logging == "full") } }
    var request = goal.joined(separator: " ")
    var conversation = lastConversation()
    // Where it works. The other desktop stays the one where it asks.
    var own: OwnDesktop?, stage = desktop
    let desktopProgram = environment["SKYFALL_DESKTOP_PROGRAM"]
    if place == nil, desktopProgram != nil, !rules { place = (watched ?? planner).flatMap { Place.asked(for: request, planner: $0) } }
    if conversation.move(asked: place, isUsuallyApart: isUsuallyApart) == .own {
        guard let desktopProgram else { fail("I have no workspace of my own here: SKYFALL_DESKTOP_PROGRAM is not set.") }
        do { own = try OwnDesktop(program: desktopProgram) } catch { fail("My own workspace did not start, so I did nothing.\n\(error)") }
    }
    if let own {
        log?.write("on my own workspace")
        // Nobody asks through these from here on.
        if bar != nil { tools.close(); reader.close() }
        tools = try MCPClient(command: environment["SKYFALL_COMPUTER_USE"] ?? "computer-use-linux", environment: own.environment)
        reader = try ScreenReader(environment: own.environment)
        stage = LinuxDesktop(
            tools: tools, reader: reader, apps: DesktopEntries.installed(own.environment), keyboard: options.keyboard, isApart: true,
            launch: { try own.open($0) }, launchWindow: { try own.open($0, newWindow: true) })
        stage.bar = bar
        Desktops.current = stage
    }
    bar?.send("desktop", [("own", .bool(own != nil))])
    let agent = Agent(
        desktop: stage, model: model, options: options,
        confirm: { step in
            // The word rules only name the step.
            let question = step.first?.isLowercase == true ? "May I \(step)?" : step
            if let bar {
                let agreed = bar.ask(question).agreed
                log?.write("asked: \(question)\n\(agreed ? "yes" : "no, or something else instead")")
                return agreed
            }
            // Only a person at a terminal can agree.
            guard isatty(0) == 1 else { return false }
            if let reply = popup(desktop, question) ?? dialog(desktop, [
                "--question", "--no-markup", "--default-cancel", "--ok-label=Yes, do it", "--cancel-label=No, stop", "--text=\(question)",
            ]) {
                say("Asked: \(question) \(reply.agreed ? "yes" : "no")")
                return reply.agreed
            }
            desktop.raiseOwnWindow()
            // What was typed before the question does not answer it.
            tcflush(0, TCIFLUSH)
            say("\(question)\nType yes to go on: ", terminator: "")
            return readLine()?.lowercased() == "yes"
        },
        log: { say($0) }
    )
    let inbox = bar?.inbox ?? Inbox()
    func ask(_ question: String) -> String? {
        if let bar { return Optional(bar.ask(question, wantsText: true)).flatMap { $0.agreed ? $0.text : nil } }
        guard isatty(0) == 1 else { return nil }
        // This one shows markup, which a "<" would break.
        let shown = question.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        if let reply = popup(desktop, question, wantsText: true) ?? dialog(desktop, ["--entry", "--text=\(shown)"]) {
            say("\(question)\n> \(reply.text)")
            return reply.agreed ? reply.text : nil
        }
        desktop.raiseOwnWindow()
        tcflush(0, TCIFLUSH)
        say("\(question)\n> ", terminator: "")
        return readLine()
    }
    let memory = environment["SKYFALL_MEMORY"] == "off" ? nil : settingsFolder.map {
        Memory(file: $0.appendingPathComponent("memory"), cancel: { openAIModels.withLock { $0.forEach { $0.cancel() } } })
    }
    var outcome: Outcome
    while true {
        if let planner = watched ?? planner, !rules {
            outcome = agent.run(
                request, planner: planner, after: conversation, inbox: inbox, memory: memory,
                remember: {
                    conversation = $0
                    if options.live, bar != nil || continues, let conversationFile { conversation.save(to: conversationFile) }
                }, answer: ask)
        } else {
            outcome = agent.run(request)
        }
        // Something said in its last moment is the next request.
        let words = inbox.take()
        guard !words.isEmpty else { break }
        request = words.joined(separator: "\n")
    }
    var left: [String] = []
    if let own {
        if case .stopped = outcome, own.windows() == nil {
            outcome = .stopped("My workspace was closed, and with it the windows there.")
        }
        own.closeIfEmpty()
        left = own.windows() ?? []
        if bar == nil, !left.isEmpty { say("Still open on my workspace: \(left.joined(separator: ", "))") }
    }
    func learnQuirks() {
        guard let memory, let planner = watched ?? planner else { return }
        let news = memory.learnQuirks(from: outcome, planner: planner)
        guard !news.isEmpty else { return }
        if let bar { bar.send("learned", [("text", .string(news.joined(separator: "\n")))]) } else { say(news.joined(separator: "\n")) }
        log?.write(news.joined(separator: "\n"))
    }
    if let bar {
        let (how, text) = switch outcome {
        case .finished: ("finished", "")
        case .answered(let answer): ("finished", answer)
        case .preview(let step): ("finished", step)
        case .stopped(let reason): ("stopped", reason)
        }
        tools.close()
        reader.close()
        log?.write("\(how): \(text)")
        // The next request need not wait for the rest.
        flock(lock, LOCK_UN)
        bar.send("end", [("how", .string(how)), ("text", .string(text)), ("left", .array(left.map { .string($0) }))])
        learnQuirks()
        _exit(0)
    } else {
        switch outcome {
        case .finished: say("Finished.")
        case .answered(let answer):
            say("Finished: \(answer)")
            learnQuirks()
        case .preview(let step): say("Next step (preview, nothing done): \(step)")
        case .stopped(let reason):
            say("Stopped: \(reason)")
            exit(2)
        }
    }
    tools.close()
    reader.close()
    // Foundation on Linux may trap while it takes a used URLSession apart.
    withExtendedLifetime((model, planner)) { exit(0) }
} catch {
    fail("\(error)")
}
