import AppKit
import SwiftUI
import WovenProtocol

/// What a project's page lists.
enum ProjectListMode: String, CaseIterable {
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

    /// New's icon: the square and pen for a chat, the page and pen for a note, the
    /// lines and pen for an app.
    var newGlyph: LucideGlyph {
        switch self {
        case .chats: .squarePen
        case .notes: .filePenLine
        case .apps: .textPen
        }
    }
}

enum CompactWorkspacePane: Equatable {
    case chat
    case note
}

struct SidebarActions {
    let onCollapse: (SidebarSide) -> Void
    let onShowNavigation: () -> Void
    let onUtility: (WindowDestination) -> Void
    let onNewBrowserTab: () -> Void
    let onOpenUpdates: () -> Void
    let onSelectProject: (String?) -> Void
    let onSelectConversation: (String) -> Void
    /// A chat's row is pressed: the chat is made ready to show when it is let
    /// go. Nil when the row is let go.
    let onPrepareConversation: (String?) -> Void
    let onSelectNote: (String) -> Void
    let onCreateAgent: () -> Void
    /// A new note or app, in a project or in none.
    let onCreateNote: (String?) -> Void
    let onCreateApp: (String?) -> Void
    /// Name, the device the directory is on, and an existing directory to link.
    let onCreateProject: (String, String, URL?) -> Void
    /// A project, a device, and a new directory's name or an existing directory there.
    /// A device already linked gets the new folder for its new chats.
    let onLinkDevice: (ProjectRecord, String, String, URL?) -> Void
    let onUnlinkDevice: (ProjectRecord, String) -> Void
    let onSetDefaultDevice: (ProjectRecord, String) -> Void
    let onRenameProject: (String, String) -> Void
    let onSetProjectPinned: (String, Bool) -> Void
    let onMoveProject: (String, ProjectMove) -> Void
    let onDeleteProject: (String, Bool) -> Void
    let onSetFolderReferencePaths: (String, [String]) -> Void
    let onCreateChatInProject: (String?) -> Void
    let onShowTrash: () -> Void
    let onConversationAction: (WorkspaceConversationRecord, ConversationMenuAction) -> Void
    let onNoteAction: (WorkspaceNoteRecord, NoteMenuAction) -> Void
    let onUnavailableMutation: (String) -> Void
    /// Opens the Inbox or the bots where a project's contents open.
    let onShowPage: (SidebarWorkspaceContent) -> Void
    let onSelectBot: (BotTarget) -> Void
    let onOpenBotSettings: () -> Void
}

/// The sidebar's actions for the window's life, each calling the window's
/// newest: the sidebar is drawn again only when what it shows changes, and
/// must never act on a past pass of the window.
final class SidebarActionsForwarder {
    private var current: SidebarActions?

    private(set) lazy var actions = SidebarActions(
        onCollapse: { [weak self] in self?.current?.onCollapse($0) },
        onShowNavigation: { [weak self] in self?.current?.onShowNavigation() },
        onUtility: { [weak self] in self?.current?.onUtility($0) },
        onNewBrowserTab: { [weak self] in self?.current?.onNewBrowserTab() },
        onOpenUpdates: { [weak self] in self?.current?.onOpenUpdates() },
        onSelectProject: { [weak self] in self?.current?.onSelectProject($0) },
        onSelectConversation: { [weak self] in self?.current?.onSelectConversation($0) },
        onPrepareConversation: { [weak self] in self?.current?.onPrepareConversation($0) },
        onSelectNote: { [weak self] in self?.current?.onSelectNote($0) },
        onCreateAgent: { [weak self] in self?.current?.onCreateAgent() },
        onCreateNote: { [weak self] in self?.current?.onCreateNote($0) },
        onCreateApp: { [weak self] in self?.current?.onCreateApp($0) },
        onCreateProject: { [weak self] in self?.current?.onCreateProject($0, $1, $2) },
        onLinkDevice: { [weak self] in self?.current?.onLinkDevice($0, $1, $2, $3) },
        onUnlinkDevice: { [weak self] in self?.current?.onUnlinkDevice($0, $1) },
        onSetDefaultDevice: { [weak self] in self?.current?.onSetDefaultDevice($0, $1) },
        onRenameProject: { [weak self] in self?.current?.onRenameProject($0, $1) },
        onSetProjectPinned: { [weak self] in self?.current?.onSetProjectPinned($0, $1) },
        onMoveProject: { [weak self] in self?.current?.onMoveProject($0, $1) },
        onDeleteProject: { [weak self] in self?.current?.onDeleteProject($0, $1) },
        onSetFolderReferencePaths: { [weak self] in self?.current?.onSetFolderReferencePaths($0, $1) },
        onCreateChatInProject: { [weak self] in self?.current?.onCreateChatInProject($0) },
        onShowTrash: { [weak self] in self?.current?.onShowTrash() },
        onConversationAction: { [weak self] in self?.current?.onConversationAction($0, $1) },
        onNoteAction: { [weak self] in self?.current?.onNoteAction($0, $1) },
        onUnavailableMutation: { [weak self] in self?.current?.onUnavailableMutation($0) },
        onShowPage: { [weak self] in self?.current?.onShowPage($0) },
        onSelectBot: { [weak self] in self?.current?.onSelectBot($0) },
        onOpenBotSettings: { [weak self] in self?.current?.onOpenBotSettings() })

    /// The same actions on every pass, after making `actions` the ones they call.
    func forwarding(_ actions: SidebarActions) -> SidebarActions {
        current = actions
        return self.actions
    }

    /// Lets go of the window's closures, which hold the view that holds this box.
    func forget() { current = nil }
}

/// The chat the window shows, as the sidebar's rows see it: each row asks
/// whether it is that chat, and choosing another draws again only the two
/// rows whose answer changes, not the sidebar.
@MainActor final class SidebarSelection {
    @Observable final class Mark {
        var isSelected = false
    }

    private(set) var conversationID: String?
    private var marks: [String: Mark] = [:]

    func isSelected(_ conversationID: String) -> Bool {
        mark(conversationID).isSelected
    }

    func select(_ conversationID: String?) {
        guard conversationID != self.conversationID else { return }
        if let previous = self.conversationID { marks[previous]?.isSelected = false }
        self.conversationID = conversationID
        if let conversationID { marks[conversationID]?.isSelected = true }
    }

