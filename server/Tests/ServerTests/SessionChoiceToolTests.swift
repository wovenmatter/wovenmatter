import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private let low = SessionOption(id: "low", name: "Low")
private let high = SessionOption(id: "high", name: "High")

/// A runtime with four models, each with thinking levels of its own or none,
/// two permission modes and a slash command. As ACP runtimes do, it opens with each saved choice
/// it can take and leaves the others, and refuses a choice it lacks when
/// asked. Each turn waits for `release`.
private final class ChooserRuntime: Runtime {
  static let kind = RuntimeKind(rawValue: "chooser")
  static let models = [SessionOption(id: "small", name: "Small"), SessionOption(id: "large", name: "Large 2.5"),
                       SessionOption(id: "tiny", name: "Tiny"), SessionOption(id: "plain", name: "Plain")]
  static let levels = ["small": [low, high], "large": [low, high, SessionOption(id: "xhigh", name: "Xhigh")], "tiny": [low],
                       "plain": []]
  static let modes = [SessionOption(id: "ask", name: "Ask"), SessionOption(id: "auto", name: "Auto")]
  static let commands = [SessionCommand(name: "review", detail: "Review the changes")]
  var kind: RuntimeKind { Self.kind }
  let release = StandInRuntime.Gate()
  /// Sessions opened only to read what it offers, then ended.
  let discarded = Mutex(0)

  func discard(_ session: any RuntimeSession) async {
    discarded.withLock { $0 += 1 }
    await session.stop()
  }

  func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    let session = ChooserSession(release: release)
    let each = [SessionChoices(model: start.choices.model), SessionChoices(thinking: start.choices.thinking),
                SessionChoices(permission: start.choices.permission)]
    for choice in each where !choice.isEmpty { _ = try? await session.configure(choice) }
    return session
  }
}

private final class ChooserSession: RuntimeSession {
  let nativeHandle = UUID().uuidString
  let events: AsyncStream<RuntimeEvent>
  private let emit: AsyncStream<RuntimeEvent>.Continuation
  private let release: StandInRuntime.Gate
  let state = Mutex(SessionChoices(model: "small", thinking: "low", permission: "ask"))

  init(release: StandInRuntime.Gate) {
    self.release = release
    (events, emit) = AsyncStream<RuntimeEvent>.makeStream()
  }

  var configuration: SessionConfiguration {
    let choices = state.withLock { $0 }
    return SessionConfiguration(model: choices.model, thinking: choices.thinking, permission: choices.permission,
                                models: ChooserRuntime.models, thinkingLevels: ChooserRuntime.levels[choices.model ?? ""] ?? [],
                                permissionModes: ChooserRuntime.modes, commands: ChooserRuntime.commands)
  }

  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration {
    try state.withLock { state in
      var next = state
      if let model = choices.model {
        guard let levels = ChooserRuntime.levels[model] else { throw RuntimeError.failed("No model \(model).") }
        next.model = model
        if !levels.contains(where: { $0.id == next.thinking }) { next.thinking = levels.first?.id }
      }
      if let thinking = choices.thinking {
        guard ChooserRuntime.levels[next.model ?? ""]?.contains(where: { $0.id == thinking }) == true else {
          throw RuntimeError.failed("\(next.model ?? "") has no thinking level \(thinking).")
        }
        next.thinking = thinking
      }
      if let permission = choices.permission {
        guard ChooserRuntime.modes.contains(where: { $0.id == permission }) else { throw RuntimeError.failed("No mode \(permission).") }
        next.permission = permission
      }
      state = next
    }
    let configuration = configuration
    emit.yield(.configuration(configuration))
    return configuration
  }

  func send(_ turn: Turn) async throws {
    Task { [self] in
      emit.yield(.text("Working"))
      await release.wait()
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

private func startMachine(_ runtime: any Runtime, folder: URL? = nil) async throws -> (WovenServer, Client) {
  let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-choices-\(UUID().uuidString)")
  let socket = "/tmp/wvc-\(UUID().uuidString.prefix(8)).sock"
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test", machineName: "Studio",
                                    tailnet: StandInTailnet(), runtimes: [runtime], discoveryInterval: .seconds(3600))
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let server = try await WovenServer.start(options)
  let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
  _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: "test"))
  return (server, client)
}

