import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum ConversationMenuAction {
    case setPinned(Bool)
    /// Into the place of the pinned chat with this id.
    case movePin(String)
    case rename
    case export(WorkspaceConversationExportFormat)
    /// To a device, in the project's folder there, or in no project with a nil folder.
    case move(machineID: String, folderID: String?)
    case moveToTrash
    /// Opens a new side chat of it beside it, or the side chat with this id.
    case sideChat(String?)
}

/// The pinned rows just above and below a pinned row in the list it shows in,
/// whose places it can move into.
struct PinnedNeighbors: Hashable {
    var above: String?
    var below: String?

    init(_ id: String, in ids: [String]) {
        let index = ids.firstIndex(of: id)
        above = index.flatMap { ids.indices.contains($0 - 1) ? ids[$0 - 1] : nil }
        below = index.flatMap { ids.indices.contains($0 + 1) ? ids[$0 + 1] : nil }
    }
}

/// Move up and Move down for a pinned row, into a neighbour's place.
struct PinnedMoveButtons: View {
    let neighbors: PinnedNeighbors
    let onMove: (String) -> Void

    var body: some View {
        Button("Move up") { if let above = neighbors.above { onMove(above) } }
            .disabled(neighbors.above == nil)
        Button("Move down") { if let below = neighbors.below { onMove(below) } }
            .disabled(neighbors.below == nil)
    }
}

/// A row's pin where it is listed: a chat's in its project, or a chat's or bot
/// chat's in the Inbox, which is another.
struct RowPin {
    let isPinned: Bool
    /// Set where the row shows among the pinned ones, which it can move among.
    var neighbors: PinnedNeighbors? = nil
    let setPinned: (Bool) -> Void
    /// Into the place of the pinned row with this id.
    let move: (String) -> Void
}

/// Pin or Unpin, and Move up and Move down for a pinned row that can move.
struct PinMenuButtons: View {
    let isPinned: Bool
    let neighbors: PinnedNeighbors?
    let onSetPinned: (Bool) -> Void
    let onMove: (String) -> Void

    var body: some View {
        Button(isPinned ? "Unpin" : "Pin") { onSetPinned(!isPinned) }
        if isPinned, let neighbors {
            PinnedMoveButtons(neighbors: neighbors, onMove: onMove)
        }
    }
}

/// AppKit can retain a context menu across SwiftUI updates. Recreate its host
/// only when an action or target changes, not for new messages, previews or dates.
struct RowMenuIdentity: Hashable {
    let id: String
    let title: String
    let isPinned: Bool
    let actionsRestricted: Bool
    var settles: String? = nil
    var pinnedNeighbors: PinnedNeighbors? = nil
    var moveTargets: [ConversationMoveTarget] = []
    /// Whether it offers a side chat, and its side chats, by id and title.
    var forks = false
    var sideChats: [String] = []
}

/// A project a chat can move to, or no project, with the devices it can run on there.
struct ConversationMoveTarget: Hashable {
    struct Device: Hashable {
        let machineID: String
        /// The project's folder on the device; nil in no project.
        let folderID: String?
        let name: String
        /// Where the chat is now.
        let isCurrent: Bool
    }

    let name: String
    let devices: [Device]
}

struct ConversationContextMenu: ViewModifier {
    @Environment(\.workspaceApplicationModel) private var model
    let conversation: WorkspaceConversationRecord
    let isRunning: Bool
    /// Settle or Un-settle, where the list offers it (the Inbox).
    var inboxAction: InboxRowAction? = nil
    /// The chat's pin in the Inbox, which Pin sets there; elsewhere Pin sets its
    /// pin in its project.
    var inboxPin: RowPin? = nil
    /// Set where the row shows among the pinned chats, which it can move among.
    var pinnedNeighbors: PinnedNeighbors? = nil
    let onAction: (WorkspaceConversationRecord, ConversationMenuAction) -> Void

