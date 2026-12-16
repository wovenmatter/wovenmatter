import SwiftUI
import WovenProtocol

/// Settings → Woven MCP → Bots: one switch for every bot, the tools every bot may use, and a row
/// per bot that opens its own page. The groups are the ones sessions have; Computer Use is off
/// until it is turned on. Everything stays editable while the switch is off and applies once it
/// is on again; nothing is editable until the setting has been read.
struct SettingsBotsMCPAccessSection: View {
    @Bindable var bots: BotsStore
    let onOpenBot: (String) -> Void
    var onOpenPermissions: () -> Void = MacAccessSetupModel.openSettings
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        SettingsSection(title: "Channels", detail: "Each channel's calls are marked as its own.") {
            SettingsToggleRow(
                title: "Give channels Woven MCP",
                detail: bots.toolsPaused ? "Channels get no Woven MCP tools. What is set below applies when this is on again." : nil,
                isOn: Binding(get: { !bots.toolsPaused }, set: { enabled in perform { try await bots.setToolsPaused(!enabled) } })
            )
            let defaults = bots.wovenTools?.defaultGroups ?? ToolGroup.standard
            SettingsSummaryRow("Tools for every channel", value: BotWovenToolsText.count(defaults)) {
                WovenToolGroupToggles(enabled: defaults, computerUse: BotWovenToolsText.computerUse(bots),
                                      onOpenPermissions: onOpenPermissions) { group, enabled in
                    let groups = BotWovenToolsText.groups(defaults, group, enabled)
                    perform { try await bots.setDefaultToolGroups(groups) }
                }
            }
            ForEach(bots.bots) { bot in
                SettingsSummaryLink(title: bot.name, value: BotWovenToolsText.summary(bot.id, bots),
                                    tone: bots.mayUseWovenTools(bot.id) ? nil : .warning) { onOpenBot(bot.id) }
            }
            if let error { SettingsError(error) }
        }
        .disabled(busy || bots.wovenTools == nil)
        .task { await bots.refresh() }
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

/// Settings → Woven MCP → a bot: its access, revoked and reinstated here, and the tools it may
/// use, the ones for every bot or its own.
struct SettingsBotWovenMCPView: View {
    @Bindable var bots: BotsStore
    let botID: String
    var reservesRailControlSpace = false
    var backTitle = "Woven MCP"
    let onBack: () -> Void
    var onOpenPermissions: () -> Void = MacAccessSetupModel.openSettings
    @State private var busy = false
    @State private var error: String?
    @State private var confirmsRevoke = false

    private var bot: PiBotSummary? { bots.bots.first { $0.id == botID } }
    private var allowed: Bool { bots.mayUseWovenTools(botID) }
    private var defaults: Set<ToolGroup> { bots.wovenTools?.defaultGroups ?? ToolGroup.standard }
    /// Its own set; nil while it follows the tools for every bot.
    private var ownGroups: Set<ToolGroup>? { bots.wovenTools?.botGroups[botID] }

    var body: some View {
        SettingsPage(
            title: bot?.name ?? "Channel",
            detail: "What this channel may use through Woven MCP.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            if bot == nil {
                SettingsEmpty(bots.hasLoadedBots ? "This channel was deleted." : "Loading…")
            } else {
                content
            }
        }
        .task { await bots.refresh() }
        .confirmationDialog("Revoke \(bot?.name ?? "this channel")'s Woven MCP access?", isPresented: $confirmsRevoke,
                            titleVisibility: .visible) {
            Button("Revoke", role: .destructive) { perform { try await bots.setMayUseWovenTools(botID: botID, false) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its Woven MCP calls are refused from now on. Reinstate it here to give it back.")
        }
    }

    private var content: some View {
        SettingsSection {
            if bots.toolsPaused {
                SettingsNote("Give channels Woven MCP is off in Settings → MCP → Woven MCP. What is set here applies when it is on again.")
            }
            SettingsRow(title: "Woven MCP access", detail: allowed ? nil : "Its calls are refused.") {
                if allowed {
                    Button("Revoke") { confirmsRevoke = true }
                        .buttonStyle(SettingsQuietButtonStyle())
                } else {
                    SettingsStatus("Revoked", tone: .warning)
                    Button("Reinstate") { perform { try await bots.setMayUseWovenTools(botID: botID, true) } }
                        .buttonStyle(SettingsQuietButtonStyle())
                }
            }
            SettingsToggleRow(
                title: "Use the tools for every channel",
                detail: ownGroups == nil ? BotWovenToolsText.count(defaults) : "This channel has its own tools.",
                isOn: Binding(get: { ownGroups == nil }, set: { same in
                    let groups = same ? nil : defaults
                    perform { try await bots.setToolGroups(botID: botID, groups) }
                })
            )
            if let ownGroups {
                SettingsSummaryRow("Tools", value: BotWovenToolsText.count(ownGroups), initiallyExpanded: true) {
                    WovenToolGroupToggles(enabled: ownGroups, computerUse: BotWovenToolsText.computerUse(bots, botID: botID),
                                          onOpenPermissions: onOpenPermissions) { group, enabled in
                        let groups = BotWovenToolsText.groups(ownGroups, group, enabled)
                        perform { try await bots.setToolGroups(botID: botID, groups) }
                    }
                }
            }
            if let error { SettingsError(error) }
        }
        .disabled(busy || bots.wovenTools == nil)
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

/// How Settings names the bots' Woven tools.
@MainActor
enum BotWovenToolsText {
    static func count(_ groups: Set<ToolGroup>) -> String {
        "\(ToolGroup.allCases.filter(groups.contains).count) of \(ToolGroup.allCases.count) on"
    }

    /// A bot's row: revoked, its own tools, or the tools for every bot.
    static func summary(_ botID: String, _ bots: BotsStore) -> String {
        guard bots.mayUseWovenTools(botID) else { return "Revoked" }
        guard let own = bots.wovenTools?.botGroups[botID] else { return "Same as every channel" }
        return "Own tools · " + count(own)
    }

    /// Computer Use runs in the Woven Matter app on the machine a channel runs on: this Mac's
    /// permissions apply only to channels here, and a Linux machine has no app to run it.
    /// Browser Use reaches the person's window from any machine.
    static func computerUse(_ bots: BotsStore, botID: String? = nil) -> String? {
        let machineIDs = botID.map { bots.machineID(of: $0).map { [$0] } ?? [] } ?? bots.channelMachines
        let others = machineIDs.compactMap(bots.machine).filter { !$0.isThisMachine }
        guard !others.isEmpty else { return nil }
        return others.map { machine in
            switch machine.platform {
            case .mac:
                "Allows channels to see and control the desktop and apps of \(machine.name), while Woven Matter is open there."
            case .linux:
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
