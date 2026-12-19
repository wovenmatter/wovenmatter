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
      machineName: "test", tailnet: tailnet, runtimes: [runtime], discoveryInterval: .seconds(3600),
      foldersRoot: folder.appendingPathComponent("Folders", isDirectory: true))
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
    items = snapshot.page.items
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
  #expect(later.reply.page == subscription.reply.page)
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
  // close removes the host before waiting for the blocked open. Under
  // load a fixed delay can expire before the request even reaches close.
  try await waitUntil { await machine.server.sessions.openHost(for: deleted.id) == nil }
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
  guard case .notice(let ended)? = saved.last?.content else { Issue.record("no turn end"); return }
  #expect(ended.kind == .turnEnded && ended.text == "" && ended.ran == RuntimeStamp(runtime: StandInRuntime.kind, model: "stand-in",
                                                                                     modelName: "Stand-in"))
  #expect(saved.dropLast().allSatisfy { $0.createdAt <= saved.last!.createdAt })
  #expect(assistantTexts(saved) == ["Turn 1: hello"])
  #expect(lateView.items == saved)
  #expect(earlyView.items == saved)
  #expect(lateView.inProgress.isEmpty && earlyView.inProgress.isEmpty)
}

/// A chat opens with its messages: each finished turn's tool calls and
/// thoughts come as one block that says where they show and the range they
/// lie in, which comes whole when the turn is opened. Only the calls that
/// decide what shows come, abridged: a plan, a call after a turn's last
/// words, and a running turn's. Live calls are whole as they finish.
@Test(.timeLimit(.minutes(1)))
func aChatOpensWithItsMessagesAndItsWorkComesWhenATurnIsOpened() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  // Turns as a runtime saves them: the message, a thought, a review and a
  // task its runtime reports as thinking, a call with a long output, a
  // script that called a tool, the reply and the turn's end. The fifth turn
  // the runtime starts by itself; one turn updates its plan, another reads
  // a file after its reply; the person's last message is still being worked on.
  let library = machine.server.library
  let turns = SessionPage.messages * 3 / 4
  for number in 1...turns {
    var contents: [ItemContent] = [
      .userMessage(text: "Question \(number)"),
      .toolCall(ToolCall(name: "thinking", input: "", output: "**Planning**\n\nStep \(number)", title: "Thinking", kind: .thinking)),
      .toolCall(ToolCall(name: "think", input: #"{"review":"rm -rf build"}"#, output: "Approved", title: "Review", kind: .thinking)),
      .toolCall(ToolCall(name: "think", input: #"{"description":"Fetch notes","prompt":"Read the notes"}"#,
                         output: String(repeating: "r", count: 20_000), title: "Fetch notes", kind: .thinking)),
      .toolCall(ToolCall(name: "Read", input: #"{"path":"/tmp/\#(number).txt"}"#, output: String(repeating: "x", count: 20_000),
                         title: "Read \(number).txt", kind: .read)),
      .toolCall(ToolCall(name: "execute", input: "await tools.read()", output: "done", kind: .code,
                         calls: [ToolCall(name: "read", input: "{}", output: "")])),
      .toolCall(ToolCall(name: "thinking", input: "", output: " ", title: "Thinking", kind: .thinking)),
      .assistantMessage(text: "Answer \(number)"),
      .notice(Notice(kind: .turnEnded, text: "")),
    ]
    if number == 5 { contents.removeFirst() }
    if number == turns - 2 {
      contents.insert(.toolCall(ToolCall(name: "TodoWrite", input: "{}", title: "Plan", kind: .plan,
                                         plan: [PlanEntry(text: "Read", status: .completed)])), at: 2)
    }
    if number == turns - 1 {
      contents.insert(.toolCall(ToolCall(name: "Read", input: #"{"path":"/tmp/after.txt"}"#, output: "after", title: "Read after",
                                         kind: .read)), at: contents.count - 1)
    }
    for content in contents { _ = try await library.appendItem(sessionID: session.id, content: content) }
  }
  _ = try await library.appendItem(sessionID: session.id, content: .userMessage(text: "Question \(turns + 1)"))
  _ = try await library.appendItem(sessionID: session.id, content: .toolCall(ToolCall(
    name: "Read", input: #"{"path":"/tmp/now.txt"}"#, output: String(repeating: "n", count: 20_000), title: "Read now", kind: .read)))
  let saved = try await client.call(SessionItems(sessionID: session.id))
  let whole = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
  func messages(_ items: [SessionItem]) -> Int {
    items.filter { if case .userMessage = $0.content { true } else if case .assistantMessage = $0.content { true } else { false } }.count
  }
  func calls(_ items: [SessionItem]) -> [SessionItem] {
    items.filter { if case .toolCall = $0.content { true } else { false } }
  }
  /// Each item as a page carries it: a tool call other than a thought
  /// without its input, output and script calls, everything else whole.
  func expectAbridged(_ items: [SessionItem]) throws {
    for item in items {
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
  /// Every item from the page's start to its end is in it or in a block's range.
  func expectUnbroken(_ page: SessionPage) {
    let covered = Set(page.items.map(\.sequence)).union(page.work.flatMap { Array($0.sequences) })
    #expect(page.start <= page.end && (page.start...page.end).allSatisfy(covered.contains))
  }

  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  let page = subscription.reply.page
  // The newest messages, from the start of the oldest one's turn: that is
  // a reply, so its question comes too.
  #expect(messages(page.items) == SessionPage.messages + 1)
  let first = try #require(page.items.first)
  #expect(first.content == .userMessage(text: "Question \(turns - SessionPage.messages / 2 + 1)"))
  #expect(page.start == first.sequence && page.end == saved.count)
  expectUnbroken(page)
  // Of the work, only the plan, the call after a reply and the running turn's come.
  let titles = calls(page.items).compactMap { item -> String? in
    if case .toolCall(let call) = item.content { return call.title }
    return nil
  }
  #expect(titles == ["Plan", "Read after", "Read now"])
  try expectAbridged(page.items)
  // A block for each finished turn, from its first call to its last, which
  // draws a row for each call and thought but the empty thought.
  #expect(page.work.count == SessionPage.messages / 2)
  for block in page.work {
    let items = saved.filter { block.sequences.contains($0.sequence) }
    let left = calls(items).filter { item in !page.items.contains { $0.id == item.id } }
    #expect(block.id == left.first?.id && block.sequence == left.first?.sequence)
    #expect(block.sequences == left.first!.sequence...left.last!.sequence)
    #expect(block.steps == 5 && block.firstAt == left.first!.createdAt && block.lastAt == left.map(\.createdAt).max())
  }
  // It is a small fraction of what the turns hold.
  let pageBytes = try JSONEncoder().encode(page).count
  let itemBytes = try JSONEncoder().encode(saved.filter { $0.sequence >= page.start }).count
  #expect(pageBytes < 24_000 && pageBytes * 40 < itemBytes)

  // Opening a turn fetches its block's range whole.
  let block = page.work[3]
  let range = try await client.call(SessionItems(sessionID: session.id, afterSequence: block.sequences.lowerBound - 1,
                                                 limit: block.sequences.count))
  #expect(range == saved.filter { block.sequences.contains($0.sequence) })
  // The calls that came abridged come whole by id, in order, a reply's size at a time.
  let kept = calls(page.items)
  let fetched = try await client.call(SessionItems(sessionID: session.id, ids: kept.map(\.id).reversed() + ["no-such-item"]))
  #expect(fetched == kept.map { whole[$0.id]! })
  #expect(try await library.items(sessionID: session.id, ids: kept.map(\.id), byteBudget: 1) == [whole[kept[0].id]!])

  // A page back holds what is left, from the session's first item, and a
  // smaller one starts where the turn the runtime started by itself does,
  // whose block names it.
  let older = try await client.call(SessionTranscript(sessionID: session.id, beforeSequence: page.start))
  #expect(older.start == 1 && older.end == page.start - 1)
  expectUnbroken(older)
  #expect(calls(older.items).isEmpty && older.work.count == turns - SessionPage.messages / 2)
  let ownTurn = try #require(saved.first { $0.content == .assistantMessage(text: "Answer 5") })
  let sinceOwnTurn = messages(saved.filter { $0.sequence >= ownTurn.sequence && $0.sequence < first.sequence })
  let fromOwnTurn = try await client.call(SessionTranscript(sessionID: session.id, beforeSequence: first.sequence,
                                                            messages: sinceOwnTurn))
  #expect(fromOwnTurn.start == ownTurn.sequence - 6)
  #expect(fromOwnTurn.work.first?.id == saved.first { $0.sequence == ownTurn.sequence - 6 }?.id)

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

/// A reader may hold a newer page from the owner when it goes offline.
/// The local library must report just the sequences it can supply.
@Test(.timeLimit(.minutes(1)))
func anOlderPageDoesNotClaimUnsyncedItems() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let request = SessionTranscript(sessionID: session.id, beforeSequence: 5)
  let empty = try await client.call(request)
  #expect(empty.isEmpty)
  let item = try await machine.server.library.appendItem(sessionID: session.id, content: .userMessage(text: "First"))
  let local = try await client.call(request)
  #expect(local.end == item.sequence)
  let newer = SessionPage(start: 5, end: 6)
  #expect(local.joined(withNewer: newer).start == newer.start)
}

/// A call that started before the person's next message and finished
/// after it shows in the turn it started in, so it is that turn's block
/// that holds it, and the reader shows the block there.
@Test(.timeLimit(.minutes(1)))
func aCallThatFinishedAfterTheNextMessageIsInTheBlockOfTheTurnItStartedIn() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let library = machine.server.library
  let session = try await (try await machine.connect()).call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let contents: [ItemContent] = [
    .userMessage(text: "one"),
    .assistantMessage(text: "On it."),
    .userMessage(text: "two"),
    .toolCall(ToolCall(name: "Read", input: "{}", output: "a", title: "Read a", kind: .read, start: ToolCallStart(after: 1, order: 0))),
    .toolCall(ToolCall(name: "Read", input: "{}", output: "b", title: "Read b", kind: .read, start: ToolCallStart(after: 3, order: 1))),
    .assistantMessage(text: "Both done."),
    .notice(Notice(kind: .turnEnded, text: "")),
  ]
  var items: [SessionItem] = []
  for content in contents { items.append(try await library.appendItem(sessionID: session.id, content: content)) }
  let page = try await library.transcript(sessionID: session.id, messages: SessionPage.messages)
  #expect(page.work.map(\.id) == [items[3].id, items[4].id])
  #expect(page.work.map(\.start) == [ToolCallStart(after: 1, order: 0), ToolCallStart(after: 3, order: 1)])
  #expect(page.work.map(\.sequences) == [4...4, 5...5])
  #expect(page.items.map(\.id) == [items[0], items[1], items[2], items[5], items[6]].map(\.id))
}

/// A page decides what shows as the reader would: words of only whitespace
/// are no last words, so a call before them still makes the words before it
/// commentary, and a thought with a title of its own draws its row.
@Test(.timeLimit(.minutes(1)))
func aPageKeepsWhatDecidesWhatShowsAsTheReaderSeesIt() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let library = machine.server.library
  let session = try await (try await machine.connect()).call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let contents: [ItemContent] = [
    .userMessage(text: "one"),
    .toolCall(ToolCall(name: "Read", input: "{}", output: "a", title: "Read a", kind: .read)),
    .assistantMessage(text: "I'll check."),
    .toolCall(ToolCall(name: "Read", input: "{}", output: "b", title: "Read b", kind: .read)),
    .assistantMessage(text: " \n"),
    .notice(Notice(kind: .turnEnded, text: "")),
    .userMessage(text: "two"),
    .toolCall(ToolCall(name: "thinking", input: "", output: "", title: "Planning the fix", kind: .thinking)),
    .assistantMessage(text: "Fixed."),
    .notice(Notice(kind: .turnEnded, text: "")),
  ]
  var items: [SessionItem] = []
  for content in contents { items.append(try await library.appendItem(sessionID: session.id, content: content)) }
  let page = try await library.transcript(sessionID: session.id, messages: SessionPage.messages)
  #expect(page.items.map(\.id) == [items[0], items[2], items[3], items[4], items[5], items[6], items[8], items[9]].map(\.id))
  #expect(page.work.map(\.sequences) == [2...2, 8...8])
  #expect(page.work.map(\.steps) == [1, 1])
}

/// A turn still running comes with its thoughts whole: counted with the
/// messages, they start the page later once they reach its budget.
@Test(.timeLimit(.minutes(1)))
func aPageCountsTheThoughtsThatComeWhole() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let library = machine.server.library
  let session = try await (try await machine.connect()).call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  _ = try await library.appendItem(sessionID: session.id, content: .userMessage(text: "one"))
  for number in 1...8 {
    _ = try await library.appendItem(sessionID: session.id, content: .toolCall(ToolCall(
      name: "thinking", input: "", output: String(repeating: "t", count: 4_000), title: "Step \(number)", kind: .thinking)))
  }
  let page = try await library.transcript(sessionID: session.id, messages: SessionPage.messages, byteBudget: 10_000)
  // The newest thoughts that reach the budget, from the third newest on.
  #expect(page.start == 7 && page.end == 9)
  #expect(page.items.map(\.sequence) == [7, 8, 9] && page.work.isEmpty)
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
  guard case .notice(let ended)? = items.last?.content else { Issue.record("no turn end"); return }
  #expect(ended.kind == .turnEnded && ended.text == "stopped")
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
  // saved, by its session id, and given the conversation so far.
  #expect(replies[1].hasPrefix("Turn 1: Your earlier session for this chat was lost"))
  #expect(replies[1].contains("session \(session.id)") && replies[1].contains("read_session"))
  #expect(replies[1].contains("\n#1 person: apples\n") && replies[1].hasSuffix("\n\ntwo"))
  #expect(replies[2] == "Turn 2: three")
  // Only what the person wrote is saved, in the same chat.
  let sent = items.compactMap { item -> String? in
    if case .userMessage(let text, _, _) = item.content { text } else { nil }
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
  // The new native session opens before the first turn, and its runtime
  // drops it unused: the next open starts another instead of losing the chat.
  _ = try await client.call(ConfigureSession(sessionID: session.id))
  _ = try await client.call(StopSession(sessionID: session.id))
  store.forgetAll()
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
  // Work outside a git repository just moves: nothing is said of code.
  #expect(notice.kind == .sessionMoved && notice.text == "Moved to Site. A new session picks it up, without the earlier prompt cache.")

  try await turn(client, session.id, "two")
  try await turn(client, session.id, "three")
  #expect(store.lastDirectory == folder.path && store.started == 2)
  items = try await client.call(SessionItems(sessionID: session.id))
  let replies = assistantTexts(items)
  #expect(replies.count == 3)
  #expect(replies[1].hasPrefix("Turn 1: This chat was just moved to another project or device"))
  #expect(replies[1].contains("working in \(folder.path). The conversation so far is saved in Woven Matter as session \(session.id)"))
  #expect(replies[1].contains("read_session") && !replies[1].contains("code") && !replies[1].contains("git"))
  // It is given the conversation so far.
  #expect(replies[1].contains("\n#1 person: apples\n#2 agent: Turn 1: apples"))
  #expect(replies[1].hasSuffix("\n\ntwo"))
  #expect(replies[2] == "Turn 2: three")

  // A working agent moving out of its project: asked first, before anything stops.
  _ = try await client.call(SendTurn(sessionID: session.id, text: "bench calls=1000 pace=50"))
  try await waitUntil { await machine.server.sessions.board.current.contains { $0.sessionID == session.id && $0.run == .running } }
  let asked = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(MoveSession(sessionID: session.id, machineID: machine.server.machineID, folderID: nil))
  }
  #expect(asked?.code == .keepGoingNeeded
          && asked?.message == "The agent is working on this chat. Keep it going once it is out of its project?")
  #expect(await machine.server.sessions.board.current.contains { $0.sessionID == session.id && $0.run == .running })
  // Told to stop, it moves and waits for the person.
  let out = try await client.call(MoveSession(sessionID: session.id, machineID: machine.server.machineID, folderID: nil,
                                              keepGoing: false))
  #expect(out.folderID == nil)
  try await Task.sleep(for: .milliseconds(300))
  items = try await client.call(SessionItems(sessionID: session.id))
  let notices = items.compactMap { item -> String? in
    if case .notice(let notice) = item.content, notice.kind != .turnEnded { notice.text } else { nil }
  }
  #expect(notices.suffix(2) == ["This reply was stopped to move the chat.",
                                "Moved out of its project. A new session picks it up, without the earlier prompt cache."])
  if case .notice(let last) = items.last?.content { #expect(last.kind == .sessionMoved) } else { Issue.record("It went on") }
  #expect(await machine.server.sessions.board.current.allSatisfy { $0.run != .running })
}

/// An idle chat's choices may be newer than its last item. Hold back
/// that sync page until the destination has been asked to take the chat.
@Test(.timeLimit(.minutes(1)))
func movingWaitsForChoicesMadeAfterTheLastMessage() async throws {
  let a = try await TestServer.start(runtime: StandInRuntime())
  let b = try await TestServer.start(runtime: StandInRuntime())
  defer { a.server.stopLater(); b.server.stopLater() }
  let owner = a.server.library, destination = b.server.library
  let chat = try await owner.createSession(runtime: StandInRuntime.kind, title: "Chat", thinking: "low")
  let page = try await owner.pull(after: 0)
  try await destination.apply(page, from: owner.machineID)
  try await owner.setSessionChoices(chat.id, model: nil, thinking: "high", permission: nil)
  let stamp = try #require(try await owner.row("sessions", id: chat.id)?.stamp)
  let take = TakeSession(sessionID: chat.id, folderID: nil, lastSequence: 0, stamp: stamp)
  async let moved = b.server.sessions.take(take, bundle: nil, from: owner.machineID)
  try await Task.sleep(for: .milliseconds(100))
  try await destination.apply(owner.pull(after: page.next), from: owner.machineID)
  let received = try await moved
  #expect(received.thinking == "high")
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

  // One project, with a folder on each machine.
  let onA = try await a.connect(), onB = try await b.connect()
  let site = try await onA.call(CreateFolder(name: "Site"))
  try await waitUntil { (try? await b.server.library.project(site.projectID)) != nil }
  let folder = try await onB.call(CreateFolder(name: "Site", projectID: site.projectID))
  let session = try await onA.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat", folderID: site.id))
  try await turn(onA, session.id, "apples")
  // B's folder arrives here before the chat may move into it.
  try await waitUntil { (try? await a.server.library.folder(folder.id)) != nil }
  let timer = try await a.server.library.saveSchedule(id: nil, ScheduleDraft(
    machineID: a.server.machineID, kind: .timer, title: "Check", prompt: "Look again.", sessionID: session.id,
    startsAt: Date().addingTimeInterval(3600)))

  // Its agent is working: moving to another device of its project stops it and goes on there.
  _ = try await onA.call(SendTurn(sessionID: session.id, text: "bench calls=1000 pace=50"))
  try await waitUntil { assistantTexts((try? await onA.call(SessionItems(sessionID: session.id))) ?? []).count == 2 }
  let moved = try await onA.call(MoveSession(sessionID: session.id, machineID: b.server.machineID, folderID: folder.id))
  #expect(moved.id == session.id && moved.machineID == b.server.machineID && moved.directory == folder.path)
  // The old owner sends callers to the new one at once.
  let refused = await #expect(throws: ProtocolError.self) {
    _ = try await onA.call(SendTurn(sessionID: session.id, text: "two"))
  }
  #expect(refused?.code == .notOwner && refused?.machineID == b.server.machineID)

  // It goes on there at once, without a message of the person's.
  try await waitUntil { assistantTexts((try? await onB.call(SessionItems(sessionID: session.id))) ?? []).count == 3 }
  try await waitUntil { await b.server.sessions.board.current.allSatisfy { $0.run != .running } }
  try await turn(onB, session.id, "two")
  let items = try await onB.call(SessionItems(sessionID: session.id))
  let notices = items.compactMap { item -> Notice? in if case .notice(let notice) = item.content { notice } else { nil } }
  #expect(notices.contains { $0.text == "This reply was stopped to move the chat." })
  #expect(notices.contains { $0.kind == .sessionMoved && $0.text.hasPrefix("Moved to Site on ") })
  let replies = assistantTexts(items)
  #expect(replies.count == 4 && replies[0] == "Turn 1: apples")
  #expect(replies[2].hasPrefix("Turn 1: This chat was just moved") && replies[2].contains("session \(session.id)"))
  #expect(replies[2].hasSuffix("\n\nContinue where you left off.") && replies[3] == "Turn 2: two")
  #expect(!items.contains { if case .userMessage(let text, _, _) = $0.content { text.hasPrefix("Continue") } else { false } })
  #expect(storeA.started == 1 && storeB.started == 1 && storeB.lastDirectory == folder.path)
  // The sequence goes on from the old owner's items.
  #expect(items.map(\.sequence) == Array(1...items.count))
  // Its timer fires where it runs now.
  #expect(try await a.server.library.schedule(timer.id)?.draft.machineID == b.server.machineID)
}

