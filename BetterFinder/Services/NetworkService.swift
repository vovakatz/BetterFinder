import Foundation
import Network
import NetFS
import AppKit

/// Not final, so tests can stand in for a server.
@Observable
class NetworkService {
    private(set) var discoveredHosts: [NetworkHost] = []
    /// Called when servers appear or leave, and when the search stops or starts working.
    @ObservationIgnored var onDiscoveryChange: (() -> Void)?
    /// How long to wait for a first server before saying there are none.
    var discoveryTimeout: Duration { .seconds(3) }

    @ObservationIgnored private var browsers: [NetworkServiceType: NWBrowser] = [:]
    @ObservationIgnored private var serverNames: [NetworkServiceType: Set<String>] = [:]
    @ObservationIgnored private var problems: [NetworkServiceType: DiscoveryProblem] = [:]

    deinit {
        for browser in browsers.values { browser.cancel() }
    }

    // MARK: - Discovery

    var discoveryProblem: DiscoveryProblem? { problems[.smb] ?? problems[.afp] }

    /// Starts a new search, which runs until `stopDiscovery`.
    func startDiscovery() {
        stopDiscovery()
        browse("_smb._tcp", for: .smb)
        browse("_afpovertcp._tcp", for: .afp)
    }

    func stopDiscovery() {
        for browser in browsers.values { browser.cancel() }
        browsers = [:]
        serverNames = [:]
        problems = [:]
        discoveredHosts = []
    }

