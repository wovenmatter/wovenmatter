import Foundation
import Observation
import WovenProtocol

/// The chat page: which chat it shows, the new chat before its first message
/// as on the Mac (`NewChatDraft`), the drafts, and sending. Sessions and
/// their transcripts are the shared `SessionStore`s. A chat on this device is
/// a Quick Chat; every other runs on a Mac or Linux machine.
@MainActor
@Observable
final class ChatModel {
    /// The chat the page shows; nil for a new chat.
    private(set) var sessionID: String?
    /// The new chat the page shows until its first message starts it: its
    /// project, device and harness, and what was chosen in it.
    private var newChat: NewChatDraft?
    /// Drafts by chat id, "new" for the new chat.
    var drafts: [String: String] = [:]
    /// Files staged for the next message, by the same keys.
    var attachments: [String: [AgentMessageAttachmentDraft]] = [:]
    /// Quiet progress under a message just sent ("Starting on …").
    private(set) var progress: String?
    private(set) var isSending = false
    /// The last send that failed; the draft stays.
    var error: String?

    @ObservationIgnored private unowned let app: ApplicationModel

    init(app: ApplicationModel) {
        self.app = app
    }

    var draftKey: String { sessionID ?? "new" }

    /// The open chat's record, once the library lists it.
    var conversation: WorkspaceConversationRecord? { app.workspace.conversation(id: sessionID) }

    /// The open chat's live state.
    var session: SessionStore? { sessionID.map(app.sessions.session(for:)) }

    /// The runtime the open chat, or the new one, is with.
    var runtime: RuntimeKind { conversation?.runtime ?? draft.runtime }

    /// The machine it runs on; nil while an open chat is not listed yet.
    var machineID: String? { sessionID == nil ? draft.machineID : conversation?.machineID }

    /// A chat on this device.
    var isQuickChat: Bool { machineID == thisDeviceID }

    /// Its harness's name, as the composer and the empty page say it.
    var agentName: String {
        if isQuickChat { return "Quick Chat" }
        return AgentRuntimeKind(runtime: runtime)?.displayName ?? conversation?.runtimeName ?? runtime.rawValue
    }

    func open(_ sessionID: String) {
        show(sessionID)
    }

    /// A new Quick Chat, in `folder` on this device when it is started in a project.
    func startQuickChat(in folder: WorkspaceFolderRecord? = nil) {
        newChat = quickChat(in: folder)
        show(nil)
    }

    /// A new chat in `project`, or in none, on a Mac or Linux machine with the
    /// harness last used there. With no machine to run it, a Quick Chat.
    func startChat(in project: ProjectRecord?) {
        if let project {
            if let folder = machineFolder(of: project) {
                newChat = NewChatDraft(folder: folder, thisMachineID: folder.machineID, harness: { harness(on: $0) })
                return show(nil)
            }
            return startQuickChat(in: project.current(on: thisDeviceID))
        }
        guard let machineID = defaultMachineID else { return startQuickChat() }
        newChat = NewChatDraft(folder: nil, thisMachineID: machineID, harness: { harness(on: $0) })
        show(nil)
    }

    /// Another new chat where this one is: in its project, or in none.
    func startAnother() {
        if isQuickChat { return startQuickChat(in: app.workspace.folder(id: folderID)) }
        startChat(in: project)
    }

    private func show(_ sessionID: String?) {
        self.sessionID = sessionID
        error = nil
        progress = nil
    }

    // MARK: The new chat

    /// What the new chat is now. One whose folder was removed is in no project.
    var draft: NewChatDraft {
        guard var draft = newChat else { return quickChat(in: nil) }
        // A Quick Chat opened before this device's core answered.
        if draft.machineID.isEmpty { draft.machineID = thisDeviceID }
        // A model removed in Settings while this draft was open can't be
        // requested with its first message. Use the device's defaults again.
        if draft.machineID == thisDeviceID, let model = draft.chosen.model,
           let options = app.settings.localOptions(.piDurable, on: draft.machineID),
           !options.models.contains(where: { $0.id == model }) {
            draft.chosen.model = nil
            draft.chosen.thinking = nil
        }
        if app.workspace.workspaceOverview != nil, draft.folderID != nil, app.workspace.folder(id: draft.folderID) == nil {
            draft.folderID = nil
        }
        return draft
    }

    private func quickChat(in folder: WorkspaceFolderRecord?) -> NewChatDraft {
        NewChatDraft(folder: folder, thisMachineID: thisDeviceID, harness: { _ in .piDurable })
    }

