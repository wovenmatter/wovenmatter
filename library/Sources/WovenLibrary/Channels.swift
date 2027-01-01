import Foundation
import WovenProtocol

/// One push of a channels runtime's finished entries, already mapped to the
/// library's shapes by its machine's server. Saved in one transaction
/// with its checkpoint.
public struct ChannelMirror: Sendable {
  public struct Channel: Sendable {
    public var id: String
    public var name: String
    public var trashed: Bool
    public var createdAt: Date

    public init(id: String, name: String, trashed: Bool, createdAt: Date) {
      self.id = id
      self.name = name
      self.trashed = trashed
      self.createdAt = createdAt
    }
  }

  /// A channel conversation, held by the session `sessionID`.
  public struct Chat: Sendable {
    public var sessionID: String
    public var channelID: String
    public var conversationID: Int
    public var kind: SavedChannelChat.Kind
    /// A thread's parent conversation.
    public var parentConversationID: Int?
    public var title: String
    public var pinned: Bool
    public var createdAt: Date

    public init(sessionID: String, channelID: String, conversationID: Int, kind: SavedChannelChat.Kind,
                parentConversationID: Int?, title: String, pinned: Bool, createdAt: Date) {
      self.sessionID = sessionID
      self.channelID = channelID
      self.conversationID = conversationID
      self.kind = kind
      self.parentConversationID = parentConversationID
      self.title = title
      self.pinned = pinned
      self.createdAt = createdAt
    }
  }

  public struct Item: Sendable {
    /// Stable forever: a resend carries the same id and is skipped.
    public var id: String
    public var sessionID: String
    public var content: ItemContent
    public var author: ItemAuthor?
    public var createdAt: Date

    public init(id: String, sessionID: String, content: ItemContent, author: ItemAuthor? = nil, createdAt: Date) {
      self.id = id
      self.sessionID = sessionID
      self.content = content
      self.author = author
      self.createdAt = createdAt
    }
  }

  /// A thread the person deleted, whether or not it was ever saved here.
  public struct DeletedThread: Sendable {
    public var channelID: String
    public var conversationID: Int
    /// When, as its runtime recorded it: the same on every machine its channel moves to.
    public var deletedAt: Date

    public init(channelID: String, conversationID: Int, deletedAt: Date) {
      self.channelID = channelID
      self.conversationID = conversationID
      self.deletedAt = deletedAt
    }
  }

  public var channel: Channel?
  public var chats: [Chat]
  public var deletedThreads: [DeletedThread]
  /// In order; each session's items continue its sequence.
  public var items: [Item]
  /// `channel:<channelId>`.
  public var checkpoint: String
  /// The runtime's entries through this one are covered.
  public var upTo: Int64

  public init(channel: Channel?, chats: [Chat], deletedThreads: [DeletedThread] = [], items: [Item], checkpoint: String, upTo: Int64) {
    self.channel = channel
    self.chats = chats
    self.deletedThreads = deletedThreads
    self.items = items
    self.checkpoint = checkpoint
    self.upTo = upTo
  }
}

