import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

// The PR loop. A chat's pull requests (linked when its agent opens one with
// `gh pr create`, or by `watch_pull_request`) and the runs it watches are
// read by the chat's owning machine, with that machine's own `gh`, from the
// one scheduler's passes: slowly to keep a pull request's state fresh, and
// often while the chat watches it. News of what it watches wakes the chat
// once, through `SessionHost.send`, with everything one pass found in one
// message. The notice that stands for the message records what it told on
// each link in the same write (`Library.pullRequestEffects`), so a restart
// or a move never tells it again.

/// Reads pull requests and runs from GitHub.
protocol GitHubReading: Sendable {
  func pullRequest(_ repository: String, _ number: Int) async throws -> PullRequestRead
  func run(_ repository: String, _ id: Int) async throws -> PullRequestRead
}

/// GitHub through this machine's own `gh`, as Woven's launcher runs it:
/// with the token from Settings → GitHub, else gh's own sign-in.
final class GitHubCLI: GitHubReading {
  /// The account `gh` reads as, and when it was asked: asked again hourly, for a changed sign-in.
  private let viewer = Mutex<(login: String, at: Date)?>(nil)

  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  func pullRequest(_ repository: String, _ number: Int) async throws -> PullRequestRead {
    let me = try await login()
    let filter = """
      {title, state, isDraft, head: .headRefOid, base: .baseRefName, mergeable, author: (.author.login // ""), \
      mergedBy: (.mergedBy.login // ""), mergeCommit: (.mergeCommit.oid // ""), \
      checks: [.statusCheckRollup[]? | {name: (.name // .context // ""), workflow: (.workflowName // ""), status: (.status // ""), \
      conclusion: (.conclusion // .state // ""), url: (.detailsUrl // .targetUrl // ""), done: (.completedAt // .createdAt // "")}], \
      remarks: ([.comments[]? | {author: (.author.login // ""), at: .createdAt, text: ((.body // "")[0:300]), url: (.url // "")}] \
      + [.reviews[]? | select(.submittedAt != null and (.state != "APPROVED" or (.body // "") != "")) \
      | {author: (.author.login // ""), at: .submittedAt, \
      text: (if (.body // "") == "" then (.state // "" | ascii_downcase | gsub("_"; " ")) else .body[0:300] end), url: ""}] \
      | sort_by(.at) | .[-30:])}
      """
    let output = try await gh(["pr", "view", String(number), "--repo", repository, "--json",
                               "title,state,isDraft,headRefOid,baseRefName,mergeable,author,mergedBy,mergeCommit,statusCheckRollup,comments,reviews",
                               "--jq", filter])
    let value = try Wire.decoder.decode(JSONValue.self, from: Data(output.utf8))
    return Self.pullRequest(value, viewer: me)
  }

  func run(_ repository: String, _ id: Int) async throws -> PullRequestRead {
    let filter = """
      {status, conclusion, title: .displayTitle, workflow: .workflowName, head: .headSha, \
      failing: [.jobs[]? | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out") \
      | {name, url}]}
      """
    let output = try await gh(["run", "view", String(id), "--repo", repository, "--json",
                               "status,conclusion,displayTitle,workflowName,headSha,jobs", "--jq", filter])
    return Self.run(try Wire.decoder.decode(JSONValue.self, from: Data(output.utf8)))
  }

