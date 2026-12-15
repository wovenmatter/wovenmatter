import Foundation
import Observation
import Synchronization
import WovenProtocol

/// A bots request the runtime or the host's server refused, in its own words.
struct BotsCallError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }

    static let notConnected = BotsCallError(message: "Bots are not connected.")
}

/// The bots and the Forum, on the bots' host: bots, groups, threads, the Forum, onboarding
/// and resources. There is one set of bots, on one machine chosen from the Woven machines. The UI
/// connects to the host's server directly for the bots and the Forum; while that machine
/// is away, the bots and their chats show what this Mac's library holds.
@MainActor
@Observable
final class BotsStore {
    init() {}

    /// A message chosen in the Library to show in its bot chat or Forum room;
    /// the pane showing that chat scrolls to it and clears it.
    var pendingMessage: BotMessageTarget?

    /// This Mac's server, for what the library holds.
    @ObservationIgnored private(set) weak var library: ServerConnection?
    @ObservationIgnored private weak var connections: MachineConnections?
    /// This Mac, named with what the person sends so the replies' browser calls use its window.
    var thisMachineID: String? { library?.remote?.machine.id }
    /// The host's server, connected to directly; this Mac's until a host is known.
    var server: ServerConnection? {
        #if os(iOS)
        // A device never runs the bots: the host is always another machine, reached once its address is known.
        hostMachineID.flatMap { connections?.remotes[$0] }
        #else
        connections?.connection(for: hostMachineID) ?? library
        #endif
    }
    @ObservationIgnored private weak var machines: MachinesStore?
    @ObservationIgnored private weak var settings: SettingsStore?
    /// The sessions behind the bot chats, for whether each is unread.
    @ObservationIgnored private weak var workspace: WorkspaceStore?
    @ObservationIgnored private var following: Task<Void, Never>?

    /// Follows the bots on the host's server for as long as the app runs, moving to
    /// another machine's when the host changes. While the host cannot be reached the
    /// bots read as unreachable, from the library.
    func attach(_ connections: MachineConnections, machines: MachinesStore, settings: SettingsStore, workspace: WorkspaceStore) {
        self.library = connections.local
        self.connections = connections
        self.machines = machines
        self.settings = settings
        self.workspace = workspace
        following?.cancel()
        following = Task { [weak self] in
            while !Task.isCancelled {
                guard let server = self?.server else {
                    guard let self else { return }
                    // A host with no address yet (on a device) is as unreachable as one that is offline.
                    if let host = hostMachineID, state != .unreachable {
                        apply(BotsStatus(hostMachineID: host, state: .unreachable), reload: true)
                    }
                    await Self.untilChanged { _ = self.server }
                    continue
                }
                let live = Task { [weak self] in
                    await server.follow(SubscribeBots(), reply: { [weak self] opened in
                        self?.apply(opened.status, reload: true)
                    }, event: { [weak self] event in
                        self?.receive(event)
                    })
                }
                while !Task.isCancelled, let self, self.server === server {
                    if !server.isConnected, server !== library, let host = hostMachineID, state != .unreachable {
                        apply(BotsStatus(hostMachineID: host, state: .unreachable), reload: true)
                    }
                    await Self.untilChanged { _ = self.server; _ = server.isConnected; _ = self.state }
                }
                live.cancel()
            }
        }
    }

