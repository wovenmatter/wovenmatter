import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private let appVersion = "test"

/// A server with its own temporary data folder and a short socket path.
private struct TestServer {
  let server: WovenServer
  let folder: URL
  let socket: String

  static func start(folder: URL? = nil, runtime: any Runtime, tailnet: StandInTailnet = StandInTailnet(),
                    listen: Bool = false) async throws -> TestServer {
    let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil, appVersion: appVersion,
      machineName: "test", tailnet: tailnet, runtimes: [runtime], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    let server = try await WovenServer.start(options)
    return TestServer(server: server, folder: folder, socket: socket)
  }

  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return client
  }
}

/// Sends a turn and waits until the session is idle again.
private func turn(_ client: Client, _ sessionID: String, _ text: String) async throws {
  let subscription = try await client.subscribe(SubscribeSession(sessionID: sessionID))
  _ = try await client.call(SendTurn(sessionID: sessionID, text: text))
  for try await event in subscription.events where event == .runState(.idle) { break }
  try await client.unsubscribe(subscription.id)
}

/// What a subscriber shows: its snapshot with the events after it applied.
private struct View {
  var items: [SessionItem]
  var inProgress: [LiveItem]
  var run: RunState

  init(_ snapshot: SessionSnapshot) {
    items = snapshot.items
    inProgress = snapshot.inProgress
    run = snapshot.run
  }

  mutating func apply(_ event: SessionEvent) {
    switch event {
    case .itemStarted(let item): inProgress.append(item)
    case .text(let id, let delta):
      if let index = inProgress.firstIndex(where: { $0.id == id }), case .assistantMessage(let text, _) = inProgress[index].content {
        inProgress[index].content = .assistantMessage(text: text + delta)
      }
    case .toolActivity(let id, let call):
      if let index = inProgress.firstIndex(where: { $0.id == id }) { inProgress[index].content = .toolCall(call) }
    case .toolOutput(let id, let delta):
      if let index = inProgress.firstIndex(where: { $0.id == id }), case .toolCall(var call) = inProgress[index].content {
        call.output = (call.output ?? "") + delta
        inProgress[index].content = .toolCall(call)
      }
    case .itemFinished(let item):
      inProgress.removeAll { $0.id == item.id }
      items.append(item)
    case .itemDropped(let id): inProgress.removeAll { $0.id == id }
    case .runState(let state): run = state
    case .awaiting, .answered, .configuration: break
    }
  }
}

private func assistantTexts(_ items: [SessionItem]) -> [String] {
  items.compactMap { if case .assistantMessage(let text, _) = $0.content { text } else { nil } }
}

/// Waits until `condition` holds; the test's time limit ends a wait that never does.
private func waitUntil(_ condition: () async -> Bool) async throws {
  while !(await condition()) { try await Task.sleep(for: .milliseconds(5)) }
}

@Test(.timeLimit(.minutes(1)))
func aNewSessionShowsItsSavedChoicesWhileItsRuntimeOpensAndItsOwnOnceItHas() async throws {
  let opening = StandInRuntime.Gate()
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtime: StandInRuntime(store: store, opening: opening))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  _ = try await client.call(SetSetting(key: "agentDefaults.\(StandInRuntime.kind.rawValue)",
                                       value: .object(["model": .string("quick"), "thinking": .string("high")])))

  // The reply does not wait for the runtime, which is held as it opens.
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  #expect(session.model == "quick" && session.thinking == "high")
  try await waitUntil { await opening.waiting == 1 }
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  #expect(subscription.reply.configuration.model == "quick")
  #expect(subscription.reply.configuration.thinking == "high")
  // This machine has never seen the runtime, so its options are still to come.
  #expect(subscription.reply.configuration.models.isEmpty)
  #expect(subscription.reply.configuration.awaitingOptions == true)
  #expect(store.started == 0)

  await opening.open()
  var reported: SessionConfiguration?
  for try await event in subscription.events {
    if case .configuration(let configuration) = event, configuration.awaitingOptions == nil {
      reported = configuration
      break
    }
  }
  #expect(reported?.models.map(\.id) == ["stand-in"])
  #expect(store.started == 1 && store.running == 1)
}

