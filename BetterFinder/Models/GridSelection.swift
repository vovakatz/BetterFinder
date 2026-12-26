import Foundation

/// What clicks and arrow keys select in gallery view. In list view AppKit
/// takes care of that.
nonisolated struct GridSelection {
    enum Direction: CaseIterable { case left, right, up, down }

    /// Where a range starts that Shift extends.
    private var anchor: URL?
    /// The item the arrow keys go from.
    private var current: URL?
    /// What was selected before a click left only one of those items.
    private var beforeClick: Set<URL>?

    /// Returns the new selection.
    mutating func click(_ item: URL, toggling: Bool = false, extending: Bool = false, in items: [URL], selected: Set<URL>) -> Set<URL> {
        beforeClick = nil
        if extending, let range = range(to: item, in: items, selected: selected) {
            current = item
            return toggling ? selected.union(range) : range
        }
        if toggling, selected.contains(item) {
            anchor = nil
            current = nil
            return selected.subtracting([item])
        }
        if !toggling, selected.count > 1, selected.contains(item) { beforeClick = selected }
        anchor = item
        current = item
        return toggling ? selected.union([item]) : [item]
    }

    mutating func clickBackground() {
        self = GridSelection()
    }

    /// Returns the new selection and the item it moved to, or nil if there are no items.
    mutating func move(_ direction: Direction, extending: Bool = false, columns: Int, in items: [URL], selected: Set<URL>) -> (selected: Set<URL>, current: URL)? {
        guard !items.isEmpty else { return nil }
        beforeClick = nil
        let isForward = direction == .right || direction == .down
        let target: Int
        if let start = position(of: current, in: items, selected: selected)
            ?? (isForward ? items.lastIndex(where: selected.contains) : items.firstIndex(where: selected.contains)) {
            target = position(from: start, going: direction, columns: max(columns, 1), count: items.count)
        } else {
            target = isForward ? 0 : items.count - 1
        }

        let item = items[target]
        if extending, let range = range(to: item, in: items, selected: selected) {
            current = item
            return (range, item)
        }
        anchor = item
        current = item
        return ([item], item)
    }

    /// What a double-click opens. Its first click has already left only the
    /// clicked item selected, but like in Finder it opens all that were.
    mutating func doubleClick(selected: Set<URL>) -> (items: Set<URL>, clicked: URL?) {
        defer { beforeClick = nil }
        return (beforeClick ?? selected, current)
    }

    private func position(from start: Int, going direction: Direction, columns: Int, count: Int) -> Int {
        switch direction {
        case .left: return max(start - 1, 0)
        case .right: return min(start + 1, count - 1)
        case .up: return start >= columns ? start - columns : start
        case .down:
            let isInLastRow = start / columns == (count - 1) / columns
            return isInLastRow ? start : min(start + columns, count - 1)
        }
    }

    /// The items from the anchor to this one. Nil if nothing is selected to start from.
    private mutating func range(to item: URL, in items: [URL], selected: Set<URL>) -> Set<URL>? {
        guard let end = items.firstIndex(of: item),
              let start = position(of: anchor, in: items, selected: selected) ?? items.firstIndex(where: selected.contains) else { return nil }
        anchor = items[start]
        return Set(items[min(start, end)...max(start, end)])
    }

    /// Nil if the item is gone or something else has been selected since.
    private func position(of item: URL?, in items: [URL], selected: Set<URL>) -> Int? {
        guard let item, selected.contains(item) else { return nil }
        return items.firstIndex(of: item)
    }
}
