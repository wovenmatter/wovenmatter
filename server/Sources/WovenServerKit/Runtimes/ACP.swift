import Foundation
import Synchronization
import WovenProtocol

// The Agent Client Protocol core: JSON-RPC over a runtime's stdio, shared by
// Codex, Claude Code, Grok Build, Antigravity and Pi Durable. Each differs
// only in its `ACPProfile`.

/// An error the agent answered a request with.
struct ACPError: Error, CustomStringConvertible {
  let code: Int
  let message: String
  var description: String { message }

  /// ACP's "resource not found".
  static let notFound = -32002
  /// ACP's "authentication required".
  static let authRequired = -32000
}

/// How a runtime that must be told which sign-in to use is told: the ACP
/// auth method, and whether its CLI reports a sign-in. It is told only then,
/// since without one it opens a browser on this machine and waits.
struct ACPSignIn: Sendable {
  var name: String
  var method: String
  var isSignedIn: @Sendable () async -> Bool
}

/// What makes one ACP runtime different from another.
struct ACPProfile: Sendable {
  var kind: RuntimeKind
  var executable: String
  var arguments: [String]
  var environment: [String: String]
  var launchFiles: (@Sendable () -> RuntimeFiles)?
  var protocolVersion: Int = 1
  /// The client capabilities sent with `initialize`. Forms (`elicitation/create`)
  /// reach the chat as prompts. Context compactions come as ACP's own
  /// `compaction_update`s rather than a made-up tool call, so each has a
  /// status that always ends, and shows as a compaction.
  var clientCapabilities: JSONValue = .object([
    "elicitation": .object(["form": .object([:])]),
    "session": .object(["compaction": .object([:])]),
  ])
  /// Whether an error from `session/load` means the native session is gone.
  var isMissingSession: @Sendable (ACPError) -> Bool = { $0.code == ACPError.notFound }
  /// Permission modes fixed when the process starts, for runtimes that take
  /// them as a launch flag rather than over ACP.
  var launchPermissions: [SessionOption] = []
  /// The one of them this process was started with.
  var launchedPermission: String?
  /// The permission is the launch flag alone. The modes the agent reports
  /// over ACP describe something else (Antigravity says `default` under
  /// `--dangerously-skip-permissions`), so they are not taken.
  var permissionFixedAtLaunch = false
  /// Told its sign-in when it answers "authentication required" (Antigravity).
  var signIn: ACPSignIn?
  /// Answers a request the agent makes that ACP does not define; nil to
  /// refuse it.
  var handleRequest: (@Sendable (String, JSONValue) async throws -> JSONValue)?
  /// Receives a notification the agent sends that ACP does not define.
  var handleNotification: (@Sendable (String, JSONValue) async -> Void)?
  /// How a message reaches a turn while it runs.
  var steering: ACPSteering = .sessionSteering
  /// The runtime says nothing when a turn it started by itself ends, so one
  /// ends after `ACPState.quietEnd` without output.
  var ownTurnsEndQuietly = false
  /// The runtime ends every reply with a `usage_update`, also one it started
  /// by itself (Antigravity, woken by a finished background command).
  var repliesEndWithUsage = false
  /// The runtime lists its models in the order to show them, so they are not
  /// put newest first (Pi Durable: the person's list from its settings, whose
  /// first model is a new chat's).
  var ordersModels = false
  /// Where the process's standard error goes.
  var logFile: URL?
  /// The Woven MCP and instructions for the native session.
  var tools: ToolAccess?

  /// The name Woven gives itself to an agent.
  static let clientName = wovenClientName
}

/// The ACP extension a runtime takes mid-turn input through.
enum ACPSteering: Sendable {
  /// `_session/steering`, the ACP steering extension (Codex, Claude Code, Pi Durable).
  case sessionSteering
  /// Grok Build's `_x.ai/interject`, which takes text only.
  case interject
  /// Another `session/prompt` while the turn's is open, which Antigravity
  /// takes into the running turn. The turn ends when the last one returns.
  case prompt
}

/// A runtime spoken to over ACP, one process per session.
struct ACPRuntime: Runtime {
  let kind: RuntimeKind
  let profile: @Sendable (RuntimeStart) async throws -> ACPProfile
  let statusCheck: @Sendable () async -> RuntimeStatus
  let installer: @Sendable () async throws -> Void
  /// Removes a session opened only to read what the runtime offers from the
  /// runtime's own history, once it has ended; nil for one that keeps none
  /// before a first turn.
  var forget: (@Sendable (_ nativeHandle: String, _ directory: String) async -> Void)?

  func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    try await ACPSession.open(profile: try await profile(start), start: start)
  }

  func discard(_ session: any RuntimeSession) async {
    await session.stop()
    if let forget, let session = session as? ACPSession { await forget(session.nativeHandle, session.directory) }
  }

  func status() async -> RuntimeStatus { await statusCheck() }
  func install() async throws { try await installer() }
}

