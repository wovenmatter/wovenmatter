import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

// The pull request loop: a chat links the pull request its agent opens,
// watches it, and is woken once for each change worth its attention.

/// GitHub as a test sets it, by "repository#number".
final class FakeGitHub: GitHubReading {
  private let reads = Mutex<[String: PullRequestRead]>([:])

  func set(_ key: String, _ read: PullRequestRead) { reads.withLock { $0[key] = read } }

  func pullRequest(_ repository: String, _ number: Int) async throws -> PullRequestRead {
    guard let read = reads.withLock({ $0["\(repository)#\(number)"] }) else { throw RuntimeError.failed("Not found.") }
    return read
  }

  func run(_ repository: String, _ id: Int) async throws -> PullRequestRead { try await pullRequest(repository, id) }
}

private struct Machine {
  let server: WovenServer
  let client: Client
  let folder: URL

  static func start(_ github: FakeGitHub, _ runtime: StandInRuntime, folder: URL? = nil) async throws -> Machine {
    let folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("woven-prs-\(UUID().uuidString)")
    let socket = "/tmp/wvp-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: nil, appVersion: "test", machineName: "Studio",
                                      tailnet: StandInTailnet(), runtimes: [runtime], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    options.gitHubReader = github
    let server = try await WovenServer.start(options)
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: WovenProtocol.Machine(id: "ui", name: "UI"), appVersion: "test"))
    return Machine(server: server, client: client, folder: folder)
  }

  func chat() async throws -> String {
    try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Fix")).id
  }

  /// A turn in which the agent ran `command`, which printed `output`.
  func ran(_ sessionID: String, _ command: String, output: String = "") async throws {
    let turn = JSONValue.object(["command": .string(command), "output": .string(output)])
    _ = try await client.call(SendTurn(sessionID: sessionID, text: "shell " + String(decoding: try Wire.encoder.encode(turn), as: UTF8.self)))
  }

  func call(_ name: String, as sessionID: String, url: String) async throws -> ToolResult {
    let tools = try #require(await server.channels.toolsForTests)
    return try await tools.call(name, arguments: .object(["url": .string(url)]),
                                caller: ToolCaller(machineID: server.machineID, sessionID: sessionID))
  }

  func readSoon(_ sessionID: String) async throws {
    let host = try #require(await server.channels.toolsForTests?.host as? MachineToolsHost)
    await host.pullRequests?.readSoon(sessionID)
  }

  func rows(_ sessionID: String) async throws -> [PullRequestRow] { try await server.library.pullRequestRows(sessionID: sessionID) }

  func updates(_ sessionID: String) async throws -> [Notice] {
    try await server.library.items(sessionID: sessionID).compactMap { item in
      if case .notice(let notice) = item.content, notice.kind == .pullRequestUpdate { notice } else { nil }
    }
  }

  func isRunning(_ sessionID: String) -> Bool {
    server.sessions.board.current.contains { $0.sessionID == sessionID && $0.run == .running }
  }
}

private func open(head: String = "a1b2c3d", failing: [String] = [], conflict: Bool = false,
                  remarks: [PullRequestRead.Remark] = []) -> PullRequestRead {
  PullRequestRead(title: "Fix it", state: .open, head: head, base: "main", checks: failing.isEmpty ? .passing : .failing,
                  failing: failing.map { .init(name: $0, url: "https://github.com/acme/widgets/actions/runs/5/job/\($0.count)") },
                  conflict: conflict, remarks: remarks)
}

/// Waits until `check` holds, for up to ten seconds.
private func eventually(_ check: () async throws -> Bool) async throws -> Bool {
  for _ in 0..<400 {
    if try await check() { return true }
    try await Task.sleep(for: .milliseconds(25))
  }
  return false
}

/// Lets the server's passes run, for checks that nothing happens.
private func settle() async throws { try await Task.sleep(for: .milliseconds(600)) }

@Test func githubCommandsAreReadFromWhatTheAgentRan() {
  let url = "https://github.com/acme/widgets/pull/12"
  func shell(_ command: JSONValue, output: String = "", failed: Bool = false) -> ToolCall {
    let input = String(decoding: (try? Wire.encoder.encode(JSONValue.object(["command": command]))) ?? Data(), as: UTF8.self)
    return ToolCall(name: "Bash", input: input, output: output, failed: failed, kind: .execute)
  }
  // Claude's shell and Codex's argument list both link what they opened.
  let claude = GitHubCommands.createdPullRequest(shell(.string("git push -u origin fix && gh pr create --fill"), output: url + "\n"))
  #expect(claude?.repository == "acme/widgets" && claude?.number == 12)
  let codex = shell(.array([.string("bash"), .string("-lc"), .string("gh pr create --title Fix --body Done")]), output: url)
  #expect(GitHubCommands.createdPullRequest(codex)?.number == 12)
  // Other commands that print its address do not.
  #expect(GitHubCommands.createdPullRequest(shell(.string("gh pr list"), output: url)) == nil)
  #expect(GitHubCommands.createdPullRequest(shell(.string("echo gh pr create"), output: url)) == nil)
  #expect(GitHubCommands.createdPullRequest(shell(.string(#"grep -rn "gh pr create" docs/"#), output: url)) == nil)

  #expect(GitHubCommands.endedPullRequests(shell(.string("gh pr merge 8 --squash --delete-branch"))) == ["8"])
  #expect(GitHubCommands.endedPullRequests(shell(.string("gh pr close --comment 'Not needed' \(url)"))) == [url])
  #expect(GitHubCommands.endedPullRequests(shell(.string("gh pr merge --squash fix-it"))) == [])
  #expect(GitHubCommands.endedPullRequests(shell(.string("gh pr merge 8"), failed: true)) == nil)
  // Auto-merge merges later, and a mention ends nothing.
  #expect(GitHubCommands.endedPullRequests(shell(.string("gh pr merge 8 --auto --squash"))) == nil)
  #expect(GitHubCommands.endedPullRequests(shell(.string("rg 'gh pr merge' docs"))) == nil)
}

