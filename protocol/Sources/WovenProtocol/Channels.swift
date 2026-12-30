import Foundation

// The channels (channels in code). Each channel runs on one machine, the one
// its library row names (`SavedChannel.hostMachineID`); a machine's server runs
// a runtime for its own channels while it has any. A call about one channel
// goes to its machine's server; any server sends it on. The runtimes share
// their settings and the sidebar's layout through the library
// (`channels.settings`, `channels.layout`).
//
// The runtime's own requests and messages are defined once, in
// `channels/src/protocol.ts`. They pass through `ChannelsCall` and `SubscribeChannels`
// as JSON; `ChannelsWire.swift` decodes what the UI shows.

/// The channels runtimes' shared settings: the runtime's settings JSON
/// (profiles, models, extraction…) with the person's `userName` and
/// `accountNotes`. Written by the runtimes; each applies a change at once.
public let channelsSettingsSetting = "channels.settings"
/// The sidebar's channel groups and order: a `ChannelsLayout`. Written by the
/// app, and by any server for its agents' channel group tools.
public let channelsLayoutSetting = "channels.layout"
/// The synced setting that holds the icon the person gave a channel: a Lucide
/// icon's name, such as `rocket`. Without one the channel shows `bot`.
public func channelIconSetting(_ channelID: String) -> String { "channels.icon.\(channelID)" }
/// The setting that says which channels may use the Woven tools, and which
/// groups of them: a `ChannelsWovenTools`.
public let channelsWovenToolsSetting = "channels.wovenTools"

/// The setting `channels.wovenTools`: `{"paused": Bool, "denied": [channel identifier],
/// "groups": [group], "channelGroups": {channel identifier: [group]}}`, each part
/// optional. Every channel may use the Woven tools unless they are paused for all
/// or denied to it. A channel may use the groups it has its own set of, else the
/// groups every channel may use, else `ToolGroup.standard`.
public struct ChannelsWovenTools: Codable, Sendable, Hashable {
  /// No channel may use the Woven tools.
  public var paused: Bool
  /// The channels that may not.
  public var denied: [String]
  /// What every channel without its own set may use; nil means `ToolGroup.standard`.
  public var groups: Set<ToolGroup>?
  /// A channel's own set, in place of `groups`.
  public var channelGroups: [String: Set<ToolGroup>]

  public init(paused: Bool = false, denied: [String] = [], groups: Set<ToolGroup>? = nil,
              channelGroups: [String: Set<ToolGroup>] = [:]) {
    self.paused = paused
    self.denied = denied
    self.groups = groups
    self.channelGroups = channelGroups
  }

  /// The channel may use the Woven tools.
  public func allows(_ channelID: String) -> Bool { !paused && !denied.contains(channelID) }

  /// What every channel without its own set may use.
  public var defaultGroups: Set<ToolGroup> { groups ?? ToolGroup.standard }

  /// The groups the channel may use.
  public func groups(for channelID: String) -> Set<ToolGroup> { channelGroups[channelID] ?? defaultGroups }

  private enum CodingKeys: String, CodingKey { case paused, denied, groups, channelGroups }

  /// Each part is read on its own, and a part that is there but not as written grants nothing,
  /// while the valid parts beside it keep their meaning; only a part that is absent (or null)
  /// takes its default. A `paused` that is not a Bool, or a `denied` that is not a list of
  /// names, pauses every channel. A `groups` that is not a list of names is no group, and so is a
  /// channel's own entry that is not; a `channelGroups` that is not an object leaves every channel with no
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
    channelGroups = [:]
    if let value = present(.channelGroups) {
      if let entries = value.objectValue { channelGroups = entries.mapValues(groups) } else { self.groups = [] }
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    func names(_ groups: Set<ToolGroup>) -> [String] { groups.map(\.rawValue).sorted() }
    try container.encode(paused, forKey: .paused)
    try container.encode(denied, forKey: .denied)
    try container.encodeIfPresent(groups.map(names), forKey: .groups)
    if !channelGroups.isEmpty { try container.encode(channelGroups.mapValues(names), forKey: .channelGroups) }
  }
}

/// The sidebar's channel groups and order, the setting `channels.layout`. A
/// channel it does not place is ungrouped, after those it orders, oldest first.
public struct ChannelsLayout: Codable, Sendable, Hashable {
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

  /// Whether reading `value` as a layout loses none of its parts: each is left out or as written.
  /// Writing back one that is not would drop what could not be read.
  public static func reads(_ value: JSONValue) -> Bool {
    guard let parts = value.objectValue else { return false }
    func reads<T: Decodable>(_ key: CodingKeys, _ type: T.Type) -> Bool {
      guard let part = parts[key.rawValue], part != .null else { return true }
      return (try? part.decode(type)) != nil
    }
    return reads(.groups, [Group].self) && reads(.order, [String].self) && reads(.groupOf, [String: String].self)
  }

  /// The channel's group; nil when it has none, or one that is gone.
  public func group(of channelID: String) -> Group? {
    groupOf[channelID].flatMap { id in groups.first { $0.id == id } }
  }

  /// `channels` in the sidebar's order: those it orders, then the rest, oldest first.
  public func ordered(_ channels: [SavedChannel]) -> [SavedChannel] {
    let place = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    return channels.sorted { lhs, rhs in
      (place[lhs.id] ?? .max, lhs.createdAt, lhs.id) < (place[rhs.id] ?? .max, rhs.createdAt, rhs.id)
    }
  }
}

