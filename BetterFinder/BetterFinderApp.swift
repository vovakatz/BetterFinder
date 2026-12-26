import SwiftUI
import AppKit

@main
struct BetterFinderApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        WindowGroup("") {
            ContentView()
        }
        .defaultSize(width: 1000, height: 650)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Connect to Server...") {
                    MenuCommand.connectToServer.send()
                }
                .keyboardShortcut("k", modifiers: .command)
            }
            CommandGroup(after: .pasteboard) {
                Button("Move to Trash") {
                    // While typing, the shortcut deletes text instead of files.
                    if MenuCommand.isTyping {
                        NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
                    } else {
                        MenuCommand.moveToTrash.send()
                    }
                }
                .keyboardShortcut(.delete, modifiers: .command)
            }
            CommandGroup(replacing: .textEditing) {
                Button("Select All") {
                    if MenuCommand.isTyping {
                        NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                    } else {
                        MenuCommand.selectAll.send()
                    }
                }
                .keyboardShortcut("a", modifiers: .command)
            }
        }

        Settings {
            SettingsView()
        }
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

/// A menu bar command for the active pane of the window in front.
///
/// Sent to every window, which checks whether it's in front. A `FocusedValue`
/// would be simpler, but it's nil when the menu's actions run.
enum MenuCommand {
    case connectToServer, moveToTrash, selectAll

    static let notification = Notification.Name("menuCommand")

    func send() {
        NotificationCenter.default.post(name: Self.notification, object: self)
    }

    /// True if the keyboard is in a text field, an editor or the terminal.
    static var isTyping: Bool {
        NSApp.keyWindow?.firstResponder is NSTextInputClient
    }
}
