import SwiftUI

struct VerticalDragHandle: View {
    @Binding var width: Double
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let leadingEdge: Bool

    @State private var dragStartWidth: Double?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 5)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartWidth == nil {
                            dragStartWidth = width
                        }
                        let delta = leadingEdge ? value.translation.width : -value.translation.width
                        let newWidth = (dragStartWidth ?? width) + delta
                        width = max(Double(minWidth), min(newWidth, Double(maxWidth)))
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                    }
            )
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
    }
}

struct DualPaneDragHandle: View {
    @Binding var fraction: Double
    let totalWidth: CGFloat
    @State private var dragStartFraction: Double?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 5)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartFraction == nil {
                            dragStartFraction = fraction
                        }
                        let delta = value.translation.width / totalWidth
                        let newFraction = (dragStartFraction ?? fraction) + delta
                        fraction = max(0.2, min(newFraction, 0.8))
                    }
                    .onEnded { _ in
                        dragStartFraction = nil
                    }
            )
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
    }
}

struct ContentView: View {
    @State private var fileListVM = FileListViewModel()
    @State private var sidebarVM = SidebarViewModel()
    @State private var sidebarSelection: URL? = AppSettings.shared.initialURL()
    @State private var layout: WindowLayout
    @State private var terminals: WindowTerminals
    @State private var fileOperationQueue = FileOperationQueue()
    @State private var secondFileListVM = FileListViewModel()
    @State private var activePaneIsSecond: Bool = false
    @State private var searchKeyboardRequest = 0
    @State private var centerPanelHeight: CGFloat = 0
    @State private var totalWidth: CGFloat = NSScreen.main?.frame.width ?? 1200

    init() {
        let layout = WindowLayout()
        _layout = State(initialValue: layout)
        _terminals = State(initialValue: WindowTerminals(layout: layout))
    }

    private var effectiveBottomHeight: CGFloat { layout.bottomPanelHeight(in: centerPanelHeight) }

