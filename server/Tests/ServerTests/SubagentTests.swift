import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

// Subagents: a chat session's `start_session` makes its subagent, whose
// finished turns wake it with their result (`Subagents`).

/// Turns held until a test releases them by word.
private actor Holds {
  private var released: Set<String> = []
  func release(_ word: String) { released.insert(word) }
  func isReleased(_ word: String) -> Bool { released.contains(word) }
}

/// A runtime that calls no provider, with ranked permission modes, steering
/// that keeps its tools running or not, and turns a test drives by what
/// they say: `hold:WORD` waits for `release(WORD)`, `reply:TEXT` replies
/// with TEXT, `big:N` replies with N bytes, `gate:WORD` holds each steer of
/// the turn until `release(WORD)`, `Ask me:` asks a question, `Approve
/// me:` asks for an approval, to allow once or always, and `Ask both:` asks
/// a question, then for an approval. It hears every turn and steer. With `failsOpen`, no session of
/// it opens; with `opensAfter`, each waits for `release` of that word to open.
private final class Crew: Runtime {
  static let modes = [SessionOption(id: "plan", name: "Plan"), SessionOption(id: "ask", name: "Ask"),
                      SessionOption(id: "edit", name: "Edit"), SessionOption(id: "auto", name: "Auto"),
                      SessionOption(id: "full", name: "Full")]
  static let ranks = ["plan": 0, "ask": 0, "edit": 1, "auto": 2, "full": 3]
  let kind: RuntimeKind
  let steersKeepingTools: Bool
  let permissionRanks: [String: Int]?
  let modes: [SessionOption]
  /// The mode a session opens with when none was chosen.
  let opensWith: String
  let holds = Holds()
  /// What each session's turns were sent or steered, by session.
  let heard = Mutex<[String: [String]]>([:])
  let failsOpen = Mutex(false)
  let opensAfter = Mutex<String?>(nil)
  /// When each try to open a session came.
  let opens = Mutex<[ContinuousClock.Instant]>([])
  /// Steers waiting at a gate, by session.
  let gated = Mutex<[String: Int]>([:])

  init(_ kind: String, steers: Bool = false, modes: [SessionOption] = Crew.modes, ranks: [String: Int] = Crew.ranks,
       opensWith: String = "full") {
    self.kind = RuntimeKind(rawValue: kind)
    steersKeepingTools = steers
    permissionRanks = ranks
    self.modes = modes
    self.opensWith = opensWith
  }

  func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    opens.withLock { $0.append(.now) }
    if failsOpen.withLock({ $0 }) { throw RuntimeError.failed("It will not open.") }
    if let word = opensAfter.withLock({ $0 }) {
      while !(await holds.isReleased(word)) { try await Task.sleep(for: .milliseconds(10)) }
    }
    return CrewSession(sessionID: start.sessionID, runtime: self, permission: start.choices.permission ?? opensWith)
  }

  func release(_ word: String) async { await holds.release(word) }
  func heard(_ sessionID: String) -> [String] { heard.withLock { $0[sessionID] ?? [] } }
}

private final class CrewSession: RuntimeSession {
  let nativeHandle = UUID().uuidString
  let events: AsyncStream<RuntimeEvent>
  private let emit: AsyncStream<RuntimeEvent>.Continuation
  private let sessionID: String
  private let runtime: Crew
  private let permission: Mutex<String>
  private let turn = Mutex<Task<Void, Never>?>(nil)
  private let running = Mutex(false)
  /// What the running turn's steers wait for (`gate:WORD`).
  private let gate = Mutex<String?>(nil)

  init(sessionID: String, runtime: Crew, permission: String) {
    self.sessionID = sessionID
    self.runtime = runtime
    self.permission = Mutex(permission)
    (events, emit) = AsyncStream<RuntimeEvent>.makeStream()
  }

  var configuration: SessionConfiguration {
    SessionConfiguration(model: "crew", permission: permission.withLock { $0 }, models: [SessionOption(id: "crew", name: "Crew")],
                         permissionModes: runtime.modes)
  }

  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration {
    if let mode = choices.permission {
      guard runtime.modes.contains(where: { $0.id == mode }) else { throw RuntimeError.failed("No mode \(mode).") }
      permission.withLock { $0 = mode }
    }
    let configuration = configuration
    emit.yield(.configuration(configuration))
    return configuration
  }

  func send(_ input: Turn) async throws {
    let text = input.text
    // A prompt's id is its session's own, numbered by turn, as runtimes' are.
    let number = runtime.heard.withLock { $0[sessionID, default: []].append(text); return $0[sessionID]?.count ?? 0 }
    running.withLock { $0 = true }
    gate.withLock { $0 = Self.word(after: "gate:", in: text) }
    for (cue, kinds) in [("Ask me:", [Prompt.Kind.question]), ("Form:", [.form]), ("Approve me:", [.approval]), ("Ask both:", [.question, .approval])]
    where text.contains(cue) {
      for kind in kinds {
        let options = kind == .approval
          ? [PromptOption(id: "once", name: "Allow once", allowsOnce: true), PromptOption(id: "always", name: "Always allow")]
          : [PromptOption(id: "red", name: "Red"), PromptOption(id: "blue", name: "Blue")]
        emit.yield(.prompt(Prompt(id: "\(kind.rawValue)-\(number)", kind: kind, text: "Which colour?", options: options)))
      }
      return
    }
    let emit = emit, holds = runtime.holds
    turn.withLock { $0 = Task { [self] in
      emit.yield(.text("Working. "))
      if let word = Self.word(after: "hold:", in: text) {
        while !(await holds.isReleased(word)) {
          if Task.isCancelled { return }
          try? await Task.sleep(for: .milliseconds(10))
        }
      }
      if Task.isCancelled { return }
      emit.yield(.text(Self.reply(to: text)))
      emit.yield(.messageFinished)
      running.withLock { $0 = false }
      emit.yield(.turnFinished(failure: nil))
    } }
  }

  static func word(after cue: String, in text: String) -> String? {
    guard let range = text.range(of: cue) else { return nil }
    return String(text[range.upperBound...].prefix { !$0.isWhitespace })
  }

  static func reply(to text: String) -> String {
    if let size = word(after: "big:", in: text).flatMap(Int.init) { return String(repeating: "x", count: size) }
    if let range = text.range(of: "reply:") { return String(text[range.upperBound...].prefix { $0 != "\n" }) }
    return "Done."
  }

  func steer(_ input: Turn) async throws -> Bool {
    if let word = gate.withLock({ $0 }) {
      runtime.gated.withLock { $0[sessionID, default: 0] += 1 }
      while !(await runtime.holds.isReleased(word)) { try? await Task.sleep(for: .milliseconds(10)) }
    }
    guard running.withLock({ $0 }) else { return false }
    runtime.heard.withLock { $0[sessionID, default: []].append(input.text) }
    return true
  }

  func answer(promptID: String, with answer: PromptAnswer) async throws {
    emit.yield(.promptResolved(id: promptID))
    if case .declined = answer {
      running.withLock { $0 = false }
      emit.yield(.turnFinished(failure: nil))
      return
    }
    emit.yield(.text("Answered \(answer)."))
    emit.yield(.messageFinished)
    running.withLock { $0 = false }
    emit.yield(.turnFinished(failure: nil))
  }

  func interrupt() async throws {
    turn.withLock { $0?.cancel() }
    running.withLock { $0 = false }
    emit.yield(.turnFinished(failure: nil))
  }

  func stop() async {
    turn.withLock { $0?.cancel() }
    emit.yield(.exited)
    emit.finish()
  }
}

/// A server whose sessions run `runtimes`, with a client of its own.
private struct Node {
  let server: WovenServer
  let client: Client
  let folder: URL
  let socket: String
  var tools: WovenTools { get async throws { try #require(await server.channels.toolsForTests) } }

  static func start(_ runtimes: [any Runtime], name: String = "Studio", folder: URL? = nil, tailnet: StandInTailnet = StandInTailnet(),
                    listen: Bool = false) async throws -> Node {
    let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-subagents-\(UUID().uuidString)")
    let socket = "/tmp/wvs-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil,
                                      appVersion: "test", machineName: name, tailnet: tailnet, runtimes: runtimes,
                                      discoveryInterval: .seconds(3600),
                                      foldersRoot: folder.appendingPathComponent("Folders", isDirectory: true))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    let server = try await WovenServer.start(options)
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Node.ui, appVersion: "test"))
    return Node(server: server, client: client, folder: folder, socket: socket)
  }

  static let ui = WovenProtocol.Machine(id: "ui", name: "UI")

  /// A chat the person started, in `permission`.
  func chat(_ runtime: Crew, _ title: String, permission: String? = nil) async throws -> Session {
    let session = try await client.call(CreateSession(runtime: runtime.kind, title: title))
    if let permission { _ = try await client.call(ConfigureSession(sessionID: session.id, permission: permission)) }
    return session
  }

  /// Calls a Woven tool as `sessionID`, as its runtime would.
  func call(_ name: String, as sessionID: String, _ arguments: [String: JSONValue]) async throws -> ToolResult {
    try await tools.call(name, arguments: .object(arguments), caller: ToolCaller(machineID: server.machineID, sessionID: sessionID))
  }

  /// Starts a subagent of `parent` and returns its id.
  func start(_ runtime: Crew, from parent: String, title: String, message: String,
             more: [String: JSONValue] = [:]) async throws -> String {
    let started = try await call("start_session", as: parent, [
      "runtime": .string(runtime.kind.rawValue), "title": .string(title), "message": .string(message),
    ].merging(more) { _, given in given })
    return try #require(started.structuredContent?["sessionID"]?.string, "\(text(started))")
  }

  func items(_ sessionID: String) async throws -> [SessionItem] { try await server.library.items(sessionID: sessionID) }

  func notices(_ sessionID: String, _ kind: Notice.Kind) async throws -> [Notice] {
    try await items(sessionID).compactMap { item in
      if case .notice(let notice) = item.content, notice.kind == kind { notice } else { nil }
    }
  }

  func reports(_ sessionID: String) async throws -> [Notice] { try await notices(sessionID, .subagentReport) }

  func isRunning(_ sessionID: String) -> Bool {
    server.sessions.board.current.contains { $0.sessionID == sessionID && $0.run == .running }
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

/// Lets the server's coalesced passes run, for checks that nothing happens.
private func settle() async throws { try await Task.sleep(for: .milliseconds(600)) }

private func linked(_ runtimes: () -> [any Runtime]) async throws -> (a: Node, b: Node) {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await Node.start(runtimes(), name: "Laptop", tailnet: tailnetA, listen: true)
  let b = try await Node.start(runtimes(), name: "Server", tailnet: tailnetB, listen: true)
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  // Each reaches the other before a call is forwarded there.
  for (node, other) in [(a, b), (b, a)] {
    #expect(try await eventually {
      try await node.client.call(ListMachines()).contains { $0.machine.id == other.server.machineID && $0.online }
    })
  }
  return (a, b)
}

// MARK: Parent link

