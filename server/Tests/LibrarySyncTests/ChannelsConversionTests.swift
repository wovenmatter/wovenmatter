import Foundation
import Testing
@testable import WovenLibrary
import WovenProtocol

// Two synced libraries an earlier release wrote (`Fixtures/earlier-library-*.sql`,
// made by that release before the channels' names changed): Mac A hosts the
// channels Ada, Bea and Cy (deleted), Mac B hosts Dee. They convert as they open.

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
private let machineA = "457aa5ca-ec61-41d5-8282-ceb804e9d9a7"
private let ada = "f5624e80-a82d-40df-b319-53dd986cb176"
private let adaMain = "channel:\(machineA):1a2b3c4d:\(ada):1"
private let adaThread = "channel:\(machineA):1a2b3c4d:\(ada):35"

/// The library `name` ("a" or "b") as the earlier release left it, in a folder of its own.
private func earlierLibrary(_ name: String, in root: URL) throws -> URL {
  let folder = root.appendingPathComponent(name)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  let sql = try String(contentsOf: fixtures.appendingPathComponent("earlier-library-\(name).sql"), encoding: .utf8)
  try Connection(path: folder.appendingPathComponent("library.sqlite").path, readOnly: false).execute(sql)
  return folder
}

private func temporaryRoot() -> URL {
  FileManager.default.temporaryDirectory.appendingPathComponent("woven-channels-conversion-\(UUID().uuidString)")
}

private func machineName(_ name: String) -> String { name == "a" ? "Mac A" : "Mac B" }

/// Every row of every table, as text, by table: what two libraries are compared by.
private func contents(_ folder: URL, excluding: Set<String> = [], columns leftOut: Set<String> = []) throws -> [String: [String]] {
  let database = try ReadOnlyDatabase(path: folder.appendingPathComponent("library.sqlite").path)
  var result: [String: [String]] = [:]
  for table in try database.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
    .compactMap({ $0.text("name") }) where !excluding.contains(table) {
    let columns = try database.query("SELECT name FROM pragma_table_info(?) ORDER BY name", [.text(table)]).compactMap { $0.text("name") }
      .filter { !leftOut.contains($0) }
    let select = columns.map { "quote(\"\($0)\")" }.joined(separator: " || '|' || ")
    result[table] = try database.query("SELECT \(select) AS row FROM \"\(table)\"").compactMap { $0.text("row") }.sorted()
  }
  return result
}

/// Each table's columns and indexes, as the file has them.
private func schema(_ folder: URL) throws -> [String: [String]] {
  let database = try ReadOnlyDatabase(path: folder.appendingPathComponent("library.sqlite").path)
  var result: [String: [String]] = [:]
  for table in try database.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
    .compactMap({ $0.text("name") }) {
    let columns = try database.query("SELECT name, type, \"notnull\", quote(dflt_value) AS fallback, pk FROM pragma_table_info(?)", [.text(table)])
      .map { "\($0.text("name") ?? "") \($0.text("type") ?? "") \($0.integer("notnull") ?? 0) \($0.text("fallback") ?? "") \($0.integer("pk") ?? 0)" }
    let indexes = try database.query("""
      SELECT il.name, il."unique", group_concat(ii.name) AS columns FROM pragma_index_list(?1) il, pragma_index_info(il.name) ii
      WHERE il.origin = 'c' GROUP BY il.name
      """, [.text(table)]).map { "index \($0.text("name") ?? "") \($0.integer("unique") ?? 0) \($0.text("columns") ?? "")" }
    result[table] = (columns + indexes).sorted()
  }
  return result
}

/// Each synced table's rows' stamps, counters and deletions, without their identifiers.
private func versions(_ folder: URL, tables: [String: String]) throws -> [String: [String]] {
  let database = try ReadOnlyDatabase(path: folder.appendingPathComponent("library.sqlite").path)
  var result: [String: [String]] = [:]
  for (table, name) in tables {
    result[name] = try database.query("SELECT stamp || ' ' || changed || ' ' || deleted AS version FROM \"\(table)\"")
      .compactMap { $0.text("version") }.sorted()
  }
  return result
}