    private static let toolbarColor = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark ? .windowBackgroundColor : NSColor(white: 0xE5 / 255, alpha: 1)
    })

    private var activeVM: FileListViewModel {
        layout.showsTwoPanes && activePaneIsSecond ? secondFileListVM : fileListVM
    }

    private func dropIntoFavorite(_ urls: [URL], favorite: SidebarItem, isCopy: Bool) {
        if favorite.isTrash {
            let toTrash = urls.filter { !$0.deletingLastPathComponent().isSameLocation(as: favorite.url) }
            if !toTrash.isEmpty { activeVM.moveToTrash(Set(toTrash)) }
        } else if isCopy {
            activeVM.requestCopyItems(urls, destination: favorite.url)
        } else {
            activeVM.requestMoveItems(urls, destination: favorite.url)
        }
    }

    private var rightPanelMaxWidth: CGFloat {
        let sidebarUsed: CGFloat = layout.showLeftSidebar ? CGFloat(layout.leftSidebarWidth) + 5 : 0
        let centerMin: CGFloat = 400
        let handleWidth: CGFloat = 5
        return max(150, totalWidth - sidebarUsed - centerMin - handleWidth)
    }

    var body: some View {
        HStack(spacing: 0) {
            if layout.showLeftSidebar {
                SidebarView(
                    viewModel: sidebarVM,
                    selection: $sidebarSelection,
                    onEmptyTrash: { emptyTrash() },
                    onEject: { volume in
                        Task { await sidebarVM.volumeService.eject(volume, in: fileListVM.hostWindow) }
                    },
                    onTagReclick: { _ in
                        Task { @MainActor in
                            activeVM.closeTagQuery()
                            sidebarSelection = matchingSidebarURL(for: activeVM.currentURL)
                        }
                    },
                    onDropIntoFavorite: { urls, favorite, isCopy in
                        dropIntoFavorite(urls, favorite: favorite, isCopy: isCopy)
                    }
                )
                    .frame(width: CGFloat(layout.leftSidebarWidth))
                    .background {
                        // As in Finder, so that shortcuts and arrow keys work in
                        // the folder that was clicked. The click itself comes first.
                        MouseDownDetector { DispatchQueue.main.async { activeVM.takeKeyboard() } }
                    }
                VerticalDragHandle(width: $layout.leftSidebarWidth, minWidth: 100, maxWidth: 300, leadingEdge: true)
            }
            VStack(spacing: 0) {
                GeometryReader { geo in
                    let _ = updateCenterPanelHeight(geo.size.height)
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            MainContentView(
                                viewModel: fileListVM,
                                layout: layout,
                                isActive: !activePaneIsSecond || !layout.showsTwoPanes,
                                onActivate: { activePaneIsSecond = false }
                            )
                            .frame(width: layout.showsTwoPanes ? geo.size.width * layout.paneSplitFraction - 2.5 : nil)
                            if layout.showsTwoPanes {
                                DualPaneDragHandle(fraction: $layout.paneSplitFraction, totalWidth: geo.size.width)
                                MainContentView(
                                    viewModel: secondFileListVM,
                                    layout: layout,
                                    isSecond: true,
                                    isActive: activePaneIsSecond,
                                    onActivate: { activePaneIsSecond = true }
                                )
                            }
                        }

                        if layout.showBottomPanel {
                            SplitDragHandle(height: Binding(
                                get: { effectiveBottomHeight },
                                set: { layout.savedBottomPanelHeight = $0 }
                            ), totalHeight: geo.size.height)

                            BottomPanelView(
                                currentDirectory: activeVM.currentURL,
                                contentVersion: activeVM.contentVersion,
                                selectedItems: Binding(
                                    get: { activeVM.selectedItems },
                                    set: { activeVM.selectedItems = $0 }
                                ),
                                widgetType: $layout.bottomPanelWidget,
                                terminal: terminals.bottom
                            )
                            .frame(height: effectiveBottomHeight)
                        }
                    }
                }
                Divider()
                StatusBarContainer(viewModel: activeVM)
            }
            .frame(minWidth: 400)
            if layout.showRightPanel {
                VerticalDragHandle(width: $layout.rightPanelWidth, minWidth: 150, maxWidth: rightPanelMaxWidth, leadingEdge: false)
                RightPanelView(
                    selectedItems: Binding(
                        get: { activeVM.selectedItems },
                        set: { activeVM.selectedItems = $0 }
                    ),
                    currentDirectory: activeVM.currentURL,
                    contentVersion: activeVM.contentVersion,
                    topWidget: $layout.rightTopWidget,
                    bottomWidget: $layout.rightBottomWidget,
                    splitFraction: $layout.rightPanelSplitFraction,
                    terminals: terminals
                )
                .frame(width: min(CGFloat(layout.rightPanelWidth), rightPanelMaxWidth))
            }
        }
        .background(GeometryReader { geo in
            Color.clear.onAppear { totalWidth = geo.size.width }
                .onChange(of: geo.size.width) { _, w in totalWidth = w }
        })
        .toolbarBackground(Self.toolbarColor, for: .windowToolbar)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ToolbarTransferProgressSlot(queue: fileOperationQueue)
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    layout.showsTwoPanes.toggle()
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                        .foregroundStyle(layout.showsTwoPanes ? Color.accentColor : Color.secondary)
                }
                .help(layout.showsTwoPanes ? "Hide dual pane" : "Show dual pane")
                
                Button { layout.showLeftSidebar.toggle() } label: {
                    Image(systemName: "sidebar.left")
                        .foregroundStyle(layout.showLeftSidebar ? Color.accentColor : Color.secondary)
                }
                .help(layout.showLeftSidebar ? "Hide left sidebar" : "Show left sidebar")

                Button { layout.showBottomPanel.toggle() } label: {
                    Image(systemName: "rectangle.bottomthird.inset.filled")
                        .foregroundStyle(layout.showBottomPanel ? Color.accentColor : Color.secondary)
                }
                .help(layout.showBottomPanel ? "Hide bottom panel" : "Show bottom panel")

                Button { layout.showRightPanel.toggle() } label: {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(layout.showRightPanel ? Color.accentColor : Color.secondary)
                }
                .help(layout.showRightPanel ? "Hide right panel" : "Show right panel")
                
                Spacer()

                SearchBarView(text: Binding(
                    get: { activeVM.searchText },
                    set: { activeVM.searchText = $0 }
                ), keyboardRequest: searchKeyboardRequest)
                    .frame(width: 280)
                    .padding(.horizontal, 8)
            }
        }
        .onChange(of: activeVM.currentURL) { _, newURL in
            AppSettings.shared.lastLocationPath = newURL.path
        }
        // Also runs when the other pane becomes active.
        .onChange(of: activeVM.mode) { _, newMode in
            switch newMode {
            case .directory(let url): sidebarSelection = matchingSidebarURL(for: url)
            case .tagQuery(let tag): sidebarSelection = TagSidebarURL.make(name: tag.name)
            }
        }
        .onChange(of: layout.showsTwoPanes) { _, isShowing in
            if isShowing {
                Task { await secondFileListVM.reload() }
            } else {
                activePaneIsSecond = false
            }
        }
        .onChange(of: sidebarSelection) { _, newURL in
            guard let url = newURL else { return }
            if let tagName = TagSidebarURL.tagName(from: url) {
                // The selection also changes to match the pane, which mustn't reload it.
                if case .tagQuery(let shown) = activeVM.mode, shown.name == tagName { return }
                let known = TagService.shared.availableTags.first { $0.name == tagName }
                let tag = known ?? FileTag(name: tagName, color: .none)
                Task { @MainActor in activeVM.openTagQuery(tag) }
            } else if !activeVM.isShowing(url) {
                activeVM.navigate(to: url)
            }
        }
        .background(WindowReader { window in
            fileListVM.hostWindow = window
            secondFileListVM.hostWindow = window
            fileListVM.undoManager = window?.undoManager
            secondFileListVM.undoManager = window?.undoManager
            updateMenuTarget()
        })
        .onChange(of: ObjectIdentifier(activeVM)) { updateMenuTarget() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in updateMenuTarget() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in updateMenuTarget() }
        .environment(ClipboardService.shared)
        .task {
            fileListVM.clipboardService = .shared
            secondFileListVM.clipboardService = .shared
            fileListVM.fileOperationQueue = fileOperationQueue
            secondFileListVM.fileOperationQueue = fileOperationQueue
            activeVM.takeKeyboard()
            if layout.showsTwoPanes { Task { await secondFileListVM.reload() } }
            await fileListVM.reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: MenuCommand.notification)) { notification in
            // Every window gets this. Only the one in front should respond.
            guard fileListVM.hostWindow?.isKeyWindow == true, let command = notification.object as? MenuCommand else { return }
            if case .find = command {
                searchKeyboardRequest += 1
            } else {
                activeVM.perform(command)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard let window = notification.object as? NSWindow, window === fileListVM.hostWindow else { return }
            terminals.end()
            clearMenuTarget()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { notification in
            guard let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            for pane in [fileListVM, secondFileListVM] { pane.volumeWasEjected(volume) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            fileListVM.retryIfNetworkDenied()
            secondFileListVM.retryIfNetworkDenied()
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return }
            activeVM.navigate(to: url)
        }
    }

    private func updateMenuTarget() {
        if let window = fileListVM.hostWindow { WindowResponder.attach(to: window, activePane: activeVM) }
        if fileListVM.hostWindow?.isKeyWindow == true {
            MenuTarget.shared.pane = activeVM
        } else {
            clearMenuTarget()
        }
    }

    private func clearMenuTarget() {
        let pane = MenuTarget.shared.pane
        if pane === fileListVM || pane === secondFileListVM { MenuTarget.shared.pane = nil }
    }

    private func matchingSidebarURL(for url: URL) -> URL? {
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        let candidates = sidebarVM.favorites.map(\.url)
            + sidebarVM.localVolumes.map(\.url)
            + sidebarVM.networkVolumes.map(\.url)
        return candidates.first { candidate in
            guard candidate.isFileURL else { return false }
            return candidate.standardizedFileURL.resolvingSymlinksInPath().path == target
        }
    }

    private func updateCenterPanelHeight(_ h: CGFloat) {
        if centerPanelHeight != h {
            DispatchQueue.main.async { centerPanelHeight = h }
        }
    }

    private func emptyTrash() {
        activeVM.emptyTrash {
            fileListVM.refreshIfShowingTrash()
            secondFileListVM.refreshIfShowingTrash()
        }
    }
}
