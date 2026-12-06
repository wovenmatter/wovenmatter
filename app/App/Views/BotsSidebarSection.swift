import SwiftUI

/// Thread dropdowns start closed. Everything else in the sidebar starts open and
/// stores collapsed keys, so these keep their own store of opened bots.
enum BotThreadDisclosure {
    static let storageKey = "wovenmatter.sidebar.expanded-bot-threads"

    static func decode(_ raw: String) -> Set<String> {
        guard let data = raw.data(using: .utf8), let values = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(values)
    }

    static func encode(_ values: Set<String>) -> String {
        guard let data = try? JSONEncoder().encode(values.sorted()), let raw = String(data: data, encoding: .utf8) else { return "[]" }
        return raw
    }
}

/// The bots and Forum on the bots' host, which the Bots row opens where a folder's
/// contents open.
struct SidebarBotsPage: View {
    let side: SidebarSide
    @Bindable var bots: BotsStore
    let selectedTarget: BotTarget?
    let isWorkspaceDestination: Bool
    @Binding var disclosureRaw: String
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let onMove: (() -> Void)?
    let actions: SidebarActions

    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()

    var body: some View {
        VStack(spacing: 0) {
            SidebarPageHeader(side: side, onCollapse: onCollapse, onBack: onBack, onMove: onMove) {
                SidebarPageTitle(title: "Bots", subtitle: subtitle)
                    .modifier(BotsMenu(bots: bots, onOpenSettings: actions.onOpenBotSettings))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    list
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
    }

    @ViewBuilder private var list: some View {
        if let machineID = bots.hostMachineID {
            BotsSidebarSection(
                bots: bots,
                machineID: machineID,
                selectedTarget: selectedTarget?.machineID == machineID ? selectedTarget : nil,
                isWorkspaceDestination: isWorkspaceDestination,
                disclosureRaw: $disclosureRaw,
                onSelect: actions.onSelectBot,
                onOpenSettings: actions.onOpenBotSettings)
        } else {
            RailRow(icon: .plus, title: "Set up bots", hoverID: "bots:setup", action: actions.onOpenBotSettings)
        }
    }

    private var subtitle: String {
        guard bots.hostMachineID != nil else { return "Not set up" }
        let count = bots.bots.count
        // Until the bots load, a count of none would be wrong.
        if count == 0, !bots.isConnected { return bots.displayName }
        return "\(count) \(count == 1 ? "bot" : "bots") · \(bots.displayName)"
    }
}

/// The Bots row's and the Bots page title's right-click menu.
struct BotsMenu: ViewModifier {
    @Bindable var bots: BotsStore
    let onOpenSettings: () -> Void

    @State private var creatingGroup = false
    @State private var newGroupName = ""

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button("New group…") {
                    newGroupName = ""
                    creatingGroup = true
                }
                .disabled(!bots.isConnected)
                Button("Bot settings…", action: onOpenSettings)
            }
            .popover(isPresented: $creatingGroup, arrowEdge: .trailing) {
                BotNamePopover(title: "New group", placeholder: "Group name", actionTitle: "Create", name: $newGroupName,
                               onCancel: { creatingGroup = false }) {
                    let name = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                    creatingGroup = false
                    Task { await bots.createGroup(name: name) }
                }
            }
    }
}

struct BotsSidebarSection: View {
    @Bindable var bots: BotsStore
    /// The bots' host.
    let machineID: String
    let selectedTarget: BotTarget?
    let isWorkspaceDestination: Bool
    @Binding var disclosureRaw: String
    let onSelect: (BotTarget) -> Void
    let onOpenSettings: () -> Void

    @AppStorage(BotThreadDisclosure.storageKey) private var expandedThreadsRaw = "[]"
    @State private var creatingBot = false
    @State private var newBotName = ""
    @State private var renamingBotID: String?
    @State private var renamedBotName = ""
    @State private var deletingBot: PiBotSummary?
    @State private var creatingGroupForBotID: String?
    @State private var newGroupName = ""
    @State private var renamingGroupID: String?
    @State private var renamedGroupName = ""
    @State private var deletingGroup: PiBotGroup?

    private var layout: PiBotSidebarLayout { bots.layout }
    private var expandedThreads: Set<String> { BotThreadDisclosure.decode(expandedThreadsRaw) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(.bottom, 10)
        .task(id: selectedTarget) {
            // A thread opened from chat must be visible in the sidebar.
            if let target = selectedTarget, target.conversationID != nil { setExpanded(target.botID, true) }
        }
        .onChange(of: bots.isConnected) { _, connected in
            if connected { Task { await loadExpandedThreads() } }
        }
        .task(id: bots.bots.map(\.id)) { await loadExpandedThreads() }
    }

