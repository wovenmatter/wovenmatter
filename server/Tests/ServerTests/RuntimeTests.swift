import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerCore
@testable import WovenServerKit
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

private let appVersion = "test"

/// The scripted ACP agent, built into the same folder as this test image.
private func fakeAgent() throws -> String {
  #if os(Linux)
  let image = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
  #else
  var info = Dl_info()
  guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { throw RuntimeError.failed("Cannot find the test image.") }
  let image = String(cString: name)
  #endif
  var url = URL(fileURLWithPath: image)
  for _ in 0..<4 {
    url.deleteLastPathComponent()
    let candidate = url.appendingPathComponent("fake-acp-agent")
    if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate.path }
  }
  throw RuntimeError.failed("fake-acp-agent was not built next to \(image).")
}

/// An ACP runtime that runs the fake agent, keeping its native sessions in `store`.
/// `capabilities` replaces the client capabilities Woven sends, when given;
/// `environment` adds to the process's environment for each start.
private func fakeRuntime(store: URL, kind: RuntimeKind = .codex, capabilities: JSONValue? = nil,
                         environment: @escaping @Sendable (RuntimeStart) -> [String: String] = { _ in [:] }) throws -> ACPRuntime {
  let executable = try fakeAgent()
  return ACPRuntime(kind: kind, profile: { start in
    var profile = ACPProfile(kind: kind, executable: executable, arguments: [],
                             environment: environment(start).merging(["FAKE_ACP_STORE": store.path]) { $1 })
    if let capabilities { profile.clientCapabilities = capabilities }
    return profile
  }, statusCheck: { RuntimeStatus(runtime: kind, name: "Fake", installed: true) }, installer: { _ in })
}

private struct TestMachine {
  let server: WovenServer
  let folder: URL
  let socket: String

  static func start(folder: URL? = nil, runtime: any Runtime, tailnet: StandInTailnet = StandInTailnet(),
                    listen: Bool = false) async throws -> TestMachine {
    let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-runtime-\(UUID().uuidString)")
    let socket = "/tmp/wvr-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil,
                                      appVersion: appVersion, machineName: "test", tailnet: tailnet, runtimes: [runtime],
                                      discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    // Chats are not named here, so a fake Codex store holds only the chats' own native sessions.
    options.titleRuntime = RuntimeKind(rawValue: "none")
    return TestMachine(server: try await WovenServer.start(options), folder: folder, socket: socket)
  }

  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return client
  }
}

/// Sends a turn and collects its events until the session is idle again,
/// answering any approval with `approve` and any other prompt with `answer`.
@discardableResult
private func turn(_ client: Client, _ sessionID: String, _ text: String, approve: String? = nil,
                  answer: ((Prompt) -> PromptAnswer)? = nil) async throws -> [SessionEvent] {
  let subscription = try await client.subscribe(SubscribeSession(sessionID: sessionID))
  _ = try await client.call(SendTurn(sessionID: sessionID, text: text))
  var events: [SessionEvent] = []
  for try await event in subscription.events {
    events.append(event)
    if case .awaiting(let prompt) = event, let reply = prompt.kind == .approval ? approve.map(PromptAnswer.option) : answer?(prompt) {
      _ = try await client.call(AnswerPrompt(sessionID: sessionID, promptID: prompt.id, answer: reply))
    }
    if event == .runState(.idle) { break }
  }
  try await client.unsubscribe(subscription.id)
  return events
}

private func assistantTexts(_ items: [SessionItem]) -> [String] {
  items.compactMap { if case .assistantMessage(let text, _) = $0.content { text } else { nil } }
}

@Test(.timeLimit(.minutes(1)))
func acpProcessStaysAliveAcrossTurnsAndStreamsToolsAndApprovals() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let machine = try await TestMachine.start(runtime: try fakeRuntime(store: store))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: .codex, title: "Chat"))
  #expect(!session.directory.isEmpty && FileManager.default.fileExists(atPath: session.directory))

  let configured = try await client.call(ConfigureSession(sessionID: session.id, model: "fake-large"))
  #expect(configured.model == "fake-large")
  #expect(configured.models.map(\.id) == ["fake-large", "fake-small"])

  let first = try await turn(client, session.id, "one")
  #expect(first.contains { if case .text = $0 { true } else { false } })
  try await turn(client, session.id, "needs permission", approve: "allow")

  let items = try await client.call(SessionItems(sessionID: session.id))
  let texts = assistantTexts(items)
  #expect(texts.count == 2)
  let pids = texts.compactMap { $0.split(separator: " ").dropFirst().first }
  #expect(pids.count == 2 && pids[0] == pids[1])
  #expect(texts[1].hasSuffix("turn 2: needs permission (allow)"))
  let tools = items.compactMap { if case .toolCall(let call) = $0.content { call } else { nil } }
  #expect(tools.map(\.kind) == [.execute, .execute])
  #expect(tools.allSatisfy { $0.output == "a.txt" && !$0.failed })
  #expect(Set(items.map(\.id)).count == items.count)

  // Codex keeps its own history, which is where its usage is counted from.
  let usage = try await machine.server.library.usage(from: .distantPast, to: .distantFuture, periodSeconds: 86_400)
  #expect(usage.totals == UsageAmounts())
}

@Test(.timeLimit(.minutes(1)))
func codexAsksForAppAccessAndReturnsOnlyTheChosenScope() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: store) }
  let runtime = try fakeRuntime(store: store)
  let chat = try await runtime.open(RuntimeStart(sessionID: "chat", directory: store.path, nativeHandle: nil))
  for (text, choice, expected) in [("app permission", "accept", "accept"), ("app permission", nil, "cancelled"),
                                   ("app permission", "allow_session", "allow_session"), ("app access", "once", "accept once"),
                                   ("app access restricted", "session", "accept session session"), ("app access untagged", "once", "accept once"),
                                   ("app access", "session", "accept session session"), ("app access", "always", "accept always always"),
                                   ("app access", nil, "decline")] {
    try await chat.send(Turn(text: text))
    var reply = ""
    for await event in chat.events {
      if case .prompt(let prompt) = event {
        #expect(prompt.kind == .approval && prompt.text.contains("Preview"))
        #expect(!Subagents.tells(prompt, true))
        #expect(Subagents.question(prompt, mayApprove: true).contains("Only the person"))
        if text == "app permission" {
          #expect(prompt.text.contains("Example risk warning"))
          #expect(prompt.options.first?.name == "Allow once")
        }
        if text == "app access restricted" {
          #expect(prompt.options.map(\.id) == ["once", "session"])
          await #expect(throws: RuntimeError.self) { try await chat.answer(promptID: prompt.id, with: .option("always")) }
        }
        try await chat.answer(promptID: prompt.id, with: choice.map(PromptAnswer.option) ?? .declined)
      }
      if case .text(let part) = event { reply += part }
      if case .turnFinished = event { break }
    }
    #expect(reply.hasSuffix("(\(expected))"))
  }
  await chat.stop()
}

