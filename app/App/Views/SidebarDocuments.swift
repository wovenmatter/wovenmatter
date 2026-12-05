import SwiftUI
import WovenProtocol

/// Folders on the Notes or Apps page, separate from the workspaces' folders.
/// A sketch to try the layout: they are kept on this Mac, in its preferences,
/// and do not sync.
struct DocumentFolders: Codable, Equatable {
    struct Folder: Codable, Equatable, Identifiable {
        let id: String
        var name: String
    }

    var folders: [Folder] = []
    /// Which folder each note or app is in, by its id.
    var placement: [String: String] = [:]
    /// The folders whose contents are showing.
    var open: Set<String> = []

    static func storageKey(_ kind: NoteArtifactKind) -> String {
        kind == .html ? "wovenmatter.sidebar.app-folders" : "wovenmatter.sidebar.note-folders"
    }

    static func decode(_ raw: String) -> DocumentFolders {
        guard let data = raw.data(using: .utf8),
              let value = try? JSONDecoder().decode(DocumentFolders.self, from: data) else { return DocumentFolders() }
        return value
    }

    var encoded: String {
        guard let data = try? JSONEncoder().encode(self), let raw = String(data: data, encoding: .utf8) else { return "" }
        return raw
    }

    func folderID(of documentID: String) -> String? {
        placement[documentID].flatMap { id in folders.contains { $0.id == id } ? id : nil }
    }
}

/// Every note, or every app, in the workspace rail: New folder and the page's own
/// folders, which open and close in place, then the notes or apps in none.
struct SidebarDocumentsPage: View {
    let side: SidebarSide
    let kind: NoteArtifactKind
    let documents: [WorkspaceNoteRecord]
    let selectedNoteID: String?
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let onMove: (() -> Void)?
    let actions: SidebarActions

    @AppStorage private var foldersRaw: String
    @State private var query = ""
    @State private var pinnedOpen = true
    @State private var unfiledOpen = true
    @State private var creatingFolder = false
    @State private var renamingFolderID: String?
    @State private var folderName = ""
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()

    init(side: SidebarSide, kind: NoteArtifactKind, documents: [WorkspaceNoteRecord], selectedNoteID: String?,
         onCollapse: @escaping () -> Void, onBack: (() -> Void)?, onMove: (() -> Void)?, actions: SidebarActions) {
        self.side = side
        self.kind = kind
        self.documents = documents
        self.selectedNoteID = selectedNoteID
        self.onCollapse = onCollapse
        self.onBack = onBack
        self.onMove = onMove
        self.actions = actions
        _foldersRaw = AppStorage(wrappedValue: "", DocumentFolders.storageKey(kind))
    }

    private var store: DocumentFolders {
        get { DocumentFolders.decode(foldersRaw) }
        nonmutating set { foldersRaw = newValue.encoded }
    }

    private var isApps: Bool { kind == .html }
    private var title: String { isApps ? "Apps" : "Notes" }
    private var noun: String { isApps ? "app" : "note" }
    private var onNew: () -> Void { isApps ? actions.onCreateApp : actions.onCreateNote }

    var body: some View {
        let store = self.store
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
                        folderList(store)
                    } else {
                        searchResults(store)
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
    private func folderList(_ store: DocumentFolders) -> some View {
        newFolderRow
        ForEach(store.folders) { folder in
            folderRow(folder, store: store)
        }
        let unfiled = documents.filter { store.folderID(of: $0.id) == nil }
        let pinned = unfiled.filter(\.isPinned)
        let rest = unfiled.filter { !$0.isPinned }
        if !pinned.isEmpty {
            ListSectionHeader(title: "Pinned", expanded: pinnedOpen) { pinnedOpen.toggle() }
            if pinnedOpen {
                ForEach(pinned) { document in row(document, store: store) }
            }
        }
        if !pinned.isEmpty || !store.folders.isEmpty {
            ListSectionHeader(title: title, expanded: unfiledOpen) { unfiledOpen.toggle() }
        }
        if (pinned.isEmpty && store.folders.isEmpty) || unfiledOpen {
            if rest.isEmpty {
                if pinned.isEmpty { EmptyListRow(text: "No \(noun)s") }
            } else {
                ForEach(rest) { document in row(document, store: store) }
            }
        }
    }

    @ViewBuilder
    private func searchResults(_ store: DocumentFolders) -> some View {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = documents.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(words) || (!isApps && $0.preview.localizedCaseInsensitiveContains(words))
        }
        if matching.isEmpty {
            EmptyListRow(text: "No \(noun)s match")
        } else {
            ForEach(matching.filter(\.isPinned) + matching.filter { !$0.isPinned }) { document in
                row(document, store: store)
            }
        }
    }