    /// Returns once something `read` reads changes, or the task is cancelled.
    /// Waiting this way does nothing while nothing changes, where a polling
    /// loop would wake the app every half second for as long as it runs.
    private static func untilChanged(_ read: @escaping @MainActor () -> Void) async {
        final class Waiter: Sendable { let continuation = Mutex<CheckedContinuation<Void, Never>?>(nil) }
        let waiter = Waiter()
        let resume: @Sendable () -> Void = { waiter.continuation.withLock { $0.take() }?.resume() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.continuation.withLock { $0 = continuation }
                withObservationTracking(read, onChange: resume)
                if Task.isCancelled { resume() }
            }
        } onCancel: {
            resume()
        }
    }

    // MARK: Host

    /// The runtime's state as the server last reported it.
    private var status: BotsStatus?

    /// The machine the bots live on; nil until one is chosen.
    var hostMachineID: String? {
        // An empty or unset setting is no host.
        (status?.hostMachineID ?? settings?.values[botsHostSetting]?.string).flatMap { $0.isEmpty ? nil : $0 }
    }
    var hostMachine: Machine? { hostMachineID.flatMap { id in machines?.machines.first { $0.id == id } } }

    /// The bots runtime on the host.
    var state: BotsState {
        guard hostMachineID != nil else { return .off }
        switch status?.state {
        case .ready: return .ready
        case .unreachable: return .unreachable
        case .failed: return .failed
        case .transferring: return .transferring
        case .off, .starting, nil: return .starting
        }
    }

    /// A transfer to another machine, while one runs.
    var transfer: BotsTransferProgress? { status?.transfer }
    /// Why the last transfer failed.
    private(set) var transferError: String?

    /// Moves the bots to `machineID`: the host's server stops them, sends them, and
    /// they start there. Returns once they run there or the transfer failed.
    func transfer(to machineID: String) async {
        transferError = nil
        do {
            guard let server else { throw ClientError.notConnected }
            _ = try await server.call(TransferBots(targetMachineID: machineID))
        } catch {
            transferError = (error as? ProtocolError)?.message ?? error.localizedDescription
        }
        // The old host removes its engine last, by itself unless sudo there asks for a password.
        await loadLeftEngines()
    }

    /// Why the runtime is in its state, when the server says.
    var message: String? { status?.message }
    /// The host's memory and disk, once its server has reported them.
    var capacity: BotMachineCapacity? {
        status?.capacity.map {
            BotMachineCapacity(memoryBytes: $0.memoryBytes, diskTotalBytes: $0.diskTotalBytes, diskFreeBytes: $0.diskFreeBytes,
                               diskUsedByBotsBytes: $0.diskUsedByBotsBytes)
        }
    }

    /// "This Mac", or the host's name.
    var displayName: String {
        guard let hostMachine else { return "Bots" }
        return hostMachine.isThisMachine ? "This Mac" : hostMachine.name
    }

    /// Makes `machineID` the bots' first host. This Mac's server refuses while any machine it
    /// reaches knows of bots: moving the bots is a transfer, not a new host.
    func chooseHost(_ machineID: String) async {
        guard hostMachineID == nil else { return }
        do {
            guard let library else { throw ClientError.notConnected }
            _ = try await library.call(ChooseBotsHost(machineID: machineID))
            loadError = nil
        } catch {
            loadError = (error as? ProtocolError)?.message ?? error.localizedDescription
        }
    }

    // MARK: Container engine

    /// What the host's container engine needs: installing before the bots can start, or
    /// updating while they run.
    var engineSetup: BotsEngineSetup? { hostMachineID == nil ? nil : status?.engineSetup }
    /// Why the last install, update or removal failed.
    private(set) var engineError: String?
    /// Machines the bots moved away from whose engine is still there, with what removing it needs.
    private(set) var leftEngines: [String: BotsEngineSetup] = [:]
    /// Machines whose engine is being removed from here.
    private(set) var removingEngines: Set<String> = []

    /// Installs or updates the engine on `machineID` with that machine's own server, which
    /// replies once that is done: the host, or a machine the bots are about to move to. A
    /// password sudo asks for or refuses is thrown for the password sheet; any other failure
    /// is also kept to show on the page.
    func setUpEngine(_ action: BotsEngineSetup.Action, password: String?, on machineID: String) async throws {
        engineError = nil
        do {
            _ = try await engineConnection(machineID).call(SetUpBotsEngine(action: action, password: password))
        } catch let error as ProtocolError where error.code == .passwordNeeded || error.code == .wrongPassword {
            throw error
        } catch {
            engineError = (error as? ProtocolError)?.message ?? error.localizedDescription
            throw error
        }
    }

    /// What the engine on `machineID` needs, from its own server; nil when nothing. Fails
    /// when that server cannot be asked, which is never taken for ready.
    func engineSetup(on machineID: String) async throws -> BotsEngineSetup? {
        try await engineConnection(machineID).call(ReadBotsEngine())
    }

    /// Asks every other connected machine whether the bots left their engine there.
    func loadLeftEngines() async {
        guard let machines else { return }
        var found: [String: BotsEngineSetup] = [:]
        for machine in machines.machines where machine.id != hostMachineID {
            guard let setup = (try? await engineSetup(on: machine.id)) ?? nil, setup.action == .remove else { continue }
            found[machine.id] = setup
        }
        leftEngines = found
    }

    /// Removes the engine the bots left on `machineID`, with its server.
    func removeLeftEngine(on machineID: String, password: String?) async throws {
        removingEngines.insert(machineID)
        defer { removingEngines.remove(machineID) }
        _ = try await engineConnection(machineID).call(SetUpBotsEngine(action: .remove, password: password))
        leftEngines[machineID] = nil
    }

    /// The connection to `machineID`'s own server, and to no other: a password goes only
    /// to the machine it was typed for.
    private func engineConnection(_ machineID: String) throws -> ServerConnection {
        guard let connection = machines?.connection(for: machineID), connection.remote?.machine.id == machineID else {
            throw ClientError.notConnected
        }
        return connection
    }

    // MARK: Resources

    private static let resourcesSetting = "bots.resources"

    /// The limits set for bots there; nil means the defaults.
    var resources: BotResourceSettings? {
        guard let fields = settings?.values[Self.resourcesSetting]?.objectValue else { return nil }
        func bytes(_ key: String) -> Int64? { fields[key]?.int.map(Int64.init) }
        return BotResourceSettings(poolBytes: bytes("poolBytes"), perBotBytes: bytes("perBotBytes"), diskBytes: bytes("diskBytes"))
    }

    func setResources(_ resources: BotResourceSettings) async throws {
        guard let settings else { throw ClientError.notConnected }
        func bytes(_ value: Int64?) -> JSONValue { value.map { .integer($0) } ?? .null }
        try await settings.set(Self.resourcesSetting, to: .object([
            "poolBytes": bytes(resources.poolBytes), "perBotBytes": bytes(resources.perBotBytes), "diskBytes": bytes(resources.diskBytes),
        ]))
    }

    // MARK: Bot access

    /// The setting `bots.wovenTools`: which bots may use the Woven tools, and which groups of
    /// them. Nil until the settings are read on the connection open now, so nothing is changed
    /// from defaults that were never saved or from a copy a reconnect left stale. As on the
    /// server, unset is the defaults and a value that cannot be read pauses.
    var wovenTools: BotsWovenTools? {
        guard let settings, settings.isCurrent else { return nil }
        guard let stored = settings.values[botsWovenToolsSetting] else { return BotsWovenTools() }
        return (try? stored.decode(BotsWovenTools.self)) ?? BotsWovenTools(paused: true)
    }

    /// Every bot's Woven tools are paused.
    var toolsPaused: Bool { wovenTools?.paused ?? false }

    func mayUseWovenTools(_ botID: String) -> Bool { wovenTools?.denied.contains(botID) != true }

    func setToolsPaused(_ paused: Bool) async throws {
        try await updateWovenTools { $0.paused = paused }
    }

    func setMayUseWovenTools(botID: String, _ allowed: Bool) async throws {
        try await updateWovenTools { tools in
            tools.denied.removeAll { $0 == botID }
            if !allowed { tools.denied.append(botID) }
        }
    }

    /// The groups every bot without its own set may use.
    func setDefaultToolGroups(_ groups: Set<ToolGroup>) async throws {
        try await updateWovenTools { $0.groups = groups }
    }

    /// A bot's own groups; nil has it follow the groups for every bot.
    func setToolGroups(botID: String, _ groups: Set<ToolGroup>?) async throws {
        try await updateWovenTools { $0.botGroups[botID] = groups }
    }

    private func updateWovenTools(_ change: (inout BotsWovenTools) -> Void) async throws {
        guard let settings, var tools = wovenTools else { throw ClientError.notConnected }
        change(&tools)
        try await settings.set(botsWovenToolsSetting, to: try JSONValue(encoding: tools))
    }

    // MARK: Bots runtime

    /// Connected to the bots runtime on the host's server.
    var isConnected: Bool { state == .ready && server?.isConnected == true }
    /// The host is away: the bots and their chats show what the library holds.
    var isReadingSaved: Bool { hostMachineID != nil && state == .unreachable }
    var isAvailable: Bool { hostMachine != nil && state == .ready }

    private(set) var hasLoadedBots = false
    private(set) var bots: [PiBotSummary] = []
    private(set) var groups: [PiBotGroup] = []
    /// Counts moves shown before they are saved: a read begun before one is out of date.
    @ObservationIgnored private var listsShown = 0
    /// Each bot's threads, once loaded.
    private(set) var threadsByBot: [String: [PiBotThread]] = [:]
    private(set) var forum: PiBotForumState?
    private(set) var forumSchedules: [PiBotForumSchedule]?
    private(set) var onboarding: PiBotOnboardingStatus?
    /// What the bots call the user.
    private(set) var userName = ""
    /// A bots update is running.
    private(set) var updating = false
    private(set) var progress: BotsUpdateProgress?
    /// Bots still on an older container image; Update bots moves them.
    private(set) var botsOnOlderImage = 0
    /// Bots an update would change: those, and the ones on an older toolchain or helper. Nil
    /// until `runtime.status` is read, and where the bots have no containers to update.
    private(set) var botsToUpdate: Int?
    /// Whether `runtime.status` has been read since the runtime was last reached.
    private(set) var updateStatusRead = false
    /// What went wrong in the last bots update, one line each.
    private(set) var updateFailures: [String] = []
    /// A bot has a chat or Forum turn running, which an update stops.
    var hasRunningWork: Bool { !runs.isEmpty || !forumRuns.isEmpty }
    private(set) var loadError: String?
    /// Bumped when profiles, roles or bots change, so settings pages read again.
    private(set) var settingsRevision = 0
    /// Bumped when a bot's container changes.
    private(set) var environmentRevision = 0
    /// Bumped when a bot's memory changes.
    private(set) var memoryRevision = 0
    /// A one-line message the window shows once, then clears.
    var notice: String?
    /// Composer text not sent yet, per open chat or room.
    let drafts = BotDraftStore()

    var layout: PiBotSidebarLayout { PiBotSidebarLayout(bots: bots, groups: groups) }

    func threads(for botID: String) -> [PiBotThread] { PiBotThread.sorted(threadsByBot[botID] ?? []) }

    /// Bot chats and Forum rooms on the host as the library holds them: which
    /// session holds which chat.
    private(set) var savedChats: [SavedBotChat] = []
    /// Each bot's chats with a turn running, while the runtime is live.
    private var runs: [String: BotRun] = [:]
    /// The Forum rooms (the Forum's and its threads') where a bot has a turn running,
    /// while the runtime is live.
    private var forumRuns: Set<Int> = []
    /// Per `runs.list` being read: the bots (and the Forum, as `BotTarget.forumBotID`)
    /// whose pushes arrived meanwhile, which are newer than that list.
    @ObservationIgnored private var runsPushedWhileListing: [UUID: Set<String>] = [:]

    private struct BotRun: Equatable {
        var main: Bool
        /// Its own threads by conversation id.
        var threads: Set<Int>
    }
    /// Bots whose threads have been asked for, so a change reads them again.
    @ObservationIgnored private var loadedThreads: Set<String> = []
    /// Whether the last status was live; a change reopens every open chat.
    @ObservationIgnored private var wasLive: Bool?

    /// Reads the bots again: from the runtime, or from the library while the host is away.
    func refresh() async {
        if isConnected { await loadLive() } else if isReadingSaved { await loadSaved() }
    }

    func apply(_ status: BotsStatus, reload: Bool = false) {
        let previousHost = hostMachineID
        self.status = status
        let live = state == .ready
        let changed = wasLive != live
        wasLive = live
        // A runtime that stopped or cannot be reached runs nothing that shows.
        if !live, !runs.isEmpty { runs = [:] }
        if !live, !forumRuns.isEmpty { forumRuns = [] }
        // Nor does it say how its update went: what it reports once reached again counts.
        if !live {
            updating = false
            botsOnOlderImage = 0
            botsToUpdate = nil
            updateStatusRead = false
        }
        if changed {
            for chat in chats.values { chat.reopen() }
            for room in rooms.values { room.reopen() }
        }
        if changed || reload { Task { await refresh() } }
        if hostMachineID != previousHost { Task { await loadSavedChats() } }
    }

    private func receive(_ event: BotsEvent) {
        switch event {
        case .status(let status): apply(status)
        case .message(let value):
            guard let message = try? value.decode(BotsWire.Message.self) else { return }
            receive(message)
        }
    }

    private func receive(_ message: BotsWire.Message) {
        switch message {
        case .botsChanged:
            settingsRevision += 1
            Task {
                await loadBots()
                if !updating { await loadRuntimeStatus() }
            }
        case .groupsChanged: Task { await loadGroups() }
        case .threadsChanged(let botID):
            if loadedThreads.contains(botID) { Task { await loadThreads(botID: botID) } }
        case .memoryChanged: memoryRevision += 1
        case .forumChanged: Task { await loadForum() }
        case .userChanged: Task { await loadUserName() }
        case .environmentChanged:
            environmentRevision += 1
            // A rebuilt or recreated container can change what an update would do.
            if !updating { Task { await loadRuntimeStatus() } }
        case .runsChanged(let botID, let main, let threads):
            for id in runsPushedWhileListing.keys { runsPushedWhileListing[id]?.insert(botID) }
            if main || !threads.isEmpty {
                runs[botID] = BotRun(main: main, threads: Set(threads))
            } else {
                runs[botID] = nil
            }
        case .runsForumChanged(let roomIDs):
            for id in runsPushedWhileListing.keys { runsPushedWhileListing[id]?.insert(BotTarget.forumBotID) }
            forumRuns = Set(roomIDs)
        case .runtimeUpdate(let botID, let phase, let error):
            // The run's last word stays on screen; a later run replaces it.
            let update = BotsUpdateProgress(botID: botID, phase: phase, error: error)
            progress = update
            // An update another window or Mac started shows here too, and a new run starts afresh.
            if phase != "done", !updating {
                updating = true
                updateFailures = []
            }
            // What failed stays after the run's last word, until the next run.
            if update.failed {
                let bot = botID.flatMap { id in bots.first { $0.id == id }?.name }
                updateFailures.append([bot, update.text].compactMap { $0 }.joined(separator: ": "))
            }
            if phase == "done" {
                updating = false
                Task { await loadRuntimeStatus(); await loadBots() }
            }
        case .event, .forumPost, .forumThinking: break
        }
    }

    private func loadLive() async {
        async let bots: Void = loadBots()
        async let groups: Void = loadGroups()
        async let forum: Void = loadForum()
        async let user: Void = loadUserName()
        async let onboarding: Void = refreshOnboarding()
        async let runtime: Void = loadRuntimeStatus()
        async let runs: Void = loadRuns()
        _ = await (bots, groups, forum, user, onboarding, runtime, runs)
        for botID in loadedThreads { await loadThreads(botID: botID) }
    }

    private func loadBots() async {
        let shown = listsShown
        await load { [self] in
            let list = try await call("bots.list", as: BotsWire.BotsList.self)
            // A move shown since this read began is newer than what it read.
            guard isConnected, shown == listsShown else { return }
            bots = list.bots.map(PiBotSummary.init)
            hasLoadedBots = true
        }
    }

    private func loadGroups() async {
        let shown = listsShown
        await load { [self] in
            let list = try await call("groups.list", as: BotsWire.GroupsList.self)
            if isConnected, shown == listsShown { groups = list.groups.map(PiBotGroup.init) }
        }
    }

    private func loadForum() async {
        await load { [self] in
            let state = try await call("forum.get", as: BotsWire.ForumState.self)
            if isConnected { forum = PiBotForumState(state) }
        }
    }

    private func loadUserName() async {
        await load { [self] in
            let user = try await call("user.get", as: BotsWire.UserName.self)
            if isConnected { userName = user.name }
        }
    }

    /// Which chats and Forum rooms have a turn running, read whenever the runtime is
    /// reached anew; `runs.changed` and `runs.forumChanged` keep it level after that. A
    /// push that arrives while the list is read is newer than it and stays.
    private func loadRuns() async {
        let listing = UUID()
        runsPushedWhileListing[listing] = []
        defer { runsPushedWhileListing[listing] = nil }
        await load { [self] in
            let list = try await call("runs.list", as: BotsWire.RunsList.self)
            guard isConnected else { return }
            let pushed = runsPushedWhileListing[listing] ?? []
            var listed = Dictionary(list.runs.map { ($0.botId, BotRun(main: $0.main, threads: Set($0.threads))) },
                                    uniquingKeysWith: { $1 })
            for botID in pushed where botID != BotTarget.forumBotID { listed[botID] = runs[botID] }
            runs = listed
            if !pushed.contains(BotTarget.forumBotID) { forumRuns = Set(list.forumRoomIds) }
        }
    }

    private func loadRuntimeStatus() async {
        await load { [self] in
            let image = try await call("runtime.status", as: BotsWire.RuntimeStatus.self).image
            botsOnOlderImage = image?.staleBots ?? 0
            botsToUpdate = image?.outdatedBots
            updateStatusRead = true
        }
    }

    /// The bots and their chats as the library holds them.
    private func loadSaved() async {
        guard let library, let host = hostMachineID else { return }
        do {
            let saved = try await library.call(ListSavedBots())
            guard !isConnected else { return }
            savedChats = saved.chats.filter { $0.session.machineID == host }
            bots = saved.bots.filter { $0.hostMachineID == host && !$0.trashed }
                .sorted { $0.createdAt < $1.createdAt }
                .map(PiBotSummary.init(saved:))
            groups = []
            threadsByBot = Dictionary(uniqueKeysWithValues: bots.map { bot in
                (bot.id, savedChats.filter { $0.kind == .thread && $0.botID == bot.id }.map(PiBotThread.init(saved:)))
            })
            forum = PiBotForumState(mainRoomId: savedChats.first { $0.kind == .forum }?.conversationID, paused: false, bots: [],
                                    threads: savedChats.filter { $0.kind == .forumThread }.map(PiBotForumThread.init(saved:)))
            onboarding = nil
            hasLoadedBots = true
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// Which session holds which chat on the host, read again when the library's bots
    /// or bot chats change and when the host changes. It leaves the bots and threads
    /// that show alone, live or saved.
    func loadSavedChats() async {
        guard let library, let host = hostMachineID else {
            if !savedChats.isEmpty { savedChats = [] }
            return
        }
        guard let saved = try? await library.call(ListSavedBots()), host == hostMachineID else { return }
        let chats = saved.chats.filter { $0.session.machineID == host }
        if chats != savedChats { savedChats = chats }
    }

    // MARK: Activity

    /// A bot's main channel or own thread, the Forum or a Forum thread is running a turn.
    /// In the Forum and its threads that is any bot's turn there.
    func isRunning(_ target: BotTarget) -> Bool {
        guard isConnected else { return false }
        if target.isForum {
            guard let room = target.conversationID ?? forum?.mainRoomId else { return false }
            return forumRuns.contains(room)
        }
        guard let run = runs[target.botID] else { return false }
        return target.conversationID.map { run.threads.contains($0) } ?? run.main
    }

    /// One of the bot's own threads, or of the Forum's, is running a turn.
    func isAnyThreadRunning(botID: String) -> Bool {
        guard isConnected else { return false }
        if botID == BotTarget.forumBotID {
            guard let main = forum?.mainRoomId else { return false }
            return forumRuns.contains { $0 != main }
        }
        return runs[botID]?.threads.isEmpty == false
    }

    /// A bot's main channel or own thread, the Forum or a Forum thread has a reply the
    /// person has not seen.
    func isUnread(_ target: BotTarget) -> Bool {
        let unread = chatIndex
        if target.isForum { return target.conversationID.map { unread.threads[BotTarget.forumBotID]?.contains($0) == true } ?? unread.forum }
        return target.conversationID.map { unread.threads[target.botID]?.contains($0) == true } ?? unread.main.contains(target.botID)
    }

    /// One of the bot's own threads, or of the Forum's, has a reply the person has not seen.
    func isAnyThreadUnread(botID: String) -> Bool {
        chatIndex.threads[botID]?.isEmpty == false
    }

    /// The last message sent or received in a bot's main channel, or in the Forum, on one
    /// line; with `includingThreads`, in any of its threads too.
    func lastMessage(botID: String, includingThreads: Bool) -> LastMessage? {
        let index = chatIndex
        let main = index.lastMessages[botID]
        guard includingThreads, let thread = index.lastThreadMessages[botID] else { return main }
        guard let main else { return thread }
        return thread.sortDate > main.sortDate ? thread : main
    }

    struct LastMessage: Equatable {
        let text: String
        let at: Date?

        fileprivate var sortDate: Date { at ?? .distantPast }
    }

    /// Which bot chats and Forum rooms have an unread reply, and their last messages, worked
    /// out again only when the bot sessions or the saved chats change: the sidebar asks once
    /// per row.
    private struct ChatIndex {
        var main: Set<String> = []
        /// Unread threads by bot, the Forum's under `BotTarget.forumBotID`.
        var threads: [String: Set<Int>] = [:]
        var forum = false
        /// The last message in each bot's main channel, the Forum's under `BotTarget.forumBotID`.
        var lastMessages: [String: LastMessage] = [:]
        /// The newest last message among each bot's threads, or the Forum's.
        var lastThreadMessages: [String: LastMessage] = [:]
    }

    @ObservationIgnored private var chatMemo: (chats: [WorkspaceConversationRecord], saved: [SavedBotChat], index: ChatIndex)?

    private var chatIndex: ChatIndex {
        let chats = workspace?.workspaceOverview?.botChats ?? []
        let saved = savedChats
        if let memo = chatMemo, memo.chats == chats, memo.saved == saved {
            // Equal but rebuilt: keep the new arrays, so the next check is a quick identity match.
            chatMemo = (chats, saved, memo.index)
            return memo.index
        }
        let records = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var index = ChatIndex()
        for chat in saved {
            guard let record = records[chat.session.id],
                  let botID = chat.kind == .forum || chat.kind == .forumThread ? BotTarget.forumBotID : chat.botID else { continue }
            let isThread = chat.kind == .thread || chat.kind == .forumThread
            if record.unread {
                switch chat.kind {
                case .main: index.main.insert(botID)
                case .forum: index.forum = true
                case .thread, .forumThread: index.threads[botID, default: []].insert(chat.conversationID)
                }
            }
            let text = ConversationMarkdownDocument.preview(record.lastMessagePreview ?? "", limit: 160)
            guard !text.isEmpty else { continue }
            let message = LastMessage(text: text, at: record.lastMessageAt)
            if !isThread {
                index.lastMessages[botID] = message
            } else if message.sortDate >= index.lastThreadMessages[botID]?.sortDate ?? .distantPast {
                index.lastThreadMessages[botID] = message
            }
        }
        chatMemo = (chats, saved, index)
        return index
    }

    func markRead(_ target: BotTarget) {
        guard let id = sessionID(for: target) else { return }
        workspace?.markConversationRead(id: id)
    }

    /// The session that holds a bot's main channel or own thread, the Forum or a Forum thread.
    func sessionID(for target: BotTarget) -> String? {
        (target.isForum ? savedForumRoom(roomID: target.conversationID)
            : savedChat(botID: target.botID, conversationID: target.conversationID))?.session.id
    }

    /// Every bot's main channel and own threads, the Forum and its threads, newest first.
    var chatSummaries: [BotChatSummary] {
        guard let host = hostMachineID, let workspace else { return [] }
        let names = Dictionary(bots.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let records = Dictionary((workspace.workspaceOverview?.botChats ?? []).map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        return savedChats.compactMap { chat -> BotChatSummary? in
            guard let record = records[chat.session.id] else { return nil }
            let target: BotTarget
            let title: String
            let botName: String?
            switch chat.kind {
            case .forum, .forumThread:
                target = .forum(machineID: host, roomID: chat.kind == .forumThread ? chat.conversationID : nil)
                title = chat.kind == .forum ? "Forum" : record.title
                botName = nil
            case .main, .thread:
                // A deleted bot's chats stay in the library, but not here.
                guard let botID = chat.botID, !hasLoadedBots || names[botID] != nil else { return nil }
                target = BotTarget(machineID: host, botID: botID, conversationID: chat.kind == .thread ? chat.conversationID : nil)
                botName = names[botID]
                title = chat.kind == .main ? (botName ?? record.title) : record.title
            }
            return BotChatSummary(
                sessionID: record.id, target: target, kind: chat.kind, title: title,
                botName: botName, preview: record.lastMessagePreview,
                lastActivityAt: record.lastMessageAt ?? chat.session.lastActivityAt, unread: record.unread,
                settledOrder: record.settledOrder, inboxPinOrder: record.inboxPinOrder)
        }
        .sorted { ($0.lastActivityAt, $0.sessionID) > ($1.lastActivityAt, $1.sessionID) }
    }

    /// A bot's saved conversation: its main channel when `conversationID` is nil.
    func savedChat(botID: String, conversationID: Int?) -> SavedBotChat? {
        savedChats.first { chat in
            chat.botID == botID && (conversationID.map { chat.conversationID == $0 } ?? (chat.kind == .main))
        }
    }

    /// A saved Forum room: the Forum itself when `roomID` is nil.
    func savedForumRoom(roomID: Int?) -> SavedBotChat? {
        savedChats.first { chat in
            roomID.map { chat.kind == .forumThread && chat.conversationID == $0 } ?? (chat.kind == .forum)
        }
    }

    // MARK: Requests

    /// One request of `bots/src/protocol.ts`, to the host's server.
    func call(_ type: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
        guard let server, isConnected else { throw BotsCallError.notConnected }
        var request = fields
        request["type"] = .string(type)
        do {
            return try await server.call(BotsCall(request: .object(request)))
        } catch let error as ProtocolError {
            throw BotsCallError(message: error.message)
        }
    }

    func call<T: Decodable>(_ type: String, _ fields: [String: JSONValue] = [:], as: T.Type) async throws -> T {
        try await call(type, fields).decode(T.self)
    }

    /// A read: its failure is reported where the bots' state shows.
    private func load(_ work: () async throws -> Void) async {
        do {
            try await work()
            loadError = nil
        } catch is CancellationError {
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// A command from the sidebar or a chat: its failure shows once in the window.
    private func attempt(_ work: () async throws -> Void) async {
        do { try await work() } catch { notice = error.localizedDescription }
    }

    // MARK: Sidebar commands

    func createBot(name: String) async -> PiBotSummary? {
        var created: PiBotSummary?
        await attempt { created = PiBotSummary(try await call("bots.create", ["name": .string(name)], as: BotsWire.BotResult.self).bot) }
        await loadBots()
        return created
    }

    func rename(botID: String, name: String) async {
        await attempt { _ = try await call("bots.rename", ["botId": .string(botID), "name": .string(name)]) }
        await loadBots()
    }

    func delete(botID: String) async {
        await attempt { _ = try await call("bots.delete", ["botId": .string(botID)]) }
        await loadBots()
    }

    func createGroup(name: String, adding botID: String? = nil) async {
        await attempt {
            let group = try await call("groups.create", ["name": .string(name)], as: BotsWire.GroupResult.self).group
            if let botID {
                _ = try await call("bots.setGroup", ["botId": .string(botID), "groupId": .string(group.id)])
            }
        }
        await loadGroups()
        await loadBots()
    }

    func renameGroup(id: String, name: String) async {
        await attempt { _ = try await call("groups.rename", ["groupId": .string(id), "name": .string(name)]) }
        await loadGroups()
    }

    func deleteGroup(id: String) async {
        await attempt { _ = try await call("groups.delete", ["groupId": .string(id)]) }
        await loadGroups()
        await loadBots()
    }

    private var groupOrder: [String] { groups.sorted { ($0.position, $0.id) < ($1.position, $1.id) }.map(\.id) }

    /// Moves at once, then saves; a failed save reads the groups again.
    func moveGroup(id: String, by offset: Int) {
        var ids = groupOrder
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        reorderGroups(ids)
    }

    func canMoveGroup(id: String, to targetID: String, _ placement: DropPlacement) -> Bool {
        groupOrder.moving(id, to: targetID, placement) != nil
    }

    /// Puts a dragged group on the other side of the one it was dropped on, at once.
    func moveGroup(id: String, to targetID: String, _ placement: DropPlacement) {
        guard let order = groupOrder.moving(id, to: targetID, placement) else { return }
        reorderGroups(order)
    }

    private func reorderGroups(_ ids: [String]) {
        groups = groups.map { group in
            var group = group
            group.position = ids.firstIndex(of: group.id) ?? group.position
            return group
        }
        listsShown += 1
        Task {
            await attempt { _ = try await call("groups.reorder", ["groupIds": .array(ids.map(JSONValue.string))]) }
            await loadGroups()
        }
    }

    /// Moves a bot one place up (-1) or down (1) in its list in the sidebar, at once; the
    /// order is stored for every bot, so Settings → Bots shows the same order.
    func moveBot(id: String, by offset: Int) {
        guard let ids = layout.order(moving: id, by: offset) else { return }
        saveBots(order: ids)
    }

    /// Puts a dragged bot on the other side of the bot it was dropped on, at once. Dropped
    /// beside a bot in another group, or outside any group, it moves to that list first.
    func moveBot(id: String, to targetID: String, _ placement: DropPlacement) {
        let group = layout.dropGroup(moving: id, beside: targetID)
        if let group { showGroup(botID: id, groupID: group?.id) }
        let ids = layout.order(moving: id, to: targetID, placement)
        guard group != nil || ids != nil else { return }
        saveBots(order: ids, group: group.map { ($0?.id, id) })
    }

    /// Shows the order, and the group change first, then saves them.
    private func saveBots(order ids: [String]?, group: (groupID: String?, botID: String)? = nil) {
        if let ids {
            let byID = Dictionary(bots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            bots = ids.compactMap { byID[$0] } + bots.filter { !ids.contains($0.id) }
        }
        listsShown += 1
        Task {
            await attempt {
                if let group {
                    _ = try await call("bots.setGroup", ["botId": .string(group.botID), "groupId": group.groupID.map(JSONValue.string) ?? .null])
                }
                if let ids { try await reorder(ids) }
            }
            await loadBots()
        }
    }

    private func reorder(_ ids: [String]) async throws {
        let list = try await call("bots.reorder", ["botIds": .array(ids.map(JSONValue.string))], as: BotsWire.BotsList.self)
        if isConnected { bots = list.bots.map(PiBotSummary.init) }
    }

    /// A team member is in its manager's group and moves with it.
    private func showGroup(botID: String, groupID: String?) {
        bots = bots.map { bot in
            guard bot.id == botID || bot.managerId == botID else { return bot }
            var bot = bot
            bot.groupId = groupID
            return bot
        }
    }

    /// From the sidebar: puts a bot on `managerID`'s team, or off any team with nil.
    func moveToTeam(botID: String, managerID: String?) async {
        await attempt { try await setTeam(botID: botID, managerID: managerID) }
        await loadBots()
    }

    /// Moves at once, then saves.
    func setGroup(botID: String, groupID: String?) {
        showGroup(botID: botID, groupID: groupID)
        saveBots(order: nil, group: (groupID, botID))
    }

    func setPinned(botID: String, conversationID: Int, pinned: Bool) async {
        await attempt {
            _ = try await call("thread.setPinned", ["botId": .string(botID), "conversationId": .integer(Int64(conversationID)),
                                                    "pinned": .bool(pinned)])
        }
        await loadThreads(botID: botID)
    }

    func loadThreads(botID: String) async {
        guard isConnected else { return }
        loadedThreads.insert(botID)
        await load { [self] in
            let list = try await call("threads.list", ["botId": .string(botID)], as: BotsWire.ThreadsList.self)
            if isConnected { threadsByBot[botID] = list.threads.map(PiBotThread.init) }
        }
    }

    // MARK: Forum

    func setForumPaused(_ paused: Bool) async {
        await attempt { forum = PiBotForumState(try await call("forum.setPaused", ["paused": .bool(paused)], as: BotsWire.ForumState.self)) }
    }

    func setForumThreadPinned(roomID: Int, pinned: Bool) async {
        await attempt { _ = try await call("forum.thread.setPinned", ["roomId": .integer(Int64(roomID)), "pinned": .bool(pinned)]) }
        await loadForum()
    }

    func setForumBotActive(botID: String, active: Bool) async {
        await attempt {
            forum = PiBotForumState(try await call("forum.setBotActive", ["botId": .string(botID), "active": .bool(active)],
                                                   as: BotsWire.ForumState.self))
        }
    }

    /// Re-reads the Forum's state, after a thread was started from a post.
    func refreshForum() async { await loadForum() }

    func loadForumSchedules() async {
        guard isConnected else { return }
        await load { [self] in
            forumSchedules = try await call("forum.schedules.list", as: BotsWire.ForumSchedulesList.self).schedules.map(PiBotForumSchedule.init)
        }
    }

    func deleteForumSchedule(id: String) async {
        await attempt {
            forumSchedules = try await call("forum.schedules.delete", ["scheduleId": .string(id)], as: BotsWire.ForumSchedulesList.self)
                .schedules.map(PiBotForumSchedule.init)
        }
    }

    /// Reports whether the schedule was saved, so the form keeps it otherwise.
    func saveForumSchedule(_ draft: PiBotForumScheduleDraft) async -> Bool {
        var saved = false
        await attempt {
            forumSchedules = try await call("forum.schedules.save", ["schedule": draft.wire], as: BotsWire.ForumSchedulesList.self)
                .schedules.map(PiBotForumSchedule.init)
            saved = true
        }
        return saved
    }

    // MARK: You and setup

    /// Reports whether the name was saved.
    func setUserName(_ name: String) async -> Bool {
        var saved = false
        await attempt {
            userName = try await call("user.setName", ["name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines))],
                                      as: BotsWire.UserName.self).name
            saved = true
        }
        return saved
    }

    func refreshOnboarding(onError: (String) -> Void = { _ in }) async {
        guard isConnected else { return }
        do {
            let status = try await call("onboarding.status", as: BotsWire.OnboardingStatus.self)
            onboarding = PiBotOnboardingStatus(mainModel: status.mainModel, mainModelAvailable: status.mainModelAvailable,
                                               signedIn: status.signedIn, needed: status.needed)
        } catch {
            loadError = error.localizedDescription
            onError(error.localizedDescription)
        }
    }

    func setOnboardingMainModel(_ model: String) async throws {
        _ = try await call("onboarding.setMainModel", ["model": .string(model)])
        settingsRevision += 1
        await refreshOnboarding()
    }

    // MARK: Updates

    /// Reads again which bots an update would change, for Check for updates.
    func refreshUpdateStatus() async {
        guard isConnected, !updating else { return }
        await loadRuntimeStatus()
    }

    /// Stops running work, snapshots each bot, moves it to the current image, and rolls back on
    /// failure. Progress arrives as `runtime.update` pushes. Settings → Updates starts it.
    func updateBots() async {
        guard !updating else { return }
        updating = true
        updateFailures = []
        progress = BotsUpdateProgress(botID: nil, phase: "stopping", error: nil)
        do {
            _ = try await call("runtime.update")
        } catch {
            updating = false
            progress = nil
            updateFailures = [error.localizedDescription]
        }
    }

    // MARK: Open chats and rooms

    @ObservationIgnored private var chats: [BotConversationKey: BotChatStore] = [:]
    @ObservationIgnored private var rooms: [Int?: ForumRoomStore] = [:]

    /// The open chat for one bot conversation (nil is its main channel), kept while the window lasts.
    func conversation(botID: String, conversationID: Int?) -> BotChatStore {
        let key = BotConversationKey(machineID: hostMachineID ?? "", botID: botID, conversationID: conversationID)
        if let chat = chats[key] { return chat }
        let chat = BotChatStore(key: key, bots: self)
        chats[key] = chat
        return chat
    }

    /// The open Forum room (nil is the Forum itself).
    func forumRoom(roomID: Int?) -> ForumRoomStore {
        if let room = rooms[roomID] { return room }
        let room = ForumRoomStore(key: BotConversationKey(machineID: hostMachineID ?? "", botID: BotTarget.forumBotID,
                                                          conversationID: roomID), bots: self)
        rooms[roomID] = room
        return room
    }
}

/// A bot chat's or Forum room's message, by both of its ids: the runtime's
/// entry or post (while the runtime is followed) and its place in the saved
/// session (while the library's copy is read).
struct BotMessageTarget: Equatable {
    /// `BotTarget.forumBotID` for the Forum.
    let botID: String
    let conversationID: Int
    let entry: Int?
    let sequence: Int
}
