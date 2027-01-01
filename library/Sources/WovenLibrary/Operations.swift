import Foundation
import WovenProtocol

// Typed reads and writes for machines, sessions, session items, folders and
// settings. Other areas get theirs when they are built.

extension Library {
  // MARK: Machines

  /// The Macs and Linux machines: each runs a server. Devices are rows of
  /// `machines` too, but not machines to anything that needs a server.
  public func machines() async throws -> [Machine] {
    try await allMachines().filter { !$0.platform.isDevice }
  }

  /// The iPhones and iPads.
  public func devices() async throws -> [Machine] {
    try await allMachines().filter(\.platform.isDevice)
  }

  private func allMachines() async throws -> [Machine] {
    try await read { db in
      try db.query("SELECT id, name, platform FROM machines WHERE deleted = 0 ORDER BY name, id")
        .map { try Self.named(Self.machine($0), db) }
    }
  }

  /// A machine or a device, by its identifier.
  public func machine(_ id: String) async throws -> Machine? {
    try await read { db in
      try db.query("SELECT id, name, platform FROM machines WHERE id = ? AND deleted = 0", [.text(id)]).first
        .map { try Self.named(Self.machine($0), db) }
    }
  }

  /// `machine` as it appears everywhere: under the name the person gave it, when there is one.
  public func named(_ machine: Machine) async throws -> Machine {
    try await read { db in try Self.named(machine, db) }
  }

  private static func named(_ machine: Machine, _ db: Connection) throws -> Machine {
    guard let name = try setting(deviceNameSetting(machine.id), db)?.value.string, !name.isEmpty else { return machine }
    return Machine(id: machine.id, name: name, ownName: machine.ownName ?? machine.name, platform: machine.platform)
  }

  @discardableResult
  public func renameMachine(_ id: String, to name: String) async throws -> Machine {
    try await write { writer -> Machine in
      guard let row = try writer.row("machines", id) else { throw LibraryError(.notFound, "No machine \(id).") }
      try writer.put("machines", id: id, ["name": .text(name)])
      return Machine(id: id, name: name, platform: MachinePlatform(rawValue: row.text("platform") ?? "") ?? .mac)
    }
  }

  /// How a Mac reaches this Linux machine over SSH: the host and user given
  /// when it was installed, or nil when none was recorded.
  public func sshRoute(of id: String) async throws -> (host: String, user: String?)? {
    try await read { db in
      guard let row = try db.query("SELECT ssh_host, ssh_user FROM machines WHERE id = ? AND deleted = 0", [.text(id)]).first,
            let host = row.text("ssh_host"), !host.isEmpty else { return nil }
      let user = row.text("ssh_user") ?? ""
      return (host, user.isEmpty ? nil : user)
    }
  }

  /// Records how this machine was installed over SSH, for every Mac. Writes
  /// nothing when that is already recorded.
  public func setSSHRoute(of id: String, host: String, user: String?) async throws {
    try await write { writer in
      guard let row = try writer.row("machines", id) else { throw LibraryError(.notFound, "No machine \(id).") }
      guard row.text("ssh_host") != host || (row.text("ssh_user") ?? "") != (user ?? "") else { return }
      _ = try writer.put("machines", id: id, ["ssh_host": .text(host), "ssh_user": .text(user ?? "")])
    }
  }

  /// Deletes a machine with its sessions (and their transcripts) and its
  /// folders, schedules and sealed secrets, and unsets the name it appears
  /// as, in every library.
  public func removeMachine(_ id: String) async throws {
    guard id != machineID else { throw LibraryError(.invalid, "A machine cannot remove itself.") }
    try await write { writer in
      try writer.delete("machines", id: id)
      // Written even when no name has arrived here, so a name given before the removal loses to it.
      _ = try writer.put("settings", id: deviceNameSetting(id), ["value": .text("null")])
    }
  }

  // MARK: Sessions

  /// A new session on this machine. `directory` is where its runtime works.
  /// Creates a session with the model, thinking level, permission mode and
  /// Woven tools (nil: the defaults for new chats) it starts with, in one
  /// write, so no reader sees it without them.
  /// `parentID`: the chat session or channel chat that manages it, woken
  /// (or, for a channel chat, its channel told) when a turn it asked for ends if
  /// `wakesParent`. `scheduleID`: the scheduled task that started it.
  public func createSession(id: String = UUID().uuidString.lowercased(), runtime: RuntimeKind, title: String,
                            folderID: String? = nil, directory: String = "", model: String? = nil,
                            thinking: String? = nil, permission: String? = nil, speed: String? = nil,
                            tools: Set<ToolGroup>? = nil, parentID: String? = nil,
                            independent: Bool = false, wakesParent: Bool = false,
                            scheduleID: String? = nil) async throws -> Session {
    let session = Session(id: id, machineID: machineID, runtime: runtime, title: title, folderID: folderID,
                          directory: directory, model: model, thinking: thinking, permission: permission, speed: speed,
                          archived: false, goal: nil, createdAt: Self.now(), tools: tools,
                          parentID: parentID, independent: parentID != nil && independent ? true : nil,
                          wakesParent: parentID != nil && wakesParent, scheduleID: scheduleID)
    let toolsValue: SQLValue = try tools.map {
      .text(String(decoding: try Wire.encoder.encode($0.map(\.rawValue).sorted()), as: UTF8.self))
    } ?? .null
    _ = try await write { writer in
      var values: [String: SQLValue] = [
        "machine_id": .text(session.machineID), "runtime": .text(runtime.rawValue), "title": .text(title),
        "folder_id": folderID.map(SQLValue.text) ?? .null, "directory": .text(directory),
        "created_at": .integer(Self.millis(session.createdAt)),
        "model": model.map(SQLValue.text) ?? .null, "thinking": thinking.map(SQLValue.text) ?? .null,
        "permission": permission.map(SQLValue.text) ?? .null, "speed": speed.map(SQLValue.text) ?? .null, "tools": toolsValue,
        "schedule_id": scheduleID.map(SQLValue.text) ?? .null,
      ]
      if let parentID {
        if let manager = try writer.row("sessions", parentID), manager.bool("archived") || manager.bool("deleted") {
          throw LibraryError(.invalid, "The managing chat is in Trash or has been deleted.")
        }
        values["parent_id"] = .text(parentID)
        values["independent"] = .integer(independent ? 1 : 0)
        values["parent_wakes"] = .integer(session.wakesParent ? 1 : 0)
      }
      try writer.put("sessions", id: session.id, values)
    }
    return session
  }

  /// Records the model, thinking level, permission mode and speed a session
  /// runs with now. Nil leaves one as it is; `clearingThinking` removes a
  /// level that no longer goes with the model.
  public func setSessionChoices(_ id: String, model: String?, thinking: String?, permission: String?,
                                speed: String? = nil, clearingThinking: Bool = false) async throws {
    var values: [String: SQLValue] = [:]
    if let model { values["model"] = .text(model) }
    if let thinking { values["thinking"] = .text(thinking) } else if clearingThinking { values["thinking"] = .null }
    if let permission { values["permission"] = .text(permission) }
    if let speed { values["speed"] = .text(speed) }
    let changes = values
    try await write { writer in
      guard let row = try writer.row("sessions", id), !row.bool("deleted") else { throw LibraryError(.notFound, "No session \(id).") }
      let unchanged = changes.allSatisfy { row[$0.key] == $0.value }
      if !unchanged { try writer.put("sessions", id: id, changes) }
    }
  }

  public func session(_ id: String) async throws -> Session? {
    try await read { db in
      guard var session = try db.query(Self.sessionSelect + " WHERE s.id = ? AND s.deleted = 0", [.text(id)]).first
        .map(Self.session) else { return nil }
      session.pullRequests = try Self.pullRequestLinks(of: [id], db)[id]
      return session
    }
  }

  /// Sessions, most recently active first (`Session.lastActivityAt`). With
  /// `ids`, only those, archived or not. `standing` reads where each
  /// subagent stands too (`Session.subagent`), as lists show it.
  public func sessions(machineID: String? = nil, includeArchived: Bool = false, ids: [String]? = nil,
                       standing: Bool = false) async throws -> [Session] {
    let list = try ids.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
    return try await read { db in
      var sql = Self.sessionSelect + " WHERE s.deleted = 0"
      var values: [SQLValue] = []
      if let machineID {
        sql += " AND s.machine_id = ?"
        values.append(.text(machineID))
      }
      if let list {
        sql += " AND s.id IN (SELECT value FROM json_each(?))"
        values.append(.text(list))
      } else if !includeArchived {
        sql += " AND s.archived = 0"
      }
      let sessions = try db.query(sql + " ORDER BY active_at DESC, s.id", values).map { row in
        standing ? try Self.standing(Self.session(row), db) : Self.session(row)
      }
      let links = try Self.pullRequestLinks(of: sessions.map(\.id), db)
      return sessions.map { session in
        var session = session
        session.pullRequests = links[session.id]
        return session
      }
    }
  }

