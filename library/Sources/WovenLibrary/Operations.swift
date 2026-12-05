import Foundation
import WovenProtocol

// Typed reads and writes for machines, sessions, session items, folders and
// settings. Other areas get theirs when they are built.

extension Library {
  // MARK: Machines

  public func machines() async throws -> [Machine] {
    try await read { db in
      try db.query("SELECT id, name, platform FROM machines WHERE deleted = 0 ORDER BY name, id").map(Self.machine)
    }
  }

  public func machine(_ id: String) async throws -> Machine? {
    try await read { db in
      try db.query("SELECT id, name, platform FROM machines WHERE id = ? AND deleted = 0", [.text(id)]).first.map(Self.machine)
    }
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
  /// folders, schedules, databases and sealed secrets, and unsets its
  /// workspace name, in every library.
  public func removeMachine(_ id: String) async throws {
    guard id != machineID else { throw LibraryError(.invalid, "A machine cannot remove itself.") }
    try await write { writer in
      try writer.delete("machines", id: id)
      // Written even when no name has arrived here, so a name given before the removal loses to it.
      _ = try writer.put("settings", id: workspaceNameSetting(id), ["value": .text("null")])
    }
  }

  // MARK: Sessions

  /// A new session on this machine. `directory` is where its runtime works.
  /// Creates a session with the model, thinking level and permission mode
  /// it starts with, in one write, so no reader sees it without them.
  public func createSession(id: String = UUID().uuidString.lowercased(), runtime: RuntimeKind, title: String,
                            folderID: String? = nil, directory: String = "", model: String? = nil,
                            thinking: String? = nil, permission: String? = nil) async throws -> Session {
    let session = Session(id: id, machineID: machineID, runtime: runtime, title: title, folderID: folderID,
                          directory: directory, model: model, thinking: thinking, permission: permission,
                          archived: false, goal: nil, createdAt: Self.now())
    _ = try await write { writer in
      try writer.put("sessions", id: session.id, [
        "machine_id": .text(session.machineID), "runtime": .text(runtime.rawValue), "title": .text(title),
        "folder_id": folderID.map(SQLValue.text) ?? .null, "directory": .text(directory),
        "created_at": .integer(Self.millis(session.createdAt)),
        "model": model.map(SQLValue.text) ?? .null, "thinking": thinking.map(SQLValue.text) ?? .null,
        "permission": permission.map(SQLValue.text) ?? .null,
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

  /// Sessions, most recently active first (`Session.lastActivityAt`).
  public func sessions(machineID: String? = nil, includeArchived: Bool = false) async throws -> [Session] {
    try await read { db in
      var sql = Self.sessionSelect + " WHERE s.deleted = 0"
      var values: [SQLValue] = []
      if let machineID {
        sql += " AND s.machine_id = ?"
        values.append(.text(machineID))
      }
      if !includeArchived { sql += " AND s.archived = 0" }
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
  public func updateSession(_ id: String, title: String? = nil, archived: Bool? = nil, pinned: Bool? = nil,
                            read: Bool? = nil, folderID: String?? = nil, goal: String?? = nil,
                            tools: Set<ToolGroup>? = nil) async throws -> Session {
    var values: [String: SQLValue] = [:]
    if let tools {
      values["tools"] = .text(String(decoding: try Wire.encoder.encode(tools.map(\.rawValue).sorted()), as: UTF8.self))
    }
    if let title { values["title"] = .text(title) }
    if let archived { values["archived"] = .integer(archived ? 1 : 0) }
    if let pinned { values["pinned"] = .integer(pinned ? 1 : 0) }
    if let folderID { values["folder_id"] = folderID.map(SQLValue.text) ?? .null }
    if let goal { values["goal"] = goal.map(SQLValue.text) ?? .null }
    let fixed = values
    try await write { writer in
      guard let row = try writer.row("sessions", id), !row.bool("deleted") else {
        throw LibraryError(.notFound, "No session \(id).")
      }
      var changes = fixed
      if let read {
        // Read up to the newest item, by the owner's clock that stamped it.
        let newest = try writer.db.query(
          "SELECT MAX(created_at) AS newest FROM session_items WHERE session_id = ? AND deleted = 0 AND \(Self.shownItem)",
          [.text(id)]).first?.integer("newest") ?? 0
        changes["read_at"] = .integer(read ? newest : 0)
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

  /// A page of a session's items sized by what a reader sees: the newest
  /// `messages` items before `beforeSequence` other than tool calls and
  /// turn ends (a chat's messages, notices and visual replies), and every
  /// item from the start of the oldest one's turn on, so the tool calls
  /// between them too, each abridged. A turn starts at the person's
  /// message, or after the turn before it ended. With fewer such items, the
  /// page reaches back to the session's first item. It ends once its size
  /// reaches `byteBudget` (with at least one item), so it always fits in
  /// one message, and only what it holds is read into memory.
  public func page(sessionID: String, beforeSequence: Int = .max, messages: Int,
                   byteBudget: Int = 8 << 20) async throws -> [SessionItem] {
    // One read, so the page is of one moment of the library.
    try await read { db in
      let session = SQLValue.text(sessionID)
      let before = SQLValue.integer(Int64(beforeSequence))
      let counted = try db.query("""
        SELECT sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence < ?
        AND kind != 'toolCall' AND \(Self.shownItem) ORDER BY sequence DESC LIMIT 1 OFFSET ?
        """, [session, before, .integer(Int64(max(1, messages) - 1))]).first?.integer("sequence")
      var start: Int64 = 0
      if let counted {
        let message = try db.query("""
          SELECT sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence <= ?
          AND kind = 'userMessage' ORDER BY sequence DESC LIMIT 1
          """, [session, .integer(counted)]).first?.integer("sequence") ?? 0
        let ended = try db.query("""
          SELECT sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence < ?
          AND kind = 'notice' AND json_extract(body, '$.notice.kind') = 'turnEnded' ORDER BY sequence DESC LIMIT 1
          """, [session, .integer(counted)]).first?.integer("sequence").map { $0 + 1 } ?? 0
        start = max(message, ended)
      }
      return try Self.rows(db, """
        SELECT id, session_id, sequence, created_at, author, \(Self.abridgedBody) AS body FROM session_items
        WHERE session_id = ? AND deleted = 0 AND sequence >= ? AND sequence < ? ORDER BY sequence DESC
        """, [session, .integer(start), before], byteBudget: byteBudget).reversed().map(Self.item)
    }
  }

  /// A tool call's body without its input, output and script calls, marked
  /// abridged (`ToolCall.abridged`). A thought, and every other item, stays
  /// whole; a task handed to a subagent that its runtime reports as
  /// thinking (Claude Code's, a `think` call given a `prompt` and a
  /// `description`) is a call like any other. Worked out by SQLite, so the
  /// text left out never reaches the decoder.
  static let abridgedBody = """
    CASE WHEN kind = 'toolCall' AND (json_extract(body, '$.call.kind') IS NOT 'thinking'
      OR json_extract(body, '$.call.name') = 'think' AND CASE WHEN json_valid(json_extract(body, '$.call.input'))
        THEN json_type(json_extract(body, '$.call.input'), '$.prompt') = 'text'
          AND json_type(json_extract(body, '$.call.input'), '$.description') = 'text'
        ELSE 0 END)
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

  // MARK: Folders

  /// A new folder on this machine, after its other folders. `managed` says
  /// the server made `path` for it.
  public func createFolder(name: String, path: String, managed: Bool = false) async throws -> Folder {
    let machineID = machineID
    return try await write { writer in
      let last = try writer.db.query("SELECT MAX(position) AS last FROM folders WHERE machine_id = ? AND deleted = 0",
                                     [.text(machineID)]).first?.integer("last")
      let folder = Folder(id: UUID().uuidString.lowercased(), machineID: machineID, name: name, path: path,
                          position: last.map { Int($0) + 1 } ?? 0, managed: managed, createdAt: Self.now())
      try writer.put("folders", id: folder.id, [
        "machine_id": .text(machineID), "name": .text(name), "path": .text(path),
        "position": .integer(Int64(folder.position)), "managed": .integer(managed ? 1 : 0),
        "created_at": .integer(Self.millis(folder.createdAt)),
      ])
      return folder
    }
  }

  public func folder(_ id: String) async throws -> Folder? {
    try await read { db in
      try db.query("SELECT * FROM folders WHERE id = ? AND deleted = 0", [.text(id)]).first.map(Self.folder)
    }
  }

  /// Folders in sidebar order.
  public func folders(machineID: String? = nil) async throws -> [Folder] {
    try await read { db in
      if let machineID {
        return try db.query("SELECT * FROM folders WHERE deleted = 0 AND machine_id = ? ORDER BY position, name, id",
                            [.text(machineID)]).map(Self.folder)
      }
      return try db.query("SELECT * FROM folders WHERE deleted = 0 ORDER BY position, name, id").map(Self.folder)
    }
  }

  /// Changes a folder's name, pinned flag, position or other directories;
  /// nil leaves a field.
  public func updateFolder(_ id: String, name: String? = nil, pinned: Bool? = nil, position: Int? = nil,
                           references: [String]? = nil) async throws -> Folder {
    var values: [String: SQLValue] = [:]
    if let references {
      values["other_directories"] = .text(String(decoding: try Wire.encoder.encode(Array(Set(references)).sorted()), as: UTF8.self))
    }
    if let name { values["name"] = .text(name) }
    if let pinned { values["pinned"] = .integer(pinned ? 1 : 0) }
    if let position { values["position"] = .integer(Int64(position)) }
    let requested = values
    try await write { writer in
      guard let row = try writer.row("folders", id), !row.bool("deleted") else { throw LibraryError(.notFound, "No folder \(id).") }
      let changes = requested.filter { row[$0.key] != $0.value }
      if !changes.isEmpty { try writer.put("folders", id: id, changes) }
    }
    guard let folder = try await folder(id) else { throw LibraryError(.notFound, "No folder \(id).") }
    return folder
  }

  public func deleteFolder(_ id: String) async throws {
    try await delete("folders", id: id)
  }

  // MARK: Settings

  public func settings() async throws -> [Setting] {
    try await read { db in
      try db.query("SELECT id, value FROM settings WHERE deleted = 0 AND value != 'null' ORDER BY id").map(Self.setting)
    }
  }

  public func setting(_ key: String) async throws -> Setting? {
    try await read { db in
      try db.query("SELECT id, value FROM settings WHERE id = ? AND deleted = 0 AND value != 'null'", [.text(key)]).first
        .map(Self.setting)
    }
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
    /// It continued because the chat moved to another folder or machine.
    public var moved: Bool = false
  }

  public func nativeSession(for sessionID: String) async throws -> NativeSession? {
    try await read { db in
      try db.query("SELECT handle, gone, continued, moved FROM native_sessions WHERE session_id = ?", [.text(sessionID)]).first.map {
        NativeSession(handle: $0.text("handle") ?? "", gone: $0.bool("gone"), continued: $0.bool("continued"),
                      moved: $0.bool("moved"))
      }
    }
  }

  /// The session a runtime's native session serves, by the runtime's handle.
  public func session(runtime: RuntimeKind, nativeHandle: String) async throws -> String? {
    try await read { db in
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
      if let before, before.text("handle")?.isEmpty == false {
        try Self.publishSession(runtime: RuntimeKind(rawValue: before.text("runtime") ?? ""),
                                nativeSession: before.text("handle") ?? "", writer)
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
      guard try Self.keepEarlierNativeSession(sessionID, writer) else { return }
      try writer.db.run("""
        UPDATE native_sessions SET handle = '', gone = 0, continued = 1, moved = 0, updated_at = ? WHERE session_id = ?
        """, [.integer(Writer.now()), .text(sessionID)])
    }
  }

  /// Keeps the session's native session here among its earlier ones, so
  /// its usage stays filed under it; whether it has a row here at all.
  private static func keepEarlierNativeSession(_ sessionID: String, _ writer: Writer) throws -> Bool {
    guard let row = try writer.db.query("SELECT runtime, handle FROM native_sessions WHERE session_id = ?",
                                        [.text(sessionID)]).first else { return false }
    let runtime = row.text("runtime") ?? "", handle = row.text("handle") ?? ""
    let kept = try !writer.db.query("SELECT 1 AS kept FROM earlier_native_sessions WHERE runtime = ? AND handle = ? AND session_id = ?",
                                    [.text(runtime), .text(handle), .text(sessionID)]).isEmpty
    if !handle.isEmpty, !kept {
      try writer.db.run("INSERT INTO earlier_native_sessions (session_id, runtime, handle) VALUES (?, ?, ?)",
                        [.text(sessionID), .text(runtime), .text(handle)])
    }
    return true
  }

  /// This machine takes a session into one of its folders, or none, to work
  /// in `directory`, and owns it from this write on. Its runtime here opens
  /// a new native session for it; when something was said in it, that one
  /// is told where the conversation so far is saved, and that the chat
  /// moved (`NativeSession.continued`, `moved`). A native session it had
  /// here before is kept among its earlier ones.
  public func moveSession(_ id: String, folderID: String?, directory: String) async throws -> Session {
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
      _ = try Self.keepEarlierNativeSession(id, writer)
      try writer.db.run("""
        INSERT INTO native_sessions (session_id, runtime, handle, gone, continued, moved, turn_running, updated_at)
          VALUES (?, ?, '', 0, ?, ?, 0, ?)
        ON CONFLICT(session_id) DO UPDATE SET handle = '', gone = 0, continued = excluded.continued,
          moved = excluded.moved, turn_running = 0, updated_at = excluded.updated_at
        """, [.text(id), .text(row.text("runtime") ?? ""), .integer(Int64(said)), .integer(Int64(said)),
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

  /// The new native session of a continued chat has been told where the
  /// conversation so far is saved.
  public func pointedToSavedConversation(_ sessionID: String) async throws {
    try await write { writer in
      try writer.db.run("UPDATE native_sessions SET continued = 0, moved = 0, updated_at = ? WHERE session_id = ?",
                        [.integer(Writer.now()), .text(sessionID)])
    }
  }

  // MARK: Mapping

  static func now() -> Date { Date(timeIntervalSince1970: Double(Writer.now()) / 1000) }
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
    return Session(id: row.text("id") ?? "", machineID: row.text("machine_id") ?? "",
                   runtime: RuntimeKind(rawValue: row.text("runtime") ?? ""), title: row.text("title") ?? "",
                   folderID: row.text("folder_id"), directory: row.text("directory") ?? "", model: row.text("model"),
                   thinking: row.text("thinking"), permission: row.text("permission"), archived: row.bool("archived"),
                   pinned: row.bool("pinned"), goal: row.text("goal"), createdAt: row.date("created_at"),
                   lastActivityAt: row.date("active_at"), preview: row.text("preview_text").flatMap(Self.preview),
                   unread: unread, tools: row.text("tools").flatMap(Self.toolGroups),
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

  private static func folder(_ row: Row) -> Folder {
    Folder(id: row.text("id") ?? "", machineID: row.text("machine_id") ?? "", name: row.text("name") ?? "",
           path: row.text("path") ?? "", pinned: row.bool("pinned"), position: Int(row.integer("position") ?? 0),
           managed: row.bool("managed"),
           references: (try? Wire.decoder.decode([String].self, from: Data((row.text("other_directories") ?? "[]").utf8))) ?? [],
           createdAt: row.date("created_at"))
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
