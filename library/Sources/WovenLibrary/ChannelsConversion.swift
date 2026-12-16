import Foundation
import WovenProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Earlier releases called channels "bots", and so did their tables, identifiers,
// settings, stored JSON and folders. This file brings what they saved to the
// channels' names, and nothing else in Woven Matter knows the earlier names.
//
// Each part finds the earlier shape by those names and does nothing when there is
// none, so it runs at every start. Each change to a database is one transaction,
// and each change to a folder one rename made after what is in it was converted,
// so a conversion stopped at any point goes on from there at the next start.
// Nothing here changes a row's `stamp` or `changed`: every machine converts the
// rows it holds alike, and libraries converted apart are the same.

/// Converts what earlier releases saved under the channels' earlier name.
public enum ChannelsConversion {
  // MARK: The library

  /// The library's earlier tables, identifiers, settings and usage records.
  /// `Schema.apply` calls it before it adds what the declaration has.
  static func convertLibrary(_ connection: Connection) throws {
    let tables = try tableNames(connection)
    guard !tables.isDisjoint(with: ["bots", "bot_chats", "bot_checkpoints"]) else { return }
    try connection.transaction {
      try convertLibraryTables(connection, tables)
      try convertUsage(connection)
      try convertPullRequests(connection)
      try convertSessionIdentifiers(connection)
      try convertRuntimeNames(connection)
      try convertAuthors(connection)
      try convertSettings(connection)
    }
  }

  private static func convertLibraryTables(_ connection: Connection, _ tables: Set<String>) throws {
    if tables.contains("bots") {
      // `kind` told a fixed Admin Bot apart; `manager`, `manager_id` and `orchestrator` held teams.
      for column in ["kind", "manager", "manager_id", "orchestrator"] where try has(connection, "bots", column) {
        for index in try indexes(connection, on: "bots", column: column) { try connection.execute("DROP INDEX \(quoted(index))") }
        try connection.execute("ALTER TABLE bots DROP COLUMN \(column)")
      }
    }
    for (old, new) in [("bots", "channels"), ("bot_chats", "channel_chats"), ("bot_checkpoints", "channel_checkpoints")]
    where tables.contains(old) {
      // Its indexes are named after it: the declaration makes them again under the new name.
      for index in try namedIndexes(connection, on: old) { try connection.execute("DROP INDEX \(quoted(index))") }
      if try has(connection, old, "bot_id") { try connection.execute("ALTER TABLE \(old) RENAME COLUMN bot_id TO channel_id") }
      if tables.contains(new) {
        // Both, after an earlier release ran on a converted library: one table of the newest rows.
        let columns = try self.columns(connection, old).intersection(try self.columns(connection, new)).sorted()
        let list = columns.map(quoted).joined(separator: ", ")
        if columns.contains("stamp") {
          try connection.execute("""
            DELETE FROM \(new) WHERE id IN (SELECT o.id FROM \(old) o JOIN \(new) n ON n.id = o.id WHERE o.stamp > n.stamp)
            """)
          try connection.execute("INSERT OR IGNORE INTO \(new) (\(list)) SELECT \(list) FROM \(old)")
        } else {
          try connection.execute("""
            INSERT INTO \(new) (\(list)) SELECT \(list) FROM \(old) WHERE true
            ON CONFLICT(key) DO UPDATE SET entry = MAX(entry, excluded.entry)
            """)
        }
        try connection.execute("DROP TABLE \(old)")
      } else {
        try connection.execute("ALTER TABLE \(old) RENAME TO \(new)")
      }
    }
  }

  /// Columns that hold a session's identifier, or one made from it; a
  /// channel's session identifiers began `bot:`, and checkpoint keys too.
  private static let sessionColumns: Set<String> = ["id", "key", "session_id", "parent_id", "archived_by",
                                                     "created_by", "edited_by", "session_item_id"]

  private static func convertSessionIdentifiers(_ connection: Connection) throws {
    for table in try tableNames(connection).sorted() where !table.hasPrefix("sqlite_") {
      let info = try connection.query("SELECT name, pk FROM pragma_table_info(?)", [.text(table)])
      let stamped = info.contains { $0.text("name") == "stamp" }
      for row in info {
        guard let column = row.text("name"), sessionColumns.contains(column) else { continue }
        try renamePrefix(connection, table, column, key: (row.integer("pk") ?? 0) > 0, stamped: stamped,
                         from: "bot:", to: "channel:")
      }
    }
  }

