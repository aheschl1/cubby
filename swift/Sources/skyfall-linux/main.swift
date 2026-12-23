import Foundation
import SkyfallCore
import SkyfallLinux

let usage = """
    Usage: skyfall-linux [--live] [--max-steps N] [--think N] [--keyboard] [--no-terminal] [--check-all] [--see never|needed|always] [--rules] "request"
           skyfall-linux stop     end a running request now
           skyfall-linux screen   print what the front window offers

    Without --live nothing is clicked or typed: it prints the next step.
    --live also needs SKYFALL_LIVE_HOST set to this machine's name.
    --keyboard allows shortcuts and lists that only answer to keys; GNOME asks
    for permission the first time.
    --rules plans with word rules instead of the model: quick, simple requests.
    The model comes from SKYFALL_MODEL_ENDPOINT (see README).
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// Unbuffered: an emergency stop must not swallow the log.
func say(_ text: String, terminator: String = "\n") {
    FileHandle.standardOutput.write(Data((text + terminator).utf8))
}

let lockPath = "\(ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"] ?? "/tmp")/skyfall-linux.pid"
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
    var rules = false
    options.maxSteps = 60
    options.sight = .needed
    options.thinking = 1500
    while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        switch argument {
        case "--live": options.live = true
        case "--keyboard": options.keyboard = true
        case "--rules": rules = true
        case "--no-terminal": options.terminal = false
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
    guard !goal.isEmpty else { fail(usage) }
    if options.live { try requireLiveHost(allowed: ProcessInfo.processInfo.environment["SKYFALL_LIVE_HOST"]) }

    let lock = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { fail("Another request is running.") }
    ftruncate(lock, 0)
    _ = "\(getpid())".withCString { write(lock, $0, strlen($0)) }

    let tools = try MCPClient(
        command: ProcessInfo.processInfo.environment["SKYFALL_COMPUTER_USE"] ?? "computer-use-linux"
    )
    installEmergencyStop()
    defer { tools.close() }
    let reader = try ScreenReader()
    defer { reader.close() }
    let desktop = LinuxDesktop(tools: tools, reader: reader, keyboard: options.keyboard)
    Desktops.current = desktop
    if goal == ["screen"] {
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
    let environment = ProcessInfo.processInfo.environment
    let planner: (any PlannerModel)? = try environment["SKYFALL_PLANNER_ENDPOINT"].map {
        try OpenAIModel(endpoint: $0, profile: .qwen, modelId: environment["SKYFALL_PLANNER_MODEL"],
            apiKey: environment["SKYFALL_PLANNER_API_KEY"], timeout: 120)
    } ?? (model as? OpenAIModel)
    let agent = Agent(
        desktop: desktop, model: model, options: options,
        confirm: { step in
            // Only a person at a terminal can agree.
            guard isatty(0) == 1 else { return false }
            say("About to \(step). Type yes to go on: ", terminator: "")
            return readLine()?.lowercased() == "yes"
        },
        log: { say($0) }
    )
    let request = goal.joined(separator: " ")
    let outcome: Outcome
    if let planner, !rules {
        outcome = agent.run(request, planner: planner, answer: { question in
            guard isatty(0) == 1 else { return nil }
            say("\(question)\n> ", terminator: "")
            return readLine()
        })
    } else {
        outcome = agent.run(request)
    }
    switch outcome {
    case .finished: say("Finished.")
    case .answered(let answer): say("Finished: \(answer)")
    case .preview(let step): say("Next step (preview, nothing done): \(step)")
    case .stopped(let reason):
        say("Stopped: \(reason)")
        exit(2)
    }
    tools.close()
    reader.close()
    // Foundation on Linux may trap while it takes a used URLSession apart.
    withExtendedLifetime((model, planner)) { exit(0) }
} catch {
    fail("\(error)")
}
