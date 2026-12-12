import Foundation
import Observation
import WovenProtocol

/// What a command reports while the UI has no connection to a server.
enum ClientError: LocalizedError, Equatable {
    case notConnected
    /// The command concerns another machine, whose server the UI is not connected to.
    case machineNotConnected(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: "Not connected to the Woven server."
        case .machineNotConnected(let name): "\(name) is not connected."
        }
    }
}

/// The root of the client layer. It owns the connection to this Mac's server,
/// the direct connections to other machines' servers for live views, and the
/// per-area stores the views read. It does no server work itself.
@MainActor
@Observable
final class ApplicationModel {
    enum State: Equatable {
        case ready
        case failed(String)
    }

    private(set) var state: State = .ready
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
    let workspace = WorkspaceStore()
    let sessions = SessionsStore()
    let documents = DocumentsStore()
    let databases = DatabasesStore()
    let library = LibraryItemsStore()
    let scheduledTasks = ScheduledTasksStore()
    let bots = BotsStore()
    let usage = UsageStore()
    let settings = SettingsStore()
    let agentTools = AgentToolsStore()
    let connections = AgentSettingsStore()
    let updates = UpdatesStore()

    /// The browser and document tabs of the asset pane. UI only.
    let workspaceAssets = WorkspaceAssetSession()
    /// Carries out this Mac's server's browser and computer calls.
    @ObservationIgnored private var uiTools: UIToolsStore?

    init() {}

    func retry() {
        state = .ready
        Task {
            guard let server else {
                await connect()
                return
            }
            do {
                try await ThisMachineServer.start()
                server.start()
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// Starts this Mac's server if it is not running, connects to it, and
    /// keeps the stores level with its library for as long as the app runs.
    func connect() async {
        // Each window calls this; only the first starts the server.
        guard server == nil, !connecting else { return }
        connecting = true
        defer { connecting = false }
        // This fresh launch ends a prior handoff, including an installer
        // that reopened the old app after the previous UI had quit.
        if AppRelease.installed == AppRelease.running { ThisMachineServer.cancelUpdate() }
        do {
            try await ThisMachineServer.start()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        let server = ServerConnection(endpoint: .unix(path: ThisMachineServer.socketPath))
        server.activationFailed = { [weak self] message in self?.state = .failed(message) }
        self.server = server
        let machineConnections = MachineConnections(local: server)
        self.machineConnections = machineConnections
        // The schedules' last runs and the databases' owners are read from each
        // owner while it is connected: a machine that connects after the first
        // read, as one on the tailnet usually does, has them read again.
        machineConnections.whenChanged { [weak self, weak machineConnections] in
            guard let self, let machineConnections else { return }
            let connected = Set(machineConnections.remotes.filter { $0.value.isConnected }.map(\.key))
            if !connected.isSubset(of: connectedRemotes) { requestReload(["schedules", "databases"], sessions: []) }
            connectedRemotes = connected
        }
        machines.attach(machineConnections)
        usage.attach(server, machines: machines)
        workspace.attach(server, machines: machines)
        machines.onOnlineChange = { [weak self] in Task { await self?.workspace.refresh() } }
        settings.attach(server); connections.attach(machines, settings: settings); updates.attach(machines, bots: bots)
        sessions.attach(server, workspace: workspace, settings: settings)
        agentTools.attach(server, workspace: workspace, settings: settings)
        databases.attach(server, machines: machines)
        library.attach(server)
        documents.attach(server, machines: machines, databases: databases)
        bots.attach(machineConnections, machines: machines, settings: settings, workspace: workspace)
        scheduledTasks.attach(server, workspace: workspace)
        server.start()
        workspaceAssets.attach(server, connections: machineConnections, settings: settings)
        uiTools = UIToolsStore(server: server, assets: workspaceAssets)
        DesktopUpdater.shared.workspaceAssets = workspaceAssets
        DesktopUpdater.shared.prepareForUpdate = { [weak server] stop, confirmed in
            guard let server else { throw ClientError.notConnected }
            // The person may have stopped the server during the download.
            if !server.isConnected {
                try await ThisMachineServer.start()
                server.start()
                for _ in 0..<60 where !server.isConnected { try await Task.sleep(for: .milliseconds(500)) }
                guard server.isConnected else { throw ClientError.notConnected }
            }
            if stop { try await ThisMachineServer.stopForUpdate(server, confirmed: confirmed) }
            else { _ = try await server.call(PrepareAppUpdate(confirmed: confirmed)) }
        }
        DesktopUpdater.shared.report = { [weak server] event, version in
            _ = try? await server?.call(RecordAppEvent(event, targetVersion: version))
        }
        following = Task { [weak self] in
            await server.follow(SubscribeLibrary(), reply: { [weak self] event in
                self?.reportOpened(server)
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
                                 "session_items", "artifacts")
        let readsOnlyChats = !any("machines", "projects", "project_joins", "folders", "folder_references", "artifacts")
            && sessions != nil
        // Read with them, so a chat opened as soon as they show draws its saved choices.
        let readsSettings = any("settings", "sealed_secrets")
        async let machinesRead: Void = readsMachines ? machines.reload() : ()
        async let workspaceRead: Void = !readsWorkspace ? ()
            : readsOnlyChats ? workspace.refresh(sessions: sessions ?? []) : workspace.refresh()
        async let settingsRead: Void = readsSettings ? settings.reload() : ()
        _ = await (machinesRead, workspaceRead, settingsRead)
        // After the settings, which name the bots' host.
        if any("bots", "bot_chats") { await bots.loadSavedChats() }
        if any("artifacts", "artifact_versions") { await documents.reload() }
        if any("databases") { await databases.refresh() }
        if any("schedules", "sessions", "projects", "project_joins") { await scheduledTasks.reload() }
        if any("schedules", "sessions", "settings") { await agentTools.reload() }
        if any("usage_hours") { usage.usageChanged() }
        if any("browser_tabs", "machines") { await workspaceAssets.reloadTabs() }
        // After the settings, which say whether sign-ins are shared.
        if any("browser_cookies", "settings") { await workspaceAssets.reloadSignIns() }
        if any("sessions", "session_items", "projects", "project_joins", "folders", "bot_chats") { library.libraryChanged() }
    }

    /// Tells this Mac's server once per launch that the app opened, for its
    /// anonymous usage statistics: the app's own release, not one about to be restarted.
    private func reportOpened(_ server: ServerConnection) {
        guard !reportedOpening, server.isConnected else { return }
        reportedOpening = true
        DesktopUpdater.shared.serverReady()
        Task { _ = try? await server.call(RecordAppEvent(.opened)) }
    }

    @ObservationIgnored private var reportedOpening = false
}
