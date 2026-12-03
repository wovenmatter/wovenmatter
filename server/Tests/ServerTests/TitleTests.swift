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

  var choices: [SessionChoices] { opened.withLock { $0 } }

  func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    opened.withLock { $0.append(start.choices) }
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
