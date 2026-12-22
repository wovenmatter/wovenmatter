import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private let appVersion = "test"
private let checkInterval: Duration = .milliseconds(300)

/// A server with the stand-in runtime and a scheduler clock `offset` ahead.
private struct TestServer {
  let server: WovenServer
  let folder: URL
  let socket: String

  static func start(folder: URL? = nil, store: StandInRuntime.NativeStore, offset: TimeInterval = 0,
                    tailnet: any Tailnet = StandInTailnet(), listen: Bool = false,
                    shape: String = Schema.shape, clock: (@Sendable () -> Date)? = nil) async throws -> TestServer {
    let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil, appVersion: appVersion,
      machineName: "test", tailnet: tailnet, runtimes: [StandInRuntime(store: store)], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    options.schedulerClock = clock ?? { Date().addingTimeInterval(offset) }
    options.schedulerCheckInterval = checkInterval
    options.libraryShape = shape
    return TestServer(server: try await WovenServer.start(options), folder: folder, socket: socket)
  }

  func connect(role: Hello.Role = .ui) async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: role, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return client
  }
}

private func task(on machineID: String, startsAt: Date, recurrence: Recurrence? = nil) -> ScheduleDraft {
  ScheduleDraft(machineID: machineID, kind: .task, title: "Morning report", prompt: "Write the report.",
                runtime: StandInRuntime.kind, startsAt: startsAt, timeZone: "UTC", recurrence: recurrence)
}

/// The prompts the task has sent, in every session.
private func runs(_ client: Client) async throws -> [SessionItem] {
  var found: [SessionItem] = []
  for session in try await client.call(ListSessions()) {
    found += try await client.call(SessionItems(sessionID: session.id)).filter { $0.author?.source == .scheduledTask }
  }
  return found
}

private func waitFor(line: Int = #line, _ condition: () async throws -> Bool) async throws {
  for _ in 0..<400 {
    if try await condition() { return }
    try await Task.sleep(for: .milliseconds(25))
  }
  throw ProtocolError(.failed, "Timed out waiting for the scheduler at line \(line).")
}

@Test(.timeLimit(.minutes(1)))
func anEntryFiresOnceAcrossARestart() async throws {
  let store = StandInRuntime.NativeStore()
  let first = try await TestServer.start(store: store)
  let client = try await first.connect()
  let entry = try await client.call(SaveSchedule(draft: task(on: first.server.machineID, startsAt: Date().addingTimeInterval(1))))
  try await waitFor { try await runs(client).count == 1 }
  #expect(try await runs(client).count == 1)
  await first.server.stop()

  let second = try await TestServer.start(folder: first.folder, store: store)
  defer { second.server.stopLater() }
  let again = try await second.connect()
  try await Task.sleep(for: .seconds(2))
  #expect(try await runs(again).count == 1)
  let state = try #require(try await again.call(ListSchedules()).first { $0.id == entry.id }?.state)
  #expect(state.nextFireAt == nil)
  #expect(state.lastSessionID != nil)
}

@Test(.timeLimit(.minutes(1)))
func runsMissedWhileTheServerWasOffRunOnceLateThenCarryOn() async throws {
  let store = StandInRuntime.NativeStore()
  let first = try await TestServer.start(store: store)
  let client = try await first.connect()
  let start = Date().addingTimeInterval(30)
  let entry = try await client.call(SaveSchedule(draft: task(on: first.server.machineID, startsAt: start,
                                                             recurrence: Recurrence(unit: .minute))))
  try await waitFor { try await client.call(ListSchedules()).first?.state?.nextFireAt != nil }
  await first.server.stop()

  // Ten minutes later: ten runs were missed.
  let later: TimeInterval = 600
  let second = try await TestServer.start(folder: first.folder, store: store, offset: later)
  defer { second.server.stopLater() }
  let again = try await second.connect()
  try await waitFor { try await runs(again).count >= 1 }
  try await Task.sleep(for: .seconds(1))
  #expect(try await runs(again).count == 1)
  let state = try #require(try await again.call(ListSchedules()).first { $0.id == entry.id }?.state)
  let now = Date().addingTimeInterval(later)
  let next = try #require(state.nextFireAt)
  #expect(next > now && next <= now.addingTimeInterval(60))
  #expect(abs((state.lastFiredAt ?? .distantPast).timeIntervalSince(start)) < 0.01)
}

