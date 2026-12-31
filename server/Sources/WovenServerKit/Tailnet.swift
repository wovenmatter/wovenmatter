import Foundation
import NIOCore
import Synchronization
import WovenProtocol
#if canImport(Glibc)
import Glibc
#endif

/// A machine of the tailnet that may run a Woven server.
public struct TailnetMachine: Sendable, Hashable {
  public var name: String
  public var host: String
  public var port: Int

  public init(name: String, host: String, port: Int = wovenPort) {
    self.name = name
    self.host = host
    self.port = port
  }
}

/// What the server asks of the network. Tailscale is the security boundary:
/// this decides who may connect, and which machines to try.
public protocol Tailnet: Sendable {
  /// The tailnet name of the machine calling from `address`, or nil when it
  /// is not a machine of this tailnet (including one shared in from another).
  func caller(at address: String) async -> String?
  /// The other machines of the tailnet, to try for a Woven server.
  func machines() async throws -> [TailnetMachine]
  /// This machine on the tailnet: its name and the address to listen on.
  func thisMachine() async throws -> TailnetMachine
  /// The other machines of the tailnet that are online now, for adding a device.
  func machinesToAdd() async throws -> [MachineToAdd]
}

extension Tailnet {
  public func machinesToAdd() async throws -> [MachineToAdd] {
    try await machines().map { MachineToAdd(name: $0.name, address: $0.host, platform: .linux) }
  }
}

/// A tailnet for tests: callers from listed addresses are let in, and the
/// machine list and this machine's own address are whatever the test sets.
public final class StandInTailnet: Tailnet {
  public struct Disconnected: Error {}

  private let state: Mutex<(allowed: Set<String>, machines: [TailnetMachine], this: TailnetMachine?)>

  public init(this: TailnetMachine? = TailnetMachine(name: "stand-in", host: "127.0.0.1", port: 0),
              allowed: Set<String> = ["127.0.0.1", "::1"]) {
    state = Mutex((allowed, [], this))
  }

  public func setMachines(_ machines: [TailnetMachine]) {
    state.withLock { $0.machines = machines }
  }

  /// This machine as Tailscale gives it now; nil is Tailscale disconnected.
  public func setThisMachine(_ machine: TailnetMachine?) {
    state.withLock { $0.this = machine }
  }

  public func caller(at address: String) async -> String? {
    state.withLock { $0.allowed.contains(address) } ? address : nil
  }

  public func machines() async throws -> [TailnetMachine] {
    state.withLock { $0.machines }
  }

  public func thisMachine() async throws -> TailnetMachine {
    guard let this = state.withLock({ $0.this }) else { throw Disconnected() }
    return this
  }
}

/// The tailnet as the local Tailscale reports it: through its local API on a
/// Mac (`TailscaleLocalAPI`), and its command line on Linux.
///
/// The server looks at the tailnet again and again, for as long as it runs,
/// so a look that finds nothing new asks nothing. This machine's own
/// network addresses are read first, which costs nothing: while none is one
/// Tailscale gives out, Tailscale is not connected (or not installed) and is
/// not asked; and while the address it last gave is still this machine's,
/// this machine is not asked for again. What is asked goes through
/// `TailscaleRequests`, which keeps many callers from becoming many requests.
public final class TailscaleTailnet: Tailnet {
  public struct Unavailable: Error, CustomStringConvertible {
    public let description: String
  }

  /// The port tried on each machine: the one this server listens on, so a
  /// development instance finds only development instances.
  public let port: Int
  /// This machine's network addresses now; nil when they cannot be read.
  private let addresses: @Sendable () -> [String]?
  private let requests: TailscaleRequests
  /// This machine as Tailscale last gave it.
  private let known = Mutex<TailnetMachine?>(nil)

  public convenience init(port: Int = wovenPort) {
    #if os(macOS)
    let ask = TailscaleLocalAPI().ask
    #else
    let ask = Self.tailscale
    #endif
    self.init(port: port, addresses: Self.ownAddresses, requests: TailscaleRequests(ask: ask))
  }

  init(port: Int = wovenPort, addresses: @escaping @Sendable () -> [String]?, requests: TailscaleRequests) {
    self.port = port
    self.addresses = addresses
    self.requests = requests
  }

  public func caller(at address: String) async -> String? {
    guard let status = try? await status(of: connected()),
          let suffix = (status["CurrentTailnet"] as? [String: Any])?["MagicDNSSuffix"] as? String, !suffix.isEmpty,
          let whois = try? await requests.answer(.whois(address)),
          let node = whois["Node"] as? [String: Any],
          let name = node["Name"] as? String else { return nil }
    // A node shared in from another tailnet has a sharer, and a name outside
    // this tailnet's domain.
    let sharer = node["Sharer"] as? Int ?? 0
    guard sharer == 0, name.lowercased().hasSuffix(".\(suffix.lowercased()).") else { return nil }
    return node["ComputedName"] as? String ?? name
  }

