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
/// - `<command>.updating`, there while a server changes the CLI, with that
///   server's process id;
/// - `<command>.lock`, held locked by that server.
///
/// A start leaves its use and then looks for the mark; a change leaves the
/// mark and then looks for uses. So of a start and a change at the same
/// moment at least one sees the other: the start takes its use back and waits,
/// or the change is refused. Only a start ever waits for the other, holding
/// nothing, so the two can't wait for each other. `claude-use.mjs` in
/// `default-agent/src` and `use.ts` in `channels/src/claude` do the same.
struct CLIUpdates: Sendable {
  /// What Pi Durable and channels find `folder` by, and tests give their own.
  static let variable = "WOVEN_CLI_UPDATES"
  static let shared = CLIUpdates(folder: ProcessInfo.processInfo.environment[variable].flatMap {
    $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil
  } ?? SocketFolder.shared("cli-updates"))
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

  /// The processes that use `command` now, or nil when they can't be read.
  /// What a process that is gone left behind is removed.
  func users(_ command: String) -> [Int32]? {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
    let prefix = command + ".use."
    return names.compactMap { name in
      guard name.hasPrefix(prefix), let pid = Int32(name.dropFirst(prefix.count).prefix { $0 != "." }), pid > 0 else { return nil }
      let path = folder.appendingPathComponent(name).path
      guard kill(pid, 0) == 0 || errno != ESRCH else { unlink(path); return nil }
      // The process id may be another process's by now: one that started after the use was left.
      if let left = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
         let started = RunningProgram.started(pid), started.timeIntervalSince(left) > 5 { unlink(path); return nil }
      return pid
    }
  }

  // MARK: Changing

  /// Holds `command` for this server, and every new start of it, or says that
  /// it is being changed already. What runs it is asked of `users` after.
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
}
