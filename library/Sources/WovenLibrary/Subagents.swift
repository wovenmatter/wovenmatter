import Foundation
import WovenProtocol

// Subagents: sessions a chat session or a channel chat started (`sessions.parent_id`). What a
// parent is due is worked out from the transcripts the library already
// holds, so it needs no record of its own and syncs as they do.

/// Where one subagent stands, as its parent's owner decides from the
/// library whether a report is due.
public struct SubagentProgress: Sendable, Hashable {
  public var session: Session
  /// The newest message its parent sent it (the first, or a later one, which
  /// started a turn or was steered into one), by sequence.
  public var lastAsk: Int?
  /// The end of its newest turn: its `turnEnded` notice, or the notice that
  /// its server stopped while the turn ran, which is all a crash leaves.
  public var lastEnd: Int?
  /// Its newest turn has ended and none has started since: only notices follow it.
  public var settled: Bool
  /// Its newest notice that its parent stopped it, or that it stopped with its parent.
  public var stoppedByParent: Int?
  /// The newest turn end of it that its parent's transcript reports.
  public var reported: Int?
  /// One of its own subagents that wake it still owes it a report: it is not
  /// done with what it was asked while they work for it.
  public var waitingOnSubagents: Bool

  /// It owes its parent a report: its parent asked it something since the
  /// last report, and did not stop it since.
  public var owes: Bool { Self.owes(lastAsk: lastAsk, reported: reported, stoppedByParent: stoppedByParent) }

  static func owes(lastAsk: Int?, reported: Int?, stoppedByParent: Int?) -> Bool {
    guard let lastAsk, lastAsk > (reported ?? 0) else { return false }
    return (stoppedByParent ?? 0) < lastAsk
  }

  /// It owes its parent a report and is done: a turn its parent asked for has
  /// ended, none runs, and none of its own subagents still work for it.
  public var due: Bool {
    guard owes, let lastAsk, let lastEnd, settled, lastEnd > lastAsk else { return false }
    return !waitingOnSubagents
  }

  /// Its newest turn has not ended, or none has run: one just started, or
  /// on another machine whose first message has not synced yet, counts too.
  public var working: Bool { !settled }
}

/// How a session's newest finished turn ended, and its last reply.
public struct FinishedTurn: Sendable, Hashable {
  public var outcome: SubagentMark.Outcome
  /// The turn's last reply.
  public var reply: String?
  /// Why it failed or was cut off, or who stopped it.
  public var detail: String?
  /// It was stopped by the person, not by an agent.
  public var stoppedByPerson: Bool
  /// The sequence of its end.
  public var end: Int
}

extension Library {
  /// The subagents of `parentID`, each with where it stands. `waking` only
  /// those that wake it.
  public func subagents(of parentID: String, waking: Bool = false, includingIndependent: Bool = false) async throws -> [SubagentProgress] {
    let ids = try await read { db in try Self.children(of: parentID, waking: waking, db, includingIndependent: includingIndependent) }
    return try await progress(of: ids, parent: parentID, channel: nil, reportsIn: parentID)
  }

  /// Sessions `channelID` started whose channel chat is gone (`channelsLeftBehind`),
  /// each with where it stands, its asks being the channel's messages and its
  /// reports those saved in `chatID`, the chat that now takes them. A turn
  /// that ended before its chat went counts as reported: that chat's
  /// reports went with it.
  public func subagents(_ children: [(id: String, goneAt: Int64)], ofChannel channelID: String,
                        reportsIn chatID: String) async throws -> [SubagentProgress] {
    try await progress(of: children.map(\.id), parent: chatID, channel: channelID, reportsIn: chatID,
                       goneAt: Dictionary(children.map { ($0.id, $0.goneAt) }, uniquingKeysWith: { first, _ in first }))
  }

  private func progress(of ids: [String], parent parentID: String, channel: String?, reportsIn: String,
                        goneAt: [String: Int64] = [:]) async throws -> [SubagentProgress] {
    guard !ids.isEmpty else { return [] }
    let children = try await sessions(ids: ids).sorted { $0.createdAt < $1.createdAt }
    return try await read { db in
      let rows = try Self.progress(of: children.map(\.id), parent: parentID, channel: channel, reportsIn: reportsIn, goneAt: goneAt, db)
      return try children.enumerated().map { index, child in
        let row = rows[index]
        return SubagentProgress(session: child, lastAsk: row.lastAsk, lastEnd: row.lastEnd, settled: row.settled,
                                stoppedByParent: row.stoppedByParent, reported: row.reported,
                                waitingOnSubagents: try Self.waitsOnSubagents(child.id, settled: row.settled, db))
      }
    }
  }

