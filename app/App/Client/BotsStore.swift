import Foundation
import Observation
import WovenProtocol

/// A bots request the runtime or the host's server refused, in its own words.
struct BotsCallError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }

    static let notConnected = BotsCallError(message: "Channels are not connected.")
}

/// The bots on the bots' host: bots, groups, threads and onboarding. There is one set
/// of bots, on one machine chosen from the Woven machines. The UI connects to the
/// host's server directly for the bots; while that machine
/// is away, the bots and their chats show what this Mac's library holds.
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
    /// The host's server, connected to directly; this Mac's until a host is known.
    var server: ServerConnection? { connections?.connection(for: hostMachineID) ?? library }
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
                    try? await Task.sleep(for: .milliseconds(500))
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
                    try? await Task.sleep(for: .milliseconds(500))
                }
                live.cancel()
            }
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
    }

    /// Why the runtime is in its state, when the server says.
    var message: String? { status?.message }

    /// "This Mac", or the host's name.
    var displayName: String {
        guard let hostMachine else { return "Channels" }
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

    /// Bot chats on the host as the library holds them: which
    /// session holds which chat.
    private(set) var savedChats: [SavedBotChat] = []
    /// Each bot's chats with a turn running, while the runtime is live.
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
        if changed {
            for chat in chats.values { chat.reopen() }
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
            Task { await loadBots() }
        case .groupsChanged: Task { await loadGroups() }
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

    private func loadLive() async {
        async let bots: Void = loadBots()
        async let groups: Void = loadGroups()
        async let user: Void = loadUserName()
        async let onboarding: Void = refreshOnboarding()
        async let runs: Void = loadRuns()
        _ = await (bots, groups, user, onboarding, runs)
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

    private func loadUserName() async {
        await load { [self] in
            let user = try await call("user.get", as: BotsWire.UserName.self)
            if isConnected { userName = user.name }
        }
    }

    /// Which chats have a turn running, read whenever the runtime is reached anew;
    /// `runs.changed` keeps it level after that. A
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
            for botID in pushed { listed[botID] = runs[botID] }
            runs = listed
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

    /// A bot's main chat or own thread is running a turn.
    func isRunning(_ target: BotTarget) -> Bool {
        guard isConnected else { return false }
        guard let run = runs[target.botID] else { return false }
        return target.conversationID.map { run.threads.contains($0) } ?? run.main
    }

    /// One of the bot's own threads is running a turn.
    func isAnyThreadRunning(botID: String) -> Bool {
        guard isConnected else { return false }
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
        guard let host = hostMachineID, let workspace else { return [] }
        let names = Dictionary(bots.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let records = Dictionary((workspace.workspaceOverview?.botChats ?? []).map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        return savedChats.compactMap { chat -> BotChatSummary? in
            // A deleted bot's chats stay in the library, but not here.
            guard let record = records[chat.session.id], !hasLoadedBots || names[chat.botID] != nil else { return nil }
            let target = BotTarget(machineID: host, botID: chat.botID,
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

    private func showGroup(botID: String, groupID: String?) {
        bots = bots.map { bot in
            guard bot.id == botID else { return bot }
            var bot = bot
            bot.groupId = groupID
            return bot
        }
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

    // MARK: Open chats

    @ObservationIgnored private var chats: [BotConversationKey: BotChatStore] = [:]

    /// The open chat for one bot conversation (nil is its main chat), kept while the window lasts.
    func conversation(botID: String, conversationID: Int?) -> BotChatStore {
        let key = BotConversationKey(machineID: hostMachineID ?? "", botID: botID, conversationID: conversationID)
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
