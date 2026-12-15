import SwiftUI
import WovenProtocol

/// Settings → Channels: what every channel shares (your name, profiles, the channel list) and
/// the sign-ins they use. New channels start from the sidebar. What channels may do through
/// Woven MCP lives in Settings → Woven MCP.
struct SettingsBotsView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var backTitle = "Settings"
    let onBack: () -> Void
    var onOpenWovenMCP: () -> Void = {}
    var onOpenUpdates: () -> Void = {}
    var onOpenSection: (String, PiBotSettingsSection) -> Void = { _, _ in }
    var onOpenAccounts: (String) -> Void = { _ in }

    private var bots: BotsStore { model.bots }

    var body: some View {
        SettingsPage(
            title: "Channels",
            detail: "Each channel runs on one of your machines, in a folder of its own.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            UpdatesStatusLink(updates: model.updates, onOpen: onOpenUpdates)
            if bots.isConnected { SettingsBotsUserName(bots: bots) }
            SettingsSection {
                SettingsSummaryLink(title: "Woven MCP access", value: bots.toolsPaused ? "Off" : "On", action: onOpenWovenMCP)
            }
            SettingsSection {
                if let machineID = bots.settingsMachineID {
                    SettingsSummaryLink(title: PiBotSettingsSection.profiles.title, value: "Models, fallbacks, and thread titles") {
                        onOpenSection(machineID, .profiles)
                    }
                    SettingsSummaryLink(title: PiBotSettingsSection.bots.title,
                                        value: bots.bots.count == 1 ? "1 channel" : "\(bots.bots.count) channels") {
                        onOpenSection(machineID, .bots)
                    }
                }
                SettingsSummaryLink(title: "Subscriptions & API Keys", detail: "The sign-ins your channels use.") {
                    onOpenAccounts("global")
                }
            }
            if let error = bots.loadError { SettingsError(error) }
        }
        .task { await bots.refresh() }
    }
}
