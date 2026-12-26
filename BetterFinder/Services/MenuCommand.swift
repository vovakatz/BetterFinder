import AppKit

/// A menu bar command for the active pane of the window in front.
///
/// Sent to every window, which checks whether it's in front. A `FocusedValue`
/// would be simpler, but it's nil when the menu's actions run.
enum MenuCommand {
    case newFolder, open, quickLook, save, connectToServer, moveToTrash, selectAll, find
    case refresh, toggleHiddenFiles, showAsGallery, showAsList
    case goBack, goForward, goToParent

    static let notification = Notification.Name("menuCommand")

    func send() {
        NotificationCenter.default.post(name: Self.notification, object: self)
    }

    /// For shortcuts that move the cursor or delete text while typing. `action`
    /// does that then, unless the command was chosen with the mouse.
    func send(orWhileTyping action: Selector) {
        if Self.isTyping, NSApp.currentEvent?.type == .keyDown {
            NSApp.sendAction(action, to: nil, from: nil)
        } else {
            send()
        }
    }

    /// True if the keyboard is in a text field, an editor or the terminal.
    static var isTyping: Bool {
        NSApp.keyWindow?.firstResponder is NSTextInputClient
    }
}

/// The active pane of the window in front, for what the menu bar shows. There
/// is none while a sheet or the settings are in front.
@Observable
final class MenuTarget {
    static let shared = MenuTarget()
    var pane: FileListViewModel?
}
