import SwiftUI

/// Settings → Bots → Models: the sign-ins bots use, and the profiles.
struct SettingsBotsModelsView: View {
    @Bindable var bots: BotsStore
    var reservesRailControlSpace = false
    let onBack: () -> Void
    let onOpenAccounts: () -> Void
    /// Opens a profile, or a new one with nil.
    let onOpenProfile: (String?) -> Void
    @State private var profiles: [PiBotProfile]?
    @State private var providers: [PiBotProviderModels] = []
    @State private var state: BotSettingsState

    init(bots: BotsStore, reservesRailControlSpace: Bool = false, onBack: @escaping () -> Void,
         onOpenAccounts: @escaping () -> Void, onOpenProfile: @escaping (String?) -> Void) {
        self.bots = bots
        self.reservesRailControlSpace = reservesRailControlSpace
        self.onBack = onBack; self.onOpenAccounts = onOpenAccounts; self.onOpenProfile = onOpenProfile
        _state = State(initialValue: BotSettingsState(bots: bots))
    }

    var body: some View {
        SettingsPage(title: "Models", detail: "A profile is the set of models a bot runs on.",
                     reservesRailControlSpace: reservesRailControlSpace, backTitle: "Bots", onBack: onBack) {
            BotSettingsErrorNotice(state: state)
            if !bots.isConnected { SettingsEmpty("Bots are not connected.") }
            SettingsSection {
                SettingsDestinationRow(
                    title: "Subscriptions & API Keys",
                    detail: signedIn,
                    icon: { LucideIcon(glyph: .keyRound, size: 15) },
                    action: onOpenAccounts
                )
            }
            SettingsSection(title: "Profiles") {
                if let profiles {
                    ForEach(profiles) { profile in
                        SettingsDestinationRow(
                            title: profile.name,
                            detail: summary(profile),
                            value: usage(profile),
                            icon: { LucideIcon(glyph: .brain, size: 15) },
                            action: { onOpenProfile(profile.id) }
                        )
                    }
                    Button { onOpenProfile(nil) } label: { BotSettingsActionLabel(title: "New profile", glyph: .plus) }
                        .buttonStyle(SettingsQuietButtonStyle())
                        .padding(.top, 4)
                } else {
                    SettingsEmpty("Loading…")
                }
            }
        }
        .task(id: "\(bots.isConnected):\(bots.settingsRevision)") {
            await state.load {
                async let listed = bots.profiles()
                async let catalog = bots.modelCatalog()
                let result = try await (listed, catalog)
                profiles = result.0; providers = result.1.providers
            }
        }
    }

    private var signedIn: String {
        guard profiles != nil else { return "The sign-ins your bots use." }
        return providers.isEmpty ? "Sign in to choose models." : providers.map(\.name).formatted(.list(type: .and))
    }

    private func summary(_ profile: PiBotProfile) -> String {
        guard !profile.main.isEmpty else { return "No model yet" }
        let main = PiBotModelCatalog.name(of: profile.main, in: providers)
        return profile.pool.isEmpty ? main : main + " + \(profile.pool.count) more"
    }

    private func usage(_ profile: PiBotProfile) -> String {
        let count = bots.bots.filter { $0.profileId == profile.id }.count
        let used = count == 0 ? "Not used" : count == 1 ? "1 bot" : "\(count) bots"
        return profile.isDefault && profile.name != "Default" ? "Default · " + used : used
    }
}

/// Edits one profile. A saved profile saves itself as it changes; a new one once it is created.
@MainActor @Observable
final class BotProfileEditor {
    private let bots: BotsStore
    let isNew: Bool
    let isDefault: Bool
    let hasNotes: Bool
    var draft: PiBotProfileDraft
    var error: String?
    private var saved: PiBotProfileDraft
    private var queue: Task<Void, Never>?

    init(bots: BotsStore, profile: PiBotProfile?) {
        self.bots = bots
        isNew = profile == nil
        isDefault = profile?.isDefault == true
        let draft = PiBotProfileDraft(profile: profile)
        hasNotes = !draft.guidance.isEmpty
        self.draft = draft
        saved = draft
    }

