import Foundation

/// The addresses offered in Connect to Server, newest first.
enum RecentServers {
    static let key = "recentServers"

    static var all: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func add(_ address: String) {
        let address = withoutPassword(address)
        let others = all.filter { $0 != address }
        UserDefaults.standard.set(Array(([address] + others).prefix(10)), forKey: key)
    }

    /// Earlier versions stored addresses with any password typed in them.
    static func removeStoredPasswords() {
        let stored = all
        var cleaned: [String] = []
        for address in stored.map(withoutPassword) where !cleaned.contains(address) { cleaned.append(address) }
        if cleaned != stored { UserDefaults.standard.set(cleaned, forKey: key) }
    }

    /// Keeps the user name.
    static func withoutPassword(_ address: String) -> String {
        guard var components = URLComponents(string: address), components.password != nil else { return address }
        components.password = nil
        return components.string ?? ""
    }
}
