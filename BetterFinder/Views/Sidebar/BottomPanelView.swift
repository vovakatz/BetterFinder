import SwiftUI

struct BottomPanelView: View {
    let currentDirectory: URL
    let contentVersion: Int
    @Binding var selectedItems: Set<URL>
    @Binding var widgetType: WidgetType
    let terminal: TerminalSession

    var body: some View {
        WidgetSlotView(widgetType: $widgetType, selectedURLs: $selectedItems, currentDirectory: currentDirectory, contentVersion: contentVersion, terminal: terminal)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
    }
}
