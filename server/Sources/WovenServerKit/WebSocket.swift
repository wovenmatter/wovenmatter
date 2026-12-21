import Foundation
import Synchronization
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import WovenProtocol

/// Where a server listens or a client connects.
public enum Endpoint: Sendable, Hashable {
  /// A Unix socket, for the UI on the same machine. File permissions protect it.
  case unix(path: String)
  /// A TCP address, for other machines on the tailnet.
  case tcp(host: String, port: Int)
}

/// The largest message either side accepts. Sync pages stay well below it.
let maximumMessageSize = 64 << 20

/// The most bytes a connection queues for sending. A peer that does not read
/// what it is sent is disconnected rather than allowed to grow memory.
let maximumQueuedBytes = 2 * maximumMessageSize

/// A frame waiting to be written; `waiter` names who waits for it.
private struct Outgoing: Sendable {
  let frame: WebSocketFrame
  let waiter: UInt64?
}

/// Senders waiting for their frames to be written. Whatever is still waiting
/// when the connection ends is told it was not.
private final class Waiters: Sendable {
  private let state = Mutex<(next: UInt64, open: Bool, waiting: [UInt64: @Sendable (Bool) -> Void])>((0, true, [:]))

  func add(_ waiter: @escaping @Sendable (Bool) -> Void) -> UInt64? {
    state.withLock { state in
      guard state.open else { return nil }
      state.next += 1
      state.waiting[state.next] = waiter
      return state.next
    }
  }

  func done(_ id: UInt64?, _ written: Bool) {
    guard let id else { return }
    state.withLock { $0.waiting.removeValue(forKey: id) }?(written)
  }

  func endAll() {
    let all = state.withLock { state in
      state.open = false
      defer { state.waiting.removeAll() }
      return Array(state.waiting.values)
    }
    for waiter in all { waiter(false) }
  }
}

/// Bytes waiting to be written.
private final class Counter: Sendable {
  private let value = Mutex<Int>(0)
  func withLock<T>(_ body: (inout Int) -> T) -> T { value.withLock { body(&$0) } }
}

/// When the other side last sent anything.
final class LastHeard: Sendable {
  private let value = Mutex(ContinuousClock.now)
  func now() { value.withLock { $0 = .now } }
  var silence: Duration { ContinuousClock.now - value.withLock { $0 } }
}

/// A slow upload is active before NIO has decoded its first complete frame.
private final class ReadActivity: ChannelInboundHandler {
  typealias InboundIn = ByteBuffer
  typealias InboundOut = ByteBuffer
  let heard: LastHeard
  init(_ heard: LastHeard) { self.heard = heard }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    if unwrapInboundIn(data).readableBytes > 0 { heard.now() }
    context.fireChannelRead(data)
  }
}

/// How often each side pings, and how long a silent connection is kept.
/// A peer that went to sleep, lost power or left the tailnet is dropped after
/// `idleLimit`. The limit is long enough to ride out a short network drop:
/// after one of up to about ten seconds, TCP sends again within about
/// fifteen, and the connection carries on.
let pingInterval = Duration.seconds(5)
let idleLimit = Duration.seconds(25)

/// One WebSocket connection carrying protocol messages as text frames.
final class WebSocketTransport: MessageTransport {
  let incoming: AsyncThrowingStream<String, any Error>
  private let outbound: AsyncStream<Outgoing>.Continuation
  private let masked: Bool
  private let queued = Counter()
  private let waiters = Waiters()

