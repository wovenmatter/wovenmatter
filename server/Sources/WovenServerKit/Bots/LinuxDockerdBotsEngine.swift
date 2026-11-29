import Foundation
import Synchronization
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import WovenLibrary
import WovenProtocol

/// Bots on Linux run in a dockerd of Woven's own, installed as root by
/// `bots/engine/bots-engine.py`: its own socket, data root, bridge, nftables
/// table and systemd units, apart from any Docker the person runs. The server
/// runs the installer itself with sudo when the person asks (Install, Update
/// or Remove in Settings, or removing the machine) and when the bots move
/// away, and needs no root otherwise: the socket belongs to the person's
/// group, and a changed pool or disk cap is a request file that a root path
/// unit applies.
struct LinuxDockerdBotsEngine: BotsEngine {
  /// The name `bots-engine.py` gives every path and unit: `woven-bots-engine`,
  /// or `woven-bots-engine-<instance>` for a development instance
  /// (`--instance`).
  let name: String
  let instance: String?
  /// Where the machine's file system starts: "" except in tests.
  let root: String
  let sudo: BotsEngineSudo
  /// The installer this server carries.
  let installer: URL
  var kind: String { "linux-dockerd" }

  init(instance: String?, root: String = "", sudo: BotsEngineSudo = .standard,
       installer: URL = Resources.root.appending(path: "bots/engine/bots-engine.py")) {
    let instance = instance.flatMap { $0.isEmpty ? nil : $0 }
    self.instance = instance
    name = "woven-bots-engine" + (instance.map { "-" + $0 } ?? "")
    self.root = root
    self.sudo = sudo
    self.installer = installer
  }

  var socket: String { root + "/run/\(name)/docker.sock" }
  private var config: String { root + "/etc/\(name)/instance.json" }
  private var lib: String { root + "/usr/local/lib/\(name)" }
  /// The root-owned copy of the installer that the engine's units run.
  private var helper: String { lib + "/bots-engine" }
  private var varRoot: String { root + "/var/lib/\(name)" }
  private var requests: String { varRoot + "/requests" }
  private var state: String { varRoot + "/state/state.json" }
  private var data: String { varRoot + "/docker" }

  /// What the installer stored: the account, pool and disk cap in effect.
  private struct Installed: Decodable {
    var user: String
    var poolBytes: Int64?
    var diskBytes: Int64?
  }

  private struct State: Decodable {
    var appliedRevision: String?
    var requestError: String?
    var requestDetail: String?
    /// The SHA-256 of the installed copy, written last by a finished install.
    var installedHelper: String?
  }

  func prepare(_ resources: BotsResources) async throws -> String {
    // The instance name is part of the engine's socket path.
    try SocketFolder.check(socket)
    guard let installed = read(Installed.self, config) else {
      throw RuntimeError.failed("The bots' container engine is not installed on this machine.")
    }
    guard installed.user == NSUserName() else {
      throw RuntimeError.failed("The bots' container engine on this machine belongs to the account \(installed.user).")
    }
    let clock = ContinuousClock(), deadline = clock.now + .seconds(60)
    while !(await UnixHTTP.dockerAnswers(socket)) {
      guard clock.now < deadline else {
        throw RuntimeError.failed("The bots' container engine is not running. Start it with: sudo systemctl start \(name).service")
      }
      try await Task.sleep(for: .seconds(1))
    }
    if installed.poolBytes != resources.poolBytes || installed.diskBytes != resources.diskBytes {
      try await apply(resources)
    }
    return socket
  }

  /// Asks the engine's root unit to apply the pool (the engine's systemd
  /// slice) and the disk cap (its storage image). A lower disk cap stops at
  /// what the bots already store.
  func apply(_ resources: BotsResources) async throws {
    let revision = UUID().uuidString.lowercased()
    var request: [String: Any] = ["revision": revision]
    request["poolBytes"] = resources.poolBytes ?? NSNull()
    request["diskBytes"] = resources.diskBytes ?? NSNull()
    let body = try JSONSerialization.data(withJSONObject: request)
    let temporary = requests + "/.settings-\(revision).json"
    // Renamed into place, so the engine's unit never reads half a request.
    guard (try? body.write(to: URL(fileURLWithPath: temporary))) != nil,
          rename(temporary, requests + "/settings.json") == 0 else {
      unlink(temporary)
      throw RuntimeError.failed("The bots' limits could not be passed to the container engine in \(requests).")
    }
    // Most changes apply in a moment; resizing storage can take longer and
    // goes on by itself.
    let clock = ContinuousClock(), deadline = clock.now + .seconds(15)
    while clock.now < deadline {
      if let state = read(State.self, state), state.appliedRevision == revision {
        if state.requestError != nil {
          throw RuntimeError.failed(state.requestDetail ?? "The container engine refused the bots' limits.")
        }
        return
      }
      try await Task.sleep(for: .milliseconds(500))
    }
  }

