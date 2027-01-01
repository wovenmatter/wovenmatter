import Foundation
import Synchronization
import Testing
@testable import WovenLibrary
import WovenProtocol
#if canImport(Glibc)
import Glibc
#endif
@testable import WovenServerKit

private let appVersion = "test"

/// A channels runtime as the server sees it: a WebSocket server on the
/// socket its config names, answering requests, pushing messages and asking
/// the host interface, written in Swift so no Node runs. Its database is
/// `channels.json` in its data folder: the `mirror.channel` pushes of its channels,
/// made again on each connection; each channel's folder is
/// `<folders>/<channelId>/notes.txt`.
private final class StandInChannelsRuntime: Sendable {
  /// A request to move a channel to the Trash fails, or is never answered, having moved it or not.
  enum Delete { case fails, hangs, movesAndHangs }
  private struct State {
    var transport: (any MessageTransport)?
    var received: [JSONValue] = []
    var deletedThreads: Set<Int> = []
    /// What `message.send` finds: a turn running, or an answer that never arrives.
    var busy = false, losesReplies = false
    /// It takes a timer's message only once this ends, and says nothing meanwhile.
    var silent = false
    /// It never answers a timer's message that comes now, or takes it and answers only once this ends.
    var ignores = false, delaysReplies = false
    /// What it answers every timer's message, taking none: a reply, or an `error`.
    var answer: JSONValue?
    /// A channel that did not stay cannot be removed.
    var failsRemovals = false
    /// Nor is a request to remove one answered until this ends.
    var hangsRemovals = false
    /// The messages it took: one with a delivery id, once; a repeat is told when that was, by `clock`.
    var taken: [JSONValue] = []
    var clock = TestClock()
    /// How far the clock it says that by is ahead.
    var ahead: TimeInterval = 0
    /// The channels stopped for a move, and those in the Trash.
    var suspended: Set<String> = [], trashed: Set<String> = []
    /// What the next requests to move a channel to the Trash meet.
    var deletes: [Delete] = []
    var hostReplies: [String: CheckedContinuation<JSONValue, any Error>] = [:]
    var listener: Listener?
    var launches = 0
    var config: JSONValue = .null
    var process: StandInProcess?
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

  var hosting: ChannelsHosting { hosting() }

  func hosting(committing: Gate? = nil, converted: @escaping @Sendable () async -> Void = {}) -> ChannelsHosting {
    ChannelsHosting(launch: { config, _ in try self.launch(config) }, committing: { await committing?.pass() },
                    converted: converted)
  }

  var received: [JSONValue] { state.withLock { $0.received } }
  /// How many times the runtime was started.
  var launches: Int { state.withLock { $0.launches } }
  /// The messages timers and wake-ups sent that it took.
  var timerMessages: [JSONValue] { state.withLock { $0.taken.filter { $0["from"]?["source"] != nil } } }
  func set(busy: Bool = false, losesReplies: Bool = false, silent: Bool = false, ignores: Bool = false, delaysReplies: Bool = false) {
    state.withLock {
      ($0.busy, $0.losesReplies, $0.silent, $0.ignores, $0.delaysReplies) = (busy, losesReplies, silent, ignores, delaysReplies)
    }
  }
  func set(answer: JSONValue?) { state.withLock { $0.answer = answer } }
  func set(hangsRemovals: Bool) { state.withLock { $0.hangsRemovals = hangsRemovals } }
  func set(failsRemovals: Bool) { state.withLock { $0.failsRemovals = failsRemovals } }
  /// Its connection to the server breaks.
  func disconnect() { state.withLock { $0.transport }?.close() }
  func set(clock: TestClock) { state.withLock { $0.clock = clock } }
  func set(ahead: TimeInterval) { state.withLock { $0.ahead = ahead } }
  func set(deletes: [Delete]) { state.withLock { $0.deletes = deletes } }
  func announce() { change { _ in } }
  /// Moves a channel to the Trash or back; its push to the library is the test's to make.
  func set(trashed: Bool, _ channelID: String, announced: Bool = true) {
    change(announced: announced) { if trashed { $0.trashed.insert(channelID) } else { $0.trashed.remove(channelID) } }
  }
  /// The runtime says so each time a channel comes, goes, stops or starts, unless that met an error.
  private func change(announced: Bool = true, _ body: (inout State) -> Void) {
    state.withLock { body(&$0) }
    if announced { push(.object(["type": .string("channels.changed")])) }
  }
  var connected: Bool { state.withLock { $0.transport != nil } }
  /// The config it was last started with.
  var config: JSONValue { state.withLock { $0.config } }

  private func launch(_ config: URL) throws -> any ChannelsRuntimeProcess {
    let values = try Wire.decoder.decode(JSONValue.self, from: Data(contentsOf: config))
    state.withLock {
      $0.launches += 1
      $0.config = values
    }
    let socket = values["socket"]?.string ?? ""
    let folder = URL(fileURLWithPath: values["dataDir"]?.string ?? "")
    // A real runtime makes its store when it starts, and opens the one it has.
    let store = folder.appendingPathComponent("channels.sqlite").path
    if !FileManager.default.fileExists(atPath: store) { FileManager.default.createFile(atPath: store, contents: nil) }
    let suspended = Set((values["suspended"]?.array ?? []).compactMap(\.string))
    state.withLock { $0.suspended = suspended }
    let process = StandInProcess()
    state.withLock { $0.process = process }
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
    (try? Data(contentsOf: folder.appendingPathComponent("channels.json")))
      .flatMap { try? Wire.decoder.decode([JSONValue].self, from: $0) } ?? []
  }

  static func save(_ pushes: [JSONValue], _ folder: URL) throws {
    try Wire.encoder.encode(pushes).write(to: folder.appendingPathComponent("channels.json"))
  }

  private static func channelID(_ push: JSONValue) -> String? { push["params"]?["channel"]?["id"]?.string }

  private func replay(_ pushes: [JSONValue]) async {
    for push in pushes { _ = try? await host(push["method"]?.string ?? "", push["params"] ?? .null) }
  }

