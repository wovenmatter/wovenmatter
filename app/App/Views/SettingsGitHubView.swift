import SwiftUI

/// Settings → GitHub: shared credentials and commit identity, and where new
/// chats in git repositories start.
struct SettingsGitHubView: View {
    @Bindable var model: ApplicationModel
    var reservesRailControlSpace = false
    var onBack: () -> Void
    @Environment(\.wovenTheme) private var theme
    @Environment(\.openURL) private var openURL
    @State private var pasting = false
    @State private var privateKey = ""
    @State private var editingToken = false
    @State private var token = ""
    @State private var name: String?
    @State private var email: String?
    @State private var confirmation: Confirmation?
    @State private var savingWorktree = false
    @State private var worktreeError: String?

    private enum Confirmation: Identifiable {
        case replace, remove, removeToken
        var id: Self { self }
        var title: String {
            switch self {
            case .replace: "Replace the SSH key with a new one?"
            case .remove: "Remove the SSH key?"
            case .removeToken: "Remove the GitHub token?"
            }
        }

        var message: String {
            switch self {
            case .replace: "The current key stops working for Woven on every machine. Add the new public key to GitHub afterwards."
            case .remove: "Agents and channels on every machine stop using it for GitHub. Remove it from your GitHub account too."
            case .removeToken: "Agents and channels lose access to the token as your machines sync. Revoke it on GitHub to stop any copies from working."
            }
        }

        var action: String {
            switch self {
            case .replace: "Replace"
            case .remove: "Remove key"
            case .removeToken: "Remove token"
            }
        }

        var command: GitHubSettingsCommand {
            switch self {
            case .replace: .generate
            case .remove: .removeKey
            case .removeToken: .setToken(nil)
            }
        }
    }

    private var store: SettingsStore { model.settings }

