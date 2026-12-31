import Foundation
import Synchronization
import WovenProtocol

/// The server's command line, shared by `woven-server` on Linux and the Mac
/// app's own program run with `--server`:
///
///     DATA-FOLDER [--socket PATH|none] [--listen HOST:PORT|auto|none] [--port PORT] [--tailnet none|loopback]
///                 [--name NAME] [--app-version VERSION] [--folders PATH] [--stand-in-runtime] [--instance NAME]
///                 [--peer-port PORT]... [--ssh-host HOST [--ssh-user USER]]
///
/// Opens the library in DATA-FOLDER, listens on a Unix socket for the UI on
/// this machine (default `server.sock` in the data folder's `SocketFolder`) and on this machine's
/// Tailscale address for other machines (default port 47337, or `--port`). It
/// listens there whenever Tailscale is connected: it starts when Tailscale
/// connects, stops when it disconnects and moves when the address changes.
/// Tailscale must be connected at the start, unless `--listen auto` says to
/// start without it and listen once it connects. `--listen HOST:PORT` listens
/// on that address instead, whatever Tailscale does. `--tailnet none` keeps the
/// server to itself: it neither listens for nor looks for other machines.
/// So does a debug build given neither `--listen` nor `--port`, so a server
/// started to try something never joins the person's own machines.
/// `--tailnet loopback`, in a debug build and with `--instance`, stands in for
/// the tailnet on this machine's `127.0.0.1`: the server listens there on
/// `--port`, lets in only callers from there, looks for others only at each
/// `--peer-port` there, and never asks Tailscale.
/// New blank folders are made in `--folders` (default ~/Woven Matter).
/// `--instance` names a development instance; servers it installs on other
/// machines are that instance too (`woven-server-NAME`). `--peer-port`, for
/// development, also looks for a server on this machine's own tailnet address
/// at that port, so two instances on one Mac find each other.
/// `--ssh-host` and `--ssh-user`, from a Mac's install, are how that Mac
/// reached this machine; the server keeps them on its own row for every Mac.
/// `--socket-folder DATA-FOLDER` prints that data folder's socket directory
/// instead, for an uninstall to remove it.
/// Runs until SIGINT or SIGTERM, then stops cleanly, or until another machine
/// removes this one; `run` then returns `removedStatus`, the exit status that
/// says so.
public enum ServerCommand {
  public struct UsageError: Error, CustomStringConvertible {
    public let description: String
  }

  /// The exit status after another machine removed this one.
  public static let removedStatus: Int32 = 3

