import Foundation
import WovenProtocol

// The one adapter interface. Codex, Claude Code, Grok Build, OpenCode, Pi
// Durable and channels each implement it and are treated alike.

/// The model, thinking level, permission mode and speed a session asks for,
/// by the runtime's own identifiers. Nil leaves one as it is. A speed the
/// model does not offer is left alone, without a refusal.
public struct SessionChoices: Sendable, Hashable {
  package static let standardSpeed = SessionOption(id: "standard", name: "Standard")
  public var model: String?
  public var thinking: String?
  public var permission: String?
  public var speed: String?

  public init(model: String? = nil, thinking: String? = nil, permission: String? = nil, speed: String? = nil) {
    self.model = model
    self.thinking = thinking
    self.permission = permission
    self.speed = speed
  }

  public var isEmpty: Bool { model == nil && thinking == nil && permission == nil && speed == nil }

  /// These choices with `newer`'s over them.
  package func merging(_ newer: SessionChoices) -> SessionChoices {
    SessionChoices(model: newer.model ?? model, thinking: newer.thinking ?? thinking, permission: newer.permission ?? permission,
                   speed: newer.speed ?? speed)
  }

  /// These choices without those `other` makes the same.
  package func removing(_ other: SessionChoices) -> SessionChoices {
    SessionChoices(model: model == other.model ? nil : model, thinking: thinking == other.thinking ? nil : thinking,
                   permission: permission == other.permission ? nil : permission, speed: speed == other.speed ? nil : speed)
  }
}

/// What the server tells a runtime when it opens a session.
public struct RuntimeStart: Sendable {
  /// The Woven session this native session serves.
  public var sessionID: String
  /// Where the runtime works: the folder's directory, or the session's own
  /// scratch directory. It exists.
  public var directory: String
  /// The native session to resume, or nil to start a new one.
  public var nativeHandle: String?
  /// What the session last chose; the runtime applies what it can.
  public var choices: SessionChoices
  /// The Woven MCP and Woven's instructions, which the runtime hands its
  /// native session in its own way; nil when this machine cannot offer them.
  public var tools: ToolAccess?
  /// Where the host has no bridge (a device), the Woven tools this session
  /// is offered, for a runtime in this process to take as its own tools.
  public var sessionTools: SessionTools?
  /// How long opening may take before it is given up and its process
  /// stopped; nil for as long as it takes.
  public var openLimit: Duration?
  /// The models the runtime last offered on this machine; empty while it
  /// has not reported here.
  public var offeredModels: [String] = []
  /// The thinking levels it offered here for the requested model.
  package var offeredThinking: [String] = []

  package var launchModel: String? { choices.model.flatMap { offeredModels.contains($0) ? $0 : nil } }
  package var launchThinking: String? {
    guard launchModel != nil, let level = choices.thinking, offeredThinking.contains(level) else { return nil }
    return level
  }

  public init(sessionID: String, directory: String, nativeHandle: String?, choices: SessionChoices = SessionChoices(),
              tools: ToolAccess? = nil, sessionTools: SessionTools? = nil, openLimit: Duration? = nil) {
    self.sessionID = sessionID
    self.directory = directory
    self.nativeHandle = nativeHandle
    self.choices = choices
    self.tools = tools
    self.openLimit = openLimit
    self.sessionTools = sessionTools
  }
}

/// The Woven tools one session is offered, for a runtime that runs in this
/// process and gives them to its model as its own tools. A call goes the way
/// a call through the bridge goes: the same groups, the session as its
/// author, visual replies saved in its chat.
public struct SessionTools: Sendable {
  /// One tool as the model is shown it.
  public struct Definition: Sendable, Hashable {
    public var name: String
    public var description: String
    /// The JSON Schema of its arguments.
    public var input: JSONValue
    /// It changes nothing.
    public var readOnly: Bool
  }

  public let sessionID: String
  private let catalog: WovenTools

  package init(_ catalog: WovenTools, sessionID: String) {
    self.catalog = catalog
    self.sessionID = sessionID
  }

