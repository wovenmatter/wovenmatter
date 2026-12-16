import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
#if canImport(Glibc)
import Glibc
#endif
@testable import WovenServerKit

private let appVersion = "test"

/// A channels runtime as the server sees it: a WebSocket server on the
/// socket its config names, answering requests, pushing messages and asking
/// the host interface, written in Swift so no Node runs. Its database is
/// `bots.json` in its data folder: the `mirror.bot` pushes of its channels,
/// made again on each connection; each channel's folder is
/// `<folders>/<botId>/notes.txt`.
private final class StandInBotsRuntime: Sendable {
  private struct State {
    var transport: (any MessageTransport)?
    var received: [JSONValue] = []
    var deletedThreads: Set<Int> = []
    var hostReplies: [String: CheckedContinuation<JSONValue, any Error>] = [:]
    var listener: Listener?
    var launches = 0
    var config: JSONValue = .null
  }

  private let state = Mutex(State())
  /// Reading a channel in fails.
  let failImport: Bool
  /// Reading a channel in stops here.
  let importing: Gate?

  init(failImport: Bool = false, importing: Gate? = nil) {
    self.failImport = failImport
    self.importing = importing
  }

  var hosting: BotsHosting { hosting() }

  func hosting(committing: Gate? = nil) -> BotsHosting {
    BotsHosting(launch: { config, _ in try self.launch(config) }, committing: { await committing?.pass() })
  }

  var received: [JSONValue] { state.withLock { $0.received } }
  /// How many times the runtime was started.
  var launches: Int { state.withLock { $0.launches } }
  var connected: Bool { state.withLock { $0.transport != nil } }
  /// The config it was last started with.
  var config: JSONValue { state.withLock { $0.config } }

  private func launch(_ config: URL) throws -> any BotsRuntimeProcess {
    let values = try Wire.decoder.decode(JSONValue.self, from: Data(contentsOf: config))
    state.withLock {
      $0.launches += 1
      $0.config = values
    }
    let socket = values["socket"]?.string ?? ""
    let folder = URL(fileURLWithPath: values["dataDir"]?.string ?? "")
    // A real runtime makes its store when it starts.
    FileManager.default.createFile(atPath: folder.appendingPathComponent("bots.sqlite").path, contents: nil)
    let suspended = Set((values["suspended"]?.array ?? []).compactMap(\.string))
    let process = StandInProcess()
    Task {
      guard let listener = try? await Listener.start(.unix(path: socket), accept: { transport, _ in
        await self.serve(transport, folder: folder, suspended: suspended)
      })
      else { return }
      state.withLock { $0.listener = listener }
      await process.exited()
      await listener.stop()
      state.withLock { $0.transport = nil }
    }
    return process
  }

  static func pushes(_ folder: URL) -> [JSONValue] {
    (try? Data(contentsOf: folder.appendingPathComponent("bots.json")))
      .flatMap { try? Wire.decoder.decode([JSONValue].self, from: $0) } ?? []
  }

  static func save(_ pushes: [JSONValue], _ folder: URL) throws {
    try Wire.encoder.encode(pushes).write(to: folder.appendingPathComponent("bots.json"))
  }

  private static func botID(_ push: JSONValue) -> String? { push["params"]?["bot"]?["id"]?.string }

  private func replay(_ pushes: [JSONValue]) async {
    for push in pushes { _ = try? await host(push["method"]?.string ?? "", push["params"] ?? .null) }
  }

  private func serve(_ transport: WebSocketTransport, folder: URL, suspended: Set<String>) async {
    state.withLock { $0.transport = transport }
    let pushes = Self.pushes(folder).filter { !suspended.contains(Self.botID($0) ?? "") }
    Task { await replay(pushes) }
    do {
      for try await text in transport.incoming {
        let message = try Wire.decoder.decode(JSONValue.self, from: Data(text.utf8))
        switch message["type"]?.string {
        case "host.result", "host.error":
          let id = message["id"]?.string ?? ""
          let waiter = state.withLock { $0.hostReplies.removeValue(forKey: id) }
          if message["type"]?.string == "host.result" {
            waiter?.resume(returning: message["data"] ?? .null)
          } else {
            waiter?.resume(throwing: RuntimeError.failed(message["message"]?.string ?? ""))
          }
        default:
          state.withLock { $0.received.append(message) }
          // Each request on its own: reading a channel in asks the server things meanwhile.
          Task {
            do {
              let data = try await self.answer(message, folder: folder)
              self.push(.object(["type": .string("result"), "id": message["id"] ?? .null, "data": data]))
            } catch {
              self.push(.object(["type": .string("error"), "id": message["id"] ?? .null,
                                 "message": .string("\(error)")]))
            }
          }
        }
      }
    } catch {}
  }

  private func answer(_ message: JSONValue, folder: URL) async throws -> JSONValue {
    let manager = FileManager.default
    let botID = message["botId"]?.string ?? ""
    let files = URL(fileURLWithPath: config["folders"]?.string ?? "", isDirectory: true)
    switch message["type"]?.string {
    case "conversation.open":
      return .object(["botId": message["botId"] ?? .null, "conversationId": .integer(1), "mainConversationId": .integer(1),
                      "entries": .array([]), "running": .bool(false), "subscriptionId": message["id"] ?? .null])
    case "conversation.close": return .object(["closed": .bool(true)])
    case "thread.delete":
      return state.withLock { state in
        if let id = message["conversationId"]?.int { state.deletedThreads.insert(id) }
        return .object(["deleted": .bool(true)])
      }
    case "message.send":
      return state.withLock { state in
        let destination = message["conversationId"]?.int ?? 1
        let deletedReply = message["routing"]?.string == "reply" && state.deletedThreads.contains(destination)
        return .object(["conversationId": .integer(Int64(deletedReply ? 1 : destination)), "submissionId": .integer(1)])
      }
    case "bots.list":
      let ids = Self.pushes(folder).compactMap(Self.botID)
      return .object(["bots": .array(Array(Set(ids)).sorted().map { .object(["id": .string($0)]) })])
    case "bots.listDeleted": return .object(["bots": .array([])])
    case "bots.suspend": return .object(["suspended": .bool(true)])
    case "bots.resume": return .object(["resumed": .bool(true)])
    case "bots.export":
      let out = URL(fileURLWithPath: message["dir"]?.string ?? "")
      try Self.save(Self.pushes(folder).filter { Self.botID($0) == botID }, out)
      try manager.moveItem(at: out.appendingPathComponent("bots.json"), to: out.appendingPathComponent("channel.sqlite"))
      if let notes = try? Data(contentsOf: files.appendingPathComponent(botID).appendingPathComponent("notes.txt")) {
        try notes.write(to: out.appendingPathComponent("files.tar"))
      }
      return .object(["exported": .bool(true)])
    case "bots.import":
      await importing?.pass()
      if failImport { throw RuntimeError.failed("The channel could not be read in.") }
      let dir = URL(fileURLWithPath: message["dir"]?.string ?? "")
      let incoming = try Wire.decoder.decode([JSONValue].self, from: Data(contentsOf: dir.appendingPathComponent("channel.sqlite")))
      let id = incoming.compactMap(Self.botID).first ?? ""
      try Self.save(Self.pushes(folder).filter { Self.botID($0) != id } + incoming, folder)
      if let notes = try? Data(contentsOf: dir.appendingPathComponent("files.tar")) {
        let own = files.appendingPathComponent(id, isDirectory: true)
        try manager.createDirectory(at: own, withIntermediateDirectories: true)
        try notes.write(to: own.appendingPathComponent("notes.txt"))
      }
      Task { await replay(incoming) }
      return .object(["botId": .string(id)])
    case "bots.remove":
      try Self.save(Self.pushes(folder).filter { Self.botID($0) != botID }, folder)
      try? manager.removeItem(at: files.appendingPathComponent(botID))
      return .object(["removed": .bool(true)])
    default: return .object(["asked": message])
    }
  }

