import Foundation

/// What a command or a script does beyond the task, as far as its text tells.
/// A click on "Send", "Pay" or "Close" is asked about, so the same thing done
/// by a command has to be.
enum Commands {
    private static let sending: [NSRegularExpression] = [
        // With data for the other side, or another verb than GET. Case counts: curl -D only reads.
        #"\bcurl\b(?![^|;&]*\s(-G|--get)\b)[^|;&]*?\s(-[A-Za-z]*[dFT](\s|['"@=$]|$)|-d\S|--(data|json|form|upload-file)|(-[A-Za-z]*X|--request)[\s=]*['"]?(?i:POST|PUT|PATCH|DELETE))"#,
        #"\bwget\b[^|;&]*?\s--(post-|body-|method)"#, #"\b(http|https|xh)\s+(-\S+\s+)*(?i:POST|PUT|PATCH|DELETE)\b"#,
        #"\.(post|put|patch|delete)\s*\(\s*(url|f?r?['"]https?:|[\w.]*(url|base|host|api|site|root)\w*\b)"#, #"\b(requests|httpx|session|client|axios|http)\.(post|put|patch|delete)\s*\("#,
        #"\b(urlopen|Request)\s*\([^)]*?,\s*(data\s*=\s*)?(?!timeout|headers|context|None)[\w'"b]"#, #"\bmethod\s*[=:]\s*['"](?i:POST|PUT|PATCH|DELETE)\b"#, #"\.request\(\s*['"](?i:POST|PUT|PATCH|DELETE)\b"#,
        // Mail, code, files.
        #"(^|[\s;|&])(sendmail|msmtp|mutt|mailx?|swaks)\s+\S"#, #"\bsmtplib\b"#, #"\bgit\s+(-\S+\s+)*push\b"#, #"\bgh\s+\w+\s+(create|comment|merge|close|delete|edit|review)\b"#,
        #"\b(scp|rsync)\b[^|;&\n]*\s[\w.@-]+:\S*\s*($|[|;&\n])"#, #"\b(npm|cargo|yarn)\s+publish\b"#, #"\btwine\s+upload\b"#, #"\b(docker|podman)\s+push\b"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .anchorsMatchLines) }

    private static func first(_ search: NSRegularExpression, in text: String) -> String? {
        let whole = text as NSString
        guard let match = search.firstMatch(in: text, range: NSRange(location: 0, length: whole.length)) else { return nil }
        return whole.substring(with: match.range(at: match.numberOfRanges > 1 ? 1 : 0))
    }

    private static let address = try? NSRegularExpression(pattern: #"https?://([^\s/'"$?#{}<>\\]+)"#, options: .caseInsensitive)

    /// Whom it sends something to, "another computer" when it doesn't say; nil
    /// when it only reads, or nothing leaves.
    static func recipient(_ command: String) -> String? {
        // A line that goes on in the next is one.
        let text = command.replacingOccurrences(of: "\\\n", with: " ")
        guard sending.contains(where: { $0.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil }) else { return nil }
        return address.flatMap { first($0, in: text) } ?? "another computer"
    }

    /// Where a command begins: at the start, after another, in a loop or a group.
    private static let start = #"(?:^|[;|&(`{]|\b(?:do|then|else|xargs(?:\s+-\S+)*|nohup|exec)\s)[ \t]*"#
    private static let ending: [NSRegularExpression] = [
        start + #"(?:pkill|killall)\s+(?!-(?:0|l)\b)(?:-\S+\s+)*['"]?([^\s;|&'"]+)"#, start + #"fuser\s+(?:[^;|&\n]*\s)?-\w*k"#,
        start + #"systemctl\s+(?:-\S+\s+)*(?:stop|restart|try-restart|reload-or-restart|kill|disable|mask|isolate|poweroff|reboot|suspend|hibernate)\b\s*(?:-\S+\s+)*([^\s;|&]*)"#,
        start + #"service\s+(\S+)\s+(?:stop|restart)\b"#, start + #"(?:docker|podman)\s+(?:compose\s+|container\s+)?(?:stop|kill|restart|rm|down)\b"#,
        start + #"(?:shutdown|reboot|poweroff|halt|gnome-session-quit)\b"#, start + #"loginctl\s+(?:terminate|kill)-"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .anchorsMatchLines) }
    private static let kill = try? NSRegularExpression(pattern: start + #"kill\s+(?!-(?:0|l|L)\b)([^;|&\n]+)"#, options: .anchorsMatchLines)
    /// What finds programs by their name or port, whoever started them.
    private static let lookup = try? NSRegularExpression(pattern: #"\b(?:lsof|pgrep|pidof|fuser|netstat|ss|ps\s+-?(?:[a-z]*[aex]))\b"#)

    /// Seconds since the computer started, as /proc counts them.
    static func uptime() -> Double {
        (try? String(contentsOfFile: "/proc/uptime", encoding: .utf8)).flatMap { $0.split(separator: " ").first.flatMap { Double($0) } } ?? 0
    }

    /// The program with this number, if it ran before then.
    private static func program(_ pid: Int, before: Double) -> String? {
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let end = stat.lastIndex(of: ")"),
            let name = stat.firstIndex(of: "(").map({ String(stat[stat.index(after: $0)..<end]) }) else { return nil }
        // Fields count from the state on, the third; the start is the 22nd, in hundredths.
        let fields = stat[stat.index(after: end)...].split(separator: " ")
        guard fields.count > 19, let ticks = Double(fields[19]) else { return name }
        return ticks / 100 < before ? name : nil
    }

    /// The program it ends that ran before `since`, or may have; nil when it
    /// ends none, or only what was started since.
    static func ends(_ command: String, since: Double) -> String? {
        let whole = NSRange(location: 0, length: (command as NSString).length)
        for search in ending where search.firstMatch(in: command, range: whole) != nil {
            let name = search.numberOfCaptureGroups > 0 ? first(search, in: command) ?? "" : ""
            return name.isEmpty || name.hasPrefix("$") ? "another program" : name
        }
        for match in kill?.matches(in: command, range: whole) ?? [] {
            let targets = (command as NSString).substring(with: match.range(at: 1)).split(whereSeparator: \.isWhitespace)
            for case let pid? in targets.map({ Int($0) }) where pid > 0 {
                if let name = program(pid, before: since) { return name }
            }
            if targets.contains(where: { $0.contains("$") && !$0.hasPrefix("$!") || $0.contains("`") }), let lookup, first(lookup, in: command) != nil {
                return "another program"
            }
        }
        // The numbers come through a pipe.
        if let piped = try? NSRegularExpression(pattern: #"\bxargs\b[^;|&\n]*\bkill\b"#), first(piped, in: command) != nil { return "another program" }
        return nil
    }
}
