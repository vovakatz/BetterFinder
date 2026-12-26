import Foundation

enum GitFileStatus: String {
    case modified = "M"
    case added = "A"
    case deleted = "D"
    case renamed = "R"
    case untracked = "?"
    case conflicted = "U"
    /// Such as a file replaced by a link.
    case typeChanged = "T"
}

struct GitStatusEntry: Identifiable {
    let path: String
    /// The old name of a renamed file.
    var originalPath: String?
    let status: GitFileStatus
    let isStaged: Bool

    var id: String { "\(isStaged ? "S" : "W"):\(path)" }
}

struct GitCommitInfo: Identifiable {
    let hash: String
    let shortHash: String
    let message: String
    let author: String
    let date: Date

    var id: String { hash }

    var relativeDate: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: .now)
    }
}

@Observable
class GitService {
    var repoRoot: URL?
    var currentBranch: String = ""
    var statusEntries: [GitStatusEntry] = []
    var recentCommits: [GitCommitInfo] = []
    var aheadCount: Int = 0
    var behindCount: Int = 0
    /// The repo has somewhere to push the current branch to.
    var hasRemote: Bool { pushRemote != nil }
    var canPush: Bool {
        // A new branch can be pushed even without commits of its own.
        hasRemote && !recentCommits.isEmpty && (aheadCount > 0 || !hasUpstream)
    }
    var isPushing = false
    var isCommitting = false
    /// Called with a title and git's explanation when a command fails.
    @ObservationIgnored var onFailure: ((String, String) -> Void)?
    /// Where git finds the tools that hooks and settings name. Tests replace it.
    @ObservationIgnored var toolPath: () async -> String = { await LoginShell.path() }
    /// True while a repo's contents are loading.
    var isLoading = false

    /// Such as "origin". Nil if there's no remote or no current branch.
    private var pushRemote: String?
    /// The branch is set up to push to and pull from one on the remote.
    private var hasUpstream = false
    private var directory: URL?
    /// Where git keeps the repo's data, usually ".git" in the repo.
    private var gitFolder: URL?
    @ObservationIgnored private var observer: FolderObserver?
    @ObservationIgnored private var watchedFolders: [URL] = []
    @ObservationIgnored private var changeTask: Task<Void, Never>?
    @ObservationIgnored private var refreshDuration = Duration.zero
    /// Goes up with every refresh, so a slow one can tell it has been replaced.
    private var refreshID = 0
    private var lastWrite: Task<ProcessResult, Never>?

    var stagedEntries: [GitStatusEntry] {
        statusEntries.filter(\.isStaged)
    }

    var unstagedEntries: [GitStatusEntry] {
        statusEntries.filter { !$0.isStaged }
    }

    // MARK: - Refresh

    /// Shows the repo containing `directory`. If another refresh starts before
    /// this one finishes, this one's results are dropped.
    func refresh(for directory: URL) async {
        self.directory = directory
        refreshID += 1
        let id = refreshID
        // Reading it can take a while the first time, which says nothing about the repo.
        _ = await toolPath()
        let start = ContinuousClock.now

        let repo = await findRepo(for: directory)
        guard id == refreshID else { return }

        // Don't leave the previous repo on screen, where its buttons still work.
        if repo?.root != repoRoot { clear() }
        guard let (root, gitFolder) = repo else {
            isLoading = false
            watchRepo()
            return
        }

        isLoading = true
        async let branch = loadBranch(at: root)
        async let remote = loadRemote(at: root)
        async let status = loadStatus(at: root)
        async let log = loadLog(at: root)
        let loaded = await (branch: branch, remote: remote, status: status, log: log)
        guard id == refreshID else { return }

        repoRoot = root
        self.gitFolder = gitFolder
        currentBranch = loaded.branch
        pushRemote = loaded.remote.name
        hasUpstream = loaded.remote.hasUpstream
        aheadCount = loaded.remote.ahead
        behindCount = loaded.remote.behind
        statusEntries = loaded.status
        recentCommits = loaded.log
        isLoading = false
        refreshDuration = ContinuousClock.now - start
        watchRepo()
    }

    // MARK: - Watching

    /// Refreshes by itself when something in the repo changes, until `stopWatching`.
    func startWatching() {
        guard observer == nil else { return }
        let observer = FolderObserver()
        observer.onFilesChange = { [weak self] _ in
            MainActor.assumeIsolated { self?.repoChanged() }
        }
        self.observer = observer
        watchRepo()
    }

    func stopWatching() {
        observer?.stop()
        observer = nil
        watchedFolders = []
        changeTask?.cancel()
        changeTask = nil
    }

    private func watchRepo() {
        // A worktree or submodule keeps its commits outside its own folder.
        let folders = [repoRoot, gitFolder].compactMap(\.self)
        guard let observer, folders != watchedFolders else { return }
        watchedFolders = folders
        guard let root = repoRoot, let gitFolder else { return observer.stop() }
        if gitFolder.isSameOrInside(root) {
            observer.start(watching: root)
        } else {
            observer.start(watching: root, gitFolder)
        }
    }

