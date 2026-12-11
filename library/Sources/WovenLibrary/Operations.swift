import Foundation
import WovenProtocol

// Typed reads and writes for machines, sessions, session items, folders and
// settings. Other areas get theirs when they are built.

extension Library {
  // MARK: Machines

  public func machines() async throws -> [Machine] {
    try await read { db in
      try db.query("SELECT id, name, platform FROM machines WHERE deleted = 0 ORDER BY name, id")
        .map { try Self.named(Self.machine($0), db) }
    }
  }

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
  /// folders, schedules, databases and sealed secrets, and unsets the name
  /// it appears as, in every library.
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
  public func createSession(id: String = UUID().uuidString.lowercased(), runtime: RuntimeKind, title: String,
                            folderID: String? = nil, directory: String = "", model: String? = nil,
                            thinking: String? = nil, permission: String? = nil,
                            tools: Set<ToolGroup>? = nil) async throws -> Session {
    let session = Session(id: id, machineID: machineID, runtime: runtime, title: title, folderID: folderID,
                          directory: directory, model: model, thinking: thinking, permission: permission,
                          archived: false, goal: nil, createdAt: Self.now(), tools: tools)
    let toolsValue: SQLValue = try tools.map {
      .text(String(decoding: try Wire.encoder.encode($0.map(\.rawValue).sorted()), as: UTF8.self))
    } ?? .null
    _ = try await write { writer in
      try writer.put("sessions", id: session.id, [
        "machine_id": .text(session.machineID), "runtime": .text(runtime.rawValue), "title": .text(title),
        "folder_id": folderID.map(SQLValue.text) ?? .null, "directory": .text(directory),
        "created_at": .integer(Self.millis(session.createdAt)),
        "model": model.map(SQLValue.text) ?? .null, "thinking": thinking.map(SQLValue.text) ?? .null,
        "permission": permission.map(SQLValue.text) ?? .null, "tools": toolsValue,
      ])
    }
    return session
  }

  /// Records the model, thinking level and permission mode a session runs
  /// with now. Nil leaves one as it is; `clearingThinking` removes a level
  /// that no longer goes with the model.
  public func setSessionChoices(_ id: String, model: String?, thinking: String?, permission: String?,
                                clearingThinking: Bool = false) async throws {
    var values: [String: SQLValue] = [:]
    if let model { values["model"] = .text(model) }
    if let thinking { values["thinking"] = .text(thinking) } else if clearingThinking { values["thinking"] = .null }
    if let permission { values["permission"] = .text(permission) }
    let changes = values
    try await write { writer in
      guard let row = try writer.row("sessions", id), !row.bool("deleted") else { throw LibraryError(.notFound, "No session \(id).") }
      let unchanged = changes.allSatisfy { row[$0.key] == $0.value }
      if !unchanged { try writer.put("sessions", id: id, changes) }
    }
  }

  public func session(_ id: String) async throws -> Session? {
    try await read { db in
      try db.query(Self.sessionSelect + " WHERE s.id = ? AND s.deleted = 0", [.text(id)]).first.map(Self.session)
    }
  }