@Test(.timeLimit(.minutes(1)))
func acpSpeedSwitchesAreOneChoiceSavedWithTheChat() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let machine = try await TestMachine.start(runtime: try fakeRuntime(store: store))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: .codex, title: "Chat"))

  let shown = try await client.call(ConfigureSession(sessionID: session.id, model: "fake-large"))
  #expect(shown.speeds.map(\.id) == ["standard", "fast-mode", "ultrafast-mode"])
  #expect(shown.speeds.map(\.name) == ["Standard", "Fast", "Ultrafast"])
  #expect(shown.speed == "standard")
  #expect(try await client.call(ConfigureSession(sessionID: session.id, speed: "fast-mode")).speed == "fast-mode")
  #expect(try await client.call(ConfigureSession(sessionID: session.id, speed: "ultrafast-mode")).speed == "ultrafast-mode")
  #expect(try await machine.server.library.session(session.id)?.speed == "ultrafast-mode")
  // A model without this speed temporarily runs at its own.
  _ = try await client.call(ConfigureSession(sessionID: session.id, model: "fake-small"))
  #expect(try await machine.server.library.session(session.id)?.speed == "ultrafast-mode")
  #expect(try await client.call(ConfigureSession(sessionID: session.id, model: "fake-large")).speed == "ultrafast-mode")
  // A speed the model does not offer is left alone.
  #expect(try await client.call(ConfigureSession(sessionID: session.id, speed: "turbo")).speed == "ultrafast-mode")
  #expect(try await client.call(ConfigureSession(sessionID: session.id, speed: "standard")).speed == "standard")
}

/// Speeds are a subscription's: Claude Code's Fast mode, billed as extra
/// usage, is not offered, and neither are Codex's on an API key.
@Test(.timeLimit(.minutes(1)), arguments: [(RuntimeKind.claudeCode, "account"), (.codex, "api_key")])
func acpSpeedsOutsideASubscriptionAreNotOffered(kind: RuntimeKind, signIn: String) async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let runtime = try fakeRuntime(store: store, kind: kind, environment: { _ in ["FAKE_ACP_SIGN_IN": signIn] })
  let machine = try await TestMachine.start(runtime: runtime)
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  // Nor before a chat starts.
  #expect(try await client.call(GetRuntimeConfiguration(runtime: kind))?.modelSpeeds.isEmpty == true)
  let session = try await client.call(CreateSession(runtime: kind, title: "Chat"))
  let shown = try await client.call(ConfigureSession(sessionID: session.id, speed: "fast-mode"))
  #expect(shown.speeds.isEmpty && shown.speed == nil)
}

/// Each model's speeds are read once per machine, before any chat starts, so a
/// new chat offers them at once, its first turn runs at the speed picked
/// before it, and a chat reopened after a restart offers its model's speeds
/// before its runtime runs.
@Test(.timeLimit(.minutes(1)))
func speedsAreKnownBeforeAnySessionStarts() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let first = try await TestMachine.start(runtime: try fakeRuntime(store: store, environment: { _ in ["FAKE_ACP_RECORD_SETUP": "yes"] }))
  let client = try await first.connect()
  let offered = try #require(try await client.call(GetRuntimeConfiguration(runtime: .codex)))
  #expect(offered.modelSpeeds.mapValues { $0.map(\.id) }
    == ["fake-small": ["standard", "fast-mode"], "fake-large": ["standard", "fast-mode", "ultrafast-mode"]])

  let fast = try await client.call(StartSession(runtime: .codex, title: "Chat", model: "fake-large", speed: "ultrafast-mode",
                                                text: "hello"))
  // Its first turn ran at it.
  _ = try await itemsOnceTurnsEnded(1, client, fast.id)
  let handle = try #require(try await first.server.library.nativeSession(for: fast.id)?.handle)
  #expect(try String(contentsOf: store.appendingPathComponent(handle).appendingPathExtension("speed"), encoding: .utf8)
    == "ultrafast-mode")
  let setup = try Data(contentsOf: store.appendingPathComponent(handle).appendingPathExtension("setup"))
  #expect(try JSONDecoder().decode([[String: String]].self, from: setup).last == ["configId": "ultrafast-mode", "value": "on"])
  // The runtime last reports another model, whose speeds are not the chat's.
  let other = try await client.call(StartSession(runtime: .codex, title: "Other", model: "fake-small", text: "hello"))
  _ = try await itemsOnceTurnsEnded(1, client, other.id)
  await first.server.stop()

  let second = try await TestMachine.start(folder: first.folder, runtime: try fakeRuntime(store: store))
  defer { second.server.stopLater() }
  let reopened = try await (try await second.connect()).subscribe(SubscribeSession(sessionID: fast.id))
  #expect(reopened.reply.configuration.speeds.map(\.id) == ["standard", "fast-mode", "ultrafast-mode"])
  #expect(reopened.reply.configuration.speed == "ultrafast-mode")
}

/// Codex resumes a thread on its `model` setting, so the chat's model, where
/// Codex here offers it, is that setting for the process, and the thread
/// resumes on it rather than on the person's configured default. One it does
/// not offer is left to Codex.
@Test(.timeLimit(.minutes(1)))
func codexResumesOnTheChatsModel() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let runtime = try fakeRuntime(store: store, environment: codexEnvironment)
  let directory = store.path
  let opened = try await runtime.open(RuntimeStart(sessionID: "chat", directory: directory, nativeHandle: nil))
  let handle = opened.nativeHandle
  await opened.stop()

  let record = store.appendingPathComponent(handle).appendingPathExtension("resumed")
  func resume(_ model: String) async throws -> String? {
    try? FileManager.default.removeItem(at: record)
    var start = RuntimeStart(sessionID: "chat", directory: directory, nativeHandle: handle, choices: SessionChoices(model: model))
    start.offeredModels = ["fake-small", "fake-large"]
    await (try await runtime.open(start)).stop()
    return try? String(contentsOf: record, encoding: .utf8)
  }
  #expect(try await resume("fake-large") == "fake-large")
  #expect(try await resume("retired") == nil)
}

