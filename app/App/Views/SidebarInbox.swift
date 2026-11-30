import SwiftUI

/// What the Inbox lists: chats and bot chats together, or one of them.
enum InboxKind: String, CaseIterable, Sendable {
    case all
    case chats
    case bots
}

/// One Inbox row: a chat, a bot's channel or thread, the Forum or a Forum thread.
private enum InboxItem: Identifiable {
    case chat(WorkspaceConversationRecord)
    case bot(BotChatSummary)

    var id: String {
        switch self {
        case .chat(let chat): "chat:\(chat.id)"
        case .bot(let chat): "bot:\(chat.sessionID)"
        }
    }

    var date: Date {
        switch self {
        case .chat(let chat): chat.lastMessageAt ?? .distantPast
        case .bot(let chat): chat.lastActivityAt
        }
    }
}

/// Every reply the person has not seen, from chats and bots on every workspace,
/// newest first. It opens in the workspace rail as a folder does.
struct SidebarInboxPage: View {
    let model: ApplicationModel
    let side: SidebarSide
    let conversations: [WorkspaceConversationRecord]
    let bots: BotsStore
    let runningConversationIDs: Set<String>
    let agents: [WorkspaceAgent]
    let machines: [Machine]
    let folders: [WorkspaceFolderRecord]
    let selectedConversationID: String?
    let selectedBotTarget: BotTarget?
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let onMove: (() -> Void)?
    let showsQuickActions: Bool
    let actions: SidebarActions

    @State private var kind = InboxKind.all
    @State private var query = ""
    @State private var machineID: String?
    @State private var folderID: String?
    @State private var botID: String?
    @State private var groupID: String?
    @State private var teamID: String?
    /// Rows opened from here, kept in the list until the page closes.
    @State private var opened: Set<String> = []
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()
    @State private var conversationDetailCardState = ConversationDetailCardState()

