import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

// A chat switching harness mid-conversation, between two stand-in harnesses
// of their own kinds: what each harness's native session is given, and what
// the chat says.

private let appVersion = "test"
private let kindB = RuntimeKind(rawValue: "standInB")

/// A server with both stand-in harnesses, or those given, in its own temporary data folder.
private struct TestServer {
  let server: WovenServer
  let folder: URL
  let socket: String

  static func start(folder: URL? = nil, runtimes: [any Runtime]) async throws -> TestServer {
    let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: nil, appVersion: appVersion, machineName: "test",
      tailnet: StandInTailnet(), runtimes: runtimes, discoveryInterval: .seconds(3600),
      foldersRoot: folder.appendingPathComponent("Folders", isDirectory: true))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    return TestServer(server: try await WovenServer.start(options), folder: folder, socket: socket)
  }

  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return client
  }
}

/// Sends a message, on `runtime` when given, and waits until the chat is idle again.
private func turn(_ client: Client, _ sessionID: String, _ text: String, on runtime: RuntimeKind? = nil,
                  thinking: String? = nil, permission: String? = nil) async throws {
  let subscription = try await client.subscribe(SubscribeSession(sessionID: sessionID))
  _ = try await client.call(SendTurn(sessionID: sessionID, text: text, runtime: runtime, thinking: thinking,
                                     permission: permission))
  for try await event in subscription.events where event == .runState(.idle) { break }
  try await client.unsubscribe(subscription.id)
}

private func replies(_ items: [SessionItem]) -> [String] {
  items.compactMap { if case .assistantMessage(let text, _) = $0.content { text } else { nil } }
}

private func notices(_ items: [SessionItem], _ kind: Notice.Kind) -> [Notice] {
  items.compactMap { if case .notice(let notice) = $0.content, notice.kind == kind { notice } else { nil } }
}

/// A harness this machine has but has not installed.
private struct Uninstalled: Runtime {
  let kind = RuntimeKind(rawValue: "standInC")
  func open(_ start: RuntimeStart) async throws -> any RuntimeSession { throw RuntimeError.nativeSessionGone }
  func status() async -> RuntimeStatus {
    RuntimeStatus(runtime: kind, name: "Stand-in C", installed: false, detail: "Its CLI is missing.")
  }
}

/// A harness installed here that cannot start.
private struct Broken: Runtime {
  struct Failure: Error, CustomStringConvertible { var description: String { "its process exited." } }
  let kind = RuntimeKind(rawValue: "standInD")
  func open(_ start: RuntimeStart) async throws -> any RuntimeSession { throw Failure() }
  func status() async -> RuntimeStatus { RuntimeStatus(runtime: kind, name: "Stand-in D", installed: true) }
}

