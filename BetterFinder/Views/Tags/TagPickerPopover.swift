import SwiftUI

/// Popover for editing the tags of one or more selected files.
struct TagPickerPopover: View {
    let urls: Set<URL>
    var onClose: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tags")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            TagsEditor(urls: urls)
                .frame(minWidth: 220, minHeight: 28)

            HStack {
                Spacer()
                Button("Done") {
                    // Finishes a tag that's still being typed.
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .frame(minWidth: 260)
    }
}