  /// Leaves out a turn's end, which says nothing a list or a reader sees.
  static let shownItem = "NOT (kind = 'notice' AND json_extract(body, '$.notice.kind') = 'turnEnded')"

  /// A session row with what lists show of its transcript, in one query:
  /// when a message was last sent to it or a turn of it last ended or was
  /// cut short (`Session.lastActivityAt`), its newest shown item and its
  /// newest message. A channel chat, whose turns save no end, is active at its
  /// newest shown item. Its sessions' reports, which other chats save as
  /// notices, are messages to the channel, and no list shows their words. Another
  /// channel's message to it begins with a line that names the sender, which
  /// `session` leaves out: more of the text is read, so that some is left.
  private static let sessionSelect = """
    SELECT s.*, \(SessionTitle.selection) AS shown_title,
      CASE WHEN s.runtime = '\(RuntimeKind.channels.rawValue)' THEN COALESCE(last.created_at, s.created_at)
      ELSE COALESCE((
        SELECT created_at FROM session_items WHERE session_id = s.id AND deleted = 0 AND (kind = 'userMessage'
          OR (kind = 'notice' AND json_extract(body, '$.notice.kind') IN ('turnEnded', 'interrupted')))
          ORDER BY sequence DESC LIMIT 1), s.created_at) END AS active_at,
      COALESCE(last.created_at, s.created_at) AS shown_at, last.kind AS last_kind,
      s.runtime = '\(RuntimeKind.channels.rawValue)' AND message.kind = 'userMessage'
        AND json_extract(message.author, '$.channelID') IS NOT NULL AS preview_from_channel,
      substr(json_extract(message.body, '$.text'), 1,
        CASE WHEN s.runtime = '\(RuntimeKind.channels.rawValue)' THEN 800 ELSE 400 END) AS preview_text
    FROM sessions s
    LEFT JOIN session_items last ON last.id = (
      SELECT id FROM session_items WHERE session_id = s.id AND deleted = 0 AND \(shownItem)
        ORDER BY sequence DESC LIMIT 1)
    LEFT JOIN session_items message ON message.id = (
      SELECT id FROM session_items WHERE session_id = s.id AND deleted = 0
        AND kind IN ('userMessage', 'assistantMessage')
        AND NOT (kind = 'userMessage' AND author IS NOT NULL
          AND json_extract(author, '$.source') IS '\(ItemSource.subagent.rawValue)')
        ORDER BY sequence DESC LIMIT 1)
    """

  private static let unsettled: [String: SQLValue] = ["settled_at": .integer(0), "settled_order": .text("")]

  /// Only the settle action orders the shelf. The item time tells us when a
  /// newer message reopens it.
  private static func inboxChanges(_ writer: Writer, id: String, session: Row, read: Bool? = nil,
                                   settled: Bool?) throws -> [String: SQLValue] {
    let newest = try writer.db.query(
      "SELECT MAX(created_at) AS newest FROM session_items WHERE session_id = ? AND deleted = 0 AND \(Self.shownItem)",
      [.text(id)]).first?.integer("newest") ?? 0
    var changes = settled == false ? unsettled : [:]
    if let read { changes["read_at"] = .integer(read ? newest : 0) }
    if settled == true {
      changes["settled_at"] = .integer(max(newest, session.integer("created_at") ?? 0, 1))
      changes["settled_order"] = .text(writer.nextStamp())
      changes["inbox_pinned"] = .integer(0)
    }
    return changes
  }

  /// Changes a session's title, folder, archived or pinned flag, goal or tool
  /// groups; nil leaves a
  /// field. `read` true marks every item so far read, false marks it unread.
  /// `settled` true settles it until a newer item, false brings it back.
  /// Pinning puts it after the pinned ones; `pinOrder` moves it among them.
  /// `inboxPinned` and `inboxPinOrder` do the same in the Inbox, apart from
  /// `pinned`: settling unpins it there, and pinning it there un-settles it.
  public func updateSession(_ id: String, title: String? = nil, archived: Bool? = nil, pinned: Bool? = nil,
                            pinOrder: Int64? = nil, read: Bool? = nil, settled: Bool? = nil, inboxPinned: Bool? = nil,
                            inboxPinOrder: Int64? = nil, folderID: String?? = nil, goal: String?? = nil,
                            tools: Set<ToolGroup>? = nil) async throws -> Session {
    var values: [String: SQLValue] = [:]
    if let tools {
      values["tools"] = .text(String(decoding: try Wire.encoder.encode(tools.map(\.rawValue).sorted()), as: UTF8.self))
    }
    if let archived { values["archived"] = .integer(archived ? 1 : 0) }
    if pinned == false { values["pinned"] = .integer(0) }
    if let pinOrder, pinOrder > 0 { values["pinned"] = .integer(pinOrder) }
    if let folderID { values["folder_id"] = folderID.map(SQLValue.text) ?? .null }
    if let goal { values["goal"] = goal.map(SQLValue.text) ?? .null }
    let fixed = values
    try await write { writer in
      guard let row = try writer.row("sessions", id), !row.bool("deleted") else {
        throw LibraryError(.notFound, "No session \(id).")
      }
      var changes = fixed
      if let title {
        // Channel renames come through the runtime along with its other title changes.
        let source: SessionTitle = row.text("runtime") == RuntimeKind.channels.rawValue ? .automatic : .person
        if source == .person, title.allSatisfy(\.isWhitespace) {
          throw LibraryError(.invalid, "Give the chat a name.")
        }
        try source.save(title, for: id, writer)
      }
      if pinned == true, !row.bool("pinned"), pinOrder == nil { changes["pinned"] = .integer(Self.newPinOrder()) }
      if inboxPinned == false {
        changes["inbox_pinned"] = .integer(0)
      } else if inboxPinned == true {
        changes.merge(Self.unsettled) { _, new in new }
        if !row.bool("inbox_pinned") { changes["inbox_pinned"] = .integer(Self.newPinOrder()) }
      } else if let inboxPinOrder, inboxPinOrder > 0, row.bool("inbox_pinned") {
        changes["inbox_pinned"] = .integer(inboxPinOrder)
      }
      if read != nil || settled != nil {
        let inbox = try Self.inboxChanges(writer, id: id, session: row, read: read, settled: settled)
        changes.merge(inbox) { _, new in new }
      }
      changes = changes.filter { row[$0.key] != $0.value }
      if changes["archived"] != nil, let archived {
        let time = Self.millis(Self.now())
        changes["archived_by"] = .null
        if archived {
          changes["archived_at"] = .integer(time)
        } else if !row.bool("independent"), let parent = row.text("parent_id"),
                  try writer.row("sessions", parent)?.bool("archived") == true {
          throw LibraryError(.invalid, "Restore the parent chat first.")
        }
        try writer.changeDescendants(of: id, archived: archived, at: time)
      }
      if !changes.isEmpty { try writer.put("sessions", id: id, changes) }
      if settled == true { try Self.endWatches(of: id, writer) }
    }
    guard let session = try await session(id) else { throw LibraryError(.notFound, "No session \(id).") }
    return session
  }

  /// Deletes a session and its transcript, in every library.
  public func deleteSession(_ id: String) async throws {
    try await write { try $0.deleteSessionTree(id) }
  }

  /// Deletes a session in every library only while nothing was said in it,
  /// in the same write as the check; whether it did.
  public func deleteSessionIfEmpty(_ id: String) async throws -> Bool {
    try await write { writer in
      guard try writer.db.query("SELECT id FROM session_items WHERE session_id = ? AND deleted = 0 LIMIT 1",
                                [.text(id)]).isEmpty else { return false }
      guard try writer.db.query("SELECT 1 FROM sessions WHERE parent_id = ? AND deleted = 0 LIMIT 1",
                                [.text(id)]).isEmpty else { return false }
      try writer.delete("sessions", id: id)
      return true
    }
  }

  // MARK: Session items