@Test(.timeLimit(.minutes(1)))
func aChatSessionsNewSessionIsItsSubagentAndOthersAreUnchanged() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  #expect(lead.parentID == nil)

  let started = try await machine.call("start_session", as: lead.id, [
    "runtime": .string("crewA"), "title": .string("Review"), "message": .string("reply:Looks right"), "permission": .string("ask")])
  let id = try #require(started.structuredContent?["sessionID"]?.string, "\(text(started))")
  #expect(started.structuredContent?["next"]?.string?.contains("wakes you") == true, "\(text(started))")
  let child = try #require(try await machine.server.library.session(id))
  #expect(child.parentID == lead.id && child.wakesParent)
  // The parent's chat holds the card's notice: what it was started with.
  let card = try #require(try await machine.notices(lead.id, .subagentStarted).first)
  #expect(card.subagents == [SubagentMark(sessionID: id, started: RuntimeStamp(runtime: crew.kind, model: "crew", modelName: "Crew"),
                                          permission: "ask", permissionName: "Ask")])

  // `wake: false` records a subagent that never wakes its parent.
  let quiet = try await machine.start(crew, from: lead.id, title: "Quiet", message: "Done", more: ["wake": .bool(false)])
  #expect(try await machine.server.library.session(quiet)?.wakesParent == false)

  // A channel with no chat here gives its sessions no parent, and its tool list has none of the new tools.
  let tools = try await machine.tools
  let byChannel = await tools.call("start_session", arguments: .object([
    "runtime": .string("crewA"), "title": .string("For a channel"), "message": .string("Done")]),
    caller: ToolCaller(machineID: machine.server.machineID, channelID: "channel"), forwarded: true)
  let channelChild = try #require(byChannel.structuredContent?["sessionID"]?.string, "\(text(byChannel))")
  #expect(try await machine.server.library.session(channelChild)?.parentID == nil)
  #expect(byChannel.structuredContent?["next"] == nil)
  let channelTools = tools.listing(forChannels: true).compactMap { $0["name"]?.string }
  #expect(!channelTools.contains("wait_session") && channelTools.contains("answer_session") && channelTools.contains("start_session"))
  let refused = await tools.call("wait_session", arguments: .object([:]), caller: ToolCaller(machineID: machine.server.machineID,
                                                                                              channelID: "channel"))
  #expect(refused.isError)
}

@Test(.timeLimit(.minutes(1)))
func theParentLinkSyncsAndAChildOnAnotherMachineWakesItsParent() async throws {
  let (a, b) = try await linked { [Crew("crewA")] }
  defer { a.server.stopLater(); b.server.stopLater() }
  let crewA = try #require(await a.server.sessions.allRuntimes.first as? Crew)
  let lead = try await a.chat(crewA, "Lead")
  let child = try await a.start(crewA, from: lead.id, title: "Far", message: "reply:From the server",
                                more: ["machineID": .string(b.server.machineID)])
  // Made on the server, with its parent link, which reaches the laptop.
  #expect(try await b.server.library.session(child)?.parentID == lead.id)
  #expect(try await eventually { try await a.server.library.session(child)?.parentID == lead.id })
  // Its finished turn reaches the laptop, whose server wakes the parent.
  #expect(try await eventually { try await a.reports(lead.id).count == 1 })
  #expect(try await eventually { crewA.heard(lead.id).contains { $0.contains("From the server") } })
}

@Test(.timeLimit(.minutes(1)))
func aSessionStartedWithNoProjectWorksInItsStartersProject() async throws {
  let (a, b) = try await linked { [Crew("crewA")] }
  defer { a.server.stopLater(); b.server.stopLater() }
  let crewA = try #require(await a.server.sessions.allRuntimes.first as? Crew)
  let onA = try await a.client.call(CreateFolder(name: "Site"))
  #expect(try await eventually { try await b.server.library.project(onA.projectID) != nil })
  let onB = try await b.client.call(CreateFolder(name: "Site", projectID: onA.projectID))
  #expect(try await eventually { try await a.server.library.folder(onB.id) != nil })
  let lead = try await a.client.call(CreateSession(runtime: crewA.kind, title: "Lead", folderID: onA.id))
  // Here, in the starter's own folder; on the other machine, in the project's folder there.
  let near = try await a.start(crewA, from: lead.id, title: "Near", message: "reply:Done")
  #expect(try await a.server.library.session(near)?.folderID == onA.id)
  let far = try await a.start(crewA, from: lead.id, title: "Far", message: "reply:Done",
                              more: ["machineID": .string(b.server.machineID)])
  #expect(try await b.server.library.session(far)?.folderID == onB.id)
  #expect(try await b.server.library.session(far)?.subagentParentID == lead.id)
  let other = try await b.client.call(CreateFolder(name: "Other"))
  #expect(try await eventually { try await a.server.library.folder(other.id) != nil })
  let separate = try await a.start(crewA, from: lead.id, title: "Other", message: "reply:Done",
                                   more: ["projectID": .string(other.projectID), "independent": .bool(false)])
  let managed = try #require(try await b.server.library.session(separate))
  #expect(managed.parentID == lead.id && managed.independent == true && managed.wakesParent)
  #expect(try await eventually { try await a.reports(lead.id).contains { notice in
    notice.subagents?.contains { $0.sessionID == separate } == true
  } })
  _ = try await a.server.library.updateSession(lead.id, archived: true)
  #expect(try await eventually { try await b.server.library.session(far)?.archived == true })
  #expect(try await eventually { try await b.server.library.session(separate)?.parentID == nil })
  _ = try await b.server.library.updateSession(lead.id, archived: false)
  #expect(try await eventually { try await a.server.library.session(far)?.archived == false })
  try await a.server.library.deleteSession(lead.id)
  #expect(try await eventually { try await b.server.library.session(far) == nil })
  #expect(try await b.server.library.session(separate)?.archived == false)
}

// MARK: Waking

@Test(.timeLimit(.minutes(1)))
func aFinishedSubagentWakesItsIdleParentOnceWithItsResult() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  let child = try await machine.start(crew, from: lead.id, title: "Review", message: "reply:All good")

  #expect(try await eventually { crew.heard(lead.id).count == 1 })
  let report = try #require(crew.heard(lead.id).first)
  #expect(report.contains("your subagents report") && report.contains("“Review”") && report.contains("All good"), "\(report)")
  let notice = try #require(try await machine.reports(lead.id).first)
  let end = try #require(try await machine.server.library.finishedTurn(of: child)?.end)
  #expect(notice.subagents == [SubagentMark(sessionID: child, outcome: .finished, through: end)])
  // Its record is from the subagent, under a source that makes it no manager.
  let record = try #require(try await machine.items(lead.id).first { item in
    if case .notice(let notice) = item.content { notice.kind == .subagentReport } else { false }
  })
  #expect(record.author?.sessionID == child && record.author?.source == .subagent)
  #expect(try await !machine.server.library.hasItem(in: lead.id, from: ItemAuthor(channelID: nil, name: "Review", sessionID: child)))
  // The parent's turn ended, and nothing more is due.
  #expect(try await eventually { !machine.isRunning(lead.id) })
  try await settle()
  #expect(crew.heard(lead.id).count == 1)
  #expect(try await machine.reports(lead.id).count == 1)
}

@Test(.timeLimit(.minutes(1)))
func aReportWaitsForANonSteeringParentsTurnAndJoinsASteeringOne() async throws {
  let plain = Crew("crewA"), steering = Crew("crewB", steers: true)
  let machine = try await Node.start([plain, steering])
  defer { machine.server.stopLater() }

  // A runtime that is not known to keep its tools running under a steer waits for the turn's end.
  let lead = try await machine.chat(plain, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  _ = try await machine.start(plain, from: lead.id, title: "Quick", message: "reply:Quick result")
  try await settle()
  #expect(crew(plain, heardOnly: 1, in: lead.id))
  #expect(try await machine.reports(lead.id).isEmpty)
  await plain.release("lead")
  #expect(try await eventually { plain.heard(lead.id).count == 2 })
  #expect(plain.heard(lead.id)[1].contains("Quick result"))

  // One that is joins the running turn.
  let other = try await machine.chat(steering, "Other")
  _ = try await machine.client.call(SendTurn(sessionID: other.id, text: "hold:other"))
  #expect(try await eventually { machine.isRunning(other.id) })
  _ = try await machine.start(steering, from: other.id, title: "Steered", message: "reply:Steered result")
  #expect(try await eventually { steering.heard(other.id).count == 2 })
  #expect(steering.heard(other.id)[1].contains("Steered result"))
  #expect(machine.isRunning(other.id))
  // Saved once the runtime took it.
  #expect(try await eventually { try await machine.reports(other.id).count == 1 })
  await steering.release("other")
}

private func crew(_ crew: Crew, heardOnly count: Int, in sessionID: String) -> Bool { crew.heard(sessionID).count == count }

@Test(.timeLimit(.minutes(1)))
func aReportWaitsWhileTheParentWaitsOnItsOwnPrompt() async throws {
  let steering = Crew("crewB", steers: true)
  let machine = try await Node.start([steering])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(steering, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "Ask me: which?"))
  #expect(try await eventually { machine.server.sessions.board.current.contains { $0.sessionID == lead.id && $0.awaiting == .question } })
  _ = try await machine.start(steering, from: lead.id, title: "Child", message: "reply:Child result")
  try await settle()
  // Never steered into a turn whose own question waits.
  #expect(steering.heard(lead.id).count == 1)
  let prompt = try #require(await machine.server.sessions.openHost(for: lead.id)?.openPrompts.first)
  _ = try await machine.client.call(AnswerPrompt(sessionID: lead.id, promptID: prompt.id, answer: .option("red")))
  #expect(try await eventually { steering.heard(lead.id).count == 2 })
  #expect(steering.heard(lead.id)[1].contains("Child result"))
}

@Test(.timeLimit(.minutes(1)))
func subagentsDoneTogetherReportInOneBatchWithinTheBudget() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  let first = try await machine.start(crew, from: lead.id, title: "First", message: "big:9000")
  let second = try await machine.start(crew, from: lead.id, title: "Second", message: "big:9000")
  let third = try await machine.start(crew, from: lead.id, title: "Third", message: "reply:Small result")
  #expect(try await eventually {
    var done = 0
    for id in [first, second, third] where try await machine.server.library.finishedTurn(of: id) != nil { done += 1 }
    return done == 3
  })
  await crew.release("lead")
  #expect(try await eventually { crew.heard(lead.id).count == 2 })
  let report = crew.heard(lead.id)[1]
  // The first fits whole; the second would pass the 16,000 bytes they share, so it is named; the third fits.
  #expect(report.contains(String(repeating: "x", count: 9000)))
  #expect(report.contains("“Second”") && report.contains("Read its result with `read_session` (sessionID \(second))"), "\(report)")
  #expect(report.contains("Small result"))
  #expect(report.utf8.count < 16_000 + 2_000)
  #expect(try await machine.reports(lead.id).first?.subagents?.map(\.sessionID) == [first, second, third])
  try await settle()
  #expect(crew.heard(lead.id).count == 2)
}

@Test(.timeLimit(.minutes(1)))
func aSubagentReportsOnceItsOwnSubagentsAndTheTurnTheirReportStartsAreDone() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let top = try await machine.chat(crew, "Top")
  let middle = try await machine.start(crew, from: top.id, title: "Middle", message: "hold:middle reply:Interim")
  _ = try await machine.start(crew, from: middle, title: "Bottom", message: "hold:bottom reply:hold:again")
  // The middle ends its turn while the bottom works for it: the top is not woken.
  await crew.release("middle")
  #expect(try await eventually { !machine.isRunning(middle) })
  try await settle()
  #expect(crew.heard(top.id).isEmpty)

  // The bottom's report starts the middle's next turn, which holds: still nothing for the top.
  await crew.release("bottom")
  #expect(try await eventually { crew.heard(middle).count == 2 && machine.isRunning(middle) })
  try await settle()
  #expect(crew.heard(top.id).isEmpty)

  // Once that turn ends, the top hears the middle's last result, not the one before.
  await crew.release("again")
  #expect(try await eventually { crew.heard(top.id).count == 1 })
  let report = crew.heard(top.id)[0]
  #expect(report.contains("“Middle”") && report.contains("Done.") && !report.contains("Interim"), "\(report)")
}

