import SwiftUI
import WovenProtocol

/// Which folders are open on the Notes or Apps page, kept on this Mac.
enum OpenDocumentFolders {
    static func storageKey(_ kind: NoteArtifactKind) -> String {
        kind == .html ? "wovenmatter.sidebar.open-app-folders" : "wovenmatter.sidebar.open-note-folders"
    }

    static func decode(_ raw: String) -> Set<String> {
        guard let data = raw.data(using: .utf8), let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(ids)
    }

    static func encode(_ ids: Set<String>) -> String {
        guard let data = try? JSONEncoder().encode(ids.sorted()), let raw = String(data: data, encoding: .utf8) else { return "" }
        return raw
    }
}

/// Every note, or every app, in the workspace rail: New folder and the sidebar's folders,
/// which open and close in place, then the notes or apps in none.
struct SidebarDocumentsPage: View {
    let side: SidebarSide
    let kind: NoteArtifactKind
    let model: ApplicationModel
    let documents: [WorkspaceNoteRecord]
    let folders: [LinkedFolder]
    let selectedNoteID: String?
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let onMove: (() -> Void)?
    let actions: SidebarActions

    @AppStorage private var openRaw: String
    @State private var query = ""
    @State private var pinnedOpen = true
    @State private var unfiledOpen = true
    @State private var creatingFolder = false
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()

    init(side: SidebarSide, kind: NoteArtifactKind, model: ApplicationModel, documents: [WorkspaceNoteRecord],
         folders: [LinkedFolder], selectedNoteID: String?, onCollapse: @escaping () -> Void,
         onBack: (() -> Void)?, onMove: (() -> Void)?, actions: SidebarActions) {
        self.side = side
        self.kind = kind
        self.model = model
        self.documents = documents
        self.folders = folders
        self.selectedNoteID = selectedNoteID
        self.onCollapse = onCollapse
        self.onBack = onBack
        self.onMove = onMove
        self.actions = actions
        _openRaw = AppStorage(wrappedValue: "", OpenDocumentFolders.storageKey(kind))
    }

    private var open: Set<String> {
        get { OpenDocumentFolders.decode(openRaw) }
        nonmutating set { openRaw = OpenDocumentFolders.encode(newValue) }
    }

    /// The folder a note or app is in, by its library folder, whichever device that is on.
    private func folderID(of document: WorkspaceNoteRecord) -> String? {
        guard let id = document.folderID else { return nil }
        return folders.first { $0.memberIDs.contains(id) }?.id
    }

    private var isApps: Bool { kind == .html }
    private var title: String { isApps ? "Apps" : "Notes" }
    private var noun: String { isApps ? "app" : "note" }
    private var onNew: () -> Void { isApps ? actions.onCreateApp : actions.onCreateNote }

    var body: some View {
        VStack(spacing: 0) {
            SidebarPageHeader(side: side, onCollapse: onCollapse, onBack: onBack, onMove: onMove) {
                SidebarPageTitle(title: title, subtitle: documents.count == 1 ? "1 \(noun)" : "\(documents.count) \(noun)s")
            } accessory: {
                RailHeaderNewButton(help: "New \(noun)", action: onNew)
            }
            HStack(spacing: 8) {
                WovenSearchField(text: $query, prompt: "Search \(noun)s")
                if onBack != nil {
                    RailHeaderNewButton(help: "New \(noun)", inSearchRow: true, action: onNew)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        folderList
                    } else {
                        searchResults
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
    }

    @ViewBuilder
    private var folderList: some View {
        newFolderRow
        let ordered = LinkedFolder.ordered(folders)
        ForEach(ordered.pinned + ordered.unpinned) { folder in
            folderRow(folder)
        }
        let unfiled = documents.filter { folderID(of: $0) == nil }
        let pinned = unfiled.filter(\.isPinned)
        let rest = unfiled.filter { !$0.isPinned }
        if !pinned.isEmpty {
            ListSectionHeader(title: "Pinned", expanded: pinnedOpen) { pinnedOpen.toggle() }
            if pinnedOpen {
                ForEach(pinned) { document in row(document) }
            }
        }
        if !pinned.isEmpty || !folders.isEmpty {
            ListSectionHeader(title: title, expanded: unfiledOpen) { unfiledOpen.toggle() }
        }
        if (pinned.isEmpty && folders.isEmpty) || unfiledOpen {
            if rest.isEmpty {
                if pinned.isEmpty { EmptyListRow(text: "No \(noun)s") }
            } else {
                ForEach(rest) { document in row(document) }
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = documents.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(words) || (!isApps && $0.preview.localizedCaseInsensitiveContains(words))
        }
        if matching.isEmpty {
            EmptyListRow(text: "No \(noun)s match")
        } else {
            ForEach(matching.filter(\.isPinned) + matching.filter { !$0.isPinned }) { document in
                row(document)
            }
        }
    }

    /// The same New folder as the main sidebar's: a device, then a directory there.
    private var newFolderRow: some View {
        RailRow(icon: .plus, title: "New folder", hoverID: "\(noun)-folder:create") {
            creatingFolder = true
        }
        .popover(isPresented: $creatingFolder, arrowEdge: .trailing) {
            NewLinkedFolderPopover(
                workspace: model.workspace,
                settings: model.settings,
                machines: model.machines.machines,
                onCancel: { creatingFolder = false },
                onCreate: { name, machineID, root in
                    creatingFolder = false
                    actions.onCreateFolder(name, machineID, root)
                }
            )
        }
    }

    @ViewBuilder
    private func folderRow(_ folder: LinkedFolder) -> some View {
        let contents = documents.filter { folderID(of: $0) == folder.id }
        let isOpen = open.contains(folder.id)
        RailRow(
            icon: isOpen ? .folderOpen : .folder,
            title: folder.name,
            hoverID: "\(noun)-folder:\(folder.id)",
            trailing: "\(contents.count)",
            showsPin: folder.isPinned
        ) {
            var next = open
            if isOpen { next.remove(folder.id) } else { next.insert(folder.id) }
            open = next
        }
        if isOpen {
            VStack(alignment: .leading, spacing: 0) {
                if contents.isEmpty {
                    EmptyListRow(text: "No \(noun)s")
                } else {
                    ForEach(contents.filter(\.isPinned) + contents.filter { !$0.isPinned }) { document in
                        row(document)
                    }
                }
            }
            .padding(.leading, 12)
        }
    }

    private func row(_ document: WorkspaceNoteRecord) -> some View {
        NoteRow(
            presentation: isApps
                ? NoteRowPresentation(
                    note: document, kind: document.kind, title: document.displayTitle,
                    preview: document.updatedAt.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ?? ""
                )
                : ListPresentationCache.shared.presentation(for: document),
            selected: selectedNoteID == document.id,
            folders: [],
            pageFolders: LinkedFolder.ordered(folders).pinned + LinkedFolder.ordered(folders).unpinned,
            pageFolderID: folderID(of: document),
            onMoveToPageFolder: { folderID in
                if let folderID {
                    var next = open
                    next.insert(folderID)
                    open = next
                }
                actions.onNoteAction(document, .moveToFolder(folderID))
            },
            onNoteAction: actions.onNoteAction
        ) {
            actions.onSelectNote(document.id)
        }
    }
}
