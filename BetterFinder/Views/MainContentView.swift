import SwiftUI

struct MainContentView: View, Equatable {
    var viewModel: FileListViewModel
    let layout: WindowLayout
    var isSecond = false
    var isActive: Bool = true
    var onActivate: (() -> Void)?

    @FocusState private var hasFocus: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewModel === rhs.viewModel && lhs.isActive == rhs.isActive
    }

    var body: some View {
        @Bindable var vm = viewModel
        @Bindable var network = viewModel.network
        VStack(spacing: 0) {
            ToolbarView(
                pathComponents: vm.pathComponents,
                onNavigate: { viewModel.navigate(to: $0) },
                canGoBack: vm.canGoBack,
                canGoForward: vm.canGoForward,
                onGoBack: { viewModel.goBack() },
                onGoForward: { viewModel.goForward() },
                onNewFolder: { vm.showNewFolder = true },
                onNewFile: { vm.showNewFile = true },
                canCreateItems: vm.isShowingFolder,
                viewMode: Binding(
                    get: { viewModel.viewMode },
                    set: { viewModel.setViewMode($0) }
                ),
                showHiddenFiles: $vm.showHiddenFiles,
                onToggleHiddenFiles: {
                    viewModel.toggleHiddenFiles()
                },
                tagModeIndicator: {
                    if case .tagQuery(let tag) = vm.mode {
                        return (name: tag.name, color: tag.color.swiftUIColor)
                    }
                    return nil
                }(),
                onClearTagMode: { viewModel.closeTagQuery() }
            )
            Divider()

            if !vm.searchText.isEmpty, vm.canSearchSubfolders {
                SearchScopeBar(viewModel: viewModel)
                Divider()
            }

            StableFileList(viewModel: viewModel, layout: layout, isSecond: isSecond)
        }
        .overlay(alignment: .top) {
            if isActive {
                Color.accentColor
                    .frame(height: 2)
            }
        }
        .background {
            MouseDownDetector { onActivate?() }
        }
        // Menu commands act on the active pane, so it has to be the one that
        // the keyboard is in.
        .focused($hasFocus)
        .onChange(of: hasFocus) { _, isFocused in
            if isFocused { onActivate?() }
        }
        .sheet(isPresented: $vm.showConnectToServer) {
            ConnectToServerSheet { urlString in
                viewModel.connectToServer(urlString: urlString)
            }
        }
        .sheet(item: $network.signInRequest) { request in
            AuthenticationSheet(host: request.host) { credentials in
                viewModel.signIn(for: request, credentials: credentials)
            }
        }
    }
}

