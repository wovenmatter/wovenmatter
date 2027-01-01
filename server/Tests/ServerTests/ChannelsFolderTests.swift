import Foundation
import Testing
@testable import WovenLibrary
import WovenProtocol
@testable import WovenServerCore
@testable import WovenServerKit

// A server's data folder as an earlier release left it, before the channels'
// names changed: the channels' folder and store, the runtime's folder with a
// move's markers, and the folders a move sends and receives through. The
// store is the runtime's own fixture (`channels/test/fixtures/earlier-store.sql`),
// with a write still in its write-ahead log, as a runtime that stopped
// without closing it leaves it; the library is Mac A's
// (`LibrarySyncTests/Fixtures/earlier-library-a.sql`), whose usage was read
// from that store.

private let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent()
private let fixtures = repository.appendingPathComponent("server/Tests/LibrarySyncTests/Fixtures")

private func temporaryFolder() throws -> URL {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("woven-channels-folder-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}

private func write(_ text: String, _ url: URL) throws {
  try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
  try Data(text.utf8).write(to: url)
}

/// The earlier store at `url`, with `walOnly` noted in its write-ahead log only.
private func earlierStore(_ url: URL) throws {
  try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
  let staging = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: staging) }
  let path = staging.appendingPathComponent("bots.sqlite").path
  // The AUTOINCREMENT table makes `sqlite_sequence`; only SQLite's shell may make it itself.
  let sql = try String(contentsOf: repository.appendingPathComponent("channels/test/fixtures/earlier-store.sql"), encoding: .utf8)
    .replacingOccurrences(of: "CREATE TABLE IF NOT EXISTS sqlite_sequence(name,seq);\n", with: "")
  try withExtendedLifetime(try Connection(path: path, readOnly: false)) { connection in
    try connection.execute(sql)
    _ = try connection.query("PRAGMA journal_mode = WAL")
    _ = try connection.query("PRAGMA wal_autocheckpoint = 0")
    try connection.execute("INSERT INTO bot_notes VALUES ('walOnly', 'kept', '2026-12-16T00:00:00.000Z')")
    // Copied while it is open: the file and its log, as a stopped runtime left them.
    for suffix in ["", "-wal", "-shm"] {
      try FileManager.default.copyItem(atPath: path + suffix, toPath: url.path + suffix)
    }
  }
}

