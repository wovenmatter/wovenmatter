import Foundation
import WovenProtocol

// Forks and side chats: a new chat whose native session carries another
// chat's conversation through the end of one of its turns. Nothing of that
// chat is copied or changed: the fork names it (`sessions.forked_from` or
// `side_chat_of`, with `forked_through`), and its harness forks its own
// native session where it can, at a point it named as a turn began
// (`native_fork_points`, this machine only).

extension Library {
  /// How a chat's native session is forked to carry the conversation
  /// through an item: whole, or before a point its runtime named.
  public enum NativeFork: Sendable, Equatable {
    case whole(handle: String)
    case before(handle: String, cursor: String)

    public var handle: String {
      switch self {
      case .whole(let handle), .before(let handle, _): handle
      }
    }

    public var cursor: String? {
      if case .before(_, let cursor) = self { cursor } else { nil }
    }
  }

  /// The end of the turn the item `itemID` lies in, the item a fork carries
  /// the conversation through: its `turnEnded` notice, else (a turn from
  /// before those, or one cut short) the item before the next message the
  /// person or an agent sent, else, for the newest turn, the newest item.
  /// Nil while that turn runs (`running`). Without an item, the newest turn
  /// that ended: the newest item, or while a turn runs, the item before it.
  public func turnEnd(sessionID: String, containing itemID: String?, running: Bool) async throws -> Int? {
    try await read { db in
      let live = "session_id = ? AND deleted = 0"
      func first(_ condition: String, after sequence: Int64) throws -> Int? {
        try db.query("SELECT MIN(sequence) AS sequence FROM session_items WHERE \(live) AND sequence > ? AND \(condition)",
                     [.text(sessionID), .integer(sequence)]).first?.integer("sequence").map(Int.init)
      }
      let newest = try db.query("SELECT MAX(sequence) AS sequence FROM session_items WHERE \(live)", [.text(sessionID)])
        .first?.integer("sequence").map(Int.init) ?? 0
      guard let itemID else {
        guard running else { return newest }
        // The running turn began with the newest message after the newest turn's end.
        let ended = try db.query("""
          SELECT MAX(sequence) AS sequence FROM session_items
            WHERE \(live) AND kind = 'notice' AND json_extract(body, '$.notice.kind') = 'turnEnded'
          """, [.text(sessionID)]).first?.integer("sequence").map(Int.init) ?? 0
        let began = try first("kind = 'userMessage'", after: Int64(ended)).map { $0 - 1 }
        return began.map { max($0, ended) } ?? ended
      }
      guard let item = try db.query("SELECT sequence FROM session_items WHERE id = ? AND \(live)",
                                    [.text(itemID), .text(sessionID)]).first?.integer("sequence") else {
        throw LibraryError(.notFound, "No item \(itemID) in session \(sessionID).")
      }
      let ended = try first("kind = 'notice' AND json_extract(body, '$.notice.kind') = 'turnEnded'", after: item - 1)
      let next = try first("kind = 'userMessage'", after: item)
      switch (ended, next) {
      case (let ended?, let next?): return min(ended, next - 1)
      case (let ended?, nil): return ended
      case (nil, let next?): return next - 1
      case (nil, nil): return running ? nil : newest
      }
    }
  }

  /// Records a point the runtime named as a turn began, before which the
  /// native session `handle` holds the session's items through `after`.
  public func recordForkPoint(sessionID: String, handle: String, after: Int, cursor: String) async throws {
    try await write { writer in
      try writer.db.run("INSERT INTO native_fork_points (session_id, handle, after, cursor) VALUES (?, ?, ?, ?)",
                        [.text(sessionID), .text(handle), .integer(Int64(after)), .text(cursor)])
    }
  }

  /// How the session's native session is forked to carry its conversation
  /// through `through` and nothing after: before the point named as the
  /// first turn after it began, when nothing was said between; whole, when
  /// nothing was said after it, no turn runs and it has every item. Nil when
  /// neither holds, or it has no native session of `runtime` here.
  public func nativeFork(of sessionID: String, runtime: RuntimeKind, through: Int) async throws -> NativeFork? {
    try await read { db in
      guard let native = try db.query(
        "SELECT handle, gone, seen, turn_running FROM native_sessions WHERE session_id = ? AND runtime = ?",
        [.text(sessionID), .text(runtime.rawValue)]).first,
            let handle = native.text("handle"), !handle.isEmpty, !native.bool("gone") else { return nil }
      /// Whether anything was said or done in the conversation after `after`, up to `upTo`.
      func said(after: Int, upTo: Int?) throws -> Bool {
        try !db.query("""
          SELECT 1 AS said FROM session_items WHERE session_id = ? AND deleted = 0 AND sequence > ? AND sequence <= ?
            AND (kind IN ('userMessage', 'assistantMessage', 'toolCall', 'visualReply')
              OR (kind = 'notice' AND json_extract(body, '$.notice.kind') IN ('turnEnded', 'subagentReport')))
            LIMIT 1
          """, [.text(sessionID), .integer(Int64(after)), .integer(Int64(upTo ?? .max))]).isEmpty
      }
      if let point = try db.query("""
        SELECT after, cursor FROM native_fork_points WHERE session_id = ? AND handle = ? AND after >= ?
          ORDER BY after LIMIT 1
        """, [.text(sessionID), .text(handle), .integer(Int64(through))]).first,
         let after = point.integer("after").map(Int.init), let cursor = point.text("cursor") {
        return try said(after: through, upTo: after) ? nil : .before(handle: handle, cursor: cursor)
      }
      guard native.integer("seen") == nil, !native.bool("turn_running"), try !said(after: through, upTo: nil) else { return nil }
      return .whole(handle: handle)
    }
  }

  /// A fork whose harness could not fork the chat's native session there
  /// starts a new one, which its first turn gives the conversation it forks,
  /// as a continued chat's new one is given the conversation so far.
  public func startForkNativeSession(_ sessionID: String, runtime: RuntimeKind) async throws {
    try await write { writer in
      try writer.db.run("""
        INSERT INTO native_sessions (session_id, runtime, handle, gone, continued, moved, turn_running, seen, fresh,
            handoff_pending, updated_at)
          VALUES (?, ?, '', 0, 0, '', 0, 0, 1, 0, ?)
        ON CONFLICT(session_id) DO UPDATE SET runtime = excluded.runtime, handle = '', gone = 0, continued = 0, moved = '',
          turn_running = 0, seen = 0, fresh = 1, handoff_pending = 0, updated_at = excluded.updated_at
        """, [.text(sessionID), .text(runtime.rawValue), .integer(Writer.now())])
    }
  }
}
