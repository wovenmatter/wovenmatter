import Foundation
import WovenProtocol

// Typed reads and writes for scheduler entries (`schedules`, synced), a task's latest
// run (`schedule_runs`, synced) and what this machine has worked out about firing
// (`schedule_state`, local). A timer or wake-up belongs to its session's machine, and
// only that machine writes it; a channel's belongs to its channel, whose machine fires it,
// and any machine writes it. A task belongs to its project: any machine writes it,
// and the one that runs an occurrence records it in `schedule_runs`.

/// A task's latest run, as the machine that ran it recorded it.
public struct ScheduleRun: Sendable, Hashable {
  /// The occurrence, by its scheduled time, and when it ran.
  public var dueAt: Date
  public var ranAt: Date
  public var machineID: String
  public var sessionID: String?
  public var error: String?
}

extension Library {
  /// Every entry: tasks with their latest run, and this machine's timers and wake-ups
  /// with their state.
  public func schedules() async throws -> [ScheduleEntry] {
    let machineID = machineID
    return try await read { db in
      let rows = try db.query(Self.scheduleQuery("s.deleted = 0") + " ORDER BY s.starts_at, s.id")
      let map = try ProjectMap(db), places = try ChannelPlaces(for: rows, db)
      return try rows.compactMap { try Self.schedule($0, here: machineID, map, places) }
    }
  }

  public func schedule(_ id: String) async throws -> ScheduleEntry? {
    try await schedules().first { $0.id == id }
  }

  /// Creates or replaces an entry: any task or channel's timer, or a timer or wake-up of this machine.
  /// `by` is the session that wrote it, or nil for the person.
  @discardableResult
  public func saveSchedule(id: String?, _ draft: ScheduleDraft, by sessionID: String? = nil) async throws -> ScheduleEntry {
    let machineID = machineID
    guard draft.kind == .task || draft.isOfChannel || draft.machineID == machineID else {
      throw LibraryError(.notOwner(machineID: draft.machineID), "Another machine runs this entry.")
    }
    let id = id ?? UUID().uuidString.lowercased()
    let fields = try Self.values(draft)
    try await write { writer in
      var values = fields
      if let row = try writer.row("schedules", id), !row.bool("deleted") {
        try Self.checkOwner(row, machineID)
        guard row.text("kind") == draft.kind.rawValue else { throw LibraryError(.invalid, "An entry keeps its kind.") }
        // A task read through a join keeps the project it names, so a removal of the
        // target made apart from the join still leaves it with that project.
        let map = try ProjectMap(writer.db)
        if let stored = row.text("project_id"), let given = draft.projectID, stored != given,
           let live = map.live(stored), live == map.live(given) {
          values["project_id"] = .text(stored)
        }
        values["edited_by"] = sessionID.map(SQLValue.text) ?? .null
        values["edited_at"] = .integer(Writer.now())
      } else {
        values["created_by"] = sessionID.map(SQLValue.text) ?? .null
        values["created_at"] = .integer(Writer.now())
      }
      try writer.put("schedules", id: id, values)
    }
    guard let entry = try await schedule(id) else { throw LibraryError(.notFound, "No entry \(id).") }
    return entry
  }

  /// Leaves one occurrence of a series out.
  public func excludeOccurrence(_ id: String, _ index: Int) async throws {
    let machineID = machineID
    try await write { writer in
      guard let row = try writer.row("schedules", id), !row.bool("deleted") else { return }
      try Self.checkOwner(row, machineID)
      var excluded = (try? Wire.decoder.decode([Int].self, from: Data((row.text("excluded") ?? "[]").utf8))) ?? []
      guard !excluded.contains(index) else { return }
      excluded = (excluded + [index]).sorted()
      try writer.put("schedules", id: id, ["excluded": try Self.json(excluded), "edited_at": .integer(Writer.now())])
    }
  }

  /// Deletes an entry, with its runs and state: any task or channel's timer, or a timer or wake-up of this machine.
  /// With `stamp`, only as it was then: one changed since is left as it is.
  public func deleteSchedule(_ id: String, stamp: String? = nil) async throws {
    let machineID = machineID
    try await write { writer in
      if let row = try writer.row("schedules", id), !row.bool("deleted") {
        if let stamp, row.text("stamp") != stamp { return }
        try Self.checkOwner(row, machineID)
        try writer.delete("schedules", id: id)
      }
      try writer.db.run("DELETE FROM schedule_state WHERE schedule_id = ?", [.text(id)])
    }
  }

