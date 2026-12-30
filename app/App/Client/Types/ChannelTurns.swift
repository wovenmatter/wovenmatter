import Foundation
import WovenProtocol

/// One row of the chat: a user message or a channel's work and its answer. Group before
/// paging so a page boundary never separates a note from the reply it belongs to.
struct ChannelTurn: Identifiable {
    enum ID: Hashable {
        case user(Int)
        case working(Int)
        case reply(Int)
        /// What a turn started or published before a message steered into it.
        case published(Int)
    }

    let id: ID
    let startedAt: Date?
    let commentary: [ChannelDisplayEntry]
    let messages: [ChannelDisplayEntry]
    var streaming: String?

    var isRunning: Bool {
        if case .working = id { return true }
        return false
    }

    /// Keep the latest note through thinking, a tool round and an empty assistant_start.
    /// An open disclosure already shows that note, so it isn't repeated below the work.
    func liveText(expanded: Bool) -> String? {
        guard isRunning else { return nil }
        if let streaming, !streaming.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return streaming }
        return expanded ? nil : commentary.last?.text
    }

    /// The entry a row is found by, once it has one. Its id is not enough: a report's row comes and goes,
    /// and a message steered into a turn divides its row while it shows.
    var place: Int? { messages.first?.id ?? commentary.last?.id }
    private var end: Int { (isRunning ? nil : messages.last?.id ?? commentary.last?.id) ?? .max }

    /// The row that has the entry `place`, else the next one.
    static func index(of place: Int, in turns: [Self]) -> Int? { turns.firstIndex { $0.end >= place } }

    /// Each pane pins the first turn it has shown, by its place. A reply extends
    /// the window without pushing older turns off the top.
    static func shown(_ turns: [Self], from place: Int?, newest: Int) -> ArraySlice<Self> {
        if let place, let index = index(of: place, in: turns) { return turns[index...] }
        return turns.suffix(newest)
    }

    /// What to keep where it was as the rows change.
    enum Hold: Equatable {
        /// No row came or went at or above the one being read.
        case unchanged
        case row(ID, top: CGFloat)
        /// None of what shows, or comes after it, is left.
        case none
    }

    /// Holds the row at the top of what shows (`visible`) as `rows`, with these `tops`, become `turns`, or the
    /// next one left when it goes. The channel's machine leaving or coming back numbers the entries anew.
    static func hold(_ rows: ArraySlice<Self>, tops: [CGFloat], visible: CGFloat, in turns: ArraySlice<Self>) -> Hold {
        guard !rows.isEmpty, rows.count == tops.count else { return .unchanged }
        let reading = tops.lastIndex { $0 <= visible } ?? 0
        if turns.prefix(reading + 1).map(\.id) == rows.prefix(reading + 1).map(\.id) { return .unchanged }
        for (row, top) in zip(rows, tops).dropFirst(reading) {
            guard let entry = row.messages.first ?? row.commentary.last else { continue }
            if let now = turns.first(where: { turn in (turn.messages + turn.commentary).contains { $0.isSame(as: entry) } }) {
                return .row(now.id, top: top)
            }
        }
        return .none
    }

    /// The entries in `quiet` (`ChannelDisplayEntry.quietReports`) time their turns as the others do, without a row.
    static func rows(_ entries: [ChannelDisplayEntry], running: Bool, streaming: String?, startedAt: Date?, quiet: Set<Int> = []) -> [Self] {
        var rows: [Self] = []
        var input: ChannelDisplayEntry?
        var notes: [ChannelDisplayEntry] = []
        var output: [ChannelDisplayEntry] = []
        func finish() {
            if let last = output.last ?? notes.last {
                rows.append(Self(id: .reply(last.id), startedAt: input?.createdAt, commentary: notes, messages: output))
            }
            input = nil
            notes = []
            output = []
        }
        for entry in entries {
            if entry.isUser {
                // Stopping during a tool can leave no final assistant entry. Only a
                // steer may carry the clock, notes or publications into this input.
                if !entry.isSteering { finish() }
                if input == nil { input = entry }
                if quiet.contains(entry.id) { continue }
                // A session stays where it was started, before what was said after it. The turn goes on below.
                if let last = output.last, output.contains(where: { !$0.sessions.isEmpty }) {
                    rows.append(Self(id: .published(last.id), startedAt: nil, commentary: [], messages: output))
                    output = []
                }
                rows.append(Self(id: .user(entry.id), startedAt: nil, commentary: [], messages: [entry]))
            } else if entry.isCommentary {
                notes.append(entry)
            } else {
                output.append(entry)
                // A file (including its caption), visual or started session comes mid-turn, not as a final answer.
                if entry.isPublication && !entry.isStopped && entry.error == nil { continue }
                finish()
            }
        }
        // A final entry arrives just before run.end. Don't put a second Working
        // row under an answer that has already replaced the live text.
        let hasWork = input != nil || !notes.isEmpty || !output.isEmpty || entries.isEmpty
        if (running && hasWork) || streaming != nil {
            rows.append(Self(id: .working(input?.id ?? 0), startedAt: input?.createdAt ?? startedAt,
                             commentary: notes, messages: output, streaming: streaming))
        } else {
            finish()
        }
        return rows
    }
}

