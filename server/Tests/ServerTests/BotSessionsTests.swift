import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private struct LinkedServer {
  let server: WovenServer
  let socket: String

  static func start(name: String, tailnet: StandInTailnet, runtime: StandInRuntime) async throws -> LinkedServer {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: ("127.0.0.1", 0), appVersion: "test", machineName: name,
      tailnet: tailnet, runtimes: [runtime], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    return LinkedServer(server: try await WovenServer.start(options), socket: socket)
  }

  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
    return client
  }
}

private func text(_ result: ToolResult) -> String {
  result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
}

/// Waits until `check` holds, for up to ten seconds.
private func eventually(_ check: () async throws -> Bool) async throws -> Bool {
  for _ in 0..<400 {
    if try await check() { return true }
    try await Task.sleep(for: .milliseconds(25))
  }
  return false
}

@Test(.timeLimit(.minutes(1)))
func aBotStartsSteersAndFollowsASessionOnAnotherMachine() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let gate = StandInRuntime.Gate()
  let a = try await LinkedServer.start(name: "Studio", tailnet: tailnetA, runtime: StandInRuntime())
  let b = try await LinkedServer.start(name: "Laptop", tailnet: tailnetB, runtime: StandInRuntime(gate: gate))
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()

  // The bot lives on the Studio; the Laptop has a folder of its own.
  try await a.server.library.saveBotMirror(BotMirror(
    bot: .init(id: "b1", name: "Scout", trashed: false,
               createdAt: Date()),
    chats: [.init(sessionID: "bot:studio:b1:1", botID: "b1", conversationID: 1, kind: .main,
                  parentConversationID: nil, title: "Scout", pinned: false, createdAt: Date())],
    items: [], checkpoint: "bot:b1", upTo: 0))
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("woven-repo-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let onB = try await b.connect()
  let folder = try await onB.call(CreateFolder(name: "Repo", path: directory.path))
  #expect(try await eventually { try await a.server.library.folder(folder.id) != nil })
  #expect(try await eventually { try await b.server.library.savedBots().bots.contains { $0.id == "b1" } })

  let tools = try #require(await a.server.bots.toolsForTests)
  let bot = ToolCaller(machineID: a.server.machineID, botID: "b1")
  let places = await tools.call("list_places", arguments: .object([:]), caller: bot)
  let laptop = try #require(places.structuredContent?["machines"]?.array?.first { $0["id"]?.string == b.server.machineID },
                            "\(text(places))")
  #expect(laptop["online"] == .bool(true) && laptop["runtimes"] == .array([.string(StandInRuntime.kind.rawValue)]), "\(text(places))")
  let repo = places.structuredContent?["projects"]?.array?.first { $0["id"]?.string == folder.projectID }
  #expect(repo?["name"]?.string == "Repo" && repo?["startsOn"]?.string == b.server.machineID
          && repo?["folders"]?.array?.first?["path"]?.string == folder.path, "\(text(places))")

  let started = await tools.call("start_session", arguments: .object([
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Map"), "message": .string("Map the repo."),
    "projectID": .string(folder.projectID)]), caller: bot)
  #expect(!started.isError, "\(text(started))")
  let sessionID = try #require(started.structuredContent?["sessionID"]?.string)
  #expect(started.structuredContent?["machineID"]?.string == b.server.machineID)
  let session = try #require(try await b.server.library.session(sessionID))
  #expect(session.machineID == b.server.machineID && session.directory == folder.path)

  // The turn is held after its first piece, so the follow-up steers it.
  let sent = await tools.call("send_to_session", arguments: .object([
    "sessionID": .string(sessionID), "text": .string("Count the files too.")]), caller: bot)
  #expect(!sent.isError, "\(text(sent))")
  let listed = await tools.call("list_sessions", arguments: .object([:]), caller: bot)
  let map = listed.structuredContent?["sessions"]?.array?.first { $0["id"]?.string == sessionID }
  #expect(map?["title"]?.string == "Map" && map?["runtime"]?.string == StandInRuntime.kind.rawValue
          && map?["machine"]?.string == "Laptop" && map?["state"]?.string == "running", "\(text(listed))")
  // The Laptop says what its runtimes offer, and changes the session it runs.
  let models = await tools.call("list_models", arguments: .object(["projectID": .string(folder.projectID)]), caller: bot)
  let offered = models.structuredContent?["runtimes"]?.array?.first { $0["runtime"]?.string == StandInRuntime.kind.rawValue }
  #expect(models.structuredContent?["machine"]?.string == "Laptop"
          && offered?["models"]?.array?.compactMap { $0["id"]?.string } == ["stand-in"], "\(text(models))")
  let changed = await tools.call("configure_session", arguments: .object([
    "sessionID": .string(sessionID), "model": .string("Stand-in")]), caller: bot)
  #expect(changed.structuredContent?["model"]?.string == "stand-in" && changed.structuredContent?["turnRunning"] == .bool(true),
          "\(text(changed))")
  let reading = await tools.call("read_session", arguments: .object(["sessionID": .string(sessionID)]), caller: bot)
  #expect(reading.structuredContent?["title"]?.string == "Map" && reading.structuredContent?["machine"]?.string == "Laptop"
          && reading.structuredContent?["state"]?.string == "running", "\(text(reading))")

  // A caller that never touched the session may not stop it; the bot that started it may.
  let stranger = ToolCaller(machineID: a.server.machineID, botID: "b2")
  let refused = await tools.call("stop_session", arguments: .object(["sessionID": .string(sessionID)]), caller: stranger)
  #expect(refused.isError && text(refused).contains("only a session you started"), "\(text(refused))")
  let stopped = await tools.call("stop_session", arguments: .object(["sessionID": .string(sessionID)]), caller: bot)
  // The reply comes once the turn has ended, and says so.
  #expect(stopped.structuredContent == .object(["sessionID": .string(sessionID), "stopped": .bool(true), "state": .string("idle")]),
          "\(text(stopped))")
  #expect(try await eventually {
    try await onB.call(SessionItems(sessionID: sessionID)).contains { if case .notice(let notice) = $0.content { return notice.kind == .stoppedByParent && notice.text.contains("Scout") }
      return false }
  })
  await gate.open()

  // It goes on when the bot sends to it again, and every message on B is the bot's.
  let again = await tools.call("send_to_session", arguments: .object([
    "sessionID": .string(sessionID), "text": .string("Keep going.")]), caller: bot)
  #expect(!again.isError, "\(text(again))")
  #expect(try await eventually {
    let read = await tools.call("read_session", arguments: .object(["sessionID": .string(sessionID)]), caller: bot).structuredContent
    let transcript = read?["text"]?.string ?? ""
    return read?["state"]?.string == "idle" && transcript.contains("Scout: Keep going.") && transcript.contains("This message is from the channel")
  })
  // The last item read is the last thing said, not the turn's end.
  let last = await tools.call("read_session", arguments: .object(["sessionID": .string(sessionID), "limit": .integer(1)]),
                              caller: bot).structuredContent
  #expect(last?["text"]?.string?.hasPrefix("#") == true, "\(String(describing: last))")
  let idle = await tools.call("stop_session", arguments: .object(["sessionID": .string(sessionID)]), caller: bot)
  #expect(idle.structuredContent == .object(["sessionID": .string(sessionID), "state": .string("idle")]), "\(text(idle))")
  let messages = try await onB.call(SessionItems(sessionID: sessionID)).filter {
    if case .userMessage = $0.content { true } else { false }
  }
  #expect(messages.map(\.content) == [.userMessage(text: "Map the repo."), .userMessage(text: "Count the files too."),
                                       .userMessage(text: "Keep going.")])
  #expect(messages.allSatisfy { $0.author == ItemAuthor(botID: "b1", name: "Scout") })
}

