import Foundation
import NIOHTTP1
import Synchronization
import WovenLibrary
import WovenProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// A cloud workspace's link: how the person's machines and a cloud workspace
// Woven Matter hosts on boat reach each other without the workspace joining
// their tailnet. The workspace's server listens on one port that boat
// publishes over HTTPS. Nothing listens on the person's machines: each Mac
// dials out, for its own pulls (`peer`), for its UI (`ui`), and once more for
// the workspace's pulls and tools (`reverse`), a connection the Mac serves as
// if the workspace had dialed it. Every connection proves both ends hold the
// workspace's link key, which only the person's machines and the workspace
// have; that proof is the boundary here, as the tailnet is everywhere else.
// See docs/CLOUD.md.

/// Opens a WebSocket over TLS to `url` with `headers` added and returns it
/// with the headers of the server's `101` reply, their names lowercased. The
/// Mac app gives its own, the one its UI connects with.
public typealias LinkDialer = @Sendable (_ url: URL, _ headers: [String: String]) async throws
  -> (transport: any MessageTransport, reply: [String: String])

/// The headers that prove a connection to a cloud workspace's link, and its reply.
enum CloudLinkProof {
  /// What a connection is for.
  enum Role: String, Sendable {
    /// A machine pulling from the workspace and calling it, as it does any peer.
    case peer
    /// A machine's UI.
    case ui
    /// A machine offering itself for the workspace to pull from and call.
    case reverse
  }

  static let roleHeader = "Woven-Link-Role"
  static let machineHeader = "Woven-Link-Machine"
  static let timeHeader = "Woven-Link-Time"
  static let nonceHeader = "Woven-Link-Nonce"
  static let proofHeader = "Woven-Link-Proof"
  static let replyHeader = "Woven-Link-Reply"
  /// How far a proof's time may be from the workspace's clock.
  static let window: TimeInterval = 120

  /// The headers for a connection from `machine` for `role`, and the reply
  /// the workspace must give.
  static func headers(key: Data, role: Role, machine: String, now: Date = Date()) -> (headers: [String: String], reply: String) {
    let time = String(Int(now.timeIntervalSince1970))
    let nonce = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    let proof = Data(code(key, signed(role: role.rawValue, machine: machine, time: time, nonce: nonce))).base64EncodedString()
    return ([roleHeader: role.rawValue, machineHeader: machine, timeHeader: time, nonceHeader: nonce, proofHeader: proof],
            reply(key: key, proof: proof))
  }

  /// The reply to a proof: bound to it, so it cannot be replayed for another.
  static func reply(key: Data, proof: String) -> String {
    Data(code(key, "woven-link-reply\n" + proof)).base64EncodedString()
  }

  /// Whether `answered` is the reply to `proof`, compared in constant time.
  static func isReply(_ answered: String?, key: Data, proof: String) -> Bool {
    guard let answered, let bytes = Data(base64Encoded: answered) else { return false }
    return HMAC<SHA256>.isValidAuthenticationCode(bytes, authenticating: Data(("woven-link-reply\n" + proof).utf8),
                                                  using: SymmetricKey(data: key))
  }

  static func signed(role: String, machine: String, time: String, nonce: String) -> String {
    "woven-link\n\(role)\n\(machine)\n\(time)\n\(nonce)"
  }

  static func code(_ key: Data, _ text: String) -> HMAC<SHA256>.MAC {
    HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key))
  }

  /// Letters, digits and `-`, at most 64: a machine id or a nonce.
  static func isPlain(_ text: String) -> Bool {
    !text.isEmpty && text.count <= 64 && LinuxInstall.isPlain(text, extra: "-")
  }
}

/// Checks the proofs that reach a cloud workspace. The code is checked first,
/// in constant time, and only then is the nonce looked up and kept, so a
/// caller without the key can never fill the nonces kept.
final class CloudLinkGate: Sendable {
  struct Admitted: Sendable, Equatable {
    var role: CloudLinkProof.Role
    var machine: String
    var reply: String
  }

