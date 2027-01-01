import Foundation
import Observation
import WovenProtocol

/// The chat page: which chat it shows, the new chat before its first message
/// as on the Mac (`NewChatDraft`), the drafts, and sending. Sessions and
/// their transcripts are the shared session stores.
@MainActor
@Observable
final class ChatModel {
    /// The chat the page shows; nil for a new chat.
    private(set) var sessionID: String?
    /// The new chat the page shows until its first message starts it: its
    /// project, device and harness, and what was chosen in it.
    private var newChat: NewChatDraft?
    /// A project that only has folders on other Apple devices. Keep it
    /// selected until the person adds this device or chooses another project.
    private var projectToJoin: String?
    var needsFolder: Bool { sessionID == nil && projectToJoin != nil }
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
    var runsHere: Bool { machineID == thisDeviceID }

    /// Its harness's name, as the composer and the empty page say it.
    var agentName: String {
        AgentRuntimeKind(runtime: runtime)?.displayName ?? conversation?.runtimeName ?? runtime.rawValue
    }

    func open(_ sessionID: String) {
        show(sessionID)
    }

    func startChatOnThisDevice() {
        projectToJoin = nil
        newChat = deviceDraft
        show(nil)
    }

    func startChat(in project: ProjectRecord?) {
        let folder = project.flatMap(startingFolder)
        projectToJoin = folder == nil ? project?.id : nil
        newChat = NewChatDraft(folder: folder, thisMachineID: projectToJoin == nil ? defaultMachineID : thisDeviceID, harness: { harness(on: $0) })
        show(nil)
    }

    /// Keep the device and project of the open chat.
    func startAnother() {
        if let machineID, app.workspace.isRemoteDevice(machineID) {
            startChat(in: project)
            return
        }
        projectToJoin = nil
        let folder = app.workspace.folder(id: folderID)
        newChat = NewChatDraft(folder: folder, thisMachineID: machineID ?? defaultMachineID, harness: { harness(on: $0) })
        show(nil)
    }

    private func show(_ sessionID: String?) {
        self.sessionID = sessionID
        error = nil
        progress = nil
    }

    // MARK: The new chat

    private var deviceDraft: NewChatDraft {
        NewChatDraft(folder: nil, thisMachineID: thisDeviceID, harness: { _ in .piDurable })
    }