private func text(_ result: ToolResult) -> String {
  result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
}

private func call(_ tools: WovenTools, _ name: String, _ arguments: [String: JSONValue], as caller: ToolCaller) async -> ToolResult {
  await tools.call(name, arguments: .object(arguments), caller: caller)
}

private func lastUsed(_ server: WovenServer) async -> RuntimeChoices {
  RuntimeChoices((try? await server.library.setting(RuntimeChoices.lastUsedSetting(ChooserRuntime.kind)))?.value)
}

/// Waits until `check` holds, for up to ten seconds.
private func eventually(_ check: () async throws -> Bool) async throws -> Bool {
  for _ in 0..<400 {
    if try await check() { return true }
    try await Task.sleep(for: .milliseconds(25))
  }
  return false
}

@Test(.timeLimit(.minutes(1)))
func sessionsAndChannelsSeeAndChooseWhatAnotherSessionRunsWith() async throws {
  let runtime = ChooserRuntime()
  let (server, client) = try await startMachine(runtime)
  defer { server.stopLater() }
  let tools = try #require(await server.channels.toolsForTests)
  let kind = JSONValue.string(ChooserRuntime.kind.rawValue)

  // The lead session's runtime opens once it exists and says what it offers.
  let lead = try await client.call(CreateSession(runtime: ChooserRuntime.kind, title: "Lead"))
  let caller = ToolCaller(machineID: server.machineID, sessionID: lead.id)
  while server.sessions.configurations.configuration(ChooserRuntime.kind) == nil { try await Task.sleep(for: .milliseconds(5)) }
  // What it opened with is what the runtime was last used with, while nothing else is.
  #expect(try await eventually { await lastUsed(server) == RuntimeChoices(model: "small", thinking: "low", permission: "ask") })

  // Each model with its levels, where it has run; and what a new chat starts with.
  let listed = await call(tools, "list_models", ["runtime": kind], as: caller)
  let offered = try #require(listed.structuredContent?["runtimes"]?.array?.first, "\(text(listed))")
  #expect(offered["models"]?.array?.compactMap { $0["id"]?.string } == ["small", "large", "tiny", "plain"], "\(text(listed))")
  let small = offered["models"]?.array?.first { $0["id"]?.string == "small" }
  #expect(small?["thinkingLevels"]?.array?.compactMap { $0["id"]?.string } == ["low", "high"])
  #expect(offered["models"]?.array?.first { $0["id"]?.string == "large" }?["thinkingLevels"] == nil)
  #expect(offered["permissionModes"]?.array?.compactMap { $0["id"]?.string } == ["ask", "auto"])
  #expect(offered["newSession"] == .object(["model": .string("small"), "thinking": .string("low"), "permission": .string("ask")]),
          "\(text(listed))")

  // Chosen by name, the level under the name another runtime gives it, in the person's words.
  let started = await call(tools, "start_session", [
    "runtime": kind, "title": .string("Worker"), "message": .string("Build it."), "model": .string("large 2.5"), "reasoning": .string("Extra high"),
    "permission": .string("AUTO")], as: caller)
  #expect(!started.isError, "\(text(started))")
  let worker = try #require(started.structuredContent?["sessionID"]?.string)
  #expect(started.structuredContent?["model"] == .string("large") && started.structuredContent?["thinking"] == .string("xhigh")
          && started.structuredContent?["permission"] == .string("auto"), "\(text(started))")
  // Every session shows what it runs with, once the runtime's reports of its opening are saved.
  #expect(try await eventually {
    let saved = try await server.library.session(worker)
    return saved?.model == "large" && saved?.thinking == "xhigh" && saved?.permission == "auto"
  })
  let sessions = await call(tools, "list_sessions", [:], as: caller)
  let row = sessions.structuredContent?["sessions"]?.array?.first { $0["id"]?.string == worker }
  #expect(row?["model"] == .string("large") && row?["thinking"] == .string("xhigh") && row?["permission"] == .string("auto"), "\(text(sessions))")
  let read = await call(tools, "read_session", ["sessionID": .string(worker)], as: caller)
  #expect(read.structuredContent?["model"] == .string("large") && read.structuredContent?["thinking"] == .string("xhigh"), "\(text(read))")
  let current = await call(tools, "list_models", ["sessionID": .string(worker)], as: caller)
  #expect(current.structuredContent?["session"]?["thinking"] == .string("xhigh"), "\(text(current))")

  // While its turn runs, a change is taken for the next turn.
  let changed = await call(tools, "configure_session", ["sessionID": .string(worker), "effort": .string("high")], as: caller)
  #expect(changed.structuredContent == .object(["sessionID": .string(worker), "turnRunning": .bool(true), "model": .string("large"),
                                                "thinking": .string("high"), "permission": .string("auto")]), "\(text(changed))")
  #expect(try await server.library.session(worker)?.thinking == "high")

  // Only a session's managers change it, and never their own.
  let other = try await client.call(CreateSession(runtime: ChooserRuntime.kind, title: "Other"))
  let stranger = ToolCaller(machineID: server.machineID, sessionID: other.id)
  let refused = await call(tools, "configure_session", ["sessionID": .string(worker), "model": .string("small")], as: stranger)
  #expect(refused.isError && text(refused).contains("only a session you started"), "\(text(refused))")
  let own = await call(tools, "configure_session", ["sessionID": .string(lead.id), "model": .string("small")], as: caller)
  #expect(own.isError && text(own).contains("your own session"), "\(text(own))")
  let twice = await call(tools, "configure_session", ["sessionID": .string(worker), "thinking": .string("low"), "effort": .string("high")],
                         as: caller)
  #expect(twice.isError && text(twice).contains("one setting"), "\(text(twice))")
  // A level the new model lacks fails, and says the model it took.
  let partly = await call(tools, "configure_session", ["sessionID": .string(worker), "model": .string("tiny"),
                                                       "thinking": .string("high")], as: caller)
  #expect(partly.isError && text(partly).contains("It runs model tiny, thinking level low, permission mode auto now."),
          "\(text(partly))")

  // What another agent chose is not what the person's next new chat starts with.
  #expect(await lastUsed(server) == RuntimeChoices(model: "small", thinking: "low", permission: "ask"))
  // The person's own pick there is recorded, with its model; the mode the agent chose is not.
  _ = try await client.call(ConfigureSession(sessionID: worker, thinking: "low"))
  #expect(await lastUsed(server) == RuntimeChoices(model: "tiny", thinking: "low", permission: "ask"))
  await runtime.release.open()
}