  /// The most nonces kept: far more than the person's machines use in a window.
  static let maximumNonces = 50_000
  private let key: Data
  private let nonces = Mutex<[String: Date]>([:])

  init(key: Data) {
    self.key = key
  }

  func admit(_ headers: HTTPHeaders, now: Date = Date()) -> Admitted? {
    func one(_ name: String) -> String? {
      let values = headers[name]
      return values.count == 1 ? values[0].trimmingCharacters(in: .whitespaces) : nil
    }
    guard let roleText = one(CloudLinkProof.roleHeader), let role = CloudLinkProof.Role(rawValue: roleText),
          let machine = one(CloudLinkProof.machineHeader), CloudLinkProof.isPlain(machine),
          let time = one(CloudLinkProof.timeHeader), let seconds = Int(time),
          let nonce = one(CloudLinkProof.nonceHeader), nonce.count >= 16, CloudLinkProof.isPlain(nonce),
          let proof = one(CloudLinkProof.proofHeader), let code = Data(base64Encoded: proof) else { return nil }
    let signed = CloudLinkProof.signed(role: role.rawValue, machine: machine, time: time, nonce: nonce)
    guard HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Data(signed.utf8), using: SymmetricKey(data: key)) else {
      return nil
    }
    let at = Date(timeIntervalSince1970: TimeInterval(seconds))
    guard abs(at.timeIntervalSince(now)) <= CloudLinkProof.window else { return nil }
    // Kept until its time is past the window either way, so it is never taken twice.
    let fresh = nonces.withLock { kept in
      if kept.count >= Self.maximumNonces { kept = kept.filter { $0.value > now } }
      guard kept[nonce] == nil, kept.count < Self.maximumNonces else { return false }
      kept[nonce] = at.addingTimeInterval(CloudLinkProof.window)
      return true
    }
    guard fresh else { return nil }
    return Admitted(role: role, machine: machine, reply: CloudLinkProof.reply(key: key, proof: proof))
  }
}

/// A cloud workspace's network: its link, and the person's machines that have
/// reached it over the link since it started. It is on no tailnet, so no
/// address names a caller; callers are admitted by their proofs (`admit`).
/// It reaches a machine through that machine's last `reverse` connection.
public final class CloudLinkHost: Tailnet, Sendable {
  /// Where the link listens; boat publishes this port.
  public let listen: (host: String, port: Int)
  let gate: CloudLinkGate

  private struct State {
    /// The machines seen since start, in the order first seen. Listed until
    /// the server stops, so a link is never dropped while a machine reconnects.
    var seen: [String] = []
    /// Each machine's newest `reverse` connection, before a link takes it.
    var parked: [String: any MessageTransport] = [:]
    /// The one a link has taken.
    var taken: [String: any MessageTransport] = [:]
    var arrived: (@Sendable () async -> Void)?
  }

  private let state = Mutex(State())

