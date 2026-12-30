import Foundation
import Observation
import WovenProtocol

/// A channels request a runtime or a server refused, in its own words.
struct ChannelsCallError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }

    static let notConnected = ChannelsCallError(message: "Channels are not connected.")
}

extension ServerConnection: ChannelCardLink {
    var connectedMachineID: String? { remote?.machine.id }
}

/// The channels on every machine: each machine's server runs its own channels, and the
/// UI follows each one directly. A channel on a machine that is away shows what this Mac's
/// library holds. Groups and order are the synced setting `channels.layout`; what every channel
/// shares (profiles, models, your name) is answered by any machine's runtime.
@MainActor
@Observable
final class ChannelsStore {
    init() {}

    /// A message chosen in the Library to show in its channel chat;
    /// the pane showing that chat scrolls to it and clears it.
    var pendingMessage: ChannelMessageTarget?

    /// This Mac's server, for what the library holds.
    @ObservationIgnored private(set) weak var library: ServerConnection?
    @ObservationIgnored private weak var connections: MachineConnections?
    /// This Mac, named with what the person sends so the replies' browser calls use its window.
    var thisMachineID: String? { library?.remote?.machine.id }
    @ObservationIgnored private weak var machines: MachinesStore?
    @ObservationIgnored private weak var settings: SettingsStore?
    /// The sessions behind the channel chats, for whether each is unread.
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
        _ = ContentFiles.uploads // Clears the copies an upload left when the app ended.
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
                await connection.follow(SubscribeChannels(), reply: { [weak self] opened in
                    self?.machineOfConnection[id] = opened.status.machineID
                    self?.cards.opened(opened.prompts ?? [], on: opened.status.machineID, over: connection)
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
    private(set) var statuses: [String: ChannelsStatus] = [:]

    /// Machines that can run channels: this Mac first, then the others.
    var machineChoices: [Machine] { machines?.machines ?? [] }

    /// Machines a new channel can start on now.
    var newChannelMachines: [Machine] { machineChoices.filter(\.isOnline) }

    func machine(_ id: String?) -> Machine? { id.flatMap { id in machines?.machines.first { $0.id == id } } }

    /// "This Mac", or the machine's name.
    func displayName(of machineID: String?) -> String {
        guard let machine = machine(machineID) else { return "Channels" }
        return machine.isThisMachine ? "This Mac" : machine.name
    }

    /// A machine's runtime: unreachable while the UI cannot reach its server.
    func state(of machineID: String) -> ChannelsState {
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
        ids.formUnion(savedChannels.filter { !$0.trashed }.map(\.hostMachineID))
        let order = machineChoices.map(\.id)
        return ids.sorted { (order.firstIndex(of: $0) ?? .max, $0) < (order.firstIndex(of: $1) ?? .max, $1) }
    }

    private func hostsChannels(_ machineID: String) -> Bool {
        savedChannels.contains { $0.hostMachineID == machineID && !$0.trashed }
    }

    private func isReady(_ machineID: String) -> Bool { state(of: machineID) == .ready }

    /// The machine a channel runs on. While it moves, both machines list it until the old one
    /// lets it go: the library names the one it runs on.
    func machineID(of channelID: String) -> String? {
        lists.machineID(of: channelID, saved: savedChannels.first { $0.id == channelID }?.hostMachineID)
    }

    /// The server of the channel's machine.
    func server(for channelID: String) -> ServerConnection? {
        #if os(iOS)
        // A device runs no channels, so its own core never serves one.
        guard let machine = machineID(of: channelID) else { return nil }
        return connections?.remotes[machine]
        #else
        connections?.connection(for: machineID(of: channelID)) ?? library
        #endif
    }

    /// A message's files as the channel's machine takes them, put in its content store
    /// first when it is another machine, as a chat's are. They go as they were attached,
    /// from this device's content store: the originals may have changed or gone since.
    func attachments(_ drafts: [AgentMessageAttachmentDraft], for channelID: String) async throws -> [Attachment] {
        guard let workspace, let server = server(for: channelID), server.isConnected else { throw ChannelsCallError.notConnected }
        var attachments: [Attachment] = []
        for var draft in drafts {
            try Task.checkCancellation()
            // A copy only this upload has: one made to be opened can be edited in another app.
            var copy: URL?
            defer { if let copy { try? FileManager.default.removeItem(at: copy) } }
            if case .file(let file) = draft, server !== library {
                let staged = try await ContentFiles.file(digest: file.contentHash, name: UUID().uuidString, server: library,
                                                          in: ContentFiles.uploads)
                copy = staged
                draft = .file(AgentFileAttachmentDraft(id: file.id, kind: file.kind, fileName: file.fileName, mimeType: file.mimeType,
                                                       sizeBytes: file.sizeBytes, contentHash: file.contentHash, localURL: staged))
                try Task.checkCancellation()
            }
            attachments += try await workspace.attachments([draft], on: server)
        }
        return attachments
    }

    /// The channel's machine's runtime is connected.
    func isLive(_ channelID: String) -> Bool { machineID(of: channelID).map(isReady) ?? false }
    /// The channel's machine is away: it shows what the library holds.
    func isReadingSaved(_ channelID: String) -> Bool {
        guard let machine = machineID(of: channelID) else { return false }
        return state(of: machine) == .unreachable
    }

    /// A channel moving to another machine, while it does.
    func moving(_ channelID: String) -> ChannelsTransferProgress? {
        statuses.values.lazy.compactMap(\.moving).first { $0.channelID == channelID }
    }

    /// The machine whose runtime answers what every channel shares: this Mac's when it runs channels.
    var settingsMachineID: String? {
        if let here = thisMachineID, isReady(here) { return here }
        return statuses.keys.sorted().first(where: isReady)
    }

    // MARK: Moving a channel

    /// Moves a channel to another machine; returns once it runs there or the move failed.
    func move(channelID: String, to machineID: String) async {
        await attempt {
            guard let server = server(for: channelID), server.isConnected else { throw ChannelsCallError.notConnected }
            do {
                _ = try await server.call(MoveChannel(channelID: channelID, targetMachineID: machineID))
            } catch let error as ProtocolError {
                throw ChannelsCallError(message: error.message)
            }
        }
        await loadSavedChats()
        for machine in Array(statuses.keys) where isReady(machine) { await loadChannels(on: machine) }
    }

    // MARK: Channel access

    /// The setting `channels.wovenTools`: which channels may use the Woven tools, and which groups of
    /// them. Nil until the settings are read on the connection open now, so nothing is changed
    /// from defaults that were never saved or from a copy a reconnect left stale. As on the
    /// server, unset is the defaults and a value that cannot be read pauses.
    var wovenTools: ChannelsWovenTools? {
        guard let settings, settings.isCurrent else { return nil }
        guard let stored = settings.values[channelsWovenToolsSetting] else { return ChannelsWovenTools() }
        return (try? stored.decode(ChannelsWovenTools.self)) ?? ChannelsWovenTools(paused: true)
    }

    /// Every channel's Woven tools are paused.
    var toolsPaused: Bool { wovenTools?.paused ?? false }

    func mayUseWovenTools(_ channelID: String) -> Bool { wovenTools?.denied.contains(channelID) != true }

    func setToolsPaused(_ paused: Bool) async throws {
        try await updateWovenTools { $0.paused = paused }
    }

    func setMayUseWovenTools(channelID: String, _ allowed: Bool) async throws {
        try await updateWovenTools { tools in
            tools.denied.removeAll { $0 == channelID }
            if !allowed { tools.denied.append(channelID) }
        }
    }

    /// The groups every channel without its own set may use.
    func setDefaultToolGroups(_ groups: Set<ToolGroup>) async throws {
        try await updateWovenTools { $0.groups = groups }
    }

    /// A channel's own groups; nil has it follow the groups for every channel.
    func setToolGroups(channelID: String, _ groups: Set<ToolGroup>?) async throws {
        try await updateWovenTools { $0.channelGroups[channelID] = groups }
    }

    private func updateWovenTools(_ change: (inout ChannelsWovenTools) -> Void) async throws {
        guard let settings, var tools = wovenTools else { throw ClientError.notConnected }
        change(&tools)
        try await settings.set(channelsWovenToolsSetting, to: try JSONValue(encoding: tools))
    }

    // MARK: Channels runtimes

    /// Some machine's runtime is connected: what every channel shares can be read and changed.
    var isConnected: Bool { settingsMachineID != nil }

    /// Each machine's channels and their threads, as its runtime lists them on the connection open now.
    private var lists = ChannelLists()
    /// The channels as the library holds them.
    private var savedChannels: [SavedChannel] = []
    private var savedLoaded = false
    /// The sidebar's layout, shown before its write comes back.
    private var pendingLayout: ChannelsLayout?
    /// The layout changes not saved yet, oldest first, each the edits made at once.
    @ObservationIgnored private var layoutEdits: [[ChannelsLayoutEdit]] = []
    /// Each channel's chosen icon (nil: none) while it is being saved.
    private var pendingIcons: [String: String?] = [:]

    /// Every machine has listed its channels, or is away and shows those saved.
    var hasLoadedChannels: Bool { savedLoaded && channelMachines.allSatisfy { !isReady($0) || lists.hasRead($0) } }
    /// Some channel exists, live or saved.
    var hasChannels: Bool { !channels.isEmpty || savedChannels.contains { !$0.trashed } }

    /// Every channel, in the sidebar's order, with its group.
    var channels: [ChannelSummary] { ChannelSidebarLayout.placed(unplacedChannels, by: layoutSetting) }

    private var unplacedChannels: [ChannelSummary] {
        let all = lists.channels(on: channelMachines, ready: isReady, saved: savedChannels)
        // A channel two machines list while it moves shows once, where it runs.
        return all.filter { channel in all.filter { $0.id == channel.id }.count == 1 || channel.machineID == machineID(of: channel.id) }
    }

    /// The groups, in their order.
    var groups: [ChannelGroup] { ChannelSidebarLayout.groups(of: layoutSetting) }

    private(set) var onboarding: ChannelOnboardingStatus?
    /// What the channels call the user.
    private(set) var userName = ""
    private(set) var loadError: String?
    /// Bumped when profiles, roles or channels change, so settings pages read again.
    private(set) var settingsRevision = 0
    /// Bumped when a channel's memory changes.
    private(set) var memoryRevision = 0
    /// A one-line message the window shows once, then clears.
    var notice: String?
    /// Composer text not sent yet, per open chat.
    let drafts = ChannelDraftStore()

    var layout: ChannelSidebarLayout { ChannelSidebarLayout(channels: channels, groups: groups) }

    func threads(for channelID: String) -> [ChannelThread] { ChannelThread.sorted(knownThreads(of: channelID) ?? []) }

    /// A channel's threads as its machine lists them, or as saved until it has; nil while neither has any
    /// and its machine may still list some.
    func knownThreads(of channelID: String) -> [ChannelThread]? {
        let machine = machineID(of: channelID), ready = machine.map(isReady) == true
        if ready, let machine, let listed = lists.threads(of: channelID, on: machine) { return deletedThreads.left(of: listed, in: channelID) }
        return chatIndex.savedThreads[channelID] ?? (savedLoaded && !ready ? [] : nil)
    }

    /// Its threads have been asked for: they are read once its machine lists it, and again whenever
    /// they may have changed.
    func hasAskedForThreads(of channelID: String) -> Bool { loadedThreads.contains(channelID) }

    /// The channels and threads that match a search, on every machine; nil with no words in it.
    /// Threads not read from their channel's machine yet, and those of one that is away, are
    /// found as the library holds them.
    func search(_ query: String) -> ChannelSearchResults? {
        guard let words = ChannelSearchResults.words(query) else { return nil }
        let records = Dictionary((workspace?.workspaceOverview?.channelChats ?? []).map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        // By channel, then by conversation: nil is the main chat.
        var previews: [String: [Int?: String]] = [:]
        for chat in savedChats {
            if let preview = records[chat.session.id]?.lastMessagePreview {
                previews[chat.channelID, default: [:]][chat.kind == .thread ? chat.conversationID : nil] = preview
            }
        }
        return ChannelSearchResults(words, channels: channels, groups: groups) { channelID in
            knownThreads(of: channelID) ?? []
        } lastMessage: { channelID, conversationID in
            previews[channelID]?[conversationID]
        }
    }

    /// Channel chats as the library holds them, each saved by its channel's machine.
    private(set) var savedChats: [SavedChannelChat] = []
    /// Each channel's chats with a turn running, while its runtime is live.
    private var runs: [String: ChannelRun] = [:]
    /// The connection each machine last listed its runs on, for as long as its runtime stays live.
    private var runsRead: [String: RunsRead] = [:]
    private struct RunsRead: Equatable {
        let connection: ObjectIdentifier
        let generation: Int
        @MainActor init(_ connection: ServerConnection) {
            self.connection = ObjectIdentifier(connection)
            generation = connection.generation
        }
    }
    /// Per `runs.list` being read: the channels whose pushes arrived meanwhile, which are newer than that list.
    @ObservationIgnored private var runsPushedWhileListing: [UUID: Set<String>] = [:]

    private struct ChannelRun: Equatable {
        var main: Bool
        /// Its own threads by conversation id.
        var threads: Set<Int>
    }
    /// Channels whose threads have been asked for, so a change reads them again.
    @ObservationIgnored private var loadedThreads: Set<String> = []
    /// The machines whose runtime was live when last looked at; a change reopens their open chats.
    @ObservationIgnored private var liveMachines: Set<String> = []

    /// The sidebar's layout: the setting, or the change being saved.
    private var layoutSetting: ChannelsLayout {
        if let pendingLayout { return pendingLayout }
        return Self.layout(settings?.values[channelsLayoutSetting])
    }

    private static func layout(_ value: JSONValue?) -> ChannelsLayout {
        value.flatMap { try? $0.decode(ChannelsLayout.self) } ?? ChannelsLayout()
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

    func apply(_ status: ChannelsStatus, reload: Bool = false) {
        let machine = status.machineID
        statuses[machine] = status
        let changed = refreshLiveness()
        // A new connection: what the machine listed on the last one may have changed since.
        if reload {
            lists.drop(machine)
            runsRead[machine] = nil
            readMissingThreads()
        }
        if reload || changed.contains(machine) {
            Task { [weak self] in
                guard let self else { return }
                if isReady(machine) { await loadLive(machine) }
                await loadSavedChats()
                if settingsMachineID != nil { await loadUserName(); await refreshOnboarding() }
            }
        }
    }

    /// A machine's server is gone.
    private func forget(_ machine: String) {
        statuses[machine] = nil
        cards.forget(machine)
        refreshLiveness()
        lists.drop(machine)
        readMissingThreads()
    }

    /// Notes which machines are live; the open chats of one that changed follow it again, and a
    /// runtime that is not live runs nothing that shows, and what it listed counts no more.
    /// Returns the machines that changed.
    @discardableResult
    private func refreshLiveness() -> Set<String> {
        let live = Set(statuses.keys.filter(isReady))
        let changed = live.symmetricDifference(liveMachines)
        guard !changed.isEmpty else { return [] }
        liveMachines = live
        for machine in changed where !live.contains(machine) {
            for channelID in runs.keys where machineID(of: channelID) == machine { runs[channelID] = nil }
            runsRead[machine] = nil
            lists.drop(machine)
        }
        readMissingThreads()
        for chat in chats.values where changed.contains(machineID(of: chat.key.channelID) ?? chat.key.machineID) { chat.reopen() }
        return changed
    }

    private func receive(_ event: ChannelsEvent, from connection: ObjectIdentifier) {
        switch event {
        case .status(let status):
            machineOfConnection[connection] = status.machineID
            apply(status)
        case .message(let value):
            guard let machine = machineOfConnection[connection] else { return }
            if let chat = ChannelPrompts(message: value) { return cards.changed(chat, on: machine) }
            guard let message = try? value.decode(ChannelsWire.Message.self) else { return }
            receive(message, from: machine)
        }
    }

    private func receive(_ message: ChannelsWire.Message, from machine: String) {
        switch message {
        case .channelsChanged:
            settingsRevision += 1
            Task { await loadChannels(on: machine) }
        case .threadsChanged(let channelID):
            if loadedThreads.contains(channelID) { Task { await loadThreads(channelID: channelID) } }
        case .memoryChanged: memoryRevision += 1
        case .userChanged: Task { await loadUserName() }
        case .runsChanged(let channelID, let main, let threads):
            for id in runsPushedWhileListing.keys { runsPushedWhileListing[id]?.insert(channelID) }
            if main || !threads.isEmpty {
                runs[channelID] = ChannelRun(main: main, threads: Set(threads))
            } else {
                runs[channelID] = nil
            }
        case .event: break
        }
    }

    private func loadLive(_ machine: String) async {
        await listChannels(on: machine)
        await loadRuns(on: machine)
        #if os(iOS)
        retryRuns(on: machine)
        #endif
        for channelID in loadedThreads where machineID(of: channelID) == machine { await loadThreads(channelID: channelID) }
        readMissingThreads()
    }

    private func loadChannels(on machine: String) async {
        await listChannels(on: machine)
        readMissingThreads()
    }

    /// Reads the threads asked for that their channel's machine has not listed yet. Called wherever a
    /// channel's machine can change: with the lists, and with the machine the library names.
    private func readMissingThreads() {
        let missing = lists.missingThreads(of: loadedThreads, machineID: machineID(of:))
        guard !missing.isEmpty else { return }
        for channel in missing { lists.setTried(channel) }
        Task { for channel in missing { await loadThreads(channelID: channel.id) } }
    }

    private func listChannels(on machine: String) async {
        let asked = lists.reads.ask()
        await load { [self] in
            let list = try await call(on: machine, "channels.list", as: ChannelsWire.ChannelsList.self)
            guard isReady(machine) else { return }
            lists.set(channels: list.channels.map { ChannelSummary($0, machineID: machine) }, on: machine, asked: asked)
        }
    }

    private func loadUserName() async {
        await load { [self] in
            let user = try await call("user.get", as: ChannelsWire.UserName.self)
            if isConnected { userName = user.name }
        }
    }

    /// Which chats have a turn running on one machine, read whenever its runtime is reached
    /// anew; `runs.changed` keeps it level after that. A push that arrives while the list is
    /// read is newer than it and stays.
    private func loadRuns(on machine: String) async {
        let listing = UUID(), asked = lists.reads.ask()
        runsPushedWhileListing[listing] = []
        defer { runsPushedWhileListing[listing] = nil }
        let read = connections?.connection(for: machine).map(RunsRead.init)
        await load { [self] in
            let list = try await call(on: machine, "runs.list", as: ChannelsWire.RunsList.self)
            guard isReady(machine), lists.reads.take(asked, for: .runs(on: machine)) else { return }
            let pushed = runsPushedWhileListing[listing] ?? []
            for channelID in runs.keys where machineID(of: channelID) == machine && !pushed.contains(channelID) { runs[channelID] = nil }
            for run in list.runs where !pushed.contains(run.channelId) {
                runs[run.channelId] = ChannelRun(main: run.main, threads: Set(run.threads))
            }
            runsRead[machine] = read
        }
    }

    #if os(iOS)
    /// Nothing else reads the runs again on the same connection when that failed.
    private func retryRuns(on machine: String) {
        guard isReady(machine), !hasReadRuns(on: machine) else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, isReady(machine), !hasReadRuns(on: machine) else { return }
            await loadRuns(on: machine)
            retryRuns(on: machine)
        }
    }
    #endif

    /// The channels and their chats as the library holds them, read again when the library's
    /// channels or channel chats change. A channel's chats are those its machine saved.
    func loadSavedChats() async {
        guard let library else { return }
        let asked = lists.reads.ask()
        guard let saved = try? await library.call(ListSavedChannels()) else { return }
        var deleted = deletedThreads
        guard let chats = lists.chats(saved, after: savedChats, asked: asked, deleted: &deleted) else { return }
        if deleted != deletedThreads { deletedThreads = deleted }
        if saved.channels != savedChannels { savedChannels = saved.channels }
        if chats != savedChats { savedChats = chats }
        savedLoaded = true
        readMissingThreads()
    }

    // MARK: Activity

    private func hasReadRuns(on machine: String) -> Bool {
        guard let read = runsRead[machine], let connection = connections?.connection(for: machine) else { return false }
        return connection.isConnected && read == RunsRead(connection)
    }

    /// What `isRunning` says of the channel is known: until its machine has listed its runs on the
    /// connection open now, one that runs may read as idle.
    func knowsRunning(_ channelID: String) -> Bool { isLive(channelID) && machineID(of: channelID).map(hasReadRuns) == true }

    /// A channel's main chat or own thread is running a turn.
    func isRunning(_ target: ChannelTarget) -> Bool {
        guard isLive(target.channelID) else { return false }
        guard let run = runs[target.channelID] else { return false }
        return target.conversationID.map { run.threads.contains($0) } ?? run.main
    }

    /// One of the channel's own threads, besides those that show, is running a turn.
    func isAnyThreadRunning(channelID: String, besides shown: [ChannelThread] = []) -> Bool {
        guard isLive(channelID), let threads = runs[channelID]?.threads else { return false }
        return !threads.subtracting(shown.map(\.conversationId)).isEmpty
    }

    /// The chats that wait on the person, on every machine.
    private var cards = ChannelCards<ServerConnection>()

    /// A channel's main chat or own thread waits on the person.
    func isWaiting(_ target: ChannelTarget) -> Bool {
        isLive(target.channelID) && cards.chat(channelID: target.channelID, conversationID: target.conversationID,
                                               on: machineID(of: target.channelID)) != nil
    }

    /// One of the channel's own threads, besides those that show, waits on the person.
    func isAnyThreadWaiting(channelID: String, besides shown: [ChannelThread] = []) -> Bool {
        isLive(channelID) && cards.chats(of: channelID, on: machineID(of: channelID)).contains { chat in
            !chat.main && !shown.contains { $0.conversationId == chat.conversationID }
        }
    }

    /// The private card a chat shows above its composer.
    func interaction(for key: ChannelConversationKey) -> SessionInteraction? {
        let machine = machineID(of: key.channelID)
        guard let prompt = cards.chat(channelID: key.channelID, conversationID: key.conversationID, on: machine)?.prompts.first,
              let card = prompt.secret,
              let link = cards.link(answering: prompt.id, channelID: key.channelID, conversationID: key.conversationID, on: machine)?.link
        else { return nil }
        let isLocal = if case .unix = link.endpoint { true } else { false }
        return SessionInteraction(id: prompt.id, sessionID: "", request: .secret(card, canSubmit: isLocal || !card.localOnly))
    }

    /// Answers a chat's private card, over the connection it came by and no
    /// other; no `values` declines it.
    func answerSecret(_ promptID: String, in key: ChannelConversationKey, values: [String: String]?) async throws {
        // Nothing is awaited between this and the call, which takes the connection as it is now.
        guard let (link, chat) = cards.link(answering: promptID, channelID: key.channelID, conversationID: key.conversationID,
                                            on: machineID(of: key.channelID)) else {
            throw ChannelsCallError(message: "Not sent. This request has closed, or the channel's machine is not connected.")
        }
        do {
            _ = try await link.call(AnswerChannelSecret(channelID: chat.channelID, conversationID: chat.conversationID,
                                                        promptID: promptID, values: values))
        } catch let error as ProtocolError {
            throw ChannelsCallError(message: "Not saved. \(error.message)")
        } catch {
            throw ChannelsCallError(message: "The connection was lost before the channel's machine confirmed this. It may not have been saved.")
        }
    }

    /// A channel's main chat or own thread has a reply the person has not seen.
    func isUnread(_ target: ChannelTarget) -> Bool {
        let unread = chatIndex
        return target.conversationID.map { unread.threads[target.channelID]?.contains($0) == true } ?? unread.main.contains(target.channelID)
    }

    /// One of the channel's own threads, besides those that show, has a reply the person has not seen.
    func isAnyThreadUnread(channelID: String, besides shown: [ChannelThread] = []) -> Bool {
        chatIndex.threads[channelID]?.subtracting(shown.map(\.conversationId)).isEmpty == false
    }

    /// The last message sent or received in a channel's main chat, on one line; with `includingThreads`, in any of its threads too.
    func lastMessage(channelID: String, includingThreads: Bool) -> LastMessage? {
        let index = chatIndex
        let main = index.lastMessages[channelID]
        guard includingThreads, let thread = index.lastThreadMessages[channelID] else { return main }
        guard let main else { return thread }
        return thread.sortDate > main.sortDate ? thread : main
    }

    struct LastMessage: Equatable {
        let text: String
        let at: Date?

        fileprivate var sortDate: Date { at ?? .distantPast }
    }

    /// Which channel chats have an unread reply, their last messages and the saved threads, worked
    /// out again only when the channel sessions, the saved chats or the deleted threads change: the
    /// sidebar asks once per row.
    private struct ChatIndex {
        var main: Set<String> = []
        /// Unread threads by channel.
        var threads: [String: Set<Int>] = [:]
        /// The last message in each channel's main chat.
        var lastMessages: [String: LastMessage] = [:]
        /// The newest last message among each channel's threads.
        var lastThreadMessages: [String: LastMessage] = [:]
        /// Each channel's threads as the library holds them.
        var savedThreads: [String: [ChannelThread]] = [:]
    }

    @ObservationIgnored private var chatMemo: (chats: [WorkspaceConversationRecord], saved: [SavedChannelChat], deleted: DeletedChannelThreads, index: ChatIndex)?

    private var chatIndex: ChatIndex {
        let chats = workspace?.workspaceOverview?.channelChats ?? []
        let saved = savedChats, deleted = deletedThreads
        if let memo = chatMemo, memo.chats == chats, memo.saved == saved, memo.deleted == deleted {
            // Equal but rebuilt: keep the new arrays, so the next check is a quick identity match.
            chatMemo = (chats, saved, deleted, memo.index)
            return memo.index
        }
        let records = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var index = ChatIndex()
        for chat in saved {
            let channelID = chat.channelID
            let isThread = chat.kind == .thread
            if isThread {
                // The library may hold a deleted thread a little longer.
                guard !deleted.contains(chat.conversationID, in: channelID) else { continue }
                index.savedThreads[channelID, default: []].append(ChannelThread(saved: chat, record: records[chat.session.id]))
            }
            guard let record = records[chat.session.id] else { continue }
            if record.unread {
                switch chat.kind {
                case .main: index.main.insert(channelID)
                case .thread: index.threads[channelID, default: []].insert(chat.conversationID)
                }
            }
            let text = ConversationMarkdownDocument.preview(record.lastMessagePreview ?? "", limit: 160)
            guard !text.isEmpty else { continue }
            let message = LastMessage(text: text, at: record.lastMessageAt)
            if !isThread {
                index.lastMessages[channelID] = message
            } else if message.sortDate >= index.lastThreadMessages[channelID]?.sortDate ?? .distantPast {
                index.lastThreadMessages[channelID] = message
            }
        }
        chatMemo = (chats, saved, deleted, index)
        return index
    }

    func markRead(_ target: ChannelTarget) {
        guard let id = sessionID(for: target) else { return }
        workspace?.markConversationRead(id: id)
    }

    /// The session that holds a channel's main chat or own thread.
    func sessionID(for target: ChannelTarget) -> String? {
        savedChat(channelID: target.channelID, conversationID: target.conversationID)?.session.id
    }

    @ObservationIgnored private var chatList = ChannelChatList()

    /// Every channel's main chat and own threads, newest first.
    var chatSummaries: [ChannelChatSummary] {
        guard let workspace else { return [] }
        let channels = self.channels
        let ready = Set(statuses.keys.filter(isReady))
        var threads: [String: [ChannelThread]] = [:]
        for channel in channels where ready.contains(channel.machineID) {
            threads[channel.id] = lists.threads(of: channel.id, on: channel.machineID)
        }
        return chatList.summaries(chats: savedChats, records: workspace.workspaceOverview?.channelChats ?? [], channels: channels,
                                  threads: threads, deleted: deletedThreads)
    }

    /// A channel's saved conversation: its main chat when `conversationID` is nil.
    func savedChat(channelID: String, conversationID: Int?) -> SavedChannelChat? {
        savedChats.first { chat in
            chat.channelID == channelID && (conversationID.map { chat.conversationID == $0 } ?? (chat.kind == .main))
        }
    }

    /// The chat another channel's message came from, while it can be opened: never another
    /// chat of that channel, and nothing of a deleted one.
    func openableChat(channelID: String, conversationID: Int?) -> SavedChannelChat? {
        deletedThreads.openableChat(channelID: channelID, conversationID: conversationID, channels: channels, chats: savedChats)
    }

    // MARK: Requests

    /// One request of `channels/src/protocol.ts`: one about a channel (`channelId`) to its machine's
    /// server, any other to the machine whose runtime answers what every channel shares.
    func call(_ type: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
        if let channelID = fields["channelId"]?.string {
            guard let machine = machineID(of: channelID) ?? settingsMachineID else { throw ChannelsCallError.notConnected }
            return try await call(on: machine, type, fields)
        }
        guard let machine = settingsMachineID else { throw ChannelsCallError.notConnected }
        return try await call(on: machine, type, fields)
    }

    func call<T: Decodable>(_ type: String, _ fields: [String: JSONValue] = [:], as: T.Type) async throws -> T {
        try await call(type, fields).decode(T.self)
    }

    /// One request to one machine's server.
    func call(on machine: String, _ type: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
        guard let server = connections?.connection(for: machine), server.isConnected else { throw ChannelsCallError.notConnected }
        var request = fields
        request["type"] = .string(type)
        do {
            return try await server.call(ChannelsCall(request: .object(request)))
        } catch let error as ProtocolError {
            throw ChannelsCallError(message: error.message)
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
    /// A failure goes to `onError`, or shows in `notice` without one.
    func createChannel(name: String, on machineID: String, first: Bool = false,
                       onError: ((String) -> Void)? = nil) async -> ChannelSummary? {
        var created: ChannelSummary?
        do {
            var fields: [String: JSONValue] = ["name": .string(name)]
            if first { fields["first"] = .bool(true) }
            let channel = try await createCall(on: machineID, fields)
            if first { firstChannelMachineID = machineID }
            created = ChannelSummary(channel, machineID: machineID)
        } catch {
            if let onError { onError(error.localizedDescription) } else { notice = error.localizedDescription }
        }
        await loadChannels(on: machineID)
        if first { await refreshOnboarding() }
        return created
    }

    /// `channels.create` goes to a machine whose runtime may not run yet.
    private func createCall(on machine: String, _ fields: [String: JSONValue]) async throws -> ChannelsWire.ChannelSummary {
        guard let server = connections?.connection(for: machine), server.isConnected else { throw ChannelsCallError.notConnected }
        var request = fields
        request["type"] = .string("channels.create")
        do {
            return try await server.call(ChannelsCall(request: .object(request))).decode(ChannelsWire.ChannelResult.self).channel
        } catch let error as ProtocolError {
            throw ChannelsCallError(message: error.message)
        }
    }

    func rename(channelID: String, name: String) async {
        await attempt { _ = try await call("channels.rename", ["channelId": .string(channelID), "name": .string(name)]) }
        if let machine = machineID(of: channelID) { await loadChannels(on: machine) }
    }

    func delete(channelID: String) async {
        await attempt { _ = try await call("channels.delete", ["channelId": .string(channelID)]) }
        if let machine = machineID(of: channelID) { await loadChannels(on: machine) }
    }

    /// Shows the edits at once, then saves them together, after those made before; a failed save
    /// shows the stored layout again. They are made on the layout as it is stored then, so what an
    /// agent or another window changed meanwhile stays.
    private func editLayout(_ edits: ChannelsLayoutEdit...) {
        let shown = layoutSetting
        do {
            let layout = try edited(shown, edits)
            guard layout != shown else { return }
            pendingLayout = layout
        } catch {
            return notice = error.localizedDescription
        }
        layoutEdits.append(edits)
        guard layoutEdits.count == 1 else { return }
        Task {
            while let edits = layoutEdits.first {
                await attempt {
                    guard let settings else { throw ChannelsCallError.notConnected }
                    try await settings.change(channelsLayoutSetting) { try JSONValue(encoding: edited(Self.layout($0), edits)) }
                }
                layoutEdits.removeFirst()
            }
            pendingLayout = nil
        }
    }

    private func edited(_ layout: ChannelsLayout, _ edits: [ChannelsLayoutEdit]) throws -> ChannelsLayout {
        var layout = layout
        for edit in edits { try edit.apply(to: &layout, channels: unplacedChannels) }
        return layout
    }

    func createGroup(name: String, adding channelID: String? = nil) async {
        let id = UUID().uuidString.lowercased()
        if let channelID {
            editLayout(.createGroup(id: id, name: name), .setGroup(channelID: channelID, groupID: id))
        } else {
            editLayout(.createGroup(id: id, name: name))
        }
    }

    func renameGroup(id: String, name: String) async { editLayout(.renameGroup(id: id, name: name)) }

    func deleteGroup(id: String) async { editLayout(.deleteGroup(id: id)) }

    func moveGroup(id: String, by offset: Int) { editLayout(.stepGroup(id: id, by: offset)) }

    /// Puts a dragged group on the other side of the one it was dropped on, at once.
    func moveGroup(id: String, to targetID: String, _ placement: DropPlacement) {
        editLayout(.placeGroup(id: id, beside: targetID, placement))
    }

    /// Makes one change to the sidebar's groups or order, at once.
    func change(_ edit: ChannelsLayoutEdit) { editLayout(edit) }

    /// Moves a channel one place up (-1) or down (1) in its list in the sidebar, at once.
    func moveChannel(id: String, by offset: Int) { editLayout(.stepChannel(id: id, by: offset)) }

    /// Puts a dragged channel on the other side of the one it was dropped on, at once. Dropped
    /// beside a channel in another group, or outside any group, it moves to that list first.
    func moveChannel(id: String, to targetID: String, _ placement: DropPlacement) {
        let place = ChannelsLayoutEdit.placeChannel(id: id, beside: targetID, placement)
        if let group = layout.dropGroup(moving: id, beside: targetID) {
            editLayout(.setGroup(channelID: id, groupID: group?.id), place)
        } else {
            editLayout(place)
        }
    }

    /// Moves at once, then saves.
    func setGroup(channelID: String, groupID: String?) { editLayout(.setGroup(channelID: channelID, groupID: groupID)) }

    /// The Lucide name of a channel's icon; nil when it has none and shows `bot`.
    func icon(of channelID: String) -> String? {
        if let chosen = pendingIcons[channelID] { return chosen }
        return settings?.values[channelIconSetting(channelID)]?.string
    }

    /// Shows the icon at once, then saves it; nil leaves the channel with none. One save of a
    /// channel's icon runs at a time, then the newest choice made meanwhile, so the last one stays.
    func setIcon(channelID: String, name: String?) {
        let saving = pendingIcons[channelID] != nil
        pendingIcons.updateValue(name, forKey: channelID)
        guard !saving else { return }
        Task {
            while let chosen = pendingIcons[channelID] {
                await attempt {
                    guard let settings else { throw ChannelsCallError.notConnected }
                    try await settings.set(channelIconSetting(channelID), to: chosen.map(JSONValue.string) ?? .null)
                }
                if pendingIcons[channelID] == .some(chosen) { pendingIcons.removeValue(forKey: channelID) }
            }
        }
    }

    /// A channel's main chat or own thread as "Export messages" saves it, staged, with the name it goes by.
    /// The whole chat is read as an open one is, whatever its panel has loaded: from its machine, else
    /// (`fromCopy`) as the library holds it, which can be behind. It has no full run, as its thinking and
    /// tool calls never show.
    func exportMessages(_ target: ChannelTarget) async throws -> (url: URL, title: String, fromCopy: Bool) {
        guard !isDeleted(target) else { throw ChannelsCallError(message: "This thread was deleted.") }
        let saved = savedChat(channelID: target.channelID, conversationID: target.conversationID)
        let title = target.conversationID == nil
            ? channels.first { $0.id == target.channelID }?.name ?? saved?.session.title ?? "Channel"
            : threads(for: target.channelID).first { $0.conversationId == target.conversationID }?.label
                ?? saved.map { ChannelThread(saved: $0).label } ?? "Untitled thread"
        let format = WorkspaceConversationExportFormat.messages
        guard isLive(target.channelID) else {
            guard let saved, let library else { throw Self.notSaved }
            let items = try await SessionItems.all(of: saved.session.id) { try await library.call($0) }
            // A long chat takes a while to write out, so not on the main actor.
            return try await Task.detached {
                var toolEntry: String?
                let messages = ChannelDisplayEntry.saved(items, conversationID: saved.conversationID, continuing: &toolEntry)
                    .compactMap(\.exported)
                if messages.isEmpty { throw Self.notSaved }
                return (try format.stage(ExportedMessage.markdown(title: title, messages)), title, true)
            }.value
        }
        // Newest page first. The runtime reads back from an entry; its ids are JavaScript's whole numbers.
        var pages: [ChannelsWire.ConversationHistory] = []
        var before: Int? = (1 << 53) - 1
        while let cursor = before {
            var request: [String: JSONValue] = ["channelId": .string(target.channelID), "beforeEntryId": .integer(Int64(cursor))]
            if let conversationID = target.conversationID { request["conversationId"] = .integer(Int64(conversationID)) }
            let page = try await call("conversation.history", request, as: ChannelsWire.ConversationHistory.self)
            pages.append(page)
            before = page.beforeEntryId.flatMap { $0 > 0 && $0 < cursor ? $0 : nil }
        }
        return try await Task.detached { [pages] in
            let messages = pages.reversed().flatMap(\.entries).compactMap { ChannelDisplayEntry($0).exported }
            return (try format.stage(ExportedMessage.markdown(title: title, messages)), title, false)
        }.value
    }

    nonisolated private static let notSaved = ChannelsCallError(message: "None of this chat's messages are saved on this Mac yet.")

    func setPinned(channelID: String, conversationID: Int, pinned: Bool) async {
        await attempt { try await pinThread(channelID: channelID, conversationID: conversationID, pinned: pinned) }
    }

    /// `setPinned`, for a page that shows a failure itself.
    func pinThread(channelID: String, conversationID: Int, pinned: Bool) async throws {
        do {
            _ = try await call("thread.setPinned", ["channelId": .string(channelID), "conversationId": .integer(Int64(conversationID)),
                                                    "pinned": .bool(pinned)])
        } catch {
            await loadThreads(channelID: channelID)
            throw error
        }
        await loadThreads(channelID: channelID)
    }

    private var deletedThreads = DeletedChannelThreads()

    func isDeleted(_ target: ChannelTarget) -> Bool { deletedThreads.contains(target) }

    /// The runtime keeps this title: it only ever titles a thread that has none.
    func renameThread(_ target: ChannelTarget, title: String) async throws {
        guard let conversationID = target.conversationID else { return }
        // The most the runtime takes.
        let title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        _ = try await call("thread.setTitle", ["channelId": .string(target.channelID), "conversationId": .integer(Int64(conversationID)),
                                               "title": .string(title)])
        await loadThreads(channelID: target.channelID)
    }

    /// Deletes a thread for good, on every machine; the runtime stops a turn it has running.
    func deleteThread(_ target: ChannelTarget) async throws {
        guard let conversationID = target.conversationID else { return }
        _ = try await call("thread.delete", ["channelId": .string(target.channelID), "conversationId": .integer(Int64(conversationID))])
        deletedThreads.listed([], known: [conversationID], in: target.channelID, asked: lists.reads.ask(), by: .runtime)
        await loadThreads(channelID: target.channelID)
    }

    func loadThreads(channelID: String) async {
        loadedThreads.insert(channelID)
        // One its machine does not list was deleted, or is read once it does.
        guard let machine = machineID(of: channelID), isReady(machine), let channel = lists.listed(channelID, on: machine) else { return }
        let asked = lists.reads.ask()
        let mainID = savedChat(channelID: channelID, conversationID: nil)?.conversationID
        let open = chats.keys.filter { $0.channelID == channelID && $0.conversationID != mainID }.compactMap(\.conversationID)
        let known = lists.known(in: channelID, saved: savedChats, open: open)
        await load { [self] in
            let list: ChannelsWire.ThreadsList
            do {
                list = try await call(on: machine, "threads.list", ["channelId": .string(channelID)], as: ChannelsWire.ThreadsList.self)
            } catch {
                // Refused: asked for again once the channel changes, or when the person opens it.
                if !Task.isCancelled, lists.reads.counts(asked, for: .threads(of: channelID, on: machine)) { lists.setTried(channel) }
                throw error
            }
            guard isReady(machine) else { return }
            var deleted = deletedThreads
            lists.set(threads: list.threads.map(ChannelThread.init), of: channelID, on: machine, asked: asked, known: known, deleted: &deleted)
            if deleted != deletedThreads { deletedThreads = deleted }
        }
    }

    // MARK: You and setup

    /// Reports whether the name was saved.
    func setUserName(_ name: String) async -> Bool {
        var saved = false
        await attempt {
            userName = try await call("user.setName", ["name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines))],
                                      as: ChannelsWire.UserName.self).name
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
            let status = try await call(on: machine, "onboarding.status", as: ChannelsWire.OnboardingStatus.self)
            onboarding = ChannelOnboardingStatus(mainModel: status.mainModel, mainModelAvailable: status.mainModelAvailable,
                                               signedIn: status.signedIn, needed: status.needed)
        } catch {
            loadError = error.localizedDescription
            onError(error.localizedDescription)
        }
    }

    func setOnboardingMainModel(_ model: String) async throws {
        guard let machine = onboardingMachineID else { throw ChannelsCallError.notConnected }
        _ = try await call(on: machine, "onboarding.setMainModel", ["model": .string(model)])
        settingsRevision += 1
        await refreshOnboarding()
    }

    // MARK: Open chats

    @ObservationIgnored private var chats: [ChannelConversationKey: ChannelChatStore] = [:]

    /// The open chat for one channel conversation (nil is its main chat), kept while the window lasts.
    func conversation(channelID: String, conversationID: Int?) -> ChannelChatStore {
        let key = ChannelConversationKey(machineID: machineID(of: channelID) ?? "", channelID: channelID, conversationID: conversationID)
        if let chat = chats[key] { return chat }
        let chat = ChannelChatStore(key: key, channels: self)
        chats[key] = chat
        return chat
    }
}

/// A channel chat's message, by both of its ids: the runtime's entry (while the
/// runtime is followed) and its place in the saved session (while the
/// library's copy is read).
struct ChannelMessageTarget: Equatable {
    let channelID: String
    let conversationID: Int
    let entry: Int?
    let sequence: Int
}
