import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Subagents. A chat session that starts a session with `start_session`
// makes it its subagent (`Session.parentID`, written once with the session).
// When a turn the parent asked for ends, the parent is woken with what it
// came to. What is due is worked out from the transcripts the library
// holds, by the parent's owner; the report it saves in the parent is the
// only record of the delivery. A bot's `start_session` makes the session
// the subagent of the bot chat it spoke from, which gets the reports alone.

/// What each session host here says about its prompts, and asks before its
/// turns, for `Subagents`; a host is made before `Subagents` starts.
final class SubagentHook: Sendable {
  struct Actions: Sendable {
    var promptOpened: @Sendable (_ sessionID: String, Prompt) -> Void
    var promptResolved: @Sendable (_ sessionID: String, _ promptID: String) -> Void
    /// What a session's next turn is told first about its subagents.
    var preamble: @Sendable (_ sessionID: String) async -> String?
    /// A report of its subagents is due, which goes before its goal's next turn.
    var holdsGoal: @Sendable (_ sessionID: String) async -> Bool
    /// The person stopped its turn.
    var stopped: @Sendable (_ sessionID: String) async -> Void
  }

  private let actions = Mutex<Actions?>(nil)

  func set(_ value: Actions) { actions.withLock { $0 = value } }
  private var current: Actions? { actions.withLock { $0 } }
  func promptOpened(_ sessionID: String, _ prompt: Prompt) { current?.promptOpened(sessionID, prompt) }
  func promptResolved(_ sessionID: String, _ promptID: String) { current?.promptResolved(sessionID, promptID) }
  func preamble(_ sessionID: String) async -> String? { await current?.preamble(sessionID) }
  func holdsGoal(_ sessionID: String) async -> Bool { await current?.holdsGoal(sessionID) ?? false }
  func stopped(_ sessionID: String) async { await current?.stopped(sessionID) }
}

/// How a runtime's permission modes rank by what they let through without
/// the person: 0 asks before anything that changes something, 3 asks for
/// nothing. A chat session's own mode is the ceiling of the modes of the
/// sessions it starts or changes. The ranks are the harness catalog's; a
/// runtime with no modes asks for nothing.
struct PermissionRanks: Sendable {
  let ranks: [String: Int]?

  init(_ ranks: [String: Int]?) { self.ranks = ranks }

  /// A mode a session would run with: one not ranked counts as asking for nothing.
  func rank(_ mode: String?) -> Int {
    guard let ranks else { return 3 }
    return mode.flatMap { ranks[$0] } ?? 3
  }

  /// The ceiling a session in `mode` sets: one not ranked counts as asking for everything.
  func ceiling(_ mode: String?) -> Int {
    guard let ranks else { return 3 }
    return mode.flatMap { ranks[$0] } ?? 0
  }

  /// The broadest of `offered` within `ceiling`: the parent's own mode
  /// among equals, else one that is not `plan`; nil when none is within it.
  func broadest(of offered: [String], within ceiling: Int, parentMode: String?) -> String? {
    let fitting = offered.filter { rank($0) <= ceiling }
    guard let best = fitting.map(rank).max() else { return nil }
    let top = fitting.filter { rank($0) == best }
    if let parentMode, top.contains(parentMode) { return parentMode }
    return top.first { $0 != "plan" } ?? top.first
  }

  /// What a rank lets through, as a refusal says it.
  static func meaning(_ rank: Int) -> String {
    switch rank {
    case ...0: "asks before it changes anything"
    case 1: "makes edits without asking"
    case 2: "runs on its own, with the harness's checks"
    default: "asks for nothing"
    }
  }
}