  // MARK: Firing

  /// An entry this machine may fire, with the stamp of the row it was read from.
  public struct RunnableSchedule: Sendable {
    public var entry: ScheduleEntry
    public var stamp: String
    /// The stamp `state.nextFireAt` was worked out from; nil before the first time.
    public var stateStamp: String?
    /// When this machine last fired it, however late.
    public var firedAt: Date?
    /// The latest occurrence of a task another machine claimed from this one.
    public var yieldedAt: Date?
    /// The session this machine's runs of the entry went to last.
    public var sessionID: String?
    /// A task's latest run, on whichever machine.
    public var run: ScheduleRun?
  }

  /// Every task, and the timers and wake-ups of this machine and of the channels whose chats it has
  /// saved, but `held`, those a move holds; forgets the state of any that are gone, but not of one still
  /// to arrive (`receive`). Which machine runs a task's occurrence is the scheduler's to decide.
  public func runnableSchedules(held: Set<String>) async throws -> [RunnableSchedule] {
    let machineID = machineID
    let condition = "s.deleted = 0 AND (s.kind = 'task' OR s.machine_id = ? OR (\(Self.ofChannel)))"
    try await write { writer in
      try writer.db.run("DELETE FROM schedule_state WHERE schedule_id IN (SELECT s.id FROM schedules s WHERE NOT (\(condition)))",
                        [.text(machineID)])
      // A task this machine fired before tasks' runs were recorded: recorded now, so no
      // other machine runs that occurrence again.
      for row in try writer.db.query("""
        SELECT st.schedule_id, st.last_fired_at, st.fired_at, st.session_id FROM schedule_state st
        JOIN schedules s ON s.id = st.schedule_id AND s.deleted = 0 AND s.kind = 'task' AND s.preferred_machine_id = ?
        WHERE st.last_fired_at IS NOT NULL AND NOT EXISTS (SELECT 1 FROM schedule_runs r WHERE r.id = st.schedule_id)
        """, [.text(machineID)]) {
        guard let id = row.text("schedule_id"), let due = row.integer("last_fired_at") else { continue }
        try writer.put("schedule_runs", id: id, [
          "schedule_id": .text(id), "due_at": .integer(due), "ran_at": .integer(row.integer("fired_at") ?? due),
          "machine_id": .text(machineID), "session_id": row.text("session_id").map(SQLValue.text) ?? .null,
        ])
      }
    }
    return try await read { db in
      let rows = try db.query(Self.scheduleQuery(condition), [.text(machineID)])
      let map = try ProjectMap(db), places = try ChannelPlaces(for: rows, db, firing: (machineID, held))
      return try rows.compactMap { row in
        guard let entry = try Self.schedule(row, here: machineID, map, places),
              entry.kind == .task || entry.machineID == machineID else { return nil }
        return RunnableSchedule(entry: entry, stamp: row.text("stamp") ?? "", stateStamp: row.text("st_stamp"),
                                firedAt: Self.date(row, "st_fired"), yieldedAt: Self.date(row, "st_yielded"),
                                sessionID: row.text("st_session"), run: Self.run(row))
      }
    }
  }

  // MARK: Channels' timers

  /// The channel chat a timer or wake-up prompts.
  public struct ChannelTimer: Sendable, Hashable {
    public var channelID: String
    public var conversationID: Int
    /// This chat of it is in the Trash.
    public var trashed: Bool
    /// The stamp of the entry's row, as read.
    public var stamp: String
  }

  /// The timers and wake-ups of the channels whose chats this machine has saved, by entry: those its
  /// runtime may run. One whose channel or thread is recorded as deleted is deleted. One of a channel in
  /// `held`, or of a chat not saved here, is left out, and left alone.
  public func channelTimers(held: Set<String>) async throws -> [String: ChannelTimer] {
    let firing = (machineID, held)
    let (timers, gone) = try await read { db in try Self.channelTimers(db, firing) }
    guard !gone.isEmpty else { return timers }
    return try await write { writer in
      let (timers, gone) = try Self.channelTimers(writer.db, firing)
      for id in gone { try writer.delete("schedules", id: id) }
      return timers
    }
  }