  /// The tools this session may use now. The groups it may use can change
  /// between turns, so ask before each turn.
  public func definitions() async -> [Definition] {
    catalog.offered(enabled: await catalog.enabledGroups(sessionID: sessionID)).map {
      Definition(name: $0.name, description: $0.description, input: $0.input, readOnly: $0.readOnly)
    }
  }

  /// Carries out one call as this session. A failure comes back as an error result.
  public func call(_ name: String, arguments: JSONValue) async -> ToolResult {
    await catalog.call(name, arguments: arguments, caller: ToolCaller(machineID: catalog.machineID, sessionID: sessionID))
  }
}

/// A file attached to a turn, already in this machine's content store.
public struct TurnAttachment: Sendable, Hashable {
  public var name: String
  public var mimeType: String
  public var size: Int64
  /// The stored file, on this machine.
  public var file: URL

  public init(name: String, mimeType: String, size: Int64, file: URL) {
    self.name = name
    self.mimeType = mimeType
    self.size = size
    self.file = file
  }
}

/// One turn the person sends.
public struct Turn: Sendable, Hashable {
  public var text: String
  public var attachments: [TurnAttachment]

  public init(text: String, attachments: [TurnAttachment] = []) {
    self.text = text
    self.attachments = attachments
  }
}

/// What `InstallRuntime` asks of a runtime.
public struct RuntimeInstall: Sendable {
  public var intent: InstallRuntime.Intent?
  /// The CLI the person was shown.
  public var installation: RuntimeInstallation.Identity?
  /// Asked once new starts are held, before anything is replaced: ends the
  /// runtime's idle processes, whose sessions resume with their next message,
  /// and returns how many sessions are at work and were left alone.
  public var release: @Sendable () async -> Int

  public init(intent: InstallRuntime.Intent? = nil, installation: RuntimeInstallation.Identity? = nil,
              release: @escaping @Sendable () async -> Int = { 0 }) {
    self.intent = intent
    self.installation = installation
    self.release = release
  }
}

/// What a runtime reports while its process runs. Events come in order on
/// one stream for the life of the process, across turns. Output while no turn
/// runs begins a turn the runtime started by itself, which the runtime ends
/// with `turnFinished` like any other.
public enum RuntimeEvent: Sendable {
  /// More text of the assistant message in progress (one is started if none is).
  case text(String)
  /// The assistant message in progress is complete.
  case messageFinished
  /// A tool call's whole state now: the first report for `callID` starts it,
  /// later ones replace it, and `finished` ends it. Plans, to-do updates,
  /// reasoning and child tasks are tool calls too (`ToolCall.kind`). A later
  /// report without output keeps the output streamed so far.
  case tool(callID: String, call: ToolCall, finished: Bool)
  /// More output of a tool call in progress, as it streams.
  case toolOutput(callID: String, delta: String)
  /// The runtime waits for an answer to a question or approval.
  case prompt(Prompt)
  /// A prompt was answered or withdrawn.
  case promptResolved(id: String)
  /// The configuration changed (a model switch, new options, a mode change).
  case configuration(SessionConfiguration)
  /// The turn ended; `failure` says why when it failed.
  case turnFinished(failure: String?)
  /// The runtime lost the native session behind this chat.
  case nativeSessionGone
  /// The process ended. The next turn opens the session again.
  case exited
}