/// Only the agent's own account is left out: the pull request's author speaks too.
@Test func onlyTheAgentsOwnCommentsAreLeftOut() {
  let remark = { (author: String) in JSONValue.object(["author": .string(author), "at": .string("2026-12-12T10:00:00Z"), "text": .string("Hi")]) }
  let value = JSONValue.object(["title": .string("Fix"), "state": .string("OPEN"), "author": .string("trey"),
                                "remarks": .array([remark("Agent"), remark("trey"), remark("sam")])])
  #expect(GitHubCLI.pullRequest(value, viewer: "agent").remarks.map(\.author) == ["trey", "sam"])
}

/// Checks pass once all have been done for a while, and one cancelled and not run again passes nothing.
@Test func checksPassOnceAllHaveSettled() {
  let now = Date(timeIntervalSince1970: 1_800_000_000)
  func read(_ checks: [(String, String, Double)]) -> PullRequestLink.Checks? {
    let rollup = checks.map { name, conclusion, ago in
      JSONValue.object(["name": .string(name), "status": .string("COMPLETED"), "conclusion": .string(conclusion),
                        "done": .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(-ago)))])
    }
    return GitHubCLI.pullRequest(.object(["state": .string("OPEN"), "checks": .array(rollup)]), viewer: "agent", now: now).checks
  }
  #expect(read([("build", "SUCCESS", 300), ("test", "SUCCESS", 120)]) == .passing)
  #expect(read([("build", "SUCCESS", 300), ("test", "SUCCESS", 10)]) == .pending)
  #expect(read([("build", "SUCCESS", 300), ("test", "CANCELLED", 300)]) == .failing)
  #expect(read([("test", "CANCELLED", 300), ("test", "SUCCESS", 120)]) == .passing)
}

@Test func aWatchedPullRequestWakesItsChatOnceForEachChange() async throws {
  let github = FakeGitHub(), store = StandInRuntime.NativeStore()
  let url = "https://github.com/acme/widgets/pull/7"
  github.set("acme/widgets#7", open(failing: ["lint"]))
  var machine = try await Machine.start(github, StandInRuntime(store: store))
  let chat = try await machine.chat()

  // The pull request the agent opened is linked to its chat.
  try await machine.ran(chat, "gh pr create --fill", output: url + "\n")
  #expect(try await eventually { try await machine.rows(chat).first?.number == 7 })
  #expect(try await machine.rows(chat).first?.watching == false)

  // Watching it reads it first: what already fails is said now, and wakes nobody later.
  let watched = try await machine.call("watch_pull_request", as: chat, url: url)
  #expect(watched.structuredContent?["next"]?.string?.contains("already fail") == true)
  #expect(try await machine.rows(chat).first?.told.failing == ["lint"])

  // A newly failing check, a conflict and a comment, found in one read, wake it once.
  let remark = PullRequestRead.Remark(author: "sam", at: Date(), text: "Please rename it.")
  github.set("acme/widgets#7", open(failing: ["lint", "build"], conflict: true, remarks: [remark]))
  try await machine.readSoon(chat)
  #expect(try await eventually { try await machine.updates(chat).count == 1 })
  let woken = try #require(try await machine.updates(chat).first)
  #expect(woken.text.contains("build failed") && woken.text.contains("conflicts with main") && woken.text.contains("sam"))
  #expect(try await eventually { !machine.isRunning(chat) })
  // Watching it again goes on from what was told.
  _ = try await machine.call("watch_pull_request", as: chat, url: url)
  #expect(try await machine.rows(chat).first?.told.failing == ["lint", "build"])

  // Every check passing wakes it once.
  github.set("acme/widgets#7", open(remarks: [remark]))
  try await machine.readSoon(chat)
  #expect(try await eventually { try await machine.updates(chat).count == 2 })
  #expect(try #require(try await machine.updates(chat).last).text.contains("checks passed"))
  #expect(try await eventually { !machine.isRunning(chat) })
  try await machine.readSoon(chat)
  try await settle()
  #expect(try await machine.updates(chat).count == 2)

  // Nothing is said twice after a restart.
  let folder = machine.folder
  await machine.server.stop()
  machine = try await Machine.start(github, StandInRuntime(store: store), folder: folder)
  defer { machine.server.stopLater() }
  try await machine.readSoon(chat)
  try await settle()
  #expect(try await machine.updates(chat).count == 2)

  // A check that fails again after passing wakes it again.
  github.set("acme/widgets#7", open(failing: ["lint"], remarks: [remark]))
  try await machine.readSoon(chat)
  #expect(try await eventually { try await machine.updates(chat).count == 3 })
  #expect(try await machine.server.library.session(chat)?.pullRequests?.first?.watching == true)
}