  /// A pull request as `gh pr view` gives it, through the filter above.
  /// Remarks by the account `gh` reads as are the agent's own, and an
  /// approval with nothing said asks for nothing.
  /// Checks that all finished within `settling` of `now` still count as
  /// running: a job that waits on another can appear only once that one
  /// is done, and a pass is told once.
  static func pullRequest(_ value: JSONValue, viewer: String, now: Date = Date(),
                          settling: TimeInterval = 60) -> PullRequestRead {
    let own = viewer.lowercased()
    var failing: [PullRequestRead.Check] = []
    var pending = false
    var passed = Set<String>(), cancelled = Set<String>()
    var newest = Date.distantPast
    let checks = value["checks"]?.array ?? []
    for check in checks {
      let status = (check["status"]?.string ?? "").uppercased()
      let conclusion = (check["conclusion"]?.string ?? "").uppercased()
      let name = check["name"]?.string ?? "", workflow = check["workflow"]?.string ?? ""
      if let done = check["done"]?.string.flatMap(Self.date) { newest = max(newest, done) }
      // A cancelled check was mostly replaced by a newer run of it: it fails nothing.
      if ["FAILURE", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "ERROR"].contains(conclusion) {
        failing.append(PullRequestRead.Check(name: workflow.isEmpty || workflow == name ? name : "\(workflow) / \(name)",
                                             url: check["url"]?.string ?? ""))
      } else if conclusion == "CANCELLED" {
        cancelled.insert(name)
      } else if (!status.isEmpty && status != "COMPLETED") || ["PENDING", "EXPECTED", ""].contains(conclusion) {
        pending = true
      } else {
        passed.insert(name)
      }
    }
    // One cancelled and not run again passes nothing, though it fails nothing either.
    let unfinished = !cancelled.subtracting(passed).isEmpty
    if !pending, failing.isEmpty, !unfinished, now.timeIntervalSince(newest) < settling { pending = true }
    let state: PullRequestLink.State = switch value["state"]?.string {
    case "MERGED": .merged
    case "CLOSED": .closed
    default: value["isDraft"]?.bool == true ? .draft : .open
    }
    let remarks = (value["remarks"]?.array ?? []).compactMap { remark -> PullRequestRead.Remark? in
      guard let author = remark["author"]?.string, author.lowercased() != own,
            let at = remark["at"]?.string.flatMap(Self.date) else { return nil }
      let url = remark["url"]?.string ?? ""
      return PullRequestRead.Remark(author: author, at: at, text: remark["text"]?.string ?? "", url: url.isEmpty ? nil : url)
    }
    func text(_ key: String) -> String? { value[key]?.string.flatMap { $0.isEmpty ? nil : $0 } }
    return PullRequestRead(
      title: value["title"]?.string ?? "", state: state, head: value["head"]?.string ?? "", base: value["base"]?.string ?? "",
      checks: checks.isEmpty ? nil : !failing.isEmpty || unfinished ? .failing : pending ? .pending : .passing, failing: failing,
      conflict: value["mergeable"]?.string == "UNKNOWN" ? nil : value["mergeable"]?.string == "CONFLICTING", remarks: remarks,
      mergedBy: text("mergedBy"),
      mergeCommit: text("mergeCommit"))
  }

  /// A run as `gh run view` gives it, through the filter above.
  static func run(_ value: JSONValue) -> PullRequestRead {
    let done = value["status"]?.string == "completed"
    let conclusion = value["conclusion"]?.string ?? ""
    let workflow = value["workflow"]?.string ?? ""
    let failing = (value["failing"]?.array ?? []).map {
      PullRequestRead.Check(name: $0["name"]?.string ?? "", url: $0["url"]?.string ?? "")
    }
    return PullRequestRead(
      title: workflow.isEmpty ? value["title"]?.string ?? "" : workflow, state: done ? .closed : .open,
      head: value["head"]?.string ?? "",
      checks: !done ? .pending : ["success", "skipped", "neutral"].contains(conclusion) ? .passing : .failing,
      failing: failing)
  }

  private static func date(_ text: String) -> Date? {
    let parser = ISO8601DateFormatter()
    if let date = parser.date(from: text) { return date }
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return parser.date(from: text)
  }

  /// The account `gh` reads as.
  private func login() async throws -> String {
    if let known = viewer.withLock({ $0 }), known.at.timeIntervalSinceNow > -3600 { return known.login }
    let login = try await gh(["api", "user", "--jq", ".login"]).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !login.isEmpty else { throw Failure(description: "gh did not say which GitHub account it uses.") }
    viewer.withLock { $0 = (login, Date()) }
    return login
  }

