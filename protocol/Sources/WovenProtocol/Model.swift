import Foundation

/// Which kind of machine it is. An iPhone or iPad is a device: it has the UI
/// and a library but no server, and nothing can connect to it.
public enum MachinePlatform: String, Codable, Sendable, Hashable {
  case mac
  case linux
  case iPhone = "iphone"
  case iPad = "ipad"

  /// An iPhone or iPad.
  public var isDevice: Bool { self == .iPhone || self == .iPad }

  /// The platform this code runs on. On iOS it is the device's model, so an
  /// iPhone app on an iPad says iPad.
  public static var current: MachinePlatform {
    #if os(Linux)
    .linux
    #elseif os(iOS)
    deviceModel.hasPrefix("iPad") ? .iPad : .iPhone
    #else
    .mac
    #endif
  }

  #if os(iOS)
  /// The model identifier, such as "iPhone17,1": the simulated one in the
  /// Simulator, else the hardware's.
  private static var deviceModel: String {
    if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
    var size = 0
    guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var bytes = [CChar](repeating: 0, count: size)
    guard sysctlbyname("hw.machine", &bytes, &size, nil, 0) == 0 else { return "" }
    return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }
  #endif
}

/// A machine in the library: a Mac or Linux machine on the person's tailnet
/// that runs the server, or a device.
public struct Machine: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  /// What it goes by everywhere: the name Settings → Devices gives it, or else its own.
  public var name: String
  /// Its own name, while it goes by another.
  public var ownName: String?
  public var platform: MachinePlatform

  public init(id: String, name: String, ownName: String? = nil, platform: MachinePlatform = .current) {
    self.id = id
    self.name = name
    self.ownName = ownName
    self.platform = platform
  }
}

/// The setting that holds the name a device appears as everywhere. Unset, it goes
/// by the machine's own name, which stays as it is.
public func deviceNameSetting(_ machineID: String) -> String { "device.name.\(machineID)" }

/// The setting for whether a new chat in a git repository starts in a new worktree
/// rather than in its folder: for every project, or with `projectID` for that one,
/// where it wins over the one for every project. Unset, a project follows the one
/// for every project, and that one starts new chats in a new worktree.
public func newChatWorktreeSetting(_ projectID: String? = nil) -> String {
  projectID.map { "newChat.worktree.\($0)" } ?? "newChat.worktree"
}

/// A machine as one server sees it right now.
public struct MachineStatus: Codable, Sendable, Hashable {
  public var machine: Machine
  /// This is the machine of the server that answered.
  public var isThisMachine: Bool
  public var online: Bool
  /// False when its library has other tables or columns than this one's: it
  /// is online but does not sync until both run the same release.
  public var syncs: Bool
  /// The app release it last reported, when it has been reached.
  public var appVersion: String?
  /// Where its server listens on the tailnet, once this server has reached it;
  /// a UI connects there directly for what runs on that machine. For this
  /// machine, only where it listens, to show.
  public var address: String?
  public var port: Int?

  public init(machine: Machine, isThisMachine: Bool, online: Bool, syncs: Bool = true, appVersion: String?,
              address: String? = nil, port: Int? = nil) {
    self.machine = machine
    self.isThisMachine = isThisMachine
    self.online = online
    self.syncs = syncs
    self.appVersion = appVersion
    self.address = address
    self.port = port
  }
}

/// A device in the library, as one server sees it.
public struct DeviceStatus: Codable, Sendable, Hashable {
  public var device: Machine
  /// When this server last received the device's rows, or nil if it never has.
  public var lastSyncedAt: Date?

  public init(device: Machine, lastSyncedAt: Date?) {
    self.device = device
    self.lastSyncedAt = lastSyncedAt
  }
}

/// Which runtime a session runs on.
public struct RuntimeKind: RawRepresentable, Codable, Sendable, Hashable {
  public var rawValue: String
  public init(rawValue: String) { self.rawValue = rawValue }

  public init(from decoder: any Decoder) throws {
    rawValue = try decoder.singleValueContainer().decode(String.self)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  public static let codex = RuntimeKind(rawValue: "codex")
  public static let claudeCode = RuntimeKind(rawValue: "claudeCode")
  public static let grokBuild = RuntimeKind(rawValue: "grokBuild")
  public static let openCode = RuntimeKind(rawValue: "openCode")
  public static let piDurable = RuntimeKind(rawValue: "piDurable")
  public static let channels = RuntimeKind(rawValue: "channels")
  /// The Pi coding agent's own CLI. Woven Matter does not run it; only its
  /// usage is read, from its session files.
  public static let piCLI = RuntimeKind(rawValue: "piCLI")
}

/// One conversation, with one owning machine and one runtime at a time: only
/// a move the person makes changes its machine, and `runtime` is the harness
/// it runs on now, which a switch between messages changes (`SendTurn.runtime`).
public struct Session: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var machineID: String
  public var runtime: RuntimeKind
  public var title: String
  public var folderID: String?
  /// Where the runtime works on the owning machine: the folder's directory,
  /// or a scratch directory of the session's own.
  public var directory: String
  /// The model, thinking level and permission mode last chosen, by the
  /// runtime's own identifiers.
  public var model: String?
  public var thinking: String?
  public var permission: String?
  /// The speed last chosen (`SessionConfiguration.speed`), by the
  /// runtime's own identifier; nil when none was.
  public var speed: String?
  public var archived: Bool
  /// When it was last moved to Trash.
  public var archivedAt: Date?
  /// Its place among the pinned, lowest first; 0 when it is not pinned.
  public var pinOrder: Int64
  public var pinned: Bool { pinOrder != 0 }
  /// The goal the session works against until it is met or cleared.
  public var goal: String?
  public var createdAt: Date
  /// When a message was last sent to it, by the person, a schedule or an
  /// agent, or a turn last ended, however it ended or was cut short; else
  /// when it was created. The work in between does not count, so a running
  /// chat keeps its place in a list. A channel chat's is its newest item's.
  public var lastActivityAt: Date
  /// The start of its last user or assistant message.
  public var preview: String?
  /// Its newest item is not the person's own message and came after they
  /// last read it.
  public var unread: Bool
  /// The person settled it, and nothing newer has come since.
  public var settled: Bool { settledOrder != nil }
  /// The settle action's clock stamp, newest first in the Inbox.
  public var settledOrder: String?
  /// Its place among those pinned in the Inbox, lowest first; 0 when it is not
  /// pinned there. Apart from `pinOrder`, its pin in its project.
  public var inboxPinOrder: Int64
  /// The groups of Woven tools it may use; nil follows the defaults for new chats.
  public var tools: Set<ToolGroup>?
  /// The sole managing session or channel chat. Legacy links are subagents.
  public var parentID: String?
  public var independent: Bool?
  public var subagentParentID: String? { independent == true ? nil : parentID }
  /// Its parent is woken when a turn the parent asked for ends.
  public var wakesParent: Bool
  /// The scheduled task that started it.
  public var scheduleID: String?
  /// Where it stands, for a subagent, in a list (`ListSessions`): read from
  /// its transcript with it.
  public var subagent: SubagentStanding?
  /// The pull requests linked to it and the runs it watches, oldest first;
  /// nil when there are none.
  public var pullRequests: [PullRequestLink]?

