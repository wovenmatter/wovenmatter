import Foundation
import Testing
import WovenProtocol
@testable import WovenServerKit

/// A folder for the marks and one for a stand-in updater to work in.
private struct Place {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-updates-\(UUID().uuidString)")
  var updates: CLIUpdates { CLIUpdates(folder: root.appendingPathComponent("shared/updates")) }

  init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }

  func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }
  func size(_ name: String) -> Int { (try? Data(contentsOf: root.appendingPathComponent(name)).count) ?? 0 }
  var marks: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: updates.folder.path)) ?? []).filter { $0.contains(".updating.") } }

  func wait(_ what: String, _ done: () throws -> Bool) async throws {
    for _ in 0..<400 {
      if try done() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("\(what) took too long")
  }

  /// What Pi Durable's side says: "free" or "held".
  func node(_ node: String) async throws -> String {
    let module = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("../../../default-agent/src/claude-use.mjs").standardizedFileURL.absoluteString
    let script = "const { useClaudeNow } = await import(process.argv[1]); const end = useClaudeNow(process.argv[2]); console.log(end ? 'free' : 'held'); end?.();"
    return await ChildProcess.run(node, ["--input-type=module", "-e", script, module, updates.folder.path]).output
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// The server is killed while its updater works, and the updater's own process
/// has ended too: what that started still changes the CLI. Nothing else starts or updates it until that is done.
@Test(.timeLimit(.minutes(1)))
func aKilledServersUpdateHoldsTheCLIUntilItIsDone() async throws {
  let place = try Place()
  defer { try? FileManager.default.removeItem(at: place.root) }
  await #expect(processExitsWith: .signal(SIGKILL)) { [root = place.root.path as String] in
    let hold = try CLIUpdates(folder: URL(fileURLWithPath: root + "/shared/updates")).begin("claude", name: "Claude Code")
    Task {
      await hold.run("/bin/sh", ["-c", """
        cd "$1"
        ( trap 'rm -f working' EXIT; : > working; while [ ! -e go ]; do echo changing; sleep 0.05; done; echo new > cli; sleep 0.3; : > finished ) &
        while [ ! -e working ]; do sleep 0.05; done
        """, "updater", root], environment: [:], timeout: .seconds(60))
    }
    while !FileManager.default.fileExists(atPath: root + "/working") { try await Task.sleep(for: .milliseconds(20)) }
    // Its own process has ended by now, or is about to.
    try await Task.sleep(for: .milliseconds(200))
    kill(getpid(), SIGKILL)
    try await Task.sleep(for: .seconds(30))
  }
  let other = place.updates
  for _ in 0..<3 {
    #expect(other.isUpdating("claude") && other.useNow("claude") == nil && !other.isUpdating("codex"))
    let refused = #expect(throws: ProtocolError.self) { try other.begin("claude", name: "Claude Code") }
    #expect(refused?.code == .busy)
    if let node = Resources.node { #expect(try await place.node(node) == "held") }
    try await Task.sleep(for: .milliseconds(100))
  }
  #expect(place.has("working") && !place.has("cli"))
  // Only the group's own mark is left: the server's counts for nothing.
  #expect(place.marks.count == 1 && place.marks.first?.hasPrefix("claude.updating.-") == true, "\(place.marks)")

  try Data().write(to: place.root.appendingPathComponent("go"))
  let use = try await other.use("claude")
  #expect(place.has("finished") && place.has("cli"))
  use.end()
  if let node = Resources.node { #expect(try await place.node(node) == "free") }
  try other.begin("claude", name: "Claude Code").end()
  #expect(place.marks.isEmpty)
}

/// An updater is done when all it started is, and one that takes too long is
/// gone, with all it started, before anyone is told so.
@Test(.timeLimit(.minutes(1)))
func anUpdaterEndsWithAllItStarted() async throws {
  let place = try Place()
  defer { try? FileManager.default.removeItem(at: place.root) }
  let hold = try place.updates.begin("claude", name: "Claude Code")
  func run(_ script: String, _ timeout: Duration) async -> (status: Int32, output: String) {
    await hold.run("/bin/sh", ["-c", "cd \"$1\"\n" + script, "updater", place.root.path], environment: ["WOVEN_TEST_WORD": "said"], timeout: timeout)
  }
  let late = await run("(sleep 0.4; : > late; echo last) & echo $WOVEN_TEST_WORD; exit 7", .seconds(20))
  #expect(late.status == 7 && late.output == "said\nlast\n" && place.has("late"), "\(late)")
  #expect(await run("kill -TERM $$", .seconds(20)).status == 128 + SIGTERM)

  let stuck = await run("trap '' TERM; (trap '' TERM; while :; do echo x >> beats; sleep 0.05; done) & wait", .milliseconds(600))
  #expect(stuck.status == -1)
  let beats = place.size("beats")
  try await Task.sleep(for: .milliseconds(400))
  #expect(beats > 0 && place.size("beats") == beats)
  // The command's own process has ended, and what it left is too late.
  let left = await run("(while :; do echo x >> left; sleep 0.05; done) & exit 0", .milliseconds(600))
  let after = place.size("left")
  try await Task.sleep(for: .milliseconds(300))
  #expect(left.status == -1 && after > 0 && place.size("left") == after)

  // The server holds it until it says so, and a request given up on stops nothing half way.
  #expect(place.marks.count == 1 && place.updates.isUpdating("claude"))
  let given = Task { await run("sleep 0.4; : > whole", .seconds(20)) }
  try await Task.sleep(for: .milliseconds(100))
  given.cancel()
  #expect(await given.value.status == 0 && place.has("whole"))
  hold.end()
  #expect(place.marks.isEmpty && !place.updates.isUpdating("claude"))
}

/// A command that has to be stopped has ended when it is said to have.
@Test(.timeLimit(.minutes(1)))
func aCommandThatTakesTooLongHasEndedWhenItReturns() async throws {
  let place = try Place()
  defer { try? FileManager.default.removeItem(at: place.root) }
  let result = await ChildProcess.run("/bin/sh", ["-c", "trap '' TERM; cd \"$1\"; while :; do echo x >> beats; sleep 0.05; done", "probe", place.root.path],
                                      timeout: .milliseconds(400))
  let beats = place.size("beats")
  try await Task.sleep(for: .milliseconds(300))
  #expect(result.status == -1 && beats > 0 && place.size("beats") == beats)
}
