import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private let appVersion = "test"

/// A title runtime that answers every turn with one title and keeps the
/// choices each of its sessions was opened with.
private final class TitleRuntime: Runtime {
  static let kind = RuntimeKind(rawValue: "titler")
  var kind: RuntimeKind { Self.kind }
  private let opened = Mutex<[SessionChoices]>([])
  private let gate: StandInRuntime.Gate?

  init(gate: StandInRuntime.Gate? = nil) { self.gate = gate }

  var choices: [SessionChoices] { opened.withLock { $0 } }

  func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    opened.withLock { $0.append(start.choices) }
    await gate?.wait()
    return TitleSession()
  }
}

private final class TitleSession: RuntimeSession {
  let nativeHandle = "title"
  let events: AsyncStream<RuntimeEvent>
  private let emit: AsyncStream<RuntimeEvent>.Continuation

  init() { (events, emit) = AsyncStream<RuntimeEvent>.makeStream() }

  var configuration: SessionConfiguration { SessionConfiguration() }
  func send(_ turn: Turn) async throws {
    emit.yield(.text(#"{"title":"Offsite plan."}"#))
    emit.yield(.turnFinished(failure: nil))
  }
  func steer(_ turn: Turn) async throws -> Bool { false }
  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration { configuration }
  func answer(promptID: String, with answer: PromptAnswer) async throws {}
  func interrupt() async throws {}
  func stop() async { emit.finish() }
}

private struct TitleMachine {
  let server: WovenServer
  let socket: String

  /// A machine that chats with the stand-in; `titles` names its chats when given.
  static func start(titles: TitleRuntime? = nil) async throws -> TitleMachine {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-titles-\(UUID().uuidString)")
    let socket = "/tmp/wvn-\(UUID().uuidString.prefix(8)).sock"
    var runtimes: [any Runtime] = [StandInRuntime()]
    if let titles { runtimes.append(titles) }
    var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: appVersion,
                                      machineName: "test", tailnet: StandInTailnet(), runtimes: runtimes,
                                      discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    if titles != nil { options.titleRuntime = TitleRuntime.kind }
    return TitleMachine(server: try await WovenServer.start(options), socket: socket)
  }

  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return client
  }
}

private func turn(_ client: Client, _ sessionID: String, _ text: String) async throws {
  let subscription = try await client.subscribe(SubscribeSession(sessionID: sessionID))
  _ = try await client.call(SendTurn(sessionID: sessionID, text: text))
  for try await event in subscription.events where event == .runState(.idle) { break }
  try await client.unsubscribe(subscription.id)
}

/// The session's title once `done` holds for it.
private func title(_ client: Client, _ sessionID: String, until done: (String) -> Bool) async throws -> String {
  var title = ""
  for _ in 0..<400 {
    title = try await client.call(ListSessions()).first { $0.id == sessionID }?.title ?? ""
    if done(title) { break }
    try await Task.sleep(for: .milliseconds(25))
  }
  return title
}

@Test func firstWordsNameAChat() {
  #expect(ConversationTitles.firstWords("Fix the login bug") == "Fix the login bug")
  #expect(ConversationTitles.firstWords("  Can you\nlook at the failing   build on main today please") == "Can you look at the failing…")
  #expect(ConversationTitles.firstWords(" \n ") == nil)
  let long = String(repeating: "a", count: 80)
  #expect(ConversationTitles.firstWords(long) == String(repeating: "a", count: 49) + "…")
  #expect(ConversationTitles.isUntitled(ConversationTitles.untitled))
  #expect(ConversationTitles.isUntitled(" "))
  #expect(!ConversationTitles.isUntitled("Release notes"))
}

@Test(.timeLimit(.minutes(1)))
func anUntitledChatTakesItsFirstWordsWithoutTitleGeneration() async throws {
  let machine = try await TitleMachine.start()
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  _ = try await client.call(SetSetting(key: ConversationTitles.enabledSetting, value: .bool(false)))

  let untitled = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: ConversationTitles.untitled))
  try await turn(client, untitled.id, "Plan the quarterly offsite agenda with the whole team")
  #expect(try await title(client, untitled.id) { !ConversationTitles.isUntitled($0) } == "Plan the quarterly offsite agenda with…")

  // A chat started with a title of its own keeps it.
  let named = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Release notes"))
  try await turn(client, named.id, "Draft them")
  try await Task.sleep(for: .milliseconds(200))
  #expect(try await title(client, named.id) { _ in true } == "Release notes")
}

