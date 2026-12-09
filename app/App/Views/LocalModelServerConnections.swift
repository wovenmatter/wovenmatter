import SwiftUI
import WovenProtocol

struct LocalModelServerConnections: View {
    @Bindable var agent: AgentSettingsStore
    /// The machine whose servers these are.
    let machineID: String?
    /// At most this many servers per machine.
    static let maximumServers = 12
    private var servers: [LocalModelServer] { agent.connections(on: machineID).localServers }
    @State private var error: String?
    @State private var adding = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsNote("OpenAI Responses-compatible servers on this Mac or your Tailscale network.")
            ForEach(servers) { server in
                SettingsSummaryRow(server.name, value: server.models.count == 1 ? "1 model" : "\(server.models.count) models") {
                    LocalModelServerConnectionRow(agent: agent, machineID: machineID, server: server, changed: reload)
                }
            }
            if adding {
                LocalModelServerConnectionRow(agent: agent, machineID: machineID, server: nil) { adding = false; reload() }
            } else if servers.count < Self.maximumServers {
                Button("Add model server") { adding = true }.buttonStyle(SettingsQuietButtonStyle())
            }
            if let error { SettingsError(error) }
        }
        .task { reload() }
    }
    private func reload() {
        Task { do { try await agent.reloadLocalServers(on: machineID); error = nil } catch { self.error = error.localizedDescription } }
    }
}

private struct LocalModelServerConnectionRow: View {
    @Bindable var agent: AgentSettingsStore
    let machineID: String?
    let server: LocalModelServer?
    let changed: () -> Void
    @State private var url = ""
    @State private var key = ""
    @State private var busy = false
    @State private var error: String?
    @State private var verified = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Server URL", text: $url).wovenInput()
                .accessibilityLabel("Local model server URL")
                .disabled(server != nil)
            if server != nil {
                Text("Add a new connection to use a different server URL.").font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
            }
            SecureField(server == nil ? "API key" : "API key · leave empty to keep saved key", text: $key)
                .wovenInput().accessibilityLabel("Local model server API key")
            HStack {
                Button(busy ? "Connecting…" : "Connect") { connect() }
                    .buttonStyle(SettingsQuietButtonStyle()).disabled(busy || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (server == nil && key.isEmpty))
                if let server {
                    Text(verified ? "Connected · \(server.models.count) models" : "Saved · \(server.models.count) models · checked \(server.verifiedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
                    Spacer()
                    Button("Remove") {
                        Task {
                            busy = true
                            defer { busy = false }
                            do { try await agent.removeLocalServer(server, on: machineID); changed() }
                            catch { self.error = error.localizedDescription }
                        }
                    }.buttonStyle(SettingsQuietButtonStyle()).disabled(busy)
                }
            }
            if let error { SettingsError(error) }
            if let server {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Context windows").font(.settingsRow).padding(.top, 6)
                    SettingsNote("Pi Durable compacts a chat before it outgrows its model's context window. Connect again to read what the server reports.")
                    ForEach(server.models, id: \.self) { model in
                        LocalModelContextWindowRow(agent: agent, machineID: machineID, server: server, model: model)
                    }
                }
            }
        }
        .task { url = server?.url ?? "" }
    }
    private func connect() {
        busy = true; error = nil; verified = false
        let enteredURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let enteredKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            do {
                try await agent.connectLocalServer(url: enteredURL, key: enteredKey, replacing: server, on: machineID)
                key = ""; verified = true; changed()
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// One model's context window: what the server reports, or the one set here when it reports
/// none or the wrong one.
private struct LocalModelContextWindowRow: View {
    @Bindable var agent: AgentSettingsStore
    let machineID: String?
    let server: LocalModelServer
    let model: String
    @State private var entry = ""
    @State private var busy = false
    @State private var error: String?
    private var set: Int? { server.contextWindows?[model] }
    private var reported: Int? { server.reportedContextWindows?[model] }
    /// A whole number of tokens, grouped or not ("65,536"); nil for anything else, such as "32k" or "1.5".
    private var entered: Int? {
        let grouping = Set([",", " ", "\u{00A0}", "\u{202F}", "'", Locale.current.groupingSeparator ?? ","])
        let digits = entry.trimmingCharacters(in: .whitespaces).filter { !grouping.contains(String($0)) }
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }
    private var detail: String {
        if set != nil { return reported.map { "Set here · the server reports \($0.formatted()) tokens" } ?? "Set here" }
        if reported != nil { return "Reported by the server" }
        return "Not reported by the server. Enter the context window it serves."
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            SettingsRow(title: model, detail: detail) {
                TextField("Tokens", text: $entry).wovenInput().frame(width: 120)
                    .accessibilityLabel("Context window of \(model) in tokens")
                    .onSubmit { if entered != nil { save(entered) } }
                Button(busy ? "Saving…" : "Save") { save(entered) }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .disabled(busy || entered == nil || entered == server.contextWindow(of: model))
                if set != nil {
                    Button(reported == nil ? "Clear" : "Use reported") { save(nil) }
                        .buttonStyle(SettingsQuietButtonStyle()).disabled(busy)
                }
            }
            if let error { SettingsError(error) }
        }
        .task(id: server.contextWindow(of: model)) { entry = server.contextWindow(of: model).map { $0.formatted() } ?? "" }
    }
    private func save(_ tokens: Int?) {
        busy = true; error = nil
        Task {
            defer { busy = false }
            do { try await agent.setLocalContextWindow(tokens, model: model, of: server, on: machineID) }
            catch { self.error = error.localizedDescription }
        }
    }
}
