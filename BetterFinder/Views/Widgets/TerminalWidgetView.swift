import SwiftUI

struct TerminalWidgetView: View {
    let currentDirectory: URL
    @Bindable var session: TerminalSession
    @Binding var widgetType: WidgetType
    @AppStorage("terminalTheme") private var theme: TerminalTheme = .default

    var body: some View {
        VStack(spacing: 0) {
            WidgetHeaderView(widgetType: $widgetType, leadingButtons: {
                Toggle("Auto Sync", isOn: $session.isFollowing)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Menu {
                    ForEach(TerminalTheme.allCases) { t in
                        Button {
                            theme = t
                        } label: {
                            if t == theme {
                                Label(t.rawValue, systemImage: "checkmark")
                            } else {
                                Text(t.rawValue)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "paintpalette")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }, extraButtons: {
                Button {
                    session.clearTerminal()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            })
            .fixedSize(horizontal: false, vertical: true)

            TerminalEmulatorView(session: session, currentDirectory: currentDirectory, theme: theme)
        }
    }
}
