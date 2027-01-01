import Foundation
import Synchronization
import WovenProtocol

/// OpenCode, through its HTTP API on an OpenCode server process this Woven
/// server starts and owns. The process serves every open OpenCode session
/// and ends when the last one stops; it never touches the person's own
/// OpenCode background service. Native sessions stay in OpenCode's storage.
///
/// The permission slot holds OpenCode's primary agents (Build, Plan), and the
/// thinking slot the current model's variants.
public final class OpenCodeRuntime: Runtime {
  public var kind: RuntimeKind { .openCode }
  /// One Woven MCP bridge serves the whole OpenCode process, which names the
  /// native session in each tool call.
  public var sharesToolBridge: Bool { true }

  private let folder: URL
  private let explicitExecutable: URL?
  private let lateness: Duration
  // New opens share the updated server. Existing users retain the old
  // host until each releases it, so another chat's turn is never stopped.
  private let current = Mutex<(RuntimeFiles, OpenCodeHost)?>(nil)

  /// `dataFolder` is the server's; OpenCode's process keeps its state and log
  /// in a folder of its own inside it. `lateness` is how long a call that was
  /// stopped can still ask the person something: its MCP server may not notice.
  public init(dataFolder: URL, executable: URL? = nil, lateness: Duration = .seconds(60)) {
    self.lateness = lateness
    folder = dataFolder.appending(path: "opencode", directoryHint: .isDirectory)
    explicitExecutable = executable
  }

  public func open(_ start: RuntimeStart) async throws -> any RuntimeSession {
    guard let harness else { throw RuntimeError.failed("OpenCode is not in the harness catalog.") }
    let use = try await maintenance.use(harness)
    guard let executable else { throw RuntimeError.failed("OpenCode is not installed.") }
    let files = RuntimeFiles([executable.path])
    let host = current.withLock { current in
      if let current, current.0 == files { return current.1 }
      let host = OpenCodeHost(folder: folder, lateness: lateness)
      current = (files, host)
      return host
    }
    let (client, generation) = try await host.acquire(executable: executable, tools: start.tools, use: use)
    do {
      let handle: String
      if let resumed = start.nativeHandle {
        do {
          try await client.call("GET", "/api/session/" + OpenCodeClient.segment(resumed))
        } catch let error as OpenCodeHTTPError where error.status == 404 || error.status == 400 {
          throw RuntimeError.nativeSessionGone
        }
        handle = resumed
      } else {
        var body: [String: JSONValue] = ["location": .object(["directory": .string(start.directory)])]
        if let agent = start.choices.permission { body["agent"] = .string(agent) }
        if let model = start.choices.model.flatMap({ OpenCodeSession.modelReference($0, variant: start.choices.thinking) }) {
          body["model"] = model
        }
        handle = try await client.call("POST", "/api/session", body: .object(body))["data"]?["id"]?.string ?? ""
        guard !handle.isEmpty else { throw RuntimeError.failed("OpenCode did not create a session.") }
      }
      // Woven's instructions, as one of the session's own instruction entries.
      if let instructions = start.tools?.instructions {
        _ = try? await client.call("PUT", "/api/experimental/session/" + OpenCodeClient.segment(handle) + "/instructions/entries/woven",
                               body: .object(["value": .string(instructions)]))
      }
      let session = OpenCodeSession(handle: handle, directory: start.directory, client: client, host: host,
                                    generation: generation, outdated: { [weak self] in
                                      guard let path = self?.executable?.path else { return false }
                                      return RuntimeFiles([path]) != files
                                    })
      await host.register(session, generation: generation)
      if start.nativeHandle != nil && !start.choices.isEmpty {
        // A saved choice it refuses leaves it as it is; the session still opens.
        if (try? await session.configure(start.choices)) == nil { try await session.reloadConfiguration() }
      } else {
        try await session.reloadConfiguration()
      }
      return session
    } catch {
      await host.release(nil, generation: generation)
      throw error
    }
  }

  /// The session is deleted from OpenCode, which keeps every session it creates.
  public func discard(_ session: any RuntimeSession) async {
    await (session as? OpenCodeSession)?.delete()
    await session.stop()
  }

