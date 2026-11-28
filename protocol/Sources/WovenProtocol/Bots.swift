import Foundation

// The bots and the Forum. There is one set of bots, on one host (the
// synced setting `bots.host`, a machine identifier); only that machine's
// server runs the bots runtime. Any server answers these: the host's server
// itself, every other one by asking the host's server.
//
// The runtime's own requests and messages are defined once, in
// `bots/src/protocol.ts`. They pass through `BotsCall` and `SubscribeBots`
// as JSON; `BotsWire.swift` decodes what the UI shows.

/// The setting that names the bots' host.
public let botsHostSetting = "bots.host"
/// The setting that says which bots may use the Woven tools, and which
/// groups of them: a `BotsWovenTools`.
public let botsWovenToolsSetting = "bots.wovenTools"

/// The setting `bots.wovenTools`: `{"paused": Bool, "denied": [bot identifier],
/// "groups": [group], "botGroups": {bot identifier: [group]}}`, each part
/// optional. Every bot may use the Woven tools unless they are paused for all
/// or denied to it. A bot may use the groups it has its own set of, else the
/// groups every bot may use, else `ToolGroup.standard`.
public struct BotsWovenTools: Codable, Sendable, Hashable {
  /// No bot may use the Woven tools.
  public var paused: Bool
  /// The bots that may not.
  public var denied: [String]
  /// What every bot without its own set may use; nil means `ToolGroup.standard`.
  public var groups: Set<ToolGroup>?
  /// A bot's own set, in place of `groups`.
  public var botGroups: [String: Set<ToolGroup>]

  public init(paused: Bool = false, denied: [String] = [], groups: Set<ToolGroup>? = nil,
              botGroups: [String: Set<ToolGroup>] = [:]) {
    self.paused = paused
    self.denied = denied
    self.groups = groups
    self.botGroups = botGroups
  }

  /// The bot may use the Woven tools.
  public func allows(_ botID: String) -> Bool { !paused && !denied.contains(botID) }

  /// What every bot without its own set may use.
  public var defaultGroups: Set<ToolGroup> { groups ?? ToolGroup.standard }

  /// The groups the bot may use.
  public func groups(for botID: String) -> Set<ToolGroup> { botGroups[botID] ?? defaultGroups }

  private enum CodingKeys: String, CodingKey { case paused, denied, groups, botGroups }

  /// Each part is read on its own, and a part that is there but not as written grants nothing,
  /// while the valid parts beside it keep their meaning; only a part that is absent (or null)
  /// takes its default. A `paused` that is not a Bool, or a `denied` that is not a list of
  /// names, pauses every bot. A `groups` that is not a list of names is no group, and so is a
  /// bot's own entry that is not; a `botGroups` that is not an object leaves every bot with no
  /// group. A group name this release does not know is left out. A value that is not an object
  /// fails to decode.
  public init(from decoder: any Decoder) throws {
    let fields = try [String: JSONValue](from: decoder)
    func present(_ key: CodingKeys) -> JSONValue? {
      guard let value = fields[key.rawValue], value != .null else { return nil }
      return value
    }
    func names(_ value: JSONValue) -> [String]? {
      guard let list = value.array else { return nil }
      let names = list.compactMap(\.string)
      return names.count == list.count ? names : nil
    }
    func groups(_ value: JSONValue) -> Set<ToolGroup> {
      Set((names(value) ?? []).compactMap(ToolGroup.init(rawValue:)))
    }
    var paused = false
    if let value = present(.paused) { paused = value.bool ?? true }
    var denied: [String] = []
    if let value = present(.denied) {
      if let list = names(value) { denied = list } else { paused = true }
    }
    self.paused = paused
    self.denied = denied
    self.groups = present(.groups).map(groups)
    botGroups = [:]
    if let value = present(.botGroups) {
      if let entries = value.objectValue { botGroups = entries.mapValues(groups) } else { self.groups = [] }
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    func names(_ groups: Set<ToolGroup>) -> [String] { groups.map(\.rawValue).sorted() }
    try container.encode(paused, forKey: .paused)
    try container.encode(denied, forKey: .denied)
    try container.encodeIfPresent(groups.map(names), forKey: .groups)
    if !botGroups.isEmpty { try container.encode(botGroups.mapValues(names), forKey: .botGroups) }
  }
}

/// What the bots runtime on the host is doing.
public enum BotsState: String, Codable, Sendable, Hashable {
  /// No host is chosen.
  case off
  case starting
  case ready
  /// The host's server cannot be reached.
  case unreachable
  /// The runtime or its container engine failed; `message` says why.
  case failed
  /// The bots are stopped here while they move to another machine; `transfer` says how far.
  case transferring
}

/// The host's memory and disk, for Settings > Bots > Resources.
public struct BotsCapacity: Codable, Sendable, Hashable {
  public var memoryBytes: Int64
  public var diskTotalBytes: Int64
  public var diskFreeBytes: Int64
  /// What the bots already store.
  public var diskUsedByBotsBytes: Int64?

