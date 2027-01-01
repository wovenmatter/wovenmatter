import Foundation
import Synchronization
import WovenProtocol
import WovenServerCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Who runs each harness CLI on this machine now, and which are being
/// installed or replaced. A CLI is the person's, shared by every Woven Matter
/// server here (an installed app, a development instance), by their sessions,
/// and by Pi Durable and channels, which run Claude Code themselves. So this
/// is kept in files all of them see, in `folder`:
///
/// - `<command>.use.<process id>.<id>`, one for each use, from before the CLI
///   is looked up until the process that runs it has ended;
/// - `<command>.updating.<process id>.<id>`, while that server changes the CLI;
/// - `<command>.updating.-<group id>.<id>`, while the installer or updater it
///   started, or anything that started, runs. These lead a process group of
///   their own, and leave this themselves before they change anything, so the CLI
///   is held for as long as it may be changing, whatever becomes of the server.
///
/// Each counts for as long as its process or group lives. A start leaves its
/// use and then looks for marks; a change leaves its mark and then looks for
/// uses. So of a start and a change at the same moment at least one sees the
/// other: the start takes its use back and waits, or the change is refused.
/// Only a start ever waits for the other, holding nothing, so the two can't
/// wait for each other. `claude-use.mjs` in
/// `default-agent/src` and `use.ts` in `channels/src/claude` do the same.
struct CLIUpdates: Sendable {
  /// What Pi Durable and channels find `folder` by, and tests give their own.
  static let variable = "WOVEN_CLI_UPDATES"
  static let shared = CLIUpdates(folder: ProcessInfo.processInfo.environment[variable].flatMap {
    $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil
  } ?? SocketFolder.shared("cli-updates"))

  let folder: URL
  /// What is in `folder`. Tests change it in between.
  var list: @Sendable (String) -> [String]? = { try? FileManager.default.contentsOfDirectory(atPath: $0) }

  init(folder: URL) { self.folder = folder }

  /// One use of a CLI, which no update replaces until `end`, or until nothing holds this any more.
  final class Use: Sendable {
    /// Nil when it could not be left. Then no update can begin either: it needs the same folder.
    private let file: String?
    private let ended = Mutex(false)
    private let keeping: Task<Void, Never>?

    fileprivate init(file: String?) {
      self.file = file
      // Temporary folders are cleared of what has not changed for days, and a chat can stay open longer.
      keeping = file.map { file in
        Task {
          while (try? await Task.sleep(for: .seconds(12 * 3600))) != nil { utimes(file, nil) }
        }
      }
    }

    func end() {
      guard ended.withLock({ ended in defer { ended = true }; return !ended }) else { return }
      keeping?.cancel()
      if let file { unlink(file) }
    }

    deinit { end() }
  }

  private func file(_ command: String, _ kind: String) -> String { folder.appendingPathComponent("\(command).\(kind)").path }

  // MARK: Using

  /// A use of `command`, once it is not being changed. Ask for it before
  /// looking the CLI up, and end it when what was started has ended.
  func use(_ command: String) async throws -> Use {
    while true {
      if let use = useNow(command) { return use }
      try await Task.sleep(for: .milliseconds(250))
    }
  }