    var body: some View {
        SettingsPage(
            title: "GitHub",
            detail: "Use the same SSH key, access token, and commit identity for agents and channels across your machines.",
            reservesRailControlSpace: reservesRailControlSpace,
            onBack: onBack
        ) {
            if let snapshot = store.github {
                keySection(snapshot)
                tokenSection(snapshot)
                identitySection(snapshot)
                if snapshot.key != nil || snapshot.hasToken { accessSection(snapshot) }
                if let error = store.githubError { SettingsError(error) }
            } else if let error = store.githubError {
                SettingsError(error)
            } else {
                SettingsEmpty("Loading…")
            }
            newChatsSection
        }
        .task { await store.loadGitHub() }
        .onDisappear { privateKey = ""; pasting = false; token = ""; editingToken = false }
        .confirmationDialog(confirmation?.title ?? "", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { item in
            Button(item.action, role: .destructive) {
                confirmation = nil
                Task {
                    if await store.runGitHub(item.command), item == .removeToken {
                        token = ""
                        editingToken = false
                    }
                }
            }
            Button("Cancel", role: .cancel) { confirmation = nil }
        } message: { item in
            Text(item.message)
        }
    }

    // MARK: SSH key

    private func keySection(_ snapshot: GitHubSettings) -> some View {
        SettingsSection(title: "SSH key", detail: "Used to clone, pull, and push GitHub repositories.") {
            if let key = snapshot.key {
                SettingsRow(title: key.comment ?? key.type, detail: key.fingerprint) {
                    SettingsStatus("Ready", tone: .good)
                }
                Text(key.publicKey)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Public key")
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.palette.themeWhisper)
                    .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { keyActions(key) }
                    VStack(alignment: .leading, spacing: 8) { keyActions(key) }
                }
            } else {
                SettingsEmpty("No SSH key yet.")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { generateActions(snapshot) }
                VStack(alignment: .leading, spacing: 8) { generateActions(snapshot) }
            }
            .padding(.top, 4)
            if pasting { pasteForm }
        }
        .disabled(store.githubBusy)
    }

    @ViewBuilder private func keyActions(_ key: GitHubPublicKey) -> some View {
        GitHubCopyButton(title: "Copy public key", text: key.publicKey)
        GitHubLinkButton(title: "Add key on GitHub", url: "https://github.com/settings/ssh/new") { openURL($0) }
        Button { confirmation = .remove } label: { ChannelSettingsActionLabel(title: "Remove key", glyph: .trash) }
            .buttonStyle(SettingsQuietButtonStyle())
    }

    @ViewBuilder private func generateActions(_ snapshot: GitHubSettings) -> some View {
        Button {
            if snapshot.key != nil { confirmation = .replace }
            else { Task { await store.runGitHub(.generate) } }
        } label: {
            ChannelSettingsActionLabel(title: snapshot.key == nil ? "Generate a key" : "Replace with a new key", glyph: .keyRound)
        }
        .buttonStyle(WovenPrimaryButtonStyle())
        if !pasting {
            Button("Paste an existing private key") { pasting = true }
                .buttonStyle(SettingsQuietButtonStyle())
        }
    }

    private var pasteForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            ChannelSettingsTextEditor(text: $privateKey, label: "Private key",
                placeholder: GitHubSSHKeys.openSSHHeader, height: 150, monospaced: true)
                .autocorrectionDisabled()
                .privacySensitive()
            HStack(spacing: 8) {
                Button("Save private key") {
                    Task {
                        if await store.runGitHub(.importKey(privateKey: privateKey)) {
                            privateKey = ""; pasting = false
                        }
                    }
                }
                .buttonStyle(WovenPrimaryButtonStyle())
                .disabled(privateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel") { privateKey = ""; pasting = false; store.githubError = nil }
                    .buttonStyle(SettingsQuietButtonStyle())
            }
        }
        .padding(.top, 4)
    }

    private func tokenSection(_ snapshot: GitHubSettings) -> some View {
        SettingsSection(title: "Access token", detail: "Used to open and update pull requests with GitHub CLI and to use GitHub over HTTPS.") {
            if snapshot.hasToken {
                SettingsRow(title: "GitHub token") {
                    SettingsStatus("Saved", tone: .good)
                }
            } else {
                SettingsEmpty("No GitHub token yet.")
            }
            GitHubLinkButton(title: "Create token on GitHub", url: "https://github.com/settings/personal-access-tokens/new") {
                openURL($0)
            }
            if editingToken {
                SettingsField("GitHub token") {
                    SecureField("Paste a personal access token", text: $token)
                        .wovenInput()
                        .privacySensitive()
                }
                HStack(spacing: 8) {
                    Button("Save token") {
                        Task {
                            if await store.runGitHub(.setToken(token)) {
                                token = ""
                                editingToken = false
                            }
                        }
                    }
                    .buttonStyle(WovenPrimaryButtonStyle())
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel") {
                        token = ""
                        editingToken = false
                        store.githubError = nil
                    }
                    .buttonStyle(SettingsQuietButtonStyle())
                }
            } else {
                HStack(spacing: 8) {
                    Button(snapshot.hasToken ? "Replace token" : "Add token") { editingToken = true }
                        .buttonStyle(SettingsQuietButtonStyle())
                    if snapshot.hasToken {
                        Button { confirmation = .removeToken } label: {
                            ChannelSettingsActionLabel(title: "Remove token", glyph: .trash)
                        }
                        .buttonStyle(SettingsQuietButtonStyle())
                    }
                }
            }
        }
        .disabled(store.githubBusy)
    }

    // MARK: Identity

    private func identitySection(_ snapshot: GitHubSettings) -> some View {
        let currentName = name ?? snapshot.identity.name
        let currentEmail = email ?? snapshot.identity.email
        let trimmed = { (value: String) in value.trimmingCharacters(in: .whitespacesAndNewlines) }
        let changed = trimmed(currentName) != snapshot.identity.name || trimmed(currentEmail) != snapshot.identity.email
        return SettingsSection(title: "Git identity",
                               detail: "Author name and email on commits agents and channels make. Leave both blank to keep each machine's own git settings.") {
            VStack(alignment: .leading, spacing: 12) {
                SettingsField("Name") {
                    TextField("Your name", text: Binding(get: { currentName }, set: { name = $0 }))
                        .wovenInput()
                }
                SettingsField("Email") {
                    // Verbatim: as a localized key this would render as a Markdown mail link.
                    TextField(text: Binding(get: { currentEmail }, set: { email = $0 }),
                              prompt: Text(verbatim: "you@example.com")) { Text("Email") }
                        .labelsHidden()
                        .wovenInput()
                }
                Button("Save identity") {
                    Task {
                        if await store.runGitHub(.saveIdentity(GitHubGitIdentity(name: currentName, email: currentEmail))) {
                            name = nil; email = nil
                        }
                    }
                }
                .buttonStyle(WovenPrimaryButtonStyle())
                .disabled(!changed || store.githubBusy)
            }
            .padding(.top, 4)
        }
    }

    // MARK: New chats

    /// The folders new chats in each project start from on its devices online now.
    private var currentFolders: [WorkspaceFolderRecord] {
        model.workspace.projectList.flatMap(\.folders)
            .filter { $0.isCurrent && model.machines.machine(id: $0.machineID)?.isOnline == true }
    }

    private var newChatsSection: some View {
        let repositories = model.workspace.folderRepositories
        // Also one with its own choice whose devices are offline now, so the choice can be changed.
        let projects = model.workspace.projectList.filter { project in
            project.folders.contains { repositories[$0.id] == true } || store.newChatWorktree(override: project.id) != nil
        }
        return SettingsSection(title: "New chats") {
            SettingsRow(title: "Start in") {
                SettingsPicker("Start in", selection: Binding(get: { store.newChatWorktree }, set: { worktree in
                    saveWorktree { try await store.setNewChatWorktree(worktree) }
                }), options: [false, true], label: ConversationComposer.worktreeLabel)
            }
            ForEach(projects) { project in
                SettingsRow(title: project.name) {
                    SettingsPicker(project.name, selection: Binding(get: { store.newChatWorktree(override: project.id) }, set: { worktree in
                        saveWorktree { try await store.setNewChatWorktree(worktree, projectID: project.id) }
                    }), options: [nil, false, true]) { $0.map(ConversationComposer.worktreeLabel) ?? "Default" }
                }
            }
            if let worktreeError { SettingsError(worktreeError) }
        }
        .disabled(savingWorktree || !store.isCurrent)
        .task(id: currentFolders.map(\.id)) {
            await withTaskGroup(of: Void.self) { group in
                for folder in currentFolders {
                    group.addTask { await model.workspace.loadFolderRepository(folder.id, machineID: folder.machineID) }
                }
            }
        }
    }

    private func saveWorktree(_ save: @escaping () async throws -> Void) {
        savingWorktree = true
        worktreeError = nil
        Task {
            defer { savingWorktree = false }
            do { try await save() } catch { worktreeError = error.localizedDescription }
        }
    }

    // MARK: Where credentials go

    private func accessSection(_ snapshot: GitHubSettings) -> some View {
        let places = GitHubPlace.list(model.machines.machines)
        let listed = places.map(\.id)
        return SettingsSection(title: "Where credentials go",
                               detail: "Agents and channels can use your GitHub credentials on machines where access is on. Your name and email apply everywhere.") {
            SettingsToggleRow(title: "New places get credentials", detail: "Machines you add later.",
                              isOn: Binding(get: { snapshot.access.newPlaces }, set: { value in
                                  Task { await store.runGitHub(.setNewPlaces(value, listed: listed)) }
                              }))
            ForEach(places) { place in
                GitHubPlaceRow(glyph: place.glyph, title: place.name, detail: place.detail,
                               isOn: Binding(get: { snapshot.access.allows(place.id) }, set: { value in
                                   Task { await store.runGitHub(.setPlace(place.id, allowed: value)) }
                               }))
            }
            SettingsNote("Turning access off stops new credential requests. Offline machines receive the change when they sync.")
        }
        .disabled(store.githubBusy)
    }
}