  public func status() async -> RuntimeStatus {
    guard let harness, let use = try? await maintenance.use(harness) else { return CLIMaintenance.beingChanged(kind, "OpenCode") }
    defer { use.end() }
    guard let executable else {
      return RuntimeStatus(runtime: kind, name: "OpenCode", installed: false, detail: "OpenCode is not installed.")
    }
    let reported = try? await Self.run(executable, ["--version"])
    let version = reported.flatMap { $0.status == 0 ? versionNumber(String(decoding: $0.output, as: UTF8.self), of: harness) : nil }
    // A private server answers, so the person's background service is not started.
    var signedIn: Bool?
    var accounts: [RuntimeAccount] = []
    if let listed = try? await Self.run(executable, ["auth", "list", "--standalone", "--format", "json"], environment: OpenCodeHost(folder: folder).environment()),
       listed.status == 0, case .array(let integrations)? = try? OpenCodeSSEParser.decode(listed.output) {
      signedIn = integrations.contains { !($0["connections"]?.array ?? []).isEmpty }
      // Each saved account, removable one at a time by its integration and credential ids.
      for integration in integrations {
        guard let integrationID = integration["id"]?.string else { continue }
        let integrationName = integration["name"]?.string ?? integrationID
        for connection in integration["connections"]?.array ?? [] {
          let label = connection["label"]?.string
          let method = connection["method"]?.string == "oauth" ? "OAuth" : connection["method"]?.string == "key" ? "API key" : "Saved credential"
          accounts.append(RuntimeAccount(method: method,
                                         name: label == nil || label == integrationName ? integrationName : "\(integrationName) · \(label!)",
                                         credential: connection["id"]?.string.map { "\(integrationID) \($0)" }))
        }
      }
    }
    var status = RuntimeStatus(runtime: kind, name: "OpenCode", installed: true, version: version, signedIn: signedIn, accounts: accounts)
    await maintenance.describe(&status, harness, at: executable.path)
    return status
  }

  public func install() async throws { try await install(RuntimeInstall()) }

  public func install(_ request: RuntimeInstall) async throws {
    guard let harness else { throw RuntimeError.failed("OpenCode is not in the harness catalog.") }
    try await maintenance.carryOut(harness, request)
  }

  private var harness: Harness? { Harness.named(kind) }

  private var maintenance: CLIMaintenance {
    CLIMaintenance().finding { [explicitExecutable] _ in Self.find(explicitExecutable) }
  }

  private var executable: URL? { Self.find(explicitExecutable).map { URL(fileURLWithPath: $0) } }

  /// The explicit path, OpenCode's own install folder, or `opencode` on the search path.
  static func find(_ explicit: URL? = nil) -> String? {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return [explicit, home.appending(path: ".opencode/bin/opencode")].compactMap { $0?.path }
      .first { FileManager.default.isExecutableFile(atPath: $0) } ?? ChildProcess.find("opencode")
  }

  /// Runs a command to its end and returns its exit status and output.
  static func run(_ executable: URL, _ arguments: [String], environment: [String: String] = [:], mergeErrors: Bool = false,
                  timeout: Duration = .seconds(30)) async throws -> (status: Int32, output: Data) {
    let result = await ChildProcess.run(executable.path, arguments, environment: environment, mergeErrors: mergeErrors,
                                        leads: true, timeout: timeout)
    return (result.status, Data(result.output.utf8))
  }
}

// MARK: The server process