/// A → B gives B the conversation so far in a new native session; B → A
/// picks A's own native session up again, given only what it missed; and
/// both harnesses' usage stays filed under the chat.
@Test(.timeLimit(.minutes(1)))
func aChatSwitchesHarnessAndBackHandingEachWhatItMissed() async throws {
  let storeA = StandInRuntime.NativeStore(), storeB = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(store: storeA), StandInRuntime(kind: kindB, store: storeB)])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  let handleA = try #require(try await machine.server.library.nativeSession(for: session.id)?.handle)

  try await turn(client, session.id, "pears", on: kindB)
  var items = try await client.call(SessionItems(sessionID: session.id))
  #expect(try await machine.server.library.session(session.id)?.runtime == kindB)
  // The switch is said before the message it went with, with what B was given.
  let switched = try #require(items.firstIndex { if case .notice(let notice) = $0.content { notice.kind == .harnessSwitched } else { false } })
  #expect(items[switched + 1].content == .userMessage(text: "pears"))
  let toB = try #require(notices(items, .harnessSwitched).last)
  #expect(toB.from?.runtime == StandInRuntime.kind && toB.to?.runtime == kindB && toB.to?.model == "stand-in")
  // It was given #1 to #3: the message, the reply and its tool call; a turn's end says nothing.
  #expect(toB.handoff == Notice.Handoff(strategy: .full, first: 1, last: 3))
  #expect(toB.text.hasPrefix("Switched from standIn · Stand-in to standInB · Stand-in, in a new session given the conversation so far"))
  // B starts a new native session, given the conversation so far before the person's words.
  let fromB = try #require(replies(items).last)
  #expect(fromB.hasPrefix("Turn 1: Until now standIn answered in this chat, which you have not taken part in yet."))
  #expect(fromB.contains("session \(session.id)") && fromB.contains("The conversation so far:\n#1 person: apples\n"))
  #expect(fromB.hasSuffix("\n\npears"))
  #expect(storeB.started == 1)
  // Only the person's words are saved as their message.
  #expect(items.compactMap { if case .userMessage(let text, _, _) = $0.content { text } else { nil } } == ["apples", "pears"])
  // A stays parked, to be picked up again.
  #expect(try await machine.server.library.parkedNativeSession(session.id, runtime: StandInRuntime.kind)?.handle == handleA)

  try await turn(client, session.id, "plums", on: StandInRuntime.kind)
  try await turn(client, session.id, "figs")
  items = try await client.call(SessionItems(sessionID: session.id))
  let backToA = try #require(notices(items, .harnessSwitched).last)
  #expect(backToA.handoff?.strategy == .delta && backToA.text.contains("picks up its earlier session in this chat"))
  // A resumes its own native session (its second turn) and is given only what came after its last item.
  #expect(storeA.started == 1 && storeA.resumed == 1)
  let fromA = replies(items).suffix(2)
  #expect(fromA.first?.hasPrefix("Turn 2: This chat went on since you last took part in it.") == true)
  // #1 to #4 it had; #5 and #10 are notices of the switches; #6 to #8 are B's turn.
  #expect(fromA.first?.contains("It is context, not a new request.\n\nWhat was said since:\n#6 person: pears\n#7 agent: Turn 1:") == true)
  // (B's reply echoes what B was given, its own notice #5 among it.)
  #expect(fromA.first?.contains("\n#10 notice") == false && fromA.first?.contains("\n#9 notice") == false)
  #expect(backToA.handoff == Notice.Handoff(strategy: .delta, first: 6, last: 8))
  #expect(fromA.first?.hasSuffix("\n\nplums") == true)
  // Level with the chat again, it is given nothing more.
  #expect(fromA.last == "Turn 3: figs")
  #expect(try await machine.server.library.nativeSession(for: session.id)?.seen == nil)
  // Every turn's end says what answered in it.
  #expect(notices(items, .turnEnded).map { $0.ran?.runtime } == [StandInRuntime.kind, kindB, StandInRuntime.kind, StandInRuntime.kind])

  // Usage of both harnesses' native sessions stays filed under the chat.
  let handleB = try #require(try await machine.server.library.parkedNativeSession(session.id, runtime: kindB)?.handle)
  let now = Date()
  try await machine.server.library.saveUsage([
    UsageEntry(id: "a:1", runtime: StandInRuntime.kind, nativeSession: handleA, model: "stand-in", at: now, input: 3, output: 1),
    UsageEntry(id: "b:1", runtime: kindB, nativeSession: handleB, model: "stand-in", at: now, input: 5, output: 1),
  ], source: UsageSource(id: "test"))
  let report = try await machine.server.library.usage(from: now.addingTimeInterval(-3600), to: now.addingTimeInterval(60),
                                                      periodSeconds: 3600)
  #expect(report.totals.input == 8 && report.groups.allSatisfy { $0.sessionID == session.id })
}

/// A turn that hands a harness what it missed and fails before saying
/// anything leaves it to the next turn, which hands it over again; one
/// stopped, or that ends as it should, having said nothing, took it.
@Test(.timeLimit(.minutes(1)))
func aHandoverThatFailsBeforeAnyOutputGoesAgainWithTheNextMessage() async throws {
  let storeB = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(), StandInRuntime(kind: kindB, store: storeB)])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  try await turn(client, session.id, "refuse this one", on: kindB)
  #expect(try await machine.server.library.nativeSession(for: session.id)?.seen == 0)

  try await turn(client, session.id, "pears")
  let items = try await client.call(SessionItems(sessionID: session.id))
  let reply = try #require(replies(items).last)
  // Its first turn: the refused one never counted, and it is given
  // everything again, its message too.
  #expect(reply.hasPrefix("Turn 1: Until now standIn answered"))
  #expect(reply.contains("#1 person: apples") && reply.contains("person: refuse this one") && reply.hasSuffix("\n\npears"))
  #expect(storeB.started == 1)
  #expect(try await machine.server.library.nativeSession(for: session.id)?.seen == nil)

  // A handover whose turn ends as it should, having said nothing, was taken.
  try await turn(client, session.id, "quiet now", on: StandInRuntime.kind)
  #expect(try await machine.server.library.nativeSession(for: session.id)?.seen == nil)

  // So was one stopped before it said anything: its harness has it.
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  var events = subscription.events.makeAsyncIterator()
  _ = try await client.call(SendTurn(sessionID: session.id, text: "hold this one", runtime: kindB))
  while let event = try await events.next(), event != .runState(.running) {}
  #expect(try await machine.server.library.nativeSession(for: session.id)?.handoffPending == true)
  _ = try await client.call(InterruptTurn(sessionID: session.id))
  while let event = try await events.next(), event != .runState(.idle) {}
  try await client.unsubscribe(subscription.id)
  #expect(try await machine.server.library.nativeSession(for: session.id)?.seen == nil)
  try await turn(client, session.id, "figs")
  #expect(replies(try await client.call(SessionItems(sessionID: session.id))).last == "Turn 2: figs")
  #expect(storeB.started == 1 && storeB.resumed == 1)
}

