import Foundation
import WovenProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// How a table's rows travel between machines.
public enum SyncRule: Sendable, Equatable {
  /// Never leaves this machine.
  case local
  /// Written once by the owning machine, never edited.
  case appendOnly
  /// A received row replaces the local one when its stamp is newer.
  case newestWins
  /// Newest wins; when two writes were made apart, the loser is saved as a
  /// row of the `history` table.
  case newestWinsKeepLoser(history: String)
}

public enum ColumnType: String, Sendable {
  case text = "TEXT"
  case integer = "INTEGER"
  case real = "REAL"
  case blob = "BLOB"
}

public struct Column: Sendable {
  public let name: String
  public let type: ColumnType
  /// When set, the column is NOT NULL with this default, so it can always be
  /// added to an existing file.
  public let fallback: SQLValue?
  let primaryKey: Bool

  static func text(_ name: String, _ fallback: String? = nil) -> Column {
    Column(name: name, type: .text, fallback: fallback.map(SQLValue.text), primaryKey: false)
  }
  static func integer(_ name: String, _ fallback: Int64? = nil) -> Column {
    Column(name: name, type: .integer, fallback: fallback.map(SQLValue.integer), primaryKey: false)
  }
  static func real(_ name: String, _ fallback: Double? = nil) -> Column {
    Column(name: name, type: .real, fallback: fallback.map(SQLValue.real), primaryKey: false)
  }
  static func blob(_ name: String) -> Column {
    Column(name: name, type: .blob, fallback: nil, primaryKey: false)
  }
  static func key(_ name: String, _ type: ColumnType = .text) -> Column {
    Column(name: name, type: type, fallback: nil, primaryKey: true)
  }

  var definition: String {
    var sql = "\(name) \(type.rawValue)"
    if primaryKey { sql += " PRIMARY KEY NOT NULL" }
    if let fallback { sql += " NOT NULL DEFAULT \(fallback.literal)" }
    return sql
  }
}

/// A column that names a row of another table that this row belongs to.
/// When that row is deleted, this one goes too, and a late copy of this one
/// is not accepted. The writer does it in code, in the same transaction.
public struct Parent: Sendable {
  public let column: String
  public let table: String
}

public struct Table: Sendable {
  public let name: String
  public let rule: SyncRule
  /// The table's own columns. Synced tables also get the standard ones.
  public let columns: [Column]
  public let parents: [Parent]
  /// For a table whose `id` is a natural key rather than generated, the
  /// columns that make up that key. Such a row is never deleted: unsetting it
  /// clears its other columns with a new stamp, so it can be set again.
  let naturalKey: [String]?
  let indexes: [[String]]
  /// For a local table worked out from other tables, fills it when it is
  /// created, as SQLite fills an index.
  let build: (@Sendable (Connection) throws -> Void)?

  init(_ name: String, _ rule: SyncRule, _ columns: [Column], parents: [Parent] = [], naturalKey: [String]? = nil,
       indexes: [[String]] = [], build: (@Sendable (Connection) throws -> Void)? = nil) {
    self.name = name
    self.rule = rule
    self.columns = columns
    self.parents = parents
    self.naturalKey = naturalKey
    self.indexes = indexes
    self.build = build
  }

  public var synced: Bool { rule != .local }

  var keepsLoser: Bool {
    if case .newestWinsKeepLoser = rule { true } else { false }
  }

  /// `id`, `stamp`, `changed` and `deleted` on every synced row.
  static let standardColumns: Set<String> = ["id", "stamp", "changed", "deleted"]

  var allColumns: [Column] {
    guard synced else { return columns }
    return [.key("id"), .text("stamp", ""), .integer("changed", 0), .integer("deleted", 0)] + columns
  }

  var allIndexes: [[String]] {
    (synced ? [["changed"]] : []) + parents.map { [$0.column] } + indexes
  }

  var createSQL: String {
    "CREATE TABLE \(name) (\(allColumns.map(\.definition).joined(separator: ", ")))"
  }
}

extension SQLValue {
  /// The value as an SQL literal, for DEFAULT clauses.
  var literal: String {
    switch self {
    case .null: "NULL"
    case .integer(let value): String(value)
    case .real(let value): String(value)
    case .text(let value): "'\(value.replacingOccurrences(of: "'", with: "''"))'"
    case .blob(let value): "X'\(value.map { String(format: "%02x", $0) }.joined())'"
    }
  }
}

