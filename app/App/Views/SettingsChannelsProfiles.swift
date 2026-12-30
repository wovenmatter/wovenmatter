import SwiftUI

struct ChannelSettingsProfiles: View {
    let state: ChannelSettingsState
    @State private var profiles: [ChannelProfile]?
    @State private var catalog: ChannelModelCatalog?
    @State private var editing: String?
    @State private var refreshes = 0

    var body: some View {
        Group {
            if let profiles, let catalog {
                profilesSection(profiles, providers: catalog.providers, reasoningLevels: catalog.reasoningLevels)
                availableSection(catalog.providers)
            } else { SettingsEmpty("Loading…") }
        }
        .task(id: "\(state.channels.isConnected):\(state.channels.settingsRevision)") {
            guard state.channels.isConnected else { return }
            await state.load { try await refresh() }
        }
    }

    private var live: [ChannelSummary] { state.channels.channels }

    private func refresh() async throws {
        refreshes += 1
        let current = refreshes
        async let listed = state.channels.profiles()
        async let models = state.channels.modelCatalog()
        let result = try await (listed, models)
        // An older read that finishes late must not undo a newer save.
        guard current == refreshes else { return }
        profiles = result.0; catalog = result.1
        await state.channels.refreshOnboarding(onError: { state.error = $0 })
    }

    private func profilesSection(_ profiles: [ChannelProfile], providers: [ChannelProviderModels], reasoningLevels: [String]) -> some View {
        SettingsSection(title: "Profiles", detail: "New channels use the default. Changes apply from each channel's next reply.") {
            ForEach(profiles) { profile in
                if editing == profile.id {
                    editor(profile, providers: providers, reasoningLevels: reasoningLevels)
                } else { profileRow(profile, providers: providers) }
            }
            if editing == "" { editor(nil, providers: providers, reasoningLevels: reasoningLevels) }
            else {
                Button { editing = "" } label: { ChannelSettingsActionLabel(title: "New profile", glyph: .plus) }
                    .disabled(editing != nil)
            }
        }
    }

    private func editor(_ profile: ChannelProfile?, providers: [ChannelProviderModels], reasoningLevels: [String]) -> some View {
        ChannelSettingsProfileEditor(profile: profile, providers: providers, reasoningLevels: reasoningLevels, onSave: { draft in
            await state.run {
                profiles = try await state.channels.saveProfile(draft, create: profile == nil)
                editing = nil
                try await refresh()
            }
        }, onCancel: { editing = nil }).id(profile?.id ?? "new")
    }

    private func profileRow(_ profile: ChannelProfile, providers: [ChannelProviderModels]) -> some View {
        let users = live.filter { $0.profileId == profile.id }.map(\.name)
        let fallbacks = profile.fallbacks
        return SettingsSummaryRow(profile.name, value: (profile.isDefault ? "Default · " : "") + (profile.main.isEmpty ? "No model yet" : profile.main)) {
            SettingsValueRow(label: "Reasoning", value: profile.reasoning.capitalized)
            if ChannelModelCatalog.choices(providers, profile.main, chosen: profile.speed).count > 1 {
                SettingsValueRow(label: "Speed", value: ChannelModelCatalog.speedName(providers, profile.main, profile.speed))
            }
            SettingsValueRow(label: "Fallbacks", value: fallbacks.isEmpty ? "None" : fallbacks.joined(separator: " → "))
            SettingsValueRow(label: "Model pool", value: profile.pool.isEmpty ? "Main model only" : "Main model + " + profile.pool.map(\.model).joined(separator: ", "))
            SettingsValueRow(label: "Memory extraction", value: "\(profile.memoryModel ?? "Active main model") · \(profile.memoryReasoning.capitalized)")
            SettingsValueRow(label: "Used by", value: users.isEmpty ? "No channels" : users.joined(separator: ", "))
            HStack(spacing: 8) {
                Button("Edit") { editing = profile.id }.disabled(editing != nil)
                if !profile.isDefault {
                    Button("Make default") {
                        Task {
                            await state.run {
                                profiles = try await state.channels.setDefaultProfile(id: profile.id)
                                try await refresh()
                            }
                        }
                    }
                    Button { delete(profile) } label: { ChannelSettingsActionLabel(title: "Delete", glyph: .trash) }
                        .accessibilityLabel("Delete profile \(profile.name)")
                }
            }
            .padding(.top, 4)
        }
    }

    private func delete(_ profile: ChannelProfile) {
        let count = live.filter { $0.profileId == profile.id }.count
        let note = count > 0 ? " \(count) channel(s) on it move to the default profile." : ""
        state.confirm("Delete profile \(profile.name)?\(note)", action: "Delete") {
            Task {
                await state.run {
                    profiles = try await state.channels.deleteProfile(id: profile.id)
                    try await refresh()
                }
            }
        }
    }

    private func availableSection(_ providers: [ChannelProviderModels]) -> some View {
        SettingsSection(title: "Available models", detail: "From Settings → Subscriptions & API Keys.") {
            if providers.isEmpty {
                SettingsEmpty("No providers are connected.")
            } else {
                ForEach(providers) { provider in
                    SettingsSummaryRow(provider.name, value: provider.models.count == 1 ? "1 model" : "\(provider.models.count) models") {
                        ForEach(provider.models) { model in
                            ChannelSettingsModelFacts(providers: providers, model: "\(provider.id)/\(model.id)", name: model.name)
                        }
                    }
                }
            }
            SettingsSummaryLink(title: "Subscriptions & API Keys", detail: "The sign-ins your channels use.") {
                NotificationCenter.default.post(name: .init("wovenmatter.open-connections"), object: "global")
            }
        }
    }
}