  public init(id: String, machineID: String, runtime: RuntimeKind, title: String, folderID: String?,
              directory: String = "", model: String? = nil, thinking: String? = nil, permission: String? = nil,
              speed: String? = nil, archived: Bool, pinOrder: Int64 = 0, goal: String?, createdAt: Date, lastActivityAt: Date? = nil,
              preview: String? = nil, unread: Bool = false, settledOrder: String? = nil,
              inboxPinOrder: Int64 = 0,
              tools: Set<ToolGroup>? = nil,
              archivedAt: Date? = nil, parentID: String? = nil, independent: Bool? = nil, wakesParent: Bool = false, scheduleID: String? = nil,
              subagent: SubagentStanding? = nil, pullRequests: [PullRequestLink]? = nil) {
    self.id = id
    self.machineID = machineID
    self.runtime = runtime
    self.title = title
    self.folderID = folderID
    self.directory = directory
    self.model = model
    self.thinking = thinking
    self.permission = permission
    self.speed = speed
    self.archived = archived
    self.archivedAt = archivedAt
    self.pinOrder = pinOrder
    self.goal = goal
    self.createdAt = createdAt
    self.lastActivityAt = lastActivityAt ?? createdAt
    self.preview = preview
    self.unread = unread
    self.settledOrder = settledOrder
    self.inboxPinOrder = inboxPinOrder
    self.tools = tools
    self.parentID = parentID
    self.independent = independent
    self.wakesParent = wakesParent
    self.scheduleID = scheduleID
    self.subagent = subagent
    self.pullRequests = pullRequests
  }
}

/// A finished item of a transcript, as stored once in the library.
public struct SessionItem: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var sessionID: String
  /// Position in the session, from 1, without gaps.
  public var sequence: Int
  public var createdAt: Date
  public var content: ItemContent
  /// Who sent it, when another session or a channel did. Nil is the person, or
  /// the session's own runtime.
  public var author: ItemAuthor?

  public init(id: String, sessionID: String, sequence: Int, createdAt: Date, content: ItemContent,
              author: ItemAuthor? = nil) {
    self.id = id
    self.sessionID = sessionID
    self.sequence = sequence
    self.createdAt = createdAt
    self.content = content
    self.author = author
  }
}

/// A page of a chat as a reader opens it (`SessionTranscript`, and a
/// subscriber's snapshot): its messages, notices and visual replies, and in
/// place of the tool calls and thoughts of each finished turn, one
/// `SessionWorkBlock` that says where they show and when they ran. A turn's
/// work shows folded, so its calls are fetched only when it is opened.
/// Some calls come anyway, abridged (`ToolCall.abridged`): those of a turn
/// not ended yet, those that show after a turn's last words (they decide
/// whether those words are its answer or commentary), and plans.
///
/// Every item from `start` through `end` is in `items` or in the range of
/// one of `work`'s blocks, so what a reader holds is one unbroken stretch
/// of the session.
public struct SessionPage: Codable, Sendable, Hashable {
  public var items: [SessionItem]
  public var work: [SessionWorkBlock]
  public var start: Int
  public var end: Int

  /// The messages a subscriber's snapshot holds, and each page back a chat
  /// asks for (`SessionTranscript`).
  public static let messages = 40

  public init(items: [SessionItem] = [], work: [SessionWorkBlock] = [], start: Int = 1, end: Int = 0) {
    self.items = items
    self.work = work
    self.start = start
    self.end = end
  }

  /// It covers nothing.
  public var isEmpty: Bool { end < start }

  /// A newer page of the same session (a snapshot, the saved newest page)
  /// joined onto this one: the newer page wins for what it covers, and
  /// what this one holds before it stays when it reaches up to it;
  /// otherwise the newer page replaces it, so what is held never has a
  /// gap. What this one holds whole stays whole where the newer page has
  /// it abridged or in a block: an item never changes.
  public func joined(withNewer newer: SessionPage) -> SessionPage {
    guard !newer.isEmpty else { return isEmpty ? newer : self }
    var joined = newer.keepingWhole(from: self)
    guard !isEmpty, start < newer.start, end >= newer.start - 1 else { return joined }
    let ids = Set(joined.items.map(\.id))
    joined.items = items.filter { $0.sequence < newer.start && !ids.contains($0.id) } + joined.items
    // A block that reaches into the newer page stays: what it stands for
    // below the newer page is in no other. The newer page's block of the
    // same turn stands for only its part from the newer page's start, and
    // is named after its own first item there; it ends on the same last
    // item, which no other turn's block does, so the held one takes its place.
    let reaching = work.filter { $0.sequences.lowerBound < newer.start }
    let reachingIDs = Set(reaching.map(\.id))
    let across = reaching.filter { $0.sequences.upperBound >= newer.start }
    joined.work = reaching + joined.work.filter { block in
      !reachingIDs.contains(block.id) && !across.contains { $0.sequences.upperBound == block.sequences.upperBound }
    }
    joined.start = start
    return joined
  }

  /// This page with the whole items of `range`, which it covers, in it, as
  /// fetched when a turn's work is opened: they take the place of what it
  /// held of that range, and of the blocks within it.
  public func filling(_ range: ClosedRange<Int>, with whole: [SessionItem]) -> SessionPage {
    var page = self
    let fetched = Set(whole.map(\.id))
    page.items = (items.filter { !range.contains($0.sequence) || !fetched.contains($0.id) }
      + whole.filter { range.contains($0.sequence) }).sorted { $0.sequence < $1.sequence }
    page.work = work.filter { !range.contains($0.sequences.lowerBound) || !range.contains($0.sequences.upperBound) }
    return page
  }

  /// It holds `range` whole: no part of it is outside the page.
  public func covers(_ range: ClosedRange<Int>) -> Bool { !isEmpty && start <= range.lowerBound && range.upperBound <= end }

  /// The ranges to fetch whole to open these blocks: theirs, joined with
  /// those of any block they overlap, so no block is left half fetched.
  public func ranges(opening blocks: [SessionWorkBlock]) -> [ClosedRange<Int>] {
    var ranges = blocks.map(\.sequences).sorted { $0.lowerBound < $1.lowerBound }
    var grew = true
    while grew {
      grew = false
      for block in work where !ranges.contains(where: { $0.contains(block.sequences.lowerBound) && $0.contains(block.sequences.upperBound) }) {
        guard let index = ranges.firstIndex(where: { $0.overlaps(block.sequences) }) else { continue }
        ranges[index] = min(ranges[index].lowerBound, block.sequences.lowerBound)...max(ranges[index].upperBound, block.sequences.upperBound)
        grew = true
      }
      ranges.sort { $0.lowerBound < $1.lowerBound }
      var merged: [ClosedRange<Int>] = []
      for range in ranges {
        if let last = merged.last, last.overlaps(range) || last.upperBound + 1 == range.lowerBound {
          merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
        } else {
          merged.append(range)
        }
      }
      ranges = merged
    }
    return ranges
  }