@Test func codexAndGrokLaunchWithTheEffortOfferedForThisModelHere() throws {
  let catalog = RuntimeConfigurations()
  let model = SessionOption(id: "large", name: "Large")
  var offered = SessionConfiguration(model: model.id, models: [model])
  offered.modelThinkingLevels = [model.id: [SessionOption(id: "high", name: "High")]]
  var start = RuntimeStart(sessionID: "chat", directory: "/", nativeHandle: "thread",
                           choices: SessionChoices(model: model.id, thinking: "high"))
  catalog.replace(.codex, offered)
  catalog.prepare(&start, for: .codex)
  let config = try #require(codexEnvironment(start)["CODEX_CONFIG"])
  #expect(try JSONDecoder().decode([String: JSONValue].self, from: Data(config.utf8)) == [
    "model": .string("large"), "model_reasoning_effort": .string("high"),
    "tools.experimental_request_user_input.enabled": .bool(false),
  ])
  catalog.replace(.grokBuild, offered)
  catalog.prepare(&start, for: .grokBuild)
  #expect(grokFlags(start, permission: "plan") == ["--permission-mode", "plan", "--model", "large", "--reasoning-effort", "high"])
  start.choices.thinking = "unknown"
  #expect(grokFlags(start, permission: "plan") == ["--permission-mode", "plan", "--model", "large"])
}

/// Each harness's own question tool is off, in new and resumed chats alike.
@Test(.timeLimit(.minutes(1)))
func harnessQuestionToolsAreOff() async throws {
  let start = RuntimeStart(sessionID: "chat", directory: "/", nativeHandle: nil)
  func codex(_ inherited: String?) throws -> [String: JSONValue] {
    let config = try #require(codexEnvironment(start, inherited: inherited)["CODEX_CONFIG"])
    return try JSONDecoder().decode([String: JSONValue].self, from: Data(config.utf8))
  }
  let off = "tools.experimental_request_user_input.enabled"
  #expect(try codex(nil) == [off: .bool(false)])
  // What the server was started with stays.
  #expect(try codex(#"{"model_provider":"own"}"#) == ["model_provider": .string("own"), off: .bool(false)])
  #expect(try codex(#"{"tools":{"update_plan":{"enabled":true}}}"#) == ["tools": .object([
    "update_plan": .object(["enabled": .bool(true)]), "experimental_request_user_input": .object(["enabled": .bool(false)]),
  ])])

  let question = JSONValue.string("-opencode.tool.question")
  let access = ToolKeys(socketPath: "").access(.session("chat"))
  #expect(OpenCodeHost.config(access)["plugins"] == .array([question]))
  #expect(OpenCodeHost.config(access)["mcp"]?["woven"] != nil)
  #expect(OpenCodeHost.config(nil) == .object(["plugins": .array([question])]))
  #expect(OpenCodeHost.config(nil, inherited: #"{"plugins": ["own"], /* mine */ "model": "a/b",}"#)
    == .object(["plugins": .array([.string("own"), question]), "model": .string("a/b")]))

  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let runtime = try fakeRuntime(store: store, kind: .claudeCode, environment: { _ in ["FAKE_ACP_RECORD_SETUP": "yes"] })
  var handle: String?
  for _ in ["new", "resumed"] {
    let opened = try await runtime.open(RuntimeStart(sessionID: "chat", directory: store.path, nativeHandle: handle))
    await opened.stop()
    handle = opened.nativeHandle
    let file = store.appendingPathComponent(opened.nativeHandle).appendingPathExtension("meta")
    let meta = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    #expect(meta["claudeCode"]?["options"]?["disallowedTools"] == .array([.string("AskUserQuestion")]))
    #expect(meta["claudeCode"]?["emitRawSDKMessages"]?.array?.count == 1)
    try FileManager.default.removeItem(at: file)
  }
}

@Test(.enabled(if: ChildProcess.find("grok") != nil))
func grokStartsWithoutItsQuestionTool() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-grok-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: folder) }
  let grok = try #require(standardRuntimes(dataFolder: folder).first { $0.kind == .grokBuild } as? ACPRuntime)
  let profile = try await grok.profile(RuntimeStart(sessionID: "chat", directory: folder.path, nativeHandle: nil))
  #expect(profile.environment["GROK_ASK_USER_QUESTION"] == "0")
}

/// A resumed adapter gets the choices in the load request, before any live change.
@Test(.timeLimit(.minutes(1)), arguments: [RuntimeKind.codex, .claudeCode, .piDurable])
func acpRestoresChoicesDuringSetup(kind: RuntimeKind) async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let runtime = try fakeRuntime(store: store, kind: kind, environment: { _ in ["FAKE_ACP_RECORD_SETUP": "yes"] })
  let opened = try await runtime.open(RuntimeStart(sessionID: "chat", directory: store.path, nativeHandle: nil))
  await opened.stop()
  let choices = SessionChoices(model: "fake-large", thinking: "high", permission: "ask", speed: "standard")
  let start = RuntimeStart(sessionID: "chat", directory: store.path, nativeHandle: opened.nativeHandle, choices: choices)
  await (try await runtime.open(start)).stop()
  let file = store.appendingPathComponent(opened.nativeHandle).appendingPathExtension("setup")
  let options = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: file))
  let effort = kind == .codex ? "reasoning_effort" : kind == .claudeCode ? "effort" : "thinking"
  var expected = [["configId": "model", "value": "fake-large"], ["configId": effort, "value": "high"]]
  if kind != .piDurable { expected.append(["configId": "mode", "value": "ask"]) }
  if kind == .piDurable { expected.append(["configId": "speed", "value": "standard"]) }
  if kind == .codex { expected += ["fast-mode", "ultrafast-mode"].map { ["configId": $0, "value": "off"] } }
  #expect(options == expected)
}

/// A refused mode blocks the turn and stays saved until the person
/// chooses a different mode, even if the refusal persists.
@Test(.timeLimit(.minutes(1)))
func aFailedRestoreDoesNotRunOrForgetTheChoice() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let runtime = try fakeRuntime(store: store, environment: { $0.nativeHandle == nil ? [:] : ["FAKE_ACP_REFUSE": "mode"] })
  let machine = try await TestMachine.start(runtime: runtime)
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let chat = try await client.call(CreateSession(runtime: .codex, title: "Kept"))
  try await turn(client, chat.id, "one")
  _ = try await client.call(ConfigureSession(sessionID: chat.id, permission: "auto"))
  _ = try await client.call(StopSession(sessionID: chat.id))
  await #expect(throws: ProtocolError.self) { _ = try await client.call(SendTurn(sessionID: chat.id, text: "two")) }
  #expect(try await machine.server.library.session(chat.id)?.permission == "auto")
  #expect(try await client.call(SessionItems(sessionID: chat.id)).count == 4)
  let changed = try await client.call(ConfigureSession(sessionID: chat.id, permission: "ask"))
  #expect(changed.permission == "ask")
  #expect(try await machine.server.library.session(chat.id)?.permission == "ask")
  try await turn(client, chat.id, "two")
  #expect(assistantTexts(try await client.call(SessionItems(sessionID: chat.id))).last?.hasSuffix("turn 2: two") == true)
}

