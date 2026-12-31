import Foundation
import WovenProtocol

/// A project as the sidebar shows it: one name, with a folder on each of its devices.
/// Its server works out which folder is current on each device and where a new chat starts.
struct ProjectRecord: Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var isPinned: Bool
    var position: Int
    var defaultMachineID: String?
    /// The device a new chat in it starts on now: its default while online, else the first
    /// online one, else its default.
    var preferredMachineID: String?
    /// Its devices in the order they joined; on each, the current folder first.
    var folders: [WorkspaceFolderRecord]

    var folderIDs: Set<String> { Set(folders.map(\.id)) }

    /// The devices, in the order they joined, each once.
    var machineIDs: [String] {
        var seen = Set<String>()
        return folders.map(\.machineID).filter { seen.insert($0).inserted }
    }

    /// The folder new chats on `machineID` use.
    func current(on machineID: String) -> WorkspaceFolderRecord? {
        folders.first { $0.machineID == machineID && $0.isCurrent }
    }

    /// The folder a new chat in it uses now: the current one on the preferred device.
    var preferredFolder: WorkspaceFolderRecord? { preferredMachineID.flatMap(current(on:)) }

    /// The device named its default, or its first.
    var defaultMachine: String? {
        defaultMachineID.flatMap { machineIDs.contains($0) ? $0 : nil } ?? machineIDs.first
    }

    /// Pinned ones and the others, each in sidebar order.
    static func split(_ projects: [ProjectRecord]) -> (pinned: [ProjectRecord], unpinned: [ProjectRecord]) {
        (projects.filter(\.isPinned), projects.filter { !$0.isPinned })
    }
}

/// A folder: a directory on one device, in one project.
struct WorkspaceFolderRecord: Identifiable, Hashable, Sendable {
    let id: String
    let projectID: String
    var projectName: String
    /// The machine that owns the folder and runs its sessions.
    let machineID: String
    var rootPath: String?
    /// Woven made the directory, so removing the folder may delete it too.
    var managedRoot: Bool
    /// Extra directories the folder's sessions may read.
    var referencePaths: [String]
    /// New chats in its project use it on its machine.
    var isCurrent: Bool
}

/// Where a project moves among the pinned or other projects: one place, or to
/// the other side of a project it was dragged onto.
enum ProjectMove: Sendable {
    case up
    case down
    case before(String)
    case after(String)
}

/// What a session is doing, as the sidebar and activity rows show it.
enum SessionActivity: Hashable, Sendable {
    case idle
    case working
    /// The turn waits on the person: a question, an approval, a form.
    case blocked
    case failed(String)

    /// What a thread does as the Inbox places it: its own turn's activity,
    /// else its subagents', however deep, as it goes on once they report.
    /// `.blocked` while one of them waits for an approval, which the person may
    /// have to give, though some parents may too; a question is its parent's to
    /// answer, so that one still works. `.idle` while neither the thread nor a
    /// subagent of it runs a turn.
    static func inInbox(own: SessionActivity, subagents: [WorkspaceConversationRecord]) -> SessionActivity {
        switch own {
        case .working, .blocked: return own
        case .idle, .failed: break
        }
        if subagents.contains(where: { $0.activity == .blocked && $0.awaiting == .approval }) { return .blocked }
        return subagents.contains { $0.activity == .working || $0.activity == .blocked } ? .working : .idle
    }
}