@Test(.timeLimit(.minutes(1)))
func aResultTheParentReadsItselfDoesNotWakeIt() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  let child = try await machine.start(crew, from: lead.id, title: "Child", message: "reply:Read me")
  #expect(try await eventually { try await machine.server.library.finishedTurn(of: child) != nil })

  let read = try await machine.call("read_session", as: lead.id, ["sessionID": .string(child)])
  #expect(read.structuredContent?["result"]?.string?.contains("Read me") == true, "\(text(read))")
  #expect(read.structuredContent?["outcome"] == .string("finished"))
  #expect(read.structuredContent?["parentID"] == .string(lead.id))
  // Saved as read, without a turn.
  #expect(try await eventually { try await machine.reports(lead.id).count == 1 })
  await crew.release("lead")
  #expect(try await eventually { !machine.isRunning(lead.id) })
  try await settle()
  #expect(crew.heard(lead.id).count == 1)

  // Its subagents as the parent reads itself.
  let own = try await machine.call("read_session", as: lead.id, ["sessionID": .string(lead.id)])
  let listed = own.structuredContent?["subagents"]?.array
  #expect(listed?.first?["sessionID"] == .string(child) && listed?.first?["status"] == .string("done"), "\(text(own))")
}

@Test(.timeLimit(.minutes(1)))
func aRestartNeitherDropsNorRepeatsAReport() async throws {
  let crew = Crew("crewA")
  var machine = try await Node.start([crew])
  let lead = try await machine.chat(crew, "Lead")
  let child = try await machine.start(crew, from: lead.id, title: "Long", message: "hold:never")
  #expect(try await eventually { machine.isRunning(child) })

  // The server stops while the subagent works: its turn is cut off.
  let folder = machine.folder
  await machine.server.stop()
  machine = try await Node.start([crew], folder: folder)
  defer { machine.server.stopLater() }
  // Back up, the cut-off turn is due, and the idle parent hears it once.
  #expect(try await eventually { try await machine.reports(lead.id).count == 1 })
  #expect(try await machine.reports(lead.id).first?.subagents?.first?.outcome == .interrupted)
  #expect(try await eventually { crew.heard(lead.id).contains { $0.contains("[interrupted]") } })
  #expect(try await eventually { !machine.isRunning(lead.id) })

  await machine.server.stop()
  let again = try await Node.start([crew], folder: folder)
  defer { again.server.stopLater() }
  try await settle()
  #expect(try await again.reports(lead.id).count == 1)
  #expect(crew.heard(lead.id).filter { $0.contains("your subagents report") }.count == 1)

  // Its next turn, which ends as usual, reports as finished: the cut-off turn is behind it.
  let sent = try await again.call("send_to_session", as: lead.id, ["sessionID": .string(child), "text": .string("reply:Back")])
  #expect(!sent.isError, "\(text(sent))")
  #expect(try await eventually { try await again.reports(lead.id).count == 2 })
  #expect(try await again.reports(lead.id).last?.subagents?.first?.outcome == .finished)
}

@Test(.timeLimit(.minutes(1)))
func aSubagentsTurnThePersonStartedDoesNotWakeTheParent() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  let child = try await machine.start(crew, from: lead.id, title: "Child", message: "reply:Asked by the parent")
  #expect(try await eventually { try await machine.reports(lead.id).count == 1 })
  #expect(try await eventually { !machine.isRunning(lead.id) })

  _ = try await machine.client.call(SendTurn(sessionID: child, text: "reply:Asked by the person"))
  #expect(try await eventually { crew.heard(child).count == 2 && !machine.isRunning(child) })
  try await settle()
  #expect(try await machine.reports(lead.id).count == 1)
  #expect(crew.heard(lead.id).count == 1)
}

@Test(.timeLimit(.minutes(1)))
func waitSessionReturnsResultsAndATimeoutStillWakes() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  // The parent waits from its running turn, as an agent does.
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })

  // One that finishes while the parent waits: the wait returns its result, which wakes no one after.
  let quick = try await machine.start(crew, from: lead.id, title: "Quick", message: "hold:quick reply:Quick result")
  async let waiting = machine.call("wait_session", as: lead.id, ["sessionIDs": .array([.string(quick)])])
  try await Task.sleep(for: .milliseconds(300))
  await crew.release("quick")
  let waited = try await waiting
  let entry = try #require(waited.structuredContent?["subagents"]?.array?.first, "\(text(waited))")
  #expect(entry["status"] == .string("done") && entry["result"]?.string?.contains("Quick result") == true, "\(text(waited))")
  #expect(waited.structuredContent?["timedOut"] == nil)
  #expect(try await machine.reports(lead.id).count == 1)

  // A slow one: the wait times out, says to end the turn, and its result wakes the parent later.
  let slow = try await machine.start(crew, from: lead.id, title: "Slow", message: "hold:slow reply:Slow result")
  let timedOut = try await machine.call("wait_session", as: lead.id, ["sessionIDs": .array([.string(slow)]), "timeout": .integer(1)])
  #expect(timedOut.structuredContent?["timedOut"] == .bool(true), "\(text(timedOut))")
  #expect(timedOut.structuredContent?["subagents"]?.array?.first?["status"] == .string("working"))
  #expect(timedOut.structuredContent?["next"]?.string?.contains("wake you") == true)
  await crew.release("slow")
  await crew.release("lead")
  #expect(try await eventually { crew.heard(lead.id).contains { $0.contains("Slow result") } })
  // The quick one's result, which the wait returned, never wakes it.
  try await settle()
  #expect(!crew.heard(lead.id).contains { $0.contains("Quick result") })

  // Only a session's own subagents.
  let stranger = try await machine.chat(crew, "Stranger")
  let refused = try await machine.call("wait_session", as: stranger.id, ["sessionIDs": .array([.string(slow)])])
  #expect(refused.isError && text(refused).contains("not your subagent"))
}

@Test(.timeLimit(.minutes(1)))
func aReportPendingAtShutdownIsDeliveredOnceAfterRestart() async throws {
  let crew = Crew("crewA")
  var machine = try await Node.start([crew])
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  let child = try await machine.start(crew, from: lead.id, title: "Child", message: "reply:Pending result")
  #expect(try await eventually { try await machine.server.library.finishedTurn(of: child) != nil })
  // Due, but the parent's turn runs on a runtime it is not steered into.
  try await settle()
  #expect(try await machine.reports(lead.id).isEmpty)

  let folder = machine.folder
  await machine.server.stop()
  machine = try await Node.start([crew], folder: folder)
  #expect(try await eventually { try await machine.reports(lead.id).count == 1 })
  #expect(try await eventually { crew.heard(lead.id).filter { $0.contains("Pending result") }.count == 1 })
  #expect(try await eventually { !machine.isRunning(lead.id) })
  await machine.server.stop()
  let again = try await Node.start([crew], folder: folder)
  defer { again.server.stopLater() }
  try await settle()
  #expect(try await again.reports(lead.id).count == 1)
  #expect(crew.heard(lead.id).filter { $0.contains("Pending result") }.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func aParentInTrashIsNotWokenUntilItComesBack() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.start(crew, from: lead.id, title: "Child", message: "hold:child reply:From the child")
  _ = try await machine.client.call(UpdateSession(sessionID: lead.id, archived: true))
  await crew.release("child")
  try await settle()
  #expect(crew.heard(lead.id).isEmpty)
  #expect(try await machine.reports(lead.id).isEmpty)
  _ = try await machine.client.call(UpdateSession(sessionID: lead.id, archived: false))
  #expect(try await eventually { crew.heard(lead.id).count == 1 })
  #expect(crew.heard(lead.id)[0].contains("From the child"))
}

@Test(.timeLimit(.minutes(1)))
func aReportThatCannotGoIsTriedLessOftenThenSaidOnceUntilTheParentGoesOn() async throws {
  let stuck = Crew("crewF"), crew = Crew("crewA")
  let machine = try await Node.start([stuck, crew])
  defer { machine.server.stopLater() }
  await (try await machine.tools.subagents).setRetryDelay(.milliseconds(100))
  stuck.failsOpen.withLock { $0 = true }
  let lead = try await machine.chat(stuck, "Lead")
  _ = try await machine.start(crew, from: lead.id, title: "First", message: "reply:First result")
  // Not the open a new chat may begin by itself.
  let since = ContinuousClock.now
  // Tried four times, 100, 200 and 400 ms apart; then the chat says it did not go, once.
  #expect(try await eventually { try await !machine.notices(lead.id, .failure).isEmpty })
  try await Task.sleep(for: .seconds(1))
  let said = try await machine.notices(lead.id, .failure)
  #expect(said.count == 1 && said[0].text.hasPrefix("The subagents' report could not be delivered"), "\(said)")
  #expect(try await machine.reports(lead.id).isEmpty)
  let tries = stuck.opens.withLock { $0 }.filter { $0 > since }
  #expect(tries.count == 4, "\(tries)")
  if tries.count == 4 {
    for (gap, least) in zip(zip(tries, tries.dropFirst()).map { $1 - $0 }, [100, 200, 400]) {
      #expect(gap >= .milliseconds(least), "\(gap)")
    }
  }

  // Once a turn of the parent ends, as when the person chats on, it is tried again.
  stuck.failsOpen.withLock { $0 = false }
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "reply:Hi"))
  #expect(try await eventually { stuck.heard(lead.id).count == 2 })
  #expect(stuck.heard(lead.id)[1].contains("First result"), "\(stuck.heard(lead.id))")
  #expect(try await machine.notices(lead.id, .failure).count == 1)
}

@Test(.timeLimit(.minutes(1)))
func aSubagentMovedMidTurnReportsTheTurnItGoesOnWith() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  let child = try await machine.start(crew, from: lead.id, title: "Mover", message: "hold:first reply:Went on")
  #expect(try await eventually { machine.isRunning(child) })
  let folder = try await machine.client.call(CreateFolder(name: "Site"))
  _ = try await machine.client.call(MoveSession(sessionID: child, machineID: machine.server.machineID, folderID: folder.id,
                                                keepGoing: true))
  // Its turn stopped for the move and goes on there: given the conversation
  // so far, which holds again. Nothing is reported meanwhile.
  #expect(try await eventually { crew.heard(child).count == 2 && machine.isRunning(child) })
  try await settle()
  #expect(try await machine.reports(lead.id).isEmpty)
  #expect(try await machine.server.library.subagents(of: lead.id).first?.due == false)

  // The turn it went on with ends, and that is what it reports.
  await crew.release("first")
  #expect(try await eventually { try await machine.reports(lead.id).count == 1 })
  #expect(try await machine.reports(lead.id).first?.subagents?.first?.outcome == .finished)
  #expect(try await eventually { crew.heard(lead.id).count == 1 })
  #expect(crew.heard(lead.id)[0].contains("Went on") && !crew.heard(lead.id)[0].contains("[interrupted]"), "\(crew.heard(lead.id)[0])")
  try await settle()
  #expect(try await machine.reports(lead.id).count == 1)
}

@Test
func aMoveThatCouldNotGoOnEndsTheTurnItStopped() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-subagents-\(UUID().uuidString)")
  let library = try await Library.open(folder: folder, machineName: "Mac")
  let lead = try await library.createSession(runtime: RuntimeKind(rawValue: "crewA"), title: "Lead")
  let child = try await library.createSession(runtime: RuntimeKind(rawValue: "crewA"), title: "Child", parentID: lead.id,
                                              wakesParent: true)
  let parent = ItemAuthor(channelID: nil, name: "Lead", sessionID: lead.id)
  _ = try await library.appendItem(sessionID: child.id, content: .userMessage(text: "Go"), author: parent)
  _ = try await library.appendItem(sessionID: child.id, content: .assistantMessage(text: "Working"))
  _ = try await library.appendItem(sessionID: child.id, content: .notice(Notice(kind: .interrupted, text: "This reply was stopped to move the chat.")))
  _ = try await library.appendItem(sessionID: child.id, content: .notice(Notice(kind: .turnEnded, text: "moved")))
  // It goes on where it moved: not done.
  #expect(try await library.subagents(of: lead.id).first?.due == false)
  #expect(try await library.subagents(of: lead.id).first?.working == true)
  // It could not go on: done, as failed.
  _ = try await library.appendItem(sessionID: child.id, content: .notice(Notice(kind: .failure, text: "The agent did not go on by itself: no.")))
  #expect(try await library.subagents(of: lead.id).first?.due == true)
  #expect(try await library.finishedTurn(of: child.id)?.outcome == .failed)
}

