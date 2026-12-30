import Foundation

// Subagents: a chat session that starts another session with `start_session`
// makes it its subagent (`Session.parentID`). What the parent's transcript
// says about them is notices that name them (`Notice.subagents`); their
// titles and how they run now are their own synced rows'.

/// One subagent as a notice about it names it: in its parent, that it
/// started, what it reported or asks, or that Stop stopped it.
public struct SubagentMark: Codable, Sendable, Hashable {
  /// How the subagent's turn ended, or what it waits on.
  public enum Outcome: String, Codable, Sendable, Hashable {
    case finished, failed, stopped
    /// Its turn was cut off: its server stopped or quit while it ran.
    case interrupted
    /// It asks a question or fills in a form, which its parent may answer.
    case question
    /// Stop on its parent could not reach it, so it may still be running.
    case unreachable
  }

  public var sessionID: String
  /// What it was started with, on its `subagentStarted` notice: its harness,
  /// model and thinking level, and its permission mode, each with the name
  /// its runtime gives it where the starting machine knew it.
  public var started: RuntimeStamp?
  public var permission: String?
  public var permissionName: String?
  public var outcome: Outcome?
  /// The sequence of the subagent's own turn end that a report covers its
  /// turns up to.
  public var through: Int?
  /// The prompt a question is about.
  public var promptID: String?

  public init(sessionID: String, started: RuntimeStamp? = nil, permission: String? = nil, permissionName: String? = nil,
              outcome: Outcome? = nil, through: Int? = nil, promptID: String? = nil) {
    self.sessionID = sessionID
    self.started = started
    self.permission = permission
    self.permissionName = permissionName
    self.outcome = outcome
    self.through = through
    self.promptID = promptID
  }
}

/// Where a subagent stands as its synced transcript shows it, read with its
/// session for lists (`Session.subagent`), never stored.
public struct SubagentStanding: Codable, Sendable, Hashable {
  /// How its newest turn ended; nil while one is under way, or before one has ended.
  public var outcome: SubagentMark.Outcome?
  /// How long its finished turns ran, together, in seconds.
  public var worked: Double
  /// When the turn under way started, while its transcript shows one.
  public var since: Date?
  /// It is not done with what it was asked: its turn has not ended (or
  /// goes on where it moved), or its own subagents still work for it.
  public var working: Bool

  public init(outcome: SubagentMark.Outcome? = nil, worked: Double = 0, since: Date? = nil, working: Bool = false) {
    self.outcome = outcome
    self.worked = worked
    self.since = since
    self.working = working
  }
}

extension Notice.Kind {
  /// In a parent: a subagent it started (the chat's card for it).
  public static let subagentStarted = Notice.Kind(rawValue: "subagentStarted")
  /// In a parent: what its subagents' turns came to, as far as `through`,
  /// and the questions they wait on. Saved when it is
  /// delivered to the parent, and when the parent read it itself
  /// (`read_session`, `wait_session`).
  public static let subagentReport = Notice.Kind(rawValue: "subagentReport")
  /// In a parent: its Stop also stopped these subagents, or could not reach them.
  public static let subagentsStopped = Notice.Kind(rawValue: "subagentsStopped")
  /// In a subagent: its parent stopped it, or it stopped because its parent
  /// was stopped. No report wakes the parent for the turn it ends.
  public static let stoppedByParent = Notice.Kind(rawValue: "stoppedByParent")
  /// In a subagent: its parent answered its question.
  public static let answeredByParent = Notice.Kind(rawValue: "answeredByParent")
}

/// The words a session's manager is told its report in. A channel saves them as
/// a message from the session, which its chat shows as what the report says.
public enum SessionReport {
  public static let lead = "This message is from Woven Matter, not the person: the sessions you started report.\n\n"

  /// What starts the part about one session, before its outcome in brackets or what it waits on.
  public static func label(_ kind: String, title: String, sessionID: String, runtime: RuntimeKind) -> String {
    "\(kind) “\(title)” \(mark(sessionID))\(runtime.rawValue))"
  }

  /// What a message from `sessionID` reports of it, or nil when the message is no report.
  public static func outcome(in text: String, of sessionID: String) -> SubagentMark.Outcome? {
    guard text.hasPrefix(lead), let mark = text.range(of: mark(sessionID)),
          let end = text.range(of: ")", range: mark.upperBound..<text.endIndex) else { return nil }
    let rest = text[end.upperBound...]
    guard rest.hasPrefix(" ["), let close = rest.firstIndex(of: "]") else { return .question }
    return SubagentMark.Outcome(rawValue: String(rest[..<close].dropFirst(2))) ?? .finished
  }

  private static func mark(_ sessionID: String) -> String { "(session \(sessionID), " }
}

/// Stops a subagent because its parent was stopped, on the machine that owns
/// it, and its own working subagents with it. Only servers send it.
public struct StopWithParent: Request {
  public static let method = "sessions.stopWithParent"

  public struct Reply: Codable, Sendable, Hashable {
    /// A turn was running, and stopped.
    public var stopped: Bool
    /// Its own subagents that may still run, which could not be reached.
    public var unreachable: [SubagentMark]

    public init(stopped: Bool, unreachable: [SubagentMark] = []) {
      self.stopped = stopped
      self.unreachable = unreachable
    }
  }

  public var sessionID: String
  /// Its parent, which must be the session's own.
  public var parentID: String
  /// The parent's title, which the subagent's notice names.
  public var parentTitle: String

  public init(sessionID: String, parentID: String, parentTitle: String) {
    self.sessionID = sessionID
    self.parentID = parentID
    self.parentTitle = parentTitle
  }
}

/// Tells the machine that owns a parent session that one of its subagents
/// opened a question or an approval, or that it no longer waits on it
/// (`prompt` nil). Live state: sent when it opens, and again while it is open
/// whenever the two machines link. Only servers send it.
public struct SubagentPrompt: Request {
  public static let method = "sessions.subagentPrompt"
  public typealias Reply = Done

  public var parentID: String
  public var subagentID: String
  /// The prompt, or nil once it is answered or withdrawn.
  public var prompt: Prompt?
  /// The prompt that no longer waits, with `prompt` nil.
  public var resolvedID: String?
  /// The sequence of the subagent's newest item as the prompt opened: a
  /// turn end after it, once synced, means the prompt no longer waits.
  public var after: Int?

  public init(parentID: String, subagentID: String, prompt: Prompt?, resolvedID: String? = nil, after: Int? = nil) {
    self.parentID = parentID
    self.subagentID = subagentID
    self.prompt = prompt
    self.resolvedID = resolvedID
    self.after = after
  }
}
