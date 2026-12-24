import Foundation

/// Copies of the files that a command names, from just before it runs: a
/// script with a mistake can empty the very file it was to change. A file
/// that a command only finds by itself, such as with a pattern, is not known
/// here.
struct Before {
    static let maxSets = 30, maxFiles = 20, maxSize = 50_000_000
    /// Not even the person's own copy of these.
    private static let secret = ["/.ssh/", "/.gnupg/", "/keyrings/"]

    struct Kept {
        let file: URL, copy: URL
        let modified: Date?
        /// Changed, or gone.
        var isChanged: Bool { Before.modified(file) != modified }
    }

    private(set) var kept: [Kept] = []
    private var folder: URL?

    private static func modified(_ file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    /// Existing files that the text names, in full or from one of `folders`.
    static func files(in command: String, from folders: [URL], home: URL) -> [URL] {
        // In quotes a name may hold spaces, elsewhere it has a backslash before them.
        let pattern = #""([^"\n]+)"|'([^'\n]+)'|((?:\\.|[^\s"'<>|;&(),=\\])+)"#
        guard let search = try? NSRegularExpression(pattern: pattern) else { return [] }
        let whole = command as NSString
        var found: [URL] = []
        for match in search.matches(in: command, range: NSRange(location: 0, length: whole.length)) {
            guard let part = (1...3).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }) else { continue }
            var name = whole.substring(with: part)
            if match.range(at: 3).location != NSNotFound { name = name.replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression) }
            for prefix in ["~/", "$HOME/", "${HOME}/"] where name.hasPrefix(prefix) { name = home.path + "/" + name.dropFirst(prefix.count) }
            // One in the quotes of another, as in: python3 -c "open('a')"
            if match.range(at: 3).location == NSNotFound, name.contains(where: { "\"' ".contains($0) }) {
                found += Self.files(in: name.replacingOccurrences(of: "\\\"", with: "\""), from: folders, home: home).filter { !found.contains($0) }
            }
            for folder in name.hasPrefix("/") ? [URL(fileURLWithPath: "/")] : folders {
                let file = folder.appendingPathComponent(name).standardizedFileURL.resolvingSymlinksInPath()
                guard file.path.hasPrefix(home.path + "/"), !secret.contains(where: file.path.contains), !found.contains(file),
                    let facts = try? FileManager.default.attributesOfItem(atPath: file.path), facts[.type] as? FileAttributeType == .typeRegular,
                    let size = facts[.size] as? Int, size > 0, size <= maxSize else { continue }
                found.append(file)
            }
        }
        return Array(found.prefix(maxFiles))
    }

    /// Where the shells of the person's terminals are now.
    static func shellFolders() -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        let folders = all.filter { Int($0) != nil }.compactMap { pid -> String? in
            // After the name, in brackets: state, parent, group, session, terminal.
            guard let line = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let end = line.lastIndex(of: ")"),
                case let facts = line[line.index(after: end)...].split(separator: " "), facts.count > 4, facts[4] != "0" else { return nil }
            return try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/cwd")
        }
        return Set(folders).sorted().map { URL(fileURLWithPath: $0) }
    }

    init(_ command: String, in store: URL, from folders: [URL], home: URL) {
        let files = Self.files(in: command, from: folders, home: home).filter { !$0.path.hasPrefix(store.path + "/") }, manager = FileManager.default
        guard !files.isEmpty else { return }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH-mm-ss.SSS"
        let folder = store.appendingPathComponent(stamp.string(from: Date()))
        self.folder = folder
        guard (try? manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil else { return }
        for (index, file) in files.enumerated() {
            let isTaken = files[..<index].contains { $0.lastPathComponent == file.lastPathComponent }
            let copy = folder.appendingPathComponent((isTaken ? "\(index) " : "") + file.lastPathComponent), modified = Self.modified(file)
            if (try? manager.copyItem(at: file, to: copy)) != nil { kept.append(Kept(file: file, copy: copy, modified: modified)) }
        }
        let sets = ((try? manager.contentsOfDirectory(atPath: store.path)) ?? [])
            .filter { $0.range(of: #"^\d{4}-\d\d-\d\d \d\d-\d\d-\d\d\.\d{3}$"#, options: .regularExpression) != nil }.sorted()
        for old in sets.dropLast(Self.maxSets) { try? manager.removeItem(at: store.appendingPathComponent(old)) }
    }

    /// What the planner hears of it when the command is through. Copies of
    /// what it left alone go again.
    func news() -> String {
        let changed = kept.filter(\.isChanged)
        for one in kept where !one.isChanged { try? FileManager.default.removeItem(at: one.copy) }
        if changed.isEmpty, let folder { try? FileManager.default.removeItem(at: folder) }
        return changed.isEmpty ? "" : " -> changed " + changed.map { "\($0.file.path) (as it was before: \"\($0.copy.path)\")" }.joined(separator: ", ")
    }
}
