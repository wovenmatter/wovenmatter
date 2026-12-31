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
func aChannelStartsSteersAndFollowsASessionOnAnotherMachine() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let gate = StandInRuntime.Gate()
  let a = try await LinkedServer.start(name: "Studio", tailnet: tailnetA, runtime: StandInRuntime())
  let b = try await LinkedServer.start(name: "Laptop", tailnet: tailnetB, runtime: StandInRuntime(gate: gate))
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()

  // The channel lives on the Studio; the Laptop has a folder of its own.
  try await a.server.library.saveChannelMirror(ChannelMirror(
    channel: .init(id: "b1", name: "Scout", trashed: false,
               createdAt: Date()),
    chats: [.init(sessionID: "channel:studio:b1:1", channelID: "b1", conversationID: 1, kind: .main,
                  parentConversationID: nil, title: "Scout", pinned: false, createdAt: Date())],
    items: [], checkpoint: "channel:b1", upTo: 0))
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("woven-repo-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let onB = try await b.connect()
  let folder = try await onB.call(CreateFolder(name: "Repo", path: directory.path))
  #expect(try await eventually { try await a.server.library.folder(folder.id) != nil })
  #expect(try await eventually { try await b.server.library.savedChannels().channels.contains { $0.id == "b1" } })

  let tools = try #require(await a.server.channels.toolsForTests)
  let channel = ToolCaller(machineID: a.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 1))
  let places = await tools.call("list_places", arguments: .object([:]), caller: channel)
  let laptop = try #require(places.structuredContent?["machines"]?.array?.first { $0["id"]?.string == b.server.machineID },
                            "\(text(places))")
  #expect(laptop["online"] == .bool(true) && laptop["runtimes"] == .array([.string(StandInRuntime.kind.rawValue)]), "\(text(places))")
  let repo = places.structuredContent?["projects"]?.array?.first { $0["id"]?.string == folder.projectID }
  #expect(repo?["name"]?.string == "Repo" && repo?["startsOn"]?.string == b.server.machineID
          && repo?["folders"]?.array?.first?["path"]?.string == folder.path, "\(text(places))")

  let started = await tools.call("start_session", arguments: .object([
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Map"), "message": .string("Map the repo."),
    "projectID": .string(folder.projectID)]), caller: channel)
  #expect(!started.isError, "\(text(started))")
  let sessionID = try #require(started.structuredContent?["sessionID"]?.string)
  #expect(started.structuredContent?["machineID"]?.string == b.server.machineID)
  let session = try #require(try await b.server.library.session(sessionID))
  #expect(session.machineID == b.server.machineID && session.directory == folder.path)

  // The turn is held after its first piece, so the follow-up steers it.
  let sent = await tools.call("send_to_session", arguments: .object([
    "sessionID": .string(sessionID), "text": .string("Count the files too.")]), caller: channel)
  #expect(!sent.isError, "\(text(sent))")
  let listed = await tools.call("list_sessions", arguments: .object([:]), caller: channel)
  let map = listed.structuredContent?["sessions"]?.array?.first { $0["id"]?.string == sessionID }
  #expect(map?["title"]?.string == "Map" && map?["runtime"]?.string == StandInRuntime.kind.rawValue
          && map?["machine"]?.string == "Laptop" && map?["state"]?.string == "running", "\(text(listed))")
  // The Laptop says what its runtimes offer, and changes the session it runs.
  let models = await tools.call("list_models", arguments: .object(["projectID": .string(folder.projectID)]), caller: channel)
  let offered = models.structuredContent?["runtimes"]?.array?.first { $0["runtime"]?.string == StandInRuntime.kind.rawValue }
  #expect(models.structuredContent?["machine"]?.string == "Laptop"
          && offered?["models"]?.array?.compactMap { $0["id"]?.string } == ["stand-in"], "\(text(models))")
  let changed = await tools.call("configure_session", arguments: .object([
    "sessionID": .string(sessionID), "model": .string("Stand-in")]), caller: channel)
  #expect(changed.structuredContent?["model"]?.string == "stand-in" && changed.structuredContent?["turnRunning"] == .bool(true),
          "\(text(changed))")
  let reading = await tools.call("read_session", arguments: .object(["sessionID": .string(sessionID)]), caller: channel)
  #expect(reading.structuredContent?["title"]?.string == "Map" && reading.structuredContent?["machine"]?.string == "Laptop"
          && reading.structuredContent?["state"]?.string == "running", "\(text(reading))")

  // A caller that never touched the session may not stop it; the channel that started it may.
  let stranger = ToolCaller(machineID: a.server.machineID, channelID: "b2", channelConversation: ChannelConversation(id: 1))
  let refused = await tools.call("stop_session", arguments: .object(["sessionID": .string(sessionID)]), caller: stranger)
  #expect(refused.isError && text(refused).contains("only a session you started"), "\(text(refused))")
  let stopped = await tools.call("stop_session", arguments: .object(["sessionID": .string(sessionID)]), caller: channel)
  // The reply comes once the turn has ended, and says so.
  #expect(stopped.structuredContent == .object(["sessionID": .string(sessionID), "stopped": .bool(true), "state": .string("idle")]),
          "\(text(stopped))")
  #expect(try await eventually {
    try await onB.call(SessionItems(sessionID: sessionID)).contains { if case .notice(let notice) = $0.content { return notice.kind == .stoppedByParent && notice.text.contains("Scout") }
      return false }
  })
  await gate.open()

  // It goes on when the channel sends to it again, and every message on B is the channel's.
  let again = await tools.call("send_to_session", arguments: .object([
    "sessionID": .string(sessionID), "text": .string("Keep going.")]), caller: channel)
  #expect(!again.isError, "\(text(again))")
  #expect(try await eventually {
    let read = await tools.call("read_session", arguments: .object(["sessionID": .string(sessionID)]), caller: channel).structuredContent
    let transcript = read?["text"]?.string ?? ""
    return read?["state"]?.string == "idle" && transcript.contains("Scout: Keep going.") && transcript.contains("This message is from the channel")
  })
  // The last item read is the last thing said, not the turn's end.
  let last = await tools.call("read_session", arguments: .object(["sessionID": .string(sessionID), "limit": .integer(1)]),
                              caller: channel).structuredContent
  #expect(last?["text"]?.string?.hasPrefix("#") == true, "\(String(describing: last))")
  let idle = await tools.call("stop_session", arguments: .object(["sessionID": .string(sessionID)]), caller: channel)
  #expect(idle.structuredContent == .object(["sessionID": .string(sessionID), "state": .string("idle")]), "\(text(idle))")
  let messages = try await onB.call(SessionItems(sessionID: sessionID)).filter {
    if case .userMessage = $0.content { true } else { false }
  }
  #expect(messages.map(\.content) == [.userMessage(text: "Map the repo."), .userMessage(text: "Count the files too."),
                                       .userMessage(text: "Keep going.")])
  #expect(messages.allSatisfy { $0.author == ItemAuthor(channelID: "b1", name: "Scout", channelConversation: ChannelConversation(id: 1)) })
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aChannelHearsOnceInItsChatWhenEachTurnItAskedForEnds(moved: Bool) async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await LinkedServer.start(name: "Studio", tailnet: tailnetA, runtime: StandInRuntime())
  let b = try await LinkedServer.start(name: "Laptop", tailnet: tailnetB, runtime: StandInRuntime())
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()

  // The channel and its main chat live on the Studio, which runs the channel; the
  // thread it speaks from is not saved yet.
  let prefix = "channel:\(UUID().uuidString):b1"
  let chatID = "\(prefix):7", mainID = "\(prefix):1"
  let channel1 = ChannelMirror.Channel(id: "b1", name: "Scout", trashed: false,
                           createdAt: Date())
  let main = ChannelMirror.Chat(sessionID: mainID, channelID: "b1", conversationID: 1, kind: .main, parentConversationID: nil,
                            title: "Scout", pinned: false, createdAt: Date())
  try await a.server.library.saveChannelMirror(ChannelMirror(channel: channel1, chats: [main], items: [], checkpoint: "channel:b1", upTo: 0))
  let tools = try #require(await a.server.channels.toolsForTests)
  let sent = Mutex<[JSONValue]>([])
  await tools.subagents.setChannelDelivery { request in
    sent.withLock { $0.append(request) }
    return .object(["conversationId": .integer(7)])
  }
  for (node, other) in [(a, b), (b, a)] {
    let client = try await node.connect()
    #expect(try await eventually { try await client.call(ListMachines()).contains { $0.machine.id == other.server.machineID && $0.online } })
  }

  let channel = ToolCaller(machineID: a.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 7, threadTitle: "Mapping"))
  let started = await tools.call("start_session", arguments: .object([
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Map"), "message": .string("Map the repo."),
    "machineID": .string(b.server.machineID), "independent": .bool(false)]), caller: channel)
  let sessionID = try #require(started.structuredContent?["sessionID"]?.string, "\(text(started))")
  #expect(started.structuredContent?["next"]?.string?.contains("comes to this chat") == true, "\(text(started))")
  // A managed session of the thread, even asked for a subagent, as the Studio decided before it went on.
  #expect(started.structuredContent?["independent"] == .bool(true), "\(text(started))")
  // The chat shows a card for it, which comes with the call's result; a repeated call has none of its own.
  let card = try #require(try started.meta?["wovenSession"]?.decode(Notice.self), "\(String(describing: started.meta))")
  #expect(card.kind == .subagentStarted && card.text == "Started “Map”." && card.subagents?.map(\.sessionID) == [sessionID]
          && card.subagents?.first?.started?.runtime == StandInRuntime.kind)
  let repeated = await tools.call("start_session", arguments: .object([
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Map"), "message": .string("Map the repo."),
    "machineID": .string(b.server.machineID)]), caller: channel)
  #expect(repeated.structuredContent?["alreadyStarted"] == .bool(true) && repeated.meta == nil, "\(text(repeated))")
  let remote = try #require(try await b.server.library.session(sessionID))
  #expect(remote.parentID == chatID && remote.independent == true && remote.subagentParentID == nil)

  // Its finished turn goes to the channel's thread once, as the thread is saved,
  // with the record saved there.
  try await Task.sleep(for: .milliseconds(600))
  #expect(sent.withLock { $0.isEmpty })
  try await a.server.library.saveChannelMirror(ChannelMirror(channel: channel1, chats: [main, .init(
    sessionID: chatID, channelID: "b1", conversationID: 7, kind: .thread, parentConversationID: 1, title: "Mapping",
    pinned: false, createdAt: Date())], items: [], checkpoint: "channel:b1", upTo: 0))
  func reports(in chat: String = chatID) async throws -> [Notice] {
    try await a.server.library.items(sessionID: chat).compactMap { item in
      if case .notice(let notice) = item.content, notice.kind == .subagentReport { notice } else { nil }
    }
  }
  #expect(try await eventually { try await reports().count == 1 })
  // Where it stands is listed for its card, on the channel's machine too.
  let standing = try await a.server.library.sessions(ids: [sessionID], standing: true).first?.subagent
  #expect(standing?.outcome == .finished && standing?.working == false, "\(String(describing: standing))")
  let first = try #require(sent.withLock { $0.first })
  #expect(first["channelId"]?.string == "b1" && first["conversationId"] == .integer(7) && first["routing"]?.string == "reply"
          && first["from"]?["sessionId"]?.string == sessionID && first["deliveryId"]?.string?.hasPrefix("report:") == true)
  // Marked as a report with its outcome, which the chat shows in place of its words.
  #expect(first["report"]?.string == "finished" && first["text"]?.string?.contains("the sessions you started report") == true, "\(first)")
  // The session was told its last reply is its report, not to message the channel.
  let told = await tools.call("read_session", arguments: .object(["sessionID": .string(sessionID)]), caller: channel)
  #expect(told.structuredContent?["text"]?.string?.contains("your last reply reaches it as your report") == true, "\(text(told))")

  // Another turn it asks for reports again; nothing is said twice.
  _ = await tools.call("send_to_session", arguments: .object(["sessionID": .string(sessionID), "text": .string("Count the files.")]),
                       caller: channel)
  #expect(try await eventually { try await reports().count == 2 })
  try await Task.sleep(for: .milliseconds(600))
  let deliveries = sent.withLock { $0 }
  #expect(deliveries.count == 2 && deliveries[0]["deliveryId"] != deliveries[1]["deliveryId"])

  /// Asks the session something once its machine knows whether the channel's thread `chat` is there.
  func ask(_ words: String, as caller: ToolCaller, with chat: String, there: Bool) async throws {
    #expect(try await eventually { try await (b.server.library.session(chat) != nil) == there })
    let sent = await tools.call("send_to_session", arguments: .object(["sessionID": .string(sessionID), "text": .string(words)]), caller: caller)
    #expect(!sent.isError, "\(text(sent))")
  }
  // Its channel's chats come under new sessions as it moves, and a turn reports in the new one.
  var heldBy = prefix, asked = 2
  var chats = [main, ChannelMirror.Chat(sessionID: chatID, channelID: "b1", conversationID: 7, kind: .thread, parentConversationID: 1,
                                        title: "Mapping", pinned: false, createdAt: Date())]
  if moved {
    heldBy = "channel:\(UUID().uuidString):b1"
    try await a.server.library.removeChannelChats("b1")
    for index in chats.indices { chats[index].sessionID = "\(heldBy):\(chats[index].conversationID)" }
    try await a.server.library.saveChannelMirror(ChannelMirror(channel: channel1, chats: chats, items: [], checkpoint: "channel:b1", upTo: 0))
    try await ask("Once more.", as: channel, with: "\(heldBy):7", there: true)
    #expect(try await eventually { try await reports(in: "\(heldBy):7").count == 1 })
    asked = 3
  }
  let mainNow = "\(heldBy):1"

  // With its thread deleted, what was reported there is not sent again, and
  // the next turn reports to the channel's main chat, which looks after it now.
  try await a.server.library.saveChannelMirror(ChannelMirror(channel: channel1, chats: [chats[0]], deletedThreads: [.init(
    channelID: "b1", conversationID: 7, deletedAt: Date())],
                                                             items: [], checkpoint: "channel:b1", upTo: 0))
  try await Task.sleep(for: .milliseconds(600))
  #expect(sent.withLock { $0.count } == asked)
  #expect(try await reports(in: mainNow).isEmpty)
  let mainChat = ToolCaller(machineID: a.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 1))
  try await ask("And the tests.", as: mainChat, with: "\(heldBy):7", there: false)
  #expect(try await eventually { try await reports(in: mainNow).count == 1 })
  try await Task.sleep(for: .milliseconds(600))
  #expect(sent.withLock { $0.count } == asked + 1 && sent.withLock { $0[asked]["conversationId"] } == .integer(1))
  // A call of the deleted thread that its machine had already let through acts here as that thread, never as the main chat.
  let own = await tools.call("start_session", arguments: .object([
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Main's"), "message": .string("Map the docs."),
    "machineID": .string(b.server.machineID)]), caller: mainChat)
  let mains = try #require(own.structuredContent?["sessionID"]?.string, "\(text(own))")
  let late = ToolCaller(machineID: a.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 7, threadTitle: "Mapping"),
                        channelChatID: "\(heldBy):7")
  let there = try #require(await b.server.channels.toolsForTests)
  for tool in ["stop_session", "configure_session"] {
    let refused = await there.call(tool, arguments: .object(["sessionID": .string(mains), "model": .string("other")]), caller: late, forwarded: true)
    #expect(refused.isError && text(refused).contains("only a session you started"), "\(text(refused))")
  }
  let stopped = await tools.call("stop_session", arguments: .object(["sessionID": .string(sessionID)]), caller: mainChat)
  #expect(!stopped.isError, "\(text(stopped))")
}