  init(channel: NIOAsyncChannel<WebSocketFrame, WebSocketFrame>, isClient: Bool, heard: LastHeard = LastHeard()) {
    let (incoming, received) = AsyncThrowingStream<String, any Error>.makeStream()
    let (frames, outbound) = AsyncStream<Outgoing>.makeStream()
    self.incoming = incoming
    self.outbound = outbound
    self.masked = isClient
    let masked = isClient
    let queued = queued
    let waiters = waiters
    Task {
      do {
        try await channel.executeThenClose { inbound, writer in
          try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
              for await outgoing in frames {
                queued.withLock { $0 -= outgoing.frame.length }
                do {
                  try await writer.write(outgoing.frame)
                  waiters.done(outgoing.waiter, true)
                } catch {
                  waiters.done(outgoing.waiter, false)
                  throw error
                }
              }
              var reason = ByteBuffer()
              reason.write(webSocketErrorCode: .normalClosure)
              let close = WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: masked ? .random() : nil, data: reason)
              try? await writer.write(close)
            }
            group.addTask {
              for try await frame in inbound {
                heard.now()
                switch frame.opcode {
                case .text:
                  received.yield(String(buffer: frame.unmaskedData))
                case .ping:
                  outbound.yield(Outgoing(frame: WebSocketFrame(fin: true, opcode: .pong, maskKey: masked ? .random() : nil,
                                                                data: frame.unmaskedData), waiter: nil))
                case .connectionClose:
                  return
                default:
                  continue
                }
              }
            }
            group.addTask {
              // Pings, and ends a connection that has been silent too long.
              while heard.silence < idleLimit {
                try await Task.sleep(for: pingInterval)
                outbound.yield(Outgoing(frame: WebSocketFrame(fin: true, opcode: .ping, maskKey: masked ? .random() : nil,
                                                              data: ByteBuffer()), waiter: nil))
              }
            }
            // Whichever side ends first ends the connection.
            _ = try await group.next()
            group.cancelAll()
          }
        }
        received.finish()
      } catch {
        received.finish(throwing: error)
      }
      outbound.finish()
      waiters.endAll()
    }
  }

  func send(_ text: String) throws {
    guard enqueue(text, waiter: nil) else { throw ConnectionClosed() }
  }

  func sendWhenWritten(_ text: String) async throws {
    let written: Bool = await withCheckedContinuation { continuation in
      guard let waiter = waiters.add({ continuation.resume(returning: $0) }) else {
        continuation.resume(returning: false)
        return
      }
      _ = enqueue(text, waiter: waiter)
    }
    if !written { throw ConnectionClosed() }
  }

  /// Queues a frame; false when the connection is closed or over its limit.
  /// A waiter is told either way.
  private func enqueue(_ text: String, waiter: UInt64?) -> Bool {
    let frame = WebSocketFrame(fin: true, opcode: .text, maskKey: masked ? .random() : nil, data: ByteBuffer(string: text))
    let over = queued.withLock { total in
      total += frame.length
      return total > maximumQueuedBytes
    }
    if over {
      waiters.done(waiter, false)
      close()
      return false
    }
    if case .terminated = outbound.yield(Outgoing(frame: frame, waiter: waiter)) {
      waiters.done(waiter, false)
      return false
    }
    return true
  }

  func close() {
    outbound.finish()
  }
}

private enum Upgrade: Sendable {
  case websocket(NIOAsyncChannel<WebSocketFrame, WebSocketFrame>, heard: LastHeard, caller: String?, access: EventLoopFuture<Void>?)
  case notUpgraded
}

private func addAggregator(_ channel: any Channel) throws {
  try channel.pipeline.syncOperations.addHandler(NIOWebSocketFrameAggregator(
    minNonFinalFragmentSize: 0, maxAccumulatedFrameCount: 1 << 16, maxAccumulatedFrameSize: maximumMessageSize))
}

/// Whether an upgrade request comes from a web page. A browser names the page's
/// origin whenever a page opens a WebSocket (`Sec-WebSocket-Origin` in early
/// drafts), and no Woven client does. Without this, a page in a browser on any
/// machine of the tailnet would pass the tailnet check as that machine.
func isFromWebPage(_ headers: HTTPHeaders) -> Bool {
  headers.contains(name: "Origin") || headers.contains(name: "Sec-WebSocket-Origin")
}

/// Whether a request is the WebSocket handshake a Woven client makes: a `GET`
/// asking to upgrade (`Connection: upgrade`) to only `websocket`, version 13,
/// with one key, no body, and not from a web page. Without
/// `Connection: upgrade`, NIO's HTTP parser would go on reading what follows
/// as HTTP after the upgrade had begun.
func isWovenHandshake(_ head: HTTPRequestHead) -> Bool {
  isWebSocketHandshake(head) && !isFromWebPage(head.headers)
}

private func isWebSocketHandshake(_ head: HTTPRequestHead) -> Bool {
  let offers = head.headers[canonicalForm: "Upgrade"]
  let connection = head.headers[canonicalForm: "Connection"].map { $0.lowercased() }
  let versions = head.headers["Sec-WebSocket-Version"].map { $0.trimmingCharacters(in: .whitespaces) }
  let length = head.headers["Content-Length"]
  return head.method == .GET
    && offers.count == 1 && offers[0].lowercased() == "websocket"
    && connection.contains("upgrade")
    && versions == ["13"]
    && isWebSocketKey(head.headers["Sec-WebSocket-Key"])
    && length.allSatisfy { $0.trimmingCharacters(in: .whitespaces) == "0" }
    && !head.headers.contains(name: "Transfer-Encoding")
}

