import Foundation
import WovenProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Pull requests linked to chats, and the GitHub Actions runs chats watch:
// one synced row each (`pull_requests`), written only by the machine that
// owns the chat. It reads them with its own `gh`, saves what it read, and
// wakes the chat with news of those it watches. What a chat was told of one
// is saved on its row in the same write as the notice that told it, so the
// same news is never told twice, after a restart or a move included.

/// What the owner last read of a pull request or run.
public struct PullRequestRead: Codable, Sendable, Hashable {
  public struct Check: Codable, Sendable, Hashable {
    public var name: String
    public var url: String

    public init(name: String, url: String) {
      self.name = name
      self.url = url
    }
  }

  /// A comment or review by someone other than the account `gh` uses.
  public struct Remark: Codable, Sendable, Hashable {
    public var author: String
    public var at: Date
    /// Its start.
    public var text: String
    public var url: String?

    public init(author: String, at: Date, text: String, url: String? = nil) {
      self.author = author
      self.at = at
      self.text = text
      self.url = url
    }
  }

  public var title: String
  public var state: PullRequestLink.State
  public var head: String
  public var base: String
  public var checks: PullRequestLink.Checks?
  /// The checks failing on `head`, or a finished run's failed jobs.
  public var failing: [Check]
  /// Nil while GitHub works it out (after its base moved, say).
  public var conflict: Bool?
  /// The newest comments and reviews by others, oldest first.
  public var remarks: [Remark]
  /// Who merged it, and the commit it was merged as.
  public var mergedBy: String?
  public var mergeCommit: String?

  public init(title: String, state: PullRequestLink.State, head: String = "", base: String = "",
              checks: PullRequestLink.Checks? = nil, failing: [Check] = [], conflict: Bool? = false, remarks: [Remark] = [],
              mergedBy: String? = nil, mergeCommit: String? = nil) {
    self.title = title
    self.state = state
    self.head = head
    self.base = base
    self.checks = checks
    self.failing = failing
    self.conflict = conflict
    self.remarks = remarks
    self.mergedBy = mergedBy
    self.mergeCommit = mergeCommit
  }
}

/// One row of `pull_requests` as its owner works with it.
public struct PullRequestRow: Sendable, Hashable {
  /// What the chat has been told of it while it watches.
  public struct Told: Sendable, Hashable {
    /// Its first read since the watch began is recorded, not told.
    public var baseline: Bool
    public var head: String
    public var failing: [String]
    public var conflict: Bool
    /// Every check passed on `head`, and it said so.
    public var passed: Bool
    public var remarksThrough: Date?
    public var quietWakes: Int
  }

  public var id: String
  public var sessionID: String
  public var machineID: String
  public var kind: PullRequestLink.Kind
  public var url: String
  public var repository: String
  public var number: Int
  public var watching: Bool
  public var linkedAt: Date
  /// Nil before its first read.
  public var read: PullRequestRead?
  public var told: Told
  /// The chat's own agent merged or closed it (`gh pr merge`, `gh pr close`).
  public var closedByAgent: Bool
  /// The chat settles once the turn its news starts ends.
  public var settles: Bool

  public var link: PullRequestLink {
    PullRequestLink(id: id, kind: kind, url: url, repository: repository, number: number, title: read?.title ?? "",
                    state: read?.state ?? .open, checks: read?.checks, conflict: read?.conflict ?? false,
                    watching: watching, linkedAt: linkedAt)
  }
}

