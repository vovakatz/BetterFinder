import AppKit

struct OpenWithApp: Identifiable {
    let url: URL
    let name: String
    var isDefault = false

    var id: URL { url }

    var icon: NSImage {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}

/// Finds apps for the Open With menu. SwiftUI builds submenus together with the
/// context menu, even if they're never opened, so this has to be quick however
/// many files are selected.
enum OpenWith {
    /// The apps that can open every one of `files`: the default app first,
    /// then by name.
    static func apps(for files: Set<URL>) -> [OpenWithApp] {
        // One file of each kind is enough. Reading their types from disk would
        // take half a second for 20,000 files.
        var samples: [String: URL] = [:]
        for file in files { samples[file.pathExtension] = file }

        var found: Set<URL>?
        for file in samples.values where found?.isEmpty != true {
            let apps = Set(NSWorkspace.shared.urlsForApplications(toOpen: file))
            found = found?.intersection(apps) ?? apps
        }
        guard let shared = found, !shared.isEmpty else { return [] }

        let defaults = Set(samples.values.map { NSWorkspace.shared.urlForApplication(toOpen: $0) })
        let defaultApp = defaults.count == 1 ? defaults.first ?? nil : nil
        let apps = shared.map { OpenWithApp(url: $0, name: displayName(of: $0), isDefault: $0 == defaultApp) }
        return withUniqueNames(apps).sorted {
            $0.isDefault != $1.isDefault ? $0.isDefault : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Apps with a Dock icon that are running now.
    static func runningApps() -> [OpenWithApp] {
        let urls = Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL))
        return withUniqueNames(urls.map { OpenWithApp(url: $0, name: displayName(of: $0)) })
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Tells apps with the same name apart by the folder they're in.
    static func withUniqueNames(_ apps: [OpenWithApp]) -> [OpenWithApp] {
        let counts = Dictionary(apps.map { ($0.name, 1) }, uniquingKeysWith: +)
        return apps.map { app in
            guard counts[app.name, default: 0] > 1 else { return app }
            let folder = (app.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
            return OpenWithApp(url: app.url, name: "\(app.name) (\(folder))", isDefault: app.isDefault)
        }
    }

    static func displayName(of app: URL) -> String {
        let name = app.displayName
        // It's there if Finder is set to show all extensions.
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}
