import Foundation
import WovenProtocol
import WovenServerCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Which harness CLIs are being installed or replaced on this machine now. A
/// CLI is the person's, shared by every Woven Matter server here (an installed
/// app, a development instance), by their sessions, and by Pi Durable and
/// channels, which run Claude Code themselves. So this is kept in files all of
/// them see, one pair per command in `folder`:
///
/// - `<command>.lock`, held locked by the server that changes the CLI;
/// - `<command>.updating`, there while it does, with that server's process
///   id. Whatever is about to start the CLI waits until it is gone
///   (`claudeReady` in `default-agent/src/claude.mjs` and
///   `channels/src/claude/runtime.ts` read it too).
struct CLIUpdates: Sendable {
  /// What Pi Durable and channels find `folder` by.
  static let variable = "WOVEN_CLI_UPDATES"
  static let shared = CLIUpdates(folder: SocketFolder.shared("cli-updates"))
  /// A mark older than any update takes was left by a server that died.
  static let longest: TimeInterval = 900

  let folder: URL

  /// One CLI held for changing, until `end`.
  struct Hold: Sendable {
    fileprivate let descriptor: Int32
    fileprivate let mark: String

    func end() {
      unlink(mark)
      // A child being started right now can share the descriptor for a moment, so closing it is not enough.
      flock(descriptor, LOCK_UN)
      close(descriptor)
    }
  }

  private func file(_ command: String, _ kind: String) -> String { folder.appendingPathComponent("\(command).\(kind)").path }

  /// Holds `command` for this server, and every new start of it, or says that
  /// it is being changed already.
  func begin(_ command: String, name: String) throws -> Hold {
    try SocketFolder.prepare(folder)
    let descriptor = open(file(command, "lock"), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw RuntimeError.failed("\(folder.path) could not be written, so \(name) was left as it is.") }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      throw ProtocolError(.busy, "\(name) is already being installed or updated on this machine.")
    }
    let mark = file(command, "updating")
    do {
      try Data("\(getpid())\n".utf8).write(to: URL(fileURLWithPath: mark), options: .atomic)
    } catch {
      close(descriptor)
      throw error
    }
    return Hold(descriptor: descriptor, mark: mark)
  }

  func isUpdating(_ command: String) -> Bool {
    let mark = file(command, "updating")
    guard let text = try? String(contentsOfFile: mark, encoding: .utf8),
          let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0,
          let written = (try? FileManager.default.attributesOfItem(atPath: mark))?[.modificationDate] as? Date,
          Date().timeIntervalSince(written) < Self.longest else { return false }
    return kill(pid, 0) == 0 || errno != ESRCH
  }

  /// Returns once `command` is not being changed, so nothing starts from
  /// files that are half replaced.
  func ready(_ command: String) async throws {
    while isUpdating(command) { try await Task.sleep(for: .milliseconds(250)) }
  }
}

/// One program running on this machine.
struct RunningProgram: Equatable, Sendable {
  var pid: Int32
  var parent: Int32
  /// The file it runs, with links followed.
  var path: String

  /// This user's programs, or nil when they could not be listed. Only
  /// process ids and the files they run are read, never their arguments.
  static func all() async -> [RunningProgram]? {
    let result = await ChildProcess.run("/bin/ps", ["-A", "-o", "pid=,ppid="], timeout: .seconds(5))
    guard result.status == 0, result.output.utf8.count < 65536 else { return nil }
    return result.output.split(separator: "\n").compactMap { line in
      let pair = line.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
      guard pair.count == 2, let path = file(pair[0]) else { return nil }
      return RunningProgram(pid: pair[0], parent: pair[1], path: path)
    }
  }

  private static func file(_ pid: Int32) -> String? {
    #if canImport(Darwin)
    var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
    #else
    guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else { return nil }
    return path.hasSuffix(" (deleted)") ? String(path.dropLast(10)) : path
    #endif
  }

  /// Those in `list` that run from `folder`, apart by whether `server` or something it started started them.
  static func using(_ folder: String, in list: [RunningProgram], server: Int32 = getpid())
    -> (ours: [RunningProgram], others: [RunningProgram]) {
    let parents = Dictionary(list.map { ($0.pid, $0.parent) }, uniquingKeysWith: { first, _ in first })
    func isOurs(_ program: RunningProgram) -> Bool {
      var pid = program.parent, steps = 0
      while pid > 1, steps < 100 {
        if pid == server { return true }
        guard let parent = parents[pid] else { return false }
        (pid, steps) = (parent, steps + 1)
      }
      return false
    }
    var ours: [RunningProgram] = [], others: [RunningProgram] = []
    for program in list where CLIInstallation.inside(program.path, folder) {
      if isOurs(program) { ours.append(program) } else { others.append(program) }
    }
    return (ours, others)
  }
}