/// The whole library, declared once. At open the file is compared with this
/// and whatever is missing is added. There is no schema counter.
public enum Schema {
  public static let tables: [Table] = [
    // Newest write wins.
    Table("machines", .newestWins, [
      .text("name", ""),
      // "mac" or "linux", or "iphone" or "ipad" for a device.
      .text("platform", "mac"),
      // Sealed secrets for this machine are sealed with this key.
      .text("public_key"),
      .integer("created_at", 0),
      // A Linux machine installed from a Mac: the SSH host and user given at
      // install, which every later SSH action on it reuses exactly.
      .text("ssh_host", ""),
      .text("ssh_user", ""),
    ]),
    Table("vault", .newestWins, [
      .text("url", ""), .text("title", ""), .text("note", ""), .integer("saved_at", 0),
      .text("digest", ""), .text("file_name", ""), .text("mime_type", ""), .integer("size", 0),
    ], indexes: [["deleted", "saved_at", "id"], ["url"], ["digest"]]),
    Table("sessions", .newestWins, [
      .text("machine_id", ""),
      .text("runtime", ""),
      // The name the chat started with. Later names sync independently.
      .text("title", ""),
      .text("folder_id"),
      // Where the runtime works on the owning machine.
      .text("directory", ""),
      // The last model, thinking level, permission mode and speed chosen.
      .text("model"),
      .text("thinking"),
      .text("permission"),
      .text("speed"),
      .integer("archived", 0),
      // When it was last moved to Trash.
      .integer("archived_at", 0),
      .integer("pinned", 0),
      // The newest item the person has seen, by its `created_at`.
      .integer("read_at", 0),
      // The newest item when the person settled it, by its `created_at`; a
      // newer item brings it back. 0 when it is not settled.
      .integer("settled_at", 0),
      // Clock stamp of the settle action, independent of the item's age.
      .text("settled_order", ""),
      // Its place among those pinned in the Inbox, apart from `pinned`, which is
      // its pin in its project. Settling clears it.
      .integer("inbox_pinned", 0),
      .text("goal"),
      // The tool groups it may use, as a JSON array; null follows the defaults.
      .text("tools"),
      .integer("created_at", 0),
      // The manager. Only subagent links participate in the tree.
      .text("parent_id"),
      .integer("independent", 0),
      // Immediate parent whose Trash action archived this session.
      .text("archived_by"),
      // Only explicit tree deletions set this on the tombstone.
      .integer("tree_deleted", 0),
      // Whether its parent is woken when a turn the parent asked for ends.
      .integer("parent_wakes", 0),
      // The scheduled task that started it.
      .text("schedule_id"),
    ], parents: [Parent(column: "machine_id", table: "machines")], indexes: [["parent_id"]]),
    // One row per source and chat (SessionTitle), so a rename and a title
    // the owner generates while the person is offline both reach every copy.
    Table("session_titles", .newestWins, [
      .text("session_id", ""),
      .text("title", ""),
    ], parents: [Parent(column: "session_id", table: "sessions")]),
    // A channel's thread the person deleted; `id` is `<channel>:<conversation>`. Its machine saves
    // it. Not the thread's session, which is another on each machine the channel moves to. It stays
    // when the channel is purged, so a copy a machine that was away still has does not return.
    Table("deleted_channel_threads", .newestWins, [
      .integer("deleted_at", 0),
    ]),
    // A project: one name in the sidebar, linked to a folder on each of its devices.
    Table("projects", .newestWins, [
      .text("name", ""),
      .integer("pinned", 0),
      // Order in the sidebar, lowest first.
      .integer("position", 0),
      // The device new chats start on while it is online; null for its first.
      .text("default_machine_id"),
      // The project a device was unlinked from to make this one, and the folders
      // the unlink left there, as a JSON array of ids.
      .text("split_from"),
      .text("split_kept", "[]"),
      .integer("created_at", 0),
    ]),
    // A project that joined another; `id` is its id. It is no longer shown, and its
    // folders, notes and apps, even those filed in it by a machine that has not synced
    // the join, are read as in `target`, the project it joined, until that is removed.
    // A row of its own, so no edit of the project or its folders can undo it.
    Table("project_joins", .newestWins, [
      .text("target", ""),
      .integer("joined_at", 0),
    ]),
    // A folder: a directory on one machine, in one project.
    Table("folders", .newestWins, [
      .text("machine_id", ""),
      .text("project_id", ""),
      .text("path", ""),
      // The server made the directory, so deleting the folder may delete it.
      .integer("managed", 0),
      // When it joined its project; the project's devices go in that order.
      .integer("linked_at", 0),
      // When it was chosen for new chats on its machine; the newest of a
      // project's folders there is its current one. 0 when never chosen.
      .integer("chosen_at", 0),
      .integer("created_at", 0),
    ], parents: [Parent(column: "machine_id", table: "machines"), Parent(column: "project_id", table: "projects")]),
    // The other directories on a folder's machine its agents may use; `id` is the
    // folder's. A row of its own, so editing them never undoes a move of the folder.
    Table("folder_references", .newestWins, [
      .text("folder_id", ""),
      // Absolute paths, as a JSON array.
      .text("directories", "[]"),
    ], parents: [Parent(column: "folder_id", table: "folders")]),
    // `id` is the setting's key, so two machines setting one key write one row.
    Table("settings", .newestWins, [
      .text("value", "null"),
    ], naturalKey: []),
    // Scheduled tasks, timers and wake-ups. A timer or wake-up belongs to its
    // session's machine, which alone writes and fires it. One of a channel's chat
    // belongs to the channel: the machine that runs the channel fires it, and any
    // machine may write it. A task belongs to its
    // project: any machine may write it, and it runs on its preferred device while
    // that is online, else on the project's first online device. What a machine
    // has worked out about firing is local (`schedule_state`); a task's runs are
    // `schedule_runs`.
    Table("schedules", .newestWins, [
      // A timer's or wake-up's machine; empty for a task and for a channel's.
      .text("machine_id", ""),
      // "task", "timer" or "wakeUp".
      .text("kind", ""),
      .text("title", ""),
      .text("details", ""),
      .text("prompt", ""),
      .text("session_id"),
      .integer("new_session", 0),
      // A task's project, whose current folder on the running device its session uses.
      .text("project_id"),
      // The device a task runs on while it is online.
      .text("preferred_machine_id"),
      .text("runtime"),
      .text("directory"),
      .text("model"),
      .text("thinking"),
      .text("permission"),
      .integer("starts_at"),
      .text("time_zone", ""),
      // `Recurrence` as JSON.
      .text("recurrence"),
      // Excluded occurrence indexes, as a JSON array.
      .text("excluded", "[]"),
      .integer("enabled", 1),
      .text("created_by"),
      .text("edited_by"),
      .integer("edited_at"),
      .integer("created_at", 0),
    ], parents: [Parent(column: "machine_id", table: "machines")]),
    // The latest run of a task, written by the machine that ran it; `id` is the task's.
    // Every machine reads it, so an occurrence one device ran is not run by another.
    Table("schedule_runs", .newestWins, [
      .text("schedule_id", ""),
      // The scheduled time of the occurrence, and when it ran.
      .integer("due_at", 0),
      .integer("ran_at", 0),
      .text("machine_id", ""),
      // The session it went to.
      .text("session_id"),
      // Why it failed.
      .text("error"),
    ], parents: [Parent(column: "schedule_id", table: "schedules")]),
    // One stable provider id. Changing the key selects a new set of sealed
    // copies. Catalog discovery and the person's overrides never write it.
    Table("model_servers", .newestWins, [
      .text("url", ""), .text("key_id", ""),
    ]),
    Table("model_server_keys", .newestWins, [
      .text("server_id", ""), .text("machine_id", ""), .text("key_stamp", ""), .blob("sealed"),
    ], parents: [Parent(column: "server_id", table: "model_servers"), Parent(column: "machine_id", table: "machines")]),
    Table("model_catalogs", .newestWins, [
      .text("server_id", ""), .blob("catalog"),
    ], parents: [Parent(column: "server_id", table: "model_servers")]),
    Table("model_limits", .newestWins, [
      .text("server_id", ""), .text("model", ""), .text("kind", ""), .integer("tokens"),
    ], parents: [Parent(column: "server_id", table: "model_servers")]),
    // One API key sealed for one machine. `id` is `name:machine_id`, so
    // sealing the same key twice for a machine writes one row.
    Table("sealed_secrets", .newestWins, [
      .text("name", ""),
      .text("machine_id", ""),
      .blob("sealed"),
    ], parents: [Parent(column: "machine_id", table: "machines")], naturalKey: ["name", "machine_id"]),
    // One tab of the in-app browser, which every Mac shows. `machine_id` is
    // the machine whose loopback its localhost is; `shown_on` the Mac whose
    // page last reported its address.
    Table("browser_tabs", .newestWins, [
      .text("url", ""),
      .text("title", ""),
      .text("machine_id", ""),
      .text("session_id"),
      .text("shown_on", ""),
      .integer("opened_at", 0),
    ], parents: [Parent(column: "machine_id", table: "machines")]),
    // One browser cookie sealed for one Mac, as a sealed secret is. `name` is
    // a digest of its domain, path and name.
    Table("browser_cookies", .newestWins, [
      .text("name", ""),
      .text("machine_id", ""),
      .blob("sealed"),
    ], parents: [Parent(column: "machine_id", table: "machines")], naturalKey: ["name", "machine_id"]),
    // A database's description and its latest published copy, by digest.
    Table("databases", .newestWins, [
      .text("machine_id", ""),
      .text("name", ""),
      .text("description", ""),
      .text("copy_digest"),
      .integer("copy_size"),
      .integer("copied_at"),
      .integer("created_at", 0),
    ], parents: [Parent(column: "machine_id", table: "machines")]),
    // The channels, as their host's runtime reports them, so any machine
    // can list them and read their chats while the host is away.
    // `id` is the channel's own identifier; `machine_id` is the host.
    Table("channels", .newestWins, [
      .text("machine_id", ""),
      .text("name", ""),
      // Deleted in the runtime but restorable there.
      .integer("trashed", 0),
      .integer("created_at", 0),
    ], parents: [Parent(column: "machine_id", table: "machines")]),
    // Which channel conversation a session holds. `id` is the
    // session's identifier.
    Table("channel_chats", .newestWins, [
      .text("session_id", ""),
      .text("channel_id", ""),
      // The runtime's conversation.
      .integer("conversation_id", 0),
      // "main" or "thread".
      .text("kind", ""),
      .integer("parent_conversation_id"),
    ], parents: [Parent(column: "session_id", table: "sessions")]),

    // A pull request linked to a chat, or a GitHub Actions run it watches;
    // `id` is a digest of the chat and the pull request or run, so every
    // detection of one link writes one row. Only the chat's machine writes
    // it: it reads them with its own `gh` and saves what it read, and what
    // the chat was told of one it watches in the same write as the notice
    // that told it. A move hands them over with the chat.
    Table("pull_requests", .newestWins, [
      .text("session_id", ""),
      .text("machine_id", ""),
      // "pullRequest" or "run".
      .text("kind", "pullRequest"),
      .text("url", ""),
      // `owner/name`.
      .text("repository", ""),
      // The pull request's number, or the run's id.
      .integer("number", 0),
      .integer("watching", 0),
      .integer("linked_at", 0),
      // What was last read (`PullRequestRead`); `read_at` is when it was first read, 0 before.
      .text("title", ""),
      .text("state", "open"),
      .text("head", ""),
      .text("base", ""),
      // "", "pending", "passing" or "failing".
      .text("checks", ""),
      // The failing checks, and the newest comments and reviews by others, as JSON arrays.
      .text("failing", "[]"),
      .integer("conflict", 0),
      .text("remarks", "[]"),
      .text("merged_by", ""),
      .text("merge_commit", ""),
      .integer("read_at", 0),
      // What the chat was told while it watches: 0 in `told` until the
      // watch's first read is recorded, then the head, the failing checks,
      // the conflict, all checks passing, the newest comment told of (ms), and how many
      // wakes in a row told of comments alone.
      .integer("told", 0),
      .text("told_head", ""),
      .text("told_failing", "[]"),
      .integer("told_conflict", 0),
      .integer("told_passed", 0),
      .integer("told_remarks", 0),
      .integer("quiet_wakes", 0),
      // The chat's agent merged or closed it, so no news of that wakes it.
      .integer("closed_by_agent", 0),
    ], parents: [Parent(column: "session_id", table: "sessions")], indexes: [["machine_id"]]),

    // Newest write wins, loser kept: notes and apps.
    Table("artifacts", .newestWinsKeepLoser(history: "artifact_versions"), [
      .text("kind", ""),
      .text("title", ""),
      .text("project_id"),
      // The document, including an app's saved state.
      .text("body", ""),
      // One line under the title, taken from the document when it is written.
      .text("preview", ""),
      .integer("pinned", 0),
      // In the Trash; deleting it for good deletes the row.
      .integer("trashed", 0),
      .integer("created_at", 0),
      // What this version had seen: each machine's identifier and the latest
      // stamp of that machine's included in it, as a JSON object with sorted
      // keys. The writer keeps it; a write's own values for it are ignored.
      .text("seen", "{}"),
    ]),

    // Append-only.
    // `id` is `artifact_id:version_stamp`, so every machine that saves the
    // same loser saves the same row.
    Table("artifact_versions", .appendOnly, [
      .text("artifact_id", ""),
      .text("version_stamp", ""),
      .text("kind", ""),
      .text("title", ""),
      .text("body", ""),
      .text("preview", ""),
      .integer("pinned", 0),
      .integer("trashed", 0),
      // Why it was saved: "conflict", "checkpoint" or "restore".
      .text("reason", "conflict"),
      .integer("saved_at", 0),
    ], parents: [Parent(column: "artifact_id", table: "artifacts")]),
    Table("session_items", .appendOnly, [
      .text("session_id", ""),
      .integer("sequence", 0),
      .text("kind", ""),
      // The item's content as JSON (`ItemContent`).
      .text("body", ""),
      // Who said it, as JSON (`ItemAuthor`), in a chat with several speakers.
      .text("author"),
      .integer("created_at", 0),
    ], parents: [Parent(column: "session_id", table: "sessions")], indexes: [["session_id", "sequence"]]),
    // Usage read from each runtime's own record (Codex, Claude Code, Grok
    // Build, OpenCode, the Pi CLI, Pi Durable, channels): one row per machine, harness session,
    // model, hour and whether the history says Woven Matter made it, holding
    // the sums of that machine's `usage_responses` in the group. Only the
    // owning machine writes its rows, and rewrites one whenever its sums
    // change; a row is never deleted.
    Table("usage_hours", .newestWins, [
      .text("machine_id", ""),
      // The Woven Matter session, when the usage was one.
      .text("session_id"),
      // The harness's own session identifier.
      .text("native_session", ""),
      // Made inside Woven Matter: the history says so, or the session is one.
      .integer("woven", 0),
      .text("runtime", ""),
      .text("model", ""),
      // The start of the hour, in ms.
      .integer("hour", 0),
      .integer("input_tokens", 0),
      .integer("output_tokens", 0),
      .integer("cache_read_tokens", 0),
      .integer("cache_write_tokens", 0),
      .real("cost", 0),
      .integer("requests", 0),
      // The newest response the row counts.
      .integer("recorded_at", 0),
    ], indexes: [["recorded_at"]]),
    Table("dictation_history", .appendOnly, [
      .text("machine_id", ""),
      .text("text", ""),
      .real("duration", 0),
      .text("audio_digest"),
      .integer("recorded_at", 0),
    ], indexes: [["recorded_at"]]),

    // Never syncs.
    // One row: this machine's identifier, its clock and its `changed` counter.
    // `removed` is set when another machine removed this one; at the next
    // start the library is erased and begins again.
    Table("this_machine", .local, [
      .key("id"),
      .text("clock", ""),
      .integer("changed", 0),
      .integer("removed", 0),
    ]),
    // How far this library has received each other machine's rows, and when
    // it last did.
    Table("sync_cursors", .local, [
      .key("machine_id"),
      .integer("received", 0),
      .integer("received_at"),
    ]),
    // A checkout stays on its computer while a chat runs on a phone.
    // Only this computer can supply a path to reopen when the chat returns.
    Table("session_checkouts", .local, [
      .key("session_id"),
      .text("folder_id", ""),
      .text("directory", ""),
    ]),
    // The runtime's own handle for each session this machine owns: the
    // native session of the harness the chat runs on now.
    Table("native_sessions", .local, [
      .key("session_id"),
      .text("runtime", ""),
      .text("handle", ""),
      // The runtime said the native session no longer exists.
      .integer("gone", 0),
      // The person continued the chat after its native session was lost: the
      // next one opened is new, and its first turn is told where the
      // conversation so far is saved.
      .integer("continued", 0),
      // It was continued because the chat moved to another folder or
      // machine, which its first turn is told.
      .text("moved", ""),
      // A turn is running. Still set at start, the server stopped mid-turn.
      .integer("turn_running", 0),
      // NULL while this native session is level with the chat: it was given
      // or made every item. Else the highest item it has (0: none), and the
      // next turn gives it what came after, other than notices: it is new
      // (`fresh`), the chat went on with another harness, or a turn has not
      // yet said anything. A turn sets it to the item before its message as
      // it begins, its first output levels it, and so does an end that is
      // not a failure or a stop; one that fails, is stopped, or never ends
      // (the server stopped) leaves it there, so the next turn gives that
      // message again.
      .integer("seen"),
      // It has taken no part in the chat yet: a continued or moved chat's
      // new one, or one of a harness the chat switched to, until it has every
      // item before a turn's message. Losing it loses nothing, so it is
      // replaced unasked, and its first turn is told why it is new.
      .integer("fresh", 0),
      // The running turn hands it what it missed and has said nothing yet.
      // Still set at start with `turn_running`, whether it took that is not
      // known, so the chat goes on in a new native session. A turn that hands
      // nothing over is given its message again instead (`seen`).
      .integer("handoff_pending", 0),
      .integer("updated_at", 0),
    ], indexes: [["runtime", "handle"]]),
    // Native sessions a session had before: the one of each harness the
    // chat switched away from, which it picks up again when it switches back
    // (`resumable`, at most one per harness, with the highest item it had and
    // what it ran with), and those the runtime lost, a move left behind or
    // the chat took up again. All stay, so their usage stays filed under the
    // session.
    Table("earlier_native_sessions", .local, [
      .text("session_id", ""),
      .text("runtime", ""),
      .text("handle", ""),
      .integer("resumable", 0),
      .integer("seen", 0),
      .text("model", ""),
      .text("thinking", ""),
      .text("permission", ""),
    ], indexes: [["runtime", "handle"], ["session_id"]]),
    // How far the channels runtime's finished entries are saved here: "channel:<id>"
    // for a channel's conversations. Kept by the library,
    // not the channels' folder, so a channel moved to another machine saves its
    // history again there, in sessions that machine owns.
    Table("channel_checkpoints", .local, [
      .key("key"),
      .integer("entry", 0),
    ]),
    // How far this machine's harness histories have been read, by a digest
    // of the file's path (paths never enter the library): the bytes read, the
    // file's size and change time when read, its identity (a digest of its
    // first line), a digest of the bytes just before the position (empty:
    // the position is not trusted and the history is read from the start),
    // and the reader's state at that point as JSON. `interrupted` counts the
    // reads begun and never finished in a row: the process ended while it
    // was open. `passed_over` is when a history that could not be read was
    // last set aside, in ms.
    Table("usage_sources", .local, [
      .key("id"),
      .integer("offset", 0),
      .integer("size", 0),
      .integer("modified", 0),
      .text("identity", ""),
      .text("boundary", ""),
      .text("state", ""),
      .integer("interrupted", 0),
      .integer("passed_over", 0),
    ]),
    // Every model response read from this machine's harness histories, by
    // the harness's own identifier, kept for good so a response read again
    // from any copy of any history counts once. `usage_hours` is summed
    // from it.
    Table("usage_responses", .local, [
      .key("id"),
      .text("runtime", ""),
      .text("native_session", ""),
      // The history itself says Woven Matter made it.
      .integer("woven", 0),
      .text("model", ""),
      .integer("at", 0),
      .integer("input_tokens", 0),
      .integer("output_tokens", 0),
      .integer("cache_read_tokens", 0),
      .integer("cache_write_tokens", 0),
      .real("cost", 0),
      .integer("requests", 1),
      // What the history shows here is a response counted under another
      // identifier: this one counts nothing.
      .integer("restated", 0),
    ], indexes: [["runtime", "native_session", "model", "woven", "at"]]),
    // What this machine's scheduler has worked out and fired of each entry it may
    // fire: its own timers and wake-ups, and every task. `session_id` is the session
    // this machine's runs of a task that continues one session go to.
    // `stamp` is the entry's stamp `next_fire_at` was worked out from.
    Table("schedule_state", .local, [
      .key("schedule_id"),
      .text("stamp", ""),
      .integer("next_fire_at"),
      // The scheduled time of the occurrence last fired, and when it fired.
      .integer("last_fired_at"),
      .integer("fired_at"),
      // The latest occurrence of a task another machine claimed from this one.
      .integer("yielded_at"),
      .text("session_id"),
      .text("error"),
    ]),
    // What anonymous usage statistics keep on this machine: when each
    // rate-limited signal was last attempted (`signal:<event>`, in ms) and
    // the release this server last ran (`version`).
    Table("analytics", .local, [
      .key("key"),
      .text("value", ""),
    ]),
    // The Library's index of the links, images and files in messages, worked
    // out from `session_items` by the writer as it writes them (`LibraryIndex`).
    // `id` is `session_item_id:index`.
    Table(LibraryIndex.table, .local, [
      .key("id"),
      .text("session_id", ""),
      .text("session_item_id", ""),
      .integer("sequence", 0),
      // The person sent it; otherwise an agent or channel sent it to them.
      .integer("from_person", 0),
      // "link", "image" or "file".
      .text("kind", ""),
      .text("title", ""),
      // A link's address.
      .text("url"),
      // An image's or file's `Attachment` as JSON.
      .text("attachment"),
      .integer("sent_at", 0),
    ], indexes: [["session_item_id"], ["session_id"], ["sent_at"]], build: LibraryIndex.build),
    // Local captures merged into an existing Vault item have no row of
    // their own. Keep only their IDs so a retried delivery stays a no-op.
    Table("vault_receipts", .local, [.key("id")]),
    // The content store's index: files this machine holds, by digest.
    Table("files", .local, [
      .key("digest"),
      .integer("size", 0),
      .integer("added_at", 0),
    ]),
  ]

