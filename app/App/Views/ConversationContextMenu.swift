import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum ConversationMenuAction {
    case setPinned(Bool)
    case rename
    case export(WorkspaceConversationExportFormat)
    /// To a folder of a machine, or to no folder there.
    case move(machineID: String, folderID: String?)
    case moveToTrash
}

/// AppKit can retain a context menu across SwiftUI updates. Recreate its host
/// only when an action or target changes, not for new messages, previews or dates.
struct RowMenuIdentity: Hashable {
    struct Folder: Hashable {
        let id: String
        let name: String
    }

    let id: String
    let title: String
    let isPinned: Bool
    let folderID: String?
    let actionsRestricted: Bool
    let folders: [Folder]
    /// Where a chat can move: each machine with its folders.
    let moveTargets: [ConversationMoveTarget]

    init(id: String, title: String, isPinned: Bool, folderID: String?, actionsRestricted: Bool,
         folders: [WorkspaceFolderRecord], moveTargets: [ConversationMoveTarget] = []) {
        self.id = id
        self.title = title
        self.isPinned = isPinned
        self.folderID = folderID
        self.actionsRestricted = actionsRestricted
        self.folders = folders.map { Folder(id: $0.id, name: $0.name) }
        self.moveTargets = moveTargets
    }
}

/// A machine a chat can move to, with its folders.
struct ConversationMoveTarget: Hashable {
    let machineID: String
    /// "This Mac" for this machine, else its sidebar name.
    let name: String
    let folders: [RowMenuIdentity.Folder]
}

struct ConversationContextMenu: ViewModifier {
    @Environment(\.workspaceApplicationModel) private var model
    let conversation: WorkspaceConversationRecord
    let folders: [WorkspaceFolderRecord]
    let isRunning: Bool
    let onAction: (WorkspaceConversationRecord, ConversationMenuAction) -> Void

    /// This machine first, then the others, each where its runtime can run
    /// now, and the chat's own machine always.
    private var moveTargets: [ConversationMoveTarget] {
        guard let model, let runtime = conversation.runtimeKind else { return [] }
        let machines = model.machines.machines.filter {
            $0.id == conversation.machineID || model.machines.isRuntimeReady(runtime, on: $0.id)
        }
        return (machines.filter(\.isThisMachine) + machines.filter { !$0.isThisMachine }).map { machine in
            ConversationMoveTarget(
                machineID: machine.id,
                name: machine.isThisMachine ? "This Mac" : machine.name,
                folders: model.workspace.folders(on: machine.id).map { RowMenuIdentity.Folder(id: $0.id, name: $0.name) })
        }
    }

    func body(content: Content) -> some View {
        let targets = moveTargets
        return content
            .contextMenu {
                Button(conversation.isPinned ? "Unpin" : "Pin") {
                    onAction(conversation, .setPinned(!conversation.isPinned))
                }
                Button("Rename") { onAction(conversation, .rename) }
                if !targets.isEmpty {
                    Menu("Move to") {
                        ConversationMoveMenu(conversation: conversation, targets: targets) { machineID, folderID in
                            onAction(conversation, .move(machineID: machineID, folderID: folderID))
                        }
                    }
                    .disabled(isRunning)
                    .help(isRunning ? "Stop this chat before moving it." : "Move this chat to another folder or workspace")
                }
                Divider()
                Button("Export messages") { onAction(conversation, .export(.messages)) }
                Button("Export full run") { onAction(conversation, .export(.fullRun)) }
                Divider()
                Button("Move to Trash", role: .destructive) { onAction(conversation, .moveToTrash) }
                    .disabled(isRunning)
                    .help(isRunning ? "Stop this chat before moving it to Trash." : "Move this chat to Trash")
            }
            .id(RowMenuIdentity(
                id: conversation.id, title: conversation.title, isPinned: conversation.isPinned,
                folderID: conversation.folderID, actionsRestricted: isRunning, folders: folders,
                moveTargets: targets
            ))
    }
}

/// Each machine a chat can move to, with its folders indented under it and
/// No folder last; the chat's place has a checkmark.
struct ConversationMoveMenu: View {
    let conversation: WorkspaceConversationRecord
    let targets: [ConversationMoveTarget]
    let onMove: (_ machineID: String, _ folderID: String?) -> Void

    var body: some View {
        ForEach(targets, id: \.machineID) { target in
            Section(target.name) {
                ForEach(target.folders, id: \.id) { folder in
                    choice(folder.name, machineID: target.machineID, folderID: folder.id)
                }
                choice("No folder", machineID: target.machineID, folderID: nil)
            }
        }
    }