  /// A subagent whose own subagents still owe it a report is not done with
  /// what it was asked, unless its newest turn was stopped: Stop ends it, and
  /// what they report waits for its next turn.
  private static func waitsOnSubagents(_ sessionID: String, settled: Bool, _ db: Connection) throws -> Bool {
    try progress(of: children(of: sessionID, waking: true, db), parent: sessionID, db).contains { $0.owes }
      && !(settled && finishedTurn(of: sessionID, db)?.outcome == .stopped)
  }

  /// What starts or makes up a turn: anything but a notice, and a report
  /// that wakes a parent or news of its pull requests, which start their
  /// turns before anything else is saved.
  private static let turnItem = """
    (kind != 'notice' OR json_extract(body, '$.notice.kind') IN \
    ('\(Notice.Kind.subagentReport.rawValue)', '\(Notice.Kind.pullRequestUpdate.rawValue)'))
    """
  /// What ends a turn: its `turnEnded`, or the notice that its server
  /// stopped while it ran, which is all a crash leaves.
  private static let turnEnd = "(kind = 'notice' AND json_extract(body, '$.notice.kind') IN ('turnEnded', 'interrupted'))"

  /// What `settled` reads of a session, given its id five times: its newest
  /// turn end and turn item, its newest end for a move after which its agent
  /// goes on, its newest failure, and its parent's newest stop of it.
  private static let settledColumns = """
    (SELECT MAX(sequence) FROM session_items WHERE session_id = ? AND deleted = 0 AND \(turnEnd)) AS last_end,
    (SELECT MAX(sequence) FROM session_items WHERE session_id = ? AND deleted = 0 AND \(turnItem)) AS last_work,
    (SELECT MAX(sequence) FROM session_items WHERE session_id = ? AND deleted = 0 AND kind = 'notice'
      AND json_extract(body, '$.notice.kind') = 'turnEnded' AND json_extract(body, '$.notice.text') = 'moved') AS moved,
    (SELECT MAX(sequence) FROM session_items WHERE session_id = ? AND deleted = 0 AND kind = 'notice'
      AND json_extract(body, '$.notice.kind') = '\(Notice.Kind.failure.rawValue)') AS failed,
    (SELECT MAX(sequence) FROM session_items WHERE session_id = ? AND deleted = 0 AND kind = 'notice'
      AND json_extract(body, '$.notice.kind') = '\(Notice.Kind.stoppedByParent.rawValue)') AS parent_stop
    """

  private static func children(of parentID: String, waking: Bool, _ db: Connection, includingIndependent: Bool = false) throws -> [String] {
    try db.query("SELECT id FROM sessions WHERE parent_id = ? AND deleted = 0"
                 + (includingIndependent ? "" : " AND independent = 0") + (waking ? " AND parent_wakes = 1" : "")
                 + " ORDER BY created_at", [.text(parentID)]).compactMap { $0.text("id") }
  }

  private struct Row {
    var lastAsk: Int?, lastEnd: Int?, settled: Bool, stoppedByParent: Int?, reported: Int?
    var owes: Bool { SubagentProgress.owes(lastAsk: lastAsk, reported: reported, stoppedByParent: stoppedByParent) }
  }