  func push(_ message: JSONValue) {
    let transport = state.withLock { $0.transport }
    try? transport?.send(String(decoding: try! Wire.encoder.encode(message), as: UTF8.self))
  }

  /// One request of the host interface, as the runtime makes it.
  func host(_ method: String, _ params: JSONValue) async throws -> JSONValue {
    let id = UUID().uuidString
    return try await withCheckedThrowingContinuation { continuation in
      state.withLock { $0.hostReplies[id] = continuation }
      push(.object(["type": .string("host"), "id": .string(id), "method": .string(method), "params": params]))
    }
  }
}

/// The test's time limit reports an overrun but does not stop the wait.
/// Bound server calls at the client and give local waits the same deadline.
private let testLimit = Duration.seconds(60)
private struct WaitedTooLong: Error {}

private func bounded(_ work: @escaping @Sendable () async throws -> Void) async throws {
  // Whichever finishes first closes the stream. A task group would still
  // wait for an unresponsive operation before returning from its scope.
  let (done, result) = AsyncThrowingStream<Void, any Error>.makeStream()
  let task = Task {
    do {
      try await work()
      result.finish()
    } catch {
      result.finish(throwing: error)
    }
  }
  let timer = Task {
    try await Task.sleep(for: testLimit)
    result.finish(throwing: WaitedTooLong())
  }
  defer { timer.cancel(); task.cancel() }
  for try await _ in done {}
  try Task.checkCancellation()
}

/// A point a move's step stops at until the test lets it pass.
/// Closing each stream also releases a waiter that arrives later.
private final class Gate: Sendable {
  private let arrival = AsyncStream<Void>.makeStream()
  private let release = AsyncStream<Void>.makeStream()

  func pass() async {
    arrival.continuation.finish()
    for await _ in release.stream {}
  }

  func reached() async throws {
    try await bounded { [self] in
      for await _ in arrival.stream {}
    }
  }

  func open() {
    release.continuation.finish()
  }
}

/// What each channel's folder holds on `server`.
private func botFiles(_ server: TestServer) -> [String: Data] {
  let folders = server.folder.appendingPathComponent("folders/Channels", isDirectory: true)
  var files: [String: Data] = [:]
  for bot in (try? FileManager.default.contentsOfDirectory(atPath: folders.path)) ?? [] {
    files[bot] = try? Data(contentsOf: folders.appendingPathComponent(bot).appendingPathComponent("notes.txt"))
  }
  return files
}

private final class StandInProcess: BotsRuntimeProcess {
  private let done = Mutex<(stopped: Bool, waiters: [UUID: CheckedContinuation<Void, Never>])>((false, [:]))

  func exited() async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        // Cancellation is read once, under the lock: read twice, a cancel in
        // between both stored the waiter and resumed it, so it was resumed twice.
        let ended = done.withLock { state in
          if state.stopped || Task.isCancelled { return true }
          state.waiters[id] = continuation
          return false
        }
        if ended { continuation.resume() }
      }
    } onCancel: {
      done.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
    }
  }

  func stop() async {
    let waiters = done.withLock { state in
      state.stopped = true
      defer { state.waiters.removeAll() }
      return state.waiters.values
    }
    for waiter in waiters { waiter.resume() }
  }
}

/// A server with a data folder of its own.
private struct TestServer {
  let server: WovenServer
  let folder: URL
  let socket: String

  static func start(name: String, runtime: StandInBotsRuntime, tailnet: StandInTailnet = StandInTailnet(),
                    listen: Bool = false, channels: [JSONValue] = [], files: [String: Data] = [:],
                    committing: Gate? = nil) async throws -> TestServer {
    // A test process can exit before `finishLater` removes its folder; with a
    // whole UUID a new server never opens a folder an earlier run left behind.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-bots-\(UUID().uuidString)", isDirectory: true)
    let socket = "/tmp/wvb-\(UUID().uuidString.prefix(8)).sock"
    // Channels kept here: the runtime starts with the server.
    if !channels.isEmpty {
      let bots = folder.appendingPathComponent("bots", isDirectory: true)
      try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
      try StandInBotsRuntime.save(channels, bots)
      FileManager.default.createFile(atPath: bots.appendingPathComponent("bots.sqlite").path, contents: nil)
      for (bot, notes) in files {
        let own = folder.appendingPathComponent("folders/Channels/\(bot)", isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try notes.write(to: own.appendingPathComponent("notes.txt"))
      }
    }
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil, appVersion: appVersion,
      machineName: name, tailnet: tailnet, runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    options.foldersRoot = folder.appendingPathComponent("folders", isDirectory: true)
    options.botsHosting = runtime.hosting(committing: committing)
    return TestServer(server: try await WovenServer.start(options), folder: folder, socket: socket)
  }

  func finish() async {
    await server.stop()
    try? FileManager.default.removeItem(at: folder)
  }

  /// `finish` for a `defer`: the sockets go now, the rest once the server stops.
  func finishLater() {
    try? FileManager.default.removeItem(at: SocketFolder.directory(for: folder))
    unlink(socket)
    Task { await finish() }
  }

  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return client
  }

  /// Creates a channel here, which starts this machine's runtime, and waits until it is connected.
  func startChannels(_ client: Client, _ runtime: StandInBotsRuntime) async throws {
    _ = try await client.call(BotsCall(request: .object(["type": .string("bots.create"), "name": .string("Ada")])))
    while !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  }
}