  /// Saves a finished item of a session this machine owns, as the next in
  /// its sequence. Only the owning machine writes a session's items.
  /// `endingTurn` also clears the session's running turn in the same write,
  /// so a turn's saved end and its flag are never apart. `taken`, with it:
  /// the turn ended neither failed nor stopped, so its native session took
  /// its message and anything it was handed, said or not (`turnTaken`).
  /// `beginningTurn`: the item is a message whose turn starts as it is
  /// saved, in the same write (`beginTurn`).
  public func appendItem(sessionID: String, id: String = UUID().uuidString.lowercased(),
                         content: ItemContent, author: ItemAuthor? = nil, createdAt: Date = Date(),
                         endingTurn: Bool = false, taken: Bool = false,
                         beginningTurn: TurnStart? = nil) async throws -> SessionItem {
    let body = String(decoding: try Wire.encoder.encode(content), as: UTF8.self)
    let machineID = machineID
    // Stored to the millisecond, so the item announced equals the item read back.
    let createdAt = Date(timeIntervalSince1970: Double(Self.millis(createdAt)) / 1000)
    return try await write { writer in
      guard let session = try writer.row("sessions", sessionID), !session.bool("deleted") else {
        throw LibraryError(.notFound, "No session \(sessionID).")
      }
      guard session.text("machine_id") == machineID else {
        throw LibraryError(.notOwner(machineID: session.text("machine_id") ?? ""), "Another machine owns this session.")
      }
      let sequence = try Self.putItem(id: id, sessionID: sessionID, content: content, body: body, author: author,
                                      createdAt: createdAt, writer)
      try Self.pullRequestEffects(of: content, in: sessionID, writer)
      if endingTurn {
        try writer.db.run("UPDATE native_sessions SET turn_running = 0, handoff_pending = 0, updated_at = ? WHERE session_id = ?",
                          [.integer(Writer.now()), .text(sessionID)])
        if taken { try Self.level(sessionID, writer) }
      }
      if let beginningTurn { try Self.beginTurn(sessionID, giving: beginningTurn, writer) }
      return SessionItem(id: id, sessionID: sessionID, sequence: sequence, createdAt: createdAt, content: content,
                         author: author)
    }
  }

  /// Writes one session item after the session's last: the one way a
  /// session's items and a channel's are saved. Returns its sequence.
  static func putItem(id: String, sessionID: String, content: ItemContent, body: String? = nil, author: ItemAuthor?,
                      createdAt: Date, _ writer: Writer) throws -> Int {
    let last = try writer.db.query("SELECT MAX(sequence) AS last FROM session_items WHERE session_id = ?",
                                   [.text(sessionID)]).first?.integer("last") ?? 0
    let body = try body ?? String(decoding: try Wire.encoder.encode(content), as: UTF8.self)
    try writer.put("session_items", id: id, [
      "session_id": .text(sessionID), "sequence": .integer(last + 1),
      "kind": .text(content.kindName), "body": .text(body), "created_at": .integer(millis(createdAt)),
      "author": try author.map { .text(String(decoding: try Wire.encoder.encode($0), as: UTF8.self)) } ?? .null,
    ])
    return Int(last + 1)
  }

  /// Whether a session holds an item from `author`: the other session (by
  /// its id) or the channel (by its id) it names. An item the server saved on
  /// someone's behalf (one with a `source`, such as a subagent's report in
  /// its parent) is not theirs.
  public func hasItem(in sessionID: String, from author: ItemAuthor) async throws -> Bool {
    let (path, id) = author.sessionID.map { ("$.sessionID", $0) } ?? ("$.channelID", author.channelID ?? "")
    return try await read { db in
      try !db.query("""
        SELECT 1 FROM session_items WHERE session_id = ? AND deleted = 0 AND author IS NOT NULL
        AND json_extract(author, '\(path)') = ? AND json_extract(author, '$.source') IS NULL LIMIT 1
        """, [.text(sessionID), .text(id)]).isEmpty
    }
  }

  /// The latest message from each channel. Read when opening the session host.
  public func channelReplyConversations(in sessionID: String) async throws -> [String: ChannelConversation] {
    try await read { db in
      let rows = try db.query("""
        SELECT author, MAX(sequence) FROM session_items
        WHERE session_id = ? AND deleted = 0 AND kind = 'userMessage'
          AND json_extract(author, '$.channelID') IS NOT NULL
        GROUP BY json_extract(author, '$.channelID')
        """, [.text(sessionID)])
      var conversations: [String: ChannelConversation] = [:]
      for row in rows {
        guard let author = row.text("author") else { continue }
        let from = try Wire.decoder.decode(ItemAuthor.self, from: Data(author.utf8))
        if let channelID = from.channelID { conversations[channelID] = from.channelConversation }
      }
      return conversations
    }
  }

  /// A session's saved items in order, after `afterSequence`.
  /// A session's items in order: those after `afterSequence`, or with
  /// `beforeSequence` the newest before it. A page with a limit or
  /// `beforeSequence` ends once its size reaches `byteBudget` (with at least
  /// one item), so it always fits in one message.
  public func items(sessionID: String, afterSequence: Int = 0, beforeSequence: Int? = nil, limit: Int? = nil,
                    byteBudget: Int = 8 << 20) async throws -> [SessionItem] {
    try await read { db in
      var sql = "SELECT * FROM session_items WHERE session_id = ? AND sequence > ? AND deleted = 0"
      var values: [SQLValue] = [.text(sessionID), .integer(Int64(afterSequence))]
      if let beforeSequence {
        sql += " AND sequence < ? ORDER BY sequence DESC"
        values.append(.integer(Int64(beforeSequence)))
      } else {
        sql += " ORDER BY sequence"
      }
      if let limit {
        sql += " LIMIT ?"
        values.append(.integer(Int64(limit)))
      }
      guard limit != nil || beforeSequence != nil else { return try db.query(sql, values).map(Self.item) }
      var rows = try Self.rows(db, sql, values, byteBudget: byteBudget)
      if beforeSequence != nil { rows.reverse() }
      return try rows.map(Self.item)
    }
  }

  /// A chat's page as a reader opens it (`SessionPage`): from the start of
  /// the turn of the `messages`th newest item before `beforeSequence` other
  /// than tool calls and turn ends (a chat's messages, notices and visual
  /// replies), or from the session's first item when it has fewer. A turn
  /// starts at the person's message, or after the turn before it ended.
  /// The tool calls and thoughts of each turn come as one block, except
  /// those it keeps (`SessionPage`), which come abridged. Calls are read
  /// without their bodies, except those kept. Once the size of what comes
  /// whole (its messages, and the thoughts that come) reaches `byteBudget`
  /// (with at least one item), the page starts there.
  public func transcript(sessionID: String, beforeSequence: Int = .max, messages: Int,
                         byteBudget: Int = 1 << 20) async throws -> SessionPage {
    // One read, so the page is of one moment of the library.
    try await read { db in
      let session = SQLValue.text(sessionID)
      let before = SQLValue.integer(Int64(beforeSequence))
      let start = try Self.turnStart(db, session: session, before: before, messages: messages)
      // Calls after the last turn's end belong to a turn not ended: they come.
      let lastEnd = try db.query("""
        SELECT sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence < ?
        AND kind = 'notice' AND json_extract(body, '$.notice.kind') = 'turnEnded' ORDER BY sequence DESC LIMIT 1
        """, [session, before]).first?.integer("sequence").map(Int.init) ?? 0
      var rows: [TranscriptRow] = []
      var bytes = 0
      try db.query("""
        SELECT id, session_id, sequence, created_at, author, kind, CASE WHEN kind = 'toolCall' THEN NULL ELSE body END AS body,
          CASE WHEN kind = 'toolCall' THEN json_extract(body, '$.call.kind') END AS call_kind,
          CASE WHEN kind = 'toolCall' THEN json_extract(body, '$.call.failed') END AS failed,
          CASE WHEN kind = 'toolCall' THEN json_extract(body, '$.call.start.after') END AS start_after,
          CASE WHEN kind = 'toolCall' THEN json_extract(body, '$.call.start.order') END AS start_order,
          CASE WHEN kind = 'toolCall' AND json_extract(body, '$.call.kind') = 'thinking'
            THEN length(trim(COALESCE(json_extract(body, '$.call.output'), ''), char(32, 9, 10, 13))) > 0 OR \(Self.delegation)
              OR lower(trim(COALESCE(json_extract(body, '$.call.title'), json_extract(body, '$.call.name'), ''), char(32, 9, 10, 13)))
                NOT IN ('', 'thinking', 'thought', 'reasoning')
            END AS thought_draws,
          CASE WHEN kind = 'toolCall' AND json_extract(body, '$.call.kind') = 'thinking' AND NOT \(Self.delegation)
            THEN length(CAST(body AS BLOB)) END AS thought_size
        FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence >= ? AND sequence < ? ORDER BY sequence DESC
        """, [session, .integer(start), before]) { row in
        let entry = try TranscriptRow(row)
        rows.append(entry)
        bytes += entry.size
        return rows.count == 1 || bytes < byteBudget
      }
      guard let newest = rows.first else { return SessionPage() }
      rows.reverse()
      var (kept, work) = Self.partition(rows, unendedAfter: lastEnd)
      // A thought that comes, comes whole: with those counted, the page may
      // start later, at the item that reaches the budget.
      var size = 0
      if let cut = rows.indices.reversed().first(where: { index in
        size += rows[index].size + (kept.contains(rows[index].sequence) ? rows[index].thoughtSize : 0)
        return size >= byteBudget
      }), cut > 0 {
        rows.removeFirst(cut)
        (kept, work) = Self.partition(rows, unendedAfter: lastEnd)
      }
      let oldest = rows[0]
      var abridged: [Int: SessionItem] = [:]
      if !kept.isEmpty {
        let list = String(decoding: try JSONEncoder().encode(kept.sorted()), as: UTF8.self)
        for row in try db.query("""
          SELECT id, session_id, sequence, created_at, author, \(Self.abridgedBody) AS body FROM session_items
          WHERE session_id = ? AND deleted = 0 AND sequence IN (SELECT value FROM json_each(?))
          """, [session, .text(list)]) {
          let item = try Self.item(row)
          abridged[item.sequence] = item
        }
      }
      let items = rows.compactMap { row -> SessionItem? in row.item ?? abridged[row.sequence] }
      // A remote owner may have supplied a boundary beyond what has
      // synced here. Only claim the range this library actually holds.
      return SessionPage(items: items, work: work, start: oldest.sequence, end: newest.sequence)
    }
  }