/// A Mac or Linux machine on the GitHub page. Agents and channels there follow its switch.
private struct GitHubPlace: Identifiable {
    let id: String
    let name: String
    let detail: String
    let glyph: LucideGlyph

    @MainActor static func list(_ machines: [Machine]) -> [GitHubPlace] {
        machines.map { machine in
            let detail = machine.isThisMachine ? "Mac you're using" : machine.platform == .mac ? "Mac" : "Linux machine"
            return GitHubPlace(id: machine.id, name: machine.name, detail: detail,
                               glyph: machine.platform == .linux ? .terminal : .monitor)
        }
    }
}

private struct GitHubPlaceRow: View {
    let glyph: LucideGlyph
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 10) {
                LucideIcon(glyph: glyph, size: 15)
                    .foregroundStyle(WovenPalette.mutedForeground)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.settingsRow)
                    Text(detail)
                        .font(.settingsSecondary)
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(minHeight: SettingsMetrics.rowHeight)
    }
}

private struct GitHubLinkButton: View {
    let title: String
    let url: String
    let onOpenLink: (URL) -> Void
    var body: some View {
        Button { if let target = URL(string: url) { onOpenLink(target) } } label: {
            ChannelSettingsActionLabel(title: title, glyph: .externalLink)
                .foregroundStyle(WovenPalette.success)
        }
        .buttonStyle(SettingsQuietButtonStyle())
    }
}

private struct GitHubCopyButton: View {
    let title: String
    let text: String
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } label: { ChannelSettingsActionLabel(title: title, glyph: .copy) }
        .buttonStyle(SettingsQuietButtonStyle())
    }
}