  private func gh(_ arguments: [String]) async throws -> String {
    guard let gh = ChildProcess.find("gh", path: ChildProcess.environment()["PATH"]) else {
      throw Failure(description: "GitHub CLI (gh) is not installed on this machine.")
    }
    let result = await ChildProcess.run(gh, arguments, environment: ["GH_PROMPT_DISABLED": "1", "NO_COLOR": "1"],
                                        mergeErrors: false, timeout: .seconds(60))
    guard result.status == 0 else {
      let said = result.errors.trimmingCharacters(in: .whitespacesAndNewlines)
      throw Failure(description: said.isEmpty ? "gh \(arguments.prefix(2).joined(separator: " ")) failed." : String(said.prefix(500)))
    }
    return result.output
  }
}

/// What one watched link has to tell its chat now.
struct PullRequestNews: Sendable, Equatable {
  /// What the agent is told.
  var lines: [String]
  /// What the chat shows.
  var summary: String
  /// It starts a turn; otherwise it is only saved, or, with `silent`, not even that.
  var wakes: Bool
  var silent = false
  var mark: PullRequestMark

  /// Comment-only wakes in a row after which a watch ends (T3's limit), so
  /// two agents answering each other's comments do not go on for ever.
  static let quietWakeLimit = 10

  /// Compares what was last read of a watched link with what its chat was
  /// told: nil when there is nothing new. A pull request wakes its chat for
  /// checks newly failing on its head, every check passing on it, a new
  /// conflict with its base, new comments or reviews by anyone but the
  /// agent's account, and a merge by someone else. One closed by someone else
  /// only says so; one the agent merged or closed itself ends the watch in
  /// silence. A run wakes its chat once, when it finishes.
  static func of(_ row: PullRequestRow) -> PullRequestNews? {
    guard row.watching, row.told.baseline, let read = row.read else { return nil }
    let ending = PullRequestMark(id: row.id, url: row.url, ends: true)
    if row.kind == .run {
      guard read.state == .closed else { return nil }
      let outcome = read.checks == .passing ? "succeeded" : "failed"
      var lines = ["The run \(read.title.isEmpty ? String(row.number) : read.title) (\(row.url)) finished: it \(outcome)."]
      for job in read.failing { lines.append("  - \(job.name) failed: \(job.url)") }
      if read.checks != .passing { lines.append("  Read its log with `gh run view \(row.number) --repo \(row.repository) --log-failed`.") }
      return PullRequestNews(lines: lines, summary: "\(read.title.isEmpty ? "Run" : read.title) \(outcome)", wakes: true, mark: ending)
    }
    let name = "pull request #\(row.number) (\(row.url))"
    switch read.state {
    case .merged, .closed:
      if row.closedByAgent { return PullRequestNews(lines: [], summary: "", wakes: false, silent: true, mark: ending) }
      var settling = ending
      settling.settles = true
      guard read.state == .merged else {
        return PullRequestNews(lines: ["The \(name) was closed without merging, so Woven Matter stopped watching it."],
                               summary: "#\(row.number) was closed", wakes: false, mark: settling)
      }
      let base = read.base.isEmpty ? "its base branch" : read.base
      let by = read.mergedBy.map { " by \($0)" } ?? ""
      let commit = read.mergeCommit.map { " as \($0.prefix(7))" } ?? ""
      return PullRequestNews(lines: [
        "The \(name) was merged into \(base)\(by)\(commit), so Woven Matter stopped watching it.",
        "If you worked on its branch: switch back to \(base) and pull, and remove the worktree you made for it, if any, "
          + "when it has nothing uncommitted. Then end your turn.",
      ], summary: "#\(row.number) was merged into \(base)\(by)", wakes: true, mark: settling)
    case .open, .draft:
      let failing = read.failing.filter { !row.told.failing.contains($0.name) }
      let conflict = read.conflict == true && !row.told.conflict
      let passed = read.checks == .passing && !row.told.passed
      // What it told is saved to the millisecond.
      let remarks = read.remarks.filter { $0.at >= (row.told.remarksThrough ?? .distantPast).addingTimeInterval(0.001) }
      guard !failing.isEmpty || passed || conflict || !remarks.isEmpty else { return nil }
      var lines = ["The \(name):"]
      var summary: [String] = []
      if !failing.isEmpty {
        lines.append("- Checks failed on \(read.head.prefix(7)):")
        for check in failing { lines.append("  - \(check.name) \(check.url)") }
        if let run = failing.lazy.compactMap({ GitHubCommands.run(at: $0.url) }).first {
          lines.append("  Read a failed run's log with `gh run view \(run.number) --repo \(run.repository) --log-failed`.")
        }
        summary.append(failing.count == 1 ? "\(failing[0].name) failed" : "\(failing.count) checks failed")
      }
      if passed {
        lines.append("- Every check passed on \(read.head.prefix(7)): nothing to fix. Unless your task has more to do on it, "
          + "tell the person it is ready to merge.")
        summary.append("checks passed")
      }
      if conflict {
        lines.append("- It now conflicts with \(read.base.isEmpty ? "its base branch" : read.base).")
        summary.append("conflicts with \(read.base.isEmpty ? "its base" : read.base)")
      }
      if !remarks.isEmpty {
        lines.append(remarks.count == 1 ? "- A new comment or review:" : "- \(remarks.count) new comments or reviews:")
        for remark in remarks {
          let text = remark.text.split(whereSeparator: \.isNewline).joined(separator: " ")
          lines.append("  - \(remark.author): “\(text.prefix(200))”" + (remark.url.map { " \($0)" } ?? ""))
        }
        lines.append("  Read them whole with `gh pr view \(row.number) --repo \(row.repository) --comments`, and review "
          + "comments on lines with `gh api repos/\(row.repository)/pulls/\(row.number)/comments`.")
        summary.append(remarks.count == 1 ? "a comment from \(remarks[0].author)" : "\(remarks.count) comments")
      }
      // A pass neither counts toward the comment-only limit nor resets it.
      let quietWakes = !failing.isEmpty || conflict ? 0 : remarks.isEmpty ? row.told.quietWakes : row.told.quietWakes + 1
      let ends = !remarks.isEmpty && quietWakes >= quietWakeLimit
      if ends {
        lines.append("- That is \(quietWakeLimit) wakes in a row for comments alone, so Woven Matter stopped watching it. "
          + "Call `watch_pull_request` to watch it again.")
      }
      let mark = PullRequestMark(
        id: row.id, url: row.url, head: read.head, failing: read.failing.map(\.name), conflict: read.conflict == true,
        passed: read.checks == .passing, remarksThrough: remarks.map(\.at).max() ?? row.told.remarksThrough, quietWakes: quietWakes, ends: ends ? true : nil)
      return PullRequestNews(lines: lines, summary: "#\(row.number): " + summary.joined(separator: ", "), wakes: true, mark: mark)
    }
  }

