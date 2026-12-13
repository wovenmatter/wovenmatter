import Foundation

/// One Inbox row: a chat, a bot's channel or thread, the Forum or a Forum thread.
enum InboxItem: Identifiable, Equatable {
    case chat(WorkspaceConversationRecord)
    case bot(BotChatSummary)

    var id: String {
        switch self {
        case .chat(let chat): "chat:\(chat.id)"
        case .bot(let chat): "bot:\(chat.sessionID)"
        }
    }

    var sessionID: String {
        switch self {
        case .chat(let chat): chat.id
        case .bot(let chat): chat.sessionID
        }
    }

    var date: Date {
        switch self {
        case .chat(let chat): chat.lastMessageAt ?? .distantPast
        case .bot(let chat): chat.lastActivityAt
        }
    }

    /// Its place among those pinned in the Inbox; 0 when it is not. A pin in
    /// a project is another, and does not show here.
    var pinOrder: Int64 {
        switch self {
        case .chat(let chat): chat.inboxPinOrder
        case .bot(let chat): chat.inboxPinOrder
        }
    }

    var isPinned: Bool { pinOrder != 0 }

    var isSettled: Bool {
        switch self {
        case .chat(let chat): chat.settledOrder != nil
        case .bot(let chat): chat.settledOrder != nil
        }
    }

    var unread: Bool {
        switch self {
        case .chat(let chat): chat.unread
        case .bot(let chat): chat.unread
        }
    }
}

/// What the Inbox's one filter control shows: chats and bot chats together or
/// one of them, narrowed by device and project for chats, or by bot, group
/// and team for bots. A chat choice and a bot choice never stand together,
/// since either would hide everything the other shows.
struct InboxFilter: Equatable, RawRepresentable {
    enum Show: String, CaseIterable {
        case all
        case chats
        case bots
    }

    var show = Show.all
    var machineID: String?
    var projectID: String?
    var botID: String?
    var groupID: String?
    var teamID: String?

    init() {}

    var isFiltering: Bool { show != .all || chatFiltered || botFiltered }
    var chatFiltered: Bool { machineID != nil || projectID != nil }
    var botFiltered: Bool { botID != nil || groupID != nil || teamID != nil }
    /// A device or project choice narrows the list to chats, and a bot,
    /// group or team choice to bots.
    var showsChats: Bool { show != .bots && !botFiltered }
    var showsBots: Bool { show != .chats && !chatFiltered }

    /// A device or project choice clears the bot choices.
    mutating func chooseChats(_ choose: (inout InboxFilter) -> Void) {
        choose(&self)
        botID = nil
        groupID = nil
        teamID = nil
    }

    /// A bot, group or team choice clears the chat choices.
    mutating func chooseBots(_ choose: (inout InboxFilter) -> Void) {
        choose(&self)
        machineID = nil
        projectID = nil
    }

    mutating func clear() { self = InboxFilter() }

    /// The bot passes the Bot, Group and Team choices; the Forum has no group or team.
    func passes(botID id: String, bots: [PiBotSummary]) -> Bool {
        guard botID == nil || id == botID else { return false }
        let bot = bots.first { $0.id == id }
        if let groupID, bot?.groupId != groupID { return false }
        if let teamID, id != teamID, bot?.managerId != teamID { return false }
        return true
    }

    /// What each choice can still be; nil until that part has loaded.
    struct Choices: Equatable {
        var machines: Set<String>?
        var projects: Set<String>?
        var bots: Set<String>?
        var groups: Set<String>?
        var teams: Set<String>?
    }

    /// The filter without choices of devices, projects, bots, groups or
    /// teams that are gone.
    func keeping(_ choices: Choices) -> InboxFilter {
        func kept(_ id: String?, _ known: Set<String>?) -> String? {
            guard let id, let known else { return id }
            return known.contains(id) ? id : nil
        }
        var filter = self
        filter.machineID = kept(machineID, choices.machines)
        filter.projectID = kept(projectID, choices.projects)
        filter.botID = kept(botID, choices.bots)
        filter.groupID = kept(groupID, choices.groups)
        filter.teamID = kept(teamID, choices.teams)
        return filter
    }

    // Kept for the session as one line per choice; identifiers hold no newlines.
    init?(rawValue: String) {
        let parts = rawValue.components(separatedBy: "\n")
        guard parts.count == 6, let show = Show(rawValue: parts[0]) else { return nil }
        func id(_ index: Int) -> String? { parts[index].isEmpty ? nil : parts[index] }
        self.show = show
        machineID = id(1)
        projectID = id(2)
        botID = id(3)
        groupID = id(4)
        teamID = id(5)
    }