private func json(_ text: String) -> JSONValue {
  try! Wire.decoder.decode(JSONValue.self, from: Data(text.utf8))
}

@Test(.timeLimit(.minutes(1)))
func botsRuntimeReadsAnAttachedImageByDigestOnly() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  let image = Data("not really a png".utf8)
  let digest = try await host.server.library.storeContent(image)
  let reply = try await runtime.host("content.file", .object(["digest": .string(digest)]))
  let path = try #require(reply["path"]?.string)
  #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == image)
  // Content no machine holds, and anything but a digest, are refused.
  await #expect(throws: (any Error).self) {
    try await runtime.host("content.file", .object(["digest": .string(String(repeating: "b", count: 64))]))
  }
  await #expect(throws: (any Error).self) {
    try await runtime.host("content.file", .object(["digest": .string("../../library.sqlite")]))
  }
}

@Test(.timeLimit(.minutes(1)))
func mirrorPushIsSavedOnceWithItsCheckpoint() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  // A session's message, the model's thinking, and a call whose output is over the cap sessions keep.
  let long = String(repeating: "x", count: ToolOutput.limit + 10)
  let push = json("""
    {"bot": {"id": "b1", "name": "Ada", "deleted": false,
             "createdAt": "2026-11-01T10:00:00.000Z"},
     "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-01T10:00:00.000Z"}],
     "items": [
       {"key": "3", "conversationId": 1, "createdAt": 1000, "kind": "user", "text": "Hello",
        "from": {"name": "Build", "sessionId": "s-1"},
        "attachments": [{"name": "Pasted Image.png", "mimeType": "image/png", "digest": "\(String(repeating: "a", count: 64))", "size": 68}]},
       {"key": "4", "conversationId": 1, "createdAt": 2000, "kind": "assistant", "text": "Hi"},
       {"key": "4.1", "conversationId": 1, "createdAt": 2001, "kind": "thinking", "text": "Look first."},
       {"key": "4.2", "conversationId": 1, "createdAt": 2002, "kind": "tool",
        "tool": {"name": "bash", "input": "ls", "output": "\(long)", "failed": false}}],
     "upTo": 4}
    """)
  _ = try await runtime.host("mirror.bot", push)
  _ = try await runtime.host("mirror.bot", push)

  let checkpoints = try await runtime.host("mirror.checkpoints", .object([:]))
  #expect(checkpoints == json(#"{"bots": {"b1": 4}}"#))

  let saved = try await client.call(ListSavedBots())
  #expect(saved.bots.map(\.name) == ["Ada"])
  let main = try #require(saved.chats.first { $0.kind == .main })
  #expect(main.session.id.hasPrefix("bot:\(host.server.machineID):") && main.session.id.hasSuffix(":b1:1"))
  #expect(main.session.title == "Ada")
  #expect(main.session.runtime == .bots)
  let items = try await client.call(SessionItems(sessionID: main.session.id))
  #expect(items.map(\.sequence) == [1, 2, 3, 4])
  #expect(items.map(\.content) == [
    .userMessage(text: "Hello", attachments: [Attachment(name: "Pasted Image.png", mimeType: "image/png",
                                                         digest: String(repeating: "a", count: 64), size: 68)]),
    .assistantMessage(text: "Hi"),
    .toolCall(ToolCall(name: "thinking", input: "", output: "Look first.", title: "Thinking", kind: .thinking)),
    .toolCall(ToolOutput.capped(ToolCall(name: "bash", input: "ls", output: long, kind: .execute))),
  ])
  #expect(items.first?.author == ItemAuthor(botID: nil, name: "Build", sessionID: "s-1"))
  guard case .toolCall(let call) = items.last?.content else { return }
  #expect(call.output?.contains("characters left out") == true)
}