  static let byName: [String: Table] = Dictionary(uniqueKeysWithValues: tables.map { ($0.name, $0) })
  public static let synced: [Table] = tables.filter(\.synced)

  /// What syncs, as one digest: each synced table with its rule and its
  /// columns' names and types. Libraries of the same shape sync whatever
  /// their app releases; libraries of different shapes do not.
  public static let shape: String = {
    let text = synced.sorted { $0.name < $1.name }.map { table in
      "\(table.name) \(table.rule): " + table.allColumns.map { "\($0.name) \($0.type.rawValue)" }.sorted().joined(separator: ", ")
    }.joined(separator: "\n")
    return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }()

  /// Brings the file up to the declaration: creates missing tables, adds
  /// missing columns and indexes. Changes only what
  /// `ChannelsConversion.convertLibrary`, `convertFolders` and
  /// `convertPagesAndSheets` find, and drops the mark by which earlier
  /// releases settled a chat for its pull request.
  static func apply(to connection: Connection) throws {
    try ChannelsConversion.convertLibrary(connection)
    for table in tables {
      let existing = Set(try connection.query("SELECT name FROM pragma_table_info(?)", [.text(table.name)])
        .compactMap { $0.text("name") })
      if existing.isEmpty {
        try connection.execute(table.createSQL)
        try table.build?(connection)
      } else {
        for column in table.allColumns where !existing.contains(column.name) {
          try connection.execute("ALTER TABLE \(table.name) ADD COLUMN \(column.definition)")
        }
      }
      for columns in table.allIndexes {
        let name = ([table.name] + columns).joined(separator: "_")
        try connection.execute("CREATE INDEX IF NOT EXISTS \(name) ON \(table.name) (\(columns.joined(separator: ", ")))")
      }
    }
    if try !connection.query("SELECT 1 FROM pragma_table_info('pull_requests') WHERE name = 'settles'").isEmpty {
      try connection.execute("ALTER TABLE pull_requests DROP COLUMN settles")
    }
    try convertFolders(connection)
    try convertPagesAndSheets(connection)
  }

