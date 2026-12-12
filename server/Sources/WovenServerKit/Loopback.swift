import Foundation
import NIOCore
import NIOPosix
import Synchronization
import WovenLibrary
import WovenProtocol

/// The in-app browser's loopback (ARCHITECTURE: the in-app browser). A tab
/// bound to another machine sends its loopback traffic to this server's
/// SOCKS5 proxy for that machine, on `127.0.0.1`; each connection is carried
/// over the link to that machine's server, which connects to its own loopback
/// and nothing else.
actor Loopback {
  /// A connection this machine opened to its own loopback for another machine.
  private struct Opened {
    let machineID: String
    let channel: any Channel
    let grants: AsyncStream<Int>.Continuation
  }

  /// This machine's proxy for another machine's loopback.
  private struct Proxy {
    let port: Int
    let channel: any Channel
    let task: Task<Void, Never>
  }

  private let peers: PeerSync
  private var opened: [String: Opened] = [:]
  private var proxies: [String: Proxy] = [:]

  init(peers: PeerSync) {
    self.peers = peers
  }

  func stop() {
    for proxy in proxies.values {
      proxy.channel.close(promise: nil)
      proxy.task.cancel()
    }
    proxies.removeAll()
    for connection in opened.values { connection.channel.close(promise: nil) }
    opened.removeAll()
  }

  // MARK: The machine whose loopback is reached

  /// Connects to this machine's own loopback for `machineID`'s server. The
  /// events are what the connection sends, at most `LoopbackGrant.window`
  /// bytes ahead of what was granted; ending them closes it.
  func open(_ request: OpenLoopback, for machineID: String) async throws
    -> (LoopbackOpened, AsyncThrowingStream<LoopbackBytes, any Error>) {
    guard isLoopbackHost(request.host), (1...65535).contains(request.port) else {
      throw ProtocolError(.refused, "Only this machine's own loopback can be reached.")
    }
    let connection = try await Self.connect(request.host, port: request.port)
    let id = UUID().uuidString.lowercased()
    let (grants, grant) = AsyncStream<Int>.makeStream()
    let (events, continuation) = AsyncThrowingStream<LoopbackBytes, any Error>.makeStream()
    opened[id] = Opened(machineID: machineID, channel: connection.channel, grants: grant)
    let reader = Task { [weak self] in
      do {
        try await connection.executeThenClose { inbound, _ in
          var allowance = LoopbackGrant.window
          var granted = grants.makeAsyncIterator()
          for try await buffer in inbound {
            while allowance <= 0 {
              guard let more = await granted.next() else { return }
              allowance += more
            }
            allowance -= buffer.readableBytes
            continuation.yield(LoopbackBytes(data: Data(buffer.readableBytesView)))
          }
        }
        continuation.finish()
      } catch {
        continuation.finish(throwing: error)
      }
      await self?.closed(id)
    }
    let channel = connection.channel
    continuation.onTermination = { _ in
      reader.cancel()
      grant.finish()
      channel.close(promise: nil)
    }
    return (LoopbackOpened(connection: id), events)
  }

  /// Hands bytes to a connection `open` made for `machineID`, once written.
  func write(_ request: WriteLoopback, for machineID: String) async throws {
    let channel = try connection(request.connection, for: machineID).channel
    try await channel.writeAndFlush(ByteBuffer(bytes: request.data)).get()
  }

  func grant(_ request: GrantLoopback, for machineID: String) throws {
    try connection(request.connection, for: machineID).grants.yield(max(0, request.count))
  }

  private func connection(_ id: String, for machineID: String) throws -> Opened {
    guard let connection = opened[id], connection.machineID == machineID else {
      throw ProtocolError(.notFound, "That loopback connection has closed.")
    }
    return connection
  }

  private func closed(_ id: String) {
    opened[id]?.grants.finish()
    opened[id] = nil
  }

  /// Connects to `host`, a loopback name, on this machine. A name is never
  /// looked up: `localhost` and names under it are `127.0.0.1`, then `::1`.
  private static func connect(_ host: String, port: Int) async throws -> NIOAsyncChannel<ByteBuffer, Never> {
    let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
    var v4 = in_addr(), v6 = in6_addr()
    let addresses = inet_pton(AF_INET, bare, &v4) == 1 ? [bare]
      : inet_pton(AF_INET6, bare, &v6) == 1 ? ["::1"] : ["127.0.0.1", "::1"]
    for address in addresses {
      if let connection = try? await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .connectTimeout(.seconds(5))
        .connect(host: address, port: port, channelInitializer: { channel in
          channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, Never>(wrappingChannelSynchronously: channel) }
        }) {
        return connection
      }
    }
    throw ProtocolError(.failed, "Nothing answers on \(host) port \(port).")
  }

  // MARK: The machine whose browser it is

  /// The port of this machine's proxy for `machineID`'s loopback, started
  /// the first time it is asked for.
  func proxyPort(for machineID: String) async throws -> Int {
    if let proxy = proxies[machineID], proxy.channel.isActive { return proxy.port }
    let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .bind(host: "127.0.0.1", port: 0, childChannelInitializer: { channel in
        channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, Never>(wrappingChannelSynchronously: channel) }
      })
    // Another ask may have started one meanwhile.
    if let proxy = proxies[machineID], proxy.channel.isActive {
      server.channel.close(promise: nil)
      return proxy.port
    }
    guard let port = server.channel.localAddress?.port else {
      server.channel.close(promise: nil)
      throw ProtocolError(.failed, "The browser's proxy could not start.")
    }
    let peers = peers
    let open = OpenConnections()
    let task = Task {
      _ = try? await server.executeThenClose { inbound in
        try await withThrowingDiscardingTaskGroup { group in
          for try await connection in inbound {
            // Chromium keeps far fewer open; more is something else on this machine.
            guard open.count.withLock({ count in
              guard count < Self.maximumConnections else { return false }
              count += 1
              return true
            }) else {
              connection.channel.close(promise: nil)
              continue
            }
            group.addTask {
              await Self.relay(connection, to: machineID, peers: peers)
              open.count.withLock { $0 -= 1 }
            }
          }
        }
      }
    }
    proxies[machineID] = Proxy(port: port, channel: server.channel, task: task)
    return port
  }

  /// The most connections one proxy carries at once.
  static let maximumConnections = 512

  /// One SOCKS5 connection from the browser: a loopback address on
  /// `machineID`, carried there over this server's link to it. One that has
  /// not connected within ten seconds is closed.
  private static func relay(_ connection: NIOAsyncChannel<ByteBuffer, Never>, to machineID: String, peers: PeerSync) async {
    let channel = connection.channel
    let deadline = channel.eventLoop.scheduleTask(in: .seconds(10)) { channel.close(promise: nil) }
    defer { deadline.cancel() }
    try? await connection.executeThenClose { inbound, _ in
      var incoming = SOCKSIncoming(iterator: inbound.makeAsyncIterator())
      guard let (host, port) = try await incoming.request(channel) else { return }
      guard let client = await peers.client(for: machineID) else {
        try await SOCKSIncoming.reply(.unreachable, on: channel)
        return
      }
      let opened: ClientSubscription<OpenLoopback>
      do {
        opened = try await client.subscribe(OpenLoopback(host: host, port: port))
      } catch {
        try await SOCKSIncoming.reply(.refused, on: channel)
        return
      }
      if (try? await SOCKSIncoming.reply(.succeeded, on: channel)) != nil {
        deadline.cancel()
        await carry(opened, over: client, to: channel, from: &incoming)
      }
      try? await client.unsubscribe(opened.id)
    }
  }

  /// Passes bytes both ways until either side closes.
  private static func carry(_ opened: ClientSubscription<OpenLoopback>, over client: Client, to channel: any Channel,
                            from incoming: inout SOCKSIncoming) async {
    let id = opened.reply.connection
    // What the machine sends comes back as events, granted on as the browser takes it.
    let down = Task {
      var passed = 0
      do {
        for try await bytes in opened.events {
          try await channel.writeAndFlush(ByteBuffer(bytes: bytes.data)).get()
          passed += bytes.data.count
          if passed >= LoopbackGrant.step {
            let count = passed
            passed = 0
            Task { _ = try? await client.call(GrantLoopback(connection: id, count: count)) }
          }
        }
      } catch {}
      channel.close(promise: nil)
    }
    do {
      while let chunk = try await incoming.next() {
        _ = try await client.call(WriteLoopback(connection: id, data: Data(chunk.readableBytesView)))
      }
    } catch {}
    down.cancel()
  }
}

