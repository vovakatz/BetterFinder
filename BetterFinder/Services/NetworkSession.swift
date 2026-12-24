import Foundation

/// A pane's connections to network servers: which passwords it knows, and
/// whether it needs to ask for one. The pane decides what to show.
@Observable
final class NetworkSession {
    /// The sign-in prompt being shown, if any.
    var signInRequest: SignInRequest?

    private let service: NetworkService
    /// Credentials that worked, by host. Kept until the pane closes.
    private var storedCredentials: [String: NetworkCredentials] = [:]

    init(service: NetworkService = NetworkService()) {
        self.service = service
    }

    // MARK: - Browsing

    /// The servers found so far.
    var servers: [FileItem] { service.hostsAsFileItems() }
    var discoveryProblem: DiscoveryProblem? { service.discoveryProblem }
    var discoveryTimeout: Duration { service.discoveryTimeout }

    /// Looks for servers until `stopLookingForServers`. `onChange` is called
    /// each time `servers` or `discoveryProblem` may have changed.
    func lookForServers(onChange: @escaping () -> Void) {
        service.onDiscoveryChange = onChange
        service.startDiscovery()
    }

    func stopLookingForServers() {
        service.onDiscoveryChange = nil
        service.stopDiscovery()
    }

    enum Shares {
        case loaded([FileItem])
        case signInNeeded
        case failed(String)
    }

    /// Tries `credentials` if given, otherwise any that are known for the host.
    func shares(on host: String, credentials entered: NetworkCredentials? = nil) async -> Shares {
        let credentials = entered ?? knownCredentials(for: host)
        var result = await service.enumerateShares(on: host, credentials: credentials)
        if case .success = result {
            // Keep them for opening the shares.
            if let credentials { storedCredentials[host] = credentials }
        } else if case .authRequired = result, entered == nil, credentials != nil {
            // The password may have changed, but guests may still be allowed.
            storedCredentials[host] = nil
            result = await service.enumerateShares(on: host, credentials: nil)
        }

        switch result {
        case .success(let shares): return .loaded(service.sharesAsFileItems(shares))
        case .authRequired: return .signInNeeded
        case .error(let message): return .failed(message)
        }
    }

    func mount(_ url: URL, credentials: NetworkCredentials?) async -> MountResult {
        await service.mountShare(url: url, credentials: credentials)
    }

    // MARK: - Signing in

    func knownCredentials(for host: String) -> NetworkCredentials? {
        storedCredentials[host] ?? KeychainService.load(for: host)
    }

    /// Leaves an open prompt alone, so a password being typed for one server
    /// can't end up at another.
    func askToSignIn(_ request: SignInRequest) {
        guard signInRequest == nil else { return }
        signInRequest = request
    }

    /// Closes the prompt, and saves the credentials if the user chose to.
    func finishPrompt(for request: SignInRequest, credentials: NetworkCredentials) {
        signInRequest = nil
        if credentials.saveToKeychain, !request.host.isEmpty {
            KeychainService.save(username: credentials.username, password: credentials.password, for: request.host)
        }
    }

    // MARK: - Connect to Server

    /// Adds the address to the recent servers. Returns nil if it isn't valid.
    static func serverURL(from address: String) -> URL? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "smb" || url.scheme == "afp" else { return nil }
        RecentServers.add(trimmed)
        return url
    }
}
