import SwiftUI

struct QuickTerminalTabItemView: View {
    @ObservedObject var tab: QuickTerminalTab

    let isHighlighted: Bool
    let isGlassEnabled: Bool
    /// In the sidebar (`.left`) rows fill the sidebar width instead of
    /// enforcing the horizontal bar's minimum tab width.
    let position: QuickTerminalTabBarPosition
    /// The active Ghostty config, used to format the title (bell prefix etc.)
    /// via `QuickTerminalController.computeTitle` — the same rule the window
    /// title uses for regular terminals.
    let config: Ghostty.Config
    /// Passed in from the bar so we can reset hover state when the tab list
    /// changes — SwiftUI sometimes drops the `.onHover` exit when a tab
    /// shifts out from under the cursor during an insertion/removal, which
    /// leaves the previously-hovered tab's close button stuck visible.
    let tabsCount: Int
    let onSelect: () -> Void
    let onClose: () -> Void
    let shortcut: KeyboardShortcut?

    private var displayTitle: String {
        QuickTerminalController.computeTitle(title: tab.title, bell: tab.surfaceBell, config: config)
    }

    @State private var isHovering = false
    @State private var isHoveringCloseButton = false

    private var surfaceColor: NSColor {
        tab.backgroundColor.map { NSColor($0) } ?? .windowBackgroundColor
    }

    private var surfaceOpacity: Double {
        tab.backgroundOpacity
    }

    /// Color to blend the surface color toward when dimming or highlighting.
    private var contrastColor: NSColor {
        surfaceColor.isLightColor ? .black : .white
    }

    private func tinted(by fraction: CGFloat, opacity: Double = 1) -> Color {
        let blended = surfaceColor.blended(withFraction: fraction, of: contrastColor) ?? surfaceColor
        return Color(blended).opacity(opacity)
    }

    /// Extra opacity applied to inactive states when glass is enabled so the
    /// glass effect bleeds through behind the tab bar. Kept high enough that
    /// the tint isn't washed out by the glass — especially on light themes.
    private var inactiveGlassOpacity: Double { isGlassEnabled ? 0.85 : 1 }

    /// How far to blend the surface color toward the contrast color for
    /// inactive/hover states. Glass needs a heavier tint since the glass
    /// effect behind the tab dilutes the result.
    private var hoverTint: CGFloat { isGlassEnabled ? 0.30 : 0.20 }
    private var inactiveTint: CGFloat { isGlassEnabled ? 0.55 : 0.35 }

    private var backgroundColor: Color {
        if isHighlighted { return Color(surfaceColor).opacity(surfaceOpacity) }
        let opacity = surfaceOpacity * inactiveGlassOpacity
        if isHovering { return tinted(by: hoverTint, opacity: opacity) }
        return tinted(by: inactiveTint, opacity: opacity)
    }

    private var closeButtonBackgroundColor: Color {
        isHoveringCloseButton ? tinted(by: 0.45) : backgroundColor
    }

    private var primaryForeground: Color { Color(contrastColor) }
    private var secondaryForeground: Color { primaryForeground.opacity(0.6) }

    var body: some View {
        Group {
            switch position {
            case .top: renderBarTab()
            case .left: renderSidebarRow()
            }
        }
        .onHover { isHovering in
            self.isHovering = isHovering
        }
        .onChange(of: tabsCount) { _ in
            // SwiftUI sometimes drops the `.onHover` exit when a tab shifts
            // out from under the cursor during an insertion/removal, leaving
            // the close button stuck visible. Force a reset; if the cursor
            // really is over this tab the next mouse move will restore it.
            isHovering = false
            isHoveringCloseButton = false
        }
        .onTapGesture {
            DispatchQueue.main.async {
                onSelect()
            }
        }
    }

    @ViewBuilder private func renderBarTab() -> some View {
        HStack(spacing: Constants.horizontalSpacing) {
            renderLeadingSlot()
            renderTitle()
            renderColorIndicator()
            if let shortcut = shortcut {
                renderShortcut(shortcut)
            }
        }
        .padding(.horizontal, Constants.horizontalPadding)
        .frame(height: Constants.height)
        .frame(minWidth: position == .top ? Constants.minWidth : nil, maxWidth: .infinity)
        .background(
            Rectangle()
                .fill(backgroundColor)
                .onMiddleClick(perform: onClose)
        )
    }

    // MARK: Sidebar

