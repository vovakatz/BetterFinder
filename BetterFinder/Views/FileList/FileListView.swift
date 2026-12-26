import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Layout constants for keeping the column header aligned with file row content.
///
/// SwiftUI's `List(.plain)` on macOS reserves a non-zero leading inset inside
/// each row's container (~22pt) for selection chrome and alternating-row
/// background visuals. Our explicit `.listRowInsets(.leading)` stacks on top.
/// The column header is a sibling of the List (not a row), so it receives none
/// of the implicit inset — it has to absorb the full visual leading offset
/// itself to align with row content.
enum FileListLayout {
    /// Explicit inset applied to each row via `.listRowInsets`.
    static let rowExplicitLeading: CGFloat = 8

    /// SwiftUI `List(.plain)` intrinsic leading inset on macOS. Empirical —
    /// validated on macOS 14+. If a future SDK changes this, update here.
    static let listIntrinsicLeading: CGFloat = 22

    /// Total leading offset where row content actually begins. The column
    /// header uses this as its `.padding(.horizontal, ...)` so the two align.
    static var headerHorizontalPadding: CGFloat {
        listIntrinsicLeading + rowExplicitLeading
    }
}

struct FileListView: View {
    let displayItems: [DisplayItem]
    var itemToReveal: RevealedItem? = nil
    var keyboardRequest = 0
    let sortCriteria: SortCriteria
    let isLoading: Bool
    let errorMessage: String?
    let expandedFolders: Set<URL>
    let onSort: (SortField) -> Void
    /// Gets the items to open, and the one that was double-clicked, if known.
    let onOpen: (Set<FileItem.ID>, FileItem.ID?) -> Void
    var onOpenWith: (Set<URL>, URL) -> Void = { _, _ in }
    var onQuickLook: () -> Void = {}
    /// Something is in the search field.
    var hasSearch = false
    var isSearching = false
    /// The list has items from subfolders.
    var isShowingFound = false
    var onShowInFolder: (URL) -> Void = { _ in }
    let onToggleExpand: (FileItem) -> Void
    var viewMode: ViewMode = .list

    var onCopy: (Set<URL>) -> Void = { _ in }
    var onCut: (Set<URL>) -> Void = { _ in }
    var onPaste: () -> Void = {}
    var onMoveToTrash: (Set<URL>) -> Void = { _ in }
    var onRequestDelete: (Set<URL>) -> Void = { _ in }
    var onConfirmDelete: () -> Void = {}
    var canPaste: Bool = false
    var errorAction: ErrorAction? = nil
    var onErrorAction: () -> Void = {}
    var onCreateFolder: (String) -> Void = { _ in }
    var onCreateFile: (String) -> Void = { _ in }
    var onRename: (URL, String) -> Void = { _, _ in }
    @Binding var showDeleteConfirmation: Bool
    let deletePrompt: (title: String, message: String)

    var onZip: (Set<URL>) -> Void = { _ in }
    var onToggleTag: (FileTag, Set<URL>) -> Void = { _, _ in }
    var onRefreshTags: (Set<URL>) -> Void = { _ in }
    var onDrop: ([URL], Bool) -> Void = { _, _ in }
    var onDropIntoFolder: ([URL], URL, Bool) -> Void = { _, _, _ in }
    var onConfirmMove: () -> Void = {}
    var pendingMoveNames: [String] = []
    var pendingMoveDestinationName: String = ""
    @Binding var showMoveConfirmation: Bool
    var onConfirmCopy: () -> Void = {}
    var pendingCopyNames: [String] = []
    var pendingCopyDestinationName: String = ""
    @Binding var showCopyConfirmation: Bool

    var currentFolderURL: URL
    /// False for a tag or the Network list, where nothing can be added.
    var isShowingFolder: Bool