  /// Gives every value of `column` that begins with `old` the beginning `new`.
  /// In a key column, a row whose new value is taken keeps only the newer of
  /// the two (for a table without stamps, the one already there).
  private static func renamePrefix(_ connection: Connection, _ table: String, _ column: String, key: Bool, stamped: Bool,
                                   from old: String, to new: String) throws {
    let name = quoted(table), field = quoted(column)
    let rest = "substr(\(field), \(old.count + 1))"
    let earlier = "\(field) >= '\(old)' AND \(field) < '\(upperBound(old))'"
    if key {
      if stamped {
        try connection.execute("""
          DELETE FROM \(name) WHERE \(earlier) AND EXISTS
            (SELECT 1 FROM \(name) n WHERE n.\(field) = '\(new)' || \(rest.replacingOccurrences(of: field, with: name + "." + field))
             AND n.stamp >= \(name).stamp)
          """)
        try connection.execute("""
          DELETE FROM \(name) WHERE \(field) >= '\(new)' AND \(field) < '\(upperBound(new))' AND EXISTS
            (SELECT 1 FROM \(name) o WHERE o.\(field) = '\(old)' || substr(\(name).\(field), \(new.count + 1))
             AND o.stamp > \(name).stamp)
          """)
      } else {
        // A checkpoint keeps the furthest of the two.
        if try has(connection, table, "entry") {
          try connection.execute("""
            UPDATE \(name) SET entry = MAX(entry, (SELECT o.entry FROM \(name) o
              WHERE o.\(field) = '\(old)' || substr(\(name).\(field), \(new.count + 1))))
            WHERE \(field) >= '\(new)' AND \(field) < '\(upperBound(new))' AND EXISTS
              (SELECT 1 FROM \(name) o WHERE o.\(field) = '\(old)' || substr(\(name).\(field), \(new.count + 1)))
            """)
        }
        try connection.execute("""
          DELETE FROM \(name) WHERE \(earlier) AND EXISTS
            (SELECT 1 FROM \(name) n WHERE n.\(field) = '\(new)' || \(rest.replacingOccurrences(of: field, with: name + "." + field)))
          """)
      }
    }
    try connection.execute("UPDATE \(name) SET \(field) = '\(new)' || \(rest) WHERE \(earlier)")
  }

  /// The runtime the channels' sessions, usage and native sessions name.
  private static func convertRuntimeNames(_ connection: Connection) throws {
    for table in try tableNames(connection).sorted() where try has(connection, table, "runtime") {
      try connection.execute("UPDATE \(quoted(table)) SET runtime = 'channels' WHERE runtime = 'bots'")
    }
  }

  private static func convertUsage(_ connection: Connection) throws {
    // Each hour's row is named by a digest of its group, the runtime part of it.
    if try has(connection, "usage_hours", "runtime") {
      let rows = try connection.query("SELECT id, machine_id, native_session, model, hour, woven FROM usage_hours WHERE runtime = 'bots'")
      for row in rows {
        guard let id = row.text("id") else { continue }
        func hour(_ runtime: String) -> String {
          UsageHour(runtime: runtime, nativeSession: row.text("native_session") ?? "", model: row.text("model") ?? "",
                    hour: row.integer("hour") ?? 0, woven: row.bool("woven")).id(machine: row.text("machine_id") ?? "")
        }
        // One named some other way keeps its name.
        guard hour("bots") == id else { continue }
        try rekey(connection, "usage_hours", id, to: hour("channels"))
      }
    }
    // A response's identifier begins with its runtime, and one the store names
    // by its place, with the table set's name.
    if try has(connection, "usage_responses", "id") {
      let rows = try connection.query("SELECT id FROM usage_responses WHERE id >= 'bots:' AND id < '\(upperBound("bots:"))'")
      for id in rows.compactMap({ $0.text("id") }) {
        var rest = String(id.dropFirst("bots:".count))
        if let set = tableSet(Substring(rest)), rest.dropFirst(set.count).first == ":" { rest = "channel_" + rest.dropFirst("bot_".count) }
        try rekey(connection, "usage_responses", id, to: "channels:" + rest)
      }
    }
    // How far the store was read: its key is a digest of the runtime, and its
    // place is by table set. A changed entry's digest no longer matches; empty,
    // the reader trusts the entry while it is there.
    if try has(connection, "usage_sources", "state") {
      let old = usageSource("bots", "store"), new = usageSource("channels", "store")
      if let row = try connection.query("SELECT CAST(state AS BLOB) AS state FROM usage_sources WHERE id = ?", [.text(old)]).first {
        if let state = blob(row, "state"), let converted = try? JSONText(state).converted(placeRules), converted != state {
          try connection.run("UPDATE usage_sources SET state = CAST(? AS TEXT) WHERE id = ?", [.blob(Data(converted)), .text(old)])
        }
        try rekey(connection, "usage_sources", old, to: new)
      }
    }
  }

  /// A Pi Durable store's earlier table set name: `bot_` and 32 hex digits.
  private static func tableSet(_ text: Substring) -> Substring? {
    guard text.hasPrefix("bot_") else { return nil }
    let hex = text.dropFirst(4).prefix(32)
    guard hex.count == 32, hex.allSatisfy(\.isHexDigit) else { return nil }
    return text.prefix(36)
  }

  /// The usage scanner's key for a history: the harness and a digest of the key.
  static func usageSource(_ harness: String, _ key: String) -> String {
    harness + ":" + Library.digest(of: Data((harness + "\n" + key).utf8)).prefix(32)
  }

  private static let placeRules: [JSONRule] = [
    JSONRule([.key("entries")], .renameKeys { tablePrefix($0) }),
    JSONRule([.key("documents")], .renameKeys { tablePrefix($0) }),
    JSONRule([.key("entries"), .anyKey, .key("digest")], .value { _ in "" }),
  ]

  private static func tablePrefix(_ name: String) -> String? {
    name.hasPrefix("bot_") ? "channel_" + name.dropFirst("bot_".count) : nil
  }

