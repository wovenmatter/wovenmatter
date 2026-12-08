import Foundation
import Observation
import WovenProtocol

/// Synced settings shown in Settings: conversation titles, the Mac surface
/// profile, the GitHub key and identity, Woven MCP access for outside agents.
/// Defaults for new chats and dictation history are in the extensions.
@MainActor
@Observable
final class SettingsStore {
    /// Every synced setting by key, as the server last reported them.
    private(set) var values: [String: WovenProtocol.JSONValue] = [:]
    /// What each runtime last reported on any machine, read from `values` once per read.
    private(set) var runtimeOptions: [RuntimeKind: RuntimeOptions] = [:]
    /// What each runtime offers on each machine, as that machine's server last
    /// said, by machine and runtime; for new chats there.
    var machineOptions: [String: SessionConfiguration] = [:]
    private(set) var error: String?
    /// The server has answered at least once.
    private(set) var isLoaded = false
    /// The connection whose answer `values` are.
    private var loadedOn: Int?
    /// `values` were read on the connection open now, so an edit built from them changes only
    /// what it means to. Until they are read again after a reconnect, they may be stale.
    var isCurrent: Bool {
        guard let server, server.isConnected, let loadedOn else { return false }
        return loadedOn == server.generation
    }
    @ObservationIgnored weak var server: ServerConnection?
    /// The folder link change being saved, which the next one waits for.
    @ObservationIgnored private var folderLinksSave: Task<Void, Never>?

    init() {}

    func attach(_ server: ServerConnection) {
        self.server = server
    }