    @Binding var selection: Set<FileItem.ID>
    private let terminalLauncher = TerminalLauncherService()
    @State private var dateWidth: CGFloat = 150
    @State private var sizeWidth: CGFloat = 80
    @State private var kindWidth: CGFloat = 120
    @State private var doubleClickProxy = DoubleClickProxy()
    @State private var rowActions = FileRowActions()
    @Binding var showNewFolderSheet: Bool
    @Binding var showNewFileSheet: Bool
    @State private var newItemName = ""
    @State private var renamingURL: URL? = nil
    @State private var renameText = ""
    @State private var showTagPicker: Bool = false
    @State private var tagPickerAnchor: Set<URL> = []
    @State private var gridSelection = GridSelection()
    @State private var gridWidth: CGFloat = 0
    @FocusState private var hasKeyboard: Bool
    var tagQueryEmptyStateName: String? = nil

    var body: some View {
        // Capture the Binding (not its value) so closures read current
        // selection at call time — body may not re-evaluate on selection change.
        let selBinding = $selection
        let _ = doubleClickProxy.updateDoubleClickAction { [displayItems, onOpen] row in
            doubleClickProxy.cancelPendingRename()
            renamingURL = nil
            if viewMode == .thumbnails {
                let opened = gridSelection.doubleClick(selected: selBinding.wrappedValue)
                selBinding.wrappedValue = opened.items
                onOpen(opened.items, opened.clicked)
                return
            }
            let clicked = row.flatMap { displayItems.indices.contains($0) ? displayItems[$0].id : nil }
            onOpen(selBinding.wrappedValue, clicked)
        }
        let _ = doubleClickProxy.updateSingleClickAction { [displayItems, doubleClickProxy] in
            let currentSelection = selBinding.wrappedValue
            guard renamingURL == nil,
                  currentSelection.count == 1,
                  let url = currentSelection.first,
                  doubleClickProxy.nameHoverURL == url,
                  let item = displayItems.first(where: { $0.id == url }) else { return }
            doubleClickProxy.schedulePendingRename {
                renamingURL = url
                renameText = item.fileItem.name
            }
        }

        GeometryReader { geo in
            let effWidths = effectiveWidths(for: geo.size.width)

            VStack(spacing: 0) {
                if viewMode == .list {
                    ColumnHeaderView(
                        sortCriteria: sortCriteria,
                        onSort: onSort,
                        dateWidth: $dateWidth,
                        sizeWidth: $sizeWidth,
                        kindWidth: $kindWidth,
                        effectiveDateWidth: effWidths.date,
                        effectiveSizeWidth: effWidths.size,
                        effectiveKindWidth: effWidths.kind,
                        horizontalPadding: FileListLayout.headerHorizontalPadding
                    )
                    Divider()
                }

                if let error = errorMessage, !isLoading {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay {
                            VStack(spacing: 12) {
                                Image(systemName: errorIcon)
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                                Text(error)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                if let errorAction {
                                    Button(errorAction == .connectToServer ? "Connect to Server…" : "Open System Settings") {
                                        onErrorAction()
                                    }
                                }
                            }
                        }
                        .paneDropTarget(isEnabled: isShowingFolder, onDrop: onDrop)
                } else {
                    ScrollViewReader { scroller in
                        // Also while loading and for an empty folder, for the
                        // keyboard focus, Paste and the context menu.
                        Group {
                            if viewMode == .list {
                                listView(effWidths: effWidths)
                            } else {
                                thumbnailGridView(scroller: scroller)
                            }
                        }
                        .focused($hasKeyboard)
                        .overlay {
                            Group {
                                if isLoading {
                                    ProgressView()
                                } else if displayItems.isEmpty {
                                    emptyMessage
                                }
                            }
                            .allowsHitTesting(false)
                        }
                        .onChange(of: itemToReveal) { _, item in
                            if let item { scroller.scrollTo(item.id) }
                        }
                        .onChange(of: keyboardRequest) { hasKeyboard = true }
                        .onChange(of: renamingURL) { _, renaming in
                            guard renaming == nil else { return }
                            DispatchQueue.main.async {
                                // Unless the rename ended with a click on something
                                // that has the keyboard now.
                                guard let window = NSApp.keyWindow, window.firstResponder === window else { return }
                                hasKeyboard = true
                            }
                        }
                        .onChange(of: viewMode) {
                            // Could also be a folder with its own view that
                            // the terminal went to.
                            guard !MenuCommand.isTyping else { return }
                            DispatchQueue.main.async { hasKeyboard = true }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .alert(deletePrompt.title, isPresented: $showDeleteConfirmation) {
                Button("Delete", role: .destructive) {
                    onConfirmDelete()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(deletePrompt.message)
            }
            .alert("Move Items?", isPresented: $showMoveConfirmation) {
                Button("Move") { onConfirmMove() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Move \(itemsDescription(pendingMoveNames)) to \"\(pendingMoveDestinationName)\"?")
            }
            .alert("Copy Items?", isPresented: $showCopyConfirmation) {
                Button("Copy") { onConfirmCopy() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Copy \(itemsDescription(pendingCopyNames)) to \"\(pendingCopyDestinationName)\"?")
            }
            .sheet(isPresented: $showNewFolderSheet) {
                NewItemSheet(title: "New Folder", placeholder: "Folder name") { name in
                    onCreateFolder(name)
                }
            }
            .sheet(isPresented: $showNewFileSheet) {
                NewItemSheet(title: "New File", placeholder: "File name") { name in
                    onCreateFile(name)
                }
            }
            .onAppear { doubleClickProxy.startMonitoring() }
            .onDisappear { doubleClickProxy.stopMonitoring() }
        }
    }

    private func effectiveWidths(for containerWidth: CGFloat) -> (date: CGFloat, size: CGFloat, kind: CGFloat) {
        let nameMinWidth: CGFloat = 150
        let spacers: CGFloat = 24 + 16
        let secondaryTotal = dateWidth + sizeWidth + kindWidth
        let needed = nameMinWidth + secondaryTotal + spacers
        guard containerWidth > 0, containerWidth < needed else {
            return (dateWidth, sizeWidth, kindWidth)
        }
        let available = max(0, containerWidth - nameMinWidth - spacers)
        let scale = available / secondaryTotal
        return (dateWidth * scale, sizeWidth * scale, kindWidth * scale)
    }

    private var clipboardCommands: some ViewModifier {
        ClipboardCommands(
            copy: selection.isEmpty ? nil : { onCopy(selection) },
            cut: selection.isEmpty ? nil : { onCut(selection) },
            canPasteFiles: isShowingFolder,
            paste: onPaste
        )
    }

    @ViewBuilder
    private var emptyMessage: some View {
        if let tagName = tagQueryEmptyStateName {
            Text("No files tagged \(tagName).")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        } else if hasSearch {
            Text(isSearching ? "Searching…" : "Nothing found")
                .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("This folder is empty")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func listView(effWidths: (date: CGFloat, size: CGFloat, kind: CGFloat)) -> some View {
        rowActions.toggleExpand = onToggleExpand
        rowActions.commitRename = commitRename
        rowActions.cancelRename = cancelRename
        rowActions.nameHover = handleNameHover
        rowActions.dropIntoFolder = onDropIntoFolder
        rowActions.drop = onDrop

        return List(selection: $selection) {
            FileListRows(
                items: displayItems,
                inputs: FileListRowInputs(
                    dateWidth: effWidths.date,
                    sizeWidth: effWidths.size,
                    kindWidth: effWidths.kind,
                    expandedFolders: expandedFolders,
                    renamingURL: renamingURL,
                    canDrop: isShowingFolder,
                    canExpand: !isShowingFound
                ),
                actions: rowActions,
                renameText: $renameText
            )
        }
        .listStyle(.plain)
        .alternatingRowBackgrounds(displayItems.isEmpty ? .disabled : .enabled)
        .environment(\.defaultMinListRowHeight, 20)
        .paneDropTarget(isEnabled: isShowingFolder, onDrop: onDrop)
        .onHover { doubleClickProxy.isHovered = $0 }
        .onKeyPress(.space) { toggleQuickLook() }
        .onKeyPress(.return) {
            if renamingURL != nil {
                return .ignored // let TextField handle it
            }
            openSelected()
            return .handled
        }
        .modifier(clipboardCommands)
        .contextMenu(forSelectionType: FileItem.ID.self) { selectedIDs in
            if selectedIDs.isEmpty {
                backgroundContextMenu
            } else {
                contextMenuContent(forSelection: selectedIDs)
            }
        }
        .popover(isPresented: $showTagPicker, arrowEdge: .trailing) {
            TagPickerPopover(urls: tagPickerAnchor) {
                showTagPicker = false
                onRefreshTags(tagPickerAnchor)
            }
        }
        .onChange(of: selection) { _, newValue in
            doubleClickProxy.cancelPendingRename()
            if let renaming = renamingURL, !newValue.contains(renaming) {
                commitRename(for: renaming)
            }
        }
    }

    private static let thumbnailWidth: CGFloat = 120
    private static let thumbnailSpacing: CGFloat = 8

    private var gridColumns: Int {
        Int((gridWidth + Self.thumbnailSpacing) / (Self.thumbnailWidth + Self.thumbnailSpacing))
    }

    private func thumbnailGridView(scroller: ScrollViewProxy) -> some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: Self.thumbnailWidth), spacing: Self.thumbnailSpacing)],
                spacing: Self.thumbnailSpacing
            ) {
                ForEach(displayItems) { displayItem in
                    FileThumbnailView(
                        item: displayItem.fileItem,
                        location: displayItem.location,
                        isSelected: selection.contains(displayItem.id),
                        isRenaming: renamingURL == displayItem.id,
                        renameText: $renameText,
                        onCommitRename: { commitRename(for: displayItem.id) },
                        onCancelRename: { cancelRename() },
                        onNameHover: { handleNameHover($0, for: displayItem.id) }
                    )
                    .onTapGesture { clickThumbnail(displayItem.id) }
                    .draggable(containerItemID: displayItem.id)
                    .itemDropDestination(item: displayItem, isEnabled: isShowingFolder, onDropIntoFolder: onDropIntoFolder, onDrop: onDrop)
                    .tag(displayItem.id)
                    .contextMenu {
                        let targets: Set<FileItem.ID> = selection.contains(displayItem.id) ? selection : [displayItem.id]
                        contextMenuContent(forSelection: targets)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
            .padding(8)
        }
        .dragContainer(for: URL.self, itemID: \.self) { (ids: [URL]) in ids }
        .dragContainerSelection(Array(selection))
        .contentShape(Rectangle())
        .onTapGesture {
            hasKeyboard = true
            gridSelection.clickBackground()
            selection = []
        }
        .focusable()
        .focusEffectDisabled()
        .paneDropTarget(isEnabled: isShowingFolder, onDrop: onDrop)
        .onHover { doubleClickProxy.isHovered = $0 }
        .onKeyPress(.space) { toggleQuickLook() }
        .onKeyPress(.return) {
            if renamingURL != nil {
                return .ignored
            }
            openSelected()
            return .handled
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            guard renamingURL == nil, press.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
            let direction: GridSelection.Direction = switch press.key {
            case .leftArrow: .left
            case .rightArrow: .right
            case .upArrow: .up
            default: .down
            }
            if let moved = gridSelection.move(direction, extending: press.modifiers.contains(.shift), columns: gridColumns,
                                              in: displayItems.map(\.id), selected: selection) {
                selection = moved.selected
                scroller.scrollTo(moved.current)
            }
            return .handled
        }
        .modifier(clipboardCommands)
        .contextMenu { backgroundContextMenu }
        .onChange(of: selection) { _, newValue in
            doubleClickProxy.cancelPendingRename()
            if let renaming = renamingURL, !newValue.contains(renaming) {
                commitRename(for: renaming)
            }
        }
    }

    private func toggleQuickLook() -> KeyPress.Result {
        guard renamingURL == nil else { return .ignored }
        if !QuickLook.close() { onQuickLook() }
        return .handled
    }

    private func clickThumbnail(_ id: FileItem.ID) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        hasKeyboard = true
        selection = gridSelection.click(id, toggling: modifiers.contains(.command), extending: modifiers.contains(.shift),
                                        in: displayItems.map(\.id), selected: selection)
    }

    @ViewBuilder
    private var backgroundContextMenu: some View {
        Button("New Folder...") {
            newItemName = ""
            showNewFolderSheet = true
        }
        .disabled(!isShowingFolder)
        Button("New File...") {
            newItemName = ""
            showNewFileSheet = true
        }
        .disabled(!isShowingFolder)
        if isShowingFolder {
            Divider()
            Button("Open in Terminal") {
                terminalLauncher.openTerminal(at: currentFolderURL)
            }
        }
        if canPaste {
            Divider()
            Button("Paste") {
                onPaste()
            }
            .keyboardShortcut("v", modifiers: .command)
        }
    }

    private var errorIcon: String {
        switch errorAction {
        case .allowFullDiskAccess, .allowLocalNetwork: "lock.shield"
        case .connectToServer: "network"
        case nil: "exclamationmark.triangle"
        }
    }

    @ViewBuilder
    private func contextMenuContent(forSelection selectedIDs: Set<FileItem.ID>) -> some View {
        let targetURLs = selectedIDs
        let selectedItems = displayItems.filter { selectedIDs.contains($0.id) }
        let primaryItem = selectedItems.first?.fileItem
        let scheme = primaryItem?.url.scheme
        let isSingle = selectedIDs.count == 1

        Button("Open") {
            selection = targetURLs
            onOpen(targetURLs, nil)
        }

        if scheme != "network" && scheme != "smb" && scheme != "afp" {
            let hasOpenable = selectedItems.contains {
                !$0.fileItem.isDirectory || $0.fileItem.isPackage
            }
            if hasOpenable {
                Menu("Open With") {
                    OpenWithMenuItems(files: targetURLs) { app in
                        selection = targetURLs
                        onOpenWith(targetURLs, app)
                    }
                }
            }

            if isShowingFound, targetURLs.count == 1, let url = targetURLs.first {
                Button("Show in Enclosing Folder") { onShowInFolder(url) }
            }

            Button("Show in Finder") {
                selection = targetURLs
                NSWorkspace.shared.activateFileViewerSelecting(Array(targetURLs))
            }

            Divider()

            Menu("Tags") {
                TagMenuItems(files: targetURLs) { onToggleTag($0, targetURLs) }
                Divider()
                Button("Tags…") {
                    tagPickerAnchor = targetURLs
                    showTagPicker = true
                }
            }

            if isSingle, let item = primaryItem {
                Button("Open in Terminal") {
                    if item.isDirectory && !item.isPackage {
                        terminalLauncher.openTerminal(at: item.url)
                    } else {
                        terminalLauncher.openTerminal(
                            at: item.url.deletingLastPathComponent(),
                            prefilledFilename: item.url.lastPathComponent
                        )
                    }
                }

                Menu("Copy Path/Reference") {
                    Button("Item Name") {
                        ClipboardService.shared.copyText(item.name)
                    }
                    Button("Path from Root") {
                        ClipboardService.shared.copyText(item.url.path(percentEncoded: false))
                    }
                    let fullPath = item.url.path(percentEncoded: false)
                    let homePath = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
                    let isUnderHome = fullPath.hasPrefix(homePath)
                    Button("Path from Home Dir") {
                        let relative = String(fullPath.dropFirst(homePath.count))
                        let trimmed = relative.hasPrefix("/") ? String(relative.dropFirst()) : relative
                        ClipboardService.shared.copyText("~/\(trimmed)")
                    }
                    .disabled(!isUnderHome)
                }

                Divider()

                Button("Rename") {
                    selection = [item.url]
                    renamingURL = item.url
                    renameText = item.name
                }
            }

            Divider()

            Button("Cut") {
                selection = targetURLs
                onCut(targetURLs)
            }
            .keyboardShortcut("x", modifiers: .command)

            Button("Copy") {
                selection = targetURLs
                onCopy(targetURLs)
            }
            .keyboardShortcut("c", modifiers: .command)

            Button("Paste") {
                onPaste()
            }
            .keyboardShortcut("v", modifiers: .command)
            .disabled(!canPaste)

            Divider()

            Button("Move to Trash") {
                selection = targetURLs
                onMoveToTrash(targetURLs)
            }
            .keyboardShortcut(.delete, modifiers: .command)

            Button("Delete...", role: .destructive) {
                selection = targetURLs
                onRequestDelete(targetURLs)
            }

            Divider()

            Button("Compress") {
                selection = targetURLs
                onZip(targetURLs)
            }
            .disabled(!isShowingFolder)
        }
    }

    /// Names a single item, and counts anything more so the alert stays short.
    private func itemsDescription(_ names: [String]) -> String {
        names.count == 1 ? names[0] : names.count.itemCount
    }

    private func handleNameHover(_ hovering: Bool, for id: FileItem.ID) {
        if hovering {
            doubleClickProxy.nameHoverURL = id
        } else if doubleClickProxy.nameHoverURL == id {
            doubleClickProxy.nameHoverURL = nil
        }
    }

    private func commitRename(for url: URL) {
        guard renamingURL != nil else { return }
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            onRename(url, trimmed)
        }
        renamingURL = nil
        renameText = ""
    }

    private func cancelRename() {
        renamingURL = nil
        renameText = ""
    }

    private func openSelected() {
        onOpen(selection, nil)
    }
}

// These are views of their own so that they look things up when a menu opens.
// In gallery view, anything outside of them runs each time a cell is drawn.

private struct TagMenuItems: View {
    let files: Set<URL>
    let onToggle: (FileTag) -> Void

    var body: some View {
        let appliedToAll = TagService.shared.namesOnAll(of: files)
        ForEach(TagService.shared.favoriteTags.compactMap { $0 }) { tag in
            Button {
                onToggle(tag)
            } label: {
                Label {
                    HStack {
                        Text(tag.name)
                        if appliedToAll.contains(tag.name) {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                } icon: {
                    Image(nsImage: tag.color.dotImage())
                }
            }
        }
    }
}

private struct OpenWithMenuItems: View {
    let files: Set<URL>
    let onChoose: (URL) -> Void

    var body: some View {
        let apps = OpenWith.apps(for: files)
        ForEach(apps) { app in
            item(app, title: app.isDefault ? "\(app.name) (Default)" : app.name)
        }
        if !apps.isEmpty { Divider() }
        Menu("Running") {
            RunningApps { item($0, title: $0.name) }
        }
        Button("Other...", action: chooseApp)
    }

    private func item(_ app: OpenWithApp, title: String) -> some View {
        Button {
            onChoose(app.url)
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(nsImage: app.icon)
            }
        }
    }

    private struct RunningApps<Item: View>: View {
        @ViewBuilder let item: (OpenWithApp) -> Item

        var body: some View {
            ForEach(OpenWith.runningApps()) { item($0) }
        }
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.begin { response in
            if response == .OK, let app = panel.url { onChoose(app) }
        }
    }
}

private struct NewItemSheet: View {
    let title: String
    let placeholder: String
    let onCreate: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 16) {
            Text(title)
                .font(.headline)
            TextField(placeholder, text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit {
                    if !FileOperationService.isBlank(name) {
                        onCreate(name)
                        dismiss()
                    }
                }
            HStack {
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Create") {
                    onCreate(name)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(FileOperationService.isBlank(name))
            }
        }
        .padding(20)
        .frame(width: 300)
        .onAppear { isFocused = true }
    }
}

private class DoubleClickProxy {
    /// Gets the list row that was clicked, if there is one.
    var onDoubleClick: ((Int?) -> Void)?
    var onSingleClick: (() -> Void)?
    var isHovered = false
    var monitor: Any?
    var pendingRenameWork: DispatchWorkItem?
    var nameHoverURL: URL?

    func updateDoubleClickAction(_ action: @escaping (Int?) -> Void) {
        onDoubleClick = action
    }

    func updateSingleClickAction(_ action: @escaping () -> Void) {
        onSingleClick = action
    }

    func schedulePendingRename(_ action: @escaping () -> Void) {
        pendingRenameWork?.cancel()
        let work = DispatchWorkItem(block: action)
        pendingRenameWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func cancelPendingRename() {
        pendingRenameWork?.cancel()
        pendingRenameWork = nil
    }

    func startMonitoring() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged]) { [weak self] event in
            guard let self, self.isHovered else { return event }
            if event.type == .leftMouseDragged {
                self.cancelPendingRename()
                return event
            }
            // Ignore clicks that are reactivating the window (e.g. switching back from another app)
            guard event.window?.isKeyWindow == true else { return event }
            let view = event.window?.contentView?.hitTest(event.locationInWindow)
            // In a name that's being edited, they place the cursor or select a word.
            if view is NSTextView || (view as? NSTextField)?.isEditable == true { return event }
            // These only change the selection.
            guard event.modifierFlags.isDisjoint(with: [.command, .shift]) else {
                self.cancelPendingRename()
                return event
            }
            if event.clickCount == 2 {
                self.cancelPendingRename()
                self.onDoubleClick?(Self.row(of: view, at: event))
            } else if event.clickCount == 1 {
                self.cancelPendingRename()
                self.onSingleClick?()
            }
            return event
        }
    }