  private static func channelTimers(_ db: Connection, _ firing: (here: String, held: Set<String>)) throws
    -> (timers: [String: ChannelTimer], gone: [String]) {
    let rows = try db.query("SELECT id, stamp, session_id FROM schedules s WHERE s.deleted = 0 AND \(ofChannel)")
    let places = try ChannelPlaces(for: rows, db, firing: firing)
    var timers: [String: ChannelTimer] = [:], gone: [String] = []
    for row in rows {
      guard let id = row.text("id"), let chat = ChannelPlaces.chat(row.text("session_id")),
            let channel = places.channels[chat.channelID] else { continue }
      if channel.deleted {
        gone.append(id)
      } else if channel.machineID == nil {
        continue
      } else if let session = places.session(chat) {
        timers[id] = ChannelTimer(channelID: chat.channelID, conversationID: chat.conversationID,
                                  trashed: session.archived, stamp: row.text("stamp") ?? "")
      } else if let session = places.sessionID(chat),
                try !db.query("SELECT 1 FROM sessions WHERE id = ? AND deleted = 1", [.text(session)]).isEmpty {
        gone.append(id)
      }
    }
    return (timers, gone)
  }

  /// The latest deletions a move carries: any before these have long synced.
  static let carriedDeletions = 2000

  /// What the machine channel `channelID` moves to is told of its timers and wake-ups, with no more of
  /// their rows than `size` bytes, the latest first: those are the ones it may not have yet.
  public func channelTimersToMove(_ channelID: String, size: Int) async throws -> ChannelsCarriedTimers {
    try await read { db in
      let deleted = try db.query("SELECT * FROM schedules WHERE deleted = 1 ORDER BY stamp DESC LIMIT ?",
                                 [.integer(Int64(Self.carriedDeletions))])
      let own = try db.query("SELECT * FROM schedules s WHERE s.deleted = 0 AND \(Self.ofChannel) ORDER BY stamp DESC")
        .filter { ChannelPlaces.chat($0.text("session_id"))?.channelID == channelID }
      var room = size
      let rows = (deleted + own).map { SyncRow($0, table: "schedules") }.filter { row in
        guard let bytes = try? Wire.encoder.encode(row).count, bytes <= room else { return false }
        room -= bytes
        return true
      }
      var firedAt: [String: Int64] = [:]
      let states = try db.query("SELECT schedule_id, last_fired_at, fired_at FROM schedule_state")
      let ids = Set(own.compactMap { $0.text("id") })
      for state in states {
        guard let id = state.text("schedule_id"), ids.contains(id) else { continue }
        let fired = max(state.integer("last_fired_at") ?? 0, state.integer("fired_at") ?? 0)
        if fired > 0 { firedAt[id] = fired }
      }
      return ChannelsCarriedTimers(rows: rows, firedAt: firedAt)
    }
  }

  /// Takes in what the machine a channel leaves sent of its timers: rows as sync brings them, and when
  /// each last fired, after which this machine works out anew when it fires next. One that cannot be
  /// taken in does not stop the move.
  static func receive(_ timers: ChannelsCarriedTimers, _ writer: Writer) {
    for row in timers.rows where row.table == "schedules" { _ = try? writer.apply(row) }
    for (id, fired) in timers.firedAt {
      try? writer.db.run("""
        INSERT INTO schedule_state (schedule_id, fired_at) VALUES (?1, ?2)
        ON CONFLICT(schedule_id) DO UPDATE SET fired_at = MAX(COALESCE(fired_at, 0), excluded.fired_at), stamp = ''
        """, [.text(id), .integer(fired)])
    }
  }

  /// The timers and wake-ups of channels' chats, in `schedules s`.
  private static let ofChannel = "s.kind != 'task' AND s.session_id LIKE 'channel:%'"

  /// Sets when an entry next fires, worked out from the row with `stamp`.
  public func setNextFire(_ id: String, at next: Date?, stamp: String) async throws {
    try await write { writer in
      try writer.db.run("""
        INSERT INTO schedule_state (schedule_id, stamp, next_fire_at) VALUES (?, ?, ?)
        ON CONFLICT(schedule_id) DO UPDATE SET stamp = excluded.stamp, next_fire_at = excluded.next_fire_at
        """, [.text(id), .text(stamp), next.map { .integer(Self.millis($0)) } ?? .null])
    }
  }