    @ViewBuilder private var content: some View {
        newBotRow
        statusRow
        forumRow
        ForEach(layout.pinned) { row in botRow(row) }
        ForEach(layout.ungrouped) { row in botRow(row) }
        // Groups come last. Like the workspaces under Folders: no space between groups, and
        // 8 points between them and the rows above, as under All workspaces.
        if !layout.groups.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(layout.groups) { group in groupSection(group) }
            }
            .padding(.top, 8)
        }
    }

    @ViewBuilder private var statusRow: some View {
        if let text = statusText {
            Button(action: onOpenSettings) {
                Text(text)
                    .font(.system(size: 11))
                    .foregroundStyle(WovenPalette.foreground)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Forum

    private var forumThreadsExpanded: Bool { expandedThreads.contains(BotTarget.forumBotID) }

    /// The Forum sits with the bots: its row opens the channel and a chevron reveals its threads.
    private var forumRow: some View {
        let expanded = forumThreadsExpanded
        let paused = bots.forum?.paused == true
        let onForum = isWorkspaceDestination && selectedTarget?.isForum == true && selectedTarget?.conversationID == nil
        // While its threads are hidden, the Forum's row also shows theirs.
        let running = bots.isRunning(.forum(machineID: machineID))
            || (!expanded && bots.isAnyThreadRunning(botID: BotTarget.forumBotID))
        let unread = bots.isUnread(.forum(machineID: machineID))
            || (!expanded && bots.isAnyThreadUnread(botID: BotTarget.forumBotID))
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 0) {
                RailRow(
                    icon: .messageSquareReply,
                    title: "Forum",
                    hoverID: "bots:forum",
                    trailing: paused ? "Paused" : nil,
                    selected: onForum,
                    isRunningConversation: running,
                    isUnread: unread
                ) {
                    onSelect(.forum(machineID: machineID))
                }
                .contextMenu {
                    Button(paused ? "Resume Forum" : "Pause Forum") { Task { await bots.setForumPaused(!paused) } }
                        .disabled(!bots.isConnected || bots.forum == nil)
                    Button("Bot settings…", action: onOpenSettings)
                }
                Button { setExpanded(BotTarget.forumBotID, !expanded) } label: {
                    LucideIcon(glyph: .chevronDown, size: 12)
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                        .frame(width: 24, height: WovenMetrics.rowHeight)
                }
                .buttonStyle(WovenIconButtonStyle())
                .help(expanded ? "Hide threads" : "Show threads")
                .accessibilityLabel(expanded ? "Hide Forum threads" : "Show Forum threads")
                .accessibilityAddTraits(.isButton)
            }
            if expanded { forumThreadRows }
        }
    }

    @ViewBuilder private var forumThreadRows: some View {
        let threads = PiBotForumThread.sorted(bots.forum?.threads ?? [])
        VStack(alignment: .leading, spacing: 1) {
            if threads.isEmpty {
                Text(bots.forum == nil ? "Loading threads…" : "No threads yet")
                    .font(.system(size: 11))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            ForEach(threads) { thread in
                let target = BotTarget.forum(machineID: machineID, roomID: thread.roomId)
                RailRow(
                    icon: .messageSquare,
                    title: thread.label,
                    hoverID: "forum-thread:\(thread.roomId)",
                    showsPin: thread.isPinned,
                    selected: isWorkspaceDestination && selectedTarget?.isForum == true && selectedTarget?.conversationID == thread.roomId,
                    isRunningConversation: bots.isRunning(target),
                    isUnread: bots.isUnread(target),
                    pinMenuTitle: thread.isPinned ? "Unpin thread" : "Pin thread",
                    onTogglePin: {
                        Task { await bots.setForumThreadPinned(roomID: thread.roomId, pinned: !thread.isPinned) }
                    }
                ) {
                    onSelect(target)
                }
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 24)
    }

    private var statusText: String? {
        switch bots.state {
        case .ready: bots.isConnected ? nil : "Connecting to your bots…"
        case .starting: "Starting bots…"
        case .off: "Bots are off"
        case .unreachable: "\(bots.displayName) is unavailable"
        case .failed: "Bots could not start"
        case .transferring: "Moving bots…"
        }
    }

    private var newBotRow: some View {
        RailRow(icon: .plus, title: "New bot", hoverID: "bots:new") {
            newBotName = ""
            creatingBot = true
        }
        .disabled(!bots.isConnected)
        .popover(isPresented: $creatingBot, arrowEdge: .trailing) {
            BotNamePopover(title: "New bot", placeholder: "Bot name", actionTitle: "Create", name: $newBotName,
                           onCancel: { creatingBot = false }) {
                let name = trimmed(newBotName)
                creatingBot = false
                Task {
                    if let bot = await bots.createBot(name: name) { onSelect(BotTarget(machineID: machineID, botID: bot.id)) }
                }
            }
        }
    }

    @ViewBuilder private func groupSection(_ item: PiBotSidebarLayout.Group) -> some View {
        let key = "bots:group:" + item.group.id
        let expanded = AgentDisclosureStore.isExpanded(key, in: disclosureRaw)
        DisclosureHeading(title: item.group.name, expanded: expanded) {
            AgentDisclosureStore.toggle(key, in: &disclosureRaw)
        }
        .movable(.botGroup(item.group.id))
        .moveDropTarget { dropped in groupDropZones(dropped, group: item.group) } perform: { dropped, placement in
            switch dropped {
            case .botGroup(let id): Task { await bots.moveGroup(id: id, to: item.group.id, placement) }
            case .bot(let id): Task { await bots.setGroup(botID: id, groupID: item.group.id) }
            default: break
            }
        }
        .contextMenu { groupMenu(item.group) }
        .popover(isPresented: Binding(get: { renamingGroupID == item.group.id },
                                      set: { if !$0, renamingGroupID == item.group.id { renamingGroupID = nil } }), arrowEdge: .trailing) {
            BotNamePopover(title: "Rename group", placeholder: "Group name", actionTitle: "Rename", name: $renamedGroupName,
                           onCancel: { renamingGroupID = nil }) {
                let name = trimmed(renamedGroupName)
                renamingGroupID = nil
                Task { await bots.renameGroup(id: item.group.id, name: name) }
            }
        }
        .confirmationDialog("Remove the \(item.group.name) group?", isPresented: Binding(
            get: { deletingGroup?.id == item.group.id }, set: { if !$0 { deletingGroup = nil } }
        ), titleVisibility: .visible) {
            Button("Remove group", role: .destructive) {
                deletingGroup = nil
                Task { await bots.deleteGroup(id: item.group.id) }
            }
            Button("Cancel", role: .cancel) { deletingGroup = nil }
        } message: {
            Text("Its bots stay and move back to the main list.")
        }
        if expanded {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(item.rows) { row in botRow(row) }
                if item.rows.isEmpty {
                    Text("No bots in this group")
                        .font(.system(size: 11))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                }
            }
        }
    }

    /// Another group reorders around it; a bot that can change group, as Move to group allows, moves into it.
    private func groupDropZones(_ dropped: MovableItem, group: PiBotGroup) -> DropZones? {
        switch dropped {
        case .botGroup(let id):
            return id == group.id ? nil : .reorder
        case .bot(let id):
            guard let bot = bots.bots.first(where: { $0.id == id }), bot.managerId == nil, bot.groupId != group.id else { return nil }
            return .into
        default:
            return nil
        }
    }

    /// Another bot reorders around it, moving to its list first when it can; dropped onto a
    /// team's manager, a bot that can join that team joins it, as Move to team does.
    private func botDropZones(_ dropped: MovableItem, target: PiBotSummary) -> DropZones? {
        guard case .bot(let id) = dropped, id != target.id, let bot = bots.bots.first(where: { $0.id == id }) else { return nil }
        let reorders = layout.order(moving: id, to: target.id, .before) != nil
            || layout.order(moving: id, to: target.id, .after) != nil
            || layout.dropGroup(moving: id, beside: target.id) != nil
        let joins = (target.manager || target.orchestrator) && bot.managerId != target.id
            && bot.teamLeads(in: bots.bots).contains { $0.id == target.id }
        switch (reorders, joins) {
        case (true, true): return .reorderOrInto
        case (true, false): return .reorder
        case (false, true): return .into
        case (false, false): return nil
        }
    }

    @ViewBuilder private func groupMenu(_ group: PiBotGroup) -> some View {
        Button("Rename group") {
            renamedGroupName = group.name
            renamingGroupID = group.id
        }
        Button("Move up") { Task { await bots.moveGroup(id: group.id, by: -1) } }
        Button("Move down") { Task { await bots.moveGroup(id: group.id, by: 1) } }
        Divider()
        Button("Remove group…", role: .destructive) { deletingGroup = group }
    }

    private func botRow(_ row: PiBotSidebarLayout.Row) -> AnyView {
        let bot = row.bot
        let expanded = expandedThreads.contains(bot.id)
        let onMain = isWorkspaceDestination && selectedTarget?.botID == bot.id && selectedTarget?.conversationID == nil
        let main = BotTarget(machineID: machineID, botID: bot.id)
        // While its threads are hidden, the bot's row also shows theirs.
        let running = bots.isRunning(main) || (!expanded && bots.isAnyThreadRunning(botID: bot.id))
        let unread = bots.isUnread(main) || (!expanded && bots.isAnyThreadUnread(botID: bot.id))
        return AnyView(VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 0) {
                RailRow(
                    icon: bot.manager ? .circleUser : .bot,
                    title: bot.name,
                    hoverID: "bot:" + bot.id,
                    trailing: statusLabel(bot),
                    selected: onMain,
                    isRunningConversation: running,
                    isUnread: unread
                ) {
                    onSelect(main)
                }
                .contextMenu { botMenu(bot) }
                Button { toggleThreads(bot.id) } label: {
                    LucideIcon(glyph: .chevronDown, size: 12)
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                        .frame(width: 24, height: WovenMetrics.rowHeight)
                }
                .buttonStyle(WovenIconButtonStyle())
                .help(expanded ? "Hide threads" : "Show threads")
                .accessibilityLabel(expanded ? "Hide \(bot.name) threads" : "Show \(bot.name) threads")
                .accessibilityAddTraits(.isButton)
            }
            .movable(.bot(bot.id))
            .moveDropTarget { dropped in botDropZones(dropped, target: bot) } perform: { dropped, placement in
                guard case .bot(let id) = dropped else { return }
                Task {
                    if placement == .into {
                        await bots.moveToTeam(botID: id, managerID: bot.id)
                    } else {
                        await bots.moveBot(id: id, to: bot.id, placement)
                    }
                }
            }
            .popover(isPresented: Binding(get: { renamingBotID == bot.id },
                                          set: { if !$0, renamingBotID == bot.id { renamingBotID = nil } }), arrowEdge: .trailing) {
                BotNamePopover(title: "Rename bot", placeholder: "Bot name", actionTitle: "Rename", name: $renamedBotName,
                               onCancel: { renamingBotID = nil }) {
                    let name = trimmed(renamedBotName)
                    renamingBotID = nil
                    Task { await bots.rename(botID: bot.id, name: name) }
                }
            }
            .popover(isPresented: Binding(get: { creatingGroupForBotID == bot.id },
                                          set: { if !$0, creatingGroupForBotID == bot.id { creatingGroupForBotID = nil } }), arrowEdge: .trailing) {
                BotNamePopover(title: "New group", placeholder: "Group name", actionTitle: "Create", name: $newGroupName,
                               onCancel: { creatingGroupForBotID = nil }) {
                    let name = trimmed(newGroupName)
                    creatingGroupForBotID = nil
                    Task { await bots.createGroup(name: name, adding: bot.id) }
                }
            }
            .confirmationDialog("Delete \(bot.name)?", isPresented: Binding(
                get: { deletingBot?.id == bot.id }, set: { if !$0 { deletingBot = nil } }
            ), titleVisibility: .visible) {
                Button("Delete bot", role: .destructive) {
                    deletingBot = nil
                    Task { await bots.delete(botID: bot.id) }
                }
                Button("Cancel", role: .cancel) { deletingBot = nil }
            } message: {
                Text("You can restore it from Settings → Bots.")
            }
            if expanded { threadRows(bot) }
        }
        .padding(.leading, row.isTeamMember ? 8 : 0))
    }

    @ViewBuilder private func threadRows(_ bot: PiBotSummary) -> some View {
        let threads = bots.threads(for: bot.id)
        VStack(alignment: .leading, spacing: 1) {
            if threads.isEmpty {
                Text(bots.threadsByBot[bot.id] == nil ? "Loading threads…" : "No threads yet")
                    .font(.system(size: 11))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            ForEach(threads) { thread in
                let target = BotTarget(machineID: machineID, botID: bot.id, conversationID: thread.conversationId)
                RailRow(
                    icon: .messageSquare,
                    title: thread.label,
                    hoverID: "bot-thread:\(bot.id):\(thread.conversationId)",
                    showsPin: thread.isPinned,
                    selected: isWorkspaceDestination && selectedTarget?.botID == bot.id && selectedTarget?.conversationID == thread.conversationId,
                    isRunningConversation: bots.isRunning(target),
                    isUnread: bots.isUnread(target),
                    pinMenuTitle: thread.isPinned ? "Unpin thread" : "Pin thread",
                    onTogglePin: {
                        Task { await bots.setPinned(botID: bot.id, conversationID: thread.conversationId, pinned: !thread.isPinned) }
                    }
                ) {
                    onSelect(target)
                }
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 24)
    }

    @ViewBuilder private func botMenu(_ bot: PiBotSummary) -> some View {
        Button("Rename") {
            renamedBotName = bot.name
            renamingBotID = bot.id
        }
        Button("Move up") { Task { await bots.moveBot(id: bot.id, by: -1) } }
            .disabled(layout.order(moving: bot.id, by: -1) == nil)
        Button("Move down") { Task { await bots.moveBot(id: bot.id, by: 1) } }
            .disabled(layout.order(moving: bot.id, by: 1) == nil)
        Divider()
        teamMenu(bot)
        // A team member is in its manager's group and moves only with it.
        if bot.managerId == nil { moveToGroupMenu(bot) }
        Divider()
        Button("Delete…", role: .destructive) { deletingBot = bot }
    }

    /// Teams are one level deep: a manager or the orchestrator joins no team, so they have no
    /// Move to team; only a bot that is not on a team can have one.
    @ViewBuilder private func teamMenu(_ bot: PiBotSummary) -> some View {
        let leads = bot.teamLeads(in: bots.bots)
        if !leads.isEmpty {
            Menu("Move to team") {
                ForEach(leads) { lead in
                    Button(lead.name) { Task { await bots.moveToTeam(botID: bot.id, managerID: lead.id) } }
                        .disabled(bot.managerId == lead.id)
                }
                if bot.managerId != nil {
                    Divider()
                    Button("Remove from team") { Task { await bots.moveToTeam(botID: bot.id, managerID: nil) } }
                }
            }
        }
    }

    @ViewBuilder private func moveToGroupMenu(_ bot: PiBotSummary) -> some View {
        Menu("Move to group") {
            ForEach(bots.groups.sorted { ($0.position, $0.id) < ($1.position, $1.id) }) { group in
                Button(group.name) { Task { await bots.setGroup(botID: bot.id, groupID: group.id) } }
                    .disabled(bot.groupId == group.id)
            }
            if !bots.groups.isEmpty { Divider() }
            Button("New group…") {
                newGroupName = ""
                creatingGroupForBotID = bot.id
            }
            if bot.groupId != nil {
                Divider()
                Button("Remove from group") { Task { await bots.setGroup(botID: bot.id, groupID: nil) } }
            }
        }
    }

    private func statusLabel(_ bot: PiBotSummary) -> String? {
        switch bot.modelStatus?.kind {
        // Not "Paused": that word is the Forum's, for when the user pauses it.
        case .paused: "Out of usage"
        case .fallback: "Fallback"
        case .returned, nil: nil
        }
    }

    private func toggleThreads(_ botID: String) {
        let opening = !expandedThreads.contains(botID)
        setExpanded(botID, opening)
        if opening { Task { await bots.loadThreads(botID: botID) } }
    }

    private func setExpanded(_ botID: String, _ expanded: Bool) {
        var values = expandedThreads
        if expanded { values.insert(botID) } else { values.remove(botID) }
        expandedThreadsRaw = BotThreadDisclosure.encode(values)
    }

    private func loadExpandedThreads() async {
        guard bots.isConnected else { return }
        let present = Set(bots.bots.map(\.id))
        for botID in expandedThreads.intersection(present) where bots.threadsByBot[botID] == nil {
            await bots.loadThreads(botID: botID)
        }
    }

    private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private struct BotNamePopover: View {
    let title: String
    let placeholder: String
    let actionTitle: String
    @Binding var name: String
    let onCancel: () -> Void
    let onCommit: () -> Void
    @FocusState private var focused: Bool

    private var canCommit: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 14, weight: .semibold))
            TextField(placeholder, text: $name)
                .focused($focused)
                .quietTextInput()
                .onSubmit { if canCommit { onCommit() } }
                .onChange(of: name) { _, value in if value.count > 80 { name = String(value.prefix(80)) } }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(actionTitle, action: onCommit).keyboardShortcut(.defaultAction).disabled(!canCommit)
            }
        }
        .padding(16)
        .frame(width: 280)
        .task { focused = true }
    }
}
