import SwiftUI
import UniformTypeIdentifiers

struct QuickTerminalView: View {
    typealias Constants = QuickTerminalTabBarView.Constants

    /// Width of the line between the sidebar and the terminal.
    static let dividerWidth: CGFloat = 2

    let ghostty: Ghostty.App

    /// Not observed: the controller publishes many unrelated changes (surface tree,
    /// bell, ...) and `TerminalView` observes it itself. We only mirror `tabBarPosition`.
    let controller: QuickTerminalController
    @ObservedObject var tabManager: QuickTerminalTabManager

    /// Where the tab bar is shown relative to the terminal.
    @State private var tabBarPosition: QuickTerminalTabBarPosition

    /// The user's preferred sidebar width (`.left`). The effective width is
    /// clamped at layout time and may be smaller than this.
    @AppStorage(Constants.sidebarWidthKey, store: .ghostty)
    private var preferredSidebarWidth: Double = Constants.defaultSidebarWidth

    /// Horizontal drag offset of the sidebar resize handle while dragging. The
    /// sidebar is only resized when the drag ends, so the terminal reflows once.
    @State private var sidebarDragOffset: CGFloat?

    private var showsTabBar: Bool { tabManager.tabs.count > 1 }

    init(ghostty: Ghostty.App, controller: QuickTerminalController, tabManager: QuickTerminalTabManager) {
        self.ghostty = ghostty
        self.controller = controller
        self.tabManager = tabManager
        self._tabBarPosition = State(initialValue: controller.tabBarPosition)
    }

    var body: some View {
        GeometryReader { geo in
            content(sidebarWidth: clampedSidebarWidth(preferredSidebarWidth, containerWidth: geo.size.width))
                .overlay(alignment: .leading) {
                    if showsTabBar && tabBarPosition == .left {
                        sidebarResizeOverlay(containerWidth: geo.size.width)
                    }
                }
        }
        .onReceive(controller.$tabBarPosition) { tabBarPosition = $0 }
    }

    @ViewBuilder
    private func content(sidebarWidth: CGFloat) -> some View {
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
                    // Opaque so it stays visible with background-opacity < 1.
                    Rectangle()
                        .fill(Color(nsColor: .gray))
                        .frame(width: Self.dividerWidth)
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

    /// The resize handle over the sidebar divider, plus a guide line showing
    /// where the divider will land while dragging.
    private func sidebarResizeOverlay(containerWidth: CGFloat) -> some View {
        let width = clampedSidebarWidth(preferredSidebarWidth, containerWidth: containerWidth)
        let previewWidth = sidebarDragOffset.map {
            clampedSidebarWidth(width + $0, containerWidth: containerWidth)
        }
        let handleWidth: CGFloat = 8

        return ZStack(alignment: .leading) {
            if let previewWidth {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: 2)
                    .offset(x: previewWidth + Self.dividerWidth / 2 - 1)
                    .allowsHitTesting(false)
            }

            // Centered on the divider that follows the sidebar.
            QuickTerminalSidebarResizeHandle(
                onChanged: { sidebarDragOffset = $0 },
                onEnded: { offset in
                    sidebarDragOffset = nil
                    preferredSidebarWidth = clampedSidebarWidth(width + offset, containerWidth: containerWidth)
                },
                onReset: {
                    sidebarDragOffset = nil
                    preferredSidebarWidth = Constants.defaultSidebarWidth
                }
            )
            .frame(width: handleWidth)
            .offset(x: width + Self.dividerWidth / 2 - handleWidth / 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    /// Clamps a sidebar width to the min/max and to a fraction of the container.
    private func clampedSidebarWidth(_ width: CGFloat, containerWidth: CGFloat) -> CGFloat {
        let upper = min(Constants.maxSidebarWidth, containerWidth * Constants.maxSidebarFraction)
        return max(0, min(max(width, Constants.minSidebarWidth), upper))
    }
}

/// An AppKit drag handle for resizing the quick terminal sidebar. It handles
/// mouse events itself so that dragging it never moves the window, and shows
/// the resize cursor on hover and during the drag.
private struct QuickTerminalSidebarResizeHandle: NSViewRepresentable {
    /// Called with the horizontal offset from the drag start.
    let onChanged: (CGFloat) -> Void
    /// Called with the final horizontal offset when the drag ends.
    let onEnded: (CGFloat) -> Void
    /// Called on double-click.
    let onReset: () -> Void

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: HandleView, context: Context) {
        view.onChanged = onChanged
        view.onEnded = onEnded
        view.onReset = onReset
    }

    final class HandleView: NSView {
        var onChanged: ((CGFloat) -> Void)?
        var onEnded: ((CGFloat) -> Void)?
        var onReset: (() -> Void)?

        private var dragStartX: CGFloat?

        override var mouseDownCanMoveWindow: Bool { false }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                dragStartX = nil
                onReset?()
                return
            }

            dragStartX = event.locationInWindow.x
            NSCursor.resizeLeftRight.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragStartX else { return }
            // The cursor may leave our cursor rect while dragging.
            NSCursor.resizeLeftRight.set()
            onChanged?(event.locationInWindow.x - dragStartX)
        }

        override func mouseUp(with event: NSEvent) {
            guard let dragStartX else { return }
            self.dragStartX = nil
            onEnded?(event.locationInWindow.x - dragStartX)
            window?.invalidateCursorRects(for: self)
        }
    }
}
