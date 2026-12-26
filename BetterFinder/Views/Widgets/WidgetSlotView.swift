import SwiftUI

struct WidgetSlotView: View {
    @Binding var widgetType: WidgetType
    @Binding var selectedURLs: Set<URL>
    let currentDirectory: URL
    /// This slot's own, for when it shows the Terminal.
    let terminal: TerminalSession

    var body: some View {
        switch widgetType {
        case .info:
            InfoWidgetView(selectedURLs: selectedURLs, widgetType: $widgetType)
        case .preview:
            PreviewWidgetView(selectedURLs: selectedURLs, widgetType: $widgetType)
        case .terminal:
            TerminalWidgetView(currentDirectory: currentDirectory, session: terminal, widgetType: $widgetType)
        case .images:
            ImagesWidgetView(currentDirectory: currentDirectory, selectedURLs: $selectedURLs, widgetType: $widgetType)
        case .git:
            GitWidgetView(currentDirectory: currentDirectory, widgetType: $widgetType)
        case .clipboard:
            ClipboardWidgetView(currentDirectory: currentDirectory, widgetType: $widgetType)
        case .systemMonitor:
            SystemMonitorWidgetView(currentDirectory: currentDirectory, widgetType: $widgetType)
        }
    }
}
