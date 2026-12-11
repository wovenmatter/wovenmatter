import AppKit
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
                    LocalModelServerDetails(agent: agent, machineID: machineID, server: server, changed: reload)
                }
            }
            if adding {
                NewLocalModelServerForm(agent: agent, machineID: machineID) { adding = false; reload() }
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

/// The address and key of a server not saved yet. Connecting checks it before saving.
private struct NewLocalModelServerForm: View {
    @Bindable var agent: AgentSettingsStore
    let machineID: String?
    let done: () -> Void
    @State private var url = ""
    @State private var key = ""
    @State private var busy = false
    @State private var error: String?
    private var ready: Bool {
        !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsField("Server URL") {
                TextField("http://localhost:32100/v1", text: $url).wovenInput()
                    .accessibilityLabel("Local model server URL")
            }
            SettingsField("API key") {
                SecureField("The key the server expects", text: $key).wovenInput()
                    .accessibilityLabel("Local model server API key")
                    .onSubmit { if ready { connect() } }
            }
            HStack(spacing: 8) {
                Button(busy ? "Connecting…" : "Connect") { connect() }
                    .buttonStyle(WovenPrimaryButtonStyle()).disabled(busy || !ready)
                Button("Cancel", action: done).buttonStyle(SettingsQuietButtonStyle()).disabled(busy)
            }
            if let error { SettingsError(error) }
        }
        .padding(.vertical, 6)
    }
    private func connect() {
        busy = true; error = nil
        let enteredURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let enteredKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            do {
                try await agent.connectLocalServer(url: enteredURL, key: enteredKey, replacing: nil, on: machineID)
                done()
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// A saved server: its address and when it was checked, its actions, then its models.
private struct LocalModelServerDetails: View {
    @Bindable var agent: AgentSettingsStore
    let machineID: String?
    let server: LocalModelServer
    let changed: () -> Void
    private enum Operation { case checking, savingKey, removing }
    @State private var operation: Operation?
    @State private var error: String?
    @State private var checkedNow = false
    @State private var replacingKey = false
    @State private var key = ""
    @State private var confirmsRemoval = false
    /// The model whose context window override is open; one at a time.
    @State private var editing: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            connection
            models
        }
        .padding(.top, 4)
        .confirmationDialog("Remove \(server.name)?", isPresented: $confirmsRemoval, titleVisibility: .visible) {
            Button("Remove server", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Pi Durable on this device stops offering its models. Its saved API key and context window overrides are deleted.")
        }
    }

    // MARK: Connection

    private var checked: String {
        if checkedNow { return "Connected just now" }
        if Date().timeIntervalSince(server.verifiedAt) < 60 { return "Checked just now" }
        return "Checked " + server.verifiedAt.formatted(.relative(presentation: .named))
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 16) {
                    address.frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 8) { connectionActions }.layoutPriority(1)
                }
                VStack(alignment: .leading, spacing: 8) {
                    address
                    HStack(spacing: 8) { connectionActions }
                }
            }
            if replacingKey { keyForm }
            if let error { SettingsError(error) }
        }
        .disabled(operation != nil)
    }

    private var address: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(server.url)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Server URL \(server.url)")
            Text(checked).font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
        }
    }

    @ViewBuilder private var connectionActions: some View {
        Button { check(key: "") } label: {
            BotSettingsActionLabel(title: operation == .checking ? "Checking…" : "Check again", glyph: .rotate)
        }
        .buttonStyle(SettingsQuietButtonStyle())
        .help("Reads the server's models, names and context windows again. Your overrides are kept.")
        Button { replacingKey = true; key = "" } label: { BotSettingsActionLabel(title: "Replace key", glyph: .keyRound) }
            .buttonStyle(SettingsQuietButtonStyle())
            .disabled(replacingKey)
        Button { confirmsRemoval = true } label: {
            BotSettingsActionLabel(title: operation == .removing ? "Removing…" : "Remove…", glyph: .trash)
        }
        .buttonStyle(SettingsQuietButtonStyle())
    }

    private var keyForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsField("New API key") {
                SecureField("The key the server expects", text: $key).wovenInput()
                    .accessibilityLabel("New API key for \(server.name)")
                    .onSubmit { if !trimmedKey.isEmpty { check(key: trimmedKey) } }
            }
            HStack(spacing: 8) {
                Button(operation == .savingKey ? "Checking…" : "Check and save") { check(key: trimmedKey) }
                    .buttonStyle(WovenPrimaryButtonStyle()).disabled(trimmedKey.isEmpty)
                Button("Cancel") { replacingKey = false; key = "" }.buttonStyle(SettingsQuietButtonStyle())
            }
            Text("The server is checked with the new key first. The saved key stays if the check fails.")
                .font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
        }
        .padding(12)
        .background(SettingsPanelBackground())
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Checks the server again with its saved URL: with the saved key when `key` is empty.
    private func check(key: String) {
        operation = key.isEmpty ? .checking : .savingKey
        error = nil; checkedNow = false
        Task {
            defer { operation = nil }
            do {
                try await agent.connectLocalServer(url: server.url, key: key, replacing: server, on: machineID)
                checkedNow = true; replacingKey = false; self.key = ""
                changed()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func remove() {
        operation = .removing; error = nil
        Task {
            defer { operation = nil }
            do { try await agent.removeLocalServer(server, on: machineID); changed() }
            catch { self.error = error.localizedDescription }
        }
    }

    // MARK: Models

    private var models: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Models").font(.settingsRow)
            SettingsNote("Pi Durable compacts a chat before it outgrows its model's context window.")
            VStack(alignment: .leading, spacing: 18) {
                ForEach(server.models, id: \.self) { model in
                    LocalModelRow(agent: agent, machineID: machineID, server: server, model: model, editing: $editing)
                }
            }
            .padding(.top, 10)
        }
    }
}

