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
            where file.hasSuffix(".desktop") && seen.insert(file).inserted {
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

    /// Start an app the way its launcher icon does.
    public static func launch(_ app: AppRef) throws {
        guard let file = app.url else { throw SkyfallError("\(app.name) has no launcher.") }
        let process = Process()
        // `gio launch` ends before some of these apps got its message, and
        // then no window opens.
        let activates = (try? String(contentsOfFile: file, encoding: .utf8))?
            .split(separator: "\n").contains("DBusActivatable=true") == true
        process.executableURL = URL(fileURLWithPath: activates ? "/usr/bin/gapplication" : "/usr/bin/gio")
        process.arguments = ["launch", activates ? URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent : file]
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = activates ? errors : FileHandle.nullDevice
        // The app outlives this process and must not learn its settings.
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("SKYFALL_") }
        try process.run()
        // This one only passes the message on, and says when nobody took it.
        guard activates else { return }
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SkyfallError("\(app.name) did not start: \(said.prefix(300))") }
    }
}