@Test(.timeLimit(.minutes(1)))
func aChatOpensAtOnceWhileItsRuntimeResumesForAMessage() async throws {
  let store = StandInRuntime.NativeStore()
  let first = try await TestServer.start(runtime: StandInRuntime(store: store))
  let earlier = try await first.connect()
  let session = try await earlier.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(earlier, session.id, "one")
  await first.server.stop()

  let opening = StandInRuntime.Gate()
  let second = try await TestServer.start(folder: first.folder, runtime: StandInRuntime(store: store, opening: opening))
  defer { second.server.stopLater() }
  let client = try await second.connect()
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  let sent = Task { try await client.call(SendTurn(sessionID: session.id, text: "two")) }
  try await waitUntil { await opening.waiting == 1 }
  // Another view opens the chat while the runtime resumes for the message.
  let other = try await second.connect()
  let later = try await other.subscribe(SubscribeSession(sessionID: session.id))
  #expect(later.reply.items == subscription.reply.items)
  #expect(later.reply.configuration.models.map(\.id) == ["stand-in"])
  #expect(store.resumed == 0)

  await opening.open()
  _ = try await sent.value
  for try await event in later.events where event == .runState(.idle) { break }
  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(assistantTexts(items) == ["Turn 1: one", "Turn 2: two"])
  #expect(store.started == 1 && store.resumed == 1)
}

@Test(.timeLimit(.minutes(1)))
func aMessageSentWhileTheRuntimeOpensGoesOnceItHasOpened() async throws {
  let opening = StandInRuntime.Gate()
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtime: StandInRuntime(store: store, opening: opening))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await waitUntil { await opening.waiting == 1 }
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  let sent = Task { try await client.call(SendTurn(sessionID: session.id, text: "hello")) }
  // The send waits for the open already under way rather than starting one.
  try await Task.sleep(for: .milliseconds(100))
  #expect(await opening.waiting == 1)

  await opening.open()
  _ = try await sent.value
  for try await event in subscription.events where event == .runState(.idle) { break }
  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(items.filter { $0.content == .userMessage(text: "hello") }.count == 1)
  #expect(assistantTexts(items) == ["Turn 1: hello"])
  #expect(store.started == 1 && store.running == 1)
}

@Test(.timeLimit(.minutes(1)))
func aRuntimeThatOpensAsItsSessionIsDeletedOrItsServerStopsIsStopped() async throws {
  let opening = StandInRuntime.Gate()
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtime: StandInRuntime(store: store, opening: opening))
  let client = try await machine.connect()
  let deleted = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Deleted"))
  try await waitUntil { await opening.waiting == 1 }
  let deletion = Task { try await client.call(DeleteSession(sessionID: deleted.id)) }
  // Room for the deletion to reach the opening before it is let through.
  try await Task.sleep(for: .milliseconds(500))
  await opening.open()
  _ = try await deletion.value
  #expect(store.started == 1 && store.running == 0)
  #expect(try await machine.server.library.nativeSession(for: deleted.id) == nil)

  let held = StandInRuntime.Gate()
  let second = try await TestServer.start(runtime: StandInRuntime(store: store, opening: held))
  let kept = try await (try await second.connect()).call(CreateSession(runtime: StandInRuntime.kind, title: "Kept"))
  try await waitUntil { await held.waiting == 1 }
  let stopping = Task { await second.server.stop() }
  try await Task.sleep(for: .milliseconds(100))
  await held.open()
  await stopping.value
  #expect(store.started == 2 && store.running == 0)
  #expect(!kept.id.isEmpty)
  await machine.server.stop()
}