  func capacity() async -> BotsCapacity? {
    guard let memory = Self.memoryTotal(), let host = Self.filesystem(varRoot) else { return nil }
    var used: Int64?
    // The bots' storage is its own mounted image: what it holds is theirs.
    if let disk = Self.filesystem(data), disk.device != host.device { used = disk.used }
    return BotsCapacity(memoryBytes: memory, diskTotalBytes: host.total, diskFreeBytes: host.free, diskUsedByBotsBytes: used)
  }

  /// The engine is the machine's own service; the runtime stops its containers.
  func stop() async {}

  // MARK: Installing, updating and removing

  /// Missing; installed by another installer than the one this server
  /// carries (a changed pinned Docker Engine or any other change to it); or
  /// an install that never finished, which the installer records last. One
  /// that belongs to another account is not this server's to change.
  func needs() async -> BotsEngineSetup.Action? {
    guard let installed = read(Installed.self, config) else { return .install }
    guard installed.user == NSUserName(), let carried = FileManager.default.contents(atPath: installer.path) else { return nil }
    // The owner is recorded first, the copy after the download.
    guard let copy = FileManager.default.contents(atPath: helper) else { return .install }
    guard copy == carried else { return .update }
    guard let finished = read(State.self, state)?.installedHelper else { return .install }
    return finished == Library.digest(of: carried) ? nil : .update
  }

  /// This account's engine, or what an install left before it recorded an
  /// account. Another account's engine is not this server's to remove.
  func isInstalled() async -> Bool {
    if let installed = read(Installed.self, config) { return installed.user == NSUserName() }
    return FileManager.default.fileExists(atPath: config) || FileManager.default.fileExists(atPath: lib)
  }

  /// What sudo says, as both sudo and sudo-rs word it under `LANG=C`.
  enum SudoAnswer {
    /// It needs a password to run the command (with `-n`, it asked for none).
    static func asksForPassword(_ errors: String) -> Bool {
      errors.contains("a password is required") || errors.contains("interactive authentication is required")
        || refusesPassword(errors)
    }
    static func refusesPassword(_ errors: String) -> Bool {
      // sudo: "Sorry, try again." and "N incorrect password attempt(s)";
      // sudo-rs: "Authentication failed, try again." and "maximum N incorrect authentication attempts".
      ["Sorry, try again", "incorrect password attempt", "Authentication failed, try again",
       "incorrect authentication attempt"].contains { errors.contains($0) }
    }
    /// Its rules do not let this account run the command.
    static func refusesCommand(_ errors: String) -> Bool {
      // sudo: "is not in the sudoers file", "is not allowed to execute '…'",
      // "is not allowed to run sudo on <host>"; sudo-rs: "I'm sorry <user>.
      // I'm afraid I can't do that", or "may not run".
      ["is not in the sudoers file", "is not allowed to execute", "is not allowed to run sudo",
       "I'm afraid I can't do that", "may not run"].contains { errors.contains($0) }
    }
  }

  /// A machine that is not the host can take the bots only with an engine
  /// of this account that answers. Missing or outdated is `needs()`.
  func checkReady() async throws {
    guard let installed = read(Installed.self, config) else { return }
    guard installed.user == NSUserName() else {
      throw ProtocolError(.failed, "The bots' container engine on this machine belongs to the account \(installed.user).")
    }
    guard await needs() == nil else { return }
    guard await UnixHTTP.dockerAnswers(socket) else {
      throw ProtocolError(.failed, "The bots' container engine on this machine is installed but not running. Start it with: sudo systemctl start \(name).service")
    }
  }

  func busy() async -> Bool { sudo.stillRunning() }
  func settled() async { await sudo.settled() }

