import SwiftUI
import SwiftTerm

@Observable
class TerminalSession {
    var terminalView: ShellTerminalView?

    func start(in directory: URL) {
        terminalView?.startProcess(
            executable: "/bin/zsh",
            execName: "-zsh",
            currentDirectory: directory.path
        )
    }

    /// Does nothing while the shell is busy, since whatever is running would get the text.
    func changeDirectory(to url: URL) {
        guard url.isFileURL, let terminalView,
              ShellPrompt.isWaiting(shell: terminalView.process.shellPid, terminal: terminalView.process.childfd) else { return }
        terminalView.send(txt: ShellPrompt.changeDirectory(to: url, clearingInput: terminalView.mayHaveInput))
        terminalView.mayHaveInput = false
    }

    func clearTerminal() {
        terminalView?.send(txt: "\u{03}")
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            terminalView?.send(txt: "clear\n")
        }
    }

    func stop() {
        terminalView?.terminate()
        terminalView = nil
    }
}

final class ShellTerminalView: LocalProcessTerminalView {
    /// Whether anything may have been typed at the prompt. Errs on the side of
    /// true: what a Return does depends on the shell.
    var mayHaveInput = false

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        mayHaveInput = true
        super.send(source: source, data: data)
    }
}
