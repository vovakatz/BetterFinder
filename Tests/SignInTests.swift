import AppKit

/// Stands in for servers that each accept one password.
private final class FakeNetwork: NetworkService {
    var passwords: [String: String]
    let mountPoint: URL
    var attempts: [String] = []

    init(passwords: [String: String], mountPoint: URL) {
        self.passwords = passwords
        self.mountPoint = mountPoint
    }

    private func accepts(_ host: String, _ credentials: NetworkCredentials?) -> Bool {
        attempts.append("\(host) \(credentials?.password ?? "-")")
        return credentials?.password == passwords[host]
    }

    override func enumerateShares(on hostname: String, credentials: NetworkCredentials?) async -> ShareEnumerationResult {
        guard accepts(hostname, credentials) else { return .authRequired }
        return .success([NetworkShare(id: "\(hostname)/files", name: "files", hostname: hostname, type: .smb)])
    }

    override func mountShare(url: URL, credentials: NetworkCredentials?) async -> URL? {
        accepts(url.host() ?? "", credentials) ? mountPoint : nil
    }
}

private func item(_ url: URL) -> FileItem {
    FileItem(id: url, name: "item", isDirectory: true, isPackage: false, isHidden: false, fileSize: 0,
             dateModified: nil, kind: "", icon: NSImage(), deferredIconURL: nil)
}

private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
}

func runSignInTests() async {
    // Unique, so they can't match anything saved in the keychain.
    let id = UUID().uuidString.lowercased()
    let hostA = "a-\(id).local", hostB = "b-\(id).local"
    let urlA = URL(string: "network://\(hostA)")!, urlB = URL(string: "network://\(hostB)")!
    let shareA = URL(string: "smb://\(hostA)/files")!, shareB = URL(string: "smb://\(hostB)/files")!
    let list = URL(string: "network://")!
    let right = NetworkCredentials(username: "u", password: "pw-a"), wrong = NetworkCredentials(username: "u", password: "no")

    func pane(at url: URL, _ box: Sandbox) -> (FileListViewModel, FakeNetwork) {
        let network = FakeNetwork(passwords: [hostA: "pw-a", hostB: "pw-b"], mountPoint: box.root)
        return (FileListViewModel(startURL: url, networkService: network), network)
    }

    await test("signing in after expanding a server") { box in
        let (pane, network) = pane(at: list, box)
        pane.toggleExpanded(item(urlA))
        await waitUntil { pane.network.signInRequest != nil }
        check(pane.network.signInRequest == .expandServer(urlA), "expand: asks for the server's password")
        check(!pane.expandedFolders.contains(urlA), "expand: collapsed until signed in")

        pane.signIn(for: .expandServer(urlA), credentials: wrong)
        check(pane.network.signInRequest == nil, "expand: prompt closes")
        await waitUntil { pane.network.signInRequest != nil }
        check(pane.network.signInRequest == .expandServer(urlA), "expand: wrong password asks again")

        pane.signIn(for: .expandServer(urlA), credentials: right)
        await waitUntil { pane.childItems[urlA] != nil }
        check(pane.childItems[urlA]?.map(\.name) == ["files"], "expand: shares appear")
        check(pane.expandedFolders.contains(urlA) && pane.currentURL == list, "expand: stays in the Network list")

        network.attempts = []
        pane.openItem(item(shareA))
        await waitUntil { pane.currentURL == box.root }
        check(network.attempts == ["\(hostA) pw-a"] && pane.currentURL == box.root, "expand: credentials reused to open a share")
    }

    await test("signing in to an opened server") { box in
        let (pane, network) = pane(at: urlA, box)
        await pane.reload()
        check(pane.network.signInRequest == .openServer(host: hostA), "open: asks for the server's password")
        pane.signIn(for: .openServer(host: hostA), credentials: right)
        await waitUntil { !pane.displayItems.isEmpty }
        check(pane.displayItems.map(\.fileItem.name) == ["files"], "open: shares appear")

        // Coming back from a share, for example.
        await pane.reload()
        check(pane.network.signInRequest == nil && pane.displayItems.count == 1, "open: doesn't ask again")

        network.passwords[hostA] = "changed"
        network.attempts = []
        await pane.reload()
        check(network.attempts == ["\(hostA) pw-a", "\(hostA) -"], "open: old password refused, then tried as a guest")
        check(pane.network.signInRequest == .openServer(host: hostA) && pane.displayItems.isEmpty, "open: asks once it's changed")
    }

    await test("prompts for different servers") { box in
        let (pane, network) = pane(at: list, box)
        pane.toggleExpanded(item(urlA))
        await waitUntil { pane.network.signInRequest != nil }
        // Another server also needs a password while the first prompt is open.
        pane.toggleExpanded(item(urlB))
        await waitUntil { network.attempts.count == 2 && !pane.expandedFolders.contains(urlB) }
        check(pane.network.signInRequest == .expandServer(urlA), "two servers: open prompt isn't replaced")

        // Cancel the first, then open a share on the other.
        pane.network.signInRequest = nil
        pane.openItem(item(shareB))
        await waitUntil { pane.network.signInRequest != nil }
        check(pane.network.signInRequest?.host == hostB, "cancelled prompt: next one names the right server")
        network.attempts = []
        pane.signIn(for: .mountShare(shareB), credentials: NetworkCredentials(username: "u", password: "pw-b"))
        await waitUntil { pane.currentURL == box.root }
        check(network.attempts == ["\(hostB) pw-b"], "cancelled prompt: password goes to the right server")
    }
}