/// A server that stopped while a turn handed its native session what it
/// missed, with nothing said yet, cannot know whether it took that: the chat
/// goes on in a new native session, given the conversation so far.
@Test(.timeLimit(.minutes(1)))
func aRestartWhileHandingOverGoesOnInANewNativeSessionGivenTheConversationSoFar() async throws {
  let storeB = StandInRuntime.NativeStore()
  let first = try await TestServer.start(runtimes: [StandInRuntime(), StandInRuntime(kind: kindB, store: storeB)])
  defer { first.server.stopLater() }
  let client = try await first.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  // Switched to B, whose first turn says nothing yet.
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  var events = subscription.events.makeAsyncIterator()
  _ = try await client.call(SendTurn(sessionID: session.id, text: "hold pears", runtime: kindB))
  while let event = try await events.next(), event != .runState(.running) {}
  let handing = try #require(try await first.server.library.nativeSession(for: session.id))
  #expect(handing.handoffPending && handing.seen == 0 && handing.runtime == kindB)
  // The server stops there, as a crash leaves it: its library as it is on disk now.
  let crashed = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: crashed, withIntermediateDirectories: true)
  for name in ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm"]
  where FileManager.default.fileExists(atPath: first.folder.appendingPathComponent(name).path) {
    try FileManager.default.copyItem(at: first.folder.appendingPathComponent(name), to: crashed.appendingPathComponent(name))
  }

  let second = try await TestServer.start(folder: crashed, runtimes: [StandInRuntime(), StandInRuntime(kind: kindB, store: storeB)])
  defer { second.server.stopLater() }
  let again = try await second.connect()
  var items = try await again.call(SessionItems(sessionID: session.id))
  let interrupted = try #require(notices(items, .interrupted).last)
  #expect(interrupted.text.contains("new session, given the conversation so far"))
  try await turn(again, session.id, "plums")
  items = try await again.call(SessionItems(sessionID: session.id))
  let reply = try #require(replies(items).last)
  // A second native session of B, given everything, the held message too.
  #expect(reply.hasPrefix("Turn 1: Your earlier session for this chat was lost, so this is a new one."))
  #expect(reply.contains("#1 person: apples") && reply.contains("person: hold pears") && reply.hasSuffix("\n\nplums"))
  #expect(storeB.started == 2 && storeB.resumed == 0)
  #expect(try await second.server.library.nativeSession(for: session.id)?.seen == nil)
}