@Test(.timeLimit(.minutes(1)))
func aChatWhoseOwnerIsAwayIsTakenOverByTheDeviceItMovesTo() async throws {
  let storeB = StandInRuntime.NativeStore()
  let a = try await TestServer.start(runtime: StandInRuntime())
  let b = try await TestServer.start(runtime: StandInRuntime(store: storeB))
  defer { a.server.stopLater(); b.server.stopLater() }
  let onA = try await a.connect(), onB = try await b.connect()
  let session = try await onA.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(onA, session.id, "apples")
  let timer = try await a.server.library.saveSchedule(id: nil, ScheduleDraft(
    machineID: a.server.machineID, kind: .timer, title: "Check", prompt: "Look again.", sessionID: session.id,
    startsAt: Date().addingTimeInterval(3600)))
  // B holds what synced before A went away, and does not reach A.
  try await b.server.library.apply(a.server.library.pull(after: 0), from: a.server.machineID)

  let moved = try await onB.call(TakeOverSession(sessionID: session.id, folderID: nil))
  #expect(moved.id == session.id && moved.machineID == b.server.machineID)
  try await turn(onB, session.id, "two")
  let items = try await onB.call(SessionItems(sessionID: session.id))
  let notices = items.compactMap { item -> Notice? in if case .notice(let notice) = item.content { notice } else { nil } }
  #expect(notices.contains { $0.kind == .sessionMoved && $0.text.contains("which was not connected") })
  let replies = assistantTexts(items)
  #expect(replies.count == 2 && replies[0] == "Turn 1: apples")
  #expect(replies[1].hasPrefix("Turn 1: This chat was just moved") && replies[1].contains("was not connected"))
  #expect(replies[1].hasSuffix("two") && storeB.started == 1)
  #expect(items.map(\.sequence) == Array(1...items.count))
  // Its timer fires where it runs now.
  #expect(try await b.server.library.schedule(timer.id)?.draft.machineID == b.server.machineID)

  // A, back, sends callers to B once sync brings it the new owner.
  try await a.server.library.apply(b.server.library.pull(after: 0), from: b.server.machineID)
  try await waitUntil {
    do { _ = try await onA.call(SendTurn(sessionID: session.id, text: "three")); return false } catch let error as ProtocolError {
      return error.code == .notOwner && error.machineID == b.server.machineID
    } catch { return false }
  }
}

