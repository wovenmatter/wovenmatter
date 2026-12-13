import Foundation

/// A pull request linked to a chat, or a GitHub Actions run the chat
/// watches, as the chat's owning machine last read it with its own `gh`.
/// A chat's agent links a pull request by opening it with `gh pr create`,
/// or by watching it (`watch_pull_request`), which also watches a run.
public struct PullRequestLink: Codable, Sendable, Hashable, Identifiable {
  public enum Kind: String, Codable, Sendable, Hashable {
    case pullRequest, run
  }

  /// A run is open until it completes, and then closed.
  public enum State: String, Codable, Sendable, Hashable {
    case open, draft, merged, closed
  }

  /// How its checks stand, or a finished run's conclusion.
  public enum Checks: String, Codable, Sendable, Hashable {
    case pending, passing, failing
  }

  public var id: String
  public var kind: Kind
  public var url: String
  /// `owner/name`.
  public var repository: String
  /// The pull request's number, or the run's id.
  public var number: Int
  public var title: String
  public var state: State
  /// Nil before the first read, and for a pull request no check reported on.
  public var checks: Checks?
  /// It conflicts with its base branch.
  public var conflict: Bool
  /// News of it wakes the chat.
  public var watching: Bool
  public var linkedAt: Date

  public init(id: String, kind: Kind, url: String, repository: String, number: Int, title: String, state: State,
              checks: Checks?, conflict: Bool, watching: Bool, linkedAt: Date) {
    self.id = id
    self.kind = kind
    self.url = url
    self.repository = repository
    self.number = number
    self.title = title
    self.state = state
    self.checks = checks
    self.conflict = conflict
    self.watching = watching
    self.linkedAt = linkedAt
  }

  /// It is still open, or still running.
  public var isOpen: Bool { state == .open || state == .draft }

  /// "#431", or the run's name.
  public var label: String { kind == .run ? (title.isEmpty ? "Run \(number)" : title) : "#\(number)" }
}

/// What a `pullRequestUpdate` or `pullRequestEnded` notice told the agent of one watched pull
/// request or run, saved with the notice. The owner writes it to the link in
/// the same write as the notice, so news is told once whatever happens next,
/// and a moved chat's new owner goes on from it.
public struct PullRequestMark: Codable, Sendable, Hashable {
  /// The link's id.
  public var id: String
  public var url: String
  /// The head the checks it told of ran on.
  public var head: String?
  /// The checks it has told failed on that head.
  public var failing: [String]?
  /// It told of a conflict with the base branch.
  public var conflict: Bool?
  /// It told that every check passed on that head.
  public var passed: Bool?
  /// The newest comment or review it told of.
  public var remarksThrough: Date?
  /// Wakes in a row that told of comments alone.
  public var quietWakes: Int?
  /// The watch ends with this notice.
  public var ends: Bool?
  /// The chat settles once the turn this notice starts ends, or now when it
  /// starts none.
  public var settles: Bool?

  public init(id: String, url: String, head: String? = nil, failing: [String]? = nil, conflict: Bool? = nil,
              passed: Bool? = nil, remarksThrough: Date? = nil, quietWakes: Int? = nil, ends: Bool? = nil, settles: Bool? = nil) {
    self.id = id
    self.url = url
    self.head = head
    self.failing = failing
    self.conflict = conflict
    self.passed = passed
    self.remarksThrough = remarksThrough
    self.quietWakes = quietWakes
    self.ends = ends
    self.settles = settles
  }
}

extension Notice.Kind {
  /// News of the pull requests and runs a chat watches (`Notice.pullRequests`),
  /// from GitHub, that woke it: it starts the turn it stands for.
  public static let pullRequestUpdate = Notice.Kind(rawValue: "pullRequestUpdate")
  /// A watch that ended without a turn: its pull request was closed, or
  /// GitHub could not be read.
  public static let pullRequestEnded = Notice.Kind(rawValue: "pullRequestEnded")
}