@Test(.timeLimit(.minutes(1)))
func streamedSessionIsSavedOnceAndALateSubscriberSeesAConsistentView() async throws {
  let gate = StandInRuntime.Gate()
  let machine = try await TestServer.start(runtime: StandInRuntime(gate: gate))
  defer { machine.server.stopLater() }
  let early = try await machine.connect()
  let session = try await early.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let first = try await early.subscribe(SubscribeSession(sessionID: session.id))
  var earlyView = View(first.reply)
  var earlyEvents = first.events.makeAsyncIterator()

  _ = try await early.call(SendTurn(sessionID: session.id, text: "hello"))
  // Wait for the first piece of text; the turn is now held mid-message.
  while let event = try await earlyEvents.next() {
    earlyView.apply(event)
    if case .text = event { break }
  }

  let late = try await machine.connect()
  let second = try await late.subscribe(SubscribeSession(sessionID: session.id))
  var lateView = View(second.reply)
  #expect(lateView.items.map(\.content) == [.userMessage(text: "hello")])
  #expect(lateView.inProgress.map(\.content) == [.assistantMessage(text: "Turn 1: ")])
  #expect(lateView.run == .running)

  await gate.open()
  for try await event in second.events {
    lateView.apply(event)
    if event == .runState(.idle) { break }
  }
  while let event = try await earlyEvents.next() {
    earlyView.apply(event)
    if event == .runState(.idle) { break }
  }

  let saved = try await late.call(SessionItems(sessionID: session.id))
  #expect(saved.count == 4)
  #expect(Set(saved.map(\.id)).count == 4)
  // The turn's end is saved last, so the view that joined mid-turn, the one
  // that watched it and the saved chat all time it the same.
  #expect(saved.last?.content == .notice(Notice(kind: .turnEnded, text: "")))
  #expect(saved.dropLast().allSatisfy { $0.createdAt <= saved.last!.createdAt })
  #expect(assistantTexts(saved) == ["Turn 1: hello"])
  #expect(lateView.items == saved)
  #expect(earlyView.items == saved)
  #expect(lateView.inProgress.isEmpty && earlyView.inProgress.isEmpty)
}