@Test(.timeLimit(.minutes(1)))
func aChatWhoseOwnerIsReachableIsNotTakenOver() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(runtime: StandInRuntime(), tailnet: tailnetA, listen: true)
  let b = try await TestServer.start(runtime: StandInRuntime(), tailnet: tailnetB, listen: true)
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  let onA = try await a.connect(), onB = try await b.connect()
  let session = try await onA.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await waitUntil { (try? await b.server.library.session(session.id)) != nil }
  let refused = await #expect(throws: ProtocolError.self) {
    _ = try await onB.call(TakeOverSession(sessionID: session.id, folderID: nil))
  }
  #expect(refused?.code == .notOwner && refused?.machineID == a.server.machineID)
  #expect(try await b.server.library.session(session.id)?.machineID == a.server.machineID)
}

/// Runs git in `directory` as a test's person would, signing nothing.
@discardableResult
private func git(_ directory: URL, _ arguments: String...) throws -> String {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  process.arguments = ["git", "-C", directory.path, "-c", "user.name=Test", "-c", "user.email=test@example.com",
                       "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main", "-c", "core.hooksPath=/dev/null"] + arguments
  let output = Pipe()
  process.standardOutput = output
  process.standardError = FileHandle.nullDevice
  try process.run()
  let data = output.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else { throw ProtocolError(.failed, "git \(arguments.joined(separator: " ")) failed") }
  return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
}