    /// Reads every setting again.
    func reload() async {
        guard let server else { return }
        let connection = server.generation
        do {
            values = Dictionary(try await server.call(ListSettings()).map { ($0.key, $0.value) },
                                uniquingKeysWith: { _, newest in newest })
            let options = Self.runtimeOptions(in: values, keeping: runtimeOptions)
            if options != runtimeOptions { runtimeOptions = options }
            isLoaded = true
            loadedOn = connection
            error = nil
            applyDictationLanguage()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Sets a synced setting for every machine; `.null` unsets it.
    func set(_ key: String, to value: WovenProtocol.JSONValue) async throws {
        guard let server, server.isConnected else { throw ClientError.notConnected }
        let setting = try await server.call(SetSetting(key: key, value: value))
        values[setting.key] = setting.value
    }

    private func bool(_ key: String) -> Bool? {
        if case .bool(let value) = values[key] { value } else { nil }
    }

    private func string(_ key: String) -> String? {
        if case .string(let value) = values[key] { value } else { nil }
    }

    // MARK: Agent logos

    func logoStyle<Style: AgentLogoStyle>(_ style: Style.Type) -> Style {
        string(Style.settingKey).flatMap(Style.init(rawValue:)) ?? Style.defaultStyle
    }

    func setLogoStyle<Style: AgentLogoStyle>(_ style: Style) async throws {
        try await set(Style.settingKey, to: .string(style.rawValue))
    }

    // MARK: Workspace names

    static let maximumWorkspaceNameLength = 100

    /// What a machine's workspace is called under Remote workspaces in the sidebar, on every
    /// Mac; nil while it goes by the machine's name.
    func workspaceName(of machineID: String) -> String? {
        string(workspaceNameSetting(machineID)).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The name a remote workspace shows in the sidebar.
    func sidebarName(of machine: Machine) -> String {
        workspaceName(of: machine.id) ?? machine.name
    }

    /// Names a workspace for every Mac's sidebar. An empty name, or the machine's own, goes
    /// back to the machine's name. The machine's name never changes.
    func setWorkspaceName(_ name: String, for machine: Machine) async throws {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maximumWorkspaceNameLength))
        try await set(workspaceNameSetting(machine.id), to: name.isEmpty || name == machine.name ? .null : .string(name))
    }

    /// A device's name in the sidebar and the composer: this Mac's own name, or the
    /// name the person gave another device.
    func deviceName(of machine: Machine) -> String {
        machine.isThisMachine ? machine.name : sidebarName(of: machine)
    }

    // MARK: Folder links

    /// Which library folders are one folder in the sidebar, on every Mac.
    var folderLinks: FolderLinks { FolderLinks(values[FolderLinks.setting]) }

    /// Applies `change` to the folder links once every earlier change made here is saved, and
    /// saves the result, so two changes made at once never undo each other.
    func updateFolderLinks(_ change: @escaping @MainActor (inout FolderLinks) -> Void) async throws {
        let previous = folderLinksSave
        let save = Task { @MainActor in
            await previous?.value
            var links = folderLinks
            change(&links)
            try await set(FolderLinks.setting, to: links.value)
        }
        folderLinksSave = Task { _ = try? await save.value }
        try await save.value
    }

    // MARK: Conversation titles

    private enum Key {
        static let titles = ConversationTitles.enabledSetting
        static let titleModel = ConversationTitles.modelSetting
        static let titleThinking = ConversationTitles.thinkingSetting
        static let theme = "mac.theme"
        static let sidebarStyle = "mac.sidebarStyle"
    }

    var titleGenerationSettings: ConversationTitleGenerationSettings {
        ConversationTitleGenerationSettings(
            isEnabled: bool(Key.titles) ?? ConversationTitles.enabledByDefault,
            model: string(Key.titleModel).flatMap { $0.isEmpty ? nil : $0 } ?? ConversationTitles.defaultModel,
            thinking: string(Key.titleThinking).flatMap { $0.isEmpty ? nil : $0 } ?? ConversationTitles.defaultThinking)
    }
    private(set) var titleGenerationCapabilities: TitleGenerationCapabilities?
    private(set) var titleGenerationStatus = ""
    private(set) var isRefreshingTitleGenerationCapabilities = false

    func setTitleGenerationEnabled(_ enabled: Bool) { setTitle(Key.titles, .bool(enabled)) }

    func setTitleGenerationModel(_ model: String) { setTitle(Key.titleModel, .string(model)) }

    func setTitleGenerationThinking(_ thinking: String) { setTitle(Key.titleThinking, .string(thinking)) }

    /// The models and thinking levels Codex last reported on this Mac, which names new chats.
    func refreshTitleGenerationCapabilities() {
        guard let server, server.isConnected else { return titleGenerationStatus = ClientError.notConnected.localizedDescription }
        isRefreshingTitleGenerationCapabilities = true
        Task {
            defer { isRefreshingTitleGenerationCapabilities = false }
            do {
                guard let configuration = try await server.call(GetRuntimeConfiguration(runtime: .codex)) else {
                    titleGenerationStatus = RuntimeOptionsUnknown(runtime: .codex).localizedDescription
                    return
                }
                titleGenerationCapabilities = TitleGenerationCapabilities(models: configuration.models.map(\.id),
                                                                          thinkingLevels: configuration.thinkingLevels.map(\.id))
                titleGenerationStatus = ""
            } catch {
                titleGenerationStatus = error.localizedDescription
            }
        }
    }

    private func setTitle(_ key: String, _ value: WovenProtocol.JSONValue) {
        Task {
            do {
                try await set(key, to: value)
                titleGenerationStatus = ""
            } catch {
                titleGenerationStatus = error.localizedDescription
            }
        }
    }

    // MARK: Surface profile

    var surfaceProfile: MacSurfaceProfile? {
        guard let theme = string(Key.theme), let sidebarStyle = string(Key.sidebarStyle) else { return nil }
        return MacSurfaceProfile(theme: theme, sidebarStyle: sidebarStyle)
    }

    /// Sends the theme and sidebar layout this Mac stores in UserDefaults to the synced settings.
    func persistMacSurfaceProfileFromUserDefaults() {
        let defaults = UserDefaults.standard
        let theme = defaults.string(forKey: WovenTheme.storageKey) ?? WovenTheme.green.rawValue
        let sidebarStyle = defaults.string(forKey: SidebarStyle.storageKey) ?? SidebarStyle.defaultStyle.rawValue
        guard surfaceProfile != MacSurfaceProfile(theme: theme, sidebarStyle: sidebarStyle) else { return }
        Task {
            try? await set(Key.theme, to: .string(theme))
            try? await set(Key.sidebarStyle, to: .string(sidebarStyle))
        }
    }

    // MARK: Anonymous usage statistics

    /// On unless the person turned them off; the choice applies to every machine.
    var analyticsEnabled: Bool { bool(AnalyticsSettings.enabled) ?? true }
    private(set) var analyticsError: String?

    func setAnalyticsEnabled(_ enabled: Bool) async {
        do {
            try await set(AnalyticsSettings.enabled, to: .bool(enabled))
            analyticsError = nil
        } catch {
            analyticsError = error.localizedDescription
        }
    }

    // MARK: GitHub (in SettingsStore+GitHub.swift)

    var github: GitHubSettings?
    var githubBusy = false
    var githubError: String?

    // MARK: Woven MCP for outside agents

    /// Whether this Mac's server answers agents outside Woven Matter, their tools, and the command they start.
    private(set) var mcpAccess: OutsideAgentAccess?
    private(set) var mcpAccessBusy = false
    private(set) var mcpAccessError: String?

    func refreshMCPAccess() async { await performMCPAccess(GetOutsideAgentAccess()) }

    func setMCPAccessEnabled(_ enabled: Bool) async {
        guard let access = mcpAccess else { return }
        await performMCPAccess(SetOutsideAgentAccess(isEnabled: enabled, groups: access.groups))
    }

    func setMCPAccessGroup(_ group: ToolGroup, enabled: Bool) async {
        guard let access = mcpAccess else { return }
        var groups = access.groups
        if enabled { groups.insert(group) } else { groups.remove(group) }
        await performMCPAccess(SetOutsideAgentAccess(isEnabled: access.isEnabled, groups: groups))
    }

    private func performMCPAccess<R: Request>(_ request: R) async where R.Reply == OutsideAgentAccess {
        guard !mcpAccessBusy else { return }
        guard let server, server.isConnected else { return mcpAccessError = ClientError.notConnected.localizedDescription }
        mcpAccessBusy = true
        defer { mcpAccessBusy = false }
        do {
            mcpAccess = try await server.call(request)
            mcpAccessError = nil
        } catch {
            mcpAccessError = error.localizedDescription
        }
    }
}
