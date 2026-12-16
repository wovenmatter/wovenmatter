import SwiftUI
import AppKit
import WovenProtocol

enum ConnectionSettingsFocus {
    case providers, webSearch

    var title: String {
        switch self {
        case .providers: "Connect Model Providers"
        case .webSearch: "Add Web Search"
        }
    }

    var detail: String {
        switch self {
        case .providers: "Sign in or add API keys for one or more providers."
        case .webSearch: "Add an Exa, Brave, or Firecrawl API key so Pi Durable can search the web."
        }
    }
}

struct SettingsConnectionsView: View {
    @Bindable var model: ApplicationModel
    /// The machine whose accounts the rows show and act on; nil is this Mac.
    var machineID: String? = nil
    var initialScope = "global"
    var focus: ConnectionSettingsFocus = .providers
    var embedded = false
    var onConnected: ((String) -> Void)?
    @State private var keyDrafts: [String: String] = [:]
    @State private var expandedKeyFolds: [String: Bool] = [:]
    @State private var answer = ""
    @State private var removal: SubscriptionRemoval?
    /// A subscription sign-in that would replace its harness's API key sign-in, waiting for the person to confirm it.
    @State private var replacing: String?
    @Environment(\.wovenTheme) private var theme
    private var agent: AgentSettingsStore { model.connections }
    private var target: String? { machineID ?? model.thisMachineID }
    private var connections: MachineProviderConnections { agent.connections(on: target) }
    /// A sign-in in progress on this page's machine.
    private var signInProvider: String? { agent.signInMachineID == target ? agent.signInProvider : nil }