  private func serve(_ transport: WebSocketTransport, folder: URL, suspended: Set<String>) async {
    let launch = state.withLock { state in
      state.transport = transport
      return state.launches
    }
    let pushes = Self.pushes(folder).filter { !suspended.contains(Self.channelID($0) ?? "") }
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
            let thread = message["conversationId"]?.int
            if message["type"]?.string == "conversation.open", let thread, state.withLock({ $0.deletedThreads.contains(thread) }) {
              self.push(.object(["type": .string("error"), "id": message["id"] ?? .null, "message": .string("no thread \(thread)"),
                                 "code": .string("notFound")]))
              return
            }
            do {
              let data = try await self.answer(message, folder: folder, launch: launch)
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

  private func answer(_ message: JSONValue, folder: URL, launch: Int) async throws -> JSONValue {
    let manager = FileManager.default
    let channelID = message["channelId"]?.string ?? ""
    let files = URL(fileURLWithPath: config["folders"]?.string ?? "", isDirectory: true)
    switch message["type"]?.string {
    case "conversation.open":
      return .object(["channelId": message["channelId"] ?? .null, "conversationId": .integer(1), "mainConversationId": .integer(1),
                      "entries": .array([]), "running": .bool(false), "subscriptionId": message["id"] ?? .null])
    case "conversation.close": return .object(["closed": .bool(true)])
    case "thread.delete":
      return state.withLock { state in
        if let id = message["conversationId"]?.int { state.deletedThreads.insert(id) }
        return .object(["deleted": .bool(true)])
      }
    case "message.send":
      func notRunning() -> JSONValue? {
        guard message["from"]?["source"] != nil else { return nil }
        let here = Self.pushes(folder).contains { Self.channelID($0) == channelID }
        return state.withLock { state in
          let why = state.suspended.contains(channelID) ? "moving" : state.trashed.contains(channelID) ? "deleted" : here ? nil : "unknown"
          return why.map { .object(["notRunning": .string($0)]) }
        }
      }
      if message["from"]?["source"] != nil, let answer = state.withLock({ $0.answer }) {
        if let error = answer["error"]?.string { throw RuntimeError.failed(error) }
        return answer
      }
      if let refused = notRunning() { return refused }
      while message["from"]?["source"] != nil, state.withLock({ $0.silent }) { try await Task.sleep(for: .milliseconds(10)) }
      if message["from"]?["source"] != nil, state.withLock({ $0.ignores }) { try await Task.sleep(for: .seconds(600)) }
      let reply = try state.withLock { state -> JSONValue in
        guard state.launches == launch, state.process?.ended == false else { throw RuntimeError.failed("It has crashed.") }
        if state.busy, message["whenBusy"]?.string == "reject" { return .object(["busy": .bool(true)]) }
        let now = Int64(state.clock.now.timeIntervalSince1970 * 1000), accepted = now + Int64(state.ahead * 1000)
        let earlier = message["deliveryId"].flatMap { id in state.taken.first { $0["deliveryId"] == id } }
        if earlier == nil {
          if let expires = message["expiresAt"]?.int, now > expires { return .object(["expired": .bool(true)]) }
          guard case .object(var taken) = message else { return .null }
          taken["acceptedAt"] = .integer(accepted)
          state.taken.append(.object(taken))
        }
        if state.losesReplies { throw RuntimeError.failed("The reply was lost.") }
        if let earlier { return .object(["duplicate": .bool(true), "acceptedAt": earlier["acceptedAt"] ?? .null]) }
        let destination = message["conversationId"]?.int ?? 1
        let deletedReply = message["routing"]?.string == "reply" && state.deletedThreads.contains(destination)
        return .object(["conversationId": .integer(Int64(deletedReply ? 1 : destination)), "submissionId": .integer(1),
                        "acceptedAt": .integer(accepted)])
      }
      while state.withLock({ $0.delaysReplies }) { try await Task.sleep(for: .milliseconds(10)) }
      return reply
    case "channels.list":
      let (suspended, trashed) = state.withLock { ($0.suspended, $0.trashed) }
      let ids = Set(Self.pushes(folder).compactMap(Self.channelID)).subtracting(trashed)
      return .object(["channels": .array(ids.sorted().map { id in
        .object(suspended.contains(id) ? ["id": .string(id), "moving": .bool(true)] : ["id": .string(id)])
      })])
    case "channels.listDeleted": return .object(["channels": .array([])])
    case "channels.delete":
      let meets = state.withLock { $0.deletes.isEmpty ? nil : $0.deletes.removeFirst() }
      if meets == .fails { throw RuntimeError.failed("The channel could not be deleted.") }
      if meets == .hangs { try await Task.sleep(for: .seconds(600)) }
      if meets == .movesAndHangs {
        state.withLock { _ = $0.trashed.insert(channelID) }
        try await Task.sleep(for: .seconds(600))
      }
      change { $0.trashed.insert(channelID) }
      return .object(["deleted": .bool(true)])
    case "channels.suspend":
      change { $0.suspended.insert(channelID) }
      return .object(["suspended": .bool(true)])
    case "channels.resume":
      change { $0.suspended.remove(channelID) }
      return .object(["resumed": .bool(true)])
    case "channels.export":
      let out = URL(fileURLWithPath: message["dir"]?.string ?? "")
      try Self.save(Self.pushes(folder).filter { Self.channelID($0) == channelID }, out)
      try manager.moveItem(at: out.appendingPathComponent("channels.json"), to: out.appendingPathComponent("channel.sqlite"))
      if let notes = try? Data(contentsOf: files.appendingPathComponent(channelID).appendingPathComponent("notes.txt")) {
        try notes.write(to: out.appendingPathComponent("files.tar"))
      }
      return .object(["exported": .bool(true)])
    case "channels.import":
      await importing?.pass()
      if failImport { throw RuntimeError.failed("The channel could not be read in.") }
      let dir = URL(fileURLWithPath: message["dir"]?.string ?? "")
      let incoming = try Wire.decoder.decode([JSONValue].self, from: Data(contentsOf: dir.appendingPathComponent("channel.sqlite")))
      let id = incoming.compactMap(Self.channelID).first ?? ""
      try Self.save(Self.pushes(folder).filter { Self.channelID($0) != id } + incoming, folder)
      if let notes = try? Data(contentsOf: dir.appendingPathComponent("files.tar")) {
        let own = files.appendingPathComponent(id, isDirectory: true)
        try manager.createDirectory(at: own, withIntermediateDirectories: true)
        try notes.write(to: own.appendingPathComponent("notes.txt"))
      }
      change { $0.suspended.remove(id) }
      Task { await replay(incoming) }
      return .object(["channelId": .string(id)])
    case "channels.remove":
      while state.withLock({ $0.hangsRemovals }) { try await Task.sleep(for: .milliseconds(10)) }
      if state.withLock({ $0.failsRemovals }) { throw RuntimeError.failed("The channel could not be removed.") }
      try Self.save(Self.pushes(folder).filter { Self.channelID($0) != channelID }, folder)
      try? manager.removeItem(at: files.appendingPathComponent(channelID))
      change { $0.suspended.remove(channelID) }
      return .object(["removed": .bool(true)])
    default: return .object(["asked": message])
    }
  }

  /// The runtime's process ends, as when it crashes: what it was still doing is lost, what it saved stays.
  /// The server starts another.
  func stopProcess() async { await state.withLock { $0.process }?.stop() }

  func push(_ message: JSONValue) {
    let transport = state.withLock { $0.transport }
    try? transport?.send(String(decoding: try! Wire.encoder.encode(message), as: UTF8.self))
  }

  /// One request of the host interface, as the runtime makes it, and what it pushes right after.
  func host(_ method: String, _ params: JSONValue, then next: JSONValue? = nil) async throws -> JSONValue {
    let id = UUID().uuidString
    return try await withCheckedThrowingContinuation { continuation in
      state.withLock { $0.hostReplies[id] = continuation }
      push(.object(["type": .string("host"), "id": .string(id), "method": .string(method), "params": params]))
      if let next { push(next) }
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
private func channelFiles(_ server: TestServer) -> [String: Data] {
  let folders = server.folder.appendingPathComponent("folders/Channels", isDirectory: true)
  var files: [String: Data] = [:]
  for channel in (try? FileManager.default.contentsOfDirectory(atPath: folders.path)) ?? [] {
    files[channel] = try? Data(contentsOf: folders.appendingPathComponent(channel).appendingPathComponent("notes.txt"))
  }
  return files
}

private final class StandInProcess: ChannelsRuntimeProcess {
  private let done = Mutex<(stopped: Bool, waiters: [UUID: CheckedContinuation<Void, Never>])>((false, [:]))

  var ended: Bool { done.withLock { $0.stopped } }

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

/// The scheduler's clock, which a test moves ahead.
private final class TestClock: Sendable {
  private let state = Mutex<(ahead: TimeInterval, reads: Int)>((0, 0))
  var now: Date {
    Date().addingTimeInterval(state.withLock {
      $0.reads += 1
      return $0.ahead
    })
  }
  func advance(_ seconds: TimeInterval) { state.withLock { $0.ahead += seconds } }
  /// How often it was read: each of the scheduler's passes does.
  var reads: Int { state.withLock { $0.reads } }
}

/// A server with a data folder of its own.
private struct TestServer {
  let server: WovenServer
  let folder: URL
  let socket: String

  static func start(name: String, runtime: StandInChannelsRuntime, tailnet: StandInTailnet = StandInTailnet(),
                    listen: Bool = false, channels: [JSONValue] = [], files: [String: Data] = [:],
                    committing: Gate? = nil, converted: @escaping @Sendable () async -> Void = {},
                    folder: URL? = nil, clock: TestClock = TestClock(), opening: StandInRuntime.Gate? = nil,
                    timerWait: Duration? = nil) async throws -> TestServer {
    // A test process can exit before `finishLater` removes its folder; with a
    // whole UUID a new server never opens a folder an earlier run left behind.
    let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-channels-\(UUID().uuidString)", isDirectory: true)
    let socket = "/tmp/wvc-\(UUID().uuidString.prefix(8)).sock"
    // Channels kept here: the runtime starts with the server.
    if !channels.isEmpty {
      let store = folder.appendingPathComponent("channels", isDirectory: true)
      try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
      try StandInChannelsRuntime.save(channels, store)
      FileManager.default.createFile(atPath: store.appendingPathComponent("channels.sqlite").path, contents: nil)
      for (channel, notes) in files {
        let own = folder.appendingPathComponent("folders/Channels/\(channel)", isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try notes.write(to: own.appendingPathComponent("notes.txt"))
      }
    }
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil, appVersion: appVersion,
      machineName: name, tailnet: tailnet, runtimes: [StandInRuntime(opening: opening)], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    options.foldersRoot = folder.appendingPathComponent("folders", isDirectory: true)
    options.channelsHosting = runtime.hosting(committing: committing, converted: converted)
    options.schedulerClock = { clock.now }
    runtime.set(clock: clock)
    if let timerWait { options.channelTimerWait = timerWait }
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
  func startChannels(_ client: Client, _ runtime: StandInChannelsRuntime) async throws {
    _ = try await client.call(ChannelsCall(request: .object(["type": .string("channels.create"), "name": .string("Ada")])))
    while !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  }
}

private func json(_ text: String) -> JSONValue {
  try! Wire.decoder.decode(JSONValue.self, from: Data(text.utf8))
}

@Test(.timeLimit(.minutes(1)))
func channelsRuntimeReadsAnAttachedImageByDigestOnly() async throws {
  let runtime = StandInChannelsRuntime()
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
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  // A session's message, the model's thinking, and a call whose output is over the cap sessions keep.
  let long = String(repeating: "x", count: ToolOutput.limit + 10)
  let push = json("""
    {"channel": {"id": "b1", "name": "Ada", "deleted": false,
             "createdAt": "2026-11-01T10:00:00.000Z"},
     "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-01T10:00:00.000Z"}],
     "items": [
       {"key": "3", "conversationId": 1, "createdAt": 1000, "kind": "user", "text": "Hello", "steering": true,
        "from": {"name": "Build", "sessionId": "s-1", "source": "subagent", "outcome": "question"},
        "attachments": [{"name": "Pasted Image.png", "mimeType": "image/png", "digest": "\(String(repeating: "a", count: 64))", "size": 68}]},
       {"key": "4", "conversationId": 1, "createdAt": 2000, "kind": "assistant", "text": "Hi"},
       {"key": "4.1", "conversationId": 1, "createdAt": 2001, "kind": "thinking", "text": "Look first."},
       {"key": "4.2", "conversationId": 1, "createdAt": 2002, "kind": "tool",
        "tool": {"name": "bash", "input": "ls", "output": "\(long)", "failed": false}},
       {"key": "5", "conversationId": 1, "createdAt": 3000, "kind": "user", "text": "The build passed.",
        "from": {"name": "Bo", "channelId": "b2", "conversationId": 4}},
       {"key": "6", "conversationId": 1, "createdAt": 4000, "kind": "user", "text": "Hi.",
        "from": {"name": "an agent outside Woven Matter"}},
       {"key": "7", "conversationId": 1, "createdAt": 5000, "kind": "session",
        "session": {"kind": "subagentStarted", "text": "Started “Tests”.",
                    "subagents": [{"sessionID": "s-2", "started": {"runtime": "codex", "model": "m"}}]}}],
     "upTo": 7}
    """)
  _ = try await runtime.host("mirror.channel", push)
  _ = try await runtime.host("mirror.channel", push)

  let checkpoints = try await runtime.host("mirror.checkpoints", .object([:]))
  #expect(checkpoints == json(#"{"channels": {"b1": 7}}"#))

  let saved = try await client.call(ListSavedChannels())
  #expect(saved.channels.map(\.name) == ["Ada"])
  let main = try #require(saved.chats.first { $0.kind == .main })
  #expect(main.session.id.hasPrefix("channel:\(host.server.machineID):") && main.session.id.hasSuffix(":b1:1"))
  #expect(main.session.title == "Ada")
  #expect(main.session.runtime == .channels)
  let items = try await client.call(SessionItems(sessionID: main.session.id))
  #expect(items.map(\.sequence) == [1, 2, 3, 4, 5, 6, 7])
  #expect(items.map(\.content) == [
    .userMessage(text: "Hello", attachments: [Attachment(name: "Pasted Image.png", mimeType: "image/png",
                                                         digest: String(repeating: "a", count: 64), size: 68)], steering: true),
    .assistantMessage(text: "Hi"),
    .toolCall(ToolCall(name: "thinking", input: "", output: "Look first.", title: "Thinking", kind: .thinking)),
    .toolCall(ToolOutput.capped(ToolCall(name: "bash", input: "ls", output: long, kind: .execute))),
    .userMessage(text: "The build passed."),
    .userMessage(text: "Hi."),
    .notice(Notice(kind: .subagentStarted, text: "Started “Tests”.", subagents: [
      SubagentMark(sessionID: "s-2", started: RuntimeStamp(runtime: .codex, model: "m"))])),
  ])
  #expect(items.first?.author == ItemAuthor(channelID: nil, name: "Build", sessionID: "s-1", source: .subagent, outcome: .question))
  #expect(items[5].author == ItemAuthor(channelID: nil, name: "an agent outside Woven Matter"))
  #expect(items[4].author == ItemAuthor(channelID: "b2", name: "Bo", channelConversation: ChannelConversation(id: 4)))
  guard case .toolCall(let call) = items[3].content else { return }
  #expect(call.output?.contains("characters left out") == true)
}

/// A purge reads the channels' store first, so what the channel's tables hold
/// is counted before they go.
@Test(.timeLimit(.minutes(1)))
func aPurgeReadsTheChannelsUsageFirst() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let reads = Mutex<[Bool]>([])
  host.server.channels.usage.set(ChannelsUsageHook.Actions(read: {
    reads.withLock { $0.append(runtime.received.contains { $0["type"]?.string == "channels.purge" }) }
    return true
  }, channelPlace: { _ in nil }, installChannel: { _, _ in }))
  _ = try await client.call(ChannelsCall(request: json(#"{"type": "channels.purge", "channelId": "b1"}"#)))
  #expect(reads.withLock { $0 } == [false])
  #expect(runtime.received.contains { $0["type"]?.string == "channels.purge" })
}

/// A purge whose read of the channels' store fails is refused, to be tried again.
@Test(.timeLimit(.minutes(1)))
func aPurgeWhoseUsageCannotBeReadIsRefused() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  host.server.channels.usage.set(ChannelsUsageHook.Actions(read: { false }, channelPlace: { _ in nil }, installChannel: { _, _ in }))
  await #expect(throws: (any Error).self) {
    _ = try await client.call(ChannelsCall(request: json(#"{"type": "channels.purge", "channelId": "b1"}"#)))
  }
  #expect(!runtime.received.contains { $0["type"]?.string == "channels.purge" })
}

/// Channels an earlier release left that cannot be converted yet stay off,
/// saying why, with no new store started in their place; once their store
/// is free they convert, and the runtime starts on them.
@Test(.timeLimit(.minutes(1)))
func earlierChannelsStayOffUntilTheyConvert() async throws {
  let runtime = StandInChannelsRuntime()
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-channels-\(UUID().uuidString)", isDirectory: true)
  // Something still has the store open, as Pi Durable keeps it.
  var holder: Connection? = try earlierStoreInUse(in: folder)
  let host = try await TestServer.start(name: "Studio", runtime: runtime, folder: folder)
  defer { host.finishLater() }
  let status = await host.server.channels.status
  #expect(status.state == .failed && status.message?.contains("could not be converted yet") == true)
  let client = try await host.connect()
  await #expect(throws: (any Error).self) {
    _ = try await client.call(ChannelsCall(request: .object(["type": .string("channels.create"), "name": .string("Bo")])))
  }
  #expect(runtime.launches == 0)
  #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("channels").path))
  // Nor does it answer a move's source, which would take an answer for what it holds.
  let channels = host.server.channels
  let answers: [@Sendable () async throws -> Void] = [
    { _ = try await channels.receivedState("m1") },
    { try await channels.abortReceived("m1") },
    { try await channels.commitReceived("m1", timers: nil) },
  ]
  for answer in answers {
    let refused = await #expect(throws: ProtocolError.self) { try await answer() }
    #expect(refused?.code == .failed)
  }

  // Held open until here.
  _ = try holder?.query("SELECT 1")
  holder = nil
  while runtime.launches == 0 { try await Task.sleep(for: .milliseconds(20)) }
  #expect(await host.server.channels.status.state != .failed)
  #expect(runtime.config["dataDir"]?.string == folder.appendingPathComponent("channels").path)
  #expect(!FileManager.default.fileExists(atPath: earlierChannelsFolder(folder).path))
  let store = try ReadOnlyDatabase(path: folder.appendingPathComponent("channels/channels.sqlite").path)
  #expect(try store.query("SELECT schema_prefix FROM channels").compactMap { $0.text("schema_prefix") } == ["channel_b1_"])
}

/// A stop that comes as a retry converts waits for it, and nothing starts after.
@Test(.timeLimit(.minutes(1)))
func aServerStoppedAsItConvertsAgainStartsNothing() async throws {
  let runtime = StandInChannelsRuntime()
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-channels-\(UUID().uuidString)", isDirectory: true)
  var holder: Connection? = try earlierStoreInUse(in: folder)
  let retried = AsyncStream<Void>.makeStream()
  let ended = Mutex(false)
  let host = try await TestServer.start(name: "Studio", runtime: runtime, converted: {
    retried.continuation.finish()
    // The retry holds here until the stop has cancelled it, and a little after.
    while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
    try? await Task.detached { try await Task.sleep(for: .milliseconds(200)) }.value
    ended.withLock { $0 = true }
  }, folder: folder)
  _ = try holder?.query("SELECT 1")
  holder = nil
  for await _ in retried.stream {}
  await host.finish()
  #expect(ended.withLock { $0 })
  // Long enough for a runtime started after the stop to have launched.
  try await Task.sleep(for: .milliseconds(300))
  #expect(runtime.launches == 0)
}

@Test(.timeLimit(.minutes(1)))
func callsAndOpenedConversationsPassThroughToTheRuntime() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  let reply = try await client.call(ChannelsCall(request: json(#"{"type": "profiles.list"}"#)))
  #expect(reply["asked"]?["type"]?.string == "profiles.list")

  let everyone = try await client.subscribe(SubscribeChannels())
  let open = try await client.subscribe(SubscribeChannels(open: json(#"{"type": "conversation.open", "channelId": "b1"}"#)))
  #expect(open.reply.opened?["conversationId"]?.int == 1)
  let openID = try #require(runtime.received.last?["id"])

  runtime.push(json(#"{"type": "event", "channelId": "b1", "conversationId": 2, "event": {"kind": "delta", "text": "no"}}"#))
  runtime.push(json(#"{"type": "event", "channelId": "b1", "conversationId": 1, "event": {"kind": "delta", "text": "yes"}}"#))
  runtime.push(json(#"{"type": "channels.changed"}"#))
  for try await event in open.events {
    guard case .message(let message) = event else { continue }
    #expect(message["event"]?["text"]?.string == "yes")
    break
  }
  for try await event in everyone.events {
    guard case .message(let message) = event else { continue }
    #expect(message["type"]?.string == "channels.changed")
    break
  }

  try await client.unsubscribe(open.id)
  while runtime.received.last?["type"]?.string != "conversation.close" { try await Task.sleep(for: .milliseconds(10)) }
  let close = try #require(runtime.received.last)
  #expect(close["channelId"]?.string == "b1")
  #expect(close["conversationId"]?.int == 1)
  #expect(close["subscriptionId"] == openID)
}

@Test(.timeLimit(.minutes(1)))
func eachViewerOfAConversationClosesWhatItOpened() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  let request = json(#"{"type": "conversation.open", "channelId": "b1"}"#)
  let first = try await client.subscribe(SubscribeChannels(open: request))
  let second = try await client.subscribe(SubscribeChannels(open: request))
  func ids(_ type: String) -> [JSONValue?] {
    runtime.received.filter { $0["type"]?.string == type }.map { $0[type == "conversation.open" ? "id" : "subscriptionId"] }
  }
  try await client.unsubscribe(first.id)
  while ids("conversation.close").count < 1 { try await Task.sleep(for: .milliseconds(10)) }
  #expect(ids("conversation.close") == [ids("conversation.open")[0]])

  // The one still here goes on hearing it.
  runtime.push(json(#"{"type": "event", "channelId": "b1", "conversationId": 1, "event": {"kind": "delta", "text": "yes"}}"#))
  for try await event in second.events {
    guard case .message(let message) = event else { continue }
    #expect(message["event"]?["text"]?.string == "yes")
    break
  }
  try await client.unsubscribe(second.id)
  while ids("conversation.close").count < 2 { try await Task.sleep(for: .milliseconds(10)) }
  #expect(ids("conversation.close") == ids("conversation.open"))
}

@Test(.timeLimit(.minutes(1)))
func aConversationTheRuntimeCannotFollowEndsForItsViewersOnly() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  let request = json(#"{"type": "conversation.open", "channelId": "b1"}"#)
  let everyone = try await client.subscribe(SubscribeChannels())
  let ada = try await client.subscribe(SubscribeChannels(open: request))
  let bo = try await client.subscribe(SubscribeChannels(open: json(#"{"type": "conversation.open", "channelId": "b2"}"#)))
  runtime.push(json(#"{"type": "conversation.closed", "channelId": "b1", "conversationId": 1}"#))
  // Its events end, so the app opens it again.
  for try await _ in ada.events {}
  let again = try await client.subscribe(SubscribeChannels(open: request))
  for (channel, viewer) in [("b1", again), ("b2", bo)] {
    runtime.push(json(#"{"type": "event", "channelId": "\#(channel)", "conversationId": 1, "event": {"kind": "delta", "text": "yes"}}"#))
    for try await event in viewer.events {
      guard case .message(let message) = event else { continue }
      #expect(message["channelId"]?.string == channel)
      break
    }
  }
  // It is between the runtime and the server.
  runtime.push(json(#"{"type": "channels.changed"}"#))
  for try await event in everyone.events {
    guard case .message(let message) = event else { continue }
    #expect(message["type"]?.string == "channels.changed")
    break
  }
}

@Test(.timeLimit(.minutes(1)))
func openingADeletedThreadSaysItIsGone() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  _ = try await client.call(ChannelsCall(request: json(#"{"type": "thread.delete", "channelId": "b1", "conversationId": 7}"#)))
  let error = await #expect(throws: ProtocolError.self) {
    _ = try await client.subscribe(SubscribeChannels(open: json(#"{"type": "conversation.open", "channelId": "b1", "conversationId": 7}"#)))
  }
  #expect(error?.code == .notFound)
}

/// Ada's first push: one main chat with a turn.
private func adaPush(visualReply digest: String? = nil) -> JSONValue {
  let reply = digest.map { #", {"key": "5", "conversationId": 1, "createdAt": 3000, "kind": "visualReply", "visualReply": {"title": "Build times", "height": 320, "digest": "\#($0)", "size": 20}}"# } ?? ""
  return json("""
    {"method": "mirror.channel", "params": {
       "channel": {"id": "b1", "name": "Ada", "deleted": false, "createdAt": "2026-11-01T10:00:00.000Z"},
       "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-01T10:00:00.000Z"}],
       "items": [
         {"key": "3", "conversationId": 1, "createdAt": 1000, "kind": "user", "text": "Hello"},
         {"key": "4", "conversationId": 1, "createdAt": 2000, "kind": "assistant", "text": "Hi"}\(reply)],
       "upTo": \(digest == nil ? 4 : 5)}}
    """)
}

private let boPush = json("""
  {"method": "mirror.channel", "params": {
     "channel": {"id": "b2", "name": "Bo", "deleted": false, "createdAt": "2026-11-02T10:00:00.000Z"},
     "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-02T10:00:00.000Z"}],
     "items": [{"key": "2", "conversationId": 1, "createdAt": 1000, "kind": "user", "text": "Hey"}],
     "upTo": 2}}
  """)

/// The machine the library says `channelID` runs on, as `client`'s server has it.
private func channelHost(_ client: Client, _ channelID: String) async throws -> String? {
  try await client.call(ListSavedChannels()).channels.first { $0.id == channelID }?.hostMachineID
}

/// Two linked servers, each with its own stand-in runtime; the first runs `channels`.
private struct TwoMachines {
  let a: TestServer, b: TestServer
  let runtimeA: StandInChannelsRuntime, runtimeB: StandInChannelsRuntime
  let onA: Client, onB: Client

  static func start(channels: [JSONValue], files: [String: Data] = [:], runtimeB: StandInChannelsRuntime = StandInChannelsRuntime(),
                    committing: Gate? = nil, clock: TestClock = TestClock()) async throws -> TwoMachines {
    let runtimeA = StandInChannelsRuntime()
    let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
    let a = try await TestServer.start(name: "Studio", runtime: runtimeA, tailnet: tailnetA, listen: true, channels: channels,
                                       files: files, clock: clock)
    let b = try await TestServer.start(name: "Laptop", runtime: runtimeB, tailnet: tailnetB, listen: true, committing: committing,
                                       clock: clock)
    tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
    tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
    await a.server.discoverMachines()
    await b.server.discoverMachines()
    let onA = try await a.connect(), onB = try await b.connect()
    // Each knows the other machine and reaches its server.
    for (from, to) in [(a, b), (b, a)] {
      while try await from.server.library.machine(to.server.machineID) == nil { try await Task.sleep(for: .milliseconds(20)) }
      while await from.server.channels.peers.client(for: to.server.machineID) == nil { try await Task.sleep(for: .milliseconds(20)) }
    }
    // Both libraries know where every channel runs.
    for push in channels {
      let id = push["params"]?["channel"]?["id"]?.string ?? ""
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
  let everyone = try await onB.subscribe(SubscribeChannels())
  #expect(everyone.reply.status.machineID == b.server.machineID && everyone.reply.status.state == .off)
  try await onB.unsubscribe(everyone.id)
  // A conversation is opened on the channel's machine, which the app connects to itself.
  do {
    _ = try await onB.subscribe(SubscribeChannels(open: json(#"{"type": "conversation.open", "channelId": "b1"}"#)))
    Issue.record("opened a channel of another machine")
  } catch let error as ProtocolError {
    #expect(error.code == .notOwner && error.machineID == a.server.machineID)
  }
  // A call about it (as an agent there makes through the Woven MCP) goes to its machine.
  let reply = try await onB.call(ChannelsCall(request: json(#"{"type": "memory.list", "channelId": "b1"}"#)))
  #expect(reply["asked"]?["type"]?.string == "memory.list")
  #expect(machines.runtimeA.received.contains { $0["type"]?.string == "memory.list" })
  // One about no channel runs on the machine asked, which has none.
  await #expect(throws: ProtocolError.self) { _ = try await onB.call(ChannelsCall(request: json(#"{"type": "channels.list"}"#))) }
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
  _ = try await runtimeA.host("settings.write", .object(["settings": settings, "replacing": .null]))
  #expect(try await onA.call(ListSettings()).first { $0.key == channelsSettingsSetting }?.value == settings)
  while !runtimeA.received.contains(where: { $0["type"]?.string == "settings.changed" && $0["settings"] == settings }) {
    try await Task.sleep(for: .milliseconds(10))
  }
  // One made on settings another machine has changed since is not saved: the runtime gets those instead.
  let late = try await runtimeA.host("settings.write", .object(["settings": json(#"{"userName": "Max"}"#), "replacing": .null]))
  #expect(late["settings"] == settings)
  #expect(try await onA.call(ListSettings()).first { $0.key == channelsSettingsSetting }?.value == settings)
  // An earlier release's groups and order are kept once, unless the library has a layout.
  let carried = json(#"{"groups": [{"id": "g1", "name": "Work"}], "order": ["b1"], "groupOf": {"b1": "g1"}}"#)
  _ = try await runtimeA.host("layout.carry", carried)
  _ = try await runtimeA.host("layout.carry", json(#"{"groups": [], "order": [], "groupOf": {}}"#))
  let layout = try await onA.call(ListSettings()).first { $0.key == channelsLayoutSetting }?.value
  #expect(try layout?.decode(ChannelsLayout.self) == ChannelsLayout(groups: [.init(id: "g1", name: "Work")], order: ["b1"], groupOf: ["b1": "g1"]))
  // And the other machine has both.
  while try await onB.call(ListSettings()).first(where: { $0.key == channelsSettingsSetting })?.value != settings {
    try await Task.sleep(for: .milliseconds(20))
  }
}

// MARK: Moving a channel

private let visualReplyHTML = Data("<h1>Build times</h1>".utf8)

/// Moves `channelID` to `target` through `client`, and returns once it runs there.
private func move(_ client: Client, _ channelID: String, to target: TestServer) async throws {
  _ = try await client.call(MoveChannel(channelID: channelID, targetMachineID: target.server.machineID), timeout: testLimit)
}

/// Waits until every library holds `count` chats of `channelID`, each saved by `machine`.
private func chatsSettle(_ clients: [Client], _ channelID: String, count: Int, on machine: String) async throws {
  for client in clients {
    while true {
      let chats = try await client.call(ListSavedChannels()).chats.filter { $0.channelID == channelID }
      if try await channelHost(client, channelID) == machine, chats.count == count,
         chats.allSatisfy({ $0.session.machineID == machine }) { break }
      try await Task.sleep(for: .milliseconds(20))
    }
  }
}

@Test(.timeLimit(.minutes(1)))
func aThreadDeletedFromAnotherMachineLeavesEveryLibraryAndDoesNotComeBack() async throws {
  let push = json("""
    {"method": "mirror.channel", "params": {
       "channel": {"id": "b1", "name": "Ada", "deleted": false, "createdAt": "2026-11-01T10:00:00.000Z"},
       "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-01T10:00:00.000Z"},
                         {"conversationId": 7, "kind": "thread", "title": "Build changes", "parentConversationId": 1,
                          "createdAt": "2026-11-01T11:00:00.000Z"},
                         {"conversationId": 9, "kind": "thread", "title": "Review", "parentConversationId": 1,
                          "createdAt": "2026-11-01T12:00:00.000Z"}],
       "items": [{"key": "3", "conversationId": 7, "createdAt": 1000, "kind": "user", "text": "Hello"}],
       "upTo": 3}}
    """)
  let machines = try await TwoMachines.start(channels: [push])
  defer { machines.finishLater() }
  let (a, onA, onB) = (machines.a, machines.onA, machines.onB)
  try await chatsSettle([onA, onB], "b1", count: 3, on: a.server.machineID)

  func conversations() async throws -> Set<Int> {
    Set(try await onA.call(ListSavedChannels()).chats.filter { $0.channelID == "b1" }.map(\.conversationID))
  }
  _ = try await onB.call(ChannelsCall(request: .object([
    "type": .string("thread.delete"), "channelId": .string("b1"), "conversationId": .integer(7),
  ])))
  #expect(machines.runtimeA.received.contains { $0["type"]?.string == "thread.delete" })
  // The runtime's next push says so.
  guard case .object(var params)? = push["params"], case .array(var kept)? = params["conversations"] else { return }
  kept.removeAll { $0["conversationId"] == .integer(7) }
  params["conversations"] = .array(kept)
  params["deletedThreads"] = json(#"[{"conversationId": 7, "deletedAt": 2000}]"#)
  _ = try await machines.runtimeA.host("mirror.channel", .object(params))
  try await chatsSettle([onA, onB], "b1", count: 2, on: a.server.machineID)

  // A push the runtime had already begun still names it.
  _ = try await machines.runtimeA.host("mirror.channel", push["params"] ?? .null)
  #expect(try await conversations() == [1, 9])

  // One whose first push comes only after its deletion goes with the next, as does any the
  // library still holds when the runtime comes back.
  func threads(_ ids: [Int], deleted: [Int]) -> JSONValue {
    json("""
      {"channel": {"id": "b1", "name": "Ada", "deleted": false, "createdAt": "2026-11-01T10:00:00.000Z"},
       "conversations": [\(ids.map { #"{"conversationId": \#($0), "kind": "thread", "createdAt": "2026-11-01T12:00:00.000Z"}"# }.joined(separator: ", "))],
       "deletedThreads": [\(deleted.map { #"{"conversationId": \#($0), "deletedAt": 2000}"# }.joined(separator: ", "))], "items": [], "upTo": 3}
      """)
  }
  _ = try await machines.runtimeA.host("mirror.channel", threads([9, 11], deleted: [7]))
  #expect(try await conversations() == [1, 9, 11])
  _ = try await machines.runtimeA.host("mirror.channel", threads([9], deleted: [7, 11]))
  #expect(try await conversations() == [1, 9])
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
  let before = try #require(try await onA.call(ListSavedChannels()).chats.first { $0.channelID == "b1" })
  _ = try await onA.call(UpdateSession(sessionID: before.session.id, archived: true, inboxPinned: true, folderID: "f1"))

  // Where its machine had counted the channel's tables to goes with it, and
  // is taken over before the target's runtime reads them.
  let installed = Mutex<[String]>([])
  a.server.channels.usage.set(ChannelsUsageHook.Actions(read: { true }, channelPlace: { "\($0) counted to here" },
                                                installChannel: { _, _ in }))
  let store = b.folder.appendingPathComponent("channels/channels.json").path
  b.server.channels.usage.set(ChannelsUsageHook.Actions(read: { true }, channelPlace: { _ in nil }, installChannel: { prefix, place in
    // The first channel here: no store yet.
    if installed.withLock({ $0.isEmpty }) { #expect(!FileManager.default.fileExists(atPath: store)) }
    installed.withLock { $0.append(prefix + ": " + place) }
  }))
  try await move(onA, "b1", to: b)
  #expect(installed.withLock { $0 } == ["channel_b1_: channel_b1_ counted to here"])
  installed.withLock { $0.append("") }

  // Ada and her files moved and her machine switched; Bo runs where he was.
  #expect(channelFiles(b) == ["b1": Data("Ada's files".utf8)])
  #expect(channelFiles(a).isEmpty)
  #expect(try await channelHost(onA, "b1") == b.server.machineID)
  #expect(try await channelHost(onA, "b2") == a.server.machineID)
  #expect(machines.runtimeA.connected && machines.runtimeB.connected)
  #expect(StandInChannelsRuntime.pushes(a.folder.appendingPathComponent("channels")).count == 1)

  // Once both libraries have synced, Ada's chat and turns are there once, saved by her new machine.
  try await chatsSettle([onA, onB], "b1", count: 1, on: b.server.machineID)
  try await chatsSettle([onA, onB], "b2", count: 1, on: a.server.machineID)
  let expected: [ItemContent] = [.userMessage(text: "Hello", attachments: []), .assistantMessage(text: "Hi"),
                                 .visualReply(VisualReply(title: "Build times", height: 320, digest: digest, size: 20))]
  for client in [onA, onB] {
    let main = try #require(try await client.call(ListSavedChannels()).chats.first { $0.channelID == "b1" })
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
  _ = try await onA.call(ChannelsCall(request: json(#"{"type": "memory.list", "channelId": "b1"}"#)))
  #expect(machines.runtimeB.received.contains { $0["type"]?.string == "memory.list" })

  // And back: the first machine saves Ada under new sessions, though it deleted its old ones.
  try await move(onB, "b1", to: a)
  #expect(channelFiles(a) == ["b1": Data("Ada's files".utf8)])
  try await chatsSettle([onA, onB], "b1", count: 1, on: a.server.machineID)
  for client in [onA, onB] {
    let main = try #require(try await client.call(ListSavedChannels()).chats.first { $0.channelID == "b1" })
    #expect(main.session.id != before.session.id)
    #expect(try await client.call(SessionItems(sessionID: main.session.id)).count == 3)
  }
}

@Test(.timeLimit(.minutes(1)))
func aChannelKeepsTheSessionsItStartedAsItMoves() async throws {
  let machines = try await TwoMachines.start(channels: [adaPush()])
  defer { machines.finishLater() }
  let (a, b, onA, onB) = (machines.a, machines.b, machines.onA, machines.onB)
  let main = ChannelConversation(id: 1)
  func told(_ runtime: StandInChannelsRuntime, by session: String, count: Int) async throws {
    func sent() -> Int {
      runtime.received.filter { $0["type"]?.string == "message.send" && $0["from"]?["sessionId"]?.string == session }.count
    }
    for _ in 0..<400 where sent() < count { try await Task.sleep(for: .milliseconds(25)) }
    #expect(sent() == count)
  }
  // One on the machine the channel leaves and one on the machine it goes to, each waiting on a question.
  var started: [String] = []
  for machine in [a, b] {
    let reply = try await channelCall(machines.runtimeA, "b1", "start_session", [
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
    let answered = try await channelCall(machines.runtimeB, "b1", "answer_session", [
      "sessionID": .string(id), "promptID": .string("ask-1"), "text": .string("Red")], conversation: main)
    #expect(!answered.isError, Comment(rawValue: answered.textContent))
    try await told(machines.runtimeB, by: id, count: 2)
    let stopped = try await channelCall(machines.runtimeB, "b1", "stop_session", ["sessionID": .string(id)], conversation: main)
    #expect(!stopped.isError, Comment(rawValue: stopped.textContent))
  }
}

@Test(.timeLimit(.minutes(1)))
func aFailedMoveLeavesTheChannelRunningWhereItWas() async throws {
  let machines = try await TwoMachines.start(channels: [adaPush()], files: ["b1": Data("Ada's files".utf8)],
                                             runtimeB: StandInChannelsRuntime(failImport: true))
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)
  let request = json(#"{"type": "conversation.open", "channelId": "b1"}"#)
  let viewers = [try await machines.onA.subscribe(SubscribeChannels(open: request)),
                 try await machines.onA.subscribe(SubscribeChannels(open: request))]
  let other = try await machines.onA.subscribe(SubscribeChannels(open: json(#"{"type": "conversation.open", "channelId": "b2"}"#)))

  await #expect(throws: ProtocolError.self) { try await move(machines.onA, "b1", to: b) }
  #expect(try await channelHost(machines.onA, "b1") == a.server.machineID)
  // Its open chats end only once it runs here again, so the app opens them as they are now.
  for viewer in viewers { for try await _ in viewer.events {} }
  func closes() -> [JSONValue] { machines.runtimeA.received.filter { $0["type"]?.string == "conversation.close" } }
  while closes().count < 2 { try await Task.sleep(for: .milliseconds(10)) }
  let order = machines.runtimeA.received.compactMap { $0["type"]?.string }
  #expect(try #require(order.firstIndex(of: "channels.resume")) < #require(order.firstIndex(of: "conversation.close")))
  let again = try await machines.onA.subscribe(SubscribeChannels(open: request))
  // Another channel's go on.
  for (channel, viewer) in [("b1", again), ("b2", other)] {
    machines.runtimeA.push(json(#"{"type": "event", "channelId": "\#(channel)", "conversationId": 1, "event": {"kind": "delta", "text": "yes"}}"#))
    for try await event in viewer.events {
      guard case .message(let message) = event else { continue }
      #expect(message["channelId"]?.string == channel)
      break
    }
  }
  #expect(closes().allSatisfy { $0["channelId"]?.string == "b1" })
  #expect(machines.runtimeA.received.contains { $0["type"]?.string == "channels.resume" && $0["channelId"]?.string == "b1" })
  #expect(channelFiles(a) == ["b1": Data("Ada's files".utf8)])
  // The target removed what it received.
  #expect(channelFiles(b).isEmpty)
  #expect(StandInChannelsRuntime.pushes(b.folder.appendingPathComponent("channels")).isEmpty)
  #expect(!FileManager.default.fileExists(atPath: b.folder.appendingPathComponent("channels-incoming").path))
}

/// A channel deleted for good does not come back by a move, whether the target knows of the deletion before the
/// move or hears of it while the channel starts there. The machine it was on goes on as after any failed move.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aMoveBringsNoChannelBackThatWasDeletedForGood(before: Bool) async throws {
  let importing = Gate()
  let machines = try await TwoMachines.start(channels: [adaPush()], files: ["b1": Data("Ada's files".utf8)],
                                             runtimeB: StandInChannelsRuntime(importing: importing))
  defer { machines.finishLater() }
  defer { importing.open() }
  let (a, b) = (machines.a, machines.b)
  let record = { try await b.server.library.write { try $0.recordDeletedChannel("b1") } }

  if before { try await record() }
  let moving = Task { try await move(machines.onA, "b1", to: b) }
  if !before {
    try await importing.reached()
    try await record()
  }
  importing.open()
  let refused = await #expect(throws: ProtocolError.self) { try await bounded { try await moving.value } }
  #expect(refused?.message.contains("deleted for good") == true, "\(String(describing: refused))")
  #expect(machines.runtimeB.received.contains { $0["type"]?.string == "channels.import" } != before)
  #expect(try await channelHost(machines.onA, "b1") == a.server.machineID)
  #expect(machines.runtimeA.received.contains { $0["type"]?.string == "channels.resume" && $0["channelId"]?.string == "b1" })
  #expect(channelFiles(a) == ["b1": Data("Ada's files".utf8)])
  #expect(channelFiles(b).isEmpty)
  #expect(await a.server.channels.heldChannels.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func aMoveGivenBackDuringTheInstallLeavesNothingOnTheTarget() async throws {
  let importing = Gate()
  let machines = try await TwoMachines.start(channels: [adaPush()], files: ["b1": Data("Ada's files".utf8)],
                                             runtimeB: StandInChannelsRuntime(importing: importing))
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)

  defer { importing.open() }
  let moving = Task { try await move(machines.onA, "b1", to: b) }
  try await importing.reached()
  let id = try #require(await b.server.channels.incoming?.id)
  // Asked here, a deletion would stay in every library after the thread came back with the move.
  let deletion = json(#"{"type": "thread.delete", "channelId": "b1", "conversationId": 7}"#)
  await #expect(throws: ProtocolError.self) { try await b.server.channels.call(deletion, relayed: false) }
  // Nor can the channel be deleted for good here: the move given back would keep it where it was.
  let purge = json(#"{"type": "channels.purge", "channelId": "b1"}"#)
  let refused = await #expect(throws: ProtocolError.self) { try await b.server.channels.call(purge, relayed: false) }
  #expect(refused?.code == .busy)
  #expect(!machines.runtimeB.received.contains { ["thread.delete", "channels.purge"].contains($0["type"]?.string) })
  // Given back while the channel is being read in: it returns only once the
  // install has ended and everything it put in place is gone.
  let abort = Task { try await b.server.channels.abortReceived(id) }
  try await bounded {
    // Starting a task doesn't mean it has run. Keep the import paused
    // until the target has actually given up the move.
    while await b.server.channels.incoming?.id == id { try await Task.sleep(for: .milliseconds(10)) }
    importing.open()
    try await abort.value
  }
  #expect(channelFiles(b).isEmpty)
  #expect(StandInChannelsRuntime.pushes(b.folder.appendingPathComponent("channels")).isEmpty)
  #expect(!FileManager.default.fileExists(atPath: b.folder.appendingPathComponent("channels-incoming").path))

  await #expect(throws: ProtocolError.self) { try await moving.value }
  #expect(try await channelHost(machines.onA, "b1") == a.server.machineID)
  #expect(channelFiles(a) == ["b1": Data("Ada's files".utf8)])
  // Nothing B saved meanwhile stays, the sessions it carried over included.
  try await chatsSettle([machines.onA, machines.onB], "b1", count: 1, on: a.server.machineID)
  #expect(try await b.server.library.sessions(includeArchived: true)
    .filter { $0.runtime == .channels && $0.machineID == b.server.machineID }.isEmpty)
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
  let id = try #require(await b.server.channels.incoming?.id)
  await #expect(throws: ProtocolError.self) { try await b.server.channels.abortReceived(id) }
  // Its threads can be deleted here only once the channel is this machine's.
  let deletion = json(#"{"type": "thread.delete", "channelId": "b1", "conversationId": 7}"#)
  await #expect(throws: ProtocolError.self) { try await b.server.channels.call(deletion, relayed: false) }
  #expect(!machines.runtimeB.received.contains { $0["type"]?.string == "thread.delete" })
  committing.open()
  try await moving.value
  _ = try await b.server.channels.call(deletion, relayed: false)
  #expect(machines.runtimeB.received.contains { $0["type"]?.string == "thread.delete" })

  #expect(try await channelHost(machines.onB, "b1") == b.server.machineID)
  #expect(channelFiles(b) == ["b1": Data("Ada's files".utf8)])
  #expect(machines.runtimeB.connected)
  #expect(channelFiles(a).isEmpty)
  #expect(StandInChannelsRuntime.pushes(a.folder.appendingPathComponent("channels")).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func aSessionMessagesAChannelAsItself() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Build"))
  let tools = try #require(await host.server.channels.toolsForTests)

  // A session a channel sent off reports back: the channel's chat gets it as from that session.
  let result = await tools.call("message_channel", arguments: .object(["channelID": .string("b1"), "text": .string("Done.")]),
                                caller: ToolCaller(machineID: host.server.machineID, sessionID: session.id))
  #expect(!result.isError)
  let sent = try #require(runtime.received.last { $0["type"]?.string == "message.send" })
  #expect(sent["text"]?.string == "Done.")
  #expect(sent["from"] == .object(["name": .string("Build"), "sessionId": .string(session.id)]))
  #expect(sent["context"]?.string?.contains(session.id) == true && sent["outsideAgent"] == nil && sent["report"] == nil)

  // An agent that is no session here is named too, so its message never shows as the person's.
  _ = await tools.call("message_channel", arguments: .object(["channelID": .string("b1"), "text": .string("Hi.")]),
                       caller: ToolCaller(machineID: host.server.machineID))
  let outside = try #require(runtime.received.last { $0["type"]?.string == "message.send" })
  #expect(outside["text"]?.string == "Hi." && outside["from"] == nil && outside["outsideAgent"]?.string == "an agent outside Woven Matter")
}

@Test(.timeLimit(.minutes(1)))
func aSessionRepliesToTheLatestChannelThreadOrToMainWhenItWasDeleted() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let tools = try #require(await host.server.channels.toolsForTests)

  let first = ChannelConversation(id: 7, threadTitle: "Build changes")
  let started = try await channelCall(runtime, "b1", "start_session", [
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

  let latest = ChannelConversation(id: 9, threadTitle: "Review changes")
  let sent = try await channelCall(runtime, "b1", "send_to_session", [
    "sessionID": .string(sessionID), "text": .string("Please review it too."),
  ], conversation: latest)
  try #require(!sent.isError)
  #expect(try await reply() == latest.id)
  let earlierThread: JSONValue = .integer(Int64(first.id))
  #expect(try await reply(["threadID": earlierThread]) == first.id)
  #expect(try await reply(["mainChat": .bool(true)]) == 1)
  #expect(await message(["threadID": earlierThread, "mainChat": .bool(true)]).isError)
  let items = try await client.call(SessionItems(sessionID: sessionID))
  #expect(items.compactMap { $0.author?.channelConversation } == [first, latest])

  // Reopen the session host and recover its last reply destination from the saved author.
  await host.server.sessions.close(sessionID)
  #expect(try await reply() == latest.id)

  _ = try await client.call(ChannelsCall(request: .object([
    "type": .string("thread.delete"), "channelId": .string("b1"), "conversationId": .integer(Int64(latest.id)),
  ])))
  #expect(try await reply() == 1)
}

// MARK: Woven tools for channels

/// The names of the Woven tools a channel is offered, or nil when it may use none.
private func offered(_ runtime: StandInChannelsRuntime, _ channelID: String) async throws -> Set<String>? {
  let reply = try await runtime.host("tools.list", .object(["channelId": .string(channelID)]))
  guard reply["allowed"]?.bool == true else { return nil }
  return Set((reply["tools"]?.array ?? []).compactMap { $0["name"]?.string })
}

/// A channel's call, as the runtime makes it.
private func channelCall(_ runtime: StandInChannelsRuntime, _ channelID: String, _ name: String,
                     _ arguments: [String: JSONValue] = [:],
                         conversation: ChannelConversation? = ChannelConversation(id: 1)) async throws -> ToolResult {
  var params: [String: JSONValue] = ["channelId": .string(channelID), "name": .string(name), "arguments": .object(arguments)]
  if let conversation { params["conversation"] = try JSONValue(encoding: conversation) }
  return try await runtime.host("tools.call", .object(params)).decode(ToolResult.self)
}

@Test(.timeLimit(.minutes(1)))
func aChannelIsOfferedTheStandardGroupsWithoutComputerUse() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  try await host.startChannels(try await host.connect(), runtime)

  let names = try #require(try await offered(runtime, "b1"))
  // A tool in no group is always offered; tools not meant for channels never are.
  #expect(names.isSuperset(of: ["list_places", "render_html", "browser", "start_session", "list_artifacts", "set_timer",
                                "create_scheduled_task"]))
  #expect(!names.contains("computer"))
  let refused = try await channelCall(runtime, "b1", "computer")
  #expect(refused.isError)
  #expect(refused.textContent == "Computer Use is disabled for this channel.")

  // The groups the host's one read found decide the call; it does not read them again.
  let tools = try #require(await host.server.channels.toolsForTests)
  let channel = ToolCaller(machineID: host.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 1))
  let given = await tools.call("computer", arguments: .object([:]), caller: channel, channelGroups: [.computer])
  #expect(given.textContent != "Computer Use is disabled for this channel.")
  let none = await tools.call("list_artifacts", arguments: .object([:]), caller: channel, channelGroups: [])
  #expect(none.textContent == "Notes is disabled for this channel.")

  // A call that names no chat is no one's: never taken for the main chat.
  let nameless = try await channelCall(runtime, "b1", "list_places", conversation: nil)
  #expect(nameless.isError && nameless.textContent.contains("must name the chat"))
  // Nor may a deleted thread's, whatever the tool.
  let thread = ChannelConversation(id: 7, threadTitle: "Old")
  #expect(try await !channelCall(runtime, "b1", "list_places", conversation: thread).isError)
  _ = try await runtime.host("mirror.channel", json("""
    {"channel": {"id": "b1", "name": "Ada", "deleted": false, "createdAt": "2026-11-01T10:00:00.000Z"}, "conversations": [],
     "deletedThreads": [{"conversationId": 7, "deletedAt": 2000}], "items": [], "upTo": 1}
    """))
  for tool in ["list_places", "send_file", "start_session"] {
    #expect(try await channelCall(runtime, "b1", tool, conversation: thread).textContent.contains("This thread was deleted"))
  }
}

// MARK: Schedules, timers and wake-ups

/// Ada with a thread, conversation 7.
private func adaWithThread(trashed: Bool = false) -> JSONValue {
  json("""
    {"method": "mirror.channel", "params": {
       "channel": {"id": "b1", "name": "Ada", "deleted": \(trashed), "createdAt": "2026-11-01T10:00:00.000Z"},
       "conversations": [{"conversationId": 1, "kind": "main", "createdAt": "2026-11-01T10:00:00.000Z"},
                         {"conversationId": 7, "kind": "thread", "title": "Build", "parentConversationId": 1, "createdAt": "2026-11-01T11:00:00.000Z"}],
       "items": [{"key": "3", "conversationId": 1, "createdAt": 1000, "kind": "user", "text": "Hello"}], "upTo": 4}}
    """)
}

/// Sets a timer from Ada's thread, or her main chat, as her agent does; returns its id.
private func setTimer(_ runtime: StandInChannelsRuntime, afterSeconds: Int64, repeatMinutes: Int64? = nil, inThread: Bool = true) async throws -> String {
  var arguments: [String: JSONValue] = ["afterSeconds": .integer(afterSeconds), "instruction": .string("Check the build."),
                                        "title": .string("Build check")]
  if let repeatMinutes { arguments["repeatMinutes"] = .integer(repeatMinutes) }
  let set = try await channelCall(runtime, "b1", "set_timer", arguments,
                                  conversation: inThread ? ChannelConversation(id: 7, threadTitle: "Build") : ChannelConversation(id: 1))
  return try #require(set.structuredContent?["scheduleID"]?.string, Comment(rawValue: set.textContent))
}

/// Has `host`'s scheduler look again, as any change does, until `condition` holds.
private func scheduler(_ host: TestServer, line: Int = #line, until condition: () async throws -> Bool) async throws {
  for turn in 0..<400 {
    if try await condition() { return }
    if turn % 10 == 0 { _ = try await host.server.library.setSetting("test.poke", to: .integer(Int64(turn))) }
    try await Task.sleep(for: .milliseconds(20))
  }
  throw ProtocolError(.failed, "Timed out waiting for the scheduler at line \(line).")
}

/// Has it look several times, for what must not happen.
private func schedulerLooks(_ host: TestServer) async throws {
  for turn in 0..<5 {
    _ = try await host.server.library.setSetting("test.look", to: .integer(Int64(turn)))
    try await Task.sleep(for: .milliseconds(60))
  }
}

@Test(.timeLimit(.minutes(1)))
func aChannelsTimerFiresOnceInItsChatThroughABusyTurnALostReplyAndARestart() async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let first = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  while try await first.server.library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  func attempts() -> Int { runtime.received.filter { $0["from"]?["source"]?.string == "timer" }.count }

  runtime.set(busy: true)
  let id = try await setTimer(runtime, afterSeconds: 60)
  #expect(try await first.server.library.schedule(id)?.draft.sessionID?.hasSuffix(":b1:7") == true)
  try await schedulerLooks(first)
  #expect(attempts() == 0)
  clock.advance(61)
  try await scheduler(first) { attempts() == 1 }
  // The chat is in a turn: nothing was sent, and it is not asked again at once.
  try await schedulerLooks(first)
  #expect(attempts() == 1 && runtime.timerMessages.isEmpty)

  // The runtime takes it, but the server never hears so, and stops.
  runtime.set(losesReplies: true)
  clock.advance(11)
  try await scheduler(first) { runtime.timerMessages.count == 1 }
  try await scheduler(first) { try await first.server.library.schedule(id)?.state?.lastError?.isEmpty == false }
  await first.server.stop()
  runtime.set()

  let second = try await TestServer.start(name: "Studio", runtime: runtime, folder: first.folder, clock: clock)
  defer { second.finishLater() }
  // Due before the runtime is up again, it goes once that is, and does not wait as after a failure, 10 seconds.
  while !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  let connected = ContinuousClock.now
  try await scheduler(second) { try await second.server.library.schedule(id) == nil }
  #expect(ContinuousClock.now - connected < .seconds(7))
  #expect(attempts() == 3)
  let sent = try #require(runtime.timerMessages.first)
  #expect(runtime.timerMessages.count == 1)
  #expect(sent["conversationId"]?.int == 7 && sent["text"]?.string == "Check the build.")
  #expect(sent["from"] == json(#"{"name": "Build check", "source": "timer"}"#))
}

@Test(.timeLimit(.minutes(1)))
func aChannelsTimerWaitsWhileTimersAreOffOrItIsInTheTrashAndGoesWithItsChat() async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  defer { host.finishLater() }
  let library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  let id = try await setTimer(runtime, afterSeconds: 60, repeatMinutes: 60)

  // One longer than the runtime takes is refused, as it could never fire.
  let long = try await channelCall(runtime, "b1", "set_wake_up", ["at": .string("2030-01-01T00:00:00Z"),
                                                                  "message": .string(String(repeating: "a", count: 100_001))])
  #expect(long.isError && long.textContent.contains("too long"))
  // Nor can the person make one that long.
  let client = try await host.connect()
  var draft = try #require(try await library.schedule(id)?.draft)
  draft.prompt = String(repeating: "a", count: 100_001)
  let tooLong = SaveSchedule(id: id, draft: draft)
  await #expect(throws: ProtocolError.self) { _ = try await client.call(tooLong) }
  #expect(try await library.schedule(id)?.draft.prompt == "Check the build.")
  // A task a channel makes before it is first saved here waits to name it.
  async let made = channelCall(runtime, "b2", "create_scheduled_task", [
    "title": .string("Report"), "prompt": .string("Write it."), "startsAt": .string("2030-01-01T00:00:00Z"),
    "runtime": .string(StandInRuntime.kind.rawValue)])
  try await Task.sleep(for: .milliseconds(100))
  _ = try await runtime.host("mirror.channel", boPush["params"]!)
  let task = try #require(try await made.structuredContent?["scheduleID"]?.string)
  #expect(try await library.schedule(task)?.createdBy?.hasSuffix(":b2:1") == true)

  // Each switch offers its own tools; listing and deleting serve both.
  let timers: Set<String> = ["set_timer", "set_wake_up"], tasks: Set<String> = ["create_scheduled_task", "change_scheduled_task"]
  let both: Set<String> = ["list_schedules", "delete_schedule"]
  func offers(_ groups: String) async throws -> Set<String> {
    _ = try await library.setSetting(channelsWovenToolsSetting, to: json(#"{"channelGroups": {"b1": \#(groups)}}"#))
    return try #require(try await offered(runtime, "b1")).intersection(timers.union(tasks).union(both))
  }
  #expect(try await offers(#"["timers"]"#) == timers.union(both))
  #expect(try await offers("[]") == [])
  #expect(try await offers(#"["scheduledTasks"]"#) == tasks.union(both))

  clock.advance(61)
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.isEmpty)
  // Turned back on, it fires once for what it missed, and carries on.
  clock.advance(3 * 3600)
  _ = try await library.setSetting(channelsWovenToolsSetting, to: .null)
  try await scheduler(host) { runtime.timerMessages.count == 1 }
  try await scheduler(host) { try await library.schedule(id)?.state?.nextFireAt.map { $0 > clock.now } == true }

  // In the Trash it waits again, as the runtime has it: the library can be behind, either way.
  runtime.set(trashed: true, "b1")
  clock.advance(3601)
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 1)
  _ = try await runtime.host("mirror.channel", adaWithThread(trashed: true)["params"]!)
  runtime.set(trashed: false, "b1")
  try await scheduler(host) { runtime.timerMessages.count == 2 }
  #expect(try await library.savedChannels().channels.first { $0.id == "b1" }?.trashed == true)

  // The runtime does not always say that a channel is back.
  runtime.set(trashed: true, "b1")
  clock.advance(3601)
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 2)
  runtime.set(trashed: false, "b1", announced: false)
  clock.advance(61)
  try await scheduler(host) { runtime.timerMessages.count == 3 }

  // A deleted thread takes its timers and wake-ups with it, due or not, and none goes to another chat; the main
  // chat's stay until the channel is purged. A task is its project's: it stays, whoever made it.
  let main = try await setTimer(runtime, afterSeconds: 864_000, inThread: false)
  let thread = ChannelConversation(id: 7, threadTitle: "Build")
  let wakeUp = try #require(try await channelCall(runtime, "b1", "set_wake_up", [
    "at": .string("2030-01-01T00:00:00Z"), "message": .string("Look.")], conversation: thread).structuredContent?["scheduleID"]?.string)
  let itsTask = try #require(try await channelCall(runtime, "b1", "create_scheduled_task", [
    "title": .string("Report"), "prompt": .string("Write it."), "startsAt": .string("2030-01-01T00:00:00Z"),
    "runtime": .string(StandInRuntime.kind.rawValue)], conversation: thread).structuredContent?["scheduleID"]?.string)
  runtime.set(busy: true)
  clock.advance(3601)
  try await schedulerLooks(host)
  guard case .object(var push)? = adaWithThread()["params"] else { return }
  push["deletedThreads"] = json(#"[{"conversationId": 7, "deletedAt": 2000}]"#)
  _ = try await runtime.host("mirror.channel", .object(push))
  runtime.set()
  for gone in [id, wakeUp] { try await scheduler(host) { try await library.schedule(gone) == nil } }
  clock.advance(61)
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 3)
  #expect(try await library.schedule(main) != nil)
  #expect(try await library.schedule(itsTask)?.draft.enabled == true)
  _ = try await runtime.host("mirror.purge", .object(["channelId": .string("b1")]))
  try await scheduler(host) { try await library.schedule(main) == nil }
}

@Test(.timeLimit(.minutes(1)))
func aChannelsTimersMoveWithItAndDoNotRepeatWhatFired() async throws {
  let clock = TestClock()
  let machines = try await TwoMachines.start(channels: [adaWithThread()], clock: clock)
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)
  try await chatsSettle([machines.onA], "b1", count: 2, on: a.server.machineID)
  let id = try await setTimer(machines.runtimeA, afterSeconds: 60, repeatMinutes: 60)
  clock.advance(61)
  try await scheduler(a) { machines.runtimeA.timerMessages.count == 1 }
  try await scheduler(a) { try await a.server.library.schedule(id)?.state?.nextFireAt.map { $0 > clock.now } == true }

  // The old machine's scheduler does nothing more: the new one takes the timers over itself, one of them overdue.
  await a.server.scheduler.stop()
  let overdue = try await setTimer(machines.runtimeA, afterSeconds: 1, inThread: false)
  try await move(machines.onA, "b1", to: b)
  for timer in [id, overdue] { #expect(try await b.server.library.schedule(timer).map { $0.machineID == b.server.machineID } ?? true) }
  try await scheduler(b) { machines.runtimeB.timerMessages.count == 1 }
  #expect(machines.runtimeB.timerMessages.first?["conversationId"]?.int == 1)
  try await scheduler(b) {
    let entry = try await b.server.library.schedule(id)
    let chat = try await b.server.library.channelChatSession(channelID: "b1", conversationID: 7)
    return entry?.machineID == b.server.machineID && entry?.draft.sessionID == chat
      && entry?.state?.nextFireAt.map { $0 > clock.now } == true
  }
  try await schedulerLooks(b)
  #expect(machines.runtimeB.timerMessages.count == 1)
  clock.advance(3601)
  try await scheduler(b) { machines.runtimeB.timerMessages.count == 2 }
  #expect(machines.runtimeA.timerMessages.count == 1)
  #expect(machines.runtimeB.timerMessages.last?["conversationId"]?.int == 7)

  // The machine it left lists it where it now is, and can still change and delete it.
  let chat = try await b.server.library.channelChatSession(channelID: "b1", conversationID: 7)
  try await scheduler(a) {
    let entry = try await a.server.library.schedule(id)
    return entry?.machineID == b.server.machineID && entry?.draft.sessionID == chat
  }
  var draft = try #require(try await a.server.library.schedule(id)?.draft)
  draft.prompt = "Check it twice."
  _ = try await machines.onA.call(SaveSchedule(id: id, draft: draft))
  try await scheduler(b) { try await b.server.library.schedule(id)?.draft.prompt == "Check it twice." }
  _ = try await machines.onA.call(DeleteSchedule(id: id))
  try await scheduler(b) { try await b.server.library.schedule(id) == nil }
}

@Test(.timeLimit(.minutes(1)))
func aChannelsTimersMoveAsTheyAreThereWhenNoneOfTheirRowsArriveBySync() async throws {
  let clock = TestClock()
  let machines = try await TwoMachines.start(channels: [adaWithThread()], clock: clock)
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)
  try await chatsSettle([machines.onA, machines.onB], "b1", count: 2, on: a.server.machineID)
  // The new machine knows two of them, as they were before one was deleted and one turned off.
  let deleted = try await setTimer(machines.runtimeA, afterSeconds: 3600)
  let off = try await setTimer(machines.runtimeA, afterSeconds: 3600)
  for id in [deleted, off] {
    while try await b.server.library.schedule(id) == nil { try await Task.sleep(for: .milliseconds(10)) }
  }
  // From here it takes nothing more from the old machine's library: it believes it has it all.
  try await b.server.library.apply(SyncPage(rows: [], next: 1 << 40, more: false), from: a.server.machineID)
  try await a.server.library.deleteSchedule(deleted)
  var draft = try #require(try await a.server.library.schedule(off)?.draft)
  draft.enabled = false
  try await a.server.library.saveSchedule(id: off, draft)
  let new = try await setTimer(machines.runtimeA, afterSeconds: 3600, inThread: false)

  try await move(machines.onA, "b1", to: b)
  #expect(try await b.server.library.schedule(new)?.machineID == b.server.machineID)
  #expect(try await b.server.library.schedule(off)?.draft.enabled == false)
  // It hears of the deletion from the move itself.
  #expect(try await b.server.library.schedule(deleted) == nil)
  clock.advance(3601)
  try await scheduler(b) { try await b.server.library.schedule(new) == nil }
  try await schedulerLooks(b)
  #expect(machines.runtimeB.timerMessages.map { $0["conversationId"]?.int } == [1])
  #expect(machines.runtimeA.timerMessages.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func everyTimerTheNewMachineHoldsFiresThereWithTheOldOneOfflineHoweverManyTheSwitchCarried() async throws {
  let clock = TestClock()
  let machines = try await TwoMachines.start(channels: [adaWithThread()], clock: clock)
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)
  try await chatsSettle([machines.onA], "b1", count: 2, on: a.server.machineID)
  let chat = try #require(try await a.server.library.channelChatSession(channelID: "b1", conversationID: 7))
  let prompt = String(repeating: "a", count: 100_000)
  for number in 0..<45 {
    try await a.server.library.saveSchedule(id: nil, ScheduleDraft(
      machineID: a.server.machineID, kind: .timer, title: "\(number)", prompt: prompt, sessionID: chat,
      startsAt: Date().addingTimeInterval(3600), timeZone: "UTC"))
  }
  try await scheduler(b) { try await b.server.library.schedules().count == 45 }
  // The switch carries what fits in one piece of a move, well below the largest message a server takes.
  let sent = await a.server.channels.commit("m1", "b1")
  #expect((1..<45).contains(sent.timers?.rows.count ?? 0))
  #expect(try Wire.encoder.encode(sent).count < ChannelsHost.pieceSize + 4096)
  try await move(machines.onA, "b1", to: b)
  await a.server.stop()
  clock.advance(3601)
  try await scheduler(b) { machines.runtimeB.timerMessages.count == 45 }
  try await scheduler(b) { try await b.server.library.schedules().isEmpty }
  #expect(machines.runtimeB.timerMessages.count == 45 && machines.runtimeA.timerMessages.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func aChannelsRuntimeAloneSaysWhetherItsTimersMayFireWhateverBecomesOfOtherRequests() async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  defer { host.finishLater() }
  let client = try await host.connect(), library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  func attempts() -> Int { runtime.received.filter { $0["from"]?["source"]?.string == "timer" }.count }
  func delete() -> Task<Void, Never> {
    Task {
      _ = try? await client.call(ChannelsCall(request: .object(["type": .string("channels.delete"), "channelId": .string("b1")])))
    }
  }
  func deletes(_ count: Int) async throws {
    while runtime.received.filter({ $0["type"]?.string == "channels.delete" }).count < count { try await Task.sleep(for: .milliseconds(10)) }
  }
  let id = try await setTimer(runtime, afterSeconds: 60, repeatMinutes: 60)

  // A request to delete it that is never answered, and did nothing, holds nothing back.
  runtime.set(deletes: [.hangs])
  let hung = delete()
  try await deletes(1)
  clock.advance(61)
  try await scheduler(host) { runtime.timerMessages.count == 1 }

  // Of two at once the first fails; the second has moved it to the Trash, and is never answered either.
  runtime.set(deletes: [.fails, .movesAndHangs])
  await delete().value
  let moved = delete()
  try await deletes(3)
  clock.advance(3601)
  try await scheduler(host) { attempts() == 2 }
  // Refused, it is no failure, and is not asked again at every look, but once a change is announced or a minute on.
  try await schedulerLooks(host)
  #expect(attempts() == 2)
  #expect(try await library.schedule(id)?.state?.lastError == nil)
  runtime.announce()
  try await scheduler(host) { attempts() == 3 }
  // The minute counts from its answer, which can still be on its way for the first steps.
  var waited = 0
  while attempts() < 4, waited < 90 {
    clock.advance(10)
    waited += 10
    try await schedulerLooks(host)
  }
  #expect(attempts() == 4 && (60...80).contains(waited))
  #expect(runtime.timerMessages.count == 1)

  // Restored, it fires once, while changes keep being announced.
  let changing = Task {
    while !Task.isCancelled {
      runtime.announce()
      try? await Task.sleep(for: .milliseconds(20))
    }
  }
  runtime.set(trashed: false, "b1")
  try await scheduler(host) { runtime.timerMessages.count == 2 }
  try await schedulerLooks(host)
  changing.cancel()
  #expect(runtime.timerMessages.count == 2)
  hung.cancel()
  moved.cancel()
}

@Test(.timeLimit(.minutes(1)))
func aCopyThatAMoveGivenBackCouldNotRemoveStaysStoppedAndFiresNothingUntilItIsRemoved() async throws {
  let clock = TestClock(), importing = Gate(), runtimeB = StandInChannelsRuntime(importing: importing)
  let machines = try await TwoMachines.start(channels: [adaWithThread(), boPush], runtimeB: runtimeB, clock: clock)
  defer { machines.finishLater() }
  defer { importing.open() }
  let (a, b, runtimeA) = (machines.a, machines.b, machines.runtimeA)
  try await chatsSettle([machines.onA, machines.onB], "b1", count: 2, on: a.server.machineID)
  let id = try await setTimer(runtimeA, afterSeconds: 60, repeatMinutes: 60)
  while try await b.server.library.schedule(id) == nil { try await Task.sleep(for: .milliseconds(10)) }
  // The new machine's library does not know the channel yet.
  try await b.server.library.write { try $0.db.run("DELETE FROM channels WHERE id = 'b1'", []) }
  let marker = b.folder.appendingPathComponent("channels-runtime/move-in.json").path
  let copy = b.folder.appendingPathComponent("channels")

  runtimeB.set(failsRemovals: true)
  let moving = Task { try await move(machines.onA, "b1", to: b) }
  try await importing.reached()
  let move1 = try #require(await b.server.channels.incoming?.id)
  let abort = Task { try await b.server.channels.abortReceived(move1) }
  while await b.server.channels.incoming != nil { try await Task.sleep(for: .milliseconds(10)) }
  importing.open()
  try await abort.value
  await #expect(throws: ProtocolError.self) { try await moving.value }
  #expect(StandInChannelsRuntime.pushes(copy).count == 1)

  // What the copy still says is not saved, and it fires nothing, now or when its runtime has started again.
  func bHasNoChats() async throws -> Bool {
    try await b.server.library.sessions(includeArchived: true).allSatisfy { $0.runtime != .channels || $0.machineID != b.server.machineID }
  }
  _ = try await runtimeB.host("mirror.channel", adaWithThread()["params"]!)
  #expect(try await bHasNoChats())
  clock.advance(61)
  try await schedulerLooks(b)
  try await scheduler(a) { runtimeA.timerMessages.count == 1 }
  await runtimeB.stopProcess()
  while runtimeB.launches < 2 || !runtimeB.connected { try await Task.sleep(for: .milliseconds(10)) }
  #expect(runtimeB.config["suspended"] == .array([.string("b1")]))
  _ = try await runtimeB.host("mirror.channel", adaWithThread()["params"]!)
  clock.advance(3601)
  try await schedulerLooks(b)
  try await scheduler(a) { runtimeA.timerMessages.count == 2 }
  #expect(try await bHasNoChats())
  #expect(try await channelHost(machines.onA, "b1") == a.server.machineID)
  #expect(runtimeB.received.allSatisfy { $0["from"]?["source"] == nil })

  // No other channel moves there meanwhile, which would forget it.
  func linked() async throws {
    while await a.server.channels.peers.client(for: b.server.machineID) == nil { try await Task.sleep(for: .milliseconds(20)) }
  }
  try await linked()
  let refused = await #expect(throws: ProtocolError.self) { try await move(machines.onA, "b2", to: b) }
  #expect(refused?.code == .busy)
  #expect(try await channelHost(machines.onA, "b2") == a.server.machineID)
  #expect(FileManager.default.fileExists(atPath: marker))

  // Nor is it taken for the channel by an old record that names this machine, in every library.
  try await b.server.library.write {
    _ = try $0.put("channels", id: "b1", ["name": .text("Ada"), "machine_id": .text(b.server.machineID)])
  }
  while try await channelHost(machines.onA, "b1") != b.server.machineID { try await Task.sleep(for: .milliseconds(20)) }
  await runtimeB.stopProcess()
  while runtimeB.launches < 3 || !runtimeB.connected { try await Task.sleep(for: .milliseconds(10)) }
  #expect(runtimeB.config["suspended"] == .array([.string("b1")]))
  clock.advance(3601)
  try await schedulerLooks(b)
  try await scheduler(a) { runtimeA.timerMessages.count == 3 }
  #expect(runtimeB.received.allSatisfy { $0["from"]?["source"] == nil && $0["type"]?.string != "channels.resume" })
  #expect(FileManager.default.fileExists(atPath: marker))

  // It is removed as soon as it can be, and the channel can move there.
  runtimeB.set(failsRemovals: false)
  await runtimeB.stopProcess()
  while FileManager.default.fileExists(atPath: marker) { try await Task.sleep(for: .milliseconds(10)) }
  #expect(StandInChannelsRuntime.pushes(copy).isEmpty)
  // The channel reaches the new machine's library by now.
  try await a.server.library.write { _ = try $0.put("channels", id: "b1", ["machine_id": .text(a.server.machineID)]) }
  while try await channelHost(machines.onB, "b1") != a.server.machineID { try await Task.sleep(for: .milliseconds(20)) }
  try await linked()
  try await move(machines.onA, "b1", to: b)
  clock.advance(3601)
  try await scheduler(b) { runtimeB.timerMessages.count == 1 }
  try await schedulerLooks(a)
  #expect(runtimeA.timerMessages.count == 3)
}

/// Blocks or lets through what a server saves beside its channels runtime.
private func set(writable: Bool, _ folder: URL) throws {
  try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: folder.path)
}

private func incomingStep(_ folder: URL) throws -> String? {
  try Wire.decoder.decode(JSONValue.self, from: Data(contentsOf: folder.appendingPathComponent("move-in.json")))["step"]?.string
}

// Root writes whatever the permissions say.
@Test(.timeLimit(.minutes(1)), .enabled(if: getuid() != 0))
func aMoveIsGivenBackOnlyOnceThatIsSavedAndTheChannelThenRunsWhereItWas() async throws {
  let clock = TestClock(), importing = Gate(), runtimeB = StandInChannelsRuntime(failImport: true, importing: importing)
  let machines = try await TwoMachines.start(channels: [adaWithThread()], runtimeB: runtimeB, clock: clock)
  defer { machines.finishLater() }
  defer { importing.open() }
  let (a, b, runtimeA) = (machines.a, machines.b, machines.runtimeA)
  let own = b.folder.appendingPathComponent("channels-runtime")
  defer { try? set(writable: true, own) }
  try await chatsSettle([machines.onA, machines.onB], "b1", count: 2, on: a.server.machineID)
  _ = try await setTimer(runtimeA, afterSeconds: 60, repeatMinutes: 60)
  func removals() -> Int { runtimeB.received.filter { $0["type"]?.string == "channels.remove" }.count }

  runtimeB.set(failsRemovals: true)
  let moving = Task { try await move(machines.onA, "b1", to: b) }
  try await importing.reached()
  let id = try #require(await b.server.channels.incoming?.id)
  try set(writable: false, own)
  importing.open()
  // The old machine is told the start failed, and asks for the channel to be given back.
  while await a.server.channels.moving?.message == nil { try await Task.sleep(for: .milliseconds(10)) }
  let failure = await #expect(throws: ProtocolError.self) { try await b.server.channels.abortReceived(id) }
  #expect(failure?.code == .failed)
  #expect(await b.server.channels.incoming?.id == id)
  #expect(try await b.server.channels.receivedState(id) == .pending)
  #expect(try removals() == 0 && incomingStep(own) == "installed")
  #expect(!runtimeA.received.contains { $0["type"]?.string == "channels.resume" })

  // It asks again until that is saved; then the channel runs there, though the copy cannot be removed.
  try set(writable: true, own)
  await #expect(throws: ProtocolError.self) { try await moving.value }
  #expect(runtimeA.received.contains { $0["type"]?.string == "channels.resume" })
  #expect(try removals() == 1 && incomingStep(own) == "gaveBack")
  try await b.server.library.write { _ = try $0.put("channels", id: "b1", ["machine_id": .text(b.server.machineID)]) }
  await runtimeB.stopProcess()
  while removals() < 2 { try await Task.sleep(for: .milliseconds(10)) }
  clock.advance(61)
  try await schedulerLooks(b)
  try await scheduler(a) { runtimeA.timerMessages.count == 1 }
  #expect(await b.server.channels.heldChannels == ["b1"])
  #expect(runtimeB.received.allSatisfy { $0["from"]?["source"] == nil && $0["type"]?.string != "channels.resume" })
}

/// `restarted`: the new machine's server, after the cleanup failed, with the old machine asking whether its commit was taken.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aMoveSavedAsGivenBackSaysSoWhileItsCleanupHangsAndTheOldMachineWaits(restarted: Bool) async throws {
  let clock = TestClock(), importing = Gate(), runtimeB = StandInChannelsRuntime(importing: importing)
  let machines = try await TwoMachines.start(channels: [adaWithThread()], runtimeB: runtimeB, clock: clock)
  defer { machines.finishLater() }
  defer { runtimeB.set(hangsRemovals: false); importing.open() }
  let (a, b, runtimeA) = (machines.a, machines.b, machines.runtimeA)
  let own = b.folder.appendingPathComponent("channels-runtime")
  try await chatsSettle([machines.onA, machines.onB], "b1", count: 2, on: a.server.machineID)
  _ = try await setTimer(runtimeA, afterSeconds: 60, repeatMinutes: 60)
  func resumed() -> Bool { runtimeA.received.contains { $0["type"]?.string == "channels.resume" } }
  func removals() -> Int { runtimeB.received.filter { $0["type"]?.string == "channels.remove" }.count }
  runtimeB.set(hangsRemovals: true)

  var id = "m1"
  if restarted {
    try await b.startChannels(machines.onB, runtimeB)
    func marker(_ machine: String, _ step: String) -> Data {
      Data(#"{"id": "m1", "channelID": "b1", "machineID": "\#(machine)", "step": "\#(step)"}"#.utf8)
    }
    try marker(a.server.machineID, "gaveBack").write(to: own.appendingPathComponent("move-in.json"))
    await b.server.channels.recoverMove()
    while removals() < 1 { try await Task.sleep(for: .milliseconds(10)) }
    try marker(b.server.machineID, "committing").write(to: a.folder.appendingPathComponent("channels-runtime/move-out.json"))
    await a.server.channels.recoverMove()
  } else {
    let moving = Task { try await move(machines.onA, "b1", to: b) }
    defer { moving.cancel() }
    try await importing.reached()
    id = try #require(await b.server.channels.incoming?.id)
    let given = id
    Task { try await b.server.channels.abortReceived(given) }
    while await b.server.channels.incoming != nil { try await Task.sleep(for: .milliseconds(10)) }
    importing.open()
    while removals() < 1 { try await Task.sleep(for: .milliseconds(10)) }
  }
  #expect(await b.server.channels.ending != nil)
  #expect(try await b.server.channels.receivedState(id) == ReceivedChannelsOutcome.none)
  // The old machine does not go on asking about its commit, and starts nothing before the copy is gone.
  try await Task.sleep(for: .seconds(1))
  #expect(await a.server.channels.moving?.message == nil)
  #expect(!resumed())
  #expect(try incomingStep(own) == "gaveBack")
  runtimeB.set(hangsRemovals: false)
  while !resumed() { try await Task.sleep(for: .milliseconds(10)) }
  #expect(!FileManager.default.fileExists(atPath: own.appendingPathComponent("move-in.json").path))
  clock.advance(61)
  try await scheduler(a) { runtimeA.timerMessages.count == 1 }
  #expect(runtimeB.received.allSatisfy { $0["from"]?["source"] == nil })
}

@Test(.timeLimit(.minutes(1)))
func aCopyLeftByARestartStaysGivenBackWhateverMachineTheLibraryNamesLater() async throws {
  let runtime = StandInChannelsRuntime()
  runtime.set(failsRemovals: true)
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-channels-\(UUID().uuidString)", isDirectory: true)
  let own = folder.appendingPathComponent("channels-runtime", isDirectory: true)
  try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
  // The server stopped after it had read the channel in.
  func readIn() throws {
    try Data(#"{"id": "m1", "channelID": "b1", "machineID": "other", "step": "installed"}"#.utf8)
      .write(to: own.appendingPathComponent("move-in.json"))
  }
  try readIn()
  let host = try await TestServer.start(name: "Laptop", runtime: runtime, channels: [adaWithThread()], folder: folder)
  defer { host.finishLater() }
  func removals() -> Int { runtime.received.filter { $0["type"]?.string == "channels.remove" }.count }
  func removals(_ count: Int) async throws {
    while removals() < count { try await Task.sleep(for: .milliseconds(10)) }
    while await host.server.channels.ending != nil { try await Task.sleep(for: .milliseconds(10)) }
  }
  try await removals(1)
  #expect(try incomingStep(own) == "gaveBack")
  // While it cannot save that, it removes nothing.
  if getuid() != 0 {
    try readIn()
    try set(writable: false, own)
    await host.server.channels.endLeftIncoming()
    try await removals(1)
    #expect(try removals() == 1 && incomingStep(own) == "installed")
    try set(writable: true, own)
  }
  await host.server.channels.endLeftIncoming()
  try await removals(2)
  #expect(try incomingStep(own) == "gaveBack")
  try await host.server.library.write {
    _ = try $0.put("channels", id: "b1", ["name": .text("Ada"), "machine_id": .text(host.server.machineID)])
  }
  await runtime.stopProcess()
  try await removals(3)
  #expect(runtime.config["suspended"] == .array([.string("b1")]))
  #expect(!runtime.received.contains { $0["type"]?.string == "channels.resume" })
  #expect(await host.server.channels.heldChannels == ["b1"])
}

@Test(.timeLimit(.minutes(1)))
func aMachineAsksItsRuntimeNothingForAChannelItHasNoChatsOf() async throws {
  let clock = TestClock()
  let machines = try await TwoMachines.start(channels: [adaWithThread()], clock: clock)
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)
  try await chatsSettle([machines.onA, machines.onB], "b1", count: 2, on: a.server.machineID)
  // An old copy, as a move given back can leave it in a runtime that did not remove it.
  let left = b.folder.appendingPathComponent("channels", isDirectory: true)
  try await b.startChannels(machines.onB, machines.runtimeB)
  try StandInChannelsRuntime.save([adaWithThread()], left)
  let id = try await setTimer(machines.runtimeA, afterSeconds: 60)
  while try await b.server.library.schedule(id) == nil { try await Task.sleep(for: .milliseconds(10)) }
  clock.advance(61)
  try await schedulerLooks(b)
  try await scheduler(a) { machines.runtimeA.timerMessages.count == 1 }
  try await schedulerLooks(b)
  #expect(machines.runtimeB.received.allSatisfy { $0["from"]?["source"] == nil })
}

@Test(.timeLimit(.minutes(1)))
func aChannelsTimerFiresOnlyWhereItsRuntimeRunsWhateverMachineTheLibraryNames() async throws {
  let clock = TestClock(), committing = Gate()
  let machines = try await TwoMachines.start(channels: [adaWithThread()], committing: committing, clock: clock)
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)
  try await chatsSettle([machines.onA], "b1", count: 2, on: a.server.machineID)
  let id = try await setTimer(machines.runtimeA, afterSeconds: 60, repeatMinutes: 60)
  async let moved: Void = move(machines.onA, "b1", to: b)
  try await committing.reached()
  // Stopped on the one and not yet taken by the other, it fires on neither.
  clock.advance(61)
  try await schedulerLooks(a)
  try await schedulerLooks(b)
  #expect(machines.runtimeA.received.allSatisfy { $0["from"]?["source"] == nil })
  #expect(machines.runtimeB.received.allSatisfy { $0["from"]?["source"] == nil })
  committing.open()
  try await moved
  try await scheduler(b) { machines.runtimeB.timerMessages.count == 1 }

  // An older record, by a clock that was ahead, names the machine it left, in every library.
  try await b.server.library.setChannelHost("b1", a.server.machineID)
  while try await channelHost(machines.onA, "b1") != a.server.machineID { try await Task.sleep(for: .milliseconds(20)) }
  clock.advance(3601)
  try await schedulerLooks(a)
  try await scheduler(b) { machines.runtimeB.timerMessages.count == 2 }
  try await schedulerLooks(b)
  #expect(machines.runtimeB.timerMessages.count == 2 && machines.runtimeA.timerMessages.isEmpty)
  #expect(try await b.server.library.schedule(id) != nil)
}

/// A chat with a timer due in `seconds`, by the real clock.
private func chatTimer(_ host: TestServer, _ client: Client, seconds: TimeInterval) async throws -> String {
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Tea"))
  _ = try await client.call(SaveSchedule(draft: ScheduleDraft(
    machineID: host.server.machineID, kind: .timer, title: "Tea", prompt: "Tea is ready.", sessionID: session.id,
    startsAt: Date().addingTimeInterval(seconds), timeZone: "UTC")))
  return session.id
}

@Test(.timeLimit(.minutes(1)))
func aChannelsRuntimeThatDoesNotAnswerHoldsUpNothingElseAndItsTimerFiresOnce() async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  let client = try await host.connect(), library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  func attempts() -> Int { runtime.received.filter { $0["from"]?["source"]?.string == "timer" }.count }
  let id = try await setTimer(runtime, afterSeconds: 60, repeatMinutes: 1)
  let chat = try await chatTimer(host, client, seconds: 90)

  runtime.set(silent: true)
  clock.advance(61)
  try await scheduler(host) { attempts() == 1 }
  clock.advance(130)
  try await scheduler(host) { try await library.items(sessionID: chat).contains { $0.author?.source == .timer } }
  #expect(attempts() == 1)
  // It answers long after, that this came too late. Sent again, it fires once for all that passed meanwhile.
  runtime.set()
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.isEmpty)
  clock.advance(11)
  try await scheduler(host) { try await library.schedule(id)?.state?.nextFireAt.map { $0 > clock.now } == true }
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 1 && attempts() == 2)

  // Nor does it keep the server from stopping.
  runtime.set(silent: true)
  clock.advance(61)
  try await scheduler(host) { attempts() == 3 }
  let start = ContinuousClock.now
  await host.finish()
  #expect(ContinuousClock.now - start < .seconds(10))
  runtime.set()
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aTimerAStuckRuntimeGetsToLateIsRefusedAndFollowsWhatChangedMeanwhile(deleted: Bool) async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  defer { host.finishLater() }
  let library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  func attempts() -> Int { runtime.received.filter { $0["from"]?["source"]?.string == "timer" }.count }
  runtime.set(silent: true)
  let id = try await setTimer(runtime, afterSeconds: 60)
  clock.advance(61)
  try await scheduler(host) { attempts() == 1 }
  // However long it is stuck, it is asked once.
  for _ in 0..<3 {
    clock.advance(60)
    try await schedulerLooks(host)
  }
  #expect(attempts() == 1)
  if deleted {
    try await library.deleteSchedule(id)
  } else {
    _ = try await library.setSetting(channelsWovenToolsSetting, to: json(#"{"groups": []}"#))
  }
  runtime.set()
  clock.advance(11)
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.isEmpty && attempts() == 1)
  guard !deleted else { return }
  _ = try await library.setSetting(channelsWovenToolsSetting, to: .null)
  clock.advance(11)
  try await scheduler(host) { try await library.schedule(id) == nil }
  #expect(runtime.timerMessages.count == 1 && attempts() == 2)
}

@Test(.timeLimit(.minutes(1)))
func aTimerTheRuntimeNeverAnswersIsSentAgainEverLessOften() async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock,
                                        timerWait: .milliseconds(100))
  defer { host.finishLater() }
  let library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  func attempts() -> Int { runtime.received.filter { $0["from"]?["source"]?.string == "timer" }.count }
  runtime.set(ignores: true)
  let id = try await setTimer(runtime, afterSeconds: 60)
  clock.advance(61)
  try await scheduler(host) { try await library.schedule(id)?.state?.lastError == "The channels runtime did not answer." }
  #expect(attempts() == 1)
  try await schedulerLooks(host)
  clock.advance(11)
  try await scheduler(host) { attempts() == 2 }
  // The second wait is longer.
  try await schedulerLooks(host)
  clock.advance(11)
  try await schedulerLooks(host)
  #expect(attempts() == 2)
  // The runtime was connected all along, and answers the next one, or a later one while this machine is too busy
  // for it to answer in time.
  runtime.set()
  for _ in 0..<5 where try await library.schedule(id) != nil {
    clock.advance(300)
    try await schedulerLooks(host)
  }
  #expect(try await library.schedule(id) == nil)
  #expect(runtime.timerMessages.count == 1 && attempts() >= 3)
}

@Test(.timeLimit(.minutes(1)), arguments: [
  #"{"busy": true}"#, #"{"expired": true}"#, #"{"pending": true}"#, #"{"notRunning": "moving"}"#, #"{"notRunning": "deleted"}"#,
  #"{"notRunning": "unknown"}"#, #"{"error": "This channel has no model."}"#,
])
func aTimerRefusedTimeAfterTimeIsTriedNowAndThenAndNothingSpins(answer: String) async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  defer { host.finishLater() }
  let library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  func attempts() -> Int { runtime.received.filter { $0["from"]?["source"]?.string == "timer" }.count }
  runtime.set(answer: json(answer))
  let id = try await setTimer(runtime, afterSeconds: 60, repeatMinutes: 60)
  clock.advance(61)
  for attempt in 1...4 {
    try await scheduler(host) { attempts() == attempt }
    try await schedulerLooks(host)
    clock.advance(5)
    try await schedulerLooks(host)
    #expect(attempts() == attempt)
    // Left alone, the scheduler sleeps.
    let reads = clock.reads
    try await Task.sleep(for: .milliseconds(400))
    #expect(clock.reads - reads < 5)
    clock.advance(301)
  }
  #expect(try await library.schedule(id) != nil && runtime.timerMessages.isEmpty)
  runtime.set(answer: nil)
  clock.advance(301)
  try await scheduler(host) { try await library.schedule(id)?.state?.nextFireAt.map { $0 > clock.now } == true }
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 1)
}

/// Where a delivery is when the runtime, or the server, goes away.
private enum Interrupted: CaseIterable { case notSent, waiting, pending, stored, disconnectedWaiting, disconnectedStored, serverStopped }

@Test(.timeLimit(.minutes(1)), arguments: Interrupted.allCases)
private func aTimerFiresOnceWhereverItsDeliveryIsCutOff(step: Interrupted) async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  var host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  defer { host.finishLater() }
  while try await host.server.library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  func attempts() -> Int { runtime.received.filter { $0["from"]?["source"]?.string == "timer" }.count }
  let stored = [.stored, .disconnectedStored, .serverStopped].contains(step)
  runtime.set(silent: step == .waiting || step == .disconnectedWaiting, delaysReplies: stored)
  if step == .pending { runtime.set(answer: json(#"{"pending": true}"#)) }
  let id = try await setTimer(runtime, afterSeconds: 60, repeatMinutes: 60)
  if step == .notSent { await runtime.stopProcess() }
  clock.advance(61)
  if step != .notSent { try await scheduler(host) { attempts() == 1 && (!stored || runtime.timerMessages.count == 1) } }
  switch step {
  case .notSent: break
  case .waiting, .pending, .stored: await runtime.stopProcess()
  case .disconnectedWaiting, .disconnectedStored: runtime.disconnect()
  case .serverStopped: await host.server.stop()
  }
  #expect(runtime.timerMessages.count == (stored ? 1 : 0))
  if step == .serverStopped { host = try await TestServer.start(name: "Studio", runtime: runtime, folder: host.folder, clock: clock) }
  while runtime.launches < 2 || !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  runtime.set()
  runtime.set(answer: nil)
  let library = host.server.library
  // One not sent before goes at once: the clock moving on meanwhile would have it refused as too late.
  if step != .notSent { clock.advance(11) }
  try await scheduler(host) { try await library.schedule(id)?.state?.nextFireAt.map { $0 > clock.now } == true }
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 1)
  // And it goes on.
  clock.advance(3601)
  try await scheduler(host) { runtime.timerMessages.count == 2 }
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 2)
}

@Test(.timeLimit(.minutes(1)))
func aRepeatingTimerWhoseReplyIsLateStillCatchesUpOnceOnWhatItMissedSince() async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  defer { host.finishLater() }
  let library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  runtime.set(delaysReplies: true)
  let id = try await setTimer(runtime, afterSeconds: 60, repeatMinutes: 60)
  clock.advance(61)
  try await scheduler(host) { runtime.timerMessages.count == 1 }
  clock.advance(5 * 3600)
  runtime.set()
  try await scheduler(host) { runtime.timerMessages.count == 2 }
  try await scheduler(host) { try await library.schedule(id)?.state?.nextFireAt.map { $0 > clock.now } == true }
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 2)
}

@Test(.timeLimit(.minutes(1)))
func aRepeatingTimerWhoseReplyWasLostStillCatchesUpOnceOnWhatItMissedSince() async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  defer { host.finishLater() }
  let library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  runtime.set(losesReplies: true)
  let id = try await setTimer(runtime, afterSeconds: 60, repeatMinutes: 60)
  clock.advance(61)
  try await scheduler(host) { try await library.schedule(id)?.state?.lastError?.isEmpty == false }
  #expect(runtime.timerMessages.count == 1)
  // Five times pass while Timers are off.
  _ = try await library.setSetting(channelsWovenToolsSetting, to: json(#"{"groups": []}"#))
  runtime.set()
  clock.advance(5 * 3600 + 60)
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 1)
  _ = try await library.setSetting(channelsWovenToolsSetting, to: .null)
  try await scheduler(host) { runtime.timerMessages.count == 2 }
  try await scheduler(host) { try await library.schedule(id)?.state?.nextFireAt.map { $0 > clock.now } == true }
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.count == 2)
}

@Test(.timeLimit(.minutes(1)), arguments: [-300, 3 * 3600 + 60])
func aRepeatingTimerGoesOnAfterItsTimeAndWhenItWasAcceptedByAnyClock(ahead: TimeInterval) async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  defer { host.finishLater() }
  let library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  runtime.set(ahead: ahead)
  let id = try await setTimer(runtime, afterSeconds: 60, repeatMinutes: 60)
  let due = try #require(try await library.schedule(id)?.draft.startsAt)
  clock.advance(61)
  try await scheduler(host) { try await library.schedule(id)?.state?.lastFiredAt != nil }
  try await schedulerLooks(host)
  // The first time after both: the next one, or the fourth from here.
  let next = try #require(try await library.schedule(id)?.state?.nextFireAt)
  let expected = due.addingTimeInterval(ahead < 0 ? 3600 : 4 * 3600)
  #expect(abs(next.timeIntervalSince(expected)) < 1)
  #expect(runtime.received.filter { $0["from"]?["source"] != nil }.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func aTimerPostponedWhileItsReplyIsLateStaysAndFiresAgainThen() async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock)
  defer { host.finishLater() }
  let library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  runtime.set(delaysReplies: true)
  let id = try await setTimer(runtime, afterSeconds: 60)
  clock.advance(61)
  try await scheduler(host) { runtime.timerMessages.count == 1 }
  var draft = try #require(try await library.schedule(id)?.draft)
  draft.startsAt = clock.now.addingTimeInterval(3600)
  try await library.saveSchedule(id: id, draft)
  runtime.set()
  try await schedulerLooks(host)
  #expect(try await library.schedule(id) != nil && runtime.timerMessages.count == 1)
  clock.advance(3601)
  try await scheduler(host) { try await library.schedule(id) == nil }
  #expect(runtime.timerMessages.count == 2)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aChannelsTimerChangedDuringASlowPassFollowsTheChange(deleted: Bool) async throws {
  let runtime = StandInChannelsRuntime(), clock = TestClock(), opening = StandInRuntime.Gate()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaWithThread()], clock: clock, opening: opening)
  defer { host.finishLater() }
  let client = try await host.connect(), library = host.server.library
  while try await library.savedChannels().chats.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
  // The chat's runtime is slow to open, so the pass that found both timers due waits on the chat's.
  _ = try await chatTimer(host, client, seconds: 60)
  let id = try await setTimer(runtime, afterSeconds: 60)
  try await scheduler(host) { try await library.schedules().allSatisfy { $0.state?.nextFireAt != nil } }
  clock.advance(61)
  try await schedulerLooks(host)
  #expect(runtime.timerMessages.isEmpty)
  if deleted {
    try await library.deleteSchedule(id)
  } else {
    _ = try await library.setSetting(channelsWovenToolsSetting, to: json(#"{"groups": []}"#))
  }
  await opening.open()
  try await scheduler(host) { try await library.schedules().filter { $0.id != id }.isEmpty }
  try await schedulerLooks(host)
  #expect(!runtime.received.contains { $0["from"]?["source"] != nil })
}

@Test(.timeLimit(.minutes(1)))
func aChannelsWovenToolsSettingThatCannotBeReadPausesEveryChannel() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: .string("broken")))
  #expect(try await offered(runtime, "b1") == nil)
  #expect(try await channelCall(runtime, "b1", "list_places").textContent == "Woven tools are turned off for this channel in Settings.")

  // A part that is not as written grants nothing, and leaves the valid parts beside it.
  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: json(#"{"paused": true, "channelGroups": {"b1": 5}}"#)))
  #expect(try await offered(runtime, "b1") == nil)
  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: json(#"{"denied": ["b1", 3]}"#)))
  #expect(try await offered(runtime, "b2") == nil)
  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: json(
    #"{"groups": ["notes"], "channelGroups": {"b1": 5, "b2": ["computer"]}}"#)))
  let b1 = try #require(try await offered(runtime, "b1"))
  #expect(b1.contains("list_places") && !b1.contains("list_artifacts") && !b1.contains("browser"))
  #expect(try await channelCall(runtime, "b1", "list_artifacts").textContent == "Notes is disabled for this channel.")
  #expect(try #require(try await offered(runtime, "b2")).contains("computer"))
  #expect(try #require(try await offered(runtime, "b3")).contains("list_artifacts"))
  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: json(#"{"groups": "notes"}"#)))
  let b3 = try #require(try await offered(runtime, "b3"))
  #expect(b3.contains("list_places") && !b3.contains("list_artifacts") && !b3.contains("browser"))
}

@Test(.timeLimit(.minutes(1)))
func aLibraryThatCannotBeReadFailsTheListAndRefusesTheCall() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  try await host.startChannels(try await host.connect(), runtime)
  #expect(try await offered(runtime, "b1") != nil)

  // Closed, every read fails: the list is an error the runtime tries again, not "not allowed".
  await host.server.library.close()
  await #expect(throws: (any Error).self) { _ = try await offered(runtime, "b1") }
  #expect(try await channelCall(runtime, "b1", "list_places").textContent == "Woven tools are turned off for this channel in Settings.")
}

@Test(.timeLimit(.minutes(1)))
func aChannelFollowsTheGroupsForEveryChannelUnlessItHasItsOwn() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: json("""
    {"paused": false, "denied": [], "groups": ["notes"], "channelGroups": {"b2": ["computer", "sessions"]}}
    """)))
  let b1 = try #require(try await offered(runtime, "b1"))
  #expect(b1.contains("list_artifacts") && b1.contains("list_places"))
  #expect(!b1.contains("browser") && !b1.contains("start_session") && !b1.contains("computer"))
  #expect(try await channelCall(runtime, "b1", "start_session").textContent == "Session management is disabled for this channel.")

  // Its own set, in place of the one for every channel.
  let b2 = try #require(try await offered(runtime, "b2"))
  #expect(b2.contains("computer") && b2.contains("start_session"))
  #expect(!b2.contains("list_artifacts") && !b2.contains("browser"))
  #expect(try await channelCall(runtime, "b2", "list_sessions").textContent == "Conversation history is disabled for this channel.")
  #expect(try await channelCall(runtime, "b2", "computer").textContent != "Computer Use is disabled for this channel.")

  // The runtime is told, so every channel asks for its tools again.
  for _ in 0..<400 where !runtime.received.contains(where: { $0["type"]?.string == "tools.refresh" }) {
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(runtime.received.contains { $0["type"]?.string == "tools.refresh" })

  // A session a channel starts follows the defaults for new chats, not the channel's groups.
  _ = try await client.call(SetSetting(key: ToolGroup.defaultsSetting, value: json(#"["history"]"#)))
  let started = try await channelCall(runtime, "b2", "start_session", [
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Build"), "message": .string("Build it."),
  ])
  let sessionID = try #require(started.structuredContent?["sessionID"]?.string, "\(started.textContent)")
  let tools = try #require(await host.server.channels.toolsForTests)
  #expect(await tools.enabledGroups(sessionID: sessionID) == [.history])
}

@Test(.timeLimit(.minutes(1)))
func pausedAndDeniedChannelsGetNoWovenToolsAndTheEarlierShapeKeepsItsMeaning() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)

  // Only `paused` and `denied`: every other channel gets the standard groups.
  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: json(#"{"paused": false, "denied": ["b1"]}"#)))
  #expect(try await offered(runtime, "b1") == nil)
  #expect(try await channelCall(runtime, "b1", "list_places").textContent == "Woven tools are turned off for this channel in Settings.")
  let b2 = try #require(try await offered(runtime, "b2"))
  #expect(b2.contains("browser") && !b2.contains("computer"))

  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: json(
    #"{"paused": true, "denied": [], "channelGroups": {"b2": ["computer"]}}"#)))
  #expect(try await offered(runtime, "b2") == nil)
  #expect(try await channelCall(runtime, "b2", "computer").textContent == "Woven tools are turned off for this channel in Settings.")
}

@Test
func channelsWovenToolsReadsEachPartAndWritesWhatWasSet() throws {
  let earlier = try json(#"{"paused": true, "denied": ["b1"]}"#).decode(ChannelsWovenTools.self)
  #expect(earlier == ChannelsWovenTools(paused: true, denied: ["b1"]))
  #expect(earlier.groups(for: "b2") == ToolGroup.standard)
  let full = try json(#"{"groups": ["notes", "later"], "channelGroups": {"b2": []}}"#).decode(ChannelsWovenTools.self)
  #expect(full.groups(for: "b1") == [.notes])
  #expect(full.groups(for: "b2").isEmpty)
  #expect(try JSONValue(encoding: full) == json(#"{"paused": false, "denied": [], "groups": ["notes"], "channelGroups": {"b2": []}}"#))

  // Each part is read on its own, and one that is there but not as written grants nothing.
  let badGroups = try json(#"{"denied": ["b1"], "groups": "notes", "channelGroups": {"b1": 5, "b2": ["notes"], "b3": ["notes", 1]}}"#)
    .decode(ChannelsWovenTools.self)
  #expect(badGroups == ChannelsWovenTools(denied: ["b1"], groups: [], channelGroups: ["b1": [], "b2": [.notes], "b3": []]))
  #expect(badGroups.groups(for: "b4").isEmpty)
  #expect(try json(#"{"groups": ["notes"], "channelGroups": 5}"#).decode(ChannelsWovenTools.self).groups(for: "b1").isEmpty)
  #expect(try json(#"{"paused": "yes"}"#).decode(ChannelsWovenTools.self).paused)
  #expect(try json(#"{"denied": "b1"}"#).decode(ChannelsWovenTools.self).paused)
  #expect(try json(#"{"denied": ["b1", 3]}"#).decode(ChannelsWovenTools.self).paused)
  #expect(try json(#"{"paused": null, "groups": null}"#).decode(ChannelsWovenTools.self) == ChannelsWovenTools())
  #expect(throws: (any Error).self) { try json(#""broken""#).decode(ChannelsWovenTools.self) }
}

@Test(.timeLimit(.minutes(1)))
func theChannelsRuntimeGetsThisMachinesLocalModelServersAndHearsOfEachChange() async throws {
  let runtime = StandInChannelsRuntime()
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

// MARK: Channel groups

/// A channel's row and nothing else, as its machine's runtime saves it.
private func addChannel(_ server: TestServer, _ id: String, _ name: String, day: Int, trashed: Bool = false) async throws {
  let created = Date(timeIntervalSince1970: Double(day) * 86_400)
  try await server.server.library.saveChannelMirror(ChannelMirror(
    channel: ChannelMirror.Channel(id: id, name: name, trashed: trashed, createdAt: created), chats: [], items: [],
    checkpoint: "channel:\(id)", upTo: 0))
}

private func savedLayout(_ client: Client) async throws -> ChannelsLayout? {
  try await client.call(ListSettings()).first { $0.key == channelsLayoutSetting }?.value.decode(ChannelsLayout.self)
}

/// "Put Eli in the same group as Cleo, Finn and Gus", asked of a channel on one machine with no
/// app open: Eli and Gus run on the other one.
@Test(.timeLimit(.minutes(1)))
func aChannelPutsAnotherMachinesChannelInTheGroupOfItsFriends() async throws {
  let machines = try await TwoMachines.start(channels: [adaPush()])
  defer { machines.finishLater() }
  let (a, b, runtime) = (machines.a, machines.b, machines.runtimeA)
  try await addChannel(a, "cleo", "Cleo", day: 1)
  try await addChannel(a, "finn", "Finn", day: 2)
  try await addChannel(b, "gus", "Gus", day: 3)
  try await addChannel(b, "eli", "Eli", day: 4)
  while try await machines.onA.call(ListSavedChannels()).channels.count < 5 { try await Task.sleep(for: .milliseconds(20)) }
  while try await machines.onB.call(ListSavedChannels()).channels.count < 5 { try await Task.sleep(for: .milliseconds(20)) }
  let before = ChannelsLayout(groups: [.init(id: "g1", name: "Home"), .init(id: "g2", name: "Team")],
                              order: ["gus", "b1", "cleo", "eli", "finn"],
                              groupOf: ["b1": "g1", "cleo": "g2", "finn": "g2", "gus": "g2"])
  _ = try await machines.onA.call(SetSetting(key: channelsLayoutSetting, value: try JSONValue(encoding: before)))
  let profiles = json(#"{"profiles": {"items": [{"id": "deep"}]}}"#)
  _ = try await machines.onA.call(SetSetting(key: channelsSettingsSetting, value: profiles))
  let channels = try await machines.onA.call(ListSavedChannels()).channels

  let listed = try #require(try await channelCall(runtime, "b1", "list_channel_groups").structuredContent)
  let team = try #require(listed["groups"]?.array?.first { group in
    Set(["Cleo", "Finn", "Gus"]).isSubset(of: Set(group["channels"]?.array?.compactMap { $0["name"]?.string } ?? []))
  })
  #expect(team["channels"]?.array?.compactMap { $0["id"]?.string } == ["gus", "cleo", "finn"])
  #expect(team["channels"]?.array?.first?["machineID"]?.string == b.server.machineID)
  let eli = try #require(listed["ungrouped"]?.array?.first)
  #expect(eli["name"]?.string == "Eli" && eli["machineID"]?.string == b.server.machineID)

  let moved = try await channelCall(runtime, "b1", "set_channel_group", ["channelID": eli["id"]!, "groupID": team["id"]!])
  #expect(moved.structuredContent == json(#"{"channelID": "eli", "name": "Eli", "groupID": "g2", "groupName": "Team"}"#))

  // Only Eli's group changed, here and on the other machine.
  var after = before
  after.groupOf["eli"] = "g2"
  #expect(try await savedLayout(machines.onA) == after)
  while try await savedLayout(machines.onB) != after { try await Task.sleep(for: .milliseconds(20)) }
  #expect(try await machines.onA.call(ListSavedChannels()).channels == channels)
  #expect(try await machines.onA.call(ListSettings()).first { $0.key == channelsSettingsSetting }?.value == profiles)

  // And back out from the other machine, by an agent session there.
  let session = try await machines.onB.call(CreateSession(runtime: StandInRuntime.kind, title: "Tidy"))
  let tools = try #require(await b.server.channels.toolsForTests)
  let out = await tools.call("set_channel_group", arguments: json(#"{"channelID": "eli", "ungroup": true}"#),
                             caller: ToolCaller(machineID: b.server.machineID, sessionID: session.id))
  #expect(out.structuredContent == json(#"{"channelID": "eli", "name": "Eli"}"#))
  while try await savedLayout(machines.onA) != before { try await Task.sleep(for: .milliseconds(20)) }
}

@Test(.timeLimit(.minutes(1)))
func aChannelMakesRenamesAndRemovesGroupsAndKeepsTheirChannels() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush(), boPush])
  defer { host.finishLater() }
  let client = try await host.connect()
  while try await client.call(ListSavedChannels()).channels.count < 2 || !runtime.connected {
    try await Task.sleep(for: .milliseconds(10))
  }
  try await addChannel(host, "gone", "Gone", day: 1, trashed: true)
  // A channel in the Trash keeps its group for when it is restored, and is never shown.
  let home = ChannelsLayout(groups: [.init(id: "g1", name: "Home")], order: ["b2", "b1"], groupOf: ["b1": "g1", "gone": "g1"])
  _ = try await client.call(SetSetting(key: channelsLayoutSetting, value: try JSONValue(encoding: home)))
  let saved = try await client.call(ListSavedChannels())

  let made = try await channelCall(runtime, "b1", "create_channel_group",
                                   ["name": .string("  Side \n projects "), "channelIDs": .array([.string("b1"), .string("b2")])])
  let groupID = try #require(made.structuredContent?["groupID"]?.string, Comment(rawValue: made.textContent))
  #expect(made.structuredContent?["name"]?.string == "Side projects")
  #expect(made.structuredContent?["channels"]?.array?.compactMap { $0["id"]?.string } == ["b2", "b1"])
  let renamed = try await channelCall(runtime, "b1", "rename_channel_group", ["groupID": .string(groupID), "name": .string("Work")])
  #expect(renamed.structuredContent?["name"]?.string == "Work")
  #expect(try await savedLayout(client) == ChannelsLayout(
    groups: [.init(id: "g1", name: "Home"), .init(id: groupID, name: "Work")], order: ["b2", "b1"],
    groupOf: ["b1": groupID, "b2": groupID, "gone": "g1"]))

  // Refused calls write nothing: ids and names that are not right, and no clear destination.
  let layout = try await savedLayout(client)
  let refused: [(String, String)] = [
    ("set_channel_group", #"{"channelID": "Ada", "groupID": "g1"}"#),
    ("set_channel_group", #"{"channelID": "gone", "groupID": "g1"}"#),
    ("set_channel_group", #"{"channelID": "b1", "groupID": "Home"}"#),
    ("set_channel_group", #"{"channelID": "b1", "groupID": 1}"#),
    ("set_channel_group", #"{"channelID": "b1"}"#),
    ("set_channel_group", #"{"channelID": "b1", "groupID": null}"#),
    ("set_channel_group", #"{"channelID": "b1", "groupID": "g1", "ungroup": true}"#),
    ("create_channel_group", #"{"name": " \n "}"#),
    ("create_channel_group", #"{"name": "work"}"#),
    ("create_channel_group", #"{"name": "\#(String(repeating: "x", count: 81))"}"#),
    ("create_channel_group", #"{"name": "New", "channelIDs": ["b1", "missing"]}"#),
    ("create_channel_group", #"{"name": "New", "channelIDs": "b1"}"#),
    ("rename_channel_group", #"{"groupID": "missing", "name": "New"}"#),
    ("rename_channel_group", #"{"groupID": "g1", "name": "Work"}"#),
    ("remove_channel_group", #"{"groupID": "missing"}"#),
  ]
  for (name, arguments) in refused {
    let result = try await channelCall(runtime, "b1", name, json(arguments).objectValue ?? [:])
    #expect(result.isError, "\(name) \(arguments): \(result.textContent)")
  }
  #expect(try await savedLayout(client) == layout)

  // Removing a group ungroups its channels and leaves the rest, the channels and their chats included.
  let removed = try await channelCall(runtime, "b1", "remove_channel_group", ["groupID": .string(groupID)])
  #expect(removed.structuredContent?["ungrouped"]?.array?.compactMap { $0["id"]?.string } == ["b2", "b1"])
  #expect(try await savedLayout(client) == ChannelsLayout(groups: home.groups, order: home.order, groupOf: ["gone": "g1"]))
  #expect(try await client.call(ListSavedChannels()) == saved)
  #expect(!runtime.received.contains { $0["type"]?.string == "channels.delete" })
}

@Test(.timeLimit(.minutes(1)))
func channelGroupChangesFollowTheChannelsToolAccess() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let changes: Set = ["set_channel_group", "create_channel_group", "rename_channel_group", "remove_channel_group"]
  #expect(try #require(try await offered(runtime, "b1")).isSuperset(of: changes.union(["list_channel_groups"])))

  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: json(#"{"groups": ["notes"]}"#)))
  let names = try #require(try await offered(runtime, "b1"))
  #expect(names.contains("list_channel_groups") && names.isDisjoint(with: changes))
  let refused = try await channelCall(runtime, "b1", "create_channel_group", ["name": .string("Work")])
  #expect(refused.textContent == "Session management is disabled for this channel.")
  _ = try await client.call(SetSetting(key: channelsWovenToolsSetting, value: json(#"{"denied": ["b1"]}"#)))
  #expect(try await channelCall(runtime, "b1", "list_channel_groups").isError)

  // And a session's own tool groups.
  _ = try await client.call(SetSetting(key: ToolGroup.defaultsSetting, value: json(#"["notes"]"#)))
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Tidy"))
  let tools = try #require(await host.server.channels.toolsForTests)
  let caller = ToolCaller(machineID: host.server.machineID, sessionID: session.id)
  #expect(await !tools.call("list_channel_groups", arguments: .object([:]), caller: caller).isError)
  #expect(await tools.call("create_channel_group", arguments: json(#"{"name": "Work"}"#), caller: caller).textContent
          == "Session management is disabled for this session.")
  #expect(try await savedLayout(client) == nil)
}

/// Changes made at once on one machine all stay.
@Test(.timeLimit(.minutes(1)))
func channelGroupChangesMadeAtOnceAllStay() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let tools = try #require(await host.server.channels.toolsForTests)
  let caller = ToolCaller(machineID: host.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 1))
  await withTaskGroup(of: Bool.self) { group in
    for index in 0..<20 {
      group.addTask {
        await tools.call("create_channel_group", arguments: .object(["name": .string("Group \(index)")]), caller: caller).isError
      }
    }
    for await failed in group { #expect(!failed) }
  }
  #expect(try await savedLayout(client)?.groups.count == 20)
}

/// The sidebar saves the whole layout, made from the one it last read. One an agent changed since
/// is not written over: the reply is what is stored, and the change is made again on that.
@Test(.timeLimit(.minutes(1)))
func aSidebarSaveMadeBeforeAnAgentsChangeKeepsIt() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  try await addChannel(host, "b1", "Ada", day: 1)

  // Nothing was stored when the sidebar read it, and an agent made the first group since.
  var sidebar = ChannelsLayout(groups: [.init(id: "g1", name: "Home")])
  let made = try await channelCall(runtime, "b1", "create_channel_group", ["name": .string("Work")])
  let work = try #require(made.structuredContent?["groupID"]?.string)
  var stored = try await client.call(SetSetting(key: channelsLayoutSetting, value: try JSONValue(encoding: sidebar), replacing: .null))
  sidebar = try stored.value.decode(ChannelsLayout.self)
  #expect(sidebar == ChannelsLayout(groups: [.init(id: work, name: "Work")]))
  #expect(try await savedLayout(client) == sidebar)

  // A rename made before the agent moved the channel.
  sidebar.groups[0].name = "Studio"
  _ = try await channelCall(runtime, "b1", "set_channel_group", ["channelID": .string("b1"), "groupID": .string(work)])
  stored = try await client.call(SetSetting(key: channelsLayoutSetting, value: try JSONValue(encoding: sidebar), replacing: stored.value))
  sidebar = try stored.value.decode(ChannelsLayout.self)
  #expect(sidebar.groupOf == ["b1": work] && sidebar.groups[0].name == "Work")
  sidebar.groups[0].name = "Studio"
  let renamed = try JSONValue(encoding: sidebar)
  #expect(try await client.call(SetSetting(key: channelsLayoutSetting, value: renamed, replacing: stored.value)).value == renamed)
  #expect(try await savedLayout(client) == ChannelsLayout(groups: [.init(id: work, name: "Studio")], groupOf: ["b1": work]))

  // Unsetting is checked too, and a save that names nothing is written as before.
  #expect(try await client.call(SetSetting(key: channelsLayoutSetting, value: .null, replacing: .null)).value == renamed)
  #expect(try await client.call(SetSetting(key: channelsLayoutSetting, value: .null, replacing: renamed)).value == .null)
  #expect(try await savedLayout(client) == nil)
  _ = try await client.call(SetSetting(key: channelsLayoutSetting, value: renamed))
  #expect(try await savedLayout(client) == sidebar)
}

/// What cannot be read is not dropped by a change to the rest.
@Test(.timeLimit(.minutes(1)))
func aLayoutThatCannotBeReadInFullIsNotWrittenOver() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  try await addChannel(host, "b1", "Ada", day: 1)
  for broken in [
    #"{"groups": [{"id": "g1", "name": "Home"}], "order": [], "groupOf": {"b1": "g1", "gone": null}}"#,
    #"{"groups": [{"id": "g1", "name": "Home"}], "order": ["b1", 2], "groupOf": {"b1": "g1"}}"#,
    #"{"groups": [{"id": "g1", "name": "Home"}, {"id": "g2"}], "order": [], "groupOf": {"b1": "g2"}}"#,
    #"["g1"]"#,
  ] {
    _ = try await client.call(SetSetting(key: channelsLayoutSetting, value: json(broken)))
    for (name, arguments) in [("rename_channel_group", #"{"groupID": "g1", "name": "Work"}"#),
                              ("set_channel_group", #"{"channelID": "b1", "ungroup": true}"#),
                              ("create_channel_group", #"{"name": "Work"}"#),
                              ("remove_channel_group", #"{"groupID": "g1"}"#)] {
      let result = try await channelCall(runtime, "b1", name, json(arguments).objectValue ?? [:])
      #expect(result.isError && result.textContent.contains("cannot be read in full"), "\(name): \(result.textContent)")
    }
    #expect(try await client.call(ListSettings()).first { $0.key == channelsLayoutSetting }?.value == json(broken))
  }
  // A part left out loses nothing.
  _ = try await client.call(SetSetting(key: channelsLayoutSetting, value: json(#"{"groups": [{"id": "g1", "name": "Home"}]}"#)))
  #expect(try await !channelCall(runtime, "b1", "set_channel_group", ["channelID": .string("b1"), "groupID": .string("g1")]).isError)
  #expect(try await savedLayout(client) == ChannelsLayout(groups: [.init(id: "g1", name: "Home")], groupOf: ["b1": "g1"]))
}

/// A group that is gone leaves its channel ungrouped, a channel with no place comes after those
/// with one, and removing a group ungroups the channels in the Trash too, which it does not name.
@Test(.timeLimit(.minutes(1)))
func channelGroupsReadAsTheSidebarShowsThem() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime)
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  for (day, id) in ["old", "lost", "new"].enumerated() { try await addChannel(host, id, id, day: day + 1) }
  try await addChannel(host, "trash", "trash", day: 9, trashed: true)
  let layout = ChannelsLayout(groups: [.init(id: "g1", name: "Home")], order: ["new"],
                              groupOf: ["new": "g1", "old": "g1", "trash": "g1", "lost": "removed"])
  _ = try await client.call(SetSetting(key: channelsLayoutSetting, value: try JSONValue(encoding: layout)))
  let listed = try await channelCall(runtime, "b1", "list_channel_groups").structuredContent
  let ungrouped = listed?["ungrouped"]?.array?.compactMap { $0["id"]?.string } ?? []
  #expect(listed?["groups"]?.array?.first?["channels"]?.array?.compactMap { $0["id"]?.string } == ["new", "old"])
  #expect(ungrouped.first == "lost" && !ungrouped.contains("trash"))

  let removed = try await channelCall(runtime, "b1", "remove_channel_group", ["groupID": .string("g1")])
  #expect(removed.structuredContent?["ungrouped"]?.array?.compactMap { $0["id"]?.string } == ["new", "old"])
  #expect(try await savedLayout(client) == ChannelsLayout(order: ["new"], groupOf: ["lost": "removed"]))
}

/// A sidebar change that meets others is made again on what they left; one that always does ends.
@Test(.timeLimit(.minutes(1)))
func aSettingChangeIsMadeAgainOnWhatOthersLeft() async throws {
  let host = try await TestServer.start(name: "Studio", runtime: StandInChannelsRuntime())
  defer { host.finishLater() }
  let client = try await host.connect()
  let key = "test.list"
  func adding(_ item: String) -> (JSONValue) -> JSONValue {
    { .array(($0.array ?? []) + [.string(item)]) }
  }
  // Another change lands before each of the first two saves, the first on a setting not yet set.
  var others = ["a", "b"]
  let saved = try await SetSetting.change(key, from: .null, adding("mine")) { request in
    if !others.isEmpty {
      let other = others.removeFirst()
      _ = try await SetSetting.change(key, from: .null, adding(other)) { try await client.call($0) }
    }
    return try await client.call(request)
  }
  #expect(saved?.value == json(#"["a", "b", "mine"]"#))
  let kept = try await client.call(ListSettings()).first { $0.key == key }
  #expect(kept?.value == saved?.value)

  var sent = 0
  let never = try await SetSetting.change(key, from: .null, adding("mine")) { request in
    sent += 1
    _ = try await client.call(SetSetting(key: key, value: .integer(Int64(sent))))
    return try await client.call(request)
  }
  #expect(never == nil && sent == SetSetting.attempts)
  let stored = try await client.call(ListSettings()).first { $0.key == key }
  #expect(stored?.value == JSONValue.integer(Int64(sent)))
}

// MARK: Private cards

/// Made up: no test uses a real one.
private let madeUpSecret = "made-up-credential-7f3a"

/// A channel's chat as its runtime names it: 1 is the main chat, any other a thread.
private func chat(_ id: Int) -> ChannelConversation { ChannelConversation(id: id, threadTitle: id == 1 ? nil : "Untitled thread") }

private func toolCall(_ name: String, _ arguments: [String: JSONValue], channel: String = "b1", in conversation: Int = 1,
                      turn: Int = 10) throws -> JSONValue {
  .object(["channelId": .string(channel), "name": .string(name), "arguments": .object(arguments),
           "conversation": try JSONValue(encoding: chat(conversation)), "turn": .integer(Int64(turn))])
}

/// A turn's end as the runtime says it: a `turn.ended` request.
private func turnEnded(channel: String = "b1", in conversation: Int, turn: Int = 10) -> JSONValue {
  .object(["channelId": .string(channel), "turn": .object(["conversationId": .integer(Int64(conversation)), "id": .integer(Int64(turn))])])
}

/// A tool call of a channel's chat, as its runtime asks for it.
private func callTool(_ runtime: StandInChannelsRuntime, _ name: String, _ arguments: [String: JSONValue], channel: String = "b1",
                      in conversation: Int = 1, turn: Int = 10) async throws -> ToolResult {
  try await runtime.host("tools.call", toolCall(name, arguments, channel: channel, in: conversation, turn: turn)).decode(ToolResult.self)
}

private let fileRequest: [String: JSONValue] = ["label": .string("Password"), "reason": .string("Test"), "delivery": .string("file")]
private let gatewayRequest: [String: JSONValue] = [
  "label": .string("Token"), "reason": .string("Test"), "gatewayServer": .string("example"), "gatewayField": .string("Authorization")]

private func saveExampleGateway(_ client: Client) async throws {
  _ = try await client.call(SaveGatewayServer(server: GatewayServer(
    name: "example", transport: .http(url: "https://example.org", headers: [GatewayValue(name: "Authorization", isSecret: true)]))))
}

/// Waits for the one card a chat has open, and returns it.
private func openCard(_ host: ChannelsHost, channel: String = "b1", in conversation: Int = 1) async throws -> Prompt {
  while true {
    if let card = host.cards.open(in: .init(channelID: channel, conversationID: conversation), main: conversation == 1).prompts.first { return card }
    try await Task.sleep(for: .milliseconds(10))
  }
}

private func cardAnswer(_ prompt: Prompt, _ value: String?, channel: String = "b1", in conversation: Int = 1) -> AnswerChannelSecret {
  AnswerChannelSecret(channelID: channel, conversationID: conversation, promptID: prompt.id, values: value.map { ["value": $0] })
}

private func status(_ result: ToolResult) -> String? { result.structuredContent?["status"]?.string }

/// The next change to what a channel's chats wait on.
private func nextPrompts(_ events: inout AsyncThrowingStream<ChannelsEvent, any Error>.AsyncIterator) async throws -> ChannelPrompts? {
  while let event = try await events.next() {
    if case .message(let message) = event, let prompts = ChannelPrompts(message: message) { return prompts }
  }
  return nil
}

@Test(.timeLimit(.minutes(1)))
func aChannelsSecretStaysOutOfTheRuntimeTheLibraryAndEveryFile() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush()])
  defer { host.finishLater() }
  // Two devices show the same channel.
  let mac = try await host.connect(), pad = try await host.connect()
  while !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  try await saveExampleGateway(mac)
  let onMac = try await mac.subscribe(SubscribeChannels()), onPad = try await pad.subscribe(SubscribeChannels())
  var macEvents = onMac.events.makeAsyncIterator(), padEvents = onPad.events.makeAsyncIterator()
  #expect(onMac.reply.prompts == [])

  let reference = Task { try await callTool(runtime, "request_secret", gatewayRequest) }
  let shown = try #require(try await nextPrompts(&macEvents))
  #expect(shown.channelID == "b1" && shown.conversationID == 1 && shown.main && shown.prompts.count == 1)
  #expect(try await nextPrompts(&padEvents) == shown)
  // A device that comes meanwhile sees it at once.
  let late = try await host.connect()
  #expect(try await late.subscribe(SubscribeChannels()).reply.prompts == [shown])

  // One device answers; the other's answer comes too late, and both let go of the card.
  _ = try await pad.call(cardAnswer(shown.prompts[0], madeUpSecret))
  await #expect(throws: ProtocolError.self) { _ = try await mac.call(cardAnswer(shown.prompts[0], "too-late")) }
  let closed = try #require(try await nextPrompts(&macEvents))
  #expect(closed.main && closed.prompts == [])
  #expect(try await nextPrompts(&padEvents)?.prompts == [])
  let saved = try await reference.value
  let used = try await callTool(runtime, "use_secret", ["secretRef": try #require(saved.structuredContent?["secretRef"])])
  #expect(!used.isError)
  let store = GatewayStore(library: host.server.library, secrets: host.server.secretsForTests)
  let server = try #require(await store.server("example"))
  #expect(await store.saved("example", for: server.transport).values["Authorization"] == madeUpSecret)

  let file = Task { try await callTool(runtime, "request_secret", fileRequest) }
  _ = try await mac.call(cardAnswer(try await openCard(host.server.channels), madeUpSecret))
  let delivered = try await file.value
  let path = try #require(delivered.structuredContent?["file"]?.string)
  #expect(try String(contentsOfFile: path, encoding: .utf8) == madeUpSecret)

  // The runtime saves its turn, tool results included, as it does.
  var push = try #require(adaPush()["params"]?.objectValue)
  push["items"] = .array([saved, used, delivered].enumerated().map { index, result in
    .object(["key": .string("9.\(index)"), "conversationId": .integer(1), "createdAt": .integer(1_760_000_000_000), "kind": .string("tool"),
             "tool": .object(["name": .string("woven_request_secret"), "input": .string("{}"), "failed": .bool(false),
                              "output": .string(String(decoding: try! Wire.encoder.encode(result), as: UTF8.self))])])
  })
  _ = try await runtime.host("mirror.channel", .object(push))
  let main = try #require(try await mac.call(ListSavedChannels()).chats.first { $0.channelID == "b1" })
  #expect(try await mac.call(SessionItems(sessionID: main.session.id)).contains { if case .toolCall = $0.content { true } else { false } })

  let forms = [Data(madeUpSecret.utf8), Data(Data(madeUpSecret.utf8).base64EncodedString().utf8)]
  func holds(_ data: Data) -> Bool { forms.contains { data.range(of: $0) != nil } }
  #expect(!holds(try Wire.encoder.encode(runtime.received)))
  #expect(!holds(try Wire.encoder.encode([saved, used, delivered])))
  // Everything the server keeps: the library, the runtime's store, its config and logs. Only the private file has it.
  var read = 0
  let kept = try #require(FileManager.default.enumerator(at: host.folder, includingPropertiesForKeys: [.isRegularFileKey]))
  for case let url as URL in kept.allObjects where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
    guard let data = try? Data(contentsOf: url) else { continue }
    read += 1
    #expect(holds(data) == (url.lastPathComponent == URL(fileURLWithPath: path).lastPathComponent), "\(url.path)")
  }
  #expect(read > 2)
}

@Test(.timeLimit(.minutes(1)))
func onlyTheChannelChatThatAskedUsesItsReference() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush(), boPush])
  defer { host.finishLater() }
  let client = try await host.connect()
  while !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  try await saveExampleGateway(client)
  // A thread asks: its card is its own, not the main chat's.
  let asked = Task { try await callTool(runtime, "request_secret", gatewayRequest, in: 7) }
  let card = try await openCard(host.server.channels, in: 7)
  #expect(host.server.channels.cards.open.map(\.main) == [false])
  await #expect(throws: ProtocolError.self) { _ = try await client.call(cardAnswer(card, madeUpSecret, in: 1)) }
  _ = try await client.call(cardAnswer(card, madeUpSecret, in: 7))
  let reference = ["secretRef": try #require(try await asked.value.structuredContent?["secretRef"])]

  #expect(try await callTool(runtime, "use_secret", reference, in: 1).isError)
  #expect(try await callTool(runtime, "use_secret", reference, in: 8).isError)
  #expect(try await callTool(runtime, "use_secret", reference, channel: "b2", in: 7).isError)
  let tools = try #require(await host.server.channels.toolsForTests)
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Other"))
  let here = host.server.machineID
  for caller in [ToolCaller(machineID: here, sessionID: session.id), ToolCaller(machineID: here),
                 ToolCaller(machineID: here, channelID: "b1"),
                 ToolCaller(machineID: "elsewhere", channelID: "b1", channelConversation: chat(7))] {
    #expect(await tools.call("use_secret", arguments: .object(reference), caller: caller).isError)
  }
  // None of those spent it; the thread uses it once.
  #expect(!(try await callTool(runtime, "use_secret", reference, in: 7).isError))
  #expect(try await callTool(runtime, "use_secret", reference, in: 7).isError)
}

@Test(.timeLimit(.minutes(1)))
func noAgentAnswersAChannelsCard() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush(), boPush])
  defer { host.finishLater() }
  let client = try await host.connect()
  while !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  try await saveExampleGateway(client)
  let asked = Task { try await callTool(runtime, "request_secret", gatewayRequest) }
  let card = try await openCard(host.server.channels)
  while try await client.call(ListSavedChannels()).chats.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
  let chat = try #require(try await client.call(ListSavedChannels()).chats.first { $0.channelID == "b1" }).session.id

  // Through the Woven MCP: the channel itself, another channel, a session, and an agent outside Woven Matter.
  let tools = try #require(await host.server.channels.toolsForTests)
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Other"))
  let here = host.server.machineID
  for caller in [ToolCaller(machineID: here, channelID: "b1", channelConversation: ChannelConversation(id: 1)),
                 ToolCaller(machineID: here, channelID: "b2", channelConversation: ChannelConversation(id: 1)),
                 ToolCaller(machineID: here, sessionID: session.id), ToolCaller(machineID: here)] {
    for answer in [["text": JSONValue.string("guess")], ["values": .object(["value": .string("guess")])], ["option": .string("value")]] {
      let arguments = answer.merging(["sessionID": .string(chat), "promptID": .string(card.id)]) { given, _ in given }
      #expect(await tools.call("answer_session", arguments: .object(arguments), caller: caller).isError)
    }
  }
  // As an ordinary prompt's answer, and through another machine's server, which acts for its agents.
  await #expect(throws: (any Error).self) { _ = try await client.call(AnswerPrompt(sessionID: chat, promptID: card.id, answer: .text("guess"))) }
  let machine = Client(transport: try await connectWebSocket(.unix(path: host.socket)))
  _ = try await machine.open(Hello(role: .server, machine: Machine(id: "other", name: "Other"), appVersion: appVersion))
  await #expect(throws: (any Error).self) { _ = try await machine.call(cardAnswer(card, "guess")) }
  await #expect(throws: (any Error).self) { _ = try await machine.call(cardAnswer(card, nil)) }
  // A change to the gateway takes the app on the channel's own Mac.
  await #expect(throws: ProtocolError.self) { try await host.server.channels.cards.answer(cardAnswer(card, "guess"), local: false) }

  // It still waits for the person, who declines.
  #expect(try await openCard(host.server.channels) == card)
  _ = try await client.call(cardAnswer(card, nil))
  #expect(try await status(asked.value) == "declined")
}

private enum CardEnd: CaseIterable {
  case stop, turnEnd, harnessClosed, threadDeleted, trashed, runtimeStopped, timeout

  /// The chat goes on, so a reference it held stays good.
  var keepsReferences: Bool { [.stop, .turnEnd, .harnessClosed, .runtimeStopped, .timeout].contains(self) }
  /// The main chat's card closes too.
  var closesMain: Bool { [.harnessClosed, .trashed, .runtimeStopped].contains(self) }
}

@Test(.timeLimit(.minutes(1)), arguments: CardEnd.allCases)
private func aChannelsCardClosesWithWhatAskedForIt(_ end: CardEnd) async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush()])
  defer { host.finishLater() }
  let client = try await host.connect()
  while !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  while try await client.call(ListSavedChannels()).chats.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
  try await saveExampleGateway(client)
  let channels = host.server.channels
  // The thread holds a reference from before.
  let earlier = Task { try await callTool(runtime, "request_secret", gatewayRequest, in: 7) }
  _ = try await client.call(cardAnswer(try await openCard(channels, in: 7), madeUpSecret, in: 7))
  let reference = ["secretRef": try #require(try await earlier.value.structuredContent?["secretRef"])]

  // Asked on the server itself, as the runtime's own calls fail with it.
  let tools = try #require(await channels.toolsForTests)
  let here = host.server.machineID
  @Sendable func ask(_ conversation: Int, _ arguments: [String: JSONValue]) async -> ToolResult {
    let turn = channels.cards.turn(of: try! toolCall("request_secret", arguments, in: conversation))
    return await tools.call("request_secret", arguments: .object(arguments),
                            caller: ToolCaller(machineID: here, channelID: "b1", channelConversation: chat(conversation)), channelTurn: turn)
  }
  let inThread = Task { await ask(7, end == .timeout ? fileRequest.merging(["timeoutMs": .integer(1000)]) { _, new in new } : fileRequest) }
  let inMain = Task { await ask(1, fileRequest) }
  let card = try await openCard(channels, in: 7), mainCard = try await openCard(channels)

  func request(_ type: String, _ more: [String: JSONValue] = [:]) async throws {
    let fields: [String: JSONValue] = ["type": .string(type), "channelId": .string("b1")]
    _ = try await client.call(ChannelsCall(request: .object(fields.merging(more) { _, new in new })))
  }
  switch end {
  case .stop: try await request("conversation.abort", ["conversationId": .integer(7)])
  case .turnEnd: _ = try await runtime.host("turn.ended", turnEnded(in: 7))
  case .harnessClosed: _ = try await runtime.host("turn.ended", json(#"{"channelId": "b1"}"#))
  case .threadDeleted: try await request("thread.delete", ["conversationId": .integer(7)])
  case .trashed: try await request("channels.delete")
  case .runtimeStopped: await runtime.stopProcess()
  case .timeout: break
  }
  #expect(await status(inThread.value) == (end == .timeout ? "timed_out" : "cancelled"))
  await #expect(throws: ProtocolError.self) { _ = try await client.call(cardAnswer(card, madeUpSecret, in: 7)) }
  let caller = ToolCaller(machineID: here, channelID: "b1", channelConversation: chat(7))
  #expect(await tools.call("use_secret", arguments: .object(reference), caller: caller).isError == !end.keepsReferences)
  // The main chat's own card is its own.
  if !end.closesMain {
    #expect(channels.cards.open.map(\.prompts) == [[mainCard]])
    _ = try await client.call(cardAnswer(mainCard, nil))
  }
  #expect(await status(inMain.value) == (end.closesMain ? "cancelled" : "declined"))
  #expect(channels.cards.open.isEmpty)
}

/// A thread is deleted at once, while its work may still be stopping.
@Test(.timeLimit(.minutes(1)))
func aDeletedThreadsUnfinishedWorkOpensNoCard() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush()])
  defer { host.finishLater() }
  let client = try await host.connect()
  while !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  let channels = host.server.channels
  let waiting = Task { try await callTool(runtime, "request_secret", fileRequest, in: 7) }
  let inMain = Task { try await callTool(runtime, "request_secret", fileRequest) }
  let card = try await openCard(channels, in: 7), mainCard = try await openCard(channels)

  _ = try await client.call(ChannelsCall(request: .object(["type": .string("thread.delete"), "channelId": .string("b1"),
                                                           "conversationId": .integer(7)])))
  #expect(try await status(waiting.value) == "cancelled")
  await #expect(throws: ProtocolError.self) { _ = try await client.call(cardAnswer(card, madeUpSecret, in: 7)) }
  var push = try #require(adaPush()["params"]?.objectValue)
  push["deletedThreads"] = json(#"[{"conversationId": 7, "deletedAt": 2000}]"#)
  _ = try await runtime.host("mirror.channel", .object(push))
  // The turn that asked, and one that comes after it.
  for turn in [10, 11] {
    let refused = try await callTool(runtime, "request_secret", fileRequest, in: 7, turn: turn)
    #expect(refused.isError)
  }
  #expect(channels.cards.open.map(\.prompts) == [[mainCard]])
  _ = try await client.call(cardAnswer(mainCard, nil))
  #expect(try await status(inMain.value) == "declined")
}

private enum TurnEnd: CaseIterable { case stop, turnEnd, runtimeStopped }

/// The request is on its way as its turn ends: it reached the server, and is carried out only after.
@Test(.timeLimit(.minutes(1)), arguments: TurnEnd.allCases)
private func aRequestOnItsWayOpensNoCardOnceItsTurnIsOver(_ end: TurnEnd) async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush()])
  defer { host.finishLater() }
  let client = try await host.connect()
  while !runtime.connected { try await Task.sleep(for: .milliseconds(10)) }
  let channels = host.server.channels
  while await !channels.isReady { try await Task.sleep(for: .milliseconds(10)) }
  while await channels.toolsForTests == nil { try await Task.sleep(for: .milliseconds(10)) }
  let tools = try #require(await channels.toolsForTests)
  let caller = ToolCaller(machineID: host.server.machineID, channelID: "b1", channelConversation: chat(7))
  let request = try toolCall("request_secret", fileRequest, in: 7)
  let late = channels.cards.turn(of: request)
  #expect(late != nil)

  switch end {
  case .stop:
    _ = try await client.call(ChannelsCall(request: .object(["type": .string("conversation.abort"), "channelId": .string("b1"),
                                                              "conversationId": .integer(7)])))
  case .turnEnd:
    _ = try await runtime.host("turn.ended", turnEnded(in: 7))
  case .runtimeStopped:
    await runtime.stopProcess()
    while channels.cards.turn(of: request) == late { try await Task.sleep(for: .milliseconds(10)) }
  }
  // The chat's next turn asks: its card is its own, and what comes late from the one before neither opens nor closes one.
  let next = channels.cards.turn(of: request)
  #expect(next != nil && next != late)
  let asked = Task { await tools.call("request_secret", arguments: .object(fileRequest), caller: caller, channelTurn: next) }
  let card = try await openCard(channels, in: 7)
  #expect(await status(tools.call("request_secret", arguments: .object(fileRequest), caller: caller, channelTurn: late)) == "cancelled")
  #expect(await status(tools.call("request_secret", arguments: .object(fileRequest), caller: caller)) == "cancelled")
  #expect(channels.cards.open.map(\.prompts) == [[card]])
  _ = try await client.call(cardAnswer(card, nil, in: 7))
  #expect(await status(asked.value) == "declined")
}

@Test(.timeLimit(.minutes(1)))
func aRequestSentJustBeforeItsTurnEndsLeavesNoCard() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush()])
  defer { host.finishLater() }
  try await host.startChannels(try await host.connect(), runtime)
  for _ in 0..<20 {
    let asked = try await runtime.host("tools.call", toolCall("request_secret", fileRequest, in: 7),
                                       then: .object(["type": .string("host"), "id": .string("ended"), "method": .string("turn.ended"),
                                                      "params": turnEnded(in: 7)]))
    #expect(try status(asked.decode(ToolResult.self)) == "cancelled")
    #expect(host.server.channels.cards.open.isEmpty)
  }
}

/// Two turns in a row in one chat, which `runs.changed` can show as one: the
/// chat never looks idle. Also when the next turn's call is all that tells.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aChatsNextTurnTakesNothingOfTheOneBefore(endIsSaid: Bool) async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush()])
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let channels = host.server.channels
  let request = fileRequest.merging(["clientRequestId": .string("same")]) { _, new in new }
  // Which chats have a turn running says nothing of which turn it is.
  func running() { runtime.push(json(#"{"type": "runs.changed", "channelId": "b1", "main": true, "threads": []}"#)) }

  running()
  let first = Task { try await callTool(runtime, "request_secret", request, turn: 10) }
  let card = try await openCard(channels)
  // Its own retry joins it.
  let retry = Task { try await callTool(runtime, "request_secret", request, turn: 10) }
  // Another turn's end, and a chat list that says idle too early or late, leave the card.
  _ = try await runtime.host("turn.ended", turnEnded(in: 1, turn: 9))
  _ = try await runtime.host("turn.ended", turnEnded(in: 7, turn: 10))
  runtime.push(json(#"{"type": "runs.changed", "channelId": "b1", "main": false, "threads": []}"#))
  _ = try await runtime.host("channels.list", .object([:]))
  #expect(channels.cards.open.map(\.prompts) == [[card]])

  if endIsSaid { _ = try await runtime.host("turn.ended", turnEnded(in: 1, turn: 10)) }
  running()
  let second = Task { try await callTool(runtime, "request_secret", request, turn: 14) }
  #expect(try await status(first.value) == "cancelled")
  #expect(try await status(retry.value) == "cancelled")
  var next = try await openCard(channels)
  while next == card { next = try await openCard(channels) }
  await #expect(throws: ProtocolError.self) { _ = try await client.call(cardAnswer(card, madeUpSecret)) }
  #expect(channels.cards.open.map(\.prompts) == [[next]])
  // The end of the turn before, however late, is not this one's.
  _ = try await runtime.host("turn.ended", turnEnded(in: 1, turn: 10))
  #expect(channels.cards.open.map(\.prompts) == [[next]])
  _ = try await client.call(cardAnswer(next, madeUpSecret))
  #expect(try await second.value.structuredContent?["file"]?.string != nil)

  // Nor does a third get what the second was answered.
  if endIsSaid { _ = try await runtime.host("turn.ended", turnEnded(in: 1, turn: 14)) }
  let third = Task { try await callTool(runtime, "request_secret", request, turn: 18) }
  _ = try await client.call(cardAnswer(try await openCard(channels), nil))
  #expect(try await status(third.value) == "declined")
}

/// No `turn.ended` came for the turn that asked: any Woven call of a later one closes its card.
@Test(.timeLimit(.minutes(1)))
func anyCallOfALaterTurnClosesTheCardOfTheOneBefore() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush()])
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  let channels = host.server.channels
  let first = Task { try await callTool(runtime, "request_secret", fileRequest, turn: 10) }
  let card = try await openCard(channels)
  // A call of the same turn, and a later turn of another chat, leave it.
  _ = try await callTool(runtime, "list_places", [:], turn: 10)
  _ = try await callTool(runtime, "list_places", [:], in: 7, turn: 14)
  #expect(channels.cards.open.map(\.prompts) == [[card]])
  _ = try await callTool(runtime, "list_places", [:], turn: 14)
  #expect(try await status(first.value) == "cancelled")
  await #expect(throws: ProtocolError.self) { _ = try await client.call(cardAnswer(card, madeUpSecret)) }
  #expect(channels.cards.open.isEmpty)

  // What comes late from an earlier turn, a request too, neither closes a later one's card nor opens its own.
  let later = Task { try await callTool(runtime, "request_secret", fileRequest, turn: 14) }
  let next = try await openCard(channels)
  _ = try await callTool(runtime, "list_places", [:], turn: 10)
  #expect(try await status(callTool(runtime, "request_secret", fileRequest, turn: 10)) == "cancelled")
  #expect(channels.cards.open.map(\.prompts) == [[next]])
  _ = try await client.call(cardAnswer(next, madeUpSecret))
  #expect(try await later.value.structuredContent?["file"]?.string != nil)
}

@Test(.timeLimit(.minutes(1)))
func aThreadsCardIsItsOwnBeforeTheLibraryHasTheChannel() async throws {
  let runtime = StandInChannelsRuntime()
  let host = try await TestServer.start(name: "Studio", runtime: runtime, channels: [adaPush()])
  defer { host.finishLater() }
  let client = try await host.connect()
  try await host.startChannels(client, runtime)
  // The library holds nothing of this channel yet.
  let inThread = Task { try await callTool(runtime, "request_secret", fileRequest, channel: "new", in: 7) }
  let inMain = Task { try await callTool(runtime, "request_secret", fileRequest, channel: "new") }
  let card = try await openCard(host.server.channels, channel: "new", in: 7)
  let mainCard = try await openCard(host.server.channels, channel: "new")
  #expect(Dictionary(uniqueKeysWithValues: host.server.channels.cards.open.map { ($0.conversationID, $0.main) }) == [1: true, 7: false])
  // Each follows its own turn.
  _ = try await runtime.host("turn.ended", turnEnded(channel: "new", in: 1))
  #expect(try await status(inMain.value) == "cancelled")
  #expect(host.server.channels.cards.open.map(\.prompts) == [[card]])
  await #expect(throws: ProtocolError.self) { _ = try await client.call(cardAnswer(mainCard, nil, channel: "new")) }
  _ = try await client.call(cardAnswer(card, nil, channel: "new", in: 7))
  #expect(try await status(inThread.value) == "declined")
}

@Test(.timeLimit(.minutes(1)))
func aMovingChannelLeavesItsCardsAndReferencesBehind() async throws {
  let machines = try await TwoMachines.start(channels: [adaPush()])
  defer { machines.finishLater() }
  let (a, b) = (machines.a, machines.b)
  while !machines.runtimeA.connected { try await Task.sleep(for: .milliseconds(10)) }
  try await saveExampleGateway(machines.onA)
  let earlier = Task { try await callTool(machines.runtimeA, "request_secret", gatewayRequest) }
  _ = try await machines.onA.call(cardAnswer(try await openCard(a.server.channels), madeUpSecret))
  let reference = ["secretRef": try #require(try await earlier.value.structuredContent?["secretRef"])]
  let asked = Task { try await callTool(machines.runtimeA, "request_secret", fileRequest) }
  let card = try await openCard(a.server.channels)

  try await move(machines.onA, "b1", to: b)
  #expect(try await status(asked.value) == "cancelled")
  for client in [machines.onA, machines.onB] {
    await #expect(throws: ProtocolError.self) { _ = try await client.call(cardAnswer(card, madeUpSecret)) }
  }
  #expect(try await callTool(machines.runtimeB, "use_secret", reference).isError)
  #expect(try await callTool(machines.runtimeA, "use_secret", reference).isError)
  #expect(a.server.channels.cards.open.isEmpty && b.server.channels.cards.open.isEmpty)
}

/// The channel runs on the target before the move is committed, so a thread may ask there meanwhile.
@Test(.timeLimit(.minutes(1)))
func aDeletionRefusedDuringAMoveLeavesTheCardAndTheReferences() async throws {
  let committing = Gate()
  let machines = try await TwoMachines.start(channels: [adaPush()], committing: committing)
  defer { machines.finishLater() }
  let (b, runtime) = (machines.b, machines.runtimeB)
  let channels = b.server.channels
  try await saveExampleGateway(machines.onB)
  defer { committing.open() }
  let moving = Task { try await move(machines.onA, "b1", to: b) }
  try await committing.reached()

  let earlier = Task { try await callTool(runtime, "request_secret", gatewayRequest, in: 7) }
  try await channels.cards.answer(cardAnswer(try await openCard(channels, in: 7), madeUpSecret, in: 7), local: true)
  let reference = ["secretRef": try #require(try await earlier.value.structuredContent?["secretRef"])]
  let asked = Task { try await callTool(runtime, "request_secret", fileRequest, in: 7) }
  let card = try await openCard(channels, in: 7)

  for request in [#"{"type": "thread.delete", "channelId": "b1", "conversationId": 7}"#, #"{"type": "channels.purge", "channelId": "b1"}"#] {
    let refused = await #expect(throws: ProtocolError.self) { try await channels.call(json(request), relayed: false) }
    #expect(refused?.code == .busy)
    #expect(channels.cards.open.map(\.prompts) == [[card]])
  }
  let used = try await callTool(runtime, "use_secret", reference, in: 7)
  #expect(!used.isError)

  committing.open()
  try await moving.value
  _ = try await machines.onB.call(cardAnswer(card, madeUpSecret, in: 7))
  #expect(try await asked.value.structuredContent?["file"]?.string != nil)
}