  /// The one message a chat is woken with, for everything one pass found.
  static func message(_ news: [PullRequestNews]) -> String {
    // Only news of an open pull request asks for work on it.
    let tail = !news.contains(where: { $0.mark.head != nil })
      ? ""
      : "\n\nAct on each item as your task requires, push any fix, and end your turn: Woven Matter wakes you again on the next "
        + "change. Do not poll with `gh` or wait on CI. Hand the pull request back to the person once your work on it is done."
    return "This message is from Woven Matter, not the person: news from GitHub on what you watch.\n\n"
      + news.map { $0.lines.joined(separator: "\n") }.joined(separator: "\n\n") + tail
  }

  static let author = ItemAuthor(botID: nil, name: "GitHub", source: .pullRequest)
}

/// This machine's reads of its chats' pull requests and runs, and the wakes
/// their news brings. The scheduler asks it on each pass what is due
/// (`due`); it reads in the background, at most `concurrentReads` at once.
actor PullRequestWatcher {
  static let concurrentReads = 4
  /// Failed reads in a row after which a watch ends, as in T3; with the
  /// waits between them doubling, about two hours.
  static let failureLimit = 8

  private let library: Library
  private let sessions: SessionManager
  private let reader: any GitHubReading
  /// When each link was last read here, by id. Not saved: after a start, each is read once at first.
  private var lastRead: [String: Date] = [:]
  private var reading: Set<String> = []
  private var failures: [String: Int] = [:]
  /// Chats whose links are read at the next pass: something their agent ran may have changed them.
  private var soon: Set<String> = []
  /// Chats with news not yet delivered, and those being delivered to now.
  private var pending: Set<String> = []
  private var delivering: Set<String> = []
  /// Chats whose news changed while it was being delivered.
  private var again: Set<String> = []
  /// A chat whose delivery failed other than as busy waits until then.
  private var retries: [String: (at: Date, delay: TimeInterval)] = [:]
  private var started = false
  /// Asks the scheduler for a pass now.
  private var poke: (@Sendable () async -> Void)?

  init(library: Library, sessions: SessionManager, reader: any GitHubReading) {
    self.library = library
    self.sessions = sessions
    self.reader = reader
  }

  func setPoke(_ poke: @escaping @Sendable () async -> Void) { self.poke = poke }

  /// How often a link is read: a run or a pull request with checks running
  /// every minute while watched, other watched pull requests every three,
  /// and the open pull requests the chat only links every ten.
  static func interval(_ row: PullRequestRow) -> TimeInterval {
    guard row.watching else { return 600 }
    if row.kind == .run { return 60 }
    return row.read?.checks == .pending || row.read?.checks == nil || !row.told.baseline ? 60 : 180
  }

  /// Starts the reads that are due and tries the news not yet delivered;
  /// returns how long until the next read is due. Watches of chats settled
  /// since end first.
  func due(now: Date = Date()) async -> TimeInterval {
    _ = try? await library.endWatchesOfSettledChats()
    guard let rows = try? await library.pullRequestsToRead() else { return Scheduler.longestSleep }
    if !started {
      started = true
      pending.formUnion(rows.filter(\.watching).map(\.sessionID))
    }
    var soonest = Scheduler.longestSleep
    var asked = soon
    for row in rows {
      // A read under way may have started before what the agent just ran: the chat waits for another.
      guard !reading.contains(row.id) else {
        asked.remove(row.sessionID)
        continue
      }
      let at = soon.contains(row.sessionID) ? now : lastRead[row.id].map { $0.addingTimeInterval(Self.wait(row, failures[row.id] ?? 0)) } ?? now
      guard at <= now else {
        soonest = min(soonest, at.timeIntervalSince(now))
        continue
      }
      guard reading.count < Self.concurrentReads else {
        soonest = min(soonest, 1)
        asked.remove(row.sessionID)
        continue
      }
      read(row)
    }
    soon.subtract(asked)
    for sessionID in pending where retries[sessionID].map({ $0.at <= now }) ?? true { deliver(sessionID) }
    return soonest
  }

  /// How long after a read the next is due: each failed read in a row
  /// doubles the wait, up to half an hour, so GitHub out of reach for a
  /// while ends no watch.
  static func wait(_ row: PullRequestRow, _ failures: Int) -> TimeInterval {
    guard failures > 0 else { return interval(row) }
    return min(interval(row) * pow(2, Double(min(failures, 10))), 1800)
  }

  /// Something the chat's agent ran may have changed what it links (a push,
  /// `gh pr`, `gh run`): its links are read at once.
  func readSoon(_ sessionID: String) async {
    soon.insert(sessionID)
    await poke?()
  }

  private func read(_ row: PullRequestRow) {
    reading.insert(row.id)
    let library = library, reader = reader
    Task {
      do {
        let read = row.kind == .run ? try await reader.run(row.repository, row.number)
          : try await reader.pullRequest(row.repository, row.number)
        let saved = try await library.savePullRequestRead(row.id, read)
        await self.finished(row, saved: saved, error: nil)
      } catch {
        await self.finished(row, saved: nil, error: error)
      }
    }
  }

  private func finished(_ row: PullRequestRow, saved: PullRequestRow?, error: (any Error)?) async {
    reading.remove(row.id)
    lastRead[row.id] = Date()
    guard let error else {
      failures[row.id] = nil
      if saved?.watching == true {
        pending.insert(row.sessionID)
        deliver(row.sessionID)
      }
      return
    }
    let count = (failures[row.id] ?? 0) + 1
    failures[row.id] = count
    // A watch that cannot be read for hours ends, and the chat says why.
    guard row.watching, count >= Self.failureLimit else { return }
    failures[row.id] = nil
    let text = "Stopped watching \(row.kind == .run ? "the run" : "#\(row.number)"): GitHub could not be read "
      + "\(Self.failureLimit) times in a row. \(String(describing: error))"
    guard let host = try? await sessions.host(for: row.sessionID) else { return }
    try? await host.record(
      Notice(kind: .pullRequestEnded, text: text, pullRequests: [PullRequestMark(id: row.id, url: row.url, ends: true)]),
      author: PullRequestNews.author)
    await host.pullRequestWatchesEnded()
  }

  /// Delivers what the chat's watched links have to tell, one delivery per
  /// chat at a time; news saved during one is delivered after it: everything
  /// in one message that starts a turn, while the chat is idle and no
  /// question waits; never as a steer. A busy chat gets it when its turn
  /// ends (the scheduler's next pass). News that starts no turn (a pull
  /// request closed) is saved at once.
  private func deliver(_ sessionID: String) {
    guard delivering.insert(sessionID).inserted else {
      again.insert(sessionID)
      return
    }
    Task {
      let delivered = await self.deliverNow(sessionID)
      await self.delivered(sessionID, delivered)
    }
  }

  private func delivered(_ sessionID: String, _ outcome: Delivery) {
    delivering.remove(sessionID)
    switch outcome {
    case .done:
      pending.remove(sessionID)
      retries[sessionID] = nil
    case .held:
      pending.insert(sessionID)
    case .failed:
      pending.insert(sessionID)
      let delay = min((retries[sessionID]?.delay ?? 15) * 2, 600)
      retries[sessionID] = (Date().addingTimeInterval(delay), delay)
    }
    if again.remove(sessionID) != nil, outcome != .failed { deliver(sessionID) }
  }

  private enum Delivery { case done, held, failed }

  private func deliverNow(_ sessionID: String) async -> Delivery {
    guard let session = try? await library.session(sessionID), session.machineID == library.machineID,
          !session.archived, session.runtime != .bots,
          let rows = try? await library.pullRequestRows(sessionID: sessionID) else { return .done }
    var news = rows.compactMap(PullRequestNews.of)
    let silent = news.filter(\.silent)
    for quiet in silent { _ = try? await library.setWatching(quiet.mark.id, false) }
    news.removeAll(where: \.silent)
    guard !news.isEmpty else {
      if !silent.isEmpty, let host = try? await sessions.host(for: sessionID) { await host.pullRequestWatchesEnded() }
      return .done
    }
    guard let host = try? await sessions.host(for: sessionID) else { return .failed }
    let text = news.map(\.summary).joined(separator: " · ")
    guard news.contains(where: \.wakes) else {
      do {
        try await host.record(Notice(kind: .pullRequestEnded, text: text, pullRequests: news.map(\.mark)),
                              author: PullRequestNews.author)
      } catch {
        return .failed
      }
      await host.pullRequestWatchesEnded()
      return .done
    }
    guard await host.isIdle else { return .held }
    let message = PullRequestNews.message(news)
    do {
      // Unlike a subagent's report, news goes after a stopped turn: it is new work.
      try await host.send(message, attachments: [], author: PullRequestNews.author, delivered: message, steers: false,
                          record: .notice(Notice(kind: .pullRequestUpdate, text: text, pullRequests: news.map(\.mark))))
      return .done
    } catch let error as ProtocolError where error.code == .busy {
      return .held
    } catch {
      // Saved, perhaps, but the runtime did not take it: told again later.
      try? await library.untell(rows.filter { row in news.contains { $0.mark.id == row.id } })
      return .failed
    }
  }
}

