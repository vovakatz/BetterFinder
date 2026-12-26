import SwiftUI
import AppKit
import QuickLookUI

@main
struct BetterFinderApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        WindowGroup("") {
            ContentView()
        }
        .defaultSize(width: 1000, height: 650)
        .commands { MenuBar() }

        Settings {
            SettingsView()
        }
    }
}

private struct MenuBar: Commands {
    private var pane: FileListViewModel? { MenuTarget.shared.pane }

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Folder") { MenuCommand.newFolder.send() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!can(.newFolder))
            // Never disabled, since the shortcut also works while typing.
            Button("Open") {
                MenuCommand.open.send(orWhileTyping: #selector(NSResponder.moveToEndOfDocument(_:)))
            }
            .keyboardShortcut(.downArrow, modifiers: .command)
            Button("Quick Look") {
                if !QuickLook.close() { MenuCommand.quickLook.send() }
            }
            .keyboardShortcut("y", modifiers: .command)
            Button("Connect to Server...") { MenuCommand.connectToServer.send() }
                .keyboardShortcut("k", modifiers: .command)
            Divider()
            Button("Save") { MenuCommand.save.send() }
                .keyboardShortcut("s", modifiers: .command)
        }
        CommandGroup(after: .pasteboard) {
            Button("Move to Trash") {
                MenuCommand.moveToTrash.send(orWhileTyping: #selector(NSResponder.deleteToBeginningOfLine(_:)))
            }
            .keyboardShortcut(.delete, modifiers: .command)
        }
        CommandGroup(replacing: .textEditing) {
            Button("Find") { MenuCommand.find.send() }
                .keyboardShortcut("f", modifiers: .command)
        }
        CommandGroup(before: .toolbar) {
            Toggle("Gallery View", isOn: isShowing(.thumbnails, command: .showAsGallery))
                .keyboardShortcut("1", modifiers: .command)
            Toggle("List View", isOn: isShowing(.list, command: .showAsList))
                .keyboardShortcut("2", modifiers: .command)
            Divider()
            Button(pane?.showHiddenFiles == true ? "Hide Hidden Files" : "Show Hidden Files") {
                MenuCommand.toggleHiddenFiles.send()
            }
            .keyboardShortcut(".", modifiers: [.command, .shift])
            Button("Refresh") { MenuCommand.refresh.send() }
                .keyboardShortcut("r", modifiers: .command)
            Divider()
        }
        CommandMenu("Go") {
            Button("Back") { MenuCommand.goBack.send() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!can(.goBack))
            Button("Forward") { MenuCommand.goForward.send() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!can(.goForward))
            Button("Enclosing Folder") {
                MenuCommand.goToParent.send(orWhileTyping: #selector(NSResponder.moveToBeginningOfDocument(_:)))
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
        }
    }

    private func can(_ command: MenuCommand) -> Bool { pane?.canPerform(command) == true }

    private func isShowing(_ mode: ViewMode, command: MenuCommand) -> Binding<Bool> {
        Binding(get: { pane?.viewMode == mode }, set: { _ in command.send() })
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        RecentServers.removeStoredPasswords()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        ClipboardService.shared.refresh()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Already asking something, so let the user answer that first.
        if QuitPrompt.isAsking {
            NSSound.beep()
            return .terminateCancel
        }
        guard QuitPrompt.isNeeded else { return .terminateNow }
        Task { sender.reply(toApplicationShouldTerminate: await QuitPrompt.prepareToQuit()) }
        return .terminateLater
    }
}

/// Comes last in a window's responder chain, so the Edit menu's Select All ends
/// up here unless a text field or list that has the keyboard takes it.
/// Quick Look finds the files to show here too.
final class WindowResponder: NSResponder, NSMenuItemValidation {
    private static var key = 0
    private let quickLook = QuickLook()

    static func attach(to window: NSWindow, activePane: FileListViewModel) {
        if let responder = objc_getAssociatedObject(window, &key) as? WindowResponder {
            responder.quickLook.pane = activePane
            return
        }
        let responder = WindowResponder()
        responder.quickLook.pane = activePane
        // The responder chain doesn't keep it alive.
        objc_setAssociatedObject(window, &key, responder, .OBJC_ASSOCIATION_RETAIN)
        responder.nextResponder = window.nextResponder
        window.nextResponder = responder
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.take(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.leave(panel) }

    override func selectAll(_ sender: Any?) {
        MenuCommand.selectAll.send()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        !MenuCommand.isTyping
    }
}