extension Library {
  /// One link per chat and pull request (or run), whichever machine or
  /// detection makes it, so two of them write the same row.
  public static func pullRequestID(sessionID: String, kind: PullRequestLink.Kind, repository: String, number: Int) -> String {
    let key = "\(sessionID) \(kind.rawValue) \(repository.lowercased())#\(number)"
    return SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  /// Links a pull request or run to a chat this machine owns, or finds it
  /// linked; `watching` also starts a watch, whose first read is recorded,
  /// not told. A watch already on goes on as it is.
  public func linkPullRequest(sessionID: String, kind: PullRequestLink.Kind, repository: String, number: Int, url: String,
                              watching: Bool) async throws -> PullRequestRow {
    let machineID = machineID
    return try await write { writer in
      guard let session = try writer.row("sessions", sessionID), !session.bool("deleted") else {
        throw LibraryError(.notFound, "No session \(sessionID).")
      }
      guard session.text("machine_id") == machineID else {
        throw LibraryError(.notOwner(machineID: session.text("machine_id") ?? ""), "Another machine owns this session.")
      }
      let id = Self.link(sessionID: sessionID, kind: kind, repository: repository, number: number, url: url, writer)
      if watching, try writer.row("pull_requests", id)?.bool("watching") != true {
        try writer.put("pull_requests", id: id, [
          "watching": .integer(1), "told": .integer(0), "quiet_wakes": .integer(0), "closed_by_agent": .integer(0),
          "settles": .integer(0),
        ])
      }
      guard let row = try writer.row("pull_requests", id) else { throw LibraryError(.notFound, "No link \(id).") }
      return try Self.pullRequest(row)
    }
  }

  /// The row's id, inserting it when the chat has none for it yet.
  @discardableResult
  private static func link(sessionID: String, kind: PullRequestLink.Kind, repository: String, number: Int, url: String,
                           _ writer: Writer) -> String {
    let id = pullRequestID(sessionID: sessionID, kind: kind, repository: repository, number: number)
    if (try? writer.row("pull_requests", id)) == nil {
      _ = try? writer.put("pull_requests", id: id, [
        "session_id": .text(sessionID), "machine_id": .text(writer.machineID), "kind": .text(kind.rawValue),
        "url": .text(url), "repository": .text(repository), "number": .integer(Int64(number)),
        "linked_at": .integer(Writer.now()),
      ])
    }
    return id
  }

  /// Ends a watch, or starts one again, on its owner; the link stays.
  @discardableResult
  public func setWatching(_ id: String, _ watching: Bool) async throws -> PullRequestRow? {
    try await write { writer in
      guard let row = try writer.row("pull_requests", id), !row.bool("deleted"),
            row.text("machine_id") == writer.machineID else { return nil }
      if row.bool("watching") != watching {
        var values: [String: SQLValue] = ["watching": .integer(watching ? 1 : 0)]
        if watching {
          values["told"] = .integer(0)
          values["quiet_wakes"] = .integer(0)
          values["closed_by_agent"] = .integer(0)
          values["settles"] = .integer(0)
        }
        try writer.put("pull_requests", id: id, values)
      }
      return try writer.row("pull_requests", id).map(Self.pullRequest)
    }
  }

  public func pullRequestRow(_ id: String) async throws -> PullRequestRow? {
    try await read { db in
      try db.query("SELECT * FROM pull_requests WHERE id = ? AND deleted = 0", [.text(id)]).first.map(Self.pullRequest)
    }
  }

  /// A chat's links, oldest first.
  public func pullRequestRows(sessionID: String) async throws -> [PullRequestRow] {
    try await read { db in
      try db.query("SELECT * FROM pull_requests WHERE session_id = ? AND deleted = 0 ORDER BY linked_at, id",
                   [.text(sessionID)]).map(Self.pullRequest)
    }
  }

  /// What this machine reads: the pull requests of its chats outside Trash
  /// that may still change, and whatever they watch.
  public func pullRequestsToRead() async throws -> [PullRequestRow] {
    let machineID = machineID
    return try await read { db in
      try db.query("""
        SELECT p.* FROM pull_requests p JOIN sessions s ON s.id = p.session_id
        WHERE p.deleted = 0 AND s.deleted = 0 AND p.machine_id = ? AND s.archived = 0
          AND (p.watching = 1 OR (p.kind = 'pullRequest' AND p.state IN ('open', 'draft')))
        ORDER BY p.linked_at, p.id
        """, [.text(machineID)]).map(Self.pullRequest)
    }
  }

  /// Ends the watches this machine keeps for chats settled since, here or
  /// on another machine. Whether any ended.
  @discardableResult
  public func endWatchesOfSettledChats() async throws -> Bool {
    let machineID = machineID
    let settled = try await read { db in
      try db.query("""
        SELECT DISTINCT s.id FROM pull_requests p JOIN sessions s ON s.id = p.session_id
        WHERE p.deleted = 0 AND p.watching = 1 AND p.machine_id = ? AND s.settled_at > 0
          AND s.settled_at >= COALESCE((SELECT MAX(i.created_at) FROM session_items i
            WHERE i.session_id = s.id AND i.deleted = 0 AND NOT (i.kind = 'notice'
              AND json_extract(i.body, '$.notice.kind') = 'turnEnded')), 0)
        """, [.text(machineID)]).compactMap { $0.text("id") }
    }
    guard !settled.isEmpty else { return false }
    try await write { writer in
      for sessionID in settled { try Self.endWatches(of: sessionID, writer) }
    }
    return true
  }

  /// Puts back what a notice recorded as told when its turn never came, so
  /// the news is told again.
  public func untell(_ rows: [PullRequestRow]) async throws {
    try await write { writer in
      for told in rows {
        guard let row = try writer.row("pull_requests", told.id), !row.bool("deleted"),
              row.text("machine_id") == writer.machineID else { continue }
        let values: [String: SQLValue] = [
          "told_head": .text(told.told.head), "told_failing": .text(Self.json(told.told.failing)),
          "told_conflict": .integer(told.told.conflict ? 1 : 0), "told_passed": .integer(told.told.passed ? 1 : 0),
          "told_remarks": .integer(told.told.remarksThrough.map(Self.millis) ?? 0),
          "quiet_wakes": .integer(Int64(told.told.quietWakes)), "watching": .integer(told.watching ? 1 : 0),
          "settles": .integer(told.settles ? 1 : 0),
        ]
        let changed = values.filter { row[$0.key] != $0.value }
        if !changed.isEmpty { try writer.put("pull_requests", id: told.id, changed) }
      }
    }
  }

  /// Saves what was read. The first read of a watch is its baseline: it is
  /// recorded as told. After it, what no longer holds is no longer counted
  /// as told (a check that passed again, a conflict resolved), so it is told
  /// when it comes back; a new head starts its checks afresh. A conflict
  /// GitHub has not worked out keeps what was last read. Only the owner
  /// saves: a read that lands after its chat moved is dropped.
  @discardableResult
  public func savePullRequestRead(_ id: String, _ read: PullRequestRead) async throws -> PullRequestRow? {
    let failing = String(decoding: try Wire.encoder.encode(read.failing), as: UTF8.self)
    let remarks = String(decoding: try Wire.encoder.encode(read.remarks), as: UTF8.self)
    return try await write { writer in
      guard let row = try writer.row("pull_requests", id), !row.bool("deleted"),
            row.text("machine_id") == writer.machineID else { return nil }
      let conflict = read.conflict ?? row.bool("conflict")
      var values: [String: SQLValue] = [
        "title": .text(read.title), "state": .text(read.state.rawValue), "head": .text(read.head), "base": .text(read.base),
        "checks": .text(read.checks?.rawValue ?? ""), "failing": .text(failing), "conflict": .integer(conflict ? 1 : 0),
        "remarks": .text(remarks), "merged_by": .text(read.mergedBy ?? ""), "merge_commit": .text(read.mergeCommit ?? ""),
      ]
      if (row.integer("read_at") ?? 0) == 0 { values["read_at"] = .integer(Writer.now()) }
      let names = read.failing.map(\.name)
      if row.bool("watching") {
        if !row.bool("told") {
          values["told"] = .integer(1)
          values["told_head"] = .text(read.head)
          values["told_failing"] = .text(Self.json(names))
          values["told_conflict"] = .integer(conflict ? 1 : 0)
          values["told_passed"] = .integer(read.checks == .passing ? 1 : 0)
          values["told_remarks"] = .integer(read.remarks.map { Self.millis($0.at) }.max() ?? 0)
        } else {
          if row.text("told_head") != read.head {
            values["told_head"] = .text(read.head)
            values["told_failing"] = .text("[]")
          } else {
            let told = Self.strings(row.text("told_failing"))
            values["told_failing"] = .text(Self.json(told.filter(names.contains)))
          }
          if read.conflict == false { values["told_conflict"] = .integer(0) }
          // Checks running again on the head, or a new head, pass anew.
          if read.checks != .passing || row.text("told_head") != read.head { values["told_passed"] = .integer(0) }
        }
      }
      let changed = values.filter { row[$0.key] != $0.value }
      // Only a change is written, and so synced.
      if !changed.isEmpty { try writer.put("pull_requests", id: id, changed) }
      return try Self.pullRequest(try writer.row("pull_requests", id) ?? row)
    }
  }

  /// A turn of the chat that its pull requests' news started has ended, or
  /// news that starts none was saved: with `settles`, the chat settles,
  /// unless it is pinned in the Inbox, and its other watches end; without
  /// (the turn failed or was stopped, or a goal goes on), it stays where it
  /// is. Either way that news settles nothing later. Whether it settled.
  @discardableResult
  public func settleAfterPullRequests(_ sessionID: String, settles: Bool) async throws -> Bool {
    try await write { writer in
      let due = try writer.db.query("""
        SELECT id FROM pull_requests WHERE session_id = ? AND deleted = 0 AND settles = 1 AND machine_id = ?
        """, [.text(sessionID), .text(writer.machineID)]).compactMap { $0.text("id") }
      guard !due.isEmpty else { return false }
      for id in due { try writer.put("pull_requests", id: id, ["settles": .integer(0)]) }
      guard settles, let session = try writer.row("sessions", sessionID), !session.bool("deleted"),
            !session.bool("inbox_pinned") else {
        return false
      }
      try Self.endWatches(of: sessionID, writer)
      let newest = try writer.db.query(
        "SELECT MAX(created_at) AS newest FROM session_items WHERE session_id = ? AND deleted = 0 AND \(Self.shownItem)",
        [.text(sessionID)]).first?.integer("newest") ?? 0
      try writer.put("sessions", id: sessionID, ["settled_at": .integer(max(newest, session.integer("created_at") ?? 0, 1))])
      return true
    }
  }

  // MARK: In the writes of items and sessions

  /// What saving a session's item also does, in the same write: a finished
  /// `gh pr create` links the pull request it opened, a `gh pr merge` or
  /// `gh pr close` marks the watched pull requests it ended as the agent's
  /// own doing, and a notice of watched pull requests records what it told.
  static func pullRequestEffects(of content: ItemContent, in sessionID: String, _ writer: Writer) throws {
    switch content {
    case .toolCall(let call):
      if let created = GitHubCommands.createdPullRequest(call) {
        link(sessionID: sessionID, kind: .pullRequest, repository: created.repository, number: created.number,
             url: created.url, writer)
      }
      if let targets = GitHubCommands.endedPullRequests(call) {
        for row in try writer.db.query("SELECT * FROM pull_requests WHERE session_id = ? AND deleted = 0 AND watching = 1",
                                       [.text(sessionID)]) {
          guard let row = try? pullRequest(row), row.kind == .pullRequest,
                targets.isEmpty || targets.contains(String(row.number)) || targets.contains(row.url) else { continue }
          try writer.put("pull_requests", id: row.id, ["closed_by_agent": .integer(1)])
        }
      }
    case .notice(let notice):
      for mark in notice.pullRequests ?? [] {
        guard let row = try writer.row("pull_requests", mark.id), !row.bool("deleted"),
              row.text("session_id") == sessionID else { continue }
        var values: [String: SQLValue] = [:]
        if let head = mark.head { values["told_head"] = .text(head) }
        if let failing = mark.failing { values["told_failing"] = .text(json(failing)) }
        if let conflict = mark.conflict { values["told_conflict"] = .integer(conflict ? 1 : 0) }
        if let passed = mark.passed { values["told_passed"] = .integer(passed ? 1 : 0) }
        if let through = mark.remarksThrough { values["told_remarks"] = .integer(millis(through)) }
        if let quiet = mark.quietWakes { values["quiet_wakes"] = .integer(Int64(quiet)) }
        if mark.ends == true { values["watching"] = .integer(0) }
        if mark.settles == true { values["settles"] = .integer(1) }
        if !values.isEmpty { try writer.put("pull_requests", id: mark.id, values) }
      }
    default:
      break
    }
  }

  /// Settling a chat ends its watches: the person is done with it. Only
  /// its owner writes them; another machine's settle reaches it by sync
  /// (`endWatchesOfSettledChats`).
  static func endWatches(of sessionID: String, _ writer: Writer) throws {
    for id in try writer.db.query("""
      SELECT id FROM pull_requests WHERE session_id = ? AND deleted = 0 AND watching = 1 AND machine_id = ?
      """, [.text(sessionID), .text(writer.machineID)]).compactMap({ $0.text("id") }) {
      try writer.put("pull_requests", id: id, ["watching": .integer(0)])
    }
  }

  /// A chat that moved to another machine takes its links there: that
  /// machine reads them from now on.
  static func movePullRequests(of sessionID: String, from machineID: String, to owner: String, _ writer: Writer) throws {
    for id in try writer.db.query("SELECT id FROM pull_requests WHERE session_id = ? AND deleted = 0 AND machine_id = ?",
                                  [.text(sessionID), .text(machineID)]).compactMap({ $0.text("id") }) {
      try writer.put("pull_requests", id: id, ["machine_id": .text(owner)])
    }
  }

  /// The links of these sessions, as lists show them, by session.
  static func pullRequestLinks(of sessionIDs: [String], _ db: Connection) throws -> [String: [PullRequestLink]] {
    guard !sessionIDs.isEmpty else { return [:] }
    let list = String(decoding: try JSONEncoder().encode(sessionIDs), as: UTF8.self)
    var links: [String: [PullRequestLink]] = [:]
    for row in try db.query("""
      SELECT * FROM pull_requests WHERE deleted = 0 AND session_id IN (SELECT value FROM json_each(?))
      ORDER BY linked_at, id
      """, [.text(list)]) {
      let link = try pullRequest(row)
      links[link.sessionID, default: []].append(link.link)
    }
    return links
  }

  static func pullRequest(_ row: Row) throws -> PullRequestRow {
    let read: PullRequestRead? = (row.integer("read_at") ?? 0) > 0 ? PullRequestRead(
        title: row.text("title") ?? "", state: PullRequestLink.State(rawValue: row.text("state") ?? "") ?? .open,
        head: row.text("head") ?? "", base: row.text("base") ?? "",
        checks: PullRequestLink.Checks(rawValue: row.text("checks") ?? ""),
        failing: decoded(row.text("failing"), as: [PullRequestRead.Check].self) ?? [], conflict: row.bool("conflict"),
        remarks: decoded(row.text("remarks"), as: [PullRequestRead.Remark].self) ?? [],
        mergedBy: row.text("merged_by").flatMap { $0.isEmpty ? nil : $0 },
        mergeCommit: row.text("merge_commit").flatMap { $0.isEmpty ? nil : $0 }) : nil
    let through = row.integer("told_remarks") ?? 0
    return PullRequestRow(
      id: row.text("id") ?? "", sessionID: row.text("session_id") ?? "", machineID: row.text("machine_id") ?? "",
      kind: PullRequestLink.Kind(rawValue: row.text("kind") ?? "") ?? .pullRequest, url: row.text("url") ?? "",
      repository: row.text("repository") ?? "", number: Int(row.integer("number") ?? 0), watching: row.bool("watching"),
      linkedAt: row.date("linked_at"), read: read,
      told: PullRequestRow.Told(baseline: row.bool("told"), head: row.text("told_head") ?? "",
                                failing: strings(row.text("told_failing")), conflict: row.bool("told_conflict"),
                                passed: row.bool("told_passed"), remarksThrough: through > 0 ? Date(timeIntervalSince1970: Double(through) / 1000) : nil,
                                quietWakes: Int(row.integer("quiet_wakes") ?? 0)),
      closedByAgent: row.bool("closed_by_agent"), settles: row.bool("settles"))
  }

  private static func decoded<T: Decodable>(_ text: String?, as type: T.Type) -> T? {
    text.flatMap { try? Wire.decoder.decode(type, from: Data($0.utf8)) }
  }

  private static func strings(_ text: String?) -> [String] { decoded(text, as: [String].self) ?? [] }

  private static func json(_ strings: [String]) -> String {
    (try? String(decoding: Wire.encoder.encode(strings), as: UTF8.self)) ?? "[]"
  }
}

// MARK: Commands an agent ran

/// Reads what an agent's shell commands did on GitHub from its finished
/// tool calls, whatever runtime ran them: the command a call ran is in its
/// input (`command`, a string or an argument list, or `cmd`), else, for a
/// command call, its title. A command counts only where a shell would run
/// it: at the start of the line or after `&&`, `;`, `|`, `(` or `$(`, after
/// variable assignments and `env`, `timeout N` and the like. So `echo gh pr
/// create`, `grep "gh pr merge"` and a quoted mention are not one.
public enum GitHubCommands {
  private static let lead = #"(?:^|[;&|(\n]|\$\()\s*(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*(?:(?:sudo|env|command|exec|time|nohup|timeout\s+\S+)\s+)*(?:\S*/)?"#
  private static let created = regex(lead + #"gh\s+pr\s+create\b"#)
  private static let ended = regex(lead + #"gh\s+pr\s+(?:merge|close)\b([^;&|\n`)]*)"#)
  private static let touching = regex(lead + #"(?:git\s+push\b|gh\s+(?:pr|run)\s+[a-z])"#)
  private static let pullURL = regex(#"https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([0-9]+)"#)
  private static let runURL = regex(#"https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/actions/runs/([0-9]+)"#)
  /// `gh pr merge` and `gh pr close` options that take a value.
  private static let valued: Set<String> = [
    "-t", "--subject", "-b", "--body", "-F", "--body-file", "-c", "--comment", "-R", "--repo", "-A", "--author-email",
    "--match-head-commit",
  ]

  /// The pull request a `gh pr create` opened, from the address it printed.
  public static func createdPullRequest(_ call: ToolCall) -> (repository: String, number: Int, url: String)? {
    guard commands(call).contains(where: { matches(created, $0) }), let output = call.output else { return nil }
    guard let match = pullURL.matches(in: output, range: NSRange(output.startIndex..., in: output)).last,
          let whole = Range(match.range, in: output), let repository = Range(match.range(at: 1), in: output),
          let number = Range(match.range(at: 2), in: output).flatMap({ Int(output[$0]) }) else { return nil }
    return (String(output[repository]), number, String(output[whole]))
  }

  /// The pull requests a successful `gh pr merge` or `gh pr close` names:
  /// numbers and addresses, or none for a branch's (any of the chat's). Nil
  /// when the call ran neither, only asked for help, or turned on
  /// auto-merge, which merges later, when the chat is told.
  public static func endedPullRequests(_ call: ToolCall) -> [String]? {
    guard !call.failed else { return nil }
    var found: [String]?
    for command in commands(call) {
      for match in ended.matches(in: command, range: NSRange(command.startIndex..., in: command)) {
        var targets = found ?? []
        let arguments = Range(match.range(at: 1), in: command).map { command[$0] } ?? ""
        var words = Self.words(arguments)[...]
        if words.contains(where: { ["--help", "-h", "--auto", "--disable-auto"].contains($0) }) { continue }
        while let word = words.popFirst() {
          if word.hasPrefix("-") {
            if valued.contains(word) { _ = words.popFirst() }
            continue
          }
          // A number or an address names one; a branch is taken as the chat's own.
          let target = word.hasPrefix("#") ? String(word.dropFirst()) : word
          if let (repository, number) = pullRequest(at: target) {
            targets.append("https://github.com/\(repository)/pull/\(number)")
          }
          else if Int(target) != nil { targets.append(target) }
          break
        }
        found = targets
      }
    }
    return found
  }

  /// Splits arguments as a shell does, keeping quoted words whole.
  private static func words(_ arguments: Substring) -> [String] {
    var words: [String] = [], word = "", quote: Character?, inWord = false
    for character in arguments {
      if let open = quote {
        if character == open { quote = nil } else { word.append(character) }
      } else if character == "\"" || character == "'" {
        quote = character
        inWord = true
      } else if character.isWhitespace {
        if inWord { words.append(word) }
        word = ""
        inWord = false
      } else {
        word.append(character)
        inWord = true
      }
    }
    if inWord { words.append(word) }
    return words
  }

  /// The call pushed, or ran `gh pr` or `gh run`: what it watches may have changed.
  public static func touchesGitHub(_ call: ToolCall) -> Bool {
    commands(call).contains { matches(touching, $0) }
  }

  /// `owner/name` and the number of a pull request's address.
  public static func pullRequest(at url: String) -> (repository: String, number: Int)? {
    whole(pullURL, url)
  }

  /// `owner/name` and the id of a GitHub Actions run's address.
  public static func run(at url: String) -> (repository: String, number: Int)? {
    whole(runURL, url)
  }

  private static func whole(_ expression: NSRegularExpression, _ url: String) -> (repository: String, number: Int)? {
    let text = url.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), match.range.location == 0,
          let repository = Range(match.range(at: 1), in: text),
          let number = Range(match.range(at: 2), in: text).flatMap({ Int(text[$0]) }) else { return nil }
    return (String(text[repository]), number)
  }

  /// The command lines a call ran.
  static func commands(_ call: ToolCall) -> [String] {
    guard call.kind != .code, call.kind != .thinking else { return [] }
    if let value = try? Wire.decoder.decode(JSONValue.self, from: Data(call.input.utf8)), case .object = value {
      var found: [String] = []
      for key in ["command", "cmd"] {
        switch value[key] {
        case .string(let line)?: found.append(line)
        // Each word too: `["bash", "-lc", "gh pr create …"]` runs its last.
        case .array(let words)?:
          let strings = words.compactMap(\.string)
          found += [strings.joined(separator: " ")] + strings
        default: break
        }
      }
      if !found.isEmpty { return found }
    }
    guard call.kind == .execute else { return [] }
    return [call.title, call.input].compactMap { $0 }.filter { !$0.isEmpty }
  }

  private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
    expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
  }

  private static func regex(_ pattern: String) -> NSRegularExpression {
    // The patterns are fixed: one that does not compile is a mistake here.
    try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
  }
}