/// A chat opens with its messages and its work log abridged, a page by
/// messages at a time, each from the start of a turn; its tool calls come
/// whole by id, and live ones are whole as they finish.
@Test(.timeLimit(.minutes(1)))
func aChatOpensWithItsMessagesAndItsToolCallsComeWholeWhenAskedFor() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  // Turns as a runtime saves them: the message, a thought, a review and a
  // task its runtime reports as thinking, a call with a long output, a
  // script that called a tool, the reply and the turn's end. The fifth turn
  // the runtime starts by itself; the person's last message has no reply yet.
  let library = machine.server.library
  let turns = SessionItems.pageMessages * 3 / 4
  for number in 1...turns {
    let contents: [ItemContent] = [
      .userMessage(text: "Question \(number)"),
      .toolCall(ToolCall(name: "thinking", input: "", output: "**Planning**\n\nStep \(number)", title: "Thinking", kind: .thinking)),
      .toolCall(ToolCall(name: "think", input: #"{"review":"rm -rf build"}"#, output: "Approved", title: "Review", kind: .thinking)),
      .toolCall(ToolCall(name: "think", input: #"{"description":"Fetch notes","prompt":"Read the notes"}"#,
                         output: String(repeating: "r", count: 20_000), title: "Fetch notes", kind: .thinking)),
      .toolCall(ToolCall(name: "Read", input: #"{"path":"/tmp/\#(number).txt"}"#, output: String(repeating: "x", count: 20_000),
                         title: "Read \(number).txt", kind: .read)),
      .toolCall(ToolCall(name: "execute", input: "await tools.read()", output: "done", kind: .code,
                         calls: [ToolCall(name: "read", input: "{}", output: "")])),
      .assistantMessage(text: "Answer \(number)"),
      .notice(Notice(kind: .turnEnded, text: "")),
    ]
    for content in number == 5 ? Array(contents.dropFirst()) : contents {
      _ = try await library.appendItem(sessionID: session.id, content: content)
    }
  }
  _ = try await library.appendItem(sessionID: session.id, content: .userMessage(text: "Question \(turns + 1)"))
  let saved = try await client.call(SessionItems(sessionID: session.id))
  let whole = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
  func messages(_ items: [SessionItem]) -> Int {
    items.filter { if case .userMessage = $0.content { true } else if case .assistantMessage = $0.content { true } else { false } }.count
  }
  /// Each item as a page carries it: a tool call other than a thought
  /// without its input, output and script calls, everything else whole.
  func expectAbridged(_ page: [SessionItem]) throws {
    for item in page {
      let full = try #require(whole[item.id])
      guard case .toolCall(let call) = full.content, call.kind != .thinking || call.input.contains("prompt") else {
        #expect(item == full)
        continue
      }
      var abridged = call
      abridged.input = ""
      abridged.output = nil
      abridged.calls = nil
      abridged.abridged = true
      #expect(item.content == .toolCall(abridged))
    }
  }

  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  let snapshot = subscription.reply.items
  // The newest messages, from the start of the oldest one's turn: that is
  // a reply, so its question comes too.
  #expect(messages(snapshot) == SessionItems.pageMessages + 1)
  let first = try #require(snapshot.first)
  #expect(first.content == .userMessage(text: "Question \(turns - SessionItems.pageMessages / 2 + 1)"))
  #expect(snapshot.map(\.sequence) == Array(first.sequence...saved.count))
  try expectAbridged(snapshot)

  // A page back holds what is left, from the session's first item, and a
  // smaller one starts where the turn the runtime started by itself does.
  let older = try await client.call(SessionItems(sessionID: session.id, beforeSequence: first.sequence,
                                                 messages: SessionItems.pageMessages))
  #expect(older.map(\.sequence) == Array(1..<first.sequence))
  try expectAbridged(older)
  let ownTurn = try #require(saved.first { $0.content == .assistantMessage(text: "Answer 5") })
  let sinceOwnTurn = messages(saved.filter { $0.sequence >= ownTurn.sequence && $0.sequence < first.sequence })
  let fromOwnTurn = try await client.call(SessionItems(sessionID: session.id, beforeSequence: first.sequence,
                                                       messages: sinceOwnTurn))
  #expect(fromOwnTurn.map(\.sequence) == Array((ownTurn.sequence - 5)..<first.sequence))

  // The calls of the work log, whole by id, in order, a reply's size at a time.
  let calls = snapshot.filter { if case .toolCall(let call) = $0.content { call.abridged == true } else { false } }
  let fetched = try await client.call(SessionItems(sessionID: session.id, ids: calls.map(\.id).reversed() + ["no-such-item"]))
  #expect(fetched == calls.map { whole[$0.id]! })
  #expect(try await library.items(sessionID: session.id, ids: calls.map(\.id), byteBudget: 1) == [whole[calls[0].id]!])

  // A call that finishes live is whole.
  _ = try await client.call(SendTurn(sessionID: session.id, text: "live"))
  var finished: [SessionItem] = []
  for try await event in subscription.events {
    if case .itemFinished(let item) = event { finished.append(item) }
    if event == .runState(.idle) { break }
  }
  let echo = try #require(finished.lazy.compactMap { if case .toolCall(let call) = $0.content { call } else { nil } }.first)
  #expect(echo.input == #"{"text":"live"}"# && echo.output == "live" && echo.abridged == nil)
}

@Test(.timeLimit(.minutes(1)))
func aStoppedTurnIsSavedAsStopped() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime(gate: StandInRuntime.Gate()))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  var events = subscription.events.makeAsyncIterator()
  _ = try await client.call(SendTurn(sessionID: session.id, text: "held"))
  while let event = try await events.next() { if case .text = event { break } }
  _ = try await client.call(InterruptTurn(sessionID: session.id))
  while let event = try await events.next() { if event == .runState(.idle) { break } }

  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(items.last?.content == .notice(Notice(kind: .turnEnded, text: "stopped")))
}