@Test
func aRepositoryIsKnownByItsRemoteWhateverItsAddressLooksLike() {
  for url in ["git@github.com:Owner/Repo.git", "https://github.com/owner/repo", "ssh://git@github.com:22/owner/repo.git/"] {
    #expect(CodeMove.normalized(url) == "github.com/owner/repo")
  }
  #expect(CodeMove.repositoryName("git@github.com:Owner/MyRepo.git") == "MyRepo")
  #expect(CodeMove.redacted("https://me:secret@example.com/r.git") == "https://example.com/r.git")
}

@Test
func theConversationGivenToANewSessionNamesWhatItLeavesOut() {
  func item(_ sequence: Int, _ content: ItemContent) -> SessionItem {
    SessionItem(id: "\(sequence)", sessionID: "s", sequence: sequence, createdAt: Date(), content: content)
  }
  // The first message, then the last few of a long chat: those between were not read.
  let excerpt = conversationExcerpt([item(1, .userMessage(text: "Plan the trip")), item(50, .userMessage(text: "And hotels?")),
                                     item(51, .assistantMessage(text: "Booked."))]) ?? ""
  #expect(excerpt == "The conversation so far (left out here: #2–#49):\n#1 person: Plan the trip\n#50 person: And hotels?\n#51 agent: Booked.")
}

