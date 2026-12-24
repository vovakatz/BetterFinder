import AppKit

/// Stands in for servers that each accept one password.
private final class FakeNetwork: NetworkService {
    var passwords: [String: String]
    let mountPoint: URL
    var attempts: [String] = []
    var isOffline = false

    init(passwords: [String: String], mountPoint: URL) {
        self.passwords = passwords
        self.mountPoint = mountPoint
    }

    private func accepts(_ host: String, _ credentials: NetworkCredentials?) -> Bool {
        attempts.append("\(host) \(credentials?.password ?? "-")")
        return credentials?.password == passwords[host]
    }

    override func enumerateShares(on hostname: String, credentials: NetworkCredentials?) async -> ShareEnumerationResult {
        if isOffline { return .error("No route to host") }
        guard accepts(hostname, credentials) else { return .authRequired }
        return .success([NetworkShare(id: "\(hostname)/files", name: "files", hostname: hostname, type: .smb)])
    }

    override func mountShare(url: URL, credentials: NetworkCredentials?) async -> MountResult {
        if isOffline { return .error("No route to host") }
        return accepts(url.host() ?? "", credentials) ? .mounted(mountPoint) : .authRequired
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

    func makePane(at url: URL, _ box: Sandbox) -> (FileListViewModel, FakeNetwork) {
        let network = FakeNetwork(passwords: [hostA: "pw-a", hostB: "pw-b"], mountPoint: box.root)
        return (FileListViewModel(startURL: url, networkService: network), network)
    }

    await test("signing in after expanding a server") { box in
        let (pane, network) = makePane(at: list, box)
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
        let (pane, network) = makePane(at: urlA, box)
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

    await test("servers that can't be reached") { box in
        var alerts: [String] = []
        ConflictPrompt.answer = { alerts.append($0.messageText); return .alertFirstButtonReturn }
        defer { ConflictPrompt.answer = nil }

        let (pane, network) = makePane(at: urlA, box)
        network.isOffline = true
        await pane.reload()
        check(pane.errorMessage == "No route to host" && pane.network.signInRequest == nil, "offline: opening shows why")

        let (listPane, listNetwork) = makePane(at: list, box)
        listNetwork.isOffline = true
        listPane.toggleExpanded(item(urlA))
        await waitUntil { !alerts.isEmpty }
        check(alerts == ["The shares on “\(ServerAddress.displayName(hostA))” couldn’t be listed."] && listPane.expandedFolders.isEmpty, "offline: expanding shows why")
        alerts = []
        listPane.openItem(item(shareA))
        await waitUntil { !alerts.isEmpty }
        check(alerts == ["The server couldn’t be opened."] && !listPane.isLoading, "offline: mounting shows why")
        check(listPane.network.signInRequest == nil, "offline: no password asked for")
    }

    await test("mount errors") { _ in
        let url = URL(string: "smb://nas.local/docs")!
        check([EAUTH, EACCES, -5023].allSatisfy { NetworkService.failure($0, url: url) == .authRequired }, "mount: refused password")
        check(NetworkService.failure(-128, url: url) == .cancelled, "mount: cancelled")
        check(NetworkService.failure(ENOENT, url: url) == .error("“docs” wasn’t found on “nas”."), "mount: missing share")
        check(NetworkService.failure(EHOSTUNREACH, url: url) == .error("“nas” can’t be used: No route to host."), "mount: unreachable")
        let shares = await NetworkService().enumerateShares(on: "127.0.0.1:1")
        if case .error(let message) = shares { check(message.contains("refused"), "list: real error \(message)") } else { check(false, "list: not a password problem") }
    }

    await test("prompts for different servers") { box in
        let (pane, network) = makePane(at: list, box)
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

    await test("recent servers") { _ in
        // The test binary has its own preferences, so this isn't the app's list.
        let defaults = UserDefaults.standard, key = RecentServers.key
        defer { defaults.removeObject(forKey: key) }
        defaults.set(["smb://nas/a", "smb://me:s%40cret@nas/docs", "smb://me@nas/docs"], forKey: key)
        RecentServers.removeStoredPasswords()
        check(RecentServers.all == ["smb://nas/a", "smb://me@nas/docs"], "recents: stored passwords removed \(RecentServers.all)")

        let url = NetworkSession.serverURL(from: " smb://bob:pw@nas/music ")
        check(url?.password() == "pw", "recents: password still used to connect")
        check(RecentServers.all.first == "smb://bob@nas/music" && !RecentServers.all.joined().contains("pw"), "recents: added without it")
        _ = NetworkSession.serverURL(from: "smb://bob:other@nas/music")
        check(RecentServers.all.count == 3, "recents: listed once")
        check(NetworkSession.serverURL(from: "http://nas") == nil && RecentServers.all.count == 3, "recents: bad address not added")
        for i in 0..<12 { RecentServers.add("smb://nas/\(i)") }
        check(RecentServers.all.count == 10 && RecentServers.all.first == "smb://nas/11", "recents: newest ten kept")
    }

    await test("share names") { _ in
        // The format smbutil uses: "%-48s%-8s%s".
        func line(_ name: String, _ type: String, _ comment: String = "") -> String {
            let pad = { (text: String, width: Int) in text + String(repeating: " ", count: max(0, width - text.utf8.count)) }
            return pad(name, 48) + pad(type, 8) + comment
        }
        let long = "A share with a very long name that goes past the column"
        let output = [
            line("Share", "Type", "Comments"), String(repeating: "-", count: 31),
            line("docs", "Disk", "Shared docs"), line("Time Machine", "Disk"), line("Müsik & Disk 2", "Disk"), line(long, "Disk", "x"),
            line("50% #1?", "Disk"), line("IPC$", "Pipe", "Not a Disk    really"), line("Office Printer", "Printer"), "", "7 shares listed"
        ].joined(separator: "\n")
        let shares = NetworkService.parseShareOutput(output, hostname: "nas.local")
        let names = shares.map { $0.name }
        check(names == ["docs", "Time Machine", "Müsik & Disk 2", long, "50% #1?"], "shares: names read whole \(names)")
        check(shares.map { $0.mountURL.lastPathComponent } == names, "shares: names survive in the address")
        check(shares.allSatisfy { $0.mountURL.host() == "nas.local" && $0.mountURL.query() == nil }, "shares: address leads to the server")
    }

    await test("server names") { _ in
        check(ServerAddress.host(forServiceName: "Diskstation") == "Diskstation.local", "server: plain name")
        for name in ["My Mac", "Vova’s MacBook Pro (2)", "50% #1?", "a/b:c@d", "Müsik", "Mac.2"] {
            let host = ServerAddress.host(forServiceName: name)
            let url = NetworkHost(id: name, name: name, hostname: host, services: [.smb]).networkURL
            check(url.host() == host, "server \(name): address survives in a URL \(url)")
            let state = NavigationState(url: url)
            check(state.pathComponents.map { $0.name } == ["Network", name], "server \(name): shown by name")
            let share = NetworkShare(id: "", name: "docs", hostname: url.host() ?? "", type: .smb).mountURL
            check(share.host() == host && share.path == "/docs", "server \(name): share address \(share)")
        }
    }
}
