import Foundation

enum NetworkServiceType: String, Hashable {
    case smb
    case afp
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

struct NetworkShare: Identifiable, Hashable {
    let id: String
    let name: String
    let hostname: String
    let type: NetworkServiceType

    var mountURL: URL {
        URL(string: "\(type.rawValue)://\(hostname)/\(name)")!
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