/// A Pi Durable turn's reply reports what it used, which is not saved: its
/// usage is read from Pi Durable's own store.
@Test(.timeLimit(.minutes(1)))
func aPiDurableTurnSavesNoUsageOfItsOwn() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let machine = try await TestMachine.start(runtime: try fakeRuntime(store: store, kind: .piDurable))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: .piDurable, title: "Chat"))
  try await turn(client, session.id, "one")
  let usage = try await machine.server.library.usage(from: .distantPast, to: .distantFuture, periodSeconds: 86_400)
  #expect(usage.totals == UsageAmounts())
}

@Test(.timeLimit(.minutes(1)))
func aRuntimesQuestionReachesTheChatAndItsAnswerReturns() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let machine = try await TestMachine.start(runtime: try fakeRuntime(store: store))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: .codex, title: "Chat"))

  var asked: Prompt?
  let events = try await turn(client, session.id, "a question") { prompt in
    asked = prompt
    return .option("blue")
  }
  #expect(asked?.kind == .question)
  #expect(asked?.text == "Which colour?")
  #expect(asked?.options.map(\.id) == ["red", "blue"])
  #expect(events.contains(.answered(promptID: asked?.id ?? "")))
  let items = try await client.call(SessionItems(sessionID: session.id))
  #expect(assistantTexts(items).last?.hasSuffix("a question (blue)") == true)
}

/// Grok asks an MCP server's form with a request of its own, whose answer has
/// a shape of its own.
@Test(.timeLimit(.minutes(1)))
func groksFormReachesTheChatAndItsAnswerReturns() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let session = try await fakeRuntime(store: store, kind: .grokBuild)
    .open(RuntimeStart(sessionID: "chat", directory: store.path, nativeHandle: nil))
  var events = session.events.makeAsyncIterator()
  /// Runs a turn and returns what it asked, how many questions closed, and its reply.
  func turn(_ text: String, answer: PromptAnswer?) async throws -> (asked: [Prompt], closed: Int, reply: String) {
    try await session.send(Turn(text: text))
    var asked: [Prompt] = [], closed = 0, reply = ""
    while let event = await events.next() {
      switch event {
      case .prompt(let prompt):
        asked.append(prompt)
        if let answer { try await session.answer(promptID: prompt.id, with: answer) }
      case .promptResolved: closed += 1
      case .text(let text): reply += text
      case .turnFinished: return (asked, closed, reply)
      default: break
      }
    }
    return (asked, closed, reply)
  }
  let answered = try await turn("grok form", answer: .values(["colour": .string("Blue")]))
  #expect(answered.asked.map(\.text) == ["Which colour?"])
  #expect(answered.asked.first?.fields.map(\.id) == ["colour"])
  #expect(answered.reply.hasSuffix("(accept Blue)"))
  #expect(try await turn("grok form", answer: .declined).reply.hasSuffix("(decline)"))
  // One its server withdrew closes, and one the chat cannot show is declined.
  let withdrawn = try await turn("grok form withdrawn", answer: nil)
  #expect(withdrawn.asked.count == 1 && withdrawn.closed == 1 && withdrawn.reply.hasSuffix("(cancel)"))
  let link = try await turn("grok form link", answer: nil)
  #expect(link.asked.isEmpty && link.reply.hasSuffix("(decline)"))
  await session.stop()
}

/// Thinking that streams no text, which Claude Code only counts, is kept as
/// one empty thought before the reply.
@Test(.timeLimit(.minutes(1)))
func thinkingWithoutTextIsKeptAsAnEmptyThought() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let machine = try await TestMachine.start(runtime: try fakeRuntime(store: store))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: .codex, title: "Chat"))

  try await turn(client, session.id, "thinks first")
  let items = try await client.call(SessionItems(sessionID: session.id))
  let thoughts = items.compactMap { if case .toolCall(let call) = $0.content, call.kind == .thinking { call } else { nil } }
  #expect(thoughts.count == 1)
  #expect(thoughts.first?.output == "")
  let thought = items.firstIndex { if case .toolCall(let call) = $0.content { call.kind == .thinking } else { false } }
  let reply = items.firstIndex { if case .assistantMessage = $0.content { true } else { false } }
  #expect(thought != nil && reply != nil && thought! < reply!)
}

/// The session's items once `count` turns have ended.
private func itemsOnceTurnsEnded(_ count: Int, _ client: Client, _ sessionID: String) async throws -> [SessionItem] {
  while true {
    let items = try await client.call(SessionItems(sessionID: sessionID))
    if items.count(where: { if case .notice(let notice) = $0.content { notice.kind == .turnEnded } else { false } }) >= count {
      return items
    }
    try await Task.sleep(for: .milliseconds(100))
  }
}

/// Claude Code's adapter compacts a session left idle by itself. Woven takes
/// ACP's compaction updates, so the compaction is one call of its own with
/// the summary it kept, and its turn ends soon after it does, though the
/// agent reports nothing else of it. Its token counts, which come after it
/// completed, neither open it again nor keep the turn running.
@Test(.timeLimit(.minutes(1)))
func aCompactionTheAgentStartsByItselfShowsAsOneAndEndsItsTurn() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let machine = try await TestMachine.start(runtime: try fakeRuntime(store: store, kind: .claudeCode))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: .claudeCode, title: "Chat"))

  let started = ContinuousClock.now
  try await turn(client, session.id, "idle compaction")
  let items = try await itemsOnceTurnsEnded(2, client, session.id)
  #expect(ContinuousClock.now - started < ACPState.missedEnd)

  let calls = items.compactMap { if case .toolCall(let call) = $0.content { call } else { nil } }
  #expect(calls.map(\.kind) == [.execute, .compaction])
  let compaction = try #require(calls.last)
  #expect(compaction.name == "compact")
  #expect(compaction.output == "The person asked for 1 things.")
  #expect(!compaction.failed)
  let notices = items.compactMap { if case .notice(let notice) = $0.content { notice.kind } else { nil } }
  #expect(notices == [.turnEnded, .turnEnded])
}

/// An adapter that reports a compaction as its stand-in tool call sends the
/// compaction's token counts after the call completed, with no status. They
/// do not open a call of their own that never ends.
@Test(.timeLimit(.minutes(1)))
func aReportAboutACallThatEndedOpensNoCall() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let machine = try await TestMachine.start(runtime: try fakeRuntime(
    store: store, kind: .claudeCode, capabilities: .object(["elicitation": .object(["form": .object([:])])])))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: .claudeCode, title: "Chat"))

  try await turn(client, session.id, "idle compaction")
  let items = try await itemsOnceTurnsEnded(2, client, session.id)
  let calls = items.compactMap { if case .toolCall(let call) = $0.content { call } else { nil } }
  #expect(calls.map(\.name) == ["execute", "think"])
  #expect(calls.last?.title == "Compact conversation")
  #expect(calls.allSatisfy { !$0.failed })
}

