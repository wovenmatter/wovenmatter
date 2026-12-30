import Foundation
import Observation
import WovenProtocol

/// The sidebar's data across every machine: projects, sessions and notes, the
/// agents each machine offers, and Trash. Commands create, rename, move, pin,
/// archive and delete them, and start a session with an agent on a machine in
/// a project's folder.
@MainActor
@Observable
final class WorkspaceStore {
    /// Observed by the opening window only until the first successful read.
    private(set) var hasLoaded = false

    /// Projects, sessions and notes of every machine; nil until the server has answered.
    private(set) var workspaceOverview: WorkspaceOverview? {
        didSet {
            if !hasLoaded, workspaceOverview != nil { hasLoaded = true }
            let projects = workspaceOverview?.projects ?? []
            if projects != projectList { projectList = projects }
            let subagents = Dictionary(grouping: (workspaceOverview?.conversations ?? [])
                .filter { $0.parentID != nil && !$0.isArchived }) { $0.parentID ?? "" }
            if subagents != subagentsByParent { subagentsByParent = subagents }
            #if os(macOS)
            let started = ChannelChatKey.sessions(workspaceOverview?.conversations ?? [])
            if started != channelSessions { channelSessions = started }
            let startedIDs = started.mapValues { Set($0.map(\.id)) }
            if startedIDs != channelSessionIDs { channelSessionIDs = startedIDs }
            let standing = ChannelChatKey.standing(workspaceOverview?.conversations ?? [])
            if standing != standingChannelSessions { standingChannelSessions = standing }
            let independent = Set((workspaceOverview?.conversations ?? []).lazy
                .filter { $0.managerID != nil && $0.parentID == nil }.map(\.id))
            if independent != independentSessionIDs { independentSessionIDs = independent }
            #endif
        }
    }
    /// Each chat's subagents that are not archived, as the sidebar orders
    /// chats, observed apart from the overview like `projectList`.
    private(set) var subagentsByParent: [String: [WorkspaceConversationRecord]] = [:]
    #if os(macOS)
    /// The sessions each channel chat started that are not archived, in the same order.
    private(set) var channelSessions: [ChannelChatKey: [WorkspaceConversationRecord]] = [:]
    /// Their ids, observed apart as a channel's transcript reads them.
    private(set) var channelSessionIDs: [ChannelChatKey: Set<String>] = [:]
    /// The machine of each one whose card says where it stands, observed apart too.
    private(set) var standingChannelSessions: [String: String] = [:]
    /// Sessions whose reports have no card. A preview or activity change alone
    /// must not rebuild the transcript of every chat with reports.
    private(set) var independentSessionIDs: Set<String> = []
    #endif
    /// The overview's projects, observed apart from it: a chat that looks up its
    /// project is not drawn again when another chat's preview or activity changes.
    private(set) var projectList: [ProjectRecord] = []
    /// Every machine's agents. Each belongs to the machine that runs it.
    var agents: [WorkspaceAgent] { machines?.agents ?? [] }
    private(set) var projectMutationError: String?
    private(set) var noteMutationError: String?
    /// Notes with a rename, move, export or trash in flight.
    private(set) var noteActionIDs: Set<String> = []

    @ObservationIgnored private weak var server: ServerConnection?
    @ObservationIgnored private weak var machines: MachinesStore?
    @ObservationIgnored private weak var devices: DevicesStore?
    /// What the sessions that are not idle are doing, as each connected
    /// machine's server reports its own.
    @ObservationIgnored private var runStateFollowers: [ObjectIdentifier: RunStateFollower] = [:]

    /// One machine's `SubscribeRunStates`, kept open on its connection.
    private struct RunStateFollower {
        let connection: ServerConnection
        let task: Task<Void, Never>
        var states: [String: SessionRunState] = [:]
    }

    init() {}

    func attach(_ server: ServerConnection, machines: MachinesStore, devices: DevicesStore? = nil) {
        self.devices = devices
        self.server = server
        self.machines = machines
        for follower in runStateFollowers.values { follower.task.cancel() }
        runStateFollowers = [:]
        followRunStates()
        machines.connections?.whenChanged { [weak self] in self?.followRunStates() }
        followRuntimeNames()
    }

    /// Follows `SubscribeRunStates` on every machine's connection, and drops
    /// a machine's states while its connection is down.
    private func followRunStates() {
        let connections = machines?.connections?.all ?? []
        let current = Set(connections.map(ObjectIdentifier.init))
        for (id, follower) in runStateFollowers where !current.contains(id) {
            follower.task.cancel()
            runStateFollowers[id] = nil
        }
        for connection in connections {
            let id = ObjectIdentifier(connection)
            if !connection.isConnected { runStateFollowers[id]?.states = [:] }
            guard runStateFollowers[id] == nil else { continue }
            let task = Task { [weak self] in
                await connection.follow(SubscribeRunStates(), reply: { [weak self] states in
                    self?.runStateFollowers[id]?.states = Dictionary(states.map { ($0.sessionID, $0) }, uniquingKeysWith: { $1 })
                    self?.applyRunStates()
                }, event: { [weak self] state in
                    self?.runStateFollowers[id]?.states[state.sessionID] = state
                    self?.applyRunStates()
                })
            }
            runStateFollowers[id] = RunStateFollower(connection: connection, task: task)
        }
        applyRunStates()
    }

    private func runState(_ sessionID: String) -> SessionRunState? {
        for follower in runStateFollowers.values { if let state = follower.states[sessionID] { return state } }
        return nil
    }