    private func updateNewChat(_ change: (inout NewChatDraft) -> Void) {
        var draft = draft
        change(&draft)
        newChat = draft
    }

    private var folderID: String? { sessionID == nil ? draft.folderID : conversation?.folderID }

    /// The project the chat is in.
    var project: ProjectRecord? { app.workspace.project(containing: folderID) }

    /// This device's id; empty until its core answers.
    private var thisDeviceID: String { app.server?.remote?.machine.id ?? "" }

    /// Projects with a folder on a Mac or Linux machine: those a new chat there can be in.
    var projectChoices: [ProjectRecord] {
        let (pinned, others) = ProjectRecord.split(app.workspace.workspaceOverview?.projects ?? [])
        return (pinned + others).filter { machineFolder(of: $0) != nil }
    }

    /// The machines the new chat can run on: its project's, or every one.
    var machineChoices: [Machine] {
        let connected = app.machines.connectedMachines
        guard let project else { return connected }
        return project.machineIDs.compactMap { id in connected.first { $0.id == id } }
    }

    /// The harnesses in the model menu: those of the machine the chat is on,
    /// fixed once it has started. A Quick Chat has only its own.
    var harnesses: [ComposerHarness] {
        guard !isQuickChat, let machineID, app.machines.machine(id: machineID) != nil else { return [] }
        let harnesses = ComposerHarness.list(app.workspace.agents(on: machineID), current: runtime)
        return sessionID == nil ? harnesses : harnesses.filter { $0.state == .selected }
    }

    func choose(project: ProjectRecord?) {
        guard sessionID == nil else { return }
        let folder = project.flatMap(machineFolder(of:))
        updateNewChat { $0.move(to: folder, on: folder?.machineID ?? $0.machineID, harness: harness) }
    }

    func choose(machineID: String) {
        guard sessionID == nil else { return }
        let folder = project?.current(on: machineID)
        updateNewChat { $0.move(to: folder, on: machineID, harness: harness) }
    }

    func choose(_ harness: ComposerHarness) {
        guard sessionID == nil, harness.state == .available else { return }
        updateNewChat { $0.choose(harness.runtimeKind.runtime) }
    }

    /// Picks a model, thinking level or permission for the chat about to start.
    func chooseForNewChat(_ change: SessionSettingsChange) {
        updateNewChat { $0.chosen.merge(change) }
    }

    /// The Woven tools the new chat starts with.
    var newChatTools: Set<WorkspaceToolGroup> {
        let draft = draft
        return draft.tools ?? app.agentTools.defaults(runtime: draft.runtime, machineID: draft.machineID).enabled
    }

    func setNewChatTool(_ group: WorkspaceToolGroup, enabled: Bool) {
        var tools = newChatTools
        if enabled { tools.insert(group) } else { tools.remove(group) }
        updateNewChat { $0.tools = tools }
    }

    /// An open chat keeps its own choices. Quick Chat's menu follows the
    /// device even if the chat started before the person edited the list.
    var composerSettings: SessionSettings? {
        if let session {
            guard isQuickChat, var current = session.settings else { return session.settings }
            let offered = app.settings.localOptions(.piDurable, on: thisDeviceID).map(SessionSettings.init)
            current.modelOptions = offered?.modelOptions ?? []
            if let offered { current.modelOptionMetadata.merge(offered.modelOptionMetadata) { _, new in new } }
            return current
        }
        let draft = draft
        var settings = app.settings.newSessionSettings(runtime: draft.runtime, machineID: draft.machineID, chosen: draft.chosen)
        guard isQuickChat else { return settings }
        guard let options = app.settings.localOptions(.piDurable, on: draft.machineID) else {
            // Keep the initial choice, but don't offer a synced catalog while the device answers.
            settings?.modelOptions = []
            return settings
        }
        // No default, or one this device doesn't offer. Show what it will open.
        if !options.models.contains(where: { $0.id == settings?.model }) {
            var fallback = SessionSettings(options)
            if let thinking = settings?.thinking, fallback.thinkingLevels.contains(thinking) {
                fallback.thinking = thinking
            }
            return fallback
        }
        return settings
    }

    func followComposerOptions() async {
        guard sessionID == nil || isQuickChat, let machineID, !machineID.isEmpty else { return }
        await app.settings.followOptions(runtime: runtime, machineID: machineID, machines: app.machines) {}
    }

