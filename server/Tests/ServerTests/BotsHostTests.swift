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

/// A container engine that is always there.
private struct StandInEngine: BotsEngine {
  var kind: String { "linux-dockerd" }
  func prepare(_ resources: BotsResources) async throws -> String { "/tmp/no-docker.sock" }
  func apply(_ resources: BotsResources) async throws {}
  func capacity() async -> BotsCapacity? { nil }
  func stop() async {}
}

/// The bots runtime as the server sees it: a WebSocket server on the socket
/// its config names, answering requests, pushing messages and asking the
/// host interface, written in Swift so no Node runs.
private final class StandInBotsRuntime: Sendable {
  private struct State {
    var transport: (any MessageTransport)?
    var received: [JSONValue] = []
    var deletedThreads: Set<Int> = []
    var hostReplies: [String: CheckedContinuation<JSONValue, any Error>] = [:]
    var listener: Listener?
    var launches = 0
  }

  private let state = Mutex(State())

  var hosting: BotsHosting { hosting(files: StandInFiles()) }

  func hosting(files: StandInFiles, committing: Gate? = nil, engine: (any BotsEngine)? = nil) -> BotsHosting {
    BotsHosting(engine: { _, _ in engine ?? StandInEngine() }, launch: { config, _ in try self.launch(config) }, files: files.files,
                committing: { await committing?.pass() })
  }

  var received: [JSONValue] { state.withLock { $0.received } }
  /// How many times the runtime was started.
  var launches: Int { state.withLock { $0.launches } }
  var connected: Bool { state.withLock { $0.transport != nil } }

  private func launch(_ config: URL) throws -> any BotsRuntimeProcess {
    state.withLock { $0.launches += 1 }
    let values = try Wire.decoder.decode(JSONValue.self, from: Data(contentsOf: config))
    let socket = values["socket"]?.string ?? ""
    let database = URL(fileURLWithPath: values["dataDir"]?.string ?? "").appendingPathComponent("bots.json")
    let process = StandInProcess()
    Task {
      guard let listener = try? await Listener.start(.unix(path: socket), accept: { transport, _ in
        await self.serve(transport, database: database)
      })
      else { return }
      state.withLock { $0.listener = listener }
      await process.exited()
      await listener.stop()
    }
    return process
  }

  /// Serves the server's connection. The stand-in's database, `bots.json`
  /// in its bots folder, is the host requests it makes once connected (its
  /// library copy).
  private func serve(_ transport: WebSocketTransport, database: URL) async {
    state.withLock { $0.transport = transport }
    if let data = try? Data(contentsOf: database), let pushes = try? Wire.decoder.decode([JSONValue].self, from: data) {
      Task { for push in pushes { _ = try? await host(push["method"]?.string ?? "", push["params"] ?? .null) } }
    }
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
          let data: JSONValue = switch message["type"]?.string {
          case "conversation.open":
            .object(["botId": message["botId"] ?? .null, "conversationId": .integer(1), "mainConversationId": .integer(1),
                     "entries": .array([]), "running": .bool(false), "subscriptionId": message["id"] ?? .null])
          case "conversation.close": .object(["closed": .bool(true)])
          case "thread.delete":
            state.withLock { state in
              if let id = message["conversationId"]?.int { state.deletedThreads.insert(id) }
              return .object(["deleted": .bool(true)])
            }
          case "message.send":
            state.withLock { state in
              let destination = message["conversationId"]?.int ?? 1
              let deletedReply = message["routing"]?.string == "reply" && state.deletedThreads.contains(destination)
              return .object(["conversationId": .integer(Int64(deletedReply ? 1 : destination)), "submissionId": .integer(1)])
            }
          default: .object(["asked": message])
          }
          push(.object(["type": .string("result"), "id": message["id"] ?? .null, "data": data]))
        }
      }
    } catch {}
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

/// A point a transfer step stops at until the test lets it pass.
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

/// A container engine's bot files, as a transfer writes them out and reads them in.
private final class StandInFiles: Sendable {
  let volumes = Mutex<[String: Data]>([:])
  let failImport: Bool
  /// Reading files in stops here.
  let importing: Gate?

  init(failImport: Bool = false, importing: Gate? = nil) {
    self.failImport = failImport
    self.importing = importing
  }