    /// The chat's own project first, then the others in sidebar order, then no
    /// project; in each, this Mac first, then the devices where the chat's runtime
    /// can run now, and the chat's own device always.
    private var moveTargets: [ConversationMoveTarget] {
        guard let model, let runtime = conversation.runtimeKind else { return [] }
        let machines = model.machines.machines.filter {
            $0.id == conversation.machineID || model.machines.isRuntimeReady(runtime, on: $0.id)
        }
        let ordered = machines.filter(\.isThisMachine) + machines.filter { !$0.isThisMachine }
        let own = model.workspace.project(containing: conversation.folderID)
        func device(_ machine: Machine, folderID: String?, in projectID: String?) -> ConversationMoveTarget.Device {
            ConversationMoveTarget.Device(
                machineID: machine.id, folderID: folderID, name: machine.name,
                isCurrent: machine.id == conversation.machineID && own?.id == projectID)
        }
        let (pinned, unpinned) = ProjectRecord.split(model.workspace.projectList)
        let projects = (own.map { [$0] } ?? []) + (pinned + unpinned).filter { $0.id != own?.id }
        let targets = projects.compactMap { project -> ConversationMoveTarget? in
            let devices = ordered.compactMap { machine in
                project.current(on: machine.id).map { device(machine, folderID: $0.id, in: project.id) }
            }
            return devices.isEmpty ? nil : ConversationMoveTarget(name: project.name, devices: devices)
        }
        return targets + [ConversationMoveTarget(
            name: "No project", devices: ordered.map { device($0, folderID: nil, in: nil) })]
    }

    func body(content: Content) -> some View {
        let targets = moveTargets
        // A side chat is offered where the harness forks and the device is online; a side chat has none.
        let forks = conversation.sideChatOf == nil && !conversation.isArchived
            && model?.machines.forks(conversation.runtime, on: conversation.machineID) == true
        let sideChats = forks ? model?.workspace.sideChats(of: conversation.id) ?? [] : []
        let pin = inboxPin ?? RowPin(
            isPinned: conversation.isPinned, neighbors: pinnedNeighbors,
            setPinned: { onAction(conversation, .setPinned($0)) }, move: { onAction(conversation, .movePin($0)) })
        return content
            .contextMenu {
                if let inboxAction {
                    Button(inboxAction.title, action: inboxAction.action)
                    Divider()
                }
                PinMenuButtons(isPinned: pin.isPinned, neighbors: pin.neighbors, onSetPinned: pin.setPinned, onMove: pin.move)
                Button("Rename") { onAction(conversation, .rename) }
                if !targets.isEmpty {
                    Menu("Move to") {
                        ConversationMoveMenu(targets: targets) { machineID, folderID in
                            onAction(conversation, .move(machineID: machineID, folderID: folderID))
                        }
                    }
                    .help("Move this chat to another project or device")
                }
                if forks {
                    if sideChats.isEmpty {
                        Button("Side chat") { onAction(conversation, .sideChat(nil)) }
                    } else {
                        Menu("Side chat") {
                            Button("New side chat") { onAction(conversation, .sideChat(nil)) }
                            Divider()
                            ForEach(sideChats) { chat in
                                Button(chat.title) { onAction(conversation, .sideChat(chat.id)) }
                            }
                        }
                    }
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
                id: conversation.id, title: conversation.title, isPinned: pin.isPinned,
                actionsRestricted: isRunning, settles: inboxAction?.title, pinnedNeighbors: pin.neighbors,
                moveTargets: targets, forks: forks, sideChats: sideChats.map { $0.id + " " + $0.title }
            ))
    }
}

/// Each project a chat can move to, with its devices under it, and No project
/// last; the chat's place has a checkmark.
struct ConversationMoveMenu: View {
    let targets: [ConversationMoveTarget]
    let onMove: (_ machineID: String, _ folderID: String?) -> Void

    var body: some View {
        ForEach(targets, id: \.self) { target in
            Section(target.name) {
                ForEach(target.devices, id: \.self) { device in
                    Button { onMove(device.machineID, device.folderID) } label: {
                        if device.isCurrent {
                            Label(device.name, systemImage: "checkmark")
                        } else {
                            Text(device.name)
                        }
                    }
                    .disabled(device.isCurrent)
                }
            }
        }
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
                                    Text(note.displayTitle).lineLimit(2)
                                    Spacer()
                                    Button("Restore") { restore(note) }
                                        .disabled(restoringNoteIDs.contains(note.id))
                                        .accessibilityLabel("Restore \(note.displayTitle)")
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
