import Foundation
import WovenLibrary
import WovenProtocol

/// Start, stop, restart and the log. A server carries these out for itself: on
/// Linux through its systemd user unit, on a Mac by ending cleanly (launchd
/// then leaves it stopped) or through its launchd job. A Mac's server carries
/// them out over SSH for a Linux machine it cannot reach, which is how a
/// stopped one is started. Both platforms write the server's log to
/// `server.log` in its data folder.
func registerServerControl(_ router: inout Router, library: Library, sessions: SessionManager, bots: BotsHost, peers: PeerSync,
                           tailnet: any Tailnet, serverID: String?, dataFolder: URL, instance: String?, install: LinuxInstall?) {
  let log = dataFolder.appendingPathComponent("server.log")

  router.on(PrepareAppUpdate.self) { request, caller in
    if request.stop || request.confirmed {
      guard MachinePlatform.current == .mac, case .local = caller.origin, caller.hello.role == .ui else {
        throw ProtocolError(.refused, "Only this Mac’s updater can stop its server for installation.")
      }
    }
    try await bots.checkAppUpdate(caller: caller, confirmed: request.confirmed)
    guard !sessions.isInstalling else {
      throw ProtocolError(.refused, "A harness is being installed. Wait for it to finish before updating.")
    }
    if request.staged {
      guard MachinePlatform.current == .linux, caller.hello.role == .server else {
        throw ProtocolError(.refused, "Only an installing server can reserve a Linux update.")
      }
    }
    try sessions.board.checkUpdate(confirmed: request.confirmed, reserving: request.stop || request.staged)
    if request.stop {
      guard MachinePlatform.current == .mac, let serverID else {
        throw ProtocolError(.refused, "Only this Mac’s updater can stop its server for installation.")
      }
      // Arm the handoff only once the server has accepted the final stop.
      try Data(serverID.utf8).write(to: dataFolder.appendingPathComponent("server-update"), options: .atomic)
      try controlSelf(.stop, instance: instance)
    }
    return Done()
  }

  router.on(ControlServer.self) { request, _ in
    if request.machineID == library.machineID {
      if request.action != .start, !request.confirmed, sessions.board.current.contains(where: { $0.run == .running }) {
        return ServerControlResult(confirmationRequired: true)
      }
      if request.action != .start { try controlSelf(request.action, instance: instance) }
      return ServerControlResult(confirmationRequired: false)
    }
    let (install, target) = try await linuxTarget(request.machineID, library: library, peers: peers, install: install)
    do {
      try await install.control(request.action, on: target)
    } catch let failure as LinuxInstall.Failure {
      throw ProtocolError(.failed, failure.description)
    }
    // Looks for it at once rather than at the next discovery.
    if request.action != .stop { _ = await peers.waitForServer(of: request.machineID, timeout: .seconds(60)) }
    return ServerControlResult(confirmationRequired: false)
  }

  router.on(ServerLog.self) { request, _ in
    if request.machineID == library.machineID { return tail(of: log) }
    let (install, target) = try await linuxTarget(request.machineID, library: library, peers: peers, install: install)
    do {
      return try await install.log(on: target)
    } catch let failure as LinuxInstall.Failure {
      throw ProtocolError(.failed, failure.description)
    }
  }
}

/// A Linux machine and how this machine reaches it over SSH, for a request
/// that needs both.
func linuxTarget(_ machineID: String, library: Library, peers: PeerSync,
                 install: LinuxInstall?) async throws -> (LinuxInstall, LinuxInstall.Target) {
  guard let install else { throw ProtocolError(.failed, "This machine cannot reach another machine's server over SSH.") }
  guard let machine = try await library.machine(machineID), machine.platform == .linux else {
    throw ProtocolError(.notFound, "No Linux machine \(machineID).")
  }
  guard let target = try await sshTarget(of: machine, library: library, peers: peers) else {
    throw ProtocolError(.failed, "\(machine.name) has no tailnet name SSH can use, and no SSH host was recorded for it.")
  }
  return (install, target)
}