@Test(.timeLimit(.minutes(1)))
func movingAChatToAnotherMachineBringsItsBranchAndUncommittedChangesAlong() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(runtime: StandInRuntime(), tailnet: tailnetA, listen: true)
  let b = try await TestServer.start(runtime: StandInRuntime(), tailnet: tailnetB, listen: true)
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()

  // One repository, cloned on each machine; on A, work no remote has.
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-move-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let origin = root.appendingPathComponent("origin.git"), seed = root.appendingPathComponent("seed")
  let repoA = root.appendingPathComponent("a-repo"), repoB = root.appendingPathComponent("b-repo")
  try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
  try git(origin, "init", "-q", "--bare")
  try git(root, "clone", "-q", origin.path, seed.path)
  try "hello\n".write(to: seed.appendingPathComponent("README"), atomically: true, encoding: .utf8)
  try git(seed, "add", "README")
  try git(seed, "commit", "-q", "-m", "First")
  try git(seed, "push", "-q", "origin", "HEAD:main")
  try git(root, "clone", "-q", origin.path, repoA.path)
  try git(root, "clone", "-q", origin.path, repoB.path)
  try git(repoA, "checkout", "-q", "-b", "feature")
  try "new\n".write(to: repoA.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
  try git(repoA, "add", "feature.txt")
  try git(repoA, "commit", "-q", "-m", "Feature")
  try "hello again\n".write(to: repoA.appendingPathComponent("README"), atomically: true, encoding: .utf8)
  try "staged\n".write(to: repoA.appendingPathComponent("staged.txt"), atomically: true, encoding: .utf8)
  try git(repoA, "add", "staged.txt")
  try "notes\n".write(to: repoA.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

  let onA = try await a.connect(), onB = try await b.connect()
  let here = try await onA.call(CreateFolder(name: "Repo", path: repoA.path))
  let there = try await onB.call(CreateFolder(name: "Repo", path: repoB.path))
  let plain = try await onB.call(CreateFolder(name: "Plain"))
  let session = try await onA.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat", folderID: here.id))
  try await turn(onA, session.id, "apples")
  try await waitUntil { (try? await a.server.library.folder(plain.id)) != nil }
  try await waitUntil { (try? await a.server.library.folder(there.id)) != nil }

  // A folder there without the repository asks first whether to clone it.
  let asked = await #expect(throws: ProtocolError.self) {
    _ = try await onA.call(MoveSession(sessionID: session.id, machineID: b.server.machineID, folderID: plain.id))
  }
  let stayed = try await a.server.library.session(session.id)?.machineID
  #expect(asked?.code == .cloneNeeded && asked?.message.hasPrefix("Plain on ") == true && stayed == a.server.machineID)

  let moved = try await onA.call(MoveSession(sessionID: session.id, machineID: b.server.machineID, folderID: there.id))
  #expect(moved.machineID == b.server.machineID && moved.folderID == there.id && moved.directory.hasSuffix("/worktrees/b-repo/feature"))
  let worktree = URL(fileURLWithPath: moved.directory)
  #expect(try git(worktree, "symbolic-ref", "--short", "HEAD") == "feature")
  #expect(try git(worktree, "log", "-1", "--format=%s") == "Feature")
  let status = try git(worktree, "status", "--porcelain")
  #expect(Set(status.split(separator: "\n")) == [" M README", "A  staged.txt", "?? notes.txt"])
  // The folder's own checkout is as it was.
  let folderStatus = try git(repoB, "status", "--porcelain")
  #expect(try git(repoB, "symbolic-ref", "--short", "HEAD") == "main" && folderStatus.isEmpty)

  // An idle chat moved to another project waits for the person.
  try await Task.sleep(for: .milliseconds(300))
  #expect(assistantTexts(try await onB.call(SessionItems(sessionID: session.id))).count == 1)
  try await turn(onB, session.id, "two")
  let items = try await onB.call(SessionItems(sessionID: session.id))
  #expect(items.contains {
    if case .notice(let notice) = $0.content {
      notice.text.hasPrefix("Moved to Repo on ") && notice.text.contains(", with branch feature and its uncommitted changes. ")
    } else { false }
  })
  let reply = assistantTexts(items)[1]
  #expect(reply.contains("Its code came along: branch feature, with its uncommitted changes as they were "
                         + "(what was staged is still staged), in a new worktree of the repository in \(repoB.path)."))
  #expect(reply.contains("\n#1 person: apples\n") && reply.hasSuffix("\n\ntwo"))

  // Back to A in no project: A has no copy where it makes folders, so the
  // repository is cloned there.
  let noCopy = await #expect(throws: ProtocolError.self) {
    _ = try await onB.call(MoveSession(sessionID: session.id, machineID: a.server.machineID, folderID: nil))
  }
  #expect(noCopy?.code == .cloneNeeded && noCopy?.message.contains("has no copy of this repository") == true)
  let back = try await onB.call(MoveSession(sessionID: session.id, machineID: a.server.machineID, folderID: nil, clone: true))
  let cloned = a.folder.appendingPathComponent("Folders/origin")
  #expect(back.machineID == a.server.machineID && back.folderID == nil
          && URL(fileURLWithPath: back.directory).resolvingSymlinksInPath() == cloned.resolvingSymlinksInPath())
  let statusBack = try git(cloned, "status", "--porcelain")
  #expect(try git(cloned, "symbolic-ref", "--short", "HEAD") == "feature"
          && Set(statusBack.split(separator: "\n")) == [" M README", "A  staged.txt", "?? notes.txt"])
}