  /// Sessions, most recently active first (`Session.lastActivityAt`). With
  /// `ids`, only those, archived or not.
  public func sessions(machineID: String? = nil, includeArchived: Bool = false, ids: [String]? = nil) async throws -> [Session] {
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
      return try db.query(sql + " ORDER BY active_at DESC, s.id", values).map(Self.session)
    }
  }

  /// Leaves out a turn's end, which says nothing a list or a reader sees.
  static let shownItem = "NOT (kind = 'notice' AND json_extract(body, '$.notice.kind') = 'turnEnded')"

  /// A session row with what lists show of its transcript, in one query:
  /// when a message was last sent to it or a turn of it last ended or was
  /// cut short (`Session.lastActivityAt`), its newest shown item and its
  /// newest message. A bot chat, whose turns save no end, is active at its
  /// newest shown item.
  private static let sessionSelect = """
    SELECT s.*, CASE WHEN s.runtime = '\(RuntimeKind.bots.rawValue)' THEN COALESCE(last.created_at, s.created_at)
      ELSE COALESCE((
        SELECT created_at FROM session_items WHERE session_id = s.id AND deleted = 0 AND (kind = 'userMessage'
          OR (kind = 'notice' AND json_extract(body, '$.notice.kind') IN ('turnEnded', 'interrupted')))
          ORDER BY sequence DESC LIMIT 1), s.created_at) END AS active_at,
      COALESCE(last.created_at, s.created_at) AS shown_at, last.kind AS last_kind,
      substr(json_extract(message.body, '$.text'), 1, 400) AS preview_text
    FROM sessions s
    LEFT JOIN session_items last ON last.id = (
      SELECT id FROM session_items WHERE session_id = s.id AND deleted = 0 AND \(shownItem)
        ORDER BY sequence DESC LIMIT 1)
    LEFT JOIN session_items message ON message.id = (
      SELECT id FROM session_items WHERE session_id = s.id AND deleted = 0
        AND kind IN ('userMessage', 'assistantMessage') ORDER BY sequence DESC LIMIT 1)
    """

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
    if let title { values["title"] = .text(title) }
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
      if pinned == true, !row.bool("pinned"), pinOrder == nil { changes["pinned"] = .integer(Self.newPinOrder()) }
      if settled == true || inboxPinned == false {
        changes["inbox_pinned"] = .integer(0)
      } else if inboxPinned == true {
        changes["settled_at"] = .integer(0)
        if !row.bool("inbox_pinned") { changes["inbox_pinned"] = .integer(Self.newPinOrder()) }
      } else if let inboxPinOrder, inboxPinOrder > 0, row.bool("inbox_pinned") {
        changes["inbox_pinned"] = .integer(inboxPinOrder)
      }
      if read != nil || settled != nil {
        // Up to the newest item, by the owner's clock that stamped it.
        let newest = try writer.db.query(
          "SELECT MAX(created_at) AS newest FROM session_items WHERE session_id = ? AND deleted = 0 AND \(Self.shownItem)",
          [.text(id)]).first?.integer("newest") ?? 0
        if let read { changes["read_at"] = .integer(read ? newest : 0) }
        // A session with nothing in it yet is settled as of its creation.
        if let settled {
          changes["settled_at"] = .integer(settled ? max(newest, row.integer("created_at") ?? 0, 1) : 0)
        }
      }
      changes = changes.filter { row[$0.key] != $0.value }
      if changes["archived"] == .integer(1) { changes["archived_at"] = .integer(Self.millis(Self.now())) }
      if !changes.isEmpty { try writer.put("sessions", id: id, changes) }
    }
    guard let session = try await session(id) else { throw LibraryError(.notFound, "No session \(id).") }
    return session
  }

  /// Deletes a session and its transcript, in every library.
  public func deleteSession(_ id: String) async throws {
    try await delete("sessions", id: id)
  }

  /// Deletes a session in every library only while nothing was said in it,
  /// in the same write as the check; whether it did.
  public func deleteSessionIfEmpty(_ id: String) async throws -> Bool {
    try await write { writer in
      guard try writer.db.query("SELECT id FROM session_items WHERE session_id = ? AND deleted = 0 LIMIT 1",
                                [.text(id)]).isEmpty else { return false }
      try writer.delete("sessions", id: id)
      return true
    }
  }

  // MARK: Session items

  /// Saves a finished item of a session this machine owns, as the next in
  /// its sequence. Only the owning machine writes a session's items.
  /// `endingTurn` also clears the session's running turn in the same write,
  /// so a turn's saved end and its flag are never apart.
  public func appendItem(sessionID: String, id: String = UUID().uuidString.lowercased(),
                         content: ItemContent, author: ItemAuthor? = nil, createdAt: Date = Date(),
                         endingTurn: Bool = false) async throws -> SessionItem {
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
      if endingTurn {
        try writer.db.run("UPDATE native_sessions SET turn_running = 0, updated_at = ? WHERE session_id = ?",
                          [.integer(Writer.now()), .text(sessionID)])
      }
      return SessionItem(id: id, sessionID: sessionID, sequence: sequence, createdAt: createdAt, content: content,
                         author: author)
    }
  }

  /// Writes one session item after the session's last: the one way a
  /// session's items and a bot's are saved. Returns its sequence.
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
  /// its id) or the bot (by its id) it names.
  public func hasItem(in sessionID: String, from author: ItemAuthor) async throws -> Bool {
    let (path, id) = author.sessionID.map { ("$.sessionID", $0) } ?? ("$.botID", author.botID ?? "")
    return try await read { db in
      try !db.query("""
        SELECT 1 FROM session_items WHERE session_id = ? AND deleted = 0 AND author IS NOT NULL
        AND json_extract(author, '\(path)') = ? LIMIT 1
        """, [.text(sessionID), .text(id)]).isEmpty
    }
  }

  /// The latest message from each bot, including messages from the Forum so
  /// they supersede any earlier chat destination. Read when opening the session host.
  public func botReplyConversations(in sessionID: String) async throws -> [String: BotConversation] {
    try await read { db in
      let rows = try db.query("""
        SELECT author, MAX(sequence) FROM session_items
        WHERE session_id = ? AND deleted = 0 AND kind = 'userMessage'
          AND json_extract(author, '$.botID') IS NOT NULL
        GROUP BY json_extract(author, '$.botID')
        """, [.text(sessionID)])
      var conversations: [String: BotConversation] = [:]
      for row in rows {
        guard let author = row.text("author") else { continue }
        let from = try Wire.decoder.decode(ItemAuthor.self, from: Data(author.utf8))
        if let botID = from.botID { conversations[botID] = from.botConversation }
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
      guard let newest = rows.first else {
        return SessionPage(start: 1, end: beforeSequence == .max ? 0 : beforeSequence - 1)
      }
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
      return SessionPage(items: items, work: work, start: oldest.sequence,
                         end: beforeSequence == .max ? newest.sequence : beforeSequence - 1)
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

  private static func setting(_ key: String, _ db: Connection) throws -> Setting? {
    try db.query("SELECT id, value FROM settings WHERE id = ? AND deleted = 0 AND value != 'null'", [.text(key)]).first
      .map(Self.setting)
  }

  /// Sets a setting everywhere; setting `null` unsets it.
  @discardableResult
  public func setSetting(_ key: String, to value: JSONValue) async throws -> Setting {
    if value == .null {
      try await delete("settings", id: key)
      return Setting(key: key, value: .null)
    }
    let text = String(decoding: try Wire.encoder.encode(value), as: UTF8.self)
    try await put("settings", id: key, ["value": .text(text)])
    return Setting(key: key, value: value)
  }

  // MARK: Native sessions (this machine only)

  public struct NativeSession: Sendable, Equatable {
    /// Empty while the chat waits for a new native session after its last
    /// one was lost.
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
  }

  public func nativeSession(for sessionID: String) async throws -> NativeSession? {
    try await read { db in
      try db.query("SELECT handle, gone, continued, moved FROM native_sessions WHERE session_id = ?", [.text(sessionID)]).first.map {
        NativeSession(handle: $0.text("handle") ?? "", gone: $0.bool("gone"), continued: $0.bool("continued"),
                      moved: ($0.text("moved") ?? "").isEmpty ? nil : $0.text("moved"))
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
  /// again under the session they now belong to.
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

  /// Marks that a turn of this session is running, or no longer is.
  public func setTurnRunning(_ sessionID: String, _ running: Bool) async throws {
    try await write { writer in
      try writer.db.run("UPDATE native_sessions SET turn_running = ?, updated_at = ? WHERE session_id = ?",
                        [.integer(running ? 1 : 0), .integer(Writer.now()), .text(sessionID)])
    }
  }

  /// Sessions whose turn was still running when the server last stopped.
  public func sessionsStoppedMidTurn() async throws -> [String] {
    try await read { db in
      try db.query("SELECT session_id FROM native_sessions WHERE turn_running = 1").compactMap { $0.text("session_id") }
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
  /// under it, and the next one the runtime opens is new and is told where
  /// the conversation so far is saved (`NativeSession.continued`).
  public func continueNativeSession(_ sessionID: String) async throws {
    try await write { writer in
      guard let row = try writer.db.query("SELECT runtime, handle FROM native_sessions WHERE session_id = ?",
                                          [.text(sessionID)]).first else { return }
      let handle = row.text("handle") ?? ""
      if !handle.isEmpty { try Self.keepEarlierNativeSession(sessionID, runtime: row.text("runtime") ?? "", handle: handle, writer) }
      try writer.db.run("UPDATE native_sessions SET handle = '', gone = 0, continued = 1, moved = '', updated_at = ? WHERE session_id = ?",
                        [.integer(Writer.now()), .text(sessionID)])
    }
  }

  /// This machine takes a session into one of its folders, or none, to work
  /// in `directory`, and owns it from this write on. Its runtime here opens
  /// a new native session for it; when something was said in it, that one
  /// is told where the conversation so far is saved, and that the chat
  /// moved, with `note`, what it is told of the move (`NativeSession.continued`,
  /// `moved`). A native session it had here before is kept among its earlier ones.
  public func moveSession(_ id: String, folderID: String?, directory: String, note: String) async throws -> Session {
    let machineID = machineID
    try await write { writer in
      guard let row = try writer.row("sessions", id), !row.bool("deleted") else {
        throw LibraryError(.notFound, "No session \(id).")
      }
      let changes: [String: SQLValue] = [
        "machine_id": .text(machineID), "folder_id": folderID.map(SQLValue.text) ?? .null, "directory": .text(directory),
      ].filter { row[$0.key] != $0.value }
      if !changes.isEmpty { try writer.put("sessions", id: id, changes) }
      let said = try !writer.db.query("SELECT id FROM session_items WHERE session_id = ? AND deleted = 0 LIMIT 1",
                                      [.text(id)]).isEmpty ? 1 : 0
      if let native = try writer.db.query("SELECT runtime, handle FROM native_sessions WHERE session_id = ?", [.text(id)]).first,
         let handle = native.text("handle"), !handle.isEmpty {
        try Self.keepEarlierNativeSession(id, runtime: native.text("runtime") ?? "", handle: handle, writer)
      }
      try writer.db.run("""
        INSERT INTO native_sessions (session_id, runtime, handle, gone, continued, moved, turn_running, updated_at)
          VALUES (?, ?, '', 0, ?, ?, 0, ?)
        ON CONFLICT(session_id) DO UPDATE SET handle = '', gone = 0, continued = excluded.continued,
          moved = excluded.moved, turn_running = 0, updated_at = excluded.updated_at
        """, [.text(id), .text(row.text("runtime") ?? ""), .integer(Int64(said)), .text(said == 1 ? note : ""),
              .integer(Writer.now())])
    }
    guard let session = try await session(id) else { throw LibraryError(.notFound, "No session \(id).") }
    return session
  }

  /// The machine a session moved to has taken it: this library says so at
  /// once, so this machine stops serving it and sends callers there, and
  /// hands that machine the session's timers and wake-ups, which fire where
  /// it runs. Its native session here stays recorded, so its usage stays
  /// filed under it.
  public func sessionMoved(_ moved: Session) async throws {
    let machineID = machineID
    try await write { writer in
      guard let row = try writer.row("sessions", moved.id), !row.bool("deleted") else { return }
      let schedules = try writer.db.query("""
        SELECT id FROM schedules WHERE deleted = 0 AND machine_id = ? AND session_id = ? AND kind IN ('timer', 'wakeUp')
        """, [.text(machineID), .text(moved.id)])
      for schedule in schedules {
        guard let id = schedule.text("id") else { continue }
        _ = try writer.put("schedules", id: id, ["machine_id": .text(moved.machineID)])
      }
      let changes: [String: SQLValue] = [
        "machine_id": .text(moved.machineID), "folder_id": moved.folderID.map(SQLValue.text) ?? .null,
        "directory": .text(moved.directory),
      ].filter { row[$0.key] != $0.value }
      if !changes.isEmpty { try writer.put("sessions", id: moved.id, changes) }
      try writer.db.run("UPDATE native_sessions SET turn_running = 0, updated_at = ? WHERE session_id = ?",
                        [.integer(Writer.now()), .text(moved.id)])
    }
  }

  /// Keeps a native session the session had before among its earlier ones, once.
  private static func keepEarlierNativeSession(_ sessionID: String, runtime: String, handle: String, _ writer: Writer) throws {
    guard try writer.db.query("SELECT 1 AS kept FROM earlier_native_sessions WHERE runtime = ? AND handle = ? AND session_id = ?",
                              [.text(runtime), .text(handle), .text(sessionID)]).isEmpty else { return }
    try writer.db.run("INSERT INTO earlier_native_sessions (session_id, runtime, handle) VALUES (?, ?, ?)",
                      [.text(sessionID), .text(runtime), .text(handle)])
  }

  /// The new native session of a continued chat has been told where the
  /// conversation so far is saved.
  public func pointedToSavedConversation(_ sessionID: String) async throws {
    try await write { writer in
      try writer.db.run("UPDATE native_sessions SET continued = 0, moved = '', updated_at = ? WHERE session_id = ?",
                        [.integer(Writer.now()), .text(sessionID)])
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
    let settledAt = row.integer("settled_at") ?? 0
    return Session(id: row.text("id") ?? "", machineID: row.text("machine_id") ?? "",
                   runtime: RuntimeKind(rawValue: row.text("runtime") ?? ""), title: row.text("title") ?? "",
                   folderID: row.text("folder_id"), directory: row.text("directory") ?? "", model: row.text("model"),
                   thinking: row.text("thinking"), permission: row.text("permission"), archived: row.bool("archived"),
                   pinOrder: row.integer("pinned") ?? 0, goal: row.text("goal"), createdAt: row.date("created_at"),
                   lastActivityAt: row.date("active_at"), preview: row.text("preview_text").flatMap(Self.preview),
                   unread: unread, settled: settledAt > 0 && shownAt <= settledAt,
                   inboxPinOrder: row.integer("inbox_pinned") ?? 0,
                   tools: row.text("tools").flatMap(Self.toolGroups),
                   archivedAt: row.bool("archived") ? row.date("archived_at") : nil)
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