    private func repoChanged() {
        guard changeTask == nil else { return }
        // A build can change files all the time. In a big repo, where a
        // refresh takes a while, they're further apart.
        let delay = min(max(.seconds(1), refreshDuration * 10), .seconds(10))
        changeTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            changeTask = nil
            if let directory { await refresh(for: directory) }
        }
    }

    private func clear() {
        repoRoot = nil
        gitFolder = nil
        currentBranch = ""
        statusEntries = []
        recentCommits = []
        aheadCount = 0
        behindCount = 0
        pushRemote = nil
        hasUpstream = false
    }

    // MARK: - Write Operations

    // Literal, so a file named "*" doesn't match every other file.

    func stage(_ entry: GitStatusEntry) async {
        await write(["--literal-pathspecs", "add", "--", entry.path], failure: "“\(entry.path)” couldn’t be staged.")
    }

    func unstage(_ entry: GitStatusEntry) async {
        // A staged rename is two changes: the new name added, the old one deleted.
        let paths = [entry.path, entry.originalPath].compactMap(\.self)
        // Without naming HEAD, which doesn't exist before the first commit.
        await write(["--literal-pathspecs", "reset", "--"] + paths, failure: "“\(entry.path)” couldn’t be unstaged.")
    }

    func stageAll() async {
        await write(["add", "-A"], failure: "The changes couldn’t be staged.")
    }

    func unstageAll() async {
        await write(["reset"], failure: "The changes couldn’t be unstaged.")
    }

    func commit(message: String) async -> Bool {
        isCommitting = true
        defer { isCommitting = false }
        return await write(["commit", "-m", message], failure: "The changes couldn’t be committed.")
    }

    func push() async {
        guard let root = repoRoot else { return }
        isPushing = true
        _ = await lastWrite?.value
        var arguments = ["push"]
        if !hasUpstream, let pushRemote {
            // In full, since a tag can have the same name.
            arguments += ["--set-upstream", pushRemote, "refs/heads/\(currentBranch)"]
        }
        let result = await runGit(arguments, at: root)
        isPushing = false
        await finishWrite(result, failure: "The commits couldn’t be pushed.")
    }

    /// Runs a command that changes the index, after any earlier ones: git
    /// refuses to run two at once.
    @discardableResult
    private func write(_ arguments: [String], failure: String) async -> Bool {
        guard let root = repoRoot else { return false }
        let previous = lastWrite
        let task = Task {
            _ = await previous?.value
            return await self.runGit(arguments, at: root)
        }
        lastWrite = task
        let result = await task.value
        await finishWrite(result, failure: failure)
        return result.exitCode == 0
    }

    private func finishWrite(_ result: ProcessResult, failure: String) async {
        if result.exitCode != 0 {
            // git explains some failures, such as an empty commit, on stdout.
            let message = (result.stderr.isEmpty ? result.stdout : result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            // A hook can print pages. The reason is usually at the end.
            onFailure?(failure, message.count > 1000 ? "…" + message.suffix(1000) : message)
        }
        // The user may have changed folders meanwhile, so refresh the current one.
        if let directory { await refresh(for: directory) }
    }

    // MARK: - Read Operations (git CLI)

    private func findRepo(for directory: URL) async -> (root: URL, gitFolder: URL)? {
        let (output, exitCode) = await gitOutput(["rev-parse", "--show-toplevel", "--absolute-git-dir"], at: directory)
        let paths = output.components(separatedBy: "\n")
        guard exitCode == 0, paths.count == 2 else { return nil }
        return (URL(fileURLWithPath: paths[0]), URL(fileURLWithPath: paths[1]))
    }

    /// "HEAD" if no branch is checked out.
    private func loadBranch(at root: URL) async -> String {
        // Unlike `rev-parse`, this knows the name before the first commit.
        let (output, _) = await gitOutput(["symbolic-ref", "--quiet", "HEAD"], at: root)
        let prefix = "refs/heads/"
        return output.hasPrefix(prefix) ? String(output.dropFirst(prefix.count)) : "HEAD"
    }

    private struct RemoteStatus {
        var name: String?
        var hasUpstream = false
        var ahead = 0
        var behind = 0
    }

    private func loadRemote(at root: URL) async -> RemoteStatus {
        let branch = await loadBranch(at: root)
        guard branch != "HEAD", let remote = await remoteForPushing(branch, at: root) else { return RemoteStatus() }

        func count(_ range: [String]) async -> Int {
            Int(await gitOutput(["rev-list", "--count"] + range, at: root).0) ?? 0
        }
        // Fails if there's none, or if it was deleted from the remote.
        let (_, exitCode) = await gitOutput(["rev-parse", "--verify", "--quiet", "@{upstream}"], at: root)
        guard exitCode == 0 else {
            return RemoteStatus(name: remote, ahead: await count(["HEAD", "--not", "--remotes=\(remote)"]))
        }
        let ahead = await count(["@{upstream}..HEAD"])
        let behind = await count(["HEAD..@{upstream}"])
        return RemoteStatus(name: remote, hasUpstream: true, ahead: ahead, behind: behind)
    }

    /// The remote set for the branch or repo, or else "origin", or the first.
    private func remoteForPushing(_ branch: String, at root: URL) async -> String? {
        let remotes = await gitOutput(["remote"], at: root).0.split(separator: "\n").map(String.init)
        guard remotes.count > 1 else { return remotes.first }
        for setting in ["branch.\(branch).pushRemote", "remote.pushDefault", "branch.\(branch).remote"] {
            let (name, _) = await gitOutput(["config", "--get", setting], at: root)
            if remotes.contains(name) { return name }
        }
        return remotes.contains("origin") ? "origin" : remotes.first
    }

    private static let conflictCodes: Set = ["DD", "AU", "UD", "UA", "DU", "AA", "UU"]

    private func loadStatus(at root: URL) async -> [GitStatusEntry] {
        // Without the lock, a refresh can't make a stage or commit fail.
        let result = await runGit(["--no-optional-locks", "status", "--porcelain=v1", "-z"], at: root)
        guard result.exitCode == 0 else { return [] }

        // Each entry is "XY path", where X or Y can be a space, so don't trim.
        // With -z, names are unquoted and entries end in a null character.
        var entries: [GitStatusEntry] = []
        var fields = result.stdout.split(separator: "\0").makeIterator()
        while let field = fields.next() {
            guard field.count >= 4 else { continue }
            let indexStatus = field[field.startIndex]
            let workTreeStatus = field[field.index(after: field.startIndex)]
            let path = String(field.dropFirst(3))
            // A rename or copy is followed by the old name.
            let hasOriginal = [indexStatus, workTreeStatus].contains { $0 == "R" || $0 == "C" }
            let originalPath = hasOriginal ? fields.next().map(String.init) : nil

            // In a merge conflict the letters stand for the two sides, not for
            // staged and unstaged.
            if Self.conflictCodes.contains(String(field.prefix(2))) {
                entries.append(GitStatusEntry(path: path, status: .conflicted, isStaged: false))
                continue
            }

            // Staged entry
            if indexStatus != " " && indexStatus != "?" {
                if let status = mapStatus(indexStatus) {
                    entries.append(GitStatusEntry(
                        path: path,
                        originalPath: indexStatus == "R" ? originalPath : nil,
                        status: status,
                        isStaged: true
                    ))
                }
            }

            // Unstaged / worktree entry
            if workTreeStatus != " " {
                if indexStatus == "?" {
                    entries.append(GitStatusEntry(path: path, status: .untracked, isStaged: false))
                } else if let status = mapStatus(workTreeStatus) {
                    entries.append(GitStatusEntry(
                        path: path,
                        originalPath: workTreeStatus == "R" ? originalPath : nil,
                        status: status,
                        isStaged: false
                    ))
                }
            }
        }

        return entries
    }

    private func mapStatus(_ char: Character) -> GitFileStatus? {
        switch char {
        case "M": return .modified
        case "A": return .added
        case "D": return .deleted
        case "R": return .renamed
        case "U": return .conflicted
        case "T": return .typeChanged
        case "?": return .untracked
        default: return nil
        }
    }

    private func loadLog(at root: URL) async -> [GitCommitInfo] {
        let format = "%H%n%h%n%s%n%an%n%aI"
        let (output, exitCode) = await gitOutput(["log", "--format=\(format)", "-20"], at: root)
        guard exitCode == 0, !output.isEmpty else { return [] }

        let lines = output.components(separatedBy: "\n")
        var commits: [GitCommitInfo] = []
        var i = 0
        while i + 4 < lines.count {
            let hash = lines[i]
            let shortHash = lines[i + 1]
            let message = lines[i + 2]
            let author = lines[i + 3]
            let dateStr = lines[i + 4]
            i += 5

            let date = ISO8601DateFormatter().date(from: dateStr) ?? .now
            commits.append(GitCommitInfo(
                hash: hash,
                shortHash: shortHash,
                message: message,
                author: author,
                date: date
            ))
        }

        return commits
    }

    // MARK: - Git Process Runner

    private func gitOutput(_ arguments: [String], at directory: URL) async -> (String, Int32) {
        let result = await runGit(arguments, at: directory)
        return (result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), result.exitCode)
    }

    private func runGit(_ arguments: [String], at directory: URL) async -> ProcessResult {
        await ProcessRunner.run("/usr/bin/git", arguments: arguments, currentDirectory: directory, toolPath: toolPath())
    }
}