/// How this machine reaches a Linux machine over SSH on the tailnet: the host
/// and user given when it was installed, exactly, or, when none was recorded,
/// its tailnet name with the person's SSH settings for that name. Either way
/// with its id, so the commands check they reached it and change no other
/// computer. An update records the host it used.
func sshTarget(of machine: Machine, library: Library, peers: PeerSync) async throws -> LinuxInstall.Target? {
  if let route = try await library.sshRoute(of: machine.id) {
    return LinuxInstall.Target(host: route.host, user: route.user, machineID: machine.id)
  }
  let names = [await peers.address(of: machine.id)?.name, machine.ownName ?? machine.name].compactMap { $0 }
  return names.first(where: LinuxInstall.isPlainHost).map { LinuxInstall.Target(host: $0, user: nil, machineID: machine.id) }
}

/// Stops or restarts this server a moment after the reply has gone.
private func controlSelf(_ action: ServerAction, instance: String?) throws {
  #if os(macOS)
  let command: [String]
  if action == .stop {
    command = []
  } else {
    guard let label = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"], label.hasSuffix(".server") else {
      throw ProtocolError(.failed, "This server was not started by launchd, so it cannot restart itself.")
    }
    command = ["/bin/launchctl", "kickstart", "-k", "gui/\(getuid())/\(label)"]
  }
  #else
  let command = ["/usr/bin/env", "systemctl", "--user", "--no-block", action.rawValue,
                 LinuxInstall.unitName(instance: instance) + ".service"]
  #endif
  Task.detached {
    try? await Task.sleep(for: .milliseconds(300))
    if command.isEmpty {
      kill(getpid(), SIGTERM)
    } else {
      await ChildProcess.run(command[0], Array(command.dropFirst()))
    }
  }
}

/// The last 256 KB of the log, from the start of a line.
private func tail(of file: URL) -> String {
  guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
  defer { try? handle.close() }
  let size = (try? handle.seekToEnd()) ?? 0
  let start = size > 262_144 ? size - 262_144 : 0
  try? handle.seek(toOffset: start)
  let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
  guard start > 0, let newline = text.firstIndex(of: "\n") else { return text }
  return String(text[text.index(after: newline)...])
}

extension LinuxInstall {
  static func unitName(instance: String?) -> String { "woven-server" + (instance.map { "-" + $0 } ?? "") }

  /// Starts, stops or restarts the unit there.
  func control(_ action: ServerAction, on target: Target) async throws {
    _ = try await ssh(target, script: "systemctl --user \(action.rawValue) \(unit).service")
  }

  /// Whether the server can be installed there, and its storage. Changes nothing.
  func inspect(on target: Target) async throws -> MachineFacts {
    let host = target.host
    let lines = try await ssh(target, script: """
      uname -m
      command -v systemctl >/dev/null && echo systemd || echo none
      df -Pk "$HOME" | tail -n 1
      command -v flock >/dev/null && echo flock || echo none
      """).split(separator: "\n").map(String.init)
    guard lines.count >= 3 else { throw Failure(description: "\(host) did not describe itself over SSH.") }
    let arch = lines[0].trimmingCharacters(in: .whitespaces)
    var problems: [String] = []
    if !["x86_64", "aarch64"].contains(arch) {
      problems.append("\(host) is \(arch); the server runs on x86_64 and aarch64.")
    } else if !FileManager.default.fileExists(atPath: bundle.appendingPathComponent("linux-\(arch)/woven-server").path) {
      problems.append("This Mac does not carry the Linux server for \(arch).")
    }
    if lines[1] != "systemd" { problems.append("\(host) has no systemd to run the server.") }
    if lines.count > 3, lines[3] != "flock" { problems.append("\(host) needs flock to serialize server installations.") }
    // df -P: filesystem, 1024-blocks, used, available, capacity, mount point.
    let df = lines[2].split(separator: " ", omittingEmptySubsequences: true)
    let blocks = df.count >= 4 ? Int64(df[1]) : nil, free = df.count >= 4 ? Int64(df[3]) : nil
    return MachineFacts(architecture: arch, problems: problems,
                     storageCapacityBytes: blocks.map { $0 * 1024 }, storageAvailableBytes: free.map { $0 * 1024 })
  }

  /// The end of the server's log there.
  func log(on target: Target) async throws -> String {
    try await ssh(target, script: "tail -c 262144 \"$HOME/.local/share/\(unit)/data/server.log\" 2>/dev/null || true")
  }
}
