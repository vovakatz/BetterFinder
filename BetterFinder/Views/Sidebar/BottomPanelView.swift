import SwiftUI

struct BottomPanelView: View {
    let currentDirectory: URL
    @Binding var selectedItems: Set<URL>
    @Binding var widgetType: WidgetType
    let terminal: TerminalSession

    var body: some View {
        WidgetSlotView(widgetType: $widgetType, selectedURLs: $selectedItems, currentDirectory: currentDirectory, terminal: terminal)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
    }
}