    private static func row(of view: NSView?, at event: NSEvent) -> Int? {
        guard let table = sequence(first: view, next: { $0?.superview }).lazy.compactMap({ $0 as? NSTableView }).first else { return nil }
        let row = table.row(at: table.convert(event.locationInWindow, from: nil))
        return row >= 0 ? row : nil
    }

    func stopMonitoring() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit {
        stopMonitoring()
    }
}

private struct FileDragPreview: View {
    let item: FileItem

    var body: some View {
        HStack(spacing: 6) {
            FileItemIconView(item: item, resolveDeferredIcon: false)
                .frame(width: 16, height: 16)
            Text(item.name)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.background)
        .cornerRadius(4)
    }
}

/// Everything a row's appearance depends on, besides the item itself.
private struct FileListRowInputs: Equatable {
    let dateWidth: CGFloat
    let sizeWidth: CGFloat
    let kindWidth: CGFloat
    let expandedFolders: Set<URL>
    let renamingURL: URL?
    let canDrop: Bool
    let canExpand: Bool
}

/// What a row can do. A class because SwiftUI compares it by identity, while a
/// closure would make `FileListRows` look changed on every update.
private final class FileRowActions {
    var toggleExpand: (FileItem) -> Void = { _ in }
    var commitRename: (URL) -> Void = { _ in }
    var cancelRename: () -> Void = {}
    var nameHover: (Bool, URL) -> Void = { _, _ in }
    var dropIntoFolder: ([URL], URL, Bool) -> Void = { _, _, _ in }
    var drop: ([URL], Bool) -> Void = { _, _ in }
}