extension Library {
  /// Saves one push of the channels runtime: the channel's row, a session (runtime
  /// `channels`, owned by this machine) and `channel_chats` row for each chat that
  /// lacks one, their titles and pinned flags, every item not stored yet,
  /// and the checkpoint, all in one transaction. A chat whose
  /// session the person deleted is left deleted, and its items are dropped.
  /// A deleted thread's session goes alone, as when its channel moves: every
  /// session started from it stays, and reports as `channelsLeftBehind` says.
  public func saveChannelMirror(_ mirror: ChannelMirror) async throws {
    let machineID = machineID
    try await write { writer in
      if let channel = mirror.channel { try Self.saveChannel(channel, machineID: machineID, writer) }
      try Self.deleteThreads(mirror.deletedThreads, writer)
      var gone: Set<String> = []
      for chat in mirror.chats {
        // One read before its thread was deleted.
        if try writer.isDeletedThread(chat.channelID, chat.conversationID) { gone.insert(chat.sessionID) }
        else { try Self.saveChat(chat, machineID: machineID, writer) }
      }
      for item in mirror.items where !gone.contains(item.sessionID) {
        guard let session = try writer.row("sessions", item.sessionID) else {
          throw LibraryError(.invalid, "Channel items for \(item.sessionID) came before its conversation.")
        }
        if session.bool("deleted") || session.text("machine_id") != machineID { continue }
        if try writer.row("session_items", item.id) != nil { continue }
        _ = try Self.putItem(id: item.id, sessionID: item.sessionID, content: item.content, author: item.author,
                             createdAt: item.createdAt, writer)
      }
      try writer.db.run("""
        INSERT INTO channel_checkpoints (key, entry) VALUES (?, ?)
        ON CONFLICT(key) DO UPDATE SET entry = MAX(entry, excluded.entry)
        """, [.text(mirror.checkpoint), .integer(mirror.upTo)])
    }
  }

  /// Records each of `threads` deleted, once: a machine the channel moves to later finds it recorded,
  /// with the time it has. The writer deletes every saved copy with it.
  private static func deleteThreads(_ threads: [ChannelMirror.DeletedThread], _ writer: Writer) throws {
    guard !threads.isEmpty else { return }
    let recorded = try deletedThreadTimes(writer.db)
    for thread in threads {
      let id = deletedThreadID(thread.channelID, thread.conversationID)
      if recorded[id] == nil { try writer.put("deleted_channel_threads", id: id, ["deleted_at": .integer(millis(thread.deletedAt))]) }
    }
  }

  /// Channel `channelID`'s thread `conversationID` was deleted, alone or with its channel.
  public func isDeletedChannelThread(_ channelID: String, _ conversationID: Int) async throws -> Bool {
    try await read { db in
      try !db.query("SELECT 1 FROM deleted_channel_threads WHERE id IN (?, ?)",
                    [.text(Self.deletedThreadID(channelID, conversationID)), .text(channelID)]).isEmpty
    }
  }

  /// Channel `channelID` was deleted for good: nothing brings it back, a move under way neither.
  public func isDeletedChannel(_ channelID: String) async throws -> Bool {
    try await read { db in try !db.query("SELECT 1 FROM deleted_channel_threads WHERE id = ?", [.text(channelID)]).isEmpty }
  }

  static func deletedThreadID(_ channelID: String, _ conversationID: Int) -> String { "\(channelID):\(conversationID)" }

  /// When each deleted thread this library knows of was deleted (milliseconds), by `deletedThreadID`,
  /// and each channel deleted for good, by its id.
  static func deletedThreadTimes(_ db: Connection) throws -> [String: Int64] {
    Dictionary(try db.query("SELECT id, deleted_at FROM deleted_channel_threads").compactMap { row in
      row.text("id").map { ($0, row.integer("deleted_at") ?? 0) }
    }, uniquingKeysWith: { first, _ in first })
  }

  private static func saveChannel(_ channel: ChannelMirror.Channel, machineID: String, _ writer: Writer) throws {
    let values: [String: SQLValue] = [
      "machine_id": .text(machineID), "name": .text(channel.name), "trashed": .integer(channel.trashed ? 1 : 0),
      "created_at": .integer(millis(channel.createdAt)),
    ]
    try putChanged("channels", id: channel.id, values, writer)
  }