/// An earlier release's data folder at `folder`.
private func earlierDataFolder(_ folder: URL) throws {
  try earlierStore(folder.appendingPathComponent("bots/bots.sqlite"))
  try write(#"{"bot_to_bot":{"enabled":true,"maxTurns":3},"memory":{"bot":"text stays"}}"#,
            folder.appendingPathComponent("bots/settings.json"))
  try write(#"{"models":["faux-1"]}"#, folder.appendingPathComponent("bots/provider-models/faux.json"))
  try write("", folder.appendingPathComponent("bots/earlier-engine-emptied"))
  let runtime = folder.appendingPathComponent("bots-runtime")
  try write(#"{"dataDir":"\#(folder.path)/bots","socket":"/tmp/bots.sock"}"#, runtime.appendingPathComponent("config.json"))
  try write(#"{"stints":[{"id":"1a2b3c4d","from":1797000000000}]}"#, runtime.appendingPathComponent("stints.json"))
  try write("1a2b3c4d\n", runtime.appendingPathComponent("tenure"))
  try write("move-0", runtime.appendingPathComponent("move-committed"))
  try write("earlier runtime log\n", runtime.appendingPathComponent("runtime.log"))
  for (marker, fixture) in [("move-out.json", "earlier-move-out-sending.json"), ("move-in.json", "earlier-move-in-receiving.json")] {
    try FileManager.default.copyItem(at: fixtures.appendingPathComponent(fixture), to: runtime.appendingPathComponent(marker))
  }
  try write("piece", folder.appendingPathComponent("bots-transfer/move-1/0"))
  try write("piece", folder.appendingPathComponent("bots-incoming/move-2/0"))
}

/// The channels' folder an earlier release kept in the data folder `folder`.
func earlierChannelsFolder(_ folder: URL) -> URL { folder.appendingPathComponent("bots", isDirectory: true) }

/// An earlier release's store in the data folder `folder`, with the channel
/// Ada, held open, as Pi Durable keeps it, until the connection goes.
func earlierStoreInUse(in folder: URL) throws -> Connection {
  let store = earlierChannelsFolder(folder).appendingPathComponent("bots.sqlite")
  try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
  let connection = try Connection(path: store.path, readOnly: false)
  _ = try connection.query("PRAGMA journal_mode = WAL")
  try connection.execute("""
    CREATE TABLE bot_bots (id TEXT PRIMARY KEY, name TEXT NOT NULL, schema_prefix TEXT NOT NULL);
    INSERT INTO bot_bots VALUES ('b1', 'Ada', 'bot_b1_');
    """)
  return connection
}

/// Every file under `folder` but the library: a store as its schema and rows,
/// the rest as its text, with the folder's own path as `D`.
private func snapshot(_ folder: URL) throws -> [String: String] {
  var result: [String: String] = [:]
  let base = folder.resolvingSymlinksInPath().path + "/"
  guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return [:] }
  for case let url as URL in walker where (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
    let path = String(url.resolvingSymlinksInPath().path.dropFirst(base.count))
    // SQLite's shared memory, which reading the store may change.
    guard !path.hasPrefix("library.sqlite"), !path.hasSuffix("-shm") else { continue }
    result[path] = url.pathExtension == "sqlite" ? try storeRows(url.path)
      : String(decoding: try Data(contentsOf: url), as: UTF8.self).replacingOccurrences(of: folder.path, with: "D")
  }
  return result
}

private func storeRows(_ path: String) throws -> String {
  let database = try ReadOnlyDatabase(path: path)
  var lines: [String] = []
  for object in try database.query("SELECT type, name, sql FROM sqlite_master ORDER BY type, name") {
    lines.append("\(object.text("type") ?? "") \(object.text("name") ?? "") \(object.text("sql") ?? "")")
    guard object.text("type") == "table", let name = object.text("name") else { continue }
    let columns = try database.query("SELECT name FROM pragma_table_info(?) ORDER BY cid", [.text(name)]).compactMap { $0.text("name") }
    let values = columns.map { "quote(\"\($0)\")" }.joined(separator: " || ',' || ")
    lines += try database.query("SELECT \(values) AS row FROM \"\(name)\" ORDER BY rowid").compactMap { $0.text("row") }
  }
  return lines.joined(separator: "\n")
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

/// What a clean conversion of the earlier folder leaves.
private func converted() throws -> [String: String] {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  try earlierDataFolder(folder)
  #expect(try ChannelsConversion.convertDataFolder(folder, stopRuntime: { _ in }) == [])
  return try snapshot(folder)
}

/// An earlier data folder converts to the channels' names once: the store with
/// what its log held, its settings, the markers' channel, and everything
/// else as it was. A leftover runtime is stopped first; once converted,
/// nothing is done again.
@Test func anEarlierDataFolderConvertsOnce() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  try earlierDataFolder(folder)
  let earlier = try snapshot(folder)
  var stopped: [String] = []
  #expect(try ChannelsConversion.convertDataFolder(folder, stopRuntime: { stopped.append($0) }) == [])
  #expect(stopped == [folder.appendingPathComponent("bots-runtime/config.json").path])
  let after = try snapshot(folder)

  for name in ["bots", "bots-runtime", "bots-transfer", "bots-incoming"] {
    #expect(!exists(folder.appendingPathComponent(name)))
  }
  #expect(Set(after.keys) == [
    "channels/channels.sqlite", "channels/settings.json", "channels/provider-models/faux.json", "channels/earlier-engine-emptied",
    "channels-runtime/config.json", "channels-runtime/stints.json", "channels-runtime/tenure", "channels-runtime/move-committed",
    "channels-runtime/runtime.log", "channels-runtime/move-out.json", "channels-runtime/move-in.json",
    "channels-transfer/move-1/0", "channels-incoming/move-2/0",
  ])
  // Moved as they were; the runtime's config is written again as it starts.
  for name in ["provider-models/faux.json", "earlier-engine-emptied"] {
    #expect(after["channels/" + name] == earlier["bots/" + name])
  }
  for name in ["config.json", "stints.json", "tenure", "move-committed", "runtime.log"] {
    #expect(after["channels-runtime/" + name] == earlier["bots-runtime/" + name])
  }
  #expect(after["channels-transfer/move-1/0"] == "piece" && after["channels-incoming/move-2/0"] == "piece")
  #expect(after["channels/settings.json"] == #"{"channel_to_channel":{"enabled":true,"maxTurns":3},"memory":{"bot":"text stays"}}"#)
  #expect(after["channels-runtime/move-out.json"] == earlier["bots-runtime/move-out.json"]?
    .replacingOccurrences(of: #""botID""#, with: #""channelID""#))
  #expect(after["channels-runtime/move-in.json"] == earlier["bots-runtime/move-in.json"]?
    .replacingOccurrences(of: #""botID""#, with: #""channelID""#))
  let markers = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: folder.appendingPathComponent("channels-runtime/move-out.json")))
  #expect(markers["channelID"] == "f5624e80-a82d-40df-b319-53dd986cb176" && markers["botID"] == nil)

  // The store: converted, with the log folded in, and one file.
  let store = folder.appendingPathComponent("channels/channels.sqlite")
  for suffix in ["-wal", "-shm", "-journal"] { #expect(!exists(URL(fileURLWithPath: store.path + suffix))) }
  let database = try ReadOnlyDatabase(path: store.path)
  #expect(try database.query("SELECT name FROM sqlite_master WHERE name LIKE 'bot%'").isEmpty)
  #expect(try database.query("SELECT name FROM channel_notes ORDER BY name").compactMap { $0.text("name") } == ["firstChannel", "walOnly"])
  #expect(try database.query("SELECT count(*) AS n FROM channels").first?.integer("n") == 3)

  // Again: nothing to do, and no runtime is looked for.
  stopped = []
  #expect(try ChannelsConversion.convertDataFolder(folder, stopRuntime: { stopped.append($0) }) == [])
  #expect(try stopped.isEmpty && snapshot(folder) == after)
  // A data folder that never had channels has nothing to convert.
  let new = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: new) }
  #expect(try ChannelsConversion.convertDataFolder(new, stopRuntime: { stopped.append($0) }) == [])
  #expect(try stopped.isEmpty && snapshot(new).isEmpty)
}