@Test(.timeLimit(.minutes(1)))
func acpSessionResumesAfterRestartAndSaysWhenTheRuntimeLostIt() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let runtime = try fakeRuntime(store: store)
  let first = try await TestMachine.start(runtime: runtime)
  let client = try await first.connect()
  let kept = try await client.call(CreateSession(runtime: .codex, title: "Kept"))
  let lost = try await client.call(CreateSession(runtime: .codex, title: "Lost"))
  try await turn(client, kept.id, "one")
  try await turn(client, lost.id, "one")
  await first.server.stop()

  // The runtime loses one native session while the server is down.
  let second = try await TestMachine.start(folder: first.folder, runtime: runtime)
  defer { second.server.stopLater() }
  let handle = try await second.server.library.nativeSession(for: lost.id)!.handle
  try FileManager.default.removeItem(at: store.appendingPathComponent(handle))
  let again = try await second.connect()

  try await turn(again, kept.id, "two")
  let keptItems = try await again.call(SessionItems(sessionID: kept.id))
  // Resumed with its history, which the replay did not add to the library again.
  #expect(assistantTexts(keptItems).map { $0.split(separator: " ").dropFirst(2).joined(separator: " ") }
          == ["turn 1: one", "turn 2: two"])
  #expect(keptItems.map(\.sequence) == Array(1...8))

  let refused = await #expect(throws: ProtocolError.self) {
    _ = try await again.call(SendTurn(sessionID: lost.id, text: "two"))
  }
  #expect(refused?.code == .nativeSessionGone)
  let lostItems = try await again.call(SessionItems(sessionID: lost.id))
  guard case .notice(let notice) = lostItems.last?.content else {
    Issue.record("The last item is not a notice")
    return
  }
  #expect(notice.kind == .nativeSessionGone)
  // No fresh native session was started in its place.
  #expect(!FileManager.default.fileExists(atPath: store.appendingPathComponent(handle).path))
  #expect(try FileManager.default.contentsOfDirectory(atPath: store.path).count == 1)
}

@Test(.timeLimit(.minutes(1)))
func serverStoppedMidTurnLeavesOneNotice() async throws {
  let store = StandInRuntime.NativeStore()
  let first = try await TestMachine.start(runtime: StandInRuntime(store: store, gate: StandInRuntime.Gate()))
  let client = try await first.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Chat"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  _ = try await client.call(SendTurn(sessionID: session.id, text: "held"))
  for try await event in subscription.events { if case .text = event { break } }
  await first.server.stop()

  let second = try await TestMachine.start(folder: first.folder, runtime: StandInRuntime(store: store))
  defer { second.server.stopLater() }
  let items = try await (try await second.connect()).call(SessionItems(sessionID: session.id))
  let notices = items.compactMap { if case .notice(let notice) = $0.content { notice.kind } else { nil } }
  #expect(notices.filter { $0 != .turnEnded } == [.interrupted])
}

@Test func onlyTheAddressedMachineCanOpenASealedSecret() throws {
  let a = Curve25519.KeyAgreement.PrivateKey(), b = Curve25519.KeyAgreement.PrivateKey()
  let sealed = try Sealing.seal(Data("sk-test".utf8), name: "openai", for: a.publicKey)
  #expect(try Sealing.open(sealed, name: "openai", with: a) == Data("sk-test".utf8))
  #expect(throws: (any Error).self) { try Sealing.open(sealed, name: "openai", with: b) }
  // A sealed copy cannot be passed off as another provider's key.
  #expect(throws: (any Error).self) { try Sealing.open(sealed, name: "anthropic", with: a) }
}

@Test(.timeLimit(.minutes(1)))
func apiKeyIsSealedForEachMachineAndContentIsFetchedByDigest() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestMachine.start(runtime: StandInRuntime(), tailnet: tailnetA, listen: true)
  let b = try await TestMachine.start(runtime: StandInRuntime(), tailnet: tailnetB, listen: true)
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  let onA = try await a.connect(), onB = try await b.connect()

  // A attachment stored on A is fetched by B's UI through B, by digest.
  let bytes = Data((0..<300_000).map { UInt8($0 % 251) })
  let stored = try await onA.call(PutContent(data: bytes))
  var fetched = Data()
  for _ in 0..<200 {
    if let chunk = try? await onB.call(FetchContent(digest: stored.digest)) {
      fetched = chunk.data
      break
    }
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(fetched == bytes)
  #expect(try await b.server.library.hasContent(stored.digest))

  // Once B's public key has reached A, a key set on A reaches B sealed for B.
  for _ in 0..<200 where try await a.server.library.machines().count < 2 { try await Task.sleep(for: .milliseconds(25)) }
  _ = try await onA.call(SetAPIKey(provider: "openai", key: "sk-test"))
  var opened: [String: String] = [:]
  for _ in 0..<200 {
    opened = try await b.server.secretsForTests.apiKeys()
    if !opened.isEmpty { break }
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(opened == ["openai": "sk-test"])
  // Each machine's copy is its own row, written and synced one after another.
  var sealedFor: Set<String> = []
  for _ in 0..<200 {
    let rows = try await b.server.library.rows("sealed_secrets", where: "name", is: .text("openai"))
    sealedFor = Set(rows.compactMap { if case .text(let id)? = $0.values["machine_id"] { id } else { nil } })
    if sealedFor.count == 2 { break }
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(sealedFor == [a.server.machineID, b.server.machineID])

  _ = try await onB.call(SetAPIKey(provider: "openai", key: nil))
  for _ in 0..<200 where try await !a.server.secretsForTests.apiKeys().isEmpty { try await Task.sleep(for: .milliseconds(25)) }
  #expect(try await a.server.secretsForTests.apiKeys().isEmpty)
}

/// A runtime with two models, two thinking levels and two permission modes,
/// which takes a change at any time and refuses a model it does not offer.
/// Each turn waits for `release`. With `permissionAtStart`, like Grok Build,
/// it takes its permission mode only as it starts. With an opening gate,
/// each open waits until it is opened.
private final class PickyRuntime: Runtime {
  static let kind = RuntimeKind(rawValue: "picky")
  var kind: RuntimeKind { Self.kind }
  /// What the runtime has in effect, and how many times it was opened.
  let state = Mutex<(choices: SessionChoices, opened: Int)>((SessionChoices(model: "small", thinking: "low", permission: "ask"), 0))
  let release = StandInRuntime.Gate()
  let permissionAtStart: Bool
  let opening: StandInRuntime.Gate?

  init(permissionAtStart: Bool = false, opening: StandInRuntime.Gate? = nil) {
    self.permissionAtStart = permissionAtStart
    self.opening = opening
  }

  func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    await opening?.wait()
    state.withLock { state in
      state.choices = state.choices.merging(start.choices)
      state.opened += 1
    }
    return PickySession(runtime: self)
  }

  var configuration: SessionConfiguration {
    let choices = state.withLock { $0.choices }
    return SessionConfiguration(model: choices.model, thinking: choices.thinking, permission: choices.permission,
                                models: [SessionOption(id: "small", name: "Small"), SessionOption(id: "large", name: "Large")],
                                thinkingLevels: [SessionOption(id: "low", name: "Low"), SessionOption(id: "high", name: "High")],
                                permissionModes: [SessionOption(id: "ask", name: "Ask"), SessionOption(id: "auto", name: "Auto")])
  }
}

private final class PickySession: RuntimeSession {
  let nativeHandle = "picky"
  let events: AsyncStream<RuntimeEvent>
  private let emit: AsyncStream<RuntimeEvent>.Continuation
  private let runtime: PickyRuntime

  init(runtime: PickyRuntime) {
    self.runtime = runtime
    (events, emit) = AsyncStream<RuntimeEvent>.makeStream()
  }

  var configuration: SessionConfiguration { runtime.configuration }

  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration {
    if let model = choices.model, !["small", "large"].contains(model) { throw RuntimeError.failed("That model is not available.") }
    if runtime.permissionAtStart, let permission = choices.permission, permission != runtime.state.withLock({ $0.choices.permission }) {
      throw RuntimeError.takenAtStart
    }
    runtime.state.withLock { $0.choices = $0.choices.merging(choices) }
    return runtime.configuration
  }

  func send(_ turn: Turn) async throws {
    Task { [self] in
      emit.yield(.text("Working"))
      await runtime.release.wait()
      emit.yield(.messageFinished)
      emit.yield(.turnFinished(failure: nil))
    }
  }

  func steer(_ turn: Turn) async throws -> Bool { false }
  func answer(promptID: String, with answer: PromptAnswer) async throws {}
  func interrupt() async throws {}
  func stop() async {
    emit.yield(.exited)
    emit.finish()
  }
}

@Test(.timeLimit(.minutes(1)))
func aChoiceDuringATurnIsTakenAtOnceOrRefusedAtOnce() async throws {
  let runtime = PickyRuntime()
  let machine = try await TestMachine.start(runtime: runtime)
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: PickyRuntime.kind, title: "Chat"))
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  _ = try await client.call(SendTurn(sessionID: session.id, text: "work"))
  for try await event in subscription.events { if case .text = event { break } }

  let changed = try await client.call(ConfigureSession(sessionID: session.id, model: "large"))
  #expect(changed.model == "large")
  #expect(runtime.state.withLock { $0.choices.model } == "large")
  await #expect(throws: (any Error).self) { try await client.call(ConfigureSession(sessionID: session.id, model: "huge")) }
  #expect(try await machine.server.library.session(session.id)?.model == "large")
  await runtime.release.open()
}

