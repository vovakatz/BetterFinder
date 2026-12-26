import SwiftUI
import SwiftTerm

/// The terminals of one window, one for each place that can show one. They
/// keep running while they're hidden, until the window closes.
@MainActor
final class WindowTerminals {
    let bottom: TerminalSession
    let rightTop: TerminalSession
    let rightBottom: TerminalSession

    /// Auto Sync starts out as it was saved in `layout`, and changes go there.
    init(layout: WindowLayout) {
        func session(_ place: WindowLayout.TerminalPlace) -> TerminalSession {
            TerminalSession(isFollowing: layout.followingTerminals.contains(place)) { isFollowing in
                if isFollowing {
                    layout.followingTerminals.insert(place)
                } else {
                    layout.followingTerminals.remove(place)
                }
            }
        }
        bottom = session(.bottom)
        rightTop = session(.rightTop)
        rightBottom = session(.rightBottom)
    }

    func end() {
        for session in [bottom, rightTop, rightBottom] { session.end() }
    }
}

@Observable
final class TerminalSession {
    /// Whether the shell goes along to each folder that the file list opens.
    var isFollowing: Bool {
        didSet {
            guard isFollowing != oldValue else { return }
            onFollowingChange(isFollowing)
            if isFollowing { changeDirectory(to: folder) }
        }
    }
    @ObservationIgnored private let onFollowingChange: (Bool) -> Void

    init(isFollowing: Bool, onFollowingChange: @escaping (Bool) -> Void) {
        self.isFollowing = isFollowing
        self.onFollowingChange = onFollowingChange
    }

    /// The folder in the file list, where new shells start.
    @ObservationIgnored var folder = URL.homeDirectory {
        didSet { if isFollowing, folder != oldValue { changeDirectory(to: folder) } }
    }

    @ObservationIgnored var theme: TerminalTheme = .default {
        didSet { if theme != oldValue, let terminalView { theme.apply(to: terminalView) } }
    }

    @ObservationIgnored private var terminalView: ShellTerminalView?
    /// Where the terminal is on screen, if it is.
    @ObservationIgnored private weak var container: TerminalContainer?

    func show(in container: TerminalContainer) {
        self.container = container
        if let terminalView {
            container.terminalView = terminalView
        } else {
            startShell()
        }
    }

    func end() {
        terminalView?.hangUp()
        terminalView = nil
    }

    /// In a new view, so nothing is left of the previous shell, such as the
    /// colors or mouse settings of a program that didn't clean up.
    private func startShell() {
        let hadKeyboard = terminalView.map { $0.window?.firstResponder === $0 } ?? false
        let view = ShellTerminalView(frame: terminalView?.frame ?? .zero)
        view.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        theme.apply(to: view)
        view.onReturnAfterEnd = { [weak self] in self?.startShell() }
        terminalView = view
        container?.terminalView = view
        if hadKeyboard { view.window?.makeFirstResponder(view) }

        view.startProcess(executable: "/bin/zsh", execName: "-zsh", currentDirectory: folder.path)
        ShellProcess.whenEnded(view.process.shellPid) { [weak self, weak view] in
            guard let self, let view, view === terminalView else { return }
            shellEnded()
        }
    }

    private func shellEnded() {
        guard let terminalView else { return }
        if !terminalView.reachedPrompt {
            // A startup file ended it. Another shell would end too, over and
            // over, and the reason may be on screen.
            terminalView.feed(text: "\r\n[Process completed. Press Return to start a new shell.]\r\n")
        } else if container?.window != nil {
            startShell()
        } else {
            // The next one starts when the terminal is shown again.
            self.terminalView = nil
        }
    }

    /// Does nothing while the shell is busy, since whatever is running would get the text.
    private func changeDirectory(to url: URL) {
        guard url.isFileURL, let terminalView, terminalView.isAtPrompt else { return }
        terminalView.send(txt: ShellPrompt.changeDirectory(to: url, clearingInput: terminalView.mayHaveInput))
        terminalView.mayHaveInput = false
    }

    func clearTerminal() {
        terminalView?.clear()
    }
}

final class ShellTerminalView: LocalProcessTerminalView {
    /// Whether anything may have been typed at the prompt. Errs on the side of
    /// true: what a Return does depends on the shell.
    var mayHaveInput = false
    /// Whether the shell has started up far enough to take commands.
    private(set) var reachedPrompt = false
    /// Called if the shell has ended and Return is pressed.
    var onReturnAfterEnd: (() -> Void)?

    var isAtPrompt: Bool { ShellPrompt.isWaiting(shell: process.shellPid, terminal: process.childfd) }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard process.running else {
            if data.contains(13) { onReturnAfterEnd?() }
            return
        }
        if !reachedPrompt { reachedPrompt = isAtPrompt }
        mayHaveInput = true
        super.send(source: source, data: data)
    }

    func hangUp() {
        // Another process can have the number of one that ended.
        if process.running { ShellProcess.hangUp(process.shellPid) }
    }

    /// Clears the screen and what has scrolled away, without disturbing what's running.
    func clear() {
        let terminal = getTerminal()
        // The screen belongs to a full-screen program, which wouldn't know to draw it again.
        guard !terminal.isCurrentBufferAlternate else { return }
        if isAtPrompt {
            // Control-L. The shell clears the screen, and shows the prompt and
            // what's been typed again.
            let hadInput = mayHaveInput
            feed(text: "\u{1b}[3J")
            send(txt: "\u{0c}")
            mayHaveInput = hadInput
        } else {
            // Keeps the line with the cursor, which can be a question or a progress bar.
            let row = terminal.getCursorLocation().y
            feed(text: (row > 0 ? "\u{1b}[\(row)S\u{1b}[\(row)A" : "") + "\u{1b}[3J")
        }
    }
}

/// Holds a terminal while it's on screen. The terminal outlives this.
final class TerminalContainer: NSView {
    var terminalView: ShellTerminalView? {
        didSet {
            guard terminalView !== oldValue else { return }
            if oldValue?.superview === self { oldValue?.removeFromSuperview() }
            guard let terminalView else { return }
            addSubview(terminalView)
            fitTerminal()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitTerminal()
    }

    private func fitTerminal() {
        // It's empty at first. The terminal would wrap all its lines to fit.
        guard bounds.width > 0, bounds.height > 0 else { return }
        terminalView?.frame = bounds
    }
}
