import Foundation
import WovenProtocol

// The one adapter interface. Codex, Claude Code, Grok Build, OpenCode, Pi
// Durable and bots each implement it and are treated alike.

/// The model, thinking level, permission mode and speed a session asks for,
/// by the runtime's own identifiers. Nil leaves one as it is. A speed the
/// model does not offer is left alone, without a refusal.
public struct SessionChoices: Sendable, Hashable {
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
  func merging(_ newer: SessionChoices) -> SessionChoices {
    SessionChoices(model: newer.model ?? model, thinking: newer.thinking ?? thinking, permission: newer.permission ?? permission,
                   speed: newer.speed ?? speed)
  }

  /// These choices without those `other` makes the same.
  func removing(_ other: SessionChoices) -> SessionChoices {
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
  /// How long opening may take before it is given up and its process
  /// stopped; nil for as long as it takes.
  public var openLimit: Duration?
  /// The models the runtime last offered on this machine; empty while it
  /// has not reported here.
  public var offeredModels: [String] = []
  /// The thinking levels it offered here for the requested model.
  var offeredThinking: [String] = []

  var launchModel: String? { choices.model.flatMap { offeredModels.contains($0) ? $0 : nil } }
  var launchThinking: String? {
    guard launchModel != nil, let level = choices.thinking, offeredThinking.contains(level) else { return nil }
    return level
  }

  public init(sessionID: String, directory: String, nativeHandle: String?, choices: SessionChoices = SessionChoices(),
              tools: ToolAccess? = nil, openLimit: Duration? = nil) {
    self.sessionID = sessionID
    self.directory = directory
    self.nativeHandle = nativeHandle
    self.choices = choices
    self.tools = tools
    self.openLimit = openLimit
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
enum ToolOutput {
  static let limit = 256 << 10

  static func capped(_ text: String) -> String {
    let scalars = text.unicodeScalars
    guard text.utf8.count > limit, scalars.count > limit else { return text }
    let keep = limit / 2
    return joined(head: String(scalars.prefix(keep)), tail: String(scalars.suffix(keep)), omitted: scalars.count - 2 * keep)
  }

  static func joined(head: String, tail: String, omitted: Int) -> String {
    head + "\n\n[\(omitted) characters left out]\n\n" + tail
  }

  static func capped(_ call: ToolCall) -> ToolCall {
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

  public var description: String {
    switch self {
    case .nativeSessionGone: "The runtime no longer has this session."
    case .takenAtStart: "The runtime takes this choice only as it starts."
    case .failed(let message): message
    }
  }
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
protocol UpdatableSession: RuntimeSession {
  var outdated: Bool { get }
  func idleForUpdate() async -> Bool
}