    private func mark(_ conversationID: String) -> Mark {
        if let mark = marks[conversationID] { return mark }
        let mark = Mark()
        mark.isSelected = conversationID == self.conversationID
        marks[conversationID] = mark
        return mark
    }
}

/// A row that reads whether its chat is the one the window shows.
struct SidebarSelectedRow<Content: View>: View {
    let selection: SidebarSelection
    let conversationID: String
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(selection.isSelected(conversationID))
    }
}

/// Drawn again only when what it shows changes: its actions, which it does
/// not compare, are the window's forwarded ones (`SidebarActionsForwarder`).
struct SidebarRail: View, Equatable {
    let model: ApplicationModel
    let side: SidebarSide
    let page: SidebarPage
    let style: SidebarStyle
    let adaptiveExpanded: Bool
    let agents: [WorkspaceAgent]
    /// This machine first, then the others.
    let machines: [Machine]
    /// In sidebar order, each with its folders on its devices.
    let projects: [ProjectRecord]
    let conversations: [WorkspaceConversationRecord]
    let notes: [WorkspaceNoteRecord]
    let apps: [WorkspaceNoteRecord]
    let runningConversationIDs: Set<String>
    let selectedProjectID: String?
    let selection: SidebarSelection
    let selectedNoteID: String?
    let bots: BotsStore
    let selectedBotTarget: BotTarget?
    /// What the content-rail page lists: a project's contents, the Inbox or the bots.
    let workspaceContent: SidebarWorkspaceContent
    /// The content-rail page on screen, whose row is selected.
    let shownPage: SidebarWorkspaceContent?
    let destination: WindowDestination
    @AppStorage(AgentDisclosureStore.storageKey) private var agentDisclosureRaw = "[]"
    let actions: SidebarActions

    nonisolated static func == (lhs: SidebarRail, rhs: SidebarRail) -> Bool {
        lhs.model === rhs.model && lhs.side == rhs.side && lhs.page == rhs.page && lhs.style == rhs.style
            && lhs.adaptiveExpanded == rhs.adaptiveExpanded && lhs.agents == rhs.agents && lhs.machines == rhs.machines
            && lhs.projects == rhs.projects
            && lhs.conversations == rhs.conversations && lhs.notes == rhs.notes && lhs.apps == rhs.apps
            && lhs.runningConversationIDs == rhs.runningConversationIDs && lhs.selectedProjectID == rhs.selectedProjectID
            && lhs.selection === rhs.selection && lhs.selectedNoteID == rhs.selectedNoteID && lhs.bots === rhs.bots
            && lhs.selectedBotTarget == rhs.selectedBotTarget && lhs.workspaceContent == rhs.workspaceContent
            && lhs.shownPage == rhs.shownPage && lhs.destination == rhs.destination
    }

    var body: some View {
        Group {
            switch page {
            case .navigation:
                navigationPage
            case .workspace:
                // Single shows a content page in place of navigation, so it keeps
                // navigation's bottom bar.
                VStack(spacing: 0) {
                    switch workspaceContent {
                    case .project: projectPage
                    case .inbox: inboxPage
                    case .bots: botsPage
                    }
                    if style == .single {
                        SidebarUtilityBar(model: model, destination: destination, actions: actions)
                    }
                }
            }
        }
        .environment(\.sidebarForeground, WovenPalette.foreground)
        .foregroundStyle(WovenPalette.foreground)
        .tint(WovenPalette.foreground)
        .sidebarDragRail(side.rawValue)
    }

    private var navigationPage: some View {
        SidebarNavigationPage(
            model: model,
            side: side,
            agents: agents,
            machines: machines,
            folders: folders,
            projects: projects,
            conversations: conversations,
            notes: notes,
            apps: apps,
            runningConversationIDs: runningConversationIDs,
            selectedProjectID: selectedProjectID,
            selection: selection,
            workspaceContent: workspaceContent,
            shownPage: shownPage,
            destination: destination,
            agentDisclosureRaw: $agentDisclosureRaw,
            onCollapse: adaptiveExpanded ? nil : { actions.onCollapse(side) },
            actions: actions
        )
    }

    private var onBack: (() -> Void)? { style == .split ? nil : actions.onShowNavigation }

    /// Every project's folders.
    private var folders: [WorkspaceFolderRecord] { projects.flatMap(\.folders) }

    private var selectedProject: ProjectRecord? {
        guard let selectedProjectID else { return nil }
        return projects.first { $0.id == selectedProjectID }
    }

    private var projectPage: some View {
        let projectID = selectedProject?.id
        return SidebarProjectPage(
            model: model,
            project: selectedProject,
            side: side,
            title: selectedProject?.name ?? "All projects",
            showsNew: !adaptiveExpanded,
            onNew: { mode in
                switch mode {
                case .chats: actions.onCreateChatInProject(projectID)
                case .notes: actions.onCreateNote(projectID)
                case .apps: actions.onCreateApp(projectID)
                }
            },
            conversations: scopedConversations,
            allConversations: conversations,
            notes: scoped(notes),
            apps: scoped(apps),
            projects: projects,
            selectedNoteID: selectedNoteID,
            runningConversationIDs: runningConversationIDs,
            agents: agents,
            machines: machines,
            folders: folders,
            contentScopeID: selectedProjectID,
            selection: selection,
            onCollapse: { actions.onCollapse(side) },
            onBack: onBack,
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
            projects: projects,
            folders: folders,
            selection: selection,
            selectedBotTarget: destination == .workspace ? selectedBotTarget : nil,
            showsNew: !adaptiveExpanded,
            onCollapse: { actions.onCollapse(side) },
            onBack: onBack,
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
            actions: actions
        )
    }

    /// A project's chats, in any of its folders; All projects, or a project that is
    /// gone, lists every one.
    private var scopedConversations: [WorkspaceConversationRecord] {
        guard let folderIDs = selectedProject?.folderIDs else { return conversations }
        return conversations.filter { $0.folderID.map(folderIDs.contains) ?? false }
    }

    /// A project's notes or apps; All projects, or a project that is gone, lists every one.
    private func scoped(_ documents: [WorkspaceNoteRecord]) -> [WorkspaceNoteRecord] {
        guard let id = selectedProject?.id else { return documents }
        return documents.filter { $0.projectID == id }
    }

}

