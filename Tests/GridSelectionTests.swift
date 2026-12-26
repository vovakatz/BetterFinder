import Foundation

/// Runs clicks and keys on items named a, b, c… in rows of four.
private struct Grid {
    var logic = GridSelection()
    var items: [URL]
    var selected: Set<URL> = []
    let columns: Int

    init(_ count: Int, columns: Int = 4) {
        items = (0..<count).map { URL(fileURLWithPath: "/grid/" + String(UnicodeScalar(UInt8(97 + $0)))) }
        self.columns = columns
    }

    static func url(_ name: Character) -> URL { URL(fileURLWithPath: "/grid/\(name)") }
    /// What's selected, such as "abc".
    var text: String { selected.map(\.lastPathComponent).sorted().joined() }

    mutating func click(_ name: Character, cmd: Bool = false, shift: Bool = false) -> String {
        selected = logic.click(Self.url(name), toggling: cmd, extending: shift, in: items, selected: selected)
        return text
    }

    mutating func key(_ direction: GridSelection.Direction, shift: Bool = false) -> String {
        if let moved = logic.move(direction, extending: shift, columns: columns, in: items, selected: selected) { selected = moved.selected }
        return text
    }

    mutating func select(_ names: String) { selected = Set(names.map(Self.url)) }
}

func runGridSelectionTests() async {
    await test("gallery clicks") { _ in
        var grid = Grid(10)
        check(grid.click("b") == "b", "grid: click selects")
        check(grid.click("d") == "d", "grid: click replaces the selection")
        check(grid.click("b", cmd: true) == "bd", "grid: Cmd-click adds \(grid.text)")
        check(grid.click("d", cmd: true) == "b", "grid: Cmd-click removes \(grid.text)")
        check(grid.click("b", cmd: true) == "", "grid: Cmd-click removes the last one \(grid.text)")

        _ = grid.click("c")
        check(grid.click("f", shift: true) == "cdef", "grid: Shift-click selects a range \(grid.text)")
        check(grid.click("d", shift: true) == "cd", "grid: the range can shrink \(grid.text)")
        check(grid.click("a", shift: true) == "abc", "grid: the range can go back \(grid.text)")
        check(grid.click("h", cmd: true) == "abch", "grid: Cmd-click after a range \(grid.text)")
        check(grid.click("j", cmd: true, shift: true) == "abchij", "grid: Cmd-Shift-click adds a range \(grid.text)")

        // Select All, or a new item, doesn't go through here.
        grid.select("")
        check(grid.click("e", shift: true) == "e", "grid: Shift-click with nothing selected \(grid.text)")
        grid.select("g")
        check(grid.click("i", shift: true) == "ghi", "grid: a range from what's selected now \(grid.text)")
        _ = grid.click("b")
        grid.items.removeAll { $0 == Grid.url("b") }
        grid.select("d")
        check(grid.click("f", shift: true) == "def", "grid: a range doesn't start at an item that's gone \(grid.text)")
    }

    await test("gallery keys") { _ in
        // a b c d
        // e f g h
        // i j
        var grid = Grid(10)
        check(grid.key(.right) == "a", "grid: first key selects the first item \(grid.text)")
        check(grid.key(.right) == "b" && grid.key(.left) == "a", "grid: left and right \(grid.text)")
        check(grid.key(.left) == "a" && grid.key(.up) == "a", "grid: stops at the start \(grid.text)")
        check(grid.key(.down) == "e" && grid.key(.up) == "a", "grid: up and down \(grid.text)")
        _ = grid.click("d")
        check(grid.key(.right) == "e", "grid: right goes on to the next row \(grid.text)")
        _ = grid.click("g")
        check(grid.key(.down) == "j", "grid: down to a shorter row \(grid.text)")
        check(grid.key(.down) == "j" && grid.key(.right) == "j", "grid: stops at the end \(grid.text)")
        check(grid.key(.up) == "f", "grid: up from the last row \(grid.text)")

        check(grid.key(.right, shift: true) == "fg", "grid: Shift extends \(grid.text)")
        check(grid.key(.down, shift: true) == "fghij", "grid: Shift extends by a row \(grid.text)")
        check(grid.key(.up, shift: true) == "f", "grid: Shift shrinks \(grid.text)")
        check(grid.key(.up, shift: true) == "bcdef", "grid: Shift extends backwards \(grid.text)")
        check(grid.key(.right) == "c", "grid: goes on from where the range ended \(grid.text)")
        check(grid.click("e", shift: true) == "cde", "grid: a click extends from there too \(grid.text)")

        grid.select("cfh")
        check(grid.key(.right) == "i", "grid: right from the last of several \(grid.text)")
        grid.select("cfh")
        check(grid.key(.left) == "b", "grid: left from the first of several \(grid.text)")
        grid.select("")
        check(grid.key(.up) == "j", "grid: up with nothing selected takes the last item \(grid.text)")
        _ = grid.click("c")
        grid.logic.clickBackground()
        grid.select("")
        check(grid.key(.down) == "a", "grid: starts over after deselecting \(grid.text)")

        var one = Grid(3, columns: 1)
        check(one.key(.down) == "a" && one.key(.down) == "b" && one.key(.up) == "a", "grid: one column \(one.text)")
        var none = Grid(0)
        for direction in GridSelection.Direction.allCases { check(none.key(direction) == "", "grid: empty folder") }
        // A pane that's being laid out can have no width yet.
        var noColumns = Grid(3, columns: 0)
        check(noColumns.key(.down) == "a" && noColumns.key(.down) == "b", "grid: no columns yet \(noColumns.text)")

        _ = grid.click("a")
        let moved = grid.logic.move(.down, columns: 4, in: grid.items, selected: grid.selected)
        check(moved?.current == Grid.url("e"), "grid: says what to scroll to")
    }

    await test("gallery double-click") { _ in
        var grid = Grid(10)
        _ = grid.click("b")
        var opened = grid.logic.doubleClick(selected: grid.selected)
        check(opened.items == [Grid.url("b")] && opened.clicked == Grid.url("b"), "grid: double-click opens one")

        // The first click of a double-click leaves only that item selected.
        grid.select("bcf")
        check(grid.click("c") == "c", "grid: click on one of several selects it")
        opened = grid.logic.doubleClick(selected: grid.selected)
        check(opened.items == Set("bcf".map(Grid.url)) && opened.clicked == Grid.url("c"), "grid: double-click on one of several opens all \(opened)")

        _ = grid.click("c"); _ = grid.click("c")
        opened = grid.logic.doubleClick(selected: grid.selected)
        check(opened.items == [Grid.url("c")], "grid: not what was selected earlier \(opened)")
        grid.select("bcf")
        _ = grid.click("c")
        grid.logic.clickBackground()
        opened = grid.logic.doubleClick(selected: [])
        check(opened.items.isEmpty && opened.clicked == nil, "grid: double-click on empty space opens nothing \(opened)")
    }
}