@Test(.timeLimit(.minutes(1)))
func aTurnStillRunningAtARestartIsSaidToBeCutShortAfterAnEndedOne() async throws {
  let store = StandInRuntime.NativeStore()
  let first = try await TestServer.start(runtime: StandInRuntime(store: store))
  let client = try await first.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "one")
  #expect(try await first.server.library.sessionsStoppedMidTurn().isEmpty)
  // A turn the runtime started by itself was running, nothing of it saved yet, when the server stopped.
  try await first.server.library.setTurnRunning(session.id, true)
  await first.server.stop()

  let second = try await TestServer.start(folder: first.folder, runtime: StandInRuntime(store: store))
  defer { second.server.stopLater() }
  let items = try await (try await second.connect()).call(SessionItems(sessionID: session.id))
  guard case .notice(let notice)? = items.last?.content else { Issue.record("no notice"); return }
  #expect(notice.kind == .interrupted)
}

@Test(.timeLimit(.minutes(1)))
func aMessageSentDuringATurnSteersItAndIsSavedOnceInOrder() async throws {
  let gate = StandInRuntime.Gate()
  let machine = try await TestServer.start(runtime: StandInRuntime(gate: gate))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  var events = subscription.events.makeAsyncIterator()
  _ = try await client.call(SendTurn(sessionID: session.id, text: "one"))
  while let event = try await events.next() {
    if case .text = event { break }
  }

  _ = try await client.call(SendTurn(sessionID: session.id, text: "two"))
  await gate.open()
  var runStates: [RunState] = []
  while let event = try await events.next() {
    if case .runState(let state) = event { runStates.append(state) }
    if event == .runState(.idle) { break }
  }

  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(runStates == [.idle])
  #expect(items.count == 6 && Set(items.map(\.id)).count == 6)
  #expect(Array(items.prefix(4).map(\.content)) == [
    .userMessage(text: "one"), .assistantMessage(text: "Turn 1: "), .userMessage(text: "two"), .assistantMessage(text: "one + two"),
  ])
}

@Test(.timeLimit(.minutes(1)))
func aSteerTheRuntimeAnswersAfterAWovenToolCallLetsThatCallThrough() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime(gate: StandInRuntime.Gate()))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  let arguments = String(decoding: try Wire.encoder.encode(JSONValue.object(["html": .string("<title>Chart</title><p>bars</p>")])),
                         as: UTF8.self)
  _ = try await client.call(SendTurn(sessionID: session.id, text: "woven render_html \(arguments)"))
  // The visual reply's tool call goes once this message is steered in, and the
  // runtime answers the steer only when the call, which publishes the visual reply
  // in this session, has returned.
  _ = try await client.call(SendTurn(sessionID: session.id, text: "two"))
  for try await event in subscription.events where event == .runState(.idle) { break }

  let items = try await client.call(SessionItems(sessionID: session.id)).map(\.content)
  let reply = items.firstIndex { if case .visualReply = $0 { true } else { false } }
  let steered = items.indices.filter { items[$0] == .userMessage(text: "two") }
  #expect(steered.count == 1 && reply != nil && reply! < steered[0])
}

@Test(.timeLimit(.minutes(1)))
func aCallIsSavedWithWhereItStartedEvenWhenWhatItMadeIsSavedFirst() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let arguments = String(decoding: try Wire.encoder.encode(JSONValue.object(["html": .string("<title>Chart</title><p>bars</p>")])),
                         as: UTF8.self)
  try await turn(client, session.id, "code woven render_html \(arguments)")

  let items = try await client.call(SessionItems(sessionID: session.id))
  let reply = items.first { if case .visualReply = $0.content { true } else { false } }
  let script = items.first { if case .toolCall(let call) = $0.content { call.kind == .code } else { false } }
  guard let reply, let script, case .toolCall(let call) = script.content else { Issue.record("no reply or script"); return }
  // Saved when it finished, after the reply it made, and counted as started
  // after the person's message, before that reply.
  #expect(reply.sequence < script.sequence)
  #expect(call.start?.after == items.first?.sequence)
  #expect((call.start?.after ?? .max) < reply.sequence)
}

@Test func anUpdateKeepsWhereACallStartedAndAThoughtsTitle() {
  let start = ToolCallStart(after: 3, order: 2)
  let named = ToolCall(name: "thinking", input: "", title: "Planning the fix", kind: .thinking, start: start)
  let generic = ToolCall(name: "thinking", input: "", output: "more", title: "Thinking", kind: .thinking)
  let update = SessionHost.updated(generic, from: named)
  #expect(update.start == start && update.title == "Planning the fix" && update.output == "more")
  let renamed = ToolCall(name: "thinking", input: "", title: "Weighing options", kind: .thinking)
  #expect(SessionHost.updated(renamed, from: named).title == "Weighing options")
}