/// A conversion stopped after any of its steps finishes as one that never stopped.
@Test(arguments: 0...6) func aConversionStoppedPartWayFinishesTheSame(_ steps: Int) throws {
  let expected = try converted()
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  try earlierDataFolder(folder)
  func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
  func move(_ old: String, _ new: String) throws { try FileManager.default.moveItem(at: url(old), to: url(new)) }
  func edit(_ name: String, _ old: String, _ new: String) throws {
    let text = try String(contentsOf: url(name), encoding: .utf8)
    try Data(text.replacingOccurrences(of: old, with: new).utf8).write(to: url(name))
  }
  let done: [() throws -> Void] = [
    { try edit("bots-runtime/move-out.json", "botID", "channelID"); try edit("bots-runtime/move-in.json", "botID", "channelID") },
    { try move("bots-runtime", "channels-runtime") },
    { try move("bots-transfer", "channels-transfer"); try move("bots-incoming", "channels-incoming") },
    { try ChannelsConversion.convertStore(at: url("bots/bots.sqlite").path) },
    { try move("bots/bots.sqlite", "bots/channels.sqlite") },
    { try edit("bots/settings.json", "bot_to_bot", "channel_to_channel") },
  ]
  for step in done.prefix(steps) { try step() }
  #expect(try ChannelsConversion.convertDataFolder(folder, stopRuntime: { _ in }) == [])
  #expect(try snapshot(folder) == expected)
}