/// How many connections a proxy carries now.
private final class OpenConnections: Sendable {
  let count = Mutex(0)
}

/// The browser's side of a SOCKS5 connection (RFC 1928), without
/// authentication: only CONNECT, to a loopback address.
private struct SOCKSIncoming {
  enum Reply: UInt8 {
    case succeeded = 0, notAllowed = 2, unreachable = 3, refused = 5, unsupportedCommand = 7, unsupportedAddress = 8
  }

  var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
  var buffer = ByteBuffer()

  /// Reads until `count` bytes wait; false when the browser stops first.
  private mutating func need(_ count: Int) async throws -> Bool {
    while buffer.readableBytes < count {
      guard var more = try await iterator.next() else { return false }
      buffer.writeBuffer(&more)
    }
    return true
  }

  private mutating func bytes(_ count: Int) async throws -> [UInt8]? {
    try await need(count) ? buffer.readBytes(length: count) : nil
  }

  /// What the browser sends next, after the request.
  mutating func next() async throws -> ByteBuffer? {
    guard buffer.readableBytes == 0 else {
      defer { buffer = ByteBuffer() }
      return buffer
    }
    return try await iterator.next()
  }

  /// The address the browser asks for, once it is a loopback address and
  /// the greeting is answered; nil after a refusal.
  mutating func request(_ channel: any Channel) async throws -> (host: String, port: Int)? {
    guard let greeting = try await bytes(2), greeting[0] == 5,
          let methods = try await bytes(Int(greeting[1])) else { return nil }
    guard methods.contains(0) else {
      try await channel.writeAndFlush(ByteBuffer(bytes: [5, 0xFF])).get()
      return nil
    }
    try await channel.writeAndFlush(ByteBuffer(bytes: [5, 0])).get()
    guard let head = try await bytes(4), head[0] == 5 else { return nil }
    let host: String
    switch head[3] {
    case 1:
      guard let address = try await bytes(4) else { return nil }
      host = address.map(String.init).joined(separator: ".")
    case 3:
      guard let length = try await bytes(1), let name = try await bytes(Int(length[0])) else { return nil }
      host = String(decoding: name, as: UTF8.self)
    case 4:
      guard let address = try await bytes(16) else { return nil }
      host = stride(from: 0, to: 16, by: 2).map { String(UInt16(address[$0]) << 8 | UInt16(address[$0 + 1]), radix: 16) }
        .joined(separator: ":")
    default:
      try await Self.reply(.unsupportedAddress, on: channel)
      return nil
    }
    guard let port = try await bytes(2) else { return nil }
    guard head[1] == 1 else {
      try await Self.reply(.unsupportedCommand, on: channel)
      return nil
    }
    guard isLoopbackHost(host) else {
      try await Self.reply(.notAllowed, on: channel)
      return nil
    }
    return (host, Int(port[0]) << 8 | Int(port[1]))
  }

