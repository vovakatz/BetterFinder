import Foundation

/// Typing commands into a shell without disturbing what it's doing.
nonisolated enum ShellPrompt {
    /// Whether the shell is waiting for a command. False while it runs one, even
    /// a loop of its own, and while another program has the terminal.
    static func isWaiting(shell: pid_t, terminal: Int32) -> Bool {
        guard shell > 0, terminal >= 0, tcgetpgrp(terminal) == shell else { return false }
        // The shell reads each key itself while a command is being typed. It
        // goes back to whole lines to run one.
        var settings = termios()
        return tcgetattr(terminal, &settings) == 0 && settings.c_lflag & tcflag_t(ICANON) == 0
    }

    /// What to type to go to `folder`. `clearingInput` first drops anything
    /// that's been typed already, or it would run together with this.
    static func changeDirectory(to folder: URL, clearingInput: Bool) -> String {
        // Control-C, because Control-U leaves the earlier lines of a command
        // that was typed over several. The space keeps this out of the history.
        (clearingInput ? "\u{03}" : "") + " cd \(quote(folder.path))\n"
    }

    /// A shell acts on control characters as they're typed, even inside
    /// quotes, so they're written as escapes.
    private static func quote(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let escaped = text.unicodeScalars.map { scalar in
            switch scalar {
            case "\\", "'": "\\\(scalar)"
            case _ where scalar.value < 0x20 || scalar.value == 0x7f: String(format: "\\x%02x", scalar.value)
            default: String(scalar)
            }
        }
        return "$'" + escaped.joined() + "'"
    }
}