  /// Where each of `children` stands with `parent`, in order: its asks are
  /// the parent's messages, or a channel chat's channel's (`channel`, else read from the
  /// parent), and its reports the notices in `reportsIn`, default the parent,
  /// and its turns that ended by `goneAt` (milliseconds), by child.
  private static func progress(of children: [String], parent parentID: String, channel: String? = nil, reportsIn: String? = nil,
                               goneAt: [String: Int64] = [:], _ db: Connection) throws -> [Row] {
    guard !children.isEmpty else { return [] }
    let parent = SQLValue.text(parentID)
    // What the parent's reports cover, by subagent: one pass over its notices.
    var reported: [String: Int] = [:]
    for row in try db.query("""
      SELECT json_extract(mark.value, '$.sessionID') AS child, MAX(json_extract(mark.value, '$.through')) AS through
      FROM session_items AS item, json_each(json_extract(item.body, '$.notice.subagents')) AS mark
      WHERE item.session_id = ? AND item.deleted = 0 AND item.kind = 'notice'
        AND json_extract(item.body, '$.notice.kind') = '\(Notice.Kind.subagentReport.rawValue)'
      GROUP BY child
      """, [.text(reportsIn ?? parentID)]) {
      if let child = row.text("child"), let through = row.integer("through") { reported[child] = Int(through) }
    }
    // Legacy channel messages predate the distinction between chats.
    let channel = SQLValue.text(try channel ?? db.query("SELECT channel_id FROM channel_chats WHERE session_id = ? AND deleted = 0 AND channel_id != ''",
                                                [parent]).first?.text("channel_id") ?? "")
    return try children.map { child in
      let id = SQLValue.text(child)
      let row = try db.query("""
        SELECT
          (SELECT MAX(sequence) FROM session_items WHERE session_id = ? AND deleted = 0 AND kind = 'userMessage'
            AND (json_extract(author, '$.sessionID') = ? OR json_extract(author, '$.channelID') = ?)
            AND json_extract(author, '$.source') IS NULL
            AND IFNULL(json_extract(author, '$.otherChannelChat'), 0) = 0) AS last_ask,
          \(settledColumns)
        """, [id, parent, channel, id, id, id, id, id]).first
      let lastEnd = row?.integer("last_end").map(Int.init)
      let endedBefore = try goneAt[child].flatMap { gone in
        try db.query("SELECT MAX(sequence) AS sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND \(turnEnd) AND created_at <= ?",
                     [id, .integer(gone)]).first?.integer("sequence").map(Int.init)
      }
      let saidReported = [reported[child], endedBefore].compactMap { $0 }.max()
      return Row(lastAsk: row?.integer("last_ask").map(Int.init), lastEnd: lastEnd, settled: Self.settled(row),
                 stoppedByParent: row?.integer("parent_stop").map(Int.init), reported: saidReported)
    }
  }

  /// This machine's sessions that have subagents which wake them, each with
  /// a mark that changes whenever an item is saved in it, in one of them or
  /// in one of theirs, or it goes to or comes back from Trash.
  public func parentsOfWakingSubagents() async throws -> [String: String] {
    let machineID = machineID
    return try await read { db in
      var parents: [String: String] = [:]
      // Each part apart, so a change in one is never undone by one in another.
      for row in try db.query("""
        SELECT parent.id AS parent,
          parent.archived
          || ':' || IFNULL((SELECT MAX(sequence) FROM session_items WHERE session_id = parent.id), 0)
          || ':' || IFNULL((SELECT GROUP_CONCAT(child.id || '=' || IFNULL((SELECT MAX(sequence) FROM session_items WHERE session_id = child.id), 0)
                      || '+' || IFNULL((SELECT SUM(IFNULL((SELECT MAX(sequence) FROM session_items WHERE session_id = grandchild.id), 0))
                                FROM sessions AS grandchild
                                WHERE grandchild.parent_id = child.id AND grandchild.independent = 0 AND grandchild.parent_wakes = 1 AND grandchild.deleted = 0), 0), ',')
                    FROM sessions AS child WHERE child.parent_id = parent.id AND child.parent_wakes = 1 AND child.deleted = 0), '')
            AS mark
        FROM sessions AS parent
        WHERE parent.machine_id = ? AND parent.deleted = 0 AND EXISTS (
          SELECT 1 FROM sessions AS child WHERE child.parent_id = parent.id AND child.parent_wakes = 1 AND child.deleted = 0)
        """, [.text(machineID)]) {
        if let parent = row.text("parent") { parents[parent] = row.text("mark") ?? "" }
      }
      return parents
    }
  }

