import Foundation
import AppKit

enum FileListMode: Equatable {
    case directory(URL)
    case tagQuery(FileTag)
}

struct DisplayItem: Identifiable {
    let fileItem: FileItem
    let depth: Int
    var id: URL { fileItem.id }
}

@Observable
final class FileListViewModel {
    private let fileSystemService = FileSystemService()
    let networkService = NetworkService()
    private let tagQueryService = TagQueryService()
    private let xattrObserver = TagFSEventsObserver()

    /// Changed only by `show`.
    private(set) var mode: FileListMode = .directory(URL(fileURLWithPath: NSHomeDirectory()))
    private(set) var navigationState: NavigationState
    private(set) var items: [FileItem] = []
    private(set) var isLoading = false
    /// Why the current location can't be shown. This replaces the file list, so
    /// failed actions go to `ConflictPrompt.showErrors` instead.
    private(set) var errorMessage: String?
    var needsFullDiskAccess = false
    var sortCriteria = SortCriteria()
    var showHiddenFiles = false
    var expandedFolders: Set<URL> = []
    var childItems: [URL: [FileItem]] = [:]
    @ObservationIgnored private var _selectedItems: Set<URL> = []
    @ObservationIgnored private var _selectionCount: Int = 0

    /// Selection count — lightweight property for status bar.
    /// Tracked separately so that changes don't cascade to the heavy List view.
    var selectionCount: Int {
        get {
            access(keyPath: \.selectionCount)
            return _selectionCount
        }
        set {
            withMutation(keyPath: \.selectionCount) {
                _selectionCount = newValue
            }
        }
    }

    /// The current selection.
    var selectedItems: Set<URL> {
        get {
            access(keyPath: \.selectedItems)
            return _selectedItems
        }
        set {
            withMutation(keyPath: \.selectedItems) {
                _selectedItems = newValue
            }
            selectionCount = newValue.count
        }
    }

    var viewMode: ViewMode = .list
    @ObservationIgnored private var _searchFilter: String = ""
    var searchFilter: String {
        get {
            access(keyPath: \.searchFilter)
            return _searchFilter
        }
        set {
            withMutation(keyPath: \.searchFilter) {
                _searchFilter = newValue
            }
            rebuildDisplayItems()
        }
    }

    // Clipboard & delete state
    var clipboardService: ClipboardService?
    var fileOperationQueue: FileOperationQueue?
    var clipboard: (urls: Set<URL>, isCut: Bool)? {
        guard let entry = clipboardService?.current else { return nil }
        return (urls: entry.urls, isCut: entry.isCut)
    }
    var showDeleteConfirmation = false
    var itemsToDelete: Set<URL> = []
    /// The window that shows this pane's conflict prompts.
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored private var isResolvingConflicts = false

    // Permission error state (privileged file operations)
    var showPermissionError = false
    var permissionErrorItemName: String = ""
    private var permissionErrorURL: URL?
    private var remainingTrashItems: [URL] = []
    private var isPermissionDeletePermanent = false
    /// Errors from the current trash or delete, held while it stops to ask about
    /// permissions and shown together at the end.
    private var deleteErrors: [String] = []

    // Move (drop) state
    var showMoveConfirmation = false
    var pendingMoveURLs: [URL] = []
    var pendingMoveDestination: URL?
    var pendingMoveNames: [String] { pendingMoveURLs.map { $0.lastPathComponent } }
    var pendingMoveDestinationName: String { (pendingMoveDestination ?? currentURL).lastPathComponent }

    // Copy (drop with Cmd) state
    var showCopyConfirmation = false
    var pendingCopyURLs: [URL] = []
    var pendingCopyDestination: URL?
    var pendingCopyNames: [String] { pendingCopyURLs.map { $0.lastPathComponent } }
    var pendingCopyDestinationName: String { (pendingCopyDestination ?? currentURL).lastPathComponent }

    // Network auth state
    var showAuthSheet = false
    var pendingMountURL: URL?
    var pendingAuthHostname: String?  // non-nil when auth is for share enumeration
    var showConnectToServer = false
    private var storedCredentials: [String: NetworkCredentials] = [:]  // hostname -> creds
    private var directoryMonitors: [URL: DispatchSourceFileSystemObject] = [:]
    private var refreshDebounceTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    /// Goes up when the location changes or reloads. A load that finishes under
    /// a different number is out of date, and its results are dropped.
    private var loadID = 0

    /// Resolves view settings for a folder path: stored deviation overrides app default.
    private func applyResolvedSettings(for path: String) {
        let stored = FolderViewSettingsStore.shared.settings(for: path)
        let defaults = AppSettings.shared
        viewMode = stored.viewMode ?? defaults.defaultViewMode
        sortCriteria = stored.sortCriteria ?? defaults.defaultSortCriteria
        showHiddenFiles = stored.showHiddenFiles ?? defaults.showHiddenFilesByDefault
    }