/// JSON-RPC over one child process: requests with replies, and everything
/// else the agent sends handed to `receive`. Messages are handled one at a
/// time in the order the agent wrote them, replies included: a reply is only
/// returned once every message before it has been received, so a turn never
/// ends before its last update, and a resumed session's replay is over
/// before `session/load` returns.
actor ACPConnection {
  enum Incoming: Sendable {
    case notification(method: String, params: JSONValue)
    case request(id: JSONValue, method: String, params: JSONValue)
  }

  private let child: ChildProcess
  private var nextID = 0
  private var pending: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
  /// Requests written by `send` whose reply no one waits for yet, and the
  /// replies that came before anyone did.
  private var unclaimed: Set<Int> = []
  private var early: [Int: Result<JSONValue, any Error>] = [:]
  private var closed = false

  init(child: ChildProcess) {
    self.child = child
  }

  func start(receive: @escaping @Sendable (Incoming) async -> Void, ended: @escaping @Sendable () async -> Void) {
    let lines = child.lines
    Task {
      for await line in lines { await self.handle(line, receive: receive) }
      self.ended()
      await ended()
    }
  }

  func request(_ method: String, _ params: JSONValue, timeout: Duration? = nil) async throws -> JSONValue {
    if closed { throw RuntimeError.failed("The runtime's process has ended.") }
    nextID += 1
    let id = nextID
    let message = JSONValue.object(["jsonrpc": .string("2.0"), "id": .integer(Int64(id)), "method": .string(method), "params": params])
    return try await withCheckedThrowingContinuation { continuation in
      pending[id] = continuation
      if let timeout {
        Task {
          try? await Task.sleep(for: timeout)
          self.pending.removeValue(forKey: id)?.resume(throwing: RuntimeError.failed("The runtime did not answer in time."))
        }
      }
      child.send(Self.text(message))
    }
  }

  /// Writes a request at once, so what is written after it reaches the agent
  /// after it, and returns its ID for `reply`.
  func send(_ method: String, _ params: JSONValue) -> Int {
    nextID += 1
    let id = nextID
    if closed {
      early[id] = .failure(RuntimeError.failed("The runtime's process has ended."))
    } else {
      unclaimed.insert(id)
      child.send(Self.text(.object(["jsonrpc": .string("2.0"), "id": .integer(Int64(id)), "method": .string(method), "params": params])))
    }
    return id
  }

  /// The reply to a request `send` wrote.
  func reply(_ id: Int) async throws -> JSONValue {
    if let result = early.removeValue(forKey: id) { return try result.get() }
    unclaimed.remove(id)
    return try await withCheckedThrowingContinuation { pending[id] = $0 }
  }

  func notify(_ method: String, _ params: JSONValue) {
    child.send(Self.text(.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": params])))
  }

  func respond(_ id: JSONValue, result: JSONValue) {
    child.send(Self.text(.object(["jsonrpc": .string("2.0"), "id": id, "result": result])))
  }

  func respond(_ id: JSONValue, error message: String, code: Int = -32603) {
    child.send(Self.text(.object(["jsonrpc": .string("2.0"), "id": id,
                                  "error": .object(["code": .integer(Int64(code)), "message": .string(message)])])))
  }

  var hasRequests: Bool { !pending.isEmpty || !unclaimed.isEmpty }
  var isClosed: Bool { closed }

  func stop() async {
    await child.stop()
  }

  private func handle(_ line: String, receive: @Sendable (Incoming) async -> Void) async {
    guard let message = try? Wire.decoder.decode(JSONValue.self, from: Data(line.utf8)), case .object(let body) = message else { return }
    let method = body["method"]?.string
    let params = body["params"] ?? .object([:])
    if let method {
      if let id = body["id"], id != .null {
        await receive(.request(id: id, method: method, params: params))
      } else {
        await receive(.notification(method: method, params: params))
      }
      return
    }
    guard let id = body["id"]?.int else { return }
    let result: Result<JSONValue, any Error>
    if case .object(let error)? = body["error"] {
      var text = error["message"]?.string ?? "The runtime failed."
      if let detail = error["data"]?["message"]?.string ?? error["data"]?["details"]?.string, !text.contains(detail) {
        text += ": " + detail
      }
      result = .failure(ACPError(code: error["code"]?.int ?? -32603, message: text))
    } else {
      result = .success(body["result"] ?? .null)
    }
    if let continuation = pending.removeValue(forKey: id) {
      continuation.resume(with: result)
    } else if unclaimed.remove(id) != nil {
      early[id] = result
    }
  }

  private func ended() {
    closed = true
    for continuation in pending.values { continuation.resume(throwing: RuntimeError.failed("The runtime's process ended.")) }
    pending.removeAll()
    for id in unclaimed { early[id] = .failure(RuntimeError.failed("The runtime's process ended.")) }
    unclaimed.removeAll()
  }

  private static func text(_ value: JSONValue) -> String {
    (try? String(decoding: Wire.encoder.encode(value), as: UTF8.self)) ?? "{}"
  }
}

/// One ACP native session and its process, kept alive between turns.
final class ACPSession: UpdatableSession, @unchecked Sendable {
  let nativeHandle: String
  /// Where it works.
  let directory: String
  let events: AsyncStream<RuntimeEvent>
  private let emit: AsyncStream<RuntimeEvent>.Continuation
  private let connection: ACPConnection
  private let profile: ACPProfile
  private let state: ACPState
  private let files: RuntimeFiles?
  private let children: RuntimeChildren?

  var outdated: Bool { files != profile.launchFiles?() }

  func idleForUpdate() async -> Bool {
    guard let children, await children.idle() else { return false }
    if profile.kind == .piDurable {
      let result = try? await connection.request("woven/idle", .object(["sessionId": .string(nativeHandle)]), timeout: .seconds(2))
      guard result?.bool == true else { return false }
    }
    guard await !connection.hasRequests else { return false }
    return await state.idleForUpdate
  }

  var configuration: SessionConfiguration {
    get async { await state.configuration }
  }

  private init(files: RuntimeFiles?, children: RuntimeChildren?, nativeHandle: String, directory: String, connection: ACPConnection, profile: ACPProfile, state: ACPState,
               events: AsyncStream<RuntimeEvent>, emit: AsyncStream<RuntimeEvent>.Continuation) {
    self.files = files
    self.children = children
    self.nativeHandle = nativeHandle
    self.directory = directory
    self.connection = connection
    self.profile = profile
    self.state = state
    self.events = events
    self.emit = emit
  }

  static func open(profile: ACPProfile, start: RuntimeStart) async throws -> ACPSession {
    let files = profile.launchFiles?()
    let child = try ChildProcess(executable: profile.executable, arguments: profile.arguments, directory: start.directory,
                                 environment: profile.environment, logFile: profile.logFile)
    let connection = ACPConnection(child: child)
    let (events, emit) = AsyncStream<RuntimeEvent>.makeStream()
    let state = ACPState(connection: connection, profile: profile, emit: emit, directory: start.directory)
    // Everything the agent says goes through `state`, in order, from the start.
    await connection.start(receive: { await state.receive($0) }, ended: { await state.processEnded() })
    // Stopping the process past the limit fails the request it is stuck on.
    let limit = start.openLimit.map { limit in
      Task {
        try await Task.sleep(for: limit)
        await connection.stop()
      }
    }
    defer { limit?.cancel() }
    do {
      let initialized = try await connection.request("initialize", .object([
        "protocolVersion": .integer(Int64(profile.protocolVersion)),
        "clientCapabilities": profile.clientCapabilities,
        "clientInfo": .object(["name": .string(ACPProfile.clientName), "version": .string("1")]),
      ]))
      // The Woven MCP as a stdio server, and Woven's instructions as ACP's
      // system prompt addition, or Grok's rules where that is not offered.
      var sessionParams: [String: JSONValue] = [
        "cwd": .string(start.directory), "mcpServers": .array(profile.tools?.acpServers ?? []),
      ]
      let capabilities = initialized["agentCapabilities"]
      if capabilities?["sessionCapabilities"]?["options"]?.objectValue != nil, !start.choices.isEmpty {
        let options = await state.initialOptions(start.choices, reportsSignIn: capabilities?["auth"]?["status"] != nil)
        if !options.isEmpty { sessionParams["configOptions"] = .array(options) }
      }
      if let instructions = profile.tools?.instructions {
        if initialized["agentCapabilities"]?["sessionCapabilities"]?["systemPrompt"] != nil {
          sessionParams["systemPrompt"] = .object(["mode": .string("append"),
                                                   "content": .array([.object(["type": .string("text"), "text": .string(instructions)])])])
        } else if initialized["agentCapabilities"]?["_meta"]?["antigravity"]?["systemPrompt"]?["append"]?.bool == true {
          sessionParams["_meta"] = .object(["antigravity": .object(["systemPrompt": .object(["append": .string(instructions)])])])
        } else if profile.kind == .grokBuild {
          sessionParams["_meta"] = .object(["rules": .string(instructions)])
        }
      }
      // Claude Code's thinking often streams no text. Its adapter passes on
      // the frames that count the thinking as it goes, so the turn shows it.
      if profile.kind == .claudeCode {
        sessionParams["_meta"] = .object(["claudeCode": .object(["emitRawSDKMessages": .array([
          .object(["type": .string("system"), "subtype": .string("thinking_tokens")]),
        ])])])
      }
      let parameters = sessionParams
      @Sendable func establish() async throws -> String {
        if let existing = start.nativeHandle {
          guard initialized["agentCapabilities"]?["loadSession"]?.bool == true else {
            throw RuntimeError.failed("\(profile.kind.rawValue) cannot resume a session.")
          }
          await state.setReplaying(true)
          do {
            var params = parameters
            params["sessionId"] = .string(existing)
            let loaded = try await connection.request("session/load", .object(params))
            await state.setReplaying(false)
            if let returned = loaded["sessionId"]?.string, returned != existing {
              throw RuntimeError.failed("The adapter resumed a different session.")
            }
            await state.capture(loaded)
          } catch let error as ACPError where profile.isMissingSession(error) {
            throw RuntimeError.nativeSessionGone
          } catch {
            await state.setReplaying(false)
            throw error
          }
          return existing
        }
        let created = try await connection.request("session/new", .object(parameters))
        guard let id = created["sessionId"]?.string, !id.isEmpty else {
          throw RuntimeError.failed("\(profile.kind.rawValue) did not start a session.")
        }
        await state.capture(created)
        return id
      }
      let handle: String
      do {
        handle = try await establish()
      } catch let error as ACPError where error.code == ACPError.authRequired && profile.signIn != nil {
        // It keeps the sign-in it was last told to use; until it is told one,
        // it asks for one.
        guard let signIn = profile.signIn, await signIn.isSignedIn() else {
          throw RuntimeError.failed("\(profile.signIn?.name ?? profile.kind.rawValue) is not signed in on this machine.")
        }
        // Should the sign-in be gone by now, it opens a browser and waits:
        // it is stopped instead.
        let waiting = Task {
          try await Task.sleep(for: .seconds(30))
          await connection.stop()
        }
        do {
          _ = try await connection.request("authenticate", .object(["methodId": .string(signIn.method)]))
          waiting.cancel()
        } catch {
          waiting.cancel()
          throw RuntimeError.failed("\(signIn.name) did not take its sign-in on this machine. Sign in again in Settings.")
        }
        handle = try await establish()
      }
      await state.setSession(handle)
      let children = files == nil ? nil : await RuntimeChildren(child.pid)
      let session = ACPSession(files: files, children: children, nativeHandle: handle, directory: start.directory, connection: connection, profile: profile, state: state,
                               events: events, emit: emit)
      if !start.choices.isEmpty { _ = try? await session.configure(start.choices) }
      return session
    } catch {
      await connection.stop()
      throw error
    }
  }

  func send(_ turn: Turn) async throws {
    try await state.prompt(turn)
  }

  func steer(_ turn: Turn) async throws -> Bool {
    try await state.steer(turn)
  }

  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration {
    try await state.configure(choices)
  }

  func answer(promptID: String, with answer: PromptAnswer) async throws {
    try await state.answer(promptID: promptID, with: answer)
  }

  func interrupt() async throws {
    await state.cancel()
  }

  func stop() async {
    await state.cancel()
    await connection.stop()
  }
}

/// The state of one ACP session: its configuration, the turn in progress
/// and what the agent is waiting on. Every message from the agent is handled
/// here in the order it arrived.
actor ACPState {
  private let connection: ACPConnection
  private let profile: ACPProfile
  private let emit: AsyncStream<RuntimeEvent>.Continuation
  private let directory: String
  private var sessionID: String?
  private var replaying = false
  private(set) var configuration = SessionConfiguration()

  /// How each setting is changed: an ACP config option, or the older method.
  private var modelOption: String?
  private var thinkingOption: String?
  private var permissionOption: String?
  private var usesSetModel = false
  private var usesSetMode = false
  /// How the speed is changed: one option whose values are the speeds, or a
  /// switch per faster speed (Fast mode, Ultrafast mode), by option id.
  private var speedOption: String?
  private var speedSwitches: Set<String> = []
  /// The speed options last reported, and whether the sign-in's speeds are a
  /// subscription's: Codex offers them on a ChatGPT account, and none on an
  /// API key, a gateway or another provider's account, which pay for a
  /// faster speed outside any plan. Until Codex says which (nil), they are
  /// offered; Pi Durable offers only a subscription's.
  private var speedOptions: [JSONValue] = []
  private var subscriptionSignIn: Bool?
  /// Speeds asked for while Codex has not said its sign-in, waiting for it.
  private var signInWaiters: [CheckedContinuation<Void, Never>] = []

  // Presentation closes unfinished tools at a turn boundary. Only the
  // runtime's own terminal report makes them safe to retire.
  private var outstanding = Set<String>()
  private var threadActive = false
  private var receiving = false
  var idleForUpdate: Bool {
    !receiving && !threadActive && !turnRunning && !ownTurn && tools.isEmpty && waiting.isEmpty && outstanding.isEmpty
  }

  private var turnRunning = false
  /// The `session/prompt` requests the running turn has open, and which turn
  /// they belong to: a steer sent as a prompt is one more.
  private var openPrompts = 0
  private var promptGeneration = 0
  /// A steer's prompt the agent refused while the turn's went on: the turn
  /// ends with it.
  private var refusedSteer: (any Error)?
  /// Stop was sent; a message that comes now starts the next turn.
  private var stopping = false
  /// The agent works on a turn it started by itself, with no `session/prompt` open.
  private var ownTurn = false
  private var lastOutput = ContinuousClock.now
  private var turnNumber = 0
  private var tools: [String: ToolCall] = [:]
  /// The calls and compactions that have ended. A report about one after its
  /// end adds facts to a call already saved: Claude Code's adapter sends a
  /// compaction's token counts after its `completed`, with no status. It
  /// neither opens a call again nor starts a turn.
  private var finished: Set<String> = []
  private var thinkingID: String?
  private var thinkingCount = 0
  private var planID: String?
  /// What the agent waits on, by prompt id: a permission request's options,
  /// or a form's fields.
  private enum Waiting {
    case permission(id: JSONValue, options: [PromptOption])
    case form(id: JSONValue, fields: [PromptField])
    case appAccess(id: JSONValue, options: [PromptOption])

    var requestID: JSONValue {
      switch self {
      case .permission(let id, _), .form(let id, _), .appAccess(let id, _): id
      }
    }

    var cancellation: JSONValue {
      switch self {
      case .permission: .object(["outcome": .object(["outcome": .string("cancelled")])])
      case .form, .appAccess: .object(["action": .string("cancel")])
      }
    }
  }

  private var waiting: [String: Waiting] = [:]

  init(connection: ACPConnection, profile: ACPProfile, emit: AsyncStream<RuntimeEvent>.Continuation, directory: String) {
    self.connection = connection
    self.profile = profile
    self.emit = emit
    self.directory = directory
    if !profile.launchPermissions.isEmpty {
      configuration.permissionModes = profile.launchPermissions
      configuration.permission = profile.launchedPermission
    }
  }

  func setSession(_ id: String) { sessionID = id }
  func setReplaying(_ value: Bool) { replaying = value }

  // MARK: Turns

  func prompt(_ turn: Turn) async throws {
    guard let sessionID else { throw RuntimeError.failed("The session is not open.") }
    guard !turnRunning else { throw RuntimeError.failed("A turn is already running.") }
    let blocks = try Self.blocks(turn)
    turnRunning = true
    // A prompt sent during a turn the agent started itself takes that turn
    // over: its reply ends it.
    if ownTurn { ownTurn = false } else { turnNumber += 1 }
    await sendPrompt(blocks, in: sessionID)
  }

  /// Writes a `session/prompt` for the running turn before anything sent
  /// after it, such as Stop. The turn ends when the last one open returns.
  private func sendPrompt(_ blocks: [JSONValue], in sessionID: String) async {
    openPrompts += 1
    let generation = promptGeneration
    let connection = connection
    let id = await connection.send("session/prompt", .object(["sessionId": .string(sessionID), "prompt": .array(blocks)]))
    Task {
      let result: Result<JSONValue, any Error>
      do {
        result = .success(try await connection.reply(id))
      } catch {
        result = .failure(error)
      }
      self.promptReturned(result, generation: generation)
    }
  }

  private func promptReturned(_ result: Result<JSONValue, any Error>, generation: Int) {
    guard generation == promptGeneration else { return }
    openPrompts -= 1
    guard openPrompts <= 0 else {
      if case .failure(let error) = result { refusedSteer = error }
      return
    }
    if case .success = result, let refusedSteer { promptEnded(.failure(refusedSteer)) } else { promptEnded(result) }
  }

  /// Hands the running turn a message. The turn's own `session/prompt` goes
  /// on and ends once, with the message's work in it.
  /// A turn the agent started itself is steered the same way; when the
  /// agent has no prompt turn to put it in, it is sent as a prompt, which the
  /// agent takes into the work it is doing.
  func steer(_ turn: Turn) async throws -> Bool {
    guard let sessionID, turnRunning || ownTurn else { return false }
    let taken: Bool
    switch profile.steering {
    case .prompt where !turnRunning || stopping:
      taken = false
    case .prompt:
      await sendPrompt(try Self.blocks(turn), in: sessionID)
      taken = true
    case .interject where !turnRunning:
      // Grok takes an interjection even after its own turn ended, which it
      // does not report, so the message would reach no turn. As a prompt it
      // starts one, or joins the work it is doing.
      taken = false
    case .interject:
      _ = try await connection.request("_x.ai/interject", .object([
        "sessionId": .string(sessionID), "text": .string(Self.textWithFiles(turn)),
      ]))
      taken = true
    case .sessionSteering:
      // `promptRequired`: when the turn has just ended, the agent takes
      // nothing, rather than starting a turn of its own.
      let reply = try await connection.request("_session/steering", .object([
        "sessionId": .string(sessionID), "prompt": .array(try Self.blocks(turn)),
        "_meta": .object(["steering": .object(["idleBehavior": .string("promptRequired")])]),
      ]))
      switch reply["outcome"]?.string {
      case "injected": taken = true
      case "promptRequired": taken = false
      default: throw RuntimeError.failed("\(profile.kind.rawValue) did not take the message.")
      }
    }
    guard !taken, ownTurn, !turnRunning else { return taken }
    try await prompt(turn)
    return true
  }

  /// Output with no prompt open: the agent started a turn by itself.
  private func output() {
    lastOutput = .now
    guard !turnRunning, !ownTurn else { return }
    ownTurn = true
    turnNumber += 1
    let quiet = profile.ownTurnsEndQuietly ? Self.quietEnd : Self.missedEnd
    Task {
      while true {
        try? await Task.sleep(for: quiet)
        guard self.ownTurn else { return }
        if self.quietFor(quiet) { return self.endOwnTurn() }
      }
    }
  }

  /// A turn the agent started by itself ends after this long without output
  /// when the runtime gives no end report.
  static let quietEnd: Duration = .seconds(3)
  /// For a runtime that does report the end, the same happens after this long,
  /// and only with no tool call open and no question waiting, in case the
  /// report never comes (output after a prompt's reply, with nothing after it).
  static let missedEnd: Duration = .seconds(120)

  private func quietFor(_ quiet: Duration) -> Bool {
    guard ContinuousClock.now - lastOutput >= quiet else { return false }
    return profile.ownTurnsEndQuietly
      || waiting.isEmpty && !tools.values.contains { $0.kind != .thinking && $0.kind != .plan }
  }

  /// The agent's own turn ended: it is closed like a prompt's.
  private func endOwnTurn() {
    guard ownTurn, !turnRunning else { return }
    ownTurn = false
    closeActivity()
    emit.yield(.turnFinished(failure: nil))
  }

  /// Ends whatever a turn left open.
  private func closeActivity() {
    endActivity(planToo: true)
    for (callID, var call) in tools {
      if call.output == nil { call.failed = true }
      emit.yield(.tool(callID: callID, call: call, finished: true))
    }
    tools.removeAll()
    withdrawPermissions()
    emit.yield(.messageFinished)
  }

  private func promptEnded(_ result: Result<JSONValue, any Error>) {
    guard turnRunning else { return }
    turnRunning = false
    openPrompts = 0
    promptGeneration += 1
    refusedSteer = nil
    stopping = false
    closeActivity()
    switch result {
    case .success(let value):
      let reason = value["stopReason"]?.string ?? "end_turn"
      let failure: String? = switch reason {
      case "max_tokens": "The reply reached its length limit."
      case "max_turn_requests": "The turn reached its limit of model requests."
      case "refusal": "The model declined to answer."
      default: nil
      }
      emit.yield(.turnFinished(failure: failure))
    case .failure(let error as ACPError) where profile.isMissingSession(error):
      emit.yield(.nativeSessionGone)
    case .failure(let error):
      emit.yield(.turnFinished(failure: "\(error)"))
    }
  }

  func cancel() async {
    withdrawPermissions()
    guard let sessionID, turnRunning || ownTurn else { return }
    stopping = turnRunning
    await connection.notify("session/cancel", .object(["sessionId": .string(sessionID)]))
    endOwnTurn()
  }

  func answer(promptID: String, with answer: PromptAnswer) async throws {
    guard let request = waiting[promptID] else { throw RuntimeError.failed("Nothing is waiting for that answer.") }
    let result: JSONValue
    switch (request, answer) {
    case (.permission(_, let options), .option(let optionID)):
      guard options.contains(where: { $0.id == optionID }) else { throw RuntimeError.failed("That is not one of the answers offered.") }
      result = .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(optionID)])])
    case (.permission, .declined):
      result = request.cancellation
    case (.appAccess(_, let options), .option(let scope)):
      guard options.contains(where: { $0.id == scope }) else { throw RuntimeError.failed("That is not one of the answers offered.") }
      var response: [String: JSONValue] = ["action": .string("accept"), "content": .object(["approval": .string(scope)])]
      if scope == "session" || scope == "always" { response["_meta"] = .object(["persist": .string(scope)]) }
      result = .object(response)
    case (.form(_, let fields), .values(let values)):
      try PromptForms.check(values, against: fields)
      result = .object(["action": .string("accept"), "content": .object(values)])
    case (.form(_, let fields), .option(let value)) where fields.count == 1,
         (.form(_, let fields), .text(let value)) where fields.count == 1:
      try PromptForms.check([fields[0].id: .string(value)], against: fields)
      result = .object(["action": .string("accept"), "content": .object([fields[0].id: .string(value)])])
    case (.form, .declined), (.appAccess, .declined):
      result = .object(["action": .string("decline")])
    default:
      throw RuntimeError.failed("That answer does not fit what was asked.")
    }
    waiting[promptID] = nil
    await connection.respond(request.requestID, result: result)
    emit.yield(.promptResolved(id: promptID))
  }

  private func withdrawPermissions() {
    let open = waiting
    waiting.removeAll()
    for (promptID, request) in open {
      Task { await connection.respond(request.requestID, result: request.cancellation) }
      emit.yield(.promptResolved(id: promptID))
    }
  }

  func processEnded() {
    if turnRunning { promptEnded(.failure(RuntimeError.failed("The runtime's process ended during the turn."))) }
    endOwnTurn()
    emit.yield(.exited)
    emit.finish()
  }

  // MARK: Configuration

  /// ACP setup takes the same option ids as a live change, in order. The
  /// adapter checks each against the options left by the previous one.
  func initialOptions(_ choices: SessionChoices, reportsSignIn: Bool) async -> [JSONValue] {
    var options: [JSONValue] = []
    func add(_ id: String, _ value: String?) {
      if let value { options.append(.object(["configId": .string(id), "value": .string(value)])) }
    }
    add("model", choices.model)
    switch profile.kind {
    case .codex:
      add("reasoning_effort", choices.thinking)
      add("mode", choices.permission)
      if let speed = choices.speed {
        if speed == Self.standardSpeed.id {
          add("fast-mode", "off")
          add("ultrafast-mode", "off")
        } else if speed == "fast-mode" || speed == "ultrafast-mode" {
          if reportsSignIn { await signInSaid() }
          if subscriptionSignIn == true { add(speed, "on") }
        }
      }
    case .claudeCode:
      add("effort", choices.thinking)
      add("mode", choices.permission)
    case .piDurable:
      add("thinking", choices.thinking)
      add("speed", choices.speed)
    default: break
    }
    return options
  }

  /// Applies each choice on its own, model first, so one the agent refuses
  /// leaves the others applied, as the saved ones are when a session opens.
  /// Then the first refusal is thrown; a permission mode it takes only at
  /// start is said only when nothing else was refused.
  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration {
    guard let sessionID else { throw RuntimeError.failed("The session is not open.") }
    var refusals: [any Error] = []
    if let model = choices.model, model != configuration.model {
      do { try await setModel(model, in: sessionID) } catch { refusals.append(error) }
    }
    if let thinking = choices.thinking, thinking != configuration.thinking {
      do { try await setThinking(thinking, in: sessionID) } catch { refusals.append(error) }
    }
    if let permission = choices.permission, permission != configuration.permission {
      do { try await setPermission(permission, in: sessionID) } catch { refusals.append(error) }
    }
    if let speed = choices.speed, speed != configuration.speed {
      do { try await setSpeed(speed, in: sessionID) } catch { refusals.append(error) }
    }
    let takenAtStart = { (error: any Error) in if case RuntimeError.takenAtStart = error { true } else { false } }
    if let refusal = refusals.first(where: { !takenAtStart($0) }) ?? refusals.first { throw refusal }
    return configuration
  }

  private func setModel(_ model: String, in sessionID: String) async throws {
    if let id = modelOption {
      capture(try await connection.request("session/set_config_option", .object([
        "sessionId": .string(sessionID), "configId": .string(id), "value": .string(model)])))
    } else if usesSetModel {
      capture(try await connection.request("session/set_model", .object(["sessionId": .string(sessionID), "modelId": .string(model)])))
      configuration.model = model
    } else {
      throw RuntimeError.failed("\(profile.kind.rawValue) does not let the model be chosen.")
    }
  }

  private func setThinking(_ thinking: String, in sessionID: String) async throws {
    guard let id = thinkingOption else { throw RuntimeError.failed("This model has no thinking levels to choose from.") }
    capture(try await connection.request("session/set_config_option", .object([
      "sessionId": .string(sessionID), "configId": .string(id), "value": .string(thinking)])))
  }

  private func setPermission(_ permission: String, in sessionID: String) async throws {
    if let id = permissionOption {
      capture(try await connection.request("session/set_config_option", .object([
        "sessionId": .string(sessionID), "configId": .string(id), "value": .string(permission)])))
    } else if usesSetMode {
      capture(try await connection.request("session/set_mode", .object(["sessionId": .string(sessionID), "modeId": .string(permission)])))
      configuration.permission = permission
    } else if profile.launchPermissions.contains(where: { $0.id == permission }) {
      throw RuntimeError.takenAtStart
    } else {
      throw RuntimeError.failed("\(profile.kind.rawValue) has no permission modes to choose from.")
    }
  }

  /// Sets the speed when the model offers it; another is left alone. A
  /// switch's speed turns it on, which turns any other off; the standard
  /// speed turns off those that are on.
  private func setSpeed(_ speed: String, in sessionID: String) async throws {
    await signInSaid()
    guard configuration.speeds.contains(where: { $0.id == speed }) else { return }
    func set(_ id: String, _ value: JSONValue) async throws {
      capture(try await connection.request("session/set_config_option", .object([
        "sessionId": .string(sessionID), "configId": .string(id), "value": value])))
    }
    if let id = speedOption { return try await set(id, .string(speed)) }
    if speedSwitches.contains(speed) { return try await set(speed, .string("on")) }
    if let id = configuration.speed, speedSwitches.contains(id) { try await set(id, .string("off")) }
  }

  /// Returns once Codex has said its sign-in, which it does just after it
  /// starts, or after 10 seconds without a word, so a speed given as it
  /// opens is checked against the sign-in's own speeds where it says in time.
  private func signInSaid() async {
    guard subscriptionSignIn == nil, profile.kind == .codex else { return }
    let timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(10))
      await self?.signInHeard()
    }
    await withCheckedContinuation { signInWaiters.append($0) }
    timeout.cancel()
  }

  private func signInHeard() {
    let waiters = signInWaiters
    signInWaiters = []
    for waiter in waiters { waiter.resume() }
  }

  /// The runtimes whose speeds come with a subscription: Codex's and Pi
  /// Durable's ChatGPT tiers, which the account's model catalog lists for
  /// each model its plan includes them on. Another runtime's speed options
  /// (Claude Code's Fast mode, billed as extra usage) are not offered.
  static let speedRuntimes: Set<RuntimeKind> = [.codex, .piDurable]

  /// The speed and speeds the `speed` options say. An option whose values
  /// are speeds gives them as they are. Otherwise each switch adds its own
  /// speed after the standard one, and the speed is the switch that is on.
  static func speeds(_ options: [JSONValue]) -> (speed: String?, speeds: [SessionOption], select: String?, switches: Set<String>) {
    let isSwitch = { (option: JSONValue) in Set(choices(option["options"]).map(\.id)) == ["off", "on"] }
    if let select = options.first(where: { !isSwitch($0) }), let id = select["id"]?.string {
      let speeds = choices(select["options"])
      return speeds.count > 1 ? (select["currentValue"]?.string, speeds, id, []) : (nil, [], nil, [])
    }
    var speed = standardSpeed.id
    var speeds = [standardSpeed]
    var switches: Set<String> = []
    for option in options {
      guard let id = option["id"]?.string else { continue }
      let on = option["currentValue"]?.string == "on"
      if on { speed = id }
      var name = option["name"]?.string ?? id
      if name.hasSuffix(" mode") { name.removeLast(" mode".count) }
      speeds.append(SessionOption(id: id, name: name, detail: option["description"]?.string))
      switches.insert(id)
    }
    return speeds.count > 1 ? (speed, speeds, nil, switches) : (nil, [], nil, [])
  }

  static let standardSpeed = SessionChoices.standardSpeed

  /// Takes in whatever configuration a response or update carries.
  func capture(_ value: JSONValue) {
    let before = configuration
    if let options = value["configOptions"]?.array {
      modelOption = nil
      thinkingOption = nil
      permissionOption = nil
      speedOptions = []
      for option in options {
        guard let id = option["id"]?.string else { continue }
        let current = option["currentValue"]?.string
        let values = Self.choices(option["options"])
        switch option["category"]?.string ?? id {
        case "model":
          modelOption = id
          configuration.model = current
          configuration.models = profile.ordersModels ? values : ModelOrder.newestFirst(values)
        case "thought_level", "reasoning", "effort", "thinking":
          thinkingOption = id
          configuration.thinking = current
          configuration.thinkingLevels = values
        case "mode", "permission":
          guard !profile.permissionFixedAtLaunch else { continue }
          permissionOption = id
          configuration.permission = current
          configuration.permissionModes = values
        case "speed" where Self.speedRuntimes.contains(profile.kind):
          speedOptions.append(option)
        default: continue
        }
      }
      if thinkingOption == nil {
        configuration.thinking = nil
        configuration.thinkingLevels = []
      }
    }
    (configuration.speed, configuration.speeds, speedOption, speedSwitches) = Self.speeds(subscriptionSignIn != false ? speedOptions : [])
    if modelOption == nil, let models = value["models"], case .array(let available)? = models["availableModels"] {
      usesSetModel = true
      configuration.model = models["currentModelId"]?.string
      let models = available.compactMap { model in
        model["modelId"]?.string.map { SessionOption(id: $0, name: model["name"]?.string ?? $0, detail: model["description"]?.string) }
      }
      configuration.models = profile.ordersModels ? models : ModelOrder.newestFirst(models)
    }
    if permissionOption == nil, !profile.permissionFixedAtLaunch, let modes = value["modes"],
       case .array(let available)? = modes["availableModes"] {
      usesSetMode = true
      configuration.permission = modes["currentModeId"]?.string
      configuration.permissionModes = Self.choices(.array(available), key: "id")
    }
    if permissionOption == nil, !profile.permissionFixedAtLaunch, let current = value["currentModeId"]?.string {
      configuration.permission = current
    }
    if let commands = value["availableCommands"]?.array {
      configuration.commands = commands.compactMap { command in
        command["name"]?.string.map { SessionCommand(name: $0, detail: command["description"]?.string, hint: command["input"]?["hint"]?.string) }
      }
    }
    if configuration != before && sessionID != nil { emit.yield(.configuration(configuration)) }
  }

  // MARK: Messages from the agent

  func receive(_ message: ACPConnection.Incoming) async {
    receiving = true
    defer { receiving = false }
    switch message {
    case .notification("session/update", let params):
      update(params["update"] ?? .null)
    case .notification("$/cancel_request", let params):
      // The agent withdrew a request it made; forget the prompt it became.
      guard let requestID = params["requestId"] ?? params["id"],
            let (promptID, request) = waiting.first(where: { $0.value.requestID == requestID }) else { return }
      waiting[promptID] = nil
      await connection.respond(requestID, result: request.cancellation)
      emit.yield(.promptResolved(id: promptID))
    case .notification("_claude/sdkMessage", let params):
      if params["message"]?["subtype"]?.string == "thinking_tokens" { quietThinking() }
    case .notification("_auth/status_update", let params):
      // Codex's sign-in, as it changes; signed out runs nothing.
      guard let kind = params["authStatus"]?["kind"]?.string else { return }
      subscriptionSignIn = kind == "account" || kind == "none"
      capture(.object([:]))
      signInHeard()
    case .notification(let method, let params):
      await profile.handleNotification?(method, params)
    case .request(let id, "session/request_permission", let params):
      permissionRequest(id: id, params)
    case .request(let id, "elicitation/create", let params):
      await elicitation(id: id, params)
    case .request(let id, let method, let params):
      if let handle = profile.handleRequest {
        do {
          await connection.respond(id, result: try await handle(method, params))
        } catch {
          await connection.respond(id, error: "\(error)")
        }
      } else {
        await connection.respond(id, error: "Woven Matter does not offer \(method).", code: -32601)
      }
    }
  }

  private func update(_ update: JSONValue) {
    guard let kind = update["sessionUpdate"]?.string else { return }
    switch kind {
    case "config_option_update", "current_mode_update", "available_commands_update":
      capture(update)
      return
    case "usage_update":
      // Claude Code reports the cost of a model cycle at its end, also of
      // one it started by itself. The cost itself is counted from its history.
      // Antigravity ends each reply with one; a turn it started by itself
      // ends once it is quiet with nothing open, as one may take several.
      if update["cost"] != nil { endOwnTurn() } else if profile.repliesEndWithUsage, ownTurn { endOwnTurnWhenQuiet() }
      return
    case "session_info_update":
      // Codex says when its thread goes idle.
      if !replaying, let status = update["_meta"]?["codex"]?["threadStatus"]?["type"]?.string {
        threadActive = status == "active"
        if status == "idle" { endOwnTurn() }
      }
      return
    default:
      break
    }
    // A resumed session replays its history; the library already has it.
    guard !replaying else { return }
    if let id = Self.callID(update), finished.contains(id) { return }
    if ["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "plan",
        "compaction_update", "compaction_summary_chunk"].contains(kind) { output() }
    switch kind {
    case "agent_message_chunk":
      guard let text = update["content"]?["text"]?.string else { return }
      endActivity(planToo: false)
      emit.yield(.text(text))
    case "agent_thought_chunk":
      guard let text = update["content"]?["text"]?.string else { return }
      // Only what is new travels; the server keeps the whole.
      emit.yield(.toolOutput(callID: startThinking(), delta: text))
    case "tool_call", "tool_call_update":
      guard let callID = update["toolCallId"]?.string else { return }
      endActivity(planToo: false)
      let before = tools[callID]
      var call = before ?? ToolCall(name: update["kind"]?.string ?? "tool", input: "")
      let streamed = Self.merge(update, into: &call)
      let status = update["status"]?.string
      let finished = status == "completed" || status == "failed"
      if finished { outstanding.remove(callID) } else { outstanding.insert(callID) }
      if status == "failed" { call.failed = true }
      // Streamed output travels as deltas, so a report that only adds output
      // does not resend the call.
      if call != before && (!finished || before == nil && streamed != nil) {
        emit.yield(.tool(callID: callID, call: call, finished: false))
      }
      if let streamed { emit.yield(.toolOutput(callID: callID, delta: streamed)) }
      if finished {
        if call.output == nil { call.output = "" }
        tools[callID] = nil
        self.finished.insert(callID)
        emit.yield(.tool(callID: callID, call: call, finished: true))
      } else {
        tools[callID] = call
      }
    case "compaction_update", "compaction_summary_chunk":
      compaction(update, chunk: kind == "compaction_summary_chunk")
    case "plan":
      let entries = (update["entries"]?.array ?? []).compactMap { entry -> PlanEntry? in
        guard let text = entry["content"]?.string else { return nil }
        let status: PlanEntry.Status = switch entry["status"]?.string {
        case "completed": .completed
        case "in_progress": .inProgress
        default: .pending
        }
        return PlanEntry(text: text, status: status)
      }
      let id = planID ?? "plan-\(turnNumber)"
      planID = id
      let input = (try? String(decoding: Wire.encoder.encode(update["entries"] ?? .array([])), as: UTF8.self)) ?? "[]"
      let call = ToolCall(name: "plan", input: input, output: "", title: "Plan", kind: .plan, plan: entries)
      tools[id] = call
      emit.yield(.tool(callID: id, call: call, finished: false))
    default:
      return
    }
  }

  /// The call or compaction an update is about, by the ID the server keeps
  /// it under. A compaction's ID is the agent's own, kept apart from calls'.
  private static func callID(_ update: JSONValue) -> String? {
    switch update["sessionUpdate"]?.string {
    case "tool_call", "tool_call_update": update["toolCallId"]?.string
    case "compaction_update", "compaction_summary_chunk": update["compactionId"]?.string.map { "compaction-\($0)" }
    default: nil
    }
  }

  /// A context compaction, as ACP reports one: `compaction_update`s patch it
  /// by ID (a status, the whole summary, an error) and
  /// `compaction_summary_chunk`s add to its summary. It shows as a call of
  /// its own, open while it runs, its summary as its output. Its status
  /// always ends (`completed`, `failed`, or `cancelled` when its turn ended
  /// first). A compaction that ends a turn the agent started by itself (Claude
  /// Code compacts a session that has been idle for most of its prompt
  /// cache's hour) ends that turn soon after, as the agent reports nothing
  /// more of it.
  private func compaction(_ update: JSONValue, chunk: Bool) {
    guard let callID = Self.callID(update) else { return }
    endActivity(planToo: false)
    let before = tools[callID]
    var call = before ?? ToolCall(name: "compact", input: "", title: "Compact conversation", kind: .compaction)
    var streamed: String?
    if chunk {
      streamed = update["content"]?["text"]?.string
    } else {
      // Patches: absent leaves the value, null or `[]` clears it.
      if let summary = update["summary"] {
        let text = (summary.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n\n")
        call.output = text.isEmpty ? nil : ToolOutput.capped(text)
      }
      if let error = update["error"]?.string, !error.isEmpty { call.output = ToolOutput.capped(error) }
    }
    let status = chunk ? nil : update["status"]?.string
    let ended = ["completed", "failed", "cancelled"].contains(status ?? "")
    if ended { outstanding.remove(callID) } else { outstanding.insert(callID) }
    if status == "failed" || status == "cancelled" { call.failed = true }
    if status == "cancelled", call.output?.isEmpty ?? true { call.output = "The compaction stopped before it finished." }
    if call != before && (!ended || before == nil) {
      emit.yield(.tool(callID: callID, call: call, finished: false))
    }
    if let streamed { emit.yield(.toolOutput(callID: callID, delta: streamed)) }
    guard ended else {
      tools[callID] = call
      return
    }
    if call.output == nil { call.output = "" }
    tools[callID] = nil
    finished.insert(callID)
    emit.yield(.tool(callID: callID, call: call, finished: true))
    if ownTurn { endOwnTurnWhenQuiet() }
  }

  /// Ends the agent's own turn once it has been quiet for `quietEnd` with
  /// nothing open, rather than `missedEnd`.
  private func endOwnTurnWhenQuiet() {
    Task {
      try? await Task.sleep(for: Self.quietEnd)
      if self.ownTurn, self.quietFor(Self.quietEnd) { self.endOwnTurn() }
    }
  }

  /// The reasoning in progress, started if there is none.
  private func startThinking() -> String {
    if let thinkingID { return thinkingID }
    emit.yield(.messageFinished)
    thinkingCount += 1
    let id = "thinking-\(turnNumber)-\(thinkingCount)"
    thinkingID = id
    let call = ToolCall(name: "thinking", input: "", output: "", title: "Thinking", kind: .thinking)
    tools[id] = call
    emit.yield(.tool(callID: id, call: call, finished: false))
    return id
  }

  /// The agent thinks without text to show: the reasoning is there, empty.
  /// The model thinks only between tool calls, so with one open this is a
  /// subagent's thinking, which its call already stands for.
  private func quietThinking() {
    guard !replaying, !tools.values.contains(where: { $0.kind != .thinking && $0.kind != .plan }) else { return }
    output()
    _ = startThinking()
  }

  /// Ends the reasoning in progress, and the plan when the turn ends.
  private func endActivity(planToo: Bool) {
    if let id = thinkingID, let call = tools.removeValue(forKey: id) {
      emit.yield(.tool(callID: id, call: call, finished: true))
    }
    thinkingID = nil
    if planToo, let id = planID, let call = tools.removeValue(forKey: id) {
      emit.yield(.tool(callID: id, call: call, finished: true))
      planID = nil
    }
  }

  private func permissionRequest(id: JSONValue, _ params: JSONValue) {
    var options = (params["options"]?.array ?? []).compactMap { option -> PromptOption? in
      guard let optionID = option["optionId"]?.string else { return nil }
      return PromptOption(id: optionID, name: option["name"]?.string ?? optionID,
                          allowsOnce: option["kind"]?.string == "allow_once")
    }
    guard !options.isEmpty else {
      Task { await connection.respond(id, result: .object(["outcome": .object(["outcome": .string("cancelled")])])) }
      return
    }
    let promptID = UUID().uuidString.lowercased()
    let call = params["toolCall"]
    var title = call?["title"]?.string ?? "The agent asks for permission."
    // The Mac launcher keeps Computer Use separate from the JavaScript
    // call. codex-acp puts its question and risk warning in rawInput.
    if profile.kind == .codex, let input = call?["rawInput"],
       input["schema"]?["title"]?.string == "Computer Use" || input["serverName"]?.string == "cua_repl" {
      title = input["description"]?.string ?? title
      // Only the person can grant app access. An allowsOnce option also
      // permits a Full Access parent to grant it through answer_session.
      for index in options.indices where options[index].allowsOnce {
        options[index].allowsOnce = false
        options[index].name = "Allow once"
      }
    }
    waiting[promptID] = .permission(id: id, options: options)
    emit.yield(.prompt(Prompt(id: promptID, kind: .approval, text: title, options: options)))
  }

  /// A form the agent asks the person to fill in (MCP-style elicitation).
  /// One the chat cannot show is declined.
  private func elicitation(id: JSONValue, _ params: JSONValue) async {
    guard params["mode"]?.string ?? "form" == "form", let schema = params["requestedSchema"],
          let fields = PromptForms.fields(schema), !fields.isEmpty else {
      await connection.respond(id, result: .object(["action": .string("decline")]))
      return
    }
    let promptID = UUID().uuidString.lowercased()
    let message = params["message"]?.string ?? ""
    // The choice form supported by T3 Code carries the scope in both
    // content and metadata. Never delegate an app form to a parent as
    // an ordinary question, even when its schema is unfamiliar.
    let meta = params["_meta"]
    let app = meta?["app_name"]?.string ?? meta?["appName"]?.string ?? meta?["app"]?.string ?? meta?["target"]?["app"]?.string
    let computer = meta?["connector_id"]?.string == "computer-use" || meta?["connector_name"]?.string == "Computer Use"
    let scopes = ["once", "session", "always"]
    let approval = fields.first { $0.id == "approval" }
    let scopeChoice = approval?.options.contains { scopes.contains($0.id) } == true
    if profile.kind == .codex, computer || scopeChoice || (approval != nil && app != nil) {
      let persist = meta?["persist"]
      let options = (approval?.options ?? []).filter { option in
        guard scopes.contains(option.id) else { return false }
        guard option.id != "once", let persist else { return true }
        return persist.string == option.id || persist.array?.contains(.string(option.id)) == true
      }
      guard fields.count == 1, approval?.kind == .choice, !options.isEmpty else {
        await connection.respond(id, result: .object(["action": .string("decline")]))
        return
      }
      let target = app ?? meta?["tool_params"]?["app_name"]?.string ?? meta?["tool_params"]?["app"]?.string
      var title = message
      if let target, !target.isEmpty, !message.contains(target) { title = "\(target)\n\(message)" }
      if let warning = meta?["subtitle"]?.string, !warning.isEmpty { title += "\n\(warning)" }
      waiting[promptID] = .appAccess(id: id, options: options)
      emit.yield(.prompt(Prompt(id: promptID, kind: .approval, text: title, options: options)))
      return
    }
    waiting[promptID] = .form(id: id, fields: fields)
    emit.yield(.prompt(PromptForms.prompt(id: promptID, message: message, fields: fields)))
  }

  // MARK: Shapes

  private static func choices(_ value: JSONValue?, key: String = "value") -> [SessionOption] {
    var result: [SessionOption] = []
    for option in value?.array ?? [] {
      // Options may come grouped.
      if let group = option["options"]?.array {
        result += choices(.array(group), key: key)
        continue
      }
      guard let id = option[key]?.string ?? option["id"]?.string else { continue }
      result.append(SessionOption(id: id, name: option["name"]?.string ?? id, detail: option["description"]?.string))
    }
    return result
  }

  /// Takes what an update says about a tool call. Returns output streamed
  /// a piece at a time, which is not added to the call.
  ///
  /// A script an agent runs in code mode says so in `_meta`:
  /// `wovenKind: "code"`, its source in `rawInput.code`, and `wovenCalls`, the
  /// tool calls it made so far in order, each `{ name, input, status, error }`
  /// with `input` its arguments (an object, or text when cut short) and
  /// `status` `running`, `ok` or `error` (`cancelled` counts as failed).
  static func merge(_ update: JSONValue, into call: inout ToolCall) -> String? {
    if let title = update["title"]?.string { call.title = title }
    if let kind = update["kind"]?.string {
      call.name = kind
      call.kind = switch kind {
      case "read": .read
      case "edit": .edit
      case "delete": .delete
      case "move": .move
      case "search": .search
      case "execute": .execute
      case "fetch": .fetch
      case "think": .thinking
      default: .other
      }
    }
    if update["_meta"]?["wovenKind"]?.string == "task" { call.kind = .task }
    if let input = update["rawInput"], input != .null { call.input = ToolOutput.capped(text(input)) }
    if update["_meta"]?["wovenKind"]?.string == "code" {
      call.kind = .code
      if let source = update["rawInput"]?["code"]?.string { call.input = ToolOutput.capped(source) }
      if let calls = update["_meta"]?["wovenCalls"]?.array { call.calls = calls.map(codeCall) }
    }
    var parts: [String] = []
    for item in update["content"]?.array ?? [] {
      switch item["type"]?.string {
      case "content":
        if let text = item["content"]?["text"]?.string { parts.append(text) }
      case "diff":
        if let path = item["path"]?.string { parts.append("Edited \(path)") }
      case "terminal":
        if let id = item["terminalId"]?.string { parts.append("Terminal \(id)") }
      default: break
      }
    }
    // Codex streams a command's output in metadata, a piece at a time.
    let streamed = update["_meta"]?["terminal_output_delta"]?["data"]?.string ?? update["_meta"]?["mcp_output_delta"]?["data"]?.string
    if !parts.isEmpty {
      call.output = ToolOutput.capped(parts.joined(separator: "\n\n"))
    } else if let streamed {
      return streamed
    } else if let output = update["rawOutput"], output != .null {
      let readable = ["formatted_output", "aggregated_output", "stdout", "output"].lazy.compactMap { output[$0]?.string }.first
      if let readable { call.output = ToolOutput.capped(readable) } else if call.output?.isEmpty ?? true {
        call.output = ToolOutput.capped(text(output))
      }
    }
    return nil
  }

  /// One tool call a script made, from `_meta.wovenCalls`: its output nil
  /// while it runs, empty once it succeeded, its error once it failed.
  private static func codeCall(_ value: JSONValue) -> ToolCall {
    let input: String = switch value["input"] {
    case .string(let text)?: text
    case let arguments?: CodeCalls.input(arguments)
    case nil: ""
    }
    let status = value["status"]?.string
    let failed = ["error", "failed", "cancelled"].contains(status)
    let output: String? = if failed {
      value["error"]?.string ?? (status == "cancelled" ? "Cancelled." : "Failed.")
    } else if ["ok", "completed"].contains(status) {
      ""
    } else {
      nil
    }
    return ToolCall(name: value["name"]?.string ?? "", input: input, output: output, failed: failed)
  }

  private static func text(_ value: JSONValue) -> String {
    if case .string(let text) = value { return text }
    return (try? String(decoding: Wire.encoder.encode(value), as: UTF8.self)) ?? ""
  }

  /// A turn as ACP content blocks: images inline, text files embedded, other
  /// files linked by path (and named in the text, since some adapters reduce
  /// a link to a mention).
  private static func blocks(_ turn: Turn) throws -> [JSONValue] {
    var files: [JSONValue] = []
    var linked: [String] = []
    for attachment in turn.attachments {
      let uri = attachment.file.absoluteString
      if attachment.mimeType.hasPrefix("image/") {
        let data = try Data(contentsOf: attachment.file)
        files.append(.object(["type": .string("image"), "mimeType": .string(attachment.mimeType),
                              "data": .string(data.base64EncodedString())]))
      } else if attachment.mimeType.hasPrefix("text/"), attachment.size < 1 << 20,
                let text = String(data: try Data(contentsOf: attachment.file), encoding: .utf8) {
        files.append(.object(["type": .string("resource"), "resource": .object([
          "uri": .string(uri), "mimeType": .string(attachment.mimeType), "text": .string(text)])]))
      } else {
        linked.append("\(attachment.name): \(attachment.file.path)")
        files.append(.object(["type": .string("resource_link"), "uri": .string(uri), "name": .string(attachment.name),
                              "mimeType": .string(attachment.mimeType), "size": .integer(attachment.size)]))
      }
    }
    let text = withFiles(turn.text, linked)
    return (text.isEmpty ? [] : [.object(["type": .string("text"), "text": .string(text)])]) + files
  }

  /// A turn as text alone, its files named by path.
  private static func textWithFiles(_ turn: Turn) -> String {
    withFiles(turn.text, turn.attachments.map { "\($0.name): \($0.file.path)" })
  }

  private static func withFiles(_ text: String, _ linked: [String]) -> String {
    guard !linked.isEmpty else { return text }
    return text + (text.isEmpty ? "" : "\n\n") + "Attached files:\n" + linked.map { "- " + $0 }.joined(separator: "\n")
  }
}

