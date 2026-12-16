import SwiftUI
import WovenProtocol

/// Settings → MCP: Woven MCP, the tools Woven Matter gives agents, and the MCP
/// gateway, the MCP servers the person sets up once for every agent.
struct SettingsMCPView: View {
    @Bindable var model: ApplicationModel
    @Bindable var gateway: MCPGatewayModel
    var reservesRailControlSpace = false
    var onBack: () -> Void
    var onOpenWovenMCP: () -> Void
    var onOpenGateway: () -> Void

    var body: some View {
        SettingsPage(title: "MCP", reservesRailControlSpace: reservesRailControlSpace, onBack: onBack) {
            VStack(spacing: 2) {
                SettingsDestinationRow(
                    title: "Woven MCP",
                    detail: "Agent tools, connected apps, channels, and outside access.",
                    icon: { LucideIcon(glyph: .plug, size: 15) },
                    action: onOpenWovenMCP
                )
                SettingsDestinationRow(
                    title: "MCP Gateway",
                    detail: "MCP servers you set up once for every agent.",
                    status: gateway.summary,
                    statusTone: gateway.settings?.isEnabled == true ? .good : .neutral,
                    icon: { LucideIcon(glyph: .arrowLeftRight, size: 15) },
                    action: onOpenGateway
                )
            }
        }
        .task {
            gateway.attach(model.settings.server)
            await gateway.refresh()
        }
    }
}

/// The gateway as this Mac's server reports it, and the changes the page makes.
@MainActor
@Observable
final class MCPGatewayModel {
    private(set) var settings: MCPGatewaySettings?
    /// Changes still being made; several can run at once.
    private var working = 0
    var busy: Bool { working > 0 }
    /// The server whose sign-in is waiting for the browser.
    private(set) var signingIn: String?
    var error: String?
    @ObservationIgnored private weak var server: ServerConnection?

    func attach(_ server: ServerConnection?) { self.server = server }

    var summary: String? {
        guard let settings else { return nil }
        guard settings.isEnabled else { return "Off" }
        let count = settings.servers.filter(\.server.isEnabled).count
        return count == 1 ? "1 server" : "\(count) servers"
    }

    /// Asks each server again; the page stays usable meanwhile.
    func refresh() async { _ = await perform(GetMCPGateway(), blocking: false) }

    func setEnabled(_ enabled: Bool) async { await change(SetMCPGatewayEnabled(isEnabled: enabled)) }

    func save(_ request: SaveGatewayServer) async -> Bool { await change(request) }

    func remove(_ name: String) async { await change(RemoveGatewayServer(name: name)) }

    func setServer(_ server: GatewayServer, enabled: Bool) async {
        var changed = server
        changed.isEnabled = enabled
        await change(SaveGatewayServer(server: changed, replacing: server.name))
    }

    func signOut(_ name: String) async { await change(SignOutGatewayServer(name: name)) }

    @ObservationIgnored private var signInGeneration = 0
    @ObservationIgnored private var requests = 0
    @ObservationIgnored private var applied = 0

    /// Opens the server's sign-in page, then waits for the browser to come back.
    func signIn(_ name: String, open: (URL) -> Void) async {
        guard signingIn == nil, let server, server.isConnected else { return }
        signInGeneration += 1
        let generation = signInGeneration
        signingIn = name
        defer { if generation == signInGeneration { signingIn = nil } }
        do {
            let page = try await server.call(StartGatewaySignIn(name: name))
            guard generation == signInGeneration, let url = URL(string: page.authorizationURL) else { return }
            open(url)
            let signedIn = try await server.call(FinishGatewaySignIn(name: name))
            guard generation == signInGeneration else { return }
            requests += 1
            applied = requests
            settings = signedIn
            error = nil
        } catch {
            guard generation == signInGeneration else { return }
            self.error = error.localizedDescription
        }
    }

    /// Stops the sign-in, so the browser coming back saves nothing; signing
    /// in again starts afresh.
    func cancelSignIn() {
        signInGeneration += 1
        if let name = signingIn, let server { Task { _ = try? await server.call(CancelGatewaySignIn(name: name)) } }
        signingIn = nil
    }

    /// Makes a change, then asks the servers again, since a new key or
    /// address can change how they answer.
    @discardableResult
    private func change<R: Request>(_ request: R) async -> Bool where R.Reply == MCPGatewaySettings {
        let changed = await perform(request)
        if changed { Task { await refresh() } }
        return changed
    }