  /// Runs the server; returns the exit status.
  @discardableResult
  public static func run(_ arguments: [String], bundleVersion: String? = nil,
                         installedVersion: (@Sendable () -> String?)? = nil) async throws -> Int32 {
    var arguments = arguments
    if arguments.count == 2, arguments[0] == "--socket-folder" {
      print(SocketFolder.directory(for: URL(fileURLWithPath: arguments[1], isDirectory: true)).path)
      return 0
    }
    guard let folder = arguments.first, !folder.hasPrefix("--") else {
      throw UsageError(description: "usage: DATA-FOLDER [--socket PATH|none] [--listen HOST:PORT|auto|none] [--port PORT] "
                       + "[--tailnet none|loopback] [--name NAME] [--app-version VERSION] [--folders PATH] [--stand-in-runtime] [--instance NAME]")
    }
    arguments.removeFirst()

    var socketPath: String? = try SocketFolder.path("server.sock", for: URL(fileURLWithPath: folder, isDirectory: true))
    var listen: String?
    var tailnetOption: String?
    var portGiven = false
    var name: String?
    var appVersion = ProcessInfo.processInfo.environment["WOVEN_APP_VERSION"] ?? "dev"
    var foldersRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Woven Matter", isDirectory: true)
    var standIn = false
    var port = wovenPort
    var instance: String?
    var peerPorts: [Int] = []
    var sshHost: String?, sshUser: String?
    while let option = arguments.first {
      arguments.removeFirst()
      func value() throws -> String {
        guard let value = arguments.first else { throw UsageError(description: "\(option) needs a value") }
        arguments.removeFirst()
        return value
      }
      switch option {
      case "--socket":
        let path = try value()
        if path != "none" { try SocketFolder.check(path) }
        socketPath = path == "none" ? nil : path
      case "--listen": listen = try value()
      case "--port":
        guard let number = Int(try value()), (0...65535).contains(number) else { throw UsageError(description: "--port takes a number") }
        port = number
        portGiven = true
      case "--tailnet":
        tailnetOption = try value()
      case "--name": name = try value()
      case "--app-version": appVersion = try value()
      case "--folders": foldersRoot = URL(fileURLWithPath: try value(), isDirectory: true)
      case "--stand-in-runtime": standIn = true
      case "--instance": instance = try value()
      case "--peer-port":
        guard let number = Int(try value()), (1...65535).contains(number) else { throw UsageError(description: "--peer-port takes a number") }
        peerPorts.append(number)
      case "--ssh-host": sshHost = try value()
      case "--ssh-user": sshUser = try value()
      default: throw UsageError(description: "unknown option \(option)")
      }
    }

    // Older launch agents may still supply a release in their arguments.
    if let bundleVersion { appVersion = bundleVersion }
    let network = try network(tailnetOption, instance: instance, asked: listen != nil || portGiven)
    var tailnet: any Tailnet = switch network {
    case .none: NoTailnet()
    case .loopback: LoopbackTailnet(port: port, peerPorts: peerPorts)
    case .tailscale: TailscaleTailnet(port: port)
    }
    let this = network == .tailscale ? try? await tailnet.thisMachine() : nil
    if network == .tailscale, !peerPorts.isEmpty { tailnet = AlsoOnThisMachine(base: tailnet, ports: peerPorts) }
    var fixed: (host: String, port: Int)?
    var tailnetPort: Int?
    switch network == .tailscale ? listen : network == .loopback ? "auto" : "none" {
    case "none":
      break
    case "auto":
      tailnetPort = port
    case let text?:
      guard let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]) else {
        throw UsageError(description: "--listen takes HOST:PORT, auto or none")
      }
      fixed = (String(text[..<colon]), port)
    case nil:
      guard this != nil else {
        throw UsageError(description: "Tailscale is not connected; pass --listen HOST:PORT, auto or none")
      }
      tailnetPort = port
    }

    var options = WovenServer.Options(
      dataFolder: URL(fileURLWithPath: folder, isDirectory: true), socketPath: socketPath, listen: fixed,
      appVersion: appVersion, machineName: name ?? this?.name ?? localHostName(), tailnet: tailnet,
      runtimes: standardRuntimes(dataFolder: URL(fileURLWithPath: folder, isDirectory: true)) + (standIn ? [StandInRuntime()] : []),
      foldersRoot: foldersRoot)
    options.tailnetPort = tailnetPort
    options.instance = instance
    options.offersStandIn = standIn
    options.learnsRuntimeOptions = true
    options.sshRoute = sshHost.map { ($0, sshUser) }
    options.harnessHome = FileManager.default.homeDirectoryForCurrentUser
    // Only a release server sends usage statistics: never a debug build or a development instance.
    #if !DEBUG
    let release = appVersion.split(separator: ".", omittingEmptySubsequences: false)
    options.sendsAnalytics = instance == nil && release.count == 3 && release.allSatisfy { UInt16($0) != nil }
    #endif
    let server = try await WovenServer.start(options)
    // Which machine this data folder is, for a Mac reaching it over SSH to
    // check it has the machine it means before changing anything.
    try Data((server.machineID + "\n").utf8).write(to: options.dataFolder.appendingPathComponent("machine-id"), options: .atomic)
    let address = await server.address
    FileHandle.standardOutput.write(Data(("woven-server: machine \(server.machineID) on \(socketPath ?? "no socket")"
          + (address.map { ", \($0.host):\($0.port)" } ?? "") + "\n").utf8))

    // Sparkle may install on quit, without a new window to notice the update.
    // Both paths ask this same server to restart through its service manager.
    let update = installedVersion.map { read in
      Task {
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(30)) } catch { return }
          if let version = read(), version != server.hello.appVersion {
            _ = try? await server.control.request(.restart)
          }
        }
      }
    }
    // Whichever comes first. Not a task group: that would wait for the other,
    // and neither ends when cancelled.
    let removed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
      let once = Mutex<CheckedContinuation<Bool, Never>?>(continuation)
      Task { await signalled([SIGINT, SIGTERM]); once.withLock { $0.take() }?.resume(returning: false) }
      Task { await server.waitUntilRemoved(); once.withLock { $0.take() }?.resume(returning: true) }
    }
    update?.cancel()
    await server.stop()
    if removed {
      FileHandle.standardError.write(Data("woven-server: another machine removed this one; the next start begins afresh.\n".utf8))
      return removedStatus
    }
    return 0
  }

  enum Network { case none, loopback, tailscale }

  /// Which network the server joins. `asked` is whether it was told where to listen.
  static func network(_ option: String?, instance: String?, asked: Bool) throws -> Network {
    switch option {
    case "none": return .none
    #if DEBUG
    // Anything on this machine may connect, so never a server with the
    // person's own data, and not in a release at all.
    case "loopback":
      guard instance != nil else { throw UsageError(description: "--tailnet loopback needs --instance") }
      return .loopback
    case nil: return asked ? .tailscale : .none
    #else
    case nil: return .tailscale
    #endif
    default: throw UsageError(description: "--tailnet takes none, or loopback in a debug build")
    }
  }

  /// Waits for the first of these signals, which no longer end the process.
  private static func signalled(_ numbers: [Int32]) async {
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    let sources = numbers.map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler { continuation.finish() }
      source.resume()
      return source
    }
    for await _ in stream {}
    withExtendedLifetime(sources) {}
  }
}