  public func machines() async throws -> [TailnetMachine] {
    let status = try await status(of: connected())
    let suffix = ((status["CurrentTailnet"] as? [String: Any])?["MagicDNSSuffix"] as? String ?? "").lowercased()
    let peers = (status["Peer"] as? [String: Any] ?? [:]).values.compactMap { $0 as? [String: Any] }
    return peers.compactMap { peer in
      let os = (peer["OS"] as? String ?? "").lowercased()
      let dns = (peer["DNSName"] as? String ?? "").lowercased()
      guard ["macos", "linux"].contains(os), peer["ShareeNode"] as? Bool != true,
            !suffix.isEmpty, dns.hasSuffix(".\(suffix)."),
            let address = (peer["TailscaleIPs"] as? [String])?.first(where: { !$0.contains(":") }) else { return nil }
      return TailnetMachine(name: peer["HostName"] as? String ?? dns, host: address, port: port)
    }.sorted { $0.name < $1.name }
  }

  public func machinesToAdd() async throws -> [MachineToAdd] {
    let status = try await status(of: connected())
    let peers = (status["Peer"] as? [String: Any] ?? [:]).values.compactMap { $0 as? [String: Any] }
    return peers.compactMap { peer in
      guard peer["Online"] as? Bool == true, peer["ShareeNode"] as? Bool != true,
            let address = (peer["TailscaleIPs"] as? [String])?.first(where: { !$0.contains(":") }) else { return nil }
      let platform: MachinePlatform? = switch (peer["OS"] as? String ?? "").lowercased() {
      case "macos": .mac
      case "linux": .linux
      default: nil
      }
      return MachineToAdd(name: peer["HostName"] as? String ?? address, address: address, platform: platform)
    }.sorted { $0.name < $1.name }
  }

  public func thisMachine() async throws -> TailnetMachine {
    let own = try await connected()
    // The address Tailscale gave is still this machine's: nothing changed.
    if let own, let known = known.withLock({ $0 }), own.contains(known.host) { return known }
    known.withLock { $0 = nil }
    let status = try await status(of: own)
    guard let this = status["Self"] as? [String: Any],
          let address = (this["TailscaleIPs"] as? [String])?.first(where: { !$0.contains(":") }) else {
      throw Unavailable(description: "Tailscale is not connected.")
    }
    let machine = TailnetMachine(name: this["HostName"] as? String ?? address, host: address, port: port)
    known.withLock { $0 = machine }
    return machine
  }

  /// This machine's addresses, nil when they cannot be read. Throws, asking
  /// nothing, while none is one Tailscale gives out.
  private func connected() async throws -> [String]? {
    guard let own = addresses() else { return nil }
    guard own.contains(where: Self.givenByTailscale) else {
      known.withLock { $0 = nil }
      await requests.forgetFailures()
      throw Unavailable(description: "Tailscale is not connected.")
    }
    return own
  }

  /// The status of a Tailscale that is connected, and connects this machine:
  /// one that gives it another address than it has is not believed.
  private func status(of own: [String]?) async throws -> TailscaleReply {
    let status = try await requests.answer(.status)
    let given = (status["Self"] as? [String: Any])?["TailscaleIPs"] as? [String] ?? []
    guard status["BackendState"] as? String == "Running", own.map({ $0.contains(where: given.contains) }) ?? true else {
      throw Unavailable(description: "Tailscale is not connected.")
    }
    return status
  }

  /// The addresses of this machine's network interfaces. Reading them starts nothing.
  static func ownAddresses() -> [String]? {
    (try? System.enumerateDevices())?.compactMap { $0.address?.ipAddress }
  }

  /// Tailscale gives every machine an address from the shared address space:
  /// four numbers, the first 100 and the second from 64 to 127.
  static func givenByTailscale(_ address: String) -> Bool {
    let numbers = address.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
    guard numbers.count == 4, !numbers.contains(nil) else { return false }
    return numbers[0] == 100 && (64...127).contains(numbers[1] ?? 0)
  }

  #if !os(macOS)
  private static let candidates = ["/usr/local/bin/tailscale", "/usr/bin/tailscale"]

  /// Asks through Tailscale's command line.
  @Sendable private static func tailscale(_ query: TailscaleQuery) async throws -> Data {
    let arguments = switch query {
    case .status: ["status", "--json"]
    case .whois(let address): ["whois", "--json", address]
    }
    guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
      throw Unavailable(description: "Tailscale is not installed.")
    }
    return try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global().async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ChildProcess.environment([:])
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
          try process.run()
          // A hung CLI must not hold up discovery or a scheduled takeover forever.
          let timer = Task {
            try await Task.sleep(for: .seconds(10))
            if process.isRunning { process.terminate() }
            try await Task.sleep(for: .seconds(2))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
          }
          defer { timer.cancel() }
          let data = output.fileHandleForReading.readDataToEndOfFile()
          process.waitUntilExit()
          guard process.terminationStatus == 0 else {
            // It says only that it failed, also for an address of no machine.
            if case .whois = query, process.terminationReason == .exit { throw TailscaleRequests.NoMatch() }
            throw Unavailable(description: "tailscale \(arguments.first ?? "") failed.")
          }
          continuation.resume(returning: data)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }
  #endif
}