  /// Takes the occurrence due at `due` for firing: in one write, records it as fired
  /// here and moves `next_fire_at` on to `next`. Returns false when it is no longer
  /// due: already taken here, the entry changed or went since `stamp` was read, or, for
  /// a task, it was run on another machine or claimed by one. So an occurrence is
  /// fired at most once here, whatever stops the server afterwards.
  public func takeFire(_ id: String, due: Date, next: Date?, at now: Date, stamp: String) async throws -> Bool {
    try await write { writer in
      guard let row = try writer.row("schedules", id), !row.bool("deleted"), row.bool("enabled"),
            row.text("stamp") == stamp else { return false }
      if row.text("kind") == ScheduleKind.task.rawValue, try Self.takenElsewhere(id, due, writer) { return false }
      try writer.db.run("""
        UPDATE schedule_state SET next_fire_at = ?, last_fired_at = ?, fired_at = ?, error = NULL
        WHERE schedule_id = ? AND next_fire_at = ?
        """, [next.map { .integer(Self.millis($0)) } ?? .null, .integer(Self.millis(due)), .integer(Self.millis(now)),
              .text(id), .integer(Self.millis(due))])
      return writer.db.changes > 0
    }
  }

  private static func alreadyRan(_ id: String, _ due: Date, _ writer: Writer) throws -> Bool {
    guard let run = try writer.row("schedule_runs", id), !run.bool("deleted"),
          let recorded = run.integer("due_at") else { return false }
    return recorded >= millis(due)
  }

  private static func takenElsewhere(_ id: String, _ due: Date, _ writer: Writer) throws -> Bool {
    if try alreadyRan(id, due, writer) { return true }
    let state = try writer.db.query("SELECT yielded_at FROM schedule_state WHERE schedule_id = ?", [.text(id)]).first
    return state?.integer("yielded_at").map { $0 >= millis(due) } ?? false
  }

  /// An occurrence already recorded cannot be claimed again. Only simultaneous
  /// takers still waiting for claims break a tie by machine identifier.
  public func yieldOccurrence(_ id: String, due: Date, to claimant: String) async throws -> Bool {
    let machineID = machineID
    return try await write { writer in
      if try Self.alreadyRan(id, due, writer) { return false }
      let state = try writer.db.query("SELECT last_fired_at FROM schedule_state WHERE schedule_id = ?", [.text(id)]).first
      if state?.integer("last_fired_at") == Self.millis(due), machineID < claimant { return false }
      try writer.db.run("""
        INSERT INTO schedule_state (schedule_id, yielded_at) VALUES (?, ?)
        ON CONFLICT(schedule_id) DO UPDATE SET yielded_at = MAX(COALESCE(yielded_at, 0), excluded.yielded_at)
        """, [.text(id), .integer(Self.millis(due))])
      return true
    }
  }

  /// Records for every machine that this one runs a task's occurrence, before it starts.
  /// A run or a winning claim may have arrived while we waited for other devices.
  public func recordTaken(_ id: String, due: Date, at now: Date, stamp: String) async throws -> Bool {
    let machineID = machineID
    return try await write { writer in
      guard let row = try writer.row("schedules", id), !row.bool("deleted"), row.text("stamp") == stamp,
            try !Self.takenElsewhere(id, due, writer) else { return false }
      try writer.put("schedule_runs", id: id, [
        "schedule_id": .text(id), "due_at": .integer(Self.millis(due)), "ran_at": .integer(Self.millis(now)),
        "machine_id": .text(machineID), "session_id": .null, "error": .null,
      ])
      return true
    }
  }

  /// Puts a taken occurrence back to be tried again at `retry`, when it
  /// could not be delivered (the session was in a turn).
  public func retryFire(_ id: String, at retry: Date) async throws {
    try await write { writer in
      try writer.db.run("UPDATE schedule_state SET next_fire_at = ? WHERE schedule_id = ?",
                        [.integer(Self.millis(retry)), .text(id)])
    }
  }

  /// Records where a run went, or why it failed: here, where it is also the session
  /// this machine's later runs of a task continue, and for a task in its run.
  public func recordRun(_ id: String, sessionID: String?, error: String?) async throws {
    let machineID = machineID
    try await write { writer in
      try writer.db.run("UPDATE schedule_state SET session_id = COALESCE(?, session_id), error = ? WHERE schedule_id = ?",
                        [sessionID.map(SQLValue.text) ?? .null, error.map(SQLValue.text) ?? .null, .text(id)])
      guard let run = try writer.row("schedule_runs", id), !run.bool("deleted"), run.text("machine_id") == machineID else { return }
      var values: [String: SQLValue] = ["error": error.map(SQLValue.text) ?? .null]
      if let sessionID { values["session_id"] = .text(sessionID) }
      try writer.put("schedule_runs", id: id, values)
    }
  }

  // MARK: Mapping