  /// What `held` holds whole in place of this page's abridged calls, and of
  /// blocks whose whole range it holds as items.
  private func keepingWhole(from held: SessionPage) -> SessionPage {
    guard !held.isEmpty else { return self }
    var whole: [String: SessionItem] = [:]
    for item in held.items {
      if case .toolCall(let call) = item.content, call.abridged == true { continue }
      whole[item.id] = item
    }
    var page = self
    page.items = items.map { item in
      guard case .toolCall(let call) = item.content, call.abridged == true, let kept = whole[item.id] else { return item }
      return kept
    }
    // Opened: every item of its range is held whole. A block over items
    // held abridged (a turn's calls, held while it ran) stays a block.
    let wholeSequences = Set(whole.values.map(\.sequence))
    let opened = work.filter { block in
      block.sequences.allSatisfy(wholeSequences.contains)
    }
    guard !opened.isEmpty else { return page }
    let ids = Set(opened.map(\.id))
    page.work = work.filter { !ids.contains($0.id) }
    let present = Set(page.items.map(\.id))
    let added = whole.values.filter { item in
      !present.contains(item.id) && opened.contains { $0.sequences.contains(item.sequence) }
    }
    page.items = (page.items + added).sorted { $0.sequence < $1.sequence }
    return page
  }
}

/// The tool calls and thoughts of one turn left out of a page
/// (`SessionPage`): where they show, when they ran and the range of the
/// session's items they lie in, so a reader shows the turn folded and
/// fetches that range whole when it is opened (`SessionItems`).
public struct SessionWorkBlock: Codable, Sendable, Hashable, Identifiable {
  /// The id of its first item as the turn shows it, which also names a
  /// turn that starts with it.
  public var id: String
  /// Where it shows: where its first item does (`sessionItemOrder`).
  public var sequence: Int
  public var start: ToolCallStart?
  /// When its first item, and the last of them, finished.
  public var firstAt: Date
  public var lastAt: Date
  /// The calls and thoughts in it that draw a row when the turn is open: a
  /// thought with nothing in it, and a visual reply's call that worked
  /// (the reply shows as its own item), draw none.
  public var steps: Int
  /// The sequences of its first and last items; the items between that a
  /// page holds are in its `items`.
  public var sequences: ClosedRange<Int>

  public init(id: String, sequence: Int, start: ToolCallStart?, firstAt: Date, lastAt: Date, steps: Int,
              sequences: ClosedRange<Int>) {
    self.id = id
    self.sequence = sequence
    self.start = start
    self.firstAt = firstAt
    self.lastAt = lastAt
    self.steps = steps
    self.sequences = sequences
  }
}

/// A session's items in the order they started. Items are numbered in the
/// order they finish, so a call that ran while others finished (a tool a
/// reply was written beside, a script whose visual reply was saved first)
/// would otherwise show after them. A call the server saw start says where
/// (`ToolCallStart`): right after the item it followed, among the calls
/// that followed that item in the order they started. Every other item
/// keeps its sequence, so items without a start never change order among
/// themselves, and a session with none shows as it was saved. An item in
/// progress without a start (a reply being written) comes last. One sort of
/// the placed calls and one merge: no clock and no repeated passes.
public func sessionItemOrder<Value>(_ items: [(start: ToolCallStart?, sequence: Int?, value: Value)]) -> [Value] {
  let placed = items.compactMap { item in item.start.map { (start: $0, value: item.value) } }
    .sorted { ($0.start.after, $0.start.order) < ($1.start.after, $1.start.order) }
  var ordered: [Value] = []
  var next = placed.startIndex
  for item in items where item.start == nil {
    guard let sequence = item.sequence else { continue }
    while next < placed.endIndex, placed[next].start.after < sequence {
      ordered.append(placed[next].value)
      next += 1
    }
    ordered.append(item.value)
  }
  ordered += placed[next...].map(\.value)
  return ordered + items.filter { $0.start == nil && $0.sequence == nil }.map(\.value)
}

/// A channel's main chat (no thread title) or one of its threads. The id is scoped to the channel.
public struct ChannelConversation: Codable, Sendable, Hashable {
  public var id: Int
  public var threadTitle: String?

  /// The channel's main chat: the runtime gives every thread a title, if only "Untitled thread".
  public var isMain: Bool { threadTitle == nil }

  public init(id: Int, threadTitle: String? = nil) {
    self.id = id
    self.threadTitle = threadTitle
  }
}

/// The speaker of an item in a chat with several: a channel by its identifier,
/// or another session that sent it through the Woven MCP, with the name it
/// had when it spoke. A message the server sent for a goal, a timer, a
/// wake-up or a scheduled task names that as its `source`.
public struct ItemAuthor: Codable, Sendable, Hashable {
  public var channelID: String?
  public var name: String
  public var sessionID: String?
  public var source: ItemSource?

  public var channelConversation: ChannelConversation?
  /// Another chat of the same channel may send messages without requesting a report.
  public var otherChannelChat: Bool?
  /// On a channel's message that is a session's report (its `source` is `subagent`): what it says.
  public var outcome: SubagentMark.Outcome?

  public init(channelID: String?, name: String, sessionID: String? = nil, source: ItemSource? = nil,
              channelConversation: ChannelConversation? = nil, outcome: SubagentMark.Outcome? = nil) {
    self.channelID = channelID
    self.name = name
    self.sessionID = sessionID
    self.source = source
    self.channelConversation = channelConversation
    self.outcome = outcome
  }

  /// What a channel said to another, without the line that names it to the model
  /// (`channels/src/tools.ts`). Only for a message to a channel whose author has a
  /// `channelID`: anyone may write the same words. It matches the whole line, as a name may
  /// hold any part of it, and the forms of earlier releases, which saved messages still have.
  public static func withoutChannelLine(_ text: String) -> String {
    guard text.hasPrefix("[Message from ") else { return text }
    let line = #/\[Message from \S+ "[\s\S]*?" \(id [^\s()]+\)(?: in its (?:main \S+|thread “[\s\S]*?”) \(conversation \d+\))?\]\n/#
    guard let match = text.prefixMatch(of: line.matchingSemantics(.unicodeScalar)) else { return text }
    return String(text[match.range.upperBound...])
  }
}

/// A file on a message: one the person attached, or one an agent handed
/// back (`send_file`). Its bytes are in the content store by digest.
public struct Attachment: Codable, Sendable, Hashable {
  public var name: String
  public var mimeType: String
  public var digest: String
  public var size: Int64

  public init(name: String, mimeType: String, digest: String, size: Int64) {
    self.name = name
    self.mimeType = mimeType
    self.digest = digest
    self.size = size
  }
}

/// What sort of activity a tool call is, for showing it.
public struct ToolKind: RawRepresentable, Codable, Sendable, Hashable {
  public var rawValue: String
  public init(rawValue: String) { self.rawValue = rawValue }

