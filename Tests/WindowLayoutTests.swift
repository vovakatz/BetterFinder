import Foundation

func runWindowLayoutTests() async {
    let defaults = UserDefaults.standard

    await test("new windows start from the last layout") { _ in
        let first = WindowLayout()
        check(!first.showsTwoPanes && first.paneSplitFraction == 0.5 && first.savedBottomPanelHeight == nil, "layout: one pane at first")
        check(first.columnWidths == ColumnWidths() && first.secondColumnWidths == ColumnWidths(), "layout: default columns")
        check(first.followingTerminals.isEmpty, "layout: no Auto Sync at first")

        first.showsTwoPanes = true
        first.paneSplitFraction = 0.35
        first.savedBottomPanelHeight = 212
        first.columnWidths = ColumnWidths(date: 111, size: 66, kind: 133)
        first.secondColumnWidths.kind = 99
        first.followingTerminals = [.bottom, .rightTop]

        let second = WindowLayout()
        check(second.showsTwoPanes && second.paneSplitFraction == 0.35, "layout: two panes and their divider")
        check(second.savedBottomPanelHeight == 212, "layout: bottom panel's height")
        check(second.columnWidths == ColumnWidths(date: 111, size: 66, kind: 133), "layout: columns \(second.columnWidths)")
        check(second.secondColumnWidths == ColumnWidths(date: 150, size: 80, kind: 99), "layout: the second pane's own columns \(second.secondColumnWidths)")
        check(second.followingTerminals == [.bottom, .rightTop], "layout: Auto Sync, for each terminal")

        second.showsTwoPanes = false
        second.followingTerminals = []
        check(first.showsTwoPanes && first.followingTerminals.count == 2, "layout: open windows keep their own")
        check(!WindowLayout().showsTwoPanes && WindowLayout().followingTerminals.isEmpty, "layout: turning things off is saved too")
    }

    await test("saved sizes that don't make sense") { _ in
        for (key, value) in [("columnWidths", [1, 2] as Any), ("paneSplitFraction", 7.0), ("bottomPanelHeight", -5.0), ("followingTerminals", ["nonsense", "bottom"])] {
            defaults.set(value, forKey: key)
        }
        let layout = WindowLayout()
        check(layout.columnWidths == ColumnWidths(), "layout: bad columns ignored \(layout.columnWidths)")
        check(layout.paneSplitFraction == 0.8, "layout: divider stays on screen \(layout.paneSplitFraction)")
        check(layout.bottomPanelHeight(in: 600) == 50, "layout: bottom panel stays visible \(layout.bottomPanelHeight(in: 600))")
        check(layout.followingTerminals == [.bottom], "layout: unknown terminal ignored")
        defaults.set([-10.0, .infinity, 5.0], forKey: "columnWidths")
        check(WindowLayout().columnWidths == ColumnWidths(), "layout: impossible columns ignored \(WindowLayout().columnWidths)")
    }

    await test("bottom panel height") { _ in
        let layout = WindowLayout()
        layout.savedBottomPanelHeight = nil
        check(layout.bottomPanelHeight(in: 600) == 180, "bottom panel: a share of the window at first")
        layout.savedBottomPanelHeight = 400
        check(layout.bottomPanelHeight(in: 600) == 400, "bottom panel: as it was left")
        check(layout.bottomPanelHeight(in: 300) == 200, "bottom panel: leaves room for the files in a small window \(layout.bottomPanelHeight(in: 300))")
        check(layout.savedBottomPanelHeight == 400 && layout.bottomPanelHeight(in: 0) >= 0, "bottom panel: comes back in a bigger one")
        layout.savedBottomPanelHeight = nil
        check(WindowLayout().savedBottomPanelHeight == nil, "bottom panel: reset")
    }

    await test("column widths in a narrow pane") { _ in
        let widths = ColumnWidths(date: 150, size: 80, kind: 120)
        check(widths.fitting(1000) == widths && widths.fitting(0) == widths, "columns: as set if there's room")
        let narrow = widths.fitting(365)
        check(narrow.date == 75 && narrow.size == 40 && narrow.kind == 60, "columns: shrink together \(narrow)")
        check(widths.fitting(100).date == 0, "columns: never negative")
    }
}
