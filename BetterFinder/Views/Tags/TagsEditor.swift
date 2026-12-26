import SwiftUI

/// Edits the tags of one or more files. Shows every tag that any of them has,
/// and changes only the ones the user adds or takes out.
struct TagsEditor: View {
    let urls: Set<URL>

    var body: some View {
        // A new editor for other files, so half-typed text can't end up on them.
        TagsEditorContent(urls: urls).id(urls)
    }
}

private struct TagsEditorContent: View {
    let urls: Set<URL>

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
        .onAppear(perform: load)
    }

    private func load() {
        let all = urls.reduce(into: Set<FileTag>()) { $0.formUnion(tagService.tags(for: $1)) }
        tags = all.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func save(_ newTags: [FileTag]) {
        errorMessage = nil
        do {
            try tagService.applyEdit(from: tags, to: newTags, on: Array(urls))
        } catch let error as TagWriteError {
            errorMessage = error.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
        tags = newTags
    }
}
