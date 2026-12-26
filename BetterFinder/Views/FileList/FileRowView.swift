import SwiftUI

struct FileRowView: View {
    let item: FileItem
    let dateWidth: CGFloat
    let sizeWidth: CGFloat
    let kindWidth: CGFloat
    var depth: Int = 0
    var location: String?
    var isExpanded: Bool = false
    /// Nil if it can't be opened in the list.
    var onToggleExpand: (() -> Void)?
    var isRenaming: Bool = false
    var resolveDeferredIcon: Bool = true
    @Binding var renameText: String
    var onCommitRename: () -> Void = {}
    var onCancelRename: () -> Void = {}
    var onNameHover: ((Bool) -> Void)?

    private var name: some View {
        Text(item.name)
            .lineLimit(1)
            .truncationMode(.middle)
            .fontWeight(item.isDirectory ? .bold : .regular)
            .foregroundStyle(item.isHidden ? .gray : .primary)
            .layoutPriority(1)
            .contentShape(Rectangle())
            .onHover { onNameHover?($0) }
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                if item.isDirectory, item.url.isFileURL, let onToggleExpand {
                    Button { onToggleExpand() } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(.easeInOut(duration: 0.15), value: isExpanded)
                            .frame(minWidth: 16, maxWidth: 16, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(minWidth: 16, maxWidth: 16, maxHeight: .infinity)
                } else {
                    Spacer().frame(width: 16)
                }

                FileItemIconView(item: item, resolveDeferredIcon: resolveDeferredIcon)
                    .frame(width: 16, height: 16)

                if isRenaming {
                    RenameTextField(
                        text: $renameText,
                        onCommit: onCommitRename,
                        onCancel: onCancelRename,
                        fontSize: 12
                    )
                    .frame(height: 18)
                } else {
                    HStack(spacing: 4) {
                        if let location {
                            // The name comes first in a narrow column.
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    name
                                    Text(location)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .foregroundStyle(.secondary)
                                        .frame(minWidth: 0, idealWidth: min(50, CGFloat(location.count) * 7), alignment: .leading)
                                }
                                name
                            }
                            .layoutPriority(1)
                            .help(location)
                        } else {
                            name
                        }
                        Spacer(minLength: 4)
                        TagDotsView(tags: item.tags)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.leading, CGFloat(depth) * 16)
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer().frame(width: 8)

            Text(item.dateModifiedDisplay)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.secondary)
                .frame(width: dateWidth, alignment: .leading)

            Spacer().frame(width: 8)

            Text(item.fileSizeDisplay)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.secondary)
                .frame(width: sizeWidth, alignment: .trailing)

            Spacer().frame(width: 8)

            Text(item.kind)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.secondary)
                .frame(width: kindWidth, alignment: .leading)
        }
        .font(.system(size: 12))
    }
}
