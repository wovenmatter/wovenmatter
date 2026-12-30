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

/// A device has synced and can answer requests on this connection.
public struct DeviceReady: Request {
  public static let method = "devices.ready"
  public typealias Reply = Done
  public init() {}
}

/// Identifiers of the Apple devices answering over their own connections.
public struct SubscribeConnectedDevices: Subscription {
  public static let method = "devices.connected"
  public typealias Reply = Set<String>
  public typealias Event = Set<String>
  public init() {}
}

/// A single reading for the open chat. Its messages still arrive through library sync.
public struct ReadChatStatus: Request {
  public static let method = "session.status"
  public struct Reply: Codable, Sendable {
    public var run: RunState
    public var goal: String?
    public init(run: RunState, goal: String?) {
      self.run = run
      self.goal = goal
    }
  }
  public var sessionID: String
  public init(sessionID: String) { self.sessionID = sessionID }
}

/// Ask a connected Apple device to do work in its own app container.
/// The receiving core accepts only the operations it offers to the UI.
public struct OnDevice<R: Request>: Request {
  public static var method: String { "devices." + R.method }
  public typealias Reply = R.Reply
  public var deviceID: String
  public var request: R
  public init(_ deviceID: String, _ request: R) {
    self.deviceID = deviceID
    self.request = request
  }
}

/// Every Mac and Linux machine in the library, with what this server knows
/// of it now. This machine's own entry carries the tailnet address and port
/// its server listens on, when it listens on the tailnet.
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

/// Removes another machine or a device: deletes it, its sessions and its
/// folders from every library. A machine cannot remove itself.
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