@Test(.timeLimit(.minutes(1)))
func aModelAskedForTakesTheLevelANewChatWithItWould() async throws {
  let runtime = ChooserRuntime()
  await runtime.release.open()
  let (server, client) = try await startMachine(runtime)
  defer { server.stopLater() }
  let tools = try #require(await server.channels.toolsForTests)
  let lead = try await client.call(CreateSession(runtime: ChooserRuntime.kind, title: "Lead"))
  while server.sessions.configurations.configuration(ChooserRuntime.kind) == nil { try await Task.sleep(for: .milliseconds(5)) }
  _ = try await client.call(ConfigureSession(sessionID: lead.id, thinking: "high"))
  #expect(await lastUsed(server) == RuntimeChoices(model: "small", thinking: "high", permission: "ask"))

  // The last level belongs to the last model, so another model starts on its own.
  let started = await call(tools, "start_session", ["runtime": .string(ChooserRuntime.kind.rawValue), "title": .string("W"),
                                                    "message": .string("Go."), "model": .string("large")],
                           as: ToolCaller(machineID: server.machineID, sessionID: lead.id))
  #expect(started.structuredContent?["model"] == .string("large") && started.structuredContent?["thinking"] == .string("low"),
          "\(text(started))")

  // A model chosen alone in the picker keeps no level from another model, so the agent's is not recorded.
  let worker = try #require(started.structuredContent?["sessionID"]?.string)
  _ = await call(tools, "configure_session", ["sessionID": .string(worker), "thinking": .string("xhigh")],
                 as: ToolCaller(machineID: server.machineID, sessionID: lead.id))
  _ = try await client.call(ConfigureSession(sessionID: worker, model: "large"))
  #expect(await lastUsed(server) == RuntimeChoices(model: "large", permission: "ask"))
  // Two picks at once both hold.
  async let level = client.call(ConfigureSession(sessionID: lead.id, thinking: "high"))
  async let mode = client.call(ConfigureSession(sessionID: worker, permission: "auto"))
  _ = try await (level, mode)
  #expect(await lastUsed(server) == RuntimeChoices(model: "small", thinking: "high", permission: "auto"))

  // A model named by its display name takes the level its id would.
  let named = await call(tools, "start_session", ["runtime": .string(ChooserRuntime.kind.rawValue), "title": .string("N"),
                                                  "message": .string("Go."), "model": .string("Small")],
                         as: ToolCaller(machineID: server.machineID, sessionID: lead.id))
  #expect(named.structuredContent?["model"] == .string("small") && named.structuredContent?["thinking"] == .string("high"),
          "\(text(named))")

  // A pick the runtime left without a word, as OpenCode may a level, is not recorded, nor the model it ran.
  await (try await server.sessions.host(for: worker)).chosenByPerson(SessionChoices(thinking: "high"),
                                                                     as: SessionConfiguration(model: "plain"))
  #expect(await lastUsed(server) == RuntimeChoices(model: "small", thinking: "high", permission: "auto"))
}

