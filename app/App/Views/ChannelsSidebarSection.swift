import SwiftUI

/// Thread dropdowns start closed. Everything else in the sidebar starts open and
/// stores collapsed keys, so these keep their own store of opened channels.
enum ChannelThreadDisclosure {
    static let storageKey = "wovenmatter.sidebar.expanded-channel-threads"

    static func decode(_ raw: String) -> Set<String> {
        guard let data = raw.data(using: .utf8), let values = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(values)
    }

    static func encode(_ values: Set<String>) -> String {
        guard let data = try? JSONEncoder().encode(values.sorted()), let raw = String(data: data, encoding: .utf8) else { return "[]" }
        return raw
    }
}

/// The channels on every machine, which the Channels row opens where a folder's
/// contents open.
struct SidebarChannelsPage: View {
    let side: SidebarSide
    @Bindable var channels: ChannelsStore
    let selectedTarget: ChannelTarget?
    let isWorkspaceDestination: Bool
    @Binding var disclosureRaw: String
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let actions: SidebarActions

    @State private var query = ""
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()

    var body: some View {
        VStack(spacing: 0) {
            SidebarPageHeader(side: side, onCollapse: onCollapse, onBack: onBack) {
                SidebarPageTitle(title: "Channels", subtitle: subtitle)
                    .modifier(ChannelsMenu(channels: channels, onOpenSettings: actions.onOpenChannelSettings))
            }
            WovenSearchField(text: $query, prompt: "Search channels")
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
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

    private var list: some View {
        ChannelsSidebarSection(
            channels: channels,
            search: channels.search(query),
            selectedTarget: selectedTarget,
            isWorkspaceDestination: isWorkspaceDestination,
            disclosureRaw: $disclosureRaw,
            onSelect: actions.onSelectChannel,
            onThreadAction: actions.onThreadAction,
            onOpenSettings: actions.onOpenChannelSettings)
    }

    private var subtitle: String {
        // Until the channels load, a count of none would be wrong.
        let count = channels.channels.count
        guard count > 0 || channels.hasLoadedChannels else { return " " }
        return "\(count) \(count == 1 ? "channel" : "channels")"
    }
}

/// The Channels row's and the Channels page title's right-click menu.
struct ChannelsMenu: ViewModifier {
    @Bindable var channels: ChannelsStore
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
                Button("Channel settings…", action: onOpenSettings)
            }
            .popover(isPresented: $creatingGroup, arrowEdge: .trailing) {
                ChannelNamePopover(title: "New group", placeholder: "Group name", actionTitle: "Create", name: $newGroupName,
                               onCancel: { creatingGroup = false }) {
                    let name = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                    creatingGroup = false
                    Task { await channels.createGroup(name: name) }
                }
            }
            .holdsHoverCards(while: creatingGroup)
    }
}

/// What a thread's menu asks the window to do.
struct ChannelThreadAction: Identifiable {
    enum Kind { case rename, delete }
    let kind: Kind
    let target: ChannelTarget
    let title: String
    let id = UUID()
}

/// A thread's Rename, Export messages and Delete… in its row's menu. A thread has no Trash,
/// so Delete asks first. While the channel's machine is away only the export works, from the copy here.
struct ChannelThreadMenuButtons: View {
    let channels: ChannelsStore
    let target: ChannelTarget
    let title: String
    let onAction: (ChannelThreadAction) -> Void

    var body: some View {
        let isLive = channels.isLive(target.channelID)
        let isRunning = channels.isRunning(target)
        Button("Rename") { onAction(ChannelThreadAction(kind: .rename, target: target, title: title)) }
            .disabled(!isLive)
        Button("Export messages") { ConversationExport.saveMessages(of: target, in: channels) }
            .disabled(channels.isDeleted(target))
        Divider()
        Button("Delete…", role: .destructive) { onAction(ChannelThreadAction(kind: .delete, target: target, title: title)) }
            .disabled(!isLive || isRunning)
            .help(isRunning ? "Stop this thread before deleting it." : "Delete this thread")
    }
}

/// A thread's menu, on its row in the list and in Recents.
struct ChannelThreadRowMenu: ViewModifier {
    let channels: ChannelsStore
    let target: ChannelTarget
    let title: String
    let isPinned: Bool
    let onAction: (ChannelThreadAction) -> Void