/// A turn that fails before it says anything, its native session level with
/// the chat, leaves its message to the next turn, which gives it again with
/// what was said since, and as no handover, which a restart would set the
/// native session aside for. One stopped, or that ends as it should, with
/// nothing said, took its message and any steered into it: its harness has them.
@Test(.timeLimit(.minutes(1)))
func aTurnThatFailsBeforeSayingAnythingLeavesItsMessageToTheNextOne() async throws {
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(store: store)])
  defer { machine.server.stopLater() }
  let library = machine.server.library
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  func last() async throws -> Int { try #require(try await client.call(SessionItems(sessionID: session.id)).last?.sequence) }
  func reply() async throws -> String { try #require(replies(try await client.call(SessionItems(sessionID: session.id))).last) }
  /// Sends a held message, with any steered into it, and stops it before it says anything.
  func stopped(_ text: String, steering steers: [String] = []) async throws -> Library.NativeSession? {
    let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
    var events = subscription.events.makeAsyncIterator()
    _ = try await client.call(SendTurn(sessionID: session.id, text: text))
    while let event = try await events.next(), event != .runState(.running) {}
    for steer in steers { _ = try await client.call(SendTurn(sessionID: session.id, text: steer)) }
    let running = try await library.nativeSession(for: session.id)
    _ = try await client.call(InterruptTurn(sessionID: session.id))
    while let event = try await events.next(), event != .runState(.idle) {}
    try await client.unsubscribe(subscription.id)
    return running
  }

  try await turn(client, session.id, "apples")
  #expect(try await library.nativeSession(for: session.id)?.seen == nil)
  // Failed.
  var before = try await last()
  try await turn(client, session.id, "refuse this one")
  #expect(try await library.nativeSession(for: session.id)?.seen == before)
  try await turn(client, session.id, "pears")
  let said = try await reply()
  #expect(said.hasPrefix("Turn 2: Your last turn ended before you answered"))
  #expect(said.contains("person: refuse this one") && said.hasSuffix("\n\npears") && !said.contains("person: apples"))
  #expect(try await library.nativeSession(for: session.id)?.seen == nil)

  // Given again, it is no handover.
  before = try await last()
  try await turn(client, session.id, "refuse that one")
  let giving = try #require(try await stopped("hold plums"))
  #expect(giving.seen == before && !giving.handoffPending)

  // Stopped before it said anything, it took its message, and one steered into it.
  #expect(try await library.nativeSession(for: session.id)?.seen == nil)
  before = try await last()
  let running = try #require(try await stopped("hold kiwis", steering: ["and limes"]))
  #expect(running.seen == before && !running.handoffPending)
  #expect(try await library.nativeSession(for: session.id)?.seen == nil)
  try await turn(client, session.id, "figs")
  #expect(try await reply() == "Turn 3: figs")

  // Ended as it should, a turn that said nothing took its message.
  try await turn(client, session.id, "quiet please")
  #expect(try await library.nativeSession(for: session.id)?.seen == nil)
  try await turn(client, session.id, "nuts")
  #expect(try await reply() == "Turn 5: nuts")
  #expect(store.started == 1)
}

/// A chat's first message that says nothing goes again with the next, its
/// native session having taken part: not told another harness answered, and
/// when lost, reported as any other.
@Test(.timeLimit(.minutes(1)))
func aChatsFirstMessageThatSaysNothingGoesAgainInANativeSessionThatTookPart() async throws {
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(store: store)])
  defer { machine.server.stopLater() }
  let library = machine.server.library
  let client = try await machine.connect()

  let chat = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, chat.id, "refuse hello")
  let native = try #require(try await library.nativeSession(for: chat.id))
  #expect(native.seen == 0 && !native.fresh)
  try await turn(client, chat.id, "again")
  let reply = try #require(replies(try await client.call(SessionItems(sessionID: chat.id))).last)
  #expect(reply.hasPrefix("Turn 1: Your last turn ended before you answered"))
  #expect(reply.contains("#1 person: refuse hello") && reply.hasSuffix("\n\nagain") && !reply.contains("answered in this chat"))
  #expect(store.started == 1)

  let lost = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Lost"))
  try await turn(client, lost.id, "refuse hello")
  _ = try await client.call(StopSession(sessionID: lost.id))
  store.forgetAll()
  let gone = await #expect(throws: ProtocolError.self) { _ = try await client.call(SendTurn(sessionID: lost.id, text: "again")) }
  #expect(gone?.code == .nativeSessionGone)
  _ = try await client.call(ContinueSession(sessionID: lost.id))
  try await turn(client, lost.id, "again")
  let continued = try #require(replies(try await client.call(SessionItems(sessionID: lost.id))).last)
  #expect(continued.hasPrefix("Turn 1: Your earlier session for this chat was lost, so this is a new one."))
  #expect(continued.contains("#1 person: refuse hello") && continued.hasSuffix("\n\nagain"))
}

/// A server that stopped while a turn said nothing yet, handing nothing
/// over, leaves its native session where the turn began: the next message
/// picks it up and gives it that turn's message again.
@Test(.timeLimit(.minutes(1)))
func aRestartBeforeATurnSaysAnythingGivesItsMessageAgainInTheSameNativeSession() async throws {
  let store = StandInRuntime.NativeStore()
  let first = try await TestServer.start(runtimes: [StandInRuntime(store: store)])
  defer { first.server.stopLater() }
  let client = try await first.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  let before = try #require(try await client.call(SessionItems(sessionID: session.id)).last?.sequence)
  let handle = try #require(try await first.server.library.nativeSession(for: session.id)?.handle)
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  var events = subscription.events.makeAsyncIterator()
  _ = try await client.call(SendTurn(sessionID: session.id, text: "hold pears"))
  while let event = try await events.next(), event != .runState(.running) {}
  let running = try #require(try await first.server.library.nativeSession(for: session.id))
  #expect(running.seen == before && !running.handoffPending)
  // The server stops there, as a crash leaves it: its library as it is on disk now.
  let crashed = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: crashed, withIntermediateDirectories: true)
  for name in ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm"]
  where FileManager.default.fileExists(atPath: first.folder.appendingPathComponent(name).path) {
    try FileManager.default.copyItem(at: first.folder.appendingPathComponent(name), to: crashed.appendingPathComponent(name))
  }

  let second = try await TestServer.start(folder: crashed, runtimes: [StandInRuntime(store: store)])
  defer { second.server.stopLater() }
  let again = try await second.connect()
  var items = try await again.call(SessionItems(sessionID: session.id))
  #expect(notices(items, .interrupted).last?.text.contains("may be cut short") == true)
  let kept = try #require(try await second.server.library.nativeSession(for: session.id))
  #expect(kept.handle == handle && kept.seen == before && !kept.continued && !kept.fresh)
  try await turn(again, session.id, "plums")
  items = try await again.call(SessionItems(sessionID: session.id))
  let reply = try #require(replies(items).last)
  #expect(reply.hasPrefix("Turn 2: Your last turn ended before you answered"))
  #expect(reply.contains("person: hold pears") && reply.hasSuffix("\n\nplums") && !reply.contains("person: apples"))
  #expect(store.started == 1 && store.resumed == 1)
  #expect(try await second.server.library.nativeSession(for: session.id)?.seen == nil)
}