/// What a machine's channels runtime is doing.
public enum ChannelsState: String, Codable, Sendable, Hashable {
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
public struct ChannelsStatus: Codable, Sendable, Hashable {
  public var machineID: String
  public var state: ChannelsState
  public var message: String?
  /// A channel moving to or from this machine, while one does.
  public var moving: ChannelsTransferProgress?

  public init(machineID: String, state: ChannelsState, message: String? = nil, moving: ChannelsTransferProgress? = nil) {
    self.machineID = machineID
    self.state = state
    self.message = message
    self.moving = moving
  }
}

/// Passes one request through to a channels runtime: `request` is a request
/// of `channels/src/protocol.ts` without its `id`. One that names a channel
/// (`channelId`) runs on its machine; any other on this machine (`channels.create`
/// starts its runtime when it has none). Replies with the runtime's result.
/// `conversation.open` goes through `SubscribeChannels` instead.
public struct ChannelsCall: Request {
  public static let method = "channels.call"
  public typealias Reply = JSONValue
  public var request: JSONValue
  public init(request: JSONValue) { self.request = request }
}

/// This machine's channels runtime's messages. Without `open`, the messages
/// for everyone (`channels.changed`, `runs.changed`…). With `open` (a
/// `conversation.open` request), that conversation: the reply carries its
/// snapshot and the events are its `event` messages; ending the subscription
/// closes it in the runtime. A channel on another machine is refused with
/// `notOwner`: the app follows each machine's server itself. Every
/// subscription also hears status changes.
public struct SubscribeChannels: Subscription {
  public static let method = "channels.subscribe"
  public typealias Reply = ChannelsOpened
  public typealias Event = ChannelsEvent
  public var open: JSONValue?
  public init(open: JSONValue? = nil) { self.open = open }
}

public struct ChannelsOpened: Codable, Sendable, Hashable {
  public var status: ChannelsStatus
  /// The runtime's reply to `open`, when the runtime is ready.
  public var opened: JSONValue?
  /// Without `open`: the chats of this machine's channels that wait on the person now.
  public var prompts: [ChannelPrompts]?

  public init(status: ChannelsStatus, opened: JSONValue? = nil, prompts: [ChannelPrompts]? = nil) {
    self.status = status
    self.opened = opened
    self.prompts = prompts
  }
}

/// The private cards one of a channel's chats has open, none once they are
/// answered or closed. Live state of the server of the channel's machine: the
/// runtime never hears of it. A change goes to everyone who follows the
/// channels, as a message of type `prompts.changed`.
public struct ChannelPrompts: Codable, Sendable, Hashable {
  public var channelID: String
  public var conversationID: Int
  /// The channel's main chat, rather than a thread.
  public var main: Bool
  public var prompts: [Prompt]

  public init(channelID: String, conversationID: Int, main: Bool, prompts: [Prompt]) {
    self.channelID = channelID
    self.conversationID = conversationID
    self.main = main
    self.prompts = prompts
  }

  private static let changed = "prompts.changed"

  /// The change as a message says it.
  public func message() throws -> JSONValue {
    .object(["type": .string(Self.changed), "chat": try JSONValue(encoding: self)])
  }

  /// Nil for any other message.
  public init?(message: JSONValue) {
    guard message["type"]?.string == Self.changed, let chat = try? message["chat"]?.decode(ChannelPrompts.self) else { return nil }
    self = chat
  }
}

/// An event of `SubscribeChannels`. Encoded with a `type` field.
public enum ChannelsEvent: Codable, Sendable, Hashable {
  case status(ChannelsStatus)
  /// One message of the runtime, as `channels/src/protocol.ts` defines it.
  case message(JSONValue)

  private enum Key: String, CodingKey { case type, status, message }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    switch try container.decode(String.self, forKey: .type) {
    case "status": self = .status(try container.decode(ChannelsStatus.self, forKey: .status))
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
public struct SavedChannel: Codable, Sendable, Hashable, Identifiable {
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

/// A session that holds a channel conversation.
public struct SavedChannelChat: Codable, Sendable, Hashable {
  public enum Kind: String, Codable, Sendable, Hashable {
    case main
    case thread
  }

  public var session: Session
  public var channelID: String
  /// The runtime's conversation.
  public var conversationID: Int
  public var kind: Kind
  public var parentConversationID: Int?

  public init(session: Session, channelID: String, conversationID: Int, kind: Kind, parentConversationID: Int?) {
    self.session = session
    self.channelID = channelID
    self.conversationID = conversationID
    self.kind = kind
    self.parentConversationID = parentConversationID
  }
}

/// The channels and their chats as the library holds them, for reading while
/// their machine is away. Their items come from `SessionItems`.
public struct ListSavedChannels: Request {
  public static let method = "channels.saved"
  public typealias Reply = SavedChannels
  public init() {}
}

public struct SavedChannels: Codable, Sendable, Hashable {
  public var channels: [SavedChannel]
  public var chats: [SavedChannelChat]

  public init(channels: [SavedChannel], chats: [SavedChannelChat]) {
    self.channels = channels
    self.chats = chats
  }
}