@Test(.timeLimit(.minutes(1)))
func aMoveThatWentNoFurtherIsEndedByStopOrARestart() async throws {
  let crew = Crew("crewA")
  var machine = try await Node.start([crew])
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  let stopped = try await machine.start(crew, from: lead.id, title: "Stopped", message: "reply:One")
  let lost = try await machine.start(crew, from: lead.id, title: "Lost", message: "reply:Two")
  #expect(try await eventually {
    let first = try await machine.server.library.finishedTurn(of: lost), second = try await machine.server.library.finishedTurn(of: stopped)
    return first != nil && second != nil
  })
  // Each asked again, and stopped for a move that was to go on, which went no further.
  let library = machine.server.library, parent = ItemAuthor(channelID: nil, name: "Lead", sessionID: lead.id)
  for id in [stopped, lost] {
    _ = try await library.appendItem(sessionID: id, content: .userMessage(text: "Again"), author: parent)
    _ = try await library.appendItem(sessionID: id, content: .notice(Notice(kind: .interrupted, text: "This reply was stopped to move the chat.")))
    _ = try await library.appendItem(sessionID: id, content: .notice(Notice(kind: .turnEnded, text: "moved")))
  }
  #expect(try await library.subagents(of: lead.id).allSatisfy { $0.working && !$0.due })
  // The parent's stop ends one: it is not working, and owes nothing.
  let stop = try await machine.call("stop_session", as: lead.id, ["sessionID": .string(stopped)])
  #expect(!stop.isError, "\(text(stop))")
  #expect(try await library.subagents(of: lead.id).first { $0.session.id == stopped }.map { !$0.working && !$0.owes } == true)
  #expect(try await library.subagentsLeftMidMove() == [lost])

  // A restart says the other's move went no further, which ends its turn as failed.
  let folder = machine.folder
  await machine.server.stop()
  machine = try await Node.start([crew], folder: folder)
  defer { machine.server.stopLater() }
  #expect(try await eventually { try await !machine.notices(lost, .failure).isEmpty })
  #expect(try await machine.server.library.finishedTurn(of: lost)?.outcome == .failed)
  #expect(try await eventually { try await machine.reports(lead.id).contains { $0.subagents?.contains { $0.sessionID == lost && $0.outcome == .failed } == true } })
  #expect(try await machine.server.library.subagentsLeftMidMove().isEmpty)
}

@Test
func aSubagentsStandingCountsItsTurnsAndTheOneUnderWay() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-subagents-\(UUID().uuidString)")
  let library = try await Library.open(folder: folder, machineName: "Mac")
  let lead = try await library.createSession(runtime: RuntimeKind(rawValue: "crewA"), title: "Lead")
  let child = try await library.createSession(runtime: RuntimeKind(rawValue: "crewA"), title: "Child", parentID: lead.id,
                                              wakesParent: true)
  let start = Date(timeIntervalSince1970: 1_000_000)
  func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
  let parent = ItemAuthor(channelID: nil, name: "Lead", sessionID: lead.id)
  func standing() async throws -> SubagentStanding? {
    try await library.sessions(ids: [child.id], standing: true).first?.subagent
  }
  // A turn of 10 s, cut off by its server: two ends in a row count once.
  _ = try await library.appendItem(sessionID: child.id, content: .userMessage(text: "Go"), author: parent, createdAt: at(0))
  _ = try await library.appendItem(sessionID: child.id, content: .assistantMessage(text: "Half"), createdAt: at(5))
  _ = try await library.appendItem(sessionID: child.id, content: .notice(Notice(kind: .interrupted, text: "Cut off.")), createdAt: at(10))
  _ = try await library.appendItem(sessionID: child.id, content: .notice(Notice(kind: .turnEnded, text: "")), createdAt: at(11))
  var now = try #require(try await standing())
  #expect(now.worked == 10 && now.since == nil && !now.working && now.outcome == .interrupted, "\(now)")
  // A second turn under way since 100 s.
  _ = try await library.appendItem(sessionID: child.id, content: .userMessage(text: "Again"), author: parent, createdAt: at(100))
  now = try #require(try await standing())
  #expect(now.worked == 10 && now.since == at(100) && now.working && now.outcome == nil, "\(now)")
  // It ends at 130 s.
  _ = try await library.appendItem(sessionID: child.id, content: .assistantMessage(text: "Done"), createdAt: at(120))
  _ = try await library.appendItem(sessionID: child.id, content: .notice(Notice(kind: .turnEnded, text: "")), createdAt: at(130))
  now = try #require(try await standing())
  #expect(now.worked == 40 && now.since == nil && !now.working && now.outcome == .finished, "\(now)")
  // Only lists read it, and only for subagents.
  #expect(try await library.session(child.id)?.subagent == nil)
  #expect(try await library.sessions(ids: [lead.id], standing: true).first?.subagent == nil)
}

// MARK: Permission ceiling

@Test
func permissionModesRankAndStepDown() {
  let ranks = PermissionRanks(Crew.ranks)
  #expect(ranks.rank("full") == 3 && ranks.rank("unknown") == 3 && ranks.ceiling("unknown") == 0)
  #expect(PermissionRanks(nil).rank("anything") == 3 && PermissionRanks(nil).ceiling(nil) == 3)
  let offered = Crew.modes.map(\.id)
  #expect(ranks.broadest(of: offered, within: 1, parentMode: "edit") == "edit")
  #expect(ranks.broadest(of: offered, within: 2, parentMode: nil) == "auto")
  // Among equals: the parent's own mode, else never plan.
  #expect(ranks.broadest(of: offered, within: 0, parentMode: "plan") == "plan")
  #expect(ranks.broadest(of: offered, within: 0, parentMode: "readOnly") == "ask")
  #expect(ranks.broadest(of: ["plan"], within: 0, parentMode: nil) == "plan")
  #expect(ranks.broadest(of: ["full"], within: 2, parentMode: nil) == nil)
}

/// The ranks and steering are the catalog's, as this source tree has it.
@Test
func theHarnessCatalogRanksModesAndSaysWhichSteeringKeepsTools() throws {
  struct File: Decodable { var harnesses: [Harness] }
  var root = URL(fileURLWithPath: #filePath)
  for _ in 0..<4 { root.deleteLastPathComponent() }
  let data = try Data(contentsOf: root.appendingPathComponent("harnesses/catalog.json"))
  let harnesses = Dictionary(uniqueKeysWithValues: try JSONDecoder().decode(File.self, from: data).harnesses.map { ($0.runtime, $0) })
  #expect(harnesses["codex"]?.permissionRanks == ["read-only": 0, "workspace-write": 1, "agent": 2, "agent-full-access": 3])
  #expect(harnesses["claudeCode"]?.permissionRanks == ["default": 0, "plan": 0, "acceptEdits": 1, "auto": 2, "bypassPermissions": 3])
  #expect(harnesses["openCode"]?.permissionRanks == ["plan": 0, "build": 3])
  #expect(harnesses["grokBuild"]?.permissionRanks?["dontAsk"] == 3)
  #expect(harnesses["piDurable"]?.permissionRanks == nil)
  #expect(harnesses.values.filter { $0.steersKeepingTools == true }.map(\.runtime) == ["codex"])
  // Every mode a harness lists is ranked.
  for harness in harnesses.values {
    for mode in harness.permissionModes ?? [] { #expect(harness.permissionRanks?[mode.id] != nil, "\(harness.id) \(mode.id)") }
  }
}

@Test(.timeLimit(.minutes(1)))
func aSubagentRunsNoBroaderThanTheSessionThatStartsOrChangesIt() async throws {
  let crew = Crew("crewA"), child = Crew("crewC")
  let narrow = Crew("crewB", modes: [SessionOption(id: "readOnly", name: "Read only"), SessionOption(id: "all", name: "All")],
                    ranks: ["readOnly": 0, "all": 3], opensWith: "readOnly")
  let machine = try await Node.start([crew, child, narrow, StandInRuntime()])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead", permission: "edit")

  // Broader than its own: refused, saying what is allowed.
  let broad = try await machine.call("start_session", as: lead.id, [
    "runtime": .string("crewC"), "title": .string("Broad"), "message": .string("Done"), "permission": .string("auto")])
  #expect(broad.isError && text(broad).contains("broader than your own mode, edit"), "\(text(broad))")
  // Left out, the mode a new chat opens with (full) steps down to the broadest within it.
  let stepped = try await machine.call("start_session", as: lead.id, [
    "runtime": .string("crewC"), "title": .string("Stepped"), "message": .string("Done")])
  #expect(stepped.structuredContent?["permission"] == .string("edit"), "\(text(stepped))")
  let fine = try await machine.call("start_session", as: lead.id, [
    "runtime": .string("crewC"), "title": .string("Fine"), "message": .string("Done"), "permission": .string("ask")])
  let fineID = try #require(fine.structuredContent?["sessionID"]?.string, "\(text(fine))")

  // Changing its subagent: no broader either.
  let widened = try await machine.call("configure_session", as: lead.id, ["sessionID": .string(fineID), "permission": .string("full")])
  #expect(widened.isError && text(widened).contains("Nothing was changed"), "\(text(widened))")
  let changed = try await machine.call("configure_session", as: lead.id, ["sessionID": .string(fineID), "permission": .string("edit")])
  #expect(changed.structuredContent?["permission"] == .string("edit"), "\(text(changed))")

  let independent = try await machine.start(child, from: lead.id, title: "Independent", message: "Done",
                                            more: ["independent": .bool(true), "permission": .string("ask")])
  let denied = try await machine.call("configure_session", as: lead.id, [
    "sessionID": .string(independent), "permission": .string("full")])
  #expect(denied.isError && text(denied).contains("Nothing was changed"))

  // A runtime with no modes asks for nothing, which nothing narrower than that allows.
  let unranked = try await machine.call("start_session", as: lead.id, [
    "runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Unranked"), "message": .string("Hello")])
  #expect(unranked.isError && text(unranked).contains("has no permission modes"), "\(text(unranked))")

  // From a parent in another mode of the lowest rank, never plan; from one in plan, plan.
  let reader = try await machine.chat(narrow, "Reader")
  let asked = try await machine.call("start_session", as: reader.id, [
    "runtime": .string("crewC"), "title": .string("Asked"), "message": .string("Done")])
  #expect(asked.structuredContent?["permission"] == .string("ask"), "\(text(asked))")
  let planner = try await machine.chat(crew, "Planner", permission: "plan")
  let planned = try await machine.call("start_session", as: planner.id, [
    "runtime": .string("crewC"), "title": .string("Planned"), "message": .string("Done")])
  #expect(planned.structuredContent?["permission"] == .string("plan"), "\(text(planned))")

  // The person's own change has no ceiling.
  _ = try await machine.client.call(ConfigureSession(sessionID: fineID, permission: "full"))
  #expect(try await eventually { try await machine.server.library.session(fineID)?.permission == "full" })
}

@Test(.timeLimit(.minutes(1)))
func aSubagentGetsNoToolGroupItsParentLacks() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(UpdateSession(sessionID: lead.id, tools: [.sessions, .notes]))
  let child = try await machine.start(crew, from: lead.id, title: "Child", message: "Done")
  #expect(await WovenTools.enabledGroups(sessionID: child, in: machine.server.library) == [.sessions, .notes])

  // A call forwarded from the parent's machine carries its groups; one without them gives none.
  let tools = try await machine.tools
  var ids: [Set<ToolGroup>?: String] = [:]
  for groups in [Set<ToolGroup>([.notes, .browser]), nil] {
    let started = await tools.call("start_session", arguments: .object([
      "runtime": .string("crewA"), "title": .string("Forwarded \(groups == nil ? "bare" : "with groups")"), "message": .string("Done")]),
      caller: ToolCaller(machineID: "elsewhere", sessionID: lead.id, permissionRank: 3, toolGroups: groups), forwarded: true)
    ids[groups] = try #require(started.structuredContent?["sessionID"]?.string, "\(text(started))")
  }
  #expect(await WovenTools.enabledGroups(sessionID: try #require(ids[[.notes, .browser]]), in: machine.server.library) == [.notes, .browser])
  #expect(await WovenTools.enabledGroups(sessionID: try #require(ids[nil]), in: machine.server.library) == [])
}

