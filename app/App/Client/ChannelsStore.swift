import Foundation
import Observation
import WovenProtocol

/// A channels request a runtime or a server refused, in its own words.
struct BotsCallError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }

    static let notConnected = BotsCallError(message: "Channels are not connected.")
}

/// The channels on every machine: each machine's server runs its own channels, and the
/// UI follows each one directly. A channel on a machine that is away shows what this Mac's
/// library holds. Groups and order are the synced setting `bots.layout`; what every channel
/// shares (profiles, models, your name) is answered by any machine's runtime.
@MainActor
@Observable
final class BotsStore {
    init() {}

    /// A message chosen in the Library to show in its bot chat;
    /// the pane showing that chat scrolls to it and clears it.
    var pendingMessage: BotMessageTarget?

    /// This Mac's server, for what the library holds.
    @ObservationIgnored private(set) weak var library: ServerConnection?
    @ObservationIgnored private weak var connections: MachineConnections?
    /// This Mac, named with what the person sends so the replies' browser calls use its window.
    var thisMachineID: String? { library?.remote?.machine.id }
    @ObservationIgnored private weak var machines: MachinesStore?
    @ObservationIgnored private weak var settings: SettingsStore?
    /// The sessions behind the bot chats, for whether each is unread.
    @ObservationIgnored private weak var workspace: WorkspaceStore?
    /// One follower per machine connection.
    @ObservationIgnored private var followers: [ObjectIdentifier: (connection: ServerConnection, task: Task<Void, Never>)] = [:]
    /// The machine each followed connection's runtime reported.
    @ObservationIgnored private var machineOfConnection: [ObjectIdentifier: String] = [:]

    /// Follows the channels on every machine's server for as long as the app runs.
    func attach(_ connections: MachineConnections, machines: MachinesStore, settings: SettingsStore, workspace: WorkspaceStore) {
        self.library = connections.local
        self.connections = connections
        self.machines = machines
        self.settings = settings
        self.workspace = workspace
        followConnections()
        connections.whenChanged { [weak self] in self?.followConnections() }
    }

    /// Starts following each connection not followed yet, and stops those gone.
    private func followConnections() {
        guard let connections else { return }
        #if os(iOS)
        // A device runs no channels: only the machines' servers have any.
        let current = connections.remotes.keys.sorted().compactMap { connections.remotes[$0] }
        #else
        let current = connections.all
        #endif
        let ids = Set(current.map(ObjectIdentifier.init))
        for (id, follower) in followers where !ids.contains(id) {
            follower.task.cancel()
            followers[id] = nil
            if let machine = machineOfConnection.removeValue(forKey: id) { forget(machine) }
        }
        for connection in current where followers[ObjectIdentifier(connection)] == nil {
            let id = ObjectIdentifier(connection)
            let task = Task { [weak self] in
                await connection.follow(SubscribeBots(), reply: { [weak self] opened in
                    self?.machineOfConnection[id] = opened.status.machineID
                    self?.apply(opened.status, reload: true)
                }, event: { [weak self] event in
                    self?.receive(event, from: id)
                })
            }
            followers[id] = (connection, task)
        }
        // A connection that dropped or came back changes what is live.
        refreshLiveness()
    }

    // MARK: Machines

    /// Each machine's runtime as its server last reported it, by machine id.
    private(set) var statuses: [String: BotsStatus] = [:]

    /// Machines that can run channels: this Mac first, then the others.
    var machineChoices: [Machine] { machines?.machines ?? [] }

    func machine(_ id: String?) -> Machine? { id.flatMap { id in machines?.machines.first { $0.id == id } } }

    /// "This Mac", or the machine's name.
    func displayName(of machineID: String?) -> String {
        guard let machine = machine(machineID) else { return "Channels" }
        return machine.isThisMachine ? "This Mac" : machine.name
    }

    /// A machine's runtime: unreachable while the UI cannot reach its server.
    func state(of machineID: String) -> BotsState {
        guard connections?.isConnected(machineID) == true else {
            return hostsChannels(machineID) ? .unreachable : .off
        }
        switch statuses[machineID]?.state {
        case .ready: return .ready
        case .unreachable: return .unreachable
        case .failed: return .failed
        case .starting: return .starting
        case .off, nil: return hostsChannels(machineID) ? .starting : .off
        }
    }

