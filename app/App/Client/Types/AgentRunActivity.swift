import Foundation
import WovenProtocol

public struct AgentRunLocation: Codable, Equatable, Sendable {
  public let path: String
  public let line: Int?

  public init(path: String, line: Int? = nil) {
    self.path = path
    self.line = line
  }
}

public struct AgentRunFileChange: Codable, Equatable, Identifiable, Sendable {
  public let path: String
  public let oldText: String?
  public let newText: String
  public let unifiedDiff: String?
  /// Materialized by the compact projection; absent in older/canonical records.
  public let additionCount: Int?
  public let deletionCount: Int?

  public var id: String { path }

  public init(
    path: String,
    oldText: String? = nil,
    newText: String,
    unifiedDiff: String? = nil,
    additionCount: Int? = nil,
    deletionCount: Int? = nil
  ) {
    self.path = path
    self.oldText = oldText
    self.newText = newText
    self.unifiedDiff = unifiedDiff
    self.additionCount = additionCount
    self.deletionCount = deletionCount
  }

  public var additions: Int {
    additionCount ?? changedLineCounts.additions
  }

  public var deletions: Int {
    deletionCount ?? changedLineCounts.deletions
  }

  var changedLineCounts: (additions: Int, deletions: Int) {
    if let additionCount, let deletionCount { return (additionCount, deletionCount) }
    if let unifiedDiff, !unifiedDiff.isEmpty {
      var additions = 0
      var deletions = 0
      for line in unifiedDiff.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("+++") || line.hasPrefix("---") { continue }
        if line.hasPrefix("+") { additions += 1 }
        if line.hasPrefix("-") { deletions += 1 }
      }
      return (additionCount ?? additions, deletionCount ?? deletions)
    }
    let oldLines = (oldText ?? "").split(separator: "\n", omittingEmptySubsequences: false)
    let newLines = newText.split(separator: "\n", omittingEmptySubsequences: false)
    var additions = 0
    var deletions = 0
    for difference in newLines.difference(from: oldLines) {
      switch difference {
      case .insert: additions += 1
      case .remove: deletions += 1
      }
    }
    return (additionCount ?? additions, deletionCount ?? deletions)
  }
}

public struct AgentRunPlanEntry: Codable, Equatable, Identifiable, Sendable {
  public let content: String
  public let priority: String?
  public let status: String
  public let nativeID: String?

  public var id: String { nativeID ?? content }

  public init(content: String, priority: String? = nil, status: String, nativeID: String? = nil) {
    self.content = content
    self.priority = priority
    self.status = status
    self.nativeID = nativeID
  }
}

/// A display projection of a native child conversation. Its complete native
/// records remain in the parent run's archive.
public struct AgentRunSubagent: Codable, Equatable, Identifiable, Sendable {
  public let id: String
  public let name: String?
  public let task: String?
  public let modelID: String?
  public let provider: String?
  public let connectionID: String?
  public let connectionLabel: String?
  public let accessKind: String?
  public let thinking: String?
  public let state: String?
  public let executionStatus: String?
  public let result: String?
  public let detail: String?
  public let activity: [AgentRunSubagentActivity]?
  public let history: [AgentRunSubagentActivity]?
  /// Set for a Woven session started as the chat's subagent, which its row
  /// shows as a card that opens it.
  public var session: WovenSession? = nil

  /// A Woven subagent session as its card shows it: how it runs and stands
  /// now, from its own synced row and its owner's run state.
  public struct WovenSession: Codable, Equatable, Sendable {
    public var id: String
    public var runtime: RuntimeKind?
    public var permission: String?
    /// What it waits on the person for, while `state` is "blocked".
    public var awaiting: Prompt.Kind?
    /// When it was started, and when it last ended a turn or was sent a
    /// message: its elapsed time runs from one to the other, or to now.
    public var startedAt: Date
    public var endedAt: Date?
    /// The start of its newest message, in one line.
    public var preview: String?
  }

  public var isActive: Bool {
    !["idle", "completed", "done", "succeeded", "failed", "error", "cancelled", "canceled", "stopped", "aborted"]
      .contains(state?.lowercased() ?? "")
  }

