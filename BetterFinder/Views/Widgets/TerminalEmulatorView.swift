import SwiftUI

struct TerminalEmulatorView: NSViewRepresentable {
    let session: TerminalSession
    let currentDirectory: URL
    let theme: TerminalTheme

    func makeNSView(context: Context) -> TerminalContainer {
        let container = TerminalContainer()
        update()
        session.show(in: container)
        return container
    }

    func updateNSView(_ container: TerminalContainer, context: Context) {
        update()
    }

    private func update() {
        session.theme = theme
        session.folder = currentDirectory
    }
}