  /// Where a page by messages starts: the start of the turn of the
  /// `messages`th newest message, notice or visual reply before `before`,
  /// or the session's first item.
  private static func turnStart(_ db: Connection, session: SQLValue, before: SQLValue, messages: Int) throws -> Int64 {
    guard let counted = try db.query("""
      SELECT sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence < ?
      AND kind != 'toolCall' AND \(Self.shownItem) ORDER BY sequence DESC LIMIT 1 OFFSET ?
      """, [session, before, .integer(Int64(max(1, messages) - 1))]).first?.integer("sequence") else { return 0 }
    let message = try db.query("""
      SELECT sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence <= ?
      AND kind = 'userMessage' ORDER BY sequence DESC LIMIT 1
      """, [session, .integer(counted)]).first?.integer("sequence") ?? 0
    let ended = try db.query("""
      SELECT sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence < ?
      AND kind = 'notice' AND json_extract(body, '$.notice.kind') = 'turnEnded' ORDER BY sequence DESC LIMIT 1
      """, [session, .integer(counted)]).first?.integer("sequence").map { $0 + 1 } ?? 0
    return max(message, ended)
  }

  /// A thinking call that hands a subagent a task (Claude Code's: a `think`
  /// call given a `prompt` and a `description`), which is a call like any other.
  static let delegation = """
    (json_extract(body, '$.call.name') = 'think' AND CASE WHEN json_valid(json_extract(body, '$.call.input'))
      THEN json_type(json_extract(body, '$.call.input'), '$.prompt') = 'text'
        AND json_type(json_extract(body, '$.call.input'), '$.description') = 'text'
      ELSE 0 END)
    """

  /// Which calls of a page's items come, by sequence, and the blocks that
  /// stand for the rest: one for each turn, as a reader shows the items
  /// (`sessionItemOrder`). A turn starts at the person's message, or at
  /// the first item after a turn's end other than a notice. The calls that
  /// come are those after `unendedAfter` (a turn not ended yet), plans, and
  /// those that show after a turn's last words.
  static func partition(_ rows: [TranscriptRow], unendedAfter lastEnd: Int) -> (kept: Set<Int>, work: [SessionWorkBlock]) {
    let ordered = sessionItemOrder(rows.map { (start: $0.call?.start, sequence: $0.sequence, value: $0) })
    var turns: [[TranscriptRow]] = []
    var ended = false
    for row in ordered {
      switch row.kind {
      case "userMessage":
        turns.append([row])
        ended = false
        continue
      case "notice":
        if row.turnEnds { ended = true }
      default:
        if ended || turns.isEmpty { turns.append([]) }
        ended = false
      }
      if turns.isEmpty { turns.append([]) }
      turns[turns.count - 1].append(row)
    }
    var kept: Set<Int> = []
    var work: [SessionWorkBlock] = []
    for turn in turns {
      // Words a reader shows: a segment of only whitespace is none.
      let words = turn.lastIndex { row in
        guard case .assistantMessage(let text, _)? = row.item?.content else { return false }
        return text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
      }
      var left: [TranscriptRow] = []
      for (index, row) in turn.enumerated() {
        guard let call = row.call else { continue }
        if row.sequence > lastEnd || call.isPlan || words.map({ index > $0 }) == true {
          kept.insert(row.sequence)
        } else {
          left.append(row)
        }
      }
      guard let first = left.first else { continue }
      let sequences = left.map(\.sequence)
      work.append(SessionWorkBlock(
        id: first.id, sequence: first.sequence, start: first.call?.start, firstAt: first.createdAt,
        lastAt: left.map(\.createdAt).max() ?? first.createdAt, steps: left.filter { $0.call?.draws == true }.count,
        sequences: sequences.min()!...sequences.max()!))
    }
    return (kept, work)
  }

  /// A tool call's body without its input, output and script calls, marked
  /// abridged (`ToolCall.abridged`). A thought, and every other item, stays
  /// whole; a task handed to a subagent that its runtime reports as
  /// thinking (Claude Code's, a `think` call given a `prompt` and a
  /// `description`) is a call like any other. Worked out by SQLite, so the
  /// text left out never reaches the decoder.
  static let abridgedBody = """
    CASE WHEN kind = 'toolCall' AND (json_extract(body, '$.call.kind') IS NOT 'thinking' OR \(delegation))
      THEN json_set(json_remove(body, '$.call.output', '$.call.calls'), '$.call.input', '', '$.call.abridged', json('true'))
      ELSE body END
    """

  /// These items of a session, whole, in its order; ids it does not hold
  /// are passed over. The reply ends once its size reaches `byteBudget`
  /// (with at least one item), so the caller asks again for the rest. Their
  /// order is read first and then each item, so only what the reply holds
  /// is read into memory.
  public func items(sessionID: String, ids: [String], byteBudget: Int = 8 << 20) async throws -> [SessionItem] {
    guard !ids.isEmpty else { return [] }
    let list = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
    return try await read { db in
      let ordered = try db.query("""
        SELECT id FROM session_items WHERE session_id = ? AND deleted = 0
        AND id IN (SELECT value FROM json_each(?)) ORDER BY sequence
        """, [.text(sessionID), .text(list)]).compactMap { $0.text("id") }
      var rows: [Row] = []
      var bytes = 0
      for id in ordered where rows.isEmpty || bytes < byteBudget {
        guard let row = try db.query("SELECT * FROM session_items WHERE id = ? AND session_id = ? AND deleted = 0",
                                     [.text(id), .text(sessionID)]).first else { continue }
        rows.append(row)
        bytes += Writer.size(of: row.values(excluding: []))
      }
      return try rows.map(Self.item)
    }
  }

  /// A query's rows in its order, read until their size reaches
  /// `byteBudget` (with at least one row): only those are ever in memory.
  private static func rows(_ db: Connection, _ sql: String, _ values: [SQLValue], byteBudget: Int) throws -> [Row] {
    var rows: [Row] = []
    var bytes = 0
    try db.query(sql, values) { row in
      rows.append(row)
      bytes += Writer.size(of: row.values(excluding: []))
      return bytes < byteBudget
    }
    return rows
  }

  // MARK: Settings

  public func settings() async throws -> [Setting] {
    try await read { db in
      try db.query("SELECT id, value FROM settings WHERE deleted = 0 AND value != 'null' ORDER BY id").map(Self.setting)
    }
  }

  public func setting(_ key: String) async throws -> Setting? {
    try await read { db in try Self.setting(key, db) }
  }

  static func setting(_ key: String, _ db: Connection) throws -> Setting? {
    try db.query("SELECT id, value FROM settings WHERE id = ? AND deleted = 0 AND value != 'null'", [.text(key)]).first
      .map(Self.setting)
  }

