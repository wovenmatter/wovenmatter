import Foundation
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private let appVersion = "test"

/// A server with the stand-in runtime and a scheduler clock `offset` ahead.
private struct TestServer {
  let server: WovenServer
  let folder: URL
  let socket: String

  static func start(folder: URL? = nil, store: StandInRuntime.NativeStore, offset: TimeInterval = 0,
                    tailnet: StandInTailnet = StandInTailnet(), listen: Bool = false) async throws -> TestServer {
    let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil, appVersion: appVersion,
      machineName: "test", tailnet: tailnet, runtimes: [StandInRuntime(store: store)], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    options.schedulerClock = { Date().addingTimeInterval(offset) }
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

private func waitFor(_ condition: () async throws -> Bool) async throws {
  for _ in 0..<400 {
    if try await condition() { return }
    try await Task.sleep(for: .milliseconds(25))
  }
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

@Test(.timeLimit(.minutes(1)))
func aTaskRunsOnAnotherDeviceOfItsProjectWhileThePreferredOneIsOffAndOnlyThere() async throws {
  let store = StandInRuntime.NativeStore()
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(store: store, tailnet: tailnetA, listen: true)
  let b = try await TestServer.start(store: store, tailnet: tailnetB, listen: true)
  defer { b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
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

  // A, the preferred device, goes away; B runs the task in its folder of the project.
  await a.server.stop()
  try await waitFor { try await onB.call(ListMachines()).first { $0.machine.id == a.server.machineID }?.online == false }
  var draft = task(on: a.server.machineID, startsAt: Date().addingTimeInterval(1))
  draft.projectID = work.projectID
  _ = try await onB.call(SaveSchedule(draft: draft))
  try await waitFor { try await runs(onB).count == 1 }
  let ran = try await onB.call(ListSessions()).filter { $0.machineID == b.server.machineID }
  #expect(ran.map(\.folderID) == [onBFolder.id])

  // Back, A learns of B's run and does not run it again.
  let tailnetA2 = StandInTailnet()
  tailnetA2.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  let again = try await TestServer.start(folder: a.folder, store: store, tailnet: tailnetA2, listen: true)
  defer { again.server.stopLater() }
  await again.server.discoverMachines()
  let onA2 = try await again.connect()
  try await waitFor { try await onA2.call(ListSchedules()).first?.state?.lastFiredAt != nil }
  try await Task.sleep(for: .seconds(2))
  #expect(try await runs(onA2).count == 1)
  #expect(try await onA2.call(ListSessions()).allSatisfy { $0.machineID == b.server.machineID })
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
