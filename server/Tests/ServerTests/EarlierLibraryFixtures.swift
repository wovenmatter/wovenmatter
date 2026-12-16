import Foundation
import Testing
@testable import WovenLibrary
import WovenProtocol
@testable import WovenServerCore
@testable import WovenServerKit

// Writes the fixtures the channels conversion tests read: two machines'
// libraries and the move markers, as releases before the channels rename
// wrote them, made by this release's own code. Nothing writes this format
// once the rename lands, so the dumps are kept and this file goes with the
// rename. Run once, on a Mac with `sqlite3`:
//
//   WOVEN_WRITE_EARLIER_FIXTURES=1 swift test --package-path server --filter writeEarlierFixtures

private let enabled = ProcessInfo.processInfo.environment["WOVEN_WRITE_EARLIER_FIXTURES"] == "1"
private let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent()
private let output = repository.appendingPathComponent("server/Tests/LibrarySyncTests/Fixtures", isDirectory: true)

private func shell(_ arguments: [String], input: String? = nil) throws -> String {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  process.arguments = arguments
  let out = Pipe()
  process.standardOutput = out
  if let input {
    let pipe = Pipe()
    process.standardInput = pipe
    try process.run()
    pipe.fileHandleForWriting.write(Data(input.utf8))
    try pipe.fileHandleForWriting.close()
  } else {
    try process.run()
  }
  let data = out.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else { throw RuntimeError.failed("\(arguments) failed") }
  return String(decoding: data, as: UTF8.self)
}

private func level(_ libraries: [Library]) async throws {
  for _ in 0..<2 {
    for from in libraries {
      for to in libraries where to !== from {
        while true {
          let page = try await from.pull(after: try await to.cursor(for: from.machineID), limit: 500)
          try await to.apply(page, from: from.machineID)
          if !page.more { break }
        }
      }
    }
  }
}

private let at = Date(timeIntervalSince1970: 1_797_000_000)