    func body(content: Content) -> some View {
        if let thread = target.conversationID {
            content
                .contextMenu {
                    Button(isPinned ? "Unpin thread" : "Pin thread") {
                        Task { await channels.setPinned(channelID: target.channelID, conversationID: thread, pinned: !isPinned) }
                    }
                    ChannelThreadMenuButtons(channels: channels, target: target, title: title, onAction: onAction)
                }
                .id(RowMenuIdentity(id: "\(target.channelID):\(thread)", title: title, isPinned: isPinned,
                                    actionsRestricted: channels.isRunning(target), isReadOnly: !channels.isLive(target.channelID)))
        }
    }
}

/// The window's rename sheet and delete question for the thread whose menu asked.
struct ChannelThreadPrompts: ViewModifier {
    let channels: ChannelsStore
    @Binding var action: ChannelThreadAction?
    let onError: (String) -> Void

    private func shows(_ kind: ChannelThreadAction.Kind) -> Binding<ChannelThreadAction?> {
        Binding(get: { action?.kind == kind ? action : nil }, set: { if $0 == nil, action?.kind == kind { action = nil } })
    }

    func body(content: Content) -> some View {
        let deleting = shows(.delete)
        content
            .holdsHoverCards(while: action != nil)
            .sheet(item: shows(.rename)) { thread in
                RenameSheet(heading: "Rename thread", placeholder: "Thread name", initialTitle: thread.title) { title in
                    try await channels.renameThread(thread.target, title: title)
                }
            }
            .confirmationDialog("Delete \(deleting.wrappedValue?.title ?? "thread")?", isPresented: Binding(
                get: { deleting.wrappedValue != nil }, set: { if !$0 { deleting.wrappedValue = nil } }
            ), titleVisibility: .visible, presenting: deleting.wrappedValue) { thread in
                Button("Delete thread", role: .destructive) {
                    Task {
                        do { try await channels.deleteThread(thread.target) } catch { onError(error.localizedDescription) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Its messages are deleted from every device. This can't be undone.")
            }
    }
}

struct ChannelsSidebarSection: View {
    @Bindable var channels: ChannelsStore
    /// What the page's search found; nil while there is none.
    let search: ChannelSearchResults?
    let selectedTarget: ChannelTarget?
    let isWorkspaceDestination: Bool
    @Binding var disclosureRaw: String
    let onSelect: (ChannelTarget) -> Void
    let onThreadAction: (ChannelThreadAction) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.workspaceApplicationModel) private var appModel
    @AppStorage(ChannelThreadDisclosure.storageKey) private var expandedThreadsRaw = "[]"
    @State private var creatingChannel = false
    @State private var renamingGroupID: String?
    @State private var renamedGroupName = ""
    @State private var deletingGroup: ChannelGroup?
    /// The row whose hover card shows, by its details' id.
    @State private var presentedCardID: String?

    /// A popover or question of the list is open, besides those of a channel's menu (`ChannelRowMenu`).
    private var isAsking: Bool {
        creatingChannel || renamingGroupID != nil || deletingGroup != nil
    }

    private var layout: ChannelSidebarLayout { channels.layout }
    /// The rows that show: every one, or those the search found.
    private var shown: ChannelSidebarLayout { search?.layout ?? layout }
    private var expandedThreads: Set<String> { ChannelThreadDisclosure.decode(expandedThreadsRaw) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .holdsHoverCards(while: isAsking)
        .task(id: selectedTarget) {
            // A thread opened from chat must be visible in the sidebar.
            guard let target = selectedTarget, let thread = target.conversationID else { return }
            setExpanded(target.channelID, true)
            // One the search found may be in a channel whose threads were never read.
            if !channels.threads(for: target.channelID).contains(where: { $0.conversationId == thread }) {
                await channels.loadThreads(channelID: target.channelID)
            }
        }
        .task(id: channels.channels.filter { channels.isLive($0.id) }.map(\.id)) { await loadExpandedThreads() }
    }

    @ViewBuilder private var content: some View {
        if search == nil { newChannelRow }
        statusRow
        if search?.isEmpty == true { EmptyListRow(text: "No channels match") }
        ForEach(shown.ungrouped) { row in channelItem(row) }
        // Groups come last: no space between groups, and 8 points between them and the rows above.
        if !shown.groups.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown.groups) { group in groupSection(group) }
            }
            .padding(.top, 8)
        }
    }

    @ViewBuilder private var statusRow: some View {
        ForEach(statusTexts, id: \.self) { text in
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

    /// What keeps a machine's channels from running, once for each different reason.
    private var statusTexts: [String] {
        var texts: [String] = []
        for machine in channels.channelMachines {
            let text: String? = switch channels.state(of: machine) {
            case .ready: nil
            case .starting: "Starting channels…"
            case .off: "Channels are off"
            case .unreachable: "\(channels.displayName(of: machine)) is unavailable"
            case .failed: "Channels could not start"
            }
            if let text, !texts.contains(text) { texts.append(text) }
        }
        return texts
    }

    private var newChannelRow: some View {
        RailRow(icon: .plus, title: "New channel", hoverID: "channels:new") { creatingChannel = true }
            .disabled(channels.newChannelMachines.isEmpty)
            .popover(isPresented: $creatingChannel, arrowEdge: .trailing) {
                NewChannelPrompt(channels: channels, onClose: { creatingChannel = false }, onCreate: onSelect)
            }
    }

    /// A group moves as its heading and its channels together.
    private func groupSection(_ item: ChannelSidebarLayout.Group) -> some View {
        let key = AgentDisclosureKey.channelGroupPrefix + item.group.id
        // A search shows what it found in a folded group and leaves the group as the person left it.
        let expanded = search != nil || AgentDisclosureStore.isExpanded(key, in: disclosureRaw)
        return VStack(alignment: .leading, spacing: 0) {
            groupHeading(item, key: key, expanded: expanded)
            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(item.rows) { row in channelItem(row) }
                    if item.rows.isEmpty {
                        Text("No channels in this group")
                            .font(.system(size: 11))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                }
            }
        }
        .dragContainer(.channelGroup(item.group.id), target: groupTarget(item.group))
    }

    @ViewBuilder private func groupHeading(_ item: ChannelSidebarLayout.Group, key: String, expanded: Bool) -> some View {
        DisclosureHeading(title: item.group.name, expanded: search == nil ? expanded : nil) {
            if search == nil { AgentDisclosureStore.toggle(key, in: &disclosureRaw) }
        }
        .dragHandle(.channelGroup(item.group.id))
        .dropTarget(groupHeadingTarget(item.group))
        .contextMenu { groupMenu(item.group) }
        .popover(isPresented: Binding(get: { renamingGroupID == item.group.id },
                                      set: { if !$0, renamingGroupID == item.group.id { renamingGroupID = nil } }), arrowEdge: .trailing) {
            ChannelNamePopover(title: "Rename group", placeholder: "Group name", actionTitle: "Rename", name: $renamedGroupName,
                           onCancel: { renamingGroupID = nil }) {
                let name = trimmed(renamedGroupName)
                renamingGroupID = nil
                Task { await channels.renameGroup(id: item.group.id, name: name) }
            }
        }
        .confirmationDialog("Remove the \(item.group.name) group?", isPresented: Binding(
            get: { deletingGroup?.id == item.group.id }, set: { if !$0 { deletingGroup = nil } }
        ), titleVisibility: .visible) {
            Button("Remove group", role: .destructive) {
                deletingGroup = nil
                Task { await channels.deleteGroup(id: item.group.id) }
            }
            Button("Cancel", role: .cancel) { deletingGroup = nil }
        } message: {
            Text("Its channels stay and move back to the main list.")
        }
    }

    /// Another group reorders around this one.
    private func groupTarget(_ group: ChannelGroup) -> DropTarget {
        DropTarget { dropped in
            if case .channelGroup(let id) = dropped, id != group.id { .reorder } else { nil }
        } resolve: { dropped, placement in
            guard case .channelGroup(let id) = dropped, shown.movesGroup(id, beside: group.id, placement) else { return nil }
            return { channels.moveGroup(id: id, to: group.id, placement); return nil }
        }
    }

    /// A channel that can change group, as Move to group allows, moves into it.
    private func groupHeadingTarget(_ group: ChannelGroup) -> DropTarget {
        func movable(_ dropped: MovableItem) -> String? {
            guard case .channel(let id) = dropped, let channel = channels.channels.first(where: { $0.id == id }),
                  channel.groupId != group.id else { return nil }
            return id
        }
        return DropTarget { dropped in movable(dropped) == nil ? nil : .into } resolve: { dropped, _ in
            guard let id = movable(dropped) else { return nil }
            return { channels.setGroup(channelID: id, groupID: group.id); return nil }
        }
    }

    /// Another channel reorders around it, moving to its list first when it can.
    private func channelTarget(_ target: ChannelSummary) -> DropTarget {
        func moves(_ id: String, _ placement: DropPlacement) -> Bool { shown.moves(id, beside: target.id, placement) }
        return DropTarget { dropped in
            guard case .channel(let id) = dropped, id != target.id, moves(id, .before) || moves(id, .after) else { return nil }
            return .reorder
        } resolve: { dropped, placement in
            guard case .channel(let id) = dropped, moves(id, placement) else { return nil }
            return { channels.moveChannel(id: id, to: target.id, placement); return nil }
        }
    }

    private func channelItem(_ row: ChannelSidebarLayout.Row) -> some View {
        channelRow(row).dragContainer(.channel(row.id), target: channelTarget(row.channel))
    }

    @ViewBuilder private func groupMenu(_ group: ChannelGroup) -> some View {
        Button("Rename group") {
            renamedGroupName = group.name
            renamingGroupID = group.id
        }
        Button("Move up") { move(group, by: -1) }
        Button("Move down") { move(group, by: 1) }
        Divider()
        Button("Remove group…", role: .destructive) { deletingGroup = group }
    }

    /// One place up (-1) or down (1), while searching among the rows that show.
    private func move(_ group: ChannelGroup, by offset: Int) {
        guard let search else { return channels.moveGroup(id: group.id, by: offset) }
        if let edit = search.layout.stepGroup(group.id, by: offset) { channels.change(edit) }
    }

    private func channelRow(_ row: ChannelSidebarLayout.Row) -> AnyView {
        let channel = row.channel
        // A search shows the threads it found in place of the channel's own list.
        let expanded = search == nil && expandedThreads.contains(channel.id)
        let onMain = isWorkspaceDestination && selectedTarget?.channelID == channel.id && selectedTarget?.conversationID == nil
        let main = ChannelTarget(machineID: channel.machineID, channelID: channel.id)
        let found = search?.threads[channel.id]
        // While its threads are hidden, or some are in a search, the channel's row also shows theirs.
        let running = channels.isRunning(main) || (!expanded && channels.isAnyThreadRunning(channelID: channel.id, besides: found ?? []))
        let waiting = channels.isWaiting(main) || (!expanded && channels.isAnyThreadWaiting(channelID: channel.id, besides: found ?? []))
        let unread = channels.isUnread(main) || (!expanded && channels.isAnyThreadUnread(channelID: channel.id, besides: found ?? []))
        return AnyView(VStack(alignment: .leading, spacing: 0) {
            ChannelListRow(
                icon: ChannelIcon.glyph(channels.icon(of: channel.id)),
                name: channel.name,
                hoverID: "channel:" + channel.id,
                lastMessage: channels.lastMessage(channelID: channel.id, includingThreads: search == nil && !expanded),
                status: statusLabel(channel),
                selected: onMain,
                isRunning: running,
                isUnread: unread,
                hasTimer: appModel?.hasActiveTimer(channelID: channel.id, includingThreads: !expanded, besides: found ?? []) == true,
                isWaiting: waiting,
                threadsExpanded: search == nil ? expanded : nil,
                onToggleThreads: { toggleThreads(channel.id) },
                details: ChannelHoverDetails(target: main, title: channel.name, includesThreads: search == nil && !expanded,
                                              timersBesides: expanded ? nil : found ?? []),
                presentedCardID: $presentedCardID
            ) {
                onSelect(main)
            }
            .modifier(ChannelRowMenu(channels: channels, channel: channel, search: search))
            .dragHandle(.channel(channel.id))
            if let found {
                threadRows(channel, found)
            } else if expanded {
                threadRows(channel, channels.threads(for: channel.id))
            }
        })
    }

    private func threadRows(_ channel: ChannelSummary, _ threads: [ChannelThread]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if threads.isEmpty {
                Text(channels.knownThreads(of: channel.id) == nil ? "Loading threads…" : "No threads yet")
                    .font(.system(size: 11))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            ForEach(threads) { thread in
                let target = ChannelTarget(machineID: channel.machineID, channelID: channel.id, conversationID: thread.conversationId)
                RailRow(
                    icon: .messageSquare,
                    title: thread.label,
                    hoverID: "channel-thread:\(channel.id):\(thread.conversationId)",
                    showsPin: thread.isPinned,
                    showsTimer: appModel?.hasActiveTimer(channelID: channel.id, conversationID: thread.conversationId) == true,
                    selected: isWorkspaceDestination && selectedTarget?.channelID == channel.id && selectedTarget?.conversationID == thread.conversationId,
                    isRunningConversation: channels.isRunning(target),
                    isUnread: channels.isUnread(target),
                    isWaiting: channels.isWaiting(target),
                    details: .channel(ChannelHoverDetails(target: target, title: thread.label)),
                    presentedDetailsID: $presentedCardID
                ) {
                    onSelect(target)
                }
                .modifier(ChannelThreadRowMenu(channels: channels, target: target, title: thread.label, isPinned: thread.isPinned,
                                               onAction: onThreadAction))
            }
        }
        .padding(.leading, 8)
    }
}

