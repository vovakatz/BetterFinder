# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build & Run

```bash
# Build release and install to /Applications
./build_and_install.sh

# Build only (debug)
xcodebuild build -project BetterFinder.xcodeproj -scheme BetterFinder -configuration Debug -quiet

# Build release only
xcodebuild build -project BetterFinder.xcodeproj -scheme BetterFinder -configuration Release -quiet
```

`Tests/run.sh` checks the copy/move logic (`TransferPlanner`, `FileOperationService`, `FileCopier`), deleting (`ItemDeleter`, `FileLock`), undoing (`FileChange`), searching (`NamePattern`, `FolderSearch`), compressing (`Archiver`), copying and pasting (`ClipboardService`), the preview editor's file handling (`EditedFile`, `TextFormat`) and colors (`SyntaxHighlighter`), quitting (`QuitPrompt`), git (`GitService`, `ProcessRunner`, `LoginShell`), the System Monitor's figures (`SystemMonitorService`), tags (`TagService`, `TagAttribute`), typing into the Terminal (`ShellPrompt`), ending its shell (`ShellProcess`), typing passwords to tools (`PasswordPrompt`), selecting in gallery view (`GridSelection`), noticing changes to open folders, the apps in Open With (`OpenWith`), the menu bar's commands (`MenuCommand`), the saved window layout (`WindowLayout`), ejecting (`VolumeEjector`), favorites (`SidebarViewModel`), navigation, creating, renaming, the Network list and network sign-in (`FileListViewModel`). It builds everything except the views and terminal. Nothing else has tests. No linter is configured.

## Architecture

BetterFinder is a macOS file manager built with SwiftUI, following MVVM. All source lives in `BetterFinder/`.

**Layout hierarchy** (`ContentView.swift`):
```
HSplitView
├── SidebarView (favorites, volumes, network)
├── Center area
│   ├── Dual-pane FileListView (toggleable)
│   ├── BottomPanelView (resizable, optional)
│   └── StatusBarView
└── RightPanelView (VSplitView with 2 widget slots)
```

**Key layers:**

- **Models/** — Data types: `FileItem`, `NavigationState`, `SidebarItem`, `WidgetType`, `SortCriteria`, `NetworkItem`, `TerminalTheme`
- **ViewModels/** — `FileListViewModel` (core: file browsing, selection, file ops, directory monitoring, search) and `SidebarViewModel` (favorites, volumes)
- **Services/** — System integrations: `FileSystemService`, `NetworkService` (Bonjour/SMB), `NetworkSession` (a pane's sign-ins and known passwords), `GitService`, `SystemMonitorService`, `ClipboardService`, `TerminalSession` (one per panel, kept by the window's `WindowTerminals` while hidden), `VolumeService`, `ProcessRunner` (runs CLI tools; use it instead of `Process`), `LoginShell` (the user's `PATH`, for tools that run others), `PasswordPrompt` (runs a tool that needs a password; never put one in arguments)
- **Views/** — SwiftUI views organized by feature (file list, sidebar, toolbar, widgets, network sheets)
- **Extensions/** — Helpers on `URL`, `Date`, `Int64`

**Widgets** are swappable panels (defined by `WidgetType` enum): Terminal, Preview (QuickLook), Info, Git, Images, Clipboard, System Monitor. Each rendered via `WidgetSlotView`.

**Data flow:** `ContentView` owns layout state. Each pane gets its own `FileListViewModel`. All windows share one `ClipboardService`, which follows the system clipboard and is injected via SwiftUI environment. Use `.onCommand` for Copy and Cut: `.onCopyCommand` writes to the clipboard again afterwards. The file list keeps the keyboard while a folder loads and gets it back after a click in the sidebar (`takeKeyboard()`). Menu bar commands reach the active pane of the front window through `MenuCommand`, and `MenuTarget` tells the menus about that pane. Directory changes are monitored in real-time using `DispatchSourceFileSystemObject`.

## Dependencies

Single external dependency: **SwiftTerm** (terminal emulation), managed via Swift Package Manager.

## Patterns & Conventions

- Uses `@Observable` macro (not `ObservableObject`) for reactive state
- Keyboard shortcuts defined in `BetterFinderApp.swift` via `.commands { }` and `.onKeyPress` in views
- Search uses glob pattern matching (`NamePattern`). `FolderSearch` looks through subfolders; its results replace the list (`found` in `FileListViewModel`)
- Network browsing uses `NWBrowser` for Bonjour discovery (Info.plist must list each service type, and macOS reports missing Local Network access as a `.waiting` state) and `smbutil` CLI for share enumeration; shares are mounted with NetFS
- File operations go through `FileListViewModel` which coordinates with `ClipboardService`
- Copy, move, trash and delete run in the background through the window's `FileOperationQueue`, one at a time
- A move, rename or Move to Trash is recorded as a `FileChange` and registered with the window's `UndoManager` before it runs
- Drag-and-drop uses custom `DropDelegate` implementations