    /// Fill of the selected sidebar row: white in light mode, a light wash in dark mode.
    private static let sidebarSelectionColor = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .white.withAlphaComponent(0.14)
            : .white
    })

    private var sidebarRowBackground: Color {
        if isHighlighted { return Self.sidebarSelectionColor }
        if isHovering { return Color.primary.opacity(0.06) }
        return Color.clear
    }

    /// The dot after the title: the status color wins over the user tab color.
    private var sidebarDotColor: Color? {
        tab.sidebarStatus?.color ?? tab.tabColor.displayColor.map { Color($0) }
    }

    /// A sidebar row styled like a macOS source list: a title with an optional
    /// status line, the shortcut on the trailing edge (replaced by the close
    /// button on hover) and a rounded pill for the selected/hovered row.
    @ViewBuilder private func renderSidebarRow() -> some View {
        HStack(spacing: Constants.horizontalSpacing) {
            VStack(alignment: .leading, spacing: Constants.sidebarLineSpacing) {
                HStack(spacing: Constants.sidebarDotSpacing) {
                    Text(displayTitle)
                        .font(.system(size: Constants.sidebarTitleFontSize))
                        .foregroundColor(Color(nsColor: .labelColor))
                        .lineLimit(Constants.titleLineLimit)
                        .truncationMode(.tail)
                    if let activity = tab.activity, activity.kind == .working {
                        QuickTerminalTabProgressView(progress: activity.percent, color: .accentColor)
                    } else if let color = sidebarDotColor {
                        Circle()
                            .fill(color)
                            .frame(width: Constants.sidebarDotSize, height: Constants.sidebarDotSize)
                    }
                }
                if let status = tab.sidebarStatus {
                    Text(status.text)
                        .font(.system(size: Constants.sidebarStatusFontSize))
                        .foregroundColor(status.color)
                        .lineLimit(Constants.titleLineLimit)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ZStack(alignment: .trailing) {
                if let shortcut = shortcut {
                    Text(shortcut.description)
                        .font(.system(size: Constants.sidebarTitleFontSize))
                        .foregroundColor(Color(nsColor: .secondaryLabelColor))
                        .opacity(isHovering ? 0 : 1)
                }
                renderSidebarCloseButton()
            }
        }
        .padding(.horizontal, Constants.sidebarRowPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: Constants.sidebarRowCornerRadius, style: .continuous)
                .fill(sidebarRowBackground)
                .shadow(color: .black.opacity(isHighlighted ? 0.12 : 0), radius: 1, y: 0.5)
                .onMiddleClick(perform: onClose)
        )
        .padding(.horizontal, Constants.sidebarRowInset)
        .padding(.vertical, Constants.sidebarRowVerticalInset)
        .contentShape(Rectangle())
        .help(tab.activity?.message ?? "")
    }

    @ViewBuilder private func renderSidebarCloseButton() -> some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: Constants.closeButtonFontSize, weight: .semibold))
                .foregroundColor(Color(nsColor: isHoveringCloseButton ? .labelColor : .secondaryLabelColor))
                .frame(width: Constants.sidebarCloseButtonSize, height: Constants.sidebarCloseButtonSize)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(isHoveringCloseButton ? 0.1 : 0))
                )
        }
        .buttonStyle(PlainButtonStyle())
        .onHover { isHoveringCloseButton in
            self.isHoveringCloseButton = isHoveringCloseButton
        }
        .help("Click to close this tab; Option-click to close all tabs except this one")
        .opacity(isHovering ? 1 : 0)
        .allowsHitTesting(isHovering)
    }

    /// The height of a sidebar row: taller when it shows a status line.
    static func sidebarRowHeight(for tab: QuickTerminalTab) -> CGFloat {
        tab.sidebarStatus == nil ? Constants.sidebarRowHeight : Constants.sidebarTwoLineRowHeight
    }

    @ViewBuilder private func renderCloseButton() -> some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: Constants.closeButtonFontSize))
                .foregroundColor(isHovering ? primaryForeground : secondaryForeground)
                .padding(Constants.closeButtonPadding)
        }
        .buttonStyle(PlainButtonStyle())
        .background(
            RoundedRectangle(cornerSize: Constants.closeButtonCornerRadius)
                .fill(closeButtonBackgroundColor)
        )
        .onHover { isHoveringCloseButton in
            self.isHoveringCloseButton = isHoveringCloseButton
        }
        .help("Click to close this tab; Option-click to close all tabs except this one")
    }

    /// The leading slot of a bar tab shows one thing at a time: the close
    /// button while the cursor is over the tab, and the activity indicator
    /// otherwise. The slot keeps its width so the title never shifts.
    @ViewBuilder private func renderLeadingSlot() -> some View {
        ZStack {
            if isHovering {
                renderCloseButton()
            } else if let activity = tab.activity {
                renderActivityIndicator(activity)
            }
        }
        .frame(width: Constants.leadingSlotSize, height: Constants.leadingSlotSize)
        .animation(.easeInOut(duration: 0.12), value: isHovering)
    }

    /// The indicator that tells you a tab is still working (or needs you, or
    /// finished) while you're reading another one.
    @ViewBuilder private func renderActivityIndicator(_ activity: QuickTerminalTab.Activity) -> some View {
        Group {
            switch activity.kind {
            case .working:
                QuickTerminalTabProgressView(
                    progress: activity.percent,
                    color: isHighlighted ? primaryForeground : secondaryForeground
                )
            case .blocked:
                // A blocked program is not progressing, so it must not look
                // like one: no spin, and a color that says "look at me".
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: Constants.activityIconSize))
                    .foregroundColor(.orange)
            case .done, .error:
                Circle()
                    .fill(tab.sidebarStatus?.color ?? secondaryForeground)
                    .frame(width: Constants.colorIndicatorSize, height: Constants.colorIndicatorSize)
            }
        }
        .help(Self.help(for: activity))
        .accessibilityLabel(Self.help(for: activity))
    }

    /// The tooltip for an activity indicator. The program's own description is
    /// untrusted text, so it is only ever appended as a label.
    private static func help(for activity: QuickTerminalTab.Activity) -> String {
        let label: String
        switch activity.kind {
        case .working:
            label = activity.percent.map { "Running - \($0)% complete" } ?? "Running"
        case .blocked:
            switch activity.blockReason {
            case .permission: label = "Waiting for your permission"
            case .question: label = "Waiting for your answer"
            case .auth: label = "Waiting for a credential"
            case .none: label = "Waiting for you"
            }
        case .done:
            label = "Done"
        case .error:
            label = "Failed"
        }
        return activity.message.isEmpty ? label : "\(label): \(activity.message)"
    }

    @ViewBuilder private func renderColorIndicator() -> some View {
        if let color = tab.tabColor.displayColor {
            Circle()
                .fill(Color(color))
                .frame(width: Constants.colorIndicatorSize, height: Constants.colorIndicatorSize)
        }
    }

    @ViewBuilder private func renderTitle() -> some View {
        Text(displayTitle)
            .foregroundColor(isHighlighted ? primaryForeground : secondaryForeground)
            .lineLimit(Constants.titleLineLimit)
            .truncationMode(.tail)
            .frame(minWidth: 0, maxWidth: .infinity)
    }

    @ViewBuilder private func renderShortcut(_ shortcut: KeyboardShortcut) -> some View {
        Text(shortcut.description)
            .font(.system(size: Constants.shortcutFontSize))
            .foregroundColor(isHighlighted ? primaryForeground : secondaryForeground)
            .opacity(0.7)
    }
}