/// A channel's menu, on its row in the list and in Recents, with what its commands ask.
struct ChannelRowMenu: ViewModifier {
    @Bindable var channels: ChannelsStore
    let channel: ChannelSummary
    /// What the list's search found; nil while it shows every channel, and in Recents.
    var search: ChannelSearchResults? = nil

    @State private var renaming = false
    @State private var newName = ""
    @State private var choosingIcon = false
    @State private var creatingGroup = false
    @State private var newGroupName = ""
    @State private var deleting = false

    /// The rows it moves among.
    private var shown: ChannelSidebarLayout { search?.layout ?? channels.layout }

    func body(content: Content) -> some View {
        content
            .contextMenu { channelMenu(channel) }
            .holdsHoverCards(while: renaming || choosingIcon || creatingGroup || deleting)
            .popover(isPresented: $renaming, arrowEdge: .trailing) {
                ChannelNamePopover(title: "Rename channel", placeholder: "Channel name", actionTitle: "Rename", name: $newName,
                               onCancel: { renaming = false }) {
                    let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                    renaming = false
                    Task { await channels.rename(channelID: channel.id, name: name) }
                }
            }
            .popover(isPresented: $choosingIcon, arrowEdge: .trailing) {
                ChannelIconPicker(channelName: channel.name, selected: channels.icon(of: channel.id)) { name in
                    channels.setIcon(channelID: channel.id, name: ChannelIcon.stored(name))
                }
            }
            .popover(isPresented: $creatingGroup, arrowEdge: .trailing) {
                ChannelNamePopover(title: "New group", placeholder: "Group name", actionTitle: "Create", name: $newGroupName,
                               onCancel: { creatingGroup = false }) {
                    let name = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                    creatingGroup = false
                    Task { await channels.createGroup(name: name, adding: channel.id) }
                }
            }
            .confirmationDialog("Delete \(channel.name)?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Delete channel", role: .destructive) {
                    Task { await channels.delete(channelID: channel.id) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You can restore it from Settings → Channels.")
            }
    }

    @ViewBuilder private func channelMenu(_ channel: ChannelSummary) -> some View {
        Button("Rename") {
            newName = channel.name
            renaming = true
        }
        Button("Change icon") { choosingIcon = true }
        Button("Move up") { move(channel, by: -1) }
            .disabled(shown.order(moving: channel.id, by: -1) == nil)
        Button("Move down") { move(channel, by: 1) }
            .disabled(shown.order(moving: channel.id, by: 1) == nil)
        Divider()
        moveToGroupMenu(channel)
        moveToMachineMenu(channel)
        Divider()
        Button("Export messages") {
            ConversationExport.saveMessages(of: ChannelTarget(machineID: channel.machineID, channelID: channel.id), in: channels)
        }
        Divider()
        Button("Delete…", role: .destructive) { deleting = true }
    }

    /// One place up (-1) or down (1), while searching among the rows that show.
    private func move(_ channel: ChannelSummary, by offset: Int) {
        guard let search else { return channels.moveChannel(id: channel.id, by: offset) }
        if let edit = search.layout.step(channel.id, by: offset) { channels.change(edit) }
    }

    @ViewBuilder private func moveToGroupMenu(_ channel: ChannelSummary) -> some View {
        Menu("Move to group") {
            ForEach(channels.groups.sorted { ($0.position, $0.id) < ($1.position, $1.id) }) { group in
                Button(group.name) { channels.setGroup(channelID: channel.id, groupID: group.id) }
                    .disabled(channel.groupId == group.id)
            }
            if !channels.groups.isEmpty { Divider() }
            Button("New group…") {
                newGroupName = ""
                creatingGroup = true
            }
            if channel.groupId != nil {
                Divider()
                Button("Remove from group") { channels.setGroup(channelID: channel.id, groupID: nil) }
            }
        }
    }

    /// Other machines the channel can move to.
    @ViewBuilder private func moveToMachineMenu(_ channel: ChannelSummary) -> some View {
        let others = channels.machineChoices.filter { $0.id != channel.machineID }
        if !others.isEmpty {
            Menu("Move to") {
                ForEach(others) { machine in
                    Button(channels.displayName(of: machine.id)) { Task { await channels.move(channelID: channel.id, to: machine.id) } }
                        .disabled(!machine.isOnline)
                }
            }
            .disabled(isMoving(channel) || !channels.isLive(channel.id))
        }
    }

    private func isMoving(_ channel: ChannelSummary) -> Bool { channel.moving || channels.moving(channel.id) != nil }
}

extension ChannelsSidebarSection {
    private func statusLabel(_ channel: ChannelSummary) -> String? {
        if let move = channels.moving(channel.id) {
            if let sent = move.bytesSent, let total = move.bytesTotal, total > 0 {
                return "Moving \(Int(Double(sent) / Double(total) * 100))%"
            }
            return "Moving…"
        }
        if channel.moving { return "Moving…" }
        switch channel.modelStatus?.kind {
        case .paused: return "Out of usage"
        case .fallback: return "Fallback"
        case .returned, nil: return nil
        }
    }