/// What each session host here tells the watcher; a host is made before it starts.
final class PullRequestHook: Sendable {
  private let action = Mutex<(@Sendable (String) async -> Void)?>(nil)

  func set(_ value: @escaping @Sendable (_ sessionID: String) async -> Void) { action.withLock { $0 = value } }

  /// The session's agent pushed, or ran `gh pr` or `gh run`.
  func ran(_ sessionID: String) {
    guard let action = action.withLock({ $0 }) else { return }
    Task { await action(sessionID) }
  }
}

// MARK: Watching, for the tools

extension PullRequestWatcher {
  /// Links and watches a pull request or run for the chat, reading it now:
  /// what it is, and what the agent does next. One already merged, closed
  /// or finished is linked but not watched.
  func watch(sessionID: String, url: String) async throws -> (row: PullRequestRow, next: String) {
    let (kind, repository, number) = try Self.parse(url)
    let read = kind == .run ? try await reader.run(repository, number) : try await reader.pullRequest(repository, number)
    let canonical = Self.address(kind, repository, number)
    let open = read.state == .open || read.state == .draft
    let id = Library.pullRequestID(sessionID: sessionID, kind: kind, repository: repository, number: number)
    let watchedAlready = try await library.pullRequestRow(id)?.watching == true
    var row = try await library.linkPullRequest(sessionID: sessionID, kind: kind, repository: repository, number: number,
                                                url: canonical, watching: open)
    row = try await library.savePullRequestRead(row.id, read) ?? row
    lastRead[row.id] = Date()
    // A watch that was on already goes on: what this read found is told once the turn ends.
    if row.watching { pending.insert(sessionID) }
    if kind == .run {
      guard open else {
        return (row, "This run already finished: it \(read.checks == .passing ? "succeeded" : "failed"), so there is nothing "
          + "to watch. Act on that now.")
      }
      return (row, "Woven Matter wakes you once when this run finishes. End your turn now; do not poll with `gh`.")
    }
    guard open else {
      return (row, "This pull request is already \(read.state.rawValue), so there is nothing to watch. Report that and end your turn.")
    }
    var next: [String] = []
    // A watch already on tells what this read found once the turn ends.
    if !watchedAlready, read.checks == .passing {
      next.append("Every check already passes on \(read.head.prefix(7)); the watch wakes you only for later changes.")
    }
    if !watchedAlready, !read.failing.isEmpty {
      next.append("Checks already fail on \(read.head.prefix(7)): \(read.failing.map(\.name).joined(separator: ", ")). "
        + "Act on that now; the watch wakes you only for later changes.")
    }
    if read.conflict == true {
      next.append("It already conflicts with \(read.base). Act on that now.")
    }
    next.append("Woven Matter wakes you when a check fails, every check passes, the branch conflicts with its base, "
      + "anyone but your own GitHub account comments or reviews, or someone else merges it. Hand the pull request to the person now and end your turn: do not wait on CI "
      + "or poll with `gh`.")
    return (row, next.joined(separator: " "))
  }

  /// Ends the chat's watch of a pull request or run; the link stays.
  func unwatch(sessionID: String, url: String) async throws -> PullRequestRow {
    let (kind, repository, number) = try Self.parse(url)
    let id = Library.pullRequestID(sessionID: sessionID, kind: kind, repository: repository, number: number)
    guard let row = try await library.setWatching(id, false) else {
      throw ToolFailure("This chat does not watch \(url).")
    }
    return row
  }

  static func parse(_ url: String) throws -> (PullRequestLink.Kind, String, Int) {
    if let pull = GitHubCommands.pullRequest(at: url) { return (.pullRequest, pull.repository, pull.number) }
    if let run = GitHubCommands.run(at: url) { return (.run, run.repository, run.number) }
    throw ToolFailure("Give the address of a pull request (https://github.com/OWNER/REPO/pull/N) or of a GitHub "
      + "Actions run (https://github.com/OWNER/REPO/actions/runs/N).")
  }

  static func address(_ kind: PullRequestLink.Kind, _ repository: String, _ number: Int) -> String {
    "https://github.com/\(repository)/" + (kind == .run ? "actions/runs/\(number)" : "pull/\(number)")
  }
}
