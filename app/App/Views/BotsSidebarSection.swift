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

/// The bots on the bots' host, which the Bots row opens where a folder's
/// contents open.
struct SidebarBotsPage: View {
    let side: SidebarSide
    @Bindable var bots: BotsStore
    let selectedTarget: BotTarget?
    let isWorkspaceDestination: Bool
    @Binding var disclosureRaw: String
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let actions: SidebarActions

    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()

    var body: some View {
        VStack(spacing: 0) {
            SidebarPageHeader(side: side, onCollapse: onCollapse, onBack: onBack) {
                SidebarPageTitle(title: "Channels", subtitle: subtitle)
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
            RailRow(icon: .plus, title: "Set up channels", hoverID: "bots:setup", action: actions.onOpenBotSettings)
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
                Button("Channel settings…", action: onOpenSettings)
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
        ForEach(layout.ungrouped) { row in botItem(row) }
        // Groups come last: no space between groups, and 8 points between them and the rows above.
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
                    .frame(maxWidth: .infinity, minHeight: WovenMetrics.rowHeight, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var statusText: String? {
        switch bots.state {
        case .ready: bots.isConnected ? nil : "Connecting to your channels…"
        case .starting: "Starting channels…"
        case .off: "Channels are off"
        case .unreachable: "\(bots.displayName) is unavailable"
        case .failed: "Channels could not start"
        case .transferring: "Moving channels…"
        }
    }

    private var newBotRow: some View {
        RailRow(icon: .plus, title: "New channel", hoverID: "bots:new") {
            newBotName = ""
            creatingBot = true
        }
        .disabled(!bots.isConnected)
        .popover(isPresented: $creatingBot, arrowEdge: .trailing) {
            BotNamePopover(title: "New channel", placeholder: "Channel name", actionTitle: "Create", name: $newBotName,
                           onCancel: { creatingBot = false }) {
                let name = trimmed(newBotName)
                creatingBot = false
                Task {
                    if let bot = await bots.createBot(name: name) { onSelect(BotTarget(machineID: machineID, botID: bot.id)) }
                }
            }
        }
    }

    /// A group moves as its heading and its bots together.
    private func groupSection(_ item: PiBotSidebarLayout.Group) -> some View {
        let key = "bots:group:" + item.group.id
        let expanded = AgentDisclosureStore.isExpanded(key, in: disclosureRaw)
        return VStack(alignment: .leading, spacing: 0) {
            groupHeading(item, key: key, expanded: expanded)
            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(item.rows) { row in botItem(row) }
                    if item.rows.isEmpty {
                        Text("No channels in this group")
                            .font(.system(size: 11))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                }
            }
        }
        .dragContainer(.botGroup(item.group.id), target: groupTarget(item.group))
    }

    @ViewBuilder private func groupHeading(_ item: PiBotSidebarLayout.Group, key: String, expanded: Bool) -> some View {
        DisclosureHeading(title: item.group.name, expanded: expanded) {
            AgentDisclosureStore.toggle(key, in: &disclosureRaw)
        }
        .dragHandle(.botGroup(item.group.id))
        .dropTarget(groupHeadingTarget(item.group))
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
            Text("Its channels stay and move back to the main list.")
        }
    }

    /// Another group reorders around this one.
    private func groupTarget(_ group: PiBotGroup) -> DropTarget {
        DropTarget { dropped in
            if case .botGroup(let id) = dropped, id != group.id { .reorder } else { nil }
        } resolve: { dropped, placement in
            guard case .botGroup(let id) = dropped, bots.canMoveGroup(id: id, to: group.id, placement) else { return nil }
            return { bots.moveGroup(id: id, to: group.id, placement); return nil }
        }
    }

    /// A bot that can change group, as Move to group allows, moves into it.
    private func groupHeadingTarget(_ group: PiBotGroup) -> DropTarget {
        func movable(_ dropped: MovableItem) -> String? {
            guard case .bot(let id) = dropped, let bot = bots.bots.first(where: { $0.id == id }),
                  bot.groupId != group.id else { return nil }
            return id
        }
        return DropTarget { dropped in movable(dropped) == nil ? nil : .into } resolve: { dropped, _ in
            guard let id = movable(dropped) else { return nil }
            return { bots.setGroup(botID: id, groupID: group.id); return nil }
        }
    }

    /// Another bot reorders around it, moving to its list first when it can.
    private func botTarget(_ target: PiBotSummary) -> DropTarget {
        func reorders(_ id: String, _ placement: DropPlacement) -> Bool {
            layout.order(moving: id, to: target.id, placement) != nil || layout.dropGroup(moving: id, beside: target.id) != nil
        }
        return DropTarget { dropped in
            guard case .bot(let id) = dropped, id != target.id, reorders(id, .before) || reorders(id, .after) else { return nil }
            return .reorder
        } resolve: { dropped, placement in
            guard case .bot(let id) = dropped, reorders(id, placement) else { return nil }
            return { bots.moveBot(id: id, to: target.id, placement); return nil }
        }
    }

    private func botItem(_ row: PiBotSidebarLayout.Row) -> some View {
        botRow(row).dragContainer(.bot(row.id), target: botTarget(row.bot))
    }

    @ViewBuilder private func groupMenu(_ group: PiBotGroup) -> some View {
        Button("Rename group") {
            renamedGroupName = group.name
            renamingGroupID = group.id
        }
        Button("Move up") { bots.moveGroup(id: group.id, by: -1) }
        Button("Move down") { bots.moveGroup(id: group.id, by: 1) }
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
        return AnyView(VStack(alignment: .leading, spacing: 0) {
            BotListRow(
                icon: .bot,
                name: bot.name,
                hoverID: "bot:" + bot.id,
                lastMessage: bots.lastMessage(botID: bot.id, includingThreads: !expanded),
                status: statusLabel(bot),
                selected: onMain,
                isRunning: running,
                isUnread: unread,
                threadsExpanded: expanded,
                onToggleThreads: { toggleThreads(bot.id) }
            ) {
                onSelect(main)
            }
            .contextMenu { botMenu(bot) }
            .dragHandle(.bot(bot.id))
            .popover(isPresented: Binding(get: { renamingBotID == bot.id },
                                          set: { if !$0, renamingBotID == bot.id { renamingBotID = nil } }), arrowEdge: .trailing) {
                BotNamePopover(title: "Rename channel", placeholder: "Channel name", actionTitle: "Rename", name: $renamedBotName,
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
                Button("Delete channel", role: .destructive) {
                    deletingBot = nil
                    Task { await bots.delete(botID: bot.id) }
                }
                Button("Cancel", role: .cancel) { deletingBot = nil }
            } message: {
                Text("You can restore it from Settings → Channels.")
            }
            if expanded { threadRows(bot) }
        })
    }

    @ViewBuilder private func threadRows(_ bot: PiBotSummary) -> some View {
        let threads = bots.threads(for: bot.id)
        VStack(alignment: .leading, spacing: 0) {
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
    }

    @ViewBuilder private func botMenu(_ bot: PiBotSummary) -> some View {
        Button("Rename") {
            renamedBotName = bot.name
            renamingBotID = bot.id
        }
        Button("Move up") { bots.moveBot(id: bot.id, by: -1) }
            .disabled(layout.order(moving: bot.id, by: -1) == nil)
        Button("Move down") { bots.moveBot(id: bot.id, by: 1) }
            .disabled(layout.order(moving: bot.id, by: 1) == nil)
        Divider()
        moveToGroupMenu(bot)
        Divider()
        Button("Delete…", role: .destructive) { deletingBot = bot }
    }

    @ViewBuilder private func moveToGroupMenu(_ bot: PiBotSummary) -> some View {
        Menu("Move to group") {
            ForEach(bots.groups.sorted { ($0.position, $0.id) < ($1.position, $1.id) }) { group in
                Button(group.name) { bots.setGroup(botID: bot.id, groupID: group.id) }
                    .disabled(bot.groupId == group.id)
            }
            if !bots.groups.isEmpty { Divider() }
            Button("New group…") {
                newGroupName = ""
                creatingGroupForBotID = bot.id
            }
            if bot.groupId != nil {
                Divider()
                Button("Remove from group") { bots.setGroup(botID: bot.id, groupID: nil) }
            }
        }
    }

    private func statusLabel(_ bot: PiBotSummary) -> String? {
        switch bot.modelStatus?.kind {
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

/// A bot's row, the size of a chat's: its icon and name, then the last
/// message under them, with a chevron on the right for its threads.
private struct BotListRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    let icon: LucideGlyph
    let name: String
    let hoverID: String
    let lastMessage: BotsStore.LastMessage?
    /// A word on the name's line, before the time.
    let status: String?
    let selected: Bool
    let isRunning: Bool
    let isUnread: Bool
    let threadsExpanded: Bool
    let onToggleThreads: () -> Void
    let action: () -> Void

    private static let chevronWidth: CGFloat = 24

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(RailButtonStyle())
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(name)
            .accessibilityValue([isUnread ? "Unread" : nil, status, lastMessage.map { "Last message \($0.text)" }, lastMessage?.at.map { shortTime($0) }]
                .compactMap { $0 }.joined(separator: ". "))
            .overlay(alignment: .trailing) { chevron }
            .scrollAwareHover($hovered, token: hoverID)
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                LucideIcon(glyph: icon, size: 13)
                    .frame(width: 15, height: 15)
                Text(name)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if isUnread { UnreadDot() }
                if let status {
                    Text(status)
                        .font(.system(size: 10))
                        .lineLimit(1)
                        .fixedSize()
                }
                if let at = lastMessage?.at {
                    Text(shortTime(at))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            if let lastMessage {
                Text(lastMessage.text)
                    .font(.system(size: 11.5))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(WovenPalette.foreground)
        .padding(.trailing, Self.chevronWidth - 4)
        .conversationRowFrame(
            selected: selected,
            hovered: hovered,
            activity: ConversationActivityPresentation.resolve(isRunning: isRunning, reduceMotion: reduceMotion)
        )
    }

    private var chevron: some View {
        Button(action: onToggleThreads) {
            LucideIcon(glyph: .chevronDown, size: 12)
                .rotationEffect(.degrees(threadsExpanded ? 0 : -90))
                .frame(width: Self.chevronWidth, height: WovenMetrics.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        .padding(.trailing, 4)
        .help(threadsExpanded ? "Hide threads" : "Show threads")
        .accessibilityLabel(threadsExpanded ? "Hide \(name) threads" : "Show \(name) threads")
    }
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