    private func toggleThreads(_ channelID: String) {
        let opening = !expandedThreads.contains(channelID)
        setExpanded(channelID, opening)
        if opening { Task { await channels.loadThreads(channelID: channelID) } }
    }

    private func setExpanded(_ channelID: String, _ expanded: Bool) {
        var values = expandedThreads
        if expanded { values.insert(channelID) } else { values.remove(channelID) }
        expandedThreadsRaw = ChannelThreadDisclosure.encode(values)
    }

    private func loadExpandedThreads() async {
        let present = Set(channels.channels.filter { channels.isLive($0.id) }.map(\.id))
        for channelID in expandedThreads.intersection(present) where !channels.hasAskedForThreads(of: channelID) {
            await channels.loadThreads(channelID: channelID)
        }
    }

    private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// A channel's row, the size of a chat's: its icon and name, then the last
/// message under them, with a chevron on the right for its threads.
private struct ChannelListRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var overChevron = false
    @State private var opened = false
    let icon: LucideGlyph
    let name: String
    let hoverID: String
    let lastMessage: ChannelsStore.LastMessage?
    /// A word on the name's line, before the time.
    let status: String?
    let selected: Bool
    let isRunning: Bool
    let isUnread: Bool
    let hasTimer: Bool
    let isWaiting: Bool
    /// Nil while a search shows only the threads it found: there is no chevron.
    let threadsExpanded: Bool?
    let onToggleThreads: () -> Void
    let details: ChannelHoverDetails
    @Binding var presentedCardID: String?
    let action: () -> Void

