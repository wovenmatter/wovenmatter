import SwiftUI
import WovenProtocol

/// Settings → Channels: what every channel shares: your name, profiles, the channel list.
/// The sign-ins channels use are linked from Profiles. New channels start from the sidebar. What channels may do through
/// Woven MCP lives in Settings → Woven MCP.
struct SettingsChannelsView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var backTitle = "Settings"
    let onBack: () -> Void
    var onOpenWovenMCP: () -> Void = {}
    var onOpenUpdates: () -> Void = {}
    var onOpenSection: (ChannelSettingsSection) -> Void = { _ in }

    private var channels: ChannelsStore { model.channels }

    var body: some View {
        SettingsPage(
            title: "Channels",
            detail: "Each channel runs on one of your machines, in a folder of its own.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            UpdatesStatusLink(updates: model.updates, onOpen: onOpenUpdates)
            if channels.isConnected { SettingsChannelsUserName(channels: channels) }
            SettingsSection {
                SettingsSummaryLink(title: "Woven MCP access", value: channels.toolsPaused ? "Off" : "On", action: onOpenWovenMCP)
            }
            // Profiles and channels are read from a machine that runs channels.
            if channels.isConnected {
                SettingsSection {
                    SettingsSummaryLink(title: ChannelSettingsSection.profiles.title, value: "Models, fallbacks, and pools") {
                        onOpenSection(.profiles)
                    }
                    SettingsSummaryLink(title: ChannelSettingsSection.channels.title,
                                        value: channels.channels.count == 1 ? "1 channel" : "\(channels.channels.count) channels") {
                        onOpenSection(.channels)
                    }
                }
            }
            if let error = channels.loadError { SettingsError(error) }
        }
        .task { await channels.refresh() }
    }
}