  public var statusLabel: String? {
    let label: String? = switch state?.lowercased() {
    case "running", "streaming", "in_progress", "working": "Working"
    case "blocked": "Blocked"
    case "completed", "succeeded", "done": "Done"
    case "failed", "error": "Error"
    case "cancelled", "canceled", "aborted", "stopped", "idle": "Idle"
    default: state?.replacingOccurrences(of: "_", with: " ").capitalized
    }
    switch executionStatus?.lowercased() ?? state?.lowercased() {
    case "cancelling": return "Working (cancelling)"
    case "cancelled", "canceled", "stopped", "aborted": return "Idle (cancelled)"
    default: return label
    }
  }
}

public struct AgentRunSubagentActivity: Codable, Equatable, Identifiable, Sendable {
  public let id: String
  public let kind: String?
  public let title: String?
  public let content: String?
  public let status: String?
}

/// One tool call a script made, as the script's card lists it.
public struct AgentRunCodeCall: Codable, Equatable, Identifiable, Sendable {
  public enum Status: String, Codable, Sendable {
    case running
    case completed
    case failed
    /// It published a visual reply, which the chat shows.
    case shownInChat
  }

  public let id: Int
  /// The tool's name, without Woven's prefix; or what stands for calls left out.
  public let name: String
  /// Nil for the entry that says how many more calls there were.
  public let status: Status?
  public let error: String?

  public init(id: Int, name: String, status: Status?, error: String? = nil) {
    self.id = id
    self.name = name
    self.status = status
    self.error = error
  }
}

/// A question the model asked with its question tool, and the answer given.
public struct AgentRunQuestion: Codable, Equatable, Identifiable, Sendable {
  public let id: Int
  public let title: String?
  public let text: String
  /// Nil until answered; empty when the person left it unanswered.
  public let answer: [String]?

  public init(id: Int, title: String?, text: String, answer: [String]?) {
    self.id = id
    self.title = title
    self.text = text
    self.answer = answer
  }
}

public struct AgentRunActivity: Codable, Equatable, Identifiable, Sendable {
  public enum Kind: String, Codable, Sendable {
    case assistant
    case thought
    case tool
    case plan
    case fileChange = "file_change"
    case progress
    case activity
  }

  public let id: String
  public let kind: Kind
  public let phase: String?
  public let title: String?
  public let detail: String?
  public let status: String?
  public let toolName: String?
  public let content: String?
  /// `true` when `content` is a stream delta to append to the prior activity
  /// with the same ID; `false` marks an authoritative snapshot.
  public let contentIsDelta: Bool?
  /// Owning reply for a frozen commentary segment; absent in older records.
  public let assistantMessageID: String?
  public let assistantCheckpoint: AssistantTextCheckpoint?
  /// Canonical native part order when the provider supplies an ordered snapshot.
  /// Settable so a copy can be compared at another place in the window (see
  /// `WorkspaceRunActivityRecord.sameIgnoringWindow`).
  public internal(set) var position: Int?
  public let locations: [AgentRunLocation]
  public let changes: [AgentRunFileChange]
  public let planEntries: [AgentRunPlanEntry]
  public let rawInputJSON: String?
  public let rawOutputJSON: String?
  public let rawPayloadJSON: String?
  public let htmlRender: ConversationHTMLRenderReference?
  /// Presentation-only metadata. Complete values remain in the current-item
  /// store and are loaded only when a disclosure is opened.
  public let detailsAvailable: Bool?
  public let detailStamp: Int64?
  /// A proposed plan is visible in history but does not represent execution progress.
  public let planKind: String?
  public let planOperation: String?
  public let subagents: [AgentRunSubagent]?
  /// The tool calls a script made, when this is a script (code mode);
  /// `rawInputJSON` is then its source.
  public let codeCalls: [AgentRunCodeCall]?
  /// The questions asked, when this is the model's question tool.
  public let questions: [AgentRunQuestion]?
  /// It hands a task to a subagent, as its runtime's own tool for that does
  /// (Claude Code's Task); set where the session's runtime is known.
  public let delegates: Bool?