@Test(.timeLimit(.minutes(1)))
func aChoiceTheRuntimeDoesNotOfferStartsNoSession() async throws {
  let runtime = ChooserRuntime()
  await runtime.release.open()
  let (server, client) = try await startMachine(runtime)
  defer { server.stopLater() }
  let tools = try #require(await server.channels.toolsForTests)
  let kind = JSONValue.string(ChooserRuntime.kind.rawValue)
  let lead = try await client.call(CreateSession(runtime: ChooserRuntime.kind, title: "Lead"))
  let caller = ToolCaller(machineID: server.machineID, sessionID: lead.id)
  while server.sessions.configurations.configuration(ChooserRuntime.kind) == nil { try await Task.sleep(for: .milliseconds(5)) }
  let before = try await server.library.sessions(machineID: nil, includeArchived: true).count

  // Refused before anything starts: a model it does not offer, and a name that fits more than one.
  let unknown = await call(tools, "start_session", ["runtime": kind, "title": .string("W"), "message": .string("Go."), "model": .string("huge")], as: caller)
  #expect(unknown.isError && text(unknown).contains("small (Small), large (Large 2.5), tiny (Tiny), plain (Plain)"),
          "\(text(unknown))")
  let level = await call(tools, "start_session", ["runtime": kind, "title": .string("W"), "message": .string("Go."), "thinking": .string("max")], as: caller)
  #expect(level.isError && text(level).contains("low (Low), high (High)"), "\(text(level))")

  // A model that has not run yet has its level checked against its own once it runs.
  let late = await call(tools, "start_session", ["runtime": kind, "title": .string("W"), "message": .string("Go."), "model": .string("tiny"),
                                                 "thinking": .string("High")], as: caller)
  #expect(late.isError && text(late).contains("No session was started") && text(late).contains("no thinking level for tiny “High”")
          && text(late).contains("It runs model tiny, thinking level low"),
          "\(text(late))")
  #expect(try await server.library.sessions(machineID: nil, includeArchived: true).count == before)

  // A session's own fields are its history: a caller that may not read history sees only the runtimes.
  _ = try await client.call(SetSetting(key: ToolGroup.defaultsSetting, value: .array([.string(ToolGroup.sessions.rawValue)])))
  let hidden = await call(tools, "list_models", ["sessionID": .string(lead.id)], as: caller)
  #expect(hidden.isError && text(hidden).contains("Conversation history is disabled"), "\(text(hidden))")
  #expect(!(await call(tools, "list_models", [:], as: caller)).isError)
  let outside = await call(tools, "list_models", ["sessionID": .string(lead.id)], as: ToolCaller(machineID: server.machineID))
  #expect(outside.isError && text(outside).contains("disabled for outside agents"), "\(text(outside))")
}

