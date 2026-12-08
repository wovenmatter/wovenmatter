import Foundation

// Every request a client or another server can make. A new one is a struct
// here and a handler in the server.

// MARK: Connections

/// Ends a subscription the caller opened. `subscription` is its request id.
public struct Unsubscribe: Request {
  public static let method = "unsubscribe"
  public typealias Reply = Done
  public var subscription: String
  public init(subscription: String) { self.subscription = subscription }
}

// MARK: Machines

/// Every machine in the library, with what this server knows of it now.
public struct ListMachines: Request {
  public static let method = "machines.list"
  public typealias Reply = [MachineStatus]
  public init() {}
}

/// The machines as `ListMachines` reports them, then the whole list again
/// whenever it changes: a machine added, renamed or removed, or another
/// machine's server linked or lost, with where it answers.
public struct SubscribeMachines: Subscription {
  public static let method = "machines.subscribe"
  public typealias Reply = [MachineStatus]
  public typealias Event = [MachineStatus]
  public init() {}
}

/// Removes another machine: deletes it, its sessions and its folders from
/// every library. A machine cannot remove itself.
public struct RemoveMachine: Request {
  public static let method = "machines.remove"
  public typealias Reply = Done
  public var machineID: String
  public init(machineID: String) { self.machineID = machineID }
}

/// Renames a machine, the one of the server asked when `machineID` is nil.
/// The name syncs; the newest rename wins.
public struct RenameMachine: Request {
  public static let method = "machines.rename"
  public typealias Reply = Machine
  public var name: String
  public var machineID: String?
  public init(name: String, machineID: String? = nil) {
    self.name = name
    self.machineID = machineID
  }
}

// MARK: Sessions

/// Sessions in the library, most recently active first. `machineID` limits
/// them to one machine. With `ids`, only those of them the library holds,
/// archived or not.
public struct ListSessions: Request {
  public static let method = "sessions.list"
  public typealias Reply = [Session]
  public var machineID: String?
  public var includeArchived: Bool
  public var ids: [String]?
  public init(machineID: String? = nil, includeArchived: Bool = false, ids: [String]? = nil) {
    self.machineID = machineID
    self.includeArchived = includeArchived
    self.ids = ids
  }
}

/// Starts a session on the machine of the server asked.
public struct CreateSession: Request {
  public static let method = "sessions.create"
  public typealias Reply = Session
  public var runtime: RuntimeKind
  public var title: String
  public var folderID: String?
  public init(runtime: RuntimeKind, title: String, folderID: String? = nil) {
    self.runtime = runtime
    self.title = title
    self.folderID = folderID
  }
}

/// Starts a chat the person wrote in the app, with its first message, on the
/// machine of the server asked: the session is saved with its choices and
/// tools in one write, each choice checked against what the runtime offers once it is
/// open, and the message goes as `SendTurn` sends one; `/goal OBJECTIVE`
/// without attachments sets its goal as `SetGoal` does instead. A choice or
/// tools left nil is what a new chat takes. Replies once the message is saved
/// and the runtime took it. If a choice is refused or the message cannot go,
/// the session is removed while nothing was said in it, and the error says
/// why. Each attachment's content is already in the server's content store.
public struct StartSession: Request {
  public static let method = "sessions.start"
  public typealias Reply = Session
  public var runtime: RuntimeKind
  public var title: String
  public var folderID: String?
  public var model: String?
  public var thinking: String?
  public var permission: String?
  /// The groups of Woven tools it may use.
  public var tools: Set<ToolGroup>?
  public var text: String
  public var attachments: [Attachment]
  /// What the person had open beside the chat, as `SendTurn.context`.
  public var context: String?
  /// The machine whose app the person sent it from, as `SendTurn.fromMachine`.
  public var fromMachine: String?
  public init(runtime: RuntimeKind, title: String, folderID: String? = nil, model: String? = nil, thinking: String? = nil,
              permission: String? = nil, tools: Set<ToolGroup>? = nil, text: String, attachments: [Attachment] = [],
              context: String? = nil, fromMachine: String? = nil) {
    self.runtime = runtime
    self.title = title
    self.folderID = folderID
    self.model = model
    self.thinking = thinking
    self.permission = permission
    self.tools = tools
    self.text = text
    self.attachments = attachments
    self.context = context
    self.fromMachine = fromMachine
  }
}

