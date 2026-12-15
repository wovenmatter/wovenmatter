import SwiftUI

struct BotSettingsBots: View {
    let state: BotSettingsState
    @State private var live: [PiBotSummary]?
    @State private var profiles: [PiBotProfile]?
    @State private var deleted: [PiBotDeletedBot]?
    @State private var restoring: String?
    @State private var purging: String?
    @State private var refreshes = 0

    var body: some View {
        Group {
            if let live, let profiles {
                botsSection(live, profiles: profiles)
                BotSettingsMemory(state: state, bots: live)
                if let deleted, !deleted.isEmpty { deletedSection(deleted) }
            } else { SettingsEmpty("Loading…") }
        }
        .task(id: "\(state.bots.isConnected):\(state.bots.settingsRevision)") {
            guard state.bots.isConnected else { return }
            await state.load { try await refresh() }
        }
    }

    private var bots: BotsStore { state.bots }

    private func refresh() async throws {
        refreshes += 1
        let current = refreshes
        async let listed = bots.profiles()
        async let removed = bots.deletedBots()
        let result = try await (listed, removed)
        // An older read that finishes late must not undo a newer change.
        guard current == refreshes else { return }
        live = bots.bots; profiles = result.0; deleted = result.1
        await bots.refreshOnboarding(onError: { state.error = $0 })
    }

    private func act(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            await state.run {
                try await work()
                try await refresh()
                await bots.refresh()
            }
        }
    }

    private func botsSection(_ live: [PiBotSummary], profiles: [PiBotProfile]) -> some View {
        let layout = PiBotSidebarLayout(bots: live, groups: bots.groups)
        return SettingsSection(title: "Channels", detail: "Each channel's name and profile.") {
            ForEach(layout.rows) { row in botRow(row.bot, profiles: profiles) }
        }
    }

    private func botRow(_ bot: PiBotSummary, profiles: [PiBotProfile]) -> some View {
        SettingsSummaryRow(bot.name, value: profileName(bot, profiles: profiles)) {
            BotSettingsBotName(bot: bot) { name in act { try await bots.renameBot(id: bot.id, name: name) } }
            SettingsRow(title: "Profile") { profilePicker(bot, profiles: profiles) }
        }
    }

    private func profileName(_ bot: PiBotSummary, profiles: [PiBotProfile]) -> String {
        bot.defaultProfile ? "Default profile" : profiles.first { $0.id == bot.profileId }?.name ?? "Default profile"
    }

    private func profilePicker(_ bot: PiBotSummary, profiles: [PiBotProfile]) -> some View {
        BotSettingsReferencePicker(selection: bot.defaultProfile ? "" : bot.profileId ?? "",
            options: [.init("", "Default (\(profiles.first(where: \.isDefault)?.name ?? "none"))")]
                + profiles.map { .init($0.id, $0.name) }, label: "Profile for \(bot.name)") { id in
            act { try await bots.setProfile(botID: bot.id, profileID: id.isEmpty ? nil : id) }
        }
    }

    private func deletedSection(_ deleted: [PiBotDeletedBot]) -> some View {
        SettingsSection(title: "Deleted channels", detail: "Deleted channels keep their conversations and threads until you delete them permanently.") {
            ForEach(deleted) { bot in
                SettingsRow(title: bot.name, detail: "Deleted \(deletedDate(bot.deletedAt))") {
                    Button { purge(bot) } label: {
                        BotSettingsActionLabel(title: purging == bot.id ? "Deleting…" : "Delete permanently", glyph: .trash)
                    }.accessibilityLabel("Delete \(bot.name) permanently")
                    Button { restore(bot) } label: {
                        BotSettingsActionLabel(title: restoring == bot.id ? "Restoring…" : "Restore", glyph: .rotate)
                    }.accessibilityLabel("Restore \(bot.name)")
                }
            }
        }
    }

    private func deletedDate(_ date: Date) -> String {
        eventTime(date)
    }

    private func restore(_ bot: PiBotDeletedBot) {
        restoring = bot.id
        Task {
            defer { restoring = nil }
            await state.run {
                try await bots.restoreBot(id: bot.id)
                try await refresh()
                await bots.refresh()
            }
        }
    }

    private func purge(_ bot: PiBotDeletedBot) {
        state.confirm("Delete \(bot.name) permanently?\n\nThis removes its conversations, threads, memory and notes, its settings, and its folder.\n\nThis can't be undone.", action: "Delete permanently") {
            purging = bot.id
            Task {
                defer { purging = nil }
                await state.run {
                    let result = try await bots.purgeBot(id: bot.id)
                    if let error = result.environmentError {
                        state.error = "\(bot.name) was deleted permanently, but its folder was not removed: \(error)"
                    }
                    try await refresh()
                }
            }
        }
    }
}

private struct BotSettingsBotName: View {
    let bot: PiBotSummary
    let onRename: (String) -> Void
    @State private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        if let draft {
            SettingsRow(title: "Name") {
                TextField("", text: Binding(get: { self.draft ?? "" }, set: { self.draft = String($0.prefix(80)) }))
                    .wovenInput().frame(width: 220).accessibilityLabel("New name for \(bot.name)")
                    .focused($focused).onSubmit { save() }.onExitCommand { self.draft = nil }
                Button("Save") { save() }.disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel") { self.draft = nil }
            }
            .task {
                // The field has to be in the window before it can take focus.
                await Task.yield()
                focused = true
            }
        } else {
            SettingsRow(title: "Name") {
                Button("Rename") { draft = bot.name }
                    .accessibilityLabel("Rename \(bot.name)")
            }
        }
    }

    private func save() {
        let name = (draft ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if name != bot.name { onRename(name) }
        draft = nil
    }
}