  /// A link's identifier is a digest of its chat's.
  private static func convertPullRequests(_ connection: Connection) throws {
    guard try has(connection, "pull_requests", "repository") else { return }
    let rows = try connection.query("""
      SELECT id, session_id, kind, repository, number FROM pull_requests WHERE session_id >= 'bot:' AND session_id < 'bot;'
      """)
    for row in rows {
      guard let id = row.text("id"), let session = row.text("session_id"),
            let kind = PullRequestLink.Kind(rawValue: row.text("kind") ?? ""), let repository = row.text("repository") else { continue }
      let number = Int(row.integer("number") ?? 0)
      guard Library.pullRequestID(sessionID: session, kind: kind, repository: repository, number: number) == id else { continue }
      let renamed = "channel:" + session.dropFirst("bot:".count)
      try rekey(connection, "pull_requests", id,
                 to: Library.pullRequestID(sessionID: renamed, kind: kind, repository: repository, number: number))
    }
  }

  /// Who said an item, when a channel did or a chat of one.
  private static func convertAuthors(_ connection: Connection) throws {
    guard try has(connection, "session_items", "author") else { return }
    let rows = try connection.query("""
      SELECT id, CAST(author AS BLOB) AS author FROM session_items WHERE author LIKE '%bot%'
      """)
    for row in rows {
      guard let id = row.text("id"), let author = blob(row, "author"),
            let converted = try? JSONText(author).converted(authorRules), converted != author else { continue }
      try connection.run("UPDATE session_items SET author = CAST(? AS TEXT) WHERE id = ?", [.blob(Data(converted)), .text(id)])
    }
  }

  private static let authorRules: [JSONRule] = [
    JSONRule([], .renameKey("botID", "channelID")),
    JSONRule([], .renameKey("botConversation", "channelConversation")),
    JSONRule([], .renameKey("otherBotChat", "otherChannelChat")),
    JSONRule([.key("sessionID")], .value { $0.hasPrefix("bot:") ? "channel:" + $0.dropFirst("bot:".count) : nil }),
  ]

  /// The channels' settings, and each one's background browser.
  private static func convertSettings(_ connection: Connection) throws {
    guard try has(connection, "settings", "value") else { return }
    let rows = try connection.query("""
      SELECT id FROM settings WHERE (id >= 'bots.' AND id < '\(upperBound("bots."))') OR (id LIKE 'browser.background.%.bot.%')
      """)
    for id in rows.compactMap({ $0.text("id") }) {
      if id.hasPrefix("bots.") {
        try rekey(connection, "settings", id, to: "channels." + id.dropFirst("bots.".count))
        continue
      }
      let parts = id.dropFirst("browser.background.".count).split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
      guard parts.count == 3, parts[1] == "bot" else { continue }
      try rekey(connection, "settings", id, to: "browser.background.\(parts[0]).channel.\(parts[2])")
    }
    for (id, rules) in [("channels.settings", [JSONRule([], .renameKey("bot_to_bot", "channel_to_channel"))]),
                        ("channels.wovenTools", [JSONRule([], .renameKey("botGroups", "channelGroups"))])] {
      guard let row = try connection.query("SELECT CAST(value AS BLOB) AS value FROM settings WHERE id = ?", [.text(id)]).first,
            let value = blob(row, "value"), let converted = try? JSONText(value).converted(rules), converted != value else { continue }
      try connection.run("UPDATE settings SET value = CAST(? AS TEXT) WHERE id = ?", [.blob(Data(converted)), .text(id)])
    }
  }

  /// Gives a row of `table` the identifier `new`. When a row has it already,
  /// the newer of the two stays (for a table without stamps, the one already there).
  private static func rekey(_ connection: Connection, _ table: String, _ old: String, to new: String) throws {
    guard old != new else { return }
    let name = quoted(table)
    let key = try connection.query("SELECT name FROM pragma_table_info(?) WHERE pk > 0", [.text(table)]).first?.text("name") ?? "id"
    let field = quoted(key)
    if try !connection.query("SELECT 1 FROM \(name) WHERE \(field) = ?", [.text(new)]).isEmpty {
      if try has(connection, table, "stamp"),
         try !connection.query("SELECT 1 FROM \(name) o, \(name) n WHERE o.\(field) = ? AND n.\(field) = ? AND o.stamp > n.stamp",
                               [.text(old), .text(new)]).isEmpty {
        try connection.run("DELETE FROM \(name) WHERE \(field) = ?", [.text(new)])
      } else {
        try connection.run("DELETE FROM \(name) WHERE \(field) = ?", [.text(old)])
        return
      }
    }
    try connection.run("UPDATE \(name) SET \(field) = ? WHERE \(field) = ?", [.text(new), .text(old)])
  }

  // MARK: The channels' store

  /// Earlier tables of the channels' store at `path`, and the names its
  /// records keep. Fails while another connection has the store open.
  static func convertStore(at path: String) throws {
    let connection = try Connection(path: path, readOnly: false)
    // Only with no other connection: the earlier runtime is stopped. It folds a
    // write-ahead log into the file, so the store is one file to move.
    let mode = try connection.query("PRAGMA journal_mode = DELETE").first?.text("journal_mode")
    guard mode == "delete" else { throw DatabaseError("The channels' store is in use.") }
    try convertStore(connection)
  }

