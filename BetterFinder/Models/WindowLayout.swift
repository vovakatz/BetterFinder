import Foundation

/// Panel sizes, visibility, and widget choices for one browser window.
///
/// Each window owns its own instance, so resizing or toggling a panel in one window
/// leaves the others alone. Changes are saved, and a new window starts from the
/// layout saved last. Unlike `@AppStorage`, open windows don't follow later saves.
@Observable
final class WindowLayout {
    private enum Keys {
        static let showLeftSidebar = "showLeftSidebar"
        static let showRightPanel = "showRightPanel"
        static let showBottomPanel = "showBottomPanel"
        static let rightTopWidget = "rightTopWidgetRaw"
        static let rightBottomWidget = "rightBottomWidgetRaw"
        static let bottomPanelWidget = "bottomPanelWidgetRaw"
        static let leftSidebarWidth = "leftSidebarWidth"
        static let rightPanelWidth = "rightPanelWidth"
        static let rightPanelSplitFraction = "rightPanelSplitFraction"
        static let showsTwoPanes = "showsTwoPanes"
        static let paneSplitFraction = "paneSplitFraction"
        static let bottomPanelHeight = "bottomPanelHeight"
        static let columnWidths = "columnWidths"
        static let secondColumnWidths = "secondColumnWidths"
        static let followingTerminals = "followingTerminals"
    }

    var showLeftSidebar: Bool {
        didSet { UserDefaults.standard.set(showLeftSidebar, forKey: Keys.showLeftSidebar) }
    }

    var showRightPanel: Bool {
        didSet { UserDefaults.standard.set(showRightPanel, forKey: Keys.showRightPanel) }
    }

    var showBottomPanel: Bool {
        didSet { UserDefaults.standard.set(showBottomPanel, forKey: Keys.showBottomPanel) }
    }

    var rightTopWidget: WidgetType {
        didSet { UserDefaults.standard.set(rightTopWidget.rawValue, forKey: Keys.rightTopWidget) }
    }

    var rightBottomWidget: WidgetType {
        didSet { UserDefaults.standard.set(rightBottomWidget.rawValue, forKey: Keys.rightBottomWidget) }
    }

    var bottomPanelWidget: WidgetType {
        didSet { UserDefaults.standard.set(bottomPanelWidget.rawValue, forKey: Keys.bottomPanelWidget) }
    }

    var leftSidebarWidth: Double {
        didSet { UserDefaults.standard.set(leftSidebarWidth, forKey: Keys.leftSidebarWidth) }
    }

    var rightPanelWidth: Double {
        didSet { UserDefaults.standard.set(rightPanelWidth, forKey: Keys.rightPanelWidth) }
    }

    var rightPanelSplitFraction: Double {
        didSet { UserDefaults.standard.set(rightPanelSplitFraction, forKey: Keys.rightPanelSplitFraction) }
    }

    var showsTwoPanes: Bool {
        didSet { UserDefaults.standard.set(showsTwoPanes, forKey: Keys.showsTwoPanes) }
    }

    /// The first pane's share of the width.
    var paneSplitFraction: Double {
        didSet { UserDefaults.standard.set(paneSplitFraction, forKey: Keys.paneSplitFraction) }
    }

    /// Nil until the user has changed it. See `bottomPanelHeight(in:)`.
    var savedBottomPanelHeight: Double? {
        didSet { UserDefaults.standard.set(savedBottomPanelHeight, forKey: Keys.bottomPanelHeight) }
    }

    var columnWidths: ColumnWidths {
        didSet { Self.save(columnWidths, forKey: Keys.columnWidths) }
    }

    /// For the second pane.
    var secondColumnWidths: ColumnWidths {
        didSet { Self.save(secondColumnWidths, forKey: Keys.secondColumnWidths) }
    }

    enum TerminalPlace: String {
        case bottom, rightTop, rightBottom
    }

    /// The terminals with Auto Sync turned on.
    var followingTerminals: Set<TerminalPlace> {
        didSet { UserDefaults.standard.set(followingTerminals.map(\.rawValue), forKey: Keys.followingTerminals) }
    }

    /// Less than what's saved if the window is too small for that.
    func bottomPanelHeight(in available: CGFloat) -> CGFloat {
        let height = savedBottomPanelHeight ?? available * 0.3
        // Leaves room for some of the files.
        return max(50, min(height, available - 100))
    }

    private static func save(_ widths: ColumnWidths, forKey key: String) {
        UserDefaults.standard.set([widths.date, widths.size, widths.kind].map(Double.init), forKey: key)
    }

    private static func savedColumnWidths(forKey key: String) -> ColumnWidths {
        guard let widths = UserDefaults.standard.array(forKey: key) as? [Double], widths.count == 3,
              widths.allSatisfy({ $0 > 0 && $0 < 10_000 }) else { return ColumnWidths() }
        return ColumnWidths(date: widths[0], size: widths[1], kind: widths[2])
    }

    init() {
        let defaults = UserDefaults.standard

        func widget(_ key: String, default fallback: WidgetType) -> WidgetType {
            defaults.string(forKey: key).flatMap(WidgetType.init(rawValue:)) ?? fallback
        }

        showLeftSidebar = defaults.object(forKey: Keys.showLeftSidebar) as? Bool ?? true
        showRightPanel = defaults.object(forKey: Keys.showRightPanel) as? Bool ?? true
        showBottomPanel = defaults.object(forKey: Keys.showBottomPanel) as? Bool ?? false
        rightTopWidget = widget(Keys.rightTopWidget, default: .info)
        rightBottomWidget = widget(Keys.rightBottomWidget, default: .preview)
        bottomPanelWidget = widget(Keys.bottomPanelWidget, default: .terminal)
        leftSidebarWidth = defaults.object(forKey: Keys.leftSidebarWidth) as? Double ?? 180
        rightPanelWidth = defaults.object(forKey: Keys.rightPanelWidth) as? Double ?? 220
        rightPanelSplitFraction = defaults.object(forKey: Keys.rightPanelSplitFraction) as? Double ?? 0.5
        showsTwoPanes = defaults.bool(forKey: Keys.showsTwoPanes)
        paneSplitFraction = max(0.2, min(defaults.object(forKey: Keys.paneSplitFraction) as? Double ?? 0.5, 0.8))
        savedBottomPanelHeight = defaults.object(forKey: Keys.bottomPanelHeight) as? Double
        columnWidths = Self.savedColumnWidths(forKey: Keys.columnWidths)
        secondColumnWidths = Self.savedColumnWidths(forKey: Keys.secondColumnWidths)
        followingTerminals = Set((defaults.stringArray(forKey: Keys.followingTerminals) ?? []).compactMap(TerminalPlace.init))
    }
}