struct SidebarNavigationPage: View {
    @Environment(\.wovenTheme) private var theme
    let model: ApplicationModel
    let side: SidebarSide
    let agents: [WorkspaceAgent]
    /// This machine first, then the others.
    let machines: [Machine]
    let folders: [WorkspaceFolderRecord]
    let projects: [ProjectRecord]
    let conversations: [WorkspaceConversationRecord]
    let notes: [WorkspaceNoteRecord]
    let apps: [WorkspaceNoteRecord]
    let runningConversationIDs: Set<String>
    let selectedProjectID: String?
    let selection: SidebarSelection
    let workspaceContent: SidebarWorkspaceContent
    let shownPage: SidebarWorkspaceContent?
    let destination: WindowDestination
    @Binding var agentDisclosureRaw: String
    let onCollapse: (() -> Void)?
    let actions: SidebarActions

    @State private var presentedDetailsID: String?
    @State private var recentsOpen = true
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()
    @State private var creatingProject = false
    @State private var renamingProjectID: String?
    @State private var renamedProjectName = ""
    @State private var deletingProject: ProjectRecord?
    @State private var editingDevicesProjectID: String?

    var body: some View {
        VStack(spacing: 0) {
            railHeader
                // Its buttons' names show over the list below.
                .zIndex(1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    topActions
                    projectsSection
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
            SidebarUtilityBar(model: model, destination: destination, actions: actions)
        }
    }

    /// Laid out as a content-rail page's header: the buttons in the same band, the
    /// title on the same line. Inbox starts right below the band, as far below the logo
    /// as Projects starts below Bots.
    private var railHeader: some View {
        // No gaps but the spacer's, so the title fits beside three buttons.
        HStack(alignment: .top, spacing: 0) {
            HStack(spacing: SidebarHeaderMetrics.titleGap) {
                // Overhangs the title's 16-point line rather than making it taller.
                WovenMark(height: 18)
                    .padding(.vertical, -1)
                Text("Woven Matter")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .layoutPriority(1)
            // Its line where a page title's is; the logo on the rows' icon line.
            .padding(.top, SidebarHeaderMetrics.titleTop)
            .padding(.leading, 8)
            Spacer(minLength: SidebarHeaderMetrics.titleGap)
            HStack(spacing: SidebarHeaderMetrics.buttonGap) {
                newChatButton
                newNoteButton
                collapseButton
            }
        }
        .padding(.horizontal, SidebarHeaderMetrics.side)
        .padding(.top, SidebarHeaderMetrics.top)
        // 13 points of clear space from the logo to Inbox, as from Bots to Projects.
        .padding(.bottom, 1)
    }

    /// A new chat in the project chosen from its menu, or in none. The sidebar stays
    /// where it is.
    private var newChatButton: some View {
        RailHeaderNewButton(help: "New chat", projects: projects) {
            actions.onCreateChatInProject($0)
        }
    }

    /// A new note in the project chosen from its menu, or in none.
    private var newNoteButton: some View {
        RailHeaderNewButton(glyph: ProjectListMode.notes.newGlyph, help: "New note", projects: projects) {
            actions.onCreateNote($0)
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

    /// The pages that open in the content rail.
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

    /// All projects, New project, the projects and Trash, under a Projects heading that collapses like Recents.
    private var projectsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            DisclosureHeading(title: "Projects", expanded: agentSectionExpanded(AgentDisclosureKey.projects)) {
                AgentDisclosureStore.toggle(AgentDisclosureKey.projects, in: &agentDisclosureRaw)
            }
            if agentSectionExpanded(AgentDisclosureKey.projects) {
                allProjectsRow
                newProjectRow
                let ordered = ProjectRecord.split(projects)
                let counts = projectContentCounts
                ForEach(ordered.pinned) { project in
                    projectRow(project, sectionProjects: ordered.pinned, counts: counts[project.id, default: .init()])
                }
                ForEach(ordered.unpinned) { project in
                    projectRow(project, sectionProjects: ordered.unpinned, counts: counts[project.id, default: .init()])
                }
                trashRow
            }
        }
        .padding(.bottom, 3)
    }

    private func agentSectionExpanded(_ key: String) -> Bool {
        AgentDisclosureStore.isExpanded(key, in: agentDisclosureRaw)
    }

    private var newProjectRow: some View {
        RailRow(icon: .plus, title: "New project", hoverID: "project:create") {
            creatingProject = true
        }
        .popover(isPresented: $creatingProject, arrowEdge: .trailing) {
            NewProjectPopover(
                workspace: model.workspace,
                machines: machines,
                onCancel: { creatingProject = false },
                onCreate: { name, machineID, externalRoot in
                    creatingProject = false
                    actions.onCreateProject(name, machineID, externalRoot)
                }
            )
        }
    }

    private var allProjectsRow: some View {
        RailRow(
            icon: .folderOpen, title: "All projects", hoverID: "project:all",
            selected: workspaceContent == .project && selectedProjectID == nil
        ) { actions.onSelectProject(nil) }
        // A note or chat dropped here leaves its project, as Move to → No project does.
        .dropTarget(projectDropTarget(nil, section: []))
    }

    private var trashRow: some View {
        RailRow(icon: .trash, title: "Trash", hoverID: "navigation:trash") {
            actions.onShowTrash()
        }
    }

    /// A dragged note or app, which every project row and All projects accept.
    private func movableNote(_ id: String) -> WorkspaceNoteRecord? {
        model.workspace.workspaceOverview?.notes.first { $0.id == id }
    }

    /// A dragged chat, which every project row and All projects accept as Move to does.
    private func movableChat(_ id: String) -> WorkspaceConversationRecord? {
        model.workspace.workspaceOverview?.conversations.first { $0.id == id }
    }

    /// Move to's move for the chat into the project, or no project, on the device it
    /// is on; nil where it is already, or where the project has no folder on that device.
    private func chatMove(_ chat: WorkspaceConversationRecord, to project: ProjectRecord?) -> ConversationMenuAction? {
        guard chat.runtimeKind != nil,
              model.workspace.project(containing: chat.folderID)?.id != project?.id else { return nil }
        guard let project else { return .move(machineID: chat.machineID, folderID: nil) }
        return project.current(on: chat.machineID).map { .move(machineID: chat.machineID, folderID: $0.id) }
    }

    /// A project's row, or All projects with nil: a note, app or chat moves into it as
    /// Move to does, and another project in its section reorders around it.
    private func projectDropTarget(_ project: ProjectRecord?, section: [ProjectRecord]) -> DropTarget {
        DropTarget { item in
            switch item {
            case .note, .conversation: .into
            case .project(let id): project != nil && id != project?.id && section.contains { $0.id == id } ? .reorder : nil
            default: nil
            }
        } resolve: { item, placement in
            switch item {
            case .note(let id):
                guard let note = movableNote(id), note.projectID != project?.id else { return nil }
                return { actions.onNoteAction(note, .moveToProject(project?.id)); return nil }
            case .conversation(let id):
                guard let chat = movableChat(id), let move = chatMove(chat, to: project) else { return nil }
                return { actions.onConversationAction(chat, move); return nil }
            case .project(let id):
                guard let project, section.map(\.id).moving(id, to: project.id, placement) != nil else { return nil }
                return { actions.onMoveProject(id, placement == .before ? .before(project.id) : .after(project.id)); return nil }
            default:
                return nil
            }
        }
    }

    private func projectRow(
        _ project: ProjectRecord,
        sectionProjects: [ProjectRecord],
        counts: ProjectContentCounts
    ) -> some View {
        let index = sectionProjects.firstIndex(where: { $0.id == project.id })
        let canMoveUp = index.map { $0 > 0 } ?? false
        let canMoveDown = index.map { $0 < sectionProjects.count - 1 } ?? false
        let selected = workspaceContent == .project && selectedProjectID == project.id
        return HStack(spacing: 0) {
            RailRow(
                icon: selected ? .folderOpen : .folder,
                title: project.name,
                hoverID: "project:\(project.id)",
                trailing: "\(counts.total)",
                showsPin: project.isPinned,
                selected: selected,
                pinMenuTitle: project.isPinned ? "Unpin" : "Pin",
                onTogglePin: { actions.onSetProjectPinned(project.id, !project.isPinned) },
                moveUpTitle: "Move up",
                moveUpEnabled: canMoveUp,
                onMoveUp: { actions.onMoveProject(project.id, .up) },
                moveDownTitle: "Move down",
                moveDownEnabled: canMoveDown,
                onMoveDown: { actions.onMoveProject(project.id, .down) },
                renameMenuTitle: "Rename",
                onRename: {
                    renamedProjectName = project.name
                    renamingProjectID = project.id
                },
                exportMenuTitle: "Export content",
                onExport: { actions.onUnavailableMutation("Project export") },
                referenceMenuTitle: "Devices…",
                onManageReferences: { editingDevicesProjectID = project.id },
                destructiveMenuTitle: "Remove project…",
                onDelete: { deletingProject = project },
                details: .project(ProjectHoverDetails(project: project, machines: machines, counts: counts)),
                presentedDetailsID: $presentedDetailsID
            ) {
                actions.onSelectProject(project.id)
            }
        }
        .movable(.project(project.id), target: projectDropTarget(project, section: sectionProjects))
        .popover(
            isPresented: Binding(
                get: { renamingProjectID == project.id },
                set: { presented in
                    if !presented, renamingProjectID == project.id {
                        renamingProjectID = nil
                    }
                }
            ),
            arrowEdge: .trailing
        ) {
            ProjectNamePopover(
                title: "Rename project",
                actionTitle: "Rename",
                name: $renamedProjectName,
                onCancel: { renamingProjectID = nil },
                onCommit: {
                    let name = renamedProjectName.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    )
                    guard !name.isEmpty else { return }
                    renamingProjectID = nil
                    actions.onRenameProject(project.id, name)
                }
            )
        }
        .popover(isPresented: Binding(
            get: { editingDevicesProjectID == project.id },
            set: { if !$0, editingDevicesProjectID == project.id { editingDevicesProjectID = nil } }
        ), arrowEdge: .trailing) {
            ProjectDevicesPopover(
                project: project,
                store: model.workspace,
                machines: machines,
                onClose: { editingDevicesProjectID = nil },
                onLink: { actions.onLinkDevice(project, $0, $1, $2) },
                onUnlink: { actions.onUnlinkDevice(project, $0) },
                onMakeDefault: { actions.onSetDefaultDevice(project, $0) },
                onSetReferencePaths: actions.onSetFolderReferencePaths
            )
        }
        .confirmationDialog(
            "Remove \(project.name)?",
            isPresented: Binding(
                get: { deletingProject?.id == project.id },
                set: { if !$0 { deletingProject = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove project only", role: .destructive) {
                deletingProject = nil
                actions.onDeleteProject(project.id, false)
            }
            if project.folders.contains(where: \.managedRoot) {
                Button(project.folders.count > 1 ? "Delete project and directories" : "Delete project and directory",
                       role: .destructive) {
                    deletingProject = nil
                    actions.onDeleteProject(project.id, true)
                }
            }
            Button("Cancel", role: .cancel) { deletingProject = nil }
        } message: {
            let made = project.folders.filter(\.managedRoot).compactMap(\.rootPath)
            if made.isEmpty {
                Text("Remove the project from Woven. Its directories, files, chats and notes are preserved.")
            } else {
                Text("Remove the project from Woven, or also delete the directories Woven made for it and every file in them: \(made.joined(separator: ", ")). Linked directories are preserved. Chats and notes remain in Woven.")
            }
        }
    }

    private var recentsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            DisclosureHeading(title: "Recents", expanded: recentsOpen) { recentsOpen.toggle() }
            if recentsOpen {
                let items = recentItems
                if items.isEmpty {
                    Text("No recent items")
                        .font(.system(size: 12))
                        .foregroundStyle(WovenPalette.foreground)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                } else {
                    let agentsByID = Dictionary(agents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    let machinesByID = Dictionary(machines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    let foldersByID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    let timeContext = ListTimeContext.current
                    ForEach(items) { item in
                        switch item {
                        case .conversation(let conversation):
                            SidebarSelectedRow(selection: selection, conversationID: conversation.id) { selected in
                                RailRow(
                                    icon: .messageSquare,
                                    title: conversation.title,
                                    hoverID: "recent-conversation:\(conversation.id)",
                                    selected: selected,
                                    isRunningConversation: runningConversationIDs.contains(conversation.id),
                                    conversationID: conversation.id,
                                    isUnread: conversation.unread,
                                    details: .conversation(ListPresentationCache.shared.presentation(
                                        for: conversation,
                                        agent: conversation.agentID.flatMap { agentsByID[$0] },
                                        machine: machinesByID[conversation.machineID],
                                        foldersByID: foldersByID,
                                        timeContext: timeContext
                                    )),
                                    presentedDetailsID: $presentedDetailsID,
                                    onPress: { actions.onPrepareConversation($0 ? conversation.id : nil) }
                                ) {
                                    actions.onSelectConversation(conversation.id)
                                }
                                .modifier(ConversationContextMenu(
                                    conversation: conversation,
                                    isRunning: runningConversationIDs.contains(conversation.id),
                                    onAction: actions.onConversationAction
                                ))
                            }
                            .movable(.conversation(conversation.id), draggable: conversation.runtimeKind != nil)
                        case .note(let note):
                            RailRow(
                                icon: .fileText,
                                title: note.displayTitle,
                                hoverID: "recent-note:\(note.id)",
                                details: .document(DocumentHoverDetails(document: note, projects: projects)),
                                presentedDetailsID: $presentedDetailsID
                            ) {
                                actions.onSelectNote(note.id)
                            }
                            .modifier(NoteContextMenu(
                                note: note,
                                projectChoices: projects,
                                projectID: note.projectID,
                                onMoveToProject: { actions.onNoteAction(note, .moveToProject($0)) },
                                onAction: actions.onNoteAction
                            ))
                            .movable(.note(note.id))
                        }
                    }
                }
            }
        }
    }

    /// The chats, notes and apps in each project, by the project's id. A chat counts
    /// whichever device's folder it is in.
    private var projectContentCounts: [String: ProjectContentCounts] {
        let projectOf = Dictionary(folders.map { ($0.id, $0.projectID) }, uniquingKeysWith: { first, _ in first })
        var counts: [String: ProjectContentCounts] = [:]
        for conversation in conversations {
            if let projectID = conversation.folderID.flatMap({ projectOf[$0] }) {
                counts[projectID, default: .init()].chats += 1
            }
        }
        for projectID in notes.compactMap(\.projectID) {
            counts[projectID, default: .init()].notes += 1
        }
        for projectID in apps.compactMap(\.projectID) {
            counts[projectID, default: .init()].apps += 1
        }
        return counts
    }

    /// The newest chats and notes.
    private var recentItems: [RecentItem] {
        let items = conversations.map(RecentItem.conversation) + notes.map(RecentItem.note)
        return Array(items.sorted { $0.ranksBefore($1) }.prefix(50))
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
    var title = "New project"
    var namePrompt = "Project name"
    let onCancel: () -> Void
    let onCreate: (String, String, URL?) -> Void
    @State private var name: String
    @State private var linksExistingDirectory = false
    @State private var externalRoot: URL?
    @State private var browsingMachine = false
    @FocusState private var nameFocused: Bool

    init(workspace: WorkspaceStore, machine: Machine?, title: String = "New project",
         name: String = "", namePrompt: String = "Project name", onCancel: @escaping () -> Void,
         onCreate: @escaping (String, String, URL?) -> Void) {
        self.workspace = workspace
        self.machine = machine
        self.title = title
        self.namePrompt = namePrompt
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
                    deviceName: otherMachine.name,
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
            Text(machine?.name ?? "")
                .font(.system(size: 11.5))
                .foregroundStyle(WovenPalette.mutedForeground)
            if machine != nil {
                Picker("Directory", selection: $linksExistingDirectory) {
                    Text("Create new").tag(false)
                    Text("Link existing").tag(true)
                }
                .pickerStyle(.segmented)
            }
            TextField(namePrompt, text: $name)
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
                Text("Woven uses this directory as the project's folder on this device. Existing files are preserved.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
            } else {
                Text("Creates a blank directory on this device. Later renaming changes only its name in Woven.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.mutedForeground)
            }
            if !ownerIsAvailable {
                Text("Connect this device first.")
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
            Text("Additional locations on this device are available to its sessions. Linking does not read project instruction files. Unlinking does not revoke operating system permissions.")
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
                    TextField("Absolute path on this device", text: $newPath)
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

/// A project's chats, notes or apps, as its switch shows: a header with New and the
/// filter, the switch, the search field, then the list.
/// The pages that fill the window, as icons along the bottom of the rail.
struct SidebarUtilityBar: View {
    @Environment(\.wovenTheme) private var theme
    let model: ApplicationModel
    let destination: WindowDestination
    let actions: SidebarActions

    var body: some View {
        // No gaps, so Update still fits between the insets beside the other six.
        HStack(spacing: 0) {
            utilityButton(.settings, glyph: .settings, title: "Settings")
            utilityButton(.library, glyph: .libraryBig, title: "Library")
            utilityButton(.scheduledTasks, glyph: .calendarClock, title: "Scheduled tasks")
            utilityButton(.databases, glyph: .database, title: "Databases")
            utilityButton(.usage, glyph: .barChart, title: "Usage")
            Button(action: actions.onNewBrowserTab) {
                LucideIcon(glyph: .globe, size: 14)
                    .foregroundStyle(WovenPalette.foreground)
                    .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
            }
            .buttonStyle(WovenIconButtonStyle())
            .help("New browser tab")
            .accessibilityLabel("New browser tab")
            Spacer(minLength: 0)
            // Only while the Updates page offers an update, at the bar's other end.
            if model.updates.updateOffered {
                Button(action: actions.onOpenUpdates) {
                    LucideIcon(glyph: .circleArrowUp, size: 14)
                        .foregroundStyle(WovenPalette.foreground)
                        .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
                }
                .buttonStyle(WovenIconButtonStyle())
                .help("Update")
                .accessibilityLabel("Update")
            }
        }
        .task { model.updates.loadIfNeeded() }
        // The header buttons' inset from the card's side, and the same from its bottom.
        .padding(.horizontal, SidebarHeaderMetrics.side)
        .padding(.top, 8)
        .padding(.bottom, SidebarHeaderMetrics.side)
    }

    private func utilityButton(_ target: WindowDestination, glyph: LucideGlyph, title: String) -> some View {
        Button {
            actions.onUtility(target)
        } label: {
            // The New chat button's size and weight.
            LucideIcon(glyph: glyph, size: 14)
                .foregroundStyle(WovenPalette.foreground)
                .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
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
}

struct SidebarProjectPage: View {
    let model: ApplicationModel
    /// The project shown, nil for All projects.
    let project: ProjectRecord?
    let side: SidebarSide
    let title: String
    /// Off when the navigation rail's New buttons are beside the page.
    let showsNew: Bool
    /// A new chat, note or app, as the switch shows.
    let onNew: (ProjectListMode) -> Void
    let conversations: [WorkspaceConversationRecord]
    /// Every chat, in any project: the chats under one of this page's may be elsewhere.
    let allConversations: [WorkspaceConversationRecord]
    let notes: [WorkspaceNoteRecord]
    let apps: [WorkspaceNoteRecord]
    /// The projects Move to project offers for a note or app.
    let projects: [ProjectRecord]
    let selectedNoteID: String?
    let runningConversationIDs: Set<String>
    let agents: [WorkspaceAgent]
    let machines: [Machine]
    let folders: [WorkspaceFolderRecord]
    let contentScopeID: String?
    let selection: SidebarSelection
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let actions: SidebarActions

    @AppStorage("wovenmatter.layout.project-mode") private var modeRaw = ProjectListMode.chats.rawValue
    @State private var query = ""
    @State private var readFilter: ReadFilter?
    @State private var pinnedOpen = true
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()
    @State private var content = RightRailContent.empty
    @State private var conversationDetailCardState = ConversationDetailCardState()
    /// The note or app whose hover card shows.
    @State private var presentedDocumentID: String?
    @State private var editingDevices = false
    @AppStorage(AgentDisclosureStore.storageKey) private var disclosureRaw = "[]"

    var body: some View {
        VStack(spacing: 0) {
            SidebarPageHeader(side: side, onCollapse: onCollapse, onBack: onBack) {
                if let project {
                    // The devices it has folders on; clicking them manages them.
                    Button { editingDevices = true } label: {
                        SidebarPageTitle(title: title, subtitle: subtitle, detail: deviceNames(project))
                    }
                    .buttonStyle(.plain)
                    .help("Devices")
                    .popover(isPresented: $editingDevices, arrowEdge: .bottom) {
                        ProjectDevicesPopover(
                            project: project,
                            store: model.workspace,
                            machines: machines,
                            onClose: { editingDevices = false },
                            onLink: { actions.onLinkDevice(project, $0, $1, $2) },
                            onUnlink: { actions.onUnlinkDevice(project, $0) },
                            onMakeDefault: { actions.onSetDefaultDevice(project, $0) },
                            onSetReferencePaths: actions.onSetFolderReferencePaths
                        )
                    }
                } else {
                    SidebarPageTitle(title: title, subtitle: subtitle)
                }
            } accessory: {
                headerButtons
            }
            // New's name shows over what follows.
            .zIndex(2)
            VStack(spacing: 8) {
                WovenSegmentedSelector(options: ProjectListMode.allCases, selection: modeBinding, compact: true) { $0.title }
                WovenSearchField(text: $query, prompt: "Search \(mode.noun)s")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .zIndex(1)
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
            let allConversations = allConversations
            let agents = agents
            let machines = machines
            let folders = folders
            let query = query
            let readFilter = readFilter
            let previous = content
            let buildTask = Task.detached(priority: .userInitiated) {
                let next = RightRailContent(
                    conversations: conversations,
                    allConversations: allConversations,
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

    private var mode: ProjectListMode {
        ProjectListMode(rawValue: modeRaw) ?? .chats
    }

    private var modeBinding: Binding<ProjectListMode> {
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

    private func deviceNames(_ project: ProjectRecord) -> String {
        project.machineIDs.compactMap { id in machines.first { $0.id == id }?.name }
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
                let ids = content.pinnedChats.map(\.id)
                ForEach(content.pinnedChats) { presentation in
                    managingRow(presentation, pinnedNeighbors: PinnedNeighbors(presentation.id, in: ids),
                                target: pinnedDropTarget(presentation.id, in: ids, as: MovableItem.conversation) { id, neighbor in
                                    guard let conversation = conversations.first(where: { $0.id == id }) else { return }
                                    actions.onConversationAction(conversation, .movePin(neighbor))
                                })
                }
            }
            PinnedSeparator()
        }
        if content.recentChats.isEmpty {
            if content.pinnedChats.isEmpty {
                EmptyListRow(text: query.isEmpty ? "No chats" : "No chats match")
            }
        } else {
            ForEach(content.recentChats) { presentation in
                managingRow(presentation)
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
        // In the order the person gave them, not by activity.
        let pinned = matching.filter(\.isPinned).sorted { PinnedOrder.precedes(($0.pinOrder, $0.id), ($1.pinOrder, $1.id)) }
        let rest = matching.filter { !$0.isPinned }
        if !pinned.isEmpty {
            DisclosureHeading(title: "Pinned", expanded: pinnedOpen) {
                pinnedOpen.toggle()
            }
            if pinnedOpen {
                let ids = pinned.map(\.id)
                ForEach(pinned) { document in
                    documentRow(document, pinnedNeighbors: PinnedNeighbors(document.id, in: ids),
                                target: pinnedDropTarget(document.id, in: ids, as: MovableItem.note) { id, neighbor in
                                    guard let note = documents.first(where: { $0.id == id }) else { return }
                                    actions.onNoteAction(note, .movePin(neighbor))
                                })
                }
            }
            PinnedSeparator()
        }
        if matching.isEmpty {
            EmptyListRow(text: words.isEmpty ? "No \(mode.noun)s" : "No \(mode.noun)s match")
        } else {
            ForEach(rest) { document in documentRow(document) }
        }
    }

    private func documentRow(_ document: WorkspaceNoteRecord, pinnedNeighbors: PinnedNeighbors? = nil,
                             target: DropTarget? = nil) -> some View {
        NoteRow(
            presentation: document.kind == .html
                ? NoteRowPresentation(
                    note: document, kind: document.kind, title: document.displayTitle,
                    preview: document.updatedAt.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ?? ""
                )
                : ListPresentationCache.shared.presentation(for: document),
            details: DocumentHoverDetails(document: document, projects: projects),
            presentedDetailsID: $presentedDocumentID,
            selected: selectedNoteID == document.id,
            projectChoices: projects,
            projectID: document.projectID,
            onMoveToProject: { actions.onNoteAction(document, .moveToProject($0)) },
            pinnedNeighbors: pinnedNeighbors,
            onNoteAction: actions.onNoteAction
        ) {
            actions.onSelectNote(document.id)
        }
        .movable(.note(document.id), target: target)
    }

    private var contentTaskID: RightRailContentTaskID {
        RightRailContentTaskID(
            conversations: conversations,
            allConversations: allConversations,
            scopeID: contentScopeID,
            agents: agents,
            machines: machines,
            folderRevisions: folders.map { "\($0.id):\($0.projectName)" }.joined(separator: ","),
            timeContext: ListTimeContext.current,
            query: query,
            readFilter: readFilter
        )
    }

    /// New (a chat, note or app, as the switch shows), then the filter, in the header.
    @ViewBuilder
    private var headerButtons: some View {
        if showsNew {
            RailHeaderNewButton(glyph: mode.newGlyph, help: "New \(mode.noun) in \(title)") {
                onNew(mode)
            }
        }
        RailFilterButton(isFiltering: readFilter != nil, help: "Filter") {
            RailFilterChoice(title: "All", chosen: readFilter == nil) { readFilter = nil }
            RailFilterChoice(title: "Unread", chosen: readFilter == .unread) { readFilter = .unread }
            RailFilterChoice(title: "Read", chosen: readFilter == .read) { readFilter = .read }
        }
        .disabled(mode != .chats)
    }

    /// A chat's row, then the chats it manages as lines under it while they show;
    /// the open one shows while they are hidden.
    private func managingRow(_ presentation: ConversationRowPresentation,
                             pinnedNeighbors: PinnedNeighbors? = nil, target: DropTarget? = nil) -> some View {
        let lines = content.managedLines[presentation.id] ?? []
        let key = ManagedChatsDisclosure.key(presentation.id)
        // A search shows the lines it kept.
        let expanded = AgentDisclosureStore.isExpanded(key, in: disclosureRaw) || !query.isEmpty
        let disclosure = lines.isEmpty ? nil : ManagedChatsDisclosure(expanded: expanded) { AgentDisclosureStore.toggle(key, in: &disclosureRaw) }
        return VStack(alignment: .leading, spacing: 0) {
            conversationRow(presentation, pinnedNeighbors: pinnedNeighbors, target: target, managedChats: disclosure)
            ForEach(expanded ? lines : lines.filter { selection.isSelected($0.id) }.map(\.alone)) { line in
                ManagedChatLineRow(
                    line: line,
                    selection: selection,
                    isRunning: runningConversationIDs.contains(line.id),
                    onConversationAction: actions.onConversationAction,
                    onPress: { actions.onPrepareConversation($0 ? line.id : nil) }
                ) {
                    actions.onSelectConversation(line.id)
                }
            }
        }
    }

    private func conversationRow(_ presentation: ConversationRowPresentation,
                                 pinnedNeighbors: PinnedNeighbors? = nil, target: DropTarget? = nil,
                                 managedChats: ManagedChatsDisclosure? = nil) -> some View {
        SidebarSelectedRow(selection: selection, conversationID: presentation.id) { selected in
            ConversationRow(
                presentation: presentation,
                selected: selected,
                isRunning: runningConversationIDs.contains(presentation.id),
                detailCardState: $conversationDetailCardState,
                onConversationAction: actions.onConversationAction,
                pinnedNeighbors: pinnedNeighbors,
                managedChats: managedChats,
                onPress: { actions.onPrepareConversation($0 ? presentation.id : nil) }
            ) {
                actions.onSelectConversation(presentation.id)
            }
        }
        .movable(.conversation(presentation.id), target: target)
    }
}

/// The New button in a rail page's header: a new chat, note or app, or a menu of
/// No project and the projects to make one in. Its name shows below it soon after
/// the pointer rests on it.
struct RailHeaderNewButton: View {
    private enum Content {
        case action(() -> Void)
        case projects([ProjectRecord], (String?) -> Void)
    }

    @Environment(\.wovenTheme) private var theme
    private let glyph: LucideGlyph
    private let help: String
    private let content: Content
    @State private var hovered = false
    @State private var hintShown = false
    @State private var hintDelay: Task<Void, Never>?

    init(glyph: LucideGlyph = .squarePen, help: String, action: @escaping () -> Void) {
        self.glyph = glyph
        self.help = help
        content = .action(action)
    }

    /// Opens a menu of No project and `projects`, pinned first as the Projects section
    /// lists them, and makes the new item in the one chosen.
    init(glyph: LucideGlyph = .squarePen, help: String, projects: [ProjectRecord],
         choose: @escaping (String?) -> Void) {
        self.glyph = glyph
        self.help = help
        let ordered = ProjectRecord.split(projects)
        content = .projects(ordered.pinned + ordered.unpinned, choose)
    }

    var body: some View {
        trigger
            .onHover { inside in
                hovered = inside
                if inside {
                    hintDelay = Task {
                        try? await Task.sleep(for: .milliseconds(400))
                        if !Task.isCancelled { hintShown = true }
                    }
                } else {
                    hideHint()
                }
            }
            // An open menu covers the name.
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                hideHint()
            }
            // Lined up with its trailing edge, so it stays inside the rail.
            .overlay(alignment: .topTrailing) {
                if hintShown {
                    RailButtonHint(text: help)
                        .offset(y: size + 4)
                }
            }
            .accessibilityLabel(help)
    }

    @ViewBuilder
    private var trigger: some View {
        switch content {
        case .action(let action):
            Button {
                hideHint()
                action()
            } label: {
                icon
            }
            .buttonStyle(.plain)
        case .projects(let projects, let choose):
            Menu {
                Button("No project") { choose(nil) }
                if !projects.isEmpty {
                    Divider()
                    ForEach(projects) { project in
                        Button(project.name) { choose(project.id) }
                    }
                }
            } label: {
                icon
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
        }
    }

    private var icon: some View {
        LucideIcon(glyph: glyph, size: 14)
            .foregroundStyle(WovenPalette.foreground)
            .frame(width: size, height: size)
            .background(
                hovered ? theme.palette.themeWhisper : .clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var size: CGFloat { SidebarHeaderMetrics.button }

    private func hideHint() {
        hintDelay?.cancel()
        hintDelay = nil
        hintShown = false
    }
}

/// A rail button's name, in a small label under the button.
struct RailButtonHint: View {
    @Environment(\.wovenTheme) private var theme
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(WovenPalette.foreground)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(WovenPalette.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(theme.palette.border.opacity(0.6), lineWidth: 1)
            }
            .shadow(color: WovenPalette.foreground.opacity(0.1), radius: 6, y: 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The filter button of a rail page's header: it opens
/// a popover of choices, each a row with a check while it is chosen.
struct RailFilterButton<Content: View>: View {
    @Environment(\.wovenTheme) private var theme
    let isFiltering: Bool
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
                .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
                .background(
                    isFiltering ? theme.palette.themeSoft : hovered ? theme.palette.themeWhisper : .clear,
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
    let allConversations: [WorkspaceConversationRecord]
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

/// Secondary metadata for chat rows and their detail cards.
struct ConversationListMeta: Equatable, Sendable {
    let agentLabel: String
    let projectLabel: String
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

        let projectLabel: String
        if let folderID = conversation.folderID,
           let folder = foldersByID[folderID] {
            let name = folder.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
            projectLabel = name.isEmpty ? "Untitled project" : name
        } else {
            projectLabel = "All projects"
        }

        return ConversationListMeta(
            agentLabel: agentLabel,
            projectLabel: projectLabel,
            locationLabel: machine?.name ?? "Unknown",
            locationKind: machine?.isThisMachine == false ? .otherMachine : .thisMachine,
            runtimeLabel: runtime?.displayName ?? conversation.runtimeName,
            runtimeKind: runtime
        )
    }
}

enum ConversationLocationKind: Equatable, Sendable {
    /// This machine.
    case thisMachine
    /// Another machine.
    case otherMachine

    var glyph: LucideGlyph {
        switch self {
        case .thisMachine:
            .panelsTopLeft
        case .otherMachine:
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
        details.append("Project \(meta.projectLabel)")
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
    static let empty = RightRailContent(pinnedChats: [], recentChats: [], managedLines: [:])

    let pinnedChats: [ConversationRowPresentation]
    let recentChats: [ConversationRowPresentation]
    /// The chats each row's chat manages, drawn as lines under it, by its id.
    let managedLines: [String: [ManagedChatLine]]

    private init(pinnedChats: [ConversationRowPresentation], recentChats: [ConversationRowPresentation],
                 managedLines: [String: [ManagedChatLine]]) {
        self.pinnedChats = pinnedChats
        self.recentChats = recentChats
        self.managedLines = managedLines
    }

    /// A chat the page lists is a row of its own unless a chat it lists manages
    /// it; the chats a row's chat manages, in any project, are lines under it.
    /// The search and filter keep a row whose chat or a line under it passes.
    init(
        conversations: [WorkspaceConversationRecord],
        allConversations: [WorkspaceConversationRecord],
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
        var managedLines: [String: [ManagedChatLine]] = [:]

        func passes(_ conversation: WorkspaceConversationRecord) -> Bool {
            guard readFilter?.includes(unread: conversation.unread) != false else { return false }
            guard !query.isEmpty else { return true }
            let meta = ConversationListMeta.resolve(
                conversation: conversation,
                agent: conversation.agentID.flatMap { agentsByID[$0] },
                machine: machinesByID[conversation.machineID],
                foldersByID: foldersByID
            )
            return conversation.title.localizedCaseInsensitiveContains(query)
                || (conversation.lastMessagePreview?.localizedCaseInsensitiveContains(query) ?? false)
                || meta.agentLabel.localizedCaseInsensitiveContains(query)
                || meta.projectLabel.localizedCaseInsensitiveContains(query)
        }

        let tree = ManagedChatTree(all: allConversations)
        let roots = tree.roots(of: conversations) { $0.isPinned }
        let rootIDs = Set(roots.map(\.id))
        for conversation in roots {
            if Task.isCancelled { break }
            let lines = tree.lines(under: conversation.id, excluding: rootIDs, include: passes)
            guard passes(conversation) || !lines.isEmpty else { continue }
            if !lines.isEmpty { managedLines[conversation.id] = lines }

            let agent = conversation.agentID.flatMap { agentsByID[$0] }
            let machine = machinesByID[conversation.machineID]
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

        // In the order the person gave them, not by activity.
        self.pinnedChats = pinnedChats.sorted {
            PinnedOrder.precedes(($0.conversation.pinOrder, $0.id), ($1.conversation.pinOrder, $1.id))
        }
        self.recentChats = recentChats
        self.managedLines = managedLines
    }
}

enum ListTimeContext {
    static var current: String {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: Date()).timeIntervalSinceReferenceDate
        return "\(day):\(calendar.timeZone.identifier):\(Locale.current.identifier)"
    }
}

/// The header of the page a folder, the Inbox or the bots open in.
struct SidebarPageHeader<Heading: View, Accessory: View>: View {
    let side: SidebarSide
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    @ViewBuilder let heading: Heading
    /// Its own buttons, before Hide sidebar when the page has a back button.
    @ViewBuilder let accessory: Accessory

    /// The buttons in one band at the top, the title's first line level with the
    /// navigation rail's, and what follows starting 8 points below the heading.
    var body: some View {
        HStack(alignment: .top, spacing: SidebarHeaderMetrics.titleGap) {
            navigationButton
            heading
                .padding(.top, SidebarHeaderMetrics.titleTop)
                .padding(.bottom, SidebarHeaderMetrics.belowHeading)
            Spacer(minLength: 0)
            HStack(spacing: SidebarHeaderMetrics.buttonGap) {
                accessory
                if onBack != nil {
                    collapseButton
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
            // Holding a drag over it opens the projects to drop it on.
            .dragSpringLoaded(onBack)
            .help("Back to navigation")
            .accessibilityLabel("Back to navigation")
        } else {
            Button(action: onCollapse) {
                LucideIcon(glyph: .rightCollapse, size: 18)
                    .frame(width: SidebarHeaderMetrics.button, height: SidebarHeaderMetrics.button)
            }
            .buttonStyle(WovenIconButtonStyle())
            .help("Hide sidebar")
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
        @ViewBuilder heading: () -> Heading
    ) {
        self.init(side: side, onCollapse: onCollapse, onBack: onBack, heading: heading) {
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
    /// Between adjacent header buttons.
    static let buttonGap: CGFloat = 4
    /// Between a button or the logo and the title.
    static let titleGap: CGFloat = 8
    /// From the band's top to the title's line: its first line level in both rails.
    static let titleTop: CGFloat = 3
    /// From the heading's last line to what follows the header.
    static let belowHeading: CGFloat = 8
}