    private var isTagView: Bool {
        if case .tagQuery = mode { return true }
        return false
    }

    /// True when the current mode is a directory whose deviations should be persisted.
    private var canPersistFolderSettings: Bool {
        if case .directory = mode { return true }
        return false
    }

    var volumeStatusText: String {
        if navigationState.isNetworkURL { return "" }
        do {
            let values = try currentURL.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeTotalCapacityKey
            ])
            if let available = values.volumeAvailableCapacityForImportantUsage,
               let total = values.volumeTotalCapacity {
                let availStr = available.formattedFileSize
                let totalStr = Int64(total).formattedFileSize
                return "\(availStr) of \(totalStr) available"
            }
        } catch {}
        return ""
    }

    private(set) var displayItems: [DisplayItem] = []

    private func rebuildDisplayItems() {
        let filter = _searchFilter
        let filtered = filter.isEmpty ? items : items.filter { matchesSearch($0.name) }
        var result: [DisplayItem] = []
        func addItems(_ items: [FileItem], depth: Int) {
            for item in items {
                result.append(DisplayItem(fileItem: item, depth: depth))
                if item.isDirectory, expandedFolders.contains(item.url),
                   let children = childItems[item.url] {
                    let filteredChildren = filter.isEmpty ? children : children.filter { matchesSearch($0.name) }
                    addItems(filteredChildren, depth: depth + 1)
                }
            }
        }
        addItems(filtered, depth: 0)
        displayItems = result
    }

    private func matchesSearch(_ name: String) -> Bool {
        let pattern = searchFilter.trimmingCharacters(in: .whitespaces)
        guard !pattern.isEmpty else { return true }

        // Convert glob pattern to regex:
        // - If no wildcards present, treat as *pattern* (substring match)
        // - Otherwise, anchor the glob pattern
        let hasWildcard = pattern.contains("*") || pattern.contains("?")
        let glob = hasWildcard ? pattern : "*\(pattern)*"

        // Convert glob to regex: escape regex-special chars, then replace glob wildcards
        var regex = NSRegularExpression.escapedPattern(for: glob)
        regex = regex.replacingOccurrences(of: "\\*", with: ".*")
        regex = regex.replacingOccurrences(of: "\\?", with: ".")
        regex = "^" + regex + "$"

        guard let re = try? NSRegularExpression(pattern: regex, options: .caseInsensitive) else {
            // Fallback: simple case-insensitive contains
            return name.localizedCaseInsensitiveContains(pattern)
        }
        return re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    var currentURL: URL { navigationState.currentURL }
    /// A tag view isn't in the history. Back returns to the folder under it.
    var canGoBack: Bool { isTagView || navigationState.canGoBack }
    var canGoForward: Bool { navigationState.canGoForward }
    var canGoToParent: Bool { navigationState.canGoToParent }

    var pathComponents: [(name: String, url: URL)] {
        navigationState.pathComponents
    }

    var directoryTitle: String {
        if navigationState.isNetworkURL {
            if let host = currentURL.host(), !host.isEmpty {
                return host.replacingOccurrences(of: ".local", with: "")
            }
            return "Network"
        }
        return currentURL.displayName
    }

    init(startURL: URL? = nil) {
        let resolvedStart = startURL ?? AppSettings.shared.initialURL()
        self.navigationState = NavigationState(url: resolvedStart)
        self.mode = .directory(resolvedStart)
        let stored = FolderViewSettingsStore.shared.settings(for: resolvedStart.path)
        let defaults = AppSettings.shared
        self.viewMode = stored.viewMode ?? defaults.defaultViewMode
        self.sortCriteria = stored.sortCriteria ?? defaults.defaultSortCriteria
        self.showHiddenFiles = stored.showHiddenFiles ?? defaults.showHiddenFilesByDefault
        setupXattrObserver()
        xattrObserver.start(watching: resolvedStart)
    }

    private func setupXattrObserver() {
        xattrObserver.onXattrChange = { [weak self] url in
            guard let self else { return }
            Task { @MainActor in
                await self.refreshTags(for: [url])
            }
        }
    }

    deinit {
        for source in directoryMonitors.values { source.cancel() }
        pollingTask?.cancel()
        xattrObserver.stop()
    }

    /// Switches the pane to a folder or tag. Every change of location goes
    /// through here, so nothing from the previous one is left behind.
    private func show(_ newMode: FileListMode) {
        loadID += 1
        tagQueryService.stop()
        stopAllMonitors()
        refreshDebounceTask?.cancel()

        mode = newMode
        selectedItems.removeAll()
        expandedFolders.removeAll()
        childItems.removeAll()
        items = []
        errorMessage = nil
        needsFullDiskAccess = false
        isLoading = true
        rebuildDisplayItems()

        switch newMode {
        case .directory(let url):
            xattrObserver.start(watching: url)
            applyResolvedSettings(for: url.path)
            Task { await reload() }
        case .tagQuery(let tag):
            xattrObserver.stop()
            startTagQuery(tag)
        }
    }

    func navigate(to url: URL) {
        navigationState.navigate(to: url)
        show(.directory(url))
    }

    func openTagQuery(_ tag: FileTag) {
        show(.tagQuery(tag))
    }

    private func startTagQuery(_ tag: FileTag) {
        tagQueryService.onUpdate = { [weak self] newItems in
            guard let self else { return }
            self.items = newItems
            self.rebuildDisplayItems()
            self.isLoading = false
        }
        tagQueryService.onGatheringFinished = { [weak self] in
            self?.isLoading = false
        }

        tagQueryService.start(for: tag)
    }

    /// Exits tag-query mode and reloads the directory the user was on
    /// when the tag query was opened.
    func closeTagQuery() {
        guard isTagView else { return }
        show(.directory(currentURL))
    }

    func toggleExpanded(_ item: FileItem) {
        if expandedFolders.contains(item.url) {
            expandedFolders.remove(item.url)
        } else {
            expandedFolders.insert(item.url)
            Task { await loadChildren(for: item.url) }
        }
        rebuildDisplayItems()
        updateExpandedMonitors()
    }

    private func loadChildren(for url: URL) async {
        let id = loadID
        let scheme = url.scheme
        if scheme == "network" {
            // Expanding a network host — enumerate its shares
            let host = url.host() ?? ""
            guard !host.isEmpty else { return }
            let creds = storedCredentials[host] ?? KeychainService.load(for: host)
            let result = await networkService.enumerateShares(on: host, credentials: creds)
            guard id == loadID else { return }
            switch result {
            case .success:
                if let creds { storedCredentials[host] = creds }
                childItems[url] = networkService.sharesAsFileItems(for: host)
                rebuildDisplayItems()
            case .authRequired:
                // Need auth to list shares — prompt, then retry
                pendingAuthHostname = host
                pendingMountURL = nil
                showAuthSheet = true
                expandedFolders.remove(url)
                rebuildDisplayItems()
            case .error:
                expandedFolders.remove(url)
                rebuildDisplayItems()
            }
            return
        }

        do {
            let children = try await fileSystemService.loadContents(
                of: url, showHiddenFiles: showHiddenFiles, sortedBy: sortCriteria
            )
            guard id == loadID else { return }
            childItems[url] = children
            rebuildDisplayItems()
        } catch {
            // Silently fail — folder just won't show children
        }
    }

    func openItem(_ item: FileItem) {
        let scheme = item.url.scheme
        if scheme == "network" {
            navigate(to: item.url)
        } else if scheme == "smb" || scheme == "afp" {
            // Use stored or keychain credentials if available
            let host = item.url.host() ?? ""
            let creds = storedCredentials[host] ?? KeychainService.load(for: host)
            Task { await attemptMount(item.url, credentials: creds) }
        } else if item.isDirectory {
            navigate(to: item.url)
        } else if let folder = linkedFolder(of: item.url) {
            navigate(to: folder)
        } else {
            NSWorkspace.shared.open(item.url)
        }
    }

    /// The folder a symlink or Finder alias points to, if any. Links load as
    /// files, because reading a link's properties doesn't follow it.
    private func linkedFolder(of url: URL) -> URL? {
        guard let target = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]),
              target.isDirectory, !target.isPackage else { return nil }
        return target
    }

    func goBack() {
        if isTagView {
            closeTagQuery()
        } else if let url = navigationState.goBack() {
            show(.directory(url))
        }
    }

    func goForward() {
        if let url = navigationState.goForward() {
            show(.directory(url))
        }
    }

    func navigateToParent() {
        if let parent = navigationState.parentURL {
            navigate(to: parent)
        }
    }

    func toggleHiddenFiles() {
        showHiddenFiles.toggle()
        if canPersistFolderSettings {
            let current = showHiddenFiles
            let appDefault = AppSettings.shared.showHiddenFilesByDefault
            FolderViewSettingsStore.shared.update(for: currentURL.path) { settings in
                settings.showHiddenFiles = (current == appDefault) ? nil : current
            }
        }
        Task { await reload() }
    }

    func toggleSort(by field: SortField) {
        if sortCriteria.field == field {
            sortCriteria.ascending.toggle()
        } else {
            sortCriteria.field = field
            sortCriteria.ascending = true
        }
        if canPersistFolderSettings {
            let current = sortCriteria
            let appDefault = AppSettings.shared.defaultSortCriteria
            FolderViewSettingsStore.shared.update(for: currentURL.path) { settings in
                settings.sortCriteria = (current == appDefault) ? nil : current
            }
        }
        Task { await reload() }
    }

    func setViewMode(_ newMode: ViewMode) {
        guard viewMode != newMode else { return }
        viewMode = newMode
        if canPersistFolderSettings {
            let appDefault = AppSettings.shared.defaultViewMode
            FolderViewSettingsStore.shared.update(for: currentURL.path) { settings in
                settings.viewMode = (newMode == appDefault) ? nil : newMode
            }
        }
    }

    private static let trashURL = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: false)

    var isTrash: Bool {
        guard let trashURL = Self.trashURL else { return false }
        return currentURL.standardizedFileURL == trashURL.standardizedFileURL
    }

    @discardableResult
    func emptyTrash() -> Bool {
        guard let trashURL = Self.trashURL else {
            showFailure("The Trash couldn’t be emptied.", "Trash is unavailable.")
            return false
        }

        do {
            let trashItems = try FileManager.default.contentsOfDirectory(
                at: trashURL,
                includingPropertiesForKeys: nil,
                options: []
            )

            for url in trashItems {
                try FileManager.default.removeItem(at: url)
            }

            return true
        } catch {
            showFailure("The Trash couldn’t be emptied.", error.localizedDescription)
            return false
        }
    }

    func refreshIfShowingTrash() {
        guard isTrash else { return }
        selectedItems.removeAll()
        Task { await reload() }
    }

    func reload(credentials: NetworkCredentials? = nil) async {
        if isTagView {
            // The query keeps itself current, but it can take a while to notice
            // that a file is gone.
            items.removeAll { !$0.url.itemExists }
            rebuildDisplayItems()
            return
        }

        loadID += 1
        let id = loadID
        refreshDebounceTask?.cancel()
        expandedFolders.removeAll()
        childItems.removeAll()
        isLoading = true
        errorMessage = nil
        needsFullDiskAccess = false

        if currentURL.scheme == "network" {
            await reloadNetwork(credentials: credentials, id: id)
        } else {
            await reloadFileSystem(id: id)
        }
        guard id == loadID else { return }

        isLoading = false
        rebuildDisplayItems()
        startMonitoring()
    }

    private func reloadNetwork(credentials: NetworkCredentials?, id: Int) async {
        let host = currentURL.host() ?? ""
        if host.isEmpty {
            networkService.startDiscovery()
            // Brief delay to let Bonjour discover hosts
            try? await Task.sleep(for: .milliseconds(1500))
            guard id == loadID else { return }
            items = networkService.hostsAsFileItems()
        } else {
            let result = await networkService.enumerateShares(on: host, credentials: credentials)
            guard id == loadID else { return }
            switch result {
            case .success(let shares):
                // Store credentials for later use when mounting shares on this host
                if let creds = credentials {
                    storedCredentials[host] = creds
                }
                items = networkService.sharesAsFileItems(for: host)
                if shares.isEmpty {
                    errorMessage = "No shares found on \(host)"
                }
            case .authRequired:
                // Try keychain credentials before prompting the user
                if credentials == nil, let saved = KeychainService.load(for: host) {
                    storedCredentials[host] = saved
                    await reloadNetwork(credentials: saved, id: id)
                    return
                }
                items = []
                pendingAuthHostname = host
                pendingMountURL = nil
                showAuthSheet = true
            case .error(let message):
                items = []
                errorMessage = message
            }
        }
    }

    private func reloadFileSystem(id: Int) async {
        do {
            let loaded = try await fileSystemService.loadContents(
                of: currentURL,
                showHiddenFiles: showHiddenFiles,
                sortedBy: sortCriteria
            )
            guard id == loadID else { return }
            items = loaded
        } catch {
            guard id == loadID else { return }
            if isTrash, (error as NSError).domain == NSCocoaErrorDomain,
               (error as NSError).code == NSFileReadNoPermissionError {
                needsFullDiskAccess = true
                errorMessage = "BetterFinder needs Full Disk Access to view the Trash."
            } else {
                errorMessage = error.localizedDescription
            }
            items = []
        }
    }

    // MARK: - Directory Monitoring

    private func startMonitoring() {
        if isTagView { return }
        stopAllMonitors()
        guard currentURL.isFileURL else { return }
        addMonitor(for: currentURL)
        startPolling()
    }

    func updateExpandedMonitors() {
        let desired = expandedFolders.filter { $0.isFileURL }
        let monitored = Set(directoryMonitors.keys).subtracting([currentURL])

        for url in monitored.subtracting(desired) {
            directoryMonitors[url]?.cancel()
            directoryMonitors[url] = nil
        }
        for url in desired.subtracting(monitored) {
            addMonitor(for: url)
        }
    }

    private func addMonitor(for url: URL) {
        guard directoryMonitors[url] == nil else { return }
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: .write,
            queue: .main
        )

        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.refreshDebounceTask?.cancel()
            self.refreshDebounceTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self else { return }
                await self.refreshItems()
            }
        }

        source.setCancelHandler {
            close(fd)
        }

        source.resume()
        directoryMonitors[url] = source
    }

    private func stopAllMonitors() {
        for source in directoryMonitors.values { source.cancel() }
        directoryMonitors.removeAll()
        pollingTask?.cancel()
        pollingTask = nil
    }

    private func startPolling() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                await self.refreshIfChanged()
            }
        }
    }

    private func refreshIfChanged() async {
        if isTagView { return }
        guard currentURL.isFileURL else { return }
        // Build lookup of cached modification dates from items and all expanded childItems
        var cachedModDates: [URL: Date] = [:]
        for item in items {
            if let date = item.dateModified { cachedModDates[item.url] = date }
        }
        for (_, children) in childItems {
            for item in children {
                if let date = item.dateModified { cachedModDates[item.url] = date }
            }
        }
        // Directories to check: current dir + all expanded folders
        var dirsToCheck = [currentURL]
        dirsToCheck.append(contentsOf: expandedFolders.filter { $0.isFileURL })
        let snapshot = cachedModDates
        let dirs = dirsToCheck
        let changed: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                for dir in dirs {
                    guard let enumerator = FileManager.default.enumerator(
                        at: dir,
                        includingPropertiesForKeys: [.contentModificationDateKey],
                        options: [.skipsSubdirectoryDescendants]
                    ) else { continue }
                    for case let fileURL as URL in enumerator {
                        if let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
                           let modDate = values.contentModificationDate,
                           let cachedDate = snapshot[fileURL],
                           modDate != cachedDate {
                            continuation.resume(returning: true)
                            return
                        }
                    }
                }
                continuation.resume(returning: false)
            }
        }
        if changed {
            await refreshItems()
        }
    }

    private func refreshItems() async {
        if isTagView { return }
        let id = loadID
        guard currentURL.isFileURL else { return }
        do {
            let loaded = try await fileSystemService.loadContents(
                of: currentURL,
                showHiddenFiles: showHiddenFiles,
                sortedBy: sortCriteria
            )
            guard id == loadID else { return }
            items = loaded
        } catch {
            // Silently ignore refresh errors
        }
        for url in expandedFolders where url.isFileURL {
            do {
                let children = try await fileSystemService.loadContents(
                    of: url, showHiddenFiles: showHiddenFiles, sortedBy: sortCriteria
                )
                guard id == loadID else { return }
                childItems[url] = children
            } catch {
                // Silently ignore
            }
        }
        guard id == loadID else { return }
        rebuildDisplayItems()
    }

    // MARK: - Network Mounting

    func attemptMount(_ url: URL, credentials: NetworkCredentials? = nil) async {
        let startedIn = mode
        isLoading = true
        let mountPoint = await networkService.mountShare(url: url, credentials: credentials)
        // Mounting can take a while. If the user has moved on, leave them there.
        let isStillWanted = mode == startedIn
        if isStillWanted { isLoading = false }
        if let mountPoint {
            // Track which network host/share this mount came from
            let hostname = url.host() ?? ""
            let shareName = url.lastPathComponent
            if !hostname.isEmpty {
                navigationState.networkMounts[mountPoint] = (hostname: hostname, shareName: shareName)
            }
            if isStillWanted { navigate(to: mountPoint) }
        } else if isStillWanted {
            pendingMountURL = url
            showAuthSheet = true
        }
    }

    func authenticateAndMount(credentials: NetworkCredentials) {
        // Save to keychain if requested
        if credentials.saveToKeychain {
            let hostname = pendingAuthHostname ?? pendingMountURL?.host() ?? ""
            if !hostname.isEmpty {
                KeychainService.save(username: credentials.username, password: credentials.password, for: hostname)
            }
        }

        if pendingAuthHostname != nil {
            // Auth was for share enumeration
            pendingAuthHostname = nil
            Task { await reload(credentials: credentials) }
        } else if let url = pendingMountURL {
            // Auth was for mounting a share
            pendingMountURL = nil
            Task { await attemptMount(url, credentials: credentials) }
        }
    }

    func connectToServer(urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme == "smb" || url.scheme == "afp" else {
            showFailure("The server address isn’t valid.", "Use smb:// or afp:// format.")
            return
        }
        // Save to recent servers
        var recents = UserDefaults.standard.stringArray(forKey: "recentServers") ?? []
        recents.removeAll { $0 == trimmed }
        recents.insert(trimmed, at: 0)
        if recents.count > 10 { recents = Array(recents.prefix(10)) }
        UserDefaults.standard.set(recents, forKey: "recentServers")

        Task { await attemptMount(url) }
    }

    func openFullDiskAccessSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }

    private func showFailure(_ title: String, _ message: String) {
        ConflictPrompt.showErrors([message], title: title, in: hostWindow)
    }

    // MARK: - Rename

    func renameItem(at url: URL, to newName: String) {
        let newURL = url.deletingLastPathComponent().appendingPathComponent(newName)
        guard newURL != url else { return }
        do {
            try FileManager.default.moveItem(at: url, to: newURL)
        } catch {
            showFailure("“\(url.lastPathComponent)” couldn’t be renamed.", error.localizedDescription)
            return
        }
        Task { await reload() }
    }

    // MARK: - Create operations

    func createFolder(name: String) {
        let folderURL = currentURL.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
        } catch {
            showFailure("The folder couldn’t be created.", error.localizedDescription)
            return
        }
        Task { await reload() }
    }

    func createFile(name: String) {
        let fileURL = currentURL.appendingPathComponent(name)
        do {
            try FileOperationService().createEmptyFile(at: fileURL)
        } catch {
            showFailure("The file couldn’t be created.", error.localizedDescription)
            return
        }
        Task { await reload() }
    }

    // MARK: - Clipboard operations

    func copyItems(_ urls: Set<URL>) {
        clipboardService?.setCopy(urls)
    }

    func cutItems(_ urls: Set<URL>) {
        clipboardService?.setCut(urls)
    }

    func pasteItems() {
        guard let entry = clipboardService?.current else { return }
        transfer(
            Array(entry.urls),
            operation: entry.isCut ? .move : .copy,
            to: currentURL,
            cutEntry: entry.isCut ? entry : nil
        )
    }

    func moveToTrash(_ urls: Set<URL>) {
        let fm = FileManager.default
        let urlList = Array(urls)
        for (index, url) in urlList.enumerated() {
            do {
                try fm.trashItem(at: url, resultingItemURL: nil)
                selectedItems.remove(url)
            } catch {
                if isPermissionError(error) {
                    permissionErrorURL = url
                    permissionErrorItemName = url.lastPathComponent
                    remainingTrashItems = Array(urlList.suffix(from: index + 1))
                    isPermissionDeletePermanent = false
                    showPermissionError = true
                    return
                }
                deleteErrors.append(error.localizedDescription)
            }
        }
        finishDelete()
    }

    func requestDelete(_ urls: Set<URL>) {
        itemsToDelete = urls
        showDeleteConfirmation = true
    }

    func confirmDelete() {
        let fm = FileManager.default
        let urlList = Array(itemsToDelete)
        itemsToDelete.removeAll()
        for (index, url) in urlList.enumerated() {
            do {
                try fm.removeItem(at: url)
                selectedItems.remove(url)
            } catch {
                if isPermissionError(error) {
                    permissionErrorURL = url
                    permissionErrorItemName = url.lastPathComponent
                    remainingTrashItems = Array(urlList.suffix(from: index + 1))
                    isPermissionDeletePermanent = true
                    showPermissionError = true
                    return
                }
                deleteErrors.append(error.localizedDescription)
            }
        }
        finishDelete()
    }

    private func finishDelete() {
        if !deleteErrors.isEmpty {
            ConflictPrompt.showErrors(deleteErrors, in: hostWindow)
            deleteErrors = []
        }
        Task { await reload() }
    }

    // MARK: - Privileged File Operations

    func skipPermissionItem() {
        showPermissionError = false
        permissionErrorURL = nil
        if !remainingTrashItems.isEmpty {
            let remaining = remainingTrashItems
            remainingTrashItems = []
            if isPermissionDeletePermanent {
                itemsToDelete = Set(remaining)
                confirmDelete()
            } else {
                moveToTrash(Set(remaining))
            }
        } else {
            finishDelete()
        }
    }

    func stopPermissionOperation() {
        showPermissionError = false
        permissionErrorURL = nil
        remainingTrashItems = []
        finishDelete()
    }

    func authenticatePermissionItem() {
        guard let url = permissionErrorURL else { return }

        let escapedPath = shellQuote(url.path)
        let shellCommand: String

        if isPermissionDeletePermanent {
            shellCommand = "rm -rf \(escapedPath)"
        } else {
            let trashDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
            let destURL = uniqueTrashDestination(for: url, in: trashDir)
            shellCommand = "mv \(escapedPath) \(shellQuote(destURL.path))"
        }

        let escapedForAppleScript = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

        var errorInfo: NSDictionary?
        let script = NSAppleScript(source: appleScriptSource)
        script?.executeAndReturnError(&errorInfo)

        if let errorInfo = errorInfo {
            let errorNumber = errorInfo[NSAppleScript.errorNumber] as? Int
            if errorNumber != -128 { // -128 = user cancelled
                deleteErrors.append(errorInfo[NSAppleScript.errorMessage] as? String
                    ?? "“\(url.lastPathComponent)” couldn’t be deleted.")
            }
        } else {
            selectedItems.remove(url)
        }

        showPermissionError = false
        permissionErrorURL = nil

        if !remainingTrashItems.isEmpty {
            let remaining = remainingTrashItems
            remainingTrashItems = []
            if isPermissionDeletePermanent {
                itemsToDelete = Set(remaining)
                confirmDelete()
            } else {
                moveToTrash(Set(remaining))
            }
        } else {
            finishDelete()
        }
    }

    private func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain &&
            (nsError.code == NSFileWriteNoPermissionError || nsError.code == NSFileReadNoPermissionError) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EACCES) {
            return true
        }
        // Check underlying errors
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            if underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EACCES) {
                return true
            }
        }
        return false
    }

    private func shellQuote(_ path: String) -> String {
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func uniqueTrashDestination(for url: URL, in trashDir: URL) -> URL {
        let name = url.lastPathComponent
        var dest = trashDir.appendingPathComponent(name)
        var counter = 1
        let fm = FileManager.default
        while fm.fileExists(atPath: dest.path) {
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            let newName = ext.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(ext)"
            dest = trashDir.appendingPathComponent(newName)
            counter += 1
        }
        return dest
    }

    // MARK: - Compress (Zip)

    func zipItems(_ urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        let directory = currentURL
        let sortedURLs = urls.sorted { $0.lastPathComponent < $1.lastPathComponent }

        // Determine archive name
        let baseName: String
        if sortedURLs.count == 1 {
            baseName = sortedURLs[0].deletingPathExtension().lastPathComponent
        } else {
            baseName = "Archive"
        }

        // Deduplicate: find a unique name
        let fm = FileManager.default
        var archiveName = "\(baseName).zip"
        var counter = 2
        while fm.fileExists(atPath: directory.appendingPathComponent(archiveName).path) {
            archiveName = "\(baseName) \(counter).zip"
            counter += 1
        }

        let archiveURL = directory.appendingPathComponent(archiveName)

        Task {
            let result: ProcessResult
            if sortedURLs.count == 1 {
                // Single item: use ditto directly
                result = await ProcessRunner.run(
                    "/usr/bin/ditto",
                    arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", sortedURLs[0].path, archiveURL.path]
                )
            } else {
                // Multiple items: use /usr/bin/zip from the current directory
                result = await ProcessRunner.run(
                    "/usr/bin/zip",
                    arguments: ["-r", "-y", archiveURL.path] + sortedURLs.map(\.lastPathComponent),
                    currentDirectory: directory
                )
            }
            if result.exitCode != 0 {
                // zip explains some failures on stdout.
                let message = result.stderr.isEmpty ? result.stdout : result.stderr
                showFailure("The items couldn’t be compressed.", message.isEmpty ? "Unknown error" : message)
            }

            await reload()
        }
    }

    // MARK: - Drop/Move operations

    /// Leaves out the destination itself and anything already directly inside it.
    private func itemsToTransfer(_ urls: [URL], to destination: URL) -> [URL] {
        urls.filter {
            !$0.isSameLocation(as: destination)
            && !$0.deletingLastPathComponent().isSameLocation(as: destination)
        }
    }

    /// A conflict prompt already gives the user a chance to cancel.
    private func needsConfirmation(
        _ urls: [URL],
        operation: FileOperationProgress.Operation,
        destination: URL
    ) -> Bool {
        AppSettings.shared.confirmBeforeMoveOrCopy
            && !TransferPlanner.hasConflicts(sources: urls, destination: destination, operation: operation)
    }

    func requestMoveItems(_ urls: [URL], destination: URL? = nil) {
        let dest = destination ?? currentURL
        let toMove = itemsToTransfer(urls, to: dest)
        guard !toMove.isEmpty else { return }
        pendingMoveURLs = toMove
        pendingMoveDestination = dest
        if needsConfirmation(toMove, operation: .move, destination: dest) {
            showMoveConfirmation = true
        } else {
            confirmMoveItems()
        }
    }

    func confirmMoveItems() {
        let dest = pendingMoveDestination ?? currentURL
        let urls = pendingMoveURLs
        pendingMoveURLs = []
        pendingMoveDestination = nil
        transfer(urls, operation: .move, to: dest)
    }

    // MARK: - Drop/Copy operations (Cmd+Drop)

    func requestCopyItems(_ urls: [URL], destination: URL? = nil) {
        let dest = destination ?? currentURL
        let toCopy = itemsToTransfer(urls, to: dest)
        guard !toCopy.isEmpty else { return }
        pendingCopyURLs = toCopy
        pendingCopyDestination = dest
        if needsConfirmation(toCopy, operation: .copy, destination: dest) {
            showCopyConfirmation = true
        } else {
            confirmCopyItems()
        }
    }

    func confirmCopyItems() {
        let dest = pendingCopyDestination ?? currentURL
        let urls = pendingCopyURLs
        pendingCopyURLs = []
        pendingCopyDestination = nil
        transfer(urls, operation: .copy, to: dest)
    }

    /// Asks about any name conflicts, then queues the operation. Nothing is
    /// changed if the user cancels.
    ///
    /// `cutEntry` is the cut being pasted, if any. The operation may wait in
    /// the queue, and if the user cuts or copies something else meanwhile, the
    /// clipboard must be left alone when this one finishes.
    private func transfer(
        _ urls: [URL],
        operation: FileOperationProgress.Operation,
        to destination: URL,
        cutEntry: ClipboardEntry? = nil
    ) {
        guard !urls.isEmpty, !isResolvingConflicts else { return }
        isResolvingConflicts = true

        Task {
            let items = await TransferPlanner.plan(
                sources: urls,
                destination: destination,
                operation: operation
            ) { [weak self] conflict in
                await ConflictPrompt.ask(conflict, operation: operation, in: self?.hostWindow)
            }
            isResolvingConflicts = false

            guard let items, !items.isEmpty else { return }
            enqueue(items, operation: operation, destination: destination, cutEntry: cutEntry)
        }
    }

    private func enqueue(
        _ items: [TransferItem],
        operation: FileOperationProgress.Operation,
        destination: URL,
        cutEntry: ClipboardEntry?
    ) {
        guard let fileOperationQueue else { return }

        fileOperationQueue.enqueue(
            items: items,
            destination: destination,
            operation: operation
        ) { [weak self] result in
            guard let self else { return }

            if let cutEntry, self.clipboardService?.current?.id == cutEntry.id {
                let remaining = cutEntry.urls.subtracting(result.completedSources)
                if remaining.isEmpty {
                    self.clipboardService?.clearCurrent()
                } else if !result.completedSources.isEmpty {
                    self.clipboardService?.replaceCurrent(urls: remaining)
                }
            }

            if !result.errors.isEmpty {
                ConflictPrompt.showErrors(result.errors, in: self.hostWindow)
            }
            Task { await self.reload() }
        }
    }

    /// Re-reads tag values for a subset of URLs and updates `items` in
    /// place. Used after a local tag write to avoid a full directory
    /// reload.
    ///
    /// IMPORTANT: this is also invoked from the recursive FSEvents xattr
    /// observer, which reports changes for any file under the watched
    /// root — including paths under `~/Library/Containers/<other-app>/`
    /// when the user is browsing `$HOME`. Reading resource values on
    /// those URLs triggers the macOS TCC "access data from other apps"
    /// prompt. We avoid that by only reading tags for URLs that are
    /// actually visible in this view.
    @MainActor
    func refreshTags(for urls: Set<URL>) async {
        var changed = false
        for url in urls {
            let itemIndex = items.firstIndex { $0.id == url }
            let childHit = childItems.first { _, children in
                children.contains { $0.id == url }
            }
            guard itemIndex != nil || childHit != nil else { continue }

            let newTags = TagService.shared.tags(for: url)

            if let index = itemIndex {
                let existing = items[index]
                if newTags != existing.tags {
                    items[index] = Self.replacingTags(in: existing, with: newTags)
                    changed = true
                }
            }

            if let (parent, children) = childHit,
               let childIndex = children.firstIndex(where: { $0.id == url }) {
                let existing = children[childIndex]
                if newTags != existing.tags {
                    var updated = children
                    updated[childIndex] = Self.replacingTags(in: existing, with: newTags)
                    childItems[parent] = updated
                    changed = true
                }
            }
        }
        if changed { rebuildDisplayItems() }
    }

    private static func replacingTags(in existing: FileItem, with newTags: [FileTag]) -> FileItem {
        FileItem(
            id: existing.id,
            name: existing.name,
            isDirectory: existing.isDirectory,
            isPackage: existing.isPackage,
            isHidden: existing.isHidden,
            fileSize: existing.fileSize,
            dateModified: existing.dateModified,
            kind: existing.kind,
            icon: existing.icon,
            deferredIconURL: existing.deferredIconURL,
            dateModifiedDisplay: existing.dateModifiedDisplay,
            fileSizeDisplay: existing.fileSizeDisplay,
            tags: newTags
        )
    }

    /// Toggles a tag across the given URLs and refreshes the affected
    /// `items` rows in place. On error, shows an alert and still refreshes
    /// the URLs that did succeed.
    @MainActor
    func toggleTagOnSelection(_ tag: FileTag, on urls: Set<URL>) async {
        do {
            try TagService.shared.toggle(tag, on: Array(urls))
            await refreshTags(for: urls)
        } catch let error as TagWriteError {
            showFailure("The tags couldn’t be changed.", error.localizedDescription)
            await refreshTags(for: Set(error.successes))
        } catch {
            showFailure("The tags couldn’t be changed.", error.localizedDescription)
        }
    }
}