/// How much of one tool call's input or output is kept, in characters: the start and the
/// end, with a plain line saying how much was left out between them.
package enum ToolOutput {
  package static let limit = 256 << 10

  package static func capped(_ text: String) -> String {
    guard text.utf8.count > limit, text.unicodeScalars.count > limit else { return text }
    return Kept(text).text
  }

  /// What is kept of an output past the limit: its start and its latest end.
  package struct Kept: Sendable {
    /// The line between the two fits the limit with them, so what was cut
    /// once is not cut again.
    static let keep = limit / 2 - 32
    private let head: String
    /// The end, and what came before it since it was last cut.
    private var tail: String
    private var tailCount: Int
    private var omitted: Int

    /// `text` is longer than the limit.
    package init(_ text: String) {
      let scalars = text.unicodeScalars
      head = String(scalars.prefix(Self.keep))
      tail = String(scalars.suffix(Self.keep))
      tailCount = Self.keep
      omitted = scalars.count - 2 * Self.keep
    }

    /// Adds to the end. It is cut only once it is twice what is kept, so the
    /// cost of a long output grows with its length alone.
    package mutating func append(_ delta: String) {
      tail += delta
      tailCount += delta.unicodeScalars.count
      guard tailCount >= 2 * Self.keep else { return }
      tail = String(tail.unicodeScalars.suffix(Self.keep))
      omitted += tailCount - Self.keep
      tailCount = Self.keep
    }

    package var text: String {
      let extra = tailCount - Self.keep
      return head + "\n\n[\(omitted + extra) characters left out]\n\n" + String(tail.unicodeScalars.dropFirst(extra))
    }
  }

  package static func capped(_ call: ToolCall) -> ToolCall {
    var call = call
    call.input = capped(call.input)
    call.output = call.output.map(capped)
    return call
  }
}

public enum RuntimeError: Error, Sendable, CustomStringConvertible {
  /// The native session asked for no longer exists. A runtime never starts a
  /// fresh one in its place.
  case nativeSessionGone
  /// The runtime takes this choice only as it starts.
  case takenAtStart
  case failed(String)
  /// It cannot run now, for a reason the person can act on, said for them
  /// (for example that nothing is signed in). The chat shows it as said.
  case unavailable(String)

  public var description: String {
    switch self {
    case .nativeSessionGone: "The runtime no longer has this session."
    case .takenAtStart: "The runtime takes this choice only as it starts."
    case .failed(let message), .unavailable(let message): message
    }
  }
}

/// How a runtime reaches the Woven MCP: a stdio MCP server it starts, which is
/// a bridge to this server's tool socket, and Woven's instructions for its
/// own instruction mechanism. `servers` are the MCP gateway's servers, each
/// the same bridge with a key of its own, which this server relays.
public struct ToolAccess: Sendable, Hashable {
  public var command: String
  public var arguments: [String]
  public var environment: [String: String]
  public var instructions: String

  public var servers: [GatewayLaunch]

  package init(command: String, arguments: [String], environment: [String: String], instructions: String,
               servers: [GatewayLaunch] = []) {
    self.command = command
    self.arguments = arguments
    self.environment = environment
    self.instructions = instructions
    self.servers = servers
  }

  /// As ACP's `mcpServers` lists the Woven MCP, then the gateway's servers.
  package var acpServers: [JSONValue] {
    [Self.acpServer(name: "woven", command: command, arguments: arguments, environment: environment)]
      + servers.map { Self.acpServer(name: $0.name, command: $0.command, arguments: $0.arguments, environment: $0.environment) }
  }

  private static func acpServer(name: String, command: String, arguments: [String], environment: [String: String]) -> JSONValue {
    .object(["name": .string(name), "command": .string(command), "args": .array(arguments.map(JSONValue.string)),
             "env": .array(environment.sorted { $0.key < $1.key }.map {
               .object(["name": .string($0.key), "value": .string($0.value)])
             })])
  }
}

/// One MCP gateway server as a runtime starts it: the bridge, under the
/// server's own name.
public struct GatewayLaunch: Sendable, Hashable {
  public var name: String
  public var command: String
  public var arguments: [String]
  public var environment: [String: String]

  package init(name: String, command: String, arguments: [String], environment: [String: String]) {
    self.name = name
    self.command = command
    self.arguments = arguments
    self.environment = environment
  }
}

/// The setting that keeps the MCP gateway's servers.
package let gatewaySetting = "mcpGateway"

/// Who a connection to the tool socket speaks for. A bridge says its key
/// first; the key was given only to that runtime, in memory, by this server.
package enum ToolGrant: Sendable, Hashable {
  /// One session.
  case session(String)
  /// A runtime that serves several sessions through one bridge (OpenCode),
  /// naming the native session in each call.
  case runtime(RuntimeKind)
  /// An agent outside Woven Matter on this machine; its bridge says no key.
  /// It is answered only while outside agents are turned on.
  case outside
  /// An MCP gateway server, relayed for the runtime `owner` speaks for.
  indirect case upstream(owner: ToolGrant, server: String)
}

