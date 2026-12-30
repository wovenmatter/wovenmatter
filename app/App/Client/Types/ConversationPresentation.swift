import Foundation
import WovenProtocol

// What one open chat shows: its messages and runs as the owning machine's
// server reports them, and the presentations the transcript draws from them.

enum MessageRole: String, Hashable, Sendable {
    case user
    case assistant
    case system
}

enum MessageStatus: Hashable, Sendable {
    case complete
    /// The item in progress: its text is still arriving.
    case streaming
    case failed
}

/// A file sent with a message. The bytes are fetched by `contentHash` when opened.
struct SessionMessageAttachment: Identifiable, Hashable, Sendable {
    let id: String
    let kind: AgentMessageAttachmentKind
    let fileName: String
    let mimeType: String
    let sizeBytes: Int64
    let contentHash: String?

    /// The attachment it shows, when its content is known.
    var attachment: Attachment? {
        contentHash.map { Attachment(name: fileName, mimeType: mimeType, digest: $0, size: sizeBytes) }
    }
}

extension SessionMessageAttachment {
    /// A file on a message as the transcript shows it, fetched by digest when opened.
    init(_ file: Attachment) {
        self.init(id: file.digest, kind: file.mimeType.hasPrefix("image/") ? .image : .file,
                  fileName: file.name, mimeType: file.mimeType, sizeBytes: file.size, contentHash: file.digest)
    }
}

/// A note or chat attached to a message.
struct SessionMessageReference: Identifiable, Hashable, Sendable {
    let id: String
    let kind: AgentMessageAttachmentKind
    let title: String
}

/// One message of a session.
struct WorkspaceMessageRecord: Identifiable, Hashable, Sendable {
    let id: String
    let conversationID: String
    var role: MessageRole
    var content: String
    var status: MessageStatus
    var createdAt: Date
    var attachments: [SessionMessageAttachment] = []
    var references: [SessionMessageReference] = []
    /// Set when another session, a timer or a goal sent this message.
    var senderKind: WorkspaceSessionDeliveryKind?
    var senderSessionID: String?
    var senderSessionTitle: String?
    /// The runtime of the sending session, as `AgentRuntimeKind` raw value.
    var senderAgent: String?
    /// The session items it shows: a run's reply joins the run's text items.
    var itemIDs: [String] = []
    /// The notice a system message shows, for the rows drawn from its fields.
    var notice: Notice?

    /// The item whose library entries its shown text carries: a reply's latest text.
    var libraryItemID: String { itemIDs.last ?? id }

    func shows(_ itemID: String) -> Bool { id == itemID || itemIDs.contains(itemID) }

    #if os(macOS)
    /// A subagent's card and the overview show its outcome. A single report
    /// may also carry questions or results from independently managed chats.
    /// Keep the original report in the session, including when it starts a turn.
    func forTranscript(independentSessionIDs: Set<String>) -> Self? {
        guard notice?.kind == .subagentReport else { return self }
        let visible = notice?.subagents?.filter {
            $0.outcome == .question || independentSessionIDs.contains($0.sessionID)
        } ?? []
        guard !visible.isEmpty else { return nil }
        var message = self
        message.notice?.subagents = visible
        return message
    }
    #endif
}

enum RunStatus: Hashable, Sendable {
    /// Accepted by the owner, not started yet. Not shown.
    case queued
    case running
    case completed
    case failed
    case cancelled

    var isRunning: Bool { self == .running }
}

/// One turn: the user message it answers, the assistant message it writes, and its timing.
struct WorkspaceRunRecord: Identifiable, Hashable, Sendable {
    let id: String
    let conversationID: String
    var status: RunStatus
    var error: String?
    var userMessageID: String?
    var assistantMessageID: String?
    var startedAt: Date?
    var completedAt: Date?
    /// The harness, model and thinking level it ran with.
    var ran: RuntimeStamp?
}

// MARK: - Goals

/// The goal a session works against until it is met or cleared. While it is
/// set, the owning server continues the session after each turn.
struct WorkspaceGoal: Identifiable, Hashable, Sendable {
    let id: String
    var objective: String

    static func supports(_ runtime: AgentRuntimeKind?) -> Bool { runtime != nil }
}

enum WorkspaceGoalMutation: Hashable, Sendable {
    case clear(id: String)
}

/// The text trimmed, or nil when nothing is left.
func nonemptyString(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else { return nil }
    return trimmed
}