@Test(.timeLimit(.minutes(1)))
func titlesAreGeneratedByDefaultWithLunaAtMedium() async throws {
  let titles = TitleRuntime()
  let machine = try await TitleMachine.start(titles: titles)
  defer { machine.server.stopLater() }
  let client = try await machine.connect()

  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: ConversationTitles.untitled))
  try await turn(client, session.id, "Plan the offsite")
  #expect(try await title(client, session.id) { $0 == "Offsite plan" } == "Offsite plan")
  #expect(titles.choices == [SessionChoices(model: "gpt-6-luna", thinking: "medium")])
}

@Test(.timeLimit(.minutes(1)))
func aTitleChangeAloneTellsSubscribersWhichChatToRefresh() async throws {
  let machine = try await TitleMachine.start()
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let chat = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: ConversationTitles.untitled))
  let changes = try await client.subscribe(SubscribeLibrary())
  _ = try await client.call(UpdateSession(sessionID: chat.id, title: "Retreat"))
  var received = false
  for try await event in changes.events where event.tables.contains("session_titles") {
    #expect(event.sessions == [chat.id])
    received = true
    break
  }
  #expect(received)
  try await client.unsubscribe(changes.id)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aTitleSurvivesAnOfflineInboxChangeUnlessThePersonRenamedTheChat(rename: Bool) async throws {
  let gate = StandInRuntime.Gate()
  let machine = try await TitleMachine.start(titles: TitleRuntime(gate: gate))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let owner = machine.server.library
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-viewer-\(UUID().uuidString)")
  let viewer = try await Library.open(folder: folder, machineName: "viewer")
  let chat = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: ConversationTitles.untitled))
  try await turn(client, chat.id, "Plan the offsite")
  #expect(try await title(client, chat.id) { $0 == "Plan the offsite" } == "Plan the offsite")
  try await viewer.apply(owner.pull(after: 0), from: owner.machineID)
  #expect(try await viewer.session(chat.id)?.title == "Plan the offsite")
  #expect(try await viewer.session(chat.id)?.unread == true)

  // The owner has no way to see the other machine's rename before generation finishes.
  if rename { _ = try await viewer.updateSession(chat.id, title: "Retreat") }
  await gate.open()
  #expect(try await title(client, chat.id) { $0 == "Offsite plan" } == "Offsite plan")
  if !rename { _ = try await viewer.updateSession(chat.id, pinned: true, read: true) }

  try await owner.apply(viewer.pull(after: 0), from: viewer.machineID)
  try await viewer.apply(owner.pull(after: viewer.cursor(for: owner.machineID)), from: owner.machineID)
  for library in [owner, viewer] {
    let saved = try #require(try await library.session(chat.id))
    #expect(saved.title == (rename ? "Retreat" : "Offsite plan"))
    if !rename { #expect(!saved.unread && saved.pinned) }
  }
  await viewer.close()
}

@Test(.timeLimit(.minutes(1)))
func aRenameBeforeTheFirstMessageStaysWhenGenerationFinishes() async throws {
  let machine = try await TitleMachine.start(titles: TitleRuntime())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let chat = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: ConversationTitles.untitled))
  _ = try await client.call(UpdateSession(sessionID: chat.id, title: "Retreat"))
  let changes = try await client.subscribe(SubscribeLibrary())
  try await turn(client, chat.id, "Plan the offsite")
  // The title runtime has finished when its own row has been saved.
  for try await event in changes.events where event.tables.contains("session_titles") { break }
  try await client.unsubscribe(changes.id)
  let titles = try await machine.server.library.rows("session_titles", where: "session_id", is: .text(chat.id))
  #expect(titles.contains { $0.values["title"] == .text("Offsite plan") })
  #expect(try await client.call(ListSessions(ids: [chat.id])).first?.title == "Retreat")
}