/// Whether `values` (as sent, not split at commas) is one WebSocket key:
/// sixteen bytes in base64.
private func isWebSocketKey(_ values: [String]) -> Bool {
  values.count == 1 && Data(base64Encoded: values[0].trimmingCharacters(in: .whitespaces))?.count == 16
}

/// Closes a connection that sends more than `limit` bytes before it is
/// upgraded. NIO's HTTP decoder keeps an unfinished request head, so without
/// this one connection could make the server hold any amount until its
/// handshake deadline. Removed once the connection is upgraded.
private final class HandshakeSizeLimit: ChannelInboundHandler, RemovableChannelHandler {
  typealias InboundIn = ByteBuffer
  typealias InboundOut = ByteBuffer

  /// Far more than any handshake, with room for a client's first messages.
  static let limit = 1 << 20
  private var received = 0

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    received += unwrapInboundIn(data).readableBytes
    guard received <= Self.limit else {
      context.close(promise: nil)
      return
    }
    context.fireChannelRead(data)
  }
}

/// Lets only a Woven handshake (or on the separate browser port, a same-origin
/// handshake) reach the upgrade. Other than static assets everything else is
/// answered `403 Forbidden` and closed before NIO looks at its offers, which
/// it would otherwise try one by one, each nested in the last.
private final class HandshakeGate: ChannelInboundHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPServerRequestPart
  typealias InboundOut = HTTPServerRequestPart
  typealias OutboundOut = HTTPServerResponsePart

  private let web: WebInterface?
  private var answered = false

  init(web: WebInterface?) { self.web = web }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard !answered else { return }
    if case .head(let head) = unwrapInboundIn(data) {
      let host = WebInterface.host(port: context.channel.localAddress?.port ?? 0)
      let accepted = web == nil ? isWovenHandshake(head)
        : isWebSocketHandshake(head) && WebInterface.accepts(head, host: host)
      if accepted {
        context.fireChannelRead(data)
        context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
        return
      }
      if let (response, body) = web?.asset(head, host: host) {
        context.write(wrapOutboundOut(.head(response)), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
        return finish(context)
      }
    }
    let refusal = HTTPResponseHead(version: .http1_1, status: .forbidden,
                                   headers: ["Connection": "close", "Content-Length": "0"])
    context.write(wrapOutboundOut(.head(refusal)), promise: nil)
    finish(context)
  }

  private func finish(_ context: ChannelHandlerContext) {
    answered = true
    let channel = context.channel
    context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
  }
}

/// The most handshakes one TCP address may have unfinished at once, its
/// identification included, so that a caller that is then refused (a machine
/// shared into the tailnet) cannot first take every descriptor.
let maximumPendingHandshakes = 16

/// A listening socket that hands each accepted WebSocket to `accept`. On the
/// server's sockets only a Woven handshake (`isWovenHandshake`) is upgraded;
/// anything else, a web page included, is answered `403 Forbidden` (NIO answers
/// malformed HTTP `400`) and closed. A connection not upgraded within `handshakeTimeout`,
/// or sends more than `HandshakeSizeLimit.limit` bytes first, is closed, and a
/// TCP address with `maximumPendingHandshakes` unfinished is refused more.
///
/// A TCP caller is upgraded only once `identify` names it, and `accept` is
/// given that name (the address, without `identify`); a Unix caller is given nil.
final class Listener: Sendable {
  /// The TCP port it is bound to, when it is a TCP listener.
  let port: Int?
  private let channel: any Channel
  private let task: Task<Void, Never>

  private init(port: Int?, channel: any Channel, task: Task<Void, Never>) {
    self.port = port
    self.channel = channel
    self.task = task
  }

  static func start(_ endpoint: Endpoint, handshakeTimeout: Duration = .seconds(10),
                    identify: (@Sendable (_ address: String) async -> String?)? = nil,
                    accept: @escaping @Sendable (WebSocketTransport, _ caller: String?) async -> Void) async throws -> Listener {
    try await listen(endpoint, handshakeTimeout: handshakeTimeout, identify: identify, web: nil, accept: accept)
  }

  /// Browser handshakes are possible only on this separate loopback listener.
  /// The second argument here is the requested machine, nil for this machine.
  static func startWeb(_ web: WebInterface, port: Int,
                       accept: @escaping @Sendable (WebSocketTransport, String?) async -> Void) async throws -> Listener {
    try await listen(.tcp(host: "127.0.0.1", port: port), handshakeTimeout: .seconds(10),
                     identify: nil, web: web, accept: accept)
  }

