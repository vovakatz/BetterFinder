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
    }
}
