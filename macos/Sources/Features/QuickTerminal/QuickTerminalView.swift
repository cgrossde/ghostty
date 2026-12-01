import SwiftUI
import UniformTypeIdentifiers

struct QuickTerminalView: View {
    // TEMP: replaced by config in next step
    static let defaultTabBarPosition: QuickTerminalTabBarPosition = .left

    let ghostty: Ghostty.App

    var controller: QuickTerminalController
    @ObservedObject var tabManager: QuickTerminalTabManager

    /// Where the tab bar is shown relative to the terminal.
    var tabBarPosition: QuickTerminalTabBarPosition = Self.defaultTabBarPosition

    /// Width of the tab bar when it is shown as a sidebar (`.left`).
    var sidebarWidth: CGFloat = QuickTerminalTabBarView.Constants.defaultSidebarWidth

    private var showsTabBar: Bool { tabManager.tabs.count > 1 }

    var body: some View {
        let layout = tabBarPosition == .left
            ? AnyLayout(HStackLayout(spacing: 0))
            : AnyLayout(VStackLayout(spacing: 0))

        layout {
            if showsTabBar {
                switch tabBarPosition {
                case .top:
                    QuickTerminalTabBarView(ghostty: ghostty, tabManager: tabManager, position: .top)
                case .left:
                    QuickTerminalTabBarView(ghostty: ghostty, tabManager: tabManager, position: .left)
                        .frame(width: sidebarWidth)
                    Divider()
                }
            }
            TerminalView(
                ghostty: ghostty,
                viewModel: controller,
                delegate: controller,
            )
            .onDrop(of: [.quickTerminalTab], isTargeted: nil) { _ in
                // Tab dropped on terminal surface - move to new window
                if let tab = tabManager.draggedTab {
                    tabManager.moveTabToNewWindow(tab)
                    return true
                }
                return false
            }
        }
        // Show/hide the bar in a single layout pass so the terminal is
        // resized once instead of animating through intermediate sizes.
        .animation(nil, value: showsTabBar)
    }
}