  private static func listen(_ endpoint: Endpoint, handshakeTimeout: Duration,
                             identify: (@Sendable (String) async -> String?)?, web: WebInterface?,
                             accept: @escaping @Sendable (WebSocketTransport, String?) async -> Void) async throws -> Listener {
    let handshakeTimeout = TimeAmount.nanoseconds(Int64(handshakeTimeout / .nanoseconds(1)))
    let pending = Mutex<[String: Int]>([:])
    let initializer: @Sendable (any Channel) -> EventLoopFuture<EventLoopFuture<Upgrade>> = { channel in
      let peer: String? = if case .unixDomainSocket = channel.remoteAddress { nil } else { channel.remoteAddress?.ipAddress ?? "" }
      if let peer {
        let admitted = pending.withLock { counts in
          guard counts[peer, default: 0] < maximumPendingHandshakes else { return false }
          counts[peer, default: 0] += 1
          return true
        }
        guard admitted else {
          channel.close(promise: nil)
          return channel.eventLoop.makeSucceededFuture(channel.eventLoop.makeSucceededFuture(.notUpgraded))
        }
      }
      // A timer already due still runs after `cancel()`, so it checks.
      let upgraded = NIOLoopBoundBox(false, eventLoop: channel.eventLoop)
      let caller = NIOLoopBoundBox(peer, eventLoop: channel.eventLoop)
      // The slot is held by the handshake and by an identification still
      // running, which can outlast the connection, and freed when both end.
      // So one address never has more than its share of lookups running, even
      // while Tailscale does not answer.
      let holds = NIOLoopBoundBox(1, eventLoop: channel.eventLoop)
      let release: @Sendable () -> Void = {
        holds.value -= 1
        guard holds.value == 0, let peer else { return }
        pending.withLock { counts in
          counts[peer, default: 1] -= 1
          if counts[peer] == 0 { counts[peer] = nil }
        }
      }
      let handshaking = NIOLoopBoundBox(true, eventLoop: channel.eventLoop)
      let finished: @Sendable () -> Void = {
        guard handshaking.value else { return }
        handshaking.value = false
        release()
      }
      let deadline = channel.eventLoop.scheduleTask(in: handshakeTimeout) {
        if !upgraded.value { channel.close(promise: nil) }
      }
      channel.closeFuture.whenComplete { _ in
        deadline.cancel()
        finished()
      }
      return channel.eventLoop.makeCompletedFuture {
        let upgrader = NIOTypedWebSocketServerUpgrader<Upgrade>(
          maxFrameSize: maximumMessageSize,
          // Refusing here is safe: the gate leaves NIO a single offer to try.
          shouldUpgrade: { channel, _ in
            guard let identify, let peer else { return channel.eventLoop.makeSucceededFuture(HTTPHeaders()) }
            let named = channel.eventLoop.makePromise(of: String?.self)
            holds.value += 1
            named.futureResult.whenComplete { _ in release() }
            named.completeWithTask { await identify(peer) }
            return named.futureResult.map { name in
              caller.value = name
              return name == nil ? nil : HTTPHeaders()
            }
          },
          upgradePipelineHandler: { channel, head in
            channel.eventLoop.makeCompletedFuture {
              let admit: @Sendable () throws -> Void = {
                upgraded.value = true
                deadline.cancel()
                finished()
                let limit = try channel.pipeline.syncOperations.context(handlerType: HandshakeSizeLimit.self)
                channel.pipeline.syncOperations.removeHandler(context: limit, promise: nil)
              }
              var access: EventLoopFuture<Void>?
              if let web {
                caller.value = head.uri == "/socket" ? nil : String(head.uri.dropFirst("/socket/".count))
                let gate = WebLaunchGate(channel: channel, key: web.key, success: admit)
                try channel.pipeline.syncOperations.addHandler(gate)
                access = gate.unlocked
              } else {
                try admit()
              }
              let heard = LastHeard()
              try channel.pipeline.syncOperations.addHandler(ReadActivity(heard), position: .first)
              try addAggregator(channel)
              return Upgrade.websocket(try NIOAsyncChannel(wrappingChannelSynchronously: channel), heard: heard,
                                       caller: caller.value, access: access)
            }
          })
        let upgrade = try channel.pipeline.syncOperations.configureUpgradableHTTPServerPipeline(
          configuration: .init(upgradeConfiguration: .init(upgraders: [upgrader], notUpgradingCompletionHandler: { channel in
            channel.close(promise: nil)
            return channel.eventLoop.makeSucceededFuture(Upgrade.notUpgraded)
          })))
        let upgradeHandler = try channel.pipeline.syncOperations.handler(type: NIOTypedHTTPServerUpgradeHandler<Upgrade>.self)
        try channel.pipeline.syncOperations.addHandler(HandshakeGate(web: web), position: .before(upgradeHandler))
        try channel.pipeline.syncOperations.addHandler(HandshakeSizeLimit(), position: .first)
        return upgrade
      }
    }
    let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
    let server: NIOAsyncChannel<EventLoopFuture<Upgrade>, Never>
    switch endpoint {
    case .unix(let path):
      server = try await bootstrap.bind(unixDomainSocketPath: path, cleanupExistingSocketFile: true,
                                        childChannelInitializer: initializer)
      chmod(path, 0o600)
    case .tcp(let host, let port):
      server = try await bootstrap.bind(host: host, port: port, childChannelInitializer: initializer)
    }
    let task = Task<Void, Never> {
      _ = try? await server.executeThenClose { inbound in
        try await withThrowingDiscardingTaskGroup { group in
          for try await upgrade in inbound {
            group.addTask {
              guard case .websocket(let channel, let heard, let caller, let access) = try? await upgrade.get() else { return }
              let transport = WebSocketTransport(channel: channel, isClient: false, heard: heard)
              do { try await access?.get() } catch { transport.close(); return }
              await accept(transport, caller)
            }
          }
        }
      }
    }
    return Listener(port: server.channel.localAddress?.port, channel: server.channel, task: task)
  }