  public init(
    id: String,
    kind: Kind,
    phase: String? = nil,
    title: String? = nil,
    detail: String? = nil,
    status: String? = nil,
    toolName: String? = nil,
    content: String? = nil,
    contentIsDelta: Bool? = nil,
    assistantMessageID: String? = nil,
    assistantCheckpoint: AssistantTextCheckpoint? = nil,
    position: Int? = nil,
    locations: [AgentRunLocation] = [],
    changes: [AgentRunFileChange] = [],
    planEntries: [AgentRunPlanEntry] = [],
    rawInputJSON: String? = nil,
    rawOutputJSON: String? = nil,
    rawPayloadJSON: String? = nil,
    subagents: [AgentRunSubagent]? = nil,
    detailsAvailable: Bool? = nil,
    detailStamp: Int64? = nil,
    planKind: String? = nil,
    planOperation: String? = nil,
    htmlRender: ConversationHTMLRenderReference? = nil,
    codeCalls: [AgentRunCodeCall]? = nil,
    questions: [AgentRunQuestion]? = nil,
    delegates: Bool? = nil
  ) {
    self.id = id
    self.kind = kind
    self.phase = phase
    self.title = title
    self.detail = detail
    self.status = status
    self.toolName = toolName
    self.content = content
    self.contentIsDelta = contentIsDelta
    self.assistantMessageID = assistantMessageID
    self.assistantCheckpoint = assistantCheckpoint
    self.position = position
    self.locations = locations
    self.changes = changes
    self.planEntries = planEntries
    self.rawInputJSON = rawInputJSON
    self.rawOutputJSON = rawOutputJSON
    self.rawPayloadJSON = rawPayloadJSON
    self.htmlRender = htmlRender
    self.detailsAvailable = detailsAvailable
    self.detailStamp = detailStamp
    self.planKind = planKind
    self.planOperation = planOperation
    self.subagents = subagents
    self.codeCalls = codeCalls
    self.questions = questions
    self.delegates = delegates
  }

  public func scoped(to runID: String) -> Self {
    Self(id: "\(runID):\(id)", kind: kind, phase: phase, title: title, detail: detail,
      status: status, toolName: toolName, content: content, contentIsDelta: contentIsDelta,
      assistantMessageID: assistantMessageID, assistantCheckpoint: assistantCheckpoint, position: position, locations: locations, changes: changes,
      planEntries: planEntries, rawInputJSON: rawInputJSON, rawOutputJSON: rawOutputJSON,
      rawPayloadJSON: rawPayloadJSON, subagents: subagents,
      detailsAvailable: detailsAvailable, detailStamp: detailStamp,
      planKind: planKind, planOperation: planOperation, htmlRender: htmlRender, codeCalls: codeCalls,
      questions: questions, delegates: delegates)
  }

