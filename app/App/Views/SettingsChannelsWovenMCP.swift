import SwiftUI
import WovenProtocol

/// Settings → Woven MCP → Channels: one switch for every channel, the tools every channel may use, and a row
/// per channel that opens its own page. The groups are the ones sessions have; Computer Use is off
/// until it is turned on. Everything stays editable while the switch is off and applies once it
/// is on again; nothing is editable until the setting has been read.
struct SettingsChannelsMCPAccessSection: View {
    @Bindable var channels: ChannelsStore
    let onOpenChannel: (String) -> Void
    var onOpenPermissions: () -> Void = MacAccessSetupModel.openSettings
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        SettingsSection(title: "Channels", detail: "Each channel's calls are marked as its own.") {
            SettingsToggleRow(
                title: "Give channels Woven MCP",
                detail: channels.toolsPaused ? "Channels get no Woven MCP tools. What is set below applies when this is on again." : nil,
                isOn: Binding(get: { !channels.toolsPaused }, set: { enabled in perform { try await channels.setToolsPaused(!enabled) } })
            )
            let defaults = channels.wovenTools?.defaultGroups ?? ToolGroup.standard
            SettingsSummaryRow("Tools for every channel", value: ChannelWovenToolsText.count(defaults)) {
                WovenToolGroupToggles(enabled: defaults, computerUse: ChannelWovenToolsText.computerUse(channels),
                                      onOpenPermissions: onOpenPermissions) { group, enabled in
                    let groups = ChannelWovenToolsText.groups(defaults, group, enabled)
                    perform { try await channels.setDefaultToolGroups(groups) }
                }
            }
            ForEach(channels.channels) { channel in
                SettingsSummaryLink(title: channel.name, value: ChannelWovenToolsText.summary(channel.id, channels),
                                    tone: channels.mayUseWovenTools(channel.id) ? nil : .warning) { onOpenChannel(channel.id) }
            }
            if let error { SettingsError(error) }
        }
        .disabled(busy || channels.wovenTools == nil)
        .task { await channels.refresh() }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            do { try await work() } catch { self.error = error.localizedDescription }
        }
    }
}

/// Settings → Woven MCP → a channel: its access, revoked and reinstated here, and the tools it may
/// use, the ones for every channel or its own.
struct SettingsChannelWovenMCPView: View {
    @Bindable var channels: ChannelsStore
    let channelID: String
    var reservesRailControlSpace = false
    var backTitle = "Woven MCP"
    let onBack: () -> Void
    var onOpenPermissions: () -> Void = MacAccessSetupModel.openSettings
    @State private var busy = false
    @State private var error: String?
    @State private var confirmsRevoke = false

    private var channel: ChannelSummary? { channels.channels.first { $0.id == channelID } }
    private var allowed: Bool { channels.mayUseWovenTools(channelID) }
    private var defaults: Set<ToolGroup> { channels.wovenTools?.defaultGroups ?? ToolGroup.standard }
    /// Its own set; nil while it follows the tools for every channel.
    private var ownGroups: Set<ToolGroup>? { channels.wovenTools?.channelGroups[channelID] }

    var body: some View {
        SettingsPage(
            title: channel?.name ?? "Channel",
            detail: "What this channel may use through Woven MCP.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            if channel == nil {
                SettingsEmpty(channels.hasLoadedChannels ? "This channel was deleted." : "Loading…")
            } else {
                content
            }
        }
        .task { await channels.refresh() }
        .confirmationDialog("Revoke \(channel?.name ?? "this channel")'s Woven MCP access?", isPresented: $confirmsRevoke,
                            titleVisibility: .visible) {
            Button("Revoke", role: .destructive) { perform { try await channels.setMayUseWovenTools(channelID: channelID, false) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its Woven MCP calls are refused from now on. Reinstate it here to give it back.")
        }
    }

    private var content: some View {
        SettingsSection {
            if channels.toolsPaused {
                SettingsNote("Give channels Woven MCP is off in Settings → MCP → Woven MCP. What is set here applies when it is on again.")
            }
            SettingsRow(title: "Woven MCP access", detail: allowed ? nil : "Its calls are refused.") {
                if allowed {
                    Button("Revoke") { confirmsRevoke = true }
                        .buttonStyle(SettingsQuietButtonStyle())
                } else {
                    SettingsStatus("Revoked", tone: .warning)
                    Button("Reinstate") { perform { try await channels.setMayUseWovenTools(channelID: channelID, true) } }
                        .buttonStyle(SettingsQuietButtonStyle())
                }
            }
            SettingsToggleRow(
                title: "Use the tools for every channel",
                detail: ownGroups == nil ? ChannelWovenToolsText.count(defaults) : "This channel has its own tools.",
                isOn: Binding(get: { ownGroups == nil }, set: { same in
                    let groups = same ? nil : defaults
                    perform { try await channels.setToolGroups(channelID: channelID, groups) }
                })
            )
            if let ownGroups {
                SettingsSummaryRow("Tools", value: ChannelWovenToolsText.count(ownGroups), initiallyExpanded: true) {
                    WovenToolGroupToggles(enabled: ownGroups, computerUse: ChannelWovenToolsText.computerUse(channels, channelID: channelID),
                                          onOpenPermissions: onOpenPermissions) { group, enabled in
                        let groups = ChannelWovenToolsText.groups(ownGroups, group, enabled)
                        perform { try await channels.setToolGroups(channelID: channelID, groups) }
                    }
                }
            }
            if let error { SettingsError(error) }
        }
        .disabled(busy || channels.wovenTools == nil)
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            do { try await work() } catch { self.error = error.localizedDescription }
        }
    }
}

/// How Settings names the channels' Woven tools.
@MainActor
enum ChannelWovenToolsText {
    static func count(_ groups: Set<ToolGroup>) -> String {
        "\(ToolGroup.allCases.filter(groups.contains).count) of \(ToolGroup.allCases.count) on"
    }

    /// A channel's row: revoked, its own tools, or the tools for every channel.
    static func summary(_ channelID: String, _ channels: ChannelsStore) -> String {
        guard channels.mayUseWovenTools(channelID) else { return "Revoked" }
        guard let own = channels.wovenTools?.channelGroups[channelID] else { return "Same as every channel" }
        return "Own tools · " + count(own)
    }

    /// Computer Use runs in the Woven Matter app on the machine a channel runs on: this Mac's
    /// permissions apply only to channels here, and a Linux machine has no app to run it.
    /// Browser Use reaches the person's window from any machine.
    static func computerUse(_ channels: ChannelsStore, channelID: String? = nil) -> String? {
        let machineIDs = channelID.map { channels.machineID(of: $0).map { [$0] } ?? [] } ?? channels.channelMachines
        let others = machineIDs.compactMap(channels.machine).filter { !$0.isThisMachine }
        guard !others.isEmpty else { return nil }
        return others.map { machine in
            switch machine.platform {
            case .mac:
                "Allows channels to see and control the desktop and apps of \(machine.name), while Woven Matter is open there."
            case .linux, .iPhone, .iPad:
                "Needs channels on a Mac. Computer Use runs in the Woven Matter app, which \(machine.name) does not have."
            }
        }.joined(separator: " ")
    }

    static func groups(_ groups: Set<ToolGroup>, _ group: ToolGroup, _ enabled: Bool) -> Set<ToolGroup> {
        var groups = groups
        if enabled { groups.insert(group) } else { groups.remove(group) }
        return groups
    }
}