    @discardableResult
    private func perform<R: Request>(_ request: R, blocking: Bool = true) async -> Bool where R.Reply == MCPGatewaySettings {
        guard let server, server.isConnected else {
            error = ClientError.notConnected.localizedDescription
            return false
        }
        if blocking { working += 1 }
        defer { if blocking { working -= 1 } }
        requests += 1
        let number = requests
        do {
            let reply = try await server.call(request)
            // A slow probe that started before a change must not undo it.
            guard number > applied else { return true }
            applied = number
            settings = reply
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

/// Settings → MCP → MCP Gateway.
struct SettingsMCPGatewayView: View {
    @Bindable var model: ApplicationModel
    @Bindable var gateway: MCPGatewayModel
    var reservesRailControlSpace = false
    var onBack: () -> Void
    /// The form open now: a new server or an edit.
    @State private var draft: GatewayDraft?
    /// The found servers open in a form of their own to enter their values,
    /// by found server, so adding one leaves the form above as it is.
    @State private var foundDrafts: [String: GatewayDraft] = [:]
    @State private var removing: String?
    @Environment(\.openURL) private var openURL

    private var settings: MCPGatewaySettings? { gateway.settings }

    var body: some View {
        SettingsPage(
            title: "MCP Gateway",
            detail: "MCP servers you set up and sign in to once. Every agent Woven Matter runs gets them, and keys and sign-ins stay in Woven Matter.",
            reservesRailControlSpace: reservesRailControlSpace,
            backTitle: "MCP",
            onBack: onBack
        ) {
            if let settings {
                SettingsSection {
                    SettingsToggleRow(
                        title: "Give agents these servers",
                        isOn: Binding(get: { settings.isEnabled }, set: { value in Task { await gateway.setEnabled(value) } })
                    )
                    .disabled(gateway.busy)
                }
                serversSection(settings)
                if !settings.found.isEmpty { foundSection(settings) }
            } else if gateway.error == nil {
                SettingsEmpty("Loading…")
            }
            if let error = gateway.error { SettingsError(error) }
        }
        .task {
            gateway.attach(model.settings.server)
            await gateway.refresh()
        }
        .confirmationDialog(
            "Remove \(removing ?? "")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let name = removing { Task { await gateway.remove(name) } }
                removing = nil
            }
        } message: {
            Text("Agents stop getting it, and its keys and sign-in are forgotten on every machine.")
        }
    }

    // MARK: Servers

    private func serversSection(_ settings: MCPGatewaySettings) -> some View {
        SettingsSection(title: "Servers") {
            if settings.servers.isEmpty, draft?.replacing == nil, draft == nil {
                SettingsEmpty("No servers yet.")
            }
            ForEach(settings.servers) { state in
                if let draft, draft.replacing == state.server.name {
                    GatewayServerForm(draft: binding(draft), busy: gateway.busy, onSave: save, onCancel: { self.draft = nil })
                } else {
                    serverRow(state)
                }
            }
            if let draft, draft.replacing == nil {
                GatewayServerForm(draft: binding(draft), busy: gateway.busy, onSave: save, onCancel: { self.draft = nil })
            } else if draft == nil {
                Button { draft = GatewayDraft() } label: { ChannelSettingsActionLabel(title: "Add server", glyph: .plus) }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .padding(.top, 4)
            }
        }
    }

    private func serverRow(_ state: GatewayServerState) -> some View {
        let server = state.server
        return SettingsRow(title: server.name, detail: GatewayDraft.address(of: server.transport)) {
            status(state)
            Menu {
                Button("Edit") { draft = GatewayDraft(server: server) }
                Button(server.isEnabled ? "Turn off" : "Turn on") {
                    Task { await gateway.setServer(server, enabled: !server.isEnabled) }
                }
                if state.signIn == .signedIn {
                    Button("Sign out") { Task { await gateway.signOut(server.name) } }
                }
                Divider()
                Button("Remove…", role: .destructive) { removing = server.name }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("\(server.name) options")
        }
        .disabled(gateway.busy)
    }

    @ViewBuilder
    private func status(_ state: GatewayServerState) -> some View {
        let server = state.server
        let missing = server.transport.values.contains { $0.isSecret && !$0.isSaved }
        if !server.isEnabled {
            SettingsStatus("Off")
        } else if missing {
            Button("Add key") { draft = GatewayDraft(server: server) }
                .buttonStyle(SettingsQuietButtonStyle())
        } else if gateway.signingIn == server.name {
            HStack(spacing: 8) {
                SettingsStatus("Waiting for browser")
                Button("Cancel") { gateway.cancelSignIn() }
                    .buttonStyle(SettingsQuietButtonStyle())
            }
        } else {
            switch state.signIn {
            case .signedIn: SettingsStatus("Signed in", tone: .good)
            case .signedOut:
                Button("Sign in") { Task { await gateway.signIn(server.name) { openURL($0) } } }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .disabled(gateway.signingIn != nil)
            case .refused: SettingsStatus("Key refused", tone: .warning)
            case .unreachable: SettingsStatus("Not reachable", tone: .warning)
            case .noSignIn, nil: SettingsStatus("Ready", tone: .good)
            }
        }
    }

    // MARK: Found in agents

    private func foundSection(_ settings: MCPGatewaySettings) -> some View {
        SettingsSection(title: "Found in your agents", detail: "Servers your agents on this Mac load from their own settings.") {
            ForEach(settings.found) { found in
                if let foundDraft = foundDrafts[found.id] {
                    GatewayServerForm(
                        draft: Binding(get: { foundDrafts[found.id] ?? foundDraft }, set: { foundDrafts[found.id] = $0 }),
                        busy: gateway.busy,
                        onSave: { saveFound(found.id, $0) },
                        onCancel: { foundDrafts[found.id] = nil }
                    )
                } else {
                    SettingsRow(title: found.server.name, detail: foundDetail(found)) {
                        Button("Add") { add(found) }
                            .buttonStyle(SettingsQuietButtonStyle())
                    }
                }
            }
        }
    }

    private func foundDetail(_ found: FoundGatewayServer) -> String {
        var parts = [found.agents.joined(separator: ", ")]
        if let project = found.project { parts.append("Only in " + (project as NSString).lastPathComponent) }
        parts.append(GatewayDraft.address(of: found.server.transport))
        return parts.joined(separator: " · ")
    }

    /// Adds a found server at once, or opens it in its own form when it has
    /// values to enter.
    private func add(_ found: FoundGatewayServer) {
        var server = found.server
        server.isEnabled = true
        if found.valuesToEnter.isEmpty {
            Task { _ = await gateway.save(SaveGatewayServer(server: server)) }
        } else {
            foundDrafts[found.id] = GatewayDraft(server: server, isNew: true)
        }
    }

    private func saveFound(_ id: String, _ draft: GatewayDraft) {
        Task {
            if await gateway.save(draft.request) { foundDrafts[id] = nil }
        }
    }

    private func save(_ draft: GatewayDraft) {
        Task {
            if await gateway.save(draft.request) { self.draft = nil }
        }
    }

    private func binding(_ current: GatewayDraft) -> Binding<GatewayDraft> {
        Binding(get: { draft ?? current }, set: { draft = $0 })
    }
}

// MARK: The form

/// A server as the form edits it.
struct GatewayDraft: Equatable {
    enum Kind: String, CaseIterable { case url, command }

    struct Value: Equatable, Identifiable {
        let id = UUID()
        var name: String
        var value: String
        var isSecret: Bool
        var isSaved: Bool
    }

    /// The server being edited, nil for a new one.
    var replacing: String?
    var name = ""
    var kind = Kind.url
    var url = ""
    var command = ""
    var values: [Value] = []
    var isEnabled = true
    var clientID = ""
    var clientSecret = ""
    var hasClientSecret = false
    var issuer = ""

    init() {}

    init(server: GatewayServer, isNew: Bool = false) {
        replacing = isNew ? nil : server.name
        name = server.name
        isEnabled = server.isEnabled
        clientID = server.clientID ?? ""
        hasClientSecret = server.hasClientSecret
        issuer = server.issuer ?? ""
        switch server.transport {
        case .http(let url, let headers):
            kind = .url
            self.url = url
            values = headers.map { Value(name: $0.name, value: $0.value, isSecret: $0.isSecret, isSaved: $0.isSaved) }
        case .command(let command, let arguments, let environment):
            kind = .command
            self.command = Self.commandLine([command] + arguments)
            values = environment.map { Value(name: $0.name, value: $0.value, isSecret: $0.isSecret, isSaved: $0.isSaved) }
        }
    }

    var valueTitle: String { kind == .url ? "Header" : "Variable" }

    var canSave: Bool {
        GatewayServer.isValidName(name.trimmingCharacters(in: .whitespaces))
            && !(kind == .url ? url : command).trimmingCharacters(in: .whitespaces).isEmpty
    }

    var request: SaveGatewayServer {
        let filled = values.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
        let stored = filled.map {
            GatewayValue(name: $0.name.trimmingCharacters(in: .whitespaces), value: $0.isSecret ? "" : $0.value, isSecret: $0.isSecret)
        }
        let transport: GatewayTransport
        switch kind {
        case .url:
            transport = .http(url: url.trimmingCharacters(in: .whitespaces), headers: stored)
        case .command:
            let words = Self.words(command)
            transport = .command(command: words.first ?? "", arguments: Array(words.dropFirst()), environment: stored)
        }
        var secrets: [String: String] = [:]
        for value in filled where value.isSecret && !value.value.isEmpty {
            secrets[value.name.trimmingCharacters(in: .whitespaces)] = value.value
        }
        let client = kind == .url ? clientID.trimmingCharacters(in: .whitespaces) : ""
        let trustedIssuer = client.isEmpty ? "" : issuer.trimmingCharacters(in: .whitespaces)
        return SaveGatewayServer(
            server: GatewayServer(name: name.trimmingCharacters(in: .whitespaces), transport: transport, isEnabled: isEnabled,
                                  clientID: client.isEmpty ? nil : client, issuer: trustedIssuer.isEmpty ? nil : trustedIssuer),
            replacing: replacing, secrets: secrets, clientSecret: clientSecret.isEmpty ? nil : clientSecret)
    }

    static func address(of transport: GatewayTransport) -> String {
        switch transport {
        case .http(let url, _): url
        case .command(let command, let arguments, _): commandLine([command] + arguments)
        }
    }

    /// Words as a shell splits them: spaces apart, quotes keeping them together.
    static func words(_ line: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var started = false
        var escaped = false
        for char in line {
            if escaped { current.append(char); escaped = false; continue }
            if char == "\\" && quote != "'" { escaped = true; started = true; continue }
            if let open = quote {
                if char == open { quote = nil } else { current.append(char) }
                continue
            }
            if char == "\"" || char == "'" { quote = char; started = true; continue }
            if char == " " || char == "\t" {
                if started { words.append(current); current = ""; started = false }
                continue
            }
            current.append(char)
            started = true
        }
        if started { words.append(current) }
        return words
    }

    static func commandLine(_ words: [String]) -> String {
        words.map { word in
            word.isEmpty || word.contains(where: { " \t'\"\\$".contains($0) })
                ? "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'" : word
        }.joined(separator: " ")
    }
}

private struct GatewayServerForm: View {
    @Binding var draft: GatewayDraft
    var busy: Bool
    var onSave: (GatewayDraft) -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsField("Name") {
                TextField("name", text: $draft.name)
                    .wovenInput()
            }
            SettingsRow(title: "Connects with") {
                SettingsPicker("Connects with", selection: $draft.kind, options: GatewayDraft.Kind.allCases) {
                    $0 == .url ? "URL" : "Command"
                }
            }
            if draft.kind == .url {
                SettingsField("URL") {
                    // A plain String, so the address shows as text, not a link.
                    TextField(String("https://example.com/mcp"), text: $draft.url)
                        .wovenInput()
                }
            } else {
                SettingsField("Command") {
                    TextField(String("npx -y @modelcontextprotocol/server-memory"), text: $draft.command)
                        .font(.system(size: 12, design: .monospaced))
                        .wovenInput()
                }
            }
            SettingsField(draft.kind == .url ? "Headers" : "Environment") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach($draft.values) { $value in
                        HStack(spacing: 8) {
                            TextField("Name", text: $value.name)
                                .wovenInput()
                                .frame(width: 170)
                            if value.isSecret {
                                SecureField(value.isSaved ? "Saved" : "Value", text: $value.value)
                                    .wovenInput()
                                    .privacySensitive()
                            } else {
                                TextField("Value", text: $value.value)
                                    .wovenInput()
                            }
                            Toggle("Secret", isOn: $value.isSecret)
                                .toggleStyle(.checkbox)
                                .font(.settingsSecondary)
                                .fixedSize()
                            Button { draft.values.removeAll { $0.id == value.id } } label: { LucideIcon(glyph: .trash, size: 13) }
                                .buttonStyle(SettingsQuietButtonStyle())
                                .accessibilityLabel("Remove \(value.name)")
                        }
                    }
                    Button {
                        draft.values.append(.init(name: "", value: "", isSecret: true, isSaved: false))
                    } label: { ChannelSettingsActionLabel(title: "Add \(draft.valueTitle.lowercased())", glyph: .plus) }
                        .buttonStyle(SettingsQuietButtonStyle())
                }
            }
            if draft.kind == .url {
                SettingsSummaryRow("OAuth client", value: draft.clientID.isEmpty ? "Registered automatically" : draft.clientID) {
                    SettingsField("Client ID") {
                        TextField("Only for servers that take a client you registered with them", text: $draft.clientID)
                            .wovenInput()
                    }
                    SettingsField("Client secret") {
                        SecureField(draft.hasClientSecret ? "Saved" : "Optional", text: $draft.clientSecret)
                            .wovenInput()
                            .privacySensitive()
                    }
                    SettingsField("Sign-in server") {
                        TextField("Only when it isn't on the server's own address", text: $draft.issuer)
                            .wovenInput()
                    }
                }
            }
            HStack(spacing: 8) {
                Button(draft.replacing == nil ? "Add server" : "Save") { onSave(draft) }
                    .buttonStyle(WovenPrimaryButtonStyle())
                    .disabled(!draft.canSave || busy)
                Button("Cancel", action: onCancel)
                    .buttonStyle(SettingsQuietButtonStyle())
            }
        }
        .padding(.vertical, 8)
    }
}
