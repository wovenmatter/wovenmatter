import Foundation
import Testing
@testable import WovenLibrary
import WovenProtocol

// The channels' store an earlier release wrote (`channels/test/fixtures/earlier-store.sql`,
// made by that release's runtime before the channels' names changed): Ada with a
// thread, a deleted thread, a subagent and a queued message from Bea; Bea on a
// Claude subscription with two native compactions and a usage limit; Cy deleted.

private let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent()
private let earlierStore = repository.appendingPathComponent("channels/test/fixtures/earlier-store.sql")
/// The store converted, as `canonicalDump` writes it; the runtime's tests open it.
private let convertedStore = repository.appendingPathComponent("channels/test/fixtures/earlier-store-converted.sql")

private let ada = "f5624e80a82d40dfb31953dd986cb176", bea = "e1b8a7b301bb4ee481b5bd0d0db94429"

private func earlierStoreFile() throws -> (root: URL, path: String) {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-store-conversion-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  let path = root.appendingPathComponent("bots.sqlite").path
  // The AUTOINCREMENT table makes `sqlite_sequence`; only SQLite's shell may make it itself.
  let sql = try String(contentsOf: earlierStore, encoding: .utf8)
    .replacingOccurrences(of: "CREATE TABLE IF NOT EXISTS sqlite_sequence(name,seq);\n", with: "")
  try Connection(path: path, readOnly: false).execute(sql)
  return (root, path)
}