    /// What the new chat is now. One whose folder was removed is in no project.
    var draft: NewChatDraft {
        guard var draft = newChat else { return deviceDraft }
        // A draft opened before this device's core answered.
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

    private func updateNewChat(_ change: (inout NewChatDraft) -> Void) {
        var draft = draft
        change(&draft)
        newChat = draft
    }

    private var folderID: String? { sessionID == nil ? draft.folderID : conversation?.folderID }

    /// The project the chat is in.
    var project: ProjectRecord? {
        if needsFolder { return app.workspace.project(id: projectToJoin) }
        return app.workspace.project(containing: folderID)
    }

    /// This device's id; empty until its core answers.
    private var thisDeviceID: String { app.server?.remote?.machine.id ?? "" }

    var projectChoices: [ProjectRecord] {
        let (pinned, others) = ProjectRecord.split(app.workspace.workspaceOverview?.projects ?? [])
        return pinned + others
    }

    private func startingFolder(_ project: ProjectRecord) -> WorkspaceFolderRecord? {
        if let folder = project.preferredFolder, !app.workspace.isRemoteDevice(folder.machineID) { return folder }
        return project.current(on: thisDeviceID)
            ?? project.folders.first { $0.isCurrent && !app.workspace.isRemoteDevice($0.machineID) }
    }

    var deviceChoices: [String] {
        if let project {
            return project.machineIDs.filter { project.current(on: $0) != nil && !app.workspace.isRemoteDevice($0) }
        }
        return ([thisDeviceID] + app.machines.connectedMachines.map(\.id)).filter { !$0.isEmpty }
    }

    private var addingDevice = false
    var canAddDevice: Bool {
        !addingDevice && !thisDeviceID.isEmpty && project.map { !$0.machineIDs.contains(thisDeviceID) } == true
    }

    func addThisDevice() async {
        guard sessionID == nil, canAddDevice, let project else { return }
        addingDevice = true
        defer { addingDevice = false }
        let workspace = app.workspace
        let folder = await workspace.createFolder(name: project.name, machineID: thisDeviceID,
                                                  externalRoot: nil, projectID: project.id)
        guard sessionID == nil, self.project?.id == project.id else { return }
        guard folder != nil else {
            error = workspace.projectMutationError ?? "Could not add this device."
            workspace.clearProjectMutationError()
            return
        }
        error = nil
        choose(machineID: thisDeviceID)
    }

    func isOnline(_ id: String) -> Bool {
        id == thisDeviceID ? app.server?.isConnected == true : app.machines.machine(id: id)?.isOnline == true
    }

    /// The harnesses in the model menu: those of the machine the chat is on,
    /// fixed once it has started. This device only runs Pi Durable.
    var harnesses: [ComposerHarness] {
        guard !runsHere, let machineID, app.machines.machine(id: machineID) != nil else { return [] }
        let harnesses = ComposerHarness.list(app.workspace.agents(on: machineID), current: runtime)
        return sessionID == nil ? harnesses : harnesses.filter { $0.state == .selected }
    }

    func choose(project: ProjectRecord?) {
        guard sessionID == nil else { return }
        let folder = project.flatMap(startingFolder)
        projectToJoin = folder == nil ? project?.id : nil
        moveDraft(to: folder, on: projectToJoin == nil ? folder?.machineID ?? draft.machineID : thisDeviceID)
    }

    func choose(machineID: String) {
        guard sessionID == nil else { return }
        let folder = project?.current(on: machineID)
        guard project == nil || folder != nil else { return }
        projectToJoin = nil
        moveDraft(to: folder, on: machineID)
    }

    private func moveDraft(to folder: WorkspaceFolderRecord?, on machineID: String) {
        let fromHere = runsHere
        updateNewChat { draft in
            draft.move(to: folder, on: machineID) { harness(on: $0, preferred: fromHere ? nil : $1) }
        }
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
        if let tools = draft.tools { return tools }
        let defaults = app.agentTools.defaults(runtime: draft.runtime, machineID: draft.machineID).enabled
        return runsHere ? defaults.subtracting(WorkspaceToolGroup.notOnDevices) : defaults
    }

    func setNewChatTool(_ group: WorkspaceToolGroup, enabled: Bool) {
        var tools = newChatTools
        if enabled { tools.insert(group) } else { tools.remove(group) }
        updateNewChat { $0.tools = tools }
    }

    /// An open chat keeps its own choices. Pi Durable's menu follows the
    /// device even if the chat started before the person edited the list.
    var composerSettings: SessionSettings? {
        if let session {
            guard runsHere, var current = session.settings else { return session.settings }
            let offered = app.settings.localOptions(.piDurable, on: thisDeviceID).map(SessionSettings.init)
            current.modelOptions = offered?.modelOptions ?? []
            if let offered { current.modelOptionMetadata.merge(offered.modelOptionMetadata) { _, new in new } }
            return current
        }
        let draft = draft
        var settings = app.settings.newSessionSettings(runtime: draft.runtime, machineID: draft.machineID, chosen: draft.chosen)
        guard runsHere else { return settings }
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
        guard sessionID == nil || runsHere, let machineID, !machineID.isEmpty else { return }
        await app.settings.followOptions(runtime: runtime, machineID: machineID, machines: app.machines) {}
    }

    /// Continue on the most recently used available device, starting here.
    private var defaultMachineID: String {
        let online = Set(app.machines.connectedMachines.filter(\.isOnline).map(\.id) + [thisDeviceID])
        return (app.workspace.workspaceOverview?.conversations ?? [])
            .filter { online.contains($0.machineID) && $0.hasMessages }
            .max { ($0.lastMessageAt ?? .distantPast) < ($1.lastMessageAt ?? .distantPast) }?.machineID ?? thisDeviceID
    }

    /// The harness for a new chat on `machineID`, as the Mac picks it.
    private func harness(on machineID: String, preferred: RuntimeKind? = nil) -> RuntimeKind {
        if machineID == thisDeviceID { return .piDurable }
        return NewChatHarnessMemory.pick(among: app.workspace.agents(on: machineID), preferred: preferred,
                                  lastHere: NewChatHarnessMemory.last(on: machineID),
                                  lastAnywhere: NewChatHarnessMemory.last(on: nil))
    }

    /// A machine's name, for captions.
    func machineName(_ machineID: String?) -> String {
        guard let machineID else { return "its device" }
        if machineID == thisDeviceID { return HomePlaces.deviceTitle }
        return app.machines.machine(id: machineID)?.name ?? app.devices.names[machineID] ?? "Another device"
    }

    /// The machine the chat runs on can be reached.
    var isMachineOnline: Bool { !needsFolder && machineID.map(isOnline) == true }

    // MARK: Sending

    /// Sends the draft. A new chat starts its session first, on the target's
    /// machine, with the message in it; it shows as soon as the owner takes it.
    func send() async {
        let key = draftKey
        let text = drafts[key, default: ""]
        let staged = attachments[key] ?? []
        guard !needsFolder, !isSending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !staged.isEmpty else { return }
        isSending = true
        error = nil
        defer { isSending = false; progress = nil }
        do {
            let input = AgentMessageInput(text: text, attachments: staged)
            guard let sessionID else {
                let draft = self.draft
                let runsHere = self.runsHere
                guard !draft.machineID.isEmpty else { throw ClientError.notConnected }
                if !runsHere { progress = "Starting on \(machineName(draft.machineID))…" }
                var worktree = false
                if !runsHere, let folderID = draft.folderID,
                   draft.worktree ?? app.settings.newChatWorktree(projectID: draft.projectID) {
                    await app.workspace.loadFolderRepository(folderID, machineID: draft.machineID)
                    worktree = app.workspace.folderRepositories[folderID] == true
                }
                let id = try await app.workspace.startChat(draft, worktree: worktree, input: input)
                // This device has one harness, so it says nothing about the others.
                if !runsHere { NewChatHarnessMemory.remember(draft.runtime, on: draft.machineID) }
                if drafts[key] == text { drafts[key] = nil }
                attachments[key] = nil
                // The person may have gone to another chat while it started.
                if self.sessionID == nil, self.draft == draft { self.sessionID = id }
                return
            }
            let session = app.sessions.session(for: sessionID)
            if !runsHere { progress = "Sending to \(machineName(machineID))…" }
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
