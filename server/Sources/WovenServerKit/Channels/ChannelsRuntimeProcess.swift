import Foundation
import Synchronization
import WovenProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The channels runtime's process, as its server supervises it.
protocol ChannelsRuntimeProcess: Sendable {
  /// Returns once the process has exited, or when the waiting task is cancelled.
  func exited() async
  /// Ends the process: SIGTERM, then SIGKILL after a grace period.
  func stop() async
}

/// How a server runs its channels: how the runtime is started. Tests give a
/// stand-in.
struct ChannelsHosting: Sendable {
  /// Starts the runtime with its config file, logging to `log`.
  var launch: @Sendable (_ config: URL, _ log: URL) throws -> any ChannelsRuntimeProcess
  /// Called once a move's target has begun to make itself the channel's
  /// machine, before it writes the library row. Tests pause here.
  var committing: @Sendable () async -> Void = {}
  /// Called once a retry has tried again to convert what earlier releases
  /// saved, before it starts anything. Tests stop the server here.
  var converted: @Sendable () async -> Void = {}

  static let standard = ChannelsHosting(launch: { try NodeChannelsRuntime(config: $0, log: $1) })
}

/// `D/channels-runtime/config.json`, as the runtime reads it (strictly).
struct ChannelsRuntimeConfig: Encodable, Equatable {
  struct PiDurable: Encodable, Equatable {
    var bundle: String
  }

  var dataDir: String
  /// Where each channel's own folder is made: the folders root.
  var folders: String
  var socket: String
  var piDurable: PiDurable
  /// The shared settings (`channels.settings`), when the library has them.
  var settings: JSONValue?
  /// Channels a move holds: not opened.
  var suspended: [String]
  /// An earlier release's engine, whose files the runtime carries.
  var earlierEngine: String?

  /// Writes the file, readable only by this user, replacing the old one in one step.
  func write(to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let partial = url.appendingPathExtension("partial")
    FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
    try encoder.encode(self).write(to: partial)
    guard rename(partial.path, url.path) == 0 else { throw RuntimeError.failed("Could not save \(url.path).") }
  }
}

/// `node <Resources>/channels/src/cli.ts serve --config …`, in its own process
/// group, with its output appended to the log.
final class NodeChannelsRuntime: ChannelsRuntimeProcess {
  private let process = Process()
  private let state = ExitState()

  init(config: URL, log: URL) throws {
    guard let node = Resources.node else { throw RuntimeError.failed("The channels need Node, which is not on this machine.") }
    let entry = Resources.root.appendingPathComponent("channels/src/cli.ts")
    guard FileManager.default.fileExists(atPath: entry.path) else {
      throw RuntimeError.failed("The channels runtime is missing from \(entry.deletingLastPathComponent().path).")
    }
    // A log past 10 MB starts again.
    if let size = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? Int, size > 10 << 20 {
      try? FileManager.default.removeItem(at: log)
    }
    let descriptor = open(log.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard descriptor >= 0 else { throw RuntimeError.failed("Could not open \(log.path).") }
    let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    // Its own process group, so stopping it stops whatever it started.
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", #"ulimit -c 0; set -m; exec "$@""#, "woven-channels", node, entry.path, "serve", "--config", config.path]
    process.currentDirectoryURL = config.deletingLastPathComponent()
    // The channels' tools run on this machine as a session's do: they get the
    // environment every session gets, git pointed at Settings → GitHub included.
    process.environment = ChildProcess.environment(["NODE_ENV": "production",
                                                       CLIUpdates.variable: CLIUpdates.shared.folder.path])
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = output
    let state = state
    process.terminationHandler = { _ in
      let waiters = state.value.withLock { state in
        state.done = true
        defer { state.waiters.removeAll() }
        return Array(state.waiters.values)
      }
      for waiter in waiters { waiter.resume() }
    }
    try process.run()
  }

  func exited() async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let done = state.value.withLock { state in
          if state.done || Task.isCancelled { return true }
          state.waiters[id] = continuation
          return false
        }
        if done { continuation.resume() }
      }
    } onCancel: {
      state.value.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
    }
  }

  func stop() async {
    guard process.isRunning else { return }
    let pid = process.processIdentifier
    if killpg(pid, SIGTERM) != 0 { kill(pid, SIGTERM) }
    // Waits out the grace period even when the caller is being cancelled.
    let process = process
    await Task.detached {
      let deadline = ContinuousClock.now + .seconds(5)
      while process.isRunning && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
      if process.isRunning, killpg(pid, SIGKILL) != 0 { kill(pid, SIGKILL) }
    }.value
  }
}

/// Whether a process has exited, and who waits for it.
private final class ExitState: Sendable {
  let value = Mutex<(done: Bool, waiters: [UUID: CheckedContinuation<Void, Never>])>((false, [:]))
}

/// Stops every process of this user whose command line ends with
/// `--config <config>`: a runtime an earlier server started and did not stop
/// (it runs in a process group of its own, and only a signal ends it). The
/// whole path is matched, so another instance's runtime is never touched.
/// SIGTERM, then SIGKILL after five seconds.
func stopRuntimes(configuredBy config: String) {
  let found = runtimeProcesses(configuredBy: config)
  guard !found.isEmpty else { return }
  for pid in found where killpg(pid, SIGTERM) != 0 { kill(pid, SIGTERM) }
  let deadline = ContinuousClock.now + .seconds(5)
  while found.contains(where: { kill($0, 0) == 0 }), ContinuousClock.now < deadline { usleep(50_000) }
  for pid in found where kill(pid, 0) == 0 {
    if killpg(pid, SIGKILL) != 0 { kill(pid, SIGKILL) }
  }
  while found.contains(where: { kill($0, 0) == 0 }), ContinuousClock.now < deadline + .seconds(2) { usleep(50_000) }
}

private func runtimeProcesses(configuredBy config: String) -> [pid_t] {
  let own = getpid()
  #if os(Linux)
  // Each process's arguments, separated by NUL.
  guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return [] }
  return entries.compactMap { entry -> pid_t? in
    guard let pid = pid_t(entry), pid != own,
          let data = FileManager.default.contents(atPath: "/proc/\(entry)/cmdline") else { return nil }
    return commandLine(data, configures: config) ? pid : nil
  }
  #else
  let ps = Process()
  ps.executableURL = URL(fileURLWithPath: "/bin/ps")
  ps.arguments = ["-x", "-ww", "-o", "pid=,args="]
  let output = Pipe()
  ps.standardOutput = output
  ps.standardError = FileHandle.nullDevice
  guard (try? ps.run()) != nil else { return [] }
  let data = output.fileHandleForReading.readDataToEndOfFile()
  ps.waitUntilExit()
  return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> pid_t? in
    let trimmed = line.drop { $0 == " " }
    guard let space = trimmed.firstIndex(of: " "), let pid = pid_t(trimmed[..<space]), pid != own,
          trimmed[space...].hasSuffix(" --config " + config) else { return nil }
    return pid
  }
  #endif
}

/// Whether `cmdline`, a process's arguments with NUL after each, ends with the
/// two arguments `--config` and `config`. One argument that ends with that text,
/// as a shell's whole script can, is another process.
func commandLine(_ cmdline: Data, configures config: String) -> Bool {
  let arguments = cmdline.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
  return (arguments.last == "" ? arguments.dropLast() : arguments[...]).suffix(2) == ["--config", config]
}