  /// Sets a setting everywhere; setting `null` unsets it. With `replacing`, only while that is
  /// still its value (`null`: unset). Returns the setting as it is then.
  @discardableResult
  public func setSetting(_ key: String, to value: JSONValue, replacing: JSONValue? = nil) async throws -> Setting {
    let text = String(decoding: try Wire.encoder.encode(value), as: UTF8.self)
    return try await write { writer in
      if let replacing {
        let current = try Self.setting(key, writer.db) ?? Setting(key: key, value: .null)
        // Nothing to write: a write would count as newer than another machine's edit.
        guard current.value == replacing, current.value != value else { return current }
      }
      if value == .null {
        try writer.delete("settings", id: key)
      } else {
        try writer.put("settings", id: key, ["value": .text(text)])
      }
      return Setting(key: key, value: value)
    }
  }

  // MARK: Native sessions (this machine only)

  public struct NativeSession: Sendable, Equatable {
    public var runtime: RuntimeKind
    /// Empty while the chat waits for a new native session: its last one
    /// was lost, it moved, or it switched to a harness it has not used.
    public var handle: String
    public var gone: Bool
    /// The chat continued after its native session was lost or the chat
    /// moved, and the new one has not yet been told where the conversation
    /// so far is saved.
    public var continued: Bool
    /// It continued because the chat moved to another folder or machine:
    /// what the new one is told of the move, such as whether its code came
    /// along; nil otherwise.
    public var moved: String?
    /// The highest item of the session it has (0: none), when it lacks what
    /// came after; nil while it is level with the chat (`native_sessions.seen`).
    public var seen: Int?
    /// It has taken no part in the chat yet (`native_sessions.fresh`).
    public var fresh: Bool
    /// The running turn hands it what it missed and has said nothing yet.
    public var handoffPending: Bool
  }

  public func nativeSession(for sessionID: String) async throws -> NativeSession? {
    try await read { db in
      try db.query("SELECT * FROM native_sessions WHERE session_id = ?", [.text(sessionID)]).first.map {
        NativeSession(runtime: RuntimeKind(rawValue: $0.text("runtime") ?? ""), handle: $0.text("handle") ?? "",
                      gone: $0.bool("gone"), continued: $0.bool("continued"),
                      moved: ($0.text("moved") ?? "").isEmpty ? nil : $0.text("moved"),
                      seen: $0.integer("seen").map(Int.init), fresh: $0.bool("fresh"),
                      handoffPending: $0.bool("handoff_pending"))
      }
    }
  }

  /// The session a runtime's native session serves, by the runtime's handle.
  public func session(runtime: RuntimeKind, nativeHandle: String) async throws -> String? {
    // A continued chat waiting for its new native session has an empty handle.
    guard !nativeHandle.isEmpty else { return nil }
    return try await read { db in
      try db.query("SELECT session_id FROM native_sessions WHERE runtime = ? AND handle = ?",
                   [.text(runtime.rawValue), .text(nativeHandle)]).first?.text("session_id")
    }
  }

  /// Records the runtime's handle for a session. The usage hours of the
  /// harness session it names, and of one it named before, are published
  /// again under the session they now belong to. The first native session
  /// a session records is level with it, which has nothing yet.
  public func setNativeSession(_ sessionID: String, runtime: RuntimeKind, handle: String) async throws {
    try await write { writer in
      let before = try writer.db.query("SELECT runtime, handle FROM native_sessions WHERE session_id = ?", [.text(sessionID)]).first
      try writer.db.run("""
        INSERT INTO native_sessions (session_id, runtime, handle, gone, updated_at) VALUES (?, ?, ?, 0, ?)
        ON CONFLICT(session_id) DO UPDATE SET runtime = excluded.runtime, handle = excluded.handle, gone = 0,
          updated_at = excluded.updated_at
        """, [.text(sessionID), .text(runtime.rawValue), .text(handle), .integer(Writer.now())])
      guard before?.text("runtime") != runtime.rawValue || before?.text("handle") != handle else { return }
      try Self.publishSession(runtime: runtime, nativeSession: handle, writer)
      if let before, let replaced = before.text("handle"), !replaced.isEmpty {
        // A replaced one's usage stays filed under the session.
        try Self.keepEarlierNativeSession(sessionID, runtime: before.text("runtime") ?? "", handle: replaced, writer)
        try Self.publishSession(runtime: RuntimeKind(rawValue: before.text("runtime") ?? ""),
                                nativeSession: replaced, writer)
      }
    }
  }

  private static func unsettleForTurn(_ sessionID: String, _ writer: Writer) throws {
    // Even a turn without a new message, or one in the same millisecond as
    // the last item, brings the session back after it leaves Working.
    if try writer.row("sessions", sessionID)?.bool("settled_at") == true {
      try writer.put("sessions", id: sessionID, Self.unsettled)
    }
  }

  /// Marks that a turn of this session is running, or no longer is.
  public func setTurnRunning(_ sessionID: String, _ running: Bool) async throws {
    try await write { writer in
      if running { try Self.unsettleForTurn(sessionID, writer) }
      try writer.db.run("UPDATE native_sessions SET turn_running = ?, updated_at = ? WHERE session_id = ?",
                        [.integer(running ? 1 : 0), .integer(Writer.now()), .text(sessionID)])
    }
  }

  /// A turn of this session starts, as its native session is given:
  /// - `.missed`: what it missed, with its message, which stays pending
  ///   until the turn takes it (`turnTaken`);
  /// - `.message(after:)`: only its message, as it has every item up to
  ///   `after` or misses nothing worth saying before it: it has those, and
  ///   until the turn takes the message, nothing after (`seen`);
  /// - `.asBefore`: something that leaves it as far behind as it was, as a
  ///   slash command does, or a turn the runtime started by itself; or
  ///   what its own last turn left, given again, which its first output
  ///   levels as any turn's does.
  public func beginTurn(_ sessionID: String, giving given: TurnStart) async throws {
    try await write { writer in try Self.beginTurn(sessionID, giving: given, writer) }
  }

  private static func beginTurn(_ sessionID: String, giving given: TurnStart, _ writer: Writer) throws {
    try unsettleForTurn(sessionID, writer)
    if case .message(let after) = given {
      try writer.db.run("""
        UPDATE native_sessions SET turn_running = 1, handoff_pending = 0, seen = ?, fresh = 0, continued = 0, moved = '',
          updated_at = ? WHERE session_id = ?
        """, [.integer(Int64(after)), .integer(Writer.now()), .text(sessionID)])
    } else {
      try writer.db.run("UPDATE native_sessions SET turn_running = 1, handoff_pending = ?, updated_at = ? WHERE session_id = ?",
                        [.integer(given == .missed ? 1 : 0), .integer(Writer.now()), .text(sessionID)])
    }
  }

  public enum TurnStart: Sendable, Equatable {
    case missed, message(after: Int), asBefore
  }

  /// The running turn has said something, so its native session took its
  /// message and anything it was handed: it is level with the chat, all
  /// that comes next being its own, and one that was told where the
  /// conversation so far is saved has been told.
  public func turnTaken(_ sessionID: String) async throws {
    try await write { writer in
      try writer.db.run("UPDATE native_sessions SET handoff_pending = 0, updated_at = ? WHERE session_id = ?",
                        [.integer(Writer.now()), .text(sessionID)])
      try Self.level(sessionID, writer)
    }
  }

  /// The native session is level with the chat, and has been told whatever
  /// a continued chat's new one is told.
  static func level(_ sessionID: String, _ writer: Writer) throws {
    try writer.db.run("""
      UPDATE native_sessions SET seen = NULL, fresh = 0, continued = 0, moved = '', updated_at = ? WHERE session_id = ?
      """, [.integer(Writer.now()), .text(sessionID)])
  }

  /// Sessions whose turn was still running when the server last stopped,
  /// and whether that turn was handing its native session what it missed
  /// with nothing said yet. One that was not and had said nothing left its
  /// native session where it began (`seen`), so the next turn gives its
  /// message again.
  public func sessionsStoppedMidTurn() async throws -> [(sessionID: String, handingOver: Bool)] {
    try await read { db in
      try db.query("SELECT session_id, handoff_pending FROM native_sessions WHERE turn_running = 1").compactMap { row in
        row.text("session_id").map { ($0, row.bool("handoff_pending")) }
      }
    }
  }

  /// The server stopped while a turn handed the native session what it
  /// missed, so whether it took that is not known: the chat goes on in a new
  /// native session, given the conversation so far, as after a lost one.
  /// The old one is kept among the earlier ones, not to be picked up again.
  public func distrustNativeSession(_ sessionID: String) async throws {
    try await write { writer in
      guard let row = try writer.db.query("SELECT runtime, handle FROM native_sessions WHERE session_id = ?",
                                          [.text(sessionID)]).first else { return }
      let handle = row.text("handle") ?? ""
      if !handle.isEmpty { try Self.keepEarlierNativeSession(sessionID, runtime: row.text("runtime") ?? "", handle: handle, writer) }
      try writer.db.run("""
        UPDATE native_sessions SET handle = '', gone = 0, continued = 1, moved = '', seen = 0, fresh = 1, handoff_pending = 0,
          turn_running = 0, updated_at = ? WHERE session_id = ?
        """, [.integer(Writer.now()), .text(sessionID)])
    }
  }