  public init(from decoder: any Decoder) throws {
    rawValue = try decoder.singleValueContainer().decode(String.self)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  public static let read = ToolKind(rawValue: "read")
  public static let edit = ToolKind(rawValue: "edit")
  public static let delete = ToolKind(rawValue: "delete")
  public static let move = ToolKind(rawValue: "move")
  public static let search = ToolKind(rawValue: "search")
  public static let execute = ToolKind(rawValue: "execute")
  public static let fetch = ToolKind(rawValue: "fetch")
  /// The runtime's reasoning, shown as activity; `output` is its text.
  public static let thinking = ToolKind(rawValue: "thinking")
  /// A plan or to-do list; `plan` holds its entries.
  public static let plan = ToolKind(rawValue: "plan")
  /// A child task (subagent); `output` is its result.
  public static let task = ToolKind(rawValue: "task")
  /// The runtime compacted the conversation's context: it summarised the
  /// history so far to free room. `output` is the summary it kept, when the
  /// runtime shares it; a failed one's `output` says what went wrong.
  public static let compaction = ToolKind(rawValue: "compaction")
  /// A script the model wrote that calls tools (a harness's code mode).
  /// `input` is the script's source as plain text, `output` what the script
  /// printed or returned, `failed` how it ended, and `calls` the tool calls
  /// it made.
  public static let code = ToolKind(rawValue: "code")
  /// Woven's `render_html`: the visual reply it published is its own item
  /// (`ItemContent.visualReply`), and the call does not carry it.
  public static let visualReply = ToolKind(rawValue: "visualReply")
  /// The model asked the person questions through its own question tool;
  /// `questions` holds each, with the answer once there is one. A finished
  /// call with no answers was dismissed, or the turn ended on it; a failed
  /// one's `output` says what went wrong.
  public static let question = ToolKind(rawValue: "question")
  public static let other = ToolKind(rawValue: "other")
}

/// One entry of a plan or to-do list.
public struct PlanEntry: Codable, Sendable, Hashable {
  public enum Status: String, Codable, Sendable, Hashable {
    case pending
    case inProgress
    case completed
  }

  public var text: String
  public var status: Status

  public init(text: String, status: Status) {
    self.text = text
    self.status = status
  }
}

/// A tool the runtime called, with its result once there is one.
public struct ToolCall: Codable, Sendable, Hashable {
  public var name: String
  /// The input as the runtime gave it, usually JSON text.
  public var input: String
  public var output: String?
  public var failed: Bool
  /// What the runtime calls this call, for people ("Read main.swift").
  public var title: String?
  public var kind: ToolKind?
  /// The entries, when this is a plan or to-do update.
  public var plan: [PlanEntry]?
  /// The tool calls a `.code` script made, in the order it made them. Each
  /// has its `name` and its arguments as compact JSON in `input`, cut to
  /// about 1,000 characters. Its `output` is nil while it runs, empty once
  /// it succeeded, and its error when it `failed`; a runtime that cannot
  /// tell when a call ends leaves it nil. So once the script has finished,
  /// a call with no output that has not failed succeeded.
  /// At most 100 are kept: past that, the first 99, then one last entry with
  /// no name whose `title` says how many more there were ("37 more tool
  /// calls").
  public var calls: [ToolCall]?
  /// The questions a `.question` call asked, in order.
  public var questions: [ToolQuestion]?
  /// Where the call started among the session's items, set by the server
  /// that ran it. A call that arrived already finished has none.
  public var start: ToolCallStart?
  /// True when its `input`, `output` and `calls` were left out, as a page
  /// (`SessionPage`) carries the calls it keeps (`input` is then empty), so
  /// a chat shows its messages without its work log. `SessionItems` with
  /// `ids` gives it whole. A thought is never abridged:
  /// its text is what a folded turn shows of it. A task handed to a
  /// subagent that its runtime reports as thinking (a `think` call given a
  /// `prompt` and a `description`) is.
  public var abridged: Bool?

  public init(name: String, input: String, output: String? = nil, failed: Bool = false, title: String? = nil,
              kind: ToolKind? = nil, plan: [PlanEntry]? = nil, calls: [ToolCall]? = nil, questions: [ToolQuestion]? = nil,
              start: ToolCallStart? = nil, abridged: Bool? = nil) {
    self.name = name
    self.input = input
    self.output = output
    self.failed = failed
    self.title = title
    self.kind = kind
    self.plan = plan
    self.calls = calls
    self.questions = questions
    self.start = start
    self.abridged = abridged
  }
}

/// Where a tool call started, counted by the server that ran it rather than
/// read from a clock. Items are numbered in the order they finish, so a
/// call that ran while others finished shows after item `after`, and after
/// the calls with the same `after` and a lower `order`.
public struct ToolCallStart: Codable, Sendable, Hashable {
  /// The sequence of the session's last saved item when the call started.
  public var after: Int
  /// Its place among the calls the server saw start.
  public var order: Int

  public init(after: Int, order: Int) {
    self.after = after
    self.order = order
  }
}

/// A question a `.question` call asked, and what the person answered.
public struct ToolQuestion: Codable, Sendable, Hashable {
  /// A short name for the question ("Favourite colour").
  public var title: String?
  public var text: String
  /// The answers offered; none when the person types theirs.
  public var options: [String]
  /// The options picked or the person's own words: nil until they answer,
  /// empty when they left this question unanswered.
  public var answer: [String]?

  public init(title: String? = nil, text: String, options: [String] = [], answer: [String]? = nil) {
    self.title = title
    self.text = text
    self.options = options
    self.answer = answer
  }
}

/// Something the server says in a chat rather than the person or the runtime.
public struct Notice: Codable, Sendable, Hashable {
  public struct Kind: RawRepresentable, Codable, Sendable, Hashable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
      rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(rawValue)
    }

    /// The runtime no longer has this chat's native session; offer to continue.
    public static let nativeSessionGone = Kind(rawValue: "nativeSessionGone")
    /// The person continued the chat after its native session was lost; a
    /// new one takes over from here.
    public static let nativeSessionContinued = Kind(rawValue: "nativeSessionContinued")
    /// The chat moved to another folder or machine; a new native session
    /// takes over there.
    public static let sessionMoved = Kind(rawValue: "sessionMoved")
    /// A turn failed.
    public static let failure = Kind(rawValue: "failure")
    /// The server stopped while a turn was running; its reply may be cut short.
    public static let interrupted = Kind(rawValue: "interrupted")
    /// A turn ended, saved when it did, so every view times the turn the
    /// same. Its text is "stopped" when Stop was asked while the turn ran,
    /// "moved" when it stopped for a move after which the agent goes on
    /// where the chat moved, else empty. `ran` is the harness and model
    /// that answered in it.
    /// Views draw no row for it.
    public static let turnEnded = Kind(rawValue: "turnEnded")
    /// The chat switched to another harness (`from`, `to`), saved before the
    /// person's message that it goes with; `handoff` says what the harness
    /// it switched to was given, or that it could not start.
    public static let harnessSwitched = Kind(rawValue: "harnessSwitched")
    /// The chat's model or thinking level is not what its last turn ran
    /// with (`from`, `to`, each with only what changed), saved before the
    /// turn that runs with it.
    public static let modelChanged = Kind(rawValue: "modelChanged")
  }

  public var kind: Kind
  /// What it says, in words: what an agent reading the chat reads.
  public var text: String
  /// What the chat ran with before and after a switch or change.
  public var from: RuntimeStamp?
  public var to: RuntimeStamp?
  /// What a switch handed the harness it switched to.
  public var handoff: Handoff?
  /// The harness and model that answered in the turn a `turnEnded` ends.
  public var ran: RuntimeStamp?
  /// The subagents a notice about subagents names (`SubagentMark`).
  public var subagents: [SubagentMark]?
  /// What a notice about watched pull requests told of each (`PullRequestMark`).
  public var pullRequests: [PullRequestMark]?

  public init(kind: Kind, text: String, from: RuntimeStamp? = nil, to: RuntimeStamp? = nil, handoff: Handoff? = nil,
              ran: RuntimeStamp? = nil, subagents: [SubagentMark]? = nil, pullRequests: [PullRequestMark]? = nil) {
    self.kind = kind
    self.text = text
    self.from = from
    self.to = to
    self.handoff = handoff
    self.ran = ran
    self.subagents = subagents
    self.pullRequests = pullRequests
  }

  /// What a chat that switched harness handed the harness it switched to.
  public struct Handoff: Codable, Sendable, Hashable {
    /// It picked up the native session it had in this chat before and was
    /// given what was said since (`delta`), or started a new one given the
    /// conversation so far (`full`).
    public var strategy: Strategy
    /// The first and last items it was given, by sequence; none when
    /// nothing was said that it lacked.
    public var first: Int?
    public var last: Int?
    /// It could not start, so the chat stayed with the harness it had.
    public var failed: Bool?

    public enum Strategy: String, Codable, Sendable, Hashable {
      case delta
      case full
    }

    public init(strategy: Strategy, first: Int? = nil, last: Int? = nil, failed: Bool? = nil) {
      self.strategy = strategy
      self.first = first
      self.last = last
      self.failed = failed
    }
  }
}