    /// Info.plist has to list every service type used here.
    private func browse(_ bonjourType: String, for type: NetworkServiceType) {
        let browser = NWBrowser(for: .bonjour(type: bonjourType, domain: nil), using: NWParameters())
        browsers[type] = browser
        // A cancelled browser can still have an update on its way.
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browsers[type] === browser else { return }
            self.searchChanged(to: state, for: type)
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browsers[type] === browser else { return }
            let names = results.compactMap { result -> String? in
                guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                return name
            }
            self.serversChanged(to: Set(names), for: type)
        }
        browser.start(queue: .main)
    }

    func searchChanged(to state: NWBrowser.State, for type: NetworkServiceType) {
        problems[type] = DiscoveryProblem(state)
        onDiscoveryChange?()
    }

    /// `names` is every server with this type of sharing, not only the new ones.
    func serversChanged(to names: Set<String>, for type: NetworkServiceType) {
        serverNames[type] = names
        var hosts: [String: NetworkHost] = [:]
        for type in [NetworkServiceType.smb, .afp] {
            for name in serverNames[type] ?? [] {
                let hostname = ServerAddress.host(forServiceName: name)
                let id = hostname.lowercased()
                hosts[id, default: NetworkHost(id: id, name: name, hostname: hostname, services: [])].services.insert(type)
            }
        }
        discoveredHosts = Array(hosts.values)
        onDiscoveryChange?()
    }

    // MARK: - Share Enumeration

    func enumerateShares(on hostname: String, credentials: NetworkCredentials? = nil) async -> ShareEnumerationResult {
        // smbutil finds plain names itself, but needs the full address of a service.
        let cleanHost = hostname.hasSuffix("._tcp.local")
            ? hostname
            : ServerAddress.inURL(hostname.replacingOccurrences(of: ".local", with: ""))

        let result: ProcessResult
        if let credentials, !credentials.username.isEmpty {
            let user = credentials.username.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? credentials.username
            if credentials.password.isEmpty {
                result = await ProcessRunner.run("/usr/bin/smbutil", arguments: ["view", "//\(user):@\(cleanHost)"])
            } else {
                result = await PasswordPrompt.run(
                    "/usr/bin/smbutil", arguments: ["view", "//\(user)@\(cleanHost)"], password: credentials.password
                )
            }
        } else {
            result = await ProcessRunner.run("/usr/bin/smbutil", arguments: ["view", "//\(cleanHost)"])
        }

        if result.exitCode != 0 {
            // 77 is EX_NOPERM. Connection problems have codes of their own.
            if result.exitCode == 77 || result.stderr.localizedCaseInsensitiveContains("authentication") {
                return .authRequired
            }
            let message = result.stderr
                .replacingOccurrences(of: "smbutil: ", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .error(message.isEmpty ? "Failed to connect to \(ServerAddress.displayName(hostname))" : message)
        }

        return .success(Self.parseShareOutput(result.stdout, hostname: hostname))
    }

    /// Reads the shares from what `smbutil view` prints. Each line has the name
    /// in the first 48 bytes, the type in the next 8, then a comment.
    nonisolated static func parseShareOutput(_ output: String, hostname: String) -> [NetworkShare] {
        output.split(separator: "\n").compactMap { line in
            let bytes = Array(line.utf8)
            let disk = Array("Disk    ".utf8)
            guard bytes.count >= 48 else { return nil }

            // A longer name pushes the type to the right.
            var type = 48
            let isOtherType = ["Pipe    ", "Printer "].contains { bytes[48...].starts(with: $0.utf8) }
            while !isOtherType, type < bytes.count, !bytes[type...].starts(with: disk) { type += 1 }
            guard !isOtherType, type < bytes.count else { return nil }

            let name = String(decoding: bytes[..<type], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return NetworkShare(id: "\(hostname)/\(name)", name: name, hostname: hostname, type: .smb)
        }
    }

    // MARK: - Mounting

    /// Without credentials, macOS uses any it has saved and may ask for them itself.
    func mountShare(url: URL, credentials: NetworkCredentials? = nil) async -> MountResult {
        let hasCredentials = credentials?.username.isEmpty == false
        let user = hasCredentials ? credentials?.username : nil
        let password = hasCredentials ? credentials?.password : nil
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.mount(url, user: user, password: password))
            }
        }
    }

    private nonisolated static func mount(_ url: URL, user: String?, password: String?) -> MountResult {
        let options = NSMutableDictionary()
        // If these credentials are refused, the app asks again.
        if user != nil { options[kNAUIOptionKey] = kNAUIOptionNoUI }
        var mountPoints: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(
            url as CFURL, nil, user as CFString?, password as CFString?, options, nil, &mountPoints
        )
        let paths = mountPoints?.takeRetainedValue() as? [String]
        if status == 0, let path = paths?.first {
            return .mounted(URL(filePath: path, directoryHint: .isDirectory))
        }
        if status == EEXIST, let mount = existingMount(of: url) { return .mounted(mount) }
        return failure(status, url: url)
    }

    /// Positive codes are from errno, negative ones from macOS.
    nonisolated static func failure(_ status: Int32, url: URL) -> MountResult {
        let host = url.host().map(ServerAddress.displayName) ?? "The server"
        switch status {
        // The last three: AFP access denied, AFP not signed in, no guests allowed.
        case EAUTH, ENEEDAUTH, EACCES, EPERM, -5000, -5023, -6004:
            return .authRequired
        case ECANCELED, -128:
            return .cancelled
        case ENOENT:
            return .error("“\(url.lastPathComponent)” wasn’t found on “\(host)”.")
        case ENETFSPWDNEEDSCHANGE:
            return .error("Your password for “\(host)” has to be changed first.")
        case ENETFSACCOUNTRESTRICTED:
            return .error("Your account on “\(host)” is restricted.")
        case 1...:
            return .error("“\(host)” can’t be used: \(String(cString: strerror(status))).")
        default:
            return .error("“\(host)” can’t be used (error \(status)).")
        }
    }

    private nonisolated static func existingMount(of url: URL) -> URL? {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeURLForRemountingKey]) ?? []
        let sameShare = volumes.compactMap { volume -> (volume: URL, host: String?)? in
            guard let source = try? volume.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting,
                  source.path.caseInsensitiveCompare(url.path) == .orderedSame else { return nil }
            return (volume, source.host())
        }
        // The same server can be mounted under another name, such as its address.
        return sameShare.first { $0.host?.lowercased() == url.host()?.lowercased() }?.volume
            ?? (sameShare.count == 1 ? sameShare[0].volume : nil)
    }

    // MARK: - FileItem Conversion

    private func sfSymbolImage(_ name: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(named: NSImage.networkName)!
    }

    func hostsAsFileItems() -> [FileItem] {
        let icon = sfSymbolImage("desktopcomputer")
        return discoveredHosts.map { host in
            FileItem(
                id: host.networkURL,
                name: host.name,
                isDirectory: true,
                isPackage: false,
                isHidden: false,
                fileSize: 0,
                dateModified: nil,
                kind: "Network Computer",
                icon: icon,
                deferredIconURL: nil
            )
        }
    }

    func sharesAsFileItems(_ shares: [NetworkShare]) -> [FileItem] {
        let icon = sfSymbolImage("externaldrive.connected.to.line.below")
        return shares.map { share in
            FileItem(
                id: share.mountURL,
                name: share.name,
                isDirectory: true,
                isPackage: false,
                isHidden: false,
                fileSize: 0,
                dateModified: nil,
                kind: "Network Share",
                icon: icon,
                deferredIconURL: nil
            )
        }
    }
}