  /// The same, or nil while `command` is being changed.
  func useNow(_ command: String) -> Use? {
    let name = file(command, "use.\(getpid()).\(UUID().uuidString.lowercased())")
    var left: String?
    if (try? SocketFolder.prepare(folder)) != nil {
      let descriptor = open(name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
      if descriptor >= 0 {
        close(descriptor)
        left = name
      }
    }
    let use = Use(file: left)
    guard isUpdating(command) else { return use }
    use.end()
    return nil
  }

  /// The processes that use `command` now, or nil when they can't be told.
  /// What a process that is gone left behind is removed.
  func users(_ command: String) -> [Int32]? {
    guard let uses = left(command, "use"), uses.allSatisfy({ $0.holder != nil }) else { return nil }
    return uses.compactMap(\.holder)
  }

  /// What is left of a kind, by the process, or as a negative number the
  /// process group, it counts for; nil for one that can't be told. Nil in all when the folder can't be read.
  private func left(_ command: String, _ kind: String) -> [(name: String, holder: Int32?)]? {
    let prefix = "\(command).\(kind)."
    var gone: Set<String> = []
    while true {
      guard let names = list(folder.path) else { return nil }
      let before = gone.count
      let found: [(name: String, holder: Int32?)] = names.compactMap { name in
        guard name.hasPrefix(prefix), !gone.contains(name) else { return nil }
        guard let holder = Int32(name.dropFirst(prefix.count).prefix { $0 != "." }), holder.magnitude > 1, holder > .min else { return (name, nil) }
        let path = folder.appendingPathComponent(name).path
        if Self.lives(holder, since: path) { return (name, holder) }
        unlink(path)
        gone.insert(name)
        return nil
      }
      // A server hands over to its updater: the group's mark is there before the server's can count for
      // nothing, but may have come after this list was read. So with one gone, it is read again.
      if gone.count == before { return found }
    }
  }

  /// Whether the process or group that left `path` is still there.
  private static func lives(_ holder: Int32, since path: String) -> Bool {
    guard ProcessLife.runs(holder) else { return false }
    guard let left = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return false }
    // The id may be another's by now: of a process that started after this was left. A group's first
    // process can have ended; its id is then given to no other while the group lives.
    guard let started = RunningProgram.started(holder < 0 ? -holder : holder) else { return true }
    return started.timeIntervalSince(left) <= 5
  }

  // MARK: Changing

