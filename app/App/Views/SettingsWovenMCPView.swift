import SwiftUI

/// Tools for every agent, in one place: defaults for new chats, connected apps, channels, and
/// access for agents outside Woven Matter. Each agent page can override the defaults.
struct SettingsWovenMCPView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var backTitle = "Settings"
    var onBack: () -> Void
    var onOpenPermissions: () -> Void = MacAccessSetupModel.openSettings
    /// Opens a channel's own Woven MCP page.
    var onOpenChannel: (String) -> Void = { _ in }

    var body: some View {
        SettingsPage(
            title: "Woven MCP",
            detail: "Tools that agents can use inside Woven Matter.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            WorkspaceToolDefaultsCard(tools: model.agentTools, onOpenPermissions: onOpenPermissions)
            if model.channels.hasChannels {
                SettingsChannelsMCPAccessSection(channels: model.channels, onOpenChannel: onOpenChannel, onOpenPermissions: onOpenPermissions)
            }
            SettingsMCPAccessSection(settings: model.settings)
        }
    }
}
