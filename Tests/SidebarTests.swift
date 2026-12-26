import Foundation

func runSidebarTests() async {
    await test("favorites") { box in
        for name in ["one", "two"] { try box.folder(name) }
        try box.file("file")
        let sidebar = SidebarViewModel()
        @MainActor func names() -> [String] { sidebar.favorites.map(\.name) }
        let defaults = names()
        check(defaults.prefix(3) == ["Home", "Desktop", "Documents"], "favorites: defaults \(defaults)")

        sidebar.insertFavorite(url: box.url("one"), at: 1)
        sidebar.insertFavorite(url: box.url("two"), at: 99)
        sidebar.insertFavorite(url: box.url("one"), at: 0)
        sidebar.insertFavorite(url: box.url("file"), at: 0)
        check(names() == ["Home", "one"] + defaults.dropFirst() + ["two"], "favorites: folders added once, where they're dropped \(names())")

        // As a list reports it: the position is counted before the item is taken out.
        sidebar.moveFavorites(from: [1], to: 3)
        check(names().prefix(4) == ["Home", "Desktop", "one", "Documents"], "favorites: moved down \(names())")
        sidebar.moveFavorites(from: [sidebar.favorites.count - 1], to: 0)
        check(names().prefix(4) == ["two", "Home", "Desktop", "one"], "favorites: moved to the top \(names())")
        sidebar.moveFavorites(from: [0], to: sidebar.favorites.count)
        check(names().last == "two" && names().first == "Home", "favorites: moved to the end \(names())")
        sidebar.moveFavorites(from: [2], to: 2)
        sidebar.moveFavorites(from: [2], to: 3)
        check(names().prefix(3) == ["Home", "Desktop", "one"], "favorites: dropped where it was \(names())")
        check(names().count == defaults.count + 2, "favorites: none lost")

        let next = SidebarViewModel()
        check(next.favorites == sidebar.favorites, "favorites: order remembered \(next.favorites.map(\.name))")
        next.removeFavorite(next.favorites[2])
        check(!SidebarViewModel().favorites.contains { $0.name == "one" }, "favorites: removed for good")
    }
}