@Test(.timeLimit(.minutes(1)))
func anAgentsChoicesOnARuntimeNotYetRunLeaveThePersonsOwnAlone() async throws {
  let runtime = ChooserRuntime()
  await runtime.release.open()
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-choices-\(UUID().uuidString)")
  let (server, client) = try await startMachine(runtime, folder: folder)
  defer { server.stopLater() }
  let tools = try #require(await server.channels.toolsForTests)
  let kind = JSONValue.string(ChooserRuntime.kind.rawValue)
  let agent = ToolCaller(machineID: server.machineID)
  // The person's default level for new chats, which the runtime's first model lacks; no chat has run yet.
  _ = try await client.call(SetSetting(key: RuntimeChoices.defaultsSetting(ChooserRuntime.kind), value: RuntimeChoices(thinking: "xhigh").json))
  let unknown = await call(tools, "list_models", ["runtime": kind], as: agent)
  #expect(unknown.structuredContent?["runtimes"]?.array?.first?["optionsUnknown"] == .bool(true), "\(text(unknown))")

  // Named by its display name before the runtime said what it offers, and the person's level kept.
  let started = await call(tools, "start_session", ["runtime": kind, "title": .string("W"), "message": .string("Go."),
                                                    "model": .string("Large 2.5")], as: agent)
  #expect(started.structuredContent?["model"] == .string("large") && started.structuredContent?["thinking"] == .string("xhigh"),
          "\(text(started))")
  let largeID = try #require(started.structuredContent?["sessionID"]?.string)
  // A model with no levels shows none, and keeps none.
  let plain = await call(tools, "start_session", ["runtime": kind, "title": .string("P"), "message": .string("Go."),
                                                  "model": .string("plain")], as: agent)
  let plainID = try #require(plain.structuredContent?["sessionID"]?.string, "\(text(plain))")
  #expect(plain.structuredContent?["model"] == .string("plain") && plain.structuredContent?["thinking"] == nil, "\(text(plain))")
  #expect(try await eventually { try await server.library.session(plainID)?.thinking == nil })

  // What those sessions opened with is not what the runtime was last used with, nor after a restart.
  #expect(await server.sessions.configurations.lastChoices(ChooserRuntime.kind) == RuntimeChoices())
  await server.stop()
  let (again, _) = try await startMachine(ChooserRuntime(), folder: folder)
  defer { again.stopLater() }
  _ = try await again.sessions.host(for: largeID).configure(SessionChoices())
  #expect(await again.sessions.configurations.lastChoices(ChooserRuntime.kind) == RuntimeChoices())
}