/// Network discovery can fail on startup or as a machine wakes.
private actor WakingTailnet: Tailnet {
  private let peers: [TailnetMachine]
  private var available: Bool
  private(set) var failures = 0

  init(port: Int, available: Bool = false) {
    peers = [TailnetMachine(name: "peer", host: "127.0.0.1", port: port)]
    self.available = available
  }

  init() {
    peers = []
    available = true
  }

  func setAvailable(_ value: Bool) { available = value }

  func machines() throws -> [TailnetMachine] {
    guard available else {
      failures += 1
      throw StandInTailnet.Disconnected()
    }
    return peers
  }

  func caller(at address: String) -> String? { address == "127.0.0.1" ? address : nil }
  func thisMachine() throws -> TailnetMachine { throw StandInTailnet.Disconnected() }
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aWakingBackupDoesNotRepeatThePreferredMachinesRun(canSync: Bool) async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-schedule-\(UUID().uuidString)")
  let a = try await Library.open(folder: root.appendingPathComponent("a"), machineName: "Desktop")
  let b = try await Library.open(folder: root.appendingPathComponent("b"), machineName: "Laptop")
  let work = try await a.createFolder(name: "Work", path: a.folder.path)
  var draft = task(on: a.machineID, startsAt: Date(), recurrence: Recurrence(unit: .day))
  draft.projectID = work.projectID
  draft.newSessionEachRun = true
  let entry = try await a.saveSchedule(id: nil, draft)
  try await b.apply(a.pull(after: 0), from: a.machineID)
  _ = try await b.createFolder(name: "Work", path: b.folder.path, projectID: work.projectID)
  try await a.apply(b.pull(after: 0), from: b.machineID)
  await a.close()
  await b.close()

  // Only the desktop was up at the scheduled time. The laptop has the task but missed the run.
  let store = StandInRuntime.NativeStore()
  let preferred = try await TestServer.start(folder: a.folder, store: store, listen: true)
  defer { preferred.server.stopLater() }
  let onA = try await preferred.connect()
  try await waitFor { try await runs(onA).count == 1 }
  let session = try #require(try await onA.call(ListSessions()).first)
  let tailnet = WakingTailnet(port: try #require(preferred.server.port))
  let clock = Mutex(draft.startsAt.addingTimeInterval(-60))
  let backup = try await TestServer.start(folder: b.folder, store: store, tailnet: tailnet,
                                          shape: canSync ? Schema.shape : "another shape", clock: { clock.withLock { $0 } })
  defer { backup.server.stopLater() }
  let onB = try await backup.connect()
  try await waitFor { try await onB.call(ListSchedules()).first?.state?.nextFireAt != nil }
  try await waitFor { await tailnet.failures >= 1 }

  // Advance the clock past the sleep threshold, then wake the loop with a change.
  let late = draft.startsAt.addingTimeInterval(240)
  clock.withLock { $0 = late }
  _ = try await backup.server.library.setSetting("wake", to: .bool(true))
  try await waitFor { await tailnet.failures >= 4 }
  #expect(try await onB.call(ListSessions()).isEmpty)
  await tailnet.setAvailable(true)
  if canSync {
    try await waitFor { try await onB.call(ListSchedules()).first?.state?.lastSessionID != nil }
    try await Task.sleep(for: checkInterval * 3)
    let state = try #require(try await onB.call(ListSchedules()).first { $0.id == entry.id }?.state)
    #expect(state.lastSessionID == session.id)
    #expect(try await onB.call(ListSessions()).map(\.machineID) == [a.machineID])
  } else {
    // Even without a synced run, seeing the desktop online rules out a takeover.
    try await waitFor { try await onB.call(ListMachines()).contains { $0.machine.id == a.machineID && $0.online } }
    try await Task.sleep(for: checkInterval * 3)
    let status = try #require(try await onB.call(ListMachines()).first { $0.machine.id == a.machineID })
    #expect(status.online && !status.syncs)
    #expect(try await onB.call(ListSessions()).isEmpty)
  }
}

@Test(.timeLimit(.minutes(1)))
func aTaskRunsOnAnotherDeviceOfItsProjectWhileThePreferredOneIsOffAndOnlyThere() async throws {
  let store = StandInRuntime.NativeStore()
  let tailnetA = StandInTailnet()
  let a = try await TestServer.start(store: store, offset: -60, tailnet: tailnetA, listen: true)
  let tailnetB = WakingTailnet(port: try #require(a.server.port), available: true)
  let clock = Mutex(Date().addingTimeInterval(-60))
  let b = try await TestServer.start(store: store, tailnet: tailnetB, listen: true, clock: { clock.withLock { $0 } })
  defer { b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  let onA = try await a.connect(), onB = try await b.connect()
  let directories = FileManager.default.temporaryDirectory.appendingPathComponent("woven-dirs-\(UUID().uuidString)")
  for name in ["a", "b"] {
    try FileManager.default.createDirectory(at: directories.appendingPathComponent(name), withIntermediateDirectories: true)
  }
  let work = try await onA.call(CreateFolder(name: "Work", path: directories.appendingPathComponent("a").path))
  try await waitFor { try await onB.call(ListProjects()).contains { $0.id == work.projectID } }
  let onBFolder = try await onB.call(CreateFolder(name: "Work", path: directories.appendingPathComponent("b").path,
                                                  projectID: work.projectID))

  var draft = task(on: a.server.machineID, startsAt: Date())
  draft.projectID = work.projectID
  _ = try await onB.call(SaveSchedule(draft: draft))
  try await waitFor { try await onA.call(ListSchedules()).first?.state?.nextFireAt != nil }

  // The backup must be able to look for the preferred device before taking over.
  await a.server.stop()
  try await waitFor { try await onB.call(ListMachines()).first { $0.machine.id == a.server.machineID }?.online == false }
  await tailnetB.setAvailable(false)
  clock.withLock { $0 = Date() }
  _ = try await b.server.library.setSetting("wake", to: .bool(true))
  try await waitFor { await tailnetB.failures >= 2 }
  #expect(try await runs(onB).isEmpty)
  await tailnetB.setAvailable(true)
  try await waitFor { try await runs(onB).count == 1 }
  let ran = try await onB.call(ListSessions()).filter { $0.machineID == b.server.machineID }
  #expect(ran.map(\.folderID) == [onBFolder.id])

  // Back, A learns of B's run and does not run it again.
  let tailnetA2 = WakingTailnet(port: try #require(b.server.port))
  let again = try await TestServer.start(folder: a.folder, store: store, tailnet: tailnetA2, listen: true)
  defer { again.server.stopLater() }
  let onA2 = try await again.connect()
  try await waitFor { await tailnetA2.failures >= 2 }
  #expect(try await onA2.call(ListSessions()).isEmpty)
  await tailnetA2.setAvailable(true)
  try await waitFor { try await onA2.call(ListSchedules()).first?.state?.lastFiredAt != nil }
  try await Task.sleep(for: .seconds(2))
  #expect(try await runs(onA2).count == 1)
  #expect(try await onA2.call(ListSessions()).allSatisfy { $0.machineID == b.server.machineID })
}

@Test(.timeLimit(.minutes(1)))
func aBusyBackupRetriesTheRunItAlreadyClaimed() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-busy-\(UUID().uuidString)")
  let a = try await Library.open(folder: root.appendingPathComponent("a"), machineName: "Desktop")
  let work = try await a.createFolder(name: "Work", path: a.folder.path)
  let clock = Mutex(Date().addingTimeInterval(-60))
  let tailnet = WakingTailnet()
  let b = try await TestServer.start(store: StandInRuntime.NativeStore(), tailnet: tailnet, clock: { clock.withLock { $0 } })
  defer { b.server.stopLater() }
  let client = try await b.connect()
  try await b.server.library.apply(a.pull(after: 0), from: a.machineID)
  await a.close()
  let folder = try await b.server.library.createFolder(name: "Work", path: b.folder.path, projectID: work.projectID)
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Report", folderID: folder.id))
  var draft = task(on: a.machineID, startsAt: Date())
  draft.projectID = work.projectID
  let entry = try await client.call(SaveSchedule(draft: draft))
  try await waitFor { try await client.call(ListSchedules()).first?.state?.nextFireAt != nil }
  try await b.server.library.recordRun(entry.id, sessionID: session.id, error: nil)
  _ = try await client.call(SendTurn(sessionID: session.id, text: "bench calls=1000 pace=50"))
  clock.withLock { $0 = Date() }
  _ = try await b.server.library.setSetting("wake", to: .bool(true))
  try await waitFor {
    let state = try await client.call(ListSchedules()).first?.state
    return state?.lastFiredAt != nil && state?.nextFireAt != nil
  }
  #expect(try await runs(client).isEmpty)
  _ = try await client.call(InterruptTurn(sessionID: session.id))
  try await waitFor { b.server.sessions.board.current.allSatisfy { $0.run != .running } }

  // A busy retry needs no fresh discovery, even if the tailnet has since gone away.
  await tailnet.setAvailable(false)
  clock.withLock { $0.addTimeInterval(Scheduler.retry + 1) }
  _ = try await b.server.library.setSetting("wake", to: .bool(false))
  try await waitFor { try await runs(client).count == 1 }
  #expect(await tailnet.failures == 0)
}

@Test(.timeLimit(.minutes(1)))
func aGoalContinuesUntilTheAgentSaysItIsMet() async throws {
  let machine = try await TestServer.start(store: StandInRuntime.NativeStore())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Builder"))
  _ = try await client.call(SetGoal(sessionID: session.id, goal: "The page builds."))

  func continuations() async throws -> Int {
    try await client.call(SessionItems(sessionID: session.id)).filter { $0.author?.source == .goal }.count
  }
  try await waitFor { try await continuations() >= 3 }
  #expect(try await continuations() >= 3)

  // The agent calls `goal_met`, as its runtime's MCP client would.
  let server = try await machine.connect(role: .server)
  let result = try await server.call(CallTool(name: "goal_met", arguments: .object(["evidence": .string("It builds.")]),
                                              caller: ToolCaller(machineID: machine.server.machineID, sessionID: session.id)))
  #expect(!result.isError)
  try await Task.sleep(for: .milliseconds(300))
  let settled = try await client.call(SessionItems(sessionID: session.id)).count
  try await Task.sleep(for: .milliseconds(500))
  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(items.count == settled)
  #expect(items.contains { if case .notice(let notice) = $0.content { notice.kind == .goalMet } else { false } })
  #expect(try await client.call(ListSessions()).first { $0.id == session.id }?.goal == nil)
}

/// A question the person dismisses pauses the goal, as Stop does: the agent
/// does not go on to ask again by itself. An answered one lets it continue.
@Test(.timeLimit(.minutes(1)))
func aDismissedQuestionPausesTheGoal() async throws {
  let machine = try await TestServer.start(store: StandInRuntime.NativeStore())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Asker"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  _ = try await client.call(SetGoal(sessionID: session.id, goal: "Ask me: my colour."))

  func nextPrompt() async throws -> Prompt {
    for try await event in subscription.events { if case .awaiting(let prompt) = event { return prompt } }
    throw ProtocolError(.failed, "No question came.")
  }
  func goalTurns() async throws -> Int {
    try await client.call(SessionItems(sessionID: session.id)).filter { $0.author?.source == .goal }.count
  }

  // Answered: the goal goes on, and its next turn asks again.
  let first = try await nextPrompt()
  _ = try await client.call(AnswerPrompt(sessionID: session.id, promptID: first.id, answer: .option("red")))
  let second = try await nextPrompt()
  #expect(second.id != first.id)
  // Another agent reading the chat sees the question and its answer.
  let server = try await machine.connect(role: .server)
  let read = try await server.call(CallTool(name: "read_session", arguments: .object(["sessionID": .string(session.id)]),
                                            caller: ToolCaller(machineID: machine.server.machineID, sessionID: "reader")))
  #expect(read.structuredContent?["text"]?.string?.contains("asked the person: Which colour? → red") == true)

  // Dismissed: no further goal turn starts.
  let before = try await goalTurns()
  _ = try await client.call(AnswerPrompt(sessionID: session.id, promptID: second.id, answer: .declined))
  try await Task.sleep(for: .milliseconds(800))
  #expect(try await goalTurns() == before)
  #expect(try await client.call(ListSessions()).first { $0.id == session.id }?.goal != nil)
  try await client.unsubscribe(subscription.id)
}

@Test(.timeLimit(.minutes(1)))
func scheduledTaskDoesNotSendItsPromptUnderRefusedSettings() async throws {
  let running = try await TestServer.start(store: StandInRuntime.NativeStore())
  defer { running.server.stopLater() }
  let client = try await running.connect()
  var draft = task(on: running.server.machineID, startsAt: Date().addingTimeInterval(1))
  draft.model = "unavailable"
  let entry = try await client.call(SaveSchedule(draft: draft))
  try await waitFor { try await client.call(ListSchedules()).first { $0.id == entry.id }?.state?.lastError != nil }
  let state = try #require(try await client.call(ListSchedules()).first { $0.id == entry.id }?.state)
  #expect(state.lastError?.contains("unavailable") == true)
  #expect(state.lastSessionID == nil)
  #expect(try await runs(client).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func aSessionATaskStartsNamesTheTask() async throws {
  let store = StandInRuntime.NativeStore()
  let test = try await TestServer.start(store: store)
  defer { test.server.stopLater() }
  let client = try await test.connect()
  let own = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Mine"))
  var draft = task(on: test.server.machineID, startsAt: Date().addingTimeInterval(1), recurrence: Recurrence(unit: .day))
  draft.newSessionEachRun = true
  let entry = try await client.call(SaveSchedule(draft: draft))
  try await waitFor { try await runs(client).count == 1 }
  let sessions = try await client.call(ListSessions(includeArchived: true))
  let started = sessions.filter { $0.scheduleID == entry.id }
  #expect(started.count == 1)
  #expect(started.first?.id == (try await client.call(ListSchedules()).first { $0.id == entry.id }?.state?.lastSessionID))
  #expect(sessions.first { $0.id == own.id }?.scheduleID == nil)
}