  public init(memoryBytes: Int64, diskTotalBytes: Int64, diskFreeBytes: Int64, diskUsedByBotsBytes: Int64? = nil) {
    self.memoryBytes = memoryBytes
    self.diskTotalBytes = diskTotalBytes
    self.diskFreeBytes = diskFreeBytes
    self.diskUsedByBotsBytes = diskUsedByBotsBytes
  }
}

/// The bots' host and the state of its runtime.
public struct BotsStatus: Codable, Sendable, Hashable {
  public var hostMachineID: String?
  public var state: BotsState
  public var message: String?
  /// The container engine: "mac-vm" or "linux-dockerd".
  public var engine: String?
  public var capacity: BotsCapacity?
  /// A transfer to another machine, while one runs.
  public var transfer: BotsTransferProgress?
  /// What the host's container engine needs: installing before the bots can
  /// start, or updating while they run.
  public var engineSetup: BotsEngineSetup?

  public init(hostMachineID: String?, state: BotsState, message: String? = nil, engine: String? = nil,
              capacity: BotsCapacity? = nil, transfer: BotsTransferProgress? = nil, engineSetup: BotsEngineSetup? = nil) {
    self.hostMachineID = hostMachineID
    self.state = state
    self.message = message
    self.engine = engine
    self.capacity = capacity
    self.transfer = transfer
    self.engineSetup = engineSetup
  }
}

/// Something a machine's bots container engine needs done as root. Only a
/// Linux engine is installed or updated, with sudo; a Mac's VM is only removed.
public struct BotsEngineSetup: Codable, Sendable, Hashable {
  public enum Action: String, Codable, Sendable, Hashable {
    /// The host has no engine yet.
    case install
    /// The host's engine differs from the one its server carries. The bots
    /// keep running meanwhile.
    case update
    /// The bots moved away from this machine and their engine is still there.
    case remove
  }

  public var action: Action
  /// sudo on that machine asks for the account's password.
  public var needsPassword: Bool
  /// The server is doing it now.
  public var running: Bool

  public init(action: Action, needsPassword: Bool, running: Bool = false) {
    self.action = action
    self.needsPassword = needsPassword
    self.running = running
  }
}

/// What this machine's bots engine needs done, if anything: on the host what
/// `BotsStatus.engineSetup` says; on another machine `remove` when the bots
/// left their engine there, else what installing its engine needs, so the
/// bots can be moved there. Sent to that machine's server.
public struct ReadBotsEngine: Request {
  public static let method = "bots.engine"
  public typealias Reply = BotsEngineSetup?
  public init() {}
}

/// Installs, updates or removes this machine's bots container engine, and
/// replies once that is done, which for an install can take minutes. Sent to
/// that machine's server. The server runs the command with `sudo -n`; when
/// sudo asks for a password it fails with `passwordNeeded` unless `password`
/// was given, and a password sudo refuses fails with `wrongPassword`. The
/// password is used for this request only, given only to a command sudo asked
/// it for, and never kept. Removing the engine also removes everything the
/// bots stored in it; on a Mac it deletes the bots' VM. The bots' current
/// host removes its own engine only when `removingMachine`.
public struct SetUpBotsEngine: Request {
  public static let method = "bots.engine.setUp"
  public typealias Reply = Done
  public var action: BotsEngineSetup.Action
  public var password: String?
  /// The machine is being removed from Woven Matter.
  public var removingMachine: Bool
  public init(action: BotsEngineSetup.Action, password: String? = nil, removingMachine: Bool = false) {
    self.action = action
    self.password = password
    self.removingMachine = removingMachine
  }
}

/// Passes one request through to the bots runtime: `request` is a request of
/// `bots/src/protocol.ts` without its `id`. Replies with the runtime's result.
/// `conversation.open` and `forum.open` go through `SubscribeBots` instead.
public struct BotsCall: Request {
  public static let method = "bots.call"
  public typealias Reply = JSONValue
  public var request: JSONValue
  public init(request: JSONValue) { self.request = request }
}

/// The bots runtime's messages. Without `open`, the messages for everyone
/// (`bots.changed`, `forum.changed`, `runtime.update`…). With `open` (a
/// `conversation.open` or `forum.open` request), that conversation or room:
/// the reply carries its snapshot and the events are its `event`,
/// `forum.post` and `forum.thinking` messages; ending the subscription closes
/// it in the runtime. Every subscription also hears status changes.
public struct SubscribeBots: Subscription {
  public static let method = "bots.subscribe"
  public typealias Reply = BotsOpened
  public typealias Event = BotsEvent
  public var open: JSONValue?
  public init(open: JSONValue? = nil) { self.open = open }
}

public struct BotsOpened: Codable, Sendable, Hashable {
  public var status: BotsStatus
  /// The runtime's reply to `open`, when the runtime is ready.
  public var opened: JSONValue?