@Test(.timeLimit(.minutes(1)))
func anAgentMovesItsChatOnceThePersonAgreesAndGoesOnThere() async throws {
  let store = StandInRuntime.NativeStore()
  let machine = try await TestServer.start(runtime: StandInRuntime(store: store))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let folder = try await client.call(CreateFolder(name: "Site"))
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  try await turn(client, session.id, "apples")

  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  _ = try await client.call(SendTurn(sessionID: session.id,
                                     text: "woven move_session {\"projectID\":\"\(folder.projectID)\",\"prompt\":\"Finish the tests.\"}"))
  for try await event in subscription.events {
    guard case .awaiting(let prompt) = event else { continue }
    // Into another project, the person says whether it goes on there.
    #expect(prompt.kind == .approval && prompt.text == "Move this chat to Site?"
            && prompt.options.map(\.name) == ["Move and keep going", "Move and stop"])
    _ = try await client.call(AnswerPrompt(sessionID: session.id, promptID: prompt.id, answer: .option("go")))
    break
  }
  try await client.unsubscribe(subscription.id)

  try await waitUntil { assistantTexts((try? await client.call(SessionItems(sessionID: session.id))) ?? []).count == 2 }
  #expect(try await machine.server.library.session(session.id)?.folderID == folder.id)
  let items = try await client.call(SessionItems(sessionID: session.id))
  let tool = items.compactMap { item -> ToolCall? in if case .toolCall(let call) = item.content, call.name == "move_session" { call } else { nil } }
  #expect(tool.first?.output?.contains("The person agreed. End your turn now") == true)
  let replies = assistantTexts(items)
  #expect(replies[1].hasPrefix("Turn 1: This chat was just moved") && replies[1].hasSuffix("\n\nFinish the tests."))
  #expect(store.lastDirectory == folder.path)
}