    var body: some View {
        let unreadCount = conversations.filter(\.unread).count + bots.chatSummaries.filter(\.unread).count
        VStack(spacing: 0) {
            WorkspaceRailHeader(
                side: side,
                title: "Inbox",
                subtitle: "\(unreadCount) unread",
                onCollapse: onCollapse,
                onBack: onBack,
                onMove: onMove
            )
            if showsQuickActions {
                WorkspaceRailQuickActions(actions: actions)
            }
            VStack(spacing: 8) {
                WovenSegmentedSelector(options: InboxKind.allCases, selection: $kind) { value in
                    switch value {
                    case .all: "All"
                    case .chats: "Chats"
                    case .bots: "Bots"
                    }
                }
                HStack(spacing: 8) {
                    WovenSearchField(text: $query, prompt: "Search inbox")
                    if kind != .all { filterMenu }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let items = self.items
                    if items.isEmpty {
                        EmptyListRow(text: "No unread replies")
                    } else {
                        ForEach(items) { item in row(item) }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.never)
            .environment(\.scrollHoverCoordinator, scrollHoverCoordinator)
            .onScrollPhaseChange { _, phase in
                scrollHoverCoordinator.setScrolling(phase.isScrolling)
            }
        }
        .onChange(of: filterChoices) { _, choices in dropRemovedFilters(choices) }
    }

    // MARK: Rows

    private var items: [InboxItem] {
        var items: [InboxItem] = []
        if kind != .bots {
            let foldersByID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            items += conversations.filter { chat in
                (chat.unread || opened.contains(chat.id))
                    && (kind == .all || ((machineID == nil || chat.machineID == machineID)
                        && (folderID == nil || chat.folderID == folderID)))
                    && matches(chat.title, chat.lastMessagePreview, chat.folderID.flatMap { foldersByID[$0]?.name })
            }.map(InboxItem.chat)
        }
        if kind != .chats {
            items += bots.chatSummaries.filter { chat in
                (chat.unread || opened.contains(chat.sessionID))
                    && (kind == .all || botFilter(chat.target.botID))
                    && matches(chat.title, chat.preview, chat.botName)
            }.map(InboxItem.bot)
        }
        return items.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
    }

    private func matches(_ fields: String?...) -> Bool {
        query.isEmpty || fields.contains { $0?.localizedCaseInsensitiveContains(query) == true }
    }

    @ViewBuilder
    private func row(_ item: InboxItem) -> some View {
        switch item {
        case .chat(let chat):
            let agent = agents.first { $0.id == chat.agentID }
            ConversationRow(
                presentation: ListPresentationCache.shared.presentation(
                    for: chat,
                    agent: agent,
                    machine: machines.first { $0.id == chat.machineID },
                    foldersByID: Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                    timeContext: ListTimeContext.current
                ),
                selected: selectedConversationID == chat.id,
                isRunning: runningConversationIDs.contains(chat.id),
                detailCardState: $conversationDetailCardState,
                folders: folders,
                onConversationAction: actions.onConversationAction
            ) {
                opened.insert(chat.id)
                actions.onSelectConversation(chat.id)
            }
        case .bot(let chat):
            BotChatRow(
                chat: chat,
                selected: selectedBotTarget?.botID == chat.target.botID
                    && selectedBotTarget?.conversationID == chat.target.conversationID
            ) {
                opened.insert(chat.sessionID)
                actions.onSelectBot(chat.target)
            }
        }
    }

    // MARK: Filters

    private func workspaceName(_ machine: Machine) -> String {
        machine.isThisMachine ? machine.name : model.settings.sidebarName(of: machine)
    }

    private var isFiltering: Bool {
        switch kind {
        case .all: false
        case .chats: machineID != nil || folderID != nil
        case .bots: botID != nil || groupID != nil || teamID != nil
        }
    }

    /// The bot passes the Bot, Group and Team choices.
    private func botFilter(_ id: String) -> Bool {
        guard botID == nil || id == botID else { return false }
        let bot = bots.bots.first { $0.id == id }
        if let groupID, bot?.groupId != groupID { return false }
        if let teamID, id != teamID, bot?.managerId != teamID { return false }
        return true
    }

    /// What each filter can still choose, so none points at a workspace, folder, bot,
    /// group or team that is gone.
    private var filterChoices: Set<String> {
        var choices = Set<String>()
        for machine in machines { choices.insert("machine:\(machine.id)") }
        for folder in folders { choices.insert("folder:\(folder.id)") }
        choices.insert("bot:\(BotTarget.forumBotID)")
        for bot in bots.bots { choices.insert("bot:\(bot.id)") }
        for group in bots.groups { choices.insert("group:\(group.id)") }
        for manager in teams { choices.insert("team:\(manager.id)") }
        return choices
    }

    private func dropRemovedFilters(_ choices: Set<String>) {
        if let machineID, !choices.contains("machine:\(machineID)") { self.machineID = nil }
        if let folderID, !choices.contains("folder:\(folderID)") { self.folderID = nil }
        if let botID, !choices.contains("bot:\(botID)") { self.botID = nil }
        if let groupID, !choices.contains("group:\(groupID)") { self.groupID = nil }
        if let teamID, !choices.contains("team:\(teamID)") { self.teamID = nil }
    }

    /// Managers with a team, named by the manager.
    private var teams: [PiBotSummary] {
        let managers = Set(bots.bots.compactMap(\.managerId))
        return bots.bots.filter { managers.contains($0.id) }
    }

    private var filterMenu: some View {
        RailFilterMenu(isFiltering: isFiltering, help: kind == .chats ? "Filter by workspace or folder" : "Filter by bot, group or team") {
            if kind == .chats {
                Picker("Workspace", selection: $machineID) {
                    Text("All workspaces").tag(String?.none)
                    ForEach(machines) { machine in
                        Text(workspaceName(machine)).tag(String?.some(machine.id))
                    }
                }
                .pickerStyle(.inline)
                Picker("Folder", selection: $folderID) {
                    Text("All folders").tag(String?.none)
                    ForEach(folders.filter { machineID == nil || $0.machineID == machineID }) { folder in
                        Text(folder.name).tag(String?.some(folder.id))
                    }
                }
                .pickerStyle(.inline)
            } else {
                Picker("Bot", selection: $botID) {
                    Text("All bots").tag(String?.none)
                    Text("Forum").tag(String?.some(BotTarget.forumBotID))
                    ForEach(bots.bots) { bot in
                        Text(bot.name).tag(String?.some(bot.id))
                    }
                }
                .pickerStyle(.inline)
                if !bots.groups.isEmpty {
                    Picker("Group", selection: $groupID) {
                        Text("All groups").tag(String?.none)
                        ForEach(bots.groups.sorted { ($0.position, $0.id) < ($1.position, $1.id) }) { group in
                            Text(group.name).tag(String?.some(group.id))
                        }
                    }
                    .pickerStyle(.inline)
                }
                if !teams.isEmpty {
                    Picker("Team", selection: $teamID) {
                        Text("All teams").tag(String?.none)
                        ForEach(teams) { manager in
                            Text(manager.name).tag(String?.some(manager.id))
                        }
                    }
                    .pickerStyle(.inline)
                }
            }
        }
        .onChange(of: machineID) { _, machine in
            // A folder of another workspace would hide everything.
            if let machine, let folderID, folders.first(where: { $0.id == folderID })?.machineID != machine { self.folderID = nil }
        }
    }
}