/// Another thinking level on the same harness keeps its native session, and
/// the chat says what changed before the turn that runs with it.
@Test(.timeLimit(.minutes(1)))
func aChangeOfThinkingLevelKeepsTheNativeSessionAndIsSaid() async throws {
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(store: store)])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "one")
  _ = try await client.call(ConfigureSession(sessionID: session.id, thinking: "high"))
  try await turn(client, session.id, "two")
  // Chosen with the message, on the harness it runs on, it takes as a configure does.
  try await turn(client, session.id, "three", thinking: "low")

  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(replies(items) == ["Turn 1: one", "Turn 2: two", "Turn 3: three"])
  #expect(store.started == 1)
  let changes = notices(items, .modelChanged)
  #expect(changes.map(\.text) == ["Changed thinking level from the default to high.", "Changed thinking level from high to low."])
  #expect(changes.first?.from == RuntimeStamp(runtime: StandInRuntime.kind) && changes.first?.to?.thinking == "high")
  #expect(changes.first?.to?.model == nil)
  let changed = try #require(items.firstIndex { if case .notice(let notice) = $0.content { notice.kind == .modelChanged } else { false } })
  #expect(items[changed + 1].content == .userMessage(text: "two"))
  #expect(notices(items, .turnEnded).last?.ran?.thinking == "low")
}

/// A switch is refused to a channel, to a harness not installed here, and while
/// a turn runs, and a chat whose native session was lost is continued first.
@Test(.timeLimit(.minutes(1)))
func aSwitchIsRefusedToChannelsToAMissingHarnessAndWhileATurnRuns() async throws {
  let gate = StandInRuntime.Gate()
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(store: store, gate: gate), StandInRuntime(kind: kindB),
                                                      Uninstalled()])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))

  let toChannels = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SendTurn(sessionID: session.id, text: "hi", runtime: .channels))
  }
  #expect(toChannels?.code == .badRequest && toChannels?.message == "A channel's chat stays with the channels.")
  let missing = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SendTurn(sessionID: session.id, text: "hi", runtime: RuntimeKind(rawValue: "standInC")))
  }
  #expect(missing?.message.hasPrefix("Stand-in C is not installed on") == true && missing?.message.hasSuffix("Its CLI is missing.") == true)

  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  var events = subscription.events.makeAsyncIterator()
  _ = try await client.call(SendTurn(sessionID: session.id, text: "held"))
  while let event = try await events.next() { if case .text = event { break } }
  let busy = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SendTurn(sessionID: session.id, text: "now", runtime: kindB))
  }
  #expect(busy?.code == .busy)
  await gate.open()
  while let event = try await events.next() { if event == .runState(.idle) { break } }
  #expect(try await machine.server.library.session(session.id)?.runtime == StandInRuntime.kind)
  // Nothing was said of a switch that never happened.
  #expect(notices(try await client.call(SessionItems(sessionID: session.id)), .harnessSwitched).isEmpty)

  _ = try await client.call(StopSession(sessionID: session.id))
  store.forgetAll()
  _ = await #expect(throws: ProtocolError.self) { _ = try await client.call(SendTurn(sessionID: session.id, text: "on a")) }
  let gone = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SendTurn(sessionID: session.id, text: "on b", runtime: kindB))
  }
  #expect(gone?.code == .nativeSessionGone)
  _ = try await client.call(ContinueSession(sessionID: session.id))
  try await turn(client, session.id, "on b", on: kindB)
  #expect(try await machine.server.library.session(session.id)?.runtime == kindB)
}