    private static let chevronWidth: CGFloat = 24

    var body: some View {
        Button {
            // As on a chat's row, the card waits for the pointer to come back.
            opened = hovered
            action()
        } label: { label }
            .buttonStyle(RailButtonStyle())
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(name)
            .accessibilityValue([isWaiting ? "Needs approval" : nil, isUnread ? "Unread" : nil, hasTimer ? "Active timer" : nil, status, lastMessage.map { "Last message \($0.text)" }, lastMessage?.at.map { shortTime($0) }]
                .compactMap { $0 }.joined(separator: ". "))
            .overlay(alignment: .trailing) {
                if let threadsExpanded { chevron(threadsExpanded) }
            }
            .scrollAwareHover($hovered, token: hoverID)
            .onChange(of: hovered) { _, hovered in if !hovered { opened = false } }
            .modifier(ChannelHoverPreview(details: details, resting: hovered && !overChevron && !opened, isPresented: Binding(
                get: { presentedCardID == details.id },
                set: { shows in
                    if shows { presentedCardID = details.id } else if presentedCardID == details.id { presentedCardID = nil }
                })))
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
                if hasTimer { ActiveTimerIcon() }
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
            if lastMessage != nil || isWaiting {
                HStack(spacing: 6) {
                    if let lastMessage {
                        Text(lastMessage.text)
                            .font(.system(size: 11.5))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if isWaiting { WaitingLabel().fixedSize() }
                }
            }
        }
        .foregroundStyle(WovenPalette.foreground)
        .padding(.trailing, threadsExpanded == nil ? 0 : Self.chevronWidth - 4)
        .conversationRowFrame(
            selected: selected,
            hovered: hovered,
            activity: ConversationActivityPresentation.resolve(isRunning: isRunning, reduceMotion: reduceMotion)
        )
    }

