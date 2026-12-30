import SwiftUI

/// Which threads the Inbox's filter shows: chats and channel chats together, or one of them.
enum InboxKind: String, CaseIterable, Sendable {
    case all
    case chats
    case channels
}

/// One Inbox row: a chat, or a channel's main chat or thread.
private enum InboxItem: Identifiable {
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

    /// Its rows, one per section it shows in. A thread moving between sections is
    /// briefly in both while one row fades out and the other in, and the list
    /// needs every row's identity to be its own.
    static func rows(_ items: some Sequence<InboxItem>, in section: String) -> [InboxSectionRow] {
        items.map { InboxSectionRow(section: section, item: $0) }
    }

    /// Dragged onto a project, it moves there: an agent's chat, not a channel's.
    var movesToProject: Bool {
        if case .chat(let chat) = self { chat.runtimeKind != nil } else { false }
    }

    var date: Date {
        switch self {
        case .chat(let chat): chat.lastMessageAt ?? .distantPast
        case .channel(let chat): chat.lastActivityAt
        }
    }

    /// Its place among those pinned in the Inbox; 0 when it is not.
    var pinOrder: Int64 {
        switch self {
        case .chat(let chat): chat.inboxPinOrder
        case .channel(let chat): chat.inboxPinOrder
        }
    }

    var isPinned: Bool { pinOrder != 0 }

    var isSettled: Bool { settledOrder != nil }

    var settledOrder: String? {
        switch self {
        case .chat(let chat): chat.settledOrder
        case .channel(let chat): chat.settledOrder
        }
    }
}

private struct InboxSectionRow: Identifiable {
    let section: String
    let item: InboxItem
    var id: String { "\(section):\(item.id)" }
}

/// Every chat and channel chat the person has not settled, from every
/// project, newest first. Above them, under Pinned, are those pinned in the Inbox,
/// which is apart from a chat's pin in its project, and below them, under Working,
/// every other thread with a turn running, its own or a subagent's, those waiting
/// on the person first.
/// Settling one unpins it and moves it to the Settled shelf at the bottom until
/// something new comes. It opens in the content rail as a project does.
struct SidebarInboxPage: View {
    let model: ApplicationModel
    let side: SidebarSide
    let conversations: [WorkspaceConversationRecord]
    let channels: ChannelsStore
    let runningConversationIDs: Set<String>
    let agents: [WorkspaceAgent]
    let machines: [Machine]
    let projects: [ProjectRecord]
    let folders: [WorkspaceFolderRecord]
    let selection: SidebarSelection
    let selectedChannelTarget: ChannelTarget?
    /// Off when the navigation rail's New buttons are beside the page.
    let showsNew: Bool
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let actions: SidebarActions

    @State private var kind = InboxKind.all
    @State private var query = ""
    @State private var machineID: String?
    @State private var projectID: String?
    @State private var channelID: String?
    @State private var groupID: String?
    @State private var pinnedOpen = true
    @State private var workingOpen = true
    @AppStorage("wovenmatter.layout.inbox-settled-open") private var settledOpen = false
    /// Settled rows shown before Show more.
    @State private var settledLimit = 10
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()
    @State private var conversationDetailCardState = ConversationDetailCardState()

