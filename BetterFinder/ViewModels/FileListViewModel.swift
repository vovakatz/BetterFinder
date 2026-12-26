import Foundation
import AppKit

enum FileListMode: Equatable {
    case directory(URL)
    case tagQuery(FileTag)
}

/// What the user can do about a location that can't be shown.
enum ErrorAction {
    case allowFullDiskAccess
    case allowLocalNetwork
    case connectToServer
}

struct DisplayItem: Identifiable {
    let fileItem: FileItem
    let depth: Int
    /// The subfolder it's in, for something found there.
    var location: String?
    var id: URL { fileItem.id }
}

struct RevealedItem: Equatable {
    let id: FileItem.ID
    /// Different each time, so the same item can be revealed again.
    let request: Int
}

@Observable
final class FileListViewModel {
    private let fileSystemService = FileSystemService()
    let network: NetworkSession
    let tagQueryService = TagQueryService()
    private let folderObserver = FolderObserver()

    /// Changed only by `show`.
    private(set) var mode: FileListMode = .directory(URL(fileURLWithPath: NSHomeDirectory()))
    private(set) var navigationState: NavigationState
    private(set) var items: [FileItem] = []
    private(set) var isLoading = false
    /// Why the current location can't be shown. This replaces the file list, so
    /// failed actions go to `ConflictPrompt.showErrors` instead.
    private(set) var errorMessage: String?
    /// Offered as a button under `errorMessage`.
    private(set) var errorAction: ErrorAction?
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
            searchSubfolders()
            rebuildDisplayItems()
        }
    }

    /// What's in the search field while this pane is active. The list is
    /// filtered once the user pauses.
    var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            searchDebounceTask?.cancel()
            searchDebounceTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                self.searchFilter = self.searchText
            }
        }
    }
    /// Goes up when files in the open folders have changed, for panels that
    /// read them on their own.
    private(set) var contentVersion = 0
    /// Something just made or renamed, to select once it's in the list.
    @ObservationIgnored private var itemToSelect: URL?
    @ObservationIgnored private var refreshID = 0
    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?

    // Clipboard & delete state
    var clipboardService: ClipboardService?
    var fileOperationQueue: FileOperationQueue?
    var canPaste: Bool { isShowingFolder && clipboardService?.canPaste == true }
    var showNewFolder = false
    var showNewFile = false
    var showDeleteConfirmation = false
    var itemsToDelete: Set<URL> = []
    private(set) var deletePrompt = (title: "", message: "")
    /// The window that shows this pane's conflict prompts.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The window's, for undoing moves, renames and Move to Trash.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var isResolvingConflicts = false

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

    var showConnectToServer = false
    private var directoryMonitors: [URL: DispatchSourceFileSystemObject] = [:]
    private var refreshDebounceTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    @ObservationIgnored private var changeRefreshTask: Task<Void, Never>?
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

    /// False for a tag or the Network list. Nothing can be added there, and it
    /// mustn't end up in the folder that was open before.
    var isShowingFolder: Bool { !isTagView && currentURL.isFileURL }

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
    /// Changes each time the list should get the keyboard.
    private(set) var keyboardRequest = 0
    func takeKeyboard() { keyboardRequest += 1 }

    /// What the list should scroll to.
    private(set) var itemToReveal: RevealedItem?

    private func rebuildDisplayItems() {
        if let found {
            // macOS may list a folder's contents without the links in its own path.
            let roots = [currentURL.path, currentURL.fullyResolvedPath].map { $0 == "/" ? $0 : $0 + "/" }
            displayItems = found.map { item in
                let folder = item.url.deletingLastPathComponent().path
                let root = roots.first(where: folder.hasPrefix)
                return DisplayItem(fileItem: item, depth: 0, location: root.map { String(folder.dropFirst($0.count)) })
            }
            deselectHiddenItems()
            return
        }
        let pattern = NamePattern(_searchFilter)
        let filtered = pattern.isBlank ? items : items.filter { pattern.matches($0.name) }
        var result: [DisplayItem] = []
        func addItems(_ items: [FileItem], depth: Int) {
            for item in items {
                result.append(DisplayItem(fileItem: item, depth: depth))
                if item.isDirectory, expandedFolders.contains(item.url),
                   let children = childItems[item.url] {
                    let filteredChildren = pattern.isBlank ? children : children.filter { pattern.matches($0.name) }
                    addItems(filteredChildren, depth: depth + 1)
                }
            }
        }
        addItems(filtered, depth: 0)
        displayItems = result
        deselectHiddenItems()
    }

    /// Actions apply to the whole selection, so it can't include anything the
    /// user no longer sees.
    private func deselectHiddenItems() {
        guard !_selectedItems.isEmpty else { return }
        let visible = _selectedItems.intersection(displayItems.lazy.map(\.id))
        if visible.count != _selectedItems.count { selectedItems = visible }
    }

    var currentURL: URL { navigationState.currentURL }
    /// A tag view isn't in the history. Back returns to the folder under it.
    var canGoBack: Bool { isTagView || navigationState.canGoBack }
    var canGoForward: Bool { navigationState.canGoForward }
    var canGoToParent: Bool { !isTagView && navigationState.canGoToParent }

    var pathComponents: [(name: String, url: URL)] {
        navigationState.pathComponents
    }

    var directoryTitle: String {
        if navigationState.isNetworkURL {
            if let host = currentURL.host(), !host.isEmpty {
                return ServerAddress.displayName(host)
            }
            return "Network"
        }
        return currentURL.displayName
    }

    init(startURL: URL? = nil, networkService: NetworkService = NetworkService()) {
        self.network = NetworkSession(service: networkService)
        let resolvedStart = startURL ?? AppSettings.shared.initialURL()
        self.navigationState = NavigationState(url: resolvedStart)
        self.mode = .directory(resolvedStart)
        let stored = FolderViewSettingsStore.shared.settings(for: resolvedStart.path)
        let defaults = AppSettings.shared
        self.viewMode = stored.viewMode ?? defaults.defaultViewMode
        self.sortCriteria = stored.sortCriteria ?? defaults.defaultSortCriteria
        self.showHiddenFiles = stored.showHiddenFiles ?? defaults.showHiddenFilesByDefault
        setupFolderObserver()
        folderObserver.start(watching: resolvedStart)
    }

    private func setupFolderObserver() {
        folderObserver.onFilesChange = { [weak self] folders in
            MainActor.assumeIsolated { self?.filesChanged(in: folders) }
        }
        folderObserver.onXattrChange = { [weak self] url in
            guard let self else { return }
            Task { @MainActor in
                await self.refreshTags(for: [url])
            }
        }
    }

    deinit {
        for source in directoryMonitors.values { source.cancel() }
        pollingTask?.cancel()
        folderObserver.stop()
    }

    /// Switches the pane to a folder or tag. Every change of location goes
    /// through here, so nothing from the previous one is left behind.
    private func show(_ newMode: FileListMode) {
        loadID += 1
        tagQueryService.stop()
        network.stopLookingForServers()
        stopAllMonitors()
        refreshDebounceTask?.cancel()

        mode = newMode
        itemToSelect = nil
        searchText = ""
        searchDebounceTask?.cancel()
        _searchFilter = ""
        searchSubfolders()
        selectedItems.removeAll()
        expandedFolders.removeAll()
        childItems.removeAll()
        items = []
        errorMessage = nil
        errorAction = nil
        isLoading = true
        rebuildDisplayItems()

        switch newMode {
        case .directory(let url):
            folderObserver.start(watching: url)
            applyResolvedSettings(for: url.path)
            Task { await reload() }
        case .tagQuery(let tag):
            folderObserver.stop()
            startTagQuery(tag)
        }
    }

    /// Whether the pane is already at this folder, however its path is written.
    /// False in a tag view, which only remembers the folder it was opened from.
    func isShowing(_ folder: URL) -> Bool {
        if isTagView { return false }
        guard folder.isFileURL, currentURL.isFileURL else { return folder == currentURL }
        return folder.fullyResolvedPath == currentURL.fullyResolvedPath
    }

    func navigate(to url: URL) {
        navigationState.navigate(to: url)
        show(.directory(url))
    }

    /// Goes home if the pane shows something that was on `volume`.
    func volumeWasEjected(_ volume: URL) {
        guard currentURL.isFileURL, !isTagView else { return }
        // Not `fullyResolvedPath`, which is spelled differently for a folder that's gone.
        let path = currentURL.resolvingSymlinksInPath().path, volumePath = volume.resolvingSymlinksInPath().path
        // A link to a folder on it can't be resolved anymore.
        guard path == volumePath || path.hasPrefix(volumePath + "/") || !FileManager.default.fileExists(atPath: path) else { return }
        navigate(to: FileManager.default.homeDirectoryForCurrentUser)
    }

    func openTagQuery(_ tag: FileTag) {
        show(.tagQuery(tag))
    }

    private func startTagQuery(_ tag: FileTag) {
        tagQueryService.onUpdate = { [weak self] newItems in
            guard let self else { return }
            self.items = self.sortCriteria.sort(newItems)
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

    private func loadChildren(for url: URL, credentials: NetworkCredentials? = nil) async {
        let id = loadID
        let scheme = url.scheme
        if scheme == "network" {
            // Expanding a network host — enumerate its shares
            let host = url.host() ?? ""
            guard !host.isEmpty else { return }
            let result = await network.shares(on: host, credentials: credentials)
            guard id == loadID else { return }
            switch result {
            case .loaded(let shares):
                childItems[url] = shares
            case .signInNeeded:
                expandedFolders.remove(url)
                network.askToSignIn(.expandServer(url))
            case .failed(let message):
                expandedFolders.remove(url)
                showFailure("The shares on “\(ServerAddress.displayName(host))” couldn’t be listed.", message)
            }
            rebuildDisplayItems()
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

    /// Opens a file in its app. Tests replace it.
    @ObservationIgnored var openFile: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// Opens all of the items, as in Finder. The pane can show only one folder,
    /// so from several it's the one that was clicked, or else the first.
    func openItems(_ ids: Set<FileItem.ID>, clicked: FileItem.ID? = nil) {
        var folder: FileItem?
        for item in displayItems.lazy.map(\.fileItem) where ids.contains(item.id) {
            if !opensInPane(item) {
                openFile(item.url)
            } else if folder == nil || item.id == clicked {
                folder = item
            }
        }
        if let folder { openItem(folder) }
    }

    private func opensInPane(_ item: FileItem) -> Bool {
        item.isDirectory || !item.url.isFileURL || linkedFolder(of: item.url) != nil
    }

    func openItem(_ item: FileItem) {
        let scheme = item.url.scheme
        if scheme == "network" {
            navigate(to: item.url)
        } else if scheme == "smb" || scheme == "afp" {
            let credentials = network.knownCredentials(for: item.url.host() ?? "")
            Task { await attemptMount(item.url, credentials: credentials) }
        } else if item.isDirectory {
            navigate(to: item.url)
        } else if let folder = linkedFolder(of: item.url) {
            navigate(to: folder)
        } else {
            openFile(item.url)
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
        if canGoToParent, let parent = navigationState.parentURL {
            navigate(to: parent)
        }
    }

    // MARK: - Searching subfolders

    /// Whether to search everything under the folder too.
    var searchesSubfolders = AppSettings.shared.searchesSubfolders {
        didSet {
            guard searchesSubfolders != oldValue else { return }
            AppSettings.shared.searchesSubfolders = searchesSubfolders
            searchSubfolders()
            rebuildDisplayItems()
        }
    }
    var canSearchSubfolders: Bool { isShowingFolder }
    /// What was found in the folder and under it. Nil if the list shows the
    /// folder itself.
    private var found: [FileItem]?
    var isShowingFound: Bool { found != nil }
    /// More is still coming.
    private(set) var isSearching = false
    /// Not everything that was found is shown.
    private(set) var foundTooMany = false
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var nextSearchTask: Task<Void, Never>?
    /// How long the last search took, and when the next one may start.
    @ObservationIgnored private var earliestNextSearch = Date.distantPast

    /// Starts over with what's in the search field now.
    private func searchSubfolders() {
        searchTask?.cancel()
        nextSearchTask?.cancel()
        searchTask = nil
        nextSearchTask = nil
        let pattern = NamePattern(_searchFilter)
        guard searchesSubfolders, canSearchSubfolders, !pattern.isBlank else {
            if found != nil { found = nil }
            isSearching = false
            foundTooMany = false
            return
        }
        // Something to look at right away.
        found = (found ?? items).filter { pattern.matches($0.name) }
        isSearching = true
        runSearch(for: pattern)
    }

    private func runSearch(for pattern: NamePattern) {
        let order = sortCriteria, start = Date.now
        let search = FolderSearch(folder: currentURL, pattern: pattern, includesHidden: showHiddenFiles, order: order)
        // Something that was found before may not have come up again yet.
        let isFirst = isSearching
        let previous = found ?? []
        searchTask = Task { [weak self] in
            for await update in search.updates() {
                guard !Task.isCancelled, let self else { return }
                guard isFirst || update.isComplete else { continue }
                let known = Dictionary((found ?? []).map { ($0.id, $0) }) { first, _ in first }
                var items = update.files.map { file in
                    let item = FileItem(file)
                    return known[item.id].flatMap { $0 == item ? $0 : nil } ?? item
                }
                var needsSorting = sortCriteria != order
                if !update.isComplete {
                    let ids = Set(items.map(\.id))
                    let missing = previous.filter { !ids.contains($0.id) }
                    items += missing
                    needsSorting = needsSorting || !missing.isEmpty
                }
                found = needsSorting ? sortCriteria.sort(items) : items
                foundTooMany = update.foundTooMany
                if update.isComplete {
                    isSearching = false
                    searchTask = nil
                    earliestNextSearch = .now + min(10 * Date.now.timeIntervalSince(start), 60)
                }
                rebuildDisplayItems()
            }
        }
    }

    /// Brings the results up to date after something has changed. In a big
    /// folder that's not at once, or it could go on searching all the time.
    private func searchAgain() {
        guard found != nil, nextSearchTask == nil else { return }
        nextSearchTask = Task { [weak self] in
            while let self, searchTask != nil || earliestNextSearch > .now {
                try? await Task.sleep(for: .milliseconds(searchTask != nil ? 100 : 1000 * max(0, earliestNextSearch.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
            }
            guard !Task.isCancelled, let self, found != nil else { return }
            nextSearchTask = nil
            runSearch(for: NamePattern(_searchFilter))
        }
    }

    /// Does what can be done without searching again: removes results that are
    /// gone, and adds `newItem` if it matches.
    private func updateFound(adding newItem: URL?) async {
        guard let urls = found?.map(\.url) else { return }
        let (gone, new) = await Task.detached(priority: .userInitiated) {
            (Set(urls.filter { !$0.itemExists }), newItem.flatMap { ListedFile(of: $0) })
        }.value
        guard var items = found else { return }
        items.removeAll { gone.contains($0.url) || $0.url == new?.url }
        if let new, NamePattern(_searchFilter).matches(new.name) { items = sortCriteria.sort(items + [FileItem(new)]) }
        found = items
        searchAgain()
    }

    /// Opens the folder that a result is in, and selects it there.
    func showInFolder(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        if isShowing(folder) {
            searchText = ""
            searchFilter = ""
        } else {
            navigate(to: folder)
        }
        itemToSelect = url
        if !isLoading { Task { await selectNewItem() } }
    }

    // MARK: - Menu bar

    /// The selected files, in the order they're listed.
    var quickLookURLs: [URL] {
        guard !selectedItems.isEmpty else { return [] }
        return displayItems.lazy.map(\.fileItem).filter { self.selectedItems.contains($0.id) && $0.url.isFileURL }.map(\.url)
    }

    func canPerform(_ command: MenuCommand) -> Bool {
        switch command {
        case .goBack: canGoBack
        case .goForward: canGoForward
        case .goToParent: canGoToParent
        case .newFolder: isShowingFolder
        case .open, .moveToTrash: !selectedItems.isEmpty
        case .quickLook: !quickLookURLs.isEmpty
        default: true
        }
    }

    func perform(_ command: MenuCommand) {
        guard canPerform(command) else { return }
        switch command {
        case .newFolder: showNewFolder = true
        case .open: openItems(selectedItems)
        case .quickLook: QuickLook.open()
        case .connectToServer: showConnectToServer = true
        case .moveToTrash: moveToTrash(selectedItems)
        case .selectAll: selectedItems = Set(displayItems.map(\.id))
        case .refresh: refreshNow()
        case .toggleHiddenFiles: toggleHiddenFiles()
        case .showAsGallery: setViewMode(.thumbnails)
        case .showAsList: setViewMode(.list)
        case .goBack: goBack()
        case .goForward: goForward()
        case .goToParent: navigateToParent()
        case .save, .find: break // Not up to the pane.
        }
    }

    // MARK: - View options

    func toggleHiddenFiles() {
        showHiddenFiles.toggle()
        if canPersistFolderSettings {
            let current = showHiddenFiles
            let appDefault = AppSettings.shared.showHiddenFilesByDefault
            FolderViewSettingsStore.shared.update(for: currentURL.path) { settings in
                settings.showHiddenFiles = (current == appDefault) ? nil : current
            }
        }
        searchSubfolders()
        Task { await refresh() }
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
        if let found {
            self.found = sortCriteria.sort(found)
            rebuildDisplayItems()
        }
        Task { await refresh() }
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

    /// `onFinish` isn't called if nothing was deleted.
    func emptyTrash(onFinish: @escaping () -> Void) {
        guard let trashURL = Self.trashURL else {
            showFailure("The Trash couldn’t be emptied.", "Trash is unavailable.")
            return
        }
        do {
            let contents = try FileManager.default.contentsOfDirectory(at: trashURL, includingPropertiesForKeys: nil)
            remove(contents, operation: .emptyTrash) { removed in
                if !removed.isEmpty { onFinish() }
            }
        } catch {
            showFailure("The Trash couldn’t be emptied.", error.localizedDescription)
        }
    }

    func refreshIfShowingTrash() {
        guard isTrash else { return }
        selectedItems.removeAll()
        Task { await refresh() }
    }

    /// Loads the location from scratch, with all folders closed. After a change
    /// to what's in it, use `refresh`.
    func reload(credentials: NetworkCredentials? = nil) async {
        if isTagView {
            await refresh()
            return
        }

        loadID += 1
        let id = loadID
        refreshDebounceTask?.cancel()
        expandedFolders.removeAll()
        childItems.removeAll()
        isLoading = true
        errorMessage = nil
        errorAction = nil

        if isServerList {
            lookForServers()
            return
        }
        if currentURL.scheme == "network" {
            await reloadNetwork(credentials: credentials, id: id)
        } else {
            await reloadFileSystem(id: id)
        }
        guard id == loadID else { return }

        isLoading = false
        rebuildDisplayItems()
        startMonitoring()
        await selectNewItem()
    }

    private func reloadNetwork(credentials: NetworkCredentials?, id: Int) async {
        let host = currentURL.host() ?? ""
        let result = await network.shares(on: host, credentials: credentials)
        guard id == loadID else { return }
        switch result {
        case .loaded(let shares):
            items = shares
            if shares.isEmpty { errorMessage = "No shares found on \(ServerAddress.displayName(host))" }
        case .signInNeeded:
            items = []
            network.askToSignIn(.openServer(host: host))
        case .failed(let message):
            items = []
            errorMessage = message
        }
    }

    /// True in the Network list itself, not in a server opened from it.
    private var isServerList: Bool {
        currentURL.scheme == "network" && (currentURL.host() ?? "").isEmpty
    }

    /// Lists servers as they're found, until the pane goes somewhere else.
    private func lookForServers() {
        let id = loadID
        network.lookForServers { [weak self] in self?.showServers() }
        Task { [weak self, timeout = network.discoveryTimeout] in
            try? await Task.sleep(for: timeout)
            guard let self, id == self.loadID else { return }
            self.isLoading = false
            self.showServers()
        }
    }

    private func showServers() {
        items = sortCriteria.sort(network.servers)
        errorMessage = nil
        errorAction = nil
        if !items.isEmpty {
            isLoading = false
        } else if let problem = network.discoveryProblem {
            isLoading = false
            switch problem {
            case .accessDenied:
                errorMessage = "BetterFinder needs Local Network access to find servers.\nTurn it on in Privacy & Security > Local Network."
                errorAction = .allowLocalNetwork
            case .failed(let message):
                errorMessage = "The network couldn’t be searched for servers.\n\(message)"
            }
        } else if !isLoading {
            errorMessage = "No servers found"
            errorAction = .connectToServer
        }
        rebuildDisplayItems()
    }

    /// Called when the user comes back to the app, perhaps from System Settings.
    func retryIfNetworkDenied() {
        guard errorAction == .allowLocalNetwork else { return }
        Task { await reload() }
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
                errorAction = .allowFullDiskAccess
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
        updatePolling()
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
        updatePolling()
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
                await self.refresh()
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
        changeRefreshTask?.cancel()
        changeRefreshTask = nil
    }

    /// Whether a folder is on another computer. macOS usually doesn't report
    /// changes that others make there. Tests replace it.
    @ObservationIgnored var isOnNetwork: (URL) -> Bool = { !$0.isOnLocalDisk }
    var isPolling: Bool { pollingTask != nil }

    private var openNetworkFolders: [URL] {
        ([currentURL] + expandedFolders).filter { $0.isFileURL && isOnNetwork($0) }
    }

    /// Checks folders on other computers every 2 seconds, as long as any are open.
    private func updatePolling() {
        guard !openNetworkFolders.isEmpty else {
            pollingTask?.cancel()
            pollingTask = nil
            return
        }
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                await self.refreshIfChanged()
            }
        }
    }

    /// Returns whether anything had changed in the open network folders.
    @discardableResult
    func refreshIfChanged() async -> Bool {
        guard !isTagView, !isLoading else { return false }
        let id = loadID
        for folder in openNetworkFolders {
            let shown = folder == currentURL ? items : childItems[folder]
            guard let shown else { continue }
            let changed = await fileSystemService.hasChanged(folder, since: shown, showHiddenFiles: showHiddenFiles)
            guard id == loadID else { return false }
            if changed {
                await refresh()
                return true
            }
        }
        return false
    }

    /// The Refresh command.
    func refreshNow() {
        Task {
            // A server is asked again, and so is a folder that couldn't be opened.
            if isTagView || currentURL.isFileURL && errorMessage == nil {
                await refresh()
            } else {
                await reload()
            }
        }
    }

    /// Files in these folders were changed, perhaps in ones that aren't open.
    private func filesChanged(in folders: Set<String>?) {
        guard !isTagView, currentURL.isFileURL, changeRefreshTask == nil else { return }
        if let folders {
            let open = ([currentURL] + expandedFolders).lazy.filter(\.isFileURL).map(\.fullyResolvedPath)
            guard open.contains(where: folders.contains) || found != nil && folders.contains(where: isSearched) else { return }
        }
        // A file that's being written changes all the time, so not at once.
        changeRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.changeRefreshTask = nil
            await self.refresh()
        }
    }

    /// Whether a search looks in this folder. Hidden ones change all the time.
    private func isSearched(_ folder: String) -> Bool {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path
        return showHiddenFiles || !(folder.contains("/.") || folder == library || folder.hasPrefix(library + "/"))
    }

    /// Brings the list up to date without taking it off the screen, so folders
    /// stay open and the keyboard stays where it is.
    ///
    /// Selects `newItem` once it's in the list.
    func refresh(selecting newItem: URL? = nil) async {
        guard currentURL.isFileURL, !isTagView else {
            // A tag's query keeps itself current, but it can take a while to
            // notice that a file is gone.
            items = sortCriteria.sort(isTagView ? items.filter { $0.url.itemExists } : items)
            rebuildDisplayItems()
            return
        }
        if let newItem { itemToSelect = newItem }
        // Still loading, perhaps with settings that have changed since.
        guard !isLoading else { return await reload() }

        refreshID += 1
        let id = loadID, refreshID = refreshID
        /// The user went elsewhere, or there's a newer refresh.
        func isOutdated() -> Bool { id != loadID || refreshID != self.refreshID }

        if let loaded = await contents(of: currentURL) {
            guard !isOutdated() else { return }
            items = loaded
            errorMessage = nil
            errorAction = nil
        }
        for url in expandedFolders where url.isFileURL {
            let children = await contents(of: url)
            guard !isOutdated() else { return }
            if let children {
                childItems[url] = children
            } else if !url.itemExists {
                expandedFolders.remove(url)
                childItems[url] = nil
            }
        }
        guard !isOutdated() else { return }
        if found != nil {
            await updateFound(adding: newItem)
            guard !isOutdated() else { return }
        }
        rebuildDisplayItems()
        contentVersion += 1
        updateExpandedMonitors()
        await selectNewItem()
    }

    private func contents(of folder: URL) async -> [FileItem]? {
        try? await fileSystemService.loadContents(of: folder, showHiddenFiles: showHiddenFiles, sortedBy: sortCriteria)
    }

    private func selectNewItem() async {
        guard itemToSelect != nil else { return }
        // The list ignores the selection of a row it doesn't have yet.
        try? await Task.sleep(for: .milliseconds(50))
        guard let new = itemToSelect else { return }
        // It may be hidden, or not match the search. Then it's not selected later either.
        itemToSelect = nil
        let folder = new.deletingLastPathComponent()
        // A folder's URL can end in a slash or not, so the URLs may differ.
        if let item = displayItems.first(where: {
            $0.id.lastPathComponent == new.lastPathComponent && $0.id.deletingLastPathComponent().isSameLocation(as: folder)
        }) {
            selectedItems = [item.id]
            itemToReveal = RevealedItem(id: item.id, request: (itemToReveal?.request ?? 0) + 1)
        }
    }

    /// Renaming a folder doesn't close it, or the ones in it.
    private func keepOpen(_ folder: URL, renamedTo newURL: URL) {
        // Written the way the list has them, to find the folder there again.
        let old = folder.path, new = newURL.path
        func renamed(_ url: URL) -> URL {
            let path = url.path
            guard url.isFileURL, path == old || path.hasPrefix(old + "/") else { return url }
            return URL(fileURLWithPath: new + path.dropFirst(old.count), isDirectory: true)
        }
        expandedFolders = Set(expandedFolders.map(renamed))
        childItems = Dictionary(childItems.map { (renamed($0.key), $0.value) }) { first, _ in first }
    }

    // MARK: - Network Mounting

    func attemptMount(_ url: URL, credentials: NetworkCredentials? = nil) async {
        let startedIn = mode
        isLoading = true
        let result = await network.mount(url, credentials: credentials)
        // Mounting can take a while. If the user has moved on, leave them there.
        let isStillWanted = mode == startedIn
        if isStillWanted { isLoading = false }
        switch result {
        case .mounted(let mountPoint):
            // Track which network host/share this mount came from
            let hostname = url.host() ?? ""
            let shareName = url.lastPathComponent
            if !hostname.isEmpty {
                navigationState.networkMounts[mountPoint] = (hostname: hostname, shareName: shareName)
            }
            if isStillWanted { navigate(to: mountPoint) }
        case .authRequired:
            if isStillWanted { network.askToSignIn(.mountShare(url)) }
        case .error(let message):
            if isStillWanted { showFailure("The server couldn’t be opened.", message) }
        case .cancelled:
            break
        }
    }

    /// Retries what `request` was for, using the credentials entered.
    func signIn(for request: SignInRequest, credentials: NetworkCredentials) {
        network.finishPrompt(for: request, credentials: credentials)

        switch request {
        case .openServer(let host):
            // The credentials are for this server, not wherever the pane is now.
            guard currentURL.scheme == "network", currentURL.host() == host else { return }
            Task { await reload(credentials: credentials) }
        case .expandServer(let url):
            expandedFolders.insert(url)
            rebuildDisplayItems()
            Task { await loadChildren(for: url, credentials: credentials) }
        case .mountShare(let url):
            Task { await attemptMount(url, credentials: credentials) }
        }
    }

    func connectToServer(urlString: String) {
        guard let url = NetworkSession.serverURL(from: urlString) else {
            showFailure("The server address isn’t valid.", "Use smb:// or afp:// format.")
            return
        }
        Task { await attemptMount(url) }
    }

    func performErrorAction() {
        switch errorAction {
        case .allowFullDiskAccess: openPrivacySettings("Privacy_AllFiles")
        case .allowLocalNetwork: openPrivacySettings("Privacy_LocalNetwork")
        case .connectToServer: showConnectToServer = true
        case nil: break
        }
    }

    /// System Settings shows all of Privacy & Security if it doesn't know the section.
    private func openPrivacySettings(_ section: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(section)")!)
    }

    private func showFailure(_ title: String, _ message: String) {
        ConflictPrompt.showErrors([message], title: title, in: hostWindow)
    }

    func openFiles(_ urls: Set<URL>, with app: URL) {
        NSWorkspace.shared.open(Array(urls), withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            Task { @MainActor [weak self] in
                let names = urls.map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                self?.showFailure("\(names.quotedList) couldn’t be opened with “\(OpenWith.displayName(of: app))”.", error.localizedDescription)
            }
        }
    }

    // MARK: - Rename

    func renameItem(at url: URL, to newName: String) {
        let newURL = url.deletingLastPathComponent().appendingPathComponent(newName)
        guard newURL != url else { return }
        do {
            try FileOperationService.checkName(newName)
            try FileManager.default.moveItem(at: url, to: newURL)
        } catch {
            showFailure("“\(url.lastPathComponent)” couldn’t be renamed.", error.localizedDescription)
            return
        }
        let change = FileChange(.rename)
        change.add([(url, newURL)])
        offerToUndo(change)
        keepOpen(url, renamedTo: newURL)
        Task { await refresh(selecting: newURL) }
    }

    // MARK: - Undo

    /// Also works for a change that's only about to be made. If it's undone
    /// before that's finished, it's stopped.
    private func offerToUndo(_ change: FileChange, undoing: Bool = true) {
        // The undo manager doesn't keep its target alive, but it does keep what
        // the closure captures.
        undoManager?.registerUndo(withTarget: change) { [weak self, change] _ in
            self?.perform(change, undoing: undoing)
        }
        undoManager?.setActionName(change.kind.rawValue)
    }

    private func perform(_ change: FileChange, undoing: Bool) {
        // While undoing, this offers Redo.
        offerToUndo(change, undoing: !undoing)
        let before = change.items(toUndo: undoing)
        fileOperationQueue?.enqueue(change, undoing: undoing) { [weak self] result in
            var errors = result.errors
            errors += (result.needsPermission + result.locked).map { "You don’t have permission to move “\($0.lastPathComponent)”." }
            if !errors.isEmpty { ConflictPrompt.showErrors(errors, in: self?.hostWindow) }
            guard let self else { return }
            forgetIfUnchanged(change, undoing: !undoing)
            if change.kind == .rename {
                for item in before where result.completedSources.contains(item.current) { keepOpen(item.current, renamedTo: item.target) }
            }
            Task { await self.refresh() }
        }
    }

    /// Without this, Undo or Redo would be offered, but do nothing.
    private func forgetIfUnchanged(_ change: FileChange, undoing: Bool = true) {
        if change.items(toUndo: undoing).isEmpty { undoManager?.removeAllActions(withTarget: change) }
    }

    // MARK: - Create operations

    func createFolder(name: String) {
        guard isShowingFolder else { return }
        let folderURL = currentURL.appendingPathComponent(name)
        do {
            try FileOperationService.checkName(name)
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
        } catch {
            showFailure("The folder couldn’t be created.", error.localizedDescription)
            return
        }
        Task { await refresh(selecting: folderURL) }
    }

    func createFile(name: String) {
        guard isShowingFolder else { return }
        let fileURL = currentURL.appendingPathComponent(name)
        do {
            try FileOperationService.checkName(name)
            try FileOperationService().createEmptyFile(at: fileURL)
        } catch {
            showFailure("The file couldn’t be created.", error.localizedDescription)
            return
        }
        Task { await refresh(selecting: fileURL) }
    }

    // MARK: - Clipboard operations

    func copyItems(_ urls: Set<URL>) {
        clipboardService?.setCopy(urls)
    }

    func cutItems(_ urls: Set<URL>) {
        clipboardService?.setCut(urls)
    }

    func pasteItems() {
        guard isShowingFolder, let entry = clipboardService?.entryToPaste() else { return }
        transfer(
            Array(entry.urls),
            operation: entry.isCut ? .move : .copy,
            to: currentURL,
            cutEntry: entry.isCut ? entry : nil
        )
    }

    func moveToTrash(_ urls: Set<URL>) {
        removeFromPane(urls, operation: .trash)
    }

    func requestDelete(_ urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        itemsToDelete = urls
        let names = urls.map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        deletePrompt = names.count == 1
            ? ("Delete \(names.quotedList) permanently?", "It will be deleted right away. You can’t undo this.")
            : ("Delete \(names.count.itemCount) permanently?", "\(names.quotedList) will be deleted right away. You can’t undo this.")
        showDeleteConfirmation = true
    }

    func confirmDelete() {
        let urls = itemsToDelete
        itemsToDelete.removeAll()
        removeFromPane(urls, operation: .delete)
    }

    private func removeFromPane(_ urls: Set<URL>, operation: FileOperationProgress.Operation) {
        // They stay in the list until they're gone, and mustn't be removed twice.
        selectedItems.subtract(urls)
        let change = operation == .trash && !urls.isEmpty ? FileChange(.trash) : nil
        if let change { offerToUndo(change) }
        remove(Array(urls), operation: operation, change: change) { [weak self] _ in
            Task { await self?.refresh() }
        }
    }

    private func remove(
        _ urls: [URL],
        operation: FileOperationProgress.Operation,
        change: FileChange? = nil,
        onRemoved: @escaping (Set<URL>) -> Void
    ) {
        guard let fileOperationQueue else { return }
        ItemDeleter.remove(
            urls,
            operation: operation,
            change: change,
            queue: fileOperationQueue,
            window: { [weak self] in self?.hostWindow },
            onEnd: { [weak self] in if let change { self?.forgetIfUnchanged(change) } },
            onRemoved: onRemoved
        )
    }

    // MARK: - Compress (Zip)

    func zipItems(_ urls: Set<URL>) async {
        guard isShowingFolder, !urls.isEmpty else { return }
        let selectedBefore = selectedItems
        let (archive, problem) = await Archiver.compress(urls, into: currentURL)
        if let problem { showFailure("The items couldn’t be compressed.", problem) }
        // Not if the user has gone on to something else meanwhile.
        await refresh(selecting: selectedItems == selectedBefore ? archive : nil)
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
        guard let dest = destination ?? (isShowingFolder ? currentURL : nil) else { return }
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
        guard let dest = destination ?? (isShowingFolder ? currentURL : nil) else { return }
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
        let change = operation == .move ? FileChange(.move) : nil
        if let change { offerToUndo(change) }

        fileOperationQueue.enqueue(
            items: items,
            destination: destination,
            operation: operation,
            change: change,
            onRemoved: { [weak self] in if let change { self?.forgetIfUnchanged(change) } }
        ) { [weak self, clipboardService] result in
            if let change { self?.forgetIfUnchanged(change) }
            // Both matter even if the window has been closed.
            if !result.errors.isEmpty {
                ConflictPrompt.showErrors(result.errors, in: self?.hostWindow)
            }
            if let cutEntry {
                clipboardService?.removeMoved(result.completedSources, from: cutEntry)
            }

            Task { await self?.refresh() }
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
        if changed {
            rebuildDisplayItems()
            contentVersion += 1
        }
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
    /// `items` rows in place, also if some of them couldn't be changed.
    @MainActor
    func toggleTagOnSelection(_ tag: FileTag, on urls: Set<URL>) async {
        do {
            try TagService.shared.toggle(tag, on: Array(urls))
        } catch {
            let messages = (error as? TagWriteError)?.messages ?? [error.localizedDescription]
            ConflictPrompt.showErrors(messages, title: "The tags of \(messages.count.itemCount) couldn’t be changed.", in: hostWindow)
        }
        await refreshTags(for: urls)
    }
}