@Test(.timeLimit(.minutes(1)))
func aTurnTheRuntimeStartsItselfRunsAndIsSavedWithoutAnotherMessage() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  _ = try await client.call(SendTurn(sessionID: session.id, text: "then more"))
  var runStates: [RunState] = []
  for try await event in subscription.events {
    if case .runState(let state) = event { runStates.append(state) }
    if runStates.count == 4 { break }
  }

  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(runStates == [.running, .idle, .running, .idle])
  #expect(assistantTexts(items) == ["Turn 1: then more", "On my own: then more"])
}

@Test(.timeLimit(.minutes(1)))
func whatThePersonHasOpenReachesTheRuntimeButIsNotSaved() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  _ = try await client.call(SendTurn(sessionID: session.id, text: "hello", context: "Workspace snapshot: Plans"))
  for try await event in subscription.events where event == .runState(.idle) { break }

  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(items.first?.content == .userMessage(text: "hello"))
  #expect(assistantTexts(items) == ["Turn 1: Workspace snapshot: Plans\n\nhello"])
}

@Test(.timeLimit(.minutes(1)))
func secondServerReceivesTheSessionBySyncAndServesItReadOnly() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(runtime: StandInRuntime(), tailnet: tailnetA, listen: true)
  let b = try await TestServer.start(runtime: StandInRuntime(), tailnet: tailnetB, listen: true)
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()

  let onA = try await a.connect()
  let session = try await onA.call(CreateSession(runtime: StandInRuntime.kind, title: "Owned by A"))
  try await turn(onA, session.id, "hello")
  let onAItems = try await onA.call(SessionItems(sessionID: session.id))

  let onB = try await b.connect()
  var copied: [SessionItem] = []
  for _ in 0..<200 where copied.count < onAItems.count {
    copied = try await onB.call(SessionItems(sessionID: session.id))
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(copied == onAItems)
  #expect(try await onB.call(ListSessions()).map(\.machineID) == [a.server.machineID])
  #expect(try await onB.call(ListMachines()).first { $0.machine.id == a.server.machineID }?.online == true)

  let refused = await #expect(throws: ProtocolError.self) {
    _ = try await onB.call(SendTurn(sessionID: session.id, text: "from b"))
  }
  #expect(refused?.code == .notOwner)
  #expect(refused?.machineID == a.server.machineID)
  #expect(try await onB.call(SessionItems(sessionID: session.id)) == onAItems)
}

@Test(.timeLimit(.minutes(1)))
func restartResumesTheSameNativeSession() async throws {
  let store = StandInRuntime.NativeStore()
  let first = try await TestServer.start(runtime: StandInRuntime(store: store))
  let client = try await first.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "one")
  await first.server.stop()

  let second = try await TestServer.start(folder: first.folder, runtime: StandInRuntime(store: store))
  defer { second.server.stopLater() }
  let again = try await second.connect()
  try await turn(again, session.id, "two")

  let items = try await again.call(SessionItems(sessionID: session.id))
  #expect(items.map(\.sequence) == Array(1...8))
  #expect(assistantTexts(items) == ["Turn 1: one", "Turn 2: two"])
  #expect(store.started == 1)
  #expect(store.resumed == 1)
}