    /// Saves what changed, after any save before it.
    func save() {
        // A saved profile keeps its name while the field is empty.
        if !isNew, draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft.name = saved.name }
        let draft = draft
        guard !isNew, draft.canSave, draft != saved else { return }
        saved = draft
        error = nil
        queue = Task { [queue, bots] in
            await queue?.value
            do { _ = try await bots.saveProfile(draft, create: false) } catch {
                // The same change can be saved again.
                if saved == draft { saved = PiBotProfileDraft() }
                self.error = error.localizedDescription
            }
        }
    }

    func create(among profiles: [PiBotProfile]) async -> Bool {
        draft.id = PiBotProfileDraft.id(for: draft.name, among: profiles.map(\.id))
        do {
            _ = try await bots.saveProfile(draft, create: true)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

/// Settings → Bots → Models → a profile: its main model, the models it hands work to, and the
/// model that keeps memories.
struct SettingsBotsProfileView: View {
    @Bindable var bots: BotsStore
    /// Nil for a new one.
    let profileID: String?
    var reservesRailControlSpace = false
    let onBack: () -> Void
    @State private var editor: BotProfileEditor?
    @State private var profiles: [PiBotProfile] = []
    @State private var catalog: PiBotModelCatalog?
    @State private var missing = false
    @State private var creating = false
    @State private var showsFallbacks = false
    @State private var showsNotes = false
    @State private var state: BotSettingsState

    init(bots: BotsStore, profileID: String?, reservesRailControlSpace: Bool = false, onBack: @escaping () -> Void) {
        self.bots = bots; self.profileID = profileID
        self.reservesRailControlSpace = reservesRailControlSpace
        self.onBack = onBack
        _state = State(initialValue: BotSettingsState(bots: bots))
    }

    private var providers: [PiBotProviderModels] { catalog?.providers ?? [] }

    var body: some View {
        SettingsPage(title: profileID == nil ? "New profile" : editor?.draft.name ?? "Profile",
                     reservesRailControlSpace: reservesRailControlSpace, backTitle: "Models", onBack: onBack) {
            BotSettingsErrorNotice(state: state)
            if let error = editor?.error { BotDismissibleError(text: error) { editor?.error = nil } }
            if missing { SettingsEmpty("This profile was deleted.") }
            else if let editor { content(editor) }
            else { SettingsEmpty(bots.isConnected ? "Loading…" : "Bots are not connected.") }
        }
        .modifier(BotSettingsConfirmationPresenter(state: state))
        .task(id: "\(bots.isConnected):\(bots.settingsRevision)") {
            await state.load {
                async let listed = bots.profiles()
                async let models = bots.modelCatalog()
                let result = try await (listed, models)
                profiles = result.0; catalog = result.1
                guard editor == nil else { return }
                let profile = result.0.first { $0.id == profileID }
                missing = profileID != nil && profile == nil
                editor = BotProfileEditor(bots: bots, profile: profile)
            }
        }
        // A pause in typing saves; leaving the page saves at once.
        .task(id: editor?.draft) {
            guard (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
            editor?.save()
        }
        .onDisappear { editor?.save() }
    }

    @ViewBuilder private func content(_ editor: BotProfileEditor) -> some View {
        @Bindable var editor = editor
        SettingsSection {
            SettingsRow(title: "Name") {
                TextField("Name", text: $editor.draft.name, prompt: Text("Name this profile"))
                    .labelsHidden().wovenInput().frame(width: 220).accessibilityLabel("Name")
                    .onChange(of: editor.draft.name) { _, name in
                        if name.count > 80 { editor.draft.name = String(name.prefix(80)) }
                    }
            }
            SettingsRow(title: "Main model") {
                HStack(spacing: 8) {
                    modelControls("Main model", model: $editor.draft.main, reasoning: $editor.draft.reasoning)
                    contextPicker(editor.draft.main)
                }
            }
        }
        SettingsSection(title: "Background models", detail: "The main model can hand tasks to these.") {
            ForEach($editor.draft.pool) { $entry in
                SettingsRow(title: PiBotModelCatalog.name(of: entry.model, in: providers)) {
                    TextField("Best for", text: $entry.useFor, prompt: Text("Best for… (optional)"))
                        .labelsHidden().wovenInput().frame(width: 220)
                        .accessibilityLabel("What \(PiBotModelCatalog.name(of: entry.model, in: providers)) is best for")
                    remove(PiBotModelCatalog.name(of: entry.model, in: providers)) {
                        editor.draft.pool.removeAll { $0.id == entry.id }
                    }
                }
            }
            BotSettingsAddModel(title: "Add model", providers: providers,
                                excluding: Set(editor.draft.poolModels + [editor.draft.main])) { model in
                editor.draft.pool.append(.init(model: model))
            }
        }
        SettingsSection {
            SettingsRow(title: "Memory model") {
                modelControls("Memory model", model: $editor.draft.memoryModel,
                              reasoning: editor.draft.memoryModel.isEmpty ? nil : $editor.draft.memoryReasoning, emptyLabel: "Same as main")
            }
            fallbackRows(editor)
            // Only a profile that came with notes shows them.
            if editor.hasNotes {
                SettingsDestinationRow(title: "Notes") { showsNotes.toggle() }
                if showsNotes {
                    BotSettingsTextEditor(text: $editor.draft.guidance, label: "Notes", placeholder: "How the main model chooses a model", height: 80)
                }
            }
        }
        SettingsSection {
            HStack(spacing: 8) {
                if editor.isNew {
                    Button(creating ? "Creating…" : "Create profile") { create(editor) }
                        .buttonStyle(WovenPrimaryButtonStyle())
                        .disabled(creating || !editor.draft.canSave)
                    Button("Cancel", action: onBack)
                } else if !editor.isDefault {
                    Button("Make default") {
                        Task {
                            if await state.run({ _ = try await bots.setDefaultProfile(id: editor.draft.id) }) { onBack() }
                        }
                    }
                    Button { delete(editor.draft) } label: { BotSettingsActionLabel(title: "Delete profile", glyph: .trash) }
                }
            }
            .buttonStyle(SettingsQuietButtonStyle())
        }
    }

    /// A model and how hard it thinks, side by side.
    private func modelControls(_ label: String, model: Binding<String>, reasoning: Binding<String>?, emptyLabel: String? = nil) -> some View {
        HStack(spacing: 8) {
            BotSettingsModelPicker(providers: providers, selection: model, label: label, emptyLabel: emptyLabel)
            if let reasoning {
                let unsupported = PiBotModelCatalog.find(providers, model.wrappedValue)?.model.unsupportedReasoning ?? []
                SettingsPicker("\(label) reasoning", selection: reasoning,
                               options: (catalog?.reasoningLevels ?? []).filter { $0 == reasoning.wrappedValue || !unsupported.contains($0) }) {
                    PiBotModelFacts.reasoning($0)
                }
            }
        }
    }

    /// How much the model takes in at once, when there is a choice.
    @ViewBuilder private func contextPicker(_ ref: String) -> some View {
        if let model = PiBotModelCatalog.find(providers, ref)?.model, model.contextWindows.count > 1 {
            SettingsPicker("Context window", selection: Binding(get: { model.contextWindow }, set: { setContextWindow($0, of: ref) }),
                           options: model.contextWindows) { PiBotModelFacts.tokens($0) + " context" }
        }
    }

    private func setContextWindow(_ tokens: Double, of ref: String) {
        Task {
            await state.run {
                try await bots.setContextWindow(tokens, of: ref)
                catalog = try await bots.modelCatalog()
            }
        }
    }

    /// Closed until it is wanted; the row says what is inside.
    @ViewBuilder private func fallbackRows(_ editor: BotProfileEditor) -> some View {
        let names = editor.draft.fallbackModels.map { PiBotModelCatalog.name(of: $0, in: providers) }
        SettingsDestinationRow(title: "Fallback models", value: names.isEmpty ? "None" : names.formatted(.list(type: .and))) {
            showsFallbacks.toggle()
        }
        if showsFallbacks {
            ForEach(Array(editor.draft.fallbacks.enumerated()), id: \.element.id) { index, entry in
                let name = PiBotModelCatalog.name(of: entry.model, in: providers)
                SettingsRow(title: "\(index + 1). \(name)") {
                    if index > 0 {
                        Button { editor.draft.fallbacks.swapAt(index, index - 1) } label: {
                            LucideIcon(glyph: .arrowUp, size: 14).frame(width: 28, height: 28)
                        }
                        .buttonStyle(WovenIconButtonStyle()).accessibilityLabel("Move \(name) up").help("Move up")
                    }
                    remove(name) { editor.draft.fallbacks.removeAll { $0.id == entry.id } }
                }
            }
            if editor.draft.fallbacks.count < PiBotProfileDraft.maxFallbacks {
                BotSettingsAddModel(title: "Add fallback", providers: providers,
                                    excluding: Set(editor.draft.fallbackModels + [editor.draft.main])) { model in
                    editor.draft.fallbacks.append(.init(model: model))
                }
            }
        }
    }

    private func remove(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { LucideIcon(glyph: .close, size: 14).frame(width: 28, height: 28) }
            .buttonStyle(WovenIconButtonStyle())
            .accessibilityLabel("Remove \(name)")
            .help("Remove")
    }

    private func create(_ editor: BotProfileEditor) {
        creating = true
        Task {
            if await editor.create(among: profiles) { onBack() }
            creating = false
        }
    }

    private func delete(_ draft: PiBotProfileDraft) {
        let count = bots.bots.filter { $0.profileId == draft.id }.count
        let note = count == 0 ? "" : count == 1 ? " Its bot moves to the default profile." : " Its \(count) bots move to the default profile."
        state.confirm("Delete \(draft.name)?\(note)", action: "Delete") {
            Task {
                if await state.run({ _ = try await bots.deleteProfile(id: draft.id) }) { onBack() }
            }
        }
    }
}