    var body: some View {
        let items = self.items
        // In the order the person gave them, not by activity.
        let pinned = items.filter(\.isPinned).sorted { PinnedOrder.precedes(($0.pinOrder, $0.sessionID), ($1.pinOrder, $1.sessionID)) }
        let rest = items.filter { !$0.isPinned }
        let activities = Dictionary(rest.map { ($0.id, activity($0)) }, uniquingKeysWith: { first, _ in first })
        let working = rest.filter { activities[$0.id] == .blocked } + rest.filter { activities[$0.id] == .working }
        let idle = rest.filter { activities[$0.id] == .idle }
        let attention = idle.filter { !$0.isSettled }
        let settled = idle.filter(\.isSettled)
            .sorted { ($0.settledOrder ?? "") > ($1.settledOrder ?? "") }
        let order = pinned + attention + working
        VStack(spacing: 0) {
            SidebarPageHeader(side: side, onCollapse: onCollapse, onBack: onBack) {
                SidebarPageTitle(title: "Inbox", subtitle: order.count == 1 ? "1 chat" : "\(order.count) chats")
            } accessory: {
                if showsNew {
                    RailHeaderNewButton(help: "New chat", projects: projects, choose: actions.onCreateChatInProject)
                }
                filterMenu
            }
            // New's name shows over what follows.
            .zIndex(2)
            WovenSearchField(text: $query, prompt: "Search inbox")
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .zIndex(1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if order.isEmpty {
                        EmptyListRow(text: emptyText)
                    }
                    if !pinned.isEmpty {
                        DisclosureHeading(title: "Pinned", expanded: pinnedOpen) { pinnedOpen.toggle() }
                        if pinnedOpen {
                            let ids = pinned.map(\.sessionID)
                            ForEach(InboxItem.rows(pinned, in: "pinned")) { entry in
                                let item = entry.item
                                row(item, order: order, pinnedNeighbors: PinnedNeighbors(item.sessionID, in: ids),
                                    target: pinnedDropTarget(item.sessionID, in: ids, as: MovableItem.conversation) { id, neighbor in
                                        model.workspace.moveInboxPin(id: id, to: neighbor)
                                    })
                            }
                        }
                        PinnedSeparator()
                    }
                    ForEach(InboxItem.rows(attention, in: "attention")) { row($0.item, order: order) }
                    if !working.isEmpty {
                        DisclosureHeading(title: "Working · \(working.count)", expanded: workingOpen) { workingOpen.toggle() }
                        if workingOpen {
                            ForEach(InboxItem.rows(working, in: "working")) { row($0.item, order: order) }
                        }
                    }
                    if !settled.isEmpty {
                        settledShelf(settled)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 24)
                .animation(.easeOut(duration: 0.18), value: order.map(\.id))
            }
            .scrollIndicators(.never)
            .environment(\.scrollHoverCoordinator, scrollHoverCoordinator)
            .onScrollPhaseChange { _, phase in
                scrollHoverCoordinator.setScrolling(phase.isScrolling)
            }
        }
        .onChange(of: filterChoices) { _, choices in dropRemovedFilters(choices) }
    }

    /// What a thread or its subagents are doing: `.idle`, `.working`, or
    /// `.blocked` while a turn waits on the person.
    private func activity(_ item: InboxItem) -> SessionActivity {
        let own: SessionActivity = switch item {
        case .chat(let chat): chat.activity
        case .channel(let chat): channels.isWaiting(chat.target) ? .blocked : channels.isRunning(chat.target) ? .working : .idle
        }
        return model.workspace.inboxActivity(of: item.sessionID, own: own)
    }

    private var emptyText: String {
        if !query.isEmpty { return "No chats match" }
        return isFiltering ? "Nothing to settle here" : "All settled"
    }

