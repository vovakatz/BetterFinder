import Foundation

var failures = 0
var checks = 0

func check(_ condition: Bool, _ name: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(name)")
    }
}

/// Runs a test in its own temp folder.
func test(_ name: String, _ body: (Sandbox) async throws -> Void) async {
    let sandbox = Sandbox()
    defer { sandbox.remove() }
    do {
        try await body(sandbox)
    } catch {
        check(false, "\(name): threw \(error)")
    }
}

struct Sandbox {
    let root: URL

    init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("bf-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    @discardableResult
    func file(_ path: String, _ contents: String = "x") throws -> URL {
        let url = url(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @discardableResult
    func folder(_ path: String) throws -> URL {
        let url = url(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func read(_ path: String) -> String? { try? String(contentsOf: url(path), encoding: .utf8) }

    func names(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url(path).path)) ?? []).sorted()
    }

    func chmod(_ path: String, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url(path).path)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

await runPlannerTests()
await runServiceTests()
await runVolumeTests()
await runFileCopyTests()
await runEndToEndTests()
await runGitTests()
await runNavigationTests()
await runPasswordPromptTests()
await runSignInTests()
await runNetworkListTests()
await runNameTests()
await runRemovalTests()
await runEditedFileTests()
await runQuitTests()
await runTagTests()
await runShellTests()
await runArchiveTests()
await runClipboardTests()
await runSyntaxTests()
await runSystemMonitorTests()
await runGridSelectionTests()
await runFolderChangeTests()
await runOpenWithTests()
await runMenuCommandTests()
await runTextFormatTests()
await runUndoTests()
await runSearchTests()
await runWindowLayoutTests()
await runEjectTests()
await runSidebarTests()
print("\(checks - failures)/\(checks) checks passed")
exit(failures == 0 ? 0 : 1)