  /// Runs the command itself with `sudo -n`: sudo's rules are per command, so
  /// only it says whether a password is needed. Only then, and only when one
  /// was given, is it run once more with that password: a command sudo lets
  /// run without one is never given it.
  func perform(_ action: BotsEngineSetup.Action, password: String?, resources: BotsResources) async throws {
    if action == .remove, !(await isInstalled()) { return }
    guard let python = sudo.python() else {
      throw ProtocolError(.failed, "The bots' container engine needs Python 3 installed for the whole machine.")
    }
    let instance = instance.map { ["--instance", $0] } ?? []
    let arguments: [String]
    switch action {
    case .install, .update:
      func bytes(_ value: Int64?) -> String { value.map(String.init) ?? "none" }
      arguments = [python, "-I", installer.path] + instance
        + ["install", "--user", NSUserName(), "--pool", bytes(resources.poolBytes), "--disk", bytes(resources.diskBytes)]
    case .remove:
      // The installed copy removes exactly what it installed.
      let script = FileManager.default.fileExists(atPath: helper) ? helper : installer.path
      arguments = [python, "-I", script] + instance + ["uninstall", "--user", NSUserName()]
    }
    var result = try await sudo.run(arguments, nil)
    if result.status != 0, !result.timedOut, SudoAnswer.asksForPassword(result.errors) {
      guard let password, !password.isEmpty else {
        throw ProtocolError(.passwordNeeded, "sudo on this machine asks for the password of \(NSUserName()).")
      }
      result = try await sudo.run(arguments, password)
      if result.status != 0, !result.timedOut, SudoAnswer.refusesPassword(result.errors) {
        throw ProtocolError(.wrongPassword, "sudo did not accept that password.")
      }
    }
    let verb = switch action {
    case .install: "install"
    case .update: "update"
    case .remove: "remove"
    }
    if result.timedOut {
      throw ProtocolError(.failed, """
        The bots' container engine has taken over \(Int(BotsEngineSudo.deadline.components.seconds / 60)) minutes to \(verb). \
        It may still be finishing; check again later.
        """)
    }
    guard result.status == 0 else {
      if let detail = Self.installerDetail(result.errors) { throw ProtocolError(.failed, detail) }
      if SudoAnswer.refusesCommand(result.errors) {
        throw ProtocolError(.failed, "The account \(NSUserName()) may not run the bots' engine installer with sudo on this machine.")
      }
      // sudo's own words (PAM and the like) never hold the password.
      if let line = result.errors.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("sudo: ") }) {
        throw ProtocolError(.failed, "sudo refused to \(verb) the bots' container engine: \(line.dropFirst(6))")
      }
      throw ProtocolError(.failed, "The bots' container engine did not \(verb) (exit \(result.status)).")
    }
  }

  /// The installer's own account of a failure: the `{"error", "detail"}` it
  /// writes last to standard error. Nothing else that it or sudo wrote is
  /// passed on.
  static func installerDetail(_ errors: String) -> String? {
    struct Failure: Decodable { var detail: String }
    for line in errors.split(whereSeparator: \.isNewline).reversed() {
      if let failure = try? JSONDecoder().decode(Failure.self, from: Data(line.utf8)), !failure.detail.isEmpty {
        return failure.detail
      }
    }
    return nil
  }

  // MARK: -

  private func read<Value: Decodable>(_ type: Value.Type, _ path: String) -> Value? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return try? JSONDecoder().decode(Value.self, from: data)
  }

  static func memoryTotal() -> Int64? {
    guard let text = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8) else { return nil }
    for line in text.split(separator: "\n") where line.hasPrefix("MemTotal:") {
      let fields = line.split(separator: " ")
      if fields.count >= 2, let kilobytes = Int64(fields[1]) { return kilobytes * 1024 }
    }
    return nil
  }

  static func filesystem(_ path: String) -> (total: Int64, free: Int64, used: Int64, device: UInt64)? {
    var info = statvfs()
    var file = stat()
    guard statvfs(path, &info) == 0, stat(path, &file) == 0 else { return nil }
    let unit = Int64(info.f_frsize)
    let total = Int64(info.f_blocks) * unit
    return (total, Int64(info.f_bavail) * unit, total - Int64(info.f_bfree) * unit, UInt64(file.st_dev))
  }
}

/// sudo, for the bots' engine on Linux: the only thing the server runs as
/// root. Tests give a stand-in; nothing in a test runs sudo.
struct BotsEngineSudo: Sendable {
  struct Result: Sendable {
    var status: Int32
    /// What sudo and the command wrote to standard error, its last 16 KB.
    var errors: String
    /// It ran past `deadline`, and the server stopped waiting for it.
    var timedOut = false
  }

  /// The longest the server waits for a command run as root. An install
  /// downloads Docker Engine (the installer gives that 20 minutes) and sets
  /// up its storage, but never takes this long.
  static let deadline = Duration.seconds(30 * 60)

