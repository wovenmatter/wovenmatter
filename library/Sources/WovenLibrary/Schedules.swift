import Foundation
import WovenProtocol

// Typed reads and writes for scheduler entries (`schedules`, synced), a task's latest
// run (`schedule_runs`, synced) and what this machine has worked out about firing
// (`schedule_state`, local). A timer or wake-up belongs to its session's machine, and
// only that machine writes it. A task belongs to its workspace: any machine writes it,
// and the one that runs an occurrence records it in `schedule_runs`.

/// A task's latest run, as the machine that ran it recorded it.
public struct ScheduleRun: Sendable, Hashable {
  /// The occurrence, by its scheduled time, and when it ran.
  public var dueAt: Date
  public var ranAt: Date
  public var machineID: String
  public var sessionID: String?
  public var error: String?
  /// The session each machine's runs of a task that continues one session go to.
  public var sessions: [String: String]
}

extension Library {
  /// Every entry: tasks with their latest run, and this machine's timers and wake-ups
  /// with their state.
  public func schedules() async throws -> [ScheduleEntry] {
    let machineID = machineID
    return try await read { db in
      try db.query(Self.scheduleQuery("s.deleted = 0") + " ORDER BY s.starts_at, s.id")
        .compactMap { try Self.schedule($0, here: machineID) }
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
      try writer.put("schedules", id: id, ["excluded": try Self.json(excluded)])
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
    }
    return try await read { db in
      try db.query(Self.scheduleQuery(condition), [.text(machineID)]).compactMap { row in
        guard let entry = try Self.schedule(row, here: machineID) else { return nil }
        return RunnableSchedule(entry: entry, stamp: row.text("stamp") ?? "", stateStamp: row.text("st_stamp"),
                                firedAt: Self.date(row, "st_fired"), run: Self.run(row))
      }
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
  /// and moves `next_fire_at` on to `next`. Returns false when it is no longer due:
  /// already taken here, or, for a task, already run on another machine. So an
  /// occurrence is fired at most once here, whatever stops the server afterwards, and
  /// a task's run is recorded for every machine before it starts.
  public func takeFire(_ id: String, due: Date, next: Date?, at now: Date) async throws -> Bool {
    let machineID = machineID
    return try await write { writer in
      try writer.db.run("""
        UPDATE schedule_state SET next_fire_at = ?, last_fired_at = ?, fired_at = ?, error = NULL
        WHERE schedule_id = ? AND next_fire_at = ?
        """, [next.map { .integer(Self.millis($0)) } ?? .null, .integer(Self.millis(due)), .integer(Self.millis(now)),
              .text(id), .integer(Self.millis(due))])
      guard writer.db.changes > 0 else { return false }
      guard let row = try writer.row("schedules", id), !row.bool("deleted"), row.text("kind") == ScheduleKind.task.rawValue else {
        return true
      }
      if let run = try writer.row("schedule_runs", id), !run.bool("deleted"), (run.integer("due_at") ?? 0) >= Self.millis(due) {
        return false
      }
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

  /// Records where a run went, or why it failed. A task's session is also the one this
  /// machine's later runs continue.
  public func recordRun(_ id: String, sessionID: String?, error: String?) async throws {
    let machineID = machineID
    try await write { writer in
      try writer.db.run("UPDATE schedule_state SET session_id = COALESCE(?, session_id), error = ? WHERE schedule_id = ?",
                        [sessionID.map(SQLValue.text) ?? .null, error.map(SQLValue.text) ?? .null, .text(id)])
      guard let run = try writer.row("schedule_runs", id), !run.bool("deleted"), run.text("machine_id") == machineID else { return }
      var values: [String: SQLValue] = ["error": error.map(SQLValue.text) ?? .null]
      if let sessionID {
        var sessions = Self.sessions(run.text("sessions"))
        sessions[machineID] = sessionID
        values["session_id"] = .text(sessionID)
        values["sessions"] = try Self.json(sessions)
      }
      try writer.put("schedule_runs", id: id, values)
    }
  }

  // MARK: Mapping

  /// Entries joined with this machine's state and a task's latest run.
  private static func scheduleQuery(_ condition: String) -> String {
    """
    SELECT s.*, st.next_fire_at AS st_next, st.last_fired_at AS st_last, st.session_id AS st_session,
      st.error AS st_error, st.schedule_id AS st_id, st.stamp AS st_stamp, st.fired_at AS st_fired,
      r.id AS run_id, r.due_at AS run_due, r.ran_at AS run_at, r.machine_id AS run_machine,
      r.session_id AS run_session, r.error AS run_error, r.sessions AS run_sessions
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
      "new_session": .integer(draft.newSessionEachRun ? 1 : 0), "workspace_id": text(task ? draft.workspaceID : nil),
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

  private static func sessions(_ text: String?) -> [String: String] {
    (try? Wire.decoder.decode([String: String].self, from: Data((text ?? "{}").utf8))) ?? [:]
  }

  private static func run(_ row: Row) -> ScheduleRun? {
    guard row.text("run_id") != nil, let due = date(row, "run_due") else { return nil }
    return ScheduleRun(dueAt: due, ranAt: date(row, "run_at") ?? due, machineID: row.text("run_machine") ?? "",
                       sessionID: row.text("run_session"), error: row.text("run_error"),
                       sessions: sessions(row.text("run_sessions")))
  }

  private static func schedule(_ row: Row, here: String) throws -> ScheduleEntry? {
    guard let name = row.text("kind"), let kind = ScheduleKind(rawValue: name) else { return nil }
    let task = kind == .task
    let machineID = (task ? row.text("preferred_machine_id") : row.text("machine_id")) ?? ""
    let draft = ScheduleDraft(
      machineID: machineID, kind: kind, title: row.text("title") ?? "",
      details: row.text("details") ?? "", prompt: row.text("prompt") ?? "", sessionID: row.text("session_id"),
      newSessionEachRun: row.bool("new_session"), runtime: row.text("runtime").map(RuntimeKind.init(rawValue:)),
      workspaceID: row.text("workspace_id"), directory: row.text("directory"), model: row.text("model"),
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
