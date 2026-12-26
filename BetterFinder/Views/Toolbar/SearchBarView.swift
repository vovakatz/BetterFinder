import SwiftUI

struct SearchBarView: View {
    @Binding var text: String
    /// Goes up to move the keyboard here.
    var keyboardRequest = 0
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            TextField("Search", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isFocused)
                .background(TextFieldFocuser(request: keyboardRequest))

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isFocused ? Color.accentColor.opacity(0.5) : Color.gray.opacity(0.3), lineWidth: 1)
        )
    }
}

/// Moves the keyboard to the text field in front of it when `request` changes.
/// A `FocusState` has no effect in a window's toolbar.
private struct TextFieldFocuser: NSViewRepresentable {
    let request: Int

    func makeCoordinator() -> Coordinator { Coordinator(request: request) }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard context.coordinator.request != request else { return }
        context.coordinator.request = request
        var container = view.superview
        while let current = container {
            if let field = textField(in: current) {
                field.window?.makeFirstResponder(field)
                return
            }
            container = current.superview
        }
    }

    private func textField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { textField(in: $0) }.first
    }

    final class Coordinator {
        var request: Int
        init(request: Int) { self.request = request }
    }
}
