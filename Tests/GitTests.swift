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
        await Task.yield()
        await git.refresh(for: fast)
        await first
        check(git.recentCommits.first?.message == "start fast" && git.statusEntries.isEmpty, "left repo: newer one kept")

        async let second: Void = git.refresh(for: slow)
        await Task.yield()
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
}