    private var newFolderRow: some View {
        RailRow(icon: .plus, title: "New folder", hoverID: "\(noun)-folder:create") {
            folderName = ""
            creatingFolder = true
        }
        .popover(isPresented: $creatingFolder, arrowEdge: .trailing) {
            FolderNamePopover(
                title: "New folder",
                actionTitle: "Create",
                name: $folderName,
                onCancel: { creatingFolder = false },
                onCommit: {
                    let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    creatingFolder = false
                    var next = store
                    let folder = DocumentFolders.Folder(id: UUID().uuidString.lowercased(), name: name)
                    next.folders.append(folder)
                    next.open.insert(folder.id)
                    store = next
                }
            )
        }
    }

    @ViewBuilder
    private func folderRow(_ folder: DocumentFolders.Folder, store: DocumentFolders) -> some View {
        let contents = documents.filter { store.folderID(of: $0.id) == folder.id }
        let isOpen = store.open.contains(folder.id)
        RailRow(
            icon: isOpen ? .folderOpen : .folder,
            title: folder.name,
            hoverID: "\(noun)-folder:\(folder.id)",
            trailing: "\(contents.count)",
            renameMenuTitle: "Rename",
            onRename: {
                folderName = folder.name
                renamingFolderID = folder.id
            },
            destructiveMenuTitle: "Delete folder",
            onDelete: {
                var next = self.store
                next.folders.removeAll { $0.id == folder.id }
                next.placement = next.placement.filter { $0.value != folder.id }
                next.open.remove(folder.id)
                self.store = next
            }
        ) {
            var next = self.store
            if isOpen { next.open.remove(folder.id) } else { next.open.insert(folder.id) }
            self.store = next
        }
        .popover(
            isPresented: Binding(
                get: { renamingFolderID == folder.id },
                set: { if !$0, renamingFolderID == folder.id { renamingFolderID = nil } }
            ),
            arrowEdge: .trailing
        ) {
            FolderNamePopover(
                title: "Rename folder",
                actionTitle: "Rename",
                name: $folderName,
                onCancel: { renamingFolderID = nil },
                onCommit: {
                    let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    renamingFolderID = nil
                    var next = self.store
                    if let index = next.folders.firstIndex(where: { $0.id == folder.id }) { next.folders[index].name = name }
                    self.store = next
                }
            )
        }
        if isOpen {
            VStack(alignment: .leading, spacing: 0) {
                if contents.isEmpty {
                    EmptyListRow(text: "No \(noun)s")
                } else {
                    ForEach(contents.filter(\.isPinned) + contents.filter { !$0.isPinned }) { document in
                        row(document, store: store)
                    }
                }
            }
            .padding(.leading, 12)
        }
    }

    private func row(_ document: WorkspaceNoteRecord, store: DocumentFolders) -> some View {
        NoteRow(
            presentation: isApps
                ? NoteRowPresentation(
                    note: document, kind: document.kind, title: document.displayTitle,
                    preview: document.updatedAt.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ?? ""
                )
                : ListPresentationCache.shared.presentation(for: document),
            selected: selectedNoteID == document.id,
            folders: [],
            pageFolders: store.folders,
            pageFolderID: store.folderID(of: document.id),
            onMoveToPageFolder: { folderID in
                var next = self.store
                next.placement[document.id] = folderID
                if let folderID { next.open.insert(folderID) }
                self.store = next
            },
            onNoteAction: actions.onNoteAction
        ) {
            actions.onSelectNote(document.id)
        }
    }
}
