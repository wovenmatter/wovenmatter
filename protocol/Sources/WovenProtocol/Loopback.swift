import Foundation

/// Whether `host` names a machine's own loopback: `localhost`, a name under
/// `.localhost`, an address starting `127.`, or `::1`, with or without
/// brackets. A browser tab bound to another machine sends these to that
/// machine (ARCHITECTURE: the in-app browser's loopback).
public func isLoopbackHost(_ host: String) -> Bool {
  var host = host.lowercased()
  if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
  if host.hasSuffix(".") { host.removeLast() }
  if host == "localhost" || host.hasSuffix(".localhost") { return true }
  var v4 = in_addr()
  if inet_pton(AF_INET, host, &v4) == 1 { return UInt32(bigEndian: v4.s_addr) >> 24 == 127 }
  var v6 = in6_addr()
  guard inet_pton(AF_INET6, host, &v6) == 1 else { return false }
  return withUnsafeBytes(of: &v6) { $0.dropLast().allSatisfy { $0 == 0 } && $0.last == 1 }
}

/// Whether the page itself uses the tab's localhost destination. A link
/// or redirect parameter in an external URL does not change its host.
public func isLoopbackPage(_ address: String) -> Bool {
  guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
        scheme == "http" || scheme == "https", let host = url.host else { return false }
  return isLoopbackHost(host)
}

/// The UI asks its own server for the local proxy that carries a browser
/// tab's loopback traffic to `machineID`'s own loopback.
public struct LoopbackProxy: Request {
  public static let method = "loopback.proxy"
  public typealias Reply = LoopbackProxyPort
  public var machineID: String

  public init(machineID: String) {
    self.machineID = machineID
  }
}

/// Where the proxy listens: a SOCKS5 proxy on `127.0.0.1` at `port`.
public struct LoopbackProxyPort: Codable, Sendable, Hashable {
  public var port: Int

  public init(port: Int) {
    self.port = port
  }
}

/// A server asks another machine's server to connect to that machine's own
/// loopback: `host` is a loopback name (`isLoopbackHost`), and nothing else is
/// reached. The reply names the connection; the events are what it sends,
/// until it closes. The asking server sends at most `LoopbackGrant.window`
/// bytes ahead of what it has granted with `GrantLoopback`.
public struct OpenLoopback: Subscription {
  public static let method = "loopback.open"
  public typealias Reply = LoopbackOpened
  public typealias Event = LoopbackBytes
  public var host: String
  public var port: Int

  public init(host: String, port: Int) {
    self.host = host
    self.port = port
  }
}

public struct LoopbackOpened: Codable, Sendable, Hashable {
  public var connection: String

  public init(connection: String) {
    self.connection = connection
  }
}

public struct LoopbackBytes: Codable, Sendable, Hashable {
  public var data: Data

  public init(data: Data) {
    self.data = data
  }
}

/// Bytes for a loopback connection to send, in order: the reply comes once
/// they are handed to it.
public struct WriteLoopback: Request {
  public static let method = "loopback.write"
  public typealias Reply = Done
  public var connection: String
  public var data: Data

  public init(connection: String, data: Data) {
    self.connection = connection
    self.data = data
  }
}

/// The asking side has passed on `count` more bytes of a loopback connection,
/// so that many more may be sent.
public struct GrantLoopback: Request {
  public static let method = "loopback.grant"
  public typealias Reply = Done
  public var connection: String
  public var count: Int

  public init(connection: String, count: Int) {
    self.connection = connection
    self.count = count
  }
}

public enum LoopbackGrant {
  /// How many bytes a loopback connection sends before the first grant.
  public static let window = 4 << 20
  /// How many bytes the asking side passes on before it grants them back.
  public static let step = 512 << 10
}