  /// Holds `command` for this server, and every new start of it, or says that
  /// it is being changed already. What runs it is asked of `users` after.
  func begin(_ command: String, name: String) throws -> Hold {
    try SocketFolder.prepare(folder)
    let id = UUID().uuidString.lowercased(), mark = "\(command).updating.\(getpid()).\(id)"
    let path = folder.appendingPathComponent(mark).path
    let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw RuntimeError.failed("\(folder.path) could not be written, so \(name) was left as it is.") }
    close(descriptor)
    // Two that begin at once can both find the other here. Then neither changes anything.
    guard let marks = left(command, "updating"), marks.allSatisfy({ $0.name == mark }) else {
      unlink(path)
      throw ProtocolError(.busy, "\(name) is already being installed or updated on this machine.")
    }
    return Hold(mark: path, groupMark: (folder.appendingPathComponent("\(command).updating.-").path, "." + id))
  }

  /// A mark nobody can be told from counts: starting a CLI that is being replaced is the worse mistake.
  func isUpdating(_ command: String) -> Bool {
    left(command, "updating").map { !$0.isEmpty } ?? FileManager.default.fileExists(atPath: folder.path)
  }

  /// One CLI held for changing, until `end`, and for as long after as what `run` started lives.
  struct Hold: Sendable {
    fileprivate let mark: String
    /// What goes before and after the group's id in the name of its mark.
    fileprivate let groupMark: (before: String, after: String)

    func end() { unlink(mark) }

    /// Leaves the group's mark, and goes on only if the server still runs
    /// then, as `ProcessLife` has it, whose own mark held until that moment.
    private static let start = #"""
      runs() {
        kill -0 "$1" 2>/dev/null || return 1
        [ -r "/proc/$1/stat" ] || return 0
        case "$(cat "/proc/$1/stat")" in *") "[ZXx]" "*) set -- "/proc/$1/task"/*; [ $# -gt 1 ] ;; esac
      }
      mark="${1}$$${2}"
      : > "$mark" || exit 126
      runs "$3" || { rm -f "$mark"; exit 126; }
      shift 3
      exec "$@"
      """#

    /// Runs what changes the CLI to its end, with all it started, and
    /// returns its exit status and output. At `timeout` all of it is stopped and the
    /// status is -1. What could not be stopped keeps the CLI held.
    func run(_ executable: String, _ arguments: [String], environment: [String: String],
             timeout: Duration) async -> (status: Int32, output: String) {
      // Not cut short with the request that asked for it.
      await Task.detached { await change(executable, arguments, environment, timeout) }.value
    }

    private func change(_ executable: String, _ arguments: [String], _ environment: [String: String],
                        _ timeout: Duration) async -> (status: Int32, output: String) {
      // A file takes the output, so it can go on writing without this server.
      let log = mark + ".log", output = open(log, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
      guard output >= 0 else { return (-1, "Its output could not be kept.") }
      unlink(log)
      defer { close(output) }
      let words = ["-c", Self.start, "woven-update", groupMark.before, groupMark.after, String(getpid()), executable] + arguments
      guard let group = ProcessGroup.start("/bin/sh", words, environment: ChildProcess.environment(environment), output: output) else {
        return (-1, "\(executable) could not be started.")
      }
      var ended = await group.end(within: timeout)
      let finished = ended
      if !ended {
        group.signal(SIGTERM)
        ended = await group.end(within: .seconds(2))
      }
      if !ended {
        group.signal(SIGKILL)
        ended = await group.end(within: .seconds(10))
      }
      if ended { unlink("\(groupMark.before)\(group.id)\(groupMark.after)") }
      var bytes = [UInt8](repeating: 0, count: 65536)
      let start = max(0, lseek(output, 0, SEEK_END) - off_t(bytes.count)), count = pread(output, &bytes, bytes.count, start)
      let text = String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
      return (finished ? group.status ?? -1 : -1, ended ? text : text + "\nIt could not be stopped. Nothing starts the CLI until it has ended.")
    }
  }
}

/// A command and all it starts, in a process group of its own.
private final class ProcessGroup {
  let id: pid_t
  /// The command's own exit status, once it has ended.
  private(set) var status: Int32?

  private init(id: pid_t) { self.id = id }

  static func start(_ executable: String, _ arguments: [String], environment: [String: String], output: Int32) -> ProcessGroup? {
    #if canImport(Darwin)
    var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
    let closing = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
    #else
    var actions = posix_spawn_file_actions_t(), attributes = posix_spawnattr_t()
    let closing: Int16 = 0
    #endif
    guard posix_spawn_file_actions_init(&actions) == 0, posix_spawnattr_init(&attributes) == 0 else { return nil }
    defer {
      posix_spawn_file_actions_destroy(&actions)
      posix_spawnattr_destroy(&attributes)
    }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, output, 1)
    posix_spawn_file_actions_adddup2(&actions, output, 2)
    #if !canImport(Darwin)
    // As `closing` has it on a Mac: one that goes on without this server keeps none of its sockets or files
    // open. One that is closed by now does no harm here.
    for name in (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? [] {
      if let open = Int32(name), open > 2 { posix_spawn_file_actions_addclose(&actions, open) }
    }
    #endif
    // What this server ignores or blocks, the command does not.
    var none = sigset_t(), usual = sigset_t()
    sigemptyset(&none)
    sigemptyset(&usual)
    for signal in [SIGTERM, SIGINT, SIGHUP, SIGPIPE, SIGCHLD] { sigaddset(&usual, signal) }
    posix_spawnattr_setsigmask(&attributes, &none)
    posix_spawnattr_setsigdefault(&attributes, &usual)
    posix_spawnattr_setpgroup(&attributes, 0)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_SETSIGMASK) | Int16(POSIX_SPAWN_SETSIGDEF) | closing)
    var words = ([executable] + arguments).map { strdup($0) } + [nil]
    var variables = environment.map { strdup("\($0)=\($1)") } + [nil]
    defer { for text in words + variables { free(text) } }
    var id: pid_t = 0
    return posix_spawn(&id, executable, &actions, &attributes, &words, &variables) == 0 ? ProcessGroup(id: id) : nil
  }

  func signal(_ signal: Int32) { kill(-id, signal) }

  /// Waits until the command and all it started have ended, or returns false at `limit`.
  func end(within limit: Duration) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while true {
      if status == nil {
        var raw: Int32 = 0
        let found = waitpid(id, &raw, WNOHANG)
        // Ended by a signal, as a shell reports it.
        if found == id { status = raw & 0x7f == 0 ? (raw >> 8) & 0xff : 128 + (raw & 0x7f) } else if found < 0, errno == ECHILD { status = -1 }
      }
      if status != nil, !ProcessLife.runs(-id) { return true }
      guard ContinuousClock.now < deadline else { return false }
      try? await Task.sleep(for: .milliseconds(50))
    }
  }
}