/// A move leaves the native sessions of the harnesses a chat used before
/// where it was: switching back starts a new one, told of the move and given
/// the conversation so far.
@Test(.timeLimit(.minutes(1)))
func aMoveSetsAsideTheNativeSessionsOfOtherHarnesses() async throws {
  let storeA = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(store: storeA), StandInRuntime(kind: kindB)])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let folder = try await client.call(CreateFolder(name: "Site"))
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  try await turn(client, session.id, "pears", on: kindB)
  #expect(try await machine.server.library.parkedNativeSession(session.id, runtime: StandInRuntime.kind) != nil)

  _ = try await client.call(MoveSession(sessionID: session.id, machineID: machine.server.machineID, folderID: folder.id))
  #expect(try await machine.server.library.parkedNativeSession(session.id, runtime: StandInRuntime.kind) == nil)
  try await turn(client, session.id, "plums", on: StandInRuntime.kind)
  let items = try await client.call(SessionItems(sessionID: session.id))
  let reply = try #require(replies(items).last)
  #expect(storeA.started == 2 && storeA.lastDirectory == folder.path)
  #expect(reply.hasPrefix("Turn 1: This chat was just moved to another project or device"))
  #expect(reply.contains("#1 person: apples") && reply.hasSuffix("\n\nplums"))
  #expect(notices(items, .harnessSwitched).last?.handoff?.strategy == .full)
}

/// What a native session missed is the excerpt after its last item, without
/// notices, naming what it leaves out from there.
@Test
func whatANativeSessionMissedLeavesOutNoticesAndNamesGapsAfterItsLastItem() {
  func item(_ sequence: Int, _ content: ItemContent) -> SessionItem {
    SessionItem(id: "\(sequence)", sessionID: "s", sequence: sequence, createdAt: Date(), content: content)
  }
  let items = [
    item(4, .userMessage(text: "Seen already")),
    item(6, .notice(Notice(kind: .harnessSwitched, text: "Switched"))),
    item(7, .userMessage(text: "Pears?")),
    item(8, .notice(Notice(kind: .turnEnded, text: ""))),
    item(9, .assistantMessage(text: "Ripe.")),
  ]
  #expect(conversationExcerpt(items, after: 4) == "What was said since (left out here: #5):\n#7 person: Pears?\n#9 agent: Ripe.")
  #expect(excerptLines(items, after: 4).map(\.item.sequence) == [7, 9])
  // Only notices and a turn's end since: nothing worth a line.
  #expect(conversationExcerpt(Array(items.prefix(2)), after: 4) == nil && excerptLines(Array(items.prefix(2)), after: 4).isEmpty)
  // From the start, notices are part of the conversation.
  #expect(excerptLines(items).map(\.item.sequence) == [4, 6, 7, 9])
}

/// A scheduled task keeps to its own harness: a chat it continued that was
/// switched to another one is left, and the task goes on in a new chat.
@Test(.timeLimit(.minutes(1)))
func aTaskLeavesAChatSwitchedToAnotherHarnessForANewOneWithItsOwn() async throws {
  let machine = try await TestServer.start(runtimes: [StandInRuntime(), StandInRuntime(kind: kindB)])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  try await turn(client, session.id, "pears", on: kindB)
  _ = try await client.call(SaveSchedule(draft: ScheduleDraft(
    machineID: machine.server.machineID, kind: .task, title: "Report", prompt: "Write the report.", sessionID: session.id,
    runtime: StandInRuntime.kind, startsAt: Date().addingTimeInterval(1), timeZone: "UTC")))

  func taskRuns() async throws -> [SessionItem] {
    var found: [SessionItem] = []
    for listed in try await client.call(ListSessions()) {
      found += try await client.call(SessionItems(sessionID: listed.id)).filter { $0.author?.source == .scheduledTask }
    }
    return found
  }
  for _ in 0..<400 where try await taskRuns().isEmpty { try await Task.sleep(for: .milliseconds(25)) }
  let run = try #require(try await taskRuns().first)
  #expect(run.sessionID != session.id)
  #expect(try await machine.server.library.session(run.sessionID)?.runtime == StandInRuntime.kind)
}

/// While the other harness opens, which can take seconds, the chat can be
/// opened in another view, as it is still on its own harness; then it switches.
@Test(.timeLimit(.minutes(1)))
func theChatCanBeOpenedWhileTheOtherHarnessStarts() async throws {
  let opening = StandInRuntime.Gate()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(), StandInRuntime(kind: kindB, opening: opening)])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")

  let sending = Task { try await turn(client, session.id, "pears", on: kindB) }
  for _ in 0..<400 where await opening.waiting == 0 { try await Task.sleep(for: .milliseconds(25)) }
  let viewer = try await machine.connect()
  let view = try await viewer.subscribe(SubscribeSession(sessionID: session.id))
  #expect(view.reply.session.runtime == StandInRuntime.kind)
  try await viewer.unsubscribe(view.id)
  await opening.open()
  try await sending.value
  #expect(try await machine.server.library.session(session.id)?.runtime == kindB)
  #expect(replies(try await client.call(SessionItems(sessionID: session.id))).last?.hasSuffix("\n\npears") == true)
}

