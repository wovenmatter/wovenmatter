import SwiftUI

/// Settings → Bots → a bot: its name, what it remembers, and how it is set up.
struct SettingsBotView: View {
    @Bindable var bots: BotsStore
    let botID: String
    var reservesRailControlSpace = false
    let onBack: () -> Void
    let onOpenWovenMCP: () -> Void
    @State private var profiles: [PiBotProfile] = []
    @State private var environment: PiBotEnvironment?
    @State private var state: BotSettingsState

    init(bots: BotsStore, botID: String, reservesRailControlSpace: Bool = false, onBack: @escaping () -> Void,
         onOpenWovenMCP: @escaping () -> Void) {
        self.bots = bots; self.botID = botID
        self.reservesRailControlSpace = reservesRailControlSpace
        self.onBack = onBack; self.onOpenWovenMCP = onOpenWovenMCP
        _state = State(initialValue: BotSettingsState(bots: bots))
    }

    private var bot: PiBotSummary? { bots.bots.first { $0.id == botID } }

    var body: some View {
        SettingsPage(title: bot?.name ?? "Bot", reservesRailControlSpace: reservesRailControlSpace, backTitle: "Bots", onBack: onBack) {
            BotSettingsErrorNotice(state: state)
            if !bots.isConnected { SettingsEmpty("Bots are not connected.") }
            if let bot {
                detailsSection(bot).disabled(state.disabled)
                BotSettingsMemory(state: state, bot: bot).disabled(state.disabled)
                setupSection(bot).disabled(state.disabled)
            } else if bots.isConnected {
                SettingsEmpty(bots.hasLoadedBots ? "This bot was deleted." : "Loading…")
            }
        }
        .modifier(BotSettingsConfirmationPresenter(state: state))
        .task(id: "\(bots.isConnected):\(bots.settingsRevision)") {
            await state.load { profiles = try await bots.profiles() }
        }
        .task(id: "\(bots.isConnected):\(bots.environmentRevision)") {
            await state.load { environment = try await bots.environment(botID: botID) }
        }
    }

    @discardableResult
    private func act(_ work: @MainActor () async throws -> Void) async -> Bool {
        await state.run {
            try await work()
            await bots.refresh()
        }
    }

    // MARK: Details

    private func detailsSection(_ bot: PiBotSummary) -> some View {
        SettingsSection {
            SettingsRow(title: "Name") {
                BotSettingsNameField(label: "Name", value: bot.name) { name in
                    await act { try await bots.renameBot(id: bot.id, name: name) }
                }
            }
        }
    }

    private func setupSection(_ bot: PiBotSummary) -> some View {
        SettingsSection(title: "Setup") {
            SettingsRow(title: "Profile") {
                BotSettingsReferencePicker(selection: bot.defaultProfile ? "" : bot.profileId ?? "",
                    options: [.init("", defaultProfileLabel)] + profiles.filter { !$0.isDefault || !bot.defaultProfile && bot.profileId == $0.id }
                        .map { .init($0.id, $0.name) }, label: "Profile") { id in
                    Task { await act { try await bots.setProfile(botID: bot.id, profileID: id.isEmpty ? nil : id) } }
                }
            }
            SettingsDestinationRow(title: "Woven MCP", value: BotWovenToolsText.summary(bot.id, bots), action: onOpenWovenMCP)
            if bots.bots.count > 1 {
                if bot.canJoinTeam { teamRow(bot) }
                membersRow(bot)
                SettingsToggleRow(title: "Orchestrator", isOn: Binding(
                    get: { bot.orchestrator },
                    set: { on in Task { await act { try await bots.setOrchestrator(botID: on ? bot.id : nil) } } }
                ))
            }
            // Rebuild keeps the container's storage and carries over what the bot installed.
            SettingsRow(title: "Container", detail: environment?.stateText ?? "Checking…") {
                if environment?.state == .running {
                    Button("Stop") { Task { await act { try await bots.stopBot(id: bot.id) } } }
                }
                Button("Rebuild") { rebuild(bot) }
            }
            .buttonStyle(SettingsQuietButtonStyle())
        }
    }

    private var defaultProfileLabel: String {
        guard let name = profiles.first(where: \.isDefault)?.name, name != "Default" else { return "Default" }
        return "Default (\(name))"
    }