/// The list's rows. The List has to see every selection change, or it hands back
/// a selection missing what was already selected. Nothing here depends on the
/// selection, so SwiftUI skips this view then, instead of re-comparing every row.
private struct FileListRows: View {
    let items: [DisplayItem]
    let inputs: FileListRowInputs
    let actions: FileRowActions
    @Binding var renameText: String

    var body: some View {
        let resolveDeferredIcons = items.count <= 400

        ForEach(items) { displayItem in
            FileRowView(
                item: displayItem.fileItem,
                dateWidth: inputs.dateWidth,
                sizeWidth: inputs.sizeWidth,
                kindWidth: inputs.kindWidth,
                depth: displayItem.depth,
                location: displayItem.location,
                isExpanded: inputs.canExpand && inputs.expandedFolders.contains(displayItem.fileItem.url),
                onToggleExpand: inputs.canExpand ? { actions.toggleExpand(displayItem.fileItem) } : nil,
                isRenaming: inputs.renamingURL == displayItem.id,
                resolveDeferredIcon: resolveDeferredIcons,
                renameText: $renameText,
                onCommitRename: { actions.commitRename(displayItem.id) },
                onCancelRename: { actions.cancelRename() },
                onNameHover: { actions.nameHover($0, displayItem.id) }
            )
            .listRowInsets(EdgeInsets(top: 2, leading: FileListLayout.rowExplicitLeading, bottom: 2, trailing: FileListLayout.rowExplicitLeading))
            .draggable(displayItem.fileItem.url) {
                FileDragPreview(item: displayItem.fileItem)
            }
            .itemDropDestination(
                item: displayItem,
                isEnabled: inputs.canDrop,
                onDropIntoFolder: { actions.dropIntoFolder($0, $1, $2) },
                onDrop: { actions.drop($0, $1) }
            )
            .tag(displayItem.id)
        }
    }
}