/// A move that comes while the other harness starts refuses the switch,
/// which would have opened it where the chat no longer works: the chat stays
/// on its own harness, for the person to send again.
@Test(.timeLimit(.minutes(1)))
func aMoveWhileTheOtherHarnessStartsRefusesTheSwitch() async throws {
  let opening = StandInRuntime.Gate()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(), StandInRuntime(kind: kindB, opening: opening)])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let folder = try await client.call(CreateFolder(name: "Site"))
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  // Its own harness is not running, so the move stops nothing.
  _ = try await client.call(StopSession(sessionID: session.id))

  let sending = Task { try await client.call(SendTurn(sessionID: session.id, text: "pears", runtime: kindB)) }
  for _ in 0..<400 where await opening.waiting == 0 { try await Task.sleep(for: .milliseconds(25)) }
  _ = try await client.call(MoveSession(sessionID: session.id, machineID: machine.server.machineID, folderID: folder.id))
  await opening.open()
  await #expect(throws: ProtocolError.self) { try await sending.value }
  #expect(try await machine.server.library.session(session.id)?.runtime == StandInRuntime.kind)
  #expect(replies(try await client.call(SessionItems(sessionID: session.id))).count == 1)
}

/// A switch runs with what the chat last ran with on that harness, else
/// with what a new chat there takes, the person's picks over either; and
/// `SwitchChoices` says the same before it.
@Test(.timeLimit(.minutes(1)))
func aSwitchRunsWithWhatTheChatHadThereElseWhatANewChatTakesWithThePersonsPicksOver() async throws {
  let machine = try await TestServer.start(runtimes: [StandInRuntime(), StandInRuntime(kind: kindB)])
  defer { machine.server.stopLater() }
  let library = machine.server.library
  let client = try await machine.connect()
  _ = try await client.call(SetSetting(key: RuntimeChoices.defaultsSetting(kindB),
                                       value: RuntimeChoices(thinking: "medium", permission: "ask").json))
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples", thinking: "high")

  // The first time: what a new chat with B takes, with the person's pick over it.
  #expect(try await client.call(SwitchChoices(sessionID: session.id, runtime: kindB))
            == RuntimeChoices(thinking: "medium", permission: "ask"))
  let firstUse = try await client.call(SwitchChoices(sessionID: session.id, runtime: kindB, permission: "auto"))
  #expect(firstUse == RuntimeChoices(thinking: "medium", permission: "auto"))
  try await turn(client, session.id, "pears", on: kindB, permission: "auto")
  var saved = try #require(try await library.session(session.id))
  // The model is the one B reports it runs with.
  #expect(saved.thinking == firstUse.thinking && saved.permission == firstUse.permission && saved.model == "stand-in")
  var items = try await client.call(SessionItems(sessionID: session.id))
  #expect(notices(items, .harnessSwitched).last?.to?.thinking == "medium")
  #expect(notices(items, .turnEnded).last?.ran?.thinking == "medium")

  // Back to A: what it ran with there.
  let earlierA = try #require(try await library.parkedNativeSession(session.id, runtime: StandInRuntime.kind)?.choices)
  #expect(earlierA.thinking == "high")
  #expect(try await client.call(SwitchChoices(sessionID: session.id, runtime: StandInRuntime.kind)) == earlierA)
  try await turn(client, session.id, "plums", on: StandInRuntime.kind)
  saved = try #require(try await library.session(session.id))
  #expect(saved.thinking == "high" && saved.permission == earlierA.permission)
  items = try await client.call(SessionItems(sessionID: session.id))
  #expect(notices(items, .turnEnded).last?.ran?.thinking == "high")

  // To B again: what it ran with there, with a level picked over it.
  let picked = try await client.call(SwitchChoices(sessionID: session.id, runtime: kindB, thinking: "low"))
  #expect(picked.thinking == "low" && picked.permission == "auto")
  try await turn(client, session.id, "figs", on: kindB, thinking: "low")
  saved = try #require(try await library.session(session.id))
  #expect(saved.thinking == "low" && saved.permission == "auto")
  items = try await client.call(SessionItems(sessionID: session.id))
  #expect(notices(items, .harnessSwitched).last?.handoff?.strategy == .delta)
  #expect(notices(items, .turnEnded).last?.ran?.thinking == "low")
}

