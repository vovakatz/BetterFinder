import Foundation

/// Finds out which folders the user's shell looks for tools in. Apps opened
/// from Finder get a short `PATH`, without Homebrew's folder for example.
nonisolated enum LoginShell {
    private static let resolvedPath = Task.detached(priority: .userInitiated) {
        var user = passwd(), result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        getpwuid_r(getuid(), &user, &buffer, buffer.count, &result)
        let shell = result.flatMap { $0.pointee.pw_shell.map { String(cString: $0) } } ?? "/bin/zsh"
        return await readPath(from: shell) ?? fallback
    }

    /// The `PATH` that Terminal would have. Read once, when it's first needed.
    static func path() async -> String { await resolvedPath.value }

    private static var fallback: String {
        let current = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let known = current.split(separator: ":").map(String.init)
        let common = ["/opt/homebrew/bin", "/usr/local/bin"].filter { !known.contains($0) && access($0, F_OK) == 0 }
        return (known + common).joined(separator: ":")
    }

    /// Nil if the shell doesn't say within `timeout`.
    static func readPath(from shell: String, timeout: TimeInterval = 5) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = Date.now.addingTimeInterval(timeout)
                // `PATH` can be set in files that are only for login shells or
                // only for interactive ones. Not every shell can be both.
                for options in [["-l", "-i"], ["-l"], []] where deadline > .now {
                    if let path = ask(shell, options: options, deadline: deadline) {
                        return continuation.resume(returning: path)
                    }
                }
                continuation.resume(returning: nil)
            }
        }
    }

    private static func ask(_ shell: String, options: [String], deadline: Date) -> String? {
        // Startup files can print things too. `printenv` works in every shell,
        // while some don't separate the folders in `$PATH` with colons.
        let marker = "__BetterFinder_\(UUID().uuidString)__"
        let command = "printf %s \(marker); /usr/bin/printenv PATH; printf %s \(marker)"
        let output = Pipe()

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A session of its own, or an interactive shell could try to take over
        // the terminal that the app was started from.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var argv: [UnsafeMutablePointer<CChar>?] = ([shell] + options + ["-c", command]).map { strdup($0) }
        argv.append(nil)
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let error = posix_spawn(&pid, shell, &actions, &attributes, argv, environ)
        try? output.fileHandleForWriting.close()
        guard error == 0 else { return nil }
        defer {
            // It's done, or stuck.
            kill(-pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        }

        // Only up to the second marker, since a program that a startup file
        // left running can keep the output open.
        let descriptor = output.fileHandleForReading.fileDescriptor
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, Int32(remaining * 1000) + 1)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            received.append(contentsOf: buffer[..<count])

            let parts = String(decoding: received, as: UTF8.self).components(separatedBy: marker)
            if parts.count >= 3 {
                let path = parts[1].trimmingCharacters(in: .newlines)
                return path.isEmpty ? nil : path
            }
        }
    }
}
