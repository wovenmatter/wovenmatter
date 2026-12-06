import AppKit
import SwiftUI
import WovenProtocol

/// What a folder's page lists.
enum WorkspaceListMode: String, CaseIterable {
    case chats
    case notes
    case apps

    var title: String {
        switch self {
        case .chats: "Chats"
        case .notes: "Notes"
        case .apps: "Apps"
        }
    }

    var noun: String {
        switch self {
        case .chats: "chat"
        case .notes: "note"
        case .apps: "app"
        }
    }
}

enum CompactWorkspacePane: Equatable {
    case chat
    case note
}

struct SidebarActions {
    let onCollapse: (SidebarSide) -> Void
    let onMoveSingleRail: () -> Void
    let onShowNavigation: () -> Void
    let onUtility: (WindowDestination) -> Void
    let onSelectFolder: (String?) -> Void
    let onSelectConversation: (String) -> Void
    let onSelectNote: (String) -> Void
    let onCreateAgent: () -> Void
    let onCreateConversation: () -> Void
    /// A new note or app, in a folder or in none.
    let onCreateNote: (String?) -> Void
    let onCreateApp: (String?) -> Void
    /// Name, the device the directory is on, and an existing directory to link.
    let onCreateFolder: (String, String, URL?) -> Void
    /// A folder, a device, and a new directory's name or an existing directory there.
    /// A device already linked gets the new directory for its new chats.
    let onLinkDevice: (LinkedFolder, String, String, URL?) -> Void
    let onUnlinkDevice: (LinkedFolder, String) -> Void
    let onSetDefaultDevice: (LinkedFolder, String) -> Void
    let onRenameFolder: (String, String) -> Void
    let onSetFolderPinned: (String, Bool) -> Void
    let onMoveFolder: (String, WorkspaceFolderMoveDirection) -> Void
    let onDeleteFolder: (String, Bool) -> Void
    let onSetFolderReferencePaths: (String, [String]) -> Void
    let onCreateChatInFolder: (String?) -> Void
    let onShowTrash: () -> Void
    let onConversationAction: (WorkspaceConversationRecord, ConversationMenuAction) -> Void
    let onNoteAction: (WorkspaceNoteRecord, NoteMenuAction) -> Void
    let onUnavailableMutation: (String) -> Void
    /// Opens the Inbox or the bots where a folder's contents open.
    let onShowPage: (SidebarWorkspaceContent) -> Void
    let onSelectBot: (BotTarget) -> Void
    let onOpenBotSettings: () -> Void
}

struct SidebarRail: View {
    let model: ApplicationModel
    let side: SidebarSide
    let page: SidebarPage
    let style: SidebarStyle
    let adaptiveExpanded: Bool
    let agents: [WorkspaceAgent]
    /// This machine first, then the others.
    let machines: [Machine]
    let folders: [WorkspaceFolderRecord]
    /// The folders as the sidebar lists them, each linked to directories on its devices.
    let linkedFolders: [LinkedFolder]
    let conversations: [WorkspaceConversationRecord]
    let notes: [WorkspaceNoteRecord]
    let apps: [WorkspaceNoteRecord]
    let runningConversationIDs: Set<String>
    let selectedFolderID: String?
    let selectedConversationID: String?
    let selectedNoteID: String?
    let bots: BotsStore
    let selectedBotTarget: BotTarget?
    /// What the workspace page lists: a folder's contents, the Inbox or the bots.
    let workspaceContent: SidebarWorkspaceContent
    /// The workspace page on screen, whose row is selected.
    let shownPage: SidebarWorkspaceContent?
    let destination: WindowDestination
    @Binding var agentDisclosureRaw: String
    let actions: SidebarActions

    var body: some View {
        Group {
            switch page {
            case .navigation:
                navigationPage
            case .workspace:
                switch workspaceContent {
                case .folder: folderPage
                case .inbox: inboxPage
                case .bots: botsPage
                }
            }
        }
        .environment(\.sidebarForeground, WovenPalette.foreground)
        .foregroundStyle(WovenPalette.foreground)
        .tint(WovenPalette.foreground)
    }

    private var navigationPage: some View {
        SidebarNavigationPage(
            model: model,
            side: side,
            machines: machines,
            folders: folders,
            linkedFolders: linkedFolders,
            conversations: conversations,
            notes: notes,
            runningConversationIDs: runningConversationIDs,
            selectedFolderID: selectedFolderID,
            selectedConversationID: selectedConversationID,
            workspaceContent: workspaceContent,
            shownPage: shownPage,
            destination: destination,
            agentDisclosureRaw: $agentDisclosureRaw,
            onCollapse: adaptiveExpanded ? nil : { actions.onCollapse(side) },
            onMove: style == .split ? nil : actions.onMoveSingleRail,
            actions: actions
        )
    }

    private var onBack: (() -> Void)? { style == .split ? nil : actions.onShowNavigation }
    private var onMove: (() -> Void)? { style == .single ? actions.onMoveSingleRail : nil }

    private var selectedFolder: LinkedFolder? {
        linkedFolders.first { $0.id == selectedFolderID }
    }

    private var folderPage: some View {
        let folderID = selectedFolder?.id
        return SidebarWorkspacePage(
            model: model,
            folder: selectedFolder,
            side: side,
            title: selectedFolder?.name ?? "All workspaces",
            onNew: { mode in
                switch mode {
                case .chats: actions.onCreateChatInFolder(folderID)
                case .notes: actions.onCreateNote(folderID)
                case .apps: actions.onCreateApp(folderID)
                }
            },
            conversations: scopedConversations,
            notes: scoped(notes),
            apps: scoped(apps),
            linkedFolders: linkedFolders,
            selectedNoteID: selectedNoteID,
            runningConversationIDs: runningConversationIDs,
            agents: agents,
            machines: machines,
            folders: folders,
            contentScopeID: selectedFolderID,
            selectedConversationID: selectedConversationID,
            onCollapse: { actions.onCollapse(side) },
            onBack: onBack,
            onMove: onMove,
            actions: actions
        )
    }

    private var inboxPage: some View {
        SidebarInboxPage(
            model: model,
            side: side,
            conversations: conversations,
            bots: bots,
            runningConversationIDs: runningConversationIDs,
            agents: agents,
            machines: machines,
            folders: folders,
            selectedConversationID: selectedConversationID,
            selectedBotTarget: destination == .workspace ? selectedBotTarget : nil,
            onCollapse: { actions.onCollapse(side) },
            onBack: onBack,
            onMove: onMove,
            actions: actions
        )
    }

    private var botsPage: some View {
        SidebarBotsPage(
            side: side,
            bots: bots,
            selectedTarget: selectedBotTarget,
            isWorkspaceDestination: destination == .workspace,
            disclosureRaw: $agentDisclosureRaw,
            onCollapse: { actions.onCollapse(side) },
            onBack: onBack,
            onMove: onMove,
            actions: actions
        )
    }

    private var scopedConversations: [WorkspaceConversationRecord] {
        guard selectedFolderID != nil else { return conversations }
        let members = selectedFolder?.memberIDs ?? []
        return conversations.filter { $0.folderID.map(members.contains) ?? false }
    }

    /// A folder's notes or apps; All workspaces lists every one.
    private func scoped(_ documents: [WorkspaceNoteRecord]) -> [WorkspaceNoteRecord] {
        guard selectedFolderID != nil else { return documents }
        let members = selectedFolder?.memberIDs ?? []
        return documents.filter { $0.folderID.map(members.contains) ?? false }
    }

}