  /// After a host transfer the same conversation has a new session id, and
  /// after a thread is deleted its channel's main chat takes its place.
  /// Require a retired channel mirror and the original channel and conversation. For the main
  /// chat to take a thread's place that thread's own deletion must be recorded here, whether or not
  /// its chat was ever saved: a thread this library just lacks may be one whose new machine has
  /// not synced yet.
  public func transferredManager(_ chatID: String, channelID: String, of sessionID: String) async throws -> Bool {
    try await read { db in
      try !db.query("""
        SELECT 1 FROM sessions child LEFT JOIN sessions old ON old.id = child.parent_id
        JOIN channel_chats chat ON chat.session_id = ? AND chat.channel_id = ? AND chat.deleted = 0
        JOIN session_items first ON first.id = (
          SELECT id FROM session_items WHERE session_id = child.id AND deleted = 0
            AND kind = 'userMessage' AND json_extract(author, '$.source') IS NULL ORDER BY sequence LIMIT 1)
        WHERE child.id = ? AND child.deleted = 0 AND child.parent_id LIKE 'channel:%'
          AND json_extract(first.author, '$.channelID') = chat.channel_id
          AND ((old.deleted = 1 AND (json_extract(first.author, '$.channelConversation.id') = chat.conversation_id
                 OR (json_extract(first.author, '$.channelConversation.id') IS NULL AND chat.kind = 'main')))
               OR (chat.kind = 'main' AND EXISTS (SELECT 1 FROM deleted_channel_threads gone
                 WHERE gone.id = chat.channel_id || ':' || json_extract(first.author, '$.channelConversation.id'))))
        """, [.text(chatID), .text(channelID), .text(sessionID)]).isEmpty
    }
  }

  /// The machine hosting the channel that wrote the session's first message,
  /// which takes what the session asks once its channel chat is gone.
  public func channelsHost(startedBy sessionID: String) async throws -> String? {
    try await read { db in
      try db.query("""
        SELECT b.machine_id FROM channels b WHERE b.deleted = 0 AND b.id = (
          SELECT json_extract(author, '$.channelID') FROM session_items
          WHERE session_id = ? AND deleted = 0 AND kind = 'userMessage' AND json_extract(author, '$.source') IS NULL
          ORDER BY sequence LIMIT 1)
        """, [.text(sessionID)]).first?.text("machine_id")
    }
  }

  /// Sessions a channel this machine hosts started from a chat that is gone (its
  /// thread deleted, or saved under another session as its channel moved here),
  /// which wake it: each with that channel and conversation, when its chat went
  /// (when the thread was deleted, on whichever machine that was, else the stamp of its
  /// session's deletion, in milliseconds), and a mark that changes
  /// whenever an item is saved in it. A parent not synced yet is not gone, unless
  /// its thread's deletion is recorded: that one may never have been saved.
  public func channelsLeftBehind() async throws -> [(sessionID: String, channelID: String, conversationID: Int?, goneAt: Int64, mark: Int)] {
    let machineID = machineID
    return try await read { db in
      guard try !db.query("SELECT 1 FROM channels WHERE machine_id = ? AND deleted = 0 LIMIT 1", [.text(machineID)]).isEmpty
      else { return [] }
      let deleted = try Self.deletedThreadTimes(db)
      return try db.query("""
        SELECT * FROM (
          SELECT child.id AS id, parent.stamp AS gone,
            IFNULL((SELECT MAX(sequence) FROM session_items WHERE session_id = child.id), 0) AS mark,
            (SELECT json_extract(author, '$.channelID') FROM session_items
              WHERE session_id = child.id AND deleted = 0 AND kind = 'userMessage' AND json_extract(author, '$.source') IS NULL
              ORDER BY sequence LIMIT 1) AS channel,
            (SELECT json_extract(author, '$.channelConversation.id') FROM session_items
              WHERE session_id = child.id AND deleted = 0 AND kind = 'userMessage' AND json_extract(author, '$.source') IS NULL
              ORDER BY sequence LIMIT 1) AS conversation
          FROM sessions AS child LEFT JOIN sessions AS parent ON parent.id = child.parent_id
          WHERE child.deleted = 0 AND child.parent_id IS NOT NULL AND (parent.id IS NULL OR parent.deleted = 1)
        ) WHERE channel IN (SELECT id FROM channels WHERE machine_id = ? AND deleted = 0)
        """, [.text(machineID)]).compactMap { row in
        guard let id = row.text("id"), let channelID = row.text("channel")
        else { return nil }
        let conversationID = row.integer("conversation").map { Int($0) }
        guard let gone = conversationID.flatMap({ deleted[Self.deletedThreadID(channelID, $0)] })
                ?? row.text("gone").flatMap(Stamp.init(text:))?.time else { return nil }
        return (id, channelID, conversationID, gone, Int(row.integer("mark") ?? 0))
      }
    }
  }

