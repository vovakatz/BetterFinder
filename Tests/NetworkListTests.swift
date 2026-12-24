import Foundation
import Network

/// Stands in for Bonjour. The tests say what it finds.
private final class FakeSearch: NetworkService {
    var searches = 0
    var isSearching = false

    override var discoveryTimeout: Duration { .milliseconds(50) }

    override func startDiscovery() {
        stopDiscovery()
        searches += 1
        isSearching = true
    }

    override func stopDiscovery() {
        super.stopDiscovery()
        isSearching = false
    }
}

private let denied = NWBrowser.State.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))

func runNetworkListTests() async {
    func makePane() async -> (FileListViewModel, FakeSearch) {
        let search = FakeSearch()
        let pane = FileListViewModel(startURL: URL(string: "network://")!, networkService: search)
        await pane.reload()
        return (pane, search)
    }
    func names(_ pane: FileListViewModel) -> [String] { pane.displayItems.map(\.fileItem.name) }
    func timeOut() async { try? await Task.sleep(for: .milliseconds(150)) }

    await test("servers are listed as they're found") { _ in
        let (pane, search) = await makePane()
        check(pane.isLoading && pane.errorMessage == nil, "search: shown as loading at first")
        search.searchChanged(to: .ready, for: .smb)
        check(pane.isLoading, "search: still loading once it's running")

        search.serversChanged(to: ["Diskstation"], for: .smb)
        check(names(pane) == ["Diskstation"] && !pane.isLoading, "search: first server appears at once")

        await timeOut()
        search.serversChanged(to: ["Diskstation", "Atlas"], for: .smb)
        check(names(pane) == ["Atlas", "Diskstation"], "search: slow server appears, in order \(names(pane))")

        search.serversChanged(to: ["Diskstation"], for: .afp)
        check(names(pane) == ["Atlas", "Diskstation"], "search: a server with both kinds of sharing is listed once")
        search.serversChanged(to: ["Atlas"], for: .smb)
        check(names(pane) == ["Atlas", "Diskstation"], "search: listed while it still has one of them")
        search.serversChanged(to: [], for: .afp)
        check(names(pane) == ["Atlas"], "search: server that left is removed")
    }

    await test("no servers on the network") { _ in
        let (pane, search) = await makePane()
        await timeOut()
        check(!pane.isLoading && pane.errorMessage == "No servers found", "none: says so")
        check(pane.errorAction == .connectToServer, "none: offers Connect to Server")
        pane.performErrorAction()
        check(pane.showConnectToServer, "none: opens Connect to Server")

        search.serversChanged(to: ["Diskstation"], for: .smb)
        check(names(pane) == ["Diskstation"] && pane.errorMessage == nil && pane.errorAction == nil, "none: late server replaces the message")
    }

    await test("Local Network access is off") { _ in
        let (pane, search) = await makePane()
        search.searchChanged(to: denied, for: .smb)
        check(!pane.isLoading && pane.errorMessage?.contains("Local Network") == true, "denied: says so")
        check(pane.errorAction == .allowLocalNetwork, "denied: offers System Settings")
        await timeOut()
        check(pane.errorAction == .allowLocalNetwork, "denied: not mistaken for an empty network")

        // Coming back from System Settings.
        pane.retryIfNetworkDenied()
        await waitUntil { search.searches == 2 }
        check(search.searches == 2 && pane.isLoading && pane.errorMessage == nil, "denied: searches again")
        search.serversChanged(to: ["Diskstation"], for: .smb)
        check(names(pane) == ["Diskstation"] && pane.errorMessage == nil, "denied: servers appear once allowed")

        pane.retryIfNetworkDenied()
        await timeOut()
        check(search.searches == 2, "allowed: coming back doesn't search again")
    }

    await test("access allowed during the search") { _ in
        let (pane, search) = await makePane()
        search.searchChanged(to: denied, for: .smb)
        search.searchChanged(to: .ready, for: .smb)
        check(pane.errorAction != .allowLocalNetwork, "allowed: message goes away")
        search.serversChanged(to: ["Diskstation"], for: .smb)
        check(names(pane) == ["Diskstation"], "allowed: servers appear")
    }

    await test("search fails") { _ in
        let (pane, search) = await makePane()
        search.searchChanged(to: .failed(.posix(.ENETDOWN)), for: .smb)
        check(!pane.isLoading && pane.errorMessage?.hasPrefix("The network couldn’t be searched") == true, "failed: says so")
        check(pane.errorAction == nil, "failed: not blamed on access")
    }

    await test("leaving the Network list") { box in
        try box.file("a.txt")
        let (pane, search) = await makePane()
        check(search.isSearching, "leave: searching while it's shown")
        pane.navigate(to: box.root)
        check(!search.isSearching, "leave: search stops")
        await waitUntil { !pane.isLoading }
        search.serversChanged(to: ["Diskstation"], for: .smb)
        await timeOut()
        check(names(pane) == ["a.txt"] && pane.errorMessage == nil, "leave: late results don't replace the folder \(names(pane))")
    }
}