    /// Names runtimes again when this Mac's server reports its runtimes, which
    /// it may do after the sessions were listed.
    private func followRuntimeNames() {
        withObservationTracking { _ = machines?.machineRuntimes } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if var overview = workspaceOverview {
                    for index in overview.conversations.indices {
                        overview.conversations[index].runtimeName = runtimeName(overview.conversations[index].runtime)
                    }
                    if overview != workspaceOverview { workspaceOverview = overview }
                }
                followRuntimeNames()
            }
        }
    }

    /// Sets each listed session's activity from its owner's run states. A
    /// machine the UI is not connected to shows its sessions idle.
    private func applyRunStates() {
        guard var overview = workspaceOverview else { return }
        for index in overview.conversations.indices {
            let state = runState(overview.conversations[index].id)
            overview.conversations[index].activity = Self.activity(state)
            overview.conversations[index].awaiting = Self.activity(state) == .blocked ? state?.awaiting : nil
        }
        // A subagent that now waits for the person's approval is theirs.
        overview.conversations = Self.quieted(overview.conversations, channelChats: overview.channelChats)
        if overview != workspaceOverview { workspaceOverview = overview }
    }

    private static func activity(_ state: SessionRunState?) -> SessionActivity {
        guard let state, state.run == .running else { return .idle }
        return state.awaiting != nil ? .blocked : .working
    }

    /// The server for a command on something `machineID` owns: this Mac's for
    /// its own things and for nil, else the UI's direct connection to the owner.
    func server(for machineID: String?) throws -> ServerConnection {
        guard let server, server.isConnected else { throw ClientError.notConnected }
        guard let machineID, machineID != machines?.thisMachine?.id else { return server }
        guard let owner = machines?.connection(for: machineID) else {
            throw ClientError.machineNotConnected(machines?.machine(id: machineID)?.name ?? "That machine")
        }
        return owner
    }

    /// The local Apple device uses its in-memory connection like any direct
    /// owner. Other Apple devices accept individual commands over their link.
    func isRemoteDevice(_ id: String) -> Bool {
        id != server?.remote?.machine.id && devices?.device(id: id) != nil
    }

    private func commandServer(_ id: String) throws -> ServerConnection {
        if isRemoteDevice(id) {
            guard server?.remote?.machine.platform.isDevice != true, devices?.connected.contains(id) == true else {
                throw ClientError.machineNotConnected(devices?.names[id] ?? "That device")
            }
            return try server(for: nil)
        }
        return try server(for: id)
    }

    func command<R: Request>(_ request: R, on id: String) async throws -> R.Reply {
        let connection = try commandServer(id)
        if isRemoteDevice(id) { return try await connection.call(OnDevice(id, request)) }
        return try await connection.call(request)
    }

    /// This Mac's server, or the server of the machine `machineID`, is connected now.
    func isReachable(_ machineID: String) -> Bool {
        (try? commandServer(machineID)) != nil
    }

    /// The connection to the server that owns the session, connected or not;
    /// nil while the session's owner is not known or has no address yet.
    func ownerConnection(ofSession sessionID: String, ownerID: String? = nil) -> ServerConnection? {
        guard let machineID = ownerID ?? conversation(id: sessionID)?.machineID else { return nil }
        return machines?.connections?.connection(for: machineID)
    }

    func agents(on machineID: String) -> [WorkspaceAgent] {
        agents.filter { $0.machineID == machineID }
    }

    func agent(id: String?) -> WorkspaceAgent? {
        guard let id else { return nil }
        return agents.first { $0.id == id }
    }

    func folder(id: String?) -> WorkspaceFolderRecord? {
        guard let id else { return nil }
        for project in projectList {
            if let folder = project.folders.first(where: { $0.id == id }) { return folder }
        }
        return nil
    }

    func project(id: String?) -> ProjectRecord? {
        guard let id else { return nil }
        return projectList.first { $0.id == id }
    }

    /// The project a folder is in.
    func project(containing folderID: String?) -> ProjectRecord? {
        folder(id: folderID).flatMap { project(id: $0.projectID) }
    }

    func conversation(id: String?) -> WorkspaceConversationRecord? {
        guard let id else { return nil }
        return workspaceOverview?.conversations.first { $0.id == id }
    }

    /// A chat's subagents that are not archived, as the sidebar orders chats.
    func subagents(of parentID: String) -> [WorkspaceConversationRecord] {
        subagentsByParent[parentID] ?? []
    }

    /// A chat's subagents and theirs, however deep, that are not archived.
    func subagentsBelow(_ parentID: String) -> [WorkspaceConversationRecord] {
        var found: [WorkspaceConversationRecord] = []
        var seen: Set<String> = [parentID]
        var level = subagents(of: parentID)
        while !level.isEmpty {
            level = level.filter { seen.insert($0.id).inserted }
            found += level
            level = level.flatMap { subagents(of: $0.id) }
        }
        return found
    }

    /// What a chat or channel chat does as the Inbox places it: its own turn,
    /// else those of its subagents (`SessionActivity.inInbox`).
    func inboxActivity(of sessionID: String, own: SessionActivity) -> SessionActivity {
        .inInbox(own: own, subagents: subagentsBelow(sessionID))
    }

    /// Stops the session's running turn on its owner, as Stop in its chat
    /// does; its own working subagents stop with it.
    func stopTurn(of sessionID: String) async {
        guard let chat = conversation(id: sessionID), let owner = try? server(for: chat.machineID) else { return }
        _ = try? await owner.call(InterruptTurn(sessionID: sessionID))
    }

    /// Marks the subagents their parents look after: those whose parent, a
    /// chat or the channel chat a channel started it from, is listed and not
    /// archived, unless they wait for the person's approval. They are never
    /// unread. One whose parent is archived or gone is the person's again.
    private static func quieted(_ conversations: [WorkspaceConversationRecord],
                                channelChats: [WorkspaceConversationRecord]) -> [WorkspaceConversationRecord] {
        let parents = Set((conversations + channelChats).filter { !$0.isArchived }.map(\.id))
        return conversations.map { chat in
            var chat = chat
            chat.isQuiet = chat.parentID.map(parents.contains) == true && chat.awaiting != .approval
            return chat
        }
    }

    /// A subagent its parent looks after: the Inbox leaves it out unless the
    /// person pinned it there.
    func isQuietSubagent(_ chat: WorkspaceConversationRecord) -> Bool {
        chat.isQuiet && chat.inboxPinOrder == 0
    }

    /// A channel chat by its session id.
    func channelChat(id: String?) -> WorkspaceConversationRecord? {
        guard let id else { return nil }
        return workspaceOverview?.channelChats.first { $0.id == id }
    }

    /// The channel chat that wrote something as session `id`. Its session is another once its channel
    /// has moved: the channel and the conversation, which end the id, stay the same.
    func channelChat(author id: String) -> WorkspaceConversationRecord? {
        let chat = id.split(separator: ":").suffix(2)
        guard id.hasPrefix("channel:"), chat.count == 2 else { return nil }
        return channelChat(id: id) ?? workspaceOverview?.channelChats.first { $0.id.split(separator: ":").suffix(2) == chat }
    }

    /// Sessions with a turn running.
    var runningConversationIDs: Set<String> {
        Set(workspaceOverview?.conversations.filter { $0.activity == .working }.map(\.id) ?? [])
    }

    /// Asks the server for the whole overview again (File > Refresh).
    /// Of whole reads that overlap, each shows unless one started after it
    /// already has, and only when it differs from what shows, so a late answer
    /// never replaces a newer one and an unchanged list redraws nothing. A
    /// chat read on its own after this read began is read again once it shows.
    func refresh() async {
        guard let server else { return }
        refreshes += 1
        let number = refreshes
        do {
            // Asked together: the sidebar waits for the slowest of the three, not their sum.
            async let listedProjects = server.call(ListProjects())
            async let listedSessions = server.call(ListSessions())
            async let listedNotes = try? server.call(ListArtifacts())
            let projects = try await listedProjects
            let listed = try await listedSessions
            // Channel chats show only in the channels' own surfaces, Recents and the Inbox.
            let sessions = listed.filter { $0.runtime != .channels }
            let channelChats = listed.filter { $0.runtime == .channels }
            let notes = await listedNotes
            guard number > shownFullRefresh else { return }
            shownFullRefresh = number
            let listedIDs = Set(sessions.map(\.id))
            // Kept until listed, or for a minute while its machine syncs with
            // this one: one trashed or deleted on its machine before it reached
            // this Mac is never listed. One whose machine can't sync right now
            // stays, served by its owner.
            let kept = Date().addingTimeInterval(-60)
            let stillUnlisted = unlistedSessions.filter { unlisted in
                !listedIDs.contains(unlisted.session.id)
                    && !(unlisted.started < kept && machines?.machine(id: unlisted.session.machineID)?.syncs != false)
            }
            // Changed only when one is gone: every chat reads it (`isArriving`).
            if stillUnlisted.count != unlistedSessions.count { unlistedSessions = stillUnlisted }
            var conversations = (unlistedSessions.map(\.session) + sessions).map(record)
            var channelRecords = channelChats.map(record)
            // Chats read on their own after this read began are newer as they
            // show than here: they stay as they show, and are read again.
            let newer = Set(chatReadsShown.filter { $0.value > number }.keys)
            chatReadsShown = [:]
            if !newer.isEmpty, let shown = workspaceOverview {
                conversations.removeAll { newer.contains($0.id) }
                conversations += shown.conversations.filter { newer.contains($0.id) }
                channelRecords.removeAll { newer.contains($0.id) }
                channelRecords += shown.channelChats.filter { newer.contains($0.id) }
            }
            let overview = WorkspaceOverview(
                projects: projects.map(Self.projectRecord),
                conversations: Self.quieted(conversations, channelChats: channelRecords),
                notes: notes?.map(Self.noteRecord) ?? workspaceOverview?.notes ?? [],
                channelChats: channelRecords)
            if overview != workspaceOverview { workspaceOverview = overview }
            if !newer.isEmpty { await refresh(sessions: newer) }
        } catch {
            guard number > shownFullRefresh else { return }
            projectMutationError = error.localizedDescription
        }
    }
    /// Reads these chats again and puts them in place in the overview, so
    /// a turn running in one chat reads that chat, not every chat. A chat
    /// not listed yet, or one gone from its folder or the list, reads the
    /// whole overview instead.
    func refresh(sessions ids: Set<String>) async {
        guard !ids.isEmpty else { return }
        guard let server, workspaceOverview != nil else { return await refresh() }
        refreshes += 1
        let number = refreshes
        let listed: [Session]
        do {
            listed = try await server.call(ListSessions(ids: Array(ids)))
        } catch {
            return await refresh()
        }
        // A whole read begun later and already shown has these, as does a
        // newer read of a chat; what changed meanwhile (run states, a chat read) stays.
        guard number > shownFullRefresh, let current = workspaceOverview else { return }
        let byID = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var conversations = current.conversations
        var channelChats = current.channelChats
        for id in ids where chatReadsShown[id, default: 0] < number {
            chatReadsShown[id] = number
            guard let session = byID[id], !session.archived else {
                // Deleted or trashed: gone from the lists.
                conversations.removeAll { $0.id == id }
                channelChats.removeAll { $0.id == id }
                continue
            }
            if session.runtime == .channels {
                guard let index = channelChats.firstIndex(where: { $0.id == id }) else { return await refresh() }
                channelChats[index] = record(session)
            } else {
                guard let index = conversations.firstIndex(where: { $0.id == id }) else { return await refresh() }
                conversations[index] = record(session)
            }
        }
        // In the order the server lists them: most recently active first.
        func ordered(_ records: [WorkspaceConversationRecord]) -> [WorkspaceConversationRecord] {
            let unlisted = Set(unlistedSessions.map(\.session.id))
            return records.filter { unlisted.contains($0.id) } + records.filter { !unlisted.contains($0.id) }.sorted {
                ($0.lastMessageAt ?? .distantPast, $1.id) > ($1.lastMessageAt ?? .distantPast, $0.id)
            }
        }
        // A chat started here that this Mac's library lists now has arrived.
        // Changed only when one has: every chat reads it (`isArriving`).
        if unlistedSessions.contains(where: { byID[$0.session.id] != nil }) {
            unlistedSessions.removeAll { byID[$0.session.id] != nil }
        }
        var updated = current
        updated.conversations = Self.quieted(ordered(conversations), channelChats: channelChats)
        updated.channelChats = ordered(channelChats)
        if updated != current { workspaceOverview = updated }
    }

    /// Reads of the overview started so far, whole or of some chats, the
    /// newest whole one shown, and the newest read of each chat shown since.
    @ObservationIgnored private var refreshes = 0
    @ObservationIgnored private var shownFullRefresh = 0
    @ObservationIgnored private var chatReadsShown: [String: Int] = [:]

    /// Sessions started here that this Mac's library does not list yet,
    /// newest first: one on another machine reaches it by sync. Each shows
    /// from its owner's reply until then, so the chat, its machine, folder
    /// and composer are there at once. A command this Mac's server would
    /// carry out on it waits until it is listed (`isArriving`).
    private var unlistedSessions: [(session: Session, started: Date)] = []

    /// The session was started here and this Mac's library does not list it yet.
    func isArriving(_ sessionID: String?) -> Bool {
        unlistedSessions.contains { $0.session.id == sessionID }
    }

    private func record(_ session: Session) -> WorkspaceConversationRecord {
        let kind = AgentRuntimeKind(runtime: session.runtime)
        return WorkspaceConversationRecord(
            id: session.id, machineID: session.machineID,
            agentID: kind.map { WorkspaceAgent.id(machineID: session.machineID, runtime: $0) }, runtimeKind: kind,
            runtime: session.runtime, runtimeName: runtimeName(session.runtime),
            title: session.title, listedUnread: session.unread, lastMessagePreview: session.preview,
            lastMessageAt: session.lastActivityAt, scheduleID: session.scheduleID, folderID: session.folderID,
            pinOrder: session.pinOrder, isArchived: session.archived, settledOrder: session.settledOrder,
            inboxPinOrder: session.inboxPinOrder, activity: Self.activity(runState(session.id)),
            model: session.model, thinking: session.thinking, permission: session.permission,
            // A message moves its last activity on from its creation; one of
            // files alone has no preview.
            hasMessages: session.preview != nil || session.lastActivityAt != session.createdAt,
            parentID: session.subagentParentID, managerID: session.parentID,
            awaiting: Self.activity(runState(session.id)) == .blocked ? runState(session.id)?.awaiting : nil,
            subagent: session.subagent, pullRequests: session.pullRequests ?? [], createdAt: session.createdAt)
    }

    /// A runtime's name: the UI's own for the runtimes it offers, else the
    /// name a machine's server gives it (the dev instance's stand-in, say).
    private func runtimeName(_ runtime: RuntimeKind) -> String {
        if let kind = AgentRuntimeKind(runtime: runtime) { return kind.displayName }
        if runtime == .channels { return "Channels" }
        return machines?.machineRuntimes.values.joined().first { $0.runtime == runtime }?.name ?? runtime.rawValue
    }

    // MARK: Sessions

    /// Whether each folder is in a git repository with a commit, as its
    /// machine's server last said: where a new chat may start in a new worktree.
    private(set) var folderRepositories: [String: Bool] = [:]

    // A quick first Send shares the composer’s in-flight Git check.
    @ObservationIgnored private var repositoryChecks: [String: Task<Void, Never>] = [:]

    func loadFolderRepository(_ folderID: String, machineID: String) async {
        if let check = repositoryChecks[folderID] { return await check.value }
        guard let owner = try? server(for: machineID) else { return }
        let check = Task {
            defer { repositoryChecks[folderID] = nil }
            guard let reply = try? await owner.call(CheckFolderRepository(folderID: folderID)),
                  folderRepositories[folderID] != reply.isRepository else { return }
            folderRepositories[folderID] = reply.isRepository
        }
        repositoryChecks[folderID] = check
        await check.value
    }

    /// Starts a new chat with its first message on its machine, with what
    /// was chosen in it, and returns its id. It shows at once, from the
    /// owner's reply. Nothing is left on the owner when it could not start.
    /// `worktree`: it works in a new worktree of its folder's repository.
    func startChat(_ draft: NewChatDraft, worktree: Bool, input: AgentMessageInput) async throws -> String {
        let owner = try commandServer(draft.machineID)
        let onDevice = isRemoteDevice(draft.machineID)
        let tools = onDevice ? draft.tools?.intersection(ToolGroup.onDevice.subtracting(ToolGroup.notOnDevices)) : draft.tools
        let session = try await command(StartSession(
            runtime: draft.runtime, title: ConversationTitles.untitled, folderID: draft.folderID,
            model: draft.chosen.model, thinking: draft.chosen.thinking, permission: draft.chosen.permission,
            speed: draft.chosen.speed, tools: tools, text: input.text,
            attachments: try await attachments(input.attachments, on: owner),
            context: input.visibleWorkspace?.promptContext,
            // This Mac, so the turn's browser calls use its window.
            fromMachine: server?.remote?.machine.id, worktree: worktree), on: draft.machineID)
        if workspaceOverview?.conversations.contains(where: { $0.id == session.id }) != true {
            unlistedSessions.insert((session, Date()), at: 0)
            workspaceOverview?.conversations.insert(record(session), at: 0)
        }
        Task { await refresh() }
        return session.id
    }

    /// A message's attachments as `owner` takes them, each one's content put
    /// in its content store first when it is not this Mac's server.
    func attachments(_ drafts: [AgentMessageAttachmentDraft], on owner: ServerConnection) async throws -> [Attachment] {
        var attachments: [Attachment] = []
        for draft in drafts {
            switch draft {
            case .file(let file):
                if owner !== server {
                    let data = try await Task.detached { try Data(contentsOf: file.localURL) }.value
                    _ = try await owner.call(PutContent(data: data))
                }
                attachments.append(Attachment(name: file.fileName, mimeType: file.mimeType, digest: file.contentHash, size: file.sizeBytes))
            case .reference(let reference):
                let (data, attachment) = try await referenceAttachment(reference)
                if owner !== server { _ = try await owner.call(PutContent(data: data)) }
                attachments.append(attachment)
            }
        }
        return attachments
    }

    /// Sessions sync newest-wins, so this Mac's server writes these whichever
    /// machine owns the session; the owner's server takes them in by sync.
    /// One this Mac's library does not hold yet is refused until it does.
    func mutateConversation(id: String, mutation: WorkspaceConversationMutation) async throws {
        guard !isArriving(id) else {
            throw ProtocolError(.busy, "This chat is still on its way to this Mac. Try again in a moment.")
        }
        let server = try server(for: nil)
        switch mutation {
        case .setPinned(let pinned): _ = try await server.call(UpdateSession(sessionID: id, pinned: pinned))
        case .rename(let title): _ = try await server.call(UpdateSession(sessionID: id, title: title))
        case .moveToTrash: _ = try await server.call(UpdateSession(sessionID: id, archived: true))
        case .restore: _ = try await server.call(UpdateSession(sessionID: id, archived: false))
        case .delete: _ = try await server.call(DeleteSession(sessionID: id))
        }
        await refresh()
    }

    /// Settles a chat or channel chat, which leaves the Inbox until something newer
    /// comes, unpins it there and marks it read; or brings it back. It moves at once.
    func setSettled(id: String, settled: Bool) {
        updateInInbox([UpdateSession(sessionID: id, read: settled ? true : nil, settled: settled)]) { record, _ in
            // Pending settles sort ahead of saved clock stamps until the server lists them.
            record.settledOrder = settled ? "pending-\(Date().timeIntervalSince1970)" : nil
            if settled {
                record.unread = false
                record.inboxPinOrder = 0
            }
        }
    }

    /// Pins a chat or channel chat in the Inbox, which un-settles it, or unpins it.
    /// Its pin in its project is another. It moves at once.
    func setInboxPinned(id: String, pinned: Bool) {
        updateInInbox([UpdateSession(sessionID: id, inboxPinned: pinned)]) { record, _ in
            record.inboxPinOrder = pinned ? Int64(Date().timeIntervalSince1970 * 1000) : 0
            if pinned { record.settledOrder = nil }
        }
    }

    /// Moves a chat or channel chat pinned in the Inbox into the place of another pinned there.
    func moveInboxPin(id: String, to neighborID: String) {
        let records = (workspaceOverview?.conversations ?? []) + (workspaceOverview?.channelChats ?? [])
        let pinned = records.filter { $0.inboxPinOrder != 0 }.map { (order: $0.inboxPinOrder, id: $0.id) }
        let moves = PinnedOrder.moves(id, to: neighborID, among: pinned)
        updateInInbox(moves.map { UpdateSession(sessionID: $0.id, inboxPinOrder: $0.order) }) { record, update in
            record.inboxPinOrder = update.inboxPinOrder ?? record.inboxPinOrder
        }
    }

    /// Moves a pinned chat into the place of another pinned in its project, at once, then saves.
    func moveConversationPin(id: String, to neighborID: String) {
        let pinned = (workspaceOverview?.conversations ?? []).filter(\.isPinned).map { (order: $0.pinOrder, id: $0.id) }
        let moves = PinnedOrder.moves(id, to: neighborID, among: pinned)
        guard !moves.isEmpty, var overview = workspaceOverview else { return }
        for move in moves {
            if let index = overview.conversations.firstIndex(where: { $0.id == move.id }) { overview.conversations[index].pinOrder = move.order }
        }
        show(overview)
        save { server in
            for move in moves { _ = try await server.call(UpdateSession(sessionID: move.id, pinOrder: move.order)) }
        }
    }

    /// Moves a pinned note or app into the place of another pinned one, at once, then saves.
    func moveNotePin(id: String, to neighborID: String) {
        let pinned = (workspaceOverview?.notes ?? []).filter(\.isPinned).map { (order: $0.pinOrder, id: $0.id) }
        let moves = PinnedOrder.moves(id, to: neighborID, among: pinned)
        guard !moves.isEmpty, var overview = workspaceOverview else { return }
        for move in moves {
            if let index = overview.notes.firstIndex(where: { $0.id == move.id }) { overview.notes[index].pinOrder = move.order }
        }
        Self.written(moves.map(\.id), in: &overview)
        show(overview)
        save { server in
            for move in moves { _ = try await server.call(UpdateArtifact(artifactID: move.id, pinOrder: move.order)) }
        }
    }

    /// Shows a note or app in another project, or in none, before the move is saved.
    func showNote(id: String, inProject projectID: String?) {
        guard var overview = workspaceOverview, let index = overview.notes.firstIndex(where: { $0.id == id }) else { return }
        overview.notes[index].projectID = projectID
        Self.written([id], in: &overview)
        show(overview)
    }

    /// Notes and apps list newest written first, and a save writes each of these in turn:
    /// shown so before the server lists them, so nothing moves when it does.
    private static func written(_ ids: [String], in overview: inout WorkspaceOverview) {
        let now = Date()
        var front: [WorkspaceNoteRecord] = []
        for (offset, id) in ids.enumerated() {
            guard let index = overview.notes.firstIndex(where: { $0.id == id }) else { continue }
            var note = overview.notes.remove(at: index)
            note.updatedAt = now.addingTimeInterval(Double(offset) / 1000)
            front.insert(note, at: 0)
        }
        overview.notes.insert(contentsOf: front, at: 0)
    }

    /// Shows the projects in this order before it is saved.
    func showProjectOrder(_ ids: [String]) {
        guard var overview = workspaceOverview else { return }
        let byID = Dictionary(overview.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        overview.projects = ids.compactMap { byID[$0] } + overview.projects.filter { !ids.contains($0.id) }
        for index in overview.projects.indices { overview.projects[index].position = index }
        show(overview)
    }

    /// Shows a change made here before the server has it. A read begun before it is
    /// out of date, so its answer is not shown.
    private func show(_ overview: WorkspaceOverview) {
        refreshes += 1
        shownFullRefresh = refreshes
        workspaceOverview = overview
    }

    /// Saves through this Mac's server; a failed save reads everything again.
    private func save(_ work: @escaping (ServerConnection) async throws -> Void) {
        guard let local = try? server(for: nil) else { return }
        Task {
            do { try await work(local) } catch { projectMutationError = error.localizedDescription }
            await refresh()
        }
    }

    /// Shows what the person did in the Inbox at once, with `show`, then saves it.
    private func updateInInbox(_ updates: [UpdateSession], show: (inout WorkspaceConversationRecord, UpdateSession) -> Void) {
        guard let local = try? server(for: nil) else { return }
        var saves: [(server: ServerConnection, update: UpdateSession)] = []
        for update in updates {
            if let index = workspaceOverview?.conversations.firstIndex(where: { $0.id == update.sessionID }) {
                if var record = workspaceOverview?.conversations[index] {
                    show(&record, update)
                    workspaceOverview?.conversations[index] = record
                }
                saves.append((local, update))
            } else if let index = workspaceOverview?.channelChats.firstIndex(where: { $0.id == update.sessionID }) {
                if var record = workspaceOverview?.channelChats[index] {
                    show(&record, update)
                    workspaceOverview?.channelChats[index] = record
                }
                // The channel's machine also writes the thread as its runtime changes it, so it records
                // this too, and a later change there keeps it.
                saves.append(((try? server(for: workspaceOverview?.channelChats[index].machineID)) ?? local, update))
            }
        }
        Task {
            do {
                for save in saves { _ = try await save.server.call(save.update) }
            } catch {
                await refresh()
            }
        }
    }

    /// Moves a chat to a device, in a project's folder there or in no project,
    /// through the server of the machine that owns it, which hands it over when the
    /// device is another. One that moved since this Mac last heard is asked of the
    /// owner the refusal names. `clone` and `keepGoing` answer the server's questions
    /// (`cloneNeeded`, `keepGoingNeeded`). While the owner is not connected, the
    /// device it moves to takes it over (`TakeOverSession`), so the person can
    /// go on with it there.
    func moveConversation(id: String, to machineID: String, folderID: String?, clone: Bool = false,
                          keepGoing: Bool? = nil, historyOnly: Bool = false) async throws -> Session {
        guard let owner = conversation(id: id)?.machineID else { throw ClientError.notConnected }
        if owner != machineID, !isReachable(owner), !isRemoteDevice(owner), !isRemoteDevice(machineID) {
            let moved = try await server(for: machineID).call(TakeOverSession(sessionID: id, folderID: folderID))
            await refresh()
            return moved
        }
        let request = MoveSession(sessionID: id, machineID: machineID, folderID: folderID, clone: clone, keepGoing: keepGoing,
                                  historyOnly: historyOnly)
        let moved: Session
        do {
            moved = try await command(request, on: owner)
        } catch let error as ProtocolError where error.code == .notOwner && error.machineID != nil {
            moved = try await command(request, on: error.machineID ?? owner)
        }
        await refresh()
        return moved
    }

    /// Records that the person has seen everything in the session so far,
    /// when it shows as unread: a chat, or a channel chat.
    func markConversationRead(id: String) {
        guard let server = try? server(for: nil) else { return }
        if let index = workspaceOverview?.conversations.firstIndex(where: { $0.id == id }),
           workspaceOverview?.conversations[index].unread == true {
            workspaceOverview?.conversations[index].unread = false
        } else if let index = workspaceOverview?.channelChats.firstIndex(where: { $0.id == id }),
                  workspaceOverview?.channelChats[index].unread == true {
            workspaceOverview?.channelChats[index].unread = false
        } else {
            return
        }
        Task {
            do {
                _ = try await server.call(UpdateSession(sessionID: id, read: true))
            } catch {
                await refresh()
            }
        }
    }

    /// The chat as a file staged for saving: its messages as Markdown, or
    /// the session with every saved item as JSON. Items come from this Mac's
    /// library, so a chat whose owner is away exports too.
    func exportConversation(id: String, format: WorkspaceConversationExportFormat) async throws -> URL {
        let (session, items) = try await savedChat(id)
        let data: Data
        switch format {
        case .messages:
            data = Self.messagesMarkdown(session, items)
        case .fullRun:
            struct FullRun: Encodable {
                let exportedAt: Date
                let session: Session
                let items: [SessionItem]
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            data = try encoder.encode(FullRun(exportedAt: Date(), session: session, items: items))
        }
        return try format.stage(data)
    }

    /// A chat and every item saved of it, from this Mac's library.
    private func savedChat(_ id: String) async throws -> (Session, [SessionItem]) {
        let server = try server(for: nil)
        guard let session = try await server.call(ListSessions(includeArchived: true)).first(where: { $0.id == id }) else {
            throw ProtocolError(.notFound, "No chat \(id).")
        }
        return (session, try await SessionItems.all(of: id) { try await server.call($0) })
    }

    private static func messagesMarkdown(_ session: Session, _ items: [SessionItem]) -> Data {
        ExportedMessage.markdown(title: session.title, items.compactMap { item in
            switch item.content {
            case .userMessage(let text, let files, _):
                ExportedMessage(sender: "User", createdAt: item.createdAt, text: text, attachments: files)
            case .assistantMessage(let text, let files):
                ExportedMessage(sender: "Assistant", createdAt: item.createdAt, text: text, attachments: files)
            default: nil
            }
        })
    }

    /// A note or chat attached to a message, as the file the runtime is
    /// given: the note as it exports, the chat's messages as Markdown with
    /// its id for `read_session`. Stored in this Mac's content store.
    func referenceAttachment(_ reference: AgentMessageReferenceDraft) async throws -> (data: Data, attachment: Attachment) {
        let data: Data, name: String, mimeType: String
        if reference.kind == .conversation {
            let (session, items) = try await savedChat(reference.resourceID)
            data = Data("Woven session \(session.id)\n\n".utf8) + Self.messagesMarkdown(session, items)
            name = NoteExportFile.basename(session.title) + ".md"
            try AgentMessageAttachmentLimits.check(name, size: Int64(data.count), maximumBytes: PutContent.maximumSize)
            mimeType = "text/markdown"
        } else {
            let export = try await exportNote(id: reference.resourceID)
            defer { try? FileManager.default.removeItem(at: export.url) }
            data = try Data(contentsOf: export.url)
            name = export.suggestedFilename
            mimeType = switch export.fileExtension {
            case "md": "text/markdown"
            case "csv": "text/csv"
            case "html": "text/html"
            case "json": "application/json"
            default: "text/plain"
            }
        }
        let stored = try await server(for: nil).call(PutContent(data: data))
        return (data, Attachment(name: name, mimeType: mimeType, digest: stored.digest, size: stored.size))
    }

    /// Chats in Trash, most recently trashed first.
    func trashedConversations() async throws -> [WorkspaceTrashedConversation] {
        try await server(for: nil).call(ListSessions(includeArchived: true)).filter { $0.archived && $0.runtime != .channels }.map {
            WorkspaceTrashedConversation(id: $0.id, title: $0.title, trashedAt: $0.archivedAt ?? $0.createdAt)
        }.sorted { ($0.trashedAt, $0.id) > ($1.trashedAt, $1.id) }
    }

    // MARK: Notes

    /// Creates a note, page, sheet or app and returns its id; nil sets `noteMutationError`.
    func createNote(projectID: String?, kind: NoteArtifactKind) async -> String? {
        do {
            let created = try await server(for: nil).call(CreateArtifact(kind: kind, projectID: projectID))
            noteMutationError = nil
            await refresh()
            return created.artifact.id
        } catch {
            noteMutationError = error.localizedDescription
            return nil
        }
    }

    func mutateNote(id: String, mutation: WorkspaceNoteMutation) async throws {
        let server = try server(for: nil)
        noteActionIDs.insert(id)
        defer { noteActionIDs.remove(id) }
        switch mutation {
        case .setPinned(let pinned): _ = try await server.call(UpdateArtifact(artifactID: id, pinned: pinned))
        case .rename(let title): _ = try await server.call(UpdateArtifact(artifactID: id, title: title))
        case .moveToProject(let projectID):
            _ = try await server.call(UpdateArtifact(artifactID: id, projectID: projectID,
                                                     removeFromProject: projectID == nil))
        case .moveToTrash: _ = try await server.call(UpdateArtifact(artifactID: id, trashed: true))
        case .restore: _ = try await server.call(UpdateArtifact(artifactID: id, trashed: false))
        case .delete: _ = try await server.call(DeleteArtifact(artifactID: id))
        }
        await refresh()
    }

    /// The artifact as a file: a note as Markdown, a sheet as CSV, an app as
    /// HTML, a page as its document; `.document` is always the document.
    func exportNote(id: String, format: WorkspaceNoteExportFormat = .standard) async throws -> WorkspaceNoteExport {
        let artifact = try await server(for: nil).call(ReadArtifact(artifactID: id))
        let (data, fileExtension) = try NoteExportFile.contents(of: NoteDocument.decode(artifact.body),
                                                                title: artifact.artifact.title, format: format)
        let name = NoteExportFile.basename(artifact.artifact.title)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("woven-export-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
        try data.write(to: url, options: .atomic)
        return WorkspaceNoteExport(url: url, suggestedFilename: name + "." + fileExtension, fileExtension: fileExtension)
    }

    func trashedNotes() async throws -> [WorkspaceTrashedNote] {
        try await server(for: nil).call(ListArtifacts(includeTrashed: true)).filter(\.trashed).map {
            WorkspaceTrashedNote(id: $0.id, title: $0.title, kind: $0.kind, trashedAt: $0.updatedAt)
        }.sorted { ($0.trashedAt, $0.id) > ($1.trashedAt, $1.id) }
    }

    private static func noteRecord(_ artifact: Artifact) -> WorkspaceNoteRecord {
        WorkspaceNoteRecord(id: artifact.id, projectID: artifact.projectID, title: artifact.title, kind: artifact.kind,
                            pinOrder: artifact.pinOrder, createdAt: artifact.createdAt, updatedAt: artifact.updatedAt,
                            preview: artifact.preview)
    }

    func clearNoteMutationError() { noteMutationError = nil }

    // MARK: Projects

    private static func projectRecord(_ project: Project) -> ProjectRecord {
        ProjectRecord(
            id: project.id, name: project.name, isPinned: project.pinned, position: project.position,
            defaultMachineID: project.defaultMachineID, preferredMachineID: project.preferredMachineID,
            folders: project.folders.map { folder in
                WorkspaceFolderRecord(id: folder.id, projectID: project.id, projectName: project.name,
                                      machineID: folder.machineID, rootPath: folder.path, managedRoot: folder.managed,
                                      referencePaths: folder.references, isCurrent: folder.current)
            })
    }

    /// Asks `machineID`'s server to make a folder on its own disk: a new directory, or
    /// `externalRoot` when linking an existing one. With `projectID` it joins that
    /// project as the folder new chats use there; without, it starts a new project
    /// named `name`. Returns the folder as its server made it, which this Mac's library
    /// may not have yet; nil sets `projectMutationError`.
    func createFolder(name: String, machineID: String, externalRoot: URL?,
                      projectID: String? = nil) async -> Folder? {
        do {
            let folder = try await command(CreateFolder(name: name, path: externalRoot?.path, projectID: projectID),
                                           on: machineID)
            projectMutationError = nil
            await refresh()
            return folder
        } catch {
            projectMutationError = error.localizedDescription
            return nil
        }
    }

    /// Name, pin and default device are the person's, so this Mac's server writes them.
    func updateProject(id: String, name: String? = nil, isPinned: Bool? = nil, defaultMachineID: String? = nil) async -> Bool {
        await projectMutation(on: nil) {
            _ = try await $0.call(UpdateProject(projectID: id, name: name, pinned: isPinned,
                                                  defaultMachineID: defaultMachineID))
        }
    }

    /// Puts the projects in the order shown.
    func setProjectOrder(_ ordered: [ProjectRecord]) async -> Bool {
        await projectMutation(on: nil) { _ = try await $0.call(OrderProjects(projectIDs: ordered.map(\.id))) }
    }

    /// Takes a device's folders out of the project into one of their own.
    func unlinkDevice(_ machineID: String, from projectID: String) async -> Bool {
        await projectMutation(on: nil) {
            _ = try await $0.call(UnlinkProjectDevice(projectID: projectID, machineID: machineID))
        }
    }

    /// Removes the project from every library. With `deleteDirectories`, each device's
    /// server first deletes the directories it made for it; a linked directory stays.
    func deleteProject(id: String, deleteDirectories: Bool) async -> Bool {
        let made = deleteDirectories ? project(id: id)?.folders.filter(\.managedRoot) ?? [] : []
        do {
            // Every device must be connected before any directory goes; a removal that
            // still stops part way can be tried again.
            for folder in made { _ = try commandServer(folder.machineID) }
            for folder in made {
                _ = try await command(DeleteFolder(folderID: folder.id, deleteDirectory: true, projectID: id),
                                      on: folder.machineID)
            }
        } catch {
            projectMutationError = error.localizedDescription
            await refresh()
            return false
        }
        return await projectMutation(on: nil) { _ = try await $0.call(DeleteProject(projectID: id)) }
    }

    /// Other directories of the folder's machine its agents may use; the owner's server keeps them.
    func setFolderReferencePaths(id: String, paths: [String]) async -> Bool {
        await projectMutation(on: folder(id: id)?.machineID) {
            _ = try await $0.call(UpdateFolder(folderID: id, references: paths))
        }
    }

    /// The directories directly inside `path` on `machineID` (its home when nil),
    /// for linking an existing directory on another machine. Its own server lists them.
    func directories(on machineID: String, path: String?) async throws -> MachineDirectoryListing {
        let listing = try await server(for: machineID).call(ListDirectories(path: path))
        return MachineDirectoryListing(
            path: listing.path, parent: listing.parent,
            directories: listing.directories.map { MachineDirectoryListing.Directory(name: $0.name, path: $0.path) },
            truncated: listing.truncated)
    }

    func clearProjectMutationError() { projectMutationError = nil }

    /// Runs `body` on `machineID`'s server, this Mac's when nil, and reads the overview again.
    private func projectMutation(on machineID: String?, _ body: (ServerConnection) async throws -> Void) async -> Bool {
        do {
            try await body(try server(for: machineID))
            projectMutationError = nil
            await refresh()
            return true
        } catch {
            projectMutationError = error.localizedDescription
            return false
        }
    }
}

enum WorkspaceConversationMutation: Sendable {
    case setPinned(Bool)
    case rename(String)
    case moveToTrash
    case restore
    /// Deletes the session and its transcript from every library.
    case delete
}

enum WorkspaceConversationExportFormat: String, Sendable {
    case messages
    case fullRun

    var fileExtension: String { self == .messages ? "md" : "json" }

    /// Writes an export to a temporary file, to be saved where the person chooses.
    func stage(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("woven-export-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
        try data.write(to: url, options: .atomic)
        return url
    }

    func suggestedFilename(title: String) -> String {
        let clean = title.components(separatedBy: CharacterSet(charactersIn: "/:\\")
            .union(.controlCharacters)).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let basename = String(clean.prefix(100))
        return (basename.isEmpty ? "Chat" : basename)
            + (self == .fullRun ? "-full-run" : "-messages") + "." + fileExtension
    }
}

enum WorkspaceNoteMutation: Sendable {
    case setPinned(Bool)
    case rename(String)
    case moveToProject(String?)
    case moveToTrash
    case restore
    /// Deletes it and its history for good, in every library.
    case delete
}

enum WorkspaceNoteExportFormat: String, Sendable {
    case standard
    case document
}

/// An exported note staged in a temporary file, ready to save where the person chooses.
struct WorkspaceNoteExport: Sendable {
    let url: URL
    let suggestedFilename: String
    let fileExtension: String
}

enum ConversationSelection {
    /// The newest unarchived session not already open in a panel.
    static func mostRecentAvailableConversationID(
        in conversations: [WorkspaceConversationRecord],
        excluding excludedConversationIDs: Set<String>
    ) -> String? {
        conversations
            .filter { !$0.isArchived && !excludedConversationIDs.contains($0.id) }
            .max { ($0.lastMessageAt ?? .distantPast, $0.id) < ($1.lastMessageAt ?? .distantPast, $1.id) }?
            .id
    }
}