  public init(status: BotsStatus, opened: JSONValue? = nil) {
    self.status = status
    self.opened = opened
  }
}

/// An event of `SubscribeBots`. Encoded with a `type` field.
public enum BotsEvent: Codable, Sendable, Hashable {
  case status(BotsStatus)
  /// One message of the runtime, as `bots/src/protocol.ts` defines it.
  case message(JSONValue)

  private enum Key: String, CodingKey { case type, status, message }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    switch try container.decode(String.self, forKey: .type) {
    case "status": self = .status(try container.decode(BotsStatus.self, forKey: .status))
    case "message": self = .message(try container.decode(JSONValue.self, forKey: .message))
    case let other:
      throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown bots event \(other)")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Key.self)
    switch self {
    case .status(let status):
      try container.encode("status", forKey: .type)
      try container.encode(status, forKey: .status)
    case .message(let message):
      try container.encode("message", forKey: .type)
      try container.encode(message, forKey: .message)
    }
  }
}

/// A bot as the library holds it.
public struct SavedBot: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var hostMachineID: String
  public var name: String
  public var isAdmin: Bool
  public var manager: Bool
  public var managerID: String?
  public var orchestrator: Bool
  public var trashed: Bool
  public var createdAt: Date

  public init(id: String, hostMachineID: String, name: String, isAdmin: Bool, manager: Bool, managerID: String?,
              orchestrator: Bool, trashed: Bool, createdAt: Date) {
    self.id = id
    self.hostMachineID = hostMachineID
    self.name = name
    self.isAdmin = isAdmin
    self.manager = manager
    self.managerID = managerID
    self.orchestrator = orchestrator
    self.trashed = trashed
    self.createdAt = createdAt
  }
}

/// A session that holds a bot conversation or a Forum room.
public struct SavedBotChat: Codable, Sendable, Hashable {
  public enum Kind: String, Codable, Sendable, Hashable {
    case main
    case thread
    /// The Forum itself.
    case forum
    case forumThread
  }

  public var session: Session
  /// Nil for a Forum room.
  public var botID: String?
  /// The runtime's conversation, or the Forum room.
  public var conversationID: Int
  public var kind: Kind
  public var parentConversationID: Int?

  public init(session: Session, botID: String?, conversationID: Int, kind: Kind, parentConversationID: Int?) {
    self.session = session
    self.botID = botID
    self.conversationID = conversationID
    self.kind = kind
    self.parentConversationID = parentConversationID
  }
}

/// The bots and their chats as the library holds them, for reading while
/// the host is away. Their items come from `SessionItems`.
public struct ListSavedBots: Request {
  public static let method = "bots.saved"
  public typealias Reply = SavedBots
  public init() {}
}

public struct SavedBots: Codable, Sendable, Hashable {
  public var bots: [SavedBot]
  public var chats: [SavedBotChat]

  public init(bots: [SavedBot], chats: [SavedBotChat]) {
    self.bots = bots
    self.chats = chats
  }
}

/// Makes `machineID` the bots' first host. `bots.host` is never written as an
/// ordinary setting: a server accepts this only while its library names no
/// host and holds no bots, and once every machine it reaches has answered
/// that it knows none either. Moving the bots later is a transfer.
public struct ChooseBotsHost: Request {
  public static let method = "bots.chooseHost"
  public typealias Reply = Done
  public var machineID: String
  public init(machineID: String) { self.machineID = machineID }
}

/// Between servers, before a first host is chosen: what this machine knows of the bots.
public struct BotsPresence: Request {
  public static let method = "bots.presence"
  public typealias Reply = BotsPresenceReply
  public init() {}
}

public struct BotsPresenceReply: Codable, Sendable, Hashable {
  /// The host this machine's library names.
  public var hostMachineID: String?
  /// This machine's library holds bots, or a transfer is under way here.
  public var hasBots: Bool
  public init(hostMachineID: String?, hasBots: Bool) {
    self.hostMachineID = hostMachineID
    self.hasBots = hasBots
  }
}