private struct PaneDropDelegate: DropDelegate {
    let isEnabled: Bool
    let onDrop: ([URL], Bool) -> Void

    func validateDrop(info: DropInfo) -> Bool { isEnabled }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: NSEvent.modifierFlags.contains(.command) ? .copy : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        let isCopy = NSEvent.modifierFlags.contains(.command)
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { cont in
                    _ = provider.loadObject(ofClass: NSURL.self) { reading, _ in
                        cont.resume(returning: reading as? URL)
                    }
                }
                if let url { urls.append(url) }
            }
            if !urls.isEmpty {
                await MainActor.run { onDrop(urls, isCopy) }
            }
        }
        return true
    }
}

struct FolderDropDelegate: DropDelegate {
    let folderURL: URL
    let onDropIntoFolder: ([URL], URL, Bool) -> Void
    @Binding var isTargeted: Bool

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: NSEvent.modifierFlags.contains(.command) ? .copy : .move)
    }

    func dropEntered(info: DropInfo) { isTargeted = true }
    func dropExited(info: DropInfo) { isTargeted = false }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        let isCopy = NSEvent.modifierFlags.contains(.command)
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { cont in
                    _ = provider.loadObject(ofClass: NSURL.self) { reading, _ in
                        cont.resume(returning: reading as? URL)
                    }
                }
                if let url { urls.append(url) }
            }
            if !urls.isEmpty {
                await MainActor.run { onDropIntoFolder(urls, folderURL, isCopy) }
            }
        }
        return true
    }
}