/// The synced tables, by their names in the earlier library.
private let earlierSyncedNames: [String: String] = Dictionary(uniqueKeysWithValues: Schema.synced.map { table in
  (["channels": "bots", "channel_chats": "bot_chats"][table.name] ?? table.name, table.name)
})

@Test func anEarlierLibraryConvertsToTheChannelsNames() async throws {
  let root = temporaryRoot()
  defer { try? FileManager.default.removeItem(at: root) }
  let folder = try earlierLibrary("a", in: root)
  // A link's identifier, as the earlier release made it from its chat's.
  try Connection(path: folder.appendingPathComponent("library.sqlite").path, readOnly: false).run(
    "UPDATE pull_requests SET id = ? WHERE id = 'pr-1'",
    [.text(Library.pullRequestID(sessionID: "bot:" + adaMain.dropFirst("channel:".count), kind: .pullRequest, repository: "o/r", number: 1))])
  let earlier = try contents(folder)
  // Tables added since the fixture was written must open empty.
  var earlierVersions = try versions(folder, tables: earlierSyncedNames.filter { earlier[$0.key] != nil })
  for (table, name) in earlierSyncedNames where earlier[table] == nil { earlierVersions[name] = [] }
  let earlierBodies = try ReadOnlyDatabase(path: folder.appendingPathComponent("library.sqlite").path)
    .query("SELECT body FROM session_items").compactMap { $0.text("body") }.sorted()
  let library = try await Library.open(folder: folder, machineName: "Mac A")
  await library.close()
  let path = folder.appendingPathComponent("library.sqlite").path
  let database = try ReadOnlyDatabase(path: path)
  func values(_ sql: String, _ arguments: [SQLValue] = []) throws -> [String] {
    try database.query(sql, arguments).compactMap { $0.text("value") }
  }

  // The tables, and nothing left that begins with the earlier names.
  let tables = Set(try values("SELECT name AS value FROM sqlite_master WHERE type = 'table'"))
  #expect(tables.isDisjoint(with: ["bots", "bot_chats", "bot_checkpoints"]))
  #expect(tables.isSuperset(of: ["channels", "channel_chats", "channel_checkpoints"]))
  #expect(try values("SELECT name AS value FROM sqlite_master WHERE name LIKE '%bot%'").isEmpty)
  for table in tables where !table.hasPrefix("sqlite_") {
    for column in try values("SELECT name AS value FROM pragma_table_info(?)", [.text(table)]) {
      let earlierValues = try values("SELECT \"\(column)\" AS value FROM \"\(table)\" WHERE \"\(column)\" >= 'bot:' AND \"\(column)\" < 'bot;'")
      #expect(earlierValues.isEmpty, "\(table).\(column)")
      if column == "runtime" { #expect(try values("SELECT runtime AS value FROM \"\(table)\" WHERE runtime = 'bots'").isEmpty) }
    }
  }

  // Each row as it was, under the new names: the same stamps, counters and deletions.
  #expect(try versions(folder, tables: Dictionary(uniqueKeysWithValues: Schema.synced.map { ($0.name, $0.name) })) == earlierVersions)
  #expect(try contents(folder)["channels"]?.count == earlier["bots"]?.count)
  #expect(try contents(folder)["channel_chats"]?.count == earlier["bot_chats"]?.count)
  #expect(try values("SELECT key || '=' || entry AS value FROM channel_checkpoints ORDER BY key")
    == ["channel:c0c555ce-f41a-45a6-9cc5-8a1127d83d5d=0", "channel:e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429=30", "channel:\(ada)=41"])
  #expect(try values("SELECT runtime AS value FROM sessions WHERE id = ?", [.text(adaMain)]) == ["channels"])
  // A deleted chat stays deleted, under its new identifier.
  let deleted = "channel:\(machineA):1a2b3c4d:\(ada):36"
  #expect(try database.query("SELECT deleted FROM sessions WHERE id = ?", [.text(deleted)]).first?.integer("deleted") == 1)
  #expect(try database.query("SELECT deleted FROM channel_chats WHERE id = ?", [.text(deleted)]).first?.integer("deleted") == 1)
  // A session a channel started keeps its manager.
  #expect(try values("SELECT parent_id || ' ' || archived_by AS value FROM sessions WHERE id = 's-started'")
    == ["\(adaMain) \(adaMain)"])
  #expect(try values("SELECT session_id || ' ' || created_by || ' ' || edited_by AS value FROM schedules WHERE id = 'timer-1'")
    .allSatisfy { $0.split(separator: " ").allSatisfy { $0.hasPrefix("channel:") } })
  #expect(try values("SELECT id AS value FROM library_items").allSatisfy { $0.hasPrefix(adaMain + ":") })

  // What was said, byte for byte, old names and all.
  #expect(try values("SELECT body AS value FROM session_items").sorted() == earlierBodies)
  let said = try values("SELECT body AS value FROM session_items WHERE id = ?", [.text(adaMain + ":e1")])
  #expect(said == [#"{"text":"Hello. Earlier tools were message_bot and create_bot, with botID and bot:ids.","type":"userMessage"}"#])

  // Who said it.
  let authors = try database.query("SELECT id, author FROM session_items WHERE id LIKE 's-started:%' ORDER BY id").map { row in
    try JSONDecoder().decode(ItemAuthor.self, from: Data((row.text("author") ?? "").utf8))
  }
  #expect(authors.map(\.channelID) == [ada, ada])
  #expect(authors.map { $0.channelConversation?.id } == [1, 35])
  #expect(authors[1].otherChannelChat == true && authors[1].sessionID == adaThread)

  // Usage: each hour's row under the name the scanner gives it now, and each response's.
  for row in try database.query("SELECT * FROM usage_hours WHERE runtime = 'channels'") {
    let hour = UsageHour(runtime: "channels", nativeSession: row.text("native_session") ?? "", model: row.text("model") ?? "",
                         hour: row.integer("hour") ?? 0, woven: row.bool("woven"))
    #expect(row.text("id") == hour.id(machine: row.text("machine_id") ?? ""))
  }
  #expect(try database.query("SELECT 1 FROM usage_hours WHERE runtime = 'channels'").count == 6)
  let responses = try values("SELECT id AS value FROM usage_responses ORDER BY id")
  #expect(responses.count == 11 && responses.allSatisfy { $0.hasPrefix("channels:") })
  #expect(responses.contains("channels:channel_e1b8a7b301bb4ee481b5bd0d0db94429:15:0"))
  #expect(responses.contains("channels:msg_2Bot") && responses.contains("channels:call:41c8006b-c899-4a65-ab97-b98ca9f95c5f"))
  let source = ChannelsConversion.usageSource("channels", "store")
  let state = try values("SELECT state AS value FROM usage_sources WHERE id = ?", [.text(source)]).first ?? ""
  let place = try JSONSerialization.jsonObject(with: Data(state.utf8)) as? [String: Any]
  let entries = place?["entries"] as? [String: [String: Any]] ?? [:]
  #expect(Set(entries.keys) == ["channel_e1b8a7b301bb4ee481b5bd0d0db94429_", "channel_f5624e80a82d40dfb31953dd986cb176_"])
  #expect(entries.values.allSatisfy { $0["digest"] as? String == "" && ($0["id"] as? Int ?? 0) > 0 })
  #expect(Set((place?["documents"] as? [String: Any] ?? [:]).keys) == Set(entries.keys).union(["channel_c0c555cef41a45a69cc58a1127d83d5d_"]))

  // A pull request's link, named by its chat.
  #expect(try values("SELECT id AS value FROM pull_requests")
    == [Library.pullRequestID(sessionID: adaMain, kind: .pullRequest, repository: "o/r", number: 1)])

  // Settings.
  let settings = Set(try values("SELECT id AS value FROM settings"))
  #expect(settings.isSuperset(of: ["channels.settings", "channels.layout", "channels.wovenTools", "channels.host", "channels.resources",
                                   "browser.background.\(machineA).channel.\(ada)"]))
  #expect(settings.allSatisfy { !$0.contains("bot") })
  let shared = try values("SELECT value FROM settings WHERE id = 'channels.settings'").first ?? ""
  #expect(shared.contains(#""channel_to_channel":{"max_messages_per_hour_per_pair":12"#) && !shared.contains("bot_to_bot"))

  let reopened = try await Library.open(folder: folder, machineName: "Mac A")
  defer { Task { await reopened.close() } }
  #expect(try values("SELECT value FROM settings WHERE id = 'channels.wovenTools'").first?.contains(#""channelGroups":{"\#(ada)""#) == true)
  let wovenTools = try await reopened.setting(channelsWovenToolsSetting)?.value
  #expect(try wovenTools.map { try JSONDecoder().decode(ChannelsWovenTools.self, from: JSONEncoder().encode($0)) }?
    .channelGroups[ada]?.contains(.notes) == true)
  let saved = try await reopened.savedChannels()
  #expect(Set(saved.channels.map(\.name)) == ["Ada", "Bea", "Cy", "Dee"])
  #expect(saved.chats.contains { $0.session.id == adaThread && $0.channelID == ada && $0.kind == .thread })
}

