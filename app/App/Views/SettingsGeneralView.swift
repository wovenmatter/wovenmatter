import AppKit
import SwiftUI

struct SettingsGeneralView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var onBack: () -> Void
    var onOpenCodex: () -> Void = {}
    var onOpenUpdates: () -> Void = {}
    private var updates: UpdatesStore { model.updates }

    @AppStorage(WovenTheme.storageKey) private var storedTheme = WovenTheme.green.rawValue
    @AppStorage(SidebarStyle.storageKey) private var storedSidebarStyle = SidebarStyle.defaultStyle.rawValue

    private var themeBinding: Binding<WovenTheme> {
        Binding(
            get: { WovenTheme(rawValue: storedTheme) ?? .green },
            set: { storedTheme = $0.rawValue }
        )
    }

    private var sidebarStyleBinding: Binding<SidebarStyle> {
        Binding(
            get: {
                SidebarStyle(rawValue: storedSidebarStyle)
                    ?? .defaultStyle
            },
            set: { storedSidebarStyle = $0.rawValue }
        )
    }

    var body: some View {
        SettingsPage(
            title: "General",
            reservesRailControlSpace: reservesRailControlSpace,
            onBack: onBack
        ) {
            versionSection
            appearanceSection
            SettingsConversationTitlesSection(model: model, onOpenCodex: onOpenCodex)
        }
        .onChange(of: storedTheme) { _, _ in
            model.settings.persistMacSurfaceProfileFromUserDefaults()
        }
        .onChange(of: storedSidebarStyle) { _, _ in
            model.settings.persistMacSurfaceProfileFromUserDefaults()
        }
    }

    private var appearanceSection: some View {
        SettingsSection(title: "Appearance") {
            ThemePicker(selection: themeBinding)
                .frame(width: 300)
                .frame(maxWidth: .infinity, alignment: .trailing)
            SettingsRow(title: "Sidebar layout", detail: sidebarStyleBinding.wrappedValue.detail) {
                WovenSegmentedSelector(options: SidebarStyle.allCases, selection: sidebarStyleBinding) { style in
                    style.title.replacingOccurrences(of: " Sidebar", with: "")
                }
                .frame(width: 300)
            }
        }
    }

    /// The first row: this Mac's Woven Matter version. The whole row opens Settings → Updates,
    /// where this Mac and every other machine are updated.
    private var versionSection: some View {
        SettingsSection {
            SettingsDestinationRow(
                title: Self.isDevelopmentBuild ? "Woven Matter development build" : "Woven Matter \(Self.appVersion)",
                detail: "Open Updates to update this Mac, your other machines, and their harnesses.",
                status: updates.running ? "Updating…" : updates.availableCount > 0 ? "Update available" : nil,
                statusTone: updates.running ? .neutral : .warning,
                icon: { LucideIcon(glyph: .rocket, size: 15) },
                action: onOpenUpdates
            )
        }
        .task { updates.loadIfNeeded() }
    }

    private static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    #if DEBUG
    private static let isDevelopmentBuild = true
    #else
    private static let isDevelopmentBuild = false
    #endif
}

/// Align each light palette with its dark counterpart. Preview the actual rail,
/// workspace and accent even when the window has the opposite appearance.
private struct ThemePicker: View {
    @Binding var selection: WovenTheme

