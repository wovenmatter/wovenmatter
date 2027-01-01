import Foundation
import Observation
import WovenProtocol

/// What a command reports while the UI has no connection to a server.
enum ClientError: LocalizedError, Equatable {
    case notConnected
    /// The command concerns another machine, whose server the UI is not connected to.
    case machineNotConnected(String)
    /// Something else kept changing the setting while it was being saved.
    case keptChanging

    var errorDescription: String? {
        switch self {
        case .notConnected: "Not connected to the Woven server."
        case .machineNotConnected(let name): "\(name) is not connected."
        case .keptChanging: "This kept changing while it was being saved. Try again."
        }
    }
}

/// The server's own message for a refused request.
func serverMessage(_ error: any Error) -> String {
    (error as? ProtocolError)?.message ?? error.localizedDescription
}

/// The root of the client layer. It owns the connection to this Mac's server,
/// the direct connections to other machines' servers for live views, and the
/// per-area stores the views read. It does no server work itself.
@MainActor
@Observable
final class ApplicationModel {
    enum State: Equatable {
        #if os(macOS)
        case opening
        #endif
        case ready
        case failed(String)
    }

    #if os(macOS)
    private var openingError: String?
    @ObservationIgnored private var openingTimeout: Task<Void, Never>?
    var state: State {
        if workspace.hasLoaded { return .ready }
        if let error = openingError ?? server?.recoveryError { return .failed(error) }
        return .opening
    }
    #else
    private(set) var state: State = .ready
    #endif
    /// This Mac's permanent machine identifier, once its server has answered.
    var thisMachineID: String? { server?.remote?.machine.id }
    /// The connection to this Mac's server, once it has been started.
    private(set) var server: ServerConnection?
    /// This Mac's connection and one to each other machine's server.
    private(set) var machineConnections: MachineConnections?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var connecting = false
    /// Other machines whose server the UI was connected to when last looked at.
    @ObservationIgnored private var connectedRemotes: Set<String> = []

    let navigation = NavigationStore()
    let machines = MachinesStore()
    let devices = DevicesStore()
    let workspace = WorkspaceStore()
    let sessions = SessionsStore()
    let documents = DocumentsStore()
    let library = LibraryItemsStore()
    let vault = VaultStore()
    let scheduledTasks = ScheduledTasksStore()
    let channels = ChannelsStore()
    let usage = UsageStore()
    let settings = SettingsStore()
    let agentTools = AgentToolsStore()
    let connections = AgentSettingsStore()
    #if os(macOS)
    let updates = UpdatesStore()

    /// The browser and document tabs of the asset pane. UI only.
    let workspaceAssets = WorkspaceAssetSession()
    /// Carries out this Mac's server's browser and computer calls.
    @ObservationIgnored private var uiTools: UIToolsStore?
    #endif

    init() {}

    #if os(macOS)
    func retry() {
        Task { await openWorkspace() }
    }

    func connect() async {
        // Each window calls this; only the first starts the server.
        guard server == nil else { return }
        await openWorkspace()
    }