    /// Settled threads, most recently settled first, collapsed until opened. The open thread shows
    /// while it is collapsed.
    @ViewBuilder
    private func settledShelf(_ settled: [InboxItem]) -> some View {
        DisclosureHeading(title: "Settled · \(settled.count)", expanded: settledOpen) {
            settledOpen.toggle()
            settledLimit = 10
        }
        if settledOpen {
            ForEach(InboxItem.rows(settled.prefix(settledLimit), in: "settled")) { row($0.item, order: []).opacity(0.7) }
            if settled.count > settledLimit {
                let more = min(25, settled.count - settledLimit)
                Button {
                    settledLimit += 25
                } label: {
                    HStack(spacing: 6) {
                        LucideIcon(glyph: .chevronDown, size: 12)
                        Text("Show \(more) more")
                        Spacer()
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(WovenPalette.foreground)
                    .padding(.horizontal, 12)
                    .frame(height: WovenMetrics.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } else {
            ForEach(InboxItem.rows(settled.filter(isSelected), in: "settled")) { row($0.item, order: []).opacity(0.7) }
        }
    }

    // MARK: Rows

    /// Threads that pass the search and filter, newest first: pinned, unsettled and settled.
    private var items: [InboxItem] {
        var items: [InboxItem] = []
        let chosenFolders = model.workspace.project(id: projectID)?.folderIDs ?? []
        // Each folder's project name.
        let projectNames = Dictionary(folders.map { ($0.id, $0.projectName) }, uniquingKeysWith: { first, _ in first })
        if showsChats {
            items += conversations.filter { chat in
                !chat.isArchived && !model.workspace.isQuietSubagent(chat)
                    && (machineID == nil || chat.machineID == machineID)
                    && (projectID == nil || chat.folderID.map(chosenFolders.contains) == true)
                    && matches(chat.title, chat.lastMessagePreview, chat.folderID.flatMap { projectNames[$0] })
            }.map(InboxItem.chat)
        }
        if showsChannels {
            items += channels.chatSummaries.filter { chat in
                channelFilter(chat.target.channelID)
                    && matches(chat.title, chat.preview, chat.channelName)
            }.map(InboxItem.channel)
        }
        return items.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
    }

    /// A device or project choice narrows the list to chats, and a channel or group
    /// choice to channels.
    private var showsChats: Bool { kind != .channels && !channelFiltered }
    private var showsChannels: Bool { kind != .chats && !chatFiltered }
    private var chatFiltered: Bool { machineID != nil || projectID != nil }
    private var channelFiltered: Bool { channelID != nil || groupID != nil }

    private func matches(_ fields: String?...) -> Bool {
        query.isEmpty || fields.contains { $0?.localizedCaseInsensitiveContains(query) == true }
    }

    private func isSelected(_ item: InboxItem) -> Bool {
        switch item {
        case .chat(let chat): selection.isSelected(chat.id)
        case .channel(let chat):
            selectedChannelTarget?.channelID == chat.target.channelID && selectedChannelTarget?.conversationID == chat.target.conversationID
        }
    }

    /// Settling the open thread opens the next one in the list, going round to the top.
    private func settle(_ item: InboxItem, order: [InboxItem]) {
        if isSelected(item), let index = order.firstIndex(where: { $0.id == item.id }) {
            let rest = order[(index + 1)...] + order[..<index]
            if let next = rest.first { open(next) }
        }
        model.workspace.setSettled(id: item.sessionID, settled: true)
    }

    private func inboxAction(_ item: InboxItem, order: [InboxItem]) -> InboxRowAction {
        item.isSettled
            ? .unsettle { model.workspace.setSettled(id: item.sessionID, settled: false) }
            : .settle { settle(item, order: order) }
    }

    private func pin(_ item: InboxItem, neighbors: PinnedNeighbors?) -> RowPin {
        RowPin(
            isPinned: item.isPinned, neighbors: neighbors,
            setPinned: { model.workspace.setInboxPinned(id: item.sessionID, pinned: $0) },
            move: { model.workspace.moveInboxPin(id: item.sessionID, to: $0) })
    }

    private func open(_ item: InboxItem) {
        switch item {
        case .chat(let chat): actions.onSelectConversation(chat.id)
        case .channel(let chat): actions.onSelectChannel(chat.target)
        }
    }

    private func row(_ item: InboxItem, order: [InboxItem], pinnedNeighbors: PinnedNeighbors? = nil,
                     target: DropTarget? = nil) -> some View {
        rowContent(item, order: order, pinnedNeighbors: pinnedNeighbors)
            .movable(.conversation(item.sessionID), target: target, draggable: target != nil || item.movesToProject)
    }

    @ViewBuilder
    private func rowContent(_ item: InboxItem, order: [InboxItem], pinnedNeighbors: PinnedNeighbors?) -> some View {
        switch item {
        case .chat(let chat):
            let agent = agents.first { $0.id == chat.agentID }
            SidebarSelectedRow(selection: selection, conversationID: chat.id) { selected in
                ConversationRow(
                    presentation: ListPresentationCache.shared.presentation(
                        for: chat,
                        agent: agent,
                        machine: machines.first { $0.id == chat.machineID },
                        foldersByID: Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                        timeContext: ListTimeContext.current
                    ),
                    selected: selected,
                    isRunning: runningConversationIDs.contains(chat.id),
                    detailCardState: $conversationDetailCardState,
                    onConversationAction: actions.onConversationAction,
                    inboxAction: inboxAction(item, order: order),
                    inboxPin: pin(item, neighbors: pinnedNeighbors),
                    onPress: { actions.onPrepareConversation($0 ? chat.id : nil) }
                ) {
                    actions.onSelectConversation(chat.id)
                }
            }
            .transition(.opacity)
        case .channel(let chat):
            ChannelChatRow(
                chat: chat,
                device: machines.first { $0.id == chat.target.machineID }?.name ?? "Unknown",
                selected: isSelected(item),
                isRunning: activity(item) != .idle,
                isWaiting: channels.isWaiting(chat.target),
                inboxAction: inboxAction(item, order: order),
                inboxPin: pin(item, neighbors: pinnedNeighbors),
                showsCard: Binding(
                    get: { conversationDetailCardState.presentedConversationID == chat.sessionID },
                    set: { conversationDetailCardState.setHovered($0, conversationID: chat.sessionID) }),
                threadMenu: chat.kind == .thread
                    ? ChannelThreadMenuButtons(channels: channels, target: chat.target, title: chat.title, onAction: actions.onThreadAction)
                    : nil,
                onExport: chat.kind == .main ? { ConversationExport.saveMessages(of: chat.target, in: channels) } : nil
            ) {
                actions.onSelectChannel(chat.target)
            }
            .transition(.opacity)
        }
    }

    // MARK: Filters

    private var isFiltering: Bool { kind != .all || chatFiltered || channelFiltered }

    /// The channel passes the Channel and Group choices.
    private func channelFilter(_ id: String) -> Bool {
        guard channelID == nil || id == channelID else { return false }
        let channel = channels.channels.first { $0.id == id }
        if let groupID, channel?.groupId != groupID { return false }
        return true
    }

    /// What each filter can still choose, so none points at a device, project, channel or group
    /// that is gone, or a project that joined another.
    private var filterChoices: Set<String> {
        var choices = Set<String>()
        for machine in machines { choices.insert("machine:\(machine.id)") }
        for project in model.projects { choices.insert("project:\(project.id)") }
        for channel in channels.channels { choices.insert("channel:\(channel.id)") }
        for group in channels.groups { choices.insert("group:\(group.id)") }
        return choices
    }

    private func dropRemovedFilters(_ choices: Set<String>) {
        if let machineID, !choices.contains("machine:\(machineID)") { self.machineID = nil }
        if let projectID, !choices.contains("project:\(projectID)") { self.projectID = nil }
        if let channelID, !choices.contains("channel:\(channelID)") { self.channelID = nil }
        if let groupID, !choices.contains("group:\(groupID)") { self.groupID = nil }
    }

    private func clearFilters() {
        kind = .all
        machineID = nil
        projectID = nil
        channelID = nil
        groupID = nil
    }

    /// One filter button in the header's corner, as a project has, opening the
    /// choices: what to show, then device and project for chats, channel and group
    /// for channels.
    private var filterMenu: some View {
        RailFilterButton(isFiltering: isFiltering,
                         help: "Filter by chats or channels, device, project, channel or group") {
            filterChoicesList
        }
        .onChange(of: machineID) { _, machine in
            // A project not on that device would hide everything.
            if let machine, let projectID, model.workspace.project(id: projectID)?.machineIDs.contains(machine) != true {
                self.projectID = nil
            }
        }
    }

    @ViewBuilder
    private var filterChoicesList: some View {
        RailFilterSection(title: "Show")
        RailFilterChoice(title: "Chats and channels", chosen: kind == .all) { kind = .all }
        RailFilterChoice(title: "Chats", chosen: kind == .chats) { chooseChats { kind = .chats } }
        RailFilterChoice(title: "Channels", chosen: kind == .channels) { chooseChannels { kind = .channels } }
        if kind != .channels {
            RailFilterSection(title: "Device")
            RailFilterChoice(title: "All devices", chosen: machineID == nil) { machineID = nil }
            ForEach(machines) { machine in
                RailFilterChoice(title: machine.name, chosen: machineID == machine.id) {
                    chooseChats { machineID = machine.id }
                }
            }
            let shownProjects = model.projects.filter { project in machineID.map(project.machineIDs.contains) ?? true }
            if !shownProjects.isEmpty {
                RailFilterSection(title: "Project")
                RailFilterChoice(title: "All projects", chosen: projectID == nil) { projectID = nil }
                ForEach(shownProjects) { project in
                    RailFilterChoice(title: project.name, chosen: projectID == project.id) {
                        chooseChats { projectID = project.id }
                    }
                }
            }
        }
        if kind != .chats {
            RailFilterSection(title: "Channel")
            RailFilterChoice(title: "All channels", chosen: channelID == nil) { channelID = nil }
            ForEach(channels.channels) { channel in
                RailFilterChoice(title: channel.name, chosen: channelID == channel.id) { chooseChannels { channelID = channel.id } }
            }
            if !channels.groups.isEmpty {
                RailFilterSection(title: "Group")
                RailFilterChoice(title: "All groups", chosen: groupID == nil) { groupID = nil }
                ForEach(channels.groups.sorted { ($0.position, $0.id) < ($1.position, $1.id) }) { group in
                    RailFilterChoice(title: group.name, chosen: groupID == group.id) { chooseChannels { groupID = group.id } }
                }
            }
        }
        if isFiltering {
            Divider().padding(.vertical, 4)
            RailFilterChoice(title: "Clear filters", chosen: false, action: clearFilters)
        }
    }


    /// A device or project choice clears the channel choices, which would hide every chat.
    private func chooseChats(_ choose: () -> Void) {
        choose()
        channelID = nil
        groupID = nil
    }

    /// A channel or group choice clears the chat choices, which would hide every channel.
    private func chooseChannels(_ choose: () -> Void) {
        choose()
        machineID = nil
        projectID = nil
    }
}