@Test func aMergeEndsTheWatchAndWakesTheChatOnlyWhenSomeoneElseMerged() async throws {
  let github = FakeGitHub(), gate = StandInRuntime.Gate()
  let machine = try await Machine.start(github, StandInRuntime(gate: gate))
  defer { machine.server.stopLater() }
  let theirs = try await machine.chat(), ours = try await machine.chat()
  for (chat, number) in [(theirs, 8), (ours, 9)] {
    let url = "https://github.com/acme/widgets/pull/\(number)"
    github.set("acme/widgets#\(number)", open())
    try await machine.ran(chat, "gh pr create --fill", output: url)
    #expect(try await eventually { try await machine.rows(chat).count == 1 })
    _ = try await machine.call("watch_pull_request", as: chat, url: url)
  }

  // News for a chat at work waits for its turn to end.
  _ = try await machine.client.call(SendTurn(sessionID: theirs, text: "Tidy up."))
  #expect(try await eventually { machine.isRunning(theirs) })
  var merged = open()
  merged.state = .merged
  merged.mergedBy = "sam"
  merged.mergeCommit = "abc1234def"
  github.set("acme/widgets#8", merged)
  try await machine.readSoon(theirs)
  try await settle()
  #expect(try await machine.updates(theirs).isEmpty)

  // Then it is woken once to go back to main, and stays in the Inbox after that turn.
  await gate.open()
  #expect(try await eventually { try await machine.updates(theirs).count == 1 })
  #expect(try await machine.updates(theirs).first?.text == "#8 was merged into main by sam")
  #expect(try await eventually { !machine.isRunning(theirs) })
  try await settle()
  #expect(try await machine.server.library.session(theirs)?.settled == false)
  #expect(try await machine.rows(theirs).first?.watching == false)

  // A pull request the agent merged itself ends its watch in silence.
  github.set("acme/widgets#9", merged)
  try await machine.ran(ours, "gh pr merge 9 --squash")
  #expect(try await eventually { try await machine.rows(ours).first?.watching == false })
  #expect(try await machine.updates(ours).isEmpty)
  #expect(try await machine.server.library.session(ours)?.settled == false)
}

/// One closed by someone else says so with no turn. The chat stays in the
/// Inbox and goes on watching its others, until the person settles it.
@Test func aPullRequestClosedByAnotherLeavesSettlingToThePerson() async throws {
  let github = FakeGitHub()
  let machine = try await Machine.start(github, StandInRuntime())
  defer { machine.server.stopLater() }
  let chat = try await machine.chat()
  for number in [10, 11] {
    let url = "https://github.com/acme/widgets/pull/\(number)"
    github.set("acme/widgets#\(number)", open())
    try await machine.ran(chat, "gh pr create --fill", output: url)
    #expect(try await eventually { try await machine.rows(chat).contains { $0.number == number } })
    _ = try await machine.call("watch_pull_request", as: chat, url: url)
  }
  #expect(try await eventually { !machine.isRunning(chat) })

  // What an earlier release left to settle the chat by settles nothing either.
  let kept = try #require(try await machine.rows(chat).first { $0.number == 11 })
  try await machine.server.library.put("pull_requests", id: kept.id, ["settles": .integer(1)])

  var closed = open()
  closed.state = .closed
  github.set("acme/widgets#10", closed)
  try await machine.readSoon(chat)
  #expect(try await eventually { try await machine.rows(chat).first { $0.number == 10 }?.watching == false })
  try await settle()
  #expect(try await machine.updates(chat).isEmpty)
  #expect(try await machine.server.library.session(chat)?.settled == false)
  #expect(try await machine.rows(chat).first { $0.number == 11 }?.watching == true)

  // Nor does a turn that ends after it.
  try await machine.ran(chat, "true")
  #expect(try await eventually { !machine.isRunning(chat) })
  try await settle()
  #expect(try await machine.server.library.session(chat)?.settled == false)

  // The person settles it, which ends its other watch.
  #expect(try await machine.client.call(UpdateSession(sessionID: chat, read: true, settled: true)).settled)
  #expect(try await machine.rows(chat).allSatisfy { !$0.watching })
}