  /// Reads the link key from `keyFile`: at least 32 bytes in base64.
  public convenience init(keyFile: URL, listen: (host: String, port: Int)) throws {
    let text = (try? String(contentsOf: keyFile, encoding: .utf8)) ?? ""
    guard let key = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)), key.count >= 32 else {
      throw ProtocolError(.failed, "No cloud link key in \(keyFile.path).")
    }
    self.init(key: key, listen: listen)
  }

  init(key: Data, listen: (host: String, port: Int)) {
    self.listen = listen
    gate = CloudLinkGate(key: key)
  }

  /// Called whenever a machine offers a new `reverse` connection: the
  /// server's links try again at once, so it is taken before the machine
  /// gives up waiting for a hello.
  func whenArrived(_ action: @escaping @Sendable () async -> Void) {
    state.withLock { $0.arrived = action }
  }

  /// The listener's admission: who the caller is, as `caller(of:)` reads it.
  func admit(_ headers: HTTPHeaders) -> Admission? {
    guard let admitted = gate.admit(headers) else { return nil }
    var reply = HTTPHeaders()
    reply.add(name: CloudLinkProof.replyHeader, value: admitted.reply)
    return Admission(caller: admitted.role.rawValue + " " + admitted.machine, reply: reply)
  }

  /// The role and machine of an admitted caller.
  static func caller(of name: String) -> (role: CloudLinkProof.Role, machine: String)? {
    let parts = name.split(separator: " ")
    guard parts.count == 2, let role = CloudLinkProof.Role(rawValue: String(parts[0])) else { return nil }
    return (role, String(parts[1]))
  }

  /// Keeps a machine's new `reverse` connection for the next link to it. Its
  /// earlier one is closed: the machine dials again only once it has lost it.
  func arrive(_ transport: any MessageTransport, from machine: String) {
    let (earlier, arrived) = state.withLock { state in
      let earlier = [state.parked.removeValue(forKey: machine), state.taken.removeValue(forKey: machine)].compactMap { $0 }
      if !state.seen.contains(machine) { state.seen.append(machine) }
      state.parked[machine] = transport
      return (earlier, state.arrived)
    }
    for transport in earlier { transport.close() }
    if let arrived { Task { await arrived() } }
  }

  public func caller(at address: String) async -> String? { nil }

  public func thisMachine() async throws -> TailnetMachine {
    throw ProtocolError(.failed, "A cloud workspace is on no tailnet.")
  }

  public func machinesToAdd() async throws -> [MachineToAdd] { [] }

  public func machines() async throws -> [TailnetMachine] {
    state.withLock { $0.seen }.map { TailnetMachine(name: $0, host: "link", port: 0, link: $0) }
  }

  public func connect(to machine: TailnetMachine) async throws -> any MessageTransport {
    let taken: (any MessageTransport)? = state.withLock { state in
      guard let id = machine.link, let transport = state.parked.removeValue(forKey: id) else { return nil }
      state.taken[id] = transport
      return transport
    }
    guard let taken else { throw ProtocolError(.ownerUnreachable, "\(machine.name) has no connection open to this workspace now.") }
    return taken
  }
}

/// A Mac's network: its tailnet, plus the cloud workspaces whose links it
/// holds (sealed secrets, by boat machine id). A link is reached by dialing
/// it, never by address. While the tailnet cannot be asked, the machines it
/// last listed stay listed, as they do without any link.
final class CloudLinkNetwork: Tailnet, Sendable {
  let base: any Tailnet
  let secrets: Secrets
  let dial: LinkDialer
  /// This machine's id, which every proof it makes names.
  let machineID: String
  private let lastListed = Mutex<[TailnetMachine]?>(nil)

  init(base: any Tailnet, secrets: Secrets, dial: @escaping LinkDialer, machineID: String) {
    self.base = base
    self.secrets = secrets
    self.dial = dial
    self.machineID = machineID
  }

  func caller(at address: String) async -> String? { await base.caller(at: address) }
  func thisMachine() async throws -> TailnetMachine { try await base.thisMachine() }
  func machinesToAdd() async throws -> [MachineToAdd] { try await base.machinesToAdd() }

  func machines() async throws -> [TailnetMachine] {
    let links = (try? await secrets.cloudLinks()) ?? [:]
    var listed: [TailnetMachine]
    do {
      listed = try await base.machines()
      lastListed.withLock { $0 = listed }
    } catch {
      guard !links.isEmpty else { throw error }
      listed = lastListed.withLock { $0 } ?? []
    }
    for (sandbox, link) in links.sorted(by: { $0.key < $1.key }) {
      guard let url = URL(string: link.url), let host = url.host else { continue }
      listed.append(TailnetMachine(name: Self.name(of: sandbox), host: host,
                                   port: url.port ?? (url.scheme == "wss" ? 443 : 80), link: sandbox))
    }
    return listed
  }

  func connect(to machine: TailnetMachine) async throws -> any MessageTransport {
    guard let sandbox = machine.link else { return try await base.connect(to: machine) }
    return try await open(sandbox, role: .peer)
  }

