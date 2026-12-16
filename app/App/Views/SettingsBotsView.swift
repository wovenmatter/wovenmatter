import SwiftUI
import WovenProtocol

/// Settings → Channels: what every channel shares: your name, profiles, the channel list.
/// The sign-ins channels use are linked from Profiles. New channels start from the sidebar. What channels may do through
/// Woven MCP lives in Settings → Woven MCP.
struct SettingsBotsView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var backTitle = "Settings"
    let onBack: () -> Void
    var onOpenWovenMCP: () -> Void = {}
    var onOpenUpdates: () -> Void = {}
    var onOpenSection: (PiBotSettingsSection) -> Void = { _ in }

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
            // Profiles and channels are read from a machine that runs channels.
            if bots.isConnected {
                SettingsSection {
                    SettingsSummaryLink(title: PiBotSettingsSection.profiles.title, value: "Models, fallbacks, and pools") {
                        onOpenSection(.profiles)
                    }
                    SettingsSummaryLink(title: PiBotSettingsSection.bots.title,
                                        value: bots.bots.count == 1 ? "1 channel" : "\(bots.bots.count) channels") {
                        onOpenSection(.bots)
                    }
                }
            }
            if let error = bots.loadError { SettingsError(error) }
        }
        .task { await bots.refresh() }
    }
}