  /// Entries joined with this machine's state and a task's latest run.
  private static func scheduleQuery(_ condition: String) -> String {
    """
    SELECT s.*, st.next_fire_at AS st_next, st.last_fired_at AS st_last, st.session_id AS st_session,
      st.error AS st_error, st.schedule_id AS st_id, st.stamp AS st_stamp, st.fired_at AS st_fired,
      st.yielded_at AS st_yielded,
      r.id AS run_id, r.due_at AS run_due, r.ran_at AS run_at, r.machine_id AS run_machine,
      r.session_id AS run_session, r.error AS run_error
    FROM schedules s LEFT JOIN schedule_state st ON st.schedule_id = s.id
    LEFT JOIN schedule_runs r ON r.id = s.id AND r.deleted = 0
    WHERE \(condition)
    """
  }

  /// A timer or wake-up is written only by its machine. A task's and a channel's name none.
  private static func checkOwner(_ row: Row, _ machineID: String) throws {
    guard let owner = row.text("machine_id"), !owner.isEmpty, owner != machineID else { return }
    throw LibraryError(.notOwner(machineID: owner), "Another machine runs this entry.")
  }

  private static func values(_ draft: ScheduleDraft) throws -> [String: SQLValue] {
    func text(_ value: String?) -> SQLValue { value.map(SQLValue.text) ?? .null }
    let task = draft.kind == .task
    return [
      "machine_id": .text(task || draft.isOfChannel ? "" : draft.machineID), "preferred_machine_id": task ? .text(draft.machineID) : .null,
      "kind": .text(draft.kind.rawValue), "title": .text(draft.title),
      "details": .text(draft.details), "prompt": .text(draft.prompt), "session_id": text(draft.sessionID),
      "new_session": .integer(draft.newSessionEachRun ? 1 : 0), "project_id": text(task ? draft.projectID : nil),
      "runtime": text(draft.runtime?.rawValue), "directory": text(draft.directory), "model": text(draft.model),
      "thinking": text(draft.thinking), "permission": text(draft.permission),
      "starts_at": .integer(millis(draft.startsAt)), "time_zone": .text(draft.timeZone),
      "recurrence": try draft.recurrence.map { try json($0) } ?? .null, "excluded": try json(draft.excluded),
      "enabled": .integer(draft.enabled ? 1 : 0),
    ]
  }

  private static func json<T: Encodable>(_ value: T) throws -> SQLValue {
    .text(String(decoding: try Wire.encoder.encode(value), as: UTF8.self))
  }

  private static func date(_ row: Row, _ name: String) -> Date? {
    row.integer(name).map { Date(timeIntervalSince1970: Double($0) / 1000) }
  }

  private static func run(_ row: Row) -> ScheduleRun? {
    guard row.text("run_id") != nil, let due = date(row, "run_due") else { return nil }
    return ScheduleRun(dueAt: due, ranAt: date(row, "run_at") ?? due, machineID: row.text("run_machine") ?? "",
                       sessionID: row.text("run_session"), error: row.text("run_error"))
  }

  /// An entry from its row. A task's project is the one its stored id stands for now, and a channel's
  /// timer is on the machine that runs the channel now, for the session its chat has there.
  private static func schedule(_ row: Row, here: String, _ map: ProjectMap, _ places: ChannelPlaces) throws -> ScheduleEntry? {
    guard let name = row.text("kind"), let kind = ScheduleKind(rawValue: name) else { return nil }
    let task = kind == .task
    let chat = task ? nil : ChannelPlaces.chat(row.text("session_id"))
    let machineID = (task ? row.text("preferred_machine_id") : chat.map { places.channels[$0.channelID]?.machineID } ?? row.text("machine_id")) ?? ""
    let draft = ScheduleDraft(
      machineID: machineID, kind: kind, title: row.text("title") ?? "",
      details: row.text("details") ?? "", prompt: row.text("prompt") ?? "",
      sessionID: chat.flatMap { places.session($0)?.id } ?? row.text("session_id"),
      newSessionEachRun: row.bool("new_session"), runtime: row.text("runtime").map(RuntimeKind.init(rawValue:)),
      projectID: row.text("project_id").map { map.live($0) ?? $0 }, directory: row.text("directory"), model: row.text("model"),
      thinking: row.text("thinking"), permission: row.text("permission"), startsAt: date(row, "starts_at") ?? .distantPast,
      timeZone: (row.text("time_zone") ?? "").isEmpty ? TimeZone.current.identifier : row.text("time_zone")!,
      recurrence: try row.text("recurrence").map { try Wire.decoder.decode(Recurrence.self, from: Data($0.utf8)) },
      excluded: (try? Wire.decoder.decode([Int].self, from: Data((row.text("excluded") ?? "[]").utf8))) ?? [],
      enabled: row.bool("enabled"))
    let state: ScheduleState?
    if task {
      // Its runs are known everywhere; when it fires next, as this machine works it out.
      let run = run(row)
      state = ScheduleState(nextFireAt: date(row, "st_next"), lastFiredAt: run?.dueAt, lastSessionID: run?.sessionID,
                            lastError: run?.error)
    } else if machineID == here {
      state = row.text("st_id") != nil
        ? ScheduleState(nextFireAt: date(row, "st_next"), lastFiredAt: date(row, "st_last"),
                        lastSessionID: row.text("st_session"), lastError: row.text("st_error"))
        : ScheduleState()
    } else {
      state = nil
    }
    return ScheduleEntry(id: row.text("id") ?? "", draft: draft, createdBy: row.text("created_by"),
                         createdAt: row.date("created_at"), editedBy: row.text("edited_by"), editedAt: date(row, "edited_at"),
                         state: state)
  }
}

