import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Custom UTType for quick terminal tab drag and drop operations.
    /// This prevents tab UUIDs from being pasted into the terminal when
    /// a tab is accidentally dropped onto the terminal surface.
    static let quickTerminalTab = UTType(exportedAs: "com.mitchellh.ghostty.quickterminal.tab")
}

/// Where the quick terminal tab bar is placed relative to the terminal.
enum QuickTerminalTabBarPosition: String {
    /// A horizontal bar above the terminal.
    case top
    /// A vertical sidebar left of the terminal.
    case left
}

struct QuickTerminalTabBarView: View {
    @ObservedObject var ghostty: Ghostty.App
    @ObservedObject var tabManager: QuickTerminalTabManager
    var position: QuickTerminalTabBarPosition = .top

    @State private var isHoveringNewTabButton = false

    /// Whether the glass effect is enabled in the config
    private var isGlassEnabled: Bool {
        ghostty.config.backgroundBlur.isGlassStyle
    }

    private var configuredSurfaceColor: NSColor {
        NSColor(ghostty.config.backgroundColor)
    }

    private var configuredContrastColor: NSColor {
        configuredSurfaceColor.isLightColor ? .black : .white
    }

    private func configuredTinted(by fraction: CGFloat) -> Color {
        let blended = configuredSurfaceColor.blended(withFraction: fraction, of: configuredContrastColor) ?? configuredSurfaceColor
        return Color(blended).opacity(ghostty.config.backgroundOpacity)
    }

    private var tabBarBackgroundColor: Color {
        // When glass is enabled, leave the bar clear so the active tab composites
        // directly onto the same glass layer as the terminal surface — any wash
        // here would make the active tab look denser than the surface below it.
        //
        // Without glass, paint a very subtle themed wash so drag gaps (and the
        // bar's footprint generally) read as "empty slot in the bar" instead of
        // "hole through the window".
        guard !isGlassEnabled else { return Color.clear }
        return configuredTinted(by: 0.10)
    }

    private var newTabButtonBackgroundColor: Color {
        if isGlassEnabled {
            if isHoveringNewTabButton {
                Color.white.opacity(0.25)
            } else {
                Color.white.opacity(0.1)
            }
        } else {
            if isHoveringNewTabButton {
                configuredTinted(by: 0.15)
            } else {
                ghostty.config.backgroundColor.opacity(ghostty.config.backgroundOpacity)
            }
        }
    }

    var body: some View {
        switch position {
        case .top:
            HStack(spacing: 0) {
                renderTabBar()
                renderAddNewTabButton()
            }
            .frame(height: Constants.height)
            .background(tabBarBackgroundColor)
        case .left:
            VStack(spacing: 0) {
                renderTabBar()
                renderAddNewTabButton()
            }
            .background(QuickTerminalSidebarBackground())
        }
    }