@Test(.timeLimit(.minutes(1)))
func aSubagentWithAQuestionAndAnApprovalOpenWaitsOnTheApprovalAndItsParentGetsTheQuestion() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead", permission: "edit")
  let child = try await machine.start(crew, from: lead.id, title: "Asker", message: "Ask both:")
  #expect(try await eventually {
    machine.server.sessions.board.current.contains { $0.sessionID == child && $0.awaiting == .approval }
  })
  // The approval opened after it takes nothing from the question, which is still the parent's to answer.
  #expect(try await eventually { crew.heard(lead.id).contains { $0.contains("is blocked on a question (promptID question-1)") } })
  #expect(!crew.heard(lead.id).joined().contains("approval-1"))
}

// MARK: Stop

@Test(.timeLimit(.minutes(1)))
func stopWhileASubagentStartsStopsItToo() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  crew.opensAfter.withLock { $0 = "open" }
  let starting = Task {
    try await machine.call("start_session", as: lead.id, [
      "runtime": .string("crewA"), "title": .string("Late"), "message": .string("hold:late")])
  }
  #expect(try await eventually { crew.opens.withLock { $0.count } == 2 })
  _ = try await machine.client.call(InterruptTurn(sessionID: lead.id))
  #expect(try await eventually { !machine.isRunning(lead.id) })
  await crew.release("open")
  let result = try await starting.value
  #expect(result.isError && text(result).contains("stopped with this chat"), "\(text(result))")
  let late = try #require(try await machine.server.library.subagents(of: lead.id).first?.session.id)
  #expect(try await eventually { try await !machine.notices(late, .stoppedByParent).isEmpty })
  #expect(try await eventually { !machine.isRunning(late) })
}

@Test(.timeLimit(.minutes(1)))
func stopAfterAStartRepliedPendingStopsTheSubagentAsItsMessageGoesIn() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  try await machine.tools.replyLimit.withLock { $0 = .milliseconds(200) }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  crew.opensAfter.withLock { $0 = "open" }
  let arguments: [String: JSONValue] = ["runtime": .string("crewA"), "title": .string("Late"), "message": .string("hold:late")]
  let started = try await machine.call("start_session", as: lead.id, arguments)
  #expect(started.structuredContent?["pending"] == .bool(true), "\(text(started))")
  let late = try #require(started.structuredContent?["sessionID"]?.string)
  // Asked again, as after a lost reply: the same subagent, and one card for it.
  let again = try await machine.call("start_session", as: lead.id, arguments)
  #expect(again.structuredContent?["sessionID"] == .string(late) && again.structuredContent?["alreadyStarted"] == .bool(true))
  #expect(try await machine.notices(lead.id, .subagentStarted).count == 1)

  _ = try await machine.client.call(InterruptTurn(sessionID: lead.id))
  #expect(try await eventually { !machine.isRunning(lead.id) })
  await crew.release("open")
  #expect(try await eventually { crew.heard(late).count == 1 })
  #expect(try await eventually { !machine.isRunning(late) })
  #expect(try await !machine.notices(late, .stoppedByParent).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func stopStopsWorkingSubagentsAllTheWayDownAndNoneOfThemWakes() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  let done = try await machine.start(crew, from: lead.id, title: "Done early", message: "reply:Early")
  let working = try await machine.start(crew, from: lead.id, title: "Working", message: "hold:working")
  let grandchild = try await machine.start(crew, from: working, title: "Grandchild", message: "hold:grandchild")
  #expect(try await eventually {
    let finished = try await machine.server.library.finishedTurn(of: done) != nil
    return machine.isRunning(working) && machine.isRunning(grandchild) && finished
  })

  _ = try await machine.client.call(InterruptTurn(sessionID: lead.id))
  #expect(try await eventually { !machine.isRunning(working) && !machine.isRunning(grandchild) && !machine.isRunning(lead.id) })
  #expect(try await eventually { try await machine.notices(working, .stoppedByParent).first?.text == "Stopped with its parent “Lead”." })
  #expect(try await eventually { try await !machine.notices(grandchild, .stoppedByParent).isEmpty })
  #expect(try await eventually { try await !machine.notices(lead.id, .subagentsStopped).isEmpty })
  let stopped = try #require(try await machine.notices(lead.id, .subagentsStopped).first)
  #expect(stopped.subagents?.map(\.sessionID) == [working] && stopped.text.contains("“Working”"))
  // Nothing wakes the stopped parent, not even what finished before Stop.
  try await settle()
  #expect(crew.heard(lead.id).count == 1)
  #expect(try await machine.reports(lead.id).isEmpty)

  // Its next turn is told, and then the one that finished early reports.
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "reply:Next"))
  #expect(try await eventually { crew.heard(lead.id).count >= 2 })
  let told = crew.heard(lead.id)[1]
  #expect(told.contains("Stop on this session also stopped these subagents") && told.contains("- Working (session \(working))"),
          "\(told)")
  #expect(try await eventually { crew.heard(lead.id).count == 3 })
  #expect(crew.heard(lead.id)[2].contains("Early") && !crew.heard(lead.id)[2].contains("Working”"))
}

@Test(.timeLimit(.minutes(1)))
func stopReachesTheSubagentsOfAnIdleSubagent() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let top = try await machine.chat(crew, "Top")
  let middle = try await machine.start(crew, from: top.id, title: "Middle", message: "hold:middle")
  #expect(try await eventually { machine.isRunning(middle) })
  let bottom = try await machine.start(crew, from: middle, title: "Bottom", message: "hold:bottom")
  await crew.release("middle")
  #expect(try await eventually { !machine.isRunning(middle) && machine.isRunning(bottom) })

  _ = try await machine.client.call(InterruptTurn(sessionID: top.id))
  #expect(try await eventually { !machine.isRunning(bottom) })
  #expect(try await eventually { try await machine.notices(bottom, .stoppedByParent).first?.text == "Stopped with its parent “Middle”." })
  // The idle middle one worked while its own did: it stopped too, and is named.
  #expect(try await eventually { try await machine.notices(middle, .stoppedByParent).first?.text == "Stopped with its parent “Top”." })
  #expect(try await eventually { try await machine.notices(top.id, .subagentsStopped).first?.subagents?.map(\.sessionID) == [middle] })
  // What it said before is never reported as its result.
  _ = try await machine.client.call(SendTurn(sessionID: top.id, text: "reply:Next"))
  #expect(try await eventually { !machine.isRunning(top.id) && crew.heard(top.id).count == 1 })
  try await settle()
  #expect(crew.heard(top.id).count == 1)
  #expect(try await machine.reports(top.id).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func aReportCannotStartATurnAfterStopEndedTheOneItCameToSteer() async throws {
  let steering = Crew("crewB", steers: true)
  let machine = try await Node.start([steering])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(steering, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead gate:gate"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  _ = try await machine.start(steering, from: lead.id, title: "Child", message: "reply:Child result")
  // The report comes to steer the running turn; Stop ends that turn before the runtime answers.
  #expect(try await eventually { steering.gated.withLock { $0[lead.id] } == 1 })
  _ = try await machine.client.call(InterruptTurn(sessionID: lead.id))
  #expect(try await eventually { !machine.isRunning(lead.id) })
  await steering.release("gate")
  try await settle()
  #expect(!machine.isRunning(lead.id))
  #expect(steering.heard(lead.id).count == 1)
  #expect(try await machine.reports(lead.id).isEmpty)
  #expect(try await machine.server.library.finishedTurn(of: lead.id)?.outcome == .stopped)
}

@Test(.timeLimit(.minutes(1)))
func stopReachesSubagentsOnAnotherMachineAndNamesThoseItCannot() async throws {
  let (a, b) = try await linked { [Crew("crewA")] }
  defer { a.server.stopLater() }
  let crewA = try #require(await a.server.sessions.allRuntimes.first as? Crew)
  let lead = try await a.chat(crewA, "Lead")
  let far = try await a.start(crewA, from: lead.id, title: "Far", message: "hold:far", more: ["machineID": .string(b.server.machineID)])
  #expect(try await eventually { b.isRunning(far) })
  _ = try await a.client.call(InterruptTurn(sessionID: lead.id))
  #expect(try await eventually { !b.isRunning(far) })
  #expect(try await eventually { try await b.notices(far, .stoppedByParent).first?.text == "Stopped with its parent “Lead”." })
  #expect(try await eventually { try await a.notices(lead.id, .subagentsStopped).first?.text == "Stop also stopped “Far”." })

  // One on a machine Stop cannot reach is named as maybe still working.
  let gone = try await a.start(crewA, from: lead.id, title: "Gone", message: "hold:gone", more: ["machineID": .string(b.server.machineID)])
  #expect(try await eventually { b.isRunning(gone) })
  await b.server.stop()
  _ = try await a.client.call(InterruptTurn(sessionID: lead.id))
  #expect(try await eventually { try await a.notices(lead.id, .subagentsStopped).count == 2 })
  let missed = try #require(try await a.notices(lead.id, .subagentsStopped).last)
  #expect(missed.text == "Could not reach “Gone”, which may still be working.", "\(missed.text)")
  #expect(missed.subagents == [SubagentMark(sessionID: gone, outcome: .unreachable)])
  // The parent's next turn is told.
  _ = try await a.client.call(SendTurn(sessionID: lead.id, text: "reply:Next"))
  #expect(try await eventually { crewA.heard(lead.id).count == 1 })
  #expect(crewA.heard(lead.id)[0].contains("could not reach these subagents") && crewA.heard(lead.id)[0].contains("- Gone (session \(gone))"),
          "\(crewA.heard(lead.id)[0])")
}

@Test(.timeLimit(.minutes(1)))
func aResultReadAfterTheTurnEndedIsNotSavedAsRead() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  let child = try await machine.start(crew, from: lead.id, title: "Child", message: "reply:Done here")
  #expect(try await eventually { try await machine.server.library.finishedTurn(of: child) != nil })
  _ = try await machine.client.call(InterruptTurn(sessionID: lead.id))
  #expect(try await eventually { !machine.isRunning(lead.id) })

  // Read with no turn running, as a call Stop cut off would: nothing reached
  // the agent, so nothing is saved, and the stopped chat stays settled.
  let read = try await machine.call("read_session", as: lead.id, ["sessionID": .string(child)])
  #expect(read.structuredContent?["result"]?.string?.contains("Done here") == true, "\(text(read))")
  try await settle()
  let transcript = try await machine.items(lead.id).map { "\($0.sequence) \($0.author?.name ?? "") \($0.content)" }
  #expect(try await machine.reports(lead.id).isEmpty, "\(transcript)")
  #expect(try await machine.server.library.finishedTurn(of: lead.id)?.outcome == .stopped)

  // Its next turn ends, and the result is reported then.
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "reply:Next"))
  #expect(try await eventually { crew.heard(lead.id).count == 3 })
  #expect(crew.heard(lead.id)[2].contains("Done here"))
}