  private static func saveChat(_ chat: ChannelMirror.Chat, machineID: String, _ writer: Writer) throws {
    let title = chat.title
    let parent = chat.parentConversationID
    if let row = try writer.row("sessions", chat.sessionID) {
      guard !row.bool("deleted") else { return }
      try SessionTitle.automatic.save(title, for: chat.sessionID, initial: row.text("title"), writer)
      try putChanged("sessions", id: chat.sessionID, ["pinned": .integer(chat.pinned ? 1 : 0)], writer)
    } else {
      try writer.put("sessions", id: chat.sessionID, [
        "machine_id": .text(machineID), "runtime": .text(RuntimeKind.channels.rawValue), "title": .text(title),
        "pinned": .integer(chat.pinned ? 1 : 0), "created_at": .integer(millis(chat.createdAt)),
      ])
    }
    try putChanged("channel_chats", id: chat.sessionID, [
      "session_id": .text(chat.sessionID), "channel_id": .text(chat.channelID),
      "conversation_id": .integer(Int64(chat.conversationID)), "kind": .text(chat.kind.rawValue),
      "parent_conversation_id": parent.map { .integer(Int64($0)) } ?? .null,
    ], writer)
    // Usage read from the channels' store before this chat was saved is filed under it now.
    try publishSession(runtime: .channels, nativeSession: "\(chat.channelID)/\(chat.conversationID)", writer)
  }

  /// Writes only the columns that differ, so an unchanged resend writes nothing.
  /// A deleted row stays deleted.
  private static func putChanged(_ table: String, id: String, _ values: [String: SQLValue], _ writer: Writer) throws {
    let row = try writer.row(table, id)
    if row?.bool("deleted") == true { return }
    let changes = row.map { row in values.filter { row[$0.key] != $0.value } } ?? values
    if !changes.isEmpty { try writer.put(table, id: id, changes) }
  }

  /// How far the runtime's entries are saved here, by checkpoint key.
  public func channelCheckpoints() async throws -> [String: Int64] {
    try await read { db in
      var checkpoints: [String: Int64] = [:]
      for row in try db.query("SELECT key, entry FROM channel_checkpoints") {
        if let key = row.text("key") { checkpoints[key] = row.integer("entry") ?? 0 }
      }
      return checkpoints
    }
  }

  /// A channel purged in the runtime: its chats (with their items), its row,
  /// its icon and its checkpoint go, in every library. This machine's own is recorded as deleted for
  /// good, so a chat of it that another machine still holds never comes back. One this library knows
  /// of no machine for is not: a move can leave chats of a channel that lives on elsewhere.
  public func purgeChannel(_ channelID: String) async throws {
    let machineID = machineID
    try await write { writer in
      let owned = try writer.row("channels", channelID).map { !$0.bool("deleted") && $0.text("machine_id") == machineID } ?? false
      let sessions = try writer.db.query("SELECT session_id FROM channel_chats WHERE channel_id = ? AND deleted = 0", [.text(channelID)])
        .compactMap { $0.text("session_id") }
      for session in sessions { try writer.deleteSessionTree(session) }
      if owned { try writer.recordDeletedChannel(channelID) }
      if try writer.row("channels", channelID) != nil { try writer.delete("channels", id: channelID) }
      if try writer.row("settings", channelIconSetting(channelID)) != nil {
        _ = try writer.put("settings", id: channelIconSetting(channelID), ["value": .text("null")])
      }
      try writer.db.run("DELETE FROM channel_checkpoints WHERE key = ?", [.text("channel:" + channelID)])
    }
  }

  /// Earlier releases had a Forum, saved as channel chats of kinds `forum` and
  /// `forumThread`. It is gone: its chats are deleted in every library.
  public func removeForumChats() async throws {
    try await write { writer in
      let sessions = try writer.db.query(
        "SELECT session_id FROM channel_chats WHERE kind IN ('forum', 'forumThread') AND deleted = 0"
      ).compactMap { $0.text("session_id") }
      for session in sessions { try writer.deleteSessionTree(session) }
      try writer.db.run("DELETE FROM channel_checkpoints WHERE key = 'forum'")
    }
  }

  /// The machine channel `channelID` runs on; nil before its machine first saved it.
  public func channelHost(_ channelID: String) async throws -> String? {
    try await read { db in
      try db.query("SELECT machine_id FROM channels WHERE id = ? AND deleted = 0", [.text(channelID)]).first?.text("machine_id")
    }
  }