/// Every device in the library. `machines.list` lists only Macs and Linux
/// machines; `machines.remove` removes a device too.
public struct ListDevices: Request {
  public static let method = "devices.list"
  public typealias Reply = [DeviceStatus]
  public init() {}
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
  /// One of the model's speeds (`SessionConfiguration.modelSpeeds`), for
  /// its first turn on; one the model does not offer is left alone.
  public var speed: String?
  /// The groups of Woven tools it may use.
  public var tools: Set<ToolGroup>?
  public var text: String
  public var attachments: [Attachment]
  /// What the person had open beside the chat, as `SendTurn.context`.
  public var context: String?
  /// The machine whose app the person sent it from, as `SendTurn.fromMachine`.
  public var fromMachine: String?
  /// It works in a new worktree of its folder's git repository, on a new
  /// branch from the default branch of `origin`, rather than in the folder.
  public var worktree: Bool
  public init(runtime: RuntimeKind, title: String, folderID: String? = nil, model: String? = nil, thinking: String? = nil,
              permission: String? = nil, speed: String? = nil, tools: Set<ToolGroup>? = nil, text: String,
              attachments: [Attachment] = [], context: String? = nil, fromMachine: String? = nil, worktree: Bool = false) {
    self.runtime = runtime
    self.title = title
    self.folderID = folderID
    self.model = model
    self.thinking = thinking
    self.permission = permission
    self.speed = speed
    self.tools = tools
    self.text = text
    self.attachments = attachments
    self.context = context
    self.fromMachine = fromMachine
    self.worktree = worktree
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
  /// Pins or unpins it in the Inbox alone. Pinning un-settles it, and settling unpins it.
  public var inboxPinned: Bool?
  /// Moves it among those pinned in the Inbox.
  public var inboxPinOrder: Int64?
  public var folderID: String?
  /// Takes the session out of its folder; wins over `folderID`.
  public var removeFromFolder: Bool?
  /// The groups of Woven tools it may use from now on.
  public var tools: Set<ToolGroup>?
  public init(sessionID: String, title: String? = nil, archived: Bool? = nil, pinned: Bool? = nil, pinOrder: Int64? = nil,
              read: Bool? = nil, settled: Bool? = nil, inboxPinned: Bool? = nil, inboxPinOrder: Int64? = nil,
              folderID: String? = nil, removeFromFolder: Bool? = nil, tools: Set<ToolGroup>? = nil) {
    self.sessionID = sessionID
    self.title = title
    self.archived = archived
    self.pinned = pinned
    self.pinOrder = pinOrder
    self.read = read
    self.settled = settled
    self.inboxPinned = inboxPinned
    self.inboxPinOrder = inboxPinOrder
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

  /// Every item saved of a session, oldest first, a page at a time. A page can stop at its size well
  /// short of its limit, so only an empty one is the end.
  public static func all(of sessionID: String, isolation: isolated (any Actor)? = #isolation,
                         call: (SessionItems) async throws -> [SessionItem]) async throws -> [SessionItem] {
    var items: [SessionItem] = []
    while true {
      let page = try await call(SessionItems(sessionID: sessionID, afterSequence: items.last?.sequence ?? 0, limit: 1000))
      if page.isEmpty { return items }
      items += page
    }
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

/// The model, thinking level and permission mode the chat's next message
/// would switch it to `runtime` with (`SendTurn.runtime`), as its owner works
/// them out: those picked here over what the chat last ran with on that
/// harness, while it can pick up its native session there, or else over
/// what a new chat with it starts with. The composer shows them while the
/// switch waits for Send.
public struct SwitchChoices: Request {
  public static let method = "session.switchChoices"
  public typealias Reply = RuntimeChoices
  public var sessionID: String
  public var runtime: RuntimeKind
  public var model: String?
  public var thinking: String?
  public var permission: String?

  public init(sessionID: String, runtime: RuntimeKind, model: String? = nil, thinking: String? = nil,
              permission: String? = nil) {
    self.sessionID = sessionID
    self.runtime = runtime
    self.model = model
    self.thinking = thinking
    self.permission = permission
  }
}

/// Sends a turn. Replies once the message is saved and the runtime took it.
/// Each attachment's content is already in the server's content store
/// (`PutContent`). `context` is what the person had open beside the chat
/// when they sent it: the runtime receives it before the text, and only the
/// text is saved.
///
/// `runtime`, when it is another harness than the chat's, switches the chat
/// to it before the message goes, as the person picked it in the composer:
/// the harness this chat used before picks up its own native session and is
/// given what it missed, and one it has not used starts a new one given the
/// conversation so far. `model`, `thinking` and `permission` are what the
/// person picked for it; each one left nil is what the chat last ran with on
/// that harness, or else what a new chat with it starts with. A switch is
/// refused with `busy` while a turn runs or a question waits. With the
/// chat's own harness, or none, they take as `ConfigureSession`'s do.
public struct SendTurn: Request {
  public static let method = "session.send"
  public typealias Reply = Done
  /// The longest `context`, in UTF-16 code units (JavaScript's string
  /// length), for sessions and channels alike.
  public static let maximumContextLength = 4_000
  public var sessionID: String
  public var text: String
  public var attachments: [Attachment]
  public var context: String?
  /// The machine whose app the person sent it from: the browser calls of
  /// the turn that answers it use that Mac's window.
  public var fromMachine: String?
  public var runtime: RuntimeKind?
  public var model: String?
  public var thinking: String?
  public var permission: String?
  public init(sessionID: String, text: String, attachments: [Attachment] = [], context: String? = nil,
              fromMachine: String? = nil, runtime: RuntimeKind? = nil, model: String? = nil, thinking: String? = nil,
              permission: String? = nil) {
    self.sessionID = sessionID
    self.text = text
    self.attachments = attachments
    self.context = context
    self.fromMachine = fromMachine
    self.runtime = runtime
    self.model = model
    self.thinking = thinking
    self.permission = permission
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    sessionID = try container.decode(String.self, forKey: .sessionID)
    text = try container.decode(String.self, forKey: .text)
    attachments = try container.decodeIfPresent([Attachment].self, forKey: .attachments) ?? []
    context = try container.decodeIfPresent(String.self, forKey: .context)
    fromMachine = try container.decodeIfPresent(String.self, forKey: .fromMachine)
    runtime = try container.decodeIfPresent(RuntimeKind.self, forKey: .runtime)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    thinking = try container.decodeIfPresent(String.self, forKey: .thinking)
    permission = try container.decodeIfPresent(String.self, forKey: .permission)
  }
}

/// Changes a session's model, thinking level, permission mode or speed. Fields left
/// nil stay. Starts the runtime's process if it is not running. Replies with
/// the configuration the runtime confirmed.
public struct ConfigureSession: Request {
  public static let method = "session.configure"
  public typealias Reply = SessionConfiguration
  public var sessionID: String
  public var model: String?
  public var thinking: String?
  public var permission: String?
  /// One of the configuration's `speeds`.
  public var speed: String?
  public init(sessionID: String, model: String? = nil, thinking: String? = nil, permission: String? = nil,
              speed: String? = nil) {
    self.sessionID = sessionID
    self.model = model
    self.thinking = thinking
    self.permission = permission
    self.speed = speed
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

/// Moves a chat to a device, into its project's folder there or into no
/// project, sent to the server of the machine that owns it. It stays the
/// same chat, with its transcript and choices; when anything was said in it,
/// the runtime there goes on in a new native session, whose first turn is
/// told where the conversation so far is saved, and the chat says it moved.
/// A phone takes the history, leaving code on the computer. Between
/// computers, its git work comes along into the copy
/// of that repository there; without one there, it is refused with
/// `cloneNeeded` unless `clone` says to clone the repository there first. A
/// running turn stops for the move; within the chat's project its agent
/// goes on there, and into another project it does as `keepGoing` says,
/// refused with `keepGoingNeeded` until it is given. Both questions come
/// before anything of the move happens.
public struct MoveSession: Request {
  public static let method = "session.move"
  public typealias Reply = Session
  public var sessionID: String
  public var machineID: String
  /// Nil moves it out of any project.
  public var folderID: String?
  public var clone: Bool
  public var keepGoing: Bool?
  /// The person agreed to leave the checkout behind. This says nothing about an active turn.
  public var historyOnly: Bool?
  public init(sessionID: String, machineID: String, folderID: String?, clone: Bool = false, keepGoing: Bool? = nil,
              historyOnly: Bool? = nil) {
    self.sessionID = sessionID
    self.machineID = machineID
    self.folderID = folderID
    self.clone = clone
    self.keepGoing = keepGoing
    self.historyOnly = historyOnly
  }
}

/// Moves a chat whose owner is not reachable to the machine this is sent to,
/// into its folder `folderID` there or into no project, so the person can go
/// on with it there. That machine takes the chat as its library holds it and
/// owns it from then on; nothing of the chat's working directory comes along,
/// and the owner, back, finds it gone (`closeTaken`). Refused with `notOwner`,
/// naming the owner, while that machine reaches the owner, who moves it then.
public struct TakeOverSession: Request {
  public static let method = "session.takeOver"
  public typealias Reply = Session
  public var sessionID: String
  /// Nil moves it into no project.
  public var folderID: String?
  public init(sessionID: String, folderID: String?) {
    self.sessionID = sessionID
    self.folderID = folderID
  }
}

/// From the server that owns a chat to the server of the machine it would move
/// to, before anything of the move happens: whether that machine can take a
/// chat of `runtime` into `folderID`, or into no project. `repository` names
/// the git repository it works in (`CarriedCode.repository`); without a copy of
/// it there, it is refused with `cloneNeeded` unless `clone` says to clone it.
public struct CheckTakeSession: Request {
  public static let method = "session.checkTake"
  public typealias Reply = Done
  public var runtime: RuntimeKind
  public var folderID: String?
  public var repository: String?
  public var clone: Bool
  public init(runtime: RuntimeKind, folderID: String?, repository: String?, clone: Bool) {
    self.runtime = runtime
    self.folderID = folderID
    self.repository = repository
    self.clone = clone
  }
}

/// From the server that owns a chat to the server of the machine it moves
/// to: that machine takes it once its library holds the session row through
/// `stamp` (including choices made after the last turn) and every item up to
/// `lastSequence`, and owns it from then on. `code` is the git work that
/// comes along, cloning its repository there first when `clone` says so;
/// `continuation`, when set, starts a turn there at once.
public struct TakeSession: Request {
  public static let method = "session.take"
  public typealias Reply = Session
  public var sessionID: String
  public var folderID: String?
  public var lastSequence: Int
  public var stamp: String
  public var code: CarriedCode?
  public var clone: Bool
  public var continuation: String?
  /// Attachment names that remain on the sending device.
  public var filesLeftBehind: [String]?
  public init(sessionID: String, folderID: String?, lastSequence: Int, stamp: String, code: CarriedCode? = nil, clone: Bool = false,
              continuation: String? = nil) {
    self.sessionID = sessionID
    self.folderID = folderID
    self.lastSequence = lastSequence
    self.stamp = stamp
    self.code = code
    self.clone = clone
    self.continuation = continuation
  }
}

/// The git work a moving chat takes along: the commit it is on, its branch,
/// and its uncommitted changes, as commits in a git bundle in the content
/// store of the machine it leaves.
public struct CarriedCode: Codable, Sendable, Hashable {
  /// The repository, as its remote's address names it, else its first commit.
  public var repository: String
  /// That remote's address, to clone the repository from; nil without one.
  public var remote: String?
  /// The name of the repository's directory, for a clone of it.
  public var name: String
  /// Where the chat worked, relative to the repository's top; empty at the top.
  public var path: String
  public var branch: String?
  /// The commit checked out.
  public var tip: String
  /// A commit on `tip` holding the working tree as it was, with untracked
  /// files; `tip` itself when nothing was changed.
  public var snapshot: String
  /// A commit on `tip` holding what was staged, when that differs from `tip`.
  public var staged: String?
  /// The bundle's digest; nil when every commit is on the repository's remotes.
  public var bundle: String?

  public init(repository: String, remote: String?, name: String, path: String, branch: String?, tip: String,
              snapshot: String, staged: String?, bundle: String?) {
    self.repository = repository
    self.remote = remote
    self.name = name
    self.path = path
    self.branch = branch
    self.tip = tip
    self.snapshot = snapshot
    self.staged = staged
    self.bundle = bundle
  }
}

// MARK: Projects and folders

/// Every project, with its folders and where a new chat in it starts now.
public struct ListProjects: Request {
  public static let method = "projects.list"
  public typealias Reply = [Project]
  public init() {}
}

/// Changes a project's name, pin, place in the sidebar or default device. Fields left
/// nil stay; `defaultMachineID` empty goes back to its first device.
public struct UpdateProject: Request {
  public static let method = "projects.update"
  public typealias Reply = Project
  public var projectID: String
  public var name: String?
  public var pinned: Bool?
  public var defaultMachineID: String?
  public init(projectID: String, name: String? = nil, pinned: Bool? = nil, defaultMachineID: String? = nil) {
    self.projectID = projectID
    self.name = name
    self.pinned = pinned
    self.defaultMachineID = defaultMachineID
  }
}

/// Puts the projects in this order in the sidebar.
public struct OrderProjects: Request {
  public static let method = "projects.order"
  public typealias Reply = Done
  public var projectIDs: [String]
  public init(projectIDs: [String]) { self.projectIDs = projectIDs }
}

/// Takes a device's folders out of a project. They become a project of their own, of
/// the same name, with their chats. A project's only device stays.
public struct UnlinkProjectDevice: Request {
  public static let method = "projects.unlink"
  public typealias Reply = Project
  public var projectID: String
  public var machineID: String
  public init(projectID: String, machineID: String) {
    self.projectID = projectID
    self.machineID = machineID
  }
}

/// Removes a project and its folders from every library. Its chats, notes and apps stay,
/// in no project. A directory a server made is deleted only by `DeleteFolder` on its
/// machine first.
public struct DeleteProject: Request {
  public static let method = "projects.delete"
  public typealias Reply = Done
  public var projectID: String
  public init(projectID: String) { self.projectID = projectID }
}

/// Makes a folder on the machine of the server asked, for an existing directory there or,
/// with `path` nil, a new blank directory it makes, named `name`. With `projectID` it
/// joins that project as the current folder on this machine; a directory already a
/// folder here is chosen again, and its project, if another, joins this one with all its
/// devices. Without, it is the first folder of a new project named `name`.
public struct CreateFolder: Request {
  public static let method = "folders.create"
  public typealias Reply = Folder
  public var name: String
  public var path: String?
  public var projectID: String?
  public init(name: String, path: String? = nil, projectID: String? = nil) {
    self.name = name
    self.path = path
    self.projectID = projectID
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
  /// When given, the folder is deleted only while it is still in this project.
  public var projectID: String?
  public init(folderID: String, deleteDirectory: Bool = false, projectID: String? = nil) {
    self.folderID = folderID
    self.deleteDirectory = deleteDirectory
    self.projectID = projectID
  }
}

/// Whether a folder of the machine of the server asked is in a git
/// repository with a commit, so a new chat there may work in a new worktree.
public struct CheckFolderRepository: Request {
  public static let method = "folders.repository"
  public typealias Reply = FolderRepository
  public var folderID: String
  public init(folderID: String) { self.folderID = folderID }
}

public struct FolderRepository: Codable, Sendable, Hashable {
  public var isRepository: Bool
  public init(isRepository: Bool) { self.isRepository = isRepository }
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

/// Sets a setting everywhere; `null` unsets it. The reply is the setting as it is then.
public struct SetSetting: Request {
  public static let method = "settings.set"
  public typealias Reply = Setting
  public var key: String
  public var value: JSONValue
  /// The value this was made from (`null`: unset). When the setting has another by now,
  /// nothing is written and the reply is that one, to make the change again from.
  /// Without it the value is written whatever was there.
  public var replacing: JSONValue?

  public init(key: String, value: JSONValue, replacing: JSONValue? = nil) {
    self.key = key
    self.value = value
    self.replacing = replacing
  }

  private enum CodingKeys: String, CodingKey { case key, value, replacing }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    key = try container.decode(String.self, forKey: .key)
    value = try container.decode(JSONValue.self, forKey: .value)
    // A `null` here says the setting was unset, which is not the same as leaving it out.
    replacing = container.contains(.replacing) ? try container.decode(JSONValue.self, forKey: .replacing) : nil
  }

  /// How many times `change` tries, so a setting others never stop changing holds nothing up.
  public static let attempts = 20

  /// Changes a setting from `value`, the one last read (`null`: unset). Where it was changed
  /// meanwhile, `change` is made again on what it is now. Returns the setting as it is then, or
  /// nil when every attempt met another change, and then nothing was written.
  public static func change(
    _ key: String, from value: JSONValue, isolation: isolated (any Actor)? = #isolation,
    _ change: (JSONValue) throws -> JSONValue, send: (SetSetting) async throws -> Setting
  ) async throws -> Setting? {
    var before = value
    for _ in 0..<attempts {
      let after = try change(before)
      let setting = try await send(SetSetting(key: key, value: after, replacing: before))
      if setting.value == after { return setting }
      before = setting.value
    }
    return nil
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
  /// Rows already present on the receiving device. Recheck each match
  /// because the page may have changed since the device asked for its index.
  public var known: [SyncKey]?
  public init(after: Int64, limit: Int = 500, known: [SyncKey]? = nil) {
    self.after = after
    self.limit = limit
    self.known = known
  }
}

/// How far this server has received the calling device's rows: the cursor
/// the device pulls its own library after, for `sync.push`. Only a device
/// asks, while its library has the server's shape.
public struct SyncCursor: Request {
  public static let method = "sync.cursor"
  public typealias Reply = Int64
  public init() {}
}

/// The keys of the next page, to avoid downloading the same history from
/// every server a device learns about.
public struct SyncIndex: Request {
  public static let method = "sync.index"
  public typealias Reply = SyncSummary
  public var after: Int64
  public init(after: Int64) { self.after = after }
}

/// Offers a page before uploading its contents. The reply names the indexes
/// to send. An empty reply acknowledges the whole page.
public struct SyncOffer: Request {
  public static let method = "sync.offer"
  public typealias Reply = [Int]
  public var summary: SyncSummary
  public init(summary: SyncSummary) { self.summary = summary }
}

/// Rows of the calling device's library the server still needs.
/// The server applies them as if it had pulled them and records `page.next`
/// as its cursor for the device. Only a device sends it, while its library
/// has the server's shape.
public struct SyncPush: Request {
  public static let method = "sync.push"
  public typealias Reply = Done
  public var page: SyncPage
  public init(page: SyncPage) { self.page = page }
}

/// Puts a file into the server's content store, for attaching to a turn.
public struct PutContent: Request {
  public static let method = "content.put"
  public typealias Reply = ContentRef
  /// The most one message carries: the data is sent as Base64, four bytes for
  /// every three, with a little room for the rest of the request.
  public static let maximumSize = Int64((Message.maximumSize - 1024) / 4 * 3)
  public var data: Data
  public init(data: Data) { self.data = data }
}

/// One part of a device's file, in order, on one connection.
public struct PutContentPart: Request {
  public static let method = "content.putPart"
  public typealias Reply = Done
  public static let partSize = 512 << 10
  public static let maximumSize: Int64 = 48 << 20
  public var digest: String
  public var offset: Int64
  public var size: Int64
  public var data: Data
  public init(digest: String, offset: Int64, size: Int64, data: Data) {
    self.digest = digest
    self.offset = offset
    self.size = size
    self.data = data
  }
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