@Test(.timeLimit(.minutes(1)))
func aReopenedSessionOffersItsRuntimesOptionsBeforeTheRuntimeStarts() async throws {
  let first = try await TestMachine.start(runtime: PickyRuntime())
  let session = try await (try await first.connect()).call(CreateSession(runtime: PickyRuntime.kind, title: "Chat"))
  // The runtime starts once the session is created, and reports its options.
  while first.server.sessions.configurations.configuration(PickyRuntime.kind) == nil { try await Task.sleep(for: .milliseconds(5)) }
  await first.server.stop()

  let runtime = PickyRuntime()
  let second = try await TestMachine.start(folder: first.folder, runtime: runtime)
  defer { second.server.stopLater() }
  let client = try await second.connect()
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  let shown = subscription.reply.configuration
  #expect(runtime.state.withLock { $0.opened } == 0)
  #expect(shown.model == "small")
  #expect(shown.models.map(\.id) == ["small", "large"])
  #expect(shown.thinkingLevels.map(\.id) == ["low", "high"])

  let changed = try await client.call(ConfigureSession(sessionID: session.id, thinking: "high"))
  #expect(changed.thinking == "high")
  #expect(runtime.state.withLock { $0.choices.thinking } == "high")
}

/// What `PickyRuntime` was last used with, as `machine`'s library holds it.
private func lastChoices(_ machine: TestMachine) async -> RuntimeChoices {
  RuntimeChoices((try? await machine.server.library.setting(RuntimeChoices.lastUsedSetting(PickyRuntime.kind)))?.value)
}

private func choices(_ session: Session) -> RuntimeChoices {
  RuntimeChoices(model: session.model, thinking: session.thinking, permission: session.permission)
}

@Test(.timeLimit(.minutes(1)))
func aNewSessionStartsWithItsDefaultsAndOtherwiseWhatItsRuntimeWasLastUsedWith() async throws {
  let machine = try await TestMachine.start(runtime: PickyRuntime())
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let first = try await client.call(CreateSession(runtime: PickyRuntime.kind, title: "First"))
  _ = try await client.call(ConfigureSession(sessionID: first.id, model: "large", thinking: "high", permission: "auto"))
  let second = try await client.call(CreateSession(runtime: PickyRuntime.kind, title: "Second"))
  #expect(choices(second) == RuntimeChoices(model: "large", thinking: "high", permission: "auto"))

  // Field by field: this machine's default, then every machine's, then the
  // last used, whose thinking level belongs to its own model only.
  _ = try await client.call(SetSetting(key: RuntimeChoices.defaultsSetting(PickyRuntime.kind),
                                       value: .object(["permission": .string("ask")])))
  _ = try await client.call(SetSetting(key: RuntimeChoices.defaultsSetting(PickyRuntime.kind, machineID: machine.server.machineID),
                                       value: .object(["model": .string("small")])))
  let third = try await client.call(CreateSession(runtime: PickyRuntime.kind, title: "Third"))
  #expect(choices(third) == RuntimeChoices(model: "small", permission: "ask"))
  // Only servers say what a runtime was last used with.
  await #expect(throws: (any Error).self) {
    try await client.call(SetSetting(key: RuntimeChoices.lastUsedSetting(PickyRuntime.kind), value: .object([:])))
  }
}

@Test(.timeLimit(.minutes(1)))
func aModelUsedElsewhereCarriesOverOnlyWhereTheMachinesOwnCatalogHasIt() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let machine = try await TestMachine.start(runtime: try fakeRuntime(store: store, kind: .piDurable))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  _ = try await machine.server.library.setSetting(RuntimeChoices.lastUsedSetting(.piDurable),
                                                  to: RuntimeChoices(model: "fake-large", permission: "auto").json)
  // Pi Durable's models are the machine's own: one it has not offered here is left to it.
  let first = try await client.call(CreateSession(runtime: .piDurable, title: "First"))
  #expect(choices(first) == RuntimeChoices(permission: "auto"))
  while machine.server.sessions.configurations.own(.piDurable) == nil { try await Task.sleep(for: .milliseconds(5)) }
  let second = try await client.call(CreateSession(runtime: .piDurable, title: "Second"))
  #expect(choices(second) == RuntimeChoices(model: "fake-large", permission: "auto"))
}

