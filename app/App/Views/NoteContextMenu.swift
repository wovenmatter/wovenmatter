import SwiftUI
import UniformTypeIdentifiers

enum NoteMenuAction {
    case setPinned(Bool)
    /// Into the place of the pinned artifact with this id.
    case movePin(String)
    case rename
    case moveToFolder(String?)
    case export(WorkspaceNoteExportFormat)
    case moveToTrash
}

struct NoteContextMenu: ViewModifier {
    @Environment(\.workspaceApplicationModel) private var model
    let note: WorkspaceNoteRecord
    let folders: [WorkspaceFolderRecord]
    /// Set where the row shows among the pinned artifacts, which it can move among.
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
                    Menu("Move to folder") {
                        MoveToFolderMenu(folderID: note.folderID, folders: folders) {
                            onAction(note, .moveToFolder($0))
                        }
                    }
                    Divider()
                    Button("Export artifact") { onAction(note, .export(.standard)) }
                    Button("Export document") { onAction(note, .export(.document)) }
                        .help("Save the complete Note, Page, Sheet, or App as JSON.")
                    Divider()
                    Button("Move to Trash", role: .destructive) { onAction(note, .moveToTrash) }
                }
                .disabled(isBusy)
            }
            .id(RowMenuIdentity(
                id: note.id, title: note.title, isPinned: note.isPinned,
                folderID: note.folderID, actionsRestricted: isBusy, folders: folders,
                pinnedNeighbors: pinnedNeighbors
            ))
    }
}

@MainActor
enum NoteExport {
    static func save(_ export: WorkspaceNoteExport) async throws -> Bool {
        try await StagedExport.save(
            url: export.url,
            panelTitle: "Export artifact",
            suggestedFilename: export.suggestedFilename,
            contentType: UTType(filenameExtension: export.fileExtension) ?? .data
        )
    }
}