/// A purge reads the channels' store first, so what the channel's tables hold
/// is counted before they go.
@Test(.timeLimit(.minutes(1)))
func aPurgeReadsTheBotsUsageFirst() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let reads = Mutex<[Bool]>([])
  host.server.bots.usage.set(BotsUsageHook.Actions(read: {
    reads.withLock { $0.append(runtime.received.contains { $0["type"]?.string == "bots.purge" }) }
    return true
  }, channelPlace: { _ in nil }, installChannel: { _, _ in }))
  _ = try await client.call(BotsCall(request: json(#"{"type": "bots.purge", "botId": "b1"}"#)))
  #expect(reads.withLock { $0 } == [false])
  #expect(runtime.received.contains { $0["type"]?.string == "bots.purge" })
}

/// A purge whose read of the channels' store fails is refused, to be tried again.
@Test(.timeLimit(.minutes(1)))
func aPurgeWhoseUsageCannotBeReadIsRefused() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  host.server.bots.usage.set(BotsUsageHook.Actions(read: { false }, channelPlace: { _ in nil }, installChannel: { _, _ in }))
  await #expect(throws: (any Error).self) {
    _ = try await client.call(BotsCall(request: json(#"{"type": "bots.purge", "botId": "b1"}"#)))
  }
  #expect(!runtime.received.contains { $0["type"]?.string == "bots.purge" })
}

@Test(.timeLimit(.minutes(1)))
func callsAndOpenedConversationsPassThroughToTheRuntime() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  let reply = try await client.call(BotsCall(request: json(#"{"type": "profiles.list"}"#)))
  #expect(reply["asked"]?["type"]?.string == "profiles.list")

  let everyone = try await client.subscribe(SubscribeBots())
  let open = try await client.subscribe(SubscribeBots(open: json(#"{"type": "conversation.open", "botId": "b1"}"#)))
  #expect(open.reply.opened?["conversationId"]?.int == 1)
  let openID = try #require(runtime.received.last?["id"])

  runtime.push(json(#"{"type": "event", "botId": "b1", "conversationId": 2, "event": {"kind": "delta", "text": "no"}}"#))
  runtime.push(json(#"{"type": "event", "botId": "b1", "conversationId": 1, "event": {"kind": "delta", "text": "yes"}}"#))
  runtime.push(json(#"{"type": "bots.changed"}"#))
  for try await event in open.events {
    guard case .message(let message) = event else { continue }
    #expect(message["event"]?["text"]?.string == "yes")
    break
  }
  for try await event in everyone.events {
    guard case .message(let message) = event else { continue }
    #expect(message["type"]?.string == "bots.changed")
    break
  }

  try await client.unsubscribe(open.id)
  while runtime.received.last?["type"]?.string != "conversation.close" { try await Task.sleep(for: .milliseconds(10)) }
  let close = try #require(runtime.received.last)
  #expect(close["botId"]?.string == "b1")
  #expect(close["conversationId"]?.int == 1)
  #expect(close["subscriptionId"] == openID)
}

/// Ada's first push: one main chat with a turn.
private func adaPush(visualReply digest: String? = nil) -> JSONValue {
  let reply = digest.map { #", {"key": "5", "conversationId": 1, "createdAt": 3000, "kind": "visualReply", "visualReply": {"title": "Build times", "height": 320, "digest": "\#($0)", "size": 20}}"# } ?? ""
  return json("""
    {"method": "mirror.bot", "params": {
       "bot": {"id": "b1", "name": "Ada", "deleted": false, "createdAt": "2026-11-01T10:00:00.000Z"},
       "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-01T10:00:00.000Z"}],
       "items": [
         {"key": "3", "conversationId": 1, "createdAt": 1000, "kind": "user", "text": "Hello"},
         {"key": "4", "conversationId": 1, "createdAt": 2000, "kind": "assistant", "text": "Hi"}\(reply)],
       "upTo": \(digest == nil ? 4 : 5)}}
    """)
}

private let boPush = json("""
  {"method": "mirror.bot", "params": {
     "bot": {"id": "b2", "name": "Bo", "deleted": false, "createdAt": "2026-11-02T10:00:00.000Z"},
     "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-02T10:00:00.000Z"}],
     "items": [{"key": "2", "conversationId": 1, "createdAt": 1000, "kind": "user", "text": "Hey"}],
     "upTo": 2}}
  """)

/// The machine the library says `botID` runs on, as `client`'s server has it.
private func channelHost(_ client: Client, _ botID: String) async throws -> String? {
  try await client.call(ListSavedBots()).bots.first { $0.id == botID }?.hostMachineID
}

/// Two linked servers, each with its own stand-in runtime; the first runs `channels`.
private struct TwoMachines {
  let a: TestServer, b: TestServer
  let runtimeA: StandInBotsRuntime, runtimeB: StandInBotsRuntime
  let onA: Client, onB: Client

  static func start(channels: [JSONValue], files: [String: Data] = [:], runtimeB: StandInBotsRuntime = StandInBotsRuntime(),
                    committing: Gate? = nil) async throws -> TwoMachines {
    let runtimeA = StandInBotsRuntime()
    let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
    let a = try await TestServer.start(name: "Studio", runtime: runtimeA, tailnet: tailnetA, listen: true, channels: channels,
                                       files: files)
    let b = try await TestServer.start(name: "Laptop", runtime: runtimeB, tailnet: tailnetB, listen: true, committing: committing)
    tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
    tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
    await a.server.discoverMachines()
    await b.server.discoverMachines()
    let onA = try await a.connect(), onB = try await b.connect()
    // Each knows the other machine and reaches its server.
    for (from, to) in [(a, b), (b, a)] {
      while try await from.server.library.machine(to.server.machineID) == nil { try await Task.sleep(for: .milliseconds(20)) }
      while await from.server.bots.peers.client(for: to.server.machineID) == nil { try await Task.sleep(for: .milliseconds(20)) }
    }
    // Both libraries know where every channel runs.
    for push in channels {
      let id = push["params"]?["bot"]?["id"]?.string ?? ""
      for client in [onA, onB] {
        while try await channelHost(client, id) != a.server.machineID { try await Task.sleep(for: .milliseconds(20)) }
      }
    }
    return TwoMachines(a: a, b: b, runtimeA: runtimeA, runtimeB: runtimeB, onA: onA, onB: onB)
  }

  func finishLater() {
    a.finishLater()
    b.finishLater()
  }
}

@Test(.timeLimit(.minutes(1)))
func aCallAboutAChannelGoesToItsMachineAndEachServerStreamsItsOwn() async throws {
  let machines = try await TwoMachines.start(channels: [adaPush()])
  defer { machines.finishLater() }
  let (a, b, onB) = (machines.a, machines.b, machines.onB)

  // The other server streams its own runtime: none runs there.
  let everyone = try await onB.subscribe(SubscribeBots())
  #expect(everyone.reply.status.machineID == b.server.machineID && everyone.reply.status.state == .off)
  try await onB.unsubscribe(everyone.id)
  // A conversation is opened on the channel's machine, which the app connects to itself.
  do {
    _ = try await onB.subscribe(SubscribeBots(open: json(#"{"type": "conversation.open", "botId": "b1"}"#)))
    Issue.record("opened a channel of another machine")
  } catch let error as ProtocolError {
    #expect(error.code == .notOwner && error.machineID == a.server.machineID)
  }
  // A call about it (as an agent there makes through the Woven MCP) goes to its machine.
  let reply = try await onB.call(BotsCall(request: json(#"{"type": "memory.list", "botId": "b1"}"#)))
  #expect(reply["asked"]?["type"]?.string == "memory.list")
  #expect(machines.runtimeA.received.contains { $0["type"]?.string == "memory.list" })
  // One about no channel runs on the machine asked, which has none.
  await #expect(throws: ProtocolError.self) { _ = try await onB.call(BotsCall(request: json(#"{"type": "bots.list"}"#))) }
  // A runtime lists the channels of every machine.
  let listed = try await machines.runtimeA.host("channels.list", .object([:]))
  #expect(listed == json(#"{"channels": [{"id": "b1", "name": "Ada", "machine": "Studio", "here": true}]}"#))
}

@Test(.timeLimit(.minutes(1)))
func theChannelsShareTheirSettingsAndLayoutThroughTheLibrary() async throws {
  let machines = try await TwoMachines.start(channels: [adaPush()])
  defer { machines.finishLater() }
  let (runtimeA, onA, onB) = (machines.runtimeA, machines.onA, machines.onB)
  #expect(runtimeA.config["suspended"] == .array([]))

  // A runtime saves a change; the library holds it, and each runtime is told.
  let settings = json(#"{"userName": "Sam", "accountNotes": "", "profiles": {}}"#)
  _ = try await runtimeA.host("settings.write", .object(["settings": settings]))
  #expect(try await onA.call(ListSettings()).first { $0.key == botsSettingsSetting }?.value == settings)
  while !runtimeA.received.contains(where: { $0["type"]?.string == "settings.changed" && $0["settings"] == settings }) {
    try await Task.sleep(for: .milliseconds(10))
  }
  // An earlier release's groups and order are kept once, unless the library has a layout.
  let carried = json(#"{"groups": [{"id": "g1", "name": "Work"}], "order": ["b1"], "groupOf": {"b1": "g1"}}"#)
  _ = try await runtimeA.host("layout.carry", carried)
  _ = try await runtimeA.host("layout.carry", json(#"{"groups": [], "order": [], "groupOf": {}}"#))
  let layout = try await onA.call(ListSettings()).first { $0.key == botsLayoutSetting }?.value
  #expect(try layout?.decode(BotsLayout.self) == BotsLayout(groups: [.init(id: "g1", name: "Work")], order: ["b1"], groupOf: ["b1": "g1"]))
  // And the other machine has both.
  while try await onB.call(ListSettings()).first(where: { $0.key == botsSettingsSetting })?.value != settings {
    try await Task.sleep(for: .milliseconds(20))
  }
}

// MARK: Moving a channel

private let visualReplyHTML = Data("<h1>Build times</h1>".utf8)

/// Moves `botID` to `target` through `client`, and returns once it runs there.
private func move(_ client: Client, _ botID: String, to target: TestServer) async throws {
  _ = try await client.call(MoveChannel(botID: botID, targetMachineID: target.server.machineID), timeout: testLimit)
}

/// Waits until every library holds `count` chats of `botID`, each saved by `machine`.
private func chatsSettle(_ clients: [Client], _ botID: String, count: Int, on machine: String) async throws {
  for client in clients {
    while true {
      let chats = try await client.call(ListSavedBots()).chats.filter { $0.botID == botID }
      if try await channelHost(client, botID) == machine, chats.count == count,
         chats.allSatisfy({ $0.session.machineID == machine }) { break }
      try await Task.sleep(for: .milliseconds(20))
    }
  }
}

@Test(.timeLimit(.minutes(1)))
func movingAChannelTakesOnlyItAndSwitchesItsMachineWithNothingTwice() async throws {
  let digest = Library.digest(of: visualReplyHTML)
  let machines = try await TwoMachines.start(channels: [adaPush(visualReply: digest), boPush],
                                             files: ["b1": Data("Ada's files".utf8)])
  defer { machines.finishLater() }
  let (a, b, onA, onB) = (machines.a, machines.b, machines.onA, machines.onB)
  _ = try await a.server.library.storeContent(visualReplyHTML)
  try await chatsSettle([onA], "b1", count: 1, on: a.server.machineID)
  // What the person set on a chat goes with it.
  let before = try #require(try await onA.call(ListSavedBots()).chats.first { $0.botID == "b1" })
  _ = try await onA.call(UpdateSession(sessionID: before.session.id, archived: true, inboxPinned: true, folderID: "f1"))

  // Where its machine had counted the channel's tables to goes with it, and
  // is taken over before the target's runtime reads them.
  let installed = Mutex<[String]>([])
  a.server.bots.usage.set(BotsUsageHook.Actions(read: { true }, channelPlace: { "\($0) counted to here" },
                                                installChannel: { _, _ in }))
  let store = b.folder.appendingPathComponent("bots/bots.json").path
  b.server.bots.usage.set(BotsUsageHook.Actions(read: { true }, channelPlace: { _ in nil }, installChannel: { prefix, place in
    // The first channel here: no store yet.
    if installed.withLock({ $0.isEmpty }) { #expect(!FileManager.default.fileExists(atPath: store)) }
    installed.withLock { $0.append(prefix + ": " + place) }
  }))
  try await move(onA, "b1", to: b)
  #expect(installed.withLock { $0 } == ["bot_b1_: bot_b1_ counted to here"])
  installed.withLock { $0.append("") }

  // Ada and her files moved and her machine switched; Bo runs where he was.
  #expect(botFiles(b) == ["b1": Data("Ada's files".utf8)])
  #expect(botFiles(a).isEmpty)
  #expect(try await channelHost(onA, "b1") == b.server.machineID)
  #expect(try await channelHost(onA, "b2") == a.server.machineID)
  #expect(machines.runtimeA.connected && machines.runtimeB.connected)
  #expect(StandInBotsRuntime.pushes(a.folder.appendingPathComponent("bots")).count == 1)

  // Once both libraries have synced, Ada's chat and turns are there once, saved by her new machine.
  try await chatsSettle([onA, onB], "b1", count: 1, on: b.server.machineID)
  try await chatsSettle([onA, onB], "b2", count: 1, on: a.server.machineID)
  let expected: [ItemContent] = [.userMessage(text: "Hello", attachments: []), .assistantMessage(text: "Hi"),
                                 .visualReply(VisualReply(title: "Build times", height: 320, digest: digest, size: 20))]
  for client in [onA, onB] {
    let main = try #require(try await client.call(ListSavedBots()).chats.first { $0.botID == "b1" })
    #expect(main.session.archived && main.session.inboxPinOrder > 0 && main.session.folderID == "f1")
    var items: [SessionItem] = []
    for _ in 0..<200 {
      items = try await client.call(SessionItems(sessionID: main.session.id))
      if items.map(\.content) == expected { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(items.map(\.content) == expected)
  }
  // Its visual reply's HTML came to the new machine.
  for _ in 0..<200 where !(try await b.server.library.hasContent(digest)) { try await Task.sleep(for: .milliseconds(25)) }
  #expect(try await b.server.library.content(digest)?.data == visualReplyHTML)
  // A call about Ada made on the old machine goes to the new one.
  _ = try await onA.call(BotsCall(request: json(#"{"type": "memory.list", "botId": "b1"}"#)))
  #expect(machines.runtimeB.received.contains { $0["type"]?.string == "memory.list" })

  // And back: the first machine saves Ada under new sessions, though it deleted its old ones.
  try await move(onB, "b1", to: a)
  #expect(botFiles(a) == ["b1": Data("Ada's files".utf8)])
  try await chatsSettle([onA, onB], "b1", count: 1, on: a.server.machineID)
  for client in [onA, onB] {
    let main = try #require(try await client.call(ListSavedBots()).chats.first { $0.botID == "b1" })
    #expect(main.session.id != before.session.id)
    #expect(try await client.call(SessionItems(sessionID: main.session.id)).count == 3)
  }
}

@Test(.timeLimit(.minutes(1)))
func aChannelKeepsTheSessionsItStartedAsItMoves() async throws {
  let machines = try await TwoMachines.start(channels: [adaPush()])
  defer { machines.finishLater() }
  let (a, b, onA, onB) = (machines.a, machines.b, machines.onA, machines.onB)
  let main = BotConversation(id: 1)
  func told(_ runtime: StandInBotsRuntime, by session: String, count: Int) async throws {
    func sent() -> Int {
      runtime.received.filter { $0["type"]?.string == "message.send" && $0["from"]?["sessionId"]?.string == session }.count
    }
    for _ in 0..<400 where sent() < count { try await Task.sleep(for: .milliseconds(25)) }
    #expect(sent() == count)
  }
  // One on the machine the channel leaves and one on the machine it goes to, each waiting on a question.
  var started: [String] = []
  for machine in [a, b] {
    let reply = try await botCall(machines.runtimeA, "b1", "start_session", [
      "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Paint"), "message": .string("Ask me: colour?"),
      "machineID": .string(machine.server.machineID)], conversation: main)
    started.append(try #require(reply.structuredContent?["sessionID"]?.string, Comment(rawValue: reply.textContent)))
  }
  for id in started { try await told(machines.runtimeA, by: id, count: 1) }
  let chat = try #require(try await a.server.library.session(started[0])?.parentID)

  try await move(onA, "b1", to: b)
  try await chatsSettle([onA, onB], "b1", count: 1, on: b.server.machineID)
  #expect(try await b.server.library.session(chat) == nil)
  for id in started {
    // Its old chat is gone, and it is still the channel's.
    let session = try #require(try await b.server.library.session(id))
    #expect(session.parentID == chat && session.independent == true && session.wakesParent)
    // The question is asked again there, answered there, and the turn reports there.
    try await told(machines.runtimeB, by: id, count: 1)
    let answered = try await botCall(machines.runtimeB, "b1", "answer_session", [
      "sessionID": .string(id), "promptID": .string("ask-1"), "text": .string("Red")], conversation: main)
    #expect(!answered.isError, Comment(rawValue: answered.textContent))
    try await told(machines.runtimeB, by: id, count: 2)
    let stopped = try await botCall(machines.runtimeB, "b1", "stop_session", ["sessionID": .string(id)], conversation: main)
    #expect(!stopped.isError, Comment(rawValue: stopped.textContent))
  }
}

@Test(.timeLimit(.minutes(1)))
func aFailedMoveLeavesTheChannelRunningWhereItWas() async throws {
  let machines = try await TwoMachines.start(channels: [adaPush()], files: ["b1": Data("Ada's files".utf8)],
                                             runtimeB: StandInBotsRuntime(failImport: true))
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)

  await #expect(throws: ProtocolError.self) { try await move(machines.onA, "b1", to: b) }
  #expect(try await channelHost(machines.onA, "b1") == a.server.machineID)
  #expect(machines.runtimeA.received.contains { $0["type"]?.string == "bots.resume" && $0["botId"]?.string == "b1" })
  #expect(botFiles(a) == ["b1": Data("Ada's files".utf8)])
  // The target removed what it received.
  #expect(botFiles(b).isEmpty)
  #expect(StandInBotsRuntime.pushes(b.folder.appendingPathComponent("bots")).isEmpty)
  #expect(!FileManager.default.fileExists(atPath: b.folder.appendingPathComponent("bots-incoming").path))
}

@Test(.timeLimit(.minutes(1)))
func aMoveGivenBackDuringTheInstallLeavesNothingOnTheTarget() async throws {
  let importing = Gate()
  let machines = try await TwoMachines.start(channels: [adaPush()], files: ["b1": Data("Ada's files".utf8)],
                                             runtimeB: StandInBotsRuntime(importing: importing))
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)

  defer { importing.open() }
  let moving = Task { try await move(machines.onA, "b1", to: b) }
  try await importing.reached()
  let id = try #require(await b.server.bots.incoming?.id)
  // Given back while the channel is being read in: it returns only once the
  // install has ended and everything it put in place is gone.
  let abort = Task { try await b.server.bots.abortReceived(id) }
  try await bounded {
    // Starting a task doesn't mean it has run. Keep the import paused
    // until the target has actually given up the move.
    while await b.server.bots.incoming?.id == id { try await Task.sleep(for: .milliseconds(10)) }
    importing.open()
    try await abort.value
  }
  #expect(botFiles(b).isEmpty)
  #expect(StandInBotsRuntime.pushes(b.folder.appendingPathComponent("bots")).isEmpty)
  #expect(!FileManager.default.fileExists(atPath: b.folder.appendingPathComponent("bots-incoming").path))

  await #expect(throws: ProtocolError.self) { try await moving.value }
  #expect(try await channelHost(machines.onA, "b1") == a.server.machineID)
  #expect(botFiles(a) == ["b1": Data("Ada's files".utf8)])
  // Nothing B saved meanwhile stays, the sessions it carried over included.
  try await chatsSettle([machines.onA, machines.onB], "b1", count: 1, on: a.server.machineID)
  #expect(try await b.server.library.sessions(includeArchived: true)
    .filter { $0.runtime == .bots && $0.machineID == b.server.machineID }.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func onceTheTargetBeginsToCommitNothingGivesTheMoveBack() async throws {
  let committing = Gate()
  let machines = try await TwoMachines.start(channels: [adaPush()], files: ["b1": Data("Ada's files".utf8)],
                                             committing: committing)
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)

  defer { committing.open() }
  let moving = Task { try await move(machines.onA, "b1", to: b) }
  try await committing.reached()
  let id = try #require(await b.server.bots.incoming?.id)
  await #expect(throws: ProtocolError.self) { try await b.server.bots.abortReceived(id) }
  committing.open()
  try await moving.value

  #expect(try await channelHost(machines.onB, "b1") == b.server.machineID)
  #expect(botFiles(b) == ["b1": Data("Ada's files".utf8)])
  #expect(machines.runtimeB.connected)
  #expect(botFiles(a).isEmpty)
  #expect(StandInBotsRuntime.pushes(a.folder.appendingPathComponent("bots")).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func aSessionMessagesABotAsItself() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Build"))
  let tools = try #require(await host.server.bots.toolsForTests)

  // A session a bot sent off reports back: the bot's chat gets it as from that session.
  let result = await tools.call("message_channel", arguments: .object(["channelID": .string("b1"), "text": .string("Done.")]),
                                caller: ToolCaller(machineID: host.server.machineID, sessionID: session.id))
  #expect(!result.isError)
  let sent = try #require(runtime.received.last { $0["type"]?.string == "message.send" })
  #expect(sent["text"]?.string == "Done.")
  #expect(sent["from"] == .object(["name": .string("Build"), "sessionId": .string(session.id)]))
  #expect(sent["context"]?.string?.contains(session.id) == true)
}

@Test(.timeLimit(.minutes(1)))
func aSessionRepliesToTheLatestBotThreadOrToMainWhenItWasDeleted() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let tools = try #require(await host.server.bots.toolsForTests)

  let first = BotConversation(id: 7, threadTitle: "Build changes")
  let started = try await botCall(runtime, "b1", "start_session", [
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Build"), "message": .string("Build it."),
  ], conversation: first)
  let sessionID = try #require(started.structuredContent?["sessionID"]?.string, Comment(rawValue: started.textContent))
  let caller = ToolCaller(machineID: host.server.machineID, sessionID: sessionID)
  func message(_ destination: [String: JSONValue]) async -> ToolResult {
    var arguments = destination
    arguments["channelID"] = .string("b1")
    arguments["text"] = .string("Done.")
    return await tools.call("message_channel", arguments: .object(arguments), caller: caller)
  }
  func reply(_ destination: [String: JSONValue] = [:]) async throws -> Int {
    let result = await message(destination)
    return try #require(result.structuredContent?["conversationID"]?.int, Comment(rawValue: result.textContent))
  }
  #expect(try await reply() == first.id)

  let latest = BotConversation(id: 9, threadTitle: "Review changes")
  let sent = try await botCall(runtime, "b1", "send_to_session", [
    "sessionID": .string(sessionID), "text": .string("Please review it too."),
  ], conversation: latest)
  try #require(!sent.isError)
  #expect(try await reply() == latest.id)
  let earlierThread: JSONValue = .integer(Int64(first.id))
  #expect(try await reply(["threadID": earlierThread]) == first.id)
  #expect(try await reply(["mainChat": .bool(true)]) == 1)
  #expect(await message(["threadID": earlierThread, "mainChat": .bool(true)]).isError)
  let items = try await client.call(SessionItems(sessionID: sessionID))
  #expect(items.compactMap { $0.author?.botConversation } == [first, latest])

  // Reopen the session host and recover its last reply destination from the saved author.
  await host.server.sessions.close(sessionID)
  #expect(try await reply() == latest.id)

  _ = try await client.call(BotsCall(request: .object([
    "type": .string("thread.delete"), "botId": .string("b1"), "conversationId": .integer(Int64(latest.id)),
  ])))
  #expect(try await reply() == 1)
}

// MARK: Woven tools for bots

/// The names of the Woven tools a bot is offered, or nil when it may use none.
private func offered(_ runtime: StandInBotsRuntime, _ botID: String) async throws -> Set<String>? {
  let reply = try await runtime.host("tools.list", .object(["botId": .string(botID)]))
  guard reply["allowed"]?.bool == true else { return nil }
  return Set((reply["tools"]?.array ?? []).compactMap { $0["name"]?.string })
}

/// A bot's call, as the runtime makes it.
private func botCall(_ runtime: StandInBotsRuntime, _ botID: String, _ name: String,
                     _ arguments: [String: JSONValue] = [:], conversation: BotConversation? = nil) async throws -> ToolResult {
  var params: [String: JSONValue] = ["botId": .string(botID), "name": .string(name), "arguments": .object(arguments)]
  if let conversation { params["conversation"] = try JSONValue(encoding: conversation) }
  return try await runtime.host("tools.call", .object(params)).decode(ToolResult.self)
}

@Test(.timeLimit(.minutes(1)))
func aBotIsOfferedTheStandardGroupsWithoutComputerUse() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  try await host.startChannels(try await host.connect(), runtime)

  let names = try #require(try await offered(runtime, "b1"))
  // A tool in no group is always offered; tools not meant for bots never are.
  #expect(names.isSuperset(of: ["list_places", "render_html", "browser", "start_session", "list_artifacts"]))
  #expect(!names.contains("computer"))
  #expect(!names.contains("set_timer"))
  let refused = try await botCall(runtime, "b1", "computer")
  #expect(refused.isError)
  #expect(refused.textContent == "Computer Use is disabled for this channel.")

  // The groups the host's one read found decide the call; it does not read them again.
  let tools = try #require(await host.server.bots.toolsForTests)
  let bot = ToolCaller(machineID: host.server.machineID, botID: "b1")
  let given = await tools.call("computer", arguments: .object([:]), caller: bot, botGroups: [.computer])
  #expect(given.textContent != "Computer Use is disabled for this channel.")
  let none = await tools.call("list_artifacts", arguments: .object([:]), caller: bot, botGroups: [])
  #expect(none.textContent == "Notes is disabled for this channel.")
}

@Test(.timeLimit(.minutes(1)))
func aBotsWovenToolsSettingThatCannotBeReadPausesEveryBot() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: .string("broken")))
  #expect(try await offered(runtime, "b1") == nil)
  #expect(try await botCall(runtime, "b1", "list_places").textContent == "Woven tools are turned off for this channel in Settings.")

  // A part that is not as written grants nothing, and leaves the valid parts beside it.
  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(#"{"paused": true, "botGroups": {"b1": 5}}"#)))
  #expect(try await offered(runtime, "b1") == nil)
  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(#"{"denied": ["b1", 3]}"#)))
  #expect(try await offered(runtime, "b2") == nil)
  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(
    #"{"groups": ["notes"], "botGroups": {"b1": 5, "b2": ["computer"]}}"#)))
  let b1 = try #require(try await offered(runtime, "b1"))
  #expect(b1.contains("list_places") && !b1.contains("list_artifacts") && !b1.contains("browser"))
  #expect(try await botCall(runtime, "b1", "list_artifacts").textContent == "Notes is disabled for this channel.")
  #expect(try #require(try await offered(runtime, "b2")).contains("computer"))
  #expect(try #require(try await offered(runtime, "b3")).contains("list_artifacts"))
  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(#"{"groups": "notes"}"#)))
  let b3 = try #require(try await offered(runtime, "b3"))
  #expect(b3.contains("list_places") && !b3.contains("list_artifacts") && !b3.contains("browser"))
}

@Test(.timeLimit(.minutes(1)))
func aLibraryThatCannotBeReadFailsTheListAndRefusesTheCall() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  try await host.startChannels(try await host.connect(), runtime)
  #expect(try await offered(runtime, "b1") != nil)

  // Closed, every read fails: the list is an error the runtime tries again, not "not allowed".
  await host.server.library.close()
  await #expect(throws: (any Error).self) { _ = try await offered(runtime, "b1") }
  #expect(try await botCall(runtime, "b1", "list_places").textContent == "Woven tools are turned off for this channel in Settings.")
}

@Test(.timeLimit(.minutes(1)))
func aBotFollowsTheGroupsForEveryBotUnlessItHasItsOwn() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json("""
    {"paused": false, "denied": [], "groups": ["notes"], "botGroups": {"b2": ["computer", "sessions"]}}
    """)))
  let b1 = try #require(try await offered(runtime, "b1"))
  #expect(b1.contains("list_artifacts") && b1.contains("list_places"))
  #expect(!b1.contains("browser") && !b1.contains("start_session") && !b1.contains("computer"))
  #expect(try await botCall(runtime, "b1", "start_session").textContent == "Session management is disabled for this channel.")

  // Its own set, in place of the one for every bot.
  let b2 = try #require(try await offered(runtime, "b2"))
  #expect(b2.contains("computer") && b2.contains("start_session"))
  #expect(!b2.contains("list_artifacts") && !b2.contains("browser"))
  #expect(try await botCall(runtime, "b2", "list_sessions").textContent == "Conversation history is disabled for this channel.")
  #expect(try await botCall(runtime, "b2", "computer").textContent != "Computer Use is disabled for this channel.")

  // The runtime is told, so every bot asks for its tools again.
  for _ in 0..<400 where !runtime.received.contains(where: { $0["type"]?.string == "tools.refresh" }) {
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(runtime.received.contains { $0["type"]?.string == "tools.refresh" })

  // A session a bot starts follows the defaults for new chats, not the bot's groups.
  _ = try await client.call(SetSetting(key: ToolGroup.defaultsSetting, value: json(#"["history"]"#)))
  let started = try await botCall(runtime, "b2", "start_session", [
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Build"), "message": .string("Build it."),
  ])
  let sessionID = try #require(started.structuredContent?["sessionID"]?.string, "\(started.textContent)")
  let tools = try #require(await host.server.bots.toolsForTests)
  #expect(await tools.enabledGroups(sessionID: sessionID) == [.history])
}

@Test(.timeLimit(.minutes(1)))
func pausedAndDeniedBotsGetNoWovenToolsAndTheEarlierShapeKeepsItsMeaning() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  // Only `paused` and `denied`: every other bot gets the standard groups.
  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(#"{"paused": false, "denied": ["b1"]}"#)))
  #expect(try await offered(runtime, "b1") == nil)
  #expect(try await botCall(runtime, "b1", "list_places").textContent == "Woven tools are turned off for this channel in Settings.")
  let b2 = try #require(try await offered(runtime, "b2"))
  #expect(b2.contains("browser") && !b2.contains("computer"))

  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(
    #"{"paused": true, "denied": [], "botGroups": {"b2": ["computer"]}}"#)))
  #expect(try await offered(runtime, "b2") == nil)
  #expect(try await botCall(runtime, "b2", "computer").textContent == "Woven tools are turned off for this channel in Settings.")
}

@Test
func botsWovenToolsReadsEachPartAndWritesWhatWasSet() throws {
  let earlier = try json(#"{"paused": true, "denied": ["b1"]}"#).decode(BotsWovenTools.self)
  #expect(earlier == BotsWovenTools(paused: true, denied: ["b1"]))
  #expect(earlier.groups(for: "b2") == ToolGroup.standard)
  let full = try json(#"{"groups": ["notes", "later"], "botGroups": {"b2": []}}"#).decode(BotsWovenTools.self)
  #expect(full.groups(for: "b1") == [.notes])
  #expect(full.groups(for: "b2").isEmpty)
  #expect(try JSONValue(encoding: full) == json(#"{"paused": false, "denied": [], "groups": ["notes"], "botGroups": {"b2": []}}"#))

  // Each part is read on its own, and one that is there but not as written grants nothing.
  let badGroups = try json(#"{"denied": ["b1"], "groups": "notes", "botGroups": {"b1": 5, "b2": ["notes"], "b3": ["notes", 1]}}"#)
    .decode(BotsWovenTools.self)
  #expect(badGroups == BotsWovenTools(denied: ["b1"], groups: [], botGroups: ["b1": [], "b2": [.notes], "b3": []]))
  #expect(badGroups.groups(for: "b4").isEmpty)
  #expect(try json(#"{"groups": ["notes"], "botGroups": 5}"#).decode(BotsWovenTools.self).groups(for: "b1").isEmpty)
  #expect(try json(#"{"paused": "yes"}"#).decode(BotsWovenTools.self).paused)
  #expect(try json(#"{"denied": "b1"}"#).decode(BotsWovenTools.self).paused)
  #expect(try json(#"{"denied": ["b1", 3]}"#).decode(BotsWovenTools.self).paused)
  #expect(try json(#"{"paused": null, "groups": null}"#).decode(BotsWovenTools.self) == BotsWovenTools())
  #expect(throws: (any Error).self) { try json(#""broken""#).decode(BotsWovenTools.self) }
}

@Test(.timeLimit(.minutes(1)))
func theChannelsRuntimeGetsThisMachinesLocalModelServersAndHearsOfEachChange() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  try await host.startChannels(try await host.connect(), runtime)
  #expect(try await runtime.host("localServers", .object([:]))["servers"] == .array([]))
  func told() -> Int { runtime.received.filter { $0["type"]?.string == "localServers.changed" }.count }
  func waitUntilTold(_ count: Int) async throws {
    for _ in 0..<400 where told() < count { try await Task.sleep(for: .milliseconds(10)) }
    #expect(told() == count)
  }

  // Connected in Settings: as Pi Durable gets it, its key with the other credentials.
  let id = "local-server-0190a000-0000-7000-8000-000000000001"
  let secrets = host.server.secretsForTests
  let server = LocalModelServer(id: id, url: "http://127.0.0.1:10100/inference/v1", models: ["qwen", "flash"], verifiedAt: Date(),
                                reportedContextWindows: ["qwen": 65536], reportedMaxOutputTokens: ["qwen": 16384],
                                reportedNames: ["qwen": "Qwen4 35B-A3B (NVFP4)"],
                                reportedReasoning: ["qwen": LocalModelReasoning(efforts: ["none", "high"], defaultEffort: "high")])
  try await secrets.updateLocalModelServers { $0 = [Secrets.SavedModelServer(server: server, key: "server-key")] }
  try await waitUntilTold(1)
  let listed = try #require(try await runtime.host("localServers", .object([:]))["servers"]?.array?.first)
  #expect(listed["id"] == .string(id))
  #expect(listed["url"] == .string("http://127.0.0.1:10100/inference/v1"))
  #expect(listed["models"] == .array([.string("qwen"), .string("flash")]))
  // A model without a limit has none listed: a request on it says which to set.
  #expect(listed["contextWindows"] == .object(["qwen": .integer(65536)]))
  #expect(listed["maxOutputTokens"] == .object(["qwen": .integer(16384)]))
  #expect(listed["names"]?["qwen"] == .string("Qwen4 35B-A3B"))
  #expect(listed["reasoning"]?["qwen"]?["efforts"] == .array([.string("none"), .string("high")]))
  #expect(listed["key"] == nil)
  let credential = try await runtime.host("credentials", .object(["provider": .string(id)]))["credential"]
  #expect(credential == .object(["type": .string("apiKey"), "key": .string("server-key")]))

  // A save that changes nothing says nothing; removing it does.
  try await secrets.updateLocalModelServers { _ in }
  try await secrets.updateLocalModelServers { $0 = [] }
  try await waitUntilTold(2)
  #expect(try await runtime.host("localServers", .object([:]))["servers"] == .array([]))
}
