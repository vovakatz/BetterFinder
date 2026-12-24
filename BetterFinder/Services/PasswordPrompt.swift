import Foundation

/// Runs a command-line tool and types a password when it asks for one. Other
/// processes can read a tool's arguments, but not what is typed to it.
nonisolated enum PasswordPrompt {
    static func run(_ path: String, arguments: [String], password: String) async -> ProcessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runBlocking(path, arguments: arguments, password: password))
            }
        }
    }

    private static func runBlocking(_ path: String, arguments: [String], password: String) -> ProcessResult {
        // Tools ask on their controlling terminal, not on standard input, so
        // give the tool a terminal of its own.
        let terminal = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard terminal >= 0 else { return failure(errno) }
        let terminalHandle = FileHandle(fileDescriptor: terminal, closeOnDealloc: true)
        var name = [CChar](repeating: 0, count: 128)
        guard grantpt(terminal) == 0, unlockpt(terminal) == 0, ptsname_r(terminal, &name, name.count) == 0 else {
            return failure(errno)
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Held open from the start, so reading the other end waits for the tool.
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, name, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        // A session's controlling terminal is the first one it opens, but
        // opening it above doesn't count. The shell opens it, then becomes the tool.
        let shell = "/bin/sh"
        let script = "terminal=$1; shift; exec \"$@\" <\"$terminal\""
        let command = [shell, "-c", script, shell, String(cString: name), path] + arguments
        var argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) }
        argv.append(nil)
        defer { argv.forEach { free($0) } }

        var pid: pid_t = 0
        let error = posix_spawn(&pid, shell, &actions, &attributes, argv, environ)
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()
        guard error == 0 else { return failure(error) }

        // All three have to be read as they fill up, or the tool stops.
        let errorOutput = Output()
        let group = DispatchGroup()
        group.enter()
        Thread.detachNewThread { [group] in
            errorOutput.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        Thread.detachNewThread { [group] in
            answerPrompt(on: terminalHandle.fileDescriptor, with: password)
            group.leave()
        }
        let output = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()

        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        let signal = status & 0x7f
        return ProcessResult(
            stdout: String(decoding: output, as: UTF8.self),
            stderr: String(decoding: errorOutput.data, as: UTF8.self),
            exitCode: signal == 0 ? (status >> 8) & 0xff : signal
        )
    }

    /// Returns when the tool closes the terminal.
    private static func answerPrompt(on terminal: Int32, with password: String) {
        // Waits for the prompt, because anything typed before it is discarded.
        // Its wording can vary, so any text ending in a colon counts.
        var shown = ""
        var answered = false
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = read(terminal, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            shown += String(decoding: buffer[..<count], as: UTF8.self)
            guard shown.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(":") else { continue }
            shown = ""
            // Asked again, so the password was refused. Control-D gives up.
            let answer = answered ? [4] : Array(password.utf8) + [10]
            answered = true
            _ = answer.withUnsafeBytes { write(terminal, $0.baseAddress, $0.count) }
        }
    }

    private static func failure(_ code: Int32) -> ProcessResult {
        ProcessResult(stdout: "", stderr: String(cString: strerror(code)), exitCode: -1)
    }

    /// Written by one thread, then read by another after `group.wait()`.
    private final class Output: @unchecked Sendable {
        var data = Data()
    }
}
