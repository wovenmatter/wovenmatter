import SwiftUI
import WovenProtocol

/// What a project's page lists, as the Mac's does.
enum ProjectSection: String, CaseIterable {
    case chats, notes, apps

    var title: String { rawValue.capitalized }

    var noun: String { String(rawValue.dropLast()) }

    /// New's icon, as the Mac's: the square and pen for a chat, the page and
    /// pen for a note, the lines and pen for an app.
    var newGlyph: LucideGlyph {
        switch self {
        case .chats: .squarePen
        case .notes: .filePenLine
        case .apps: .textPen
        }
    }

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
/// first. New makes one of what the switch shows, in the project.
struct ProjectPage: View {
    @Bindable var model: MobileModel
    let projectID: String?
    @State private var actions = HomeItemActions()
    /// What the switch shows, kept between projects.
    @AppStorage("wovenmatter.layout.project-mode") private var section = ProjectSection.chats
    @State private var search = ""
    /// The chats the filter shows: unread, read, or every one.
    @State private var unread: Bool?
    @State private var pinnedOpen = true
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wovenTheme) private var theme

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
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { newButton }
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
        HStack(spacing: 8) {
            WovenSearchField(text: $search, prompt: "Search \(section.rawValue)")
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("project-search")
            if section == .chats { filterMenu }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 6)
        .homeRow()
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if section == .chats {
            let rows = chats.filter { chat in
                (query.isEmpty || chat.title.localizedCaseInsensitiveContains(query)) && (unread == nil || chat.unread == unread)
            }
            if rows.isEmpty { empty(query.isEmpty && unread == nil) }
            sections(pinned: rows.filter(\.isPinned), others: rows.filter { !$0.isPinned }, row: chatRow)
        } else {
            let rows = documents.filter { document in
                query.isEmpty || document.displayTitle.localizedCaseInsensitiveContains(query)
                    || document.kind == .note && document.preview.localizedCaseInsensitiveContains(query)
            }
            if rows.isEmpty { empty(query.isEmpty) }
            sections(pinned: rows.filter(\.isPinned), others: rows.filter { !$0.isPinned }, row: artifactRow)
        }
    }

    /// The pinned ones under their own heading, a line, then the rest.
    @ViewBuilder
    private func sections<Item: Identifiable<String>, Row: View>(pinned: [Item], others: [Item],
                                                                 row: @escaping (Item, PinnedNeighbors?) -> Row) -> some View {
        if !pinned.isEmpty {
            HomeHeading(title: "Pinned", expanded: pinnedOpen) { pinnedOpen.toggle() }
                .homeRow()
                .accessibilityIdentifier("project-pinned")
            if pinnedOpen {
                let ids = pinned.map(\.id)
                ForEach(pinned) { row($0, PinnedNeighbors($0.id, in: ids)) }
            }
            Rectangle().fill(theme.palette.border).frame(height: 1)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .homeRow()
        }
        ForEach(others) { row($0, nil) }
    }

    private func empty(_ all: Bool) -> some View {
        HomeCaption(all ? "No \(section.rawValue)" : "No \(section.rawValue) match").homeRow()
    }

    /// How many the switch shows, and the project's devices.
    private var subtitle: String {
        let count = section == .chats ? chats.count : documents.count
        let devices = project.map { $0.machineIDs.map(places.title) } ?? []
        return ([count == 1 ? "1 \(section.noun)" : "\(count) \(section.rawValue)"]
            + (devices.isEmpty ? [] : [devices.joined(separator: ", ")])).joined(separator: " · ")
    }

    /// The project's chats, the pinned ones first.
    private var chats: [WorkspaceConversationRecord] {
        let folderIDs = project?.folderIDs
        return places.sorted(places.overview.conversations.filter { chat in
            projectID == nil || chat.folderID.map { folderIDs?.contains($0) == true } == true
        })
    }

    /// The project's notes or apps, the pinned ones first.
    private var documents: [WorkspaceNoteRecord] {
        places.sorted(places.overview.notes.filter {
            $0.kind == section.kind && (projectID == nil || $0.projectID == projectID)
        })
    }

    private func chatRow(_ chat: WorkspaceConversationRecord, neighbors: PinnedNeighbors?) -> some View {
        HomeChatRow(conversation: chat, subtitle: places.place(of: chat)) { model.open(sessionID: chat.id) }
            .contextMenu { menus.chat(chat, neighbors: neighbors) }
            .swipeActions(edge: .trailing) { menus.chatSwipes(chat) }
            .swipeActions(edge: .leading) { menus.chatPin(chat) }
            .homeRow()
    }

    private func artifactRow(_ note: WorkspaceNoteRecord, neighbors: PinnedNeighbors?) -> some View {
        HomeArtifactRow(note: note, subtitle: detail(of: note)) { model.open(artifactID: note.id) }
            .contextMenu { menus.artifact(note, neighbors: neighbors) }
            .swipeActions(edge: .trailing) { menus.artifactSwipes(note) }
            .swipeActions(edge: .leading) { menus.artifactPin(note) }
            .homeRow()
    }

    /// What a note starts with, or when an app last changed.
    private func detail(of note: WorkspaceNoteRecord) -> String? {
        guard note.kind == .html else { return Self.line(note.preview) }
        return note.updatedAt.map { "Updated \($0.formatted(.relative(presentation: .named)))" }
    }

    /// The first line of a preview, or nil for none.
    private static func line(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces)
        return line?.isEmpty == false ? line : nil
    }

    // MARK: New

    /// A new chat, note or app, as the switch shows, in the project.
    @ViewBuilder private var newButton: some View {
        Button {
            if let kind = section.kind {
                actions.create(kind, projectID: projectID, model: model)
            } else {
                model.newChat(in: project)
            }
        } label: {
            Image(section.newGlyph.rawValue).renderingMode(.template).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("New \(section.noun)" + (project.map { " in \($0.name)" } ?? ""))
        .disabled(project == nil)
        .accessibilityIdentifier("project-add")
    }

    /// All, unread or read chats, as the Mac's filter has them.
    private var filterMenu: some View {
        Menu {
            Picker("Filter", selection: $unread) {
                Text("All").tag(Bool?.none)
                Text("Unread").tag(Bool?.some(true))
                Text("Read").tag(Bool?.some(false))
            }
        } label: {
            LucideIcon(glyph: .listFilter, size: 18)
                .foregroundStyle(unread == nil ? WovenPalette.mutedForeground : WovenPalette.foreground)
                .frame(width: 44, height: 44)
                .background(unread == nil ? theme.palette.themeWhisper : theme.palette.themeSoft,
                            in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Filter")
        .accessibilityIdentifier("project-filter")
    }
}
