import SwiftUI

/// The iPhone's bottom bar: five evenly spaced icons with Home centred, on
/// the page itself, with no plate or divider. The selected icon sits
/// full-strength on a soft capsule; the others are quieter. Content scrolls
/// beneath it into a soft fade. It floats over the pages, so it can leave
/// with a push without moving them.
struct MobileTabBar: View {
    /// Limit the spread in landscape, sharing the available width on smaller phones.
    static let maximumWidth: CGFloat = 400
    static let capsule = CGSize(width: 58, height: 34)
    /// The capsule's centre, above the bottom edge of the screen.
    static let centreAboveBottom: CGFloat = 42
    /// Between the end of a page's content and the capsule's top.
    static let contentGap: CGFloat = 8
    /// The fade above the bar, over the end of the content.
    static let fade: CGFloat = 12

    /// The room a page leaves at its bottom, above the screen's own safe area.
    static func contentInset(bottomSafeArea: CGFloat) -> CGFloat {
        max(0, centreAboveBottom + capsule.height / 2 + contentGap - bottomSafeArea)
    }

    let selection: MobileModel.Tab
    /// The Inbox's unread threads, counted on its icon while there are any.
    var unread = 0
    let select: (MobileModel.Tab) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var highlight

    var body: some View {
        HStack(spacing: 0) {
            ForEach(MobileModel.Tab.allCases) { tab in
                MobileTabButton(tab: tab, selected: tab == selection, unread: tab == .inbox ? unread : 0,
                                highlight: highlight) {
                    if reduceMotion { select(tab) } else { withAnimation(.snappy(duration: 0.22)) { select(tab) } }
                }
            }
        }
        .frame(maxWidth: Self.maximumWidth)
        .padding(.horizontal, 12)
        .padding(.top, Self.contentGap - (Self.touchHeight - Self.capsule.height) / 2)
        .padding(.bottom, Self.centreAboveBottom - Self.touchHeight / 2)
        .frame(maxWidth: .infinity)
        .background { MobileBottomFade(height: Self.fade) }
        .ignoresSafeArea(edges: .bottom)
    }

    fileprivate static let touchHeight: CGFloat = 44
}

private struct MobileTabButton: View {
    @Environment(\.wovenTheme) private var theme
    let tab: MobileModel.Tab
    let selected: Bool
    let unread: Int
    let highlight: Namespace.ID
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LucideIcon(glyph: tab.glyph, size: 21)
                .foregroundStyle(selected ? WovenPalette.foreground : WovenPalette.mutedForeground)
                .overlay(alignment: .topTrailing) {
                    if unread > 0 { MobileUnreadCount(count: unread).offset(x: 10, y: -7) }
                }
                .frame(width: MobileTabBar.capsule.width, height: MobileTabBar.capsule.height)
                .background {
                    if selected {
                        Capsule(style: .continuous)
                            .fill(theme.palette.themeSoft)
                            .matchedGeometryEffect(id: "selected-tab", in: highlight)
                    }
                }
                .contentShape(.hoverEffect, Capsule(style: .continuous))
                .hoverEffect(.highlight)
                .frame(minWidth: 44, maxWidth: .infinity)
                .frame(height: MobileTabBar.touchHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .accessibilityValue(unread > 0 ? "\(unread) unread" : "")
        .accessibilityIdentifier("tab-\(tab.rawValue)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The Inbox's unread count, on its icon in the bar and its row in the rail.
struct MobileUnreadCount: View {
    let count: Int
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        // The page's own colour reads on the accent in every theme.
        Text(count > 99 ? "99+" : "\(count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .foregroundStyle(theme.palette.workspace)
            .padding(.horizontal, 5)
            .frame(minWidth: 17, minHeight: 17)
            .background(WovenPalette.primary, in: Capsule(style: .continuous))
            .accessibilityHidden(true)
    }
}

/// What sits behind the composer and the bar: the page colour, fading in over
/// the content above so it never ends at a hard edge. Solid under Reduce
/// Transparency.
struct MobileBottomFade: View {
    var fades = true
    var height: CGFloat = 28
    @Environment(\.wovenTheme) private var theme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let page = theme.palette.workspace
        let fades = fades && !reduceTransparency
        VStack(spacing: 0) {
            if fades {
                LinearGradient(colors: [page.opacity(0), page.opacity(0.85), page], startPoint: .top, endPoint: .bottom)
                    .frame(height: height)
            }
            page
        }
        .padding(.top, fades ? -height : 0)
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
    }
}

extension EnvironmentValues {
    /// The room at the bottom of a page for the bar floating over it; zero
    /// while it is hidden or on iPad.
    @Entry var mobileBarInset: CGFloat = 0
}

private struct MobileBarInset: ViewModifier {
    @Environment(\.mobileBarInset) private var inset

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: inset) }
    }
}

extension View {
    /// A page that keeps the bottom bar leaves room for it.
    func mobileBarInset() -> some View { modifier(MobileBarInset()) }
}
