import SwiftUI

/// Settings → Bots → Resources: the memory every bot shares, each bot's memory, and one disk
/// cap. On a Mac they size the VM; on Linux, the engine's slice and disk image.
struct SettingsBotsResourcesView: View {
    @Bindable var bots: BotsStore
    var reservesRailControlSpace = false
    let onBack: () -> Void
    @State private var draft: BotResourceSettings?
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        SettingsPage(title: "Resource limits", detail: bots.hostMachine.map { "How much of \($0.isThisMachine ? "this Mac" : $0.name) your bots may use." },
                     reservesRailControlSpace: reservesRailControlSpace, backTitle: "Bots", onBack: onBack) {
            if bots.hostMachine != nil, let capacity = bots.capacity {
                let saved = bots.resources ?? BotResourcePolicy.defaults(for: capacity)
                let settings = draft ?? saved
                rows(settings, capacity)
                SettingsSection {
                    ForEach(Array(BotResourcePolicy.warnings(settings, capacity).enumerated()), id: \.offset) { _, warning in
                        SettingsNote(BotResourcePolicy.text(warning))
                    }
                    HStack(spacing: 8) {
                        if settings != saved {
                            Button(saving ? "Applying…" : "Apply") { apply(settings, capacity) }
                                .buttonStyle(WovenPrimaryButtonStyle())
                                .disabled(saving)
                            Button("Cancel") { draft = nil }
                        } else if saved != BotResourcePolicy.defaults(for: capacity) {
                            Button("Restore defaults") { draft = BotResourcePolicy.defaults(for: capacity) }
                        }
                    }
                    .buttonStyle(SettingsQuietButtonStyle())
                    if let error { SettingsError(error) }
                }
            } else {
                SettingsEmpty(bots.hostMachine == nil ? "That machine isn't connected." : "Loading this machine's memory and disk…")
            }
        }
        .task { await bots.refresh() }
    }

    private func rows(_ settings: BotResourceSettings, _ capacity: BotMachineCapacity) -> some View {
        SettingsSection {
            SettingsRow(title: "Memory for all bots", detail: "\(BotResourcePolicy.format(capacity.memoryBytes)) on this machine") {
                picker("Memory for all bots", selection: settings.poolBytes, choices: BotResourcePolicy.poolChoices(capacity)) { value in
                    var next = settings; next.poolBytes = value
                    // A bot can never have more than the pool.
                    if let pool = value, let perBot = next.perBotBytes, perBot > pool { next.perBotBytes = pool }
                    draft = next
                }
            }
            SettingsRow(title: "Memory for each bot", detail: "The most one bot may take") {
                picker("Memory for each bot", selection: settings.perBotBytes,
                       choices: BotResourcePolicy.perBotChoices(pool: settings.poolBytes, capacity)) { value in
                    var next = settings; next.perBotBytes = value; draft = next
                }
            }
            SettingsRow(title: "Disk for all bots", detail: "\(BotResourcePolicy.format(capacity.diskFreeBytes)) free on this machine") {
                picker("Disk for all bots", selection: settings.diskBytes, choices: BotResourcePolicy.diskChoices(capacity)) { value in
                    var next = settings; next.diskBytes = value; draft = next
                }
            }
        }
    }

    private func picker(_ title: String, selection: Int64?, choices: [Int64], onChange: @escaping @MainActor (Int64?) -> Void) -> some View {
        // A stored value outside today's choices (another machine set it) still shows.
        let options: [Int64?] = [nil] + (choices.contains(selection ?? -1) || selection == nil ? choices : (choices + [selection!]).sorted())
        return SettingsPicker(title, selection: Binding(get: { selection }, set: { onChange($0) }), options: options) {
            BotResourcePolicy.format($0)
        }
    }

    private func apply(_ settings: BotResourceSettings, _ capacity: BotMachineCapacity) {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await bots.setResources(BotResourcePolicy.validated(settings, capacity))
                draft = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}