  /// Whether the session has any saved item.
  public func hasItems(_ sessionID: String) async throws -> Bool {
    try await read { db in
      try !db.query("SELECT id FROM session_items WHERE session_id = ? AND deleted = 0 LIMIT 1", [.text(sessionID)]).isEmpty
    }
  }

  /// Records that the runtime no longer has this session's native session.
  public func markNativeSessionGone(_ sessionID: String) async throws {
    try await write { writer in
      try writer.db.run("UPDATE native_sessions SET gone = 1, updated_at = ? WHERE session_id = ?",
                        [.integer(Writer.now()), .text(sessionID)])
    }
  }

  /// The person continues a chat whose native session was lost: the lost
  /// one is kept among the session's earlier ones, so its usage stays filed
  /// under it, and the next one the runtime opens is new and is given the
  /// conversation so far (`NativeSession.continued`).
  public func continueNativeSession(_ sessionID: String) async throws {
    try await write { writer in
      guard let row = try writer.db.query("SELECT runtime, handle FROM native_sessions WHERE session_id = ?",
                                          [.text(sessionID)]).first else { return }
      let handle = row.text("handle") ?? ""
      if !handle.isEmpty { try Self.keepEarlierNativeSession(sessionID, runtime: row.text("runtime") ?? "", handle: handle, writer) }
      try writer.db.run("""
        UPDATE native_sessions SET handle = '', gone = 0, continued = 1, moved = '', seen = 0, fresh = 1, handoff_pending = 0,
          updated_at = ? WHERE session_id = ?
        """, [.integer(Writer.now()), .text(sessionID)])
    }
  }

  /// Remember the original location before the destination can change
  /// ownership through sync, even if the reply to the handover is lost.
  public func rememberCheckout(_ session: Session) async throws {
    guard session.machineID == machineID else { throw LibraryError(.invalid, "The chat has already moved.") }
    try await write { writer in
      try writer.db.run("""
        INSERT OR REPLACE INTO session_checkouts (session_id, folder_id, directory) VALUES (?, ?, ?)
        """, [.text(session.id), .text(session.folderID ?? ""), .text(session.directory)])
    }
  }

  public func checkout(_ sessionID: String, in folderID: String?) async throws -> String? {
    try await read { db in
      try db.query("SELECT directory FROM session_checkouts WHERE session_id = ? AND folder_id = ?",
                   [.text(sessionID), .text(folderID ?? "")]).first?.text("directory")
    }
  }

  /// An Apple device has no scheduler or GitHub watcher. Check before
  /// stopping a turn and again in the transaction that takes the session.
  public func checkDeviceMove(_ id: String) async throws {
    try await read { try Self.checkDeviceMove(id, $0) }
  }

  private static func checkDeviceMove(_ id: String, _ db: Connection) throws {
    let pending = try db.query("""
      SELECT id FROM schedules WHERE session_id = ? AND deleted = 0 AND enabled = 1 AND kind IN ('timer', 'wakeUp')
      UNION ALL
      SELECT id FROM pull_requests WHERE session_id = ? AND deleted = 0 AND watching = 1 LIMIT 1
      """, [.text(id), .text(id)])
    guard pending.isEmpty else {
      throw LibraryError(.invalid, "Stop this chat’s timers, wake-ups and GitHub watches before moving it to an iPhone or iPad.")
    }
  }

  /// This machine takes a session into one of its folders, or none, to work
  /// in `directory`, and owns it from this write on. Its runtime here opens
  /// a new native session for it; when something was said in it, that one
  /// is given the conversation so far and told that the chat moved, with
  /// `note`, what it is told of the move (`NativeSession.continued`,
  /// `moved`). A native session it had here before is kept among its
  /// earlier ones, and none of those is picked up again: they work where
  /// the chat was.
  public func moveSession(_ id: String, folderID: String?, directory: String, note: String,
                          piChoices: RuntimeChoices? = nil, from owner: String? = nil) async throws -> Session {
    let machineID = machineID
    try await write { writer in
      guard let row = try writer.row("sessions", id), !row.bool("deleted") else {
        throw LibraryError(.notFound, "No session \(id).")
      }
      if let owner, row.text("machine_id") != owner { throw LibraryError(.invalid, "The chat has already moved.") }
      if piChoices != nil, let platform = try writer.row("machines", machineID)?.text("platform"),
         MachinePlatform(rawValue: platform)?.isDevice == true {
        try Self.checkDeviceMove(id, writer.db)
      }
      try Self.place(id, row, on: machineID, folderID: folderID, directory: directory, note: note, writer, piChoices: piChoices)
    }
    guard let session = try await session(id) else { throw LibraryError(.notFound, "No session \(id).") }
    return session
  }

  /// This machine takes over a session whose owner is not reachable, as
  /// `moveSession` takes one handed over, and in the same write takes the
  /// session's timers, wake-ups and pull request links from that owner,
  /// which cannot hand them over itself (`sessionMoved`).
  public func takeOverSession(_ id: String, folderID: String?, directory: String, note: String) async throws -> Session {
    let machineID = machineID
    try await write { writer in
      guard let row = try writer.row("sessions", id), !row.bool("deleted") else {
        throw LibraryError(.notFound, "No session \(id).")
      }
      let owner = row.text("machine_id") ?? ""
      if owner != machineID { try Self.handOver(id, from: owner, to: machineID, writer) }
      try Self.place(id, row, on: machineID, folderID: folderID, directory: directory, note: note, writer)
    }
    guard let session = try await session(id) else { throw LibraryError(.notFound, "No session \(id).") }
    return session
  }

  /// Writes the session `row` as owned by `machineID`, in `folderID` there,
  /// working in `directory`, with a new native session told of the move with
  /// `note` when something was said in it (`moveSession`).
  private static func place(_ id: String, _ row: Row, on machineID: String, folderID: String?, directory: String,
                            note: String, _ writer: Writer, piChoices: RuntimeChoices? = nil) throws {
    var changes: [String: SQLValue] = [
      "machine_id": .text(machineID), "folder_id": folderID.map(SQLValue.text) ?? .null, "directory": .text(directory),
    ].filter { row[$0.key] != $0.value }
    // Ownership, runtime and its new native session must become visible together.
    if let piChoices {
      changes.merge(piValues(piChoices)) { _, new in new }
    }
    if !changes.isEmpty { try writer.put("sessions", id: id, changes) }
    let said = try !writer.db.query("SELECT id FROM session_items WHERE session_id = ? AND deleted = 0 LIMIT 1",
                                    [.text(id)]).isEmpty ? 1 : 0
    if let native = try writer.db.query("SELECT runtime, handle FROM native_sessions WHERE session_id = ?", [.text(id)]).first,
       let handle = native.text("handle"), !handle.isEmpty {
      try Self.keepEarlierNativeSession(id, runtime: native.text("runtime") ?? "", handle: handle, writer)
    }
    try writer.db.run("UPDATE earlier_native_sessions SET resumable = 0 WHERE session_id = ?", [.text(id)])
    try writer.db.run("""
      INSERT INTO native_sessions (session_id, runtime, handle, gone, continued, moved, turn_running, seen, fresh,
          handoff_pending, updated_at)
        VALUES (?, ?, '', 0, ?, ?, 0, 0, 1, 0, ?)
      ON CONFLICT(session_id) DO UPDATE SET runtime = excluded.runtime, handle = '', gone = 0, continued = excluded.continued,
        moved = excluded.moved, turn_running = 0, seen = 0, fresh = 1, handoff_pending = 0, updated_at = excluded.updated_at
      """, [.text(id), .text(piChoices == nil ? row.text("runtime") ?? "" : RuntimeKind.piDurable.rawValue), .integer(Int64(said)), .text(said == 1 ? note : ""),
            .integer(Writer.now())])
  }

  private static func piValues(_ choices: RuntimeChoices) -> [String: SQLValue] {
    ["runtime": .text(RuntimeKind.piDurable.rawValue), "model": choices.model.map(SQLValue.text) ?? .null,
     "thinking": choices.thinking.map(SQLValue.text) ?? .null, "permission": choices.permission.map(SQLValue.text) ?? .null,
     "speed": .null]
  }