  var files: BotsFiles {
    BotsFiles { action, _, folder in
      switch action {
      case .export:
        try FileManager.default.createDirectory(at: folder!, withIntermediateDirectories: true)
        for (bot, data) in self.volumes.withLock({ $0 }) { try data.write(to: folder!.appendingPathComponent(bot + ".tar")) }
      case .import:
        await self.importing?.pass()
        if self.failImport { throw RuntimeError.failed("The engine refused the files.") }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder!.path) where name.hasSuffix(".tar") {
          let data = try Data(contentsOf: folder!.appendingPathComponent(name))
          self.volumes.withLock { $0[String(name.dropLast(4))] = data }
        }
      case .remove:
        self.volumes.withLock { $0.removeAll() }
      }
    }
  }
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
                    listen: Bool = false, files: StandInFiles = StandInFiles(),
                    committing: Gate? = nil, engine: (any BotsEngine)? = nil) async throws -> TestServer {
    // A test process can exit before `finishLater` removes its folder; with a
    // whole UUID a new server never opens a folder an earlier run left behind.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-bots-\(UUID().uuidString)", isDirectory: true)
    let socket = "/tmp/wvb-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil, appVersion: appVersion,
      machineName: name, tailnet: tailnet, runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    options.botsHosting = runtime.hosting(files: files, committing: committing, engine: engine)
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

  /// Makes this machine the bots' host and waits until its runtime is ready.
  func makeHost(_ client: Client, _ runtime: StandInBotsRuntime) async throws {
    _ = try await client.call(ChooseBotsHost(machineID: server.machineID))
    let subscription = try await client.subscribe(SubscribeBots())
    if subscription.reply.status.state != .ready {
      for try await event in subscription.events {
        if case .status(let status) = event, status.state == .ready { break }
      }
    }
    try await client.unsubscribe(subscription.id)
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
  try await host.makeHost(client, runtime)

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
  try await host.makeHost(client, runtime)

  // A session's message, the model's thinking, and a call whose output is over the cap sessions keep.
  let long = String(repeating: "x", count: ToolOutput.limit + 10)
  let push = json("""
    {"bot": {"id": "b1", "name": "Ada", "kind": "bot", "manager": false, "orchestrator": false, "deleted": false,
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
  _ = try await runtime.host("mirror.forum", json("""
    {"rooms": [{"roomId": 1, "createdAt": "2026-11-01T10:00:00.000Z"}],
     "posts": [{"id": 7, "roomId": 1, "author": "bot", "botId": "b1", "name": "Ada", "text": "Morning", "createdAt": 3000}],
     "upTo": 7}
    """))

  let checkpoints = try await runtime.host("mirror.checkpoints", .object([:]))
  #expect(checkpoints == json(#"{"bots": {"b1": 4}, "forum": 7, "seats": {}}"#))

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

  let forum = try #require(saved.chats.first { $0.kind == .forum })
  #expect(forum.session.title == "Forum")
  let posts = try await client.call(SessionItems(sessionID: forum.session.id))
  #expect(posts.map(\.author) == [ItemAuthor(botID: "b1", name: "Ada")])
}

/// A purge on the bots' host reads their store first, so what the bot's
/// tables hold is counted before they go.
@Test(.timeLimit(.minutes(1)))
func aPurgeReadsTheBotsUsageFirst() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.makeHost(client, runtime)
  let reads = Mutex<[Bool]>([])
  host.server.bots.usage.set(BotsUsageHook.Actions(read: {
    reads.withLock { $0.append(runtime.received.contains { $0["type"]?.string == "bots.purge" }) }
    return true
  }, hold: { nil }, release: {}, install: { _ in }))
  _ = try await client.call(BotsCall(request: json(#"{"type": "bots.purge", "botId": "b1"}"#)))
  #expect(reads.withLock { $0 } == [false])
  #expect(runtime.received.contains { $0["type"]?.string == "bots.purge" })
}

/// A purge whose read of the bots' store fails is refused, to be tried again.
@Test(.timeLimit(.minutes(1)))
func aPurgeWhoseUsageCannotBeReadIsRefused() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.makeHost(client, runtime)
  host.server.bots.usage.set(BotsUsageHook.Actions(read: { false }, hold: { nil }, release: {}, install: { _ in }))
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
  try await host.makeHost(client, runtime)

  let reply = try await client.call(BotsCall(request: json(#"{"type": "bots.list"}"#)))
  #expect(reply["asked"]?["type"]?.string == "bots.list")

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

@Test(.timeLimit(.minutes(1)))
func anotherServerSendsUIsToTheHostAndForwardsCalls() async throws {
  let runtime = StandInBotsRuntime()
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(name: "Studio", runtime: runtime, tailnet: tailnetA, listen: true)
  let b = try await TestServer.start(name: "Laptop", runtime: StandInBotsRuntime(), tailnet: tailnetB, listen: true)
  defer { a.finishLater(); b.finishLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  try await a.makeHost(try await a.connect(), runtime)

  // Once the setting reaches it, the other server streams nothing of the bots:
  // it names the host, whose server a UI connects to directly.
  let onB = try await b.connect()
  while true {
    do {
      let subscription = try await onB.subscribe(SubscribeBots())
      try await onB.unsubscribe(subscription.id)
      try await Task.sleep(for: .milliseconds(50))
    } catch let error as ProtocolError {
      #expect(error.code == .notOwner)
      #expect(error.machineID == a.server.machineID)
      break
    }
  }
  // A call (as an agent there makes through the Woven MCP) is still forwarded.
  let reply = try await onB.call(BotsCall(request: json(#"{"type": "bots.list"}"#)))
  #expect(reply["asked"]?["type"]?.string == "bots.list")
}

// MARK: Transfer

/// Two linked servers; the first is the bots' host, its stand-in runtime
/// holding one bot with a chat, a Forum post, a visual reply it published in
/// the Forum (its HTML in the first server's content store), and files.
private struct TransferSetup {
  static let visualReplyHTML = Data("<h1>Build times</h1>".utf8)
  let a: TestServer, b: TestServer
  let runtimeA: StandInBotsRuntime, runtimeB: StandInBotsRuntime
  let filesA: StandInFiles, filesB: StandInFiles
  let onA: Client, onB: Client

  static func start(failImport: Bool = false, importing: Gate? = nil, committing: Gate? = nil,
                    engineA: (any BotsEngine)? = nil) async throws -> TransferSetup {
    let runtimeA = StandInBotsRuntime(), runtimeB = StandInBotsRuntime()
    let filesA = StandInFiles(), filesB = StandInFiles(failImport: failImport, importing: importing)
    let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
    let a = try await TestServer.start(name: "Studio", runtime: runtimeA, tailnet: tailnetA, listen: true, files: filesA,
                                       engine: engineA)
    let b = try await TestServer.start(name: "Laptop", runtime: runtimeB, tailnet: tailnetB, listen: true, files: filesB,
                                       committing: committing)
    tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
    tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
    await a.server.discoverMachines()
    await b.server.discoverMachines()
    let bots = a.folder.appendingPathComponent("bots", isDirectory: true)
    try FileManager.default.createDirectory(at: bots, withIntermediateDirectories: true)
    let digest = try await a.server.library.storeContent(visualReplyHTML)
    try Data("""
      [{"method": "mirror.bot", "params": {
         "bot": {"id": "b1", "name": "Ada", "kind": "bot", "manager": false, "orchestrator": false, "deleted": false,
                 "createdAt": "2026-11-01T10:00:00.000Z"},
         "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-01T10:00:00.000Z"}],
         "items": [
           {"key": "3", "conversationId": 1, "createdAt": 1000, "kind": "user", "text": "Hello"},
           {"key": "4", "conversationId": 1, "createdAt": 2000, "kind": "assistant", "text": "Hi"}],
         "upTo": 4}},
       {"method": "mirror.forum", "params": {
         "rooms": [{"roomId": 1, "createdAt": "2026-11-01T10:00:00.000Z"}],
         "posts": [{"id": 7, "roomId": 1, "author": "bot", "botId": "b1", "name": "Ada", "text": "Morning", "createdAt": 3000},
                   {"id": 8, "roomId": 1, "author": "bot", "botId": "b1", "name": "Ada", "text": "",
                    "visualReply": {"title": "Build times", "height": 320, "digest": "\(digest)", "size": 20}, "createdAt": 3100}],
         "seatItems": [{"botId": "b1", "name": "Ada", "item": {"key": "6", "conversationId": 1, "createdAt": 3050, "kind": "tool",
                        "tool": {"name": "bash", "input": "ls", "output": "a", "failed": false}}}],
         "seats": {"b1": 6},
         "upTo": 8}}]
      """.utf8).write(to: bots.appendingPathComponent("bots.json"))
    try Data("{}".utf8).write(to: bots.appendingPathComponent("settings.json"))
    filesA.volumes.withLock { $0["b1"] = Data("Ada's files".utf8) }
    let onA = try await a.connect(), onB = try await b.connect()
    try await a.makeHost(onA, runtimeA)
    while try await onA.call(ListSavedBots()).chats.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
    // The other server knows the host and can reach it.
    while try await onB.call(ListSettings()).first(where: { $0.key == botsHostSetting })?.value.string != a.server.machineID {
      try await Task.sleep(for: .milliseconds(20))
    }
    return TransferSetup(a: a, b: b, runtimeA: runtimeA, runtimeB: runtimeB, filesA: filesA, filesB: filesB, onA: onA, onB: onB)
  }

  func finishLater() {
    a.finishLater()
    b.finishLater()
  }
}

private func hostSetting(_ client: Client) async throws -> String? {
  try await client.call(ListSettings()).first { $0.key == botsHostSetting }?.value.string
}

/// Moves the bots to `target` through `client`, and returns once they run there.
private func transfer(_ client: Client, to target: TestServer) async throws {
  _ = try await client.call(TransferBots(targetMachineID: target.server.machineID), timeout: testLimit)
}

@Test(.timeLimit(.minutes(1)))
func transferMovesTheBotsAndSwitchesTheHostWithNothingTwice() async throws {
  let setup = try await TransferSetup.start()
  defer { setup.finishLater() }
  let (a, b) = (setup.a, setup.b)
  // What the person set on a chat goes with it.
  let before = try #require(try await setup.onA.call(ListSavedBots()).chats.first { $0.kind == .main })
  _ = try await setup.onA.call(UpdateSession(sessionID: before.session.id, archived: true, inboxPinned: true, folderID: "f1"))

  // Where the old host had counted the bots' store to goes with them, and is
  // taken over before the store is in place.
  // Neither host reads the store again until the move is done.
  let installed = Mutex<[String?]>([])
  let released = Mutex<[String]>([])
  a.server.bots.usage.set(BotsUsageHook.Actions(read: { true }, hold: { "counted to here" },
                                                release: { released.withLock { $0.append("a") } }, install: { _ in }))
  let storeFile = b.folder.appendingPathComponent("bots/bots.json").path
  b.server.bots.usage.set(BotsUsageHook.Actions(read: { true }, hold: { nil }, release: { released.withLock { $0.append("b") } },
                                                install: { place in
    #expect(!FileManager.default.fileExists(atPath: storeFile))
    installed.withLock { $0.append(place) }
  }))
  try await transfer(setup.onA, to: b)
  #expect(installed.withLock { $0 } == ["counted to here"])
  #expect(released.withLock { $0 }.sorted() == ["a", "b"])

  // The folder and the files moved, the host switched, and the old copy is gone.
  #expect(FileManager.default.contents(atPath: b.folder.appendingPathComponent("bots/bots.json").path) != nil)
  #expect(FileManager.default.contents(atPath: b.folder.appendingPathComponent("bots/settings.json").path) == Data("{}".utf8))
  #expect(setup.filesB.volumes.withLock { $0 } == ["b1": Data("Ada's files".utf8)])
  #expect(setup.filesA.volumes.withLock { $0.isEmpty })
  #expect(!FileManager.default.fileExists(atPath: a.folder.appendingPathComponent("bots").path))
  #expect(try await hostSetting(setup.onB) == b.server.machineID)
  #expect(setup.runtimeB.connected)

  // Once both libraries have synced, every chat and turn is there once, owned by the new host.
  for client in [setup.onA, setup.onB] {
    while true {
      let saved = try await client.call(ListSavedBots())
      if try await hostSetting(client) == b.server.machineID, saved.chats.count == 2,
         saved.chats.allSatisfy({ $0.session.machineID == b.server.machineID }) { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    let main = try #require(try await client.call(ListSavedBots()).chats.first { $0.kind == .main })
    #expect(try await client.call(SessionItems(sessionID: main.session.id)).count == 2)
    #expect(main.session.archived && main.session.inboxPinOrder > 0 && main.session.folderID == "f1")
  }
  // The Forum's visual reply is one small item on both, and its HTML came to the new host.
  let digest = Library.digest(of: TransferSetup.visualReplyHTML)
  let expected: [ItemContent] = [.assistantMessage(text: "Morning"),
                                 .toolCall(ToolCall(name: "bash", input: "ls", output: "a", kind: .execute)),
                                 .visualReply(VisualReply(title: "Build times", height: 320, digest: digest, size: 20))]
  for client in [setup.onA, setup.onB] {
    let forum = try #require(try await client.call(ListSavedBots()).chats.first { $0.kind == .forum })
    var posts: [SessionItem] = []
    for _ in 0..<200 {
      posts = try await client.call(SessionItems(sessionID: forum.session.id))
      if posts.map(\.content) == expected { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(posts.map(\.content) == expected)
    #expect(posts.last?.author == ItemAuthor(botID: "b1", name: "Ada"))
  }
  for _ in 0..<200 {
    if try await b.server.library.hasContent(digest) { break }
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(try await b.server.library.content(digest)?.data == TransferSetup.visualReplyHTML)

  // And back: the first host saves them again under new sessions, though it deleted its old ones.
  try await transfer(setup.onB, to: a)
  #expect(setup.filesA.volumes.withLock { $0 } == ["b1": Data("Ada's files".utf8)])
  for client in [setup.onA, setup.onB] {
    while true {
      let saved = try await client.call(ListSavedBots())
      if try await hostSetting(client) == a.server.machineID, saved.chats.count == 2,
         saved.chats.allSatisfy({ $0.session.machineID == a.server.machineID }) { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    let main = try #require(try await client.call(ListSavedBots()).chats.first { $0.kind == .main })
    #expect(try await client.call(SessionItems(sessionID: main.session.id)).count == 2)
  }
}

@Test(.timeLimit(.minutes(1)))
func aFailedTransferLeavesTheBotsRunningOnTheOldHost() async throws {
  let setup = try await TransferSetup.start(failImport: true)
  defer { setup.finishLater() }
  let (a, b) = (setup.a, setup.b)

  await #expect(throws: ProtocolError.self) {
    try await transfer(setup.onA, to: b)
  }
  let status = try await setup.onA.subscribe(SubscribeBots())
  if status.reply.status.state != .ready {
    for try await event in status.events {
      if case .status(let status) = event, status.state == .ready { break }
    }
  }
  #expect(try await hostSetting(setup.onA) == a.server.machineID)
  #expect(setup.filesA.volumes.withLock { $0 } == ["b1": Data("Ada's files".utf8)])
  #expect(FileManager.default.fileExists(atPath: a.folder.appendingPathComponent("bots/bots.json").path))
  // The target removed what it received.
  #expect(setup.filesB.volumes.withLock { $0.isEmpty })
  #expect(!FileManager.default.fileExists(atPath: b.folder.appendingPathComponent("bots").path))
  #expect(!FileManager.default.fileExists(atPath: b.folder.appendingPathComponent("bots-incoming").path))
}

/// Waits until the server's bots report `ready`.
private func ready(_ client: Client) async throws {
  let status = try await client.subscribe(SubscribeBots())
  if status.reply.status.state != .ready {
    for try await event in status.events {
      if case .status(let status) = event, status.state == .ready { break }
    }
  }
  try await client.unsubscribe(status.id)
}

@Test(.timeLimit(.minutes(1)))
func aTransferGivenBackDuringTheInstallNeverStartsTheBotsOnTheTarget() async throws {
  let importing = Gate()
  let setup = try await TransferSetup.start(importing: importing)
  defer { setup.finishLater() }
  let (a, b) = (setup.a, setup.b)

  defer { importing.open() }
  let moving = Task { try await transfer(setup.onA, to: b) }
  try await importing.reached()
  let id = try #require(await b.server.bots.incoming?.id)
  // Given back while the files are being read in: it returns only once the
  // install has ended and everything it put in place is gone.
  let abort = Task { try await b.server.bots.abortReceived(id) }
  try await bounded {
    // Starting a task doesn't mean it has run. Keep the import paused
    // until the target has actually given up the transfer.
    while await b.server.bots.incoming?.id == id { try await Task.sleep(for: .milliseconds(10)) }
    importing.open()
    try await abort.value
  }
  #expect(setup.runtimeB.launches == 0)
  #expect(setup.filesB.volumes.withLock { $0.isEmpty })
  #expect(!FileManager.default.fileExists(atPath: b.folder.appendingPathComponent("bots").path))
  #expect(!FileManager.default.fileExists(atPath: b.folder.appendingPathComponent("bots-incoming").path))

  await #expect(throws: ProtocolError.self) { try await moving.value }
  try await ready(setup.onA)
  #expect(try await hostSetting(setup.onA) == a.server.machineID)
  #expect(setup.filesA.volumes.withLock { $0 } == ["b1": Data("Ada's files".utf8)])
  #expect(setup.runtimeB.launches == 0)
}

@Test(.timeLimit(.minutes(1)))
func onceTheTargetBeginsToCommitNothingGivesTheTransferBack() async throws {
  let committing = Gate()
  let setup = try await TransferSetup.start(committing: committing)
  defer { setup.finishLater() }
  let (a, b) = (setup.a, setup.b)

  defer { committing.open() }
  let moving = Task { try await transfer(setup.onA, to: b) }
  try await committing.reached()
  let id = try #require(await b.server.bots.incoming?.id)
  await #expect(throws: ProtocolError.self) { try await b.server.bots.abortReceived(id) }
  committing.open()
  try await moving.value

  #expect(try await hostSetting(setup.onB) == b.server.machineID)
  #expect(setup.filesB.volumes.withLock { $0 } == ["b1": Data("Ada's files".utf8)])
  #expect(FileManager.default.fileExists(atPath: b.folder.appendingPathComponent("bots/bots.json").path))
  #expect(setup.runtimeB.connected)
  #expect(setup.filesA.volumes.withLock { $0.isEmpty })
  #expect(!FileManager.default.fileExists(atPath: a.folder.appendingPathComponent("bots").path))
}

@Test(.timeLimit(.minutes(1)))
func aSessionMessagesABotAsItself() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.makeHost(client, runtime)
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Build"))
  let tools = try #require(await host.server.bots.toolsForTests)

  // A session a bot sent off reports back: the bot's chat gets it as from that session.
  let result = await tools.call("message_bot", arguments: .object(["botID": .string("b1"), "text": .string("Done.")]),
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
  try await host.makeHost(client, runtime)
  let tools = try #require(await host.server.bots.toolsForTests)

  let first = BotConversation(id: 7, threadTitle: "Build changes")
  let started = try await botCall(runtime, "b1", "start_session", [
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Build"), "message": .string("Build it."),
  ], conversation: first)
  let sessionID = try #require(started.structuredContent?["sessionID"]?.string, Comment(rawValue: started.textContent))
  let caller = ToolCaller(machineID: host.server.machineID, sessionID: sessionID)
  func message(_ destination: [String: JSONValue]) async -> ToolResult {
    var arguments = destination
    arguments["botID"] = .string("b1")
    arguments["text"] = .string("Done.")
    return await tools.call("message_bot", arguments: .object(arguments), caller: caller)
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
  try await host.makeHost(try await host.connect(), runtime)

  let names = try #require(try await offered(runtime, "b1"))
  // A tool in no group is always offered; tools not meant for bots never are.
  #expect(names.isSuperset(of: ["list_places", "render_html", "browser", "start_session", "list_artifacts"]))
  #expect(!names.contains("computer"))
  #expect(!names.contains("set_timer"))
  let refused = try await botCall(runtime, "b1", "computer")
  #expect(refused.isError)
  #expect(refused.textContent == "Computer Use is disabled for this bot.")

  // The groups the host's one read found decide the call; it does not read them again.
  let tools = try #require(await host.server.bots.toolsForTests)
  let bot = ToolCaller(machineID: host.server.machineID, botID: "b1")
  let given = await tools.call("computer", arguments: .object([:]), caller: bot, botGroups: [.computer])
  #expect(given.textContent != "Computer Use is disabled for this bot.")
  let none = await tools.call("list_artifacts", arguments: .object([:]), caller: bot, botGroups: [])
  #expect(none.textContent == "Notes is disabled for this bot.")
}

@Test(.timeLimit(.minutes(1)))
func aBotsWovenToolsSettingThatCannotBeReadPausesEveryBot() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.makeHost(client, runtime)

  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: .string("broken")))
  #expect(try await offered(runtime, "b1") == nil)
  #expect(try await botCall(runtime, "b1", "list_places").textContent == "Woven tools are turned off for this bot in Settings.")

  // A part that is not as written grants nothing, and leaves the valid parts beside it.
  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(#"{"paused": true, "botGroups": {"b1": 5}}"#)))
  #expect(try await offered(runtime, "b1") == nil)
  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(#"{"denied": ["b1", 3]}"#)))
  #expect(try await offered(runtime, "b2") == nil)
  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(
    #"{"groups": ["notes"], "botGroups": {"b1": 5, "b2": ["computer"]}}"#)))
  let b1 = try #require(try await offered(runtime, "b1"))
  #expect(b1.contains("list_places") && !b1.contains("list_artifacts") && !b1.contains("browser"))
  #expect(try await botCall(runtime, "b1", "list_artifacts").textContent == "Notes is disabled for this bot.")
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
  try await host.makeHost(try await host.connect(), runtime)
  #expect(try await offered(runtime, "b1") != nil)

  // Closed, every read fails: the list is an error the runtime tries again, not "not allowed".
  await host.server.library.close()
  await #expect(throws: (any Error).self) { _ = try await offered(runtime, "b1") }
  #expect(try await botCall(runtime, "b1", "list_places").textContent == "Woven tools are turned off for this bot in Settings.")
}

@Test(.timeLimit(.minutes(1)))
func aBotFollowsTheGroupsForEveryBotUnlessItHasItsOwn() async throws {
  let runtime = StandInBotsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.makeHost(client, runtime)

  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json("""
    {"paused": false, "denied": [], "groups": ["notes"], "botGroups": {"b2": ["computer", "sessions"]}}
    """)))
  let b1 = try #require(try await offered(runtime, "b1"))
  #expect(b1.contains("list_artifacts") && b1.contains("list_places"))
  #expect(!b1.contains("browser") && !b1.contains("start_session") && !b1.contains("computer"))
  #expect(try await botCall(runtime, "b1", "start_session").textContent == "Session management is disabled for this bot.")

  // Its own set, in place of the one for every bot.
  let b2 = try #require(try await offered(runtime, "b2"))
  #expect(b2.contains("computer") && b2.contains("start_session"))
  #expect(!b2.contains("list_artifacts") && !b2.contains("browser"))
  #expect(try await botCall(runtime, "b2", "list_sessions").textContent == "Conversation history is disabled for this bot.")
  #expect(try await botCall(runtime, "b2", "computer").textContent != "Computer Use is disabled for this bot.")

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
  try await host.makeHost(client, runtime)

  // Only `paused` and `denied`: every other bot gets the standard groups.
  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(#"{"paused": false, "denied": ["b1"]}"#)))
  #expect(try await offered(runtime, "b1") == nil)
  #expect(try await botCall(runtime, "b1", "list_places").textContent == "Woven tools are turned off for this bot in Settings.")
  let b2 = try #require(try await offered(runtime, "b2"))
  #expect(b2.contains("browser") && !b2.contains("computer"))

  _ = try await client.call(SetSetting(key: botsWovenToolsSetting, value: json(
    #"{"paused": true, "denied": [], "botGroups": {"b2": ["computer"]}}"#)))
  #expect(try await offered(runtime, "b2") == nil)
  #expect(try await botCall(runtime, "b2", "computer").textContent == "Woven tools are turned off for this bot in Settings.")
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

// MARK: The container engine

/// An engine installed with sudo, as the server sees it: missing until
/// installed, and asking for `password` when `needsPassword`.
private final class StandInRootEngine: BotsEngine, Sendable {
  static let password = "correct horse"
  private let state: Mutex<(installed: Bool, needsPassword: Bool, performed: [BotsEngineSetup.Action])>
  /// The work stops here until the test lets it pass.
  let working: Gate?

  init(installed: Bool, needsPassword: Bool, working: Gate? = nil) {
    state = Mutex((installed, needsPassword, []))
    self.working = working
  }

  var kind: String { "linux-dockerd" }
  var performed: [BotsEngineSetup.Action] { state.withLock { $0.performed } }
  var installed: Bool { state.withLock { $0.installed } }

  func prepare(_ resources: BotsResources) async throws -> String {
    guard installed else { throw RuntimeError.failed("The bots' container engine is not installed on this machine.") }
    return "/tmp/no-docker.sock"
  }
  func apply(_ resources: BotsResources) async throws {}
  func capacity() async -> BotsCapacity? { nil }
  func stop() async {}
  func needs() async -> BotsEngineSetup.Action? { installed ? nil : .install }
  func isInstalled() async -> Bool { installed }
  func perform(_ action: BotsEngineSetup.Action, password: String?, resources: BotsResources) async throws {
    if action == .remove, !installed { return }
    if state.withLock({ $0.needsPassword }) {
      guard let password else { throw ProtocolError(.passwordNeeded, "sudo asks for a password.") }
      guard password == Self.password else { throw ProtocolError(.wrongPassword, "sudo did not accept that password.") }
    }
    await working?.pass()
    state.withLock {
      $0.performed.append(action)
      $0.installed = action != .remove
    }
  }
}

/// Waits for the bots' status that `matches`.
private func status(_ client: Client, _ matches: (BotsStatus) -> Bool) async throws -> BotsStatus {
  let subscription = try await client.subscribe(SubscribeBots())
  defer { Task { try? await client.unsubscribe(subscription.id) } }
  if matches(subscription.reply.status) { return subscription.reply.status }
  for try await event in subscription.events {
    if case .status(let status) = event, matches(status) { return status }
  }
  throw CancellationError()
}

/// A host without its engine says so, asks for the password only when sudo
/// does, and starts the bots once the engine is installed.
@Test(.timeLimit(.minutes(1)))
func theHostInstallsItsMissingEngineWithThePassword() async throws {
  let runtime = StandInBotsRuntime()
  let engine = StandInRootEngine(installed: false, needsPassword: true)
  let host = try await TestServer.start(name: "Studio", runtime: runtime, engine: engine)
  defer { host.finishLater() }
  let client = try await host.connect()
  _ = try await client.call(ChooseBotsHost(machineID: host.server.machineID))
  let missing = try await status(client) { $0.state == .failed }
  #expect(missing.engineSetup == BotsEngineSetup(action: .install))
  #expect(try await client.call(ReadBotsEngine()) == BotsEngineSetup(action: .install))

  for (password, code) in [(nil, ProtocolError.Code.passwordNeeded), ("wrong", .wrongPassword)] {
    do {
      _ = try await client.call(SetUpBotsEngine(action: .install, password: password))
      Issue.record("installed without the password")
    } catch let error as ProtocolError {
      #expect(error.code == code)
    }
  }
  #expect(engine.performed.isEmpty)
  _ = try await client.call(SetUpBotsEngine(action: .install, password: StandInRootEngine.password))
  #expect(engine.performed == [.install])
  let ready = try await status(client) { $0.state == .ready }
  #expect(ready.engineSetup == nil)
  #expect(runtime.launches == 1)

  // The engine the bots run on goes only with the machine.
  do {
    _ = try await client.call(SetUpBotsEngine(action: .remove, password: StandInRootEngine.password))
    Issue.record("removed the host's engine")
  } catch let error as ProtocolError {
    #expect(error.code == .refused)
  }
  #expect(engine.installed)
  // Nor while the host is not known yet, as after a restart: the library names it.
  await host.server.bots.stop()
  await #expect(throws: ProtocolError.self) {
    try await host.server.bots.setUpEngine(.remove, password: StandInRootEngine.password, removingMachine: false)
  }
  #expect(engine.installed)
  _ = try await client.call(SetUpBotsEngine(action: .remove, password: StandInRootEngine.password, removingMachine: true))
  #expect(engine.performed == [.install, .remove])
}

/// One change to the engine at a time, and no transfer beside it.
@Test(.timeLimit(.minutes(1)))
func engineWorkRefusesASecondChangeAndATransfer() async throws {
  let runtime = StandInBotsRuntime()
  let working = Gate()
  let engine = StandInRootEngine(installed: false, needsPassword: false, working: working)
  let host = try await TestServer.start(name: "Studio", runtime: runtime, engine: engine)
  defer { host.finishLater() }
  defer { working.open() }
  let client = try await host.connect()
  _ = try await client.call(ChooseBotsHost(machineID: host.server.machineID))
  _ = try await status(client) { $0.state == .failed }
  let install = Task { try await client.call(SetUpBotsEngine(action: .install), timeout: testLimit) }
  try await working.reached()
  for request in [{ _ = try await client.call(SetUpBotsEngine(action: .update), timeout: testLimit) },
                  { _ = try await client.call(TransferBots(targetMachineID: "elsewhere"), timeout: testLimit) }] as [() async throws -> Void] {
    do {
      try await request()
      Issue.record("ran beside the install")
    } catch let error as ProtocolError {
      #expect(error.code == .busy)
    }
  }
  working.open()
  _ = try await install.value
  _ = try await status(client) { $0.state == .ready }
  #expect(engine.performed == [.install])
}

/// A machine that is not the host installs its engine for the bots to move
/// there, and removing an engine it never had asks for no password.
@Test(.timeLimit(.minutes(1)))
func aMachineThatIsNotTheHostInstallsItsEngineAndRemovesNothingItNeverHad() async throws {
  let engine = StandInRootEngine(installed: false, needsPassword: true)
  let other = try await TestServer.start(name: "Box", runtime: StandInBotsRuntime(), engine: engine)
  defer { other.finishLater() }
  let client = try await other.connect()
  _ = try await client.call(SetUpBotsEngine(action: .remove))
  #expect(engine.performed.isEmpty)
  #expect(try await client.call(ReadBotsEngine()) == BotsEngineSetup(action: .install))
  _ = try await client.call(SetUpBotsEngine(action: .install, password: StandInRootEngine.password))
  #expect(engine.performed == [.install])
  #expect(try await client.call(ReadBotsEngine()) == nil)
}

/// The old host removes its engine after the bots moved away, by itself
/// when sudo asks for no password.
@Test(.timeLimit(.minutes(1)))
func theOldHostRemovesItsEngineAfterTheBotsMoveAway() async throws {
  let engine = StandInRootEngine(installed: true, needsPassword: false)
  let setup = try await TransferSetup.start(engineA: engine)
  defer { setup.finishLater() }
  try await transfer(setup.onA, to: setup.b)
  #expect(engine.performed == [.remove])
  // Gone: only installing it again, for the bots to move back, is offered.
  #expect(try await setup.onA.call(ReadBotsEngine())?.action == .install)
  #expect(!FileManager.default.fileExists(atPath: setup.a.folder.appendingPathComponent("bots-runtime/engine-left").path))
}

/// When sudo asks for a password, the engine stays, and the old host offers
/// its removal until the person gives it.
@Test(.timeLimit(.minutes(1)))
func anEngineThatNeedsThePasswordIsOfferedForRemoval() async throws {
  let engine = StandInRootEngine(installed: true, needsPassword: true)
  let setup = try await TransferSetup.start(engineA: engine)
  defer { setup.finishLater() }
  try await transfer(setup.onA, to: setup.b)
  #expect(engine.performed.isEmpty)
  #expect(try await setup.onA.call(ReadBotsEngine()) == BotsEngineSetup(action: .remove))
  await #expect(throws: ProtocolError.self) { _ = try await setup.onA.call(SetUpBotsEngine(action: .remove)) }
  await #expect(throws: ProtocolError.self) { _ = try await setup.onA.call(SetUpBotsEngine(action: .remove, password: "wrong")) }
  _ = try await setup.onA.call(SetUpBotsEngine(action: .remove, password: StandInRootEngine.password))
  #expect(engine.performed == [.remove])
  // Gone: only installing it again, for the bots to move back, is offered.
  #expect(try await setup.onA.call(ReadBotsEngine())?.action == .install)
  // The new host installs nothing: it is not asked to remove what it runs on.
  #expect(try await setup.onB.call(ReadBotsEngine()) == nil)
}

/// The bots' host removed from Woven removes its engine where sudo asks for
/// no password, and leaves no host, so a new one can be chosen, and no
/// device name.
@Test(.timeLimit(.minutes(1)))
func aRemovedHostRemovesItsEngineAndLeavesNoHostOrDeviceName() async throws {
  let engine = StandInRootEngine(installed: true, needsPassword: false)
  let runtimeA = StandInBotsRuntime()
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(name: "Studio", runtime: runtimeA, tailnet: tailnetA, listen: true, engine: engine)
  let b = try await TestServer.start(name: "Laptop", runtime: StandInBotsRuntime(), tailnet: tailnetB, listen: true)
  defer { a.finishLater(); b.finishLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  try await a.makeHost(try await a.connect(), runtimeA)
  let onB = try await b.connect()
  while try await hostSetting(onB) != a.server.machineID { try await Task.sleep(for: .milliseconds(20)) }
  while try await b.server.library.machine(a.server.machineID) == nil { try await Task.sleep(for: .milliseconds(20)) }
  _ = try await onB.call(SetSetting(key: deviceNameSetting(a.server.machineID), value: .string("Desk")))
  _ = try await onB.call(RemoveMachine(machineID: a.server.machineID))
  await a.server.waitUntilRemoved()
  #expect(engine.performed == [.remove])
  #expect(try await hostSetting(onB) == nil)
  #expect(try await onB.call(ListSettings()).allSatisfy { $0.key != deviceNameSetting(a.server.machineID) })
  _ = try await onB.call(ChooseBotsHost(machineID: b.server.machineID))
  #expect(try await hostSetting(onB) == b.server.machineID)
}

/// The bots' VM on a Mac: removing it deletes its folder and job file.
#if os(macOS)
@Test(.timeLimit(.minutes(1)))
func removingTheMacVMDeletesItsFiles() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-vm-\(UUID().uuidString)", isDirectory: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  let vm = WovenVMController(root: folder.appendingPathComponent("vm"), sockets: folder.appendingPathComponent("sockets/s"),
                             bundleIdentifier: "test.wovenmatter.\(UUID().uuidString)", helper: URL(fileURLWithPath: "/nonexistent"),
                             jobFile: folder.appendingPathComponent("job.vm.plist"))
  try FileManager.default.createDirectory(at: vm.paths.root, withIntermediateDirectories: true)
  try Data("disk".utf8).write(to: vm.paths.dataDisk)
  try Data().write(to: vm.jobFile)
  #expect(vm.isInstalled)
  try await vm.remove()
  #expect(!vm.isInstalled)
  #expect(!FileManager.default.fileExists(atPath: vm.paths.root.path))
}
#endif