/// A harness with the model and thinking level it ran with, by the
/// runtime's own identifiers and, when it said them, their names.
public struct RuntimeStamp: Codable, Sendable, Hashable {
  public var runtime: RuntimeKind
  public var model: String?
  public var modelName: String?
  public var thinking: String?
  public var thinkingName: String?

  public init(runtime: RuntimeKind, model: String? = nil, modelName: String? = nil, thinking: String? = nil,
              thinkingName: String? = nil) {
    self.runtime = runtime
    self.model = model
    self.modelName = modelName
    self.thinking = thinking
    self.thinkingName = thinkingName
  }
}

/// A visual reply: self-contained HTML an agent published in the chat with
/// `render_html`. It is not an app. Its HTML is stored once, in the
/// content store by digest; another machine fetches it when it is opened.
public struct VisualReply: Codable, Sendable, Hashable {
  public var title: String
  /// The height it starts at, in points, before it has measured itself.
  public var height: Int
  /// How wide it needs to be, in points; none fills the chat's width.
  public var width: Int?
  public var digest: String
  public var size: Int64
  /// Whether the page starts with its own title (its first text a heading
  /// or a table's caption that reads as the title), read from its source
  /// when it was published. None when it was not read (a channel's visual reply).
  public var opensWithTitle: Bool?

  public init(title: String, height: Int, width: Int? = nil, digest: String, size: Int64, opensWithTitle: Bool? = nil) {
    self.title = title
    self.height = height
    self.width = width
    self.digest = digest
    self.size = size
    self.opensWithTitle = opensWithTitle
  }

  /// Whether `lead` (a page's first heading or caption) reads as `title`.
  public static func lead(_ lead: String, isTitle title: String) -> Bool {
    let own = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return !own.isEmpty && lead.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(own) == .orderedSame
  }

  /// The page's first text in its source, when it is inside a heading or a
  /// table's caption: that element's text, whitespace collapsed; empty when
  /// the first text is anything else or there is none. It reads as the
  /// page's own report reads the page once shown, except that it cannot see
  /// styles or scripts: text a style hides, or a heading a script writes,
  /// can make the two differ. An empty `<svg>` before any text counts as a
  /// drawing its script fills with text of its own.
  /// The named character references a generated page commonly writes in a
  /// heading; others stay as written.
  private static let namedCharacters: [String: Unicode.Scalar] = [
    "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}",
    "mdash": "\u{2014}", "ndash": "\u{2013}", "hellip": "\u{2026}", "lsquo": "\u{2018}", "rsquo": "\u{2019}",
    "ldquo": "\u{201C}", "rdquo": "\u{201D}", "copy": "\u{A9}", "reg": "\u{AE}", "trade": "\u{2122}",
    "times": "\u{D7}", "middot": "\u{B7}", "bull": "\u{2022}", "deg": "\u{B0}", "euro": "\u{20AC}",
    "pound": "\u{A3}", "yen": "\u{A5}", "cent": "\u{A2}", "laquo": "\u{AB}", "raquo": "\u{BB}",
  ]

  public static func sourceLead(html: String) -> String {
    let s = Array(html.unicodeScalars)
    var i = 0
    // The heading and caption tags open now, each once, the latest last.
    var headings: [String] = []
    var collecting: String?
    var text = ""
    func lower(_ range: Range<Int>) -> String { String(String.UnicodeScalarView(s[range])).lowercased() }
    // Whether `needle` (lowercase) starts at `j`, ignoring case.
    func at(_ j: Int, _ needle: String) -> Bool {
      let n = needle.unicodeScalars.count
      return j + n <= s.count && lower(j..<(j + n)) == needle
    }
    func find(_ needle: String, from start: Int, within limit: Int = .max) -> Int? {
      guard let first = needle.unicodeScalars.first else { return nil }
      var j = start
      while j < s.count, j - start <= limit {
        if (s[j] == first || String(s[j]).lowercased() == String(first)), at(j, needle) { return j }
        j += 1
      }
      return nil
    }
    func finish() -> String {
      // A line break the page draws (`<br>`) stays one; the source's own do not.
      text.split(separator: "\u{2028}", omittingEmptySubsequences: false)
        .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    while i < s.count {
      if s[i] == "<" {
        if at(i, "<!--") { i = (find("-->", from: i + 4) ?? s.count - 3) + 3; continue }
        var j = i + 1
        let closing = j < s.count && s[j] == "/"
        if closing { j += 1 }
        let nameStart = j
        while j < s.count, s[j].properties.isAlphabetic || ("0"..."9").contains(s[j]) { j += 1 }
        let name = lower(nameStart..<j)
        // The rest of the tag, past any quoted attribute.
        var quote: Unicode.Scalar?
        while j < s.count, quote != nil || s[j] != ">" {
          if let q = quote { if s[j] == q { quote = nil } } else if s[j] == "\"" || s[j] == "'" { quote = s[j] }
          j += 1
        }
        i = j + 1
        if name.isEmpty { continue }
        if !closing, ["script", "style", "template", "noscript", "title"].contains(name) {
          i = find("</" + name, from: i).map { k in (find(">", from: k) ?? s.count - 1) + 1 } ?? s.count
          continue
        }
        // An empty drawing before any text is one its script fills, and the
        // text it draws (a chart's labels) comes first once shown.
        if !closing, collecting == nil, name == "svg" {
          var k = i
          while k < s.count, s[k].properties.isWhitespace { k += 1 }
          if s[j - 1] == "/" || at(k, "</svg") { return "" }
        }
        let heading = ["h1", "h2", "h3", "h4", "h5", "h6", "caption"].contains(name)
        if let open = collecting {
          if closing, name == open { return finish() }
          if name == "br" { text += "\u{2028}" }
          continue
        }
        if heading {
          headings.removeAll { $0 == name }
          if !closing { headings.append(name) }
        }
        continue
      }
      // A character, or an entity standing for one.
      var scalar = s[i]
      var next = i + 1
      if scalar == "&", let end = find(";", from: i, within: 10) {
        let entity = lower((i + 1)..<end)
        let named = Self.namedCharacters
        let number = entity.hasPrefix("#x") ? UInt32(entity.dropFirst(2), radix: 16)
          : entity.hasPrefix("#") ? UInt32(entity.dropFirst()) : nil
        if let found = named[entity] ?? number.flatMap(Unicode.Scalar.init) { scalar = found; next = end + 1 }
      }
      i = next
      if collecting != nil { text.unicodeScalars.append(scalar == "\u{2028}" ? " " : scalar); continue }
      if scalar.properties.isWhitespace { continue }
      guard let open = headings.last else { return "" }
      collecting = open
      text.unicodeScalars.append(scalar)
    }
    return collecting == nil ? "" : finish()
  }
}

/// What a session item holds. Encoded with a `type` field.
public enum ItemContent: Codable, Sendable, Hashable {
  /// In a channel, `steering` means the message joined an already running turn.
  case userMessage(text: String, attachments: [Attachment] = [], steering: Bool = false)
  /// An agent's words, and the files it handed back with `send_file`.
  case assistantMessage(text: String, attachments: [Attachment] = [])
  case toolCall(ToolCall)
  case notice(Notice)
  case visualReply(VisualReply)

