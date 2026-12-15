import Foundation

// The channels (bots in code). Each channel runs on one machine, the one
// its library row names (`SavedBot.hostMachineID`); a machine's server runs
// a runtime for its own channels while it has any. A call about one channel
// goes to its machine's server; any server sends it on. The runtimes share
// their settings and the sidebar's layout through the library
// (`bots.settings`, `bots.layout`).
//
// The runtime's own requests and messages are defined once, in
// `bots/src/protocol.ts`. They pass through `BotsCall` and `SubscribeBots`
// as JSON; `BotsWire.swift` decodes what the UI shows.

/// The channels runtimes' shared settings: the runtime's settings JSON
/// (profiles, models, extraction…) with the person's `userName` and
/// `accountNotes`. Written by the runtimes; each applies a change at once.
public let botsSettingsSetting = "bots.settings"
/// The sidebar's channel groups and order: a `BotsLayout`. Written by the app.
public let botsLayoutSetting = "bots.layout"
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

/// The sidebar's channel groups and order, the setting `bots.layout`. A
/// channel it does not place is ungrouped, after those it orders, oldest first.
public struct BotsLayout: Codable, Sendable, Hashable {
  public struct Group: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public init(id: String, name: String) {
      self.id = id
      self.name = name
    }
  }

  public var groups: [Group]
  /// Channel identifiers, in the sidebar's order.
  public var order: [String]
  /// A channel's group, by identifier.
  public var groupOf: [String: String]

  public init(groups: [Group] = [], order: [String] = [], groupOf: [String: String] = [:]) {
    self.groups = groups
    self.order = order
    self.groupOf = groupOf
  }

  private enum CodingKeys: String, CodingKey { case groups, order, groupOf }

  /// A part that is missing or not as written is empty.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    groups = (try? container.decodeIfPresent([Group].self, forKey: .groups)) ?? []
    order = (try? container.decodeIfPresent([String].self, forKey: .order)) ?? []
    groupOf = (try? container.decodeIfPresent([String: String].self, forKey: .groupOf)) ?? [:]
  }
}

/// What a machine's channels runtime is doing.
public enum BotsState: String, Codable, Sendable, Hashable {
  /// No channels run on the machine.
  case off
  case starting
  case ready
  /// The machine's server cannot be reached (the app's own state; no server sends it).
  case unreachable
  /// The runtime failed; `message` says why.
  case failed
}

/// One machine's channels runtime.
public struct BotsStatus: Codable, Sendable, Hashable {
  public var machineID: String
  public var state: BotsState
  public var message: String?
  /// A channel moving to or from this machine, while one does.
  public var moving: BotsTransferProgress?

  public init(machineID: String, state: BotsState, message: String? = nil, moving: BotsTransferProgress? = nil) {
    self.machineID = machineID
    self.state = state
    self.message = message
    self.moving = moving
  }
}

/// Passes one request through to a channels runtime: `request` is a request
/// of `bots/src/protocol.ts` without its `id`. One that names a channel
/// (`botId`) runs on its machine; any other on this machine (`bots.create`
/// starts its runtime when it has none). Replies with the runtime's result.
/// `conversation.open` goes through `SubscribeBots` instead.
public struct BotsCall: Request {
  public static let method = "bots.call"
  public typealias Reply = JSONValue
  public var request: JSONValue
  public init(request: JSONValue) { self.request = request }
}

/// This machine's channels runtime's messages. Without `open`, the messages
/// for everyone (`bots.changed`, `runtime.update`…). With `open` (a
/// `conversation.open` request), that conversation: the reply carries its
/// snapshot and the events are its `event` messages; ending the subscription
/// closes it in the runtime. A channel on another machine is refused with
/// `notOwner`: the app follows each machine's server itself. Every
/// subscription also hears status changes.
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
      throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown channels event \(other)")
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

/// A channel as the library holds it.
public struct SavedBot: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  /// The machine it runs on.
  public var hostMachineID: String
  public var name: String
  public var trashed: Bool
  public var createdAt: Date

  public init(id: String, hostMachineID: String, name: String, trashed: Bool, createdAt: Date) {
    self.id = id
    self.hostMachineID = hostMachineID
    self.name = name
    self.trashed = trashed
    self.createdAt = createdAt
  }
}

/// A session that holds a bot conversation.
public struct SavedBotChat: Codable, Sendable, Hashable {
  public enum Kind: String, Codable, Sendable, Hashable {
    case main
    case thread
  }

  public var session: Session
  public var botID: String
  /// The runtime's conversation.
  public var conversationID: Int
  public var kind: Kind
  public var parentConversationID: Int?

  public init(session: Session, botID: String, conversationID: Int, kind: Kind, parentConversationID: Int?) {
    self.session = session
    self.botID = botID
    self.conversationID = conversationID
    self.kind = kind
    self.parentConversationID = parentConversationID
  }
}

/// The channels and their chats as the library holds them, for reading while
/// their machine is away. Their items come from `SessionItems`.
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