    @ViewBuilder private func renderTabBar() -> some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(position == .left ? .vertical : .horizontal, showsIndicators: false) {
                    tabStackLayout {
                        ForEach(Array(tabManager.tabs.enumerated()), id: \.element.id) { index, tab in
                            renderDraggableTab(tab, at: index)
                        }
                    }
                    .padding(.vertical, position == .left ? Constants.sidebarVerticalPadding : 0)
                    .frame(
                        minWidth: position == .top ? geometry.size.width : nil,
                        maxWidth: position == .left ? geometry.size.width : nil,
                        minHeight: position == .left ? geometry.size.height : nil,
                        alignment: position == .left ? .top : .center
                    )
                    .animation(.easeInOut(duration: 0.2), value: tabManager.dropTargetIndex)
                    // Transparent underlay covering the whole scroll content.
                    // Its only job is to be a drop destination across the bar
                    // so NSScrollView's built-in autoscroll engages even when
                    // the cursor is over a gap or past the last tab.
                    .background(TabBarDropTarget(tabManager: tabManager))
                }
                .onAppear {
                    // `.onChange` only fires on *changes*, but on restoration the
                    // active tab is already set before this view appears — so we
                    // need to scroll it into view explicitly on first layout.
                    // The async delay lets the ScrollView lay out its content first.
                    guard let tabId = tabManager.currentTab?.id else { return }
                    DispatchQueue.main.async {
                        proxy.scrollTo(tabId, anchor: .center)
                    }
                }
                .onChange(of: tabManager.currentTab?.id) { newTabId in
                    if let tabId = newTabId {
                        withAnimation {
                            proxy.scrollTo(tabId, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private var tabStackLayout: AnyLayout {
        switch position {
        case .top: AnyLayout(HStackLayout(spacing: 0))
        case .left: AnyLayout(VStackLayout(spacing: 0))
        }
    }

    @ViewBuilder private func renderDraggableTab(_ tab: QuickTerminalTab, at index: Int) -> some View {
        let isDraggedTab = tabManager.draggedTab?.id == tab.id
        let sourceIndex = tabManager.draggedTab.flatMap { drag in
            tabManager.tabs.firstIndex(where: { $0.id == drag.id })
        }
        let dropTargetIsAtSource = tabManager.dropTargetIndex == nil ||
            tabManager.dropTargetIndex == sourceIndex

        // Placeholder before this tab (when dragging from right)
        if let dropIndex = tabManager.dropTargetIndex,
           let source = sourceIndex,
           dropIndex == index && source > index && !isDraggedTab {
            renderDropPlaceholder()
        }

        // The tab itself (collapsed when being dragged elsewhere)
        if isDraggedTab {
            renderTabItem(tab, index: index)
                .id(tab.id)
                .opacity(0)
                .frame(
                    width: position == .top && !dropTargetIsAtSource ? 0 : nil,
                    height: position == .left && !dropTargetIsAtSource ? 0 : nil
                )
        } else {
            renderTabItem(tab, index: index)
                .id(tab.id)
        }

        // Placeholder after this tab (when dragging from left)
        if let dropIndex = tabManager.dropTargetIndex,
           let source = sourceIndex,
           dropIndex == index && source < index && !isDraggedTab {
            renderDropPlaceholder()
        }
    }

    @ViewBuilder private func renderDropPlaceholder() -> some View {
        switch position {
        case .top:
            Rectangle()
                .fill(Color.clear)
                .frame(
                    width: tabManager.draggedTabWidth ?? Constants.dropPlaceholderWidth,
                    height: Constants.height
                )
        case .left:
            Rectangle()
                .fill(Color.clear)
                .frame(height: tabManager.draggedTabHeight ?? QuickTerminalTabItemView.Constants.sidebarRowHeight)
        }
    }

    @ViewBuilder private func renderAddNewTabButton() -> some View {
        switch position {
        case .top: renderBarAddNewTabButton()
        case .left: renderSidebarAddNewTabButton()
        }
    }

    @ViewBuilder private func renderSidebarAddNewTabButton() -> some View {
        Button {
            tabManager.addNewTab()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: Constants.sidebarAddNewTabButtonFontSize))
                .foregroundColor(Color(nsColor: isHoveringNewTabButton ? .labelColor : .secondaryLabelColor))
                .padding(.horizontal, QuickTerminalTabItemView.Constants.sidebarRowInset + QuickTerminalTabItemView.Constants.sidebarRowPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: QuickTerminalTabItemView.Constants.sidebarRowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            isHoveringNewTabButton = isHovering
        }
        .help("Create a new Tab")
    }

    @ViewBuilder private func renderBarAddNewTabButton() -> some View {
        Button {
            tabManager.addNewTab()
        } label: {
            Image(systemName: "plus")
                .foregroundColor(Color(NSColor.secondaryLabelColor))
                .padding(.horizontal, Constants.addNewTabButtonHorizontalPadding)
                .frame(width: position == .top ? Constants.height : nil, height: Constants.height)
                .frame(maxWidth: position == .left ? .infinity : nil)
                .background(
                    Rectangle()
                        .fill(newTabButtonBackgroundColor)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            isHoveringNewTabButton = isHovering
        }
        .help("Create a new Tab")
    }

    @ViewBuilder private func renderTabItem(_ tab: QuickTerminalTab, index: Int) -> some View {
        // Look up the keyboard shortcut for goto_tab:N (1-indexed)
        let tabNumber = index + 1
        let shortcut = tabNumber <= 9 ? tabManager.config?.keyboardShortcut(for: "goto_tab:\(tabNumber)") : nil

        DraggableTabView(
            content: QuickTerminalTabItemView(
                tab: tab,
                isHighlighted: tabManager.currentTab?.id == tab.id,
                isGlassEnabled: isGlassEnabled,
                position: position,
                config: ghostty.config,
                tabsCount: tabManager.tabs.count,
                onSelect: { tabManager.selectTab(tab) },
                onClose: {
                    if NSEvent.modifierFlags.contains(.option) {
                        tabManager.closeAllTabs(except: tab)
                    } else {
                        tabManager.closeTab(tab)
                    }
                },
                shortcut: shortcut
            )
            .modifier(QuickTerminalTabContextMenu(
                tab: tab,
                tabManager: tabManager,
                onChangeTitle: {
                    // Steer the controller's title pipeline at this specific
                    // tab without changing the active selection, then reuse
                    // the base controller's prompt sheet. The controller's
                    // `windowDidEndSheet` clears `tabBeingRenamed` when the
                    // sheet closes (whether confirmed or canceled).
                    tabManager.tabBeingRenamed = tab
                    tabManager.controller?.promptTabTitle()
                }
            )),
            tab: tab,
            tabManager: tabManager,
            position: position
        )
        .frame(maxWidth: .infinity)
        // In the sidebar the stack proposes no height; pin rows to the item
        // height (and let them collapse to 0 while being dragged elsewhere).
        .modifier(QuickTerminalSidebarRowHeight(tab: tab, isEnabled: position == .left))

        if position == .top {
            Divider()
                .background(Color(NSColor.separatorColor))
        }
    }
}

extension QuickTerminalTabBarView {
    enum Constants {
        static let height: CGFloat = 24
        static let addNewTabButtonHorizontalPadding: CGFloat = 8
        static let addNewTabButtonSize: CGFloat = 50
        static let dropPlaceholderWidth: CGFloat = QuickTerminalTabItemView.Constants.minWidth
        static let sidebarVerticalPadding: CGFloat = 6
        static let sidebarAddNewTabButtonFontSize: CGFloat = 13
        static let defaultSidebarWidth: CGFloat = 200
        static let minSidebarWidth: CGFloat = 120
        static let maxSidebarWidth: CGFloat = 400
        /// The sidebar never takes more than this fraction of the container width.
        static let maxSidebarFraction: CGFloat = 0.4
        /// UserDefaults key for the user's preferred sidebar width.
        static let sidebarWidthKey = "QuickTerminalSidebarWidth"
    }
}

/// The native sidebar material behind the `.left` tab bar. Blends behind the
/// window so it stays legible (blurred) with a translucent terminal background.
private struct QuickTerminalSidebarBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Context Menu

/// A view modifier that adds an AppKit-based context menu to a view.
/// This allows us to use custom views like the color palette in the menu.
private struct QuickTerminalTabContextMenu: ViewModifier {
    let tab: QuickTerminalTab
    let tabManager: QuickTerminalTabManager
    let onChangeTitle: () -> Void

    func body(content: Content) -> some View {
        content.overlay {
            QuickTerminalTabContextMenuHelper(
                tab: tab,
                tabManager: tabManager,
                onChangeTitle: onChangeTitle
            )
        }
    }
}

/// NSViewRepresentable that handles right-click to show custom NSMenu
private struct QuickTerminalTabContextMenuHelper: NSViewRepresentable {
    let tab: QuickTerminalTab
    let tabManager: QuickTerminalTabManager
    let onChangeTitle: () -> Void

    func makeNSView(context: Context) -> QuickTerminalTabContextMenuView {
        let view = QuickTerminalTabContextMenuView()
        view.tab = tab
        view.tabManager = tabManager
        view.onChangeTitle = onChangeTitle
        return view
    }

    func updateNSView(_ nsView: QuickTerminalTabContextMenuView, context: Context) {
        nsView.tab = tab
        nsView.tabManager = tabManager
        nsView.onChangeTitle = onChangeTitle
    }
}

/// Custom NSView that shows context menu on right-click
private class QuickTerminalTabContextMenuView: NSView {
    var tab: QuickTerminalTab?
    var tabManager: QuickTerminalTabManager?
    var onChangeTitle: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only intercept right-clicks for the context menu.
        // Let all other clicks pass through to SwiftUI.
        if NSEvent.pressedMouseButtons & 0x2 != 0 {
            return super.hitTest(point)
        }
        return nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let tab = tab, let tabManager = tabManager else { return nil }
        return buildMenu(for: tab, tabManager: tabManager)
    }

    private func buildMenu(for tab: QuickTerminalTab, tabManager: QuickTerminalTabManager) -> NSMenu {
        let menu = NSMenu()

        // Close Tab
        let closeItem = NSMenuItem(title: "Close Tab", action: #selector(closeTab), keyEquivalent: "")
        closeItem.target = self
        closeItem.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        menu.addItem(closeItem)

        // Close Other Tabs
        let closeOthersItem = NSMenuItem(title: "Close Other Tabs", action: #selector(closeOtherTabs), keyEquivalent: "")
        closeOthersItem.target = self
        closeOthersItem.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        menu.addItem(closeOthersItem)

        // Close Tabs to the Right
        let closeRightItem = NSMenuItem(title: "Close Tabs to the Right", action: #selector(closeTabsToTheRight), keyEquivalent: "")
        closeRightItem.target = self
        closeRightItem.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        // Disable if this is the last tab
        if let tabIndex = tabManager.tabs.firstIndex(where: { $0.id == tab.id }) {
            closeRightItem.isEnabled = tabIndex < tabManager.tabs.count - 1
        }
        menu.addItem(closeRightItem)

        menu.addItem(NSMenuItem.separator())

        // Move Tab to New Window
        let moveToNewWindowItem = NSMenuItem(title: "Move Tab to New Window", action: #selector(moveTabToNewWindow), keyEquivalent: "")
        moveToNewWindowItem.target = self
        if #available(macOS 26.0, *) {
            moveToNewWindowItem.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        } else {
            moveToNewWindowItem.image = NSImage(systemSymbolName: "rectangle", accessibilityDescription: nil)
        }
        menu.addItem(moveToNewWindowItem)

        menu.addItem(NSMenuItem.separator())

        // Change Title...
        let changeTitleItem = NSMenuItem(title: "Change Title...", action: #selector(changeTitle), keyEquivalent: "")
        changeTitleItem.target = self
        changeTitleItem.image = NSImage(systemSymbolName: "pencil.line", accessibilityDescription: nil)
        menu.addItem(changeTitleItem)

        // Tab Color with palette
        let colorPaletteItem = NSMenuItem()
        colorPaletteItem.view = makeTabColorPaletteView(
            selectedColor: tab.tabColor
        ) { [weak tab] color in
            tab?.tabColor = color
            menu.cancelTracking()
        }
        menu.addItem(colorPaletteItem)

        return menu
    }

    @objc private func closeTab() {
        guard let tab = tab else { return }
        tabManager?.closeTab(tab)
    }

    @objc private func closeOtherTabs() {
        guard let tab = tab else { return }
        tabManager?.closeAllTabs(except: tab)
    }

    @objc private func closeTabsToTheRight() {
        guard let tab = tab else { return }
        tabManager?.closeTabsToTheRight(of: tab)
    }

    @objc private func moveTabToNewWindow() {
        guard let tab = tab else { return }
        tabManager?.moveTabToNewWindow(tab)
    }

    @objc private func changeTitle() {
        onChangeTitle?()
    }

    private func makeTabColorPaletteView(
        selectedColor: TerminalTabColor,
        selectionHandler: @escaping (TerminalTabColor) -> Void
    ) -> NSView {
        // Shift left to better align with icon-bearing menu items.
        // TabColorMenuView has 12px built-in leading padding; we reduce it slightly.
        let wrappedView = TabColorMenuView(
            selectedColor: selectedColor,
            onSelect: selectionHandler
        ).padding(.leading, -4)

        let hostingView = NSHostingView(rootView: wrappedView)
        hostingView.frame.size = hostingView.intrinsicContentSize
        return hostingView
    }
}

