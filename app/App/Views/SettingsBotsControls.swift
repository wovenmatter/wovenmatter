import AppKit
import SwiftUI

struct BotSettingsActionLabel: View {
    let title: String
    let glyph: LucideGlyph
    var body: some View {
        HStack(spacing: 6) {
            LucideIcon(glyph: glyph, size: 13)
            Text(title)
        }
    }
}

/// A `SettingsRow` with an icon, level with the `SettingsDestinationRow`s around it.
struct BotSettingsIconRow<Accessory: View>: View {
    let title: String
    var detail: String? = nil
    let glyph: LucideGlyph
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 12) {
            LucideIcon(glyph: glyph, size: 15)
                .frame(width: 16, height: 16)
                .foregroundStyle(WovenPalette.mutedForeground)
            SettingsRow(title: title, detail: detail) { accessory }
        }
        .padding(.vertical, 4)
    }
}

/// A short name, saved on Return or with the Save button that shows once it differs.
struct BotSettingsNameField: View {
    let label: String
    let value: String
    var allowsEmpty = false
    /// Returns whether it was saved.
    let onSave: (String) async -> Bool
    /// The field's text while it differs from what is saved.
    @State private var draft: String?
    @State private var saving = false

    private var text: String { draft ?? value }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { trimmed != value && (allowsEmpty || !trimmed.isEmpty) }

    var body: some View {
        if canSave {
            Button("Save") { save() }
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(saving)
        }
        TextField(text: Binding(get: { text }, set: { draft = String($0.prefix(80)) }),
                  prompt: Text(verbatim: label)) { Text(label) }
            .labelsHidden()
            .wovenInput()
            .frame(width: 220)
            .accessibilityLabel(label)
            .onSubmit { save() }
            .onExitCommand { draft = nil }
    }

    private func save() {
        guard canSave, !saving else { return }
        saving = true
        Task {
            if await onSave(trimmed) { draft = nil }
            saving = false
        }
    }
}

struct BotSettingsTextEditor: View {
    @Environment(\.wovenTheme) private var theme
    @Binding var text: String
    let label: String
    var placeholder = ""
    var height: CGFloat = 100
    var monospaced = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty, !placeholder.isEmpty {
                Text(placeholder).font(.settingsBody).foregroundStyle(WovenPalette.mutedForeground)
                    .padding(.horizontal, 5).padding(.vertical, 8).allowsHitTesting(false)
            }
            TextEditor(text: $text)
                .font(monospaced ? .system(size: 12, design: .monospaced) : .settingsText)
                .foregroundStyle(WovenPalette.foreground)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
                .accessibilityLabel(label)
        }
        .padding(6)
        .frame(height: height)
        .background(theme.palette.themeWhisper)
        .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius))
    }
}

// MARK: - Models

/// A model chosen from the signed-in providers, styled like `SettingsPicker`.
struct BotSettingsModelPicker: View {
    let providers: [PiBotProviderModels]
    @Binding var selection: String
    let label: String
    /// What no choice means; nil when a model must be chosen.
    var emptyLabel: String?
    @State private var presented = false

    private var selectedLabel: String {
        selection.isEmpty ? emptyLabel ?? "Choose a model" : PiBotModelCatalog.name(of: selection, in: providers)
    }

    var body: some View {
        Button { presented.toggle() } label: {
            HStack(spacing: 8) {
                Text(selectedLabel)
                    .font(.settingsBody.weight(.medium))
                    .foregroundStyle(WovenPalette.foreground)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
            .contentShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
        }
        .buttonStyle(SettingsQuietButtonStyle(isActive: presented))
        .accessibilityLabel(label)
        .accessibilityValue(selectedLabel)
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            BotSettingsModelList(providers: providers, selection: selection, emptyLabel: emptyLabel) { model in
                selection = model
                presented = false
            }
            .onExitCommand { presented = false }
        }
    }
}

/// A button that adds one model to a list.
struct BotSettingsAddModel: View {
    let title: String
    let providers: [PiBotProviderModels]
    /// The models already there.
    let excluding: Set<String>
    let onAdd: (String) -> Void
    @State private var presented = false

    var body: some View {
        Button { presented.toggle() } label: { BotSettingsActionLabel(title: title, glyph: .plus) }
            .buttonStyle(SettingsQuietButtonStyle(isActive: presented))
            .popover(isPresented: $presented, arrowEdge: .bottom) {
                BotSettingsModelList(providers: providers, excluding: excluding) { model in
                    onAdd(model)
                    presented = false
                }
                .onExitCommand { presented = false }
            }
    }
}

/// Every model of the signed-in providers, with a search field.
struct BotSettingsModelList: View {
    let providers: [PiBotProviderModels]
    var selection = ""
    var emptyLabel: String?
    var excluding: Set<String> = []
    let onPick: (String) -> Void
    @State private var search = ""

    private var shown: [PiBotProviderModels] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return providers.compactMap { provider in
            let models = provider.models.filter { model in
                !excluding.contains("\(provider.id)/\(model.id)")
                    && (query.isEmpty || "\(provider.name) \(model.name) \(model.id)".localizedCaseInsensitiveContains(query))
            }
            return models.isEmpty ? nil : PiBotProviderModels(id: provider.id, name: provider.name, accessLabel: provider.accessLabel, models: models)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            WovenSearchField(text: $search, prompt: "Search models")
                .padding(10)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if let emptyLabel, search.isEmpty { option(emptyLabel, value: "") }
                    if providers.isEmpty {
                        SettingsNote("Sign in to a provider first.").padding(10)
                    } else if shown.isEmpty {
                        SettingsNote("No models found.").padding(10)
                    }
                    ForEach(shown) { provider in
                        Text(provider.name).font(.settingsSecondary.weight(.semibold))
                            .foregroundStyle(WovenPalette.mutedForeground).padding(.top, 8).padding(.bottom, 2).padding(.horizontal, 10)
                        ForEach(provider.models) { model in
                            option(model.name, value: "\(provider.id)/\(model.id)", context: PiBotModelFacts.context(model))
                                .help(PiBotModelFacts.text(providers, "\(provider.id)/\(model.id)"))
                        }
                    }
                }
                .padding([.horizontal, .bottom], 6)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 320)
        .frame(maxHeight: 400)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func option(_ title: String, value: String, context: String? = nil) -> some View {
        Button { onPick(value) } label: {
            HStack(spacing: 8) {
                Text(title).font(.settingsText).foregroundStyle(WovenPalette.foreground).lineLimit(1)
                Spacer(minLength: 8)
                if let context {
                    Text(context).font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
                }
                if value == selection {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WovenPalette.primary)
                }
            }.padding(.horizontal, 10).padding(.vertical, 6).contentShape(Rectangle())
        }
        .buttonStyle(SettingsMenuOptionButtonStyle())
        .accessibilityAddTraits(value == selection ? .isSelected : [])
    }
}

/// For references whose visible names differ from their protocol identifiers.
struct BotSettingsReferencePicker: View {
    struct Option: Identifiable {
        let id: String
        let title: String
        init(_ id: String, _ title: String) { self.id = id; self.title = title }
    }
    let selection: String
    let options: [Option]
    let label: String
    let onSelect: @MainActor (String) -> Void

    var body: some View {
        SettingsPicker(label, selection: Binding(get: { selection }, set: { onSelect($0) }), options: options.map(\.id)) { id in
            options.first { $0.id == id }?.title ?? id
        }
    }
}
