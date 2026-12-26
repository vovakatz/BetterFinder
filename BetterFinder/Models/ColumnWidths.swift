import Foundation

/// The widths of the list's columns after Name, which gets what's left.
struct ColumnWidths: Equatable {
    var date: CGFloat = 150
    var size: CGFloat = 80
    var kind: CGFloat = 120

    /// Smaller if the pane doesn't have room for them and for a readable name.
    func fitting(_ paneWidth: CGFloat) -> ColumnWidths {
        let nameMinWidth: CGFloat = 150
        let spacers: CGFloat = 24 + 16
        let total = date + size + kind
        guard paneWidth > 0, paneWidth < nameMinWidth + total + spacers else { return self }
        let scale = max(0, paneWidth - nameMinWidth - spacers) / total
        return ColumnWidths(date: date * scale, size: size * scale, kind: kind * scale)
    }
}