@Test
func choicesAreNamedByIdOrNameInThePersonsWords() throws {
  let models = [SessionOption(id: "gpt-6.2-sol", name: "6.2 Sol"), SessionOption(id: "gpt-6.2-astra", name: "6.2 Astra"),
                SessionOption(id: "gpt-6.1-sol", name: "6.1 Sol")]
  #expect(try ChoiceMatch.resolve("gpt-6.2-sol", in: models, what: "model") == "gpt-6.2-sol")
  #expect(try ChoiceMatch.resolve("6.2 Sol", in: models, what: "model") == "gpt-6.2-sol")
  #expect(try ChoiceMatch.resolve("GPT 6.2 astra", in: models, what: "model") == "gpt-6.2-astra")
  #expect(try ChoiceMatch.resolve("6.1", in: models, what: "model") == "gpt-6.1-sol")
  #expect(throws: ToolFailure.self) { try ChoiceMatch.resolve("sol", in: models, what: "model") }
  #expect(throws: ToolFailure.self) { try ChoiceMatch.resolve("luna", in: models, what: "model") }

  let levels = [SessionOption(id: "low", name: "Low"), SessionOption(id: "high", name: "High"), SessionOption(id: "xhigh", name: "Xhigh")]
  #expect(try ChoiceMatch.resolve("high", in: levels, what: "level") == "high")
  #expect(try ChoiceMatch.resolve("Extra High", in: levels, what: "level") == "xhigh")
  #expect(try ChoiceMatch.resolve("x-high", in: levels, what: "level") == "xhigh")

  let arguments = Arguments(value: .object(["effort": .string("xhigh")]))
  #expect(try arguments.sessionChoices() == SessionChoices(thinking: "xhigh"))
  // A permission mode is named whole: a near miss must not turn approvals off.
  let modes = [SessionOption(id: "default", name: "Manual"), SessionOption(id: "acceptEdits", name: "Accept edits"),
               SessionOption(id: "bypassPermissions", name: "Bypass permissions")]
  #expect(throws: ToolFailure.self) { try ChoiceMatch.resolve("permissions", in: modes, what: "mode", partly: false) }
  #expect(try ChoiceMatch.resolve("accept edits", in: modes, what: "mode", partly: false) == "acceptEdits")
  #expect(throws: ToolFailure.self) {
    try ChoiceMatch.resolve(SessionChoices(permission: "permissions"), in: SessionConfiguration(permissionModes: modes),
                            kind: RuntimeKind(rawValue: "claudeCode"))
  }

  // How people say a level names no permission mode.
  #expect(throws: ToolFailure.self) {
    try ChoiceMatch.resolve("very high", in: [SessionOption(id: "xhigh", name: "Reviewer")], what: "mode", partly: false)
  }

  // A name two options share is refused; an exact id is not.
  let shared = [SessionOption(id: "a/common", name: "Common model"), SessionOption(id: "b/common", name: "Common model")]
  #expect(throws: ToolFailure.self) { try ChoiceMatch.resolve("Common model", in: shared, what: "model") }
  #expect(try ChoiceMatch.resolve("b/common", in: shared, what: "model") == "b/common")

  #expect(try Arguments(value: .object(["reasoning": .string("High"), "thinking": .string("high")])).thinkingLevel() == "high")
}

@Test(.timeLimit(.minutes(1)))
func aModelNamedBeforeItsRuntimeRanTakesTheLevelItsIdWould() async throws {
  let runtime = ChooserRuntime()
  await runtime.release.open()
  let (server, _) = try await startMachine(runtime)
  defer { server.stopLater() }
  let tools = try #require(await server.channels.toolsForTests)
  // Last used on another machine; this one's runtime has not said what it offers.
  _ = try await server.library.setSetting(RuntimeChoices.lastUsedSetting(ChooserRuntime.kind),
                                          to: RuntimeChoices(model: "large", thinking: "high").json)
  let started = await call(tools, "start_session", ["runtime": .string(ChooserRuntime.kind.rawValue), "title": .string("W"),
                                                    "message": .string("Go."), "model": .string("Large 2.5")],
                           as: ToolCaller(machineID: server.machineID))
  #expect(started.structuredContent?["model"] == .string("large") && started.structuredContent?["thinking"] == .string("high"),
          "\(text(started))")
}

private func userMessages(_ client: Client, _ sessionID: String) async throws -> [String] {
  try await client.call(SessionItems(sessionID: sessionID)).compactMap {
    if case .userMessage(let text, _, _) = $0.content { text } else { nil }
  }
}

@Test(.timeLimit(.minutes(1)))
func theAppStartsAChatWithItsChoicesToolsAndFirstMessageInOneRequest() async throws {
  let runtime = ChooserRuntime()
  await runtime.release.open()
  let (server, client) = try await startMachine(runtime)
  defer { server.stopLater() }

  let session = try await client.call(StartSession(runtime: ChooserRuntime.kind, title: "New chat", model: "large", thinking: "xhigh",
                                                   permission: "auto", tools: [.sessions], text: "Build it.",
                                                   context: "Open beside the chat: a note."))
  #expect(session.tools == [.sessions])
  // Saved once the runtime's reports of its opening are.
  #expect(try await eventually {
    let saved = try await server.library.session(session.id)
    return saved?.model == "large" && saved?.thinking == "xhigh" && saved?.permission == "auto"
  })
  #expect(await (try #require(await server.channels.toolsForTests)).enabledGroups(sessionID: session.id) == [.sessions])
  // The text alone is saved; the context reached only the runtime.
  #expect(try await userMessages(client, session.id) == ["Build it."])
  // The person's choices are what the runtime was last used with.
  #expect(await lastUsed(server) == RuntimeChoices(model: "large", thinking: "xhigh", permission: "auto"))

  // Choices left out are what a new chat takes, and tools left out follow the defaults.
  let plain = try await client.call(StartSession(runtime: ChooserRuntime.kind, title: "New chat", text: "Again."))
  #expect(plain.tools == nil)
  #expect(try await eventually {
    let saved = try await server.library.session(plain.id)
    return saved?.model == "large" && saved?.thinking == "xhigh" && saved?.permission == "auto"
  })
  #expect(try await userMessages(client, plain.id) == ["Again."])
}

