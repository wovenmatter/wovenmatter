import SwiftUI
import UniformTypeIdentifiers

enum NoteMenuAction {
    case setPinned(Bool)
    /// Into the place of the pinned note or app with this id.
    case movePin(String)
    case rename
    case moveToWorkspace(String?)
    case export(WorkspaceNoteExportFormat)
    case moveToTrash
}

struct NoteContextMenu: ViewModifier {
    @Environment(\.workspaceApplicationModel) private var model
    let note: WorkspaceNoteRecord
    var workspaceChoices: [WorkspaceRecord] = []
    var workspaceID: String? = nil
    var onMoveToWorkspace: ((String?) -> Void)? = nil
    /// Set where the row shows among the pinned notes or apps, which it can move among.
    var pinnedNeighbors: PinnedNeighbors? = nil
    let onAction: (WorkspaceNoteRecord, NoteMenuAction) -> Void

    private var isBusy: Bool { model?.workspace.noteActionIDs.contains(note.id) == true }

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Group {
                    Button(note.isPinned ? "Unpin" : "Pin") { onAction(note, .setPinned(!note.isPinned)) }
                    if note.isPinned, let pinnedNeighbors {
                        PinnedMoveButtons(neighbors: pinnedNeighbors) { onAction(note, .movePin($0)) }
                    }
                    Button("Rename") { onAction(note, .rename) }
                    if let onMoveToWorkspace, !workspaceChoices.isEmpty {
                        Menu("Move to workspace") {
                            workspaceTarget("None", id: nil, move: onMoveToWorkspace)
                            ForEach(workspaceChoices) { workspace in
                                workspaceTarget(workspace.name, id: workspace.id, move: onMoveToWorkspace)
                            }
                        }
                    }
                    Divider()
                    Button("Export \(note.kind.displayName.lowercased())") { onAction(note, .export(.standard)) }
                    Button("Export document") { onAction(note, .export(.document)) }
                        .help("Save the complete \(note.kind.displayName.lowercased()) as JSON.")
                    Divider()
                    Button("Move to Trash", role: .destructive) { onAction(note, .moveToTrash) }
                }
                .disabled(isBusy)
            }
            .id(RowMenuIdentity(id: note.id, title: note.title, isPinned: note.isPinned, actionsRestricted: isBusy,
                                pinnedNeighbors: pinnedNeighbors))
            .id(workspaceChoices.map { "\($0.id):\($0.name)" }.joined(separator: ",") + "|" + (workspaceID ?? ""))
    }

    private func workspaceTarget(_ title: String, id: String?, move: @escaping (String?) -> Void) -> some View {
        Button { move(id) } label: {
            if workspaceID == id {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
        .disabled(workspaceID == id)
    }
}

@MainActor
enum NoteExport {
    static func save(_ export: WorkspaceNoteExport) async throws -> Bool {
        try await StagedExport.save(
            url: export.url,
            panelTitle: "Export",
            suggestedFilename: export.suggestedFilename,
            contentType: UTType(filenameExtension: export.fileExtension) ?? .data
        )
    }
}