  private enum Key: String, CodingKey { case type, text, attachments, steering, call, notice, visualReply }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    switch try container.decode(String.self, forKey: .type) {
    case "userMessage":
      self = .userMessage(text: try container.decode(String.self, forKey: .text),
                          attachments: try container.decodeIfPresent([Attachment].self, forKey: .attachments) ?? [],
                          steering: try container.decodeIfPresent(Bool.self, forKey: .steering) ?? false)
    case "assistantMessage":
      self = .assistantMessage(text: try container.decode(String.self, forKey: .text),
                               attachments: try container.decodeIfPresent([Attachment].self, forKey: .attachments) ?? [])
    case "toolCall": self = .toolCall(try container.decode(ToolCall.self, forKey: .call))
    case "notice": self = .notice(try container.decode(Notice.self, forKey: .notice))
    case "visualReply": self = .visualReply(try container.decode(VisualReply.self, forKey: .visualReply))
    case let other:
      throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown item type \(other)")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Key.self)
    switch self {
    case .userMessage(let text, let attachments, let steering):
      try container.encode("userMessage", forKey: .type)
      if steering { try container.encode(true, forKey: .steering) }
      try container.encode(text, forKey: .text)
      if !attachments.isEmpty { try container.encode(attachments, forKey: .attachments) }
    case .assistantMessage(let text, let attachments):
      try container.encode("assistantMessage", forKey: .type)
      try container.encode(text, forKey: .text)
      if !attachments.isEmpty { try container.encode(attachments, forKey: .attachments) }
    case .toolCall(let call):
      try container.encode("toolCall", forKey: .type)
      try container.encode(call, forKey: .call)
    case .notice(let notice):
      try container.encode("notice", forKey: .type)
      try container.encode(notice, forKey: .notice)
    case .visualReply(let reply):
      try container.encode("visualReply", forKey: .type)
      try container.encode(reply, forKey: .visualReply)
    }
  }
}

/// An item that has started but not finished. It is never stored; when it
/// finishes it becomes the `SessionItem` with the same `id`.
public struct LiveItem: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var content: ItemContent

  public init(id: String, content: ItemContent) {
    self.id = id
    self.content = content
  }
}

/// Whether a turn is running. Live state on the owning server only.
public enum RunState: String, Codable, Sendable, Hashable {
  case idle
  case running
  /// The native session is gone; the chat can only be read until the person
  /// continues it.
  case nativeSessionGone
}

/// What one session on the server asked is doing now. Live state.
public struct SessionRunState: Codable, Sendable, Hashable {
  public var sessionID: String
  public var run: RunState
  /// What the turn waits on the person for: an approval, a question or a
  /// form (the oldest open one); nil when nothing waits.
  public var awaiting: Prompt.Kind?

  public init(sessionID: String, run: RunState, awaiting: Prompt.Kind? = nil) {
    self.sessionID = sessionID
    self.run = run
    self.awaiting = awaiting
  }
}

/// One answer a prompt offers.
public struct PromptOption: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var name: String
  public var detail: String?
  /// For an approval, the option that allows this one request only.
  public var allowsOnce: Bool

  public init(id: String, name: String, detail: String? = nil, allowsOnce: Bool = false) {
    self.id = id
    self.name = name
    self.detail = detail
    self.allowsOnce = allowsOnce
  }

}

/// One field of a form a runtime asks the person to fill in.
public struct PromptField: Codable, Sendable, Hashable, Identifiable {
  public enum Kind: String, Codable, Sendable, Hashable {
    case text
    /// One of `options`; the value is an option's `id`, or the person's own
    /// words when `ownAnswer` is set.
    case choice
    /// Any of `options`; the value is an array of option ids, which may
    /// hold the person's own words when `ownAnswer` is set.
    case choices
    case number
    case integer
    case boolean
  }

  /// The key the answer gives this field's value under.
  public var id: String
  public var title: String
  public var detail: String?
  public var kind: Kind
  public var required: Bool
  public var options: [PromptOption]
  /// For a choice or choices, whether an answer in the person's own words
  /// is taken as well as the options.
  public var ownAnswer: Bool
  /// The value the field starts with.
  public var initial: JSONValue?
  public var placeholder: String?
  public var multiline: Bool
  /// Bounds of a number, or of a text's length or a choice count.
  public var minimum: Double?
  public var maximum: Double?

  public init(id: String, title: String, detail: String? = nil, kind: Kind = .text, required: Bool = true,
              options: [PromptOption] = [], ownAnswer: Bool = false, initial: JSONValue? = nil, placeholder: String? = nil,
              multiline: Bool = false, minimum: Double? = nil, maximum: Double? = nil) {
    self.id = id
    self.title = title
    self.detail = detail
    self.kind = kind
    self.required = required
    self.options = options
    self.ownAnswer = ownAnswer
    self.initial = initial
    self.placeholder = placeholder
    self.multiline = multiline
    self.minimum = minimum
    self.maximum = maximum
  }
}

/// Something the runtime waits on the person for, in one shape for every
/// runtime: an approval (pick one of `options`), a question (pick one of
/// `options`, or answer in text when there are none), or a form (fill in
/// `fields`).
public struct Prompt: Codable, Sendable, Hashable, Identifiable {
  public enum Kind: String, Codable, Sendable, Hashable {
    case approval
    case question
    case form
  }

  public var id: String
  public var kind: Kind
  public var text: String
  public var options: [PromptOption]
  public var fields: [PromptField]
  public var secret: SecretCard?

