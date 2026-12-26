import Foundation

/// zsh in a pseudo-terminal, as the Terminal panel runs it.
private final class Shell {
    let pid: pid_t
    let terminal: Int32

    init(in folder: URL) {
        var terminal: Int32 = -1
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        let path = strdup(folder.path)
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("-zsh"), strdup("-f"), nil]
        pid = forkpty(&terminal, nil, nil, &size)
        if pid == 0 {
            chdir(path!)
            execv("/bin/zsh", &argv)
            _exit(1)
        }
        self.terminal = terminal
        // The shell waits for its output to be read.
        Thread.detachNewThread { [terminal] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while read(terminal, &buffer, buffer.count) > 0 {}
        }
    }

    var isAtPrompt: Bool { ShellPrompt.isWaiting(shell: pid, terminal: terminal) }

    func type(_ text: String) { _ = Array(text.utf8).withUnsafeBytes { write(terminal, $0.baseAddress, $0.count) } }

    func end() {
        kill(pid, SIGHUP)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        close(terminal)
    }
}

/// Runs a command and waits for it, to see where the shell is and that nothing else is running.
private func folder(of shell: Shell, _ box: Sandbox) async -> String? {
    try? FileManager.default.removeItem(at: box.url("cwd"))
    shell.type("print -rn -- $PWD > '\(box.url("cwd").path)'\n")
    await waitUntil { box.read("cwd")?.isEmpty == false }
    return box.read("cwd").map { URL(fileURLWithPath: $0).fullyResolvedPath }
}

func runShellTests() async {
    await test("telling whether the shell is at its prompt") { box in
        let shell = Shell(in: box.root)
        defer { shell.end() }
        await waitUntil { shell.isAtPrompt }
        check(shell.isAtPrompt, "prompt: waiting for a command")
        for (name, command) in [("a program", "sleep 20\n"), ("a loop", "while :; do :; done\n"), ("a full-screen program", "vi\n")] {
            shell.type(command)
            await waitUntil { !shell.isAtPrompt }
            try await Task.sleep(for: .milliseconds(150))
            check(!shell.isAtPrompt, "prompt: not while running \(name)")
            shell.type(command == "vi\n" ? "\u{1b}:q!\n" : "\u{03}")
            await waitUntil { shell.isAtPrompt }
            check(shell.isAtPrompt, "prompt: waiting again after \(name)")
        }
    }

    for (name, typed) in [("nothing", ""), ("half a command", "touch"), ("part of a longer command", "touch \\\n"), ("an open quote", "touch 'x\n")] {
        await test("changing folder after typing \(name)") { box in
            let target = try box.folder("start/it's $HOME `here`")
            let shell = Shell(in: box.url("start"))
            defer { shell.end() }
            await waitUntil { shell.isAtPrompt }
            shell.type(typed)
            try await Task.sleep(for: .milliseconds(100))
            shell.type(ShellPrompt.changeDirectory(to: target, clearingInput: !typed.isEmpty))
            try await Task.sleep(for: .milliseconds(100))
            check(await folder(of: shell, box) == target.fullyResolvedPath, "cd after \(name): in the new folder")
            check(box.names("start") == [target.lastPathComponent] && box.names("start/\(target.lastPathComponent)").isEmpty,
                  "cd after \(name): typed text not run \(box.names("start"))")
        }
    }

    await test("changing to a folder with control characters in its name") { box in
        // Typed as they are, these would clear the line and run a command.
        let target = try box.folder("start/a\u{15}touch pwned\n\t\u{03}é\\'b")
        let shell = Shell(in: box.url("start"))
        defer { shell.end() }
        await waitUntil { shell.isAtPrompt }
        shell.type(ShellPrompt.changeDirectory(to: target, clearingInput: false))
        try await Task.sleep(for: .milliseconds(100))
        check(await folder(of: shell, box) == target.fullyResolvedPath, "cd to an odd name: in the new folder")
        check(box.names("start").count == 1 && box.names("start/\(target.lastPathComponent)").isEmpty, "cd to an odd name: nothing run \(box.names("start"))")
    }

    // Also how a shell ends when it's told to while something runs in it.
    for (name, command) in [("nothing", ""), ("a program", "sleep 987\n"), ("a loop", "while :; do sleep 987; done\n"),
                            ("a background program", "sleep 987 &\n"), ("a stopped program", "sleep 987\n\u{1a}"),
                            ("a full-screen program", "vi\n")] {
        await test("ending a shell that runs \(name)") { box in
            let shell = Shell(in: box.root)
            await waitUntil { shell.isAtPrompt }
            var isEnded = false
            ShellProcess.whenEnded(shell.pid) { isEnded = true }
            for (i, part) in command.split(separator: "\u{1a}").enumerated() where i == 0 {
                shell.type(String(part))
                await waitUntil { !children(of: shell.pid).isEmpty }
                try await Task.sleep(for: .milliseconds(150))
            }
            if command.hasSuffix("\u{1a}") {
                shell.type("\u{1a}")
                await waitUntil { shell.isAtPrompt }
            }
            let programs = children(of: shell.pid)
            check(command.isEmpty == programs.isEmpty && !isEnded, "ending with \(name): it runs \(programs)")

            ShellProcess.hangUp(shell.pid)
            await waitUntil { isEnded && programs.allSatisfy { !isAlive($0) } }
            check(isEnded, "ending with \(name): shell ended")
            check(programs.allSatisfy { !isAlive($0) }, "ending with \(name): program ended")
            check(kill(shell.pid, 0) == -1, "ending with \(name): nothing left of the shell")
            for pid in programs + [shell.pid] where isAlive(pid) { kill(pid, SIGKILL) }
            close(shell.terminal)
        }
    }

    await test("noticing that a shell ended") { box in
        let shell = Shell(in: box.root)
        await waitUntil { shell.isAtPrompt }
        var count = 0
        ShellProcess.whenEnded(shell.pid) { count += 1 }
        try await Task.sleep(for: .milliseconds(200))
        check(count == 0, "shell end: not while it runs")
        shell.type("exit\n")
        await waitUntil { count > 0 }
        check(count == 1 && kill(shell.pid, 0) == -1, "shell end: noticed once, and nothing is left of it \(count)")
        // Such as one that ended before anyone asked.
        ShellProcess.whenEnded(shell.pid) { count += 1 }
        await waitUntil { count > 1 }
        check(count == 2, "shell end: noticed if it's already gone")
        close(shell.terminal)
    }
}

private func children(of pid: pid_t) -> [pid_t] {
    var pids = [pid_t](repeating: 0, count: 64)
    let count = proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return Array(pids.prefix(Int(max(count, 0)))).filter { $0 > 0 }
}

private func isAlive(_ pid: pid_t) -> Bool {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status != UInt32(SZOMB)
}