/// One model: its name and exact ID, the context window Pi Durable uses and where it comes
/// from, and the override.
private struct LocalModelRow: View {
    @Bindable var agent: AgentSettingsStore
    let machineID: String?
    let server: LocalModelServer
    let model: String
    @Binding var editing: String?
    @State private var busy = false
    @State private var error: String?

    private var name: String { server.displayName(of: model) }
    private var override: Int? { server.contextWindows?[model] }
    private var reported: Int? { server.reportedContextWindows?[model] }
    private var window: Int { server.effectiveContextWindow(of: model) }
    private var source: (label: String, tone: SettingsStatusTone) {
        switch server.contextWindowSource(of: model) {
        case .override: (reported.map { "Your override · server reports \($0.formatted())" } ?? "Your override", .neutral)
        case .reported: ("Reported by server", .good)
        case .unknown: ("Default · server reports none", .warning)
        }
    }
    /// Where removing the override leaves the model.
    private var resetTitle: String {
        reported.map { "Reset to reported (\($0.formatted()))" }
            ?? "Reset to default (\(LocalModelServer.unknownContextWindow.formatted()))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.settingsRow).fixedSize(horizontal: false, vertical: true)
                    LocalModelIDLine(id: model)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 3) {
                    Text("\(window.formatted()) tokens").font(.settingsRow.monospacedDigit())
                    SettingsStatus(source.label, tone: source.tone)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Context window \(window.formatted()) tokens, \(source.label)")
            }
            if editing == model {
                LocalContextWindowEditor(name: name, initial: override ?? reported, busy: busy,
                                         save: { save($0) }, cancel: { editing = nil; error = nil })
            } else {
                HStack(spacing: 8) {
                    Button(override == nil ? "Override context window" : "Change override") { error = nil; editing = model }
                    if override != nil {
                        Button(busy ? "Resetting…" : resetTitle) { save(nil) }.disabled(busy)
                    }
                }
                .buttonStyle(SettingsQuietButtonStyle(horizontalPadding: 10, minimumHeight: 28))
            }
            if let error { SettingsError(error) }
        }
    }

    private func save(_ tokens: Int?) {
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                try await agent.setLocalContextWindow(tokens, model: model, of: server, on: machineID)
                if editing == model { editing = nil }
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// A model's exact ID as the server lists it, selectable and with a copy button. Requests use it as is.
private struct LocalModelIDLine: View {
    let id: String
    @State private var copied = false
    var body: some View {
        HStack(alignment: .top, spacing: 2) {
            Text(id)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(WovenPalette.mutedForeground)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
                .accessibilityLabel("Model ID \(id)")
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(id, forType: .string)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            } label: {
                LucideIcon(glyph: copied ? .check : .copy, size: 11).frame(width: 20, height: 18)
            }
            .buttonStyle(WovenIconButtonStyle())
            .help(copied ? "Copied" : "Copy model ID")
            .accessibilityLabel(copied ? "Model ID copied" : "Copy model ID")
        }
    }
}

/// The override: a whole number of tokens that Pi Durable uses instead of what the server reports.
private struct LocalContextWindowEditor: View {
    let name: String
    let initial: Int?
    let busy: Bool
    let save: (Int) -> Void
    let cancel: () -> Void
    @State private var entry = ""
    @FocusState private var focused: Bool

    /// A whole number of tokens, grouped or not ("65,536"); nil for anything else, such as "32k" or "1.5".
    private var entered: Int? {
        let grouping = Set([",", " ", "\u{00A0}", "\u{202F}", "'", Locale.current.groupingSeparator ?? ","])
        let digits = entry.trimmingCharacters(in: .whitespaces).filter { !grouping.contains(String($0)) }
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let tokens = Int(digits),
              LocalModelServer.contextWindowRange.contains(tokens) else { return nil }
        return tokens
    }
    private var invalid: Bool { !entry.trimmingCharacters(in: .whitespaces).isEmpty && entered == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Override context window").font(.settingsRow)
                Text("The most tokens the model can hold in one request, its reply included. Use what the server actually serves: a larger number can make requests fail, and a smaller one makes chats compact sooner.")
                    .font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                TextField("e.g. 65,536", text: $entry).wovenInput()
                    .frame(width: 140)
                    .focused($focused)
                    .accessibilityLabel("Context window override for \(name), in tokens")
                    .onSubmit { if let entered { save(entered) } }
                    .onExitCommand(perform: cancel)
                Text("tokens").font(.settingsBody).foregroundStyle(WovenPalette.mutedForeground)
            }
            if invalid {
                Text("Enter a whole number of tokens, such as 65536.")
                    .font(.settingsSecondary).foregroundStyle(WovenPalette.danger)
            }
            HStack(spacing: 8) {
                Button(busy ? "Saving…" : "Save override") { if let entered { save(entered) } }
                    .buttonStyle(WovenPrimaryButtonStyle()).disabled(busy || entered == nil)
                Button("Cancel", action: cancel).buttonStyle(SettingsQuietButtonStyle()).disabled(busy)
            }
            Text("Applies to chats opened after you save. Chats already open keep their current window.")
                .font(.settingsSecondary).foregroundStyle(WovenPalette.mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPanelBackground())
        .onAppear {
            entry = initial.map { $0.formatted() } ?? ""
            // The field takes focus once it is on screen.
            DispatchQueue.main.async { focused = true }
        }
    }
}

/// The theme-whisper surface an open editor sits on, like a settings key box.
private struct SettingsPanelBackground: View {
    @Environment(\.wovenTheme) private var theme
    var body: some View {
        RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous).fill(theme.palette.themeWhisper)
    }
}
