import Foundation
import WovenProtocol

/// A name plus a directory on one machine. It belongs to that machine.
struct WorkspaceFolderRecord: Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var icon: String?
    var position: Int
    var isPinned: Bool
    /// The machine that owns the folder and runs its sessions.
    let machineID: String
    var rootPath: String?
    /// Woven made the directory, so deleting the folder may delete it too.
    var managedRoot: Bool
    /// Extra directories the folder's sessions may read.
    var referencePaths: [String]
}

enum WorkspaceFolderMoveDirection: Sendable {
    case up
    case down
}

/// What a session is doing, as the sidebar and activity rows show it.
enum SessionActivity: Hashable, Sendable {
    case idle
    case working
    /// The turn waits on the person: a question, an approval, a form.
    case blocked
    case failed(String)
}

/// A session as the sidebar lists it. The transcript lives in its `SessionStore`.
struct WorkspaceConversationRecord: Identifiable, Hashable, Sendable {
    let id: String
    /// The machine that owns the session for its whole life.
    let machineID: String
    var agentID: String?
    var runtimeKind: AgentRuntimeKind?
    /// The server's name for the runtime it runs on.
    let runtime: RuntimeKind
    /// The name of the runtime it runs on, for every runtime a server has.
    var runtimeName: String
    var title: String
    var unread: Bool
    var lastMessagePreview: String?
    var lastMessageAt: Date?
    var isScheduledTask: Bool
    var folderID: String?
    /// Its place among the pinned chats, lowest first; 0 when not pinned.
    var pinOrder: Int64
    var isPinned: Bool { pinOrder != 0 }
    var isArchived: Bool
    var activity: SessionActivity
    /// The model, thinking level and permission mode it last saved, which
    /// its composer shows until its owner's live view says what is in effect.
    var model: String? = nil
    var thinking: String? = nil
    var permission: String? = nil
    /// Someone or something has sent it a message. The sidebar and chat
    /// lists leave out a chat with none yet.
    var hasMessages = true
}

/// A note, page or app as the sidebar lists it. The document itself is opened
/// through the documents store.
struct WorkspaceNoteRecord: Identifiable, Hashable, Sendable {
    let id: String
    var folderID: String?
    var title: String
    var kind: NoteArtifactKind
    /// Its place among the pinned artifacts, lowest first; 0 when not pinned.
    var pinOrder: Int64
    var isPinned: Bool { pinOrder != 0 }
    var createdAt: Date?
    var updatedAt: Date?
    /// One line the sidebar shows under the title: the start of a note's text,
    /// a sheet's size, a page's component count. The server derives it.
    var preview: String = ""

    /// The title, or what an untitled one of its kind is called.
    var displayTitle: String { title.isEmpty ? kind.untitledTitle : title }
}

extension NoteArtifactKind {
    /// "Untitled note", "Untitled page", "Untitled sheet" or "Untitled app".
    var untitledTitle: String { "Untitled \(displayName.lowercased())" }
}

/// Pinned chats and artifacts keep the order the person gives them: a new
/// pin goes last, and one moves only when the person moves it.
enum PinnedOrder {
    /// Whether `a` shows before `b` among the pinned.
    static func precedes(_ a: (order: Int64, id: String), _ b: (order: Int64, id: String)) -> Bool {
        (a.order, a.id) < (b.order, b.id)
    }

    /// The new orders that put `id` in `neighborID`'s place among `pinned`
    /// and number them all 1, 2, 3 in the order shown: only those that change.
    static func moves(_ id: String, to neighborID: String,
                      among pinned: [(order: Int64, id: String)]) -> [(id: String, order: Int64)] {
        var ids = pinned.sorted(by: precedes).map(\.id)
        guard let from = ids.firstIndex(of: id), let to = ids.firstIndex(of: neighborID), from != to else { return [] }
        ids.insert(ids.remove(at: from), at: to)
        let current = Dictionary(pinned.map { ($0.id, $0.order) }, uniquingKeysWith: { first, _ in first })
        return ids.enumerated().compactMap { index, id in
            let order = Int64(index + 1)
            return current[id] == order ? nil : (id, order)
        }
    }
}

/// Everything the sidebar lists, across every machine.
struct WorkspaceOverview: Equatable, Sendable {
    var folders: [WorkspaceFolderRecord]
    var conversations: [WorkspaceConversationRecord]
    var notes: [WorkspaceNoteRecord]
    /// Bot chats and Forum rooms on every machine, which show only in the
    /// bots' own surfaces.
    var botChats: [WorkspaceConversationRecord] = []

    static let empty = WorkspaceOverview(folders: [], conversations: [], notes: [])
}

struct WorkspaceTrashedConversation: Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var trashedAt: Date
}

struct WorkspaceTrashedNote: Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var kind: NoteArtifactKind
    var trashedAt: Date

    var displayTitle: String { title.isEmpty ? kind.untitledTitle : title }
}