@Test(.timeLimit(.minutes(1)))
func aQuestionWhoseTurnEndedWithNoWordOfItIsForgotten() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  #expect(try await eventually { machine.isRunning(lead.id) })
  let child = try await machine.start(crew, from: lead.id, title: "Child", message: "reply:Done")
  #expect(try await eventually { try await machine.server.library.finishedTurn(of: child) != nil })
  let subagents = try await machine.tools.subagents

  // Its owner said it asks, then stopped with the question open, and no word that it went came.
  let after = try #require(try await machine.items(child).last?.sequence)
  await subagents.heard(SubagentPrompt(parentID: lead.id, subagentID: child,
                                       prompt: Prompt(id: "ask-9", kind: .question, text: "Which?"), after: after))
  #expect(await subagents.openPrompts(among: [child], of: lead.id)[child]?.id == "ask-9")
  // A newer turn end than the question, as its restart saves, synced here: it no longer waits.
  _ = try await machine.server.library.appendItem(sessionID: child, content: .notice(Notice(
    kind: .interrupted, text: "The session was stopped while this reply was being written.")))
  #expect(try await eventually { await subagents.openPrompts(among: [child], of: lead.id).isEmpty })
  await crew.release("lead")
}

@Test(.timeLimit(.minutes(1)))
func theNoteOfStoppedSubagentsWaitsPastACommand() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  let library = machine.server.library
  _ = try await library.appendItem(sessionID: lead.id, content: .notice(Notice(
    kind: .subagentsStopped, text: "Stop also stopped “Child”.", subagents: [SubagentMark(sessionID: "child", outcome: .stopped)])))
  _ = try await library.appendItem(sessionID: lead.id, content: .userMessage(text: "/compact"))
  #expect(try await library.untoldStops(in: lead.id).map(\.sessionID) == ["child"])
  _ = try await library.appendItem(sessionID: lead.id, content: .userMessage(text: "Go on"))
  #expect(try await library.untoldStops(in: lead.id).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func aParentsOwnStopDoesNotWakeIt() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  let child = try await machine.start(crew, from: lead.id, title: "Child", message: "hold:child")
  #expect(try await eventually { machine.isRunning(child) })
  let stopped = try await machine.call("stop_session", as: lead.id, ["sessionID": .string(child)])
  #expect(stopped.structuredContent?["stopped"] == .bool(true), "\(text(stopped))")
  #expect(try await eventually { try await machine.notices(child, .stoppedByParent).first?.text == "Stopped by its parent “Lead”." })
  try await settle()
  #expect(crew.heard(lead.id).isEmpty)
}

// MARK: Authority

@Test(.timeLimit(.minutes(1)))
func aSubagentManagesNoneOfTheSessionsItWorksFor() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  _ = try await machine.client.call(SendTurn(sessionID: lead.id, text: "hold:lead"))
  let child = try await machine.start(crew, from: lead.id, title: "Child", message: "Done")
  #expect(try await eventually { try await machine.server.library.finishedTurn(of: child) != nil })
  // A message to its parent, and its reports there, make it no manager of it.
  let sent = try await machine.call("send_to_session", as: child, ["sessionID": .string(lead.id), "text": .string("Hello")])
  #expect(!sent.isError, "\(text(sent))")
  let refused = try await machine.call("stop_session", as: child, ["sessionID": .string(lead.id)])
  #expect(refused.isError && text(refused).contains("started yours"), "\(text(refused))")
  #expect(machine.isRunning(lead.id))
  await crew.release("lead")
}

// MARK: Questions

@Test(.timeLimit(.minutes(1)))
func aSubagentsQuestionReachesItsParentWhichAloneAnswersIt() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  let child = try await machine.start(crew, from: lead.id, title: "Asker", message: "Ask me: which colour?")

  #expect(try await eventually { crew.heard(lead.id).count == 1 })
  let asked = crew.heard(lead.id)[0]
  let prompt = try #require(await machine.server.sessions.openHost(for: child)?.openPrompts.first)
  #expect(asked.contains("is blocked on a question (promptID \(prompt.id))") && asked.contains("answer_session"), "\(asked)")
  #expect(try await machine.reports(lead.id).first?.subagents?.first?.outcome == .question)
  #expect(try await eventually { !machine.isRunning(lead.id) })

  // A message cannot answer it; only its parent can, with `answer_session`.
  let sent = try await machine.call("send_to_session", as: lead.id, ["sessionID": .string(child), "text": .string("Red")])
  #expect(sent.isError && text(sent).contains("Never guess an answer"), "\(text(sent))")
  let stranger = try await machine.chat(crew, "Stranger")
  let notYours = try await machine.call("answer_session", as: stranger.id, [
    "sessionID": .string(child), "promptID": .string(prompt.id), "option": .string("red")])
  #expect(notYours.isError)
  let answered = try await machine.call("answer_session", as: lead.id, [
    "sessionID": .string(child), "promptID": .string(prompt.id), "option": .string("red")])
  #expect(!answered.isError, "\(text(answered))")
  #expect(try await eventually { try await machine.notices(child, .answeredByParent).first?.text == "Answered by “Lead”." })
  // Its turn goes on, and its result wakes the parent.
  #expect(try await eventually { crew.heard(lead.id).count == 2 })
  #expect(crew.heard(lead.id)[1].contains("Answered"))
  #expect(try await eventually { !machine.isRunning(lead.id) })

  // Another subagent's question, whose id is the same in its own session, reaches the parent too.
  let other = try await machine.start(crew, from: lead.id, title: "Asker two", message: "Ask me: which shape?")
  #expect(try await eventually { crew.heard(lead.id).count == 3 })
  #expect(crew.heard(lead.id)[2].contains(other) && crew.heard(lead.id)[2].contains("promptID \(prompt.id)"),
          "\(crew.heard(lead.id)[2])")
}

@Test(.timeLimit(.minutes(1)))
func aParentAnswersASubagentsQuestionOnAnotherMachine() async throws {
  let (a, b) = try await linked { [Crew("crewA")] }
  defer { a.server.stopLater(); b.server.stopLater() }
  let crewA = try #require(await a.server.sessions.allRuntimes.first as? Crew)
  let crewB = try #require(await b.server.sessions.allRuntimes.first as? Crew)
  let lead = try await a.chat(crewA, "Lead")
  let far = try await a.start(crewA, from: lead.id, title: "Far asker", message: "Ask me: which colour?",
                              more: ["machineID": .string(b.server.machineID)])
  // Its question, told by its owner, wakes the parent.
  #expect(try await eventually { crewA.heard(lead.id).count == 1 })
  #expect(crewA.heard(lead.id)[0].contains("promptID question-1"), "\(crewA.heard(lead.id)[0])")
  // The answer goes to the machine that owns it, and its turn goes on there.
  let answered = try await a.call("answer_session", as: lead.id, [
    "sessionID": .string(far), "promptID": .string("question-1"), "option": .string("blue")])
  #expect(!answered.isError, "\(text(answered))")
  #expect(try await eventually { try await !b.notices(far, .answeredByParent).isEmpty })
  #expect(try await eventually { crewA.heard(lead.id).count == 2 })
  #expect(crewA.heard(lead.id)[1].contains("Answered"), "\(crewA.heard(lead.id)[1])")
  #expect(crewB.heard(far).count == 1)
}

@Test(.timeLimit(.minutes(1)))
func anApprovalAboveTheParentsOwnModeWakesItNotAndIsThePersonsToGive() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead", permission: "auto")
  let child = try await machine.start(crew, from: lead.id, title: "Needs approval", message: "Approve me: delete it?")
  #expect(try await eventually { await machine.server.sessions.openHost(for: child)?.openPrompts.first != nil })
  let prompt = try #require(await machine.server.sessions.openHost(for: child)?.openPrompts.first)
  // A harness may ask one for each tool call: none wakes the parent.
  try await settle()
  #expect(crew.heard(lead.id).isEmpty)
  #expect(try await machine.reports(lead.id).isEmpty)
  let refused = try await machine.call("answer_session", as: lead.id, [
    "sessionID": .string(child), "promptID": .string(prompt.id), "option": .string("once")])
  #expect(refused.isError && text(refused).contains("only the person gives"), "\(text(refused))")
  // The parent sees it waits on the person, and a wait returns with it.
  let read = try await machine.call("read_session", as: lead.id, ["sessionID": .string(lead.id)])
  #expect(read.structuredContent?["subagents"]?.array?.first?["status"] == .string("needs approval"), "\(text(read))")
  let waited = try await machine.call("wait_session", as: lead.id, ["sessionIDs": .array([.string(child)]), "timeout": .integer(5)])
  #expect(waited.structuredContent?["timedOut"] == nil, "\(text(waited))")
  #expect(waited.structuredContent?["subagents"]?.array?.first?["question"]?.string?.contains("waits for the person to approve") == true,
          "\(text(waited))")
  try await settle()
  #expect(try await machine.reports(lead.id).isEmpty)

  // Once the person approves, the turn's result wakes the parent, as any does.
  _ = try await machine.client.call(AnswerPrompt(sessionID: child, promptID: prompt.id, answer: .option("once")))
  #expect(try await eventually { crew.heard(lead.id).count == 1 })
  #expect(try await machine.reports(lead.id).first?.subagents?.map(\.outcome) == [.finished])
}

@Test(.timeLimit(.minutes(1)))
func aParentWhoseOwnModeAsksForNothingAllowsItsSubagentsApprovalOnceOnly() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead", permission: "full")
  let child = try await machine.start(crew, from: lead.id, title: "Needs approval", message: "Approve me: delete it?",
                                      more: ["permission": .string("ask")])
  #expect(try await eventually { crew.heard(lead.id).count == 1 })
  let asked = crew.heard(lead.id)[0]
  #expect(asked.contains("approval (promptID approval-1)") && asked.contains("option once"), "\(asked)")
  try await settle()
  #expect(crew.heard(lead.id).count == 1)
  let broader = try await machine.call("answer_session", as: lead.id, [
    "sessionID": .string(child), "promptID": .string("approval-1"), "option": .string("always")])
  #expect(broader.isError && text(broader).contains("only once"), "\(text(broader))")
  let allowed = try await machine.call("answer_session", as: lead.id, [
    "sessionID": .string(child), "promptID": .string("approval-1"), "option": .string("once")])
  #expect(!allowed.isError, "\(text(allowed))")
  #expect(try await eventually { crew.heard(lead.id).count == 2 })
  #expect(crew.heard(lead.id)[1].contains("Answered"), "\(crew.heard(lead.id)[1])")
}