/// A harness that cannot start leaves the chat as it was, saying so with a
/// failed handoff, and the person's message is not sent.
@Test(.timeLimit(.minutes(1)))
func aHarnessThatCannotStartLeavesTheChatAsItWas() async throws {
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(store: store), Broken()])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  let native = try #require(try await machine.server.library.nativeSession(for: session.id))

  let refused = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SendTurn(sessionID: session.id, text: "pears", runtime: RuntimeKind(rawValue: "standInD")))
  }
  #expect(refused?.code == .failed && refused?.message == "standInD could not start: its process exited.")
  var items = try await client.call(SessionItems(sessionID: session.id))
  let failed = try #require(notices(items, .harnessSwitched).last)
  #expect(failed.handoff?.failed == true && failed.text == refused?.message)
  #expect(failed.from?.runtime == StandInRuntime.kind && failed.to?.runtime == RuntimeKind(rawValue: "standInD"))
  #expect(!items.contains { $0.content == .userMessage(text: "pears") })
  #expect(try await machine.server.library.session(session.id)?.runtime == StandInRuntime.kind)
  let after = try #require(try await machine.server.library.nativeSession(for: session.id))
  #expect(after.runtime == native.runtime && after.handle == native.handle && after.seen == nil)

  // The chat goes on with its own harness, which missed nothing worth a line.
  try await turn(client, session.id, "figs")
  items = try await client.call(SessionItems(sessionID: session.id))
  #expect(replies(items).last == "Turn 2: figs")
  #expect(store.started == 1)
}

/// A switch waits while a question waits on the person.
@Test(.timeLimit(.minutes(1)))
func aSwitchIsRefusedWhileAQuestionWaits() async throws {
  let machine = try await TestServer.start(runtimes: [StandInRuntime(), StandInRuntime(kind: kindB)])
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  var events = subscription.events.makeAsyncIterator()
  _ = try await client.call(SendTurn(sessionID: session.id, text: "Ask me: a colour."))
  var asked: Prompt?
  while asked == nil, let event = try await events.next() { if case .awaiting(let prompt) = event { asked = prompt } }
  let prompt = try #require(asked)

  let busy = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SendTurn(sessionID: session.id, text: "pears", runtime: kindB))
  }
  #expect(busy?.code == .busy)
  _ = try await client.call(AnswerPrompt(sessionID: session.id, promptID: prompt.id, answer: .option("red")))
  while let event = try await events.next(), event != .runState(.idle) {}
  #expect(try await machine.server.library.session(session.id)?.runtime == StandInRuntime.kind)
  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(notices(items, .harnessSwitched).isEmpty && !items.contains { $0.content == .userMessage(text: "pears") })
}

/// Waits until `check` holds, for up to ten seconds.
private func eventually(_ check: () async throws -> Bool) async throws -> Bool {
  for _ in 0..<400 {
    if try await check() { return true }
    try await Task.sleep(for: .milliseconds(25))
  }
  return false
}

/// A row another machine wrote before a switch reached it (a pin) names
/// the harness the chat left, and replaces the row whole: the owner writes
/// the harness the chat runs on again, and the pin and local rename stay.
@Test(.timeLimit(.minutes(1)))
func aRowWrittenElsewhereBeforeASwitchReachedItDoesNotTakeTheChatBack() async throws {
  let storeB = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtimes: [StandInRuntime(), StandInRuntime(kind: kindB, store: storeB)])
  defer { machine.server.stopLater() }
  let library = machine.server.library
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  let stale = try #require(try await library.pull(after: 0).rows.last { $0.table == "sessions" && $0.id == session.id })
  try await turn(client, session.id, "pears", on: kindB)
  _ = try await client.call(UpdateSession(sessionID: session.id, title: "Renamed"))

  let other = UUID().uuidString.lowercased()
  let later = String(Int64(Date().timeIntervalSince1970 * 1000) + 60_000, radix: 16)
  let stamp = String(repeating: "0", count: 12 - later.count) + later + ".000000." + other
  var values = stale.values
  values["pinned"] = .integer(1)
  _ = try await library.apply(SyncPage(rows: [SyncRow(table: "sessions", id: session.id, stamp: stamp, deleted: false, values: values)],
                                       next: 0, more: false), from: other)
  #expect(try await eventually { try await library.session(session.id)?.runtime == kindB })
  #expect(try await library.session(session.id)?.pinned == true)
  #expect(try await library.session(session.id)?.title == "Renamed")
  try await turn(client, session.id, "plums")
  #expect(replies(try await client.call(SessionItems(sessionID: session.id))).last == "Turn 2: plums")
  #expect(storeB.started == 1)
}