  /// Earlier releases had no projects: each machine's folders were in the sidebar
  /// themselves, with their own name, pin and place, and notes and scheduled tasks
  /// named a folder. Each folder becomes a project of its own with the folder's id,
  /// stamp and counter, so every library makes the same rows from the same folder,
  /// whatever it had synced, and later writes sync over them as usual. Notes and apps
  /// go to their folder's project, and a scheduled task to its folder's project,
  /// preferring the machine it ran on. Every row it writes is given a new `changed`,
  /// so each other machine pulls them again past its cursor, and none shares a
  /// counter that a page could end between.
  static func convertFolders(_ connection: Connection) throws {
    func has(_ table: String, _ column: String) throws -> Bool {
      try !connection.query("SELECT 1 FROM pragma_table_info(?) WHERE name = ?", [.text(table), .text(column)]).isEmpty
    }
    guard try has("folders", "name") else { return }
    try connection.execute("BEGIN IMMEDIATE")
    do {
      try connection.execute("""
        INSERT OR IGNORE INTO projects (id, stamp, changed, deleted, name, pinned, position, created_at)
        SELECT id, stamp, changed, deleted,
          CASE deleted WHEN 0 THEN COALESCE(name, '') ELSE '' END,
          CASE deleted WHEN 0 THEN COALESCE(pinned, 0) ELSE 0 END,
          CASE deleted WHEN 0 THEN COALESCE(position, 0) ELSE 0 END,
          CASE deleted WHEN 0 THEN COALESCE(created_at, 0) ELSE 0 END
        FROM folders WHERE project_id = ''
        """)
      try connection.execute("""
        UPDATE folders SET project_id = id, linked_at = created_at, chosen_at = created_at
        WHERE project_id = '' AND deleted = 0
        """)
      // Every live folder gets its row, even with none, so a list cleared on one machine
      // wins over one another machine still had.
      if try has("folders", "other_directories") {
        try connection.execute("""
          INSERT OR IGNORE INTO folder_references (id, stamp, changed, deleted, folder_id, directories)
          SELECT id, stamp, changed, 0, id, CASE other_directories WHEN '' THEN '[]' ELSE other_directories END
          FROM folders WHERE deleted = 0
          """)
      }
      var moved: [(table: String, id: String)] = []
      if try has("artifacts", "folder_id") {
        let filter = "project_id IS NULL AND folder_id IS NOT NULL"
        moved += try connection.query("SELECT id FROM artifacts WHERE \(filter)").compactMap { $0.text("id") }.map { ("artifacts", $0) }
        try connection.execute("UPDATE artifacts SET project_id = folder_id WHERE \(filter)")
      }
      if try has("schedules", "folder_id") {
        // The folder's id, whether or not this library holds the folder: every library writes the same.
        let filter = "kind = 'task' AND deleted = 0"
        moved += try connection.query("SELECT id FROM schedules WHERE \(filter)").compactMap { $0.text("id") }.map { ("schedules", $0) }
        try connection.execute("""
          UPDATE schedules SET project_id = folder_id, preferred_machine_id = machine_id, machine_id = '' WHERE \(filter)
          """)
      }
      var touched: [(table: String, id: String)] = []
      for table in ["projects", "folders", "folder_references"] {
        touched += try connection.query("SELECT id FROM \(table) ORDER BY changed, id").compactMap { $0.text("id") }.map { (table, $0) }
      }
      if var counter = try connection.query("SELECT changed FROM this_machine").first?.integer("changed") {
        for row in touched + moved {
          counter += 1
          try connection.run("UPDATE \(row.table) SET changed = ? WHERE id = ?", [.integer(counter), .text(row.id)])
        }
        try connection.run("UPDATE this_machine SET changed = ?", [.integer(counter)])
      }
      for (table, column) in [("folders", "name"), ("folders", "pinned"), ("folders", "position"),
                              ("folders", "other_directories"), ("artifacts", "folder_id"), ("schedules", "folder_id")]
      where try has(table, column) {
        for index in try connection.query("SELECT DISTINCT il.name FROM pragma_index_list(?) il, pragma_index_info(il.name) ii WHERE ii.name = ?",
                                          [.text(table), .text(column)]).compactMap({ $0.text("name") }) {
          try connection.execute("DROP INDEX IF EXISTS \(index)")
        }
        try connection.execute("ALTER TABLE \(table) DROP COLUMN \(column)")
      }
      try connection.execute("COMMIT")
    } catch {
      try? connection.execute("ROLLBACK")
      throw error
    }
  }
}
