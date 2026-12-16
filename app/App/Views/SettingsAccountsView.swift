import SwiftUI

/// The one place for provider sign-ins and API keys. Each machine keeps its own; this
/// page manages the selected machine's. The ChatGPT, Claude and Grok subscriptions are
/// the Codex, Claude Code and Grok Build sign-ins there, which their agent pages show too.
struct SettingsAccountsView: View {
    @Bindable var model: ApplicationModel
    /// A machine ID, or "global" for this Mac.
    var initialScope = "global"
    var reservesRailControlSpace = false
    var backTitle = "Settings"
    var onBack: () -> Void
    @State private var machineID: String?
    @State private var connectedProvider: String?

    private var agent: AgentSettingsStore { model.connections }
    /// The chat-settings scope whose web search choice this page edits: this Mac's
    /// is the one for every machine; another machine's is its own.
    private var searchScope: String {
        guard let machineID, machineID != model.thisMachineID else { return "global" }
        return machineID
    }

    var body: some View {
        SettingsPage(
            title: "Subscriptions & API Keys",
            detail: SignInMachinePicker.pageDetail,
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: backTitle,
            onBack: onBack
        ) {
            SettingsRow(title: SignInMachinePicker.title) {
                SettingsPicker(SignInMachinePicker.title,
                               selection: Binding(get: { machineID ?? "" }, set: { select($0) }),
                               options: SignInMachinePicker.options(model.machines.machines, selected: machineID)) { id in
                    SignInMachinePicker.label(id, machines: model.machines.machines, channelMachines: model.channels.channelMachines)
                }
            }
            .disabled(agent.busy)
            SettingsSection(title: "Model providers") {
                SettingsConnectionsView(model: model, machineID: machineID, focus: .providers, embedded: true,
                                        onConnected: accountConnected)
                if let provider = connectedProvider {
                    SettingsRow(title: "Account added", detail: "Choose models if you also want to use it for chat.") {
                        Button("Choose chat models") {
                            model.navigation.pendingDefaultAgentModelProvider = provider
                            model.navigation.pendingDefaultAgentSettingsScope = agent.inherits ? "global" : agent.scope
                        }
                        .buttonStyle(SettingsQuietButtonStyle())
                    }
                }
            }
            SettingsSection(title: "Web search", detail: "Pi Durable uses the selected provider.") {
                SettingsConnectionsView(model: model, machineID: machineID, focus: .webSearch, embedded: true)
                if agent.inherits {
                    SettingsNote("This device follows the provider chosen for All devices. To choose here, turn off Use shared chat settings on its Pi Durable page.")
                }
            }
            SettingsSection(title: "Local model servers") {
                LocalModelServerConnections(agent: agent, machineID: machineID)
                    .id(machineID)
            }
        }
        .task(id: initialScope) { select(initialScope == "global" ? model.thisMachineID ?? "" : initialScope) }
        .onDisappear { agent.cancel() }
    }

    private func select(_ id: String) {
        connectedProvider = nil
        machineID = id.isEmpty ? nil : id
        agent.changeScope(searchScope)
        agent.loadAccounts(on: machineID)
    }

    private func accountConnected(_ id: String) {
        connectedProvider = id
        agent.loadCatalog(includeAllModels: false)
    }
}

/// Settings → Subscriptions & API Keys' "Sign in on" picker: this Mac, then the
/// other machines, each by name.
enum SignInMachinePicker {
    static let title = "Sign in on"
    static let pageDetail = "Used by Pi Durable and channels on the selected device. ChatGPT, Claude, and Grok are the Codex, Claude Code, and Grok Build sign-ins there, for those agents too. OpenCode signs in on its own page. Usage limits shows the accounts signed in on all your machines."
    /// Marks the machine whose channels use its sign-ins.
    static let channelsMark = "Channels"

    /// Machine IDs in picker order. A selected machine stays listed while the list loads.
    static func options(_ machines: [Machine], selected: String?) -> [String] {
        var ids = machines.map(\.id)
        if let selected, !ids.contains(selected) { ids.append(selected) }
        return ids.isEmpty ? [""] : ids
    }

    static func label(_ id: String, machines: [Machine], channelMachines: [String]) -> String {
        guard let machine = machines.first(where: { $0.id == id }) else { return "This Mac" }
        let name = machine.isThisMachine ? "This Mac (\(machine.name))" : machine.name
        return channelMachines.contains(machine.id) ? "\(name) · \(channelsMark)" : name
    }
}

/// Used where a screen points at the account list: this Mac's, or another machine's.
struct ManageAccountsLink: View {
    /// nil is this Mac.
    var machineID: String? = nil
    var body: some View {
        Button("Manage subscriptions and keys") {
            NotificationCenter.default.post(name: .init("wovenmatter.open-connections"), object: machineID ?? "global")
        }.buttonStyle(SettingsQuietButtonStyle())
    }
}
