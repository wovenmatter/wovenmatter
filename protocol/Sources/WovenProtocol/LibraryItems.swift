import Foundation

// The Library page: the links, images and files the person and their agents
// exchanged in chats, bot chats and the Forum. Each machine's library keeps
// an index of them, written with each message it saves or receives.

/// What the Library sorts items into. An image is any attachment of an
/// `image/` type; a file is any other attachment; a link is a web address
/// in a message's text.
public enum LibraryItemKind: String, Codable, CaseIterable, Sendable {
  case link, image, file
}

/// Where a chat is, as the Library's Location filter names it.
public struct LibraryPlace: Codable, Sendable, Hashable {
  /// The machine whose workspace holds the chat. Nil: the bots' chats and the
  /// Forum, wherever the bots run.
  public var machineID: String?
  /// Within the machine, only this folder's chats; empty for chats in no
  /// folder. Nil: every chat on the machine.
  public var folderID: String?

  public init(machineID: String?, folderID: String? = nil) {
    self.machineID = machineID
    self.folderID = folderID
  }

  /// The bots' chats and the Forum.
  public static let bots = LibraryPlace(machineID: nil)
}

/// The bot chat or Forum room an item was sent in, for going to it.
public struct LibraryBotChat: Codable, Sendable, Hashable {
  /// Nil for a Forum room.
  public var botID: String?
  /// The bots runtime's conversation, or the Forum room.
  public var conversationID: Int
  public var kind: SavedBotChat.Kind
  /// The bots runtime's entry, or the Forum post, the item was in.
  public var entry: Int?

  public init(botID: String?, conversationID: Int, kind: SavedBotChat.Kind, entry: Int?) {
    self.botID = botID
    self.conversationID = conversationID
    self.kind = kind
    self.entry = entry
  }
}

/// A link, image or file sent in a chat.
public struct LibraryItem: Codable, Sendable, Hashable, Identifiable {
  /// The same on every machine: the session item and the item's place in it.
  public var id: String
  public var sessionID: String
  /// The session item it was sent in, and that item's place in its session.
  public var sessionItemID: String
  public var sequence: Int
  public var sessionTitle: String
  /// The machine that owns the session.
  public var machineID: String
  public var runtime: RuntimeKind
  public var folderID: String?
  /// Set when the session is a bot chat or a Forum room.
  public var bot: LibraryBotChat?
  /// Sent by the person; otherwise sent to them by an agent or a bot.
  public var fromPerson: Bool
  public var kind: LibraryItemKind
  /// A link's text, or an attachment's file name.
  public var title: String
  /// A link's address.
  public var url: String?
  /// An image or file; its content is in the content store by digest.
  public var attachment: Attachment?
  public var sentAt: Date

  public init(id: String, sessionID: String, sessionItemID: String, sequence: Int, sessionTitle: String,
              machineID: String, runtime: RuntimeKind, folderID: String?, bot: LibraryBotChat?, fromPerson: Bool,
              kind: LibraryItemKind, title: String, url: String?, attachment: Attachment?, sentAt: Date) {
    self.id = id
    self.sessionID = sessionID
    self.sessionItemID = sessionItemID
    self.sequence = sequence
    self.sessionTitle = sessionTitle
    self.machineID = machineID
    self.runtime = runtime
    self.folderID = folderID
    self.bot = bot
    self.fromPerson = fromPerson
    self.kind = kind
    self.title = title
    self.url = url
    self.attachment = attachment
    self.sentAt = sentAt
  }
}

/// A folder that holds chats with items, for naming it in the filters.
public struct LibraryFolder: Codable, Sendable, Hashable {
  public var id: String
  public var machineID: String
  public var name: String

  public init(id: String, machineID: String, name: String) {
    self.id = id
    self.machineID = machineID
    self.name = name
  }
}

public struct LibraryItemsPage: Codable, Sendable, Hashable {
  public var items: [LibraryItem]
  /// More items match beyond this page.
  public var more: Bool
  /// Every place with items, whatever the filters: the bots, and each
  /// machine's folders (empty for chats in no folder).
  public var places: [LibraryPlace]
  /// The names of the folders in `places`.
  public var folders: [LibraryFolder]
  /// Every runtime with items, whatever the filters.
  public var runtimes: [RuntimeKind]

  public init(items: [LibraryItem], more: Bool, places: [LibraryPlace], folders: [LibraryFolder],
              runtimes: [RuntimeKind]) {
    self.items = items
    self.more = more
    self.places = places
    self.folders = folders
    self.runtimes = runtimes
  }
}

/// Library items matching every filter given, newest first unless
/// `oldestFirst`. A nil filter matches everything; an empty list nothing.
public struct ListLibraryItems: Request {
  public static let method = "library.items"
  public typealias Reply = LibraryItemsPage
  /// True: sent by the person. False: sent to them.
  public var fromPerson: Bool?
  /// Items from chats in any of these places.
  public var places: [LibraryPlace]?
  public var runtimes: [RuntimeKind]?
  public var kinds: [LibraryItemKind]?
  /// Sent at or after this.
  public var since: Date?
  /// Words in the title, address, file name or chat title.
  public var search: String
  public var oldestFirst: Bool
  public var offset: Int
  public var limit: Int

  public init(fromPerson: Bool? = nil, places: [LibraryPlace]? = nil, runtimes: [RuntimeKind]? = nil,
              kinds: [LibraryItemKind]? = nil, since: Date? = nil, search: String = "", oldestFirst: Bool = false,
              offset: Int = 0, limit: Int = 100) {
    self.fromPerson = fromPerson
    self.places = places
    self.runtimes = runtimes
    self.kinds = kinds
    self.since = since
    self.search = search
    self.oldestFirst = oldestFirst
    self.offset = offset
    self.limit = limit
  }
}