/// The store stays where it is while something still has it open; once it is
/// free, the conversion finishes as if it never stopped.
@Test func aStoreInUseStaysUntilItIsFree() throws {
  let expected = try converted()
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  try earlierDataFolder(folder)
  let store = folder.appendingPathComponent("bots/bots.sqlite")
  try withExtendedLifetime(try Connection(path: store.path, readOnly: false)) { other in
    _ = try other.query("SELECT count(*) FROM bot_bots")
    #expect(throws: (any Error).self) { try ChannelsConversion.convertDataFolder(folder, stopRuntime: { _ in }) }
    #expect(try !ReadOnlyDatabase(path: store.path).query("SELECT 1 FROM sqlite_master WHERE name = 'bot_bots'").isEmpty)
    #expect(!exists(folder.appendingPathComponent("channels")))
  }
  #expect(try ChannelsConversion.convertDataFolder(folder, stopRuntime: { _ in }) == [])
  #expect(try snapshot(folder) == expected)
}

/// With a channels' store there already, the earlier folder is left as it is,
/// and said so; with only a channels' folder, the earlier store and files
/// move into it, beside what it has.
@Test func aChannelsFolderThereAlreadyKeepsWhatItHas() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  try earlierDataFolder(folder)
  try write("newer", folder.appendingPathComponent("channels/provider-models/faux.json"))
  try Connection(path: folder.appendingPathComponent("channels/channels.sqlite").path, readOnly: false)
    .execute("CREATE TABLE channels (id TEXT PRIMARY KEY)")
  let earlier = try snapshot(folder).filter { $0.key.hasPrefix("bots/") || $0.key.hasPrefix("channels/") }
  let notes = try ChannelsConversion.convertDataFolder(folder, stopRuntime: { _ in })
  #expect(notes.count == 1 && notes.first?.contains("has the channels' store") == true)
  #expect(try snapshot(folder).filter { $0.key.hasPrefix("bots/") || $0.key.hasPrefix("channels/") } == earlier)
  #expect(exists(folder.appendingPathComponent("channels-runtime")) && !exists(folder.appendingPathComponent("bots-runtime")))

  try FileManager.default.removeItem(at: folder.appendingPathComponent("channels/channels.sqlite"))
  let merged = try ChannelsConversion.convertDataFolder(folder, stopRuntime: { _ in })
  #expect(merged.count == 1 && merged.first?.contains("is left with what") == true)
  let after = try snapshot(folder)
  #expect(after["channels/provider-models/faux.json"] == "newer" && after["bots/provider-models/faux.json"] == #"{"models":["faux-1"]}"#)
  #expect(after["channels/settings.json"]?.contains("channel_to_channel") == true && after["channels/earlier-engine-emptied"] == "")
  #expect(try !ReadOnlyDatabase(path: folder.appendingPathComponent("channels/channels.sqlite").path)
    .query("SELECT 1 FROM sqlite_master WHERE name = 'channels'").isEmpty)
}

/// A merge into a channels' folder moves the store last, so one stopped part
/// way has the store still to move, and finishes when it runs again.
@Test func aMergeStoppedBeforeItsStoreFinishes() throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  try earlierDataFolder(folder)
  func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
  try write("newer", url("channels/provider-models/faux.json"))
  // Stopped after the settings moved, before the store did.
  try ChannelsConversion.convertStore(at: url("bots/bots.sqlite").path)
  try FileManager.default.moveItem(at: url("bots/bots.sqlite"), to: url("bots/channels.sqlite"))
  let settings = try String(contentsOf: url("bots/settings.json"), encoding: .utf8)
  try write(settings.replacingOccurrences(of: "bot_to_bot", with: "channel_to_channel"), url("channels/settings.json"))
  try FileManager.default.removeItem(at: url("bots/settings.json"))

  let notes = try ChannelsConversion.convertDataFolder(folder, stopRuntime: { _ in })
  #expect(notes.count == 1 && notes.first?.contains("is left with what") == true)
  let after = try snapshot(folder)
  #expect(Set(after.keys.filter { $0.hasPrefix("bots/") }) == ["bots/provider-models/faux.json"])
  #expect(after["channels/settings.json"]?.contains("channel_to_channel") == true && after["channels/earlier-engine-emptied"] == "")
  #expect(try !ReadOnlyDatabase(path: url("channels/channels.sqlite").path)
    .query("SELECT 1 FROM sqlite_master WHERE name = 'channels'").isEmpty)
}