@Test(.timeLimit(.minutes(1)))
func lostNativeSessionGivesANoticeAndNeverAFreshSession() async throws {
  let store = StandInRuntime.NativeStore()
  let first = try await TestServer.start(runtime: StandInRuntime(store: store))
  let client = try await first.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "one")
  await first.server.stop()
  store.forgetAll()

  let second = try await TestServer.start(folder: first.folder, runtime: StandInRuntime(store: store))
  defer { second.server.stopLater() }
  let again = try await second.connect()
  for _ in 0..<2 {
    let error = await #expect(throws: ProtocolError.self) {
      _ = try await again.call(SendTurn(sessionID: session.id, text: "two"))
    }
    #expect(error?.code == .nativeSessionGone)
  }

  let items = try await again.call(SessionItems(sessionID: session.id))
  #expect(items.count == 5)
  guard case .notice(let notice) = items.last?.content else {
    Issue.record("The last item is not a notice")
    return
  }
  #expect(notice.kind == .nativeSessionGone)
  #expect(store.started == 1)
  let snapshot = try await again.subscribe(SubscribeSession(sessionID: session.id)).reply
  #expect(snapshot.run == .nativeSessionGone)
}

@Test(.timeLimit(.minutes(1)))
func continuingALostChatGoesOnInANewNativeSessionPointedToTheSavedConversation() async throws {
  let store = StandInRuntime.NativeStore()
  let first = try await TestServer.start(runtime: StandInRuntime(store: store))
  let client = try await first.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")
  await first.server.stop()
  store.forgetAll()

  let second = try await TestServer.start(folder: first.folder, runtime: StandInRuntime(store: store))
  let again = try await second.connect()
  _ = await #expect(throws: ProtocolError.self) {
    _ = try await again.call(SendTurn(sessionID: session.id, text: "two"))
  }
  _ = try await again.call(ContinueSession(sessionID: session.id))
  // Once only: a chat that has not lost its native session is left as it is.
  _ = try await again.call(ContinueSession(sessionID: session.id))
  var items = try await again.call(SessionItems(sessionID: session.id))
  #expect(items.count == 6)
  guard case .notice(let notice) = items.last?.content else {
    Issue.record("The last item is not a notice")
    return
  }
  #expect(notice.kind == .nativeSessionContinued)
  #expect(try await again.subscribe(SubscribeSession(sessionID: session.id)).reply.run == .idle)
  #expect(try await second.server.library.nativeSession(for: session.id)?.continued == true)
  await second.server.stop()

  // A restart before the next message still points the new one to the saved conversation.
  let third = try await TestServer.start(folder: first.folder, runtime: StandInRuntime(store: store))
  defer { third.server.stopLater() }
  let last = try await third.connect()
  try await turn(last, session.id, "two")
  try await turn(last, session.id, "three")
  items = try await last.call(SessionItems(sessionID: session.id))
  let replies = assistantTexts(items)
  #expect(replies.count == 3)
  #expect(replies[0] == "Turn 1: apples")
  // The new native session's first turn is told where the conversation is
  // saved, by its session id, and never given the conversation itself.
  #expect(replies[1].hasPrefix("Turn 1: Your earlier session for this chat was lost"))
  #expect(replies[1].contains("session \(session.id)") && replies[1].contains("read_session"))
  #expect(replies[1].hasSuffix("\n\ntwo") && !replies[1].contains("apples"))
  #expect(replies[2] == "Turn 2: three")
  // Only what the person wrote is saved, in the same chat.
  let sent = items.compactMap { item -> String? in
    if case .userMessage(let text, _) = item.content { text } else { nil }
  }
  #expect(sent == ["apples", "two", "three"])
  #expect(store.started == 2)
  let native = try await third.server.library.nativeSession(for: session.id)
  #expect(native?.continued == false && native?.gone == false && native?.handle.isEmpty == false)
}

@Test(.timeLimit(.minutes(1)))
func aContinuedChatWithoutHistoryToolsIsToldItCannotReadTheSavedConversation() async throws {
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtime: StandInRuntime(store: store))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  _ = try await client.call(SetSetting(key: ToolGroup.defaultsSetting, value: .array([.string(ToolGroup.notes.rawValue)])))
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "one")
  _ = try await client.call(StopSession(sessionID: session.id))
  store.forgetAll()
  _ = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SendTurn(sessionID: session.id, text: "two"))
  }
  _ = try await client.call(ContinueSession(sessionID: session.id))
  try await turn(client, session.id, "two")
  let reply = assistantTexts(try await client.call(SessionItems(sessionID: session.id))).last ?? ""
  #expect(reply.contains("session \(session.id)") && reply.contains("turned off") && !reply.contains("read_session"))
  #expect(reply.hasSuffix("\n\ntwo"))
}