    var body: some View {
        VStack(spacing: 10) {
            row(.light)
            row(.dark)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Theme")
    }

    private func row(_ scheme: ColorScheme) -> some View {
        HStack(spacing: 9) {
            ForEach(WovenTheme.allCases.filter { $0.colorScheme == scheme }) { theme in
                let selected = selection == theme
                Button {
                    selection = theme
                } label: {
                    VStack(spacing: 4) {
                        preview(theme.palette, selected: selected)
                        Text(theme.title)
                            .font(.settingsSecondary.weight(selected ? .semibold : .regular))
                            .foregroundStyle(WovenPalette.foreground)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(theme.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func preview(_ palette: WovenPalette, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 0) {
            palette.railReducedFill.frame(width: 25)
            VStack(alignment: .leading, spacing: 4) {
                Capsule().fill(palette.themeAccent).frame(width: 23, height: 3)
                Capsule().fill(palette.themeAccent.opacity(0.35)).frame(width: 38, height: 3)
                Capsule().fill(palette.themeAccent.opacity(0.35)).frame(width: 30, height: 3)
            }
            .padding(.leading, 8)
            Spacer(minLength: 0)
        }
        .frame(height: 44)
        .background(palette.workspace)
        .clipShape(shape)
        .overlay { shape.strokeBorder(selected ? WovenPalette.primary : WovenPalette.foreground.opacity(0.18),
                                      lineWidth: selected ? 2 : 1) }
        .overlay(alignment: .topTrailing) {
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 16, height: 16)
                    .background(WovenPalette.primaryFill, in: Circle())
                    .overlay { Circle().stroke(.white, lineWidth: 1) }
                    .padding(5)
            }
        }
    }
}

/// Conversation titles use the Codex account on this Mac, so the section shows that
/// account and links to the Codex page, where it signs in.
private struct SettingsConversationTitlesSection: View {
    @Bindable var model: ApplicationModel
    let onOpenCodex: () -> Void

    private var store: SettingsStore { model.settings }
    private var settings: ConversationTitleGenerationSettings { store.titleGenerationSettings }
    private var codex: AgentSignInStatus? { model.thisMachineID.flatMap { model.machines.signInStatus(.codex, on: $0) } }
    private var signedIn: Bool { codex?.hasCredentials == true }
    private var checking: Bool { model.thisMachineID.map { model.machines.isCheckingSignIn(.codex, on: $0) } ?? false }

    private var accountValue: String {
        if signedIn { return codex?.accounts.first?.name ?? "Signed in" }
        if codex == nil || checking { return "Checking…" }
        return codex?.state == .notInstalled ? "Codex isn't installed" : "Not signed in"
    }

    var body: some View {
        SettingsSection(title: "Conversation titles", detail: "Names new chats from their first message using your Codex account on this Mac. Otherwise a chat is named with the message’s first words.") {
            SettingsToggleRow(
                title: "Generate titles",
                detail: settings.isEnabled ? store.titleGenerationStatus : nil,
                isOn: Binding(get: { settings.isEnabled }, set: { store.setTitleGenerationEnabled($0) })
            )
            SettingsSummaryLink(title: "Codex account", value: accountValue,
                                tone: codex == nil ? nil : signedIn ? .good : .warning, action: onOpenCodex)
            if settings.isEnabled {
                if signedIn {
                    SettingsRow(title: "Model") {
                        SettingsPicker(
                            "Title model",
                            selection: Binding(get: { settings.model }, set: { store.setTitleGenerationModel($0) }),
                            options: options(store.titleGenerationCapabilities?.models, selected: settings.model)
                        ) { $0 }
                    }
                    SettingsRow(title: "Thinking level") {
                        SettingsPicker(
                            "Title thinking level",
                            selection: Binding(get: { settings.thinking }, set: { store.setTitleGenerationThinking($0) }),
                            options: options(store.titleGenerationCapabilities?.thinkingLevels, selected: settings.thinking)
                        ) { $0.capitalized }
                    }
                    Button(store.isRefreshingTitleGenerationCapabilities ? "Checking…" : "Refresh options") {
                        store.refreshTitleGenerationCapabilities()
                    }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .disabled(store.isRefreshingTitleGenerationCapabilities)
                } else {
                    SettingsNote("Sign in to Codex to choose a model and thinking level.")
                }
            }
        }
        .task {
            if store.titleGenerationCapabilities == nil { store.refreshTitleGenerationCapabilities() }
            guard let thisMachineID = model.thisMachineID else { return }
            await model.machines.refreshSignIn(.codex, on: thisMachineID)
        }
    }

    private func options(_ available: [String]?, selected: String) -> [String] {
        let available = available ?? []
        return available.contains(selected) ? available : [selected] + available
    }
}