struct SidebarNavigationPage: View {
    @Environment(\.wovenTheme) private var theme
    let model: ApplicationModel
    let side: SidebarSide
    /// This machine first, then the others.
    let machines: [Machine]
    let folders: [WorkspaceFolderRecord]
    let linkedFolders: [LinkedFolder]
    let conversations: [WorkspaceConversationRecord]
    let notes: [WorkspaceNoteRecord]
    let runningConversationIDs: Set<String>
    let selectedFolderID: String?
    let selectedConversationID: String?
    let workspaceContent: SidebarWorkspaceContent
    let shownPage: SidebarWorkspaceContent?
    let destination: WindowDestination
    @Binding var agentDisclosureRaw: String
    let onCollapse: (() -> Void)?
    let onMove: (() -> Void)?
    let actions: SidebarActions

    @State private var presentedFolderID: String?
    @State private var recentsOpen = true
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()
    @State private var creatingFolder = false
    @State private var renamingFolderID: String?
    @State private var renamedFolderName = ""
    @State private var deletingFolder: LinkedFolder?
    @State private var editingDevicesFolderID: String?

    var body: some View {
        VStack(spacing: 0) {
            railHeader
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    topActions
                    foldersSection
                    recentsSection
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.never)
            .environment(\.scrollHoverCoordinator, scrollHoverCoordinator)
            .onScrollPhaseChange { _, phase in
                scrollHoverCoordinator.setScrolling(phase.isScrolling)
            }
            utilityBar
        }
    }

    private var mirrorsHeader: Bool {
        side == .right && onMove != nil
    }

    /// Laid out as a workspace-rail page's header: the buttons in the same band, the
    /// title on the same line. Inbox starts right below the band, as far below the logo
    /// as Workspaces starts below Bots.
    private var railHeader: some View {
        HStack(alignment: .top, spacing: SidebarHeaderMetrics.titleGap) {
            if mirrorsHeader {
                HStack(spacing: SidebarHeaderMetrics.buttonGap) {
                    collapseButton
                    newChatButton
                    moveButton
                }
                Spacer()
            }
            HStack(spacing: SidebarHeaderMetrics.titleGap) {
                // Overhangs the title's 16-point line rather than making it taller.
                WovenMark(height: 18)
                    .padding(.vertical, -1)
                Text("Woven Matter")
                    .font(.system(size: 13, weight: .semibold))
            }
            .accessibilityElement(children: .combine)
            // Its line where a page title's is; the logo on the rows' icon line.
            .padding(.top, SidebarHeaderMetrics.titleTop)
            .padding(.leading, mirrorsHeader ? 0 : 8)
            if !mirrorsHeader {
                Spacer()
                HStack(spacing: SidebarHeaderMetrics.buttonGap) {
                    moveButton
                    newChatButton
                    collapseButton
                }
            }
        }
        .padding(.horizontal, SidebarHeaderMetrics.side)
        .padding(.top, SidebarHeaderMetrics.top)
        // 13 points of clear space from the logo to Inbox, as from Bots to Workspaces.
        .padding(.bottom, 1)
    }

    /// A new chat in All workspaces, in no folder: the same button as a page's New.
    private var newChatButton: some View {
        RailHeaderNewButton(help: "New chat") { actions.onCreateChatInFolder(nil) }
    }

    @ViewBuilder
    private var moveButton: some View {
        if let onMove {
            Button(action: onMove) {
                LucideIcon(glyph: .arrowLeftRight, size: 16)
                    .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
            }
            .buttonStyle(WovenIconButtonStyle())
            .help(side == .left ? "Move sidebar right" : "Move sidebar left")
        }
    }

    @ViewBuilder
    private var collapseButton: some View {
        if let onCollapse {
            Button(action: onCollapse) {
                LucideIcon(
                    glyph: side == .left ? .leftCollapse : .rightCollapse,
                    size: 18
                )
                .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
            }
            .buttonStyle(WovenIconButtonStyle())
            .help("Hide sidebar")
        }
    }

    /// The pages that open in the workspace rail.
    private var topActions: some View {
        VStack(spacing: 0) {
            RailRow(
                icon: .inbox,
                title: "Inbox",
                hoverID: "page:inbox",
                trailing: inboxCount > 0 ? "\(inboxCount)" : nil,
                selected: shownPage == .inbox
            ) {
                actions.onShowPage(.inbox)
            }
            RailRow(
                icon: .bot,
                title: "Bots",
                hoverID: "page:bots",
                selected: shownPage == .bots
            ) {
                actions.onShowPage(.bots)
            }
            .modifier(BotsMenu(bots: model.bots, onOpenSettings: actions.onOpenBotSettings))
        }
        .padding(.bottom, 3)
    }

    /// Chats and bot chats with a reply the person has not seen.
    private var inboxCount: Int {
        conversations.filter(\.unread).count + model.bots.chatSummaries.filter(\.unread).count
    }

    /// The pages that fill the window, as icons along the bottom of the rail.
    private var utilityBar: some View {
        HStack(spacing: 4) {
            utilityButton(.settings, glyph: .settings, title: "Settings")
            utilityButton(.library, glyph: .libraryBig, title: "Library")
            utilityButton(.scheduledTasks, glyph: .calendarClock, title: "Scheduled tasks")
            utilityButton(.databases, glyph: .database, title: "Databases")
            utilityButton(.usage, glyph: .barChart, title: "Usage")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    private func utilityButton(_ target: WindowDestination, glyph: LucideGlyph, title: String) -> some View {
        Button {
            actions.onUtility(target)
        } label: {
            LucideIcon(glyph: glyph, size: 16)
                .frame(width: 36, height: 36)
                .background(
                    destination == target ? theme.palette.themeSoft : .clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
        }
        .buttonStyle(WovenIconButtonStyle())
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(destination == target ? .isSelected : [])
    }

    /// All workspaces, New workspace, the folders and Trash, under a Workspaces heading that collapses like Recents.
    private var foldersSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            DisclosureHeading(title: "Workspaces", expanded: agentSectionExpanded(AgentDisclosureKey.folders)) {
                AgentDisclosureStore.toggle(AgentDisclosureKey.folders, in: &agentDisclosureRaw)
            }
            if agentSectionExpanded(AgentDisclosureKey.folders) {
                allWorkspacesRow
                newFolderRow
                let ordered = LinkedFolder.ordered(linkedFolders)
                let counts = folderContentCounts
                ForEach(ordered.pinned) { folder in
                    folderRow(folder, sectionFolders: ordered.pinned, counts: counts[folder.id, default: .init()])
                }
                ForEach(ordered.unpinned) { folder in
                    folderRow(folder, sectionFolders: ordered.unpinned, counts: counts[folder.id, default: .init()])
                }
                trashRow
            }
        }
        .padding(.bottom, 3)
    }

    private func agentSectionExpanded(_ key: String) -> Bool {
        AgentDisclosureStore.isExpanded(key, in: agentDisclosureRaw)
    }

    private var newFolderRow: some View {
        RailRow(icon: .plus, title: "New workspace", hoverID: "folder:create") {
            creatingFolder = true
        }
        .popover(isPresented: $creatingFolder, arrowEdge: .trailing) {
            NewLinkedFolderPopover(
                workspace: model.workspace,
                settings: model.settings,
                machines: machines,
                onCancel: { creatingFolder = false },
                onCreate: { name, machineID, externalRoot in
                    creatingFolder = false
                    actions.onCreateFolder(name, machineID, externalRoot)
                }
            )
        }
    }

    private var allWorkspacesRow: some View {
        RailRow(
            icon: .folderOpen, title: "All workspaces", hoverID: "folder:all",
            selected: workspaceContent == .folder && selectedFolderID == nil
        ) { actions.onSelectFolder(nil) }
    }

    private var trashRow: some View {
        RailRow(icon: .trash, title: "Trash", hoverID: "folder:trash") {
            actions.onShowTrash()
        }
    }

    private func folderRow(
        _ folder: LinkedFolder,
        sectionFolders: [LinkedFolder],
        counts: FolderContentCounts
    ) -> some View {
        let index = sectionFolders.firstIndex(where: { $0.id == folder.id })
        let canMoveUp = index.map { $0 > 0 } ?? false
        let canMoveDown = index.map { $0 < sectionFolders.count - 1 } ?? false
        let selected = workspaceContent == .folder && selectedFolderID == folder.id
        return HStack(spacing: 0) {
            RailRow(
                icon: selected ? .folderOpen : .folder,
                title: folder.name,
                hoverID: "folder:\(folder.id)",
                trailing: "\(counts.total)",
                showsPin: folder.isPinned,
                selected: selected,
                pinMenuTitle: folder.isPinned ? "Unpin" : "Pin",
                onTogglePin: { actions.onSetFolderPinned(folder.id, !folder.isPinned) },
                moveUpTitle: "Move up",
                moveUpEnabled: canMoveUp,
                onMoveUp: { actions.onMoveFolder(folder.id, .up) },
                moveDownTitle: "Move down",
                moveDownEnabled: canMoveDown,
                onMoveDown: { actions.onMoveFolder(folder.id, .down) },
                renameMenuTitle: "Rename",
                onRename: {
                    renamedFolderName = folder.name
                    renamingFolderID = folder.id
                },
                exportMenuTitle: "Export content",
                onExport: { actions.onUnavailableMutation("Folder export") },
                referenceMenuTitle: "Devices…",
                onManageReferences: { editingDevicesFolderID = folder.id },
                destructiveMenuTitle: "Remove folder…",
                onDelete: { deletingFolder = folder },
                folderDetails: FolderHoverDetails(folder: folder, machines: machines, settings: model.settings, counts: counts),
                presentedFolderID: $presentedFolderID
            ) {
                actions.onSelectFolder(folder.id)
            }
        }
        .popover(
            isPresented: Binding(
                get: { renamingFolderID == folder.id },
                set: { presented in
                    if !presented, renamingFolderID == folder.id {
                        renamingFolderID = nil
                    }
                }
            ),
            arrowEdge: .trailing
        ) {
            FolderNamePopover(
                title: "Rename folder",
                actionTitle: "Rename",
                name: $renamedFolderName,
                onCancel: { renamingFolderID = nil },
                onCommit: {
                    let name = renamedFolderName.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    )
                    guard !name.isEmpty else { return }
                    renamingFolderID = nil
                    actions.onRenameFolder(folder.id, name)
                }
            )
        }
        .popover(isPresented: Binding(
            get: { editingDevicesFolderID == folder.id },
            set: { if !$0, editingDevicesFolderID == folder.id { editingDevicesFolderID = nil } }
        ), arrowEdge: .trailing) {
            FolderDevicesPopover(
                folder: folder,
                workspace: model.workspace,
                settings: model.settings,
                machines: machines,
                onClose: { editingDevicesFolderID = nil },
                onLink: { actions.onLinkDevice(folder, $0, $1, $2) },
                onUnlink: { actions.onUnlinkDevice(folder, $0) },
                onMakeDefault: { actions.onSetDefaultDevice(folder, $0) },
                onSetReferencePaths: actions.onSetFolderReferencePaths
            )
        }
        .confirmationDialog(
            "Remove \(folder.name)?",
            isPresented: Binding(
                get: { deletingFolder?.id == folder.id },
                set: { if !$0 { deletingFolder = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove folder only", role: .destructive) {
                deletingFolder = nil
                actions.onDeleteFolder(folder.id, false)
            }
            if folder.members.contains(where: \.managedRoot) {
                Button(folder.members.count > 1 ? "Delete folder and directories" : "Delete folder and directory",
                       role: .destructive) {
                    deletingFolder = nil
                    actions.onDeleteFolder(folder.id, true)
                }
            }
            Button("Cancel", role: .cancel) { deletingFolder = nil }
        } message: {
            let made = folder.members.filter(\.managedRoot).compactMap(\.rootPath)
            if made.isEmpty {
                Text("Remove the folder from Woven. Its directories, files, chats and notes are preserved.")
            } else {
                Text("Remove the folder from Woven, or also delete the directories Woven made for it and every file in them: \(made.joined(separator: ", ")). Linked directories are preserved. Chats and notes remain in Woven.")
            }
        }
    }

    private var recentsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            DisclosureHeading(title: "Recents", expanded: recentsOpen) { recentsOpen.toggle() }
            if recentsOpen {
                if recentItems.isEmpty {
                    Text("No recent items")
                        .font(.system(size: 12))
                        .foregroundStyle(WovenPalette.foreground)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                } else {
                    ForEach(recentItems) { item in
                        switch item {
                        case .conversation(let conversation):
                            RailRow(
                                icon: .messageSquare,
                                title: conversation.title,
                                hoverID: "recent-conversation:\(conversation.id)",
                                selected: selectedConversationID == conversation.id,
                                isRunningConversation: runningConversationIDs.contains(conversation.id),
                                conversationID: conversation.id,
                                isUnread: conversation.unread
                            ) {
                                actions.onSelectConversation(conversation.id)
                            }
                            .modifier(ConversationContextMenu(
                                conversation: conversation,
                                folders: folders,
                                isRunning: runningConversationIDs.contains(conversation.id),
                                onAction: actions.onConversationAction
                            ))
                        case .note(let note):
                            RailRow(
                                icon: .fileText,
                                title: note.displayTitle,
                                hoverID: "recent-note:\(note.id)"
                            ) {
                                actions.onSelectNote(note.id)
                            }
                            .modifier(NoteContextMenu(
                                note: note,
                                folders: folders,
                                onAction: actions.onNoteAction
                            ))
                        }
                    }
                }
            }
        }
    }

    /// Chats in each folder, by the folder's id, whichever device's directory they are in.
    private var folderContentCounts: [String: FolderContentCounts] {
        let folderOf = Dictionary(linkedFolders.flatMap { folder in folder.members.map { ($0.id, folder.id) } },
                                  uniquingKeysWith: { first, _ in first })
        var counts: [String: FolderContentCounts] = [:]
        for conversation in conversations {
            if let folderID = conversation.folderID.flatMap({ folderOf[$0] }) {
                counts[folderID, default: .init()].chats += 1
            }
        }
        return counts
    }

    private var recentItems: [RecentItem] {
        var items: [RecentItem] = []

        func insert(_ item: RecentItem) {
            if let index = items.firstIndex(where: { item.ranksBefore($0) }) {
                items.insert(item, at: index)
            } else if items.count < 14 {
                items.append(item)
            }
            if items.count > 14 {
                items.removeLast()
            }
        }

        for conversation in conversations {
            insert(.conversation(conversation))
        }
        for note in notes {
            insert(.note(note))
        }
        return items
    }
}