  public init(id: String, kind: Kind, text: String, options: [PromptOption] = [], fields: [PromptField] = []) {
    self.id = id
    self.kind = kind
    self.text = text
    self.options = options
    self.fields = fields
  }
}

/// The person's answer to a prompt. Encoded with a `type` field.
public enum PromptAnswer: Codable, Sendable, Hashable {
  /// One of the prompt's options, by `id`.
  case option(String)
  /// Free text, for a question without options or one that takes the
  /// person's own answer.
  case text(String)
  /// A form's values, by field `id`.
  case values([String: JSONValue])
  /// The person declined to answer.
  case declined

  private enum Key: String, CodingKey { case type, id, text, values }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    switch try container.decode(String.self, forKey: .type) {
    case "option": self = .option(try container.decode(String.self, forKey: .id))
    case "text": self = .text(try container.decode(String.self, forKey: .text))
    case "values": self = .values(try container.decode([String: JSONValue].self, forKey: .values))
    case "declined": self = .declined
    case let other:
      throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown answer type \(other)")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Key.self)
    switch self {
    case .option(let id):
      try container.encode("option", forKey: .type)
      try container.encode(id, forKey: .id)
    case .text(let text):
      try container.encode("text", forKey: .type)
      try container.encode(text, forKey: .text)
    case .values(let values):
      try container.encode("values", forKey: .type)
      try container.encode(values, forKey: .values)
    case .declined:
      try container.encode("declined", forKey: .type)
    }
  }
}

/// One value a session setting can take, as the runtime reports it.
public struct SessionOption: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var name: String
  public var detail: String?

  public init(id: String, name: String, detail: String? = nil) {
    self.id = id
    self.name = name
    self.detail = detail
  }
}

/// A slash command the runtime offers in the composer.
public struct SessionCommand: Codable, Sendable, Hashable {
  public var name: String
  public var detail: String?
  public var hint: String?

  public init(name: String, detail: String? = nil, hint: String? = nil) {
    self.name = name
    self.detail = detail
    self.hint = hint
  }
}

/// A session's model, thinking level, permission mode and speed, what each
/// can be, and its slash commands: one shape for every runtime. The lists are
/// what the runtime reports while its process runs; they are empty otherwise.
public struct SessionConfiguration: Codable, Sendable, Hashable {
  /// Present for machine discovery. An explicit empty list means this model has no thinking levels.
  public var modelThinkingLevels: [String: [SessionOption]]?
  public var model: String?
  public var thinking: String?
  public var permission: String?
  /// The speed the model runs at: one of `speeds`, or nil when it has none.
  public var speed: String?
  public var models: [SessionOption]
  public var thinkingLevels: [SessionOption]
  public var permissionModes: [SessionOption]
  /// The speeds the current model offers this account, slowest first, the
  /// first being its standard speed; empty when it offers only one.
  public var speeds: [SessionOption]
  /// Each model's speeds on the machine's sign-in, for those with more than
  /// one, as its server last read them: what a new chat offers before its
  /// runtime starts (`GetRuntimeConfiguration`); empty elsewhere.
  public var modelSpeeds: [String: [SessionOption]]
  public var commands: [SessionCommand]
  /// The session's goal, so a goal set or cleared from any UI reaches every
  /// open view at once.
  public var goal: String?
  /// True while the runtime opens for the first time on its machine, which
  /// knows none of its options yet: the next configuration brings them.
  public var awaitingOptions: Bool?
  /// The harness this is the configuration of, as a session's server says
  /// it: the chat's own, so a switch to another reaches every open view.
  public var runtime: RuntimeKind?

  public init(model: String? = nil, thinking: String? = nil, permission: String? = nil, speed: String? = nil,
              models: [SessionOption] = [], thinkingLevels: [SessionOption] = [], permissionModes: [SessionOption] = [],
              speeds: [SessionOption] = [], modelSpeeds: [String: [SessionOption]] = [:], commands: [SessionCommand] = [],
              goal: String? = nil, awaitingOptions: Bool? = nil, runtime: RuntimeKind? = nil) {
    self.model = model
    self.thinking = thinking
    self.permission = permission
    self.speed = speed
    self.models = models
    self.thinkingLevels = thinkingLevels
    self.permissionModes = permissionModes
    self.speeds = speeds
    self.modelSpeeds = modelSpeeds
    self.commands = commands
    self.goal = goal
    self.awaitingOptions = awaitingOptions
    self.runtime = runtime
  }
}

/// Everything a subscriber needs before live events: the newest page of
/// finished items (`SessionPage`, older ones from `SessionTranscript`), the
/// items in progress, whole, run state, open prompts and the configuration,
/// all taken at one instant.
public struct SessionSnapshot: Codable, Sendable, Hashable {
  public var session: Session
  public var page: SessionPage
  public var inProgress: [LiveItem]
  public var run: RunState
  public var prompts: [Prompt]
  public var configuration: SessionConfiguration

  public init(session: Session, page: SessionPage, inProgress: [LiveItem], run: RunState, prompts: [Prompt],
              configuration: SessionConfiguration = SessionConfiguration()) {
    self.session = session
    self.page = page
    self.inProgress = inProgress
    self.run = run
    self.prompts = prompts
    self.configuration = configuration
  }
}

/// A live event of a session. Encoded with a `type` field.
public enum SessionEvent: Codable, Sendable, Hashable {
  /// An item started: assistant text that will arrive, or a tool call underway.
  case itemStarted(LiveItem)
  /// More text for an assistant item in progress.
  case text(itemID: String, delta: String)
  /// A tool call in progress changed. Output it had keeps unless this one has some.
  case toolActivity(itemID: String, call: ToolCall)
  /// More output for a tool call in progress.
  case toolOutput(itemID: String, delta: String)
  /// An item finished and is now stored in the library.
  case itemFinished(SessionItem)
  /// An item in progress ended without being saved; forget it.
  case itemDropped(itemID: String)
  case runState(RunState)
  /// The runtime is waiting for an answer.
  case awaiting(Prompt)
  /// A prompt was answered or withdrawn.
  case answered(promptID: String)
  /// The model, thinking level, permission mode or what they can be changed.
  case configuration(SessionConfiguration)