  /// A move's switch: channel `channelID` runs on `machineID` from now on, and so do its timers and
  /// wake-ups, of which `timers` is what the machine it leaves sent.
  public func setChannelHost(_ channelID: String, _ machineID: String, timers: ChannelsCarriedTimers? = nil) async throws {
    try await write { writer in
      guard let row = try writer.row("channels", channelID), !row.bool("deleted") else {
        throw LibraryError(.notFound, "No channel \(channelID).")
      }
      guard try !writer.isDeletedChannel(channelID) else { throw LibraryError(.notFound, "That channel was deleted for good.") }
      try Self.putChanged("channels", id: channelID, ["machine_id": .text(machineID)], writer)
      if let timers { Self.receive(timers, writer) }
    }
  }

  // MARK: Moving a channel

  /// What a move's target must hold before it becomes channel `channelID`'s
  /// machine: the chats this machine's library holds of it, and its checkpoint.
  public func channelsTransferExpected(_ channelID: String) async throws -> ChannelsTransferExpected {
    let machineID = machineID
    return try await read { db in
      let chats = try db.query("""
        SELECT c.conversation_id, \(SessionTitle.selection) AS title, s.archived, s.archived_at, s.folder_id,
          s.pinned, s.read_at, s.settled_at,
          s.settled_order, s.inbox_pinned, s.created_at
        FROM channel_chats c JOIN sessions s ON s.id = c.session_id
        WHERE s.machine_id = ? AND s.deleted = 0 AND c.deleted = 0 AND c.channel_id = ? AND c.kind IN ('main', 'thread')
        """, [.text(machineID), .text(channelID)]).map { row in
        let session = ChannelsTransferExpected.CarriedSession(
          title: row.text("title") ?? "", archived: row.bool("archived"), archivedAt: row.integer("archived_at") ?? 0,
          folderID: row.text("folder_id"), pinned: row.bool("pinned"), readAt: row.integer("read_at") ?? 0,
          settledAt: row.integer("settled_at") ?? 0, settledOrder: row.text("settled_order") ?? "",
          inboxPinOrder: row.integer("inbox_pinned") ?? 0,
          createdAt: row.integer("created_at") ?? 0)
        return ChannelsTransferExpected.Chat(channelID: channelID, conversationID: Int(row.integer("conversation_id") ?? 0),
                                         session: session)
      }
      var checkpoints: [String: Int64] = [:]
      let key = "channel:" + channelID
      if let row = try db.query("SELECT entry FROM channel_checkpoints WHERE key = ?", [.text(key)]).first {
        checkpoints[key] = row.integer("entry") ?? 0
      }
      return ChannelsTransferExpected(channels: [channelID], chats: chats, checkpoints: checkpoints)
    }
  }

  /// Before a channel starts on a new machine: a session for each chat the
  /// old machine held, under the id this machine will save it as (starting
  /// `sessions`), with what the person set on the old one. The channel's
  /// pushes then fill it.
  public func carryChannelChats(_ expected: ChannelsTransferExpected, sessions: String) async throws {
    let machineID = machineID
    try await write { writer in
      for chat in expected.chats {
        let id = "channel:\(sessions):\(chat.channelID):\(chat.conversationID)"
        guard try writer.row("sessions", id) == nil, try !writer.isDeletedThread(chat.channelID, chat.conversationID) else { continue }
        let carried = chat.session
        try writer.put("sessions", id: id, [
          "machine_id": .text(machineID), "runtime": .text(RuntimeKind.channels.rawValue), "title": .text(carried.title),
          "archived": .integer(carried.archived ? 1 : 0), "archived_at": .integer(carried.archivedAt),
          "folder_id": carried.folderID.map(SQLValue.text) ?? .null, "pinned": .integer(carried.pinned ? 1 : 0),
          "read_at": .integer(carried.readAt), "settled_at": .integer(carried.settledAt),
          "settled_order": .text(carried.settledOrder), "inbox_pinned": .integer(carried.inboxPinOrder), "created_at": .integer(carried.createdAt),
        ])
      }
    }
  }

