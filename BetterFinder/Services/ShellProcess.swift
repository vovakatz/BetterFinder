import Foundation

nonisolated enum ShellProcess {
    /// Ends the shell the way closing a Terminal window does. It passes this
    /// on to what it's running. Interactive shells ignore SIGTERM.
    static func hangUp(_ shell: pid_t) {
        // 0 would mean BetterFinder itself.
        guard shell > 0 else { return }
        kill(shell, SIGHUP)
    }

    /// Runs `action` once the shell has ended.
    @MainActor static func whenEnded(_ shell: pid_t, _ action: @escaping @MainActor () -> Void) {
        let source = DispatchSource.makeProcessSource(identifier: shell, eventMask: .exit, queue: .global())
        source.setEventHandler {
            source.cancel()
            // Or it stays in the list of processes until BetterFinder quits.
            var status: Int32 = 0
            while waitpid(shell, &status, 0) == -1, errno == EINTR {}
            Task { @MainActor in action() }
        }
        source.activate()
    }
}