public protocol Runtime: Sendable {
  var kind: RuntimeKind { get }
  /// Starts a native session, or resumes `start.nativeHandle`. Throws
  /// `RuntimeError.nativeSessionGone` when that one is gone.
  func open(_ start: RuntimeStart) async throws -> any RuntimeSession
  /// Whether it is installed and signed in on this machine.
  func status() async -> RuntimeStatus
  /// Installs it, or updates it to the latest release.
  func install() async throws
  /// The same, for a runtime that can tell an install from an update and
  /// replaces a CLI that sessions may be running.
  func install(_ request: RuntimeInstall) async throws
  /// One Woven MCP bridge serves all its sessions, and it names the session
  /// in each call (OpenCode), rather than one bridge per session.
  var sharesToolBridge: Bool { get }
  /// Ends a session opened only to read what the runtime offers, leaving
  /// nothing of it in the runtime's own history.
  func discard(_ session: any RuntimeSession) async
  /// How much each of its permission modes lets through without the person,
  /// 0 to 3, by mode id; nil when it has no modes, so it asks for nothing.
  /// The harness catalog's (`harnesses/catalog.json`).
  var permissionRanks: [String: Int]? { get }
  /// A message steered into its running turn leaves the tool calls in
  /// flight running, so a subagent's report may steer the turn rather than
  /// wait for it to end. The harness catalog's.
  var steersKeepingTools: Bool { get }
}

extension Runtime {
  public var permissionRanks: [String: Int]? { Harness.named(kind)?.permissionRanks }
  public var steersKeepingTools: Bool { Harness.named(kind)?.steersKeepingTools ?? false }
  public func discard(_ session: any RuntimeSession) async { await session.stop() }
  public func status() async -> RuntimeStatus {
    RuntimeStatus(runtime: kind, name: kind.rawValue, installed: true)
  }

  public func install() async throws {}
  public func install(_ request: RuntimeInstall) async throws { try await install() }
  public var sharesToolBridge: Bool { false }
}

/// One native session with its process, kept alive between turns.
public protocol RuntimeSession: Sendable {
  /// The runtime's own identifier for the native session, for resuming it.
  var nativeHandle: String { get }
  /// The configuration when the session opened; changes arrive as events.
  var configuration: SessionConfiguration { get async }
  /// Every event of the process's life, across turns.
  var events: AsyncStream<RuntimeEvent> { get }
  /// Starts a turn. Returns once the runtime has taken it, not when it ends.
  func send(_ turn: Turn) async throws
  /// Steers the turn running now, also one the runtime started by itself:
  /// hands it a message through the runtime's own mid-turn input, which the
  /// turn takes in and goes on, still ending once. Returns once the runtime
  /// has taken it. Returns false, having taken nothing, when the runtime's
  /// turn has already ended; that end is then on its way in `events`.
  func steer(_ turn: Turn) async throws -> Bool
  /// Changes the model, thinking level or permission mode; replies with what
  /// the runtime confirmed.
  func configure(_ choices: SessionChoices) async throws -> SessionConfiguration
  /// Answers a prompt the runtime asked.
  func answer(promptID: String, with answer: PromptAnswer) async throws
  func interrupt() async throws
  /// Ends the process. The native session stays for a later resume.
  func stop() async
}

/// A live process knows which installation it loaded and whether it has
/// work outside the host's current turn.
package protocol UpdatableSession: RuntimeSession {
  var outdated: Bool { get }
  func idleForUpdate() async -> Bool
}

/// A runtime that can report its complete options, including each model's
/// thinking levels, without opening a scratch session. Nil on a failed read.
public protocol RuntimeOptionSource: Runtime {
  func readOptions() async -> SessionConfiguration?
}

/// Discovery work for a runtime backed by the machine's local model servers.
package protocol LocalModelDiscovery: Runtime {
  func refreshLocalModels() async throws
  func noProvidersEnabled() async -> Bool
}

/// The client name sent to harnesses and recorded in their history.
package let wovenClientName = "Woven Matter"