/// Changes a session's title, folder, archived or pinned flag, or whether the
/// person has read it. Fields left nil stay. Pinning puts it after the other
/// pinned ones; `pinOrder` moves it among them.
public struct UpdateSession: Request {
  public static let method = "sessions.update"
  public typealias Reply = Session
  public var sessionID: String
  public var title: String?
  public var archived: Bool?
  public var pinned: Bool?
  public var pinOrder: Int64?
  /// True marks everything in it read; false marks it unread again.
  public var read: Bool?
  /// True settles it until something newer comes; false brings it back.
  public var settled: Bool?
  public var folderID: String?
  /// Takes the session out of its folder; wins over `folderID`.
  public var removeFromFolder: Bool?
  /// The groups of Woven tools it may use from now on.
  public var tools: Set<ToolGroup>?
  public init(sessionID: String, title: String? = nil, archived: Bool? = nil, pinned: Bool? = nil, pinOrder: Int64? = nil,
              read: Bool? = nil, settled: Bool? = nil, folderID: String? = nil, removeFromFolder: Bool? = nil,
              tools: Set<ToolGroup>? = nil) {
    self.sessionID = sessionID
    self.title = title
    self.archived = archived
    self.pinned = pinned
    self.pinOrder = pinOrder
    self.read = read
    self.settled = settled
    self.folderID = folderID
    self.removeFromFolder = removeFromFolder
    self.tools = tools
  }
}

/// Deletes a session and its transcript from every library.
public struct DeleteSession: Request {
  public static let method = "sessions.delete"
  public typealias Reply = Done
  public var sessionID: String
  public init(sessionID: String) { self.sessionID = sessionID }
}

/// A session's saved items from the library, in order. Any server can answer
/// for any machine's session. With `beforeSequence`, the newest items before
/// it instead, for paging back. A page also stops once its size is large, so
/// it may hold fewer than `limit`. With `ids`, those items whole, in order,
/// and nothing else; a reply that stops at its size leaves the rest to ask
/// for again.
public struct SessionItems: Request {
  public static let method = "sessions.items"
  public typealias Reply = [SessionItem]
  public var sessionID: String
  public var afterSequence: Int
  public var beforeSequence: Int?
  public var limit: Int?
  public var ids: [String]?
  public init(sessionID: String, afterSequence: Int = 0, beforeSequence: Int? = nil, limit: Int? = nil,
              ids: [String]? = nil) {
    self.sessionID = sessionID
    self.afterSequence = afterSequence
    self.beforeSequence = beforeSequence
    self.limit = limit
    self.ids = ids
  }
}

/// A page of a session as a reader sees it (`SessionPage`), from the
/// library: the newest `messages` items before `beforeSequence` (or of
/// all) other than tool calls and a turn's end, from the start of the
/// oldest one's turn (the person's message, or the item after the turn
/// before it ended), each finished turn's work in a block. Any server can
/// answer for any machine's session.
public struct SessionTranscript: Request {
  public static let method = "sessions.transcript"
  public typealias Reply = SessionPage
  public var sessionID: String
  public var beforeSequence: Int?
  public var messages: Int
  public init(sessionID: String, beforeSequence: Int? = nil, messages: Int = SessionPage.messages) {
    self.sessionID = sessionID
    self.beforeSequence = beforeSequence
    self.messages = messages
  }
}

/// The live view of a session, from its owning machine's server only. Replies
/// with a snapshot, then delivers live events.
public struct SubscribeSession: Subscription {
  public static let method = "session.subscribe"
  public typealias Reply = SessionSnapshot
  public typealias Event = SessionEvent
  public var sessionID: String
  public init(sessionID: String) { self.sessionID = sessionID }
}

/// What the sessions this machine owns are doing, for lists: replies with
/// every session that is not idle, then delivers each change.
public struct SubscribeRunStates: Subscription {
  public static let method = "sessions.runStates"
  public typealias Reply = [SessionRunState]
  public typealias Event = SessionRunState
  public init() {}
}