/// A repository with a bare origin and a clone of it with work no remote
/// has: a commit on `feature`, a staged new file, an unstaged edit, a
/// deleted file and an untracked file.
private func repositoryWithWork(in root: URL) throws -> (origin: URL, clone: URL) {
  let origin = root.appendingPathComponent("site.git"), seed = root.appendingPathComponent("seed")
  let clone = root.appendingPathComponent("mine")
  try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
  try git(origin, "init", "-q", "--bare")
  try git(root, "clone", "-q", origin.path, seed.path)
  try "hello\n".write(to: seed.appendingPathComponent("README"), atomically: true, encoding: .utf8)
  try "old\n".write(to: seed.appendingPathComponent("old.txt"), atomically: true, encoding: .utf8)
  try git(seed, "add", "README", "old.txt")
  try git(seed, "commit", "-q", "-m", "First")
  try git(seed, "push", "-q", "origin", "HEAD:main")
  try git(root, "clone", "-q", origin.path, clone.path)
  try git(clone, "checkout", "-q", "-b", "feature")
  try "new\n".write(to: clone.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
  try git(clone, "add", "feature.txt")
  try git(clone, "commit", "-q", "-m", "Feature")
  try "hello again\n".write(to: clone.appendingPathComponent("README"), atomically: true, encoding: .utf8)
  try "staged\n".write(to: clone.appendingPathComponent("staged.txt"), atomically: true, encoding: .utf8)
  try git(clone, "add", "staged.txt")
  try "notes\n".write(to: clone.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
  try FileManager.default.removeItem(at: clone.appendingPathComponent("old.txt"))
  return (origin, clone)
}

@Test(.timeLimit(.minutes(1)))
func movingAChatToAFolderWithoutItsRepositoryClonesItThereOnceThePersonAgrees() async throws {
  let machine = try await TestServer.start(runtime: StandInRuntime())
  defer { machine.server.stopLater() }
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-move-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let (origin, mine) = try repositoryWithWork(in: root)
  let notes = root.appendingPathComponent("Notes")
  try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
  let client = try await machine.connect()
  let here = try await client.call(CreateFolder(name: "Mine", path: mine.path))
  let there = try await client.call(CreateFolder(name: "Notes", path: notes.path))
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat", folderID: here.id))
  try await turn(client, session.id, "apples")

  // Its agent is working: both questions come before anything stops.
  _ = try await client.call(SendTurn(sessionID: session.id, text: "bench calls=1000 pace=50"))
  @Sendable func running() async -> Bool {
    await machine.server.sessions.board.current.contains { $0.sessionID == session.id && $0.run == .running }
  }
  try await waitUntil { assistantTexts((try? await client.call(SessionItems(sessionID: session.id))) ?? []).count == 2 }
  // Not in the middle of a merge.
  let merge = try git(mine, "rev-parse", "--path-format=absolute", "--git-path", "MERGE_HEAD")
  try git(mine, "rev-parse", "HEAD").write(toFile: merge, atomically: true, encoding: .utf8)
  let merging = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(MoveSession(sessionID: session.id, machineID: machine.server.machineID, folderID: there.id))
  }
  #expect(merging?.message.hasPrefix("The repository is in the middle of a merge") == true)
  try FileManager.default.removeItem(atPath: merge)
  let asked = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(MoveSession(sessionID: session.id, machineID: machine.server.machineID, folderID: there.id))
  }
  #expect(asked?.code == .cloneNeeded && asked?.message == "Notes doesn't have this repository. Clone it there and move the chat?")
  let keepGoing = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(MoveSession(sessionID: session.id, machineID: machine.server.machineID, folderID: there.id,
                                          clone: true))
  }
  #expect(keepGoing?.code == .keepGoingNeeded && keepGoing?.message == "The agent is working on this chat. Keep it going in Notes?")
  #expect(try await machine.server.library.session(session.id)?.folderID == here.id)
  #expect(await running())

  let moved = try await client.call(MoveSession(sessionID: session.id, machineID: machine.server.machineID, folderID: there.id,
                                                clone: true, keepGoing: true))
  // Cloned into the folder, named as the repository, with the work as it was.
  let clone = notes.appendingPathComponent("site")
  #expect(moved.folderID == there.id && URL(fileURLWithPath: moved.directory).resolvingSymlinksInPath() == clone.resolvingSymlinksInPath())
  #expect(try git(clone, "remote", "get-url", "origin") == origin.path)
  #expect(try git(clone, "symbolic-ref", "--short", "HEAD") == "feature" && (try git(clone, "log", "-1", "--format=%s")) == "Feature")
  let status = try git(clone, "status", "--porcelain")
  #expect(Set(status.split(separator: "\n")) == [" M README", " D old.txt", "A  staged.txt", "?? notes.txt"])

  // Its agent goes on there, as the person said.
  try await waitUntil { assistantTexts((try? await client.call(SessionItems(sessionID: session.id))) ?? []).count == 3 }
  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(assistantTexts(items).last?.hasSuffix("\n\nContinue where you left off.") == true)
  #expect(items.contains {
    if case .notice(let notice) = $0.content { notice.text.hasPrefix("Moved to Notes, with branch feature and its uncommitted changes.") }
    else { false }
  })
  #expect(assistantTexts(items).last?.contains("Its code came along: branch feature, with its uncommitted changes as they were "
                                               + "(what was staged is still staged), in a new clone of its repository.") == true)
}