/// The one OpenCode server process this runtime owns, and the routing of its
/// event stream to the sessions open on it.
actor OpenCodeHost {
  private struct Server {
    let process: Process
    let children: RuntimeChildren
    let input: Pipe
    let client: OpenCodeClient
    let generation: Int
  }

  private let folder: URL
  private var server: Server?
  /// The Woven MCP, given to the process in its configuration when it starts.
  private var tools: ToolAccess?
  private var starting: Task<Server, any Error>?
  private var generation = 0
  private var users = 0
  private var connected = false
  private var eventTask: Task<Void, Never>?
  private var sessions: [String: OpenCodeSession] = [:]
  /// Child sessions (subagents) by the open session they belong to.
  private var parents: [String: String] = [:]
  /// The tool calls that can be asking through an MCP server, of every
  /// session OpenCode runs.
  private var calls: [String: Call] = [:]
  /// The sessions that were at work when the event stream came back, each
  /// until its next step: they can have calls open it did not tell of.
  private var unsure = Set<String>()
  /// The sessions seen to go on since then, while `unsure` is being read.
  private var movedOn: Set<String>?
  /// Until when a call the stream did not tell of can ask, once stopped.
  private var settled = ContinuousClock.now
  private var recovery: Task<Void, Never>?
  private let lateness: Duration

  private struct Call {
    var session: String
    var directory: String
    /// The tools open in it: its own, or those its script calls.
    var tools: [String]
    var isScript = false
    var stopped: ContinuousClock.Instant?
  }

  init(folder: URL, lateness: Duration = .seconds(60)) {
    self.folder = folder
    self.lateness = lateness
  }

  /// The environment OpenCode runs with: its state (service registration,
  /// locks, recent models) in this runtime's own folder.
  nonisolated func environment(password: String? = nil) -> [String: String] {
    var environment = ChildProcess.environment()
    environment["XDG_STATE_HOME"] = folder.appending(path: "state").path
    if let password { environment["OPENCODE_SERVER_PASSWORD"] = password }
    return environment
  }

  /// The running server, started if there is none; the caller is one more
  /// user until it calls `release`. One that starts takes over `use`, the
  /// caller's of OpenCode, until it has ended.
  func acquire(executable: URL, tools: ToolAccess? = nil, use: CLIUpdates.Use? = nil) async throws -> (OpenCodeClient, Int) {
    if let tools { self.tools = tools }
    if let server, starting == nil {
      users += 1
      return (server.client, server.generation)
    }
    let task = starting ?? Task { try await start(executable: executable, use: use) }
    starting = task
    defer { starting = nil }
    let started = try await task.value
    users += 1
    return (started.client, started.generation)
  }

  func idleChildren() async -> Bool { await server?.children.idle() == true }

  func register(_ session: OpenCodeSession, generation: Int) {
    guard generation == server?.generation else {
      session.processExited()
      return
    }
    sessions[session.nativeHandle] = session
  }

  /// One user is done; the process ends when none is left. Its session's
  /// registration goes only if it is still that session's: a newer session
  /// of the same chat (opened while this one stopped) keeps its own. The
  /// generation is the process's, which both share, so it cannot tell.
  func release(_ session: OpenCodeSession?, generation: Int) {
    guard generation == server?.generation else { return }
    if let session, sessions[session.nativeHandle] === session {
      let handle = session.nativeHandle
      sessions[handle] = nil
      parents = parents.filter { $0.value != handle }
    }
    users -= 1
    if users <= 0 { shutDown() }
  }

  private func shutDown() {
    guard let server else { return }
    self.server = nil
    users = 0
    eventTask?.cancel()
    eventTask = nil
    recovery?.cancel()
    // OpenCode's `serve --stdio` ends when its input closes.
    try? server.input.fileHandleForWriting.close()
    let process = server.process
    Task.detached {
      try? await Task.sleep(for: .seconds(5))
      if process.isRunning { process.terminate() }
    }
  }

  private func start(executable: URL, use: CLIUpdates.Use?) async throws -> Server {
    try FileManager.default.createDirectory(at: folder.appending(path: "state"), withIntermediateDirectories: true)
    let log = folder.appending(path: "server.log")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let password = UUID().uuidString + UUID().uuidString
    generation += 1
    let current = generation

    let process = Process()
    process.executableURL = executable
    process.arguments = ["serve", "--stdio", "--hostname", "127.0.0.1", "--port", "0"]
    process.currentDirectoryURL = folder
    var environment = environment(password: password)
    environment["OPENCODE_CONFIG_CONTENT"] = String(decoding: try JSONEncoder().encode(Self.config(tools, inherited: environment["OPENCODE_CONFIG_CONTENT"])), as: UTF8.self)
    process.environment = environment
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    let errors = try FileHandle(forWritingTo: log)
    process.standardError = errors
    process.terminationHandler = { [weak self] _ in
      use?.end()
      Task { await self?.exited(generation: current) }
    }
    defer { try? errors.close() }
    try process.run()

    let address: URL
    do {
      let line = try await Self.firstLine(of: output, process: process)
      guard let url = (try? OpenCodeSSEParser.decode(line))?["url"]?.string.flatMap(URL.init(string:)) else {
        throw RuntimeError.failed("OpenCode's server did not say where it listens.")
      }
      address = url
    } catch {
      try? input.fileHandleForWriting.close()
      process.terminate()
      throw error
    }

    let server = Server(process: process, children: await RuntimeChildren(process.processIdentifier), input: input,
                        client: OpenCodeClient(base: address, password: password), generation: current)
    self.server = server
    connected = false
    calls.removeAll()
    unsure.removeAll()
    movedOn = nil
    eventTask = Task { await self.follow(server.client, generation: current) }
    for _ in 0..<200 where !connected { try await Task.sleep(for: .milliseconds(50)) }
    guard connected else {
      shutDown()
      throw RuntimeError.failed("OpenCode's event stream did not connect.")
    }
    return server
  }

  /// What Woven adds to the person's OpenCode configuration. `inherited` is
  /// what the server was started with, which a start without tools keeps.
  static func config(_ tools: ToolAccess?, inherited: String? = nil) -> JSONValue {
    var config: [String: JSONValue] = [:]
    if tools == nil, let inherited {
      // OpenCode takes comments and trailing commas.
      let decoder = JSONDecoder()
      decoder.allowsJSON5 = true
      config = (try? decoder.decode([String: JSONValue].self, from: Data(inherited.utf8))) ?? [:]
    }
    // The question tool's plugin is off. Denying its permission would not do:
    // an agent's own permissions can allow it again.
    config["plugins"] = .array((config["plugins"]?.array ?? []) + [.string("-opencode.tool.question")])
    if let tools {
      // Under the name `woven`, so scripts call `tools.woven.<tool>(…)` in
      // OpenCode's Code Mode, as Woven's instructions for it say.
      // The MCP gateway's servers follow under their own names.
      func local(_ command: String, _ arguments: [String], _ environment: [String: String]) -> JSONValue {
        .object(["type": .string("local"), "command": .array(([command] + arguments).map(JSONValue.string)),
                 "environment": .object(environment.mapValues(JSONValue.string))])
      }
      var servers: [String: JSONValue] = ["woven": local(tools.command, tools.arguments, tools.environment)]
      for server in tools.servers { servers[server.name] = local(server.command, server.arguments, server.environment) }
      config["mcp"] = .object(servers)
    }
    return .object(config)
  }

  /// Reads the line OpenCode prints when it listens, then keeps draining its output.
  private static func firstLine(of pipe: Pipe, process: Process) async throws -> Data {
    let reader = pipe.fileHandleForReading
    let timeout = Task.detached {
      try await Task.sleep(for: .seconds(30))
      if process.isRunning { process.terminate() }
    }
    defer { timeout.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global().async {
        var buffer = Data()
        while true {
          let chunk = reader.nextData
          if chunk.isEmpty {
            continuation.resume(throwing: RuntimeError.failed("OpenCode's server stopped while starting."))
            return
          }
          buffer.append(chunk)
          if let end = buffer.firstIndex(of: 10) {
            continuation.resume(returning: buffer[..<end])
            break
          }
        }
        while !reader.nextData.isEmpty {}
      }
    }
  }

  /// Follows OpenCode's event stream for the life of the process,
  /// reconnecting when it drops.
  private func follow(_ client: OpenCodeClient, generation: Int) async {
    while !Task.isCancelled, server?.generation == generation {
      do {
        for try await event in try client.events("/api/event") {
          route(event)
        }
      } catch {}
      try? await Task.sleep(for: .milliseconds(250))
    }
  }

  private func route(_ event: JSONValue) {
    let data = event["data"] ?? .null
    let type = event["type"]?.string ?? ""
    if type == "server.connected" {
      if connected, let server { recover(server) }
      connected = true
      return
    }
    if (data["form"] ?? data)["sessionID"]?.string == Self.formSession { return routeMCPForm(event) }
    // OpenCode loads a folder's models, agents and commands after the first
    // request for it, and says so once they are there.
    if ["model.updated", "agent.updated", "command.updated"].contains(type) {
      for session in sessions.values { session.reloadSoon() }
      return
    }
    guard let id = data["sessionID"]?.string ?? data["form"]?["sessionID"]?.string else { return }
    track(type, data, of: id, in: event["location"]?["directory"]?.string ?? "")
    if type == "session.created", let parent = data["parentID"]?.string, let owner = sessions[parent] != nil ? parent : parents[parent] {
      parents[id] = owner
    }
    if let session = sessions[id] {
      session.receive(event, from: id)
    } else if let owner = parents[id], let session = sessions[owner] {
      session.receive(event, from: id)
    }
  }

  /// The session OpenCode files the forms of MCP servers under. They name
  /// their server and folder, and not the session whose tool call asks.
  static let formSession = "global"

  private static let formPath = "/api/session/" + formSession + "/form"

  /// Shows an MCP server's form in the chat that asks. One it cannot show,
  /// or that may be another chat's, is cancelled, so its tool call goes on.
  private func routeMCPForm(_ event: JSONValue) {
    guard event["type"]?.string == "form.created", let form = event["data"]?["form"] else {
      for session in sessions.values { session.receive(event, from: Self.formSession) }
      return
    }
    let directory = event["location"]?["directory"]?.string ?? ""
    if !OpenCodeProjection.formPrompt(form).fields.isEmpty,
       let chat = chatCalling(form["metadata"]?["server"]?.string ?? "", in: directory) {
      chat.receive(event, from: Self.formSession)
    } else {
      withdrawMCPForm(form["id"]?.string ?? "", in: directory)
    }
  }

  /// The chat calling the MCP server `server` in `directory`, itself or by a
  /// subagent, when no other can be the one it asks. OpenCode names a server's
  /// tools `server.tool` in a script and `server_tool` outside one.
  private func chatCalling(_ server: String, in directory: String) -> OpenCodeSession? {
    let now = ContinuousClock.now
    guard movedOn == nil, unsure.isEmpty, now >= settled else { return nil }
    let name = String(server.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") ? $0 : "_" })
    calls = calls.filter { $0.value.stopped.map { now - $0 < lateness } ?? true }
    let asking = calls.values.filter { call in
      call.directory == directory && call.tools.contains { $0.hasPrefix(name + (call.isScript ? "." : "_")) }
    }
    let chats = Set(asking.map { sessions[$0.session] == nil ? parents[$0.session] : $0.session })
    guard chats.count == 1, let chat = chats.first ?? nil, asking.contains(where: { $0.stopped == nil }) else { return nil }
    return sessions[chat]
  }

  /// Keeps `calls` as the events of `session` tell.
  private func track(_ type: String, _ data: JSONValue, of session: String, in directory: String) {
    // Some models number their calls anew each turn.
    let key = [session, data["assistantMessageID"]?.string ?? "", data["id"]?.string ?? ""].joined(separator: "/")
    switch type {
    case "session.tool.input.started":
      calls[key] = Call(session: session, directory: directory, tools: [data["name"]?.string ?? ""])
    case "session.tool.progress":
      guard let made = data["metadata"]?["toolCalls"]?.array else { return }
      calls[key, default: Call(session: session, directory: directory, tools: [])].isScript = true
      calls[key]?.tools = made.filter { ["running", "interrupted"].contains($0["status"]?.string) }.compactMap { $0["tool"]?.string }
    case "session.tool.success", "session.tool.failed":
      guard let call = calls[key], !call.tools.isEmpty, call.isScript || data["error"]?["type"]?.string == "aborted" else {
        calls[key] = nil
        return
      }
      calls[key]?.stopped = call.stopped ?? .now
    case "session.execution.started", "session.step.started", "session.execution.succeeded", "session.execution.failed",
         "session.execution.interrupted", "session.deleted":
      // The calls of the step before are over.
      if unsure.remove(session) != nil || movedOn?.insert(session).inserted == true { settled = .now + lateness }
      for (key, call) in calls where call.session == session && call.stopped == nil { calls[key]?.stopped = .now }
    default: break
    }
  }

  /// Cancels an MCP server's form that no chat shows. OpenCode keeps it open
  /// when the turn that asked is stopped.
  func withdrawMCPForm(_ id: String, in directory: String) {
    guard let server else { return }
    Task { await insist(server, "DELETE", Self.formPath + "/" + OpenCodeClient.segment(id), in: directory) }
  }

  /// OpenCode does not send again what a dropped event stream missed: closes
  /// the forms withdrawn meanwhile, and cancels those asked meanwhile, whose
  /// chat is not known.
  private func recover(_ server: Server) {
    let chats = Array(sessions.keys)
    var directories = Set(calls.values.map(\.directory))
    calls.removeAll()
    unsure.removeAll()
    movedOn = []
    settled = .now + lateness
    recovery?.cancel()
    recovery = Task {
      // It lists a folder's forms only by its own name for the folder.
      for chat in chats {
        let session = await insist(server, "GET", "/api/session/" + OpenCodeClient.segment(chat))
        if let directory = session?["data"]?["location"]?["directory"]?.string { directories.insert(directory) }
      }
      for directory in directories {
        let shown = shownMCPForms
        guard let listed = await insist(server, "GET", Self.formPath, in: directory)?["data"]?.array else { continue }
        let open = listed.compactMap { $0["id"]?.string }
        for (id, folder) in shown where folder == directory && !open.contains(id) {
          routeMCPForm(.object(["type": .string("form.cancelled"), "data": .object(["id": .string(id)])]))
        }
        for id in open where shownMCPForms[id] == nil { withdrawMCPForm(id, in: directory) }
      }
      while !Task.isCancelled {
        if let active = await insist(server, "GET", "/api/session/active")?["data"]?.objectValue {
          unsure = Set(active.keys).subtracting(movedOn ?? [])
          movedOn = nil
          return
        }
        try? await Task.sleep(for: lateness / 4)
      }
    }
  }

  /// The MCP servers' forms the chats show, each with its folder.
  private var shownMCPForms: [String: String] {
    sessions.values.reduce(into: [:]) { $0.merge($1.mcpForms) { first, _ in first } }
  }

  /// Calls OpenCode until it answers, for what nothing else would ask again.
  /// Nil when it refuses (a form is settled or gone), and once its process has
  /// ended or the task is cancelled.
  @discardableResult
  private func insist(_ server: Server, _ method: String, _ path: String, in directory: String? = nil) async -> JSONValue? {
    var wait = 1
    while !Task.isCancelled, server.generation == self.server?.generation {
      do {
        let answer = try await server.client.call(method, path, query: directory.map { ["location[directory]": $0] } ?? [:])
        return Task.isCancelled ? nil : answer
      } catch let error as OpenCodeHTTPError where (400...499).contains(error.status) {
        return nil
      } catch {}
      try? await Task.sleep(for: .seconds(wait))
      wait = min(wait * 2, 15)
    }
    return nil
  }

  private func exited(generation: Int) {
    guard generation == server?.generation else { return }
    server = nil
    users = 0
    eventTask?.cancel()
    eventTask = nil
    recovery?.cancel()
    let ended = sessions.values
    sessions.removeAll()
    parents.removeAll()
    for session in ended { session.processExited() }
  }
}

// MARK: One session

final class OpenCodeSession: UpdatableSession {
  private let changed: @Sendable () -> Bool
  var outdated: Bool { changed() }

  func idleForUpdate() async -> Bool {
    guard await host.idleChildren() else { return false }
    return state.withLock { !$0.running && !$0.reloading && $0.prompts.isEmpty && $0.children.isEmpty && $0.outstanding.isEmpty }
  }

  private struct Pending {
    /// The OpenCode session that asked: this one or one of its subagents, or
    /// `OpenCodeHost.formSession` for an MCP server.
    var sessionID: String
    /// The form, for a question; nil for a permission request.
    var form: JSONValue?
    /// The folder of an MCP server's form, which its answer names.
    var directory: String?
  }

  private struct State {
    var projection = OpenCodeProjection()
    var prompts: [String: Pending] = [:]
    var configuration = SessionConfiguration()
    var variants: [String: [String]] = [:]
    var children = Set<String>()
    var outstanding = Set<String>()
    var running = false
    var ended = false
    var reloading = false
    var reads = 0
    var applied = 0
  }

  let nativeHandle: String
  let events: AsyncStream<RuntimeEvent>
  private let emit: AsyncStream<RuntimeEvent>.Continuation
  private let directory: String
  private let client: OpenCodeClient
  private let host: OpenCodeHost
  private let generation: Int
  private let state = Mutex(State())

  init(handle: String, directory: String, client: OpenCodeClient, host: OpenCodeHost, generation: Int,
       outdated: @escaping @Sendable () -> Bool = { false }) {
    changed = outdated
    nativeHandle = handle
    self.directory = directory
    self.client = client
    self.host = host
    self.generation = generation
    (events, emit) = AsyncStream<RuntimeEvent>.makeStream()
    state.withLock { $0.projection.session = handle }
  }

  var configuration: SessionConfiguration {
    get async { state.withLock { $0.configuration } }
  }

  private var path: String { "/api/session/" + OpenCodeClient.segment(nativeHandle) }

  func send(_ turn: Turn) async throws {
    state.withLock { $0.running = true }
    do {
      try await post(turn)
    } catch {
      state.withLock { $0.running = false }
      throw RuntimeError.failed("OpenCode did not take the turn: \(error)")
    }
  }

  /// OpenCode's prompt route delivers a message to a running execution as
  /// a steer.
  func steer(_ turn: Turn) async throws -> Bool {
    guard state.withLock({ $0.running }) else { return false }
    try await post(turn)
    return true
  }

  private func post(_ turn: Turn) async throws {
    let files: [JSONValue] = try turn.attachments.map { attachment in
      if attachment.mimeType.hasPrefix("image/") {
        let data = try Data(contentsOf: attachment.file)
        return .object(["uri": .string("data:\(attachment.mimeType);base64," + data.base64EncodedString()), "name": .string(attachment.name)])
      }
      return .object(["uri": .string(attachment.file.absoluteURL.absoluteString), "name": .string(attachment.name)])
    }
    let commands = state.withLock { $0.configuration.commands.map(\.name) }
    if turn.text.hasPrefix("/"), let name = turn.text.dropFirst().split(separator: " ", maxSplits: 1).first.map(String.init),
       commands.contains(name) {
      let rest = turn.text.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
      try await client.call("POST", path + "/command", body: .object(["name": .string(name), "text": .string(rest), "files": .array(files),
                                                                       "delivery": .string("steer")]))
    } else {
      try await client.call("POST", path + "/prompt", body: .object(["text": .string(turn.text), "files": .array(files),
                                                                      "delivery": .string("steer")]))
    }
  }

  /// Applies the permission mode and the model on their own, so one OpenCode
  /// refuses leaves the other applied; the first refusal is then thrown.
  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration {
    var refusal: (any Error)?
    if let agent = choices.permission {
      do {
        try await client.call("POST", path + "/agent", body: .object(["agent": .string(agent)]))
      } catch {
        refusal = error
      }
    }
    if choices.model != nil || choices.thinking != nil {
      do {
        if state.withLock({ $0.variants.isEmpty }) { try await reloadConfiguration() }
        let (current, variants) = state.withLock { ($0.configuration, $0.variants) }
        if let model = choices.model ?? current.model {
          let offered = variants[model] ?? []
          var variant = choices.thinking ?? (model == current.model ? current.thinking : nil)
          if let chosen = variant, !offered.contains(chosen) { variant = nil }
          if let reference = Self.modelReference(model, variant: variant) {
            try await client.call("POST", path + "/model", body: .object(["model": reference]))
          }
        }
      } catch {
        refusal = refusal ?? error
      }
    }
    try await reloadConfiguration()
    if let refusal { throw refusal }
    return await configuration
  }

  func answer(promptID: String, with answer: PromptAnswer) async throws {
    guard let pending = state.withLock({ $0.prompts[promptID] }) else { return }
    if let form = pending.form {
      let request = try OpenCodeProjection.formAnswer(sessionID: pending.sessionID, form: form, answer: answer)
      do {
        try await client.call(request.method, request.path, query: pending.directory.map { ["location[directory]": $0] } ?? [:],
                              body: request.body)
      } catch let error as OpenCodeHTTPError where error.status == 404 || error.status == 409 {
        // OpenCode stopped waiting (a tool's question can time out, and an
        // MCP server can withdraw its own), so the question is closed rather
        // than left open with no way to answer.
        resolve(promptID)
        if answer == .declined { return }
        throw RuntimeError.failed("OpenCode stopped waiting for that answer.")
      }
    } else {
      let asker = "/api/session/" + OpenCodeClient.segment(pending.sessionID)
      try await client.call("POST", asker + "/permission/" + OpenCodeClient.segment(promptID) + "/reply",
                            body: OpenCodeProjection.permissionReply(answer))
    }
    resolve(promptID)
  }

  func interrupt() async throws {
    try await client.call("POST", path + "/interrupt")
  }

  /// Deletes the native session from OpenCode.
  func delete() async {
    _ = try? await client.call("DELETE", path)
  }

  func stop() async {
    // The process may serve other sessions, so a running turn is stopped first.
    if state.withLock({ $0.running }) { try? await interrupt() }
    guard end() else { return }
    let asked = state.withLock { state in
      defer { state.prompts.removeAll() }
      return state.prompts
    }
    await withdrawMCPForms(asked)
    await host.release(self, generation: generation)
    emit.yield(.exited)
    emit.finish()
  }

  // MARK: From the host

  /// One event of this session, or of one of its subagents (`sessionID`).
  func receive(_ event: JSONValue, from sessionID: String) {
    state.withLock { state in
      if let id = event["data"]?["id"]?.string {
        let key = sessionID + "/" + id
        switch event["type"]?.string {
        case "session.tool.input.started", "session.tool.called": state.outstanding.insert(key)
        case "session.tool.success", "session.tool.failed": state.outstanding.remove(key)
        default: break
        }
      }
      if sessionID != nativeHandle {
        switch event["type"]?.string {
        case "session.execution.started": state.children.insert(sessionID)
        case "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted", "session.deleted":
          state.children.remove(sessionID)
        default: break
        }
      }
    }
    let data = event["data"] ?? .null
    switch event["type"]?.string {
    case "permission.asked":
      ask(OpenCodeProjection.permissionPrompt(data), Pending(sessionID: sessionID))
    case "form.created":
      let form = data["form"] ?? .null
      ask(OpenCodeProjection.formPrompt(form),
          Pending(sessionID: sessionID, form: form,
                  directory: sessionID == OpenCodeHost.formSession ? event["location"]?["directory"]?.string : nil))
    case "permission.replied":
      resolve(data["requestID"]?.string ?? "")
    case "form.replied", "form.cancelled":
      resolve(data["id"]?.string ?? "")
    default:
      guard sessionID == nativeHandle else { return }
      switch event["type"]?.string {
      case "session.deleted":
        emit.yield(.nativeSessionGone)
      case "session.model.selected", "session.agent.selected":
        reloadSoon()
      default:
        let (events, withdrawn) = state.withLock { state -> ([RuntimeEvent], [String: Pending]) in
          var withdrawn: [String: Pending] = [:]
          // An execution OpenCode started by itself runs and ends the same
          // way. An event of an execution already ended (a tool closing after
          // an interrupt) is dropped by the projection, before it changes
          // anything; any other output starts a turn, even when the stream
          // missed the execution's start.
          var events = state.projection.receive(event, running: state.running)
          if event["type"]?.string == "session.execution.started" || !events.isEmpty { state.running = true }
          if let end = events.firstIndex(where: { if case .turnFinished = $0 { true } else { false } }) {
            // Whatever the turn still asked is withdrawn with it.
            events.insert(contentsOf: state.prompts.keys.sorted().map { RuntimeEvent.promptResolved(id: $0) }, at: end)
            withdrawn = state.prompts
            state.prompts.removeAll()
            state.running = false
          }
          return (events, withdrawn)
        }
        for event in events { emit.yield(event) }
        if !withdrawn.isEmpty { Task { await withdrawMCPForms(withdrawn) } }
      }
    }
  }

  /// The process died: close what is open and end the stream.
  func processExited() {
    let events = state.withLock { state -> [RuntimeEvent] in
      guard state.running else { return [] }
      state.running = false
      return state.projection.finishTurn(failure: "OpenCode's server stopped.", interrupted: true)
    }
    guard end() else { return }
    for event in events { emit.yield(event) }
    emit.yield(.exited)
    emit.finish()
  }

  private func end() -> Bool {
    state.withLock { state in
      defer { state.ended = true }
      return !state.ended
    }
  }

  /// The MCP servers' forms this chat shows, each with its folder.
  var mcpForms: [String: String] { state.withLock { $0.prompts.compactMapValues(\.directory) } }

  private func withdrawMCPForms(_ prompts: [String: Pending]) async {
    for (id, pending) in prompts {
      if let directory = pending.directory { await host.withdrawMCPForm(id, in: directory) }
    }
  }

  private func ask(_ prompt: Prompt, _ pending: Pending) {
    state.withLock { $0.prompts[prompt.id] = pending }
    emit.yield(.prompt(prompt))
  }

  private func resolve(_ id: String) {
    guard state.withLock({ $0.prompts.removeValue(forKey: id) }) != nil else { return }
    emit.yield(.promptResolved(id: id))
  }

  // MARK: Configuration

  /// Reads the configuration again shortly, once for a burst of changes, and
  /// reports it when it changed.
  func reloadSoon() {
    guard state.withLock({ state in
      defer { state.reloading = true }
      return !state.reloading
    }) else { return }
    Task {
      try? await Task.sleep(for: .milliseconds(200))
      let before = await configuration
      state.withLock { $0.reloading = false }
      try? await reloadConfiguration()
      let after = await configuration
      if after != before, !state.withLock({ $0.ended }) { emit.yield(.configuration(after)) }
    }
  }

  /// Reads the session's model, variant and agent, and what each can be.
  func reloadConfiguration() async throws {
    let read = state.withLock { $0.reads += 1; return $0.reads }
    let location = ["location[directory]": directory]
    async let info = client.call("GET", path)
    async let models = client.call("GET", "/api/model", query: location)
    async let agents = client.call("GET", "/api/agent", query: location)
    async let commands = client.call("GET", "/api/command", query: location)
    let session = (try await info)["data"] ?? .null
    var model = session["model"] ?? .null
    if model == .null { model = try await client.call("GET", "/api/model/default", query: location)["data"] ?? .null }
    let available = ((try await models)["data"]?.array ?? []).filter { $0["enabled"]?.bool != false }
    let primary = ((try await agents)["data"]?.array ?? []).filter {
      $0["mode"]?.string != "subagent" && $0["hidden"]?.bool != true
    }
    let offered = (try await commands)["data"]?.array ?? []

    func reference(_ entry: JSONValue) -> String {
      (entry["providerID"]?.string ?? "") + "/" + (entry["id"]?.string ?? "")
    }
    func providers(_ entries: [JSONValue]) -> [[JSONValue]] {
      var order: [String] = [], groups: [String: [JSONValue]] = [:]
      for entry in entries {
        let provider = entry["providerID"]?.string ?? ""
        if groups[provider] == nil { order.append(provider) }
        groups[provider, default: []].append(entry)
      }
      return order.compactMap { groups[$0] }
    }
    let current = model["id"]?.string.map { _ in reference(model) }
    var variants: [String: [String]] = [:]
    for entry in available {
      variants[reference(entry)] = (entry["variants"]?.array ?? []).map { $0["id"]?.string ?? "" }
    }
    let agent = session["agent"]?.string ?? primary.first(where: { $0["id"]?.string == "build" })?["id"]?.string
      ?? primary.first?["id"]?.string
    let configuration = SessionConfiguration(
      model: current,
      thinking: session["model"]?["variant"]?.string,
      permission: agent,
      // Each provider's models together, in OpenCode's order of providers, newest first.
      models: providers(available).flatMap { ModelOrder.newestFirst($0, id: { $0["id"]?.string ?? "" }, name: { $0["name"]?.string ?? "" }) }
        .map { entry in SessionOption(id: reference(entry), name: entry["name"]?.string ?? "", detail: entry["providerID"]?.string) },
      thinkingLevels: (current.flatMap { variants[$0] } ?? []).map { SessionOption(id: $0, name: $0.capitalized) },
      permissionModes: primary.map {
        SessionOption(id: $0["id"]?.string ?? "", name: $0["name"]?.string ?? "", detail: $0["description"]?.string)
      },
      commands: offered.map { SessionCommand(name: $0["name"]?.string ?? "", detail: $0["description"]?.string) })
    state.withLock {
      // An event's background read can finish after a later picker change.
      guard read > $0.applied else { return }
      $0.applied = read
      $0.configuration = configuration
      $0.variants = variants
    }
  }

  /// OpenCode's model reference for "provider/model".
  static func modelReference(_ model: String, variant: String?) -> JSONValue? {
    guard let slash = model.firstIndex(of: "/") else { return nil }
    var reference: [String: JSONValue] = [
      "providerID": .string(String(model[..<slash])), "id": .string(String(model[model.index(after: slash)...])),
    ]
    if let variant { reference["variant"] = .string(variant) }
    return .object(reference)
  }
}