/// Sends a turn. Replies once the message is saved and the runtime took it.
/// Each attachment's content is already in the server's content store
/// (`PutContent`). `context` is what the person had open beside the chat
/// when they sent it: the runtime receives it before the text, and only the
/// text is saved.
public struct SendTurn: Request {
  public static let method = "session.send"
  public typealias Reply = Done
  /// The longest `context`, in UTF-16 code units (JavaScript's string
  /// length), for sessions and bots alike.
  public static let maximumContextLength = 4_000
  public var sessionID: String
  public var text: String
  public var attachments: [Attachment]
  public var context: String?
  /// The machine whose app the person sent it from: the browser calls of
  /// the turn that answers it use that Mac's window.
  public var fromMachine: String?
  public init(sessionID: String, text: String, attachments: [Attachment] = [], context: String? = nil,
              fromMachine: String? = nil) {
    self.sessionID = sessionID
    self.text = text
    self.attachments = attachments
    self.context = context
    self.fromMachine = fromMachine
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    sessionID = try container.decode(String.self, forKey: .sessionID)
    text = try container.decode(String.self, forKey: .text)
    attachments = try container.decodeIfPresent([Attachment].self, forKey: .attachments) ?? []
    context = try container.decodeIfPresent(String.self, forKey: .context)
    fromMachine = try container.decodeIfPresent(String.self, forKey: .fromMachine)
  }
}

/// Changes a session's model, thinking level or permission mode. Fields left
/// nil stay. Starts the runtime's process if it is not running. Replies with
/// the configuration the runtime confirmed.
public struct ConfigureSession: Request {
  public static let method = "session.configure"
  public typealias Reply = SessionConfiguration
  public var sessionID: String
  public var model: String?
  public var thinking: String?
  public var permission: String?
  public init(sessionID: String, model: String? = nil, thinking: String? = nil, permission: String? = nil) {
    self.sessionID = sessionID
    self.model = model
    self.thinking = thinking
    self.permission = permission
  }
}

/// Answers a prompt the runtime is waiting on.
public struct AnswerPrompt: Request {
  public static let method = "session.answer"
  public typealias Reply = Done
  public var sessionID: String
  public var promptID: String
  public var answer: PromptAnswer
  public init(sessionID: String, promptID: String, answer: PromptAnswer) {
    self.sessionID = sessionID
    self.promptID = promptID
    self.answer = answer
  }
}

/// Interrupts the running turn. The runtime's process stays.
public struct InterruptTurn: Request {
  public static let method = "session.interrupt"
  public typealias Reply = Done
  public var sessionID: String
  public init(sessionID: String) { self.sessionID = sessionID }
}

/// Stops the runtime's process for the session. The next turn resumes it.
public struct StopSession: Request {
  public static let method = "session.stop"
  public typealias Reply = Done
  public var sessionID: String
  public init(sessionID: String) { self.sessionID = sessionID }
}

/// Continues a chat whose native session the runtime lost: the same session
/// goes on in a new native session, whose first turn is told where the
/// conversation so far is saved. A chat that has not lost its native
/// session is left as it is.
public struct ContinueSession: Request {
  public static let method = "session.continue"
  public typealias Reply = Done
  public var sessionID: String
  public init(sessionID: String) { self.sessionID = sessionID }
}

// MARK: Workspaces and folders

/// Every workspace, with its folders and where a new chat in it starts now.
public struct ListWorkspaces: Request {
  public static let method = "workspaces.list"
  public typealias Reply = [Workspace]
  public init() {}
}

/// Changes a workspace's name, pin, place in the sidebar or default device. Fields left
/// nil stay; `defaultMachineID` empty goes back to its first device.
public struct UpdateWorkspace: Request {
  public static let method = "workspaces.update"
  public typealias Reply = Workspace
  public var workspaceID: String
  public var name: String?
  public var pinned: Bool?
  public var defaultMachineID: String?
  public init(workspaceID: String, name: String? = nil, pinned: Bool? = nil, defaultMachineID: String? = nil) {
    self.workspaceID = workspaceID
    self.name = name
    self.pinned = pinned
    self.defaultMachineID = defaultMachineID
  }
}

/// Puts the workspaces in this order in the sidebar.
public struct OrderWorkspaces: Request {
  public static let method = "workspaces.order"
  public typealias Reply = Done
  public var workspaceIDs: [String]
  public init(workspaceIDs: [String]) { self.workspaceIDs = workspaceIDs }
}