  static func convertStore(_ connection: Connection) throws {
    let tables = try tableNames(connection)
    guard tables.contains("bot_bots") else { return }
    // So renaming a table renames it where other tables refer to it.
    try connection.execute("PRAGMA foreign_keys = ON")
    try connection.transaction {
      // SQLite keeps an index's name when its table is renamed, and Pi Durable makes
      // a table set's indexes only when its own schema is behind; moving or purging a
      // channel finds its indexes by name. So each is made again with its new name.
      let indexes = try connection.query("""
        SELECT name, sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL AND substr(tbl_name, 1, 4) = 'bot_'
        ORDER BY name
        """).compactMap { row -> (name: String, sql: String)? in
        guard let name = row.text("name"), let sql = row.text("sql") else { return nil }
        return (name, sql)
      }
      for index in indexes { try connection.execute("DROP INDEX \(quoted(index.name))") }
      var renamed: [String] = []
      for table in tables.sorted() where table.hasPrefix("bot_") {
        let new = storeName(table)
        guard !tables.contains(new) else { throw DatabaseError("The channels' store has both \(table) and \(new).") }
        try connection.execute("ALTER TABLE \(quoted(table)) RENAME TO \(quoted(new))")
        renamed.append(new)
      }
      for table in renamed where try has(connection, table, "bot_id") {
        try connection.execute("ALTER TABLE \(quoted(table)) RENAME COLUMN bot_id TO channel_id")
      }
      for index in indexes { try connection.execute(storeSQL(index.sql)) }
      try connection.execute("""
        UPDATE channels SET schema_prefix = 'channel_' || substr(schema_prefix, 5) WHERE substr(schema_prefix, 1, 4) = 'bot_'
        """)
      if try has(connection, "channel_notes", "name") {
        try connection.execute("DELETE FROM channel_notes WHERE name = 'firstBot' AND EXISTS (SELECT 1 FROM channel_notes WHERE name = 'firstChannel')")
        try connection.execute("UPDATE channel_notes SET name = 'firstChannel' WHERE name = 'firstBot'")
      }
      for prefix in try connection.query("SELECT schema_prefix FROM channels ORDER BY id").compactMap({ $0.text("schema_prefix") }) {
        try convertRecords(connection, prefix: prefix)
      }
    }
  }

  /// A table's or index's name in the store, or a column's.
  private static func storeName(_ name: String) -> String {
    if name == "bot_id" { return "channel_id" }
    if name == "bot_bots" { return "channels" }
    if name.hasPrefix("bot_bots_") { return "channels_" + name.dropFirst("bot_bots_".count) }
    if name.hasPrefix("bot_") { return "channel_" + name.dropFirst("bot_".count) }
    return name
  }

  /// An index's SQL with each name in it, bare or quoted, renamed; string
  /// literals stay as they are.
  static func storeSQL(_ sql: String) -> String {
    var result = "", word = ""
    var quote: Character?
    func flush() {
      result += storeName(word)
      word = ""
    }
    for character in sql {
      if let open = quote {
        if character == (open == "[" ? "]" : open) {
          if open == "'" { result.append(character) } else { flush(); result.append(character) }
          quote = nil
        } else if open == "'" {
          result.append(character)
        } else {
          word.append(character)
        }
      } else if character.isLetter || character.isNumber || character == "_" {
        word.append(character)
      } else {
        flush()
        result.append(character)
        if "'\"`[".contains(character) { quote = character }
      }
    }
    flush()
    return result
  }

  /// The names one channel's table set keeps in its records.
  private static func convertRecords(_ connection: Connection, prefix: String) throws {
    let entries = quoted(prefix + "entries"), documents = quoted(prefix + "documents")
    let revisions = quoted(prefix + "document_revisions")
    let tables = try tableNames(connection)
    if tables.contains(prefix + "entries") {
      for row in try connection.query("SELECT id, CAST(record AS BLOB) AS record FROM \(entries) WHERE record LIKE '%bot%'") {
        guard let id = row.integer("id"), let record = blob(row, "record") else { continue }
        let converted = try JSONText(record).converted(entryRules)
        if converted != record {
          try connection.run("UPDATE \(entries) SET record = CAST(? AS TEXT) WHERE id = ?", [.blob(Data(converted)), .integer(id)])
        }
      }
    }
    guard tables.contains(prefix + "documents") else { return }
    for row in try connection.query("SELECT id, kind, CAST(record AS BLOB) AS record FROM \(documents) ORDER BY id") {
      guard let id = row.integer("id"), let kind = row.text("kind"), let record = blob(row, "record") else { continue }
      // The kind as Pi Durable keeps it: bare, or as JSON.
      let bare = kind.hasPrefix("\"") ? String(kind.dropFirst().dropLast()) : kind
      let newKind = documentKind(bare).map { kind.hasPrefix("\"") ? "\"\($0)\"" : $0 } ?? kind
      let converted = try JSONText(record).converted([JSONRule([.key("kind")], .value { documentKind($0) })])
      if newKind != kind || converted != record {
        try connection.run("UPDATE \(documents) SET kind = ?, record = CAST(? AS TEXT) WHERE id = ?",
                           [.text(newKind), .blob(Data(converted)), .integer(id)])
      }
      guard tables.contains(prefix + "document_revisions"), let rules = documentRules[documentKind(bare) ?? bare] else { continue }
      for revision in try connection.query("""
        SELECT seq, kind, CAST(content AS BLOB) AS content FROM \(revisions) WHERE document_id = ? AND content LIKE '%bot%'
        """, [.integer(id)]) {
        guard let seq = revision.integer("seq"), let content = blob(revision, "content") else { continue }
        let text = try JSONText(content)
        let converted = revision.text("kind") == "delta" ? text.convertedDelta(rules) : text.converted(rules)
        if converted != content {
          try connection.run("UPDATE \(revisions) SET content = CAST(? AS TEXT) WHERE document_id = ? AND seq = ?",
                             [.blob(Data(converted)), .integer(id), .integer(seq)])
        }
      }
    }
  }