  private enum Key: String, CodingKey { case type, item, itemID, delta, call, run, prompt, promptID, configuration }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    switch try container.decode(String.self, forKey: .type) {
    case "itemStarted": self = .itemStarted(try container.decode(LiveItem.self, forKey: .item))
    case "text": self = .text(itemID: try container.decode(String.self, forKey: .itemID),
                              delta: try container.decode(String.self, forKey: .delta))
    case "toolActivity": self = .toolActivity(itemID: try container.decode(String.self, forKey: .itemID),
                                              call: try container.decode(ToolCall.self, forKey: .call))
    case "toolOutput": self = .toolOutput(itemID: try container.decode(String.self, forKey: .itemID),
                                          delta: try container.decode(String.self, forKey: .delta))
    case "itemFinished": self = .itemFinished(try container.decode(SessionItem.self, forKey: .item))
    case "itemDropped": self = .itemDropped(itemID: try container.decode(String.self, forKey: .itemID))
    case "runState": self = .runState(try container.decode(RunState.self, forKey: .run))
    case "awaiting": self = .awaiting(try container.decode(Prompt.self, forKey: .prompt))
    case "answered": self = .answered(promptID: try container.decode(String.self, forKey: .promptID))
    case "configuration": self = .configuration(try container.decode(SessionConfiguration.self, forKey: .configuration))
    case let other:
      throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown event type \(other)")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Key.self)
    switch self {
    case .itemStarted(let item):
      try container.encode("itemStarted", forKey: .type)
      try container.encode(item, forKey: .item)
    case .text(let itemID, let delta):
      try container.encode("text", forKey: .type)
      try container.encode(itemID, forKey: .itemID)
      try container.encode(delta, forKey: .delta)
    case .toolActivity(let itemID, let call):
      try container.encode("toolActivity", forKey: .type)
      try container.encode(itemID, forKey: .itemID)
      try container.encode(call, forKey: .call)
    case .toolOutput(let itemID, let delta):
      try container.encode("toolOutput", forKey: .type)
      try container.encode(itemID, forKey: .itemID)
      try container.encode(delta, forKey: .delta)
    case .itemFinished(let item):
      try container.encode("itemFinished", forKey: .type)
      try container.encode(item, forKey: .item)
    case .itemDropped(let itemID):
      try container.encode("itemDropped", forKey: .type)
      try container.encode(itemID, forKey: .itemID)
    case .runState(let run):
      try container.encode("runState", forKey: .type)
      try container.encode(run, forKey: .run)
    case .awaiting(let prompt):
      try container.encode("awaiting", forKey: .type)
      try container.encode(prompt, forKey: .prompt)
    case .answered(let promptID):
      try container.encode("answered", forKey: .type)
      try container.encode(promptID, forKey: .promptID)
    case .configuration(let configuration):
      try container.encode("configuration", forKey: .type)
      try container.encode(configuration, forKey: .configuration)
    }
  }
}

/// A directory on one machine, which owns it, in one project.
public struct Folder: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var machineID: String
  public var projectID: String
  public var path: String
  /// The server made the directory (rather than the person linking one), so
  /// deleting the folder may delete the directory too.
  public var managed: Bool
  /// Other directories on the machine its agents may use.
  public var references: [String]
  /// The folder new chats in its project use on its machine.
  public var current: Bool
  public var createdAt: Date

  public init(id: String, machineID: String, projectID: String, path: String, managed: Bool = false,
              references: [String] = [], current: Bool = true, createdAt: Date) {
    self.id = id
    self.machineID = machineID
    self.projectID = projectID
    self.path = path
    self.managed = managed
    self.references = references
    self.current = current
    self.createdAt = createdAt
  }
}

/// A project: one name in the sidebar, linked to a folder on each of its devices. Its
/// notes and apps are in the library, whichever devices it has.
public struct Project: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var name: String
  public var pinned: Bool
  /// Order in the sidebar, lowest first.
  public var position: Int
  /// The device new chats start on while it is online, as the person chose it; nil for
  /// its first device.
  public var defaultMachineID: String?
  /// Where a new chat starts now, as the server answering sees its machines: the
  /// default device while it is online, else the first of its devices online, else the
  /// default. Nil with no folders.
  public var preferredMachineID: String?
  /// Its folders, its devices in the order they joined, and on each device the
  /// earlier folders after the current one.
  public var folders: [Folder]
  public var createdAt: Date

  public init(id: String, name: String, pinned: Bool = false, position: Int = 0, defaultMachineID: String? = nil,
              preferredMachineID: String? = nil, folders: [Folder] = [], createdAt: Date) {
    self.id = id
    self.name = name
    self.pinned = pinned
    self.position = position
    self.defaultMachineID = defaultMachineID
    self.preferredMachineID = preferredMachineID
    self.folders = folders
    self.createdAt = createdAt
  }

  /// Its devices, in the order they joined.
  public var machineIDs: [String] {
    var seen = Set<String>()
    return folders.map(\.machineID).filter { seen.insert($0).inserted }
  }

  /// The folder new chats on `machineID` use.
  public func current(on machineID: String) -> Folder? {
    folders.first { $0.machineID == machineID && $0.current }
  }
}

/// One directory on a machine and the directories directly inside it.
public struct DirectoryListing: Codable, Sendable, Hashable {
  public struct Entry: Codable, Sendable, Hashable {
    public var name: String
    public var path: String

    public init(name: String, path: String) {
      self.name = name
      self.path = path
    }
  }

  public var path: String
  /// Nil at the root.
  public var parent: String?
  /// Sorted by name; hidden ones are left out.
  public var directories: [Entry]
  /// More directories exist than were listed.
  public var truncated: Bool

  public init(path: String, parent: String?, directories: [Entry], truncated: Bool) {
    self.path = path
    self.parent = parent
    self.directories = directories
    self.truncated = truncated
  }
}

/// A synced setting. The newest write of a key wins.
public struct Setting: Codable, Sendable, Hashable {
  public var key: String
  public var value: JSONValue

  public init(key: String, value: JSONValue) {
    self.key = key
    self.value = value
  }
}

/// A change to the library this server holds: its `changed` counter moved.
public struct LibraryEvent: Codable, Sendable, Hashable {
  public var changed: Int64
  /// The synced tables written since the previous event; every table in the
  /// subscription's first reply.
  public var tables: [String]
  /// The sessions whose rows, titles, items or links were written since the previous
  /// event, when they are few (`fewSessions`), so a list reads only those
  /// again; nil when they are many, and in the subscription's first reply.
  public var sessions: [String]?

  /// The most sessions an event names.
  public static let fewSessions = 32

  public init(changed: Int64, tables: [String], sessions: [String]? = nil) {
    self.changed = changed
    self.tables = tables
    self.sessions = sessions
  }
}

/// How chats are named from the person's first message. The words they start
/// with name every chat at once; with generation on (unless turned off), the
/// title runtime's short title then replaces them. Settings left unset take
/// the defaults here.
public enum ConversationTitles {
  /// The title a chat the person starts has until its first message names it.
  public static let untitled = "New Chat"

  public static let enabledSetting = "titles.enabled"
  public static let modelSetting = "titles.model"
  public static let thinkingSetting = "titles.thinking"

  public static let enabledByDefault = true
  public static let defaultModel = "gpt-6-luna"
  public static let defaultThinking = "medium"

  /// A title still waiting for the first message.
  public static func isUntitled(_ title: String) -> Bool {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty || trimmed == untitled
  }

  /// The first words of `text`, at most `maximumWords` and 50 characters,
  /// ending with "…" when cut short; nil when it has none.
  public static func firstWords(_ text: String, maximumWords: Int = 6) -> String? {
    let words = text.split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty else { return nil }
    var title = ""
    for word in words.prefix(maximumWords) {
      let next = title.isEmpty ? String(word) : title + " " + word
      guard next.count <= 50 else { break }
      title = next
    }
    if title.isEmpty { title = String(words[0].prefix(49)) }
    return title.count < words.joined(separator: " ").count ? title + "…" : title
  }
}
