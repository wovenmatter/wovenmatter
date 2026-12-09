import SwiftUI
import WovenProtocol

/// What a project's page lists, as the Mac's does.
enum ProjectSection: String, CaseIterable {
    case chats, notes, apps

    var title: String { rawValue.capitalized }

    /// The kind of note or app it lists; nil for chats.
    var kind: NoteArtifactKind? {
        switch self {
        case .chats: nil
        case .notes: .note
        case .apps: .html
        }
    }
}

/// One project, or All projects when `projectID` is nil: the Mac's Chats,
/// Notes and Apps switch, a search field, then what the switch shows, pinned
/// first. New makes one in the project: a chat on one of its devices, or a
/// note or app.
struct ProjectPage: View {
    @Bindable var model: MobileModel
    let projectID: String?
    @State private var actions = HomeItemActions()
    @State private var section = ProjectSection.chats
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    private var app: ApplicationModel { model.app }
    private var places: HomePlaces { HomePlaces(model: model) }
    private var menus: HomeMenus { HomeMenus(model: model, actions: actions) }
    private var project: ProjectRecord? { app.workspace.project(id: projectID) }

    var body: some View {
        List {
            if projectID == nil || project != nil { contents }
        }
        .homeList()
        .refreshable { await app.workspace.refresh() }
        .mobilePageSurface()
        .navigationTitle(projectID == nil ? "All projects" : project?.name ?? "")
        .navigationSubtitle(project.map { $0.machineIDs.map(places.title).joined(separator: ", ") } ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { addMenu }
            if let project {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu { menus.project(project) } label: {
                        Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("Project actions")
                    .accessibilityIdentifier("project-actions")
                }
            }
        }
        .homeItemPrompts(actions, model: model)
        // Removed here or on another device: back to where it was opened from.
        .onChange(of: projectID != nil && project == nil) { _, gone in if gone { dismiss() } }
    }

    // MARK: Contents

    @ViewBuilder private var contents: some View {
        WovenSegmentedSelector(options: ProjectSection.allCases, selection: $section) { $0.title }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .homeRow()
            .accessibilityIdentifier("project-section")
        WovenSearchField(text: $search, prompt: "Search \(section.rawValue)")
            .textInputAutocapitalization(.never)
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
            .homeRow()
            .accessibilityIdentifier("project-search")
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = { (title: String) in query.isEmpty || title.localizedCaseInsensitiveContains(query) }
        let overview = places.overview
        if let kind = section.kind {
            let rows = places.sorted(overview.notes.filter {
                $0.kind == kind && (projectID == nil || $0.projectID == projectID) && matches($0.displayTitle)
            })
            if rows.isEmpty { empty(query) }
            ForEach(rows) { artifactRow($0) }
        } else {
            let rows = chats(overview, matches)
            if rows.isEmpty { empty(query) }
            ForEach(rows) { chatRow($0) }
        }
    }

    private func empty(_ query: String) -> some View {
        HomeCaption(query.isEmpty ? "No \(section.rawValue)" : "No matches").homeRow()
    }

    private func chats(_ overview: WorkspaceOverview, _ matches: (String) -> Bool) -> [WorkspaceConversationRecord] {
        let folderIDs = project?.folderIDs
        return places.sorted(overview.conversations.filter { chat in
            (projectID == nil || chat.folderID.map { folderIDs?.contains($0) == true } == true) && matches(chat.title)
        })
    }

    private func chatRow(_ chat: WorkspaceConversationRecord) -> some View {
        HomeChatRow(conversation: chat, subtitle: places.place(of: chat)) { model.open(sessionID: chat.id) }
            .contextMenu { menus.chat(chat) }
            .swipeActions(edge: .trailing) { menus.chatSwipes(chat) }
            .swipeActions(edge: .leading) { menus.chatPin(chat) }
            .homeRow()
    }

    private func artifactRow(_ note: WorkspaceNoteRecord) -> some View {
        HomeArtifactRow(note: note, subtitle: Self.line(note.preview) ?? note.kind.displayName) { model.open(artifactID: note.id) }
            .contextMenu { menus.artifact(note) }
            .swipeActions(edge: .trailing) { menus.artifactSwipes(note) }
            .swipeActions(edge: .leading) { menus.artifactPin(note) }
            .homeRow()
    }

    /// The first line of a preview, or nil for none.
    private static func line(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces)
        return line?.isEmpty == false ? line : nil
    }

    // MARK: New

    @ViewBuilder private var addMenu: some View {
        Menu {
            if let project {
                ForEach(project.machineIDs, id: \.self) { machineID in
                    if let folder = project.current(on: machineID) { newChats(on: machineID, in: folder) }
                }
            } else {
                Menu {
                    NewChatMenuItems(model: model)
                } label: {
                    Label("New Chat", glyph: .squarePen)
                }
            }
            Section {
                NewArtifactMenuItems { actions.createArtifact($0, projectID: projectID, model: model) }
            }
        } label: {
            Image(LucideGlyph.plus.rawValue).renderingMode(.template).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(project.map { "New in \($0.name)" } ?? "New")
        .accessibilityIdentifier("project-add")
    }

    /// New Chat in the project's folder on one device: Quick Chat on this one,
    /// the device's agents on another, off while it is offline.
    private func newChats(on machineID: String, in folder: WorkspaceFolderRecord) -> some View {
        let reachable = places.isReachable(machineID)
        let title = "New Chat · " + places.title(of: machineID)
        return Section(reachable ? title : title + " · Offline") {
            if places.isDevice(machineID) {
                Button { model.newChat(ChatTarget(runtime: .piDurable, machineID: nil, folderID: folder.id)) } label: {
                    Label { Text("Quick Chat") } icon: { harnessImage(.defaultAgent) }
                }
                .accessibilityIdentifier("project-new-chat-quick-chat")
            } else {
                let agents = app.workspace.agents(on: machineID)
                // A section with nothing in it would not show at all.
                if agents.isEmpty {
                    Button(reachable ? "No agents" : "Chats start here when it is back") {}.disabled(true)
                }
                ForEach(agents) { agent in
                    Button { model.newChat(ChatTarget(runtime: agent.runtimeKind.runtime, machineID: machineID, folderID: folder.id)) } label: {
                        Label { Text(agent.displayName) } icon: { harnessImage(agent.runtimeKind) }
                    }
                    .disabled(!reachable)
                    .accessibilityIdentifier("project-new-chat-\(agent.id)")
                }
            }
        }
    }
}
