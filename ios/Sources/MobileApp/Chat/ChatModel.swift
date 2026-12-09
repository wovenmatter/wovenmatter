import Foundation
import Observation
import WovenProtocol

/// What a new chat starts with: a runtime on a machine, or Quick Chat on this
/// device when `machineID` is nil, in `folderID` when it is started from a folder.
struct ChatTarget: Hashable {
    var runtime: RuntimeKind
    var machineID: String?
    var folderID: String? = nil

    static let quickChat = ChatTarget(runtime: .piDurable, machineID: nil)

    var isQuickChat: Bool { machineID == nil }
}

/// The chat page: which chat it shows, what a new chat starts with, the drafts,
/// and sending. Sessions and their transcripts are the shared `SessionStore`s.
@MainActor
@Observable
final class ChatModel {
    /// The chat the page shows; nil for a new chat.
    private(set) var sessionID: String?
    /// What the next new chat starts with.
    var target = ChatTarget.quickChat
    /// Drafts by chat id, "new" for the new chat.
    var drafts: [String: String] = [:]
    /// Files staged for the next message, by the same keys.
    var attachments: [String: [AgentMessageAttachmentDraft]] = [:]
    /// Quiet progress under a message just sent ("Starting on …").
    private(set) var progress: String?
    private(set) var isSending = false
    /// The last send that failed; the draft stays.
    var error: String?
    /// The model, thinking level and permission picked for the new chat,
    /// given to its session when the first message starts it.
    private(set) var newChatChoice = SessionSettingsChange()

    @ObservationIgnored private unowned let app: ApplicationModel

    init(app: ApplicationModel) {
        self.app = app
    }

    var draftKey: String { sessionID ?? "new" }

    /// The open chat's record, once the library lists it.
    var conversation: WorkspaceConversationRecord? { app.workspace.conversation(id: sessionID) }

    /// The open chat's live state.
    var session: SessionStore? { sessionID.map(app.sessions.session(for:)) }

    func open(_ sessionID: String) {
        self.sessionID = sessionID
        newChatChoice = SessionSettingsChange()
        if let conversation = app.workspace.conversation(id: sessionID) {
            target = ChatTarget(runtime: conversation.runtime,
                                machineID: conversation.machineID == deviceID ? nil : conversation.machineID,
                                folderID: conversation.folderID)
        }
        error = nil
        progress = nil
    }

    /// A new chat with `target`, shown at once; the session starts with its first message.
    func newChat(_ target: ChatTarget) {
        self.target = target
        newChatChoice = SessionSettingsChange()
        sessionID = nil
        error = nil
        progress = nil
    }

    /// The new chat's settings as its composer shows them from its first
    /// frame: what its owner will start it with, as every Mac draws a new
    /// chat, with the person's picks over them and the options its runtime
    /// last reported on any machine.
    var newChatSettings: SessionSettings? {
        guard let machineID = target.machineID ?? deviceID else { return nil }
        let start = app.settings.newSessionSettings(runtime: target.runtime, machineID: machineID)
        // A thinking level belongs to the model it was chosen for.
        let model = newChatChoice.model ?? start?.model
        let choices = RuntimeChoices(model: model,
                                     thinking: newChatChoice.thinking ?? (model == start?.model ? start?.thinking : nil),
                                     permission: newChatChoice.permission ?? start?.permission)
        return app.settings.sessionSettings(runtime: target.runtime, choices: choices)
    }

    /// Picks a model, thinking level or permission for the chat about to start.
    func chooseForNewChat(_ change: SessionSettingsChange) {
        if let model = change.model {
            // A thinking level belongs to the model it was chosen for.
            if model != newChatSettings?.model { newChatChoice.thinking = nil }
            newChatChoice.model = model
        }
        if let thinking = change.thinking { newChatChoice.thinking = thinking }
        if let permission = change.permission { newChatChoice.permission = permission }
    }

    private var deviceID: String? { app.server?.remote?.machine.id }

    /// The name of the machine a target runs on, for captions.
    func machineName(_ target: ChatTarget) -> String {
        guard let machineID = target.machineID else { return "this device" }
        return app.machines.machine(id: machineID).map { app.settings.deviceName(of: $0) } ?? "its device"
    }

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
                let target = self.target
                if !target.isQuickChat { progress = "Starting on \(machineName(target))…" }
                guard let machineID = target.machineID ?? deviceID else { throw ClientError.notConnected }
                var draft = NewChatDraft(folder: app.workspace.folder(id: target.folderID), thisMachineID: machineID,
                                         harness: { _ in target.runtime })
                draft.chosen = newChatChoice
                let id = try await app.workspace.startChat(draft, input: input)
                if drafts[key] == text { drafts[key] = nil }
                attachments[key] = nil
                // The person may have gone to another chat while it started.
                if self.sessionID == nil, self.target == target {
                    newChatChoice = SessionSettingsChange()
                    self.sessionID = id
                }
                return
            }
            let session = app.sessions.session(for: sessionID)
            if !target.isQuickChat { progress = "Sending to \(machineName(target))…" }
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
    func attach(_ files: [(url: URL, mimeType: String)]) async {
        let key = draftKey
        do {
            attachments[key, default: []] += try await app.sessions.stageMessageAttachments(files.map(\.url))
        } catch {
            self.error = error.localizedDescription
        }
    }

    func removeAttachment(_ id: String) {
        attachments[draftKey]?.removeAll { $0.id == id }
    }
}