@Test(.enabled(if: enabled)) func writeEarlierFixtures() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("earlier-fixtures-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

  // Machine A hosts the channels of the earlier store fixture, as the runtime made it.
  let storeURL = root.appendingPathComponent("a-data/bots/bots.sqlite")
  try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
  let storeSQL = try String(contentsOf: repository.appendingPathComponent("bots/test/fixtures/earlier-store.sql"), encoding: .utf8)
  _ = try shell(["sqlite3", storeURL.path], input: storeSQL)
  let store = try ReadOnlyDatabase(path: storeURL.path)
  let channels = try store.query("SELECT id, name, deleted_at FROM bot_bots ORDER BY created_at")
  let ada = channels[0].text("id")!, bea = channels[1].text("id")!, cy = channels[2].text("id")!
  let thread = Int(try store.query("SELECT conversation_id FROM bot_threads").first!.integer("conversation_id")!)

  let a = try await Library.open(folder: root.appendingPathComponent("a-data"), machineName: "Mac A")
  let b = try await Library.open(folder: root.appendingPathComponent("b-data"), machineName: "Mac B")
  let hostA = a.machineID + ":1a2b3c4d", hostB = b.machineID + ":5e6f7a8b"
  func session(_ host: String, _ bot: String, _ conversation: Int) -> String {
    BotsMirrorMapping.botSession(host: host, botID: bot, conversationID: conversation)
  }
  let adaMain = session(hostA, ada, 1), adaThread = session(hostA, ada, thread), beaMain = session(hostA, bea, 1)

  // A's channels, their chats and items, with old words in their text.
  func item(_ session: String, _ key: String, _ content: ItemContent, author: ItemAuthor? = nil) -> BotMirror.Item {
    BotMirror.Item(id: "\(session):\(key)", sessionID: session, content: content, author: author, createdAt: at)
  }
  try await a.saveBotMirror(BotMirror(
    bot: BotMirror.Bot(id: ada, name: "Ada", trashed: false, createdAt: at),
    chats: [
      BotMirror.Chat(sessionID: adaMain, botID: ada, conversationID: 1, kind: .main, parentConversationID: nil, title: "Ada",
                     pinned: true, createdAt: at),
      BotMirror.Chat(sessionID: adaThread, botID: ada, conversationID: thread, kind: .thread, parentConversationID: 1,
                     title: "A thread", pinned: false, createdAt: at),
    ],
    items: [
      item(adaMain, "e1", .userMessage(text: "Hello. Earlier tools were message_bot and create_bot, with botID and bot:ids.")),
      item(adaMain, "e2", .assistantMessage(text: "See https://wovenmatter.com/bots for the bot: notes.")),
      item(adaMain, "e3", .userMessage(text: "From a session."), author: ItemAuthor(botID: nil, name: "Planner", sessionID: "s-planner")),
      item(adaThread, "e4", .userMessage(text: "In the thread.")),
    ],
    checkpoint: "bot:" + ada, upTo: 40))
  try await a.saveBotMirror(BotMirror(
    bot: BotMirror.Bot(id: bea, name: "Bea", trashed: false, createdAt: at),
    chats: [BotMirror.Chat(sessionID: beaMain, botID: bea, conversationID: 1, kind: .main, parentConversationID: nil,
                           title: "Bea", pinned: false, createdAt: at)],
    items: [item(beaMain, "e1", .userMessage(text: "Hello from the person."))],
    checkpoint: "bot:" + bea, upTo: 30))
  try await a.saveBotMirror(BotMirror(bot: BotMirror.Bot(id: cy, name: "Cy", trashed: true, createdAt: at), chats: [],
                                      items: [], checkpoint: "bot:" + cy, upTo: 0))
  // A chat deleted since: its session, chat row and items stay as tombstones.
  let gone = session(hostA, ada, thread + 1)
  try await a.saveBotMirror(BotMirror(
    bot: nil,
    chats: [BotMirror.Chat(sessionID: gone, botID: ada, conversationID: thread + 1, kind: .thread, parentConversationID: 1,
                           title: "Deleted thread", pinned: false, createdAt: at)],
    items: [item(gone, "e9", .userMessage(text: "Soon gone."))], checkpoint: "bot:" + ada, upTo: 41))
  try await a.deleteSession(gone)

  // A session Ada started, reporting to Ada's main chat, with the channel as its first speaker.
  try await a.put("sessions", id: "s-started", [
    "machine_id": .text(a.machineID), "runtime": .text(RuntimeKind.claudeCode.rawValue), "title": .text("Started by Ada"),
    "parent_id": .text(adaMain), "archived": .integer(1), "archived_by": .text(adaMain), "created_at": .integer(1_797_000_000_000),
  ])
  try await a.write { writer in
    _ = try Library.putItem(id: "s-started:1", sessionID: "s-started", content: .userMessage(text: "Count the bot: ids."),
                            author: ItemAuthor(botID: ada, name: "Ada", botConversation: BotConversation(id: 1)), createdAt: at, writer)
    var other = ItemAuthor(botID: ada, name: "Ada", sessionID: adaThread, botConversation: BotConversation(id: thread, threadTitle: "A thread"))
    other.otherBotChat = true
    _ = try Library.putItem(id: "s-started:2", sessionID: "s-started", content: .userMessage(text: "And the thread's."),
                            author: other, createdAt: at, writer)
    // Local rows that name a channel chat.
    try writer.db.run("INSERT INTO native_sessions (session_id, runtime, handle) VALUES (?, 'bots', ?)", [.text(adaMain), .text("\(ada)/1")])
    try writer.db.run("INSERT INTO earlier_native_sessions (session_id, runtime, handle) VALUES (?, 'bots', ?)",
                      [.text(adaThread), .text("\(ada)/\(thread)")])
    try writer.db.run("INSERT INTO schedule_state (schedule_id, stamp, session_id) VALUES ('task-1', '', ?)", [.text(adaMain)])
  }
  // A timer and a task a channel made, a run of it, a pull request and a browser tab of a channel chat.
  try await a.put("schedules", id: "timer-1", [
    "machine_id": .text(a.machineID), "kind": .text("timer"), "title": .text("Ping Ada"), "prompt": .text("Ping"),
    "session_id": .text(adaMain), "starts_at": .integer(1_797_100_000_000), "created_by": .text(adaMain), "created_at": .integer(1),
  ])
  try await a.put("schedules", id: "task-1", [
    "kind": .text("task"), "title": .text("Daily"), "prompt": .text("Report"), "session_id": .text(beaMain),
    "created_by": .text(beaMain), "edited_by": .text(adaThread), "edited_at": .integer(2), "created_at": .integer(1),
  ])
  try await a.put("schedule_runs", id: "task-1", [
    "schedule_id": .text("task-1"), "due_at": .integer(3), "ran_at": .integer(3), "machine_id": .text(a.machineID),
    "session_id": .text(beaMain),
  ])
  try await a.put("pull_requests", id: "pr-1", [
    "session_id": .text(adaMain), "machine_id": .text(a.machineID), "url": .text("https://github.com/o/r/pull/1"),
    "repository": .text("o/r"), "number": .integer(1),
  ])
  try await a.put("browser_tabs", id: "tab-1", [
    "url": .text("https://example.com"), "machine_id": .text(a.machineID), "session_id": .text(adaThread),
  ])

  // The settings every channel shares, and grants.
  try await _ = a.setSetting(botsSettingsSetting, to: .object([
    "userName": .string("Sam"),
    "bot_to_bot": .object(["max_rounds_per_request": .integer(3), "max_messages_per_hour_per_pair": .integer(12)]),
    "profiles": .object(["default": .object(["name": .string("Default"), "main": .string("faux/faux-1")])]),
  ]))
  try await _ = a.setSetting(botsWovenToolsSetting, to: .object([
    "paused": .bool(false), "denied": .array([.string(bea)]), "groups": .array([.string("chats")]),
    "botGroups": .object([ada: .array([.string("chats"), .string("notes")])]),
  ]))
  try await _ = a.setSetting("bots.host", to: .string(a.machineID))
  try await _ = a.setSetting("bots.resources", to: .object(["memory": .integer(4)]))
  try await _ = a.setSetting(BackgroundAccess.key(machine: a.machineID), to: .bool(true))
  try await _ = a.setSetting(BackgroundAccess.key(machine: a.machineID, bot: ada), to: .bool(true))

  // A's usage, read from the store as its server reads it.
  let scanner = UsageScanner(library: a, home: root.appendingPathComponent("home"), stores: [(.bots, storeURL)])
  _ = await scanner.scan()

  // Machine B: a channel of its own, its layout, a grant, and usage of its own.
  let dee = "0d0e0e00-1111-4222-8333-444455556666"
  let deeMain = session(hostB, dee, 1)
  try await b.saveBotMirror(BotMirror(
    bot: BotMirror.Bot(id: dee, name: "Dee", trashed: false, createdAt: at),
    chats: [BotMirror.Chat(sessionID: deeMain, botID: dee, conversationID: 1, kind: .main, parentConversationID: nil,
                           title: "Dee", pinned: false, createdAt: at)],
    items: [item(deeMain, "e1", .userMessage(text: "Hello Dee."))], checkpoint: "bot:" + dee, upTo: 5))
  try await _ = b.setSetting(botsLayoutSetting, to: .object([
    "groups": .array([.object(["id": .string("g1"), "name": .string("Helpers"), "members": .array([.string(dee), .string(ada)])])]),
    "order": .array([.string(bea)]),
  ]))
  try await _ = b.setSetting(BackgroundAccess.key(machine: b.machineID, bot: dee), to: .bool(true))
  let deePrefix = "bot_" + dee.replacingOccurrences(of: "-", with: "")
  _ = try await b.saveUsage([
    UsageEntry(id: "bots:call:7d1c", runtime: .bots, nativeSession: "\(dee)/1", woven: true, model: "faux/faux-1",
               at: at, input: 9, output: 2),
    UsageEntry(id: "bots:\(deePrefix):4:0", runtime: .bots, nativeSession: "\(dee)/1", woven: true, model: "faux/faux-1",
               at: at, input: 30, output: 5),
    UsageEntry(id: "bots:\(deePrefix):1:calls:faux/faux-1", runtime: .bots, nativeSession: "\(dee)/1", woven: true,
               model: "faux/faux-1", at: at, input: 4, output: 0),
  ], source: UsageSource(id: UsageScanner.botsStoreSource))

  try await level([a, b])
  await a.close()
  await b.close()
  for (name, folder) in [("a", "a-data"), ("b", "b-data")] {
    let dump = try shell(["sqlite3", root.appendingPathComponent("\(folder)/library.sqlite").path, ".dump"])
    try dump.write(to: output.appendingPathComponent("earlier-library-\(name).sql"), atomically: true, encoding: .utf8)
  }

  // The move markers at each step, as each side writes them.
  let encoder = JSONEncoder()
  for step in [OutgoingStep.sending, .started, .committing, .removing] {
    let marker = MoveMarker(id: "move-1", botID: ada, machineID: b.machineID, step: step)
    try encoder.encode(marker).write(to: output.appendingPathComponent("earlier-move-out-\(step.rawValue).json"))
  }
  for step in [IncomingStep.receiving, .installed] {
    let marker = MoveMarker(id: "move-2", botID: dee, machineID: a.machineID, step: step)
    try encoder.encode(marker).write(to: output.appendingPathComponent("earlier-move-in-\(step.rawValue).json"))
  }
}