@Test(.timeLimit(.minutes(1)))
func aNewChatInANewWorktreeStartsFromOriginsDefaultBranchWhereverTheFolderIs() async throws {
  let a = try await TestServer.start(runtime: StandInRuntime())
  defer { a.server.stopLater() }
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-worktree-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let origin = root.appendingPathComponent("origin.git"), seed = root.appendingPathComponent("seed")
  let repo = root.appendingPathComponent("repo"), plain = root.appendingPathComponent("plain")
  try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
  try git(origin, "init", "-q", "--bare")
  try git(root, "clone", "-q", origin.path, seed.path)
  try FileManager.default.createDirectory(at: seed.appendingPathComponent("app"), withIntermediateDirectories: true)
  try "one\n".write(to: seed.appendingPathComponent("app/README"), atomically: true, encoding: .utf8)
  try git(seed, "add", ".")
  try git(seed, "commit", "-q", "-m", "First")
  try git(seed, "push", "-q", "origin", "HEAD:main")
  try git(root, "clone", "-q", origin.path, repo.path)
  // The folder is on a branch of its own, and origin's main has moved on since it fetched.
  try git(repo, "checkout", "-q", "-b", "mine")
  try "two\n".write(to: seed.appendingPathComponent("app/README"), atomically: true, encoding: .utf8)
  try git(seed, "commit", "-q", "-am", "Second")
  try git(seed, "push", "-q", "origin", "HEAD:main")

  let client = try await a.connect()
  let folder = try await client.call(CreateFolder(name: "Repo", path: repo.appendingPathComponent("app").path))
  let other = try await client.call(CreateFolder(name: "Plain", path: plain.path))
  // A directory in the repository that no commit holds is no place for a worktree either.
  try FileManager.default.createDirectory(at: repo.appendingPathComponent("scratch"), withIntermediateDirectories: true)
  let untracked = try await client.call(CreateFolder(name: "Scratch", path: repo.appendingPathComponent("scratch").path))
  #expect(try await client.call(CheckFolderRepository(folderID: folder.id)).isRepository)
  #expect(try await !client.call(CheckFolderRepository(folderID: other.id)).isRepository)
  #expect(try await !client.call(CheckFolderRepository(folderID: untracked.id)).isRepository)
  // Nor is one only its own branch holds, which origin's main does not.
  try FileManager.default.createDirectory(at: repo.appendingPathComponent("fresh"), withIntermediateDirectories: true)
  try "new\n".write(to: repo.appendingPathComponent("fresh/README"), atomically: true, encoding: .utf8)
  try git(repo, "add", "fresh")
  try git(repo, "commit", "-q", "-m", "Fresh")
  let fresh = try await client.call(CreateFolder(name: "Fresh", path: repo.appendingPathComponent("fresh").path))
  #expect(try await !client.call(CheckFolderRepository(folderID: fresh.id)).isRepository)

  let session = try await client.call(StartSession(runtime: StandInRuntime.kind, title: "Chat", folderID: folder.id,
                                                   text: "Hi.", worktree: true))
  let directory = URL(fileURLWithPath: session.directory)
  #expect(session.directory.hasPrefix(a.folder.appendingPathComponent("worktrees/repo/woven-").path))
  #expect(directory.lastPathComponent == "app")
  #expect(try git(directory, "symbolic-ref", "--short", "HEAD").hasPrefix("woven/"))
  #expect(try git(directory, "log", "-1", "--format=%s") == "Second")
  #expect(try git(repo, "symbolic-ref", "--short", "HEAD") == "mine")

  // Local works in the folder itself; a folder outside a repository has no worktree.
  let local = try await client.call(StartSession(runtime: StandInRuntime.kind, title: "Chat", folderID: folder.id, text: "Hi."))
  #expect(local.directory == folder.path)
  await #expect(throws: ProtocolError.self) {
    _ = try await client.call(StartSession(runtime: StandInRuntime.kind, title: "Chat", folderID: other.id, text: "Hi.", worktree: true))
  }
}
