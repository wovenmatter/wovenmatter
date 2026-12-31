#if os(macOS)
import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import WovenProtocol

/// The Tailscale running on this Mac, asked over its own local API as
/// Tailscale's separate command line asks it.
///
/// No Tailscale program is started. The one inside Tailscale.app can save and
/// remove VPN configurations as it starts, even to read the status, and can
/// leave Tailscale disconnected; and what `/usr/local/bin/tailscale` is, a
/// link to it, a script that runs it or another build, cannot be told for sure.
///
/// Where Tailscale listens, and the password it asks for, is found where each
/// kind of Tailscale puts it (its `safesocket` package):
///
/// - **App Store**: its network extension, a process of this account, holds
///   open a file named `sameuserproof-PORT-PASSWORD`.
/// - **Standalone**: `/Library/Tailscale/ipnport` is a link that names the port.
///   `sameuserproof-ro-PORT` holds a password that can only read, and
///   `sameuserproof-PORT` one that can also write, for administrators.
///   Releases without the first are asked with the second.
/// - **`tailscaled`**: a Unix socket, without a password.
///
/// A password goes to no one but Tailscale: only to `127.0.0.1`, never through
/// a proxy or after a redirect, and into no log or error.
struct TailscaleLocalAPI: Sendable {
  struct Endpoint: Sendable, Equatable {
    var address: SocketAddress
    var password: String?
  }

  /// Nothing listens there: the next place is tried.
  private struct NothingListens: Error {}

  /// The most of an answer that is read: far more than any tailnet's status.
  static let largestAnswer = 32 << 20

  var folder = "/Library/Tailscale"
  var socket = "/var/run/tailscaled.socket"
  /// Who must own what the standalone app and `tailscaled` put there.
  var owner: uid_t = 0
  /// The files that Tailscale's App Store extension holds open.
  var extensionFiles: @Sendable () -> [String] = Self.openExtensionFiles
  var timeout = Duration.seconds(5)

  func ask(_ query: TailscaleQuery) async throws -> Data {
    for endpoint in endpoints() {
      do { return try await get(query, from: endpoint) } catch is NothingListens { continue }
    }
    throw TailscaleTailnet.Unavailable(description: "Tailscale is not running, or does not let this account read its status.")
  }

  /// Where Tailscale may listen, in the order Tailscale's command line looks.
  func endpoints() -> [Endpoint] {
    [extensionFiles().lazy.compactMap(Self.appStore).first, standalone(), daemon()].compactMap(\.self)
  }

  // MARK: Where it listens

  static func appStore(_ path: String) -> Endpoint? {
    guard let match = path.wholeMatch(of: /.*\.tailscale\.ipn\.macos\/sameuserproof-([0-9]+)-([0-9a-f]+)/) else { return nil }
    return loopback(port: match.1, password: String(match.2))
  }

  private func standalone() -> Endpoint? {
    // Only what the owner alone can change is believed: anyone else who could
    // name the port could answer who a caller is.
    guard let directory = Self.information(folder), directory.st_mode & S_IFMT == S_IFDIR, isOwners(directory),
          let link = Self.information(folder + "/ipnport"), link.st_mode & S_IFMT == S_IFLNK, link.st_uid == owner,
          let port = try? FileManager.default.destinationOfSymbolicLink(atPath: folder + "/ipnport"),
          let password = password("sameuserproof-ro-" + port) ?? password("sameuserproof-" + port) else { return nil }
    return Self.loopback(port: port, password: password)
  }

  private func daemon() -> Endpoint? {
    guard let found = Self.information(socket), found.st_mode & S_IFMT == S_IFSOCK, found.st_uid == owner,
          let address = try? SocketAddress(unixDomainSocketPath: socket) else { return nil }
    return Endpoint(address: address, password: nil)
  }