    /// Why a machine's runtime is in its state, when its server says.
    func message(of machineID: String) -> String? { statuses[machineID]?.message }

    /// The machines that run channels, or have them saved: this Mac first.
    var channelMachines: [String] {
        var ids = Set(statuses.filter { $0.value.state != .off }.map(\.key))
        ids.formUnion(savedBots.filter { !$0.trashed }.map(\.hostMachineID))
        let order = machineChoices.map(\.id)
        return ids.sorted { (order.firstIndex(of: $0) ?? .max, $0) < (order.firstIndex(of: $1) ?? .max, $1) }
    }

    private func hostsChannels(_ machineID: String) -> Bool {
        savedBots.contains { $0.hostMachineID == machineID && !$0.trashed } || liveBots[machineID]?.isEmpty == false
    }

    private func isReady(_ machineID: String) -> Bool { state(of: machineID) == .ready }

    /// The machine a channel runs on. While it moves, both machines list it until the old one
    /// lets it go: the library names the one it runs on.
    func machineID(of botID: String) -> String? {
        let live = liveBots.filter { $0.value.contains { $0.id == botID } }.map(\.key).sorted()
        let saved = savedBots.first { $0.id == botID }?.hostMachineID
        if live.count == 1 { return live[0] }
        if let saved, live.isEmpty || live.contains(saved) { return saved }
        return live.first
    }

    /// The server of the channel's machine.
    func server(for botID: String) -> ServerConnection? {
        #if os(iOS)
        // A device runs no channels, so its own core never serves one.
        guard let machine = machineID(of: botID) else { return nil }
        return connections?.remotes[machine]
        #else
        connections?.connection(for: machineID(of: botID)) ?? library
        #endif
    }

    /// The channel's machine's runtime is connected.
    func isLive(_ botID: String) -> Bool { machineID(of: botID).map(isReady) ?? false }
    /// The channel's machine is away: it shows what the library holds.
    func isReadingSaved(_ botID: String) -> Bool {
        guard let machine = machineID(of: botID) else { return false }
        return state(of: machine) == .unreachable
    }

    /// A channel moving to another machine, while it does.
    func moving(_ botID: String) -> BotsTransferProgress? {
        statuses.values.lazy.compactMap(\.moving).first { $0.botID == botID }
    }

    /// The machine whose runtime answers what every channel shares: this Mac's when it runs channels.
    var settingsMachineID: String? {
        if let here = thisMachineID, isReady(here) { return here }
        return statuses.keys.sorted().first(where: isReady)
    }

    // MARK: Moving a channel

