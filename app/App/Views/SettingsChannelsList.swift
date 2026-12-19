import SwiftUI

struct ChannelSettingsList: View {
    let state: ChannelSettingsState
    @State private var live: [ChannelSummary]?
    @State private var profiles: [ChannelProfile]?
    @State private var deleted: [DeletedChannel]?
    @State private var restoring: String?
    @State private var purging: String?
    @State private var refreshes = 0

    var body: some View {
        Group {
            if let live, let profiles {
                channelsSection(live, profiles: profiles)
                ChannelSettingsMemory(state: state, channels: live)
                if let deleted, !deleted.isEmpty { deletedSection(deleted) }
            } else { SettingsEmpty("Loading…") }
        }
        .task(id: "\(state.channels.isConnected):\(state.channels.settingsRevision)") {
            guard state.channels.isConnected else { return }
            await state.load { try await refresh() }
        }
    }

    private var channels: ChannelsStore { state.channels }

    private func refresh() async throws {
        refreshes += 1
        let current = refreshes
        async let listed = channels.profiles()
        async let removed = channels.deletedChannels()
        let result = try await (listed, removed)
        // An older read that finishes late must not undo a newer change.
        guard current == refreshes else { return }
        live = channels.channels; profiles = result.0; deleted = result.1
        await channels.refreshOnboarding(onError: { state.error = $0 })
    }

    private func act(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            await state.run {
                try await work()
                try await refresh()
                await channels.refresh()
            }
        }
    }

    private func channelsSection(_ live: [ChannelSummary], profiles: [ChannelProfile]) -> some View {
        let layout = ChannelSidebarLayout(channels: live, groups: channels.groups)
        return SettingsSection(title: "Channels", detail: "Each channel's name, icon and profile.") {
            ForEach(layout.rows) { row in channelRow(row.channel, profiles: profiles) }
        }
    }

    private func channelRow(_ channel: ChannelSummary, profiles: [ChannelProfile]) -> some View {
        SettingsSummaryRow(channel.name, value: profileName(channel, profiles: profiles)) {
            ChannelSettingsName(channel: channel) { name in act { try await channels.renameChannel(id: channel.id, name: name) } }
            ChannelSettingsIcon(channel: channel, icon: channels.icon(of: channel.id)) { name in
                channels.setIcon(channelID: channel.id, name: ChannelIcon.stored(name))
            }
            SettingsRow(title: "Profile") { profilePicker(channel, profiles: profiles) }
        }
    }

    private func profileName(_ channel: ChannelSummary, profiles: [ChannelProfile]) -> String {
        channel.defaultProfile ? "Default profile" : profiles.first { $0.id == channel.profileId }?.name ?? "Default profile"
    }

    private func profilePicker(_ channel: ChannelSummary, profiles: [ChannelProfile]) -> some View {
        ChannelSettingsReferencePicker(selection: channel.defaultProfile ? "" : channel.profileId ?? "",
            options: [.init("", "Default (\(profiles.first(where: \.isDefault)?.name ?? "none"))")]
                + profiles.map { .init($0.id, $0.name) }, label: "Profile for \(channel.name)") { id in
            act { try await channels.setProfile(channelID: channel.id, profileID: id.isEmpty ? nil : id) }
        }
    }

    private func deletedSection(_ deleted: [DeletedChannel]) -> some View {
        SettingsSection(title: "Deleted channels", detail: "Deleted channels keep their conversations and threads until you delete them permanently.") {
            ForEach(deleted) { channel in
                SettingsRow(title: channel.name, detail: "Deleted \(deletedDate(channel.deletedAt))") {
                    Button { purge(channel) } label: {
                        ChannelSettingsActionLabel(title: purging == channel.id ? "Deleting…" : "Delete permanently", glyph: .trash)
                    }.accessibilityLabel("Delete \(channel.name) permanently")
                    Button { restore(channel) } label: {
                        ChannelSettingsActionLabel(title: restoring == channel.id ? "Restoring…" : "Restore", glyph: .rotate)
                    }.accessibilityLabel("Restore \(channel.name)")
                }
            }
        }
    }

    private func deletedDate(_ date: Date) -> String {
        eventTime(date)
    }

    private func restore(_ channel: DeletedChannel) {
        restoring = channel.id
        Task {
            defer { restoring = nil }
            await state.run {
                try await channels.restoreChannel(channel)
                try await refresh()
                await channels.refresh()
            }
        }
    }

    private func purge(_ channel: DeletedChannel) {
        state.confirm("Delete \(channel.name) permanently?\n\nThis removes its conversations, threads, memory and notes, its settings, and its folder.\n\nThis can't be undone.", action: "Delete permanently") {
            purging = channel.id
            Task {
                defer { purging = nil }
                await state.run {
                    let result = try await channels.purgeChannel(channel)
                    if let error = result.environmentError {
                        state.error = "\(channel.name) was deleted permanently, but its folder was not removed: \(error)"
                    }
                    try await refresh()
                }
            }
        }
    }
}

private struct ChannelSettingsName: View {
    let channel: ChannelSummary
    let onRename: (String) -> Void
    @State private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        if let draft {
            SettingsRow(title: "Name") {
                TextField("", text: Binding(get: { self.draft ?? "" }, set: { self.draft = String($0.prefix(80)) }))
                    .wovenInput().frame(width: 220).accessibilityLabel("New name for \(channel.name)")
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
                Button("Rename") { draft = channel.name }
                    .accessibilityLabel("Rename \(channel.name)")
            }
        }
    }

    private func save() {
        let name = (draft ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if name != channel.name { onRename(name) }
        draft = nil
    }
}

/// The channel's icon, which opens the icon picker.
private struct ChannelSettingsIcon: View {
    let channel: ChannelSummary
    /// Its Lucide name; nil when it has none and shows `bot`.
    let icon: String?
    let onChoose: (String) -> Void
    @State private var choosing = false

    var body: some View {
        let label = ChannelIcon.choice(icon).label
        SettingsRow(title: "Icon") {
            Button { choosing = true } label: {
                HStack(spacing: 6) {
                    LucideIcon(glyph: ChannelIcon.glyph(icon), size: 14)
                    Text("Choose…")
                }
            }
            .accessibilityLabel("Icon for \(channel.name)")
            .accessibilityValue(label)
            .help(label)
            .popover(isPresented: $choosing, arrowEdge: .trailing) {
                ChannelIconPicker(channelName: channel.name, selected: icon) { name in
                    choosing = false
                    onChoose(name)
                }
            }
        }
    }
}
