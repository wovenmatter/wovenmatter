import Foundation

/// One Inbox row: a chat, or a channel's main chat or thread.
enum InboxItem: Identifiable, Equatable {
    case chat(WorkspaceConversationRecord)
    case channel(ChannelChatSummary)

    var id: String {
        switch self {
        case .chat(let chat): "chat:\(chat.id)"
        case .channel(let chat): "channel:\(chat.sessionID)"
        }
    }

    var sessionID: String {
        switch self {
        case .chat(let chat): chat.id
        case .channel(let chat): chat.sessionID
        }
    }

    var date: Date {
        switch self {
        case .chat(let chat): chat.lastMessageAt ?? .distantPast
        case .channel(let chat): chat.lastActivityAt
        }
    }

    /// Its place among those pinned in the Inbox; 0 when it is not. A pin in
    /// a project is another, and does not show here.
    var pinOrder: Int64 {
        switch self {
        case .chat(let chat): chat.inboxPinOrder
        case .channel(let chat): chat.inboxPinOrder
        }
    }

    var isPinned: Bool { pinOrder != 0 }

    var isSettled: Bool {
        switch self {
        case .chat(let chat): chat.settledOrder != nil
        case .channel(let chat): chat.settledOrder != nil
        }
    }

    var unread: Bool {
        switch self {
        case .chat(let chat): chat.unread
        case .channel(let chat): chat.unread
        }
    }
}

/// What the Inbox's one filter control shows: chats and channel chats together
/// or one of them, narrowed by device and project for chats, or by channel and
/// group for channels. A chat choice and a channel choice never stand together,
/// since either would hide everything the other shows.
struct InboxFilter: Equatable, RawRepresentable {
    enum Show: String, CaseIterable {
        case all
        case chats
        case channels
    }

    var show = Show.all
    var machineID: String?
    var projectID: String?
    var channelID: String?
    var groupID: String?

    init() {}

    var isFiltering: Bool { show != .all || chatFiltered || channelFiltered }
    var chatFiltered: Bool { machineID != nil || projectID != nil }
    var channelFiltered: Bool { channelID != nil || groupID != nil }
    /// A device or project choice narrows the list to chats, and a channel
    /// or group choice to channels.
    var showsChats: Bool { show != .channels && !channelFiltered }
    var showsChannels: Bool { show != .chats && !chatFiltered }

    /// A device or project choice clears the channel choices.
    mutating func chooseChats(_ choose: (inout InboxFilter) -> Void) {
        choose(&self)
        channelID = nil
        groupID = nil
    }

    /// A channel or group choice clears the chat choices.
    mutating func chooseChannels(_ choose: (inout InboxFilter) -> Void) {
        choose(&self)
        machineID = nil
        projectID = nil
    }

    mutating func clear() { self = InboxFilter() }

    /// The channel passes the Channel and Group choices.
    func passes(channelID id: String, channels: [ChannelSummary]) -> Bool {
        guard channelID == nil || id == channelID else { return false }
        let channel = channels.first { $0.id == id }
        if let groupID, channel?.groupId != groupID { return false }
        return true
    }

    /// What each choice can still be; nil until that part has loaded.
    struct Choices: Equatable {
        var machines: Set<String>?
        var projects: Set<String>?
        var channels: Set<String>?
        var groups: Set<String>?
    }

    /// The filter without choices of devices, projects, channels or groups
    /// that are gone.
    func keeping(_ choices: Choices) -> InboxFilter {
        func kept(_ id: String?, _ known: Set<String>?) -> String? {
            guard let id, let known else { return id }
            return known.contains(id) ? id : nil
        }
        var filter = self
        filter.machineID = kept(machineID, choices.machines)
        filter.projectID = kept(projectID, choices.projects)
        filter.channelID = kept(channelID, choices.channels)
        filter.groupID = kept(groupID, choices.groups)
        return filter
    }

    // Kept for the session as one line per choice; identifiers hold no newlines.
    init?(rawValue: String) {
        let parts = rawValue.components(separatedBy: "\n")
        guard parts.count == 5, let show = Show(rawValue: parts[0]) else { return nil }
        func id(_ index: Int) -> String? { parts[index].isEmpty ? nil : parts[index] }
        self.show = show
        machineID = id(1)
        projectID = id(2)
        channelID = id(3)
        groupID = id(4)
    }

    var rawValue: String {
        [show.rawValue, machineID, projectID, channelID, groupID].map { $0 ?? "" }.joined(separator: "\n")
    }
}

/// The Inbox's rows, worked out from what the UI already reads: every chat
/// and channel chat that passes the search and filter, newest first, split as the
/// Mac's Inbox is: those pinned in the Inbox, the threads to settle, those
/// with a turn running, their own or a subagent's, and the Settled shelf.
struct InboxContent {
    /// Threads pinned in the Inbox, in the order the person gave them; they
    /// stay here while they work.
    private(set) var pinned: [InboxItem] = []
    /// Threads to settle. No turn is running in them or their subagents.
    private(set) var threads: [InboxItem] = []
    /// Threads with a turn running, their own or a subagent's, those waiting
    /// on the person first.
    private(set) var working: [InboxItem] = []
    /// Settled threads.
    private(set) var settled: [InboxItem] = []
    /// There is no chat or channel chat at all, whatever the search and filter.
    let isEmpty: Bool

    /// `activity` is a thread's running turn, or its subagents', waiting on
    /// the person or not.
    init(
        conversations: [WorkspaceConversationRecord],
        channelChats: [ChannelChatSummary],
        channels: [ChannelSummary],
        folders: [WorkspaceFolderRecord],
        query: String,
        filter: InboxFilter,
        activity: (InboxItem) -> InboxRowActivity
    ) {
        let conversations = conversations.filter { !$0.isArchived && $0.hasMessages }
        isEmpty = conversations.isEmpty && channelChats.isEmpty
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
        if filter.showsChannels {
            items += channelChats.filter { chat in
                filter.passes(channelID: chat.target.channelID, channels: channels) && matches(chat.title, chat.preview, chat.channelName)
            }.map(InboxItem.channel)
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
            channelChats: model.app.channels.chatSummaries,
            channels: model.app.channels.channels,
            folders: overview.folders,
            query: query,
            filter: filter,
            activity: { Self.activity($0, model: model) }
        )
    }

    @MainActor
    static func activity(_ item: InboxItem, model: MobileModel) -> InboxRowActivity {
        let own: SessionActivity = switch item {
        case .chat(let chat): chat.activity
        case .channel(let chat): model.app.channels.isWaiting(chat.target) ? .blocked : model.app.channels.isRunning(chat.target) ? .working : .idle
        }
        return switch model.app.workspace.inboxActivity(of: item.sessionID, own: own) {
        case .working: .running
        case .blocked: .waiting
        case .idle, .failed: .idle
        }
    }

    /// Unsettled threads with something the person has not seen, for the
    /// Inbox's place on the bottom bar and the rail.
    @MainActor
    static func unreadCount(model: MobileModel) -> Int {
        let chats = (model.app.workspace.workspaceOverview?.conversations ?? [])
            .filter { !$0.isArchived && $0.hasMessages && $0.settledOrder == nil && $0.unread && !model.app.workspace.isQuietSubagent($0) }.count
        let channelChats = model.app.channels.chatSummaries.filter { $0.settledOrder == nil && $0.unread }.count
        return chats + channelChats
    }
}
