import SwiftUI
import WovenProtocol

/// Settings → Woven MCP → Bots: whether bots reach Woven MCP, the tools every bot may use, and a
/// row per bot that opens its own page. The groups are the ones sessions have; Computer Use is
/// off until it is turned on.
struct SettingsBotsMCPAccessSection: View {
    @Bindable var bots: BotsStore
    let onOpenBot: (String) -> Void
    var onOpenPermissions: () -> Void = MacAccessSetupModel.openSettings
    @State private var busy = false
    @State private var error: String?

    private var tools: BotsWovenTools { bots.wovenTools }

    var body: some View {
        SettingsSection(title: "Bots", detail: "Each bot gets its own key, so its calls are attributed to it.") {
            SettingsToggleRow(
                title: "Give bots Woven MCP",
                isOn: Binding(get: { !bots.toolsPaused }, set: { enabled in perform { try await bots.setToolsPaused(!enabled) } })
            )
            if !bots.toolsPaused {
                SettingsSummaryRow("Tools for every bot", value: BotWovenToolsText.count(tools.defaultGroups)) {
                    WovenToolGroupToggles(enabled: tools.defaultGroups, computerUse: BotWovenToolsText.computerUse(bots),
                                          onOpenPermissions: onOpenPermissions) { group, enabled in
                        let groups = BotWovenToolsText.groups(tools.defaultGroups, group, enabled)
                        perform { try await bots.setDefaultToolGroups(groups) }
                    }
                }
                ForEach(bots.bots) { bot in
                    SettingsSummaryLink(title: bot.name, value: BotWovenToolsText.summary(bot.id, bots),
                                        tone: bots.mayUseWovenTools(bot.id) ? nil : .warning) { onOpenBot(bot.id) }
                }
            }
            if let error { SettingsError(error) }
        }
        .disabled(busy)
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

/// Settings → Woven MCP → a bot: its key, revoked and reinstated here, and the tools it may use,
/// the ones for every bot or its own.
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
    private var tools: BotsWovenTools { bots.wovenTools }
    private var allowed: Bool { bots.mayUseWovenTools(botID) }
    /// Its own set; nil while it follows the tools for every bot.
    private var ownGroups: Set<ToolGroup>? { tools.botGroups[botID] }

    var body: some View {
        SettingsPage(
            title: bot?.name ?? "Bot",
            detail: "What this bot may use through Woven MCP.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            if bot == nil {
                SettingsEmpty(bots.hasLoadedBots ? "This bot was deleted." : "Loading…")
            } else if bots.toolsPaused {
                SettingsSection { SettingsNote("Bots get no Woven MCP while Give bots Woven MCP is off in Settings → Woven MCP.") }
            } else {
                content
            }
        }
        .task { await bots.refresh() }
        .confirmationDialog("Revoke \(bot?.name ?? "this bot")'s Woven MCP key?", isPresented: $confirmsRevoke,
                            titleVisibility: .visible) {
            Button("Revoke", role: .destructive) { perform { try await bots.setMayUseWovenTools(botID: botID, false) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its calls stop at once. Reinstate it here to give it a new key.")
        }
    }

    private var content: some View {
        SettingsSection {
            SettingsRow(title: "Woven MCP key", detail: allowed ? "Its calls are attributed to it." : "Its calls are refused.") {
                if allowed {
                    Button("Revoke") { confirmsRevoke = true }
                        .buttonStyle(SettingsQuietButtonStyle())
                } else {
                    SettingsStatus("Revoked", tone: .warning)
                    Button("Reinstate") { perform { try await bots.setMayUseWovenTools(botID: botID, true) } }
                        .buttonStyle(SettingsQuietButtonStyle())
                }
            }
            if allowed {
                SettingsToggleRow(
                    title: "Use the tools for every bot",
                    detail: ownGroups == nil ? BotWovenToolsText.count(tools.defaultGroups) : "This bot has its own tools.",
                    isOn: Binding(get: { ownGroups == nil }, set: { same in
                        let groups = same ? nil : tools.defaultGroups
                        perform { try await bots.setToolGroups(botID: botID, groups) }
                    })
                )
                if let ownGroups {
                    SettingsSummaryRow("Tools", value: BotWovenToolsText.count(ownGroups), initiallyExpanded: true) {
                        WovenToolGroupToggles(enabled: ownGroups, computerUse: BotWovenToolsText.computerUse(bots),
                                              onOpenPermissions: onOpenPermissions) { group, enabled in
                            let groups = BotWovenToolsText.groups(ownGroups, group, enabled)
                            perform { try await bots.setToolGroups(botID: botID, groups) }
                        }
                    }
                }
            }
            if let error { SettingsError(error) }
        }
        .disabled(busy)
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
        guard let own = bots.wovenTools.botGroups[botID] else { return "Same as every bot" }
        return "Own tools · " + count(own)
    }

    /// Bots use the computer of the machine they run on: this Mac's permissions apply only when
    /// they run here.
    static func computerUse(_ bots: BotsStore) -> String? {
        guard let host = bots.hostMachine, !host.isThisMachine else { return nil }
        return "Allows bots to see and control the desktop and apps of \(host.name)."
    }

    static func groups(_ groups: Set<ToolGroup>, _ group: ToolGroup, _ enabled: Bool) -> Set<ToolGroup> {
        var groups = groups
        if enabled { groups.insert(group) } else { groups.remove(group) }
        return groups
    }
}