  /// False once it no longer accepts: stopped, or ended by an error of its own.
  var isOpen: Bool { channel.isActive }

  /// Stops accepting. Open connections are closed by their owners.
  func stop() async {
    try? await channel.close()
    task.cancel()
  }
}

private enum ClientUpgrade: Sendable {
  case websocket(NIOAsyncChannel<WebSocketFrame, WebSocketFrame>)
  case notUpgraded
}

/// Opens a WebSocket connection to a server.
public func connectWebSocket(_ endpoint: Endpoint) async throws -> any MessageTransport {
  let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/", headers: ["Host": "woven", "Content-Length": "0"])
  return try await connectWebSocket(endpoint, request: head)
}

func connectWebSocket(_ endpoint: Endpoint, request: HTTPRequestHead) async throws -> any MessageTransport {
  let initializer: @Sendable (any Channel) -> EventLoopFuture<EventLoopFuture<ClientUpgrade>> = { channel in
    channel.eventLoop.makeCompletedFuture {
      let upgrader = NIOTypedWebSocketClientUpgrader<ClientUpgrade>(
        maxFrameSize: maximumMessageSize,
        upgradePipelineHandler: { channel, _ in
          channel.eventLoop.makeCompletedFuture {
            try addAggregator(channel)
            return ClientUpgrade.websocket(try NIOAsyncChannel(wrappingChannelSynchronously: channel))
          }
        })
      let upgrade = NIOTypedHTTPClientUpgradeConfiguration<ClientUpgrade>(
        upgradeRequestHead: request, upgraders: [upgrader],
        notUpgradingCompletionHandler: { channel in channel.eventLoop.makeSucceededFuture(ClientUpgrade.notUpgraded) })
      var configuration = NIOUpgradableHTTPClientPipelineConfiguration(upgradeConfiguration: upgrade)
      // A server may speak first (the channels runtime does): its first messages
      // can arrive with the upgrade's reply, and must reach the connection.
      configuration.leftOverBytesStrategy = .forwardBytes
      return try channel.pipeline.syncOperations.configureUpgradableHTTPClientPipeline(configuration: configuration)
    }
  }
  let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).connectTimeout(.seconds(5))
  let negotiated: EventLoopFuture<ClientUpgrade>
  switch endpoint {
  case .unix(let path):
    negotiated = try await bootstrap.connect(unixDomainSocketPath: path, channelInitializer: initializer)
  case .tcp(let host, let port):
    negotiated = try await bootstrap.connect(host: host, port: port, channelInitializer: initializer)
  }
  guard case .websocket(let channel) = try await negotiated.get() else {
    throw ProtocolError(.refused, "The server did not accept a WebSocket connection.")
  }
  return WebSocketTransport(channel: channel, isClient: true)
}
