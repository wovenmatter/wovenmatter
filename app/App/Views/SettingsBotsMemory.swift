import SwiftUI

/// What one bot remembers: read it, change it, add to it.
struct BotSettingsMemory: View {
    let state: BotSettingsState
    let bot: PiBotSummary
    @State private var facts: [String]?
    @State private var search = ""
    @State private var showsAll = false
    private static let short = 6

    private var found: [String] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return (facts ?? []).filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
    }

    /// A long list starts short, so the rest of the page stays in reach.
    private var shown: [String] { showsAll || found.count <= Self.short + 2 ? found : Array(found.prefix(Self.short)) }

    var body: some View {
        SettingsSection(title: "Memory") {
            if let facts {
                ForEach(shown, id: \.self) { fact in
                    BotSettingsFactRow(fact: fact, onSave: { await change(fact: fact, text: $0) }, onDelete: { remove(fact) })
                }
                if !facts.isEmpty, shown.isEmpty { SettingsEmpty("Nothing found.") }
                if shown.count < found.count {
                    Button("Show all \(found.count)") { showsAll = true }.buttonStyle(SettingsQuietButtonStyle())
                }
                BotSettingsFactForm(label: "New memory", prompt: "Add a memory", action: "Add") { await change(fact: nil, text: $0) }
                    .padding(.top, 4)
            } else {
                SettingsEmpty("Loading…")
            }
        } accessory: {
            if (facts?.count ?? 0) > 8 {
                WovenSearchField(text: $search, prompt: "Search").frame(width: 180)
            }
        }
        .task(id: "\(state.bots.isConnected):\(state.bots.memoryRevision)") {
            await state.load { facts = try await state.bots.memory(botID: bot.id) }
        }
    }

    private func change(fact: String?, text: String) async -> Bool {
        await state.run {
            if let fact { facts = try await state.bots.updateMemory(botID: bot.id, fact: fact, text: text) }
            else { facts = try await state.bots.addMemory(botID: bot.id, text: text) }
        }
    }

    private func remove(_ fact: String) {
        state.confirm("Delete this memory?\n\n\(fact)", action: "Delete") {
            Task { await state.run { facts = try await state.bots.deleteMemory(botID: bot.id, fact: fact) } }
        }
    }
}

/// One memory; clicking it edits it.
private struct BotSettingsFactRow: View {
    @Environment(\.wovenTheme) private var theme
    let fact: String
    let onSave: (String) async -> Bool
    let onDelete: () -> Void
    @State private var editing = false
    @State private var hovering = false

    var body: some View {
        if editing {
            BotSettingsFactForm(label: "Edit memory", action: "Save", initial: fact, onCancel: { editing = false }) { text in
                let saved = text.trimmingCharacters(in: .whitespacesAndNewlines) == fact ? true : await onSave(text)
                if saved { editing = false }
                return saved
            }
        } else {
            HStack(alignment: .center, spacing: 4) {
                Button { editing = true } label: {
                    Text(fact).font(.settingsText).foregroundStyle(WovenPalette.foreground)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
                Button { editing = true } label: { LucideIcon(glyph: .squarePen, size: 14).frame(width: 28, height: 28) }
                    .buttonStyle(WovenIconButtonStyle())
                    .accessibilityLabel("Edit memory: \(fact)")
                    .help("Edit")
                Button(action: onDelete) { LucideIcon(glyph: .trash, size: 14).frame(width: 28, height: 28) }
                    .buttonStyle(WovenIconButtonStyle())
                    .accessibilityLabel("Delete memory: \(fact)")
                    .help("Delete")
            }
            .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 1)
            .background(hovering ? theme.palette.themeWhisper : .clear)
            .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .padding(.horizontal, -12)
            .onHover { hovering = $0 }
        }
    }
}

private struct BotSettingsFactForm: View {
    let label: String
    let prompt: String
    let action: String
    let onSave: (String) async -> Bool
    let onCancel: (() -> Void)?
    @State private var value: String
    @State private var saving = false
    @FocusState private var focused: Bool

    init(label: String, prompt: String = "", action: String, initial: String = "", onCancel: (() -> Void)? = nil,
         onSave: @escaping (String) async -> Bool) {
        self.label = label; self.prompt = prompt; self.action = action; self.onSave = onSave; self.onCancel = onCancel
        _value = State(initialValue: initial)
    }

    private var isEmpty: Bool { value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        HStack(spacing: 8) {
            TextField(prompt, text: $value)
                .wovenInput().accessibilityLabel(label).focused($focused)
                .onChange(of: value) { _, text in if text.count > 1000 { value = String(text.prefix(1000)) } }
                .onSubmit { save() }.onExitCommand { onCancel?() }
            if onCancel != nil || !isEmpty {
                Button(saving ? "Saving…" : action) { save() }.disabled(isEmpty)
            }
            if let onCancel { Button("Cancel", action: onCancel) }
        }
        .buttonStyle(SettingsQuietButtonStyle())
        .disabled(saving)
        .task {
            // The field has to be in the window before it can take focus.
            guard onCancel != nil else { return }
            await Task.yield()
            focused = true
        }
    }

    private func save() {
        guard !saving, !isEmpty else { return }
        saving = true
        Task {
            if await onSave(value), onCancel == nil { value = "" }
            saving = false
        }
    }
}