  static func reply(_ reply: Reply, on channel: any Channel) async throws {
    try await channel.writeAndFlush(ByteBuffer(bytes: [5, reply.rawValue, 0, 1, 0, 0, 0, 0, 0, 0])).get()
  }
}

func registerLoopback(_ router: inout Router, loopback: Loopback, library: Library) {
  router.on(LoopbackProxy.self) { request, caller in
    guard case .local = caller.origin else {
      throw ProtocolError(.refused, "Only this machine's own window uses its browser proxy.")
    }
    guard request.machineID != library.machineID else {
      throw ProtocolError(.badRequest, "This machine's own loopback needs no proxy.")
    }
    return LoopbackProxyPort(port: try await loopback.proxyPort(for: request.machineID))
  }
  // Only another machine's server reaches this one's loopback, over the tailnet.
  router.subscription(OpenLoopback.self) { request, caller in
    guard case .tailnet = caller.origin, caller.hello.role == .server else {
      throw ProtocolError(.refused, "Only another machine's server reaches this machine's loopback.")
    }
    return try await loopback.open(request, for: caller.hello.machine.id)
  }
  router.on(WriteLoopback.self) { request, caller in
    try await loopback.write(request, for: caller.hello.machine.id)
    return Done()
  }
  router.on(GrantLoopback.self) { request, caller in
    try await loopback.grant(request, for: caller.hello.machine.id)
    return Done()
  }
}