enum RecentItem: Identifiable {
    case conversation(WorkspaceConversationRecord)
    case note(WorkspaceNoteRecord)

    var id: String {
        switch self {
        case .conversation(let value): "conversation:\(value.id)"
        case .note(let value): "note:\(value.id)"
        }
    }

    var activityTimestamp: Date {
        let timestamp: Date? = switch self {
        case .conversation(let conversation): conversation.lastMessageAt
        case .note(let note): note.updatedAt ?? note.createdAt
        }
        return timestamp ?? .distantPast
    }

    func ranksBefore(_ other: RecentItem) -> Bool {
        if activityTimestamp != other.activityTimestamp {
            return activityTimestamp > other.activityTimestamp
        }
        return id > other.id
    }
}

struct NewFolderPopover: View {
    let workspace: WorkspaceStore
    /// The device the directory is on.
    let machine: Machine?
    /// The device's name.
    let workspaceTitle: String
    var title = "New workspace"
    let onCancel: () -> Void
    let onCreate: (String, String, URL?) -> Void
    @State private var name: String
    @State private var linksExistingDirectory = false
    @State private var externalRoot: URL?
    @State private var browsingMachine = false
    @FocusState private var nameFocused: Bool

    init(workspace: WorkspaceStore, machine: Machine?, workspaceTitle: String, title: String = "New workspace",
         name: String = "", onCancel: @escaping () -> Void, onCreate: @escaping (String, String, URL?) -> Void) {
        self.workspace = workspace
        self.machine = machine
        self.workspaceTitle = workspaceTitle
        self.title = title
        self.onCancel = onCancel
        self.onCreate = onCreate
        _name = State(initialValue: name)
    }