@Test(.timeLimit(.minutes(1)))
func aChoiceTheRuntimeRefusesLeavesTheOthersApplied() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let machine = try await TestMachine.start(runtime: try fakeRuntime(store: store))
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: .codex, title: "Chat"))
  // The fake agent has no thinking levels, so the level is refused; the mode after it still takes.
  await #expect(throws: (any Error).self) {
    try await client.call(ConfigureSession(sessionID: session.id, thinking: "high", permission: "auto"))
  }
  for _ in 0..<200 where try await machine.server.library.session(session.id)?.permission != "auto" {
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(try await machine.server.library.session(session.id)?.permission == "auto")
}

@Test(.timeLimit(.minutes(1)))
func aNewSessionOnAMachineThatNeverRanItsRuntimeShowsWhatAnotherUsedAndOffered() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestMachine.start(runtime: PickyRuntime(), tailnet: tailnetA, listen: true)
  let opening = StandInRuntime.Gate()
  let b = try await TestMachine.start(runtime: PickyRuntime(opening: opening), tailnet: tailnetB, listen: true)
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  let onA = try await a.connect(), onB = try await b.connect()

  let used = try await onA.call(CreateSession(runtime: PickyRuntime.kind, title: "On A"))
  _ = try await onA.call(ConfigureSession(sessionID: used.id, model: "large", thinking: "high", permission: "auto"))
  let last = RuntimeChoices(model: "large", thinking: "high", permission: "auto")
  let options = RuntimeOptions.setting(PickyRuntime.kind)
  for _ in 0..<400 {
    let offered = ((try? await b.server.library.setting(options))?.value).flatMap { try? $0.decode(RuntimeOptions.self) }
    if await lastChoices(b) == last, offered?.modelThinkingLevels["large"] != nil { break }
    try await Task.sleep(for: .milliseconds(25))
  }

  let session = try await onB.call(CreateSession(runtime: PickyRuntime.kind, title: "On B"))
  #expect(choices(session) == last)
  // B's runtime is held as it opens for the first time there.
  for _ in 0..<200 where await opening.waiting == 0 { try await Task.sleep(for: .milliseconds(25)) }
  let shown = try await onB.subscribe(SubscribeSession(sessionID: session.id)).reply.configuration
  #expect(shown.awaitingOptions == nil)
  #expect(shown.model == "large" && shown.thinking == "high" && shown.permission == "auto")
  #expect(shown.models.map(\.id) == ["small", "large"])
  #expect(shown.thinkingLevels.map(\.id) == ["low", "high"])
  #expect(shown.permissionModes.map(\.id) == ["ask", "auto"])
  await opening.open()
}

@Test(.timeLimit(.minutes(1)))
func aPermissionTheRuntimeTakesOnlyAtStartRestartsItWithTheNewMode() async throws {
  let runtime = PickyRuntime(permissionAtStart: true)
  let machine = try await TestMachine.start(runtime: runtime)
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: PickyRuntime.kind, title: "Chat"))
  // The runtime starts once the session is created.
  while runtime.state.withLock({ $0.opened }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
  #expect(runtime.state.withLock { $0.opened } == 1)

  let changed = try await client.call(ConfigureSession(sessionID: session.id, permission: "auto"))
  #expect(changed.permission == "auto")
  #expect(runtime.state.withLock { ($0.opened, $0.choices.permission) } == (2, "auto"))
  #expect(try await machine.server.library.session(session.id)?.permission == "auto")

  // During a turn it shows at once, and the runtime starts again once the turn ends.
  let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
  var events = subscription.events.makeAsyncIterator()
  _ = try await client.call(SendTurn(sessionID: session.id, text: "work"))
  while let event = try await events.next() { if case .text = event { break } }
  let shown = try await client.call(ConfigureSession(sessionID: session.id, permission: "ask"))
  #expect(shown.permission == "ask")
  #expect(runtime.state.withLock { $0.opened } == 2)
  // Choosing the mode in effect again undoes it, and choosing it again redoes it.
  #expect(try await client.call(ConfigureSession(sessionID: session.id, permission: "auto")).permission == "auto")
  #expect(try await client.call(ConfigureSession(sessionID: session.id, permission: "ask")).permission == "ask")
  await runtime.release.open()
  while let event = try await events.next() {
    if case .configuration(let configuration) = event, configuration.permission == "ask", runtime.state.withLock({ $0.opened }) == 3 { break }
  }
  #expect(runtime.state.withLock { $0.choices.permission } == "ask")
}

/// A turn of a runtime that keeps its own history asks, once, for its usage
/// to be read soon when it ends, also when the session is stopped during
/// it; one of a runtime that records its own usage does not.
@Test(.timeLimit(.minutes(1)))
func aHistoryRuntimesTurnAsksForItsUsageToBeRead() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("fake-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  for (runtime, kind, expected) in [(try fakeRuntime(store: store) as any Runtime, RuntimeKind.codex, 1),
                                    (StandInRuntime() as any Runtime, StandInRuntime.kind, 0)] {
    let machine = try await TestMachine.start(runtime: runtime)
    defer { machine.server.stopLater() }
    let told = Mutex(0)
    machine.server.sessions.historyTurns.set { told.withLock { $0 += 1 } }
    let client = try await machine.connect()
    let session = try await client.call(CreateSession(runtime: kind, title: "Chat"))
    try await turn(client, session.id, "one")
    #expect(told.withLock { $0 } == expected)
    guard kind == .codex else { continue }
    // A turn stopped while it waits for an approval ends once too.
    let subscription = try await client.subscribe(SubscribeSession(sessionID: session.id))
    _ = try await client.call(SendTurn(sessionID: session.id, text: "needs permission"))
    for try await event in subscription.events { if case .awaiting = event { break } }
    _ = try await client.call(StopSession(sessionID: session.id))
    try await client.unsubscribe(subscription.id)
    try await Task.sleep(for: .milliseconds(200))
    #expect(told.withLock { $0 } == 2)
  }
}