  /// What of `expected` this machine's library does not hold yet: a chat
  /// (under session ids starting `sessions`), or a live channel's entries up
  /// to the old machine's checkpoint. Nil when it holds everything. A thread
  /// deleted just before the move, which the old machine still held, is not missing.
  public func channelsTransferMissing(_ expected: ChannelsTransferExpected, sessions: String) async throws -> String? {
    try await read { db in
      var live: Set<String> = []
      for id in expected.channels {
        guard let row = try db.query("SELECT trashed FROM channels WHERE id = ? AND deleted = 0", [.text(id)]).first else {
          return "channel \(id)"
        }
        if !row.bool("trashed") { live.insert(id) }
      }
      for chat in expected.chats {
        let session = "channel:\(sessions):\(chat.channelID):\(chat.conversationID)"
        if try db.query("""
          SELECT id FROM channel_chats WHERE id = ? AND deleted = 0
          UNION ALL SELECT id FROM deleted_channel_threads WHERE id = ?
          """, [.text(session), .text(Self.deletedThreadID(chat.channelID, chat.conversationID))]).isEmpty { return "chat \(session)" }
      }
      var held: [String: Int64] = [:]
      for row in try db.query("SELECT key, entry FROM channel_checkpoints") {
        if let key = row.text("key") { held[key] = row.integer("entry") ?? 0 }
      }
      for (key, entry) in expected.checkpoints
      where key.hasPrefix("channel:") && live.contains(String(key.dropFirst("channel:".count))) {
        if (held[key] ?? 0) < entry { return "the entries of \(key)" }
      }
      return nil
    }
  }

  /// Channel `channelID`'s chats this machine saved are deleted in every library
  /// (its new machine saves them under its own), with the sessions a move
  /// carried over for it, and its checkpoint goes here. Its row stays: its
  /// machine writes it.
  public func removeChannelChats(_ channelID: String) async throws {
    let machineID = machineID
    try await write { writer in
      let sessions = try writer.db.query("""
        SELECT s.id FROM sessions s
        WHERE s.machine_id = ? AND s.runtime = ? AND s.deleted = 0
          AND (s.id IN (SELECT session_id FROM channel_chats WHERE channel_id = ?) OR s.id LIKE ? ESCAPE '\\')
        """, [.text(machineID), .text(RuntimeKind.channels.rawValue), .text(channelID),
              .text("channel:\(Self.likeEscaped(machineID)):%:\(Self.likeEscaped(channelID)):%")]).compactMap { $0.text("id") }
      for session in sessions { try writer.delete("sessions", id: session) }
      try writer.db.run("DELETE FROM channel_checkpoints WHERE key = ?", [.text("channel:" + channelID)])
    }
  }

  private static func likeEscaped(_ text: String) -> String {
    text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
      .replacingOccurrences(of: "_", with: "\\_")
  }

  /// The session of a channel's chat that this machine holds: its thread
  /// `conversationID`, else its main chat (`conversationID` nil). `unsaved`: a conversation the
  /// channel speaks in now that is not saved yet, a thread just begun, is named
  /// by the session it will be saved under, beside its main chat's.
  public func channelChatSession(channelID: String, conversationID: Int?, unsaved: Bool = false) async throws -> String? {
    let machineID = machineID
    return try await read { db in
      let chats = try db.query("""
        SELECT c.session_id, c.conversation_id, c.kind FROM channel_chats c JOIN sessions s ON s.id = c.session_id
        WHERE c.deleted = 0 AND s.deleted = 0 AND s.machine_id = ? AND c.channel_id = ? AND c.kind IN ('main', 'thread')
        """, [.text(machineID), .text(channelID)])
      if let id = conversationID, let thread = chats.first(where: { $0.integer("conversation_id") == Int64(id) }) {
        return thread.text("session_id")
      }
      guard let main = chats.first(where: { $0.text("kind") == SavedChannelChat.Kind.main.rawValue }),
            let session = main.text("session_id") else { return nil }
      guard unsaved, let id = conversationID else { return session }
      guard let mainID = main.integer("conversation_id"), session.hasSuffix(":\(mainID)") else { return nil }
      return session.dropLast(String(mainID).count) + String(id)
    }
  }