  /// The machine a session moved to has taken it: this library says so at
  /// once, so this machine stops serving it and sends callers there, and
  /// hands that machine the session's timers and wake-ups, which fire where
  /// it runs. Its native sessions here stay recorded, so their usage stays
  /// filed under it, and none is picked up again.
  public func sessionMoved(_ moved: Session) async throws {
    let machineID = machineID
    try await write { writer in
      guard let row = try writer.row("sessions", moved.id), !row.bool("deleted") else { return }
      guard row.text("machine_id") == machineID || row.text("machine_id") == moved.machineID else { return }
      try Self.handOver(moved.id, from: machineID, to: moved.machineID, writer)
      var changes: [String: SQLValue] = [
        "machine_id": .text(moved.machineID), "folder_id": moved.folderID.map(SQLValue.text) ?? .null,
        "directory": .text(moved.directory),
      ].filter { row[$0.key] != $0.value }
      if !changes.isEmpty, moved.runtime == .piDurable, row.text("machine_id") == machineID {
        changes.merge(Self.piValues(RuntimeChoices(model: moved.model, thinking: moved.thinking, permission: moved.permission))) { _, new in new }
        changes["speed"] = moved.speed.map(SQLValue.text) ?? .null
      }
      if !changes.isEmpty { try writer.put("sessions", id: moved.id, changes) }
      try writer.db.run("UPDATE native_sessions SET turn_running = 0, updated_at = ? WHERE session_id = ?",
                        [.integer(Writer.now()), .text(moved.id)])
      try writer.db.run("UPDATE earlier_native_sessions SET resumable = 0 WHERE session_id = ?", [.text(moved.id)])
    }
  }

  /// The session's timers, wake-ups and pull request links, which fire and
  /// are watched where it runs, go from `from` to `to`.
  private static func handOver(_ sessionID: String, from: String, to: String, _ writer: Writer) throws {
    // A late timer or watch created while the destination was taking the
    // chat cannot run there. Keep it paused and leave the link as history.
    let mobile = try writer.row("machines", to)?.text("platform").flatMap(MachinePlatform.init(rawValue:))?.isDevice == true
    if mobile { try endWatches(of: sessionID, writer) }
    let schedules = try writer.db.query("""
      SELECT id FROM schedules WHERE deleted = 0 AND machine_id = ? AND session_id = ? AND kind IN ('timer', 'wakeUp')
      """, [.text(from), .text(sessionID)])
    for schedule in schedules {
      guard let id = schedule.text("id") else { continue }
      var values: [String: SQLValue] = ["machine_id": .text(to)]
      if mobile { values["enabled"] = .integer(0) }
      try writer.put("schedules", id: id, values)
    }
    try movePullRequests(of: sessionID, from: from, to: to, writer)
  }

  /// Keeps a native session the session had before among its earlier ones,
  /// once: not to be picked up again, as one the runtime lost or a move left.
  private static func keepEarlierNativeSession(_ sessionID: String, runtime: String, handle: String, _ writer: Writer) throws {
    guard try writer.db.query("SELECT 1 AS kept FROM earlier_native_sessions WHERE runtime = ? AND handle = ? AND session_id = ?",
                              [.text(runtime), .text(handle), .text(sessionID)]).isEmpty else { return }
    try writer.db.run("INSERT INTO earlier_native_sessions (session_id, runtime, handle) VALUES (?, ?, ?)",
                      [.text(sessionID), .text(runtime), .text(handle)])
  }

  /// The native session a chat left on a harness when it switched away
  /// (`switchRuntime`), which it picks up again there: its handle, the
  /// highest item it has, and what the chat ran with on it.
  public struct ParkedNativeSession: Sendable, Equatable {
    public var handle: String
    public var seen: Int
    public var choices: RuntimeChoices
  }

  /// The native session the chat would pick up again on `runtime`; nil when
  /// it has none there to pick up.
  public func parkedNativeSession(_ sessionID: String, runtime: RuntimeKind) async throws -> ParkedNativeSession? {
    try await read { db in
      try db.query("SELECT * FROM earlier_native_sessions WHERE session_id = ? AND runtime = ? AND resumable = 1 LIMIT 1",
                   [.text(sessionID), .text(runtime.rawValue)]).first.map { row in
        func named(_ column: String) -> String? { row.text(column).flatMap { $0.isEmpty ? nil : $0 } }
        return ParkedNativeSession(handle: row.text("handle") ?? "", seen: Int(row.integer("seen") ?? 0),
                                   choices: RuntimeChoices(model: named("model"), thinking: named("thinking"),
                                                           permission: named("permission")))
      }
    }
  }

  /// Switches a chat this machine owns to `runtime`, whose native session
  /// `handle` has the session's items up to `seen` when it is the one the
  /// chat left there, or none as a new one (nil), with `choices`, and saves
  /// `notice`, which says so, all in one write.
  /// The native session it leaves is parked among its earlier ones, with
  /// the highest item it has and what it ran with, to be picked up when the
  /// chat switches back, unless the runtime had lost it; the one it had
  /// parked for `runtime` is the chat's again, or is set aside for a new
  /// one. A move's note not yet told goes on to a new native session.
  /// Returns the notice as saved.
  public func switchRuntime(_ sessionID: String, to runtime: RuntimeKind, handle: String, seen: Int?, choices: RuntimeChoices,
                            notice: Notice) async throws -> SessionItem {
    let body = String(decoding: try Wire.encoder.encode(ItemContent.notice(notice)), as: UTF8.self)
    let machineID = machineID
    let createdAt = Date(timeIntervalSince1970: Double(Self.millis(Date())) / 1000)
    let itemID = UUID().uuidString.lowercased()
    return try await write { writer in
      guard let session = try writer.row("sessions", sessionID), !session.bool("deleted") else {
        throw LibraryError(.notFound, "No session \(sessionID).")
      }
      guard session.text("machine_id") == machineID else {
        throw LibraryError(.notOwner(machineID: session.text("machine_id") ?? ""), "Another machine owns this session.")
      }
      let id = SQLValue.text(sessionID)
      let current = try writer.db.query("SELECT * FROM native_sessions WHERE session_id = ?", [id]).first
      if let current, let left = current.text("handle"), !left.isEmpty {
        let leftRuntime = SQLValue.text(current.text("runtime") ?? "")
        // One that is level with the chat has its last item.
        let last = try writer.db.query("SELECT MAX(sequence) AS last FROM session_items WHERE session_id = ?", [id])
          .first?.integer("last") ?? 0
        try writer.db.run("DELETE FROM earlier_native_sessions WHERE session_id = ? AND runtime = ? AND handle = ?",
                          [id, leftRuntime, .text(left)])
        try writer.db.run("UPDATE earlier_native_sessions SET resumable = 0 WHERE session_id = ? AND runtime = ?", [id, leftRuntime])
        try writer.db.run("""
          INSERT INTO earlier_native_sessions (session_id, runtime, handle, resumable, seen, model, thinking, permission)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?)
          """, [id, leftRuntime, .text(left), .integer(current.bool("gone") ? 0 : 1), .integer(current.integer("seen") ?? last),
                .text(session.text("model") ?? ""), .text(session.text("thinking") ?? ""),
                .text(session.text("permission") ?? "")])
      }
      try writer.db.run("UPDATE earlier_native_sessions SET resumable = 0 WHERE session_id = ? AND runtime = ?",
                        [id, .text(runtime.rawValue)])
      let moved = seen == nil ? current?.text("moved") ?? "" : ""
      try writer.db.run("""
        INSERT INTO native_sessions (session_id, runtime, handle, gone, continued, moved, turn_running, seen, fresh,
            handoff_pending, updated_at)
          VALUES (?, ?, ?, 0, ?, ?, 0, ?, ?, 0, ?)
        ON CONFLICT(session_id) DO UPDATE SET runtime = excluded.runtime, handle = excluded.handle, gone = 0,
          continued = excluded.continued, moved = excluded.moved, turn_running = 0, seen = excluded.seen, fresh = excluded.fresh,
          handoff_pending = 0, updated_at = excluded.updated_at
        """, [id, .text(runtime.rawValue), .text(handle), .integer(moved.isEmpty ? 0 : 1), .text(moved),
              .integer(Int64(seen ?? 0)), .integer(seen == nil ? 1 : 0), .integer(Writer.now())])
      if !handle.isEmpty { try Self.publishSession(runtime: runtime, nativeSession: handle, writer) }
      let changes: [String: SQLValue] = [
        "runtime": .text(runtime.rawValue), "model": choices.model.map(SQLValue.text) ?? .null,
        "thinking": choices.thinking.map(SQLValue.text) ?? .null, "permission": choices.permission.map(SQLValue.text) ?? .null,
        // A speed is the harness's own; the other starts at its standard one.
        "speed": .null,
      ].filter { session[$0.key] != $0.value }
      if !changes.isEmpty { try writer.put("sessions", id: sessionID, changes) }
      let sequence = try Self.putItem(id: itemID, sessionID: sessionID, content: .notice(notice), body: body, author: nil,
                                      createdAt: createdAt, writer)
      return SessionItem(id: itemID, sessionID: sessionID, sequence: sequence, createdAt: createdAt, content: .notice(notice),
                         author: nil)
    }
  }

