import SwiftUI

enum TagSidebarURL {
    static let scheme = "tag"

    static func make(name: String) -> URL {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return URL(string: "\(scheme):///\(encoded)")!
    }

    /// Returns the decoded tag name if this URL represents a sidebar tag entry.
    static func tagName(from url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        let path = url.path
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return trimmed.removingPercentEncoding ?? trimmed
    }
}

private struct EjectButton: View {
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "eject.fill")
                .font(.system(size: 10))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: 18, height: 18)
                .background(
                    Circle()
                        .fill(.white.opacity(isHovering ? 0.15 : 0))
                )
                // Otherwise only the small symbol can be clicked.
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

struct SidebarView: View {
    let viewModel: SidebarViewModel
    @Binding var selection: URL?
    var onEmptyTrash: () -> Void = {}
    var onEject: (SidebarItem) -> Void = { _ in }
    /// Called when a tag row is tapped while it is already the current
    /// `selection`. Used to clear the active tag filter.
    var onTagReclick: (URL) -> Void = { _ in }
    /// Called when items are dropped onto a favorite row. The Bool is true for a copy.
    var onDropIntoFavorite: ([URL], SidebarItem, Bool) -> Void = { _, _, _ in }
    @State private var showEmptyTrashConfirmation = false

    var body: some View {
        List(selection: $selection) {
            Section(header: Text("Favorites").fontWeight(.bold)) {
                ForEach(viewModel.favorites) { item in
                    Label(item.name, systemImage: item.icon)
                        // Makes the drop target nearly fill the row. What's left at the
                        // row's edges goes to the list, which adds a favorite there.
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(FolderDropModifier(folderURL: item.url) { urls, _, isCopy in
                            onDropIntoFavorite(urls, item, isCopy)
                        })
                        .tag(item.url)
                        .contextMenu {
                            if item.isTrash {
                                Button("Empty Trash") {
                                    showEmptyTrashConfirmation = true
                                }

                                Divider()
                            }

                            Button("Remove") {
                                viewModel.removeFavorite(item)
                            }
                            .disabled(item.isDefault)
                        }
                }
                .onMove { viewModel.moveFavorites(from: $0, to: $1) }
                .dropDestination(for: URL.self) { urls, index in
                    for url in urls {
                        viewModel.insertFavorite(url: url, at: index)
                    }
                }
            }

            Section(header: Text("Locations").fontWeight(.bold)) {
                Label(viewModel.networkItem.name, systemImage: viewModel.networkItem.icon)
                    .tag(viewModel.networkItem.url)

                ForEach(viewModel.localVolumes + viewModel.networkVolumes) { item in
                    volumeRow(item)
                }
            }

            Section(header: Text("Tags").fontWeight(.bold)) {
                ForEach(TagService.shared.favoriteTags.compactMap { $0 }) { tag in
                    let url = TagSidebarURL.make(name: tag.name)
                    Label {
                        Text(tag.name)
                    } icon: {
                        Circle()
                            .fill(tag.color.swiftUIColor)
                            .frame(width: 10, height: 10)
                    }
                    .tag(url)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if selection == url {
                            onTagReclick(url)
                        } else {
                            selection = url
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Color.black.opacity(0.15))
        .alert("Empty Trash?", isPresented: $showEmptyTrashConfirmation) {
            Button("Empty Trash", role: .destructive) {
                onEmptyTrash()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will permanently delete all items in Trash. This action cannot be undone.")
        }
    }

    private func volumeRow(_ item: SidebarItem) -> some View {
        HStack {
            Label(item.name, systemImage: item.icon)
            if item.canEject {
                Spacer()
                if viewModel.volumeService.ejecting.contains(item.url) {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 18, height: 18)
                } else {
                    EjectButton { onEject(item) }
                        .help("Eject \(item.name)")
                }
            }
        }
        .tag(item.url)
    }
}