/// What the user can do about a failed reply.
enum ChannelReplyIssue: Equatable, Sendable {
    /// The model's provider isn't signed in, or its key was refused.
    case signIn
    /// The model hit a usage limit or ran out of credits.
    case limit
}

// MARK: - Conversations

/// Who sent a channel a message, when not the person: an agent session, a chat of
/// another channel, or, with neither id, an agent outside Woven Matter.
struct ChannelMessageSender: Equatable, Sendable {
    /// Its name when it sent the message.
    let name: String
    var sessionID: String?
    var channelID: String?
    /// The chat of the other channel it was sent from.
    var conversationID: Int?
    /// What made the server send it on the sender's behalf.
    var source: ItemSource?
    var outcome: SubagentMark.Outcome?

    /// The message is the session's report to the channel that started it: what its turn came to, or that it needs input.
    var report: SubagentMark.Outcome? { source == .subagent ? outcome ?? .finished : nil }
    /// A timer or wake-up of the channel's own sent it.
    var isTimer: Bool { source == .timer || source == .wakeUp }
}

extension SubagentMark.Outcome {
    /// What it says after the session's name.
    var words: String {
        switch self {
        case .finished: "finished"
        case .failed: "failed"
        case .stopped: "stopped"
        case .interrupted: "was cut off"
        case .question: "needs input"
        case .unreachable: "could not be reached"
        }
    }
}

struct ChannelDisplayEntry: Equatable, Identifiable, Sendable {
    let id: Int
    /// The conversation that owns the entry; differs from the viewed one for inherited entries.
    let conversationId: Int
    let isUser: Bool
    /// Empty for a session's report, which shows as its outcome.
    var text: String
    let createdAt: Date
    var error: String?
    let issue: ChannelReplyIssue?
    var isStopped: Bool
    var isCommentary = false
    var isSteering = false
    var sender: ChannelMessageSender?
    /// Visual replies the channel published with `render_html`, shown after the text.
    var visualReplies: [ConversationHTMLRenderReference] = []
    /// Sessions the channel started here with `start_session`, as a chat's own notices of them.
    var sessions: [Notice] = []
    /// Files the person attached to their message, or the files the channel handed back with `send_file`.
    var attachments: [Attachment] = []

    /// The same message, whether the runtime or the library numbered it.
    func isSame(as other: Self) -> Bool {
        isUser == other.isUser && abs(createdAt.timeIntervalSince(other.createdAt)) < 0.001 && text == other.text
            && sender?.sessionID == other.sender?.sessionID && sessions == other.sessions
    }

    var isPublication: Bool { !attachments.isEmpty || !visualReplies.isEmpty || !sessions.isEmpty }
    /// Nothing but the sessions it started: no words to copy or to start a thread from.
    var isSessionsOnly: Bool { !sessions.isEmpty && text.isEmpty && attachments.isEmpty && visualReplies.isEmpty && error == nil }
    var needsSignIn: Bool { issue == .signIn }
    var hitLimit: Bool { issue == .limit }
}

/// What one open channel conversation shows.
struct ChannelConversationState: Equatable, Sendable {
    struct Pending: Equatable, Identifiable, Sendable {
        let id: Int
        let text: String
    }

    var entries: [ChannelDisplayEntry] = []
    /// Text of the reply being generated; the final entry replaces it.
    var streaming: String?
    var running = false
    /// Fallback for a hidden greeting or a turn that began outside the snapshot.
    var startedAt: Date?
    /// The running turn's checklist; it goes when the turn ends, finished or not, as a chat's does.
    var plan: [PlanEntry] = []
    /// Sent messages not yet recorded as entries, queued behind a running reply.
    var pending: [Pending] = []
}

extension ChannelReplyIssue {
    init?(wire: String?) {
        switch wire {
        case "signIn": self = .signIn
        case "limit": self = .limit
        default: return nil
        }
    }
}

