import CWovenLaunch
import Foundation
import Synchronization
import Testing
import WovenProtocol
@testable import WovenServerKit

/// A folder for the marks and one for a stand-in updater to work in.
private struct Place {
  let root: URL
  var updates: CLIUpdates { CLIUpdates(folder: root.appendingPathComponent("shared/updates")) }

  init(_ root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("woven-updates-\(UUID().uuidString)")) throws {
    self.root = root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  /// Ends what the stand-in updaters, which write their group's id to `groups`, may have left running, however the test ended.
  func clean() {
    let groups = (try? String(contentsOf: root.appendingPathComponent("groups"), encoding: .utf8)) ?? ""
    for group in groups.split(separator: "\n").compactMap({ Int32($0) }) where group > 1 { kill(-group, SIGKILL) }
    try? FileManager.default.removeItem(at: root)
  }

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

/// What an update that asks for the CLI now is told, or nil when it may begin. Either way it holds nothing after.
private func refusal(_ updates: CLIUpdates) -> ProtocolError.Code? {
  do { try updates.begin("claude", name: "Claude Code").end() } catch { return (error as? ProtocolError)?.code }
  return nil
}

/// A process that has ended and been asked how.
private func ended() throws -> Int32 {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
  try process.run()
  process.waitUntilExit()
  return process.processIdentifier
}

/// A process list as Linux shows it, with the state and group of each process in it.
private func processes(in folder: URL, _ listed: [(id: Int32, state: String, group: Int32, threads: Int)]) throws -> String {
  try? FileManager.default.removeItem(at: folder)
  for (id, state, group, threads) in [(1, "S", 1, 1)] + listed {
    for thread in 0..<threads {
      try FileManager.default.createDirectory(at: folder.appendingPathComponent("\(id)/task/\(Int(id) + thread)"), withIntermediateDirectories: true)
    }
    try "\(id) (a) S 1 (b) \(state) 1 \(group) 0 0".write(to: folder.appendingPathComponent("\(id)/stat"), atomically: true, encoding: .utf8)
  }
  return folder.path
}

/// What has ended and only waits for its parent to ask holds nothing. Anything else does, and so does what can't be told.
@Test(.timeLimit(.minutes(1)))
func onlyWhatHasEndedCountsAsEnded() async throws {
  let place = try Place()
  defer { place.clean() }
  // A group that is there, of which the list below says what it likes.
  let child = try ChildProcess(executable: "/bin/sleep", arguments: ["60"], directory: "/", environment: [:])
  for _ in 0..<200 where getpgid(child.pid) != child.pid { try await Task.sleep(for: .milliseconds(10)) }
  let id = child.pid, folder = place.root.appendingPathComponent("proc"), other = id + 1, another = id + 2
  #expect(ProcessLife.runs(id) && ProcessLife.runs(-id))
  let lists: [(listed: [(Int32, String, Int32, Int)], process: Bool, group: Bool)] = [
    ([(id, "Z", id, 1)], false, false),
    ([(id, "Z", id, 1), (other, "Z", id, 1), (another, "S", 7, 1)], false, false),
    ([(id, "Z", id, 1), (other, "S", id, 1)], false, true),
    ([(id, "Z", id, 1), (other, "D", id, 1)], false, true),
    // Its first thread has ended and others go on, as in this server on Linux.
    ([(id, "Z", id, 3)], true, true),
    ([(id, "S", id, 1)], true, true),
    // It answers a signal and is not in the list.
    ([(another, "Z", 7, 1)], true, true),
  ]
  for (number, list) in lists.enumerated() {
    let path = try processes(in: folder, list.listed)
    #expect(ProcessLife.runs(id, in: path) == list.process && ProcessLife.runs(-id, in: path) == list.group, "\(number)")
  }
  // Where others' processes are hidden, and without any list.
  let path = try processes(in: folder, [(id, "Z", id, 1)])
  try FileManager.default.removeItem(atPath: path + "/1")
  #expect(ProcessLife.runs(-id, in: path) && ProcessLife.runs(-id, in: path + "/missing"))
  // One that is gone is not looked for.
  let gone = try ended()
  #expect(!ProcessLife.runs(gone, in: path) && !ProcessLife.runs(-gone, in: path))
  // `stop` can return with its last signal only just sent.
  await child.stop()
  try await place.wait("The end of the group") { !ProcessLife.runs(-id) }
}

/// Names no process could have left are told from none, and crash nothing.
@Test func aMarkOrUseNobodyCanBeToldFromHolds() throws {
  let place = try Place()
  defer { place.clean() }
  let updates = place.updates
  try updates.begin("claude", name: "Claude Code").end()
  for holder in ["-2147483648", "2147483648", "-99999999999999999999", "0", "1", "-1", "", "x"] {
    for kind in ["updating", "use"] {
      let file = updates.folder.appendingPathComponent("claude.\(kind).\(holder).a")
      try Data().write(to: file)
      if kind == "updating" {
        #expect(updates.isUpdating("claude") && updates.useNow("claude") == nil, "\(holder)")
        #expect(refusal(updates) == .busy, "\(holder)")
      } else {
        #expect(updates.users("claude") == nil && !updates.isUpdating("claude"), "\(holder)")
      }
      try FileManager.default.removeItem(at: file)
    }
  }
  #expect(updates.users("claude") == [] && !updates.isUpdating("claude"))
}

/// The folder is read just before the updater leaves its group's mark, and the server dies before its own is looked at.
@Test(.timeLimit(.minutes(1)))
func aServerThatDiesAsItHandsOverNeverFreesTheCLI() async throws {
  let place = try Place()
  defer { place.clean() }
  let updater = try ChildProcess(executable: "/bin/sleep", arguments: ["60"], directory: "/", environment: [:])
  for _ in 0..<200 where getpgid(updater.pid) != updater.pid { try await Task.sleep(for: .milliseconds(10)) }
  var updates = place.updates
  try updates.begin("claude", name: "Claude Code").end()
  let marks = updates.folder, dead = "claude.updating.\(try ended()).a", group = "claude.updating.-\(updater.pid).a"
  updates.list = { folder in
    let names = try? FileManager.default.contentsOfDirectory(atPath: folder)
    // After the first look.
    try? Data().write(to: marks.appendingPathComponent(group))
    return names
  }
  func handOver() throws {
    try? FileManager.default.removeItem(at: marks.appendingPathComponent(group))
    try Data().write(to: marks.appendingPathComponent(dead))
  }
  try handOver()
  #expect(updates.isUpdating("claude"))
  try handOver()
  #expect(updates.useNow("claude") == nil)
  try handOver()
  #expect(refusal(updates) == .busy)
  // `stop` can return with its last signal only just sent.
  await updater.stop()
  try await place.wait("The end of the updater") { !place.updates.isUpdating("claude") }
}

/// The server is killed while its updater works, and the updater's own process
/// has ended too: what that started still changes the CLI. Nothing else starts or updates it until that is done.
@Test(.timeLimit(.minutes(1)))
func aKilledServersUpdateHoldsTheCLIUntilItIsDone() async throws {
  let place = try Place()
  defer { place.clean() }
  await #expect(processExitsWith: .signal(SIGKILL)) { [root = place.root.path as String] in
    let hold = try CLIUpdates(folder: URL(fileURLWithPath: root + "/shared/updates")).begin("claude", name: "Claude Code")
    Task {
      await hold.run("/bin/sh", ["-c", """
        cd "$1"; echo $$ >> groups
        ( i=0; while [ ! -e go ]; do i=$((i + 1)); [ $i -lt 1200 ] || exit 1; echo changing; sleep 0.05; done; echo new > cli; sleep 0.3; : > finished ) &
        : > working
        """, "updater", root], environment: [:], timeout: .seconds(60))
    }
    // Its own process has ended, and the server has asked how.
    var leader: Int32?
    for _ in 0..<1000 where leader.map({ kill($0, 0) == 0 }) ?? true {
      try await Task.sleep(for: .milliseconds(20))
      guard FileManager.default.fileExists(atPath: root + "/working") else { continue }
      leader = Int32(try String(contentsOfFile: root + "/groups", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    let id = try #require(leader)
    try #require(kill(id, 0) != 0 && kill(-id, 0) == 0)
    kill(getpid(), SIGKILL)
    // The signal can come a moment after this call.
    try await Task.sleep(for: .seconds(30))
  }
  let other = place.updates
  for _ in 0..<3 {
    #expect(other.isUpdating("claude") && other.useNow("claude") == nil && !other.isUpdating("codex"))
    #expect(refusal(other) == .busy)
    if let node = Resources.node { #expect(try await place.node(node) == "held") }
    try await Task.sleep(for: .milliseconds(100))
  }
  #expect(place.has("working") && !place.has("cli"))
  // Only the group's own mark is left: the server's counts for nothing.
  #expect(place.marks.count == 1 && place.marks.first?.hasPrefix("claude.updating.-") == true, "\(place.marks)")

  try Data().write(to: place.root.appendingPathComponent("go"))
  // Also where nothing asks how the orphans ended, as in a container.
  var use: CLIUpdates.Use?
  try await place.wait("The update") {
    use = other.useNow("claude")
    return use != nil
  }
  #expect(place.has("finished") && place.has("cli"))
  try #require(use).end()
  if let node = Resources.node { #expect(try await place.node(node) == "free") }
  try other.begin("claude", name: "Claude Code").end()
  #expect(place.marks.isEmpty)
}

/// The write end of a pipe that any program started now would be given too, and whether everyone has let go of it.
private final class OpenPipe: Sendable {
  private let reading: Int32
  let writing: Int32

  init() throws {
    var ends: [Int32] = [-1, -1]
    try #require(pipe(&ends) == 0)
    (reading, writing) = (ends[0], ends[1])
    _ = (fcntl(reading, F_SETFD, FD_CLOEXEC), fcntl(reading, F_SETFL, O_NONBLOCK))
  }

  deinit { close(reading) }

  var isLetGo: Bool {
    var byte: UInt8 = 0
    return read(reading, &byte, 1) == 0
  }
}

#if os(Linux)
/// What is done in this process at the very moment it makes another, when all that was prepared for it has been.
private enum AtFork {
  static let action = Mutex<(@Sendable () -> Void)?>(nil)
  static let isSet = pthread_atfork({ AtFork.action.withLock { action in defer { action = nil }; return action }?() }, nil, nil) == 0
}
#endif

/// One that goes on without its server would keep the server's connections open and its addresses taken.
@Test(.timeLimit(.minutes(1)))
func anUpdaterIsGivenNothingElseTheServerHasOpen() async throws {
  let place = try Place()
  defer { place.clean() }
  // In a process of its own, where nothing but the updater is started: another test's would use up `AtFork`.
  await #expect(processExitsWith: .success) { [root = place.root.path as String] in
    try await startWithOpenPipes(Place(URL(fileURLWithPath: root)))
  }
}

private func startWithOpenPipes(_ place: Place) async throws {
  let hold = try place.updates.begin("claude", name: "Claude Code"), root = place.root.path
  let early = try OpenPipe()
  #if os(Linux)
  // Another thread opens one when the updater is as good as started.
  let late = Mutex<OpenPipe?>(nil)
  try #require(AtFork.isSet)
  AtFork.action.withLock { $0 = { late.withLock { $0 = try? OpenPipe() } } }
  #endif
  let run = Task {
    await hold.run("/bin/sh", ["-c", #"cd "$1"; echo $$ >> groups; echo said; ls /proc/self/fd > open 2>/dev/null; : > working; i=0; while [ ! -e go ] && [ $i -lt 1200 ]; do i=$((i + 1)); sleep 0.05; done"#,
                               "updater", root], environment: [:], timeout: .seconds(60))
  }
  try await place.wait("The updater") { place.has("working") }
  // The end of each shows once nobody has it.
  close(early.writing)
  try await place.wait("The end of the pipe") { early.isLetGo }
  #if os(Linux)
  let last = try #require(late.withLock { $0 })
  close(last.writing)
  try await place.wait("The end of the later pipe") { last.isLetGo }
  // The fourth is the folder that `ls` reads.
  #expect(try String(contentsOfFile: root + "/open", encoding: .utf8).split(separator: "\n") == ["0", "1", "2", "3"])
  #endif
  #expect(place.updates.isUpdating("claude") && !place.has("go"))
  try Data().write(to: place.root.appendingPathComponent("go"))
  let result = await run.value
  #expect(result.status == 0 && result.output == "said\n", "\(result)")
  hold.end()
}

/// When the system can't keep the server's files from it, or can't start it, an updater has not run at all, and the CLI is free again.
@Test(.timeLimit(.minutes(1)))
func anUpdaterThatCanNotBeStartedSafelyIsNotStarted() async throws {
  let place = try Place()
  defer { place.clean() }
  var hold = try place.updates.begin("claude", name: "Claude Code")
  let words = ["-c", "cd \"$1\"; : > ran", "updater", place.root.path]
  hold.closing = 1 << 31
  let refused = await hold.run("/bin/sh", words, environment: [:], timeout: .seconds(20))
  #expect(refused.status == -1 && refused.output.contains("/bin/sh was not started"), "\(refused)")
  #expect(!place.has("ran") && place.marks.count == 1 && place.marks.first?.contains(".-") == false, "\(place.marks)")
  hold.closing = 0
  #expect(await hold.run("/bin/sh", words, environment: [:], timeout: .seconds(20)).status == 0 && place.has("ran"))
  hold.end()
  #expect(refusal(place.updates) == nil)

  // A program that is not there, and an `output` among the first descriptors.
  var id: pid_t = 0, none: [UnsafeMutablePointer<CChar>?] = [nil]
  #expect(woven_launch(&id, place.root.path + "/missing", &none, &none, 1, 0) == ENOENT && id == 0)
}

/// An updater is done when all it started is, and one that takes too long is
/// gone, with all it started, before anyone is told so.
@Test(.timeLimit(.minutes(1)))
func anUpdaterEndsWithAllItStarted() async throws {
  let place = try Place()
  defer { place.clean() }
  let hold = try place.updates.begin("claude", name: "Claude Code")
  func run(_ script: String, _ timeout: Duration) async -> (status: Int32, output: String) {
    await hold.run("/bin/sh", ["-c", "cd \"$1\"; echo $$ >> groups\n" + script, "updater", place.root.path], environment: ["WOVEN_TEST_WORD": "said"], timeout: timeout)
  }
  let late = await run("(sleep 0.4; : > late; echo last) & echo $WOVEN_TEST_WORD; exit 7", .seconds(20))
  #expect(late.status == 7 && late.output == "said\nlast\n" && place.has("late"), "\(late)")
  #expect(await run("kill -TERM $$", .seconds(20)).status == 128 + SIGTERM)

  let stuck = await run("trap '' TERM; (trap '' TERM; i=0; while [ $i -lt 400 ]; do i=$((i + 1)); echo x >> beats; sleep 0.05; done) & wait", .seconds(2))
  #expect(stuck.status == -1)
  let beats = place.size("beats")
  try await Task.sleep(for: .milliseconds(400))
  #expect(beats > 0 && place.size("beats") == beats)
  // The command's own process has ended, and what it left is too late.
  let left = await run("(i=0; while [ $i -lt 400 ]; do i=$((i + 1)); echo x >> left; sleep 0.05; done) & exit 0", .seconds(2))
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

/// A command that has to be stopped has ended when it is said to have, and so has all it started when it runs a CLI.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aCommandThatTakesTooLongHasEndedWhenItReturns(leads: Bool) async throws {
  let place = try Place()
  defer { place.clean() }
  let beat = "trap '' TERM; i=0; while [ $i -lt 400 ]; do i=$((i + 1)); echo x >> beats; sleep 0.05; done"
  let script = "cd \"$1\"; " + (leads ? "echo $$ >> groups; (\(beat)) & wait" : beat)
  let result = await ChildProcess.run("/bin/sh", ["-c", script, "probe", place.root.path], leads: leads, timeout: .seconds(2))
  let beats = place.size("beats")
  try await Task.sleep(for: .milliseconds(300))
  #expect(result.status == -1 && beats > 0 && place.size("beats") == beats)
}

/// A page that stops waiting for a slow CLI's version stops the CLI. Its use lasts until that has ended, so no update can begin before.
@Test(.timeLimit(.minutes(1)))
func aProbeGivenUpOnKeepsItsUseUntilItHasEnded() async throws {
  let place = try Place()
  defer { place.clean() }
  let cli = place.root.appendingPathComponent("codex")
  try """
    #!/bin/sh
    cd '\(place.root.path)'; echo $$ >> groups
    trap '' TERM
    (trap '' TERM; i=0; while [ $i -lt 400 ]; do i=$((i + 1)); echo x >> beats; sleep 0.05; done) & wait
    """.write(to: cli, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
  var maintenance = CLIMaintenance()
  maintenance.updates = place.updates
  maintenance.find = { _ in cli.path }
  let harness = try #require(Harness.named(.codex)), probe = maintenance
  let ended = Task { await probe.newestRelease(harness) }
  try await place.wait("The probe") { place.size("beats") > 0 }
  #expect(place.updates.users("codex") == [getpid()])
  // As `ListRuntimes` gives up on one that is slow.
  ended.cancel()
  // It ignores the first signal. However long that takes, its use goes last.
  try await place.wait("The end of its use") { place.updates.users("codex") == [] }
  let beats = place.size("beats")
  // It was ended, and not at its own end.
  #expect(beats < 400 * "x\n".utf8.count)
  try await Task.sleep(for: .milliseconds(300))
  #expect(place.size("beats") == beats)
  #expect(await ended.value?.version == nil)
}
