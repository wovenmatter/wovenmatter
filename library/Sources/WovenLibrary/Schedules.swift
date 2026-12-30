import Foundation
import WovenProtocol

// Typed reads and writes for scheduler entries (`schedules`, synced), a task's latest
// run (`schedule_runs`, synced) and what this machine has worked out about firing
// (`schedule_state`, local). A timer or wake-up belongs to its session's machine, and
// only that machine writes it. A task belongs to its project: any machine writes it,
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
      let map = try ProjectMap(db)
      return try db.query(Self.scheduleQuery("s.deleted = 0") + " ORDER BY s.starts_at, s.id")
        .compactMap { try Self.schedule($0, here: machineID, map) }
    }
  }

  public func schedule(_ id: String) async throws -> ScheduleEntry? {
    try await schedules().first { $0.id == id }
  }

  /// Creates or replaces an entry: any task, or a timer or wake-up of this machine.
  /// `by` is the session that wrote it, or nil for the person.
  @discardableResult
  public func saveSchedule(id: String?, _ draft: ScheduleDraft, by sessionID: String? = nil) async throws -> ScheduleEntry {
    let machineID = machineID
    guard draft.kind == .task || draft.machineID == machineID else {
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

  /// Deletes an entry, with its runs and state: any task, or a timer or wake-up of this machine.
  public func deleteSchedule(_ id: String) async throws {
    let machineID = machineID
    try await write { writer in
      if let row = try writer.row("schedules", id), !row.bool("deleted") {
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

  /// Every task, and this machine's timers and wake-ups; forgets the state of any that
  /// are gone. Which machine runs a task's occurrence is the scheduler's to decide.
  public func runnableSchedules() async throws -> [RunnableSchedule] {
    let machineID = machineID
    let condition = "s.deleted = 0 AND (s.kind = 'task' OR s.machine_id = ?)"
    try await write { writer in
      try writer.db.run("DELETE FROM schedule_state WHERE schedule_id NOT IN (SELECT s.id FROM schedules s WHERE \(condition))",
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
      let map = try ProjectMap(db)
      return try db.query(Self.scheduleQuery(condition), [.text(machineID)]).compactMap { row in
        guard let entry = try Self.schedule(row, here: machineID, map) else { return nil }
        return RunnableSchedule(entry: entry, stamp: row.text("stamp") ?? "", stateStamp: row.text("st_stamp"),
                                firedAt: Self.date(row, "st_fired"), yieldedAt: Self.date(row, "st_yielded"),
                                sessionID: row.text("st_session"), run: Self.run(row))
      }
    }
  }

  /// The channel chat a timer or wake-up prompts.
  public struct ChannelTimer: Sendable, Hashable {
    public var channelID: String
    public var conversationID: Int
    /// The channel, or this chat of it, is in the Trash.
    public var trashed: Bool
    /// The stamp of the entry's row, as read.
    public var stamp: String
  }

  /// This machine's timers and wake-ups of channel chats, by entry, once they have followed
  /// their channels: one whose channel has moved goes to its new machine, one whose chat is saved
  /// under another session here names that one, and one whose channel or thread is deleted is
  /// deleted. Following gives way to any other change of the entry, wherever that was made. One
  /// whose channel is not saved here in full yet is left out, and left alone.
  public func channelTimers() async throws -> [String: ChannelTimer] {
    let machineID = machineID
    let found = try await read { db in try Self.channelTimers(db, here: machineID) }
    guard found.contains(where: { $0.change != nil }) else {
      return Dictionary(uniqueKeysWithValues: found.compactMap { found in found.timer.map { (found.id, $0) } })
    }
    return try await write { writer in
      var timers: [String: ChannelTimer] = [:]
      for found in try Self.channelTimers(writer.db, here: machineID) {
        timers[found.id] = found.timer
        switch found.change {
        case .delete: try writer.delete("schedules", id: found.id)
        case .put(let values): try writer.put("schedules", id: found.id, values, following: true)
        case nil: break
        }
      }
      return timers
    }
  }

  private struct FoundChannelTimer: Sendable {
    enum Change: Sendable { case delete, put([String: SQLValue]) }
    var id: String
    var timer: ChannelTimer?
    var change: Change?
  }

  struct ChannelTimerRow {
    var id: String, sessionID: String, stamp: String, channelID: String, conversationID: Int
    /// When it last fired, in milliseconds; 0 for never.
    var fired: Int64
    var written: Int64
  }

  /// Machine `here`'s timers and wake-ups set in channel chats.
  static func channelTimerRows(_ db: Connection, here: String) throws -> [ChannelTimerRow] {
    try db.query("""
      SELECT s.*, st.last_fired_at AS st_last, st.fired_at AS st_fired
      FROM schedules s LEFT JOIN schedule_state st ON st.schedule_id = s.id
      WHERE s.deleted = 0 AND s.kind != 'task' AND s.machine_id = ? AND s.session_id LIKE 'channel:%'
      """, [.text(here)]).compactMap { row in
      // channel:<machine>:<stint>:<channel>:<conversation>
      let session = row.text("session_id") ?? "", parts = session.split(separator: ":")
      guard let id = row.text("id"), parts.count >= 4, let conversationID = Int(parts[parts.count - 1]) else { return nil }
      return ChannelTimerRow(id: id, sessionID: session, stamp: row.text("stamp") ?? "",
                             channelID: String(parts[parts.count - 2]), conversationID: conversationID,
                             fired: max(row.integer("st_last") ?? 0, row.integer("st_fired") ?? 0),
                             written: row.integer("edited_at") ?? row.integer("created_at") ?? 0)
    }
  }

  /// What gives a timer or wake-up written at `written` and last fired at `fired` to `machineID`. When it
  /// fired is known only to the machine it leaves, and a machine counts an entry from a minute before it
  /// was written: written as of its last firing, it does not repeat there.
  private static func handOver(written: Int64, fired: Int64, to machineID: String) -> [String: SQLValue] {
    guard fired > 0 else { return ["machine_id": .text(machineID)] }
    return ["machine_id": .text(machineID), "edited_at": .integer(max(written, fired + 60_000))]
  }

  /// Channel `channelID`'s timers and wake-ups on this machine, for the machine it moves to.
  public func channelTimersToMove(_ channelID: String) async throws -> [ChannelsCarriedTimer] {
    let machineID = machineID
    return try await read { db in
      try Self.channelTimerRows(db, here: machineID).filter { $0.channelID == channelID }.compactMap { timer in
        try db.query("SELECT * FROM schedules WHERE id = ?", [.text(timer.id)]).first
          .map { ChannelsCarriedTimer(row: SyncRow($0, table: "schedules"), firedAt: timer.fired) }
      }
    }
  }

  /// Makes `timer` this machine's. Its row arrives as any synced row does: the newer of it and the copy
  /// here stays, and a deletion is final.
  static func takeOver(_ timer: ChannelsCarriedTimer, on machineID: String, _ writer: Writer) throws {
    try writer.apply(timer.row)
    guard let row = try writer.row("schedules", timer.row.id), !row.bool("deleted") else { return }
    let written = row.integer("edited_at") ?? row.integer("created_at") ?? 0
    try writer.put("schedules", id: timer.row.id, handOver(written: written, fired: timer.firedAt, to: machineID), following: true)
  }

  private static func channelTimers(_ db: Connection, here: String) throws -> [FoundChannelTimer] {
    try channelTimerRows(db, here: here).compactMap { timer in
      let id = timer.id
      guard let channel = try db.query("SELECT machine_id, trashed, deleted FROM channels WHERE id = ?", [.text(timer.channelID)]).first,
            let host = channel.text("machine_id") else { return nil }
      if channel.bool("deleted") { return FoundChannelTimer(id: id, change: .delete) }
      // The machine it moved to took over those it was sent (`setChannelHost`); this copy, or one it was not, follows.
      if host != here { return FoundChannelTimer(id: id, change: .put(handOver(written: timer.written, fired: timer.fired, to: host))) }
      let chats = try db.query("""
        SELECT c.session_id, c.conversation_id, c.kind, s.archived FROM channel_chats c JOIN sessions s ON s.id = c.session_id
        WHERE c.deleted = 0 AND s.deleted = 0 AND s.machine_id = ? AND c.channel_id = ?
        """, [.text(here), .text(timer.channelID)])
      guard let chat = chats.first(where: { $0.integer("conversation_id") == Int64(timer.conversationID) }),
            let current = chat.text("session_id") else {
        // Its main chat is always saved: with it here, a chat that is not has been deleted.
        let saved = chats.contains { $0.text("kind") == SavedChannelChat.Kind.main.rawValue }
        return saved ? FoundChannelTimer(id: id, change: .delete) : nil
      }
      return FoundChannelTimer(
        id: id,
        timer: ChannelTimer(channelID: timer.channelID, conversationID: timer.conversationID,
                            trashed: channel.bool("trashed") || chat.bool("archived"), stamp: timer.stamp),
        change: current == timer.sessionID ? nil : .put(["session_id": .text(current)]))
    }
  }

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

  /// A timer or wake-up is written only by its machine.
  private static func checkOwner(_ row: Row, _ machineID: String) throws {
    guard row.text("kind") != ScheduleKind.task.rawValue, let owner = row.text("machine_id"), owner != machineID else { return }
    throw LibraryError(.notOwner(machineID: owner), "Another machine runs this entry.")
  }

  private static func values(_ draft: ScheduleDraft) throws -> [String: SQLValue] {
    func text(_ value: String?) -> SQLValue { value.map(SQLValue.text) ?? .null }
    let task = draft.kind == .task
    return [
      "machine_id": .text(task ? "" : draft.machineID), "preferred_machine_id": task ? .text(draft.machineID) : .null,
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

  /// An entry from its row. A task's project is the one its stored id stands for now.
  private static func schedule(_ row: Row, here: String, _ map: ProjectMap) throws -> ScheduleEntry? {
    guard let name = row.text("kind"), let kind = ScheduleKind(rawValue: name) else { return nil }
    let task = kind == .task
    let machineID = (task ? row.text("preferred_machine_id") : row.text("machine_id")) ?? ""
    let draft = ScheduleDraft(
      machineID: machineID, kind: kind, title: row.text("title") ?? "",
      details: row.text("details") ?? "", prompt: row.text("prompt") ?? "", sessionID: row.text("session_id"),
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