extension ChannelDisplayEntry {
    init(_ entry: ChannelsWire.DisplayEntry) {
        self.init(id: entry.id, conversationId: entry.conversationId, isUser: entry.role == "user", text: entry.text,
                  createdAt: Date(timeIntervalSince1970: Double(entry.createdAt) / 1_000),
                  error: entry.error, issue: ChannelReplyIssue(wire: entry.issue), isStopped: entry.stopped == true,
                  isCommentary: entry.commentary == true, isSteering: entry.steering == true,
                  visualReplies: (entry.visualReplies ?? []).enumerated().map { index, reply in
                      ConversationHTMLRenderReference(id: "\(entry.id):\(index)", title: reply.title, height: reply.height, width: reply.width,
                                                      digest: reply.digest)
                  },
                  sessions: entry.sessions ?? [], attachments: entry.attachments ?? [])
        if let from = entry.from {
            attribute(to: ChannelMessageSender(name: from.name, sessionID: from.sessionId, channelID: from.channelId,
                                               conversationID: from.conversationId,
                                               source: from.source.flatMap(ItemSource.init(rawValue:)),
                                               outcome: from.outcome.flatMap(SubagentMark.Outcome.init(rawValue:))))
        }
    }

    /// Says who sent it. A report shows as its outcome, and a channel's message without the line that names it to the model.
    private mutating func attribute(to from: ChannelMessageSender) {
        if from.report != nil {
            text = ""
        } else if from.channelID != nil {
            text = ItemAuthor.withoutChannelLine(text)
        }
        sender = from
    }

    /// A saved conversation's messages: what was said, a failure on the reply it ended, and a stop.
    static func saved(_ items: [SessionItem], conversationID: Int, continuing toolEntry: inout String?) -> [ChannelDisplayEntry] {
        // The mirror splits one durable entry into …:12, …:12.1, …:12.2, etc. Only
        // words from the same entry as a call are notes. Remember the boundary key
        // between pages, never the tool's arguments, output or thinking.
        func key(_ item: SessionItem) -> String {
            let suffix = item.id.split(separator: ":").last ?? ""
            return String(suffix.prefix { $0 != "." })
        }
        var rounds = Set<String>()
        if let toolEntry { rounds.insert(toolEntry) }
        for item in items {
            switch item.content {
            case .toolCall(let call) where call.kind != .thinking: rounds.insert(key(item))
            case .visualReply: rounds.insert(key(item))
            default: break
            }
        }
        toolEntry = items.first.map(key).flatMap { rounds.contains($0) ? $0 : nil }
        var entries: [ChannelDisplayEntry] = []
        func entry(_ item: SessionItem, isUser: Bool, text: String, error: String? = nil, stopped: Bool = false) -> ChannelDisplayEntry {
            ChannelDisplayEntry(id: item.sequence, conversationId: conversationID, isUser: isUser, text: text,
                              createdAt: item.createdAt, error: error, issue: nil, isStopped: stopped)
        }
        var previous: SessionItem?
        for item in items.sorted(by: { $0.sequence < $1.sequence }) {
            defer { previous = item }
            switch item.content {
            case .userMessage(let text, let attachments, let steering):
                var shown = entry(item, isUser: true, text: text)
                shown.isSteering = steering
                shown.attachments = attachments
                if let author = item.author {
                    shown.attribute(to: ChannelMessageSender(name: author.name, sessionID: author.sessionID, channelID: author.channelID,
                                                             conversationID: author.channelConversation?.id,
                                                             source: author.source, outcome: author.outcome))
                }
                entries.append(shown)
            case .assistantMessage(let text, let attachments):
                var shown = entry(item, isUser: false, text: text)
                shown.isCommentary = attachments.isEmpty && rounds.contains(key(item))
                shown.attachments = attachments
                entries.append(shown)
            case .toolCall: break
            case .visualReply(let reply):
                var shown = entry(item, isUser: false, text: "")
                shown.visualReplies = [ConversationHTMLRenderReference(id: item.id, title: reply.title, height: reply.height, width: reply.width,
                                                                       digest: reply.digest)]
                entries.append(shown)
            case .notice(let notice) where notice.kind == .subagentStarted:
                var shown = entry(item, isUser: false, text: "")
                shown.sessions = [notice]
                entries.append(shown)
            // A report of a session the channel started is a message the channel was sent, not a failure.
            case .notice(let notice) where notice.kind == .subagentReport: break
            case .notice(let notice) where notice.kind == .turnEnded:
                entries.append(entry(item, isUser: false, text: ""))
            case .notice(let notice):
                let stopped = notice.kind == .interrupted
                let error = stopped ? nil : notice.text
                // A partial answer and its notice are one reply, not two turns.
                if let previous, case .assistantMessage = previous.content, key(previous) == key(item) {
                    entries[entries.count - 1].isStopped = stopped
                    entries[entries.count - 1].error = error
                    entries[entries.count - 1].isCommentary = false
                } else {
                    entries.append(entry(item, isUser: false, text: "", error: error, stopped: stopped))
                }
            }
        }
        return entries
    }
}