/// The subagents of this machine's sessions, and this machine's subagents'
/// parents: reports, waits, questions and Stop.
actor Subagents {
  /// The most a parent's subagents' results take in one report, in UTF-8
  /// bytes; the rest are named for `read_session` (T3's inline budget).
  static let inlineBudget = 16_000
  /// After a report could not be sent, the next try waits this long, and
  /// each one after it twice as long as the one before (`setRetryDelay`).
  private(set) var retryDelay: Duration = .seconds(30)
  /// After this many tries, the parent is told once that its report did not go.
  static let retryLimit = 4

  private let library: Library
  private let sessions: SessionManager
  private let peers: PeerSync?
  /// Sends a request to the bots runtime this machine hosts (tests stand in for it).
  private var toBots: @Sendable (JSONValue) async throws -> JSONValue
  /// Deliveries asked for and not yet begun, by parent, so many triggers make one.
  private var asked: Set<String> = []
  /// Each parent's deliveries, acknowledgements and notes, one at a time.
  private var lanes: [String: Task<Void, Never>] = [:]
  /// What each parent's mark was when it was last looked at
  /// (`Library.parentsOfWakingSubagents`): one unchanged has nothing new.
  private var looked: [String: String] = [:]
  /// Sessions a bot here started from a chat that is gone, by the chat that
  /// takes their reports now (`Library.botsLeftBehind`), and its mark as last looked at.
  private var leftBehind: [String: [(id: String, botID: String, goneAt: Int64)]] = [:]
  private var lookedLeft: [String: String] = [:]
  /// Parents whose report could not be sent: what it was, how often it
  /// was tried, and until when the next try waits; none once given up.
  private var retries: [String: Retry] = [:]

  private struct Retry {
    /// Each subagent's newest turn end and each question it said.
    var report: [String]
    var tries: Int
    var at: ContinuousClock.Instant?
  }
  /// `wait_session` calls in flight, by parent, then subagent: those are
  /// not woken for until the wait ends.
  private var waits: [String: [String: Int]] = [:]
  /// How many of the subagents each of those calls waits for still work, by
  /// parent, then call, for the lists.
  private var waitedWorking: [String: [UUID: Int]] = [:]
  /// Questions and approvals this machine's parents' subagents have open,
  /// by parent, then subagent, then prompt, as the subagents' owners said,
  /// until their turn has ended as synced.
  private var asking: [String: [String: [String: Asked]]] = [:]
  /// This machine's subagents' open prompts, by subagent, then prompt, to
  /// say again whenever the machines link (their parent's owner may have
  /// missed them), with the machine they were said to, to say again when
  /// that changes (their bot chat gone, the bots on another host).
  private var told: [String: [String: (parentID: String, prompt: Prompt, after: Int?, to: String?)]] = [:]
  /// How often each session was stopped (`cascade` here, `stopWithParent`
  /// for a parent elsewhere): a start or message of its under way as that
  /// changed is undone as it ends (`went`).
  private var stops: [String: Int] = [:]
  /// Subagents on other machines a parent here sent a message, by parent,
  /// with their newest turn end synced as it went: one with no end synced
  /// since may be working on it though it looks settled here.
  private var messaged: [String: [String: Int]] = [:]

  /// A subagent's open prompt, and its newest item's sequence as it opened.
  private struct Asked {
    var prompt: Prompt
    var after: Int?
  }
  /// Waits for a subagent to settle or ask, woken on each change.
  private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  private var watchers: [Task<Void, Never>] = []

  private enum PromptEvent: Sendable {
    case opened(String, Prompt)
    case resolved(String, String)
  }

  init(library: Library, sessions: SessionManager, peers: PeerSync?,
       toBots: @escaping @Sendable (JSONValue) async throws -> JSONValue = { _ in throw ProtocolError(.failed, "No bots here.") }) {
    self.library = library
    self.sessions = sessions
    self.peers = peers
    self.toBots = toBots
  }

  /// What reaches the bots runtime in place of it (tests).
  func setBotDelivery(_ deliver: @escaping @Sendable (JSONValue) async throws -> JSONValue) { toBots = deliver }

  /// Starts following the library and the hosts, and delivers what came due
  /// while this server was not running.
  func start() async {
    // Prompts are told in the order they opened and closed.
    let (prompts, promptSink) = AsyncStream<PromptEvent>.makeStream()
    watchers.append(Task { [weak self] in
      for await event in prompts {
        switch event {
        case .opened(let id, let prompt): await self?.opened(prompt, in: id)
        case .resolved(let id, let promptID): await self?.resolved(promptID, in: id)
        }
      }
    })
    sessions.subagentEvents.set(SubagentHook.Actions(
      promptOpened: { id, prompt in promptSink.yield(.opened(id, prompt)) },
      promptResolved: { id, promptID in promptSink.yield(.resolved(id, promptID)) },
      preamble: { [weak self] id in await self?.preamble(for: id) },
      holdsGoal: { [weak self] id in await self?.holdsGoal(id) ?? false },
      stopped: { [weak self] id in await self?.cascade(from: id) }))
    await finishMovesLeft()
    let changes = library.changes()
    watchers.append(Task { [weak self] in
      await self?.deliverAll()
      for await _ in changes {
        // A burst of writes, such as a sync's, is one pass.
        try? await Task.sleep(for: .milliseconds(150))
        await self?.changed()
      }
    })
    if let statuses = await peers?.statusChanges() {
      watchers.append(Task { [weak self] in
        for await _ in statuses { await self?.tellAgain() }
      })
    }
  }

  /// A subagent here whose turn stopped for a move that was to go on, with
  /// nothing since, lost that move as this server stopped: it says so, which
  /// ends the turn for its parent.
  private func finishMovesLeft() async {
    for id in (try? await library.subagentsLeftMidMove()) ?? [] {
      try? await sessions.host(for: id).record(Notice(kind: .failure, text:
        "The agent did not go on by itself: the move stopped before it could."))
    }
  }

  func stop() {
    for watcher in watchers { watcher.cancel() }
    watchers.removeAll()
    wakeWaiters()
  }

  private func changed() async {
    wakeWaiters()
    await deliverAll()
  }

  /// Asks each parent here whose subagents or itself changed, or with a
  /// question to say, whether a report is due.
  private func deliverAll() async {
    await forgetEnded()
    let read = try? await library.parentsOfWakingSubagents()
    let parents = read ?? [:]
    for (parent, mark) in parents where looked[parent] != mark {
      looked[parent] = mark
      await tellWaiting(parent)
      deliver(to: parent)
    }
    // A parent no longer listed (deleted, or its subagents are) waits on none.
    for parent in looked.keys where read != nil && parents[parent] == nil {
      looked[parent] = nil
      sessions.board.setSubagents(0, of: parent)
    }
    for parent in asking.keys where parents[parent] == nil { deliver(to: parent) }
    await tellMoved()
    // Sessions whose bot chat is gone report to the chat that holds their
    // conversation now, else their bot's main chat.
    var left: [String: [(id: String, botID: String, goneAt: Int64)]] = [:], marks: [String: String] = [:]
    for child in (try? await library.botsLeftBehind()) ?? [] {
      guard let chat = try? await library.botChatSession(botID: child.botID, conversationID: child.conversationID) else { continue }
      left[chat, default: []].append((child.sessionID, child.botID, child.goneAt))
      marks[chat, default: ""] += "\(child.sessionID)=\(child.mark),"
    }
    leftBehind = left
    for (chat, mark) in marks where lookedLeft[chat] != mark {
      lookedLeft[chat] = mark
      deliver(to: chat)
    }
  }

  /// Tells the lists how many of `parentID`'s subagents that wake it still
  /// work for it: asked something it has not reported, and not done. None
  /// while it is in Trash.
  private func tellWaiting(_ parentID: String) async {
    let archived = (try? await library.session(parentID))?.archived ?? true
    let working = archived ? 0 : ((try? await library.subagents(of: parentID, waking: true)) ?? [])
      .filter { $0.owes && !$0.due }.count
    sessions.board.setSubagents(working, of: parentID)
  }

  /// Forgets the prompts whose turn the subagent's synced transcript shows
  /// ended: its server stopped with one open, say, and no word of it came.
  private func forgetEnded() async {
    var forgot = false
    for (parentID, open) in asking {
      let ends = ((try? await library.subagents(of: parentID)) ?? []).reduce(into: [String: Int]()) {
        $0[$1.session.id] = $1.lastEnd
      }
      for (child, prompts) in open {
        for (promptID, asked) in prompts {
          guard let after = asked.after, let end = ends[child], end > after,
                asking[parentID]?[child]?[promptID] != nil else { continue }
          asking[parentID]?[child]?[promptID] = nil
          forgot = true
        }
        if asking[parentID]?[child]?.isEmpty == true { asking[parentID]?[child] = nil }
      }
      if asking[parentID]?.isEmpty == true { asking[parentID] = nil }
    }
    if forgot { wakeWaiters() }
  }

  /// Delivers to `parentID` what is due, once whatever runs in its lane is done.
  private func deliver(to parentID: String) {
    guard asked.insert(parentID).inserted else { return }
    inLane(parentID) { [weak self] in
      await self?.began(parentID)
      await self?.deliverDue(parentID)
    }
  }

  private func began(_ parentID: String) { asked.remove(parentID) }

  /// Runs `body` after whatever runs for `parentID` before it.
  private func inLane(_ parentID: String, _ body: @escaping @Sendable () async -> Void) {
    let previous = lanes[parentID]
    let task = Task {
      await previous?.value
      await body()
    }
    lanes[parentID] = task
    Task { [weak self] in
      await task.value
      await self?.laneDone(parentID, task)
    }
  }

  private func laneDone(_ parentID: String, _ task: Task<Void, Never>) {
    if lanes[parentID] == task { lanes[parentID] = nil }
  }

  /// Runs `body` in `parentID`'s lane and returns its value.
  private func inLane<T: Sendable>(_ parentID: String, _ body: @escaping @Sendable () async -> T) async -> T {
    await withCheckedContinuation { continuation in
      inLane(parentID) { continuation.resume(returning: await body()) }
    }
  }

  // MARK: Reports

  /// What is due to `parentID` now: its subagents' finished turns, and the
  /// questions not yet said in it. Nothing while its newest
  /// turn was stopped (the next that ends normally takes it), or for a
  /// subagent a `wait_session` call waits on.
  private func due(_ parentID: String) async -> (finished: [SubagentProgress], asking: [(Session, Prompt)]) {
    guard (try? await library.stoppedLast(parentID)) == false else { return ([], []) }
    let waited = waits[parentID] ?? [:]
    let finished = ((try? await library.subagents(of: parentID, waking: true)) ?? [])
      .filter { $0.due && waited[$0.session.id] == nil }
    return (finished, await unsaidQuestions(of: parentID, skipping: Set(waited.keys)))
  }

  /// A report of its subagents is due, or one that wakes it still works for
  /// it: its goal waits, and the turn the report starts continues it.
  private func holdsGoal(_ parentID: String) async -> Bool {
    let (finished, asking) = await due(parentID)
    if !finished.isEmpty || !asking.isEmpty { return true }
    return ((try? await library.subagents(of: parentID, waking: true)) ?? []).contains(where: \.owes)
  }

  /// Wakes the parent with its subagents' reports and questions that are
  /// due: as a new turn while it is idle, steered into its running turn
  /// where its runtime leaves tools running under a steer, else once that
  /// turn ends; never while a prompt of its own waits, nor in Trash.
  private func deliverDue(_ parentID: String) async {
    guard let parent = try? await library.session(parentID), parent.machineID == library.machineID, !parent.archived else { return }
    if parent.runtime == .bots { return await deliverToBot(parentID) }
    let (finished, questions) = await due(parentID)
    guard !finished.isEmpty || !questions.isEmpty else {
      retries[parentID] = nil
      return
    }
    // The same report waits for its next try, or was given up on until a
    // turn of the parent ends; another goes at once.
    let parentEnd = (try? await library.finishedTurn(of: parentID))?.end ?? 0
    let report = ["parent@\(parentEnd)"] + finished.map { "\($0.session.id)@\($0.lastEnd ?? 0)" }
      + questions.map { "\($0.0.id)?\($0.1.id)" }
    if let retry = retries[parentID], retry.report == report, retry.at.map({ $0 > .now }) ?? true { return }
    var entries: [Entry] = []
    for progress in finished { entries.append(await Self.entry(progress, library)) }
    let approves = await mayApprove(parentID)
    for (session, prompt) in questions { entries.append(Self.entry(session, prompt, mayApprove: approves)) }
    guard let host = try? await sessions.host(for: parentID) else { return }
    let steers = await sessions.runtime(parent.runtime)?.steersKeepingTools ?? false
    let text = Self.report(entries)
    do {
      try await host.send(text, attachments: [], author: Self.author(entries[0].session), delivered: text, steers: steers,
                          record: .notice(Self.reportNotice(entries)), isReport: true)
      retries[parentID] = nil
    } catch {
      await failed(parentID, report, finished, error)
    }
  }

  /// Reports to a bot chat what the sessions its bot started there
  /// finished or ask, and those it started from a chat that is gone whose
  /// reports it takes now: each as a message to the bot in that chat, from
  /// that session. The bots runtime takes each session's turn, and each
  /// prompt, once by its delivery id, which the bots keep as they move to
  /// another host, so the report notice saved after it in the bot chat, the
  /// record as in a chat, never follows a second message. One that did not
  /// go is tried again until it goes, for the bots runtime may be away a while.
  private func deliverToBot(_ chatID: String) async {
    let left = leftBehind[chatID] ?? []
    var finished = ((try? await library.subagents(of: chatID, waking: true)) ?? []).filter(\.due)
    for (botID, children) in Dictionary(grouping: left, by: \.botID) {
      finished += ((try? await library.subagents(children.map { ($0.id, $0.goneAt) }, ofBot: botID, reportsIn: chatID)) ?? [])
        .filter(\.due)
    }
    let questions = await unsaidQuestions(of: chatID, skipping: [], leftBehind: left.map(\.id))
    guard !finished.isEmpty || !questions.isEmpty else {
      retries[chatID] = nil
      return
    }
    let report = finished.map { "\($0.session.id)@\($0.lastEnd ?? 0)" } + questions.map { "\($0.0.id)?\($0.1.id)" }
    if let retry = retries[chatID], retry.report == report, retry.at.map({ $0 > .now }) ?? true { return }
    guard let chat = try? await library.botChat(chatID) else { return }
    var entries: [(entry: Entry, deliveryID: String)] = []
    for progress in finished {
      entries.append((await Self.entry(progress, library), Self.deliveryID("\(progress.session.id)@\(progress.lastEnd ?? 0)")))
    }
    for (session, prompt) in questions {
      // By the conversation too: one said in a thread deleted since is said again in the chat that takes it now.
      entries.append((Self.entry(session, prompt, mayApprove: true),
                      Self.deliveryID("\(session.id)?\(prompt.id)@\(chat.conversationID)")))
    }
    do {
      for (entry, deliveryID) in entries {
        let author = Self.author(entry.session)
        let name = String(author.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        _ = try await toBots(.object([
          "type": .string("message.send"), "botId": .string(chat.botID), "conversationId": .integer(Int64(chat.conversationID)),
          "routing": .string("reply"), "text": .string(Self.report([entry], toBot: true)),
          "from": .object(["name": .string(name.isEmpty ? "A session" : name), "sessionId": .string(entry.session.id)]),
          "deliveryId": .string(deliveryID),
        ]))
        _ = try await library.appendItem(sessionID: chatID, content: .notice(Self.reportNotice([entry])), author: author)
      }
      retries[chatID] = nil
    } catch {
      var retry = retries[chatID].flatMap { $0.report == report ? $0 : nil } ?? Retry(report: report, tries: 0)
      retry.tries += 1
      let delay = retryDelay * (1 << (min(retry.tries, Self.retryLimit) - 1))
      retry.at = .now + delay
      retries[chatID] = retry
      Task { [weak self] in
        try? await Task.sleep(for: delay)
        await self?.deliver(to: chatID)
      }
    }
  }

  /// The id the bots runtime takes a report by, once: a session's turn
  /// (`session@end`) or its prompt in a conversation (`session?prompt@conversation`).
  static func deliveryID(_ key: String) -> String {
    let digest = SHA256.hash(data: Data(key.utf8))
    return "report:" + digest.map { String(format: "%02x", $0) }.joined()
  }

  /// A report did not go. Busy (a turn runs on a runtime it is not steered
  /// into, or a prompt of the parent's waits): that turn's end, or the
  /// prompt's answer, tries again. Saved but not taken by the runtime: the
  /// chat says so, as the report stays delivered. Otherwise it is tried again
  /// later, each wait twice the one before, and after `retryLimit` tries
  /// the chat says it did not go, once; a change in what is due, or a turn
  /// of the parent that ends, tries again.
  private func failed(_ parentID: String, _ report: [String], _ finished: [SubagentProgress], _ error: any Error) async {
    if (error as? ProtocolError)?.code == .busy { return }
    let now = ((try? await library.subagents(of: parentID, waking: true)) ?? [])
    let saved = finished.contains { sent in now.contains { $0.session.id == sent.session.id && !$0.due && $0.lastEnd == sent.lastEnd } }
    if saved {
      retries[parentID] = nil
      try? await sessions.host(for: parentID).record(Notice(kind: .failure, text:
        "The agent did not get its subagents' report: \(describe(error)) It can read their results with `read_session`."))
      return
    }
    var retry = retries[parentID].flatMap { $0.report == report ? $0 : nil } ?? Retry(report: report, tries: 0)
    retry.tries += 1
    guard retry.tries < Self.retryLimit else {
      retry.at = nil
      retries[parentID] = retry
      try? await sessions.host(for: parentID).record(Notice(kind: .failure, text:
        "The subagents' report could not be delivered: \(describe(error)) Their results can be read with `read_session`."))
      return
    }
    let delay = retryDelay * (1 << (retry.tries - 1))
    retry.at = .now + delay
    retries[parentID] = retry
    Task { [weak self] in
      try? await Task.sleep(for: delay)
      await self?.deliver(to: parentID)
    }
  }

  /// How long the first try after a report did not go waits (tests shorten it).
  func setRetryDelay(_ delay: Duration) { retryDelay = delay }

  /// Saves, in the turn that read them, that the parent has read these
  /// subagents' results itself (`read_session`), so no report wakes it for
  /// them. Only those still due once it is their parent's turn to save, and
  /// only while that turn runs: once Stop ended it, nothing reached the agent.
  func acknowledge(_ parentID: String, _ subagents: [SubagentProgress]) async {
    guard subagents.contains(where: \.due) else { return }
    await inLane(parentID) { [self] in await self.acknowledgeNow(parentID, subagents, prompts: [:]) }
  }

  /// `acknowledge`, in the parent's lane, with the questions it was given too.
  private func acknowledgeNow(_ parentID: String, _ subagents: [SubagentProgress], prompts: [String: Prompt]) async {
    let now = ((try? await library.subagents(of: parentID, waking: true)) ?? []).filter { progress in
      progress.due && subagents.contains { $0.session.id == progress.session.id && $0.lastEnd == progress.lastEnd }
    }
    var entries: [Entry] = []
    for progress in now { entries.append(await Self.entry(progress, library)) }
    let said = (try? await library.reportedPrompts(in: parentID)) ?? [:]
    let approves = await mayApprove(parentID)
    for (child, prompt) in prompts.sorted(by: { $0.key < $1.key })
    where Self.tells(prompt, approves) && said[child]?.contains(prompt.id) != true {
      guard let session = try? await library.session(child) else { continue }
      entries.append(Self.entry(session, prompt, mayApprove: approves))
    }
    guard !entries.isEmpty, let host = await sessions.openHost(for: parentID) else { return }
    _ = try? await host.recordInTurn(Self.reportNotice(entries), author: Self.author(entries[0].session))
  }

  /// One subagent in a report.
  struct Entry: Sendable {
    var session: Session
    var mark: SubagentMark
    var turn: FinishedTurn?
    var prompt: Prompt?
    /// The parent may give the approval `prompt` is (`mayApprove`).
    var mayApprove = false
  }

  private static func entry(_ progress: SubagentProgress, _ library: Library) async -> Entry {
    let turn = try? await library.finishedTurn(of: progress.session.id)
    return Entry(session: progress.session, mark: SubagentMark(
      sessionID: progress.session.id, outcome: turn?.outcome ?? .finished, through: progress.lastEnd), turn: turn)
  }

  private static func entry(_ session: Session, _ prompt: Prompt, mayApprove: Bool) -> Entry {
    Entry(session: session, mark: SubagentMark(sessionID: session.id, outcome: .question, promptID: prompt.id), prompt: prompt,
          mayApprove: mayApprove)
  }

  /// Who a notice saved for a subagent is from: the subagent, with a source,
  /// so it makes the subagent no manager of its parent.
  static func author(_ session: Session) -> ItemAuthor {
    ItemAuthor(botID: nil, name: session.title, sessionID: session.id, source: .subagent)
  }

  static func reportNotice(_ entries: [Entry]) -> Notice {
    Notice(kind: .subagentReport, text: summary(entries.map { ($0.session.title, $0.mark.outcome) }),
           subagents: entries.map(\.mark))
  }

  /// The parent's message: each subagent's outcome with its result, inlined
  /// whole while the results fit `inlineBudget` together, in order, else
  /// named for `read_session` (T3's delegated completion wake). A bot is
  /// told of the sessions it started.
  static func report(_ entries: [Entry], toBot: Bool = false) -> String {
    var budget = inlineBudget
    let parts = entries.map { entry -> String in
      let label = "\(toBot ? "Session" : "Subagent") “\(entry.session.title)” (session \(entry.session.id), \(entry.session.runtime.rawValue))"
      if let prompt = entry.prompt { return "\(label) \(question(prompt, mayApprove: entry.mayApprove))" }
      let outcome = entry.mark.outcome ?? .finished
      let text = result(entry.turn)
      let size = text.utf8.count
      guard size <= budget else {
        return "\(label) [\(outcome.rawValue)]. Read its result with `read_session` (sessionID \(entry.session.id))."
      }
      budget -= size
      return "\(label) [\(outcome.rawValue)]:\n\(text)"
    }
    let lead = toBot ? "the sessions you started report" : "your subagents report"
    return "This message is from Woven Matter, not the person: \(lead).\n\n" + parts.joined(separator: "\n\n")
  }

  /// What a finished turn came to, as a report or `read_session` gives it.
  static func result(_ turn: FinishedTurn?) -> String {
    guard let turn else { return "It has not finished a turn." }
    let reply = turn.reply
    switch turn.outcome {
    case .failed:
      return [turn.detail ?? "Its turn failed.", reply.map { "Its last reply before that:\n\($0)" }]
        .compactMap { $0 }.joined(separator: "\n\n")
    case .stopped:
      let who = turn.stoppedByPerson ? "The person stopped it. Start it again only if they ask."
        : turn.detail ?? "It was stopped."
      return [who, reply.map { "Its last reply before that:\n\($0)" }].compactMap { $0 }.joined(separator: "\n\n")
    case .interrupted:
      return [turn.detail ?? "Its turn was cut off.", reply.map { "Its reply so far:\n\($0)" }]
        .compactMap { $0 }.joined(separator: "\n\n")
    default:
      return reply ?? "It ended its turn without a reply."
    }
  }

  /// What a session its manager started waits on, for that manager, which
  /// answers it itself and asks the person, in its own chat, only when it
  /// must. `mayApprove`: an approval the manager may give (`mayApprove`).
  static func question(_ prompt: Prompt, mayApprove: Bool) -> String {
    let ownChat = "Answer it yourself. Only if you truly need the person, ask them here, in your own chat, then answer it "
      + "with what they say; never guess. If it no longer waits, it was answered or dismissed."
    switch prompt.kind {
    case .approval:
      guard mayApprove else {
        return "waits for the person to approve: \(prompt.text) Only the person can approve it, in that chat: your own "
          + "permission mode would ask them too."
      }
      guard let once = prompt.options.first(where: \.allowsOnce) else {
        return "waits for the person to approve: \(prompt.text) Only the person can approve it, in that chat."
      }
      return "waits for approval (promptID \(prompt.id)): \(prompt.text)\nYour own permission mode lets this through without "
        + "asking, so you may allow it once with `answer_session` (option \(once.id)) when it is part of the task. " + ownChat
    case .question, .form:
      var asked = "is blocked on a question (promptID \(prompt.id)) and cannot continue until it is answered: \(prompt.text)"
      let options = prompt.options.map { "\($0.id) (\($0.name))" }
      let fields = prompt.fields.map { "\($0.id) (\($0.title))" }
      if !options.isEmpty { asked += "\nOptions: " + options.joined(separator: "; ") }
      if !fields.isEmpty { asked += "\nFields: " + fields.joined(separator: "; ") }
      return asked + "\nAnswer it with `answer_session`. " + ownChat
    }
  }

  /// The notice's own text: “Review” finished. “Tests” needs input.
  static func summary(_ items: [(title: String, outcome: SubagentMark.Outcome?)]) -> String {
    items.map { item in
      let what = switch item.outcome {
      case .failed: "failed"
      case .stopped: "stopped"
      case .interrupted: "was cut off"
      case .question: "needs input"
      case .unreachable: "could not be reached"
      default: "finished"
      }
      return "“\(item.title)” \(what)."
    }.joined(separator: " ")
  }

  // MARK: Waits

  /// Waits, at most `timeout`, until every one of `children` (subagents of
  /// `parentID`) is done or waits on a prompt; none is woken for meanwhile.
  /// Saves that the parent got the results and questions it returns, and
  /// returns where each stands, and whether the time ran out.
  func wait(_ parentID: String, for children: [String], timeout: Duration) async
    -> (progress: [SubagentProgress], prompts: [String: Prompt], timedOut: Bool) {
    for child in children { waits[parentID, default: [:]][child, default: 0] += 1 }
    let id = UUID()
    let deadline = ContinuousClock.now + timeout
    var result: (progress: [SubagentProgress], prompts: [String: Prompt], timedOut: Bool)
    while true {
      let progress = ((try? await library.subagents(of: parentID)) ?? []).filter { children.contains($0.session.id) }
      let prompts = await openPrompts(among: children, of: parentID)
      let working = progress.filter { !($0.settled && !$0.waitingOnSubagents) && prompts[$0.session.id] == nil }
      waitedWorking[parentID, default: [:]][id] = working.count
      sessions.board.setTurnWait(waitedWorking[parentID]?.values.reduce(0, +) ?? 0, of: parentID)
      let done = working.isEmpty
      if done || ContinuousClock.now >= deadline {
        result = (progress, prompts, !done)
        break
      }
      await nextChange(before: deadline)
    }
    // What it returns reaches the agent only while the turn that asked runs:
    // once Stop ended it, nothing is saved as read, and the reports go as usual.
    let returned = result
    await inLane(parentID) { [self] in await self.acknowledgeNow(parentID, returned.progress, prompts: returned.prompts) }
    for child in children {
      let left = (waits[parentID]?[child] ?? 1) - 1
      waits[parentID]?[child] = left > 0 ? left : nil
    }
    if waits[parentID]?.isEmpty == true { waits[parentID] = nil }
    waitedWorking[parentID]?[id] = nil
    if waitedWorking[parentID]?.isEmpty == true { waitedWorking[parentID] = nil }
    sessions.board.setTurnWait(waitedWorking[parentID]?.values.reduce(0, +) ?? 0, of: parentID)
    // What the wait held back, such as a subagent still working, wakes the parent later.
    deliver(to: parentID)
    return result
  }

  /// Returns at the next change of the library or a subagent's prompt, or at `deadline`.
  private func nextChange(before deadline: ContinuousClock.Instant) async {
    let id = UUID()
    let timer = Task { [weak self] in
      try? await Task.sleep(until: deadline, clock: .continuous)
      await self?.wake(id)
    }
    await withCheckedContinuation { waiters[id] = $0 }
    timer.cancel()
  }

  private func wake(_ id: UUID) { waiters.removeValue(forKey: id)?.resume() }

  private func wakeWaiters() {
    for waiter in waiters.values { waiter.resume() }
    waiters.removeAll()
  }

  /// The prompt each of `children` waits on now, an approval before a
  /// question: this machine's own, and those their owners said.
  func openPrompts(among children: [String], of parentID: String) async -> [String: Prompt] {
    var prompts = (asking[parentID] ?? [:]).filter { children.contains($0.key) }
      .compactMapValues { Self.foremost($0.values.sorted { ($0.after ?? 0) < ($1.after ?? 0) }.map(\.prompt)) }
    for child in children {
      if let host = await sessions.openHost(for: child), let prompt = Self.foremost(await host.openPromptsForManager) {
        prompts[child] = prompt
      }
    }
    return prompts
  }

  /// What a session with these prompts open waits on: an approval, which
  /// only the person gives, before a question.
  static func foremost(_ prompts: [Prompt]) -> Prompt? {
    prompts.first { $0.kind == .approval } ?? prompts.first
  }

  // MARK: Questions

  /// A session here opened a prompt: when it is a subagent that wakes its
  /// parent, the parent's owner is told.
  private func opened(_ prompt: Prompt, in sessionID: String) async {
    guard let session = try? await library.session(sessionID), let parentID = session.parentID, session.wakesParent else { return }
    let after = (try? await library.items(sessionID: sessionID, beforeSequence: .max, limit: 1))?.last?.sequence
    told[sessionID, default: [:]][prompt.id] = (parentID, prompt, after, nil)
    let to = await tell(SubagentPrompt(parentID: parentID, subagentID: sessionID, prompt: prompt, after: after))
    told[sessionID]?[prompt.id]?.to = to
  }

  private func resolved(_ promptID: String, in sessionID: String) async {
    if let parent = told[sessionID]?[promptID] {
      told[sessionID]?[promptID] = nil
      if told[sessionID]?.isEmpty == true { told[sessionID] = nil }
      await tell(SubagentPrompt(parentID: parent.parentID, subagentID: sessionID, prompt: nil, resolvedID: promptID))
    }
    // A parent's own prompt answered: what waited for it may go now.
    deliver(to: sessionID)
  }

  /// Says it to the parent's owner, here or on its machine; a bot chat's
  /// that is gone, to the host of the bot that started the subagent, which
  /// says it in the chat that takes its reports now. Best effort: an open
  /// prompt is said again whenever the machines link. Returns the machine.
  @discardableResult
  private func tell(_ news: SubagentPrompt) async -> String? {
    guard let machine = await destination(of: news.parentID, news.subagentID) else { return nil }
    if machine == library.machineID {
      await heard(news)
      return machine
    }
    guard let client = await peers?.client(for: machine) else { return machine }
    _ = try? await client.call(news, timeout: .seconds(10))
    return machine
  }

  private func destination(of parentID: String, _ subagentID: String) async -> String? {
    if let parent = try? await library.session(parentID) { return parent.machineID }
    return try? await library.botsHost(startedBy: subagentID)
  }

  private func tellAgain() async {
    for (sessionID, prompts) in told {
      for open in prompts.values {
        await tell(SubagentPrompt(parentID: open.parentID, subagentID: sessionID, prompt: open.prompt, after: open.after))
      }
    }
  }

  /// Says again the open prompts whose parent's owner changed since they
  /// were said: a bot chat deleted, or the bots moved to another host.
  private func tellMoved() async {
    for (sessionID, prompts) in told {
      for (promptID, open) in prompts {
        let to = await destination(of: open.parentID, sessionID)
        guard let to, to != open.to else { continue }
        told[sessionID]?[promptID]?.to = to
        await tell(SubagentPrompt(parentID: open.parentID, subagentID: sessionID, prompt: open.prompt, after: open.after))
      }
    }
  }

  /// A subagent of a parent here opened or resolved a prompt. One whose
  /// saved row names another parent is not heard.
  func heard(_ news: SubagentPrompt) async {
    if let child = try? await library.session(news.subagentID), child.parentID != news.parentID { return }
    if let prompt = news.prompt {
      guard asking[news.parentID]?[news.subagentID]?[prompt.id] == nil else { return }
      asking[news.parentID, default: [:]][news.subagentID, default: [:]][prompt.id] = Asked(prompt: prompt, after: news.after)
    } else if let resolved = news.resolvedID, asking[news.parentID]?[news.subagentID]?[resolved] != nil {
      asking[news.parentID]?[news.subagentID]?[resolved] = nil
      if asking[news.parentID]?[news.subagentID]?.isEmpty == true { asking[news.parentID]?[news.subagentID] = nil }
      if asking[news.parentID]?.isEmpty == true { asking[news.parentID] = nil }
    }
    wakeWaiters()
    deliver(to: news.parentID)
    // One whose bot chat is gone is said in the chat that takes its reports now.
    for (chat, children) in leftBehind where children.contains(where: { $0.id == news.subagentID }) { deliver(to: chat) }
  }

  /// The questions of `parentID`'s subagents not yet said in it, each once
  /// (by its prompt, among the parent's reports), and those of `leftBehind`,
  /// sessions whose bot chat is gone that report to it now. An approval
  /// wakes only a parent that may give it (`mayApprove`), as a harness may
  /// ask one for each tool call; any parent sees it in `read_session` and
  /// `wait_session`.
  private func unsaidQuestions(of parentID: String, skipping: Set<String>, leftBehind: [String] = []) async -> [(Session, Prompt)] {
    var open = (asking[parentID] ?? [:]).map { (parent: parentID, child: $0.key, prompts: $0.value) }
    for child in leftBehind {
      if let old = (try? await library.session(child))?.parentID, let prompts = asking[old]?[child] {
        open.append((old, child, prompts))
      }
    }
    guard !open.isEmpty else { return [] }
    let said = (try? await library.reportedPrompts(in: parentID)) ?? [:]
    let approves = await mayApprove(parentID)
    var result: [(Session, Prompt)] = []
    for (parent, child, prompts) in open.sorted(by: { $0.child < $1.child }) where !skipping.contains(child) {
      let unsaid = prompts.values.sorted { ($0.after ?? 0, $0.prompt.id) < ($1.after ?? 0, $1.prompt.id) }
        .filter { Self.tells($0.prompt, approves) && said[child]?.contains($0.prompt.id) != true }
      guard !unsaid.isEmpty, let session = try? await library.session(child), session.parentID == parent else { continue }
      result += unsaid.map { (session, $0.prompt) }
    }
    return result
  }

  /// Whether `parentID` may give its subagents' approvals: once each, and
  /// only when what it could do itself takes no approval. That is a chat
  /// whose own permission mode asks for nothing, the ceiling of its
  /// subagents', or a bot chat, whose bot's starts have no ceiling. Any
  /// other approval is the person's, in the subagent's chat.
  func mayApprove(_ parentID: String) async -> Bool {
    guard let parent = try? await library.session(parentID) else { return false }
    if parent.runtime == .bots { return true }
    return await ceiling(of: parentID).rank >= 3
  }

  /// Whether a prompt is told to a parent: a question or form always, an
  /// approval only one it may allow once.
  static func tells(_ prompt: Prompt, _ mayApprove: Bool) -> Bool {
    prompt.kind != .approval || (mayApprove && prompt.options.contains(where: \.allowsOnce))
  }

  // MARK: Stop

  /// Stop on `parentID` (the person's, or `stop_session`) stops its
  /// subagents that may be working, and theirs, however deep, each on its
  /// owner; the parent says so, and its next turn is told. Only Stop does this.
  @discardableResult
  func cascade(from parentID: String) async -> [(session: Session, outcome: SubagentMark.Outcome)] {
    // A start or message of its under way now is undone as it ends.
    stops[parentID, default: 0] += 1
    let sent = messaged.removeValue(forKey: parentID) ?? [:]
    guard let parent = try? await library.session(parentID) else { return [] }
    // Those working, those waiting on their own subagents, and those idle
    // with work below them, here or on another machine, as synced.
    var working: [Session] = []
    for child in (try? await library.subagents(of: parentID)) ?? [] {
      var busy = !child.settled || child.waitingOnSubagents
      // One here may run a turn that has saved nothing yet.
      if !busy, child.session.machineID == library.machineID, let host = await sessions.openHost(for: child.session.id) {
        busy = await host.isRunning
      }
      // One elsewhere it sent a message whose turn has not ended here yet.
      if !busy, let end = sent[child.session.id], (child.lastEnd ?? 0) <= end { busy = true }
      if !busy { busy = (try? await library.hasWorkBelow(child.session.id)) == true }
      if busy { working.append(child.session) }
    }
    guard !working.isEmpty else { return [] }
    var stopped: [(session: Session, outcome: SubagentMark.Outcome)] = []
    await withTaskGroup(of: [(session: Session, outcome: SubagentMark.Outcome)].self) { group in
      for child in working {
        group.addTask { [self] in
          let request = StopWithParent(sessionID: child.id, parentID: parentID, parentTitle: parent.title)
          let reply: StopWithParent.Reply
          if child.machineID == library.machineID {
            reply = await stopWithParent(request)
          } else if let client = await peers?.client(for: child.machineID),
                    let answered = try? await client.call(request, timeout: .seconds(15)) {
            reply = answered
          } else {
            return [(child, .unreachable)]
          }
          var result: [(session: Session, outcome: SubagentMark.Outcome)] = reply.stopped ? [(child, .stopped)] : []
          for mark in reply.unreachable {
            if let session = try? await library.session(mark.sessionID) { result.append((session, .unreachable)) }
          }
          return result
        }
      }
      for await some in group { stopped += some }
    }
    guard !stopped.isEmpty, parent.machineID == library.machineID else { return stopped }
    let notice = Notice(kind: .subagentsStopped, text: Self.stoppedText(stopped),
                        subagents: stopped.map { SubagentMark(sessionID: $0.session.id, outcome: $0.outcome) })
    await inLane(parentID) { [sessions] in try? await sessions.host(for: parentID).record(notice) }
    return stopped
  }

  /// Stops a subagent here because its parent was stopped: its running turn
  /// stops, it says why, and its own working subagents stop with it.
  func stopWithParent(_ request: StopWithParent) async -> StopWithParent.Reply {
    guard let child = try? await library.session(request.sessionID), child.parentID == request.parentID,
          child.machineID == library.machineID else { return StopWithParent.Reply(stopped: false) }
    // A start or message from the parent still going in here is undone as it lands.
    if child.machineID != (try? await library.session(request.parentID))?.machineID { stops[request.parentID, default: 0] += 1 }
    let stopped = await stop(child, saying: "Stopped with its parent “\(request.parentTitle)”.")
    let below = await cascade(from: request.sessionID)
    return StopWithParent.Reply(stopped: stopped != nil, unreachable: below.filter { $0.outcome == .unreachable }
      .map { SubagentMark(sessionID: $0.session.id, outcome: .unreachable) })
  }

  /// The parent stopped its subagent here with `stop_session`: it says so,
  /// which keeps the turn it ends from waking the parent, and its own working
  /// subagents stop with it. Returns whether a turn was running.
  func stopByParent(_ childID: String, parentTitle: String) async -> Bool {
    guard let child = try? await library.session(childID) else { return false }
    let stopped = await stop(child, saying: "Stopped by its parent “\(parentTitle)”.")
    await cascade(from: childID)
    return stopped == true
  }

  /// Saves why, then stops its running turn, so that turn never looks owed
  /// to the parent. One idle while its own subagents work for it, or whose
  /// turn stopped for a move that is to go on, is working too: it says why,
  /// so what it said before is not reported as its result.
  /// Returns whether a turn was running, or nil when it was not working.
  private func stop(_ child: Session, saying text: String) async -> Bool? {
    let notice = Notice(kind: .stoppedByParent, text: text)
    if let host = await sessions.openHost(for: child.id), let running = try? await host.stopForParent(notice, idleToo: false) {
      return running
    }
    guard let parentID = child.parentID,
          let progress = ((try? await library.subagents(of: parentID)) ?? []).first(where: { $0.session.id == child.id }),
          !progress.settled || progress.waitingOnSubagents,
          let host = try? await sessions.host(for: child.id) else { return nil }
    return try? await host.stopForParent(notice, idleToo: true)
  }

  static func stoppedText(_ stopped: [(session: Session, outcome: SubagentMark.Outcome)]) -> String {
    let done = stopped.filter { $0.outcome == .stopped }.map { "“\($0.session.title)”" }
    let missed = stopped.filter { $0.outcome == .unreachable }.map { "“\($0.session.title)”" }
    var parts: [String] = []
    if !done.isEmpty { parts.append("Stop also stopped \(done.joined(separator: ", ")).") }
    if !missed.isEmpty { parts.append("Could not reach \(missed.joined(separator: ", ")), which may still be working.") }
    return parts.joined(separator: " ")
  }

  /// What the session's next turn is told first: the subagents Stop
  /// stopped since its last message or report (T3's restart note).
  private func preamble(for sessionID: String) async -> String? {
    guard let marks = try? await library.untoldStops(in: sessionID), !marks.isEmpty else { return nil }
    var titled: [(mark: SubagentMark, title: String)] = []
    for mark in marks { titled.append((mark, (try? await library.session(mark.sessionID))?.title ?? "A subagent")) }
    let stopped = titled.filter { $0.mark.outcome == .stopped }
    let missed = titled.filter { $0.mark.outcome == .unreachable }
    var text: [String] = []
    if !stopped.isEmpty {
      text.append("Note: Stop on this session also stopped these subagents before they finished. They will not report back "
        + "on their own, so check them with `read_session` and start again what you still need:\n" + Self.listed(stopped))
    }
    if !missed.isEmpty {
      text.append("Note: Stop on this session could not reach these subagents, so they may still be working:\n"
        + Self.listed(missed))
    }
    return text.joined(separator: "\n")
  }

  private static func listed(_ marks: [(mark: SubagentMark, title: String)]) -> String {
    let shown = marks.prefix(10).map { "- \($0.title) (session \($0.mark.sessionID))" }
    return (shown + (marks.count > 10 ? ["- and \(marks.count - 10) more"] : [])).joined(separator: "\n")
  }

  // MARK: Ceiling and guard

  /// The permission mode `sessionID` (a chat session here) runs with now,
  /// from its host, else as saved, and the ceiling it sets.
  func ceiling(of sessionID: String) async -> (mode: String?, rank: Int) {
    guard let session = try? await library.session(sessionID) else { return (nil, 0) }
    var mode = session.permission
    if let host = await sessions.openHost(for: sessionID) { mode = await host.inEffect().configuration.permission ?? mode }
    let ranks = PermissionRanks(await sessions.runtime(session.runtime)?.permissionRanks)
    return (mode, ranks.ceiling(mode))
  }

  /// Where a start or message from `parentID` to its subagent begins: how
  /// often `parentID` was stopped, and the subagent's newest turn end as synced.
  struct Underway: Sendable {
    var stops: Int
    var lastEnd: Int
  }

  func underway(from parentID: String, to childID: String?) async -> Underway {
    let count = stops[parentID] ?? 0
    guard let childID else { return Underway(stops: count, lastEnd: 0) }
    let progress = ((try? await library.subagents(of: parentID)) ?? []).first { $0.session.id == childID }
    return Underway(stops: count, lastEnd: progress?.lastEnd ?? 0)
  }

  /// A start or message from `parentID` to `child` has gone. When Stop on
  /// `parentID` came meanwhile, the child is stopped as that Stop would have
  /// stopped it, and true is returned. Otherwise one on another machine is
  /// marked messaged, so Stop reaches it before its turn syncs here.
  func went(from parentID: String, to child: Session, _ underway: Underway) async -> Bool {
    guard (stops[parentID] ?? 0) != underway.stops else {
      if child.machineID != library.machineID { messaged[parentID, default: [:]][child.id] = underway.lastEnd }
      return false
    }
    let title = (try? await library.session(parentID))?.title ?? ""
    let request = StopWithParent(sessionID: child.id, parentID: parentID, parentTitle: title)
    if child.machineID == library.machineID {
      _ = await stopWithParent(request)
    } else if let client = await peers?.client(for: child.machineID),
              (try? await client.call(request, timeout: .seconds(15))) != nil {
    } else {
      // As Stop says of one it could not reach.
      let notice = Notice(kind: .subagentsStopped, text: Self.stoppedText([(child, .unreachable)]),
                          subagents: [SubagentMark(sessionID: child.id, outcome: .unreachable)])
      await inLane(parentID) { [sessions] in try? await sessions.host(for: parentID).record(notice) }
    }
    return true
  }
}

/// The requests the subagents' and parents' owners send each other.
func registerSubagents(_ router: inout Router, subagents: Subagents) {
  router.on(StopWithParent.self) { request, caller in
    guard caller.hello.role == .server else { throw ProtocolError(.badRequest, "Only a server stops a subagent with its parent.") }
    return await subagents.stopWithParent(request)
  }
  router.on(SubagentPrompt.self) { request, caller in
    guard caller.hello.role == .server else { throw ProtocolError(.badRequest, "Only a server says what a subagent asks.") }
    await subagents.heard(request)
    return Done()
  }
}