  /// Sessions this machine owns whose synced row names another harness than
  /// their native session here, with that native session's harness. A row
  /// is replaced whole by a newer one, so one another machine wrote (a
  /// pin, a read) before a switch reached it names the harness the chat
  /// left. The native session is the harness it runs on (`restoreRuntime`).
  public func sessionsOffTheirHarness(_ sessionID: String? = nil) async throws -> [(sessionID: String, runtime: RuntimeKind)] {
    let machineID = machineID
    return try await read { db in
      try db.query("""
        SELECT s.id AS id, n.runtime AS runtime FROM sessions s JOIN native_sessions n ON n.session_id = s.id
        WHERE s.deleted = 0 AND s.machine_id = ? AND n.runtime != '' AND n.runtime != s.runtime
        """ + (sessionID == nil ? "" : " AND s.id = ?"), [.text(machineID)] + (sessionID.map { [.text($0)] } ?? []))
        .compactMap { row in row.text("id").map { ($0, RuntimeKind(rawValue: row.text("runtime") ?? "")) } }
    }
  }

  /// Writes again the harness a session this machine owns runs on, with
  /// `choices`, over a row from another machine that named the one it left,
  /// while its native session here is still on `runtime`.
  public func restoreRuntime(_ sessionID: String, to runtime: RuntimeKind, choices: RuntimeChoices) async throws {
    let machineID = machineID
    try await write { writer in
      guard let session = try writer.row("sessions", sessionID), !session.bool("deleted"),
            session.text("machine_id") == machineID, session.text("runtime") != runtime.rawValue,
            try !writer.db.query("SELECT 1 AS here FROM native_sessions WHERE session_id = ? AND runtime = ?",
                                 [.text(sessionID), .text(runtime.rawValue)]).isEmpty else { return }
      let changes: [String: SQLValue] = [
        "runtime": .text(runtime.rawValue), "model": choices.model.map(SQLValue.text) ?? .null,
        "thinking": choices.thinking.map(SQLValue.text) ?? .null, "permission": choices.permission.map(SQLValue.text) ?? .null,
        // A speed is the harness's own; the other starts at its standard one.
        "speed": .null,
      ].filter { session[$0.key] != $0.value }
      try writer.put("sessions", id: sessionID, changes)
    }
  }

  // MARK: Mapping

  static func now() -> Date { Date(timeIntervalSince1970: Double(Writer.now()) / 1000) }

  /// The `pinned` value of a session or artifact pinned now: higher than
  /// every earlier pin, so it goes after them.
  static func newPinOrder() -> Int64 { Writer.now() }
  /// Milliseconds since 1970, held to the years a library can mean, so a
  /// time read from anywhere never overflows.
  static func millis(_ date: Date) -> Int64 {
    let value = (date.timeIntervalSince1970 * 1000).rounded()
    return value.isNaN ? 0 : Int64(min(max(value, -1e15), 1e15))
  }

  private static func machine(_ row: Row) -> Machine {
    Machine(id: row.text("id") ?? "", name: row.text("name") ?? "",
            platform: MachinePlatform(rawValue: row.text("platform") ?? "") ?? .mac)
  }

  /// Maps a row of `sessionSelect`.
  private static func session(_ row: Row) -> Session {
    let shownAt = row.integer("shown_at") ?? 0
    let unread = row.text("last_kind").map { $0 != "userMessage" } == true && shownAt > (row.integer("read_at") ?? 0)
    let settledThrough = row.integer("settled_at") ?? 0
    var settledOrder: String?
    if settledThrough > 0 && shownAt <= settledThrough {
      // Older settlements recorded only the time of the last covered item.
      let stamp = row.text("settled_order") ?? ""
      settledOrder = stamp.isEmpty ? Stamp(time: settledThrough, count: 0, machine: "").text : stamp
    }
    let said = row.text("preview_text").map { row.bool("preview_from_channel") ? ItemAuthor.withoutChannelLine($0) : $0 }
    return Session(id: row.text("id") ?? "", machineID: row.text("machine_id") ?? "",
                   runtime: RuntimeKind(rawValue: row.text("runtime") ?? ""), title: row.text("shown_title") ?? "",
                   folderID: row.text("folder_id"), directory: row.text("directory") ?? "", model: row.text("model"),
                   thinking: row.text("thinking"), permission: row.text("permission"), speed: row.text("speed"),
                   archived: row.bool("archived"),
                   pinOrder: row.integer("pinned") ?? 0, goal: row.text("goal"), createdAt: row.date("created_at"),
                   lastActivityAt: row.date("active_at"), preview: said.flatMap(Self.preview),
                   unread: unread, settledOrder: settledOrder,
                   inboxPinOrder: row.integer("inbox_pinned") ?? 0,
                   tools: row.text("tools").flatMap(Self.toolGroups),
                   archivedAt: row.bool("archived") ? row.date("archived_at") : nil,
                   parentID: row.text("parent_id"), independent: row.bool("independent") ? true : nil,
                   wakesParent: row.bool("parent_wakes"), scheduleID: row.text("schedule_id"))
  }

  private static func toolGroups(_ json: String) -> Set<ToolGroup>? {
    (try? Wire.decoder.decode([String].self, from: Data(json.utf8))).map { Set($0.compactMap(ToolGroup.init(rawValue:))) }
  }

  /// One line from the start of a message: whitespace runs become one space.
  private static func preview(_ text: String) -> String? {
    let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return line.isEmpty ? nil : String(line.prefix(200))
  }

  static func item(_ row: Row) throws -> SessionItem {
    SessionItem(id: row.text("id") ?? "", sessionID: row.text("session_id") ?? "",
                sequence: Int(row.integer("sequence") ?? 0), createdAt: row.date("created_at"),
                content: try Wire.decoder.decode(ItemContent.self, from: Data((row.text("body") ?? "").utf8)),
                author: try row.text("author").map { try Wire.decoder.decode(ItemAuthor.self, from: Data($0.utf8)) })
  }

  private static func setting(_ row: Row) throws -> Setting {
    Setting(key: row.text("id") ?? "",
            value: try Wire.decoder.decode(JSONValue.self, from: Data((row.text("value") ?? "null").utf8)))
  }
}

extension ItemContent {
  var kindName: String {
    switch self {
    case .userMessage: "userMessage"
    case .assistantMessage: "assistantMessage"
    case .toolCall: "toolCall"
    case .notice: "notice"
    case .visualReply: "visualReply"
    }
  }
}

/// A row of a page as it is first read: an item other than a tool call
/// whole, a tool call only what decides whether it comes and where it shows.
struct TranscriptRow {
  struct Call {
    var start: ToolCallStart?
    var isPlan: Bool
    /// It draws a row when its turn is open.
    var draws: Bool
  }

  var id: String
  var sequence: Int
  var createdAt: Date
  var kind: String
  var item: SessionItem?
  var call: Call?
  var turnEnds: Bool
  var size: Int
  /// A thought's whole size, which it travels with when it comes.
  var thoughtSize: Int

  init(_ row: Row) throws {
    id = row.text("id") ?? ""
    sequence = Int(row.integer("sequence") ?? 0)
    createdAt = row.date("created_at")
    kind = row.text("kind") ?? ""
    if kind == "toolCall" {
      let callKind = row.text("call_kind")
      let start = row.integer("start_after").flatMap { after in
        row.integer("start_order").map { ToolCallStart(after: Int(after), order: Int($0)) }
      }
      let draws = callKind == "thinking" ? row.bool("thought_draws") : callKind != "visualReply" || row.bool("failed")
      call = Call(start: start, isPlan: callKind == "plan", draws: draws)
      item = nil
      turnEnds = false
      size = 64
      thoughtSize = Int(row.integer("thought_size") ?? 0)
    } else {
      let item = try Library.item(row)
      self.item = item
      call = nil
      if case .notice(let notice) = item.content { turnEnds = notice.kind == .turnEnded } else { turnEnds = false }
      size = (row.text("body")?.utf8.count ?? 0) + 64
      thoughtSize = 0
    }
  }
}
