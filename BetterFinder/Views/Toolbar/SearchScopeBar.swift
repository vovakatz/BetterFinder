import SwiftUI

/// Shown above the list during a search, to choose where to look.
struct SearchScopeBar: View {
    @Bindable var viewModel: FileListViewModel

    var body: some View {
        HStack(spacing: 8) {
            Picker("Search:", selection: $viewModel.searchesSubfolders) {
                Text("This Folder").tag(false)
                Text("Subfolders").tag(true)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()

            Spacer()

            if viewModel.isSearching {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(status)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private var status: String {
        let count = viewModel.displayItems.count.itemCount
        if viewModel.foundTooMany { return "First \(count) shown" }
        return viewModel.isSearching ? "\(count) so far" : "\(count) found"
    }
}