/// The store as SQL that makes it again: each table with its rows, then its
/// indexes, by name, and the AUTOINCREMENT counters.
func canonicalDump(_ path: String) throws -> String {
  let database = try ReadOnlyDatabase(path: path)
  var lines = ["PRAGMA foreign_keys=OFF;", "BEGIN TRANSACTION;"]
  let objects = try database.query("SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type DESC, name")
  for object in objects where object.text("type") == "table" {
    guard let name = object.text("name"), let sql = object.text("sql"), name != "sqlite_sequence" else { continue }
    lines.append(sql + ";")
    let columns = try database.query("SELECT name FROM pragma_table_info(?) ORDER BY cid", [.text(name)]).compactMap { $0.text("name") }
    let values = columns.map { "quote(\"\($0)\")" }.joined(separator: " || ',' || ")
    let quoted = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    lines += try database.query("SELECT 'INSERT INTO \(quoted.replacingOccurrences(of: "'", with: "''")) VALUES(' || \(values) || ');' AS line FROM \(quoted) ORDER BY rowid")
      .compactMap { $0.text("line") }
  }
  for object in objects where object.text("type") == "index" {
    if let sql = object.text("sql") { lines.append(sql + ";") }
  }
  if try !database.query("SELECT 1 FROM sqlite_master WHERE name = 'sqlite_sequence'").isEmpty {
    lines.append("DELETE FROM sqlite_sequence;")
    lines += try database.query("SELECT 'INSERT INTO sqlite_sequence VALUES(' || quote(name) || ',' || quote(seq) || ');' AS line FROM sqlite_sequence ORDER BY name")
      .compactMap { $0.text("line") }
  }
  lines.append("COMMIT;")
  return lines.joined(separator: "\n") + "\n"
}

/// Every text in the store's tables, by table and row.
private func texts(_ path: String) throws -> [String: [String]] {
  let database = try ReadOnlyDatabase(path: path)
  var result: [String: [String]] = [:]
  for table in try database.query("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap({ $0.text("name") }) {
    let columns = try database.query("SELECT name FROM pragma_table_info(?) ORDER BY cid", [.text(table)]).compactMap { $0.text("name") }
    let values = columns.map { "quote(\"\($0)\")" }.joined(separator: " || char(31) || ")
    result[table] = try database.query("SELECT \(values) AS row FROM \"\(table)\" ORDER BY rowid").compactMap { $0.text("row") }
  }
  return result
}

@Test func anEarlierStoreConvertsToTheChannelsNames() throws {
  let (root, path) = try earlierStoreFile()
  defer { try? FileManager.default.removeItem(at: root) }
  let earlier = try texts(path)
  let earlierIndexes = try ReadOnlyDatabase(path: path).query("SELECT name, sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL")
  try ChannelsConversion.convertStore(at: path)
  let database = try ReadOnlyDatabase(path: path)
  func values(_ sql: String, _ arguments: [SQLValue] = []) throws -> [String] {
    try database.query(sql, arguments).compactMap { $0.text("value") }
  }

  // Names: tables, indexes and columns.
  #expect(try values("SELECT name AS value FROM sqlite_master WHERE name LIKE '%bot%' OR sql LIKE '%bot%'").isEmpty)
  for table in try values("SELECT name AS value FROM sqlite_master WHERE type = 'table'") {
    #expect(try values("SELECT name AS value FROM pragma_table_info(?) WHERE name LIKE '%bot%'", [.text(table)]).isEmpty)
  }
  let prefixes = try values("SELECT schema_prefix AS value FROM channels")
  #expect(Set(try values("SELECT name AS value FROM sqlite_master WHERE type = 'table'").filter { name in !prefixes.contains { name.hasPrefix($0) } })
    == ["channels", "channel_threads", "channel_deleted_threads", "channel_notes", "channel_limits", "channel_memory", "channel_usage",
        "channel_deliveries", "channel_groups", "channel_order", "sqlite_sequence"])
  // Each table set's indexes, made again under their new names with what they were.
  #expect(earlierIndexes.count == 3 * 16 + 1)
  for index in earlierIndexes {
    guard let name = index.text("name"), let sql = index.text("sql") else { continue }
    let renamed = name.hasPrefix("bot_bots") ? "channels" + name.dropFirst("bot_bots".count) : "channel_" + name.dropFirst("bot_".count)
    let expected = ChannelsConversion.storeSQL(sql)
    #expect(try values("SELECT sql AS value FROM sqlite_master WHERE name = ?", [.text(renamed)]) == [expected], "\(name)")
    #expect(expected.replacingOccurrences(of: "channel_", with: "bot_").replacingOccurrences(of: "channel_id", with: "bot_id") == sql
              || name.hasPrefix("bot_bots"), "\(name)")
  }
  #expect(try values("SELECT count(*) AS value FROM sqlite_master WHERE type = 'index' AND name LIKE 'channel\\_\(ada)\\_%' ESCAPE '\\'")
    == ["16"])
  #expect(try values("SELECT name || '=' || seq AS value FROM sqlite_sequence") == ["channel_usage=4"])
  #expect(try values("SELECT schema_prefix AS value FROM channels ORDER BY name")
    == ["channel_\(ada)_", "channel_\(bea)_", "channel_c0c555cef41a45a69cc58a1127d83d5d_"])
  #expect(try values("SELECT name AS value FROM channel_notes") == ["firstChannel"])
  #expect(try values("SELECT channel_id AS value FROM channel_memory") == ["f5624e80-a82d-40df-b319-53dd986cb176"])
  #expect(try database.query("SELECT * FROM pragma_foreign_key_list('channel_threads')").first?.text("table") == "channels")
  #expect(try database.query("PRAGMA foreign_key_check").isEmpty)

  // The records: each name the runtime reads, and only those.
  let entries = "channel_\(ada)_entries", beaEntries = "channel_\(bea)_entries"
  #expect(try values("SELECT json_extract(record, '$.kind') AS value FROM \(entries) WHERE json_extract(record, '$.kind') LIKE '%.input'")
    .allSatisfy { $0 == "channel.input" })
  #expect(try values("""
    SELECT json_extract(record, '$.data.fromChannel.channelId') AS value FROM \(entries) WHERE id = 12
    """) == ["e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429"])
  #expect(try values("""
    SELECT DISTINCT json_extract(m.value, '$.api') AS value FROM \(beaEntries), json_each(record, '$.model') m
    WHERE json_extract(m.value, '$.api') LIKE '%claude-agent'
    """) == ["channel-claude-agent"])
  #expect(try values("SELECT json_extract(record, '$.kind') AS value FROM \(beaEntries) WHERE record LIKE '%native-compaction%'")
    == ["channel.native-compaction", "channel.native-compaction"])
  #expect(try values("""
    SELECT json_type(m.value, '$.channelLimit') AS value FROM \(beaEntries), json_each(record, '$.model') m
    WHERE json_type(m.value, '$.channelLimit') IS NOT NULL
    """) == ["object"])
  #expect(try values("""
    SELECT json_extract(m.value, '$.channelIssue') AS value FROM \(beaEntries), json_each(record, '$.model') m
    WHERE json_extract(m.value, '$.channelIssue') IS NOT NULL
    """) == ["signIn"])
  let context = try values("SELECT id AS value FROM channel_\(bea)_documents WHERE kind = 'channel.native-context'")
  #expect(context.count == 1)
  #expect(try values("""
    SELECT json_extract(record, '$.kind') AS value FROM channel_\(bea)_documents WHERE kind = 'channel.native-context'
    """) == ["channel.native-context"])
  #expect(try values("""
    SELECT coalesce(json_extract(content, '$.active.route.api'), json_extract(content, '$[1][2].route.api')) AS value
    FROM channel_\(bea)_document_revisions WHERE document_id = ? ORDER BY seq
    """, [.text(context.first ?? "")]) == ["channel-claude-agent", "channel-claude-agent"])
  #expect(try values("""
    SELECT json_extract(content, '$[0][4][0].entry.kind') || ' ' || json_extract(content, '$[0][4][0].entry.data.fromChannel.channelId')
      AS value FROM channel_\(bea)_document_revisions r JOIN channel_\(bea)_documents d ON d.id = r.document_id
    WHERE d.kind = 'pi.inbox' AND r.kind = 'delta'
    """) == ["channel.input f5624e80-a82d-40df-b319-53dd986cb176"])
  #expect(try values("""
    SELECT json_extract(content, '$.extensions.remove') AS value FROM channel_\(ada)_document_revisions r
    JOIN channel_\(ada)_documents d ON d.id = r.document_id WHERE d.kind = 'pi.agent' AND content LIKE '%extensions%'
    """) == [#"["channel-subagent","channel-preamble"]"#])

  // Everything else as it was, byte for byte: what people and agents said (its
  // earlier names too), tool names and arguments, and every other field.
  let converted = try texts(path)
  let renames: [(String, String)] = [
    (#""kind":"bot.input""#, #""kind":"channel.input""#),
    (#""kind":"bot.native-compaction""#, #""kind":"channel.native-compaction""#),
    (#""kind":"bot.native-context""#, #""kind":"channel.native-context""#),
    ("'bot.native-context'", "'channel.native-context'"),
    (#""fromBot":{"botId""#, #""fromChannel":{"channelId""#),
    (#""botLimit""#, #""channelLimit""#),
    (#""botIssue""#, #""channelIssue""#),
    (#""api":"bot-claude-agent""#, #""api":"channel-claude-agent""#),
    (#""remove":["bot-subagent","bot-preamble"]"#, #""remove":["channel-subagent","channel-preamble"]"#),
    ("'firstBot'", "'firstChannel'"),
    ("'bot_", "'channel_"),
  ]
  let tableNames: [String: String] = Dictionary(uniqueKeysWithValues: earlier.keys.map { name in
    (name, name == "bot_bots" ? "channels" : name.hasPrefix("bot_") ? "channel_" + name.dropFirst("bot_".count) : name)
  })
  #expect(Set(converted.keys) == Set(tableNames.values))
  for (old, new) in tableNames {
    let expected = (earlier[old] ?? []).map { row in renames.reduce(row) { $0.replacingOccurrences(of: $1.0, with: $1.1) } }
    #expect(converted[new] == expected, "\(new)")
  }
  #expect(converted.values.joined().contains { $0.contains("message_bot and create_bot, with botID and bot:ids; the api was bot-claude-agent.") })

  // Done once: converting again changes nothing.
  let once = try canonicalDump(path)
  try ChannelsConversion.convertStore(at: path)
  #expect(try canonicalDump(path) == once)

  if ProcessInfo.processInfo.environment["WOVEN_WRITE_EARLIER_FIXTURES"] == "1" {
    try once.write(to: convertedStore, atomically: true, encoding: .utf8)
  }
  #expect(try String(contentsOf: convertedStore, encoding: .utf8) == once,
          "Regenerate with WOVEN_WRITE_EARLIER_FIXTURES=1 when the conversion changes on purpose.")
}

/// While another connection has the store open, it is not converted.
@Test func aStoreInUseIsNotConverted() throws {
  let (root, path) = try earlierStoreFile()
  defer { try? FileManager.default.removeItem(at: root) }
  let other = try Connection(path: path, readOnly: false)
  _ = try other.query("PRAGMA journal_mode = WAL")
  _ = try other.query("SELECT count(*) FROM bot_bots")
  #expect(throws: (any Error).self) { try ChannelsConversion.convertStore(at: path) }
  #expect(try !ReadOnlyDatabase(path: path).query("SELECT 1 FROM sqlite_master WHERE name = 'bot_bots'").isEmpty)
  _ = other
}

/// A conversion that fails part-way leaves the earlier store as it was.
@Test func aFailedStoreConversionLeavesTheEarlierStoreWhole() throws {
  let (root, path) = try earlierStoreFile()
  defer { try? FileManager.default.removeItem(at: root) }
  // Takes the name one of the earlier tables would get.
  try Connection(path: path, readOnly: false).execute("CREATE VIEW channel_usage AS SELECT 1")
  let earlier = try canonicalDump(path)
  #expect(throws: (any Error).self) { try ChannelsConversion.convertStore(at: path) }
  #expect(try canonicalDump(path) == earlier)
}

/// The JSON a conversion changes keeps every other byte, escapes and spacing included.
@Test func jsonIsChangedInPlace() throws {
  let text = Array(#"{ "a" : [1, {"botLimit" :{"x":"é\n"}} ], "kind":"bot.input", "s": "bot.input", "t":"café" }"#.utf8)
  let converted = try JSONText(text).converted([
    JSONRule([.key("a"), .each], .renameKey("botLimit", "channelLimit")),
    JSONRule([.key("kind")], .value { $0.hasPrefix("bot.") ? "channel." + $0.dropFirst(4) : nil }),
  ])
  #expect(String(decoding: converted, as: UTF8.self)
    == #"{ "a" : [1, {"channelLimit" :{"x":"é\n"}} ], "kind":"channel.input", "s": "bot.input", "t":"café" }"#)

  // A delta: what an operation writes, and the keys on its path.
  let delta = Array(#"[["s",["generation","message","botLimit"],{"k":1}],["p",["items"],0,0,[{"entry":{"kind":"bot.input"}}]],["s",["generation"],{"message":{"api":"bot-claude-agent","botLimit":{}}}],["d",["other","botLimit"]]]"#.utf8)
  let rules = [
    JSONRule([.key("generation"), .key("message")], .renameKey("botLimit", "channelLimit")),
    JSONRule([.key("generation"), .key("message"), .key("api")], .value { $0 == "bot-claude-agent" ? "channel-claude-agent" : nil }),
    JSONRule([.key("items"), .each, .key("entry"), .key("kind")], .value { $0.hasPrefix("bot.") ? "channel." + $0.dropFirst(4) : nil }),
  ]
  #expect(String(decoding: try JSONText(delta).convertedDelta(rules), as: UTF8.self)
    == #"[["s",["generation","message","channelLimit"],{"k":1}],["p",["items"],0,0,[{"entry":{"kind":"channel.input"}}]],["s",["generation"],{"message":{"api":"channel-claude-agent","channelLimit":{}}}],["d",["other","botLimit"]]]"#)
}
