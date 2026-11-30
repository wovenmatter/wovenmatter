#if os(macOS)
import Darwin
import Foundation
import WovenProtocol

/// The server's handle on the VM helper: a per-user launchd job running
/// `Contents/Helpers/WovenMatterVMHelper --root <root> --sockets <directory>`, and its control socket.
///
/// The job file lives in the server's data folder, not in ~/Library/LaunchAgents,
/// so the VM never starts at login on its own: the server starts it when this
/// machine runs the bots. launchd restarts a crashed helper; a clean stop
/// stays stopped.
struct WovenVMController: Sendable {
  let paths: WovenVMPaths
  let label: String
  let helper: URL
  let jobFile: URL

  /// The label is the app's bundle identifier plus `.vm`, so a dev instance
  /// (its own bundle identifier) has its own VM and never touches another's.
  init(root: URL, sockets: URL, bundleIdentifier: String, helper: URL, jobFile: URL) {
    paths = WovenVMPaths(root: root, sockets: sockets)
    label = bundleIdentifier + ".vm"
    self.helper = helper
    self.jobFile = jobFile
  }

  var engineSocket: String { paths.engineSocket.path }
  private var domain: String { "gui/\(getuid())" }
  private var service: String { domain + "/" + label }

  /// Writes the job and starts the helper; never restarts a running one.
  /// Returns once the helper answers. The first run then downloads and sets
  /// up the guest; follow `status()`.
  func start() async throws {
    try await Self.background { [self] in
      try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
      let job: [String: Any] = [
        "Label": label,
        "ProgramArguments": [helper.path, "--root", paths.root.path, "--sockets", paths.socketDirectory.path],
        "RunAtLoad": true,
        "KeepAlive": ["SuccessfulExit": false],
        "ThrottleInterval": 5,
        // Time for a guest shutdown before launchd sends SIGKILL.
        "ExitTimeOut": 40,
        "LimitLoadToSessionType": "Aqua",
        "ProcessType": "Interactive",
        "StandardErrorPath": paths.root.appending(path: "helper.stderr.log").path,
        "WorkingDirectory": paths.root.path,
      ]
      let data = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
      let changed = (try? Data(contentsOf: jobFile)) != data
      if changed {
        try data.write(to: jobFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: jobFile.path)
      }
      let loaded = try launchctl(["print", service]) == 0
      // A moved or rebuilt app: load the job again so launchd runs the new helper.
      if loaded && changed {
        _ = try launchctl(["bootout", service])
        // bootout returns once the helper is signalled; launchd refuses the
        // new job until the old one has exited and been removed, at the
        // latest when its ExitTimeOut has passed.
        let deadline = Date() + 45
        while try launchctl(["print", service]) == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
      }
      if !loaded || changed { try checked(launchctl(["bootstrap", domain, jobFile.path]), "bootstrap") }
      try checked(launchctl(["kickstart", service]), "kickstart")
    }
    let deadline = ContinuousClock.now + .seconds(30)
    while true {
      do {
        _ = try await status()
        return
      } catch {
        guard ContinuousClock.now < deadline else { throw error }
        try await Task.sleep(for: .milliseconds(250))
      }
    }
  }

  func status() async throws -> WovenVMStatus {
    try await call("GET", "/status", as: WovenVMStatus.self)
  }

  /// Stores the pool and the disk cap. The disk cap applies at once; the pool
  /// applies through the balloon at once and exactly once the idle VM restarts.
  func apply(_ resources: WovenVMResources) async throws {
    _ = try await call("PUT", "/resources", body: JSONEncoder().encode(resources), as: WovenVMStatus.self)
  }

  /// Shuts the guest down and unloads the job. The disks stay.
  func stop() async {
    _ = try? await call("POST", "/stop", as: WovenVMStatus.self)
    try? await Self.background { [self] in
      let deadline = Date() + 60
      while FileManager.default.fileExists(atPath: paths.controlSocket.path), Date() < deadline {
        Thread.sleep(forTimeInterval: 0.5)
      }
      if try launchctl(["print", service]) == 0 { _ = try launchctl(["bootout", service]) }
    }
  }

  /// The VM's folder or its job file is on this Mac.
  var isInstalled: Bool {
    FileManager.default.fileExists(atPath: paths.root.path) || FileManager.default.fileExists(atPath: jobFile.path)
  }

  /// Stops the VM and deletes it: its folder (disks, logs, downloads), its
  /// job file and its sockets. Nothing is deleted until launchd no longer
  /// has the job and this server holds the helper's own `helper.lock`, which
  /// a running helper keeps; it is held through the deletion. A launchctl
  /// answer it does not expect, or a deletion that fails, is reported.
  func remove() async throws {
    await stop()
    try await Self.background { [self] in
      let deadline = Date() + 60
      // launchctl: 113 is no such job; bootout's 3 is no such process.
      while true {
        let printed = try launchctl(["print", service])
        if printed == 113 { break }
        guard printed == 0 else { throw WovenVMError.failed("launchctl could not say whether the VM helper runs (\(printed))") }
        let bootout = try launchctl(["bootout", service])
        guard [0, 3, 113].contains(bootout) else { throw WovenVMError.failed("launchctl could not stop the VM helper (\(bootout))") }
        guard Date() < deadline else { throw WovenVMError.failed("the VM helper did not stop, so the VM was not deleted") }
        Thread.sleep(forTimeInterval: 0.5)
      }
      var lock: Int32 = -1
      if FileManager.default.fileExists(atPath: paths.root.path) {
        lock = open(paths.root.appending(path: "helper.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw WovenVMError.failed("the VM helper's lock could not be opened, so the VM was not deleted") }
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
          guard Date() < deadline else {
            close(lock)
            throw WovenVMError.failed("the VM helper is still running, so the VM was not deleted")
          }
          Thread.sleep(forTimeInterval: 0.5)
        }
      }
      defer { if lock >= 0 { close(lock) } }
      for url in [paths.root, jobFile, paths.engineSocket, paths.controlSocket] {
        do {
          try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
        }
      }
    }
  }

  // MARK: Transport

  private func call<Reply: Decodable>(_ method: String, _ path: String, body: Data? = nil,
                                      as type: Reply.Type) async throws -> Reply {
    // Only talk to a helper listening in this user's own private directory.
    try SocketFolder.prepare(paths.socketDirectory)
    let reply: (status: Int, body: Data)
    do {
      reply = try await UnixHTTP.request(socket: paths.controlSocket.path, method: method, path: path, body: body)
    } catch {
      throw WovenVMError.unavailable("The VM helper is not running.")
    }
    guard (200..<300).contains(reply.status) else {
      let message = (try? JSONDecoder().decode(WovenVMControlHTTP.ErrorBody.self, from: reply.body))?.error
      throw WovenVMError.failed(message ?? "The VM helper returned \(reply.status).")
    }
    return try JSONDecoder().decode(Reply.self, from: reply.body)
  }

  private func checked(_ status: Int32, _ action: String) throws {
    guard status == 0 else { throw WovenVMError.failed("The VM helper could not be started (launchctl \(action) \(status)).") }
  }

  private func launchctl(_ arguments: [String]) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
  }

  private static func background<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try body() }) }
    }
  }
}
#endif