  /// A session below `sessionID`, however deep, has a turn that has not
  /// ended, or has not begun one: Stop on `sessionID` has something to reach.
  public func hasWorkBelow(_ sessionID: String) async throws -> Bool {
    try await read { db in
      var level = [sessionID]
      var seen = Set(level)
      while !level.isEmpty {
        level = try level.flatMap { try Self.children(of: $0, waking: false, db) }.filter { seen.insert($0).inserted }
        for child in level where try !Self.isSettled(child, db) { return true }
      }
      return false
    }
  }

  private static func isSettled(_ sessionID: String, _ db: Connection) throws -> Bool {
    settled(try settledRow(sessionID, db))
  }

  private static func settledRow(_ sessionID: String, _ db: Connection) throws -> WovenLibrary.Row? {
    let id = SQLValue.text(sessionID)
    return try db.query("SELECT \(settledColumns)", [id, id, id, id, id]).first
  }

  /// Its newest turn has ended and none has started since: only notices
  /// follow its newest end. A turn stopped for a move after which its agent
  /// goes on ends with the turn that goes on, a failure to go on, or its
  /// parent's stop.
  private static func settled(_ row: WovenLibrary.Row?) -> Bool {
    guard let lastEnd = row?.integer("last_end"), (row?.integer("last_work") ?? 0) < lastEnd else { return false }
    return !movesOn(row)
  }

  /// Its newest turn end is a move's after which its agent goes on, and
  /// nothing has ended that since.
  private static func movesOn(_ row: WovenLibrary.Row?) -> Bool {
    guard let moved = row?.integer("moved"), moved == row?.integer("last_end") else { return false }
    return (row?.integer("failed") ?? 0) < moved && (row?.integer("parent_stop") ?? 0) < moved
  }

  /// This machine's subagents whose turn stopped for a move after which
  /// their agent goes on, with nothing since: the move went no further.
  public func subagentsLeftMidMove() async throws -> [String] {
    let machineID = machineID
    return try await read { db in
      try db.query("SELECT id FROM sessions WHERE machine_id = ? AND parent_id IS NOT NULL AND deleted = 0", [.text(machineID)])
        .compactMap { $0.text("id") }
        .filter { id in
          let row = try Self.settledRow(id, db)
          return Self.movesOn(row) && (row?.integer("last_work") ?? 0) < (row?.integer("last_end") ?? 0)
        }
    }
  }

  /// A subagent, or a session a channel started, with where it stands
  /// (`Session.subagent`), as `read_session` tells its parent; another
  /// session as it is.
  static func standing(_ session: Session, _ db: Connection) throws -> Session {
    guard session.subagentParentID != nil || session.parentID?.hasPrefix("channel:") == true else { return session }
    var session = session
    let id = SQLValue.text(session.id)
    // A turn starts at a turn item after an end, or the first, and ends at
    // the first end after a turn item; one under way has no end yet.
    let row = try db.query("""
      WITH marks AS (
        SELECT sequence, created_at, CASE WHEN \(turnEnd) THEN 1 ELSE 0 END AS ends,
          LAG(CASE WHEN \(turnEnd) THEN 1 ELSE 0 END, 1, 1) OVER (ORDER BY sequence) AS after_end
        FROM session_items WHERE session_id = ? AND deleted = 0 AND (\(turnEnd) OR \(turnItem))
      )
      SELECT
        IFNULL(SUM(CASE WHEN ends = 1 AND after_end = 0 THEN created_at END), 0) AS ended,
        IFNULL(SUM(CASE WHEN ends = 0 AND after_end = 1 THEN created_at END), 0) AS started,
        (SELECT ends FROM marks ORDER BY sequence DESC LIMIT 1) AS last_ends,
        (SELECT MAX(created_at) FROM marks WHERE ends = 0 AND after_end = 1) AS last_start
      FROM marks
      """, [id]).first
    let running = row?.integer("last_ends") == 0
    let since = running ? row?.integer("last_start") : nil
    let worked = (row?.integer("ended") ?? 0) - (row?.integer("started") ?? 0) + (since ?? 0)
    let settled = settled(try settledRow(session.id, db))
    session.subagent = SubagentStanding(
      outcome: try finishedTurn(of: session.id, db)?.outcome, worked: Double(max(0, worked)) / 1000,
      since: since.map { Date(timeIntervalSince1970: Double($0) / 1000) },
      working: try !settled || waitsOnSubagents(session.id, settled: settled, db))
    return session
  }

