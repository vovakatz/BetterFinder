import Foundation
import Network

enum NetworkServiceType: String, Hashable {
    case smb
    case afp
}

/// The host part of a server's address, as it appears in its URLs.
nonisolated enum ServerAddress {
    private static let serviceSuffix = "._smb._tcp.local"

    /// The address of a server found on the local network. Names that can't be
    /// host names, such as "My Mac", are reached through their Bonjour service.
    static func host(forServiceName name: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        if name.unicodeScalars.allSatisfy(plain.contains) { return name + ".local" }
        let allowed = plain.union(CharacterSet(charactersIn: "._"))
        return (name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") + serviceSuffix
    }

    /// What to call the server when talking to the user.
    static func displayName(_ host: String) -> String {
        var name = host
        for suffix in [serviceSuffix, ".local"] where name.lowercased().hasSuffix(suffix) {
            name.removeLast(suffix.count)
            break
        }
        return name.removingPercentEncoding ?? name
    }
}

struct NetworkHost: Identifiable, Hashable {
    let id: String
    let name: String
    let hostname: String
    var services: Set<NetworkServiceType>

    var networkURL: URL {
        URL(string: "network://\(hostname)")!
    }
}

/// Why the network can't be searched for servers.
enum DiscoveryProblem: Equatable {
    /// BetterFinder is off in System Settings under Local Network.
    case accessDenied
    case failed(String)

    /// Returns nil if the search is working.
    init?(_ state: NWBrowser.State) {
        switch state {
        case .waiting(.dns(let code)) where Int(code) == kDNSServiceErr_PolicyDenied:
            self = .accessDenied
        case .waiting(let error), .failed(let error):
            self = .failed(error.localizedDescription)
        default:
            return nil
        }
    }
}

struct NetworkShare: Identifiable, Hashable {
    let id: String
    let name: String
    let hostname: String
    let type: NetworkServiceType

    var mountURL: URL {
        // Escaped, since a share's name can contain spaces, "#", "?" or "%".
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/;"))
        let path = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        return URL(string: "\(type.rawValue)://\(hostname)/\(path)")!
    }
}

struct NetworkCredentials {
    var username = ""
    var password = ""
    var saveToKeychain = false
}

/// What a pane needs a user name and password for.
enum SignInRequest: Identifiable, Hashable {
    /// Showing a server's shares as the pane's contents.
    case openServer(host: String)
    /// Showing a server's shares under its row in the Network list.
    case expandServer(URL)
    case mountShare(URL)

    var id: Self { self }

    var host: String {
        switch self {
        case .openServer(let host): host
        case .expandServer(let url), .mountShare(let url): url.host() ?? ""
        }
    }
}

enum MountResult: Equatable {
    case mounted(URL)
    case authRequired
    /// The user closed the sign-in window that macOS showed.
    case cancelled
    case error(String)
}

enum ShareEnumerationResult {
    case success([NetworkShare])
    case authRequired
    case error(String)
}