  /// Dials a workspace's link for `role` and checks its reply before anything
  /// is sent: whatever answers without the key never reaches this server.
  func open(_ sandbox: String, role: CloudLinkProof.Role) async throws -> any MessageTransport {
    guard let link = try await secrets.cloudLinks()[sandbox], let url = URL(string: link.url) else {
      throw ProtocolError(.notFound, "This machine holds no link to cloud workspace \(sandbox).")
    }
    let (headers, _) = CloudLinkProof.headers(key: link.key, role: role, machine: machineID)
    let (transport, reply) = try await dial(url, headers)
    guard CloudLinkProof.isReply(reply[CloudLinkProof.replyHeader.lowercased()], key: link.key,
                                 proof: headers[CloudLinkProof.proofHeader] ?? "") else {
      transport.close()
      throw ProtocolError(.refused, "Cloud workspace \(sandbox) did not prove it holds its link key.")
    }
    return transport
  }

  /// What this machine's UI dials a workspace with: the address, the headers
  /// and the reply to expect. Good once, for `CloudLinkProof.window`.
  func pass(for sandbox: String) async throws -> CloudLinkPass {
    guard let link = try await secrets.cloudLinks()[sandbox] else {
      throw ProtocolError(.notFound, "This Mac holds no link to cloud workspace \(sandbox).")
    }
    let (headers, reply) = CloudLinkProof.headers(key: link.key, role: .ui, machine: machineID)
    return CloudLinkPass(url: link.url, headers: headers, replyHeader: CloudLinkProof.replyHeader, replyValue: reply)
  }

  /// The name a workspace's link has among the tailnet's machines.
  static func name(of sandbox: String) -> String { "cloud-" + sandbox }
}

/// Keeps one `reverse` connection open to each cloud workspace this Mac
/// holds a link to, and serves it as if the workspace had dialed in, so the
/// workspace pulls from this Mac and its tools reach it. A lost one is
/// dialed again with backoff; links are looked for every 30 seconds and on `nudge`.
actor CloudLinkReverse {
  typealias Serve = @Sendable (_ transport: any MessageTransport, _ name: String) async -> Void
  private let network: CloudLinkNetwork
  private var serve: Serve?
  private var loops: [String: Task<Void, Never>] = [:]
  private var watcher: Task<Void, Never>?

  init(network: CloudLinkNetwork) {
    self.network = network
  }

  func start(serve: @escaping Serve) {
    guard watcher == nil else { return }
    self.serve = serve
    watcher = Task { [weak self] in
      while !Task.isCancelled {
        await self?.reconcile()
        try? await Task.sleep(for: .seconds(30))
      }
    }
  }

  /// Looks for new and removed links now.
  func nudge() async {
    await reconcile()
  }

  func stop() {
    watcher?.cancel()
    watcher = nil
    for loop in loops.values { loop.cancel() }
    loops.removeAll()
  }

  private func reconcile() async {
    guard let serve, watcher != nil else { return }
    // Stopped while the links were read: start nothing.
    guard let links = try? await network.secrets.cloudLinks(), watcher != nil else { return }
    for (sandbox, loop) in loops where links[sandbox] == nil {
      loop.cancel()
      loops[sandbox] = nil
    }
    for sandbox in links.keys where loops[sandbox] == nil {
      loops[sandbox] = Task { [network] in
        var delay = Duration.seconds(1)
        while !Task.isCancelled {
          let began = ContinuousClock.now
          if let transport = try? await network.open(sandbox, role: .reverse) {
            await withTaskCancellationHandler {
              await serve(transport, CloudLinkNetwork.name(of: sandbox))
            } onCancel: {
              transport.close()
            }
            if ContinuousClock.now - began > .seconds(30) { delay = .seconds(1) }
          }
          try? await Task.sleep(for: delay)
          delay = min(delay * 2, .seconds(30))
        }
      }
    }
  }
}

/// Dials a `ws://` link with the server's own WebSocket client: for tests and
/// for a workspace run on this machine. A `wss://` one needs `LinkDialer`.
let plainLinkDialer: LinkDialer = { url, headers in
  guard url.scheme == "ws", let host = url.host else {
    throw ProtocolError(.failed, "This server cannot dial \(url.scheme ?? "this") links.")
  }
  return try await openWebSocket(.tcp(host: host, port: url.port ?? 80), host: host, headers: headers)
}