    private var ownerIsAvailable: Bool {
        machine?.isOnline == true
    }

    private var canCreate: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return ownerIsAvailable && !trimmed.isEmpty
            && (linksExistingDirectory ? externalRoot != nil : !trimmed.contains("/") && trimmed != "." && trimmed != "..")
    }

    /// Another machine's directories are browsed through its server; this
    /// Mac's through the open panel.
    private var otherMachine: Machine? {
        machine.flatMap { $0.isThisMachine ? nil : $0 }
    }

    var body: some View {
        Group {
            if browsingMachine, let otherMachine {
                MachineDirectoryBrowser(
                    workspaceTitle: workspaceTitle,
                    load: { try await workspace.directories(on: otherMachine.id, path: $0) },
                    initialPath: externalRoot?.path,
                    onChoose: { path in
                        externalRoot = URL(fileURLWithPath: path)
                        if name.isEmpty { name = externalRoot?.lastPathComponent ?? "" }
                        browsingMachine = false
                    },
                    onBack: { browsingMachine = false }
                )
            } else {
                form
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(WovenPalette.foreground)
        .padding(16)
        .frame(width: 340)
        .formFocusDismissal { nameFocused = false }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(workspaceTitle)
                .font(.system(size: 11.5))
                .foregroundStyle(WovenPalette.mutedForeground)
            if machine != nil {
                Picker("Directory", selection: $linksExistingDirectory) {
                    Text("Create new").tag(false)
                    Text("Link existing").tag(true)
                }
                .pickerStyle(.segmented)
            }
            TextField("Folder name", text: $name)
                .focused($nameFocused)
                .quietTextInput()
                .onSubmit { if canCreate { create() } }
            if linksExistingDirectory {
                Button(externalRoot?.path ?? "Choose directory…") {
                    if otherMachine == nil { chooseDirectory() } else { browsingMachine = true }
                }
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("Woven uses this directory as the project root. Existing files are preserved.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
            } else {
                Text("Creates a blank directory on this device. Later renaming changes only its name in Woven.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
            if !ownerIsAvailable {
                Text("Connect this device before creating a folder.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.danger)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(linksExistingDirectory ? "Link" : "Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCreate)
            }
        }
        // Runs each time the form shows, so returning from the browser focuses the name again.
        .task { nameFocused = true }
    }

    private func create() {
        guard canCreate, let machine else { return }
        onCreate(name.trimmingCharacters(in: .whitespacesAndNewlines), machine.id,
            linksExistingDirectory ? externalRoot : nil)
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.title = "Link project directory"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            externalRoot = url
            if name.isEmpty { name = url.lastPathComponent }
        }
    }
}

struct FolderReferencesPopover: View {
    let folder: WorkspaceFolderRecord
    let isOnThisMac: Bool
    let onClose: () -> Void
    let onChange: ([String]) -> Void
    @State private var paths: [String]
    @State private var newPath = ""
    @FocusState private var pathFocused: Bool

    init(folder: WorkspaceFolderRecord, isOnThisMac: Bool, onClose: @escaping () -> Void,
         onChange: @escaping ([String]) -> Void) {
        self.folder = folder; self.isOnThisMac = isOnThisMac
        self.onClose = onClose; self.onChange = onChange
        _paths = State(initialValue: folder.referencePaths)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Reference locations").font(.system(size: 14, weight: .semibold))
            if let rootPath = folder.rootPath {
                Text("Root: \(rootPath)").font(.system(size: 11.5)).textSelection(.enabled)
            }
            Text("Additional locations on this workspace are available to its sessions. Linking does not read project instruction files. Unlinking does not revoke operating system permissions.")
                .font(.system(size: 11.5))
                .foregroundStyle(WovenPalette.mutedForeground)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(paths, id: \.self) { path in
                        HStack(spacing: 8) {
                            Text(path).font(.system(size: 11.5)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button { paths.removeAll { $0 == path } } label: {
                                LucideIcon(glyph: .close, size: 12).frame(width: 24, height: 24)
                            }
                            .buttonStyle(WovenIconButtonStyle())
                            .help("Unlink \(path)")
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(maxHeight: 160)
            if isOnThisMac {
                Button("Link location…", action: chooseLocations)
            } else {
                HStack {
                    TextField("Absolute path in this workspace", text: $newPath)
                        .quietTextInput()
                        .focused($pathFocused)
                        .onSubmit(addPath)
                    Button("Link", action: addPath)
                        .disabled(!newPath.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/"))
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Button("Save") { onChange(paths); onClose() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 380)
        .formFocusDismissal { pathFocused = false }
    }

    private func addPath() {
        let path = newPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { return }
        if path != folder.rootPath, !paths.contains(path) { paths.append(path) }
        newPath = ""
    }

    private func chooseLocations() {
        let panel = NSOpenPanel()
        panel.title = "Link reference locations"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls where url.path != folder.rootPath && !paths.contains(url.path) {
                paths.append(url.path)
            }
        }
    }
}

enum NewChatAvailabilitySummary {
    static func available(count: Int) -> String {
        "\(count) available"
    }
}

struct DrawerChrome<Heading: View, Content: View>: View {
    @Environment(\.wovenTheme) private var theme
    let onClose: () -> Void
    let heading: Heading
    let content: Content

    init(
        onClose: @escaping () -> Void,
        @ViewBuilder heading: () -> Heading,
        @ViewBuilder content: () -> Content
    ) {
        self.onClose = onClose
        self.heading = heading()
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    heading
                }
                Spacer()
                Button(action: onClose) {
                    LucideIcon(glyph: .close, size: 16)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(WovenIconButtonStyle())
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 72)

            Divider().overlay(theme.palette.border)

            ScrollView {
                content
            }
            .scrollIndicators(.never)

            Divider().overlay(theme.palette.border)
            HStack {
                Button("Cancel", action: onClose)
                    .buttonStyle(WovenQuietButtonStyle())
                Spacer()
            }
            .padding(16)
        }
        .background(theme.palette.workspace)
        .clipShape(DesktopShapes.windowAlignedSurface)
        .overlay {
            DesktopShapes.windowAlignedSurface
                .stroke(theme.palette.border, lineWidth: 1)
        }
        .shadow(
            color: WovenPalette.foreground.opacity(0.16),
            radius: 34,
            x: -10
        )
        .padding(8)
    }
}

struct NewChatDrawer: View {
    @Bindable var model: ApplicationModel
    /// The machine of the selected folder. A folder is in one workspace, so
    /// only that workspace's agents are listed.
    let folderMachineID: String?
    let onClose: () -> Void
    let onSelect: (WorkspaceAgent) -> Void
    @State private var expandedSources = Set(NewChatSource.allCases)

    private var thisMachine: Machine? { model.machines.thisMachine }

    private func agents(on machineID: String?) -> [WorkspaceAgent] {
        guard let machineID else { return [] }
        return model.workspace.agents(on: machineID).sorted { $0.runtimeKind.presentationRank < $1.runtimeKind.presentationRank }
    }

    private var localAgents: [WorkspaceAgent] { agents(on: thisMachine?.id) }

    /// Every other machine's agents, listed under that machine's name.
    private var remoteAgents: [(agent: WorkspaceAgent, machine: Machine)] {
        model.machines.otherMachines.flatMap { machine in
            agents(on: machine.id).map { (agent: $0, machine: machine) }
        }
    }

    private func isReady(_ agent: WorkspaceAgent) -> Bool {
        agent.status == .ready || agent.status == .running
    }

    private func detail(_ agent: WorkspaceAgent, on machine: Machine?) -> String {
        switch agent.status {
        case .ready, .running: machine?.name ?? agent.runtimeKind.displayName
        case .needsAuthentication: "Sign in — see Settings"
        case .settingUp: "Setting up — see Settings"
        case .adapterRequired: "Adapter required — see Settings"
        case .starting: "Workspace is starting"
        case .offline: machine?.connection == .offline ? "Workspace is offline" : "Workspace is stopped"
        case .failed: "Unavailable — see Settings"
        }
    }

    var body: some View {
        DrawerChrome(onClose: onClose) {
            Text("New Chat")
                .font(.system(size: 18, weight: .semibold))
            Text("Choose an agent.")
                .font(.system(size: 11.5))
                .foregroundStyle(WovenPalette.mutedForeground)
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                if let folderMachineID {
                    folderAgentList(on: folderMachineID)
                } else {
                    NewChatSection(
                        source: .acpDirect,
                        summary: NewChatAvailabilitySummary.available(count: localAgents.filter(isReady).count),
                        isExpanded: expansionBinding(for: .acpDirect)
                    ) {
                        ForEach(localAgents) { agent in
                            agentButton(agent, on: nil)
                        }
                    }
                    NewChatSection(
                        source: .remoteWorkspace,
                        summary: NewChatAvailabilitySummary.available(count: remoteAgents.filter { isReady($0.agent) }.count),
                        isExpanded: expansionBinding(for: .remoteWorkspace)
                    ) {
                        if remoteAgents.isEmpty {
                            NewChatEmptyCard(
                                icon: .container,
                                title: "No remote agents ready",
                                detail: "Set up a remote agent in Settings."
                            )
                        } else {
                            ForEach(remoteAgents, id: \.agent.id) { target in
                                agentButton(target.agent, on: target.machine)
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
        // A sign-in made outside the app, in Terminal say, shows here.
        .task {
            for machine in model.machines.onlineMachines where folderMachineID == nil || folderMachineID == machine.id {
                Task { await model.machines.readRuntimes(on: machine.id, checkForUpdates: false) }
            }
        }
    }

    /// The folder's workspace agents alone, without the local and remote sections.
    @ViewBuilder
    private func folderAgentList(on machineID: String) -> some View {
        let machine = model.machines.machine(id: machineID)
        let folderAgents = agents(on: machineID)
        if folderAgents.isEmpty {
            NewChatEmptyCard(icon: .container, title: "No agents ready", detail: "Set up an agent in Settings.")
        } else {
            ForEach(folderAgents) { agent in
                agentButton(agent, on: machine?.isThisMachine == false ? machine : nil)
            }
        }
    }

    /// One agent; `machine` is set for another machine's agent, nil for this Mac's.
    private func agentButton(_ agent: WorkspaceAgent, on machine: Machine?) -> some View {
        Button {
            onSelect(agent)
        } label: {
            NewChatOptionCard(
                icon: machine.map { $0.platform == .mac ? .monitor : .container } ?? .terminal,
                harnessLogo: HarnessLogo(runtimeKind: agent.runtimeKind),
                title: agentDisplayName(agent),
                detail: detail(agent, on: machine)
            )
        }
        .buttonStyle(WovenQuietButtonStyle())
        .disabled(!isReady(agent))
        .accessibilityLabel(machine.map { "\(agentDisplayName(agent)) on \($0.name)" }
            ?? "\(agentDisplayName(agent)), \(detail(agent, on: nil))")
    }

    private func expansionBinding(
        for source: NewChatSource
    ) -> Binding<Bool> {
        Binding(
            get: { expandedSources.contains(source) },
            set: { isExpanded in
                if isExpanded {
                    expandedSources.insert(source)
                } else {
                    expandedSources.remove(source)
                }
            }
        )
    }
}

struct NewChatSection<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let source: NewChatSource
    let summary: String
    @Binding var isExpanded: Bool
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    Text(source.title)
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundStyle(WovenPalette.mutedForeground)
                    LucideIcon(glyph: .chevronDown, size: 14)
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .rotationEffect(.degrees(isExpanded ? 0 : -90))
                }
                .padding(.horizontal, 2)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(source.title), \(summary)")
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    content
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

struct NewChatOptionCard: View {
    let icon: LucideGlyph
    /// A system symbol in place of `icon`, matching assets whose rows use one.
    var systemImage: String? = nil
    var harnessLogo: HarnessLogo? = nil
    let title: String
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let harnessLogo {
                    HarnessLogoIcon(logo: harnessLogo, size: 20)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WovenPalette.primary)
                } else {
                    LucideIcon(glyph: icon, size: 16)
                        .foregroundStyle(WovenPalette.primary)
                }
            }
            .frame(width: 36, height: 36)
            .background(WovenPalette.muted)
            .clipShape(
                RoundedRectangle(
                    cornerRadius: 10,
                    style: .continuous
                )
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                if let detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .lineLimit(2)
                }
            }
            Spacer()
            LucideIcon(glyph: .arrowRight, size: 14)
        }
        .padding(12)
        .contentShape(Rectangle())
    }
}

struct NewChatEmptyCard: View {
    let icon: LucideGlyph
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            LucideIcon(glyph: icon, size: 16)
                .foregroundStyle(WovenPalette.mutedForeground)
                .frame(width: 36, height: 36)
                .background(WovenPalette.muted)
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: 10,
                        style: .continuous
                    )
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(2)
            }
            Spacer()
        }
        .padding(12)
        .background(WovenPalette.muted.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A folder's chats: a header with New chat and the filter, the search field,
/// then the list.
struct SidebarWorkspacePage: View {
    @Environment(\.wovenTheme) private var theme
    let model: ApplicationModel
    /// The folder shown, nil for All workspaces.
    let folder: LinkedFolder?
    let side: SidebarSide
    let title: String
    /// A new chat, note or app, as the switch shows.
    let onNew: (WorkspaceListMode) -> Void
    let conversations: [WorkspaceConversationRecord]
    let notes: [WorkspaceNoteRecord]
    let apps: [WorkspaceNoteRecord]
    /// The folders Move to folder offers for a note or app.
    let linkedFolders: [LinkedFolder]
    let selectedNoteID: String?
    let runningConversationIDs: Set<String>
    let agents: [WorkspaceAgent]
    let machines: [Machine]
    let folders: [WorkspaceFolderRecord]
    let contentScopeID: String?
    let selectedConversationID: String?
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let onMove: (() -> Void)?
    let actions: SidebarActions

    @AppStorage("wovenmatter.layout.workspace-mode") private var modeRaw = WorkspaceListMode.chats.rawValue
    @State private var query = ""
    @State private var readFilter: ReadFilter?
    @State private var pinnedOpen = true
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()
    @State private var content = RightRailContent.empty
    @State private var conversationDetailCardState = ConversationDetailCardState()
    @State private var editingDevices = false

    var body: some View {
        VStack(spacing: 0) {
            SidebarPageHeader(side: side, onCollapse: onCollapse, onBack: onBack, onMove: onMove) {
                if let folder {
                    // The devices it is linked to; clicking them manages them.
                    Button { editingDevices = true } label: {
                        SidebarPageTitle(title: title, subtitle: subtitle, detail: deviceNames(folder))
                    }
                    .buttonStyle(.plain)
                    .help("Devices")
                    .popover(isPresented: $editingDevices, arrowEdge: .bottom) {
                        FolderDevicesPopover(
                            folder: folder,
                            workspace: model.workspace,
                            settings: model.settings,
                            machines: machines,
                            onClose: { editingDevices = false },
                            onLink: { actions.onLinkDevice(folder, $0, $1, $2) },
                            onUnlink: { actions.onUnlinkDevice(folder, $0) },
                            onMakeDefault: { actions.onSetDefaultDevice(folder, $0) },
                            onSetReferencePaths: actions.onSetFolderReferencePaths
                        )
                    }
                } else {
                    SidebarPageTitle(title: title, subtitle: subtitle)
                }
            } accessory: {
                headerButtons(inSearchRow: false)
            }
            VStack(spacing: 8) {
                WovenSegmentedSelector(options: WorkspaceListMode.allCases, selection: modeBinding, compact: true) { $0.title }
                HStack(spacing: 8) {
                    WovenSearchField(text: $query, prompt: "Search \(mode.noun)s")
                    if onBack != nil {
                        headerButtons(inSearchRow: true)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    switch mode {
                    case .chats: chatList
                    case .notes: documentList(notes)
                    case .apps: documentList(apps)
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
        .task(id: contentTaskID) {
            let conversations = conversations
            let agents = agents
            let machines = machines
            let folders = folders
            let query = query
            let readFilter = readFilter
            let previous = content
            let buildTask = Task.detached(priority: .userInitiated) {
                let next = RightRailContent(
                    conversations: conversations,
                    notes: [],
                    agents: agents,
                    machines: machines,
                    folders: folders,
                    query: query,
                    readFilter: readFilter
                )
                return next == previous ? nil : next
            }
            let update = await withTaskCancellationHandler {
                await buildTask.value
            } onCancel: {
                buildTask.cancel()
            }
            guard !Task.isCancelled, let update else { return }
            content = update
        }
    }

    private var mode: WorkspaceListMode {
        WorkspaceListMode(rawValue: modeRaw) ?? .chats
    }

    private var modeBinding: Binding<WorkspaceListMode> {
        Binding(get: { mode }, set: { modeRaw = $0.rawValue })
    }

    private var subtitle: String {
        let count = switch mode {
        case .chats: conversations.count
        case .notes: notes.count
        case .apps: apps.count
        }
        return count == 1 ? "1 \(mode.noun)" : "\(count) \(mode.noun)s"
    }

    private func deviceNames(_ folder: LinkedFolder) -> String {
        folder.machineIDs.compactMap { id in machines.first { $0.id == id }.map(model.settings.deviceName(of:)) }
            .joined(separator: ", ")
    }

    /// Pinned chats, a line, then the rest.
    @ViewBuilder
    private var chatList: some View {
        if !content.pinnedChats.isEmpty {
            DisclosureHeading(title: "Pinned", expanded: pinnedOpen) {
                pinnedOpen.toggle()
            }
            if pinnedOpen {
                ForEach(content.pinnedChats) { presentation in
                    conversationRow(presentation)
                }
            }
            pinnedSeparator
        }
        if content.recentChats.isEmpty {
            if content.pinnedChats.isEmpty {
                EmptyListRow(text: query.isEmpty ? "No chats" : "No chats match")
            }
        } else {
            ForEach(content.recentChats) { presentation in
                conversationRow(presentation)
            }
        }
    }

    /// Pinned notes or apps, a line, then the rest.
    @ViewBuilder
    private func documentList(_ documents: [WorkspaceNoteRecord]) -> some View {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = words.isEmpty ? documents : documents.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(words)
                || ($0.kind == .note && $0.preview.localizedCaseInsensitiveContains(words))
        }
        let pinned = matching.filter(\.isPinned)
        let rest = matching.filter { !$0.isPinned }
        if !pinned.isEmpty {
            DisclosureHeading(title: "Pinned", expanded: pinnedOpen) {
                pinnedOpen.toggle()
            }
            if pinnedOpen {
                ForEach(pinned) { document in documentRow(document) }
            }
            pinnedSeparator
        }
        if matching.isEmpty {
            EmptyListRow(text: words.isEmpty ? "No \(mode.noun)s" : "No \(mode.noun)s match")
        } else {
            ForEach(rest) { document in documentRow(document) }
        }
    }

    private var pinnedSeparator: some View {
        Rectangle()
            .fill(theme.palette.border)
            .frame(height: 1)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }

    private func documentRow(_ document: WorkspaceNoteRecord) -> some View {
        let ordered = LinkedFolder.ordered(linkedFolders)
        return NoteRow(
            presentation: document.kind == .html
                ? NoteRowPresentation(
                    note: document, kind: document.kind, title: document.displayTitle,
                    preview: document.updatedAt.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ?? ""
                )
                : ListPresentationCache.shared.presentation(for: document),
            selected: selectedNoteID == document.id,
            folders: [],
            pageFolders: ordered.pinned + ordered.unpinned,
            pageFolderID: document.folderID.flatMap { id in linkedFolders.first { $0.memberIDs.contains(id) }?.id },
            onMoveToPageFolder: { actions.onNoteAction(document, .moveToFolder($0)) },
            onNoteAction: actions.onNoteAction
        ) {
            actions.onSelectNote(document.id)
        }
    }

    private var contentTaskID: RightRailContentTaskID {
        RightRailContentTaskID(
            conversations: conversations,
            notes: [],
            scopeID: contentScopeID,
            agents: agents,
            machines: machines,
            folderRevisions: folders.map { "\($0.id):\($0.name)" }.joined(separator: ","),
            timeContext: ListTimeContext.current,
            query: query,
            readFilter: readFilter
        )
    }

    /// New (a chat, note or app, as the switch shows), then the filter: in the header,
    /// or beside the search field when the header has a back button and no room.
    private func headerButtons(inSearchRow: Bool) -> some View {
        HStack(spacing: inSearchRow ? SidebarHeaderMetrics.titleGap : SidebarHeaderMetrics.buttonGap) {
            RailHeaderNewButton(help: "New \(mode.noun) in \(title)", inSearchRow: inSearchRow) { onNew(mode) }
            RailFilterButton(isFiltering: readFilter != nil, inSearchRow: inSearchRow, help: "Filter") {
                RailFilterChoice(title: "All", chosen: readFilter == nil) { readFilter = nil }
                RailFilterChoice(title: "Unread", chosen: readFilter == .unread) { readFilter = .unread }
                RailFilterChoice(title: "Read", chosen: readFilter == .read) { readFilter = .read }
            }
            .disabled(mode != .chats)
        }
    }

    private func conversationRow(_ presentation: ConversationRowPresentation) -> some View {
        ConversationRow(
            presentation: presentation,
            selected: selectedConversationID == presentation.id,
            isRunning: runningConversationIDs.contains(presentation.id),
            detailCardState: $conversationDetailCardState,
            folders: folders,
            onConversationAction: actions.onConversationAction
        ) {
            actions.onSelectConversation(presentation.id)
        }
    }
}

/// The New button in a rail page's header: a new chat, note or app.
struct RailHeaderNewButton: View {
    @Environment(\.wovenTheme) private var theme
    let help: String
    var inSearchRow = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            LucideIcon(glyph: .squarePen, size: 14)
                .foregroundStyle(WovenPalette.foreground)
                .frame(
                    width: inSearchRow ? SidebarHeaderMetrics.searchButton : SidebarHeaderMetrics.button,
                    height: inSearchRow ? SidebarHeaderMetrics.searchButton : SidebarHeaderMetrics.button
                )
                .background(
                    hovered ? theme.palette.themeSoft : inSearchRow ? theme.palette.themeWhisper : .clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The filter button of a rail page's header: it opens
/// a popover of choices, each a row with a check while it is chosen.
struct RailFilterButton<Content: View>: View {
    @Environment(\.wovenTheme) private var theme
    let isFiltering: Bool
    /// Beside the search field, where the header has no room for it.
    let inSearchRow: Bool
    let help: String
    @ViewBuilder let content: () -> Content
    @State private var hovered = false
    @State private var presented = false

    var body: some View {
        Button {
            presented.toggle()
        } label: {
            LucideIcon(glyph: .listFilter, size: 14)
                .foregroundStyle(WovenPalette.foreground)
                .frame(
                    width: inSearchRow ? SidebarHeaderMetrics.searchButton : SidebarHeaderMetrics.button,
                    height: inSearchRow ? SidebarHeaderMetrics.searchButton : SidebarHeaderMetrics.button
                )
                .background(
                    hovered || isFiltering ? theme.palette.themeSoft
                        : inSearchRow ? theme.palette.themeWhisper : .clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .popover(isPresented: $presented, arrowEdge: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) { content() }
                    .padding(6)
            }
            .frame(width: 200)
            .frame(maxHeight: 440)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityLabel("Filter")
        .accessibilityValue(isFiltering ? "Filtered" : "Not filtered")
        .help(help)
    }
}

/// A heading in a filter popover.
struct RailFilterSection: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(WovenPalette.mutedForeground)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A choice in a filter popover, with a check while it is chosen.
struct RailFilterChoice: View {
    let title: String
    let chosen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .frame(width: 12)
                    .opacity(chosen ? 1 : 0)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

struct RightRailContentTaskID: Equatable {
    let conversations: [WorkspaceConversationRecord]
    let notes: [WorkspaceNoteRecord]
    let scopeID: String?
    let agents: [WorkspaceAgent]
    let machines: [Machine]
    let folderRevisions: String
    let timeContext: String
    let query: String
    let readFilter: ReadFilter?
}

enum ReadFilter: String, Hashable, Sendable {
    case read
    case unread

    func includes(unread: Bool) -> Bool {
        switch self {
        case .read: !unread
        case .unread: unread
        }
    }
}

/// Secondary metadata for workspace chat list rows and their detail cards.
struct ConversationListMeta: Equatable, Sendable {
    let agentLabel: String
    let folderLabel: String
    /// The name of the machine that owns the chat.
    let locationLabel: String
    let locationKind: ConversationLocationKind
    /// Runtime product name when known, e.g. "Codex", "Claude Code".
    let runtimeLabel: String?
    let runtimeKind: AgentRuntimeKind?

    static func resolve(
        conversation: WorkspaceConversationRecord,
        agent: WorkspaceAgent?,
        machine: Machine?,
        foldersByID: [String: WorkspaceFolderRecord]
    ) -> ConversationListMeta {
        let runtime = agent?.runtimeKind ?? conversation.runtimeKind
        let agentLabel = agent.map(agentDisplayName) ?? conversation.runtimeName

        let folderLabel: String
        if let folderID = conversation.folderID,
           let folder = foldersByID[folderID] {
            let name = folder.name.trimmingCharacters(in: .whitespacesAndNewlines)
            folderLabel = name.isEmpty ? "Untitled folder" : name
        } else {
            folderLabel = "All workspaces"
        }

        return ConversationListMeta(
            agentLabel: agentLabel,
            folderLabel: folderLabel,
            locationLabel: machine?.name ?? "Unknown",
            locationKind: machine?.isThisMachine == false ? .remoteWorkspace : .workspaceAgent,
            runtimeLabel: runtime?.displayName ?? conversation.runtimeName,
            runtimeKind: runtime
        )
    }
}

enum ConversationLocationKind: Equatable, Sendable {
    /// This machine.
    case workspaceAgent
    /// Another machine.
    case remoteWorkspace

    var glyph: LucideGlyph {
        switch self {
        case .workspaceAgent:
            .panelsTopLeft
        case .remoteWorkspace:
            .container
        }
    }
}

struct ConversationRowAccessibility: Equatable, Sendable {
    let label: String
    let value: String
    let hint: String

    static func resolve(
        conversation: WorkspaceConversationRecord,
        title: String,
        meta: ConversationListMeta,
        preview: String,
        time: String
    ) -> ConversationRowAccessibility {
        var details: [String] = []
        if conversation.unread {
            details.append("Unread")
        }
        details.append("Folder \(meta.folderLabel)")
        details.append("Agent \(meta.agentLabel)")
        if let runtime = meta.runtimeLabel {
            details.append("Runtime \(runtime)")
        }
        details.append("Location \(meta.locationLabel)")
        if !preview.isEmpty {
            details.append("Last message \(preview)")
        }
        if !time.isEmpty {
            details.append("Updated \(time)")
        }
        return ConversationRowAccessibility(
            label: title,
            value: details.joined(separator: ". "),
            hint: "Press to open the chat."
        )
    }
}

struct ConversationRowPresentation: Equatable, Identifiable, Sendable {
    let conversation: WorkspaceConversationRecord
    let agent: WorkspaceAgent?
    let title: String
    let meta: ConversationListMeta
    let preview: String
    let time: String
    let timeContext: String

    var id: String { conversation.id }
}

struct NoteRowPresentation: Equatable, Identifiable, Sendable {
    let note: WorkspaceNoteRecord
    let kind: NoteArtifactKind
    let title: String
    let preview: String

    var id: String { note.id }
}

final class ConversationRowPresentationBox: NSObject {
    let value: ConversationRowPresentation

    init(_ value: ConversationRowPresentation) {
        self.value = value
    }
}

final class NoteRowPresentationBox: NSObject {
    let value: NoteRowPresentation

    init(_ value: NoteRowPresentation) {
        self.value = value
    }
}

final class ListPresentationCache: @unchecked Sendable {
    static let shared = ListPresentationCache()

    private let conversations = NSCache<NSString, ConversationRowPresentationBox>()
    private let notes = NSCache<NSString, NoteRowPresentationBox>()

    private init() {
        conversations.countLimit = 4_096
        notes.countLimit = 4_096
    }

    func presentation(
        for conversation: WorkspaceConversationRecord,
        agent: WorkspaceAgent?,
        machine: Machine?,
        foldersByID: [String: WorkspaceFolderRecord],
        timeContext: String
    ) -> ConversationRowPresentation {
        let key = conversation.id as NSString
        let meta = ConversationListMeta.resolve(
            conversation: conversation,
            agent: agent,
            machine: machine,
            foldersByID: foldersByID
        )
        if let cached = conversations.object(forKey: key)?.value,
           cached.conversation == conversation,
           cached.agent == agent,
           cached.meta == meta,
           cached.timeContext == timeContext {
            return cached
        }

        let fallbackPreview = agent.map(agentDisplayName) ?? conversation.runtimeName
        let presentation = ConversationRowPresentation(
            conversation: conversation,
            agent: agent,
            title: listPreview(conversation.title, limit: 160),
            meta: meta,
            preview: ConversationMarkdownDocument.preview(
                conversation.lastMessagePreview?.isEmpty == false
                    ? conversation.lastMessagePreview!
                    : fallbackPreview,
                limit: 160
            ),
            time: shortTime(conversation.lastMessageAt),
            timeContext: timeContext
        )
        conversations.setObject(ConversationRowPresentationBox(presentation), forKey: key)
        return presentation
    }

    func presentation(for note: WorkspaceNoteRecord) -> NoteRowPresentation {
        let key = note.id as NSString
        if let cached = notes.object(forKey: key)?.value, cached.note == note {
            return cached
        }

        let presentation = NoteRowPresentation(
            note: note,
            kind: note.kind,
            title: listPreview(note.displayTitle, limit: 160),
            preview: listPreview(note.preview, limit: 180)
        )
        notes.setObject(NoteRowPresentationBox(presentation), forKey: key)
        return presentation
    }
}

struct RightRailContent: Equatable, Sendable {
    static let empty = RightRailContent(
        pinnedChats: [],
        recentChats: [],
        pinnedNotes: [],
        notes: []
    )

    let pinnedChats: [ConversationRowPresentation]
    let recentChats: [ConversationRowPresentation]
    let pinnedNotes: [NoteRowPresentation]
    let notes: [NoteRowPresentation]

    private init(
        pinnedChats: [ConversationRowPresentation],
        recentChats: [ConversationRowPresentation],
        pinnedNotes: [NoteRowPresentation],
        notes: [NoteRowPresentation]
    ) {
        self.pinnedChats = pinnedChats
        self.recentChats = recentChats
        self.pinnedNotes = pinnedNotes
        self.notes = notes
    }

    init(
        conversations: [WorkspaceConversationRecord],
        notes: [WorkspaceNoteRecord],
        agents: [WorkspaceAgent],
        machines: [Machine] = [],
        folders: [WorkspaceFolderRecord] = [],
        query: String,
        readFilter: ReadFilter?
    ) {
        let presentationCache = ListPresentationCache.shared
        let timeContext = ListTimeContext.current
        let agentsByID = Dictionary(agents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let machinesByID = Dictionary(machines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let foldersByID = Dictionary(
            uniqueKeysWithValues: folders.map { ($0.id, $0) }
        )

        var pinnedChats: [ConversationRowPresentation] = []
        var recentChats: [ConversationRowPresentation] = []

        for conversation in conversations {
            if Task.isCancelled { break }
            guard readFilter?.includes(unread: conversation.unread) != false else { continue }

            let agent = conversation.agentID.flatMap { agentsByID[$0] }
            let machine = machinesByID[conversation.machineID]
            let meta = ConversationListMeta.resolve(
                conversation: conversation,
                agent: agent,
                machine: machine,
                foldersByID: foldersByID
            )
            guard query.isEmpty
                    || conversation.title.localizedCaseInsensitiveContains(query)
                    || (conversation.lastMessagePreview?.localizedCaseInsensitiveContains(query) ?? false)
                    || meta.agentLabel.localizedCaseInsensitiveContains(query)
                    || meta.folderLabel.localizedCaseInsensitiveContains(query)
            else { continue }

            let presentation = presentationCache.presentation(
                for: conversation,
                agent: agent,
                machine: machine,
                foldersByID: foldersByID,
                timeContext: timeContext
            )
            if conversation.isPinned {
                pinnedChats.append(presentation)
            } else {
                recentChats.append(presentation)
            }
        }

        var pinnedNotes: [NoteRowPresentation] = []
        var unpinnedNotes: [NoteRowPresentation] = []
        for note in notes {
            if Task.isCancelled { break }
            guard query.isEmpty
                    || note.displayTitle.localizedCaseInsensitiveContains(query)
                    || note.preview.localizedCaseInsensitiveContains(query)
            else { continue }
            let presentation = presentationCache.presentation(for: note)
            if note.isPinned {
                pinnedNotes.append(presentation)
            } else {
                unpinnedNotes.append(presentation)
            }
        }

        self.pinnedChats = pinnedChats
        self.recentChats = recentChats
        self.pinnedNotes = pinnedNotes
        self.notes = unpinnedNotes
    }
}

enum ListTimeContext {
    static var current: String {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: Date()).timeIntervalSinceReferenceDate
        return "\(day):\(calendar.timeZone.identifier):\(Locale.current.identifier)"
    }
}

/// The header of the page a folder or the bots open in. Single and Adaptive mirror
/// its buttons when the sidebar sits on the right; the title keeps reading order.
struct SidebarPageHeader<Heading: View, Accessory: View>: View {
    let side: SidebarSide
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let onMove: (() -> Void)?
    @ViewBuilder let heading: Heading
    /// Shown only while the page has no back button; otherwise it sits elsewhere.
    @ViewBuilder let accessory: Accessory

    private var mirrorsHeader: Bool {
        side == .right && onBack != nil
    }

    /// The buttons in one band at the top, the title's first line level with the
    /// navigation rail's, and what follows starting 8 points below the heading.
    var body: some View {
        HStack(alignment: .top, spacing: SidebarHeaderMetrics.titleGap) {
            if mirrorsHeader {
                HStack(spacing: SidebarHeaderMetrics.buttonGap) {
                    collapseButton
                    moveButton
                }
                Spacer()
            } else {
                navigationButton
            }
            heading
                .padding(.top, SidebarHeaderMetrics.titleTop)
                .padding(.bottom, SidebarHeaderMetrics.belowHeading)
            if mirrorsHeader {
                navigationButton
            } else {
                Spacer()
                HStack(spacing: SidebarHeaderMetrics.buttonGap) {
                    if onBack == nil {
                        accessory
                    }
                    moveButton
                    if onBack != nil {
                        collapseButton
                    }
                }
            }
        }
        .padding(.horizontal, SidebarHeaderMetrics.side)
        .padding(.top, SidebarHeaderMetrics.top)
    }

    @ViewBuilder
    private var navigationButton: some View {
        if let onBack {
            Button(action: onBack) {
                LucideIcon(
                    glyph: side == .left ? .arrowLeft : .arrowRight,
                    size: 16
                )
                .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
            }
            .buttonStyle(WovenIconButtonStyle())
            .help("Back to workspace")
            .accessibilityLabel("Back to workspace")
        } else {
            Button(action: onCollapse) {
                LucideIcon(glyph: .rightCollapse, size: 18)
                    .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
            }
            .buttonStyle(WovenIconButtonStyle())
            .help("Hide workspace")
        }
    }

    @ViewBuilder
    private var moveButton: some View {
        if let onMove {
            Button(action: onMove) {
                LucideIcon(glyph: .arrowLeftRight, size: 16)
                    .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
            }
            .buttonStyle(WovenIconButtonStyle())
            .help(side == .left ? "Move sidebar right" : "Move sidebar left")
        }
    }

    private var collapseButton: some View {
        Button(action: onCollapse) {
            LucideIcon(
                glyph: side == .left ? .leftCollapse : .rightCollapse,
                size: 18
            )
            .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
        }
        .buttonStyle(WovenIconButtonStyle())
        .help("Hide sidebar")
    }
}

extension SidebarPageHeader where Accessory == EmptyView {
    init(
        side: SidebarSide,
        onCollapse: @escaping () -> Void,
        onBack: (() -> Void)?,
        onMove: (() -> Void)?,
        @ViewBuilder heading: () -> Heading
    ) {
        self.init(side: side, onCollapse: onCollapse, onBack: onBack, onMove: onMove, heading: heading) {
            EmptyView()
        }
    }
}

struct SidebarPageTitle: View {
    let title: String
    let subtitle: String
    /// A third line: a folder's devices.
    var detail: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(WovenPalette.foreground)
                .lineLimit(1)
            if let detail {
                HStack(spacing: 4) {
                    LucideIcon(glyph: .monitor, size: 10)
                    Text(detail).lineLimit(1)
                }
                .font(.system(size: 11))
                .foregroundStyle(WovenPalette.mutedForeground)
            }
        }
    }
}

/// The spacing both rails' headers share.
enum SidebarHeaderMetrics {
    /// From the card's top to the button band.
    static let top: CGFloat = 16
    /// From the card's side to the outermost button.
    static let side: CGFloat = 12
    /// A header button, and the band it sits in.
    static let button: CGFloat = 32
    /// A button beside the search field, as tall as the field.
    static let searchButton: CGFloat = 34
    /// Between adjacent header buttons.
    static let buttonGap: CGFloat = 4
    /// Between a button or the logo and the title, and between the search field and its buttons.
    static let titleGap: CGFloat = 8
    /// From the band's top to the title's line: its first line level in both rails.
    static let titleTop: CGFloat = 3
    /// From the heading's last line to what follows the header.
    static let belowHeading: CGFloat = 8
}