  /// Its newest finished turn was stopped: its subagents' reports wait, as
  /// a goal does, until a turn of it ends otherwise.
  public func stoppedLast(_ sessionID: String) async throws -> Bool {
    try await read { db in try Self.finishedTurn(of: sessionID, db)?.outcome == .stopped }
  }

  /// How the session's newest finished turn ended, and its last reply; nil
  /// before any turn has ended.
  public func finishedTurn(of sessionID: String) async throws -> FinishedTurn? {
    try await read { db in try Self.finishedTurn(of: sessionID, db) }
  }

  /// A turn is what follows the end before its newest turn item, from its
  /// first turn item on: notices saved after the turn before it ended (a
  /// report that could not be taken, a lost native session) are that turn's,
  /// and those saved after its own end (a lost native session) are its own.
  private static func finishedTurn(of sessionID: String, _ db: Connection) throws -> FinishedTurn? {
    let session = SQLValue.text(sessionID)
    let lastWork = try db.query("""
      SELECT MAX(sequence) AS sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND \(turnItem)
      """, [session]).first?.integer("sequence") ?? 0
    let before = try db.query("""
      SELECT MAX(sequence) AS sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND \(turnEnd) AND sequence < ?
      """, [session, .integer(lastWork)]).first?.integer("sequence") ?? 0
    let start = try db.query("""
      SELECT MIN(sequence) AS sequence FROM session_items WHERE session_id = ? AND deleted = 0 AND \(turnItem) AND sequence > ?
      """, [session, .integer(before)]).first?.integer("sequence") ?? 0
    var end: Int?
    var reply: String?
    var failure: String?, cutOff: String?, stoppedBy: String?
    var stopped = false
    for row in try db.query("""
      SELECT sequence, kind, json_extract(body, '$.text') AS text, json_extract(body, '$.notice.kind') AS notice,
        json_extract(body, '$.notice.text') AS notice_text
      FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence >= ?
        AND kind IN ('assistantMessage', 'notice') ORDER BY sequence
      """, [session, .integer(start)]) {
      if row.text("kind") == "assistantMessage", let text = row.text("text"),
         !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        reply = text
      }
      let text = row.text("notice_text")
      switch row.text("notice") {
      case Notice.Kind.turnEnded.rawValue:
        end = row.integer("sequence").map(Int.init)
        if text == "stopped" { stopped = true }
      case Notice.Kind.interrupted.rawValue:
        end = max(end ?? 0, Int(row.integer("sequence") ?? 0))
        if let text, text.hasPrefix("Stopped by ") { stoppedBy = text } else { cutOff = text }
      case Notice.Kind.failure.rawValue, Notice.Kind.nativeSessionGone.rawValue: failure = text
      case Notice.Kind.stoppedByParent.rawValue: stoppedBy = text
      default: break
      }
    }
    guard let end else { return nil }
    if let failure {
      return FinishedTurn(outcome: .failed, reply: reply, detail: failure, stoppedByPerson: false, end: end)
    }
    if stoppedBy != nil || stopped {
      return FinishedTurn(outcome: .stopped, reply: reply, detail: stoppedBy, stoppedByPerson: stoppedBy == nil, end: end)
    }
    if let cutOff {
      return FinishedTurn(outcome: .interrupted, reply: reply, detail: cutOff, stoppedByPerson: false, end: end)
    }
    return FinishedTurn(outcome: .finished, reply: reply, detail: nil, stoppedByPerson: false, end: end)
  }

  /// The prompts of subagents that the parent's reports have said, by
  /// subagent: a prompt's id is its own session's.
  public func reportedPrompts(in parentID: String) async throws -> [String: Set<String>] {
    try await read { db in
      var said: [String: Set<String>] = [:]
      for row in try db.query("""
        SELECT json_extract(mark.value, '$.sessionID') AS subagent, json_extract(mark.value, '$.promptID') AS prompt
        FROM session_items AS item, json_each(json_extract(item.body, '$.notice.subagents')) AS mark
        WHERE item.session_id = ? AND item.deleted = 0 AND item.kind = 'notice'
          AND json_extract(item.body, '$.notice.kind') = '\(Notice.Kind.subagentReport.rawValue)'
          AND json_extract(mark.value, '$.promptID') IS NOT NULL
        """, [.text(parentID)]) {
        guard let subagent = row.text("subagent"), let prompt = row.text("prompt") else { continue }
        said[subagent, default: []].insert(prompt)
      }
      return said
    }
  }

  /// The subagents Stop stopped (or could not reach) in `sessionID` that no
  /// turn of it has been told of: those its notices name since its newest
  /// message, report or news of its pull requests. A message that may be a runtime's command (`/compact`)
  /// is not told, so it does not count.
  public func untoldStops(in sessionID: String) async throws -> [SubagentMark] {
    try await read { db in
      let session = SQLValue.text(sessionID)
      let since = try db.query("""
        SELECT MAX(sequence) AS sequence FROM session_items WHERE session_id = ? AND deleted = 0
          AND ((kind = 'userMessage' AND json_extract(body, '$.text') NOT LIKE '/%') OR (kind = 'notice'
            AND json_extract(body, '$.notice.kind') IN ('\(Notice.Kind.subagentReport.rawValue)',
              '\(Notice.Kind.pullRequestUpdate.rawValue)')))
        """, [session]).first?.integer("sequence") ?? 0
      var marks: [SubagentMark] = []
      for row in try db.query("""
        SELECT json_extract(body, '$.notice.subagents') AS marks FROM session_items
        WHERE session_id = ? AND deleted = 0 AND kind = 'notice' AND sequence > ?
          AND json_extract(body, '$.notice.kind') = '\(Notice.Kind.subagentsStopped.rawValue)'
        ORDER BY sequence
        """, [session, .integer(since)]) {
        guard let json = row.text("marks"), let decoded = try? Wire.decoder.decode([SubagentMark].self, from: Data(json.utf8))
        else { continue }
        marks += decoded.filter { mark in !marks.contains { $0.sessionID == mark.sessionID } }
      }
      return marks
    }
  }

  /// The parent chain of a session, nearest first.
  public func ancestors(of sessionID: String) async throws -> [String] {
    try await read { db in
      var chain: [String] = []
      var current = sessionID
      while let parent = try db.query("SELECT parent_id FROM sessions WHERE id = ? AND deleted = 0",
                                                         [.text(current)]).first?.text("parent_id") {
        guard !chain.contains(parent) else { break }
        chain.append(parent)
        current = parent
      }
      return chain
    }
  }
}