/// Equatable wrapper that prevents the expensive FileListView from being
/// re-created when unrelated parent state changes (panel toggles, sidebar
/// clicks, etc.).  Only @Observable changes to the ViewModel's data
/// properties (displayItems, isLoading, etc.) trigger body re-evaluation.
private struct StableFileList: View, Equatable {
    var viewModel: FileListViewModel
    let layout: WindowLayout
    let isSecond: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewModel === rhs.viewModel
    }

    var body: some View {
        // Tracked on purpose: a List that doesn't see selection changes hands
        // back a selection missing what was already selected. `FileListRows`
        // is what keeps those updates cheap in a big folder.
        let selectionBinding = Binding(
            get: { viewModel.selectedItems },
            set: { viewModel.selectedItems = $0 }
        )

        FileListView(
            displayItems: viewModel.displayItems,
            itemToReveal: viewModel.itemToReveal,
            keyboardRequest: viewModel.keyboardRequest,
            sortCriteria: viewModel.sortCriteria,
            isLoading: viewModel.isLoading,
            errorMessage: viewModel.errorMessage,
            expandedFolders: viewModel.expandedFolders,
            onSort: { viewModel.toggleSort(by: $0) },
            onOpen: { viewModel.openItems($0, clicked: $1) },
            onOpenWith: { viewModel.openFiles($0, with: $1) },
            onQuickLook: { viewModel.perform(.quickLook) },
            hasSearch: !viewModel.searchFilter.isEmpty,
            isSearching: viewModel.isSearching,
            isShowingFound: viewModel.isShowingFound,
            onShowInFolder: { viewModel.showInFolder($0) },
            onToggleExpand: { viewModel.toggleExpanded($0) },
            viewMode: viewModel.viewMode,
            onCopy: { viewModel.copyItems($0) },
            onCut: { viewModel.cutItems($0) },
            onPaste: { viewModel.pasteItems() },
            onMoveToTrash: { viewModel.moveToTrash($0) },
            onRequestDelete: { viewModel.requestDelete($0) },
            onConfirmDelete: { viewModel.confirmDelete() },
            canPaste: viewModel.canPaste,
            errorAction: viewModel.errorAction,
            onErrorAction: { viewModel.performErrorAction() },
            onCreateFolder: { viewModel.createFolder(name: $0) },
            onCreateFile: { viewModel.createFile(name: $0) },
            onRename: { viewModel.renameItem(at: $0, to: $1) },
            showDeleteConfirmation: Binding(
                get: { viewModel.showDeleteConfirmation },
                set: { viewModel.showDeleteConfirmation = $0 }
            ),
            deletePrompt: viewModel.deletePrompt,
            onZip: { urls in Task { await viewModel.zipItems(urls) } },
            onToggleTag: { tag, urls in
                Task { await viewModel.toggleTagOnSelection(tag, on: urls) }
            },
            onRefreshTags: { urls in
                Task { await viewModel.refreshTags(for: urls) }
            },
            onDrop: { urls, isCopy in
                if isCopy {
                    viewModel.requestCopyItems(urls)
                } else {
                    viewModel.requestMoveItems(urls)
                }
            },
            onDropIntoFolder: { urls, folder, isCopy in
                if isCopy {
                    viewModel.requestCopyItems(urls, destination: folder)
                } else {
                    viewModel.requestMoveItems(urls, destination: folder)
                }
            },
            onConfirmMove: { viewModel.confirmMoveItems() },
            pendingMoveNames: viewModel.pendingMoveNames,
            pendingMoveDestinationName: viewModel.pendingMoveDestinationName,
            showMoveConfirmation: Binding(
                get: { viewModel.showMoveConfirmation },
                set: { viewModel.showMoveConfirmation = $0 }
            ),
            onConfirmCopy: { viewModel.confirmCopyItems() },
            pendingCopyNames: viewModel.pendingCopyNames,
            pendingCopyDestinationName: viewModel.pendingCopyDestinationName,
            showCopyConfirmation: Binding(
                get: { viewModel.showCopyConfirmation },
                set: { viewModel.showCopyConfirmation = $0 }
            ),
            currentFolderURL: viewModel.currentURL,
            isShowingFolder: viewModel.isShowingFolder,
            columnWidths: Binding(
                get: { isSecond ? layout.secondColumnWidths : layout.columnWidths },
                set: { if isSecond { layout.secondColumnWidths = $0 } else { layout.columnWidths = $0 } }
            ),
            selection: selectionBinding,
            showNewFolderSheet: Binding(
                get: { viewModel.showNewFolder },
                set: { viewModel.showNewFolder = $0 }
            ),
            showNewFileSheet: Binding(
                get: { viewModel.showNewFile },
                set: { viewModel.showNewFile = $0 }
            ),
            tagQueryEmptyStateName: {
                if case .tagQuery(let tag) = viewModel.mode {
                    return tag.name
                }
                return nil
            }()
        )
    }
}

/// Notices clicks on a view without taking them.
struct MouseDownDetector: NSViewRepresentable {
    var onMouseDown: () -> Void

    func makeNSView(context: Context) -> MouseDownNSView {
        let view = MouseDownNSView()
        view.onMouseDown = onMouseDown
        return view
    }

    func updateNSView(_ nsView: MouseDownNSView, context: Context) {
        nsView.onMouseDown = onMouseDown
    }

    class MouseDownNSView: NSView {
        var onMouseDown: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                let locationInView = self.convert(event.locationInWindow, from: nil)
                if self.bounds.contains(locationInView) {
                    self.onMouseDown?()
                }
                return event
            }
        }

        override func removeFromSuperview() {
            removeMonitor()
            super.removeFromSuperview()
        }

        private func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            removeMonitor()
        }
    }
}

struct SplitDragHandle: View {
    @Binding var height: CGFloat
    let totalHeight: CGFloat

    @State private var dragStartHeight: CGFloat?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 5)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartHeight == nil {
                            dragStartHeight = height
                        }
                        let newHeight = (dragStartHeight ?? height) - value.translation.height
                        height = max(50, min(newHeight, totalHeight - 100))
                    }
                    .onEnded { _ in
                        dragStartHeight = nil
                    }
            )
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeUpDown.push()
                } else {
                    NSCursor.pop()
                }
            }
    }
}
