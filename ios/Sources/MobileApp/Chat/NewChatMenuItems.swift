import SwiftUI

/// New Chat, as a native menu's items: Quick Chat first, then each connected
/// machine under its own name with its agents, an offline one's agents off.
/// Choosing one shows the new chat on the tab the person is on.
struct NewChatMenuItems: View {
    @Bindable var model: MobileModel

    private var app: ApplicationModel { model.app }

    var body: some View {
        Button { model.newChat(.quickChat) } label: {
            Label { Text("Quick Chat") } icon: { harnessImage(.defaultAgent) }
        }
        .accessibilityIdentifier("new-chat-quick-chat")
        ForEach(app.machines.connectedMachines) { machine in
            let agents = app.workspace.agents(on: machine.id)
            if !agents.isEmpty {
                let name = app.settings.deviceName(of: machine)
                Section(machine.isOnline ? name : "\(name) · Offline") {
                    ForEach(agents) { agent in
                        Button {
                            model.newChat(ChatTarget(runtime: agent.runtimeKind.runtime, machineID: machine.id))
                        } label: {
                            Label { Text(agent.displayName) } icon: { harnessImage(agent.runtimeKind) }
                        }
                        .disabled(!machine.isOnline)
                        .accessibilityIdentifier("new-chat-\(agent.id)")
                    }
                }
            }
        }
    }
}
