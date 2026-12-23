import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// Installed apps: .desktop files
// ---------------------------------------------------------------------------

public enum DesktopEntries {
    /// "org.gnome.TextEditor.desktop" and "org.gnome.texteditor" are one app.
    static func bareId(_ id: String) -> String {
        let id = id.lowercased()
        return id.hasSuffix(".desktop") ? String(id.dropLast(8)) : id
    }

    public static func installed(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [AppRef] {
        let home = environment["XDG_DATA_HOME"] ?? "\(environment["HOME"] ?? "")/.local/share"
        let system = environment["XDG_DATA_DIRS"] ?? "/usr/local/share:/usr/share:/var/lib/snapd/desktop"
        let folders = ([home] + system.split(separator: ":").map(String.init)).map { "\($0)/applications" }
        return read(folders, desktop: environment["XDG_CURRENT_DESKTOP"] ?? "")
    }

    /// The first folder that has an id wins, also when it hides the app.
    static func read(_ folders: [String], desktop: String) -> [AppRef] {
        var seen: Set<String> = []
        var apps: [AppRef] = []
        for folder in folders {
            for file in ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
            // It does not start itself.
            where file.hasSuffix(".desktop") && file != "skyfall.desktop" && seen.insert(file).inserted {
                guard let text = try? String(contentsOfFile: "\(folder)/\(file)", encoding: .utf8),
                    let name = visibleName(text, desktop: desktop)
                else { continue }
                apps.append(AppRef(bundleId: file, name: name, url: "\(folder)/\(file)"))
            }
        }
        return apps
    }

    static func visibleName(_ text: String, desktop: String) -> String? {
        var entry: [String: String] = [:]
        var inside = false
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("[") { inside = line == "[Desktop Entry]"; continue }
            guard inside, !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            if entry[key] == nil { entry[key] = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces) }
        }
        let desktops = Set(desktop.split(separator: ":").map(String.init))
        func lists(_ key: String) -> Bool? {
            entry[key].map { !desktops.isDisjoint(with: $0.split(separator: ";").map(String.init)) }
        }
        guard entry["Type"] == "Application", entry["NoDisplay"] != "true", entry["Hidden"] != "true",
            lists("OnlyShowIn") ?? true, !(lists("NotShowIn") ?? false)
        else { return nil }
        return entry["Name"]
    }

    /// Spoken names for whichever of these is installed.
    static func aliases(_ apps: [AppRef]) -> [String: String] {
        func first(_ names: [String]) -> String? {
            names.first { name in apps.contains { $0.name.lowercased() == name } }
        }
        var aliases: [String: String] = [:]
        if let browser = first(["firefox", "google chrome", "chromium", "brave", "web"]) { aliases["browser"] = browser }
        if let mail = first(["thunderbird", "thunderbird mail", "evolution", "geary"]) {
            for spoken in ["email", "e-mail", "email app", "mail", "mail app"] { aliases[spoken] = mail }
        }
        if let files = first(["files", "dolphin", "nemo"]) { aliases["file manager"] = files }
        if let terminal = first(["terminal", "ptyxis", "console", "konsole", "ghostty"]) { aliases["terminal"] = terminal }
        return aliases.filter { $0.key != $0.value }
    }

    /// The command behind "New Window" in the menu of an app's icon.
    static func newWindowCommand(_ entry: String) -> [String]? {
        guard let action = entry.components(separatedBy: "[Desktop Action ").dropFirst().first(where: { $0.hasPrefix("new-window]") }),
            let line = action.components(separatedBy: "\n[")[0].split(separator: "\n").first(where: { $0.hasPrefix("Exec=") })
        else { return nil }
        return line.dropFirst(5).split(separator: " ").map(String.init).filter { !$0.hasPrefix("%") }
    }

    /// Another window of an app that is already open.
    public static func launchWindow(_ app: AppRef) throws {
        guard let file = app.url, let entry = try? String(contentsOfFile: file, encoding: .utf8), let command = newWindowCommand(entry)
        else { throw SkyfallError("\(app.name) opens no second window.") }
        try startApart(["/usr/bin/env"] + command)
    }

    /// Run by the session's service manager, as GNOME does with what is
    /// clicked in its dock: with the desktop's own environment, not that of
    /// the shell this runs in, and without a tie to its terminal.
    private static func startApart(_ command: [String]) throws {
        // Until its last process ends, since launchers end at once.
        try run("/usr/bin/systemd-run", ["--user", "--quiet", "--collect", "--property=ExitType=cgroup", "--"] + command)
    }

    /// Wait for a program that starts something, and throw what it complains of.
    private static func run(_ program: String, _ arguments: [String]) throws {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        (process.standardInput, process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, errors)
        try process.run()
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SkyfallError("it did not start: \(said.prefix(300))") }
    }

    /// The processes that started this one, nearest first.
    public static func ancestors() -> [Int32] {
        var found: [Int32] = [], pid = getppid()
        while pid > 1, found.count < 40, let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
            // The name before it may hold spaces and brackets.
            let parent = stat.components(separatedBy: ") ").last?.split(separator: " ").dropFirst().first.flatMap({ Int32($0) }) {
            found.append(pid)
            pid = parent
        }
        return found
    }

    /// Start an app the way its launcher icon does.
    public static func launch(_ app: AppRef) throws {
        guard let file = app.url else { throw SkyfallError("\(app.name) has no launcher.") }
        // `gio launch` ends before some of these apps got its message, and
        // then no window opens.
        guard (try? String(contentsOfFile: file, encoding: .utf8))?.split(separator: "\n").contains("DBusActivatable=true") == true
        else { return try startApart(["/usr/bin/gio", "launch", file]) }
        // This one only passes the message on, and says when nobody took it.
        try run("/usr/bin/gapplication", ["launch", URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent])
    }
}
