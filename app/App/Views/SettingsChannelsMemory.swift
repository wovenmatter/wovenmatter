import SwiftUI

struct ChannelSettingsMemory: View {
    let state: ChannelSettingsState
    let channels: [ChannelSummary]
    @State private var picked: String?
    @State private var facts: [String]?
    @State private var factsChannelID: String?
    private var channel: ChannelSummary? { channels.first { $0.id == picked } ?? channels.first }

    var body: some View {
        SettingsSection(title: "Memory", detail: "Facts a channel keeps from its conversations and sees on every turn.") {
            SettingsRow(title: "Channel", detail: "Changes apply from its next reply.") {
                ChannelSettingsReferencePicker(selection: channel?.id ?? "", options: channels.map { .init($0.id, $0.name) },
                    label: "Channel whose memory to show") { picked = $0 }
            }
            if let channel {
                if factsChannelID != channel.id || facts == nil { SettingsEmpty("Loading…") }
                else if facts?.isEmpty == true { SettingsEmpty("\(channel.name) doesn't remember anything yet.") }
                else {
                    ForEach(facts ?? [], id: \.self) { fact in
                        ChannelSettingsFactRow(fact: fact, onSave: { await change(fact: fact, text: $0) }, onDelete: { remove(fact) })
                    }
                }
                ChannelSettingsFactForm(label: "New memory", action: "Add", onSave: { await change(fact: nil, text: $0) }).id(channel.id)
            }
        }
        .task(id: "\(state.channels.isConnected):\(state.channels.memoryRevision):\(channel?.id ?? "")") {
            guard let id = channel?.id, state.channels.isConnected else { return }
            await refresh(id)
        }
    }

    private func refresh(_ id: String) async {
        await state.load {
            let next = try await state.channels.memory(channelID: id)
            guard channel?.id == id else { return }
            facts = next; factsChannelID = id
        }
    }

    private func change(fact: String?, text: String) async -> Bool {
        guard let id = channel?.id else { return false }
        return await state.run {
            let next: [String]
            if let fact { next = try await state.channels.updateMemory(channelID: id, fact: fact, text: text) }
            else { next = try await state.channels.addMemory(channelID: id, text: text) }
            guard channel?.id == id else { return }
            facts = next; factsChannelID = id
        }
    }

    private func remove(_ fact: String) {
        guard let id = channel?.id else { return }
        state.confirm("Delete this memory?\n\n\(fact)", action: "Delete") {
            Task {
                await state.run {
                    let next = try await state.channels.deleteMemory(channelID: id, fact: fact)
                    guard channel?.id == id else { return }
                    facts = next; factsChannelID = id
                }
            }
        }
    }
}

private struct ChannelSettingsFactRow: View {
    let fact: String
    let onSave: (String) async -> Bool
    let onDelete: () -> Void
    @State private var editing = false

    var body: some View {
        Group {
            if editing {
                ChannelSettingsFactForm(label: "Edit memory", action: "Save", initial: fact, onSave: { text in
                    let saved: Bool
                    if text.trimmingCharacters(in: .whitespacesAndNewlines) == fact { saved = true }
                    else { saved = await onSave(text) }
                    if saved { editing = false }
                    return saved
                }, onCancel: { editing = false })
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Text(fact).font(.settingsText).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Edit") { editing = true }.accessibilityLabel("Edit memory: \(fact)")
                    Button(action: onDelete) { ChannelSettingsActionLabel(title: "Delete", glyph: .trash) }
                        .accessibilityLabel("Delete memory: \(fact)")
                }
                .frame(minHeight: SettingsMetrics.rowHeight)
            }
        }
    }
}

private struct ChannelSettingsFactForm: View {
    let label: String
    let action: String
    let onSave: (String) async -> Bool
    let onCancel: (() -> Void)?
    @State private var value: String
    @State private var saving = false
    @FocusState private var focused: Bool

    init(label: String, action: String, initial: String = "", onSave: @escaping (String) async -> Bool,
         onCancel: (() -> Void)? = nil) {
        self.label = label; self.action = action; self.onSave = onSave; self.onCancel = onCancel
        _value = State(initialValue: initial)
    }

    var body: some View {
        HStack(spacing: 8) {
            TextField(onCancel == nil ? "Something this channel should remember" : "", text: $value)
                .wovenInput().accessibilityLabel(label).focused($focused)
                .onChange(of: value) { _, text in if text.count > 1000 { value = String(text.prefix(1000)) } }
                .onSubmit { save() }.onExitCommand { onCancel?() }
            Button(saving ? "Saving…" : action) { save() }
                .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let onCancel { Button("Cancel", action: onCancel) }
        }
        .disabled(saving)
        .task {
            // The field has to be in the window before it can take focus.
            guard onCancel != nil else { return }
            await Task.yield()
            focused = true
        }
    }

    private func save() {
        guard !saving, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        saving = true
        Task {
            if await onSave(value), onCancel == nil { value = "" }
            saving = false
        }
    }
}