/// A session as the sidebar lists it. The transcript lives in its `SessionStore`.
struct WorkspaceConversationRecord: Identifiable, Hashable, Sendable {
    let id: String
    /// The machine that owns the session; it changes only when the chat moves.
    let machineID: String
    var agentID: String?
    var runtimeKind: AgentRuntimeKind?
    /// The server's name for the runtime it runs on.
    let runtime: RuntimeKind
    /// The name of the runtime it runs on, for every runtime a server has.
    var runtimeName: String
    var title: String
    /// Something came that the person has not seen, as its owner lists it.
    var listedUnread: Bool
    var lastMessagePreview: String?
    var lastMessageAt: Date?
    /// The scheduled task that started it.
    var scheduleID: String?
    var isScheduledTask: Bool { scheduleID != nil }
    var folderID: String?
    /// Its place among the pinned chats of its project, lowest first; 0 when not pinned there.
    var pinOrder: Int64
    var isPinned: Bool { pinOrder != 0 }
    var isArchived: Bool
    /// Sort key for the latest settle action, or nil when the chat is unsettled.
    var settledOrder: String?
    /// Its place among those pinned in the Inbox, lowest first; 0 when not pinned there.
    var inboxPinOrder: Int64 = 0
    var activity: SessionActivity
    /// The model, thinking level and permission mode it last saved, which
    /// its composer shows until its owner's live view says what is in effect.
    var model: String? = nil
    var thinking: String? = nil
    var permission: String? = nil
    /// Someone or something has sent it a message. The sidebar and chat
    /// lists leave out a chat with none yet.
    var hasMessages = true
    /// The chat session, or channel chat, that started it as its subagent.
    var parentID: String? = nil
    /// The launching chat for either kind of managed session.
    var managerID: String? = nil
    /// What its running turn waits on the person for, as `activity` is `.blocked`.
    var awaiting: Prompt.Kind? = nil
    /// Where it stands as a subagent, from its synced transcript.
    var subagent: SubagentStanding? = nil
    /// A subagent its parent looks after (`WorkspaceStore.quieted`).
    var isQuiet = false
    /// The pull requests and runs linked to it, first linked first.
    var pullRequests: [PullRequestLink] = []
    var createdAt: Date? = nil

    /// It shows as unread: something came that the person has not seen, and
    /// no parent looks after it. Set false once the person has seen it.
    var unread: Bool {
        get { listedUnread && !isQuiet }
        set { listedUnread = newValue }
    }
}

/// A note or app as the sidebar lists it. The document itself is opened
/// through the documents store.
struct WorkspaceNoteRecord: Identifiable, Hashable, Sendable {
    let id: String
    var projectID: String?
    var title: String
    var kind: NoteArtifactKind
    /// Its place among the pinned notes or apps, lowest first; 0 when not pinned.
    var pinOrder: Int64
    var isPinned: Bool { pinOrder != 0 }
    var createdAt: Date?
    var updatedAt: Date?
    /// One line the sidebar shows under the title: the start of a note's text.
    /// The server derives it.
    var preview: String = ""

    /// The title, or what an untitled one of its kind is called.
    var displayTitle: String { title.isEmpty ? kind.untitledTitle : title }
}

extension NoteArtifactKind {
    /// "Untitled note" or "Untitled app".
    var untitledTitle: String { "Untitled \(displayName.lowercased())" }
}

/// Pinned chats, notes and apps keep the order the person gives them: a new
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

    /// The pinned row, of `ids` in the order shown, whose place `id` takes when dropped
    /// before or after `targetID`: what Move up and Move down pass. Nil when nothing moves.
    static func neighbor(moving id: String, to targetID: String, _ placement: DropPlacement, in ids: [String]) -> String? {
        guard let order = ids.moving(id, to: targetID, placement), let index = order.firstIndex(of: id) else { return nil }
        return ids[index]
    }
}

/// Everything the sidebar lists, across every machine.
struct WorkspaceOverview: Equatable, Sendable {
    /// In sidebar order.
    var projects: [ProjectRecord]
    var conversations: [WorkspaceConversationRecord]
    var notes: [WorkspaceNoteRecord]
    /// Channel chats on every machine, which show only in the
    /// channels' own surfaces and the Inbox.
    var channelChats: [WorkspaceConversationRecord] = []

    static let empty = WorkspaceOverview(projects: [], conversations: [], notes: [])

    /// Every project's folders.
    var folders: [WorkspaceFolderRecord] { projects.flatMap(\.folders) }
    /// The chats the sidebar lists, which a message can attach.
    var listedConversations: [WorkspaceConversationRecord] {
        conversations.filter { $0.hasMessages || $0.managerID != nil }
    }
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
