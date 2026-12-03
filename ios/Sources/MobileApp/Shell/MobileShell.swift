import SwiftUI
import UIKit

/// The app's frame: Home, Bots and Inbox, each with its own navigation stack
/// and state, switched by the bottom bar on iPhone and a leading rail on iPad.
/// A chat, a bot's page or an artifact takes the whole screen, with the bar
/// gone. Settings opens over them.
struct MobileShell: View {
    @Bindable var model: MobileModel
    @Environment(\.wovenTheme) private var theme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keyboardVisible = false
    /// The screen's bottom safe area without the keyboard: where the bar sits.
    @State private var bottomInset: CGFloat = 0

    private var showsBar: Bool { sizeClass != .regular && !keyboardVisible && !model.barHidden }

    var body: some View {
        HStack(spacing: 0) {
            if sizeClass == .regular {
                MobileRail(model: model)
            }
            tabs
                .overlay(alignment: .bottom) {
                    // The bar floats over the pages; the pages that keep it leave
                    // room for it, so it comes and goes without moving them.
                    if showsBar {
                        MobileTabBar(selection: model.tab, unread: InboxContent.unreadCount(model: model),
                                     select: model.select)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: showsBar)
        }
        .background(theme.palette.workspace.ignoresSafeArea())
        .background(MobileKeyboardDismissal())
        .overlay(alignment: .top) { MobileDictationFeedback() }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { inset in
            if !keyboardVisible { bottomInset = inset }
        }
        .environment(\.mobileBarInset, showsBar ? MobileTabBar.contentInset(bottomSafeArea: bottomInset) : 0)
        .environment(\.workspaceApplicationModel, model.app)
        .environment(\.openWorkspaceConversation, { model.open(sessionID: $0) })
        .sheet(isPresented: $model.settingsPresented) {
            SettingsRoot(model: model).sheetTheme(theme)
        }
        // Dictation inserts into the composer it started in, so it ends when that page leaves.
        .onChange(of: model.tab) { _, _ in MobileDictation.shared.stop() }
        .onChange(of: model.paths[model.tab]?.last) { _, _ in MobileDictation.shared.stop() }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
    }

    /// Every tab stays alive, so each keeps its stack, scroll position and
    /// drafts while another is showing.
    private var tabs: some View {
        ZStack {
            ForEach(MobileModel.Tab.allCases) { tab in
                let selected = model.tab == tab
                NavigationStack(path: path(tab)) {
                    root(tab)
                        .toolbar(.hidden, for: .navigationBar)
                        .mobilePageSurface()
                        .mobileBarInset()
                        .navigationDestination(for: MobileRoute.self) { route in
                            MobileRoutePage(model: model, route: route)
                        }
                }
                .opacity(selected ? 1 : 0)
                .allowsHitTesting(selected)
                .accessibilityHidden(!selected)
                // Nothing animates in a tab that is out of sight.
                .environment(\.conversationAnimationsPaused, !selected)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func path(_ tab: MobileModel.Tab) -> Binding<[MobileRoute]> {
        Binding(get: { model.paths[tab] ?? [] }, set: { model.paths[tab] = $0 })
    }

    @ViewBuilder
    private func root(_ tab: MobileModel.Tab) -> some View {
        switch tab {
        case .home: HomeTab(model: model)
        case .bots: BotsTab(model: model)
        case .inbox: InboxTab(model: model)
        }
    }
}

/// The iPad's leading rail: the same three destinations, Settings at the bottom.
private struct MobileRail: View {
    @Bindable var model: MobileModel
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Woven Matter")
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.top, 20)
                .padding(.bottom, 16)
            ForEach(MobileModel.Tab.allCases) { tab in
                MobileRailRow(glyph: tab.glyph, title: tab.title, selected: model.tab == tab,
                              unread: tab == .inbox ? InboxContent.unreadCount(model: model) : 0) { model.select(tab) }
                    .accessibilityIdentifier("tab-\(tab.rawValue)")
            }
            Spacer(minLength: 0)
            MobileRailRow(glyph: .settings, title: "Settings", selected: false) { model.openSettings() }
                .accessibilityIdentifier("open-settings")
                .padding(.bottom, 12)
        }
        .padding(.horizontal, 12)
        .frame(width: WovenMetrics.railWidth)
        .background((theme == .dark ? theme.palette.railFill : theme.palette.themeWhisper).ignoresSafeArea())
    }
}

private struct MobileRailRow: View {
    @Environment(\.wovenTheme) private var theme
    let glyph: LucideGlyph
    let title: String
    let selected: Bool
    /// The Inbox's unread threads, counted at the row's trailing edge.
    var unread = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                LucideIcon(glyph: glyph, size: 20).frame(width: 24)
                Text(title).font(.body.weight(selected ? .semibold : .regular))
                Spacer(minLength: 0)
                if unread > 0 { MobileUnreadCount(count: unread) }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(selected ? theme.palette.themeSoft : .clear,
                        in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .foregroundStyle(selected ? WovenPalette.foreground : WovenPalette.mutedForeground)
        .accessibilityLabel(title)
        .accessibilityValue(unread > 0 ? "\(unread) unread" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