  private func password(_ name: String) -> String? {
    guard !name.contains("/") else { return nil }
    let file = open(folder + "/" + name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { return nil }
    defer { close(file) }
    var found = stat()
    guard fstat(file, &found) == 0, found.st_mode & S_IFMT == S_IFREG, isOwners(found) else { return nil }
    var bytes = [UInt8](repeating: 0, count: 256)
    let count = read(file, &bytes, bytes.count)
    guard count > 0, count < bytes.count else { return nil }
    let password = String(decoding: bytes.prefix(count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return password.isEmpty ? nil : password
  }

  private func isOwners(_ found: stat) -> Bool {
    found.st_uid == owner && found.st_mode & (S_IWGRP | S_IWOTH) == 0
  }

  private static func information(_ path: String) -> stat? {
    var found = stat()
    return lstat(path, &found) == 0 ? found : nil
  }

  private static func loopback(port: some StringProtocol, password: String) -> Endpoint? {
    guard let port = UInt16(port), port > 0,
          let address = try? SocketAddress(ipAddress: "127.0.0.1", port: Int(port)) else { return nil }
    return Endpoint(address: address, password: password)
  }

  /// Read from the system, without opening the files or starting `lsof`.
  @Sendable static func openExtensionFiles() -> [String] {
    let size = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
    guard size > 0 else { return [] }
    // Room for processes started since.
    var processes = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.stride + 64)
    let listed = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &processes, Int32(processes.count * MemoryLayout<pid_t>.stride))
    guard listed > 0 else { return [] }
    return processes.prefix(Int(listed) / MemoryLayout<pid_t>.stride).filter { process in
      var name = [CChar](repeating: 0, count: 64)
      return process > 0 && proc_name(process, &name, UInt32(name.count)) > 0 && string(name) == "IPNExtension"
    }.flatMap(openFiles)
  }

  static func openFiles(of process: pid_t) -> [String] {
    let size = proc_pidinfo(process, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return [] }
    var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride)
    let listed = proc_pidinfo(process, PROC_PIDLISTFDS, 0, &files, Int32(files.count * MemoryLayout<proc_fdinfo>.stride))
    guard listed > 0 else { return [] }
    return files.prefix(Int(listed) / MemoryLayout<proc_fdinfo>.stride).compactMap { file in
      guard file.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
      var found = vnode_fdinfowithpath()
      let expected = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
      guard proc_pidfdinfo(process, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &found, expected) == expected else { return nil }
      return withUnsafeBytes(of: &found.pvip.vip_path) { string($0.bindMemory(to: CChar.self)) }
    }
  }

  private static func string(_ characters: some Sequence<CChar>) -> String {
    String(decoding: characters.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  // MARK: Asking it

  private func get(_ query: TailscaleQuery, from endpoint: Endpoint) async throws -> Data {
    typealias Connection = NIOAsyncChannel<NIOHTTPClientResponseFull, HTTPClientRequestPart>
    let connection: Connection
    do {
      connection = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .connectTimeout(.seconds(1))
        .connect(to: endpoint.address) { channel in
          channel.eventLoop.makeCompletedFuture {
            try channel.pipeline.syncOperations.addHTTPClientHandlers()
            try channel.pipeline.syncOperations.addHandler(NIOHTTPClientResponseAggregator(maxContentLength: Self.largestAnswer))
            return try Connection(wrappingChannelSynchronously: channel)
          }
        }
    } catch {
      throw NothingListens()
    }
    let channel = connection.channel
    let deadline = channel.eventLoop.scheduleTask(in: .nanoseconds(Int64(timeout / .nanoseconds(1)))) { channel.close(promise: nil) }
    defer { deadline.cancel() }
    var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: Self.path(query))
    head.headers.add(name: "Host", value: "local-tailscaled.sock")
    head.headers.add(name: "Connection", value: "close")
    if let password = endpoint.password {
      head.headers.add(name: "Authorization", value: "Basic " + Data(":\(password)".utf8).base64EncodedString())
    }
    let answer: NIOHTTPClientResponseFull?
    do {
      answer = try await connection.executeThenClose { [head] inbound, outbound in
        try await outbound.write(.head(head))
        try await outbound.write(.end(nil))
        return try await inbound.first { _ in true }
      }
    } catch {
      throw TailscaleTailnet.Unavailable(description: "Tailscale did not answer.")
    }
    guard let answer else { throw TailscaleTailnet.Unavailable(description: "Tailscale did not answer.") }
    if case .whois = query, answer.head.status == .notFound { throw TailscaleRequests.NoMatch() }
    // Anything else is no answer, a redirect included.
    guard answer.head.status == .ok, let body = answer.body else {
      throw TailscaleTailnet.Unavailable(description: "Tailscale refused to report its status (\(answer.head.status.code)).")
    }
    return Data(body.readableBytesView)
  }

  private static func path(_ query: TailscaleQuery) -> String {
    switch query {
    case .status: return "/localapi/v0/status"
    case .whois(let address):
      let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF.:")
      return "/localapi/v0/whois?addr=" + (address.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }
  }
}
#endif