    /// Moves a channel to another machine; returns once it runs there or the move failed.
    func move(botID: String, to machineID: String) async {
        await attempt {
            guard let server = server(for: botID), server.isConnected else { throw BotsCallError.notConnected }
            do {
                _ = try await server.call(MoveChannel(botID: botID, targetMachineID: machineID))
            } catch let error as ProtocolError {
                throw BotsCallError(message: error.message)
            }
        }
        await loadSavedChats()
        for machine in Array(statuses.keys) where isReady(machine) { await loadBots(on: machine) }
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

    // MARK: Channels runtimes

    /// Some machine's runtime is connected: what every channel shares can be read and changed.
    var isConnected: Bool { settingsMachineID != nil }

    /// Each ready machine's channels, as its runtime lists them.
    private var liveBots: [String: [PiBotSummary]] = [:]
    /// The channels as the library holds them.
    private var savedBots: [SavedBot] = []
    private var savedLoaded = false
    /// The sidebar's layout, shown before its write comes back.
    private var pendingLayout: BotsLayout?

    /// Every channel's list has been read once.
    var hasLoadedBots: Bool { savedLoaded && channelMachines.allSatisfy { !isReady($0) || liveBots[$0] != nil } }
    /// Some channel exists, live or saved.
    var hasChannels: Bool { !bots.isEmpty || savedBots.contains { !$0.trashed } }

    /// Every channel, in the sidebar's order, with its group.
    var bots: [PiBotSummary] {
        var all: [PiBotSummary] = []
        for machine in channelMachines {
            if isReady(machine), let live = liveBots[machine] {
                all += live
            } else {
                all += savedBots.filter { $0.hostMachineID == machine && !$0.trashed }.map(PiBotSummary.init(saved:))
            }
        }
        // A channel two machines list while it moves shows once, where it runs.
        all = all.filter { bot in all.filter { $0.id == bot.id }.count == 1 || bot.machineID == machineID(of: bot.id) }
        let layout = self.layoutSetting
        let place = Dictionary(layout.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let groups = Set(layout.groups.map(\.id))
        return all.sorted { lhs, rhs in
            (place[lhs.id] ?? .max, lhs.createdAt, lhs.id) < (place[rhs.id] ?? .max, rhs.createdAt, rhs.id)
        }.map { bot in
            var bot = bot
            bot.groupId = layout.groupOf[bot.id].flatMap { groups.contains($0) ? $0 : nil }
            return bot
        }
    }

    /// The groups, in their order.
    var groups: [PiBotGroup] {
        layoutSetting.groups.enumerated().map { PiBotGroup(id: $1.id, name: $1.name, position: $0) }
    }

    /// Each bot's threads, once loaded.
    private(set) var threadsByBot: [String: [PiBotThread]] = [:]
    private(set) var onboarding: PiBotOnboardingStatus?
    /// What the bots call the user.
    private(set) var userName = ""
    private(set) var loadError: String?
    /// Bumped when profiles, roles or bots change, so settings pages read again.
    private(set) var settingsRevision = 0
    /// Bumped when a bot's memory changes.
    private(set) var memoryRevision = 0
    /// A one-line message the window shows once, then clears.
    var notice: String?
    /// Composer text not sent yet, per open chat.
    let drafts = BotDraftStore()

    var layout: PiBotSidebarLayout { PiBotSidebarLayout(bots: bots, groups: groups) }

    func threads(for botID: String) -> [PiBotThread] { PiBotThread.sorted(threadsByBot[botID] ?? []) }

    /// Bot chats as the library holds them, each saved by its channel's machine.
    private(set) var savedChats: [SavedBotChat] = []
    /// Each bot's chats with a turn running, while its runtime is live.
    private var runs: [String: BotRun] = [:]
    /// Per `runs.list` being read: the bots whose pushes arrived meanwhile, which are newer than that list.
    @ObservationIgnored private var runsPushedWhileListing: [UUID: Set<String>] = [:]

    private struct BotRun: Equatable {
        var main: Bool
        /// Its own threads by conversation id.
        var threads: Set<Int>
    }
    /// Bots whose threads have been asked for, so a change reads them again.
    @ObservationIgnored private var loadedThreads: Set<String> = []
    /// The machines whose runtime was live when last looked at; a change reopens their open chats.
    @ObservationIgnored private var liveMachines: Set<String> = []

    /// The sidebar's layout: the setting, or the change being saved.
    private var layoutSetting: BotsLayout {
        if let pendingLayout { return pendingLayout }
        return (settings?.values[botsLayoutSetting]).flatMap { try? $0.decode(BotsLayout.self) } ?? BotsLayout()
    }

    /// Reads every machine's channels again, and the library's.
    func refresh() async {
        await loadSavedChats()
        for machine in Array(statuses.keys) where isReady(machine) { await loadLive(machine) }
        if settingsMachineID != nil {
            await loadUserName()
            await refreshOnboarding()
        }
    }

    func apply(_ status: BotsStatus, reload: Bool = false) {
        let machine = status.machineID
        statuses[machine] = status
        let changed = refreshLiveness()
        if reload || changed.contains(machine) {
            Task { [weak self] in
                guard let self else { return }
                if isReady(machine) { await loadLive(machine) } else { liveBots[machine] = nil }
                await loadSavedChats()
                if settingsMachineID != nil { await loadUserName(); await refreshOnboarding() }
            }
        }
    }

    /// A machine's server is gone.
    private func forget(_ machine: String) {
        statuses[machine] = nil
        liveBots[machine] = nil
        refreshLiveness()
    }

    /// Notes which machines are live; the open chats of one that changed follow it again, and a
    /// runtime that is not live runs nothing that shows. Returns the machines that changed.
    @discardableResult
    private func refreshLiveness() -> Set<String> {
        let live = Set(statuses.keys.filter(isReady))
        let changed = live.symmetricDifference(liveMachines)
        guard !changed.isEmpty else { return [] }
        liveMachines = live
        for machine in changed where !live.contains(machine) {
            for botID in runs.keys where machineID(of: botID) == machine { runs[botID] = nil }
        }
        for chat in chats.values where changed.contains(machineID(of: chat.key.botID) ?? chat.key.machineID) { chat.reopen() }
        return changed
    }

    private func receive(_ event: BotsEvent, from connection: ObjectIdentifier) {
        switch event {
        case .status(let status):
            machineOfConnection[connection] = status.machineID
            apply(status)
        case .message(let value):
            guard let message = try? value.decode(BotsWire.Message.self), let machine = machineOfConnection[connection] else { return }
            receive(message, from: machine)
        }
    }

    private func receive(_ message: BotsWire.Message, from machine: String) {
        switch message {
        case .botsChanged:
            settingsRevision += 1
            Task { await loadBots(on: machine) }
        case .threadsChanged(let botID):
            if loadedThreads.contains(botID) { Task { await loadThreads(botID: botID) } }
        case .memoryChanged: memoryRevision += 1
        case .userChanged: Task { await loadUserName() }
        case .runsChanged(let botID, let main, let threads):
            for id in runsPushedWhileListing.keys { runsPushedWhileListing[id]?.insert(botID) }
            if main || !threads.isEmpty {
                runs[botID] = BotRun(main: main, threads: Set(threads))
            } else {
                runs[botID] = nil
            }
        case .event: break
        }
    }

    private func loadLive(_ machine: String) async {
        await loadBots(on: machine)
        await loadRuns(on: machine)
        for botID in loadedThreads where machineID(of: botID) == machine { await loadThreads(botID: botID) }
    }

    private func loadBots(on machine: String) async {
        await load { [self] in
            let list = try await call(on: machine, "bots.list", as: BotsWire.BotsList.self)
            guard isReady(machine) else { return }
            liveBots[machine] = list.bots.map { PiBotSummary($0, machineID: machine) }
        }
    }

    private func loadUserName() async {
        await load { [self] in
            let user = try await call("user.get", as: BotsWire.UserName.self)
            if isConnected { userName = user.name }
        }
    }

    /// Which chats have a turn running on one machine, read whenever its runtime is reached
    /// anew; `runs.changed` keeps it level after that. A push that arrives while the list is
    /// read is newer than it and stays.
    private func loadRuns(on machine: String) async {
        let listing = UUID()
        runsPushedWhileListing[listing] = []
        defer { runsPushedWhileListing[listing] = nil }
        await load { [self] in
            let list = try await call(on: machine, "runs.list", as: BotsWire.RunsList.self)
            guard isReady(machine) else { return }
            let pushed = runsPushedWhileListing[listing] ?? []
            for botID in runs.keys where machineID(of: botID) == machine && !pushed.contains(botID) { runs[botID] = nil }
            for run in list.runs where !pushed.contains(run.botId) {
                runs[run.botId] = BotRun(main: run.main, threads: Set(run.threads))
            }
        }
    }

    /// The channels and their chats as the library holds them, read again when the library's
    /// bots or bot chats change. A channel's chats are those its machine saved; a channel whose
    /// machine is away shows its threads from them.
    func loadSavedChats() async {
        guard let library, let saved = try? await library.call(ListSavedBots()) else { return }
        let hosts = Dictionary(saved.bots.map { ($0.id, $0.hostMachineID) }, uniquingKeysWith: { first, _ in first })
        let chats = saved.chats.filter { hosts[$0.botID] == $0.session.machineID }
        if saved.bots != savedBots { savedBots = saved.bots }
        if chats != savedChats { savedChats = chats }
        savedLoaded = true
        for bot in saved.bots where !bot.trashed && !isReady(bot.hostMachineID) {
            threadsByBot[bot.id] = chats.filter { $0.kind == .thread && $0.botID == bot.id }.map(PiBotThread.init(saved:))
        }
    }

    // MARK: Activity

    /// A bot's main chat or own thread is running a turn.
    func isRunning(_ target: BotTarget) -> Bool {
        guard isLive(target.botID) else { return false }
        guard let run = runs[target.botID] else { return false }
        return target.conversationID.map { run.threads.contains($0) } ?? run.main
    }

    /// One of the bot's own threads is running a turn.
    func isAnyThreadRunning(botID: String) -> Bool {
        guard isLive(botID) else { return false }
        return runs[botID]?.threads.isEmpty == false
    }

    /// A bot's main chat or own thread has a reply the person has not seen.
    func isUnread(_ target: BotTarget) -> Bool {
        let unread = chatIndex
        return target.conversationID.map { unread.threads[target.botID]?.contains($0) == true } ?? unread.main.contains(target.botID)
    }

    /// One of the bot's own threads has a reply the person has not seen.
    func isAnyThreadUnread(botID: String) -> Bool {
        chatIndex.threads[botID]?.isEmpty == false
    }

    /// The last message sent or received in a bot's main chat, on one line; with `includingThreads`, in any of its threads too.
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

    /// Which bot chats have an unread reply, and their last messages, worked
    /// out again only when the bot sessions or the saved chats change: the sidebar asks once
    /// per row.
    private struct ChatIndex {
        var main: Set<String> = []
        /// Unread threads by bot.
        var threads: [String: Set<Int>] = [:]
        /// The last message in each bot's main chat.
        var lastMessages: [String: LastMessage] = [:]
        /// The newest last message among each bot's threads.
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
            guard let record = records[chat.session.id] else { continue }
            let botID = chat.botID
            let isThread = chat.kind == .thread
            if record.unread {
                switch chat.kind {
                case .main: index.main.insert(botID)
                case .thread: index.threads[botID, default: []].insert(chat.conversationID)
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

    /// The session that holds a bot's main chat or own thread.
    func sessionID(for target: BotTarget) -> String? {
        savedChat(botID: target.botID, conversationID: target.conversationID)?.session.id
    }

    /// Every bot's main chat and own threads, newest first.
    var chatSummaries: [BotChatSummary] {
        guard let workspace else { return [] }
        let names = Dictionary(bots.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let records = Dictionary((workspace.workspaceOverview?.botChats ?? []).map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        return savedChats.compactMap { chat -> BotChatSummary? in
            // A deleted bot's chats stay in the library, but not here.
            guard let record = records[chat.session.id], !hasLoadedBots || names[chat.botID] != nil else { return nil }
            let target = BotTarget(machineID: chat.session.machineID, botID: chat.botID,
                                   conversationID: chat.kind == .thread ? chat.conversationID : nil)
            let botName = names[chat.botID]
            let title = chat.kind == .main ? (botName ?? record.title) : record.title
            return BotChatSummary(
                sessionID: record.id, target: target, kind: chat.kind, title: title,
                botName: botName, preview: record.lastMessagePreview,
                lastActivityAt: record.lastMessageAt ?? chat.session.lastActivityAt, unread: record.unread,
                settledOrder: record.settledOrder, inboxPinOrder: record.inboxPinOrder)
        }
        .sorted { ($0.lastActivityAt, $0.sessionID) > ($1.lastActivityAt, $1.sessionID) }
    }

    /// A bot's saved conversation: its main chat when `conversationID` is nil.
    func savedChat(botID: String, conversationID: Int?) -> SavedBotChat? {
        savedChats.first { chat in
            chat.botID == botID && (conversationID.map { chat.conversationID == $0 } ?? (chat.kind == .main))
        }
    }

    // MARK: Requests

    /// One request of `bots/src/protocol.ts`: one about a channel (`botId`) to its machine's
    /// server, any other to the machine whose runtime answers what every channel shares.
    func call(_ type: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
        if let botID = fields["botId"]?.string {
            guard let machine = machineID(of: botID) ?? settingsMachineID else { throw BotsCallError.notConnected }
            return try await call(on: machine, type, fields)
        }
        guard let machine = settingsMachineID else { throw BotsCallError.notConnected }
        return try await call(on: machine, type, fields)
    }

    func call<T: Decodable>(_ type: String, _ fields: [String: JSONValue] = [:], as: T.Type) async throws -> T {
        try await call(type, fields).decode(T.self)
    }

    /// One request to one machine's server.
    func call(on machine: String, _ type: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
        guard let server = connections?.connection(for: machine), server.isConnected else { throw BotsCallError.notConnected }
        var request = fields
        request["type"] = .string(type)
        do {
            return try await server.call(BotsCall(request: .object(request)))
        } catch let error as ProtocolError {
            throw BotsCallError(message: error.message)
        }
    }

    func call<T: Decodable>(on machine: String, _ type: String, _ fields: [String: JSONValue] = [:], as: T.Type) async throws -> T {
        try await call(on: machine, type, fields).decode(T.self)
    }

    /// A request to every machine whose runtime is live, each answer with its machine.
    func callEach<T: Decodable>(_ type: String, as: T.Type) async throws -> [(machine: String, reply: T)] {
        var replies: [(String, T)] = []
        for machine in channelMachines where isReady(machine) {
            replies.append((machine, try await call(on: machine, type, as: T.self)))
        }
        return replies
    }

    /// A read: its failure is reported where the channels' state shows.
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

    /// Makes a channel on `machineID`, starting the channels there when none run yet.
    func createBot(name: String, on machineID: String, first: Bool = false) async -> PiBotSummary? {
        var created: PiBotSummary?
        await attempt {
            var fields: [String: JSONValue] = ["name": .string(name)]
            if first { fields["first"] = .bool(true) }
            let bot = try await createCall(on: machineID, fields)
            if first { firstChannelMachineID = machineID }
            created = PiBotSummary(bot, machineID: machineID)
        }
        await loadBots(on: machineID)
        if first { await refreshOnboarding() }
        return created
    }

    /// `bots.create` goes to a machine whose runtime may not run yet.
    private func createCall(on machine: String, _ fields: [String: JSONValue]) async throws -> BotsWire.BotSummary {
        guard let server = connections?.connection(for: machine), server.isConnected else { throw BotsCallError.notConnected }
        var request = fields
        request["type"] = .string("bots.create")
        do {
            return try await server.call(BotsCall(request: .object(request))).decode(BotsWire.BotResult.self).bot
        } catch let error as ProtocolError {
            throw BotsCallError(message: error.message)
        }
    }

    func rename(botID: String, name: String) async {
        await attempt { _ = try await call("bots.rename", ["botId": .string(botID), "name": .string(name)]) }
        if let machine = machineID(of: botID) { await loadBots(on: machine) }
    }

    func delete(botID: String) async {
        await attempt { _ = try await call("bots.delete", ["botId": .string(botID)]) }
        if let machine = machineID(of: botID) { await loadBots(on: machine) }
    }

    /// Shows the layout change at once, then saves it; a failed save shows the stored one again.
    private func changeLayout(_ change: (inout BotsLayout) -> Void) {
        var layout = layoutSetting
        // Every channel shown has its place, so moving one keeps the rest where they are.
        layout.order = bots.map(\.id)
        change(&layout)
        pendingLayout = layout
        Task {
            await attempt {
                guard let settings else { throw BotsCallError.notConnected }
                try await settings.set(botsLayoutSetting, to: try JSONValue(encoding: layout))
            }
            if pendingLayout == layout { pendingLayout = nil }
        }
    }

    func createGroup(name: String, adding botID: String? = nil) async {
        changeLayout { layout in
            let id = UUID().uuidString.lowercased()
            layout.groups.append(.init(id: id, name: name))
            if let botID { layout.groupOf[botID] = id }
        }
    }

    func renameGroup(id: String, name: String) async {
        changeLayout { layout in
            if let index = layout.groups.firstIndex(where: { $0.id == id }) { layout.groups[index].name = name }
        }
    }

    func deleteGroup(id: String) async {
        changeLayout { layout in
            layout.groups.removeAll { $0.id == id }
            layout.groupOf = layout.groupOf.filter { $0.value != id }
        }
    }

    private var groupOrder: [String] { groups.map(\.id) }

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
        changeLayout { layout in
            let byID = Dictionary(layout.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            layout.groups = ids.compactMap { byID[$0] }
        }
    }

    /// Moves a channel one place up (-1) or down (1) in its list in the sidebar, at once.
    func moveBot(id: String, by offset: Int) {
        guard let ids = layout.order(moving: id, by: offset) else { return }
        changeLayout { $0.order = ids }
    }

    /// Puts a dragged channel on the other side of the one it was dropped on, at once. Dropped
    /// beside a channel in another group, or outside any group, it moves to that list first.
    func moveBot(id: String, to targetID: String, _ placement: DropPlacement) {
        let group = layout.dropGroup(moving: id, beside: targetID)
        var moved = layout
        if let group {
            moved = PiBotSidebarLayout(bots: bots.map { bot in
                var bot = bot
                if bot.id == id { bot.groupId = group?.id }
                return bot
            }, groups: groups)
        }
        let ids = moved.order(moving: id, to: targetID, placement)
        guard group != nil || ids != nil else { return }
        changeLayout { layout in
            if let group { layout.groupOf[id] = group?.id }
            if let ids { layout.order = ids }
        }
    }

    /// Moves at once, then saves.
    func setGroup(botID: String, groupID: String?) {
        changeLayout { $0.groupOf[botID] = groupID }
    }

    func setPinned(botID: String, conversationID: Int, pinned: Bool) async {
        await attempt {
            _ = try await call("thread.setPinned", ["botId": .string(botID), "conversationId": .integer(Int64(conversationID)),
                                                    "pinned": .bool(pinned)])
        }
        await loadThreads(botID: botID)
    }

    func loadThreads(botID: String) async {
        guard isLive(botID) else { return }
        loadedThreads.insert(botID)
        await load { [self] in
            let list = try await call("threads.list", ["botId": .string(botID)], as: BotsWire.ThreadsList.self)
            if isLive(botID) { threadsByBot[botID] = list.threads.map(PiBotThread.init) }
        }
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

    /// The machine the person's first channel was just made on: its sign-ins and its greeting.
    @ObservationIgnored private var firstChannelMachineID: String?
    private var onboardingMachineID: String? {
        if let first = firstChannelMachineID, isReady(first) { return first }
        return settingsMachineID
    }

    func refreshOnboarding(onError: (String) -> Void = { _ in }) async {
        guard let machine = onboardingMachineID else { return }
        do {
            let status = try await call(on: machine, "onboarding.status", as: BotsWire.OnboardingStatus.self)
            onboarding = PiBotOnboardingStatus(mainModel: status.mainModel, mainModelAvailable: status.mainModelAvailable,
                                               signedIn: status.signedIn, needed: status.needed)
        } catch {
            loadError = error.localizedDescription
            onError(error.localizedDescription)
        }
    }

    func setOnboardingMainModel(_ model: String) async throws {
        guard let machine = onboardingMachineID else { throw BotsCallError.notConnected }
        _ = try await call(on: machine, "onboarding.setMainModel", ["model": .string(model)])
        settingsRevision += 1
        await refreshOnboarding()
    }

    // MARK: Open chats

    @ObservationIgnored private var chats: [BotConversationKey: BotChatStore] = [:]

    /// The open chat for one bot conversation (nil is its main chat), kept while the window lasts.
    func conversation(botID: String, conversationID: Int?) -> BotChatStore {
        let key = BotConversationKey(machineID: machineID(of: botID) ?? "", botID: botID, conversationID: conversationID)
        if let chat = chats[key] { return chat }
        let chat = BotChatStore(key: key, bots: self)
        chats[key] = chat
        return chat
    }
}

/// A bot chat's message, by both of its ids: the runtime's entry (while the
/// runtime is followed) and its place in the saved session (while the
/// library's copy is read).
struct BotMessageTarget: Equatable {
    let botID: String
    let conversationID: Int
    let entry: Int?
    let sequence: Int
}