    private func teamRow(_ bot: PiBotSummary) -> some View {
        SettingsRow(title: "Reports to") {
            BotSettingsReferencePicker(selection: bot.managerId ?? "",
                options: [.init("", "No one")] + bot.teamLeads(in: bots.bots).map { .init($0.id, $0.name) },
                label: "Reports to") { id in
                Task { await act { try await bots.setTeam(botID: bot.id, managerID: id.isEmpty ? nil : id) } }
            }
        }
    }

    /// The bots that report to it; each one's own page changes that.
    @ViewBuilder private func membersRow(_ bot: PiBotSummary) -> some View {
        let members = bots.bots.filter { $0.managerId == bot.id }
        if !members.isEmpty {
            SettingsRow(title: "Team") {
                Text(members.map(\.name).formatted(.list(type: .and))).font(.settingsText).foregroundStyle(WovenPalette.mutedForeground)
            }
        }
    }

    private func rebuild(_ bot: PiBotSummary) {
        state.confirm("Rebuild \(bot.name) from a clean image?\n\nRunning work stops. Its files, home folder, and sign-ins stay, and the packages it installed are reinstalled.", action: "Rebuild", destructive: false) {
            Task { await act { try await bots.rebuildBot(id: bot.id) } }
        }
    }
}

/// Settings → Bots → Deleted bots.
struct SettingsBotsDeletedView: View {
    @Bindable var bots: BotsStore
    var reservesRailControlSpace = false
    let onBack: () -> Void
    @State private var deleted: [PiBotDeletedBot]?
    @State private var restoring: String?
    @State private var purging: String?
    @State private var state: BotSettingsState

    init(bots: BotsStore, reservesRailControlSpace: Bool = false, onBack: @escaping () -> Void) {
        self.bots = bots
        self.reservesRailControlSpace = reservesRailControlSpace
        self.onBack = onBack
        _state = State(initialValue: BotSettingsState(bots: bots))
    }

    var body: some View {
        SettingsPage(title: "Deleted bots", detail: "Restoring a bot brings back its chats, memory, and files.",
                     reservesRailControlSpace: reservesRailControlSpace, backTitle: "Bots", onBack: onBack) {
            BotSettingsErrorNotice(state: state)
            SettingsSection {
                if let deleted {
                    if deleted.isEmpty { SettingsEmpty("No deleted bots.") }
                    ForEach(deleted) { bot in
                        SettingsRow(title: bot.name, detail: "Deleted \(bot.deletedAt.formatted(date: .abbreviated, time: .omitted))") {
                            Button(restoring == bot.id ? "Restoring…" : "Restore") { restore(bot) }
                                .accessibilityLabel("Restore \(bot.name)")
                            Button(purging == bot.id ? "Deleting…" : "Delete permanently") { purge(bot) }
                                .accessibilityLabel("Delete \(bot.name) permanently")
                        }
                    }
                } else {
                    SettingsEmpty("Loading…")
                }
            }
            .buttonStyle(SettingsQuietButtonStyle())
            .disabled(state.disabled)
        }
        .modifier(BotSettingsConfirmationPresenter(state: state))
        .task(id: "\(bots.isConnected):\(bots.settingsRevision)") {
            await state.load { deleted = try await bots.deletedBots() }
        }
    }

    private func restore(_ bot: PiBotDeletedBot) {
        restoring = bot.id
        Task {
            defer { restoring = nil }
            await state.run {
                try await bots.restoreBot(id: bot.id)
                deleted = try await bots.deletedBots()
                await bots.refresh()
            }
        }
    }

    private func purge(_ bot: PiBotDeletedBot) {
        state.confirm("Delete \(bot.name) permanently?\n\nThis removes its conversations, threads, memory and notes, its settings, and its files and container.\n\nThis can't be undone.", action: "Delete permanently") {
            purging = bot.id
            Task {
                defer { purging = nil }
                await state.run {
                    let result = try await bots.purgeBot(id: bot.id)
                    if let error = result.environmentError {
                        state.error = "\(bot.name) was deleted permanently, but its files were not removed: \(error)"
                    }
                    deleted = try await bots.deletedBots()
                }
            }
        }
    }
}
