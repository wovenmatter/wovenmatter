import SwiftUI
import WovenProtocol

/// Every artifact in the library, filtered by type, workspace and folder. It
/// opens in the workspace rail as a folder does.
struct SidebarArtifactsPage: View {
    let model: ApplicationModel
    let side: SidebarSide
    let notes: [WorkspaceNoteRecord]
    let machines: [Machine]
    let folders: [WorkspaceFolderRecord]
    let selectedNoteID: String?
    let onCollapse: () -> Void
    let onBack: (() -> Void)?
    let onMove: (() -> Void)?
    let showsQuickActions: Bool
    let actions: SidebarActions

    @State private var query = ""
    @State private var kind: NoteArtifactKind?
    @State private var machineID: String?
    @State private var folderID: String?
    @State private var pinnedOpen = true
    @State private var artifactsOpen = true
    @State private var scrollHoverCoordinator = ScrollHoverCoordinator()

    var body: some View {
        let content = RightRailContent(conversations: [], notes: filteredNotes, agents: [], query: query, readFilter: nil)
        VStack(spacing: 0) {
            WorkspaceRailHeader(
                side: side,
                title: "Artifacts",
                subtitle: "\(notes.count) artifacts",
                onCollapse: onCollapse,
                onBack: onBack,
                onMove: onMove
            ) {
                filterMenu(inSearchRow: false)
            }
            if showsQuickActions {
                WorkspaceRailQuickActions(actions: actions)
            }
            HStack(spacing: 8) {
                WovenSearchField(text: $query, prompt: "Search artifacts")
                if onBack != nil { filterMenu(inSearchRow: true) }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ListSectionHeader(title: "Pinned artifacts", expanded: pinnedOpen) { pinnedOpen.toggle() }
                    if pinnedOpen {
                        if content.pinnedNotes.isEmpty {
                            EmptyListRow(text: "No pinned artifacts")
                        } else {
                            ForEach(content.pinnedNotes) { presentation in noteRow(presentation) }
                        }
                    }
                    ListSectionHeader(title: "Artifacts", expanded: artifactsOpen) { artifactsOpen.toggle() }
                    if artifactsOpen {
                        if content.notes.isEmpty {
                            EmptyListRow(text: "No artifacts")
                        } else {
                            ForEach(content.notes) { presentation in noteRow(presentation) }
                        }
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
        .onChange(of: filterChoices) { _, choices in dropRemovedFilters(choices) }
    }

    /// An artifact outside every folder belongs to no workspace, so it shows only
    /// while no workspace or folder is chosen.
    private var filteredNotes: [WorkspaceNoteRecord] {
        let machineByFolder = Dictionary(folders.map { ($0.id, $0.machineID) }, uniquingKeysWith: { first, _ in first })
        return notes.filter { note in
            (kind == nil || note.kind == kind)
                && (folderID == nil || note.folderID == folderID)
                && (machineID == nil || note.folderID.flatMap { machineByFolder[$0] } == machineID)
        }
    }

    private func noteRow(_ presentation: NoteRowPresentation) -> some View {
        NoteRow(
            presentation: presentation,
            selected: selectedNoteID == presentation.id,
            folders: folders,
            onNoteAction: actions.onNoteAction
        ) {
            actions.onSelectNote(presentation.id)
        }
    }

    /// What each filter can still choose, so none points at a workspace or folder that is gone.
    private var filterChoices: Set<String> {
        var choices = Set<String>()
        for machine in machines { choices.insert("machine:\(machine.id)") }
        for folder in folders { choices.insert("folder:\(folder.id)") }
        return choices
    }

    private func dropRemovedFilters(_ choices: Set<String>) {
        if let machineID, !choices.contains("machine:\(machineID)") { self.machineID = nil }
        if let folderID, !choices.contains("folder:\(folderID)") { self.folderID = nil }
    }

    private func workspaceName(_ machine: Machine) -> String {
        machine.isThisMachine ? machine.name : model.settings.sidebarName(of: machine)
    }

    private var isFiltering: Bool { kind != nil || machineID != nil || folderID != nil }

    /// In the header's corner as a folder has it, or beside the search field when
    /// the header has a back button.
    private func filterMenu(inSearchRow: Bool) -> some View {
        RailFilterButton(isFiltering: isFiltering, inSearchRow: inSearchRow,
                         help: "Filter by type, workspace or folder") {
            RailFilterSection(title: "Type")
            RailFilterChoice(title: "All artifacts", chosen: kind == nil) { kind = nil }
            ForEach(NoteArtifactKind.allCases, id: \.self) { value in
                RailFilterChoice(title: value.displayName + "s", chosen: kind == value) { kind = value }
            }
            RailFilterSection(title: "Workspace")
            RailFilterChoice(title: "All workspaces", chosen: machineID == nil) { machineID = nil }
            ForEach(machines) { machine in
                RailFilterChoice(title: workspaceName(machine), chosen: machineID == machine.id) { machineID = machine.id }
            }
            let shownFolders = folders.filter { machineID == nil || $0.machineID == machineID }
            if !shownFolders.isEmpty {
                RailFilterSection(title: "Folder")
                RailFilterChoice(title: "All folders", chosen: folderID == nil) { folderID = nil }
                ForEach(shownFolders) { folder in
                    RailFilterChoice(title: folder.name, chosen: folderID == folder.id) { folderID = folder.id }
                }
            }
            if isFiltering {
                Divider().padding(.vertical, 4)
                RailFilterChoice(title: "Clear filters", chosen: false) {
                    kind = nil
                    machineID = nil
                    folderID = nil
                }
            }
        }
        .onChange(of: machineID) { _, machine in
            // A folder of another workspace would hide everything.
            if let machine, let folderID, folders.first(where: { $0.id == folderID })?.machineID != machine { self.folderID = nil }
        }
    }
}