extension Writer {
  /// Only explicit deletion removes the tree. Retiring a channel mirror during
  /// host transfer, for example, must leave the work on other machines alone.
  func deleteSessionTree(_ id: String) throws {
    guard let root = try row("sessions", id), !root.bool("deleted") else { return }
    try changeDescendants(of: id, archived: nil, at: 0)
    try delete("sessions", id: id, sessionTree: true)
  }

  /// One transaction of ordinary synced writes, including remote sessions.
  /// A nil archive choice means permanent deletion. Never cross an
  /// independent link, even if the independent session is itself in Trash.
  func changeDescendants(of root: String, archived: Bool?, at time: Int64) throws {
    var pending = [root]
    var seen: Set<String> = [root]
    while let parent = pending.popLast() {
      let children = try db.query("""
        SELECT id, independent, archived, archived_by FROM sessions
        WHERE parent_id = ? AND deleted = 0
        """, [.text(parent)])
      for child in children {
        guard let id = child.text("id"), seen.insert(id).inserted else { continue }
        if child.bool("independent") {
          if archived != false {
            try put("sessions", id: id, ["parent_id": .null, "parent_wakes": .integer(0), "independent": .integer(0)])
          }
          continue
        }
        if let archived {
          guard child.bool("archived") != archived,
                archived || child.text("archived_by") == parent else { continue }
          try put("sessions", id: id, ["archived": .integer(archived ? 1 : 0),
                                      "archived_at": .integer(archived ? time : 0),
                                      "archived_by": archived ? .text(parent) : .null])
        } else {
          try delete("sessions", id: id, sessionTree: true)
        }
        pending.append(id)
      }
    }
  }
}