    private func chevron(_ threadsExpanded: Bool) -> some View {
        Button(action: onToggleThreads) {
            LucideIcon(glyph: .chevronDown, size: 12)
                .rotationEffect(.degrees(threadsExpanded ? 0 : -90))
                .frame(width: Self.chevronWidth, height: WovenMetrics.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        .onHover { overChevron = $0 }
        .onDisappear { overChevron = false }
        .padding(.trailing, 4)
        .help(threadsExpanded ? "Hide threads" : "Show threads")
        .accessibilityLabel(threadsExpanded ? "Hide \(name) threads" : "Show \(name) threads")
    }
}

/// Asks a new channel's name and which online machine it runs on, then makes it: what New
/// channel in the list and File > New Channel open.
struct NewChannelPrompt: View {
    let channels: ChannelsStore
    let onClose: () -> Void
    /// Opens the channel once it is made.
    let onCreate: (ChannelTarget) -> Void
    @State private var name = ""
    @State private var machineID: String

    init(channels: ChannelsStore, onClose: @escaping () -> Void, onCreate: @escaping (ChannelTarget) -> Void) {
        self.channels = channels
        self.onClose = onClose
        self.onCreate = onCreate
        // This Mac first.
        _machineID = State(initialValue: channels.newChannelMachines.first?.id ?? "")
    }

    var body: some View {
        ChannelNamePopover(title: "New channel", placeholder: "Channel name", actionTitle: "Create", name: $name,
                           onCancel: onClose) {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines), machineID = machineID
            // The person's first channel greets them and helps choose a model.
            let first = channels.hasLoadedChannels && !channels.hasChannels
            onClose()
            Task {
                if let channel = await channels.createChannel(name: name, on: machineID, first: first) {
                    onCreate(ChannelTarget(machineID: machineID, channelID: channel.id))
                }
            }
        } accessory: {
            HStack {
                Text("Runs on").font(.system(size: 12.5))
                Spacer()
                Picker("Runs on", selection: $machineID) {
                    ForEach(channels.newChannelMachines) { machine in
                        Text(channels.displayName(of: machine.id)).tag(machine.id)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}

private struct ChannelNamePopover<Accessory: View>: View {
    let title: String
    let placeholder: String
    let actionTitle: String
    @Binding var name: String
    let onCancel: () -> Void
    let onCommit: () -> Void
    /// More choices under the name.
    @ViewBuilder var accessory: () -> Accessory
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
            accessory()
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

extension ChannelNamePopover where Accessory == EmptyView {
    init(title: String, placeholder: String, actionTitle: String, name: Binding<String>,
         onCancel: @escaping () -> Void, onCommit: @escaping () -> Void) {
        self.init(title: title, placeholder: placeholder, actionTitle: actionTitle, name: name,
                  onCancel: onCancel, onCommit: onCommit, accessory: { EmptyView() })
    }
}