/// This machine's host name without a domain. Never waits on the network,
/// as `ProcessInfo.hostName` can under launchd.
private func localHostName() -> String {
  var buffer = [CChar](repeating: 0, count: 256)
  guard gethostname(&buffer, buffer.count) == 0 else { return "Woven machine" }
  let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  return name.split(separator: ".").first.map(String.init) ?? name
}

/// No tailnet: nobody may connect from the network and there is nobody to find.
private struct NoTailnet: Tailnet {
  struct Alone: Error {}
  func caller(at address: String) async -> String? { nil }
  func machines() async throws -> [TailnetMachine] { [] }
  func thisMachine() async throws -> TailnetMachine { throw Alone() }
}

/// Stands in for the tailnet on this machine's loopback, for development
/// (`--tailnet loopback`). It never asks Tailscale.
struct LoopbackTailnet: Tailnet {
  static let host = "127.0.0.1"
  let port: Int
  let peerPorts: [Int]

  func caller(at address: String) async -> String? { address == Self.host ? "loopback" : nil }
  func machines() async throws -> [TailnetMachine] {
    peerPorts.map { TailnetMachine(name: "loopback-\($0)", host: Self.host, port: $0) }
  }
  func thisMachine() async throws -> TailnetMachine { TailnetMachine(name: "loopback", host: Self.host, port: port) }
  func machinesToAdd() async throws -> [MachineToAdd] { [] }
}

/// The tailnet, plus servers of other development instances on this machine's
/// own address (`--peer-port`).
private struct AlsoOnThisMachine: Tailnet {
  let base: any Tailnet
  let ports: [Int]

  func caller(at address: String) async -> String? { await base.caller(at: address) }
  func thisMachine() async throws -> TailnetMachine { try await base.thisMachine() }
  func machinesToAdd() async throws -> [MachineToAdd] { try await base.machinesToAdd() }

  func machines() async throws -> [TailnetMachine] {
    let others = (try? await base.machines()) ?? []
    // Asked each time: Tailscale may have connected since the server started.
    guard let this = try? await base.thisMachine() else { return others }
    return others + ports.map { TailnetMachine(name: "\(this.name)-\($0)", host: this.host, port: $0) }
  }
}
