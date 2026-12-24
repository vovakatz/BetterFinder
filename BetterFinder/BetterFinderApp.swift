import SwiftUI
import AppKit

@main
struct BetterFinderApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @FocusedValue(\.activeFileListVM) var activeVM

    var body: some Scene {
        WindowGroup("") {
            ContentView()
        }
        .defaultSize(width: 1000, height: 650)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Connect to Server...") {
                    NotificationCenter.default.post(name: .connectToServer, object: nil)
                }
                .keyboardShortcut("k", modifiers: .command)
            }
            CommandGroup(after: .pasteboard) {
                Button("Move to Trash") {
                    guard let vm = activeVM, !vm.selectedItems.isEmpty else { return }
                    vm.moveToTrash(vm.selectedItems)
                }
                .keyboardShortcut(.delete, modifiers: .command)
            }
            CommandGroup(replacing: .textEditing) {
                Button("Select All") {
                    if let firstResponder = NSApp.keyWindow?.firstResponder,
                       firstResponder is NSTextView {
                        NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                    } else if let vm = activeVM {
                        vm.selectedItems = Set(vm.displayItems.map(\.id))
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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Already asking about a file, so let the user answer that first.
        if EditPrompt.isAsking {
            NSSound.beep()
            return .terminateCancel
        }
        guard EditPrompt.hasUnsavedEdits else { return .terminateNow }
        Task { sender.reply(toApplicationShouldTerminate: await EditPrompt.saveBeforeQuitting()) }
        return .terminateLater
    }
}

extension Notification.Name {
    static let connectToServer = Notification.Name("connectToServer")
}