  /// A python3 for the engine's units: owned by root and writable by no one
  /// else, as the installer requires. `/usr/bin/python3`, else the first in
  /// the standard system folders.
  var python: @Sendable () -> String?
  /// Runs `arguments` with sudo. Without a password `sudo -n`, which never
  /// asks; with one `sudo -k -S -p ''`, given the password and then nothing
  /// else on standard input, so sudo neither prompts nor keeps the credential.
  var run: @Sendable (_ arguments: [String], _ password: String?) async throws -> Result
  /// A command `run` started is still running, past its reply.
  var stillRunning: @Sendable () -> Bool = { false }
  /// Returns once no command `run` started is running.
  var settled: @Sendable () async -> Void = {}

  /// The commands the standard runner has started and not seen exit.
  static let running = RootCommands()

  static let folders = ["/usr/bin", "/bin", "/usr/local/bin", "/usr/sbin", "/sbin", "/usr/local/sbin"]

  static let standard = BotsEngineSudo(python: {
    for folder in folders {
      let path = folder + "/python3"
      let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
      var info = stat()
      guard stat(resolved, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0, access(resolved, X_OK) == 0 else { continue }
      return path
    }
    return nil
  }, run: { arguments, password in
    guard let sudo = folders.map({ $0 + "/sudo" }).first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
      throw ProtocolError(.failed, "This machine has no sudo, which the bots' container engine needs.")
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: sudo)
    process.arguments = (password == nil ? ["-n"] : ["-k", "-S", "-p", ""]) + ["--"] + arguments
    // English messages, and nothing of the server's own environment.
    process.environment = ["PATH": folders.joined(separator: ":"), "LANG": "C", "LC_ALL": "C"]
    let input = Pipe(), errors = Pipe()
    process.standardInput = password == nil ? FileHandle.nullDevice : input
    process.standardOutput = FileHandle.nullDevice
    process.standardError = errors
    let collected = Mutex(Data()), timer = Mutex<Task<Void, Never>?>(nil)
    errors.fileHandleForReading.readabilityHandler = { handle in
      let data = handle.availableData
      collected.withLock { $0 = ($0 + data).suffix(16384) }
    }
    // The exit status, or nil once the deadline passed first. The server
    // cannot stop what runs as root: the installer keeps its own deadlines,
    // and this only stops waiting.
    let status: Int32? = try await withCheckedThrowingContinuation { continuation in
      let once = Mutex<CheckedContinuation<Int32?, any Error>?>(continuation)
      process.terminationHandler = { ended in
        running.ended()
        once.withLock { $0.take() }?.resume(returning: ended.terminationStatus)
      }
      running.began()
      do {
        try process.run()
      } catch {
        running.ended()
        once.withLock { $0.take() }?.resume(throwing: ProtocolError(.failed, "sudo could not be started on this machine."))
        return
      }
      if let password { try? input.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8)) }
      try? input.fileHandleForWriting.close()
      timer.withLock {
        $0 = Task {
          try? await Task.sleep(for: deadline)
          guard !Task.isCancelled else { return }
          once.withLock { $0.take() }?.resume(returning: nil)
        }
      }
    }
    timer.withLock { $0?.cancel() }
    try? await Task.sleep(for: .milliseconds(50))
    if status != nil { errors.fileHandleForReading.readabilityHandler = nil }
    return Result(status: status ?? -1, errors: String(decoding: collected.withLock { $0 }, as: UTF8.self),
                  timedOut: status == nil)
  }, stillRunning: { running.busy }, settled: { await running.settled() })
}

/// Counts the commands run as root that have not exited, so a change to the
/// engine stays reserved until the last one has, even past its reply.
final class RootCommands: Sendable {
  private let state = Mutex<(count: Int, waiters: [CheckedContinuation<Void, Never>])>((0, []))

  func began() { state.withLock { $0.count += 1 } }

  func ended() {
    let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      state.count -= 1
      guard state.count == 0 else { return [] }
      defer { state.waiters = [] }
      return state.waiters
    }
    for waiter in waiters { waiter.resume() }
  }

  var busy: Bool { state.withLock { $0.count > 0 } }

  func settled() async {
    await withCheckedContinuation { continuation in
      let done = state.withLock { state in
        if state.count == 0 { return true }
        state.waiters.append(continuation)
        return false
      }
      if done { continuation.resume() }
    }
  }
}