/// Takes a device's folders out of a workspace. They become a workspace of their own, of
/// the same name, with their chats. A workspace's only device stays.
public struct UnlinkWorkspaceDevice: Request {
  public static let method = "workspaces.unlink"
  public typealias Reply = Workspace
  public var workspaceID: String
  public var machineID: String
  public init(workspaceID: String, machineID: String) {
    self.workspaceID = workspaceID
    self.machineID = machineID
  }
}

/// Removes a workspace and its folders from every library. Its chats, notes and apps stay,
/// in no workspace. A directory a server made is deleted only by `DeleteFolder` on its
/// machine first.
public struct DeleteWorkspace: Request {
  public static let method = "workspaces.delete"
  public typealias Reply = Done
  public var workspaceID: String
  public init(workspaceID: String) { self.workspaceID = workspaceID }
}

/// Makes a folder on the machine of the server asked, for an existing directory there or,
/// with `path` nil, a new blank directory it makes, named `name`. With `workspaceID` it
/// joins that workspace as the current folder on this machine; a directory already a
/// folder here is chosen again, and its workspace, if another, joins this one with all its
/// devices. Without, it is the first folder of a new workspace named `name`.
public struct CreateFolder: Request {
  public static let method = "folders.create"
  public typealias Reply = Folder
  public var name: String
  public var path: String?
  public var workspaceID: String?
  public init(name: String, path: String? = nil, workspaceID: String? = nil) {
    self.name = name
    self.path = path
    self.workspaceID = workspaceID
  }
}

/// Changes the other directories on a folder's machine its agents may use.
public struct UpdateFolder: Request {
  public static let method = "folders.update"
  public typealias Reply = Folder
  public var folderID: String
  public var references: [String]
  public init(folderID: String, references: [String]) {
    self.folderID = folderID
    self.references = references
  }
}

/// Removes a folder from every library. With `deleteDirectory`, also deletes
/// the directory the server made for it; only the owning machine's server
/// does that, and never for a directory the person linked.
public struct DeleteFolder: Request {
  public static let method = "folders.delete"
  public typealias Reply = Done
  public var folderID: String
  public var deleteDirectory: Bool
  /// When given, the folder is deleted only while it is still in this workspace.
  public var workspaceID: String?
  public init(folderID: String, deleteDirectory: Bool = false, workspaceID: String? = nil) {
    self.folderID = folderID
    self.deleteDirectory = deleteDirectory
    self.workspaceID = workspaceID
  }
}

/// The directories directly inside `path` on the machine of the server asked
/// (its home directory when nil), for choosing a folder's location.
public struct ListDirectories: Request {
  public static let method = "folders.directories"
  public typealias Reply = DirectoryListing
  public var path: String?
  public init(path: String? = nil) { self.path = path }
}

// MARK: Settings

public struct ListSettings: Request {
  public static let method = "settings.list"
  public typealias Reply = [Setting]
  public init() {}
}

public struct SetSetting: Request {
  public static let method = "settings.set"
  public typealias Reply = Setting
  public var key: String
  public var value: JSONValue
  public init(key: String, value: JSONValue) {
    self.key = key
    self.value = value
  }
}

// MARK: Library and sync

/// Announces every change to the library the server holds. Other servers pull
/// when they hear it; a UI refreshes what it shows.
public struct SubscribeLibrary: Subscription {
  public static let method = "library.subscribe"
  public typealias Reply = LibraryEvent
  public typealias Event = LibraryEvent
  public init() {}
}

/// Rows of every synced table whose `changed` is above `after`.
public struct SyncPull: Request {
  public static let method = "sync.pull"
  public typealias Reply = SyncPage
  public var after: Int64
  public var limit: Int
  public init(after: Int64, limit: Int = 500) {
    self.after = after
    self.limit = limit
  }
}

/// Puts a file into the server's content store, for attaching to a turn.
public struct PutContent: Request {
  public static let method = "content.put"
  public typealias Reply = ContentRef
  public var data: Data
  public init(data: Data) { self.data = data }
}

/// Part of a file in the content store, by digest. A local caller may ask
/// for content another machine holds; the server fetches it first.
public struct FetchContent: Request {
  public static let method = "content.fetch"
  public typealias Reply = ContentChunk
  public var digest: String
  public var offset: Int64
  public var length: Int
  public init(digest: String, offset: Int64 = 0, length: Int = 4 << 20) {
    self.digest = digest
    self.offset = offset
    self.length = length
  }
}