    var rawValue: String {
        [show.rawValue, machineID, projectID, botID, groupID, teamID].map { $0 ?? "" }.joined(separator: "\n")
    }
}

/// The Inbox's rows, worked out from what the UI already reads: every chat
/// and bot chat that passes the search and filter, newest first, split as the
/// Mac's Inbox is: those pinned in the Inbox, the threads to settle, those
/// with a turn running, and the Settled shelf.
struct InboxContent {
    /// Threads pinned in the Inbox, in the order the person gave them; they
    /// stay here while they work.
    private(set) var pinned: [InboxItem] = []
    /// Threads to settle. No turn is running in them.
    private(set) var threads: [InboxItem] = []
    /// Threads with a turn running, those waiting on the person first.
    private(set) var working: [InboxItem] = []
    /// Settled threads.
    private(set) var settled: [InboxItem] = []
    /// There is no chat or bot chat at all, whatever the search and filter.
    let isEmpty: Bool

    /// `activity` is a thread's running turn, waiting on the person or not.
    init(
        conversations: [WorkspaceConversationRecord],
        botChats: [BotChatSummary],
        bots: [PiBotSummary],
        folders: [WorkspaceFolderRecord],
        query: String,
        filter: InboxFilter,
        activity: (InboxItem) -> InboxRowActivity
    ) {
        let conversations = conversations.filter { !$0.isArchived && $0.hasMessages }
        isEmpty = conversations.isEmpty && botChats.isEmpty
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ fields: String?...) -> Bool {
            query.isEmpty || fields.contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }
        let folders = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var items: [InboxItem] = []
        if filter.showsChats {
            items += conversations.filter { chat in
                let folder = chat.folderID.flatMap { folders[$0] }
                return (filter.machineID == nil || chat.machineID == filter.machineID)
                    && (filter.projectID == nil || folder?.projectID == filter.projectID)
                    && matches(chat.title, chat.lastMessagePreview, folder?.projectName)
            }.map(InboxItem.chat)
        }
        if filter.showsBots {
            items += botChats.filter { chat in
                filter.passes(botID: chat.target.botID, bots: bots) && matches(chat.title, chat.preview, chat.botName)
            }.map(InboxItem.bot)
        }
        items.sort { ($0.date, $0.id) > ($1.date, $1.id) }

        pinned = items.filter(\.isPinned).sorted { PinnedOrder.precedes(($0.pinOrder, $0.sessionID), ($1.pinOrder, $1.sessionID)) }
        var waiting: [InboxItem] = []
        var running: [InboxItem] = []
        for item in items where !item.isPinned {
            switch activity(item) {
            case .waiting: waiting.append(item)
            case .running: running.append(item)
            case .idle:
                if item.isSettled { settled.append(item) } else { threads.append(item) }
            }
        }
        working = waiting + running
    }

    /// The threads not settled, for the Inbox's title.
    var count: Int { pinned.count + threads.count + working.count }

    /// Every row in order, with the sections' bounds, to animate changes by.
    var rowIDs: [String] {
        pinned.map(\.id) + ["|"] + threads.map(\.id) + ["|"] + working.map(\.id) + ["|"] + settled.map(\.id)
    }

    /// The Inbox as `model` has it now.
    @MainActor
    init(model: MobileModel, query: String = "", filter: InboxFilter = InboxFilter()) {
        let workspace = model.app.workspace
        let overview = workspace.workspaceOverview ?? .empty
        self.init(
            conversations: overview.conversations.filter { !workspace.isQuietSubagent($0) },
            botChats: model.app.bots.chatSummaries,
            bots: model.app.bots.bots,
            folders: overview.folders,
            query: query,
            filter: filter,
            activity: { Self.activity($0, model: model) }
        )
    }

    @MainActor
    static func activity(_ item: InboxItem, model: MobileModel) -> InboxRowActivity {
        switch item {
        case .chat(let chat):
            switch chat.activity {
            case .working: .running
            case .blocked: .waiting
            default: .idle
            }
        case .bot(let chat): model.app.bots.isRunning(chat.target) ? .running : .idle
        }
    }

    /// Unsettled threads with something the person has not seen, for the
    /// Inbox's place on the bottom bar and the rail.
    @MainActor
    static func unreadCount(model: MobileModel) -> Int {
        let chats = (model.app.workspace.workspaceOverview?.conversations ?? [])
            .filter { !$0.isArchived && $0.hasMessages && $0.settledOrder == nil && $0.unread && !model.app.workspace.isQuietSubagent($0) }.count
        let botChats = model.app.bots.chatSummaries.filter { $0.settledOrder == nil && $0.unread }.count
        return chats + botChats
    }
}
