import SwiftUI

/// Settings → Bots: what the bots call the user, and the Forum they share.
struct SettingsBotsYouAndForum: View {
    @Bindable var bots: BotsStore

    var body: some View {
        if bots.isConnected {
            SettingsBotsUserName(bots: bots)
            if let forum = bots.forum { forumSection(forum) }
        }
    }

    private func forumSection(_ forum: PiBotForumState) -> some View {
        let active = forum.activeBotIDs.count
        return SettingsSection(title: "Forum", detail: "One channel in the sidebar where you and your bots talk together.") {
            SettingsToggleRow(
                title: "Pause the Forum",
                detail: "Stops bots' Forum replies and holds new posts. On resume each bot catches up.",
                isOn: Binding(get: { bots.forum?.paused == true }, set: { paused in Task { await bots.setForumPaused(paused) } })
            )
            SettingsSummaryRow("Bots in the Forum", value: "\(active) of \(forum.bots.count)") {
                ForumMemberSwitches(bots: bots)
                SettingsNote("A bot that is in sees every post. Switched out, it sees none and leaves its threads.")
            }
        }
    }
}

/// One value, kept with the bots: every bot is told it, and your first bot asks
/// for it when it greets you.
private struct SettingsBotsUserName: View {
    @Bindable var bots: BotsStore
    /// The field's text while it differs from what is saved.
    @State private var draft: String?
    @State private var saving = false

    private var text: String { draft ?? bots.userName }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var changed: Bool { trimmed != bots.userName }

    var body: some View {
        SettingsSection {
            SettingsRow(title: "Your name",
                        detail: "What your bots call you. Your first bot asks for it, and any bot saves it when you tell it.") {
                TextField(text: Binding(get: { text }, set: { draft = String($0.prefix(80)) }),
                          prompt: Text(verbatim: "Your name")) { Text("Your name") }
                    .labelsHidden()
                    .wovenInput()
                    .frame(width: 220)
                    .onSubmit { save() }
                Button("Save") { save() }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .disabled(!changed || saving)
            }
        }
    }

    private func save() {
        guard changed, !saving else { return }
        let name = trimmed
        saving = true
        Task {
            if await bots.setUserName(name) { draft = nil }
            saving = false
        }
    }
}