@Test(.timeLimit(.minutes(1)))
func movingAChatToAnotherFolderGoesOnInANewNativeSessionThere() async throws {
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtime: StandInRuntime(store: store))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let folder = try await client.call(CreateFolder(name: "Site"))
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")

  let moved = try await client.call(MoveSession(sessionID: session.id, machineID: machine.server.machineID, folderID: folder.id))
  #expect(moved.id == session.id && moved.folderID == folder.id && moved.directory == folder.path)
  var items = try await client.call(SessionItems(sessionID: session.id))
  guard case .notice(let notice) = items.last?.content else {
    Issue.record("The last item is not a notice")
    return
  }
  #expect(notice.kind == .sessionMoved && notice.text.hasPrefix("Moved to Site.") && notice.text.contains("prompt cache"))

  try await turn(client, session.id, "two")
  try await turn(client, session.id, "three")
  #expect(store.lastDirectory == folder.path && store.started == 2)
  items = try await client.call(SessionItems(sessionID: session.id))
  let replies = assistantTexts(items)
  #expect(replies.count == 3)
  #expect(replies[1].hasPrefix("Turn 1: This chat was moved to another folder or machine"))
  #expect(replies[1].contains(folder.path) && replies[1].contains("session \(session.id)") && replies[1].contains("read_session"))
  #expect(replies[1].hasSuffix("\n\ntwo") && !replies[1].contains("apples"))
  #expect(replies[2] == "Turn 2: three")
}

@Test(.timeLimit(.minutes(1)))
func movingAChatToAnotherMachineHandsTheSameChatToIt() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let storeA = StandInRuntime.NativeStore(), storeB = StandInRuntime.NativeStore()
  let a = try await TestServer.start(runtime: StandInRuntime(store: storeA), tailnet: tailnetA, listen: true)
  let b = try await TestServer.start(runtime: StandInRuntime(store: storeB), tailnet: tailnetB, listen: true)
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()

  let onA = try await a.connect(), onB = try await b.connect()
  let folder = try await onB.call(CreateFolder(name: "Site"))
  let session = try await onA.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(onA, session.id, "apples")
  // A's folder arrives there before the chat may move into it.
  try await waitUntil { (try? await a.server.library.folder(folder.id)) != nil }
  let timer = try await a.server.library.saveSchedule(id: nil, ScheduleDraft(
    machineID: a.server.machineID, kind: .timer, title: "Check", prompt: "Look again.", sessionID: session.id,
    startsAt: Date().addingTimeInterval(3600)))

  let moved = try await onA.call(MoveSession(sessionID: session.id, machineID: b.server.machineID, folderID: folder.id))
  #expect(moved.id == session.id && moved.machineID == b.server.machineID && moved.directory == folder.path)
  // The old owner sends callers to the new one at once.
  let refused = await #expect(throws: ProtocolError.self) {
    _ = try await onA.call(SendTurn(sessionID: session.id, text: "two"))
  }
  #expect(refused?.code == .notOwner && refused?.machineID == b.server.machineID)

  try await turn(onB, session.id, "two")
  let items = try await onB.call(SessionItems(sessionID: session.id))
  let notices = items.compactMap { item -> Notice? in if case .notice(let notice) = item.content { notice } else { nil } }
  #expect(notices.contains { $0.kind == .sessionMoved && $0.text.hasPrefix("Moved to Site on ") })
  let replies = assistantTexts(items)
  #expect(replies.count == 2 && replies[0] == "Turn 1: apples")
  #expect(replies[1].hasPrefix("Turn 1: This chat was moved") && replies[1].contains("session \(session.id)"))
  #expect(storeA.started == 1 && storeB.started == 1 && storeB.lastDirectory == folder.path)
  // The sequence goes on from the old owner's items.
  #expect(items.map(\.sequence) == Array(1...items.count))
  // Its timer fires where it runs now.
  #expect(try await a.server.library.schedule(timer.id)?.draft.machineID == b.server.machineID)
}