@Test(.timeLimit(.minutes(1)))
func aBotHearsOnceInItsChatWhenEachTurnItAskedForEnds() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await LinkedServer.start(name: "Studio", tailnet: tailnetA, runtime: StandInRuntime())
  let b = try await LinkedServer.start(name: "Laptop", tailnet: tailnetB, runtime: StandInRuntime())
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()

  // The bot and its main chat live on the Studio, which runs the channel; the
  // thread it speaks from is not saved yet.
  let prefix = "bot:\(UUID().uuidString):b1"
  let chatID = "\(prefix):7", mainID = "\(prefix):1"
  let bot1 = BotMirror.Bot(id: "b1", name: "Scout", trashed: false,
                           createdAt: Date())
  let main = BotMirror.Chat(sessionID: mainID, botID: "b1", conversationID: 1, kind: .main, parentConversationID: nil,
                            title: "Scout", pinned: false, createdAt: Date())
  try await a.server.library.saveBotMirror(BotMirror(bot: bot1, chats: [main], items: [], checkpoint: "bot:b1", upTo: 0))
  let tools = try #require(await a.server.bots.toolsForTests)
  let sent = Mutex<[JSONValue]>([])
  await tools.subagents.setBotDelivery { request in
    sent.withLock { $0.append(request) }
    return .object(["conversationId": .integer(7)])
  }
  for (node, other) in [(a, b), (b, a)] {
    let client = try await node.connect()
    #expect(try await eventually { try await client.call(ListMachines()).contains { $0.machine.id == other.server.machineID && $0.online } })
  }

  let bot = ToolCaller(machineID: a.server.machineID, botID: "b1", botConversation: BotConversation(id: 7, threadTitle: "Mapping"))
  let started = await tools.call("start_session", arguments: .object([
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Map"), "message": .string("Map the repo."),
    "machineID": .string(b.server.machineID), "independent": .bool(false)]), caller: bot)
  let sessionID = try #require(started.structuredContent?["sessionID"]?.string, "\(text(started))")
  #expect(started.structuredContent?["next"]?.string?.contains("comes to this chat") == true, "\(text(started))")
  // A managed session of the thread, even asked for a subagent, as the Studio decided before it went on.
  #expect(started.structuredContent?["independent"] == .bool(true), "\(text(started))")
  let remote = try #require(try await b.server.library.session(sessionID))
  #expect(remote.parentID == chatID && remote.independent == true && remote.subagentParentID == nil)

  // Its finished turn goes to the bot's thread once, as the thread is saved,
  // with the record saved there.
  try await Task.sleep(for: .milliseconds(600))
  #expect(sent.withLock { $0.isEmpty })
  try await a.server.library.saveBotMirror(BotMirror(bot: bot1, chats: [main, .init(
    sessionID: chatID, botID: "b1", conversationID: 7, kind: .thread, parentConversationID: 1, title: "Mapping",
    pinned: false, createdAt: Date())], items: [], checkpoint: "bot:b1", upTo: 0))
  func reports(in chat: String = chatID) async throws -> [Notice] {
    try await a.server.library.items(sessionID: chat).compactMap { item in
      if case .notice(let notice) = item.content, notice.kind == .subagentReport { notice } else { nil }
    }
  }
  #expect(try await eventually { try await reports().count == 1 })
  let first = try #require(sent.withLock { $0.first })
  #expect(first["botId"]?.string == "b1" && first["conversationId"] == .integer(7) && first["routing"]?.string == "reply"
          && first["from"]?["sessionId"]?.string == sessionID && first["deliveryId"]?.string?.hasPrefix("report:") == true)
  #expect(first["text"]?.string?.contains("the sessions you started report") == true, "\(first)")
  // The session was told its last reply is its report, not to message the bot.
  let told = await tools.call("read_session", arguments: .object(["sessionID": .string(sessionID)]), caller: bot)
  #expect(told.structuredContent?["text"]?.string?.contains("your last reply reaches it as your report") == true, "\(text(told))")

  // Another turn it asks for reports again; nothing is said twice.
  _ = await tools.call("send_to_session", arguments: .object(["sessionID": .string(sessionID), "text": .string("Count the files.")]),
                       caller: bot)
  #expect(try await eventually { try await reports().count == 2 })
  try await Task.sleep(for: .milliseconds(600))
  let deliveries = sent.withLock { $0 }
  #expect(deliveries.count == 2 && deliveries[0]["deliveryId"] != deliveries[1]["deliveryId"])

  // With its thread deleted, what was reported there is not sent again, and
  // the next turn reports to the bot's main chat.
  // Simulate a legacy mirror tombstone, without a user deletion of the tree.
  try await a.server.library.delete("sessions", id: chatID)
  try await Task.sleep(for: .milliseconds(600))
  #expect(sent.withLock { $0.count } == 2)
  _ = await tools.call("send_to_session", arguments: .object(["sessionID": .string(sessionID), "text": .string("And the tests.")]),
                       caller: bot)
  #expect(try await eventually { try await reports(in: mainID).count == 1 })
  try await Task.sleep(for: .milliseconds(600))
  #expect(sent.withLock { $0.count } == 3 && sent.withLock { $0[2]["conversationId"] } == .integer(1))
}