extension ChannelDisplayEntry {
    /// The reports whose news a started session's card or the overview shows already: what its turn came to, not
    /// a question. One keeps its row when this chat has no card for its session. While `hasEarlier` messages, the
    /// card may be among them, as it is for a session this chat `started`. So does one whose card cannot say where
    /// its session stands (`showsStanding`), which would leave its name or outcome nowhere, and one with a thread (`threadStarts`).
    static func quietReports(_ entries: [Self], started: Set<String>, hasEarlier: Bool, showsStanding: (String) -> Bool,
                             threadStarts: Set<Int>) -> Set<Int> {
        var carded = hasEarlier ? started : []
        for entry in entries { carded.formUnion(entry.sessions.flatMap { $0.subagents ?? [] }.map(\.sessionID)) }
        guard !carded.isEmpty else { return [] }
        return Set(entries.filter { entry in
            guard let sender = entry.sender, let report = sender.report, report != .question, let id = sender.sessionID else { return false }
            return carded.contains(id) && !threadStarts.contains(entry.id) && showsStanding(id)
        }.map(\.id))
    }
}

extension ChannelConversationState {
    /// Adds or replaces entries by id, keeping first-seen order.
    static func merge(_ current: [ChannelDisplayEntry], _ incoming: [ChannelDisplayEntry]) -> [ChannelDisplayEntry] {
        var next = current
        var positions = Dictionary(next.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, last in last })
        for entry in incoming {
            if let index = positions[entry.id] {
                next[index] = entry
            } else {
                positions[entry.id] = next.count
                next.append(entry)
            }
        }
        return next
    }

    /// The state an open starts from. Nothing carries over from before but messages still on
    /// their way: a run may have ended and the history window moved meanwhile.
    init(snapshot: ChannelsWire.ConversationSnapshot, pending: [Pending]) {
        self.init()
        entries = Self.merge([], snapshot.entries.map(ChannelDisplayEntry.init))
        running = snapshot.running
        startedAt = running ? Date() : nil
        streaming = snapshot.streaming
        plan = snapshot.plan ?? []
        let recorded = Set(entries.filter { $0.isUser && $0.sender == nil }.map(\.text))
        self.pending = pending.filter { !recorded.contains($0.text) }
    }

    mutating func apply(_ event: ChannelsWire.StreamEvent) {
        switch event {
        case .run(let started):
            if started != running { startedAt = started ? Date() : nil }
            running = started
            plan = []
            if !started { streaming = nil }
        case .assistantStart(let text):
            streaming = text
        case .delta(let text):
            streaming = (streaming ?? "") + text
        case .entry(let wire):
            let entry = ChannelDisplayEntry(wire)
            if entry.isUser, entry.sender == nil, let index = pending.firstIndex(where: { $0.text == entry.text }) {
                pending.remove(at: index)
            }
            entries = Self.merge(entries, [entry])
            if !entry.isUser { streaming = nil }
        case .plan(let entries):
            plan = entries
        case .error:
            break
        }
    }
}

// MARK: - Export

/// One message of a chat or channel as "Export messages" saves it.
struct ExportedMessage {
    let sender: String
    let createdAt: Date
    let text: String
    let attachments: [Attachment]

    static func markdown(title: String, _ messages: [ExportedMessage]) -> Data {
        let dates = ISO8601DateFormatter()
        let sections = ["# " + title] + messages.map { message in
            (["## \(message.sender) · \(dates.string(from: message.createdAt))", message.text]
                + message.attachments.map { "Attachment: \($0.name) (\($0.mimeType), \($0.size) bytes)" })
                .joined(separator: "\n\n")
        }
        return Data((sections.joined(separator: "\n\n") + "\n").utf8)
    }
}

extension ChannelDisplayEntry {
    /// What an export has of it: its words and files, and of a session's report what it came to.
    /// Nil when it has none of them, as for a stop or a visual reply.
    var exported: ExportedMessage? {
        let outcome = sender?.report?.words
        let text = outcome.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? text
        guard !text.isEmpty || !attachments.isEmpty else { return nil }
        return ExportedMessage(sender: sender.map { $0.isTimer ? "Timer" : "From \($0.name)" } ?? (isUser ? "User" : "Assistant"),
                               createdAt: createdAt, text: text, attachments: attachments)
    }
}