/// Where each channel runs and each of its chats is saved. A channel's timer or wake-up is the
/// channel's: it names the chat it was set in, whose session is another on each machine the channel
/// runs on, and the machine and session it is for are read here. So a move changes none.
struct ChannelPlaces {
  struct Chat: Hashable {
    var channelID: String, conversationID: Int
  }
  struct Channel {
    var machineID: String?
    var deleted: Bool
  }

  private(set) var channels: [String: Channel] = [:]
  /// The session of each channel's main chat, where its machine has saved it.
  private var mains: [String: String] = [:]
  private var sessions: [Chat: (id: String, archived: Bool)] = [:]

  /// Reads nothing while none of `rows`, entries, is a channel's. The library says where each channel
  /// runs, which can be behind or wrong. With `firing`, to fire timers on machine `here`, a channel is
  /// here when this machine has saved its chats, which only it writes, and no move holds it (`held`);
  /// any other has no machine. The runtime has the last word.
  init(for rows: [Row], _ db: Connection, firing: (here: String, held: Set<String>)? = nil) throws {
    guard rows.contains(where: { $0.text("session_id")?.hasPrefix("channel:") == true }) else { return }
    for row in try db.query("SELECT id, machine_id, deleted FROM channels") {
      guard let id = row.text("id") else { continue }
      var channel = Channel(machineID: row.text("machine_id"), deleted: row.bool("deleted"))
      if let firing { channel.machineID = firing.held.contains(id) ? nil : firing.here }
      channels[id] = channel
    }
    for row in try db.query("""
      SELECT c.session_id, c.channel_id, c.conversation_id, c.kind, s.archived, s.machine_id FROM channel_chats c
      JOIN sessions s ON s.id = c.session_id WHERE c.deleted = 0 AND s.deleted = 0
      """) {
      guard let id = row.text("session_id"), let channelID = row.text("channel_id"), let conversation = row.integer("conversation_id"),
            let channel = channels[channelID], !channel.deleted, let machineID = channel.machineID, machineID == row.text("machine_id")
      else { continue }
      sessions[Chat(channelID: channelID, conversationID: Int(conversation))] = (id, row.bool("archived"))
      if row.text("kind") == SavedChannelChat.Kind.main.rawValue { mains[channelID] = id }
    }
    if firing != nil { for id in channels.keys where mains[id] == nil { channels[id]?.machineID = nil } }
  }

  func session(_ chat: Chat) -> (id: String, archived: Bool)? { sessions[chat] }

  /// The session `chat` has beside its channel's main chat, saved or not. A move deletes them all, and gives
  /// others when the channel comes back: one deleted beside a main chat that is not was deleted by the person.
  func sessionID(_ chat: Chat) -> String? {
    mains[chat.channelID].flatMap { main in main.lastIndex(of: ":").map { main[...$0] + String(chat.conversationID) } }
  }

  /// The chat a channel chat's session is for: `channel:<machine>:<stint>:<channel>:<conversation>`.
  static func chat(_ sessionID: String?) -> Chat? {
    let parts = (sessionID ?? "").split(separator: ":")
    guard parts.count >= 4, parts[0] == "channel", let conversationID = Int(parts[parts.count - 1]) else { return nil }
    return Chat(channelID: String(parts[parts.count - 2]), conversationID: conversationID)
  }
}