@Test(.timeLimit(.minutes(1)))
func aChannelHearsEachQuestionOfASessionItStartedOnceAndAnswersIt() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let prefix = "channel:\(UUID().uuidString):b1"
  let threadID = "\(prefix):7", mainID = "\(prefix):1"
  try await machine.server.library.saveChannelMirror(ChannelMirror(
    channel: ChannelMirror.Channel(id: "b1", name: "Scout", trashed: false, createdAt: Date()),
    chats: [ChannelMirror.Chat(sessionID: mainID, channelID: "b1", conversationID: 1, kind: .main, parentConversationID: nil, title: "Scout",
                           pinned: false, createdAt: Date()),
            ChannelMirror.Chat(sessionID: threadID, channelID: "b1", conversationID: 7, kind: .thread, parentConversationID: 1,
                           title: "Colours", pinned: false, createdAt: Date())],
    items: [], checkpoint: "channel:b1", upTo: 0))
  let tools = try await machine.tools
  // Taken once by delivery id, as the channels runtime takes them.
  let sent = Mutex<[JSONValue]>([])
  await tools.subagents.setChannelDelivery { request in
    sent.withLock { sent in
      if !sent.contains(where: { $0["deliveryId"] == request["deliveryId"] }) { sent.append(request) }
    }
    return .object([:])
  }
  let channel = ToolCaller(machineID: machine.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 7, threadTitle: "Colours"))
  func call(_ name: String, _ arguments: [String: JSONValue]) async -> ToolResult {
    await tools.call(name, arguments: .object(arguments), caller: channel)
  }
  let started = await call("start_session", ["runtime": .string("crewA"), "title": .string("Asker"),
                                             "message": .string("Ask me: which colour?")])
  let child = try #require(started.structuredContent?["sessionID"]?.string, "\(text(started))")
  // A managed session of the thread it was started from, never its subagent.
  let managed = try #require(try await machine.server.library.session(child))
  #expect(managed.parentID == threadID && managed.independent == true && managed.subagentParentID == nil)

  // Its question reaches the channel in its thread once, saved there.
  #expect(try await eventually { sent.withLock { $0.count } == 1 })
  let asked = try #require(sent.withLock { $0.first })
  #expect(asked["conversationId"] == .integer(7) && asked["from"]?["sessionId"]?.string == child, "\(asked)")
  #expect(asked["text"]?.string?.contains("promptID question-1") == true
          && asked["text"]?.string?.contains("Answer it yourself") == true, "\(asked)")
  #expect(try await machine.reports(threadID).first?.subagents?.first?.outcome == .question)
  try await settle()
  #expect(sent.withLock { $0.count } == 1)

  // Its answer unblocks the session, whose finished turn then reports.
  let answered = await call("answer_session", ["sessionID": .string(child), "promptID": .string("question-1"),
                                               "option": .string("red")])
  #expect(!answered.isError, "\(text(answered))")
  #expect(try await eventually { try await machine.notices(child, .answeredByParent).first?.text == "Answered by “Scout”." })
  #expect(try await eventually { sent.withLock { $0.count } == 2 })
  #expect(sent.withLock { $0[1]["text"]?.string?.contains("Answered") } == true)

  // The same channel in another chat cannot answer. The person still can.
  _ = await call("send_to_session", ["sessionID": .string(child), "text": .string("Ask me: which shape?")])
  #expect(try await eventually { sent.withLock { $0.count } == 3 })
  let denied = await tools.call("answer_session", arguments: .object([
    "sessionID": .string(child), "promptID": .string("question-2"), "option": .string("red")]),
    caller: ToolCaller(machineID: machine.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 1)))
  #expect(denied.isError)
  _ = try await machine.client.call(AnswerPrompt(sessionID: child, promptID: "question-2", answer: .option("blue")))
  let late = await call("answer_session", ["sessionID": .string(child), "promptID": .string("question-2"), "option": .string("red")])
  #expect(late.isError && text(late).contains("no longer waits"), "\(text(late))")

  // An approval it may allow once, and nothing broader.
  #expect(try await eventually { sent.withLock { $0.count } == 4 })
  _ = await call("send_to_session", ["sessionID": .string(child), "text": .string("Approve me: delete it?")])
  #expect(try await eventually { sent.withLock { $0.count } == 5 })
  #expect(sent.withLock { $0[4]["text"]?.string?.contains("allow it once") } == true, "\(sent.withLock { $0[4] })")
  let broader = await call("answer_session", ["sessionID": .string(child), "promptID": .string("approval-3"), "option": .string("always")])
  #expect(broader.isError && text(broader).contains("only once"), "\(text(broader))")
  let allowed = await call("answer_session", ["sessionID": .string(child), "promptID": .string("approval-3"), "option": .string("once")])
  #expect(!allowed.isError, "\(text(allowed))")
  #expect(try await eventually { sent.withLock { $0.count } == 6 })
  // Deleting the thread detaches it, and it stays.
  try await machine.server.library.deleteSession(threadID)
  let detached = try #require(try await machine.server.library.session(child))
  #expect(detached.parentID == nil && !detached.archived)
}

@Test(.timeLimit(.minutes(1)))
func aChannelAlwaysStartsAManagedSessionAndAChatInItsProjectASubagent() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let library = machine.server.library
  let site = try await machine.client.call(CreateFolder(name: "Site"))
  let prefix = "channel:\(UUID().uuidString):b1"
  let threadID = "\(prefix):7", mainID = "\(prefix):1"
  try await library.saveChannelMirror(ChannelMirror(
    channel: ChannelMirror.Channel(id: "b1", name: "Scout", trashed: false, createdAt: Date()),
    chats: [ChannelMirror.Chat(sessionID: mainID, channelID: "b1", conversationID: 1, kind: .main, parentConversationID: nil, title: "Scout",
                           pinned: false, createdAt: Date()),
            ChannelMirror.Chat(sessionID: threadID, channelID: "b1", conversationID: 7, kind: .thread, parentConversationID: 1,
                           title: "Site", pinned: false, createdAt: Date())],
    items: [], checkpoint: "channel:b1", upTo: 0))
  let tools = try await machine.tools
  let sent = Mutex<[JSONValue]>([])
  await tools.subagents.setChannelDelivery { request in
    sent.withLock { sent in
      if !sent.contains(where: { $0["deliveryId"] == request["deliveryId"] }) { sent.append(request) }
    }
    return .object([:])
  }
  let channel = ToolCaller(machineID: machine.server.machineID, channelID: "b1", channelConversation: ChannelConversation(id: 7, threadTitle: "Site"))
  func start(_ more: [String: JSONValue]) async -> ToolResult {
    await tools.call("start_session", arguments: .object([
      "runtime": .string("crewA"), "title": .string("Build"), "message": .string("hold:build reply:Built"),
      "projectID": .string(site.projectID)].merging(more) { _, given in given }), caller: channel)
  }

  // In a project, even asked for a subagent, it is a managed session of the thread it was started from.
  let started = await start(["independent": .bool(false)])
  let id = try #require(started.structuredContent?["sessionID"]?.string, "\(text(started))")
  #expect(started.structuredContent?["independent"] == .bool(true), "\(text(started))")
  #expect(started.structuredContent?["next"]?.string?.contains("comes to this chat") == true, "\(text(started))")
  let session = try #require(try await library.session(id))
  #expect(session.parentID == threadID && session.independent == true && session.subagentParentID == nil)
  #expect(session.folderID == site.id && session.wakesParent)
  #expect(try await library.subagents(of: threadID).isEmpty)
  // The same start again, asked for either way, is the one it started.
  for asked in [nil, JSONValue.bool(false), .bool(true)] {
    let again = await start(asked.map { ["independent": $0] } ?? [:])
    #expect(again.structuredContent?["sessionID"]?.string == id && again.structuredContent?["alreadyStarted"] == .bool(true),
            "\(text(again))")
    #expect(again.structuredContent?["independent"] == .bool(true))
  }

  // A chat in the same project still starts a subagent, and so does the managed session.
  let lead = try await machine.client.call(CreateSession(runtime: crew.kind, title: "Lead", folderID: site.id))
  let sub = try await machine.start(crew, from: lead.id, title: "Sub", message: "reply:Done", more: ["independent": .bool(false)])
  let subagent = try #require(try await library.session(sub))
  #expect(subagent.subagentParentID == lead.id && subagent.independent != true && subagent.folderID == site.id)
  let own = try await machine.start(crew, from: id, title: "Helper", message: "hold:help", more: ["wake": .bool(false)])
  #expect(try await library.session(own)?.subagentParentID == id)

  // The Stop cascade from the thread passes it by; its result still reaches the thread.
  #expect(try await eventually { machine.isRunning(id) && machine.isRunning(own) })
  _ = await tools.subagents.cascade(from: threadID)
  try await settle()
  #expect(machine.isRunning(id) && machine.isRunning(own))
  await crew.release("help")
  #expect(try await eventually { try await library.finishedTurn(of: own) != nil })
  await crew.release("build")
  #expect(try await eventually { sent.withLock { $0.contains { $0["text"]?.string?.contains("Built") == true } } })
  let report = try #require(sent.withLock { $0.first { $0["text"]?.string?.contains("Built") == true } })
  #expect(report["conversationId"] == .integer(7) && report["from"]?["sessionId"]?.string == id, "\(report)")

  // Stop on it is its starter's to give.
  let stopped = await tools.call("stop_session", arguments: .object(["sessionID": .string(id)]), caller: channel)
  #expect(!stopped.isError, "\(text(stopped))")
}

// MARK: Instructions

@Test
func chatSessionsAloneAreTaughtSubagents() {
  #expect(WovenInstructions.text.contains("Within a project always start subagents"))
  // A channel starts managed sessions only, and keeps its own subagents to hand off its own work.
  #expect(!WovenInstructions.forChannels.contains("start subagents") && !WovenInstructions.forChannels.contains("start a subagent"))
  #expect(WovenInstructions.forChannels.contains("managed session") && WovenInstructions.forChannels.contains("`run_subagent`"))
  // What chats alone are taught (subagents, the simulator, pull requests) stays short.
  #expect(WovenInstructions.text.utf8.count - WovenInstructions.forChannels.utf8.count < 1_500)
}

@Test(.timeLimit(.minutes(1)))
func independentSessionsStopOnlyOnDirectRequest() async throws {
  let crew = Crew("crewA")
  let machine = try await Node.start([crew])
  defer { machine.server.stopLater() }
  let lead = try await machine.chat(crew, "Lead")
  let other = try await machine.chat(crew, "Other")
  func launch(_ options: [String: JSONValue]) async throws -> String {
    try await machine.start(crew, from: lead.id, title: "Work", message: "hold:work", more: options)
  }
  let child = try await launch([:])
  let separate = try await launch(["independent": .bool(true)])
  let again = try await launch(["independent": .bool(true)])
  let quiet = try await launch(["independent": .bool(true), "wake": .bool(false)])
  #expect(separate != child && again == separate && quiet != separate)
  let tree = try await machine.server.library.subagents(of: lead.id)
  #expect(tree.map(\.session.id) == [child])
  let sent = try await machine.call("send_to_session", as: other.id, ["sessionID": .string(separate), "text": .string("Hello")])
  #expect(!sent.isError)
  for tool in ["stop_session", "configure_session"] {
    var args: [String: JSONValue] = ["sessionID": .string(separate)]
    if tool == "configure_session" { args["permission"] = .string("ask") }
    let denied = try await machine.call(tool, as: other.id, args)
    #expect(denied.isError && text(denied).contains("only a session you started"))
  }
  _ = try await machine.client.call(InterruptTurn(sessionID: lead.id))
  #expect(try await eventually { !machine.isRunning(child) })
  #expect(machine.isRunning(separate) && machine.isRunning(quiet))
  let stopped = try await machine.call("stop_session", as: lead.id, ["sessionID": .string(separate)])
  #expect(stopped.structuredContent?["stopped"] == .bool(true))
}

@Test(.timeLimit(.minutes(1)))
func wakeControlsResultsOnly() async throws {
  for (independent, cue, prompt, field, answer) in [
    (false, "Ask me:", "question-1", "option", JSONValue.string("blue")),
    (true, "Ask me:", "question-1", "option", .string("blue")),
    (true, "Form:", "form-1", "values", .object(["colour": .string("blue")])),
    (true, "Approve me:", "approval-1", "option", .string("once")),
  ] {
    let crew = Crew("crewA")
    let machine = try await Node.start([crew])
    defer { machine.server.stopLater() }
    let lead = try await machine.chat(crew, "Lead")
    let child = try await machine.start(crew, from: lead.id, title: "Ask", message: cue + " colour?",
                                        more: ["wake": .bool(false), "independent": .bool(independent)])
    #expect(try await eventually { crew.heard(lead.id).first?.contains("promptID " + prompt) == true })
    let answered = try await machine.call("answer_session", as: lead.id, [
      "sessionID": .string(child), "promptID": .string(prompt), field: answer])
    #expect(!answered.isError)
    #expect(try await eventually { try await machine.server.library.finishedTurn(of: child) != nil })
    #expect(try await machine.server.library.subagents(of: lead.id, waking: true, includingIndependent: true).isEmpty)
    #expect(try await machine.reports(lead.id).count == 1)
  }
}