  private static func documentKind(_ kind: String) -> String? {
    kind.hasPrefix("bot.") ? "channel." + kind.dropFirst("bot.".count) : nil
  }

  /// The API a model message came through.
  private static let apiChange = JSONRule.Change.value { $0 == "bot-claude-agent" ? "channel-claude-agent" : nil }

  /// A model message: the API it came through, and a usage limit or sign-in
  /// failure it ran into.
  private static let messageRules: [JSONRule] = [
    JSONRule([], .renameKey("botLimit", "channelLimit")),
    JSONRule([], .renameKey("botIssue", "channelIssue")),
    JSONRule([.key("api")], apiChange),
  ]

  /// An entry: its kind, the channel a message came from, and its model messages.
  private static let entryRules: [JSONRule] = [
    JSONRule([.key("kind")], .value { documentKind($0) }),
    JSONRule([.key("data")], .renameKey("fromBot", "fromChannel")),
    JSONRule([.key("data"), .key("fromBot")], .renameKey("botId", "channelId")),
  ] + messageRules.map { $0.within([.key("model"), .each]) }

  /// Extensions by name: a subagent's `remove` keeps the tools it was refused.
  private static func extensionName(_ name: String) -> String? {
    name == "bot" ? "channel" : name.hasPrefix("bot-") ? "channel-" + name.dropFirst("bot-".count) : nil
  }

  /// What each kind of document keeps, by its new kind.
  private static let documentRules: [String: [JSONRule]] = [
    "channel.native-context": [JSONRule([.key("active"), .key("route"), .key("api")], apiChange)],
    "pi.agent": [
      JSONRule([.key("extensions"), .each], .value { extensionName($0) }),
      JSONRule([.key("extensions"), .key("add"), .each], .value { extensionName($0) }),
      JSONRule([.key("extensions"), .key("remove"), .each], .value { extensionName($0) }),
    ],
    // Messages waiting for a turn, with the entries they become.
    "pi.inbox": entryRules.map { $0.within([.key("items"), .each, .key("entry")]) },
    // An answer being written.
    "pi.live": messageRules.map { $0.within([.key("generation"), .key("message")]) },
  ]

  // MARK: The data folder

  /// The earlier names in a server's data folder `folder`: the channels' folder
  /// and store, the runtime's folder with a move's markers, and the folders a
  /// move sends and receives through. `stopRuntime` is given the path of the
  /// earlier runtime's config file and stops any process still running with
  /// it, so the store is free. Returns what it left alone, to log. Throws when
  /// it could not finish: the channels must not start until it has.
  public static func convertDataFolder(_ folder: URL, stopRuntime: (String) throws -> Void) throws -> [String] {
    let manager = FileManager.default
    func url(_ name: String) -> URL { folder.appendingPathComponent(name, isDirectory: true) }
    let earlier = ["bots", "bots-runtime", "bots-transfer", "bots-incoming"]
    guard earlier.contains(where: { manager.fileExists(atPath: url($0).path) }) else { return [] }
    var notes: [String] = []
    try stopRuntime(url("bots-runtime").appendingPathComponent("config.json").path)
    // A move's markers, which name the channel it moves.
    for name in ["move-out.json", "move-in.json"] {
      let marker = url("bots-runtime").appendingPathComponent(name)
      // One that cannot be read stays as it is, for the recovery to find so.
      guard let data = manager.contents(atPath: marker.path),
            let converted = try? JSONText([UInt8](data)).converted([JSONRule([], .renameKey("botID", "channelID"))]),
            converted != [UInt8](data) else { continue }
      try replace(marker, with: Data(converted))
    }
    for (old, new) in [("bots-runtime", "channels-runtime"), ("bots-transfer", "channels-transfer"),
                       ("bots-incoming", "channels-incoming")] {
      notes += try move(url(old), to: url(new))
    }
    let store = url("bots")
    if manager.fileExists(atPath: store.path) {
      if manager.fileExists(atPath: url("channels").appendingPathComponent("channels.sqlite").path) {
        notes.append("\(store.path) is left as it is: \(url("channels").path) has the channels' store.")
        return notes
      }
      for name in ["bots.sqlite", "channels.sqlite"] {
        let file = store.appendingPathComponent(name)
        guard manager.fileExists(atPath: file.path) else { continue }
        try convertStore(at: file.path)
        // Its write-ahead log was folded in; what is left beside it is not needed.
        try? manager.removeItem(atPath: file.path + "-shm")
        for suffix in ["-wal", "-journal"] where manager.fileExists(atPath: file.path + suffix) {
          throw DatabaseError("The channels' store at \(file.path) still has a \(suffix) file.")
        }
        if name == "bots.sqlite" {
          if manager.fileExists(atPath: store.appendingPathComponent("channels.sqlite").path) {
            notes.append("\(file.path) is left as it is: channels.sqlite is beside it.")
            continue
          }
          guard rename(file.path, store.appendingPathComponent("channels.sqlite").path) == 0 else {
            throw DatabaseError("Could not rename \(file.path): \(String(cString: strerror(errno))).")
          }
        }
      }
      // The settings earlier releases kept in the folder, read when the library has none.
      let settings = store.appendingPathComponent("settings.json")
      if let data = manager.contents(atPath: settings.path),
         let converted = try? JSONText([UInt8](data)).converted([JSONRule([], .renameKey("bot_to_bot", "channel_to_channel"))]),
         converted != [UInt8](data) {
        try replace(settings, with: Data(converted))
      }
      // The store last: once it is in the channels' folder, the steps above are
      // skipped, so nothing may be left to move after it.
      notes += try move(store, to: url("channels"), last: "channels.sqlite")
    }
    return notes
  }