/// The usage an earlier release read from the store is not counted again
/// once both are converted: the place it had read to holds.
@Test func usageReadBeforeTheConversionIsNotCountedAgain() async throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  try earlierDataFolder(folder)
  let library = folder.appendingPathComponent("library.sqlite").path
  try Connection(path: library, readOnly: false)
    .execute(try String(contentsOf: fixtures.appendingPathComponent("earlier-library-a.sql"), encoding: .utf8))
  func counted() throws -> [String] {
    try ReadOnlyDatabase(path: library).query("""
      SELECT (SELECT count(*) FROM usage_hours) || ' ' || (SELECT sum(requests) FROM usage_hours) || ' '
        || (SELECT sum(input_tokens + output_tokens + cache_read_tokens + cache_write_tokens) FROM usage_hours) || ' '
        || (SELECT count(*) FROM usage_responses) AS counted
      """).compactMap { $0.text("counted") }
  }
  let before = try counted()

  _ = try ChannelsConversion.convertDataFolder(folder, stopRuntime: { _ in })
  let opened = try await Library.open(folder: folder, machineName: "Mac A")
  let scanner = UsageScanner(library: opened, home: nil, stores: [(.channels, folder.appendingPathComponent("channels/channels.sqlite"))])
  let pass = await scanner.scan()
  #expect(pass.found == 0 && pass.added == 0)
  #expect(try counted() == before)
  #expect(try await opened.usageSources().keys.contains(UsageScanner.channelsStoreSource))
}

/// The usage source the conversion gives the store is the one the scanner reads it under.
@Test func theStoresUsageSourceIsTheScannersOwn() {
  #expect(ChannelsConversion.usageSource("channels", "store") == UsageScanner.channelsStoreSource)
}

/// A runtime an earlier release left running with the earlier config is
/// stopped, even one that does not stop when asked; another is left alone.
@Test(.timeLimit(.minutes(1))) func aRuntimeLeftRunningIsStopped() async throws {
  let folder = try temporaryFolder()
  defer { try? FileManager.default.removeItem(at: folder) }
  let config = folder.appendingPathComponent("bots-runtime/config.json").path
  func start(_ script: String, _ config: String) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script, "woven-bots", "serve", "--config", config]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    return process
  }
  let polite = try start("while :; do sleep 0.1; done", config)
  let stubborn = try start("trap '' TERM; while :; do sleep 0.1; done", config)
  let other = try start("while :; do sleep 0.1; done", folder.appendingPathComponent("channels-runtime/config.json").path)
  defer { other.terminate() }
  #if os(Linux)
  // A shell whose one script only ends with that text.
  let shell = Process()
  shell.executableURL = URL(fileURLWithPath: "/bin/sh")
  shell.arguments = ["-c", "while :; do sleep 0.1; done # --config " + config]
  try shell.run()
  defer { shell.terminate() }
  #endif

  stopRuntimes(configuredBy: config)
  polite.waitUntilExit()
  stubborn.waitUntilExit()
  #expect(polite.terminationReason == .uncaughtSignal && polite.terminationStatus == SIGTERM)
  #expect(stubborn.terminationReason == .uncaughtSignal && stubborn.terminationStatus == SIGKILL)
  #expect(other.isRunning)
  #if os(Linux)
  #expect(shell.isRunning)
  #endif
}

/// Linux lists a process's arguments apart, and a runtime is told by its last
/// two: text that only ends like them is another person's process to leave alone.
@Test func aRuntimeIsToldByItsWholeArguments() {
  let config = "/data of mine/channels-runtime/config.json"
  func matches(_ arguments: String...) -> Bool { commandLine(Data(arguments.map { $0 + "\0" }.joined().utf8), configures: config) }
  #expect(matches("node", "cli.ts", "serve", "--config", config))
  #expect(commandLine(Data("node\0--config\0\(config)".utf8), configures: config))
  #expect(!matches("sh", "-c", "node cli.ts serve --config " + config))
  #expect(!matches("sh", "-c", "tail", "serve --config", config))
  #expect(!matches("node", "--config", config, ""))
  #expect(!matches("node", "--config", "/another" + config))
  #expect(!matches() && !matches(config))
}