  public func merging(_ update: Self, appendingContent: Bool = false) -> Self {
    precondition(id == update.id)
    let mergedContent: String?
    if (appendingContent || update.contentIsDelta == true),
       let addition = update.content, !addition.isEmpty {
      mergedContent = (content ?? "") + addition
    } else {
      mergedContent = update.content ?? content
    }
    let mergedPlan: [AgentRunPlanEntry]
    if update.phase == "clear" || update.planOperation == "clear" {
      mergedPlan = []
    } else if update.planOperation == "merge" {
      var entries = planEntries
      for entry in update.planEntries {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) { entries[index] = entry }
        else { entries.append(entry) }
      }
      mergedPlan = entries
    } else if update.planOperation == "replace" || !update.planEntries.isEmpty {
      mergedPlan = update.planEntries
    } else { mergedPlan = planEntries }
    return Self(
      id: id,
      kind: update.kind,
      phase: update.phase ?? phase,
      title: update.title ?? title,
      detail: update.detail ?? detail,
      status: update.status ?? status,
      toolName: update.toolName ?? toolName,
      content: mergedContent,
      contentIsDelta: update.contentIsDelta ?? contentIsDelta,
      assistantMessageID: update.assistantMessageID ?? assistantMessageID,
      assistantCheckpoint: update.assistantCheckpoint ?? assistantCheckpoint,
      position: update.position ?? position,
      locations: update.locations.isEmpty ? locations : update.locations,
      changes: update.changes.isEmpty ? changes : update.changes,
      planEntries: mergedPlan,
      rawInputJSON: update.rawInputJSON ?? rawInputJSON,
      rawOutputJSON: update.rawOutputJSON ?? rawOutputJSON,
      rawPayloadJSON: update.rawPayloadJSON ?? rawPayloadJSON,
      subagents: update.subagents ?? subagents,
      detailsAvailable: update.detailsAvailable ?? detailsAvailable,
      detailStamp: update.detailStamp ?? detailStamp,
      planKind: update.planKind ?? planKind,
      planOperation: update.planOperation ?? planOperation,
      htmlRender: update.htmlRender ?? htmlRender,
      codeCalls: update.codeCalls ?? codeCalls,
      questions: update.questions ?? questions,
      delegates: update.delegates ?? delegates
    )
  }

  public static func builtInSubagentSnapshot(rawPayloadJSON: String) -> Self? {
    struct Snapshot: Decodable { let subagents: [AgentRunSubagent] }
    guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: Data(rawPayloadJSON.utf8)) else {
      return nil
    }
    let active = snapshot.subagents.filter(\.isActive).count
    return Self(id: "built-in-subagents", kind: .activity, phase: "update",
      title: "Subagents", detail: "\(active) active · \(snapshot.subagents.count) total",
      status: active > 0 ? "running" : "completed", subagents: snapshot.subagents)
  }
}

public struct WorkspaceRunActivityRecord: Codable, Equatable, Identifiable, Sendable {
  public let id: String
  public let runID: String
  public let conversationID: String
  public internal(set) var activity: AgentRunActivity
  public let createdAt: String
  public internal(set) var sequence: Int64?

  public init(
    id: String,
    runID: String,
    conversationID: String,
    activity: AgentRunActivity,
    createdAt: String,
    sequence: Int64? = nil
  ) {
    self.id = id
    self.runID = runID
    self.conversationID = conversationID
    self.activity = activity
    self.createdAt = createdAt
    self.sequence = sequence
  }
}

public extension WorkspaceRunActivityRecord {
  static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
    if lhs.runID != rhs.runID { return lhs.runID < rhs.runID }
    // Keep native snapshot parts together. Falling back to timestamps only
    // when one side lacks a position can create a nontransitive comparison.
    if (lhs.activity.position != nil) != (rhs.activity.position != nil) {
      return lhs.activity.position != nil
    }
    if let left = lhs.activity.position, let right = rhs.activity.position, left != right {
      return left < right
    }
    if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
    if (lhs.sequence != nil) != (rhs.sequence != nil) { return lhs.sequence != nil }
    if let left = lhs.sequence, let right = rhs.sequence, left != right {
      return left < right
    }
    return lhs.id < rhs.id
  }

  /// The same records, apart from where the message window puts them: a
  /// page of older items moves every later record's position and sequence
  /// by the same amount, which changes no order and nothing shown.
  static func sameIgnoringWindow(_ lhs: [Self], _ rhs: [Self]) -> Bool {
    if lhs == rhs { return true }
    guard lhs.count == rhs.count, let first = lhs.first, let other = rhs.first else { return false }
    let positionShift = (other.activity.position ?? 0) - (first.activity.position ?? 0)
    let sequenceShift = (other.sequence ?? 0) - (first.sequence ?? 0)
    for (left, right) in zip(lhs, rhs) {
      var moved = left
      moved.sequence = left.sequence.map { $0 + sequenceShift }
      moved.activity.position = left.activity.position.map { $0 + positionShift }
      guard moved == right else { return false }
    }
    return true
  }
}

public extension AgentRunActivity {
  /// The same activity, apart from its place in the message window.
  func sameIgnoringPosition(_ other: Self) -> Bool {
    if self == other { return true }
    guard position != other.position else { return false }
    var moved = self
    moved.position = other.position
    return moved == other
  }
}
