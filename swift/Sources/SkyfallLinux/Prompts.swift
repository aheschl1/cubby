import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// System prompts: passwords and permissions are the person's to give
//
// GNOME draws polkit and keyring prompts inside the shell. The window list
// does not have them and still names the app below as focused, so the shell's
// own accessibility tree is asked. Portal and keyring dialogs of other
// processes are windows, told by their owner.
// ---------------------------------------------------------------------------

public enum Prompts {
    /// Parts of the names of programs whose windows ask for a password or a
    /// permission. Linux cuts process names at 15 characters.
    static let owners = [
        "xdg-desktop-por", "impl.portal", "gcr-prompter", "gcr4-", "askpass", "ssh-askpas", "pinentry", "polkit",
        "policykit", "keyring", "kwallet", "ksecretd", "seahorse", "screenlocker", "screensaver", "gnome-shell",
        "gnome-initial-s", "gnome-initial-setup",
    ]

    static func isPromptOwner(_ names: [String?]) -> Bool {
        names.contains { name in
            guard let name = name?.lowercased() else { return false }
            return owners.contains { name.contains($0) }
        }
    }

    /// The process name behind a window.
    static func processName(_ pid: Int32) -> String? {
        (try? String(contentsOfFile: "/proc/\(pid)/comm", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
