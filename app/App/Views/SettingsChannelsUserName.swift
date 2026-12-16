import SwiftUI

/// One value, kept with the channels: every channel is told it, and your first channel asks
/// for it when it greets you.
struct SettingsChannelsUserName: View {
    @Bindable var channels: ChannelsStore
    /// The field's text while it differs from what is saved.
    @State private var draft: String?
    @State private var saving = false

    private var text: String { draft ?? channels.userName }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var changed: Bool { trimmed != channels.userName }

    var body: some View {
        SettingsSection {
            SettingsRow(title: "Your name",
                        detail: "What your channels call you. Your first channel asks for it, and any channel saves it when you tell it.") {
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
            if await channels.setUserName(name) { draft = nil }
            saving = false
        }
    }
}