    var body: some View {
        focusedContent(focus)
        .disclosureGroupStyle(SettingsDisclosureGroupStyle())
        .task(id: target) { if !embedded { agent.changeScope(initialScope) }; agent.loadAccounts(on: target) }
        .onDisappear { if !embedded { agent.cancel() } }
        // A key or answer typed for one machine is never saved to another.
        .onChange(of: target) { _, _ in keyDrafts = [:]; expandedKeyFolds = [:]; answer = "" }
        .onChange(of: agent.signInOutcome) { _, outcome in
            guard focus == .providers, let outcome, outcome.error == nil,
                  outcome.notice?.hasPrefix("Connected.") == true else { return }
            onConnected?(outcome.provider)
        }
        .confirmationDialog(removal.map { "Remove your \($0.name) sign-in from \(placeName)?" } ?? "",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { removal in
            Button("Remove", role: .destructive) {
                Task { await agent.removeAccount(removal.accountID, provider: removal.provider, on: target) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { removal in
            Text("This also signs \(removal.harness) out on \(placeName). \(removal.harness), Pi Durable and channels there stop using it until you sign in again.")
        }
    }

    /// The selected machine as a sentence names it.
    private var placeName: String {
        guard let target, let machine = model.machines.machine(id: target), !machine.isThisMachine else { return "this Mac" }
        return machine.name
    }

    private func focusedContent(_ focus: ConnectionSettingsFocus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if embedded {
                connectionRows(focus)
            } else {
                // The guided setup window groups its rows on a surface; settings pages don't.
                VStack(alignment: .leading, spacing: 2) { connectionRows(focus) }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(theme.palette.themeWhisper)
                    .clipShape(DesktopShapes.card)
            }
            if signInProvider == nil, let notice = agent.notice { SettingsNote(notice) }
            if signInProvider == nil, let error = agent.error { SettingsError(error) }
            if agent.busy && signInProvider == nil {
                ProgressView().controlSize(.small)
            }
        }
    }

    @ViewBuilder private func connectionRows(_ focus: ConnectionSettingsFocus) -> some View {
        if focus == .providers {
            providerRows
        } else {
            ForEach(ProviderConnectionID.searchProviders) { provider in searchRow(provider) }
        }
    }

    private var providerRows: some View {
        Group {
            providerRow("OpenAI", ids: ["openai-codex", "openai"]) {
                subscriptionContent("openai-codex", title: "ChatGPT subscription")
                apiKeyFold("openai", title: "Use an OpenAI API key")
            }
            providerRow("Anthropic", ids: ["claude-subscription", "anthropic"]) {
                subscriptionContent("claude-subscription", title: "Claude subscription")
                apiKeyFold("anthropic", title: "Use a Claude API key")
            }
            providerRow("Grok · xAI", ids: ["xai", "xai-api"]) {
                subscriptionContent("xai", title: "Grok subscription")
                apiKeyFold("xai-api", title: "Use an xAI API key")
            }
            providerRow("OpenRouter", ids: ["openrouter"]) { apiKeyContent("openrouter") }
            providerRow("OpenCode", ids: ["opencode-go"]) { apiKeyContent("opencode-go") }
        }
    }

    private func providerRow<Content: View>(_ title: String, ids: [String], @ViewBuilder content: () -> Content) -> some View {
        let accounts = ids.flatMap { connections.accounts[$0] ?? [] }
        // A saved label is not proof of access: a Claude profile still needs its native sign-in.
        let usable = ids.contains { connections.availableModelProviderIDs.contains($0) }
        // A subscription whose harness's sign-in has ended asks for a new one; one its harness
        // did not answer for is asked again.
        let states = accounts.isEmpty ? connections.providers.filter { ids.contains($0.id) }.compactMap(\.state) : []
        let problem: String? = states.contains(.needsReconnect) ? "Sign-in ended" : states.contains(.couldNotCheck) ? "Couldn't check" : nil
        return SettingsSummaryRow(
            title,
            value: problem ?? (accounts.isEmpty ? "Not connected" : accounts.map(\.label).joined(separator: " · ")),
            tone: usable ? .good : accounts.isEmpty && problem == nil ? .neutral : .warning,
            content: content
        )
    }

    /// The selected provider is chosen on its own row, next to its key.
    private func searchRow(_ provider: ProviderConnectionID) -> some View {
        let hasKey = !(connections.accounts[provider.id] ?? []).isEmpty
        let selected = agent.configuration.searchProvider == provider.id
        return HStack(alignment: .top, spacing: 12) {
            if embedded {
                Button {
                    var config = agent.configuration
                    config.searchProvider = provider.id
                    agent.configuration = config
                } label: {
                    WovenRadioMark(selected: selected)
                        .frame(width: 20, height: SettingsMetrics.rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(agent.inherits)
                .accessibilityLabel("Use \(provider.name) for web search")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            SettingsSummaryRow(
                provider.name,
                value: hasKey ? "Key saved" : "Not set",
                tone: hasKey ? .good : .neutral
            ) {
                apiKeyContent(provider.id)
            }
        }
    }

    private func apiKeyFold(_ id: String, title: String) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedKeyFolds[id] ?? !(connections.accounts[id] ?? []).isEmpty },
            set: { expandedKeyFolds[id] = $0 }
        )) {
            apiKeyContent(id).padding(.top, 4)
        } label: {
            Text(title).font(.settingsBody).foregroundStyle(WovenPalette.mutedForeground)
        }
    }

    /// A subscription is the sign-in of the harness that owns it on that machine (Codex,
    /// Claude Code, Grok Build): signing in, reconnecting to another account and removing it
    /// all change how that harness is signed in there.
    private func subscriptionContent(_ id: String, title: String) -> some View {
        let stored = connections.accounts[id] ?? []
        let accounts = stored.filter(\.isSelected) + stored.filter { !$0.isSelected }
        let status = connections.providers.first { $0.id == id }
        let harness = ProviderConnectionID(rawValue: id)?.harness
        return VStack(alignment: .leading, spacing: 6) {
            SettingsRow(title: title, detail: subscriptionDetail(id, state: status?.state, harness: harness, signedIn: !accounts.isEmpty)) {
                if accounts.isEmpty { subscriptionAction(id, state: status?.state, harness: harness) }
            }
            ForEach(accounts) { account in
                SettingsRow(title: account.label) {
                    Button("Reconnect") { Task { await agent.reconnectAccount(account.id, provider: id, on: target) } }
                    Button("Remove") {
                        removal = SubscriptionRemoval(provider: id, accountID: account.id, name: subscriptionName(id),
                                                      harness: harness?.displayName ?? "the harness")
                    }
                }.buttonStyle(SettingsQuietButtonStyle()).disabled(agent.busy)
            }
            if accounts.isEmpty, let message = status?.message { SettingsNote(message) }
            if let harness {
                SettingsNote("\(subscriptionName(id)) uses the \(harness.displayName) sign-in on each device, so a change here also changes \(harness.displayName) there.")
            }
            signInStatus(id)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func subscriptionName(_ id: String) -> String {
        switch ProviderConnectionID(rawValue: id) {
        case .chatGPT: "ChatGPT"
        case .grok: "Grok"
        case .claudeSubscription: "Claude"
        default: id
        }
    }

    private func subscriptionDetail(_ id: String, state: SignIn.State?, harness: AgentRuntimeKind?, signedIn: Bool) -> String {
        let name = harness?.displayName ?? "its harness"
        if signedIn { return "Signed in with \(name)" }
        if state == .notInstalled { return "\(name) is not installed" }
        if state == .needsReconnect { return "Sign-in ended" }
        if state == .couldNotCheck { return "Couldn't check \(name)" }
        if state == .apiKeyOnly { return "\(name) uses an API key" }
        if state == .signedOut { return "Not signed in" }
        return connections.connectionLabel(id)
    }

    /// Sign in, sign in again, check again (beside signing in), or install the harness first. Signing in where the
    /// harness uses an API key replaces that sign-in, so it is confirmed first.
    @ViewBuilder private func subscriptionAction(_ id: String, state: SignIn.State?, harness: AgentRuntimeKind?) -> some View {
        if state == .notInstalled, let harness, let target {
            let installing = model.machines.operation(harness, on: target) == .install
            Button(installing ? "Installing…" : "Install \(harness.displayName)") { model.machines.install(harness, on: target) }
                .buttonStyle(SettingsQuietButtonStyle())
                .disabled(installing || model.machines.isMaintaining(harness, on: target))
        } else {
            if state == .couldNotCheck {
                Button("Retry") { agent.loadAccounts(on: target) }
                    .buttonStyle(SettingsQuietButtonStyle()).disabled(agent.busy)
            }
            let name = subscriptionName(id), harnessName = harness?.displayName ?? "its harness"
            Button(state == .needsReconnect ? "Sign in again" : "Sign in with \(name)") {
                if state == .apiKeyOnly { replacing = id } else { agent.signIn(id, on: target) }
            }
            .buttonStyle(SettingsQuietButtonStyle()).disabled(agent.busy)
            .confirmationDialog("Sign \(harnessName) in with \(name) on \(placeName)?",
                                isPresented: Binding(get: { replacing == id }, set: { if !$0 { replacing = nil } }),
                                titleVisibility: .visible) {
                Button("Sign in with \(name)") { agent.signIn(id, on: target) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("\(harnessName) there is signed in with an API key. Signing in with \(name) replaces that sign-in, so \(harnessName) uses your \(name) subscription instead.")
            }
        }
    }

    /// Each provider keeps one key: Remove it to add another.
    private func apiKeyContent(_ id: String) -> some View {
        let accounts = connections.accounts[id] ?? []
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(accounts) { account in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(account.createdAt.map { "Added " + eventTime($0) } ?? "Existing connection")
                            .font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
                        HStack {
                            Spacer()
                            Button("Remove") { Task { await agent.removeAccount(account.id, provider: id, on: target) } }
                        }.buttonStyle(SettingsQuietButtonStyle()).disabled(agent.busy)
                    }
                } label: {
                    HStack {
                        Text(account.label)
                        Spacer()
                        Text("Credential saved").font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
                    }
                }
            }
            if accounts.isEmpty {
                keyEntry(id)
            }
            signInStatus(id)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func signInStatus(_ id: String) -> some View {
        if signInProvider == id { signInSection }
        else { completedSignInSection(for: id) }
    }

    private func keyEntry(_ id: String) -> some View {
        HStack {
            SecureField("Add API key", text: Binding(get: { keyDrafts[id] ?? "" }, set: { keyDrafts[id] = $0 }))
                .wovenInput().accessibilityLabel("\(id) API key")
            Button("Save key") {
                Task { @MainActor in
                    guard await agent.saveKey(keyDrafts[id] ?? "", provider: id, on: target) else { return }
                    keyDrafts[id] = nil
                    if let onConnected, ProviderConnectionID(rawValue: id)?.isSearchProvider != true { onConnected(id) }
                    else { agent.loadAccounts(on: target) }
                }
            }.disabled((keyDrafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.buttonStyle(SettingsQuietButtonStyle()).disabled(agent.busy)
    }
    private var signInSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSignInHandoff(url: agent.signInURL, code: agent.signInURL == nil ? nil : agent.signInCode)
            if let prompt = agent.prompt {
                Text(prompt).font(.settingsBody)
                HStack { TextField("Authorization code or redirect URL", text: $answer).wovenInput(); Button("Continue") { agent.respond(answer); answer = "" } }
            }
            if agent.error == nil, let notice = agent.notice { SettingsNote(notice) }
            if let error = agent.error { SettingsError(error) }
            if agent.busy {
                HStack { ProgressView().controlSize(.small); Text(agent.signInURL == nil ? "Preparing sign-in…" : "Waiting for sign-in…"); Button("Cancel") { agent.cancel() } }
            }
        }.buttonStyle(SettingsQuietButtonStyle())
    }
    @ViewBuilder
    private func completedSignInSection(for provider: String) -> some View {
        if let outcome = agent.signInOutcome, outcome.provider == provider {
            if let notice = outcome.notice { SettingsNote(notice) }
            if let error = outcome.error { SettingsError(error) }
        }
    }

}

/// A subscription waiting for the person to confirm its removal.
private struct SubscriptionRemoval: Hashable {
    let provider: String
    let accountID: String
    /// "ChatGPT", "Claude" or "Grok".
    let name: String
    /// The harness it signs out too.
    let harness: String
}