    /// A project's folder on a machine for a new chat: the project's preferred
    /// device, else one that is online, else any.
    private func machineFolder(of project: ProjectRecord) -> WorkspaceFolderRecord? {
        let machines = app.machines.connectedMachines
        let folders = project.machineIDs.compactMap { id in machines.contains { $0.id == id } ? project.current(on: id) : nil }
        func isOnline(_ folder: WorkspaceFolderRecord) -> Bool { app.machines.machine(id: folder.machineID)?.isOnline == true }
        return folders.first { $0.machineID == project.preferredMachineID && isOnline($0) } ?? folders.first(where: isOnline) ?? folders.first
    }

    /// The machine a new chat in no project starts on: the one with the latest
    /// chat among those online, else any connected.
    private var defaultMachineID: String? {
        let machines = app.machines.connectedMachines
        let online = Set(machines.filter(\.isOnline).map(\.id))
        let latest = (app.workspace.workspaceOverview?.conversations ?? [])
            .filter { online.contains($0.machineID) && $0.hasMessages }
            .max { ($0.lastMessageAt ?? .distantPast) < ($1.lastMessageAt ?? .distantPast) }
        return latest?.machineID ?? machines.first(where: \.isOnline)?.id ?? machines.first?.id
    }

    /// The harness for a new chat on `machineID`, as the Mac picks it.
    private func harness(on machineID: String, preferred: RuntimeKind? = nil) -> RuntimeKind {
        NewChatHarnessMemory.pick(among: app.workspace.agents(on: machineID), preferred: preferred,
                                  lastHere: NewChatHarnessMemory.last(on: machineID),
                                  lastAnywhere: NewChatHarnessMemory.last(on: nil))
    }

    /// A machine's name, for captions.
    func machineName(_ machineID: String?) -> String {
        machineID.flatMap { app.machines.machine(id: $0)?.name } ?? "its device"
    }

    /// The machine the chat runs on can be reached.
    var isMachineOnline: Bool { machineID.flatMap { app.machines.machine(id: $0) }?.isOnline == true }

    // MARK: Sending

    /// Sends the draft. A new chat starts its session first, on the target's
    /// machine, with the message in it; it shows as soon as the owner takes it.
    func send() async {
        let key = draftKey
        let text = drafts[key, default: ""]
        let staged = attachments[key] ?? []
        guard !isSending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !staged.isEmpty else { return }
        isSending = true
        error = nil
        defer { isSending = false; progress = nil }
        do {
            let input = AgentMessageInput(text: text, attachments: staged)
            guard let sessionID else {
                let draft = self.draft
                let isQuickChat = self.isQuickChat
                guard !draft.machineID.isEmpty else { throw ClientError.notConnected }
                if !isQuickChat { progress = "Starting on \(machineName(draft.machineID))…" }
                var worktree = false
                if !isQuickChat, let folderID = draft.folderID,
                   draft.worktree ?? app.settings.newChatWorktree(projectID: draft.projectID) {
                    await app.workspace.loadFolderRepository(folderID, machineID: draft.machineID)
                    worktree = app.workspace.folderRepositories[folderID] == true
                }
                let id = try await app.workspace.startChat(draft, worktree: worktree, input: input)
                // A Quick Chat has one harness, so it says nothing about the others.
                if !isQuickChat { NewChatHarnessMemory.remember(draft.runtime, on: draft.machineID) }
                if drafts[key] == text { drafts[key] = nil }
                attachments[key] = nil
                // The person may have gone to another chat while it started.
                if self.sessionID == nil, self.draft == draft { self.sessionID = id }
                return
            }
            let session = app.sessions.session(for: sessionID)
            if !isQuickChat { progress = "Sending to \(machineName(machineID))…" }
            // The chat view follows the session; its owner answers within moments.
            for _ in 0..<100 where !session.isOwnerReachable { try await Task.sleep(for: .milliseconds(100)) }
            try await session.send(input)
            if drafts[key] == text { drafts[key] = nil }
            attachments[key] = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Uploads picked files to this device's library for the next message.
    func attach(_ files: [URL], to key: String) async {
        do {
            let staged = try await app.sessions.stageMessageAttachments(files)
            attachments[key, default: []] += staged
        } catch {
            self.error = error.localizedDescription
        }
    }

    func removeAttachment(_ id: String) {
        attachments[draftKey]?.removeAll { $0.id == id }
    }
}