  /// The channel and conversation a channel chat's session holds; nil for another session.
  public func channelChat(_ sessionID: String) async throws -> (channelID: String, conversationID: Int)? {
    try await read { db in
      guard let row = try db.query("""
        SELECT channel_id, conversation_id FROM channel_chats WHERE session_id = ? AND deleted = 0 AND channel_id != ''
        """, [.text(sessionID)]).first, let channelID = row.text("channel_id") else { return nil }
      return (channelID, Int(row.integer("conversation_id") ?? 0))
    }
  }

  /// The channels and their chats as stored here, for reading while their
  /// machines are away.
  public func savedChannels() async throws -> SavedChannels {
    let rows = try await read { db in
      (try Self.savedChannels(db), try db.query("SELECT * FROM channel_chats WHERE deleted = 0"))
    }
    let sessions = Dictionary(try await self.sessions(includeArchived: true).filter { $0.runtime == .channels }.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
    let chats = rows.1.compactMap { row -> SavedChannelChat? in
      guard let session = sessions[row.text("session_id") ?? ""],
            let kind = SavedChannelChat.Kind(rawValue: row.text("kind") ?? "") else { return nil }
      return SavedChannelChat(session: session, channelID: row.text("channel_id") ?? "",
                          conversationID: Int(row.integer("conversation_id") ?? 0), kind: kind,
                          parentConversationID: row.integer("parent_conversation_id").map { Int($0) })
    }.sorted { $0.session.createdAt == $1.session.createdAt ? $0.session.id < $1.session.id : $0.session.createdAt < $1.session.createdAt }
    return SavedChannels(channels: rows.0, chats: chats)
  }

  /// Every channel, oldest first, in the Trash or not.
  private static func savedChannels(_ db: Connection) throws -> [SavedChannel] {
    try db.query("SELECT * FROM channels WHERE deleted = 0 ORDER BY created_at, id").map { row in
      SavedChannel(id: row.text("id") ?? "", hostMachineID: row.text("machine_id") ?? "", name: row.text("name") ?? "",
               trashed: row.bool("trashed"), createdAt: row.date("created_at"))
    }
  }

  /// The sidebar's layout, and every machine's channels, in one read.
  public func channelsLayout() async throws -> (layout: ChannelsLayout, channels: [SavedChannel]) {
    try await read { db in (try Self.channelsLayout(db), try Self.savedChannels(db)) }
  }

  /// Changes the sidebar's layout (`channels.layout`) on the library's one write lane: `change` gets
  /// the layout and the channels as they are then, so changes made here at once all stay. One that
  /// throws, or changes nothing, writes nothing, and neither does any while part of the saved
  /// layout cannot be read, which writing it back would drop.
  public func changeChannelsLayout<T: Sendable>(
    _ change: @escaping @Sendable (inout ChannelsLayout, [SavedChannel]) throws -> T
  ) async throws -> T {
    try await write { writer in
      if let saved = try Self.setting(channelsLayoutSetting, writer.db), !ChannelsLayout.reads(saved.value) {
        throw LibraryError(.invalid, "The sidebar's saved channel groups cannot be read in full, so nothing was changed.")
      }
      let before = try Self.channelsLayout(writer.db)
      var layout = before
      let result = try change(&layout, Self.savedChannels(writer.db))
      if layout != before {
        try writer.put("settings", id: channelsLayoutSetting,
                       ["value": .text(String(decoding: Wire.encoder.encode(layout), as: UTF8.self))])
      }
      return result
    }
  }

  /// As the app reads it: a layout that is unset or not as written is empty.
  private static func channelsLayout(_ db: Connection) throws -> ChannelsLayout {
    (try setting(channelsLayoutSetting, db)).flatMap { try? $0.value.decode(ChannelsLayout.self) } ?? ChannelsLayout()
  }
}