    private func choice(_ title: String, machineID: String, folderID: String?) -> some View {
        let isCurrent = conversation.machineID == machineID && conversation.folderID == folderID
        return Button { onMove(machineID, folderID) } label: {
            if isCurrent {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
        .disabled(isCurrent)
    }
}

struct MoveToFolderMenu: View {
    let folderID: String?
    let folders: [WorkspaceFolderRecord]
    let onMove: (String?) -> Void

    var body: some View {
        target(title: "Workspace", id: nil)
        ForEach(folders) { folder in
            target(title: folder.name, id: folder.id)
        }
    }

    private func target(title: String, id: String?) -> some View {
        Button { onMove(id) } label: {
            if folderID == id {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
        .disabled(folderID == id)
    }
}

struct RenameSheet: View {
    let heading: String
    let placeholder: String
    let onSave: @MainActor (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var error: String?
    @State private var saving = false
    @FocusState private var titleFocused: Bool

    init(
        heading: String,
        placeholder: String,
        initialTitle: String,
        onSave: @escaping @MainActor (String) async throws -> Void
    ) {
        self.heading = heading
        self.placeholder = placeholder
        self.onSave = onSave
        _title = State(initialValue: initialTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(heading).font(.headline)
            TextField(placeholder, text: $title)
                .focused($titleFocused)
                .onSubmit(save)
                .disabled(saving)
            if let error { Text(error).font(.callout).foregroundStyle(WovenPalette.danger) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 400)
        .interactiveDismissDisabled(saving)
        .onAppear { titleFocused = true }
    }

    private func save() {
        guard !saving, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        saving = true
        error = nil
        Task {
            do {
                try await onSave(title)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            saving = false
        }
    }
}

struct WorkspaceTrashSheet: View {
    let model: ApplicationModel
    @Environment(\.dismiss) private var dismiss
    @State private var conversations: [WorkspaceTrashedConversation] = []
    @State private var notes: [WorkspaceTrashedNote] = []
    @State private var error: String?
    @State private var loading = true
    @State private var restoringConversationIDs: Set<String> = []
    @State private var restoringNoteIDs: Set<String> = []
    @State private var reloadGeneration = 0

    private var restoring: Bool {
        !restoringConversationIDs.isEmpty || !restoringNoteIDs.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Trash").font(.headline)
            if let error {
                HStack {
                    Text(error).font(.callout).foregroundStyle(WovenPalette.danger)
                    Button("Retry") { Task { await reload() } }.disabled(loading)
                }
            }
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if conversations.isEmpty && notes.isEmpty && error == nil {
                Text("No chats or notes in Trash.").foregroundStyle(.secondary)
            } else {
                List {
                    if !conversations.isEmpty {
                        Section("Chats") {
                            ForEach(conversations) { conversation in
                                HStack {
                                    Text(conversation.title).lineLimit(2)
                                    Spacer()
                                    Button("Restore") { restore(conversation) }
                                        .disabled(restoringConversationIDs.contains(conversation.id))
                                        .accessibilityLabel("Restore chat \(conversation.title)")
                                }
                            }
                        }
                    }
                    if !notes.isEmpty {
                        Section("Notes") {
                            ForEach(notes) { note in
                                HStack {
                                    Text(note.title).lineLimit(2)
                                    Spacer()
                                    Button("Restore") { restore(note) }
                                        .disabled(restoringNoteIDs.contains(note.id))
                                        .accessibilityLabel("Restore note \(note.title)")
                                }
                            }
                        }
                    }
                }
                .scrollIndicators(.never)
                if !conversations.isEmpty {
                    Text("Restored chats keep their messages. Their timers stay paused.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(restoring)
            }
        }
        .padding(24)
        .frame(width: 480, height: 400)
        .interactiveDismissDisabled(restoring)
        .task { await reload() }
        .onDisappear { reloadGeneration += 1 }
    }

    private func reload() async {
        reloadGeneration += 1
        let generation = reloadGeneration
        loading = true
        do {
            async let conversationsRequest = model.workspace.trashedConversations()
            async let notesRequest = model.workspace.trashedNotes()
            let snapshot = try await (conversationsRequest, notesRequest)
            guard generation == reloadGeneration, !Task.isCancelled else { return }
            conversations = snapshot.0
            notes = snapshot.1
            error = nil
        } catch {
            guard generation == reloadGeneration, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func restore(_ conversation: WorkspaceTrashedConversation) {
        guard restoringConversationIDs.insert(conversation.id).inserted else { return }
        error = nil
        Task {
            defer { restoringConversationIDs.remove(conversation.id) }
            do {
                try await model.workspace.mutateConversation(id: conversation.id, mutation: .restore)
                await reload()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func restore(_ note: WorkspaceTrashedNote) {
        guard restoringNoteIDs.insert(note.id).inserted else { return }
        error = nil
        Task {
            defer { restoringNoteIDs.remove(note.id) }
            do {
                try await model.workspace.mutateNote(id: note.id, mutation: .restore)
                await reload()
            } catch { self.error = error.localizedDescription }
        }
    }
}

@MainActor
enum ConversationExport {
    static func save(url: URL, title: String, format: WorkspaceConversationExportFormat) async throws -> Bool {
        try await StagedExport.save(
            url: url,
            panelTitle: format == .messages ? "Export messages" : "Export full run",
            suggestedFilename: format.suggestedFilename(title: title),
            contentType: format == .messages ? UTType(filenameExtension: "md") ?? .plainText : .json
        )
    }
}

@MainActor
enum StagedExport {
    /// The backend stages the snapshot; only the UI owns the user-selected destination.
    static func save(url stagedURL: URL, panelTitle: String, suggestedFilename: String, contentType: UTType) async throws -> Bool {
        var removeStagedFile = true
        defer { if removeStagedFile { try? FileManager.default.removeItem(at: stagedURL) } }
        try Task.checkCancellation()
        let panel = NSSavePanel()
        panel.title = panelTitle
        panel.nameFieldStringValue = suggestedFilename
        panel.allowedContentTypes = [contentType]
        panel.canCreateDirectories = true
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: NSApplication.ModalResponse.cancel); return }
                panel.begin { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        try Task.checkCancellation()
        guard response == .OK, let destination = panel.url else { return false }
        // The chosen destination owns the file, even if the user selects its staging path.
        if destination.resolvingSymlinksInPath() == stagedURL.resolvingSymlinksInPath() {
            removeStagedFile = false
            return true
        }
        let accessing = destination.startAccessingSecurityScopedResource()
        defer { if accessing { destination.stopAccessingSecurityScopedResource() } }
        // Atomic replacement preserves any existing destination on failure. Never
        // delete the user's destination during error or cancellation cleanup.
        try Data(contentsOf: stagedURL, options: .mappedIfSafe).write(to: destination, options: .atomic)
        return true
    }
}
