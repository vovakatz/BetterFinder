import Foundation

private func sh(_ script: String, in directory: URL) async -> ProcessResult {
    await ProcessRunner.run("/bin/sh", arguments: ["-c", script], currentDirectory: directory)
}

private func makeRepo(_ box: Sandbox, _ name: String) async throws -> URL {
    let url = try box.folder(name)
    let setup = await sh("""
        git init -q -b main . && git config user.name Test && git config user.email test@example.com \
        && git config commit.gpgsign false && git config core.hooksPath .git/hooks \
        && echo a > first.txt && git add . && git commit -q -m "start \(name)"
        """, in: url)
    check(setup.exitCode == 0, "\(name): set up \(setup.stderr)")
    return url
}

private func stage(_ path: String, _ git: GitService) async {
    guard let entry = git.unstagedEntries.first(where: { $0.path == path }) else {
        return check(false, "stage \(path): not listed")
    }
    await git.stage(entry)
}

func runGitTests() async {
    await test("process runner") { box in
        // Each stream is far more than a pipe holds.
        let big = await sh("head -c 1000000 /dev/zero | tr '\\0' e >&2; head -c 1000000 /dev/zero | tr '\\0' o; exit 3", in: box.root)
        check(big.stdout.count == 1_000_000 && big.stderr.count == 1_000_000, "runner: reads all of both streams")
        check(big.exitCode == 3, "runner: exit code")

        let missing = await ProcessRunner.run("/no/such/tool", arguments: [])
        check(missing.exitCode == -1 && !missing.stderr.isEmpty, "runner: missing tool reported")
        let remote = await ProcessRunner.run("/bin/ls", arguments: [], currentDirectory: URL(string: "network://host")!)
        check(remote.exitCode == -1, "runner: non-file folder refused")
    }

    await test("git status larger than a pipe") { box in
        let repo = try await makeRepo(box, "big")
        _ = await sh("for i in $(seq 1500); do : > untracked-file-with-a-long-enough-name-to-fill-the-pipe-$i; done", in: repo)
        let git = GitService()
        await git.refresh(for: repo)
        check(git.unstagedEntries.count == 1500, "big status: all listed")
        check(git.currentBranch == "main" && git.recentCommits.count == 1 && !git.isLoading, "big status: rest loaded")
    }

    await test("git status names and states") { box in
        let repo = try await makeRepo(box, "names")
        _ = await sh("echo a > alpha.txt; echo b > beta.txt; git add . && git commit -q -m files && echo x >> alpha.txt && echo x >> beta.txt", in: repo)
        let git = GitService()
        await git.refresh(for: repo)
        check(git.unstagedEntries.map(\.path) == ["alpha.txt", "beta.txt"], "status: first name whole")
        check(git.stagedEntries.isEmpty, "status: unstaged change not listed as staged")

        await stage("alpha.txt", git)
        check(git.stagedEntries.map(\.path) == ["alpha.txt"], "status: staged change listed as staged")
    }

    await test("git status kinds of change") { box in
        let repo = try await makeRepo(box, "kinds")
        _ = await sh("""
            touch both gone cut clash && git add . && git commit -q -m files && git checkout -q -b other \
            && echo theirs > clash && git commit -qam theirs && git checkout -q main && echo ours > clash && git commit -qam ours
            """, in: repo)
        _ = await sh("git merge -q other; echo 1 > both && git add both && echo 2 > both; rm gone; git rm -q cut; echo n > new && git add new; mkdir dir && touch dir/x", in: repo)
        let git = GitService()
        await git.refresh(for: repo)
        func list(_ entries: [GitStatusEntry]) -> [String] { entries.map { "\($0.status.rawValue) \($0.path)" }.sorted() }
        let staged = list(git.stagedEntries)
        check(staged == ["A new", "D cut", "M both"], "kinds: staged \(staged)")
        check(list(git.unstagedEntries) == ["? dir/", "D gone", "M both", "U clash"], "kinds: unstaged \(list(git.unstagedEntries))")

        _ = await sh("git merge --abort; git checkout -q -f --detach", in: repo)
        await git.refresh(for: repo)
        check(git.currentBranch == "HEAD" && !git.hasRemote, "detached: no branch or remote")
    }

    await test("git status conflicts") { box in
        let repo = try await makeRepo(box, "conflicts")
        _ = await sh("""
            touch ours theirs && git add . && git commit -q -m files && git checkout -q -b other \
            && echo b > both && echo t > ours && git rm -q theirs && git add . && git commit -q -m theirs \
            && git checkout -q main && echo m > both && git rm -q ours && echo m > theirs && git add . && git commit -q -m ours
            git merge -q other
            """, in: repo)
        let git = GitService()
        await git.refresh(for: repo)
        // Added on both sides, and deleted on one but changed on the other.
        check(git.statusEntries.map(\.path).sorted() == ["both", "ours", "theirs"], "conflicts: each listed once")
        check(git.statusEntries.allSatisfy { $0.status == .conflicted && !$0.isStaged }, "conflicts: marked, not staged")
        await stage("both", git)
        check(git.stagedEntries.map(\.path) == ["both"], "conflicts: staging resolves one")
    }

    await test("git status unusual names") { box in
        let repo = try await makeRepo(box, "odd")
        let names = ["caf\u{e9} \"q\".txt", "a -> b.txt", " lead", "trail ", "new\nline", "glob*"].sorted()
        for name in names + ["globber"] { try box.file("odd/" + name) }
        let git = GitService()
        await git.refresh(for: repo)
        check(git.unstagedEntries.map(\.path).sorted() == (names + ["globber"]).sorted(), "odd names: read as they are")
        for name in names { await stage(name, git) }
        check(git.stagedEntries.map(\.path).sorted() == names, "odd names: staged")
        check(git.unstagedEntries.map(\.path) == ["globber"], "odd names: glob* isn't a pattern")
    }

    await test("git status rename") { box in
        let repo = try await makeRepo(box, "rename")
        _ = await sh("git mv first.txt moved.txt && echo z > zed.txt", in: repo)
        let git = GitService()
        await git.refresh(for: repo)
        check(git.stagedEntries.map(\.path) == ["moved.txt"] && git.stagedEntries.first?.status == .renamed, "rename: one entry, new name")
        check(git.unstagedEntries.map(\.path) == ["zed.txt"], "rename: next entry unaffected")
        if let entry = git.stagedEntries.first { await git.unstage(entry) }
        check(git.stagedEntries.isEmpty, "rename: unstaged completely")
    }

    await test("git writes at the same time") { box in
        let repo = try await makeRepo(box, "writes")
        for i in 0..<12 { try box.file("writes/new\(i)") }
        let git = GitService()
        await git.refresh(for: repo)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<12 { group.addTask { await stage("new\(i)", git) } }
        }
        check(git.stagedEntries.count == 12 && git.unstagedEntries.isEmpty, "writes: all staged")

        var failures: [String] = []
        git.onFailure = { title, message in if !message.isEmpty { failures.append(title) } }
        let committed = await git.commit(message: "add files")
        check(committed && git.statusEntries.isEmpty, "commit: done")
        check(git.recentCommits.first?.message == "add files", "commit: in the log")
        let again = await git.commit(message: "nothing")
        check(!again && failures == ["The changes couldn’t be committed."] && !git.isCommitting, "empty commit: reported")
    }

    await test("git results for a folder already left") { box in
        let slow = try await makeRepo(box, "slow"), fast = try await makeRepo(box, "fast")
        let plain = try box.folder("plain")
        // Listing 3,000 files makes this refresh finish last.
        _ = await sh("for i in $(seq 3000); do : > f$i; done", in: slow)
        let git = GitService()

        async let first: Void = git.refresh(for: slow)
        // Or the other one could start first.
        await waitUntil { git.isLoading }
        check(git.isLoading, "left repo: first is loading")
        await git.refresh(for: fast)
        await first
        check(git.recentCommits.first?.message == "start fast" && git.statusEntries.isEmpty, "left repo: newer one kept")

        async let second: Void = git.refresh(for: slow)
        // Or the other one could start first.
        await waitUntil { git.isLoading }
        check(git.isLoading, "left repo: second is loading")
        await git.refresh(for: plain)
        await second
        check(git.repoRoot == nil && git.statusEntries.isEmpty && !git.isLoading, "left repo: cleared outside a repo")

        await git.refresh(for: URL(string: "network://host")!)
        check(git.repoRoot == nil && !git.isLoading, "network folder: not a repo")
    }

    await test("git push") { box in
        let repo = try await makeRepo(box, "push")
        _ = await sh("git init -q --bare ../remote.git && git remote add origin ../remote.git && git push -q -u origin main && echo b > b && git add . && git commit -q -m two", in: repo)
        let git = GitService()
        await git.refresh(for: repo)
        check(git.hasRemote && git.aheadCount == 1, "push: one ahead")
        await git.push()
        check(git.aheadCount == 0 && !git.isPushing, "push: sent")

        var failures: [(title: String, message: String)] = []
        git.onFailure = { failures.append(($0, $1)) }
        _ = await sh("echo c > c && git add . && git commit -q -m three && printf '#!/bin/sh\\nseq 5000\\necho tests failed\\nexit 1\\n' > .git/hooks/pre-push && chmod +x .git/hooks/pre-push", in: repo)
        await git.refresh(for: repo)
        await git.push()
        check(failures.count == 1 && failures.first?.title == "The commits couldn’t be pushed.", "failed push: reported once")
        check(git.aheadCount == 1 && !git.isPushing, "failed push: still ahead")
        check((failures.first?.message.count ?? 0) <= 1001, "failed push: message kept short")
    }

    await test("git push of a new branch") { box in
        let repo = try await makeRepo(box, "new-branch")
        _ = await sh("git init -q --bare ../remote.git", in: repo)
        let git = GitService()
        var failures: [String] = []
        git.onFailure = { failures.append($0 + " " + $1) }
        await git.refresh(for: repo)
        check(!git.hasRemote && !git.canPush, "new branch: nowhere to push to")

        // The first push of a new repo.
        _ = await sh("git remote add origin ../remote.git", in: repo)
        await git.refresh(for: repo)
        check(git.hasRemote && git.canPush && git.aheadCount == 1, "new branch: first push of a repo \(git.aheadCount)")
        await git.push()
        var remote = await sh("git -C ../remote.git log --format=%s main; git rev-parse --abbrev-ref @{u}", in: repo)
        check(remote.stdout == "start new-branch\norigin/main\n" && failures.isEmpty, "new branch: pushed and set up \(remote.stdout) \(failures)")
        check(!git.canPush && git.aheadCount == 0, "new branch: nothing left to push")

        // A tag of the same name mustn't get in the way.
        _ = await sh("git checkout -q -b feature/x && git tag feature/x && echo b > b && git add . && git commit -q -m two && echo c > c && git add . && git commit -q -m three", in: repo)
        await git.refresh(for: repo)
        check(git.currentBranch == "feature/x" && git.canPush && git.aheadCount == 2, "new branch: two commits \(git.currentBranch) \(git.aheadCount)")
        await git.push()
        remote = await sh("git -C ../remote.git log --format=%s refs/heads/feature/x; git rev-parse --abbrev-ref @{u}", in: repo)
        check(remote.stdout == "three\ntwo\nstart new-branch\norigin/feature/x\n" && failures.isEmpty, "new branch: pushed to its own \(remote.stdout) \(failures)")
        _ = await sh("echo d > d && git add . && git commit -q -m four", in: repo)
        await git.refresh(for: repo)
        check(git.canPush && git.aheadCount == 1, "new branch: ahead of its own")
        await git.push()
        check(!git.canPush && failures.isEmpty, "new branch: later pushes work \(failures)")

        // A branch can be pushed before it has commits of its own.
        _ = await sh("git checkout -q -b empty", in: repo)
        await git.refresh(for: repo)
        check(git.canPush && git.aheadCount == 0, "new branch: without commits of its own")

        // Its upstream was deleted, such as after a merge.
        _ = await sh("git checkout -q feature/x && git push -q origin --delete refs/heads/feature/x", in: repo)
        await git.refresh(for: repo)
        check(git.canPush, "new branch: upstream is gone")
        await git.push()
        remote = await sh("git -C ../remote.git rev-parse --verify -q refs/heads/feature/x", in: repo)
        check(remote.exitCode == 0 && failures.isEmpty, "new branch: pushed again \(failures)")

        _ = await sh("git remote rename origin work && git checkout -q -b other", in: repo)
        await git.refresh(for: repo)
        await git.push()
        remote = await sh("git rev-parse --abbrev-ref @{u}", in: repo)
        check(remote.stdout == "work/other\n" && failures.isEmpty, "new branch: remote with another name \(remote.stdout) \(failures)")

        _ = await sh("git checkout -q --detach", in: repo)
        await git.refresh(for: repo)
        check(!git.canPush && git.currentBranch == "HEAD", "new branch: no branch, nothing to push")
    }

    await test("git before the first commit") { box in
        let repo = try box.folder("unborn")
        _ = await sh("git init -q -b trunk . && git config user.name Test && git config user.email test@example.com && git config commit.gpgsign false && git config core.hooksPath .git/hooks && git init -q --bare ../remote.git && git remote add origin ../remote.git && touch a b", in: repo)
        let git = GitService()
        var failures: [String] = []
        git.onFailure = { failures.append($0 + " " + $1) }
        await git.refresh(for: repo)
        check(git.currentBranch == "trunk", "first commit: branch name “\(git.currentBranch)”")
        check(!git.canPush, "first commit: nothing to push yet")
        await git.stageAll()
        check(git.stagedEntries.count == 2, "first commit: staged")
        if let first = git.stagedEntries.first { await git.unstage(first) }
        check(git.stagedEntries.count == 1 && failures.isEmpty, "first commit: one unstaged \(failures)")
        await git.unstageAll()
        check(git.stagedEntries.isEmpty && failures.isEmpty, "first commit: all unstaged \(failures)")
        await stage("a", git)
        let committed = await git.commit(message: "one")
        check(committed && git.canPush, "first commit: made \(failures)")
    }

    await test("git status of a file replaced by a link") { box in
        let repo = try await makeRepo(box, "type")
        _ = await sh("echo b > other && git add . && git commit -q -m two && rm first.txt other && ln -s x first.txt && ln -s x other && git add other", in: repo)
        let git = GitService()
        await git.refresh(for: repo)
        check(git.unstagedEntries.map { $0.status.rawValue + $0.path } == ["Tfirst.txt"], "replaced by a link: listed \(git.unstagedEntries)")
        check(git.stagedEntries.map { $0.status.rawValue + $0.path } == ["Tother"], "replaced by a link: staged \(git.stagedEntries)")
    }

    await test("PATH of the login shell") { box in
        /// Stands in for a shell. It gets the same arguments, the command last.
        @MainActor func shell(_ name: String, _ script: String) throws -> String {
            let url = try box.file(name, "#!/bin/sh\nfor command; do :; done\n" + script + "\n")
            try box.chmod(name, 0o755)
            return url.path
        }
        @MainActor func read(_ shell: String, timeout: TimeInterval = 5) async -> (path: String?, seconds: TimeInterval) {
            let start = Date.now
            let path = await LoginShell.readPath(from: shell, timeout: timeout)
            return (path, Date.now.timeIntervalSince(start))
        }
        let quiet = await read(try shell("quiet", #"PATH=/quiet/bin:/usr/bin; export PATH; eval "$command""#))
        check(quiet.path == "/quiet/bin:/usr/bin", "shell: PATH \(quiet)")
        let chatty = await read(try shell("chatty", #"echo "Welcome! PATH=/wrong"; echo oops >&2; PATH=/right; export PATH; eval "$command"; echo Bye"#))
        check(chatty.path == "/right", "shell: not what else it prints \(chatty)")
        // Keeps the output open, as a program started in the background does.
        let daemon = await read(try shell("daemon", #"sleep 8 & PATH=/daemon; export PATH; eval "$command""#))
        check(daemon.path == "/daemon" && daemon.seconds < 3, "shell: doesn't wait for background programs \(daemon)")
        let stuck = await read(try shell("stuck", "sleep 30"), timeout: 0.5)
        check(stuck.path == nil && stuck.seconds < 2, "shell: gives up on one that's stuck \(stuck)")
        let waiting = await read(try shell("waiting", #"read answer; PATH=/answered; export PATH; eval "$command""#), timeout: 3)
        check(waiting.path == "/answered" && waiting.seconds < 2, "shell: a question gets no answer \(waiting)")
        // Such as one that starts tmux when it's interactive.
        let picky = await read(try shell("picky", #"for option; do [ "$option" = -i ] && exit 1; done; PATH=/picky; export PATH; eval "$command""#))
        check(picky.path == "/picky", "shell: tries without -i \(picky)")
        let missing = await read("/no/such/shell")
        check(missing.path == nil, "shell: missing")

        // Real ones, with settings of their own instead of the user's.
        try box.file("home/.zprofile", "export PATH=\"/from/zprofile:$PATH\""); try box.file("home/.zshrc", "path+=(/from/zshrc)")
        try box.file("home/.bash_profile", "export PATH=\"/from/bash:$PATH\"")
        let home = String(cString: getenv("HOME"))
        setenv("ZDOTDIR", box.url("home").path, 1); setenv("HOME", box.url("home").path, 1)
        let zsh = await read("/bin/zsh"), bash = await read("/bin/bash"), tcsh = await read("/bin/tcsh")
        unsetenv("ZDOTDIR"); setenv("HOME", home, 1)
        let folders = zsh.path?.split(separator: ":") ?? []
        check(folders.contains("/from/zprofile") && folders.contains("/from/zshrc") && folders.contains("/usr/bin"), "shell: zsh \(zsh)")
        check(bash.path?.hasPrefix("/from/bash:") == true, "shell: bash \(bash)")
        check(tcsh.path?.contains("/usr/bin") == true, "shell: tcsh, which takes other options \(tcsh)")
    }

    await test("git hook with a tool from the user's PATH") { box in
        let repo = try await makeRepo(box, "hook")
        let tool = try box.file("tools/bf-hook-tool", "#!/bin/sh\necho ok > ran\n")
        try box.chmod("tools/bf-hook-tool", 0o755)
        _ = await sh("printf '#!/bin/sh\nbf-hook-tool\n' > .git/hooks/pre-commit && chmod +x .git/hooks/pre-commit && echo b > b && git add b", in: repo)
        let git = GitService()
        var failures: [String] = []
        git.onFailure = { failures.append($1) }
        // What apps opened from Finder have.
        let short = "/usr/bin:/bin:/usr/sbin:/sbin"
        git.toolPath = { short }
        await git.refresh(for: repo)
        let without = await git.commit(message: "two")
        check(!without && failures.first?.contains("not found") == true, "hook: tool is needed \(failures)")
        git.toolPath = { short + ":" + tool.deletingLastPathComponent().path }
        let with = await git.commit(message: "two")
        check(with && box.read("hook/ran") == "ok\n", "hook: tool found \(failures)")

        // Without being told, it's the login shell's.
        _ = await sh("printf '#!/bin/sh\necho \"$PATH\" > path\n' > .git/hooks/pre-commit && echo c > c && git add c", in: repo)
        let plain = GitService()
        await plain.refresh(for: repo)
        _ = await plain.commit(message: "three")
        let used = box.read("hook/path") ?? "", expected = await LoginShell.path()
        check(!expected.isEmpty && used.contains(expected), "hook: the login shell's PATH is used")
    }

    /// Changes arrive after half a second, and are then collected for a second.
    @MainActor func waitForChange(_ condition: () -> Bool) async {
        for _ in 0..<5 where !condition() { await waitUntil(condition) }
    }

    await test("git changes made elsewhere") { box in
        let repo = try await makeRepo(box, "watched")
        try box.folder("watched/open")
        let git = GitService()
        var commands = 0
        git.toolPath = { commands += 1; return "/usr/bin:/bin" }
        git.startWatching()
        await git.refresh(for: box.url("watched/open"))
        // The test's own setup can still be reported.
        try await Task.sleep(for: .seconds(2))
        let perRefresh = commands / 2

        _ = await sh("echo changed > first.txt", in: repo)
        await waitForChange { !git.statusEntries.isEmpty }
        check(git.unstagedEntries.map(\.path) == ["first.txt"], "watching: changed file outside the open folder")
        _ = await sh("git commit -qam elsewhere", in: repo)
        await waitForChange { git.recentCommits.count == 2 && git.statusEntries.isEmpty }
        check(git.recentCommits.first?.message == "elsewhere" && git.statusEntries.isEmpty, "watching: commit")
        _ = await sh("git checkout -q -b topic", in: repo)
        await waitForChange { git.currentBranch == "topic" }
        check(git.currentBranch == "topic", "watching: other branch")

        // Its own work mustn't start it again.
        try await Task.sleep(for: .seconds(2))
        let before = commands
        try await Task.sleep(for: .seconds(2.5))
        check(commands == before, "watching: quiet while nothing changes \(before) \(commands)")
        for i in 0..<20 {
            try box.file("watched/open/\(i)")
            try await Task.sleep(for: .milliseconds(100))
        }
        check(commands - before <= perRefresh * 3, "watching: not for every change \(commands - before) of \(perRefresh) each")
        await waitForChange { git.statusEntries.map(\.path) == ["open/"] }
        check(git.statusEntries.map(\.path) == ["open/"], "watching: last change isn't missed")

        git.stopWatching()
        try await Task.sleep(for: .seconds(1.2))
        let stopped = commands
        try box.file("watched/after")
        try await Task.sleep(for: .seconds(2))
        check(commands == stopped, "watching: stopped")
    }

    await test("git changes after a slow start") { box in
        let repo = try await makeRepo(box, "slow-start")
        let git = GitService()
        // As when the login shell has to be asked for its PATH.
        var isFirst = true
        git.toolPath = {
            if isFirst { try? await Task.sleep(for: .seconds(1)) }
            isFirst = false
            return "/usr/bin:/bin"
        }
        git.startWatching()
        await git.refresh(for: repo)
        _ = await sh("echo changed > first.txt", in: repo)
        await waitForChange { !git.statusEntries.isEmpty }
        check(!git.statusEntries.isEmpty, "slow start: later changes aren't held back")
        git.stopWatching()
    }

    await test("git changes in a worktree") { box in
        // Its commits are saved in the other folder.
        let repo = try await makeRepo(box, "main-tree")
        _ = await sh("git worktree add -q -b side ../side-tree && echo x > ../side-tree/x && git -C ../side-tree add x", in: repo)
        let git = GitService()
        git.startWatching()
        await git.refresh(for: box.url("side-tree"))
        check(git.currentBranch == "side" && git.stagedEntries.count == 1, "worktree: loaded")
        _ = await sh("git commit -q -m side", in: box.url("side-tree"))
        await waitForChange { git.stagedEntries.isEmpty }
        check(git.stagedEntries.isEmpty && git.recentCommits.first?.message == "side", "worktree: commit")
        git.stopWatching()
    }
}
