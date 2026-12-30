import SwiftUI

struct ChannelSettingsProfileEditor: View {
    let profile: ChannelProfile?
    let providers: [ChannelProviderModels]
    let reasoningLevels: [String]
    let onSave: (ChannelProfileDraft) async -> Bool
    let onCancel: () -> Void
    @State private var draft: ChannelProfileDraft
    @State private var saving = false

    init(profile: ChannelProfile?, providers: [ChannelProviderModels], reasoningLevels: [String],
         onSave: @escaping (ChannelProfileDraft) async -> Bool, onCancel: @escaping () -> Void) {
        self.profile = profile; self.providers = providers; self.reasoningLevels = reasoningLevels
        self.onSave = onSave; self.onCancel = onCancel
        _draft = State(initialValue: ChannelProfileDraft(profile: profile))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(profile.map { "Edit \($0.name)" } ?? "New profile").font(.settingsRow).padding(.top, 6)
            SettingsRow(title: "Name") {
                TextField("e.g. Coding", text: $draft.name).wovenInput().frame(width: 260).accessibilityLabel("Name")
            }
            if profile == nil {
                SettingsRow(title: "Id", detail: "Lowercase letters, digits, - and _. Can't be changed.") {
                    TextField("e.g. coding", text: $draft.id).wovenInput().frame(width: 260).accessibilityLabel("Id")
                }
            }
            ChannelSettingsEditorSection(title: "Main model", summary: mainSummary, open: true) {
                SettingsNote("Runs the main chat and every thread.")
                ChannelSettingsModelPicker(providers: providers, selection: Binding(
                    get: { draft.main }, set: { draft.setMain($0, providers: providers) }), label: "Main model")
                SettingsRow(title: "Reasoning") {
                    SettingsPicker("Main model reasoning", selection: $draft.reasoning, options: reasoningLevels) { $0.capitalized }
                }
                if speeds.count > 1 {
                    SettingsRow(title: "Speed") {
                        SettingsPicker("Main model speed", selection: $draft.speed, options: speeds) { speedName($0) }
                    }
                }
            }
            fallbacks
            memory
            pool
            ChannelSettingsEditorSection(title: "Model preferences", summary: draft.guidance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "None" : draft.guidance) {
                SettingsNote("Describe your preferences and experiences with these models. The main model uses this guidance when choosing models for subagents.")
                ChannelSettingsTextEditor(text: $draft.guidance, label: "Model preferences",
                    placeholder: "e.g. Opus writes nicer code. Sol is thorough. Check Astra's work.")
            }
            HStack(spacing: 8) {
                Button(saving ? "Saving…" : profile == nil ? "Create profile" : "Save profile") {
                    saving = true
                    Task { _ = await onSave(draft); saving = false }
                }
                .buttonStyle(WovenPrimaryButtonStyle())
                .disabled(!draft.canSave(isNew: profile == nil))
                Button("Cancel", action: onCancel)
            }
            .padding(.top, 6)
        }
        .padding(.bottom, 8)
        .disabled(saving)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(profile.map { "Edit \($0.name)" } ?? "New profile")
    }

    /// What the main model offers and what the profile has; with one speed there is nothing to choose.
    private var speeds: [String] { ChannelModelCatalog.choices(providers, draft.main, chosen: draft.speed) }

    private func speedName(_ speed: String) -> String { ChannelModelCatalog.speedName(providers, draft.main, speed) }

    private var mainSummary: String {
        guard !draft.main.isEmpty else { return "Not set" }
        return ([draft.main, draft.reasoning.capitalized] + (draft.speed == ChannelModelSpeed.standard ? [] : [speedName(draft.speed)])).joined(separator: " · ")
    }

    private var fallbacks: some View {
        ChannelSettingsEditorSection(title: "Fallbacks", summary: draft.fallbackModels.isEmpty ? "None: out of usage at a limit" : draft.fallbackModels.joined(separator: " → "), problem: draft.fallbackProblem) {
            SettingsNote("Up to 5, tried in order when the main model hits a usage limit or runs out of credits. The channel switches back once it resets.")
            ForEach(Array(draft.fallbacks.enumerated()), id: \.element.id) { index, entry in
                HStack(spacing: 6) {
                    Text("\(index + 1).").font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
                    ChannelSettingsModelPicker(providers: providers, selection: Binding(
                        get: { draft.fallbacks.first { $0.id == entry.id }?.model ?? "" },
                        set: { value in if let at = draft.fallbacks.firstIndex(where: { $0.id == entry.id }) { draft.fallbacks[at].model = value } }),
                        label: "Fallback \(index + 1)")
                    Button { draft.fallbacks.swapAt(index, index - 1) } label: { LucideIcon(glyph: .arrowUp, size: 13) }
                        .disabled(index == 0).accessibilityLabel("Move fallback \(index + 1) up")
                    Button { draft.fallbacks.swapAt(index, index + 1) } label: { LucideIcon(glyph: .arrowDown, size: 13) }
                        .disabled(index == draft.fallbacks.count - 1).accessibilityLabel("Move fallback \(index + 1) down")
                    Button { draft.fallbacks.removeAll { $0.id == entry.id } } label: { LucideIcon(glyph: .trash, size: 13) }
                        .accessibilityLabel("Remove fallback \(index + 1)")
                }
            }
            if let problem = draft.fallbackProblem { SettingsError(problem) }
            if draft.fallbacks.count < ChannelProfileDraft.maxFallbacks {
                Button { draft.fallbacks.append(.init()) } label: { ChannelSettingsActionLabel(title: "Add fallback", glyph: .plus) }
            }
        }
    }

    private var memory: some View {
        ChannelSettingsEditorSection(title: "Memory extraction", summary: "\(draft.memoryModel.isEmpty ? ChannelProfileDraft.activeMainModel : draft.memoryModel) · \(draft.memoryReasoning.capitalized)") {
            SettingsNote("Reviews new conversation messages and saves useful facts into the channel's memory, on the extraction schedule and when the channel goes idle, if memory extraction is enabled. Doesn't affect chat or subagents.")
            ChannelSettingsModelPicker(providers: providers, selection: $draft.memoryModel, label: "Memory extraction model", emptyLabel: ChannelProfileDraft.activeMainModel)
            if !draft.memoryModel.isEmpty { ChannelSettingsModelFacts(providers: providers, model: draft.memoryModel) }
            SettingsRow(title: "Reasoning") {
                SettingsPicker("Memory extraction reasoning", selection: $draft.memoryReasoning, options: reasoningLevels) { $0.capitalized }
            }
        }
    }

    private var pool: some View {
        ChannelSettingsEditorSection(title: "Model pool", summary: draft.poolModels.isEmpty ? "Main model only" : "Main model + " + draft.poolModels.joined(separator: ", ")) {
            SettingsNote("Additional models available for subagents. The main model can always spawn subagents using itself, even when this list is empty.")
            if !draft.main.isEmpty {
                Text("Main model \(draft.main)").font(.settingsBody)
                ChannelSettingsModelFacts(providers: providers, model: draft.main)
            }
            ForEach(Array(draft.pool.enumerated()), id: \.element.id) { index, entry in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        ChannelSettingsModelPicker(providers: providers, selection: Binding(
                            get: { draft.pool.first { $0.id == entry.id }?.model ?? "" },
                            set: { value in if let at = draft.pool.firstIndex(where: { $0.id == entry.id }) { draft.pool[at].model = value } }),
                            label: "Pool model \(index + 1)")
                        Button { draft.pool.removeAll { $0.id == entry.id } } label: { LucideIcon(glyph: .trash, size: 13) }
                            .accessibilityLabel("Remove pool model \(index + 1)")
                    }
                    ChannelSettingsModelFacts(providers: providers, model: entry.model)
                    TextField("Notes (optional)", text: Binding(
                        get: { draft.pool.first { $0.id == entry.id }?.useFor ?? "" },
                        set: { value in if let at = draft.pool.firstIndex(where: { $0.id == entry.id }) { draft.pool[at].useFor = value } }))
                        .wovenInput().accessibilityLabel("Notes on pool model \(index + 1)")
                }
            }
            Button { draft.pool.append(.init()) } label: { ChannelSettingsActionLabel(title: "Add pool model", glyph: .plus) }
        }
    }
}

/// One part of the editor: its current value, opened on request or when it has a problem.
private struct ChannelSettingsEditorSection<Content: View>: View {
    let title: String
    let summary: String
    let problem: String?
    let open: Bool
    @ViewBuilder let content: Content

    init(title: String, summary: String, problem: String? = nil, open: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.title = title; self.summary = summary; self.problem = problem; self.open = open; self.content = content()
    }

    var body: some View {
        SettingsSummaryRow(title, value: problem ?? summary, tone: problem == nil ? nil : .warning,
                           initiallyExpanded: open || problem != nil) {
            content
        }
    }
}