/// A converted library has the tables, columns and indexes of a new one, beside
/// the `databases` table nothing reads any more, and opening it again changes
/// nothing.
@Test func aConvertedLibraryIsLikeANewOneAndConvertsOnce() async throws {
  let root = temporaryRoot()
  defer { try? FileManager.default.removeItem(at: root) }
  let folder = try earlierLibrary("a", in: root)
  try await Library.open(folder: folder, machineName: "Mac A").close()
  let fresh = root.appendingPathComponent("fresh")
  try await Library.open(folder: fresh, machineName: "Mac A").close()
  #expect(try schema(folder).filter { $0.key != "databases" } == schema(fresh))

  let once = try contents(folder)
  try await Library.open(folder: folder, machineName: "Mac A").close()
  #expect(try contents(folder) == once)
}

/// Each machine converts its own copy of the rows alike, so the converted
/// libraries hold the same rows and sync without changing any.
@Test func twoMachinesConvertAlikeAndSyncWithoutChanges() async throws {
  let root = temporaryRoot()
  defer { try? FileManager.default.removeItem(at: root) }
  let a = try await Library.open(folder: try earlierLibrary("a", in: root), machineName: "Mac A")
  let b = try await Library.open(folder: try earlierLibrary("b", in: root), machineName: "Mac B")
  let synced = Set(Schema.synced.map(\.name))
  let local = Set(Schema.tables.map(\.name)).subtracting(synced).union(["files"])
  // `changed` is each library's own counter.
  let inA = try contents(root.appendingPathComponent("a"), excluding: local, columns: ["changed"])
  let inB = try contents(root.appendingPathComponent("b"), excluding: local, columns: ["changed"])
  #expect(inA.keys.sorted() == inB.keys.sorted())
  for table in inA.keys.sorted() { #expect(inA[table] == inB[table], "\(table)") }
  for (from, to) in [(a, b), (b, a)] {
    let page = try await from.pull(after: 0, limit: 10_000)
    #expect(try await to.apply(page, from: from.machineID) == 0)
  }
  await a.close()
  await b.close()
}

/// Earlier and converted libraries declare different shapes, so they never sync.
@Test func anEarlierLibrarysShapeIsAnother() {
  let renamed: [String: String] = ["channels": "bots", "channel_chats": "bot_chats"]
  let text = Schema.synced.map { table in
    (name: renamed[table.name] ?? table.name, table: table)
  }.sorted { $0.name < $1.name }.map { named in
    "\(named.name) \(named.table.rule): " + named.table.allColumns.map { column in
      "\(column.name == "channel_id" ? "bot_id" : column.name) \(column.type.rawValue)"
    }.sorted().joined(separator: ", ")
  }.joined(separator: "\n")
  #expect(Library.digest(of: Data(text.utf8)) != Schema.shape)
}

/// A conversion that fails part-way leaves the earlier library as it was, and
/// the library does not open; once what stopped it is gone, it converts.
@Test func aFailedConversionLeavesTheEarlierLibraryWhole() async throws {
  let root = temporaryRoot()
  defer { try? FileManager.default.removeItem(at: root) }
  let folder = try earlierLibrary("a", in: root)
  let path = folder.appendingPathComponent("library.sqlite").path
  // Takes the name the last table is renamed to.
  try Connection(path: path, readOnly: false).execute("CREATE VIEW channel_checkpoints AS SELECT 1")
  let earlier = try contents(folder)
  await #expect(throws: (any Error).self) { try await Library.open(folder: folder, machineName: "Mac A") }
  #expect(try contents(folder) == earlier)

  try Connection(path: path, readOnly: false).execute("DROP VIEW channel_checkpoints")
  let library = try await Library.open(folder: folder, machineName: "Mac A")
  #expect(try await library.savedChannels().channels.count == 4)
  await library.close()
}

/// A library an earlier release wrote, with its Admin Bot marked in
/// `bots.kind`, opens with that column gone and its channels kept, and syncs
/// them to a library of this release.
@Test func anEarlierAdminBotColumnIsDroppedAndItsChannelsKept() async throws {
  let root = temporaryRoot()
  defer { try? FileManager.default.removeItem(at: root) }
  let folder = try earlierLibrary("a", in: root)
  let path = folder.appendingPathComponent("library.sqlite").path
  try Connection(path: path, readOnly: false).execute("""
    ALTER TABLE bots ADD COLUMN kind TEXT NOT NULL DEFAULT 'bot'; UPDATE bots SET kind = 'admin' WHERE name = 'Ada';
    CREATE INDEX bots_kind ON bots (kind)
    """)

  let library = try await Library.open(folder: folder, machineName: "Mac A")
  let columns = try ReadOnlyDatabase(path: path).query("SELECT name FROM pragma_table_info('channels')").compactMap { $0.text("name") }
  #expect(!columns.isEmpty && !columns.contains("kind"))
  #expect(Set(try await library.savedChannels().channels.map(\.name)) == ["Ada", "Bea", "Cy", "Dee"])

  let other = try await Library.open(folder: root.appendingPathComponent("new"), machineName: "Mac C")
  while true {
    let page = try await library.pull(after: try await other.cursor(for: library.machineID), limit: 100)
    try await other.apply(page, from: library.machineID)
    if !page.more { break }
  }
  #expect(Set(try await other.savedChannels().channels.map(\.name)) == ["Ada", "Bea", "Cy", "Dee"])
  await library.close()
  await other.close()
}

/// After an earlier release ran on a converted library, its tables and rows
/// are folded into the converted ones: the newer row of each stays.
@Test func earlierTablesBesideConvertedOnesKeepTheNewerRows() async throws {
  let root = temporaryRoot()
  defer { try? FileManager.default.removeItem(at: root) }
  let folder = try earlierLibrary("a", in: root)
  try await Library.open(folder: folder, machineName: "Mac A").close()
  let path = folder.appendingPathComponent("library.sqlite").path
  try Connection(path: path, readOnly: false).execute("""
    CREATE TABLE bots (id TEXT PRIMARY KEY NOT NULL, stamp TEXT NOT NULL DEFAULT '', changed INTEGER NOT NULL DEFAULT 0,
      deleted INTEGER NOT NULL DEFAULT 0, machine_id TEXT NOT NULL DEFAULT '', name TEXT NOT NULL DEFAULT '',
      trashed INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL DEFAULT 0);
    INSERT INTO bots SELECT id, '01ffffffffff.000000.\(machineA)', changed, deleted, machine_id, 'Ada again', trashed, created_at
      FROM channels WHERE id = '\(ada)';
    INSERT INTO bots SELECT id, '00', changed, deleted, machine_id, 'Bea before', trashed, created_at
      FROM channels WHERE name = 'Bea';
    CREATE TABLE bot_checkpoints (key TEXT PRIMARY KEY NOT NULL, entry INTEGER NOT NULL DEFAULT 0);
    INSERT INTO bot_checkpoints VALUES ('bot:\(ada)', 50), ('bot:e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429', 1);
    """)
  let library = try await Library.open(folder: folder, machineName: "Mac A")
  #expect(Set(try await library.savedChannels().channels.map(\.name)) == ["Ada again", "Bea", "Cy", "Dee"])
  let database = try ReadOnlyDatabase(path: path)
  #expect(try database.query("SELECT entry FROM channel_checkpoints WHERE key = ?", [.text("channel:\(ada)")]).first?.integer("entry") == 50)
  #expect(try database.query("SELECT entry FROM channel_checkpoints WHERE key = 'channel:e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429'")
    .first?.integer("entry") == 30)
  #expect(try database.query("SELECT name FROM sqlite_master WHERE name LIKE 'bot%'").isEmpty)
  await library.close()
}