@Test(.timeLimit(.minutes(1)))
func updatedHarnessWaitsForApprovalThenResumesWithoutReplayingOrReplacingHistory() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("updated-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  let marker = store.appendingPathComponent("cli")
  try Data("original".utf8).write(to: marker)
  let executable = try fakeAgent()
  let runtime = ACPRuntime(kind: .codex, profile: { _ in
    ACPProfile(kind: .codex, executable: executable, arguments: [], environment: ["FAKE_ACP_STORE": store.path],
               launchFiles: { RuntimeFiles([marker.path]) })
  }, statusCheck: { RuntimeStatus(runtime: .codex, name: "Fake", installed: true) }, installer: { _ in })
  let machine = try await TestMachine.start(runtime: runtime)
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let chat = try await client.call(CreateSession(runtime: .codex, title: "Updating"))
  _ = try await client.call(ConfigureSession(sessionID: chat.id, model: "fake-large", permission: "auto"))
  try await turn(client, chat.id, "one")
  let handle = try #require(try await machine.server.library.nativeSession(for: chat.id)?.handle)
  let subscription = try await client.subscribe(SubscribeSession(sessionID: chat.id))
  _ = try await client.call(SendTurn(sessionID: chat.id, text: "needs permission"))
  for try await event in subscription.events {
    if case .awaiting(let prompt) = event {
      try Data("updated".utf8).write(to: marker, options: .atomic)
      await machine.server.sessions.openHost(for: chat.id)?.checkUpdate(.codex)
      _ = try await client.call(AnswerPrompt(sessionID: chat.id, promptID: prompt.id, answer: .option("allow")))
    }
    if event == .runState(.idle) { break }
  }
  try await client.unsubscribe(subscription.id)
  try await turn(client, chat.id, "three")
  try await turn(client, chat.id, "four")
  let replies = assistantTexts(try await client.call(SessionItems(sessionID: chat.id)))
  let pids = replies.compactMap { $0.split(separator: " ").dropFirst().first }
  try #require(pids.count == 4)
  #expect(pids[0] == pids[1] && pids[1] != pids[2] && pids[2] == pids[3])
  #expect(replies[2].hasSuffix("turn 3: three"))
  #expect(try await machine.server.library.nativeSession(for: chat.id)?.handle == handle)
  let saved = try await machine.server.library.session(chat.id)
  #expect(saved?.model == "fake-large" && saved?.permission == "auto")

  // An external replacement with no installer callback is noticed at send.
  try Data("changed again".utf8).write(to: marker, options: .atomic)
  try FileManager.default.removeItem(at: store.appendingPathComponent(handle))
  let refused = await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SendTurn(sessionID: chat.id, text: "do not deliver"))
  }
  #expect(refused?.code == .nativeSessionGone)
  #expect(try await machine.server.library.nativeSession(for: chat.id)?.handle == handle)
  #expect(assistantTexts(try await client.call(SessionItems(sessionID: chat.id))) == replies)
}

/// The window in which a CLI is replaced: a session at work refuses it and
/// keeps its process, an idle one lets its process go and resumes the same
/// native session, and a message sent meanwhile starts only once it is over.
@Test(.timeLimit(.minutes(1)))
func anUpdateNeverReplacesACLIUnderWorkAndHoldsNewStarts() async throws {
  let store = FileManager.default.temporaryDirectory.appendingPathComponent("held-acp-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: store) }
  let executable = try fakeAgent(), updates = CLIUpdates(folder: store.appendingPathComponent("shared/updates"))
  let gate = StandInRuntime.Gate()
  let replaced = Mutex(0)
  let runtime = ACPRuntime(kind: .codex, profile: { _ in
    let use = try await updates.use("codex")
    return ACPProfile(kind: .codex, executable: executable, arguments: [], environment: ["FAKE_ACP_STORE": store.path],
                      launchFiles: { RuntimeFiles([executable]) }, use: use)
  }, statusCheck: { RuntimeStatus(runtime: .codex, name: "Fake", installed: true) }, installer: { request in
    let hold = try updates.begin("codex", name: "Codex")
    defer { hold.end() }
    guard await request.release() == 0 else { throw ProtocolError(.busy, "At work.") }
    // The idle session's process gives up its use as it ends, and the message sent meanwhile takes none.
    for _ in 0..<250 where updates.users("codex") != [] { try await Task.sleep(for: .milliseconds(20)) }
    guard updates.users("codex") == [] else { throw ProtocolError(.busy, "In use.") }
    await gate.wait()
    guard updates.users("codex") == [] else { throw ProtocolError(.failed, "Started under the update.") }
    replaced.withLock { $0 += 1 }
  })
  let machine = try await TestMachine.start(runtime: runtime)
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let chat = try await client.call(CreateSession(runtime: .codex, title: "Updating"))
  try await turn(client, chat.id, "one")
  let handle = try #require(try await machine.server.library.nativeSession(for: chat.id)?.handle)
  #expect(updates.users("codex")?.isEmpty == false)

  let subscription = try await client.subscribe(SubscribeSession(sessionID: chat.id))
  _ = try await client.call(SendTurn(sessionID: chat.id, text: "needs permission"))
  for try await event in subscription.events {
    if case .awaiting(let prompt) = event {
      let refused = await #expect(throws: ProtocolError.self) { try await client.call(InstallRuntime(runtime: .codex, intent: .update)) }
      #expect(refused?.code == .busy && !updates.isUpdating("codex"))
      _ = try await client.call(AnswerPrompt(sessionID: chat.id, promptID: prompt.id, answer: .option("allow")))
    }
    if event == .runState(.idle) { break }
  }
  try await client.unsubscribe(subscription.id)
  #expect(replaced.withLock { $0 } == 0)

  let other = try await machine.connect()
  let update = Task { try await other.call(InstallRuntime(runtime: .codex, intent: .update)) }
  while await gate.waiting == 0 { try await Task.sleep(for: .milliseconds(20)) }
  #expect(updates.isUpdating("codex"))
  let sent = Task { try await turn(client, chat.id, "three") }
  try await Task.sleep(for: .milliseconds(700))
  #expect(assistantTexts(try await other.call(SessionItems(sessionID: chat.id))).count == 2)
  await gate.open()
  #expect(try await update.value.isReady)
  try await sent.value
  #expect(replaced.withLock { $0 } == 1)
  let replies = assistantTexts(try await client.call(SessionItems(sessionID: chat.id)))
  let pids = replies.compactMap { $0.split(separator: " ").dropFirst().first }
  try #require(pids.count == 3)
  #expect(pids[0] == pids[1] && pids[1] != pids[2] && replies[2].hasSuffix("turn 3: three"))
  #expect(try await machine.server.library.nativeSession(for: chat.id)?.handle == handle)
}

@Test func updateChecksDescendantsAndOrphansAndRequiresCompleteProcessRows() {
  let snapshot = "10 1 10\n11 10 10\n12 11 12\n13 1 10\n14 1 14"
  #expect(RuntimeChildren.children(10, in: snapshot) == [11, 12, 13])
  #expect(RuntimeChildren.children(99, in: snapshot) == nil)
  #expect(RuntimeChildren.children(10, in: snapshot + "\n15 10") == nil)
}