  /// Moves `old` to `new` in one rename. When `new` is there already, what
  /// `old` has that it lacks moves into it, `last` after the rest, and the
  /// rest stays.
  private static func move(_ old: URL, to new: URL, last: String? = nil) throws -> [String] {
    let manager = FileManager.default
    guard manager.fileExists(atPath: old.path) else { return [] }
    if !manager.fileExists(atPath: new.path) {
      guard rename(old.path, new.path) == 0 else {
        throw DatabaseError("Could not rename \(old.path): \(String(cString: strerror(errno))).")
      }
      return []
    }
    let names = try manager.contentsOfDirectory(atPath: old.path)
    for name in names.filter({ $0 != last }) + names.filter({ $0 == last })
    where !manager.fileExists(atPath: new.appendingPathComponent(name).path) {
      guard rename(old.appendingPathComponent(name).path, new.appendingPathComponent(name).path) == 0 else {
        throw DatabaseError("Could not move \(name) into \(new.path): \(String(cString: strerror(errno))).")
      }
    }
    if (try? manager.contentsOfDirectory(atPath: old.path))?.isEmpty == true {
      try? manager.removeItem(at: old)
      return []
    }
    return ["\(old.path) is left with what \(new.path) has already."]
  }

  /// Writes `data` to `url` in one step.
  private static func replace(_ url: URL, with data: Data) throws {
    let partial = url.appendingPathExtension("partial")
    try data.write(to: partial)
    let mode = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions]
    if let mode { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: partial.path) }
    guard rename(partial.path, url.path) == 0 else {
      throw DatabaseError("Could not save \(url.path): \(String(cString: strerror(errno))).")
    }
  }

  // MARK: Helpers

  private static func tableNames(_ connection: Connection) throws -> Set<String> {
    Set(try connection.query("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.text("name") })
  }

  private static func columns(_ connection: Connection, _ table: String) throws -> Set<String> {
    Set(try connection.query("SELECT name FROM pragma_table_info(?)", [.text(table)]).compactMap { $0.text("name") })
  }

  private static func has(_ connection: Connection, _ table: String, _ column: String) throws -> Bool {
    try !connection.query("SELECT 1 FROM pragma_table_info(?) WHERE name = ?", [.text(table), .text(column)]).isEmpty
  }

  /// Indexes on `table` that SQLite did not make itself.
  private static func namedIndexes(_ connection: Connection, on table: String) throws -> [String] {
    try connection.query("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = ? AND sql IS NOT NULL ORDER BY name",
                         [.text(table)]).compactMap { $0.text("name") }
  }

  private static func indexes(_ connection: Connection, on table: String, column: String) throws -> [String] {
    try connection.query("SELECT DISTINCT il.name FROM pragma_index_list(?) il, pragma_index_info(il.name) ii WHERE ii.name = ?",
                         [.text(table), .text(column)]).compactMap { $0.text("name") }
  }

  private static func quoted(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

  /// The least text greater than every text that begins with `prefix`, which
  /// ends in a character below the last code point.
  private static func upperBound(_ prefix: String) -> String {
    var scalars = Array(prefix.unicodeScalars)
    let last = scalars.removeLast()
    return String(String.UnicodeScalarView(scalars)) + String(Character(Unicode.Scalar(last.value + 1)!))
  }

  private static func blob(_ row: Row, _ name: String) -> [UInt8]? {
    switch row[name] {
    case .blob(let data): [UInt8](data)
    case .text(let text): Array(text.utf8)
    default: nil
    }
  }
}

// MARK: JSON, changed in place

/// Where a rule applies in a JSON value: a key, any key, or each element of an array.
enum JSONStep: Sendable, Equatable {
  case key(String)
  case anyKey
  case each
}

/// One change to a JSON value, at a path.
struct JSONRule: Sendable {
  enum Change: Sendable {
    /// Renames a key of the object at the path.
    case renameKey(String, String)
    /// Renames each key of the object at the path that the function renames.
    case renameKeys(@Sendable (String) -> String?)
    /// Replaces the string at the path, when the function gives another.
    case value(@Sendable (String) -> String?)
  }

  var path: [JSONStep]
  var change: Change

  init(_ path: [JSONStep], _ change: Change) {
    self.path = path
    self.change = change
  }

  /// The rule for the value at `prefix` of a larger one.
  func within(_ prefix: [JSONStep]) -> JSONRule { JSONRule(prefix + path, change) }
}

/// A JSON text, parsed only as far as changing parts of it needs: each value
/// with the bytes it takes, and each key with its own. A change replaces those
/// bytes, so every other byte, the order of keys and the spacing stay as they
/// were.
struct JSONText {
  indirect enum Kind {
    case object([Member])
    case array([Node])
    case string(String)
    case scalar
  }

  struct Member {
    let key: String
    let keyRange: Range<Int>
    let value: Node
  }

  struct Node {
    let kind: Kind
    let range: Range<Int>
  }

  let bytes: [UInt8]
  let root: Node

  init(_ bytes: [UInt8]) throws {
    self.bytes = bytes
    var parser = Parser(bytes: bytes)
    root = try parser.document()
  }

  /// The text with `rules` applied to its value.
  func converted(_ rules: [JSONRule]) -> [UInt8] {
    var edits = Edits()
    Self.collect(root, rules, into: &edits)
    return edits.applied(to: bytes)
  }

  /// The text of a Chord delta, a list of operations on a document, with
  /// `rules` (about the document) applied to what each operation writes and to
  /// the keys on its path.
  func convertedDelta(_ rules: [JSONRule]) -> [UInt8] {
    guard case .array(let operations) = root.kind else { return bytes }
    var edits = Edits()
    for operation in operations {
      guard case .array(let parts) = operation.kind, let code = parts.first.flatMap(Self.string) else { continue }
      // `["r", value]` replaces the whole document.
      if code == "r" {
        if parts.count > 1 { Self.collect(parts[1], rules, into: &edits) }
        continue
      }
      guard parts.count > 1, case .array(let path) = parts[1].kind else { continue }
      // A key renamed on the way to what the operation changes.
      for rule in rules where path.count > rule.path.count && Self.matches(Array(path.prefix(rule.path.count)), rule.path) {
        let element = path[rule.path.count]
        guard let key = Self.string(element) else { continue }
        switch rule.change {
        case .renameKey(let old, let new) where key == old: edits.replace(element.range, with: new)
        case .renameKeys(let rename): if let new = rename(key) { edits.replace(element.range, with: new) }
        default: break
        }
      }
      switch code {
      // `["s", path, value]` sets the value at the path.
      case "s" where parts.count > 2:
        let inner = rules.compactMap { rule -> JSONRule? in
          guard rule.path.count >= path.count, Self.matches(path, Array(rule.path.prefix(path.count))) else { return nil }
          return JSONRule(Array(rule.path.dropFirst(path.count)), rule.change)
        }
        Self.collect(parts[2], inner, into: &edits)
      // `["p", path, index, removed, items]` puts items into the array at the path.
      case "p" where parts.count > 4:
        guard case .array(let items) = parts[4].kind else { continue }
        let inner = rules.compactMap { rule -> JSONRule? in
          guard rule.path.count > path.count, rule.path[path.count] == .each,
                Self.matches(path, Array(rule.path.prefix(path.count))) else { return nil }
          return JSONRule(Array(rule.path.dropFirst(path.count + 1)), rule.change)
        }
        for item in items { Self.collect(item, inner, into: &edits) }
      default:
        break
      }
    }
    return edits.applied(to: bytes)
  }

  private static func string(_ node: Node) -> String? {
    if case .string(let text) = node.kind { text } else { nil }
  }

  /// Whether the path of an operation (keys and indexes) is `steps`.
  private static func matches(_ path: [Node], _ steps: [JSONStep]) -> Bool {
    guard path.count == steps.count else { return false }
    return zip(path, steps).allSatisfy { node, step in
      switch (step, node.kind) {
      case (.key(let key), .string(let text)): key == text
      case (.anyKey, .string): true
      case (.each, .scalar): true
      default: false
      }
    }
  }

  private static func collect(_ node: Node, _ rules: [JSONRule], into edits: inout Edits) {
    guard !rules.isEmpty else { return }
    for rule in rules where rule.path.isEmpty {
      switch (rule.change, node.kind) {
      case (.renameKey(let old, let new), .object(let members)):
        for member in members where member.key == old { edits.replace(member.keyRange, with: new) }
      case (.renameKeys(let rename), .object(let members)):
        for member in members { if let new = rename(member.key) { edits.replace(member.keyRange, with: new) } }
      case (.value(let replace), .string(let text)):
        if let new = replace(text), new != text { edits.replace(node.range, with: new) }
      default:
        break
      }
    }
    let deeper = rules.filter { !$0.path.isEmpty }
    switch node.kind {
    case .object(let members):
      for member in members {
        let next = deeper.compactMap { rule -> JSONRule? in
          switch rule.path[0] {
          case .key(let key) where key == member.key: JSONRule(Array(rule.path.dropFirst()), rule.change)
          case .anyKey: JSONRule(Array(rule.path.dropFirst()), rule.change)
          default: nil
          }
        }
        collect(member.value, next, into: &edits)
      }
    case .array(let items):
      let next = deeper.compactMap { $0.path[0] == .each ? JSONRule(Array($0.path.dropFirst()), $0.change) : nil }
      if !next.isEmpty { for item in items { collect(item, next, into: &edits) } }
    case .string, .scalar:
      break
    }
  }

  /// Replacements of byte ranges, by strings written as JSON.
  struct Edits {
    private var changes: [Range<Int>: [UInt8]] = [:]

    mutating func replace(_ range: Range<Int>, with text: String) {
      changes[range] = Self.encoded(text)
    }

    func applied(to bytes: [UInt8]) -> [UInt8] {
      guard !changes.isEmpty else { return bytes }
      var result = bytes
      for (range, replacement) in changes.sorted(by: { $0.key.lowerBound > $1.key.lowerBound }) {
        result.replaceSubrange(range, with: replacement)
      }
      return result
    }

    static func encoded(_ text: String) -> [UInt8] {
      var out: [UInt8] = [UInt8(ascii: "\"")]
      for byte in text.utf8 {
        switch byte {
        case UInt8(ascii: "\""): out += [UInt8(ascii: "\\"), UInt8(ascii: "\"")]
        case UInt8(ascii: "\\"): out += [UInt8(ascii: "\\"), UInt8(ascii: "\\")]
        case 0..<0x20: out += Array(String(format: "\\u%04x", byte).utf8)
        default: out.append(byte)
        }
      }
      out.append(UInt8(ascii: "\""))
      return out
    }
  }

  /// A JSON value at a time, with where it is. SQLite and JSON files hold no
  /// value deeper than this allows.
  private struct Parser {
    let bytes: [UInt8]
    var at = 0
    var depth = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func document() throws -> Node {
      let node = try value()
      skipSpace()
      guard at == bytes.count else { throw DatabaseError("Unexpected text after JSON at \(at).") }
      return node
    }

    private mutating func skipSpace() {
      while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
    }

    private mutating func value() throws -> Node {
      skipSpace()
      guard at < bytes.count else { throw DatabaseError("JSON ends early.") }
      let start = at
      switch bytes[at] {
      case UInt8(ascii: "{"):
        depth += 1
        defer { depth -= 1 }
        guard depth <= 2000 else { throw DatabaseError("JSON is nested too deep.") }
        at += 1
        var members: [Member] = []
        skipSpace()
        if at < bytes.count, bytes[at] == UInt8(ascii: "}") {
          at += 1
          return Node(kind: .object(members), range: start..<at)
        }
        while true {
          skipSpace()
          let keyStart = at
          guard at < bytes.count, bytes[at] == UInt8(ascii: "\"") else { throw DatabaseError("Expected a key at \(at).") }
          let key = try string()
          let keyRange = keyStart..<at
          skipSpace()
          guard at < bytes.count, bytes[at] == UInt8(ascii: ":") else { throw DatabaseError("Expected : at \(at).") }
          at += 1
          members.append(Member(key: key, keyRange: keyRange, value: try value()))
          skipSpace()
          guard at < bytes.count else { throw DatabaseError("JSON ends early.") }
          if bytes[at] == UInt8(ascii: ",") { at += 1; continue }
          guard bytes[at] == UInt8(ascii: "}") else { throw DatabaseError("Expected , or } at \(at).") }
          at += 1
          return Node(kind: .object(members), range: start..<at)
        }
      case UInt8(ascii: "["):
        depth += 1
        defer { depth -= 1 }
        guard depth <= 2000 else { throw DatabaseError("JSON is nested too deep.") }
        at += 1
        var items: [Node] = []
        skipSpace()
        if at < bytes.count, bytes[at] == UInt8(ascii: "]") {
          at += 1
          return Node(kind: .array(items), range: start..<at)
        }
        while true {
          items.append(try value())
          skipSpace()
          guard at < bytes.count else { throw DatabaseError("JSON ends early.") }
          if bytes[at] == UInt8(ascii: ",") { at += 1; continue }
          guard bytes[at] == UInt8(ascii: "]") else { throw DatabaseError("Expected , or ] at \(at).") }
          at += 1
          return Node(kind: .array(items), range: start..<at)
        }
      case UInt8(ascii: "\""):
        let text = try string()
        return Node(kind: .string(text), range: start..<at)
      default:
        while at < bytes.count, !Self.ends(bytes[at]) { at += 1 }
        guard at > start else { throw DatabaseError("Unexpected character in JSON at \(at).") }
        return Node(kind: .scalar, range: start..<at)
      }
    }

    private static func ends(_ byte: UInt8) -> Bool {
      [UInt8(ascii: ","), UInt8(ascii: "]"), UInt8(ascii: "}"), UInt8(ascii: ":"), 0x20, 0x09, 0x0A, 0x0D].contains(byte)
    }

    /// A string from its opening quote, with its escapes read.
    private mutating func string() throws -> String {
      at += 1
      var out: [UInt8] = []
      while at < bytes.count {
        let byte = bytes[at]
        at += 1
        switch byte {
        case UInt8(ascii: "\""):
          return String(decoding: out, as: UTF8.self)
        case UInt8(ascii: "\\"):
          guard at < bytes.count else { break }
          let escaped = bytes[at]
          at += 1
          switch escaped {
          case UInt8(ascii: "b"): out.append(0x08)
          case UInt8(ascii: "f"): out.append(0x0C)
          case UInt8(ascii: "n"): out.append(0x0A)
          case UInt8(ascii: "r"): out.append(0x0D)
          case UInt8(ascii: "t"): out.append(0x09)
          case UInt8(ascii: "u"):
            var scalar = try hex()
            if (0xD800..<0xDC00).contains(scalar), at + 1 < bytes.count, bytes[at] == UInt8(ascii: "\\"),
               bytes[at + 1] == UInt8(ascii: "u") {
              at += 2
              let low = try hex()
              scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low &- 0xDC00)
            }
            out += Array(String(Character(Unicode.Scalar(scalar) ?? "\u{FFFD}")).utf8)
          default: out.append(escaped)
          }
        default:
          out.append(byte)
        }
      }
      throw DatabaseError("A JSON string does not end.")
    }

    private mutating func hex() throws -> UInt32 {
      guard at + 4 <= bytes.count, let value = UInt32(String(decoding: bytes[at..<at + 4], as: UTF8.self), radix: 16) else {
        throw DatabaseError("A bad \\u escape in JSON at \(at).")
      }
      at += 4
      return value
    }
  }
}
