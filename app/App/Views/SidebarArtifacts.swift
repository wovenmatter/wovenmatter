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
            )
            if showsQuickActions {
                WorkspaceRailQuickActions(actions: actions)
            }
            HStack(spacing: 8) {
                WovenSearchField(text: $query, prompt: "Search artifacts")
                filterMenu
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

    private var filterMenu: some View {
        RailFilterMenu(isFiltering: kind != nil || machineID != nil || folderID != nil,
                       help: "Filter by type, workspace or folder") {
            Picker("Type", selection: $kind) {
                Text("All artifacts").tag(NoteArtifactKind?.none)
                ForEach(NoteArtifactKind.allCases, id: \.self) { kind in
                    Text(kind.displayName + "s").tag(NoteArtifactKind?.some(kind))
                }
            }
            .pickerStyle(.inline)
            Picker("Workspace", selection: $machineID) {
                Text("All workspaces").tag(String?.none)
                ForEach(machines) { machine in
                    Text(workspaceName(machine)).tag(String?.some(machine.id))
                }
            }
            .pickerStyle(.inline)
            Picker("Folder", selection: $folderID) {
                Text("All folders").tag(String?.none)
                ForEach(folders.filter { machineID == nil || $0.machineID == machineID }) { folder in
                    Text(folder.name).tag(String?.some(folder.id))
                }
            }
            .pickerStyle(.inline)
        }
        .onChange(of: machineID) { _, machine in
            // A folder of another workspace would hide everything.
            if let machine, let folderID, folders.first(where: { $0.id == folderID })?.machineID != machine { self.folderID = nil }
        }
    }
}