struct FolderDropModifier: ViewModifier {
    let folderURL: URL
    let onDropIntoFolder: ([URL], URL, Bool) -> Void

    @State private var isTargeted = false

    init(folderURL: URL, onDropIntoFolder: @escaping ([URL], URL, Bool) -> Void) {
        self.folderURL = folderURL
        self.onDropIntoFolder = onDropIntoFolder
    }

    func body(content: Content) -> some View {
        content
            .background(isTargeted ? Color.gray.opacity(0.35) : Color.clear)
            .onDrop(of: [.fileURL], delegate: FolderDropDelegate(
                folderURL: folderURL,
                onDropIntoFolder: onDropIntoFolder,
                isTargeted: $isTargeted
            ))
    }
}

private extension View {
    @ViewBuilder
    func itemDropDestination(
        item: DisplayItem,
        isEnabled: Bool,
        onDropIntoFolder: @escaping ([URL], URL, Bool) -> Void,
        onDrop: @escaping ([URL], Bool) -> Void
    ) -> some View {
        if item.fileItem.isDirectory {
            self.modifier(FolderDropModifier(
                folderURL: item.fileItem.url,
                onDropIntoFolder: onDropIntoFolder
            ))
        } else {
            self.onDrop(of: [.fileURL], delegate: PaneDropDelegate(isEnabled: isEnabled, onDrop: onDrop))
        }
    }

    func paneDropTarget(isEnabled: Bool, onDrop: @escaping ([URL], Bool) -> Void) -> some View {
        self.onDrop(of: [.fileURL], delegate: PaneDropDelegate(isEnabled: isEnabled, onDrop: onDrop))
    }
}

/// Copy, Cut and Paste in the Edit menu, and their shortcuts.
private struct ClipboardCommands: ViewModifier {
    /// Nil if there's nothing selected.
    let copy: (() -> Void)?
    let cut: (() -> Void)?
    let canPasteFiles: Bool
    let paste: () -> Void

    func body(content: Content) -> some View {
        content
            // `onCopyCommand` and `onCutCommand` write to the clipboard
            // themselves, after `ClipboardService` has. That looks like another
            // app's copy, and with nothing selected it empties the clipboard.
            .onCommand(#selector(NSText.copy(_:)), perform: copy)
            .onCommand(#selector(NSText.cut(_:)), perform: cut)
            .onPasteCommand(of: canPasteFiles ? [.fileURL] : []) { _ in paste() }
    }
}