extension QuickTerminalTabItemView {
    enum Constants {
        static let minWidth: CGFloat = 180
        static let height: CGFloat = 24
        static let horizontalSpacing: CGFloat = 4
        static let horizontalPadding: CGFloat = 8
        static let closeButtonPadding: CGFloat = 2
        static let closeButtonCornerRadius: CGSize = .init(width: 4, height: 4)
        static let closeButtonFontSize: CGFloat = 10
        static let shortcutFontSize: CGFloat = 11
        static let colorIndicatorSize: CGFloat = 6
        /// Wide enough for the close button (10pt glyph + 2pt padding each
        /// side) so swapping in the 10pt indicator does not move the title.
        static let leadingSlotSize: CGFloat = 14
        static let activityIconSize: CGFloat = 10
        static let titleLineLimit: Int = 1
        static let sidebarRowHeight: CGFloat = 30
        static let sidebarTwoLineRowHeight: CGFloat = 42
        static let sidebarRowInset: CGFloat = 6
        static let sidebarRowVerticalInset: CGFloat = 1
        static let sidebarRowPadding: CGFloat = 8
        static let sidebarRowCornerRadius: CGFloat = 9
        static let sidebarLineSpacing: CGFloat = 0
        static let sidebarTitleFontSize: CGFloat = 13
        static let sidebarStatusFontSize: CGFloat = 11
        static let sidebarDotSize: CGFloat = 8
        static let sidebarDotSpacing: CGFloat = 6
        static let sidebarCloseButtonSize: CGFloat = 16
    }
}

/// Pins a sidebar row to its height, tracking the tab's status line. The row
/// is hosted in an AppKit view that has no intrinsic height; it may still
/// collapse to 0 while being dragged elsewhere.
struct QuickTerminalSidebarRowHeight: ViewModifier {
    @ObservedObject var tab: QuickTerminalTab
    let isEnabled: Bool

    func body(content: Content) -> some View {
        let height: CGFloat? = isEnabled ? QuickTerminalTabItemView.sidebarRowHeight(for: tab) : nil
        content.frame(minHeight: isEnabled ? 0 : nil, idealHeight: height, maxHeight: height)
    }
}