@Test(.timeLimit(.minutes(1)))
func aFirstMessageThatCannotGoLeavesNoChat() async throws {
  let runtime = ChooserRuntime()
  await runtime.release.open()
  let (server, client) = try await startMachine(runtime)
  defer { server.stopLater() }
  func count() async throws -> Int { try await server.library.sessions(machineID: nil, includeArchived: true).count }

  // An attachment whose content is not here.
  let missing = Attachment(name: "plan.pdf", mimeType: "application/pdf", digest: String(repeating: "0", count: 64), size: 3)
  await #expect { _ = try await client.call(StartSession(runtime: ChooserRuntime.kind, title: "New chat", text: "Read this.",
                                                         attachments: [missing])) } throws: { error in
    let message = (error as? ProtocolError)?.message ?? ""
    return message.contains("The chat was not started.") && message.contains("plan.pdf is not on this machine")
  }
  #expect(try await count() == 0)

  // A choice the runtime does not offer.
  await #expect { _ = try await client.call(StartSession(runtime: ChooserRuntime.kind, title: "New chat", model: "huge",
                                                         text: "Go.")) } throws: { error in
    let message = (error as? ProtocolError)?.message ?? ""
    return message.contains("The chat was not started.") && message.contains("There is no chooser model “huge”")
  }
  // A context longer than a message may carry starts nothing.
  await #expect(throws: ProtocolError.self) {
    _ = try await client.call(StartSession(runtime: ChooserRuntime.kind, title: "New chat", text: "Go.",
                                           context: String(repeating: "x", count: SendTurn.maximumContextLength + 1)))
  }
  #expect(try await count() == 0)
}

@Test(.timeLimit(.minutes(1)))
func aFirstMessageThatSetsAGoalStartsTheChatTowardIt() async throws {
  let runtime = ChooserRuntime()
  await runtime.release.open()
  let (server, client) = try await startMachine(runtime)
  defer { server.stopLater() }

  let session = try await client.call(StartSession(runtime: ChooserRuntime.kind, title: "New chat", text: "  /Goal Ship the release "))
  #expect(session.goal == "Ship the release")
  // The goal's own turns follow the person's message.
  #expect(try await userMessages(client, session.id).first == "Ship the release")
}

@Test(.timeLimit(.minutes(1)))
func aRuntimeThatHasNeverRunOffersItsModelsLevelsAndCommandsBeforeAnyChat() async throws {
  let runtime = ChooserRuntime()
  let (server, client) = try await startMachine(runtime)
  defer { server.stopLater() }

  let offered = try await client.call(GetRuntimeConfiguration(runtime: ChooserRuntime.kind))
  #expect(runtime.discarded.withLock { $0 } == 1)
  #expect(offered?.models == ChooserRuntime.models)
  #expect(offered?.model == "small")
  #expect(offered?.commands == ChooserRuntime.commands)
  // Every model's own thinking levels reach the synced options, and no chat was made.
  let key = RuntimeOptions.setting(ChooserRuntime.kind)
  #expect(try await eventually {
    ((try? await server.library.setting(key))?.value).flatMap { try? $0.decode(RuntimeOptions.self) }?.modelThinkingLevels
      == ChooserRuntime.levels
  })
  #expect(try await server.library.sessions(machineID: nil, includeArchived: true).isEmpty)
  // A new chat starts with what the runtime opened with until one is chosen.
  #expect(try await eventually {
    RuntimeChoices((try? await server.library.setting(RuntimeChoices.lastUsedSetting(ChooserRuntime.kind)))?.value)
      == RuntimeChoices(model: "small", thinking: "low", permission: "ask")
  })
}