@Test
func trashRestoresOnlyItsOwnTreeAndDeletionStopsAtIndependentLinks() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let library = try await Library.open(folder: folder, machineName: "Mac")
  func make(_ name: String, _ parent: Session? = nil, independent: Bool = false) async throws -> Session {
    try await library.createSession(runtime: .codex, title: name, parentID: parent?.id, independent: independent, wakesParent: true)
  }
  let lead = try await make("Lead")
  let child = try await make("Child", lead)
  let grandchild = try await make("Grandchild", child)
  let prior = try await make("Already in Trash", child)
  let other = try await make("Other", child, independent: true)
  let kept = try await make("Kept", other)
  _ = try await library.updateSession(prior.id, archived: true)
  _ = try await library.updateSession(lead.id, archived: true)
  #expect(try await library.session(grandchild.id)?.archived == true)
  let detached = try #require(try await library.session(other.id))
  #expect(!detached.archived && !detached.wakesParent && detached.parentID == nil)
  _ = try await library.updateSession(lead.id, archived: false)
  #expect(try await library.session(grandchild.id)?.archived == false)
  #expect(try await library.session(prior.id)?.archived == true)
  #expect(try await library.session(other.id)?.parentID == nil)
  let separate = try await make("Separate", grandchild, independent: true)
  try await library.deleteSession(lead.id)
  for removed in [lead, child, grandchild, prior] { #expect(try await library.session(removed.id) == nil) }
  #expect(try await library.session(separate.id)?.archived == false)
  #expect(try await library.session(separate.id)?.parentID == nil)
  #expect(try await library.session(kept.id)?.subagentParentID == other.id)
}

@Test
func offlineStartsAndTreeDeletionConvergeInEitherOrder() async throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let a = try await Library.open(folder: base.appendingPathComponent("a"), machineName: "A")
  let b = try await Library.open(folder: base.appendingPathComponent("b"), machineName: "B")
  let parent = try await a.createSession(runtime: .codex, title: "Parent")
  let initial = try await a.pull(after: 0)
  try await b.apply(initial, from: a.machineID)
  let child = try await b.createSession(runtime: .codex, title: "Child", parentID: parent.id)
  let kept = try await b.createSession(runtime: .codex, title: "Independent", parentID: child.id, independent: true)
  let starts = try await b.pull(after: 0)
  try await a.deleteSession(parent.id)
  let deletion = try await a.pull(after: initial.next)
  try await a.apply(starts, from: b.machineID)
  try await b.apply(deletion, from: a.machineID)
  for library in [a, b] {
    #expect(try await library.session(child.id) == nil)
    let survivor = try #require(try await library.session(kept.id))
    #expect(survivor.parentID == nil && !survivor.archived)
  }
}

@Test(.timeLimit(.minutes(1)))
func privateCardsKeepSecretsOutOfAnswersAndBindReferencesToTheirSession() async throws {
  let runtime = Crew("crewA")
  let node = try await Node.start([runtime])
  defer { node.server.stopLater() }
  let chat = try await node.chat(runtime, "Private")
  let other = try await node.chat(runtime, "Other")
  let server = GatewayServer(name: "example", transport: .http(url: "https://example.org",
                                                             headers: [GatewayValue(name: "Authorization", isSecret: true)]))
  _ = try await node.client.call(SaveGatewayServer(server: server))
  _ = try await node.client.call(SendTurn(sessionID: chat.id, text: "hold:private"))
  let host = try await node.server.sessions.host(for: chat.id)
  let request = Task {
    try await node.call("request_secret", as: chat.id, ["label": .string("Token"), "reason": .string("Test"),
      "gatewayServer": .string("example"), "gatewayField": .string("Authorization"), "bearer": .bool(true)])
  }
  #expect(try await eventually { await !host.openPrompts.isEmpty })
  let prompt = try #require(await host.openPrompts.first)
  #expect(prompt.secret?.disclosure.contains("example.org") == true)
  await #expect(throws: (any Error).self) { try await host.answer(promptID: prompt.id, with: .text("invalid")) }
  let value = "  exact-credential-Ω  "
  let submit = SubmitSecret(sessionID: chat.id, promptID: prompt.id, values: ["value": value])
  await #expect(throws: (any Error).self) { try await host.submitSecret(submit, local: false) }
  _ = try await node.client.call(submit)
  await #expect(throws: (any Error).self) { try await node.client.call(submit) }
  let result = try await request.value
  #expect(!text(result).contains(value))
  let ref = try #require(result.structuredContent?["secretRef"])
  let args = ["secretRef": ref]
  #expect(try await node.call("use_secret", as: other.id, args).isError)
  let applied = try await node.call("use_secret", as: chat.id, args)
  #expect(!applied.isError)
  #expect(!text(applied).contains(value))
  #expect(try await node.call("use_secret", as: chat.id, args).isError)
  let store = GatewayStore(library: node.server.library, secrets: node.server.secretsForTests)
  #expect(await store.saved(server.name, for: server.transport).values["Authorization"] == "Bearer " + value)
  let items = try await node.items(chat.id)
  #expect(!String(decoding: try JSONEncoder().encode(items), as: UTF8.self).contains(value))
  await runtime.release("private")
}

@Test(.timeLimit(.minutes(1)))
func privateCardFileDeliveryIsExplicitAndOwnerOnly() async throws {
  let runtime = Crew("crewA")
  let node = try await Node.start([runtime])
  defer { node.server.stopLater() }
  let chat = try await node.chat(runtime, "Files")
  _ = try await node.client.call(SendTurn(sessionID: chat.id, text: "hold:files"))
  let host = try await node.server.sessions.host(for: chat.id)
  let base: [String: JSONValue] = ["label": .string("Password"), "reason": .string("Test")]
  #expect(try await node.call("request_secret", as: chat.id, base).isError)
  let request = Task {
    try await node.call("request_secret", as: chat.id, base.merging(["delivery": .string("file")]) { _, new in new })
  }
  #expect(try await eventually { await !host.openPrompts.isEmpty })
  let prompt = try #require(await host.openPrompts.first)
  #expect(prompt.secret?.disclosure.contains("24 hours") == true)
  let value = " spaces intact "
  _ = try await node.client.call(SubmitSecret(sessionID: chat.id, promptID: prompt.id, values: ["value": value]))
  let result = try await request.value
  #expect(!text(result).contains(value))
  let path = try #require(result.structuredContent?["file"]?.string)
  defer { try? FileManager.default.removeItem(atPath: path) }
  #expect(try String(contentsOfFile: path, encoding: .utf8) == value)
  #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
  #expect(try FileManager.default.attributesOfItem(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path)[.posixPermissions] as? Int == 0o700)
  await runtime.release("files")
}

@Test(.timeLimit(.minutes(1)))
func privateCardsCloseOnDeclineTimeoutAndStop() async throws {
  let runtime = Crew("crewA")
  let node = try await Node.start([runtime])
  defer { node.server.stopLater() }
  let chat = try await node.chat(runtime, "Cancel")
  _ = try await node.client.call(SendTurn(sessionID: chat.id, text: "hold:private"))
  let host = try await node.server.sessions.host(for: chat.id)
  let base: [String: JSONValue] = ["label": .string("Password"), "reason": .string("Test"), "delivery": .string("file")]
  let timed = try await node.call("request_secret", as: chat.id, base.merging(["timeoutMs": .integer(1000)]) { _, v in v })
  #expect(timed.structuredContent?["status"] == .string("timed_out"))
  #expect(await host.openPrompts.isEmpty)
  let args = base.merging(["clientRequestId": .string("one")]) { _, v in v }
  let first = Task { try await node.call("request_secret", as: chat.id, args) }
  #expect(try await eventually { await !host.openPrompts.isEmpty })
  let prompt = try #require(await host.openPrompts.first)
  _ = try await node.client.call(AnswerPrompt(sessionID: chat.id, promptID: prompt.id, answer: .declined))
  let declined = try await first.value
  #expect(declined.structuredContent?["status"] == .string("declined"))
  #expect(try await node.call("request_secret", as: chat.id, args) == declined)
  let second = Task { try await node.call("request_secret", as: chat.id, base) }
  #expect(try await eventually { await !host.openPrompts.isEmpty })
  _ = try await node.client.call(InterruptTurn(sessionID: chat.id))
  #expect(try await second.value.structuredContent?["status"] == .string("cancelled"))
  #expect(await host.openPrompts.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func privateCardRetriesRejoinOnlyTheSameDestination() async throws {
  let runtime = Crew("crewA")
  let node = try await Node.start([runtime])
  defer { node.server.stopLater() }
  let chat = try await node.chat(runtime, "Retry")
  _ = try await node.client.call(SendTurn(sessionID: chat.id, text: "hold:retry"))
  let host = try await node.server.sessions.host(for: chat.id)
  let card = SecretCard(label: "Private label", localOnly: false, machine: "Studio", reason: "Test", url: nil,
                        fields: [.init(name: "value", label: "Password")], disclosure: "One use")
  let target = SecretDestination.certificate("/example.p12", Data([1]))
  let pending = try await host.requestSecret(card: card, destination: target, timeout: 30000, retryKey: nil,
                                             wait: .milliseconds(20))
  #expect(pending["status"] == .string("pending"))
  let key = try #require(pending["clientRequestId"]?.string)
  let prompt = try #require(await host.openPrompts.first)
  #expect(!prompt.text.contains(card.label))
  #expect(!Subagents.question(prompt, mayApprove: true).contains(card.label))
  await #expect(throws: ToolFailure.self) {
    try await host.requestSecret(card: card, destination: SecretDestination.certificate("/example.p12", Data([2])),
                                 timeout: 30000, retryKey: key)
  }
  let again = try await host.requestSecret(card: card, destination: target, timeout: 30000, retryKey: key,
                                          wait: .milliseconds(20))
  #expect(again == pending)
  #expect(await host.openPrompts == [prompt])
  try await host.answer(promptID: prompt.id, with: .declined)
  let result = try await host.requestSecret(card: card, destination: target, timeout: 30000, retryKey: key)
  #expect(result["status"] == .string("declined"))
  await runtime.release("retry")
}

@Test(.timeLimit(.minutes(1)))
func privateCardMultipleFilesOnlyContainSubmittedFields() async throws {
  let runtime = Crew("crewA")
  let node = try await Node.start([runtime])
  defer { node.server.stopLater() }
  let chat = try await node.chat(runtime, "Fields")
  _ = try await node.client.call(SendTurn(sessionID: chat.id, text: "hold:fields"))
  let host = try await node.server.sessions.host(for: chat.id)
  let args: [String: JSONValue] = [
    "label": .string("Credentials"), "reason": .string("Test"), "delivery": .string("file"),
    "fields": .array([.object(["name": .string("password"), "label": .string("Password")]),
                      .object(["name": .string("code"), "label": .string("Code"), "optional": .bool(true)])])
  ]
  let task = Task { try await node.call("request_secret", as: chat.id, args) }
  #expect(try await eventually { await !host.openPrompts.isEmpty })
  let prompt = try #require(await host.openPrompts.first)
  await #expect(throws: (any Error).self) {
    try await host.submitSecret(SubmitSecret(sessionID: chat.id, promptID: prompt.id, values: ["code": "x"]), local: false)
  }
  try await host.submitSecret(SubmitSecret(sessionID: chat.id, promptID: prompt.id, values: ["password": "exact"]), local: false)
  let result = try await task.value
  let files = try #require(result.structuredContent?["files"]?.objectValue)
  #expect(files.count == 1)
  let path = try #require(files["password"]?.string)
  defer { try? FileManager.default.removeItem(atPath: path) }
  #expect(try String(contentsOfFile: path, encoding: .utf8) == "exact")
  await runtime.release("fields")
}