    /// Start the local server on first open or Try Again. Reuse the
    /// connection and its subscriptions if the first library read failed.
    private func openWorkspace() async {
        guard !connecting, !workspace.hasLoaded else { return }
        connecting = true
        defer { connecting = false }
        openingTimeout?.cancel()
        openingError = nil
        server?.recoveryError = nil
        do {
            try await ThisMachineServer.start()
        } catch {
            openingError = error.localizedDescription
            return
        }
        if let server {
            // Retry can follow a failed read on a live connection.
            if server.isConnected { Task { await workspace.refresh() } }
        } else {
            attach(ServerConnection(endpoint: .unix(path: ThisMachineServer.socketPath)))
        }
        openingTimeout = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            if state == .opening {
                openingError = "The server hasn’t loaded your workspace yet. You can try again while it reconnects."
            }
        }
    }
    #else
    /// Connects to the device's own core, the UI's server on an iPhone or
    /// iPad, and keeps the stores level with its library for as long as the app runs.
    func connect(_ server: ServerConnection) {
        guard self.server == nil else { return }
        attach(server)
    }

    /// Records that the device's own core could not start.
    func fail(_ message: String) {
        state = .failed(message)
    }
    #endif

    private func attach(_ server: ServerConnection) {
        self.server = server
        let machineConnections = MachineConnections(local: server)
        self.machineConnections = machineConnections
        // The schedules' last runs are read from each owner while it is connected: a machine that connects after the first
        // read, as one on the tailnet usually does, has them read again.
        machineConnections.whenChanged { [weak self, weak machineConnections] in
            guard let self, let machineConnections else { return }
            let connected = Set(machineConnections.remotes.filter { $0.value.isConnected }.map(\.key))
            if !connected.isSubset(of: connectedRemotes) { requestReload(["schedules"], sessions: []) }
            connectedRemotes = connected
        }
        machines.attach(machineConnections)
        devices.attach(server) { [weak self] in
            Task {
                await self?.devices.reload()
                await self?.workspace.refresh()
            }
        }
        usage.attach(server, machines: machines, devices: devices)
        workspace.attach(server, machines: machines, devices: devices)
        machines.onOnlineChange = { [weak self] in Task { await self?.workspace.refresh() } }
        settings.attach(server); connections.attach(machines, settings: settings)
        #if os(macOS)
        updates.attach(machines)
        #endif
        sessions.attach(server, workspace: workspace, settings: settings)
        agentTools.attach(server, workspace: workspace, settings: settings)
        library.attach(server)
        vault.attach(server)
        documents.attach(server, machines: machines, devices: devices)
        channels.attach(machineConnections, machines: machines, settings: settings, workspace: workspace)
        scheduledTasks.attach(server, workspace: workspace)
        server.start()
        #if os(macOS)
        workspaceAssets.attach(server, connections: machineConnections, settings: settings)
        workspace.onArtifacts = { [weak workspaceAssets] in workspaceAssets?.receiveArtifacts($0) }
        uiTools = UIToolsStore(server: server, assets: workspaceAssets)
        DesktopUpdater.shared.report = { [weak server] event, version in
            _ = try? await server?.call(RecordAppEvent(event, targetVersion: version))
        }
        #endif
        following = Task { [weak self] in
            await server.follow(SubscribeLibrary(), reply: { [weak self] event in
                #if os(macOS)
                self?.reportOpened(server)
                #endif
                self?.vault.importShares()
                self?.requestReload(event.tables, sessions: event.sessions)
            }, event: { [weak self] event in
                self?.requestReload(event.tables, sessions: event.sessions)
            })
        }
    }

    /// Library tables written since the running reload began, and the
    /// sessions written, nil once any of them went unnamed.
    @ObservationIgnored private var changedTables: Set<String> = []
    @ObservationIgnored private var changedSessions: Set<String>? = []
    @ObservationIgnored private var reloading = false

    /// One reload runs at a time; changes during it bring one more, for the
    /// tables and sessions they wrote, a moment after it began, so a burst
    /// of writes (turns running in many chats) is read a batch at a time.
    private func requestReload(_ tables: [String], sessions: [String]?) {
        changedTables.formUnion(tables)
        if let sessions { changedSessions?.formUnion(sessions) } else { changedSessions = nil }
        guard !reloading else { return }
        reloading = true
        Task {
            while !changedTables.isEmpty {
                let began = ContinuousClock.now
                let tables = changedTables
                let sessions = changedSessions
                changedTables = []
                changedSessions = []
                await reload(tables, sessions: sessions)
                try? await Task.sleep(until: began + Self.reloadInterval)
            }
            reloading = false
        }
    }
    private static let reloadInterval = Duration.milliseconds(100)

    /// Reads again only the areas whose tables changed: of the chats, only
    /// those written, when the library named them and wrote nothing else they list.
    private func reload(_ tables: Set<String>, sessions: Set<String>?) async {
        func any(_ names: String...) -> Bool { !tables.isDisjoint(with: names) }
        // The machines and the projects and chats under them are read together.
        let readsMachines = any("machines")
        let readsWorkspace = any("machines", "sessions", "projects", "project_joins", "folders", "folder_references",
                                 "session_titles", "session_items", "artifacts", "pull_requests")
        let readsOnlyChats = !any("machines", "projects", "project_joins", "folders", "folder_references", "artifacts")
            && sessions != nil
        // Read with them, so a chat opened as soon as they show draws its saved choices.
        let readsSettings = any("settings", "sealed_secrets")
        async let machinesRead: Void = readsMachines ? machines.reload() : ()
        async let devicesRead: Void = readsMachines ? devices.reload() : ()
        async let workspaceRead: Void = !readsWorkspace ? ()
            : readsOnlyChats ? workspace.refresh(sessions: sessions ?? []) : workspace.refresh()
        async let settingsRead: Void = readsSettings ? settings.reload() : ()
        _ = await (machinesRead, devicesRead, workspaceRead, settingsRead)
        if any("sessions", "session_items") { await self.sessions.synced(sessions) }
        // Skip a full channel list read for an ordinary chat's new title.
        let channelTitle = any("session_titles") && (sessions?.contains { workspace.conversation(id: $0) == nil } ?? true)
        if any("channels", "channel_chats") || channelTitle { await channels.loadSavedChats() }
        if any("artifacts", "artifact_versions") { await documents.reload() }
        if any("schedules", "sessions", "projects", "project_joins") { await scheduledTasks.reload() }
        if any("schedules", "sessions", "settings") { await agentTools.reload() }
        if any("vault") { vault.revision += 1 }
        if any("usage_hours") { usage.usageChanged() }
        if any("model_servers", "model_server_keys", "model_catalogs", "model_limits") {
            connections.modelServersChanged()
        }
        #if os(macOS)
        if any("browser_tabs", "machines") { await workspaceAssets.reloadTabs() }
        // After the settings, which say whether sign-ins are shared.
        if any("browser_cookies", "settings") { await workspaceAssets.reloadSignIns() }
        #endif
        if any("sessions", "session_titles", "session_items", "projects", "project_joins", "folders", "channel_chats") {
            library.libraryChanged()
        }
    }

    #if os(macOS)
    /// Tells this Mac's server once per launch that the app opened, for its
    /// anonymous usage statistics: the app's own release, not one about to be restarted.
    private func reportOpened(_ server: ServerConnection) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        guard !reportedOpening, server.remote?.appVersion == version else { return }
        reportedOpening = true
        Task { _ = try? await server.call(RecordAppEvent(.opened)) }
    }

    @ObservationIgnored private var reportedOpening = false
    #endif
}
