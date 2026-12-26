import SwiftUI

/// Edits the tags of one or more files. Shows every tag that any of them has,
/// and changes only the ones the user adds or takes out.
struct TagsEditor: View {
    let urls: Set<URL>
    /// Goes up when files, or their tags, may have changed.
    var contentVersion = 0

    var body: some View {
        // A new editor for other files, so half-typed text can't end up on them.
        TagsEditorContent(urls: urls, contentVersion: contentVersion).id(urls)
    }
}

private struct TagsEditorContent: View {
    let urls: Set<URL>
    let contentVersion: Int

    @State private var tags: [FileTag] = []
    @State private var errorMessage: String?

    private let tagService = TagService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TagPickerTokenField(tags: tags, availableTags: tagService.availableTags, onCommit: save)
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { tags = savedTags() }
        .onChange(of: contentVersion) {
            // Setting the same tags in another order would drop what's being typed.
            let saved = savedTags()
            if Set(saved.map(\.name)) != Set(tags.map(\.name)) { tags = saved }
        }
    }

    private func savedTags() -> [FileTag] {
        let all = Dictionary(urls.flatMap(tagService.tags).map { ($0.name, $0) }) { first, _ in first }
        return all.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func save(_ newTags: [FileTag]) {
        errorMessage = nil
        do {
            try tagService.applyEdit(from: tags, to: newTags, on: Array(urls))
        } catch {
            errorMessage = error.localizedDescription
        }
        tags = newTags
    }
}
