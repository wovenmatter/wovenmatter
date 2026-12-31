import Foundation
import Synchronization
import Testing
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Glibc)
import Glibc
#endif
import WovenProtocol
@testable import WovenServerKit

/// A server that answers the upgrade and sends its first message in one
/// write, so both arrive at the client together.
@Test(.timeLimit(.minutes(1)))
func aMessageThatArrivesWithTheUpgradeReplyIsKept() async throws {
  let path = "/tmp/wvw-\(UUID().uuidString.prefix(8)).sock"
  #if canImport(Glibc)
  let listening = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
  #else
  let listening = socket(AF_UNIX, SOCK_STREAM, 0)
  #endif
  defer {
    close(listening)
    unlink(path)
  }
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  withUnsafeMutableBytes(of: &address.sun_path) { buffer in
    for (index, byte) in Array(path.utf8).enumerated() { buffer[index] = byte }
  }
  let bound = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listening, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
  }
  try #require(bound == 0 && listen(listening, 1) == 0)
  Thread {
    let fd = accept(listening, nil, nil)
    var request = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while !String(decoding: request, as: UTF8.self).contains("\r\n\r\n") {
      let count = read(fd, &chunk, chunk.count)
      if count <= 0 { break }
      request.append(contentsOf: chunk[0..<count])
    }
    let key = String(decoding: request, as: UTF8.self).split(separator: "\r\n")
      .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
      .map { $0.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces) } ?? ""
    let accepted = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
    let reply = Array(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
      + "Sec-WebSocket-Accept: \(accepted)\r\n\r\n").utf8) + [0x81, 5] + Array("hello".utf8)
    _ = reply.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    // Held open until the client has read it.
    _ = read(fd, &chunk, chunk.count)
    close(fd)
  }.start()

  let transport = try await connectWebSocket(.unix(path: path))
  defer { transport.close() }
  let first = await withTaskGroup(of: String?.self) { group in
    group.addTask {
      do { for try await text in transport.incoming { return text } } catch {}
      return nil
    }
    group.addTask {
      try? await Task.sleep(for: .seconds(10))
      return nil
    }
    let first = await group.next() ?? nil
    group.cancelAll()
    return first
  }
  #expect(first == "hello")
}

// MARK: Handshakes the listener refuses

/// A socket connected to the Unix socket at `path`, or -1.
private func connectUnix(_ path: String) -> Int32 {
  #if canImport(Glibc)
  let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
  #else
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  #endif
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  withUnsafeMutableBytes(of: &address.sun_path) { buffer in
    for (index, byte) in Array(path.utf8).enumerated() { buffer[index] = byte }
  }
  let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
  }
  guard connected == 0 else {
    close(fd)
    return -1
  }
  return fd
}

/// A socket connected to `port` on 127.0.0.1, or -1.
private func connectTCP(_ port: Int) -> Int32 {
  #if canImport(Glibc)
  let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
  #else
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  #endif
  var address = sockaddr_in()
  address.sin_family = sa_family_t(AF_INET)
  address.sin_port = in_port_t(UInt16(port).bigEndian)
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
  }
  guard connected == 0 else {
    close(fd)
    return -1
  }
  return fd
}

/// Sends `request` on `fd`, closes it, and returns what the server sent back
/// and whether it then closed the connection (rather than leaving it open
/// until the read timed out). A reset counts as closed: Linux resets a socket
/// closed with unread bytes.
private func exchange(_ fd: Int32, _ request: String) -> (reply: String, closed: Bool) {
  guard fd >= 0 else { return ("not connected", false) }
  defer { close(fd) }
  // The server may close before the whole request is written.
  signal(SIGPIPE, SIG_IGN)
  var timeout = timeval(tv_sec: 5, tv_usec: 0)
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  let bytes = Array(request.utf8)
  var written = 0
  while written < bytes.count {
    let count = bytes[written...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    if count <= 0 { break }
    written += count
  }
  var reply = Data()
  var chunk = [UInt8](repeating: 0, count: 4096)
  while true {
    let count = read(fd, &chunk, chunk.count)
    if count > 0 {
      reply.append(contentsOf: chunk[0..<count])
    } else if count == 0 || errno == ECONNRESET {
      return (String(decoding: reply, as: UTF8.self), true)
    } else if errno != EINTR {
      return (String(decoding: reply, as: UTF8.self), false)
    }
  }
}

/// Runs blocking socket work on a thread of its own, so that many at once do
/// not hold up Swift's shared threads.
private func onThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
  await withCheckedContinuation { continuation in
    Thread { continuation.resume(returning: body()) }.start()
  }
}

/// `exchange` on the Unix socket at `path`.
private func reply(_ path: String, to request: String) -> (reply: String, closed: Bool) {
  exchange(connectUnix(path), request)
}

/// A WebSocket handshake offering `upgrade`, with `extra` header lines.
private func handshake(method: String = "GET", upgrade: String? = "websocket", connection: String? = "Upgrade",
                       key: String? = "dGhlIHNhbXBsZSBub25jZQ==", version: String = "13", _ extra: [String] = []) -> String {
  (["\(method) / HTTP/1.1", "Host: woven"] + (upgrade.map { ["Upgrade: \($0)"] } ?? [])
    + (connection.map { ["Connection: \($0)"] } ?? []) + (key.map { ["Sec-WebSocket-Key: \($0)"] } ?? [])
    + ["Sec-WebSocket-Version: \(version)"] + extra)
    .joined(separator: "\r\n") + "\r\n\r\n"
}

/// How many connections a listener has accepted.
private final class Accepted: Sendable {
  private let count = Mutex(0)

  /// Counts one more, and returns the new count.
  @discardableResult func add() -> Int {
    count.withLock {
      $0 += 1
      return $0
    }
  }
  var now: Int { count.withLock { $0 } }

  /// The count once it reaches `target`, or after five seconds.
  func reaching(_ target: Int) async -> Int {
    for _ in 0..<100 where now < target { try? await Task.sleep(for: .milliseconds(50)) }
    return now
  }
}

/// A listener on a fresh Unix socket that counts the connections it accepts.
private func countingListener(handshakeTimeout: Duration = .seconds(10)) async throws
  -> (listener: Listener, path: String, accepted: Accepted) {
  let path = "/tmp/wvo-\(UUID().uuidString.prefix(8)).sock"
  let accepted = Accepted()
  let listener = try await Listener.start(.unix(path: path), handshakeTimeout: handshakeTimeout) { transport, _ in
    accepted.add()
    transport.close()
  }
  return (listener, path, accepted)
}

/// A page in a browser on a machine of the tailnet would otherwise pass the
/// tailnet check as that machine. Woven's own clients send no `Origin`.
@Test(.timeLimit(.minutes(1)))
func anUpgradeFromAWebPageIsRefused() async throws {
  let (listener, path, accepted) = try await countingListener()
  defer { unlink(path) }

  for extra in ["Origin: http://example.com", "Sec-WebSocket-Origin: http://example.com", "origin: null"] {
    let refused = await onThread { reply(path, to: handshake([extra])) }
    #expect(refused.reply.hasPrefix("HTTP/1.1 403 "), "\(extra)")
    #expect(refused.closed, "\(extra)")
  }
  #expect(accepted.now == 0)

  let woven = await onThread { reply(path, to: handshake()) }
  #expect(woven.reply.hasPrefix("HTTP/1.1 101 "))
  #expect(await accepted.reaching(1) == 1)
  await listener.stop()
}

/// Only a handshake offering just `websocket`, with no body, is upgraded. NIO
/// would try a long list of offers one inside another, so the list never
/// reaches it; and a handshake with a body could be answered `101` without
/// ever reaching the server.
@Test(.timeLimit(.minutes(1)))
func onlyAPlainWebSocketHandshakeIsUpgraded() async throws {
  let (listener, path, accepted) = try await countingListener()
  defer { unlink(path) }

  let manyOffers = Array(repeating: "websocket", count: 5000).joined(separator: ", ")
  let refusedRequests = [
    handshake(upgrade: manyOffers, ["Origin: http://example.com"]),
    handshake(upgrade: manyOffers),
    handshake(upgrade: Array(repeating: "a", count: 20000).joined(separator: ",")),
    handshake(upgrade: "h2c"),
    handshake(upgrade: nil),
    // NIO's parser would read the second request as HTTP after the upgrade began.
    handshake(connection: nil) + "GET / HTTP/1.1\r\nHost: woven\r\n\r\n",
    handshake(connection: "keep-alive") + "GET / HTTP/1.1\r\nHost: woven\r\n\r\n",
    handshake(key: nil),
    handshake(key: "not-a-websocket-key"),
    handshake(key: "dGhlIHNhbXBsZSBub25jZQ==,"),
    handshake(key: "dGhlIHNhbXBsZSBub25jZQ==, YW5vdGhlciBzYW1wbGUgbm8="),
    handshake(version: "8"),
    handshake(version: "13,"),
    handshake(method: "POST", ["Content-Length: 0"]),
    handshake(["Content-Length: 5"]) + "hello",
    handshake(["Transfer-Encoding: chunked"]) + "5\r\nhello\r\n0\r\n\r\n",
  ]
  for (index, request) in refusedRequests.enumerated() {
    let refused = await onThread { reply(path, to: request) }
    #expect(refused.reply.hasPrefix("HTTP/1.1 403 ") || refused.reply.hasPrefix("HTTP/1.1 400 "), "request \(index)")
    #expect(refused.closed, "request \(index)")
  }
  #expect(accepted.now == 0)

  // As `connectWebSocket` sends it.
  let fromServer = await onThread { reply(path, to: handshake(["Content-Length: 0"])) }
  #expect(fromServer.reply.hasPrefix("HTTP/1.1 101 "))
  let fromMac = await onThread { reply(path, to: handshake(upgrade: "WebSocket", connection: "keep-alive, Upgrade")) }
  #expect(fromMac.reply.hasPrefix("HTTP/1.1 101 "))
  let paddedVersion = await onThread { reply(path, to: handshake(version: "13 ")) }
  #expect(paddedVersion.reply.hasPrefix("HTTP/1.1 101 "))
  #expect(await accepted.reaching(3) == 3)
  await listener.stop()
}

/// A connection that never finishes its handshake would hold a socket for good.
@Test(.timeLimit(.minutes(1)))
func aStalledHandshakeIsClosed() async throws {
  let (listener, path, accepted) = try await countingListener(handshakeTimeout: .milliseconds(200))
  defer { unlink(path) }
  let stalled = await onThread { reply(path, to: "GET / HTTP/1.1\r\nHost: woven\r\n") }
  #expect(stalled.closed)
  #expect(stalled.reply.isEmpty)
  let woven = await onThread { reply(path, to: handshake()) }
  #expect(woven.reply.hasPrefix("HTTP/1.1 101 "))
  #expect(await accepted.reaching(1) == 1)
  await listener.stop()
}

/// NIO keeps an unfinished request head, so one connection could otherwise
/// make the server hold any amount until its handshake deadline.
@Test(.timeLimit(.minutes(1)))
func aHandshakeThatNeverEndsIsClosedOnceItIsTooBig() async throws {
  let (listener, path, accepted) = try await countingListener()
  defer { unlink(path) }
  let endless = "GET / HTTP/1.1\r\nHost: woven\r\nX-Padding:" + String(repeating: " ", count: 2 << 20)
  let refused = await onThread { reply(path, to: endless) }
  #expect(refused.closed)
  let woven = await onThread { reply(path, to: handshake()) }
  #expect(woven.reply.hasPrefix("HTTP/1.1 101 "))
  #expect(await accepted.reaching(1) == 1)
  await listener.stop()
}

/// The handshake deadline never closes a connection once it is upgraded.
@Test(.timeLimit(.minutes(1)))
func anUpgradedConnectionOutlivesTheHandshakeDeadline() async throws {
  let path = "/tmp/wvl-\(UUID().uuidString.prefix(8)).sock"
  let listener = try await Listener.start(.unix(path: path), handshakeTimeout: .milliseconds(100)) { transport, _ in
    try? await Task.sleep(for: .milliseconds(500))
    try? transport.send("still here")
    do { for try await _ in transport.incoming {} } catch {}
  }
  defer { unlink(path) }
  let transport = try await connectWebSocket(.unix(path: path))
  defer { transport.close() }
  var first: String?
  for try await text in transport.incoming {
    first = text
    break
  }
  #expect(first == "still here")
  await listener.stop()
}

/// Whether `fd` is still open: nothing to read yet, and not closed.
private func isOpen(_ fd: Int32) -> Bool {
  var byte: UInt8 = 0
  #if canImport(Glibc)
  let count = recv(fd, &byte, 1, Int32(MSG_DONTWAIT) | Int32(MSG_PEEK))
  #else
  let count = recv(fd, &byte, 1, MSG_DONTWAIT | MSG_PEEK)
  #endif
  return count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
}

/// Something tasks wait on until it is opened.
private final class Barrier: Sendable {
  private let state = Mutex<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

  func wait() async {
    await withCheckedContinuation { continuation in
      let resumeNow = state.withLock { state in
        if state.open { return true }
        state.waiting.append(continuation)
        return false
      }
      if resumeNow { continuation.resume() }
    }
  }

  func open() {
    let waiting = state.withLock { state in
      state.open = true
      defer { state.waiting = [] }
      return state.waiting
    }
    for continuation in waiting { continuation.resume() }
  }
}

/// On wake the upgrade reply can be ready at the same time as the timer.
/// Even if the reply wins the race, it cannot revive an expired attempt.
@Test
func anExpiredHandshakeRejectsAnImmediateReply() async throws {
  let closed = Accepted()
  await #expect(throws: ConnectionClosed.self) {
    try await withHandshakeDeadline(.now - .seconds(1), close: { closed.add() }) { "late reply" }
  }
  #expect(closed.now == 1)
  let reply = try await withHandshakeDeadline(.now + .seconds(5), close: { closed.add() }) { "new reply" }
  #expect(reply == "new reply")
  #expect(closed.now == 1)
}

/// A suspended receive does not observe task cancellation. Closing the
/// socket must release it before the task group can finish.
@Test(.timeLimit(.minutes(1)))
func aCancelledUpgradeClosesThePendingSocketOnce() async {
  let reading = Accepted(), closed = Accepted()
  let receive = Barrier()
  let attempt = Task {
    try await withHandshakeDeadline(.now + .seconds(30), close: {
      closed.add()
      receive.open()
    }) {
      reading.add()
      await receive.wait()
    }
  }
  #expect(await reading.reaching(1) == 1)
  attempt.cancel()
  #expect(await closed.reaching(1) == 1)
  receive.open() // Let the test finish even if the close never came.
  await #expect(throws: CancellationError.self) { try await attempt.value }
  #expect(closed.now == 1)
}

/// Hold the first upgrade after its request arrives. TCP is connected, but
/// the client has no WebSocket yet, so its usual pings cannot detect a loss.
private func checkUnansweredUpgrade(_ connect: @Sendable (Int) async throws -> any MessageTransport) async throws {
  let requests = Accepted()
  let barrier = Barrier()
  defer { barrier.open() }
  let listener = try await Listener.start(.tcp(host: "127.0.0.1", port: 0), identify: { _ in
    if requests.add() == 1 { await barrier.wait() }
    return "machine"
  }) { transport, _ in
    try? transport.send("connected")
    do { for try await _ in transport.incoming {} } catch {}
  }
  let port = try #require(listener.port)
  let started = ContinuousClock.now
  await #expect(throws: ConnectionClosed.self) { _ = try await connect(port) }
  // The client gave up before the listener's ten-second timeout.
  #expect(ContinuousClock.now - started < .seconds(9))
  #expect(requests.now == 1)

  let retry = try await connect(port)
  defer { retry.close() }
  var messages = retry.incoming.makeAsyncIterator()
  #expect(try await messages.next() == "connected")
  #expect(requests.now == 2)
  barrier.open()
  await listener.stop()
}

@Test(.timeLimit(.minutes(1)))
func anUnansweredUpgradeTimesOutForSync() async throws {
  try await checkUnansweredUpgrade { port in try await connectWebSocket(.tcp(host: "127.0.0.1", port: port)) }
}

#if canImport(Network)
@Test(.timeLimit(.minutes(1)))
func anUnansweredUpgradeTimesOutForTheUI() async throws {
  try await checkUnansweredUpgrade { port in try await SocketTransport.connect(.tcp(host: "127.0.0.1", port: port)) }
}
#endif

/// The most content one request may hold still arrives in one message.
@Test(.timeLimit(.minutes(1)))
func theLargestContentFitsInOneMessage() async throws {
  let listener = try await Listener.start(.tcp(host: "127.0.0.1", port: 0), identify: { _ in "machine" }) { transport, _ in
    do { for try await text in transport.incoming { try transport.send(String(text.utf8.count)) } } catch {}
  }
  let endpoint = (host: "127.0.0.1", port: try #require(listener.port))
  #if canImport(Network)
  let client = try await SocketTransport.connect(.tcp(host: endpoint.host, port: endpoint.port))
  #else
  let client = try await connectWebSocket(.tcp(host: endpoint.host, port: endpoint.port))
  #endif
  defer { client.close() }
  var replies = client.incoming.makeAsyncIterator()
  let content = PutContent(data: Data(repeating: 0xFF, count: Int(PutContent.maximumSize)))
  let request = try Message.request(id: UUID().uuidString, method: PutContent.method, params: EncodedJSON(encoding: content)).text()
  #expect(request.utf8.count <= Message.maximumSize)
  try client.send(request)
  #expect(try await replies.next() == String(request.utf8.count))
  await listener.stop()
}

/// One address may hold only a few unfinished handshakes; once they time out,
/// it has every one back.
@Test(.timeLimit(.minutes(1)))
func oneAddressMayHoldOnlyAFewUnfinishedHandshakes() async throws {
  let identifying = Accepted()
  let barrier = Barrier()
  let listener = try await Listener.start(.tcp(host: "127.0.0.1", port: 0), handshakeTimeout: .seconds(2), identify: { _ in
    identifying.add()
    await barrier.wait()
    return "machine"
  }) { transport, _ in transport.close() }
  let port = try #require(listener.port)
  let held = (0..<maximumPendingHandshakes).map { _ in connectTCP(port) }
  defer { for fd in held { close(fd) } }
  try await Task.sleep(for: .milliseconds(300))
  // Every one was admitted, and is waiting for its handshake.
  #expect(held.allSatisfy { $0 >= 0 && isOpen($0) })
  let over = await onThread { exchange(connectTCP(port), handshake()) }
  #expect(over.closed)
  #expect(over.reply.isEmpty)

  // They time out. Then as many at once as before get in, all held at once
  // in their identification, and one more does not.
  for _ in 0..<100 where held.contains(where: isOpen) { try await Task.sleep(for: .milliseconds(100)) }
  #expect(!held.contains(where: isOpen))
  let replacing = (0..<maximumPendingHandshakes).map { _ in
    Task { await onThread { exchange(connectTCP(port), handshake()) } }
  }
  #expect(await identifying.reaching(maximumPendingHandshakes) == maximumPendingHandshakes)
  let overAgain = await onThread { exchange(connectTCP(port), handshake()) }
  #expect(overAgain.reply.isEmpty)
  barrier.open()
  for task in replacing { #expect(await task.value.reply.hasPrefix("HTTP/1.1 101 ")) }
  await listener.stop()
}

/// A TCP caller is upgraded only once it is identified, and the slot it holds
/// counts until then, so a slow identification cannot pile connections up.
@Test(.timeLimit(.minutes(1)))
func aTCPCallerIsIdentifiedBeforeItIsUpgraded() async throws {
  let names = Mutex<[String?]>([])
  let identifying = Accepted()
  let barrier = Barrier()
  let listener = try await Listener.start(.tcp(host: "127.0.0.1", port: 0), identify: { _ in
    let turn = identifying.add()
    if turn <= maximumPendingHandshakes { await barrier.wait() }
    return turn == maximumPendingHandshakes + 2 ? nil : "machine-\(turn)"
  }) { transport, name in
    names.withLock { $0.append(name) }
    transport.close()
  }
  let port = try #require(listener.port)

  // These pass the gate and wait for their identification.
  let waiting = (0..<maximumPendingHandshakes).map { _ in
    Task { await onThread { exchange(connectTCP(port), handshake()) } }
  }
  #expect(await identifying.reaching(maximumPendingHandshakes) == maximumPendingHandshakes)
  let over = await onThread { exchange(connectTCP(port), handshake()) }
  #expect(over.closed)
  #expect(over.reply.isEmpty)
  #expect(identifying.now == maximumPendingHandshakes)
  barrier.open()
  for task in waiting { #expect(await task.value.reply.hasPrefix("HTTP/1.1 101 ")) }

  let known = await onThread { exchange(connectTCP(port), handshake()) }
  #expect(known.reply.hasPrefix("HTTP/1.1 101 "))
  let unknown = await onThread { exchange(connectTCP(port), handshake()) }
  #expect(!unknown.reply.contains(" 101 "))
  #expect(unknown.closed)

  try await Task.sleep(for: .milliseconds(300))
  let given = names.withLock { $0 }
  #expect(Set(given.compactMap { $0 }) == Set((1...maximumPendingHandshakes + 1).map { "machine-\($0)" }))
  #expect(given.count == maximumPendingHandshakes + 1)
  await listener.stop()
}

/// An identification can outlast its connection; until it ends, it keeps the
/// address's slot, so a stalled Tailscale cannot have lookups pile up.
@Test(.timeLimit(.minutes(1)))
func anIdentificationKeepsItsSlotAfterItsConnectionCloses() async throws {
  let identifying = Accepted()
  let barrier = Barrier()
  let listener = try await Listener.start(.tcp(host: "127.0.0.1", port: 0), handshakeTimeout: .milliseconds(300), identify: { _ in
    if identifying.add() <= maximumPendingHandshakes { await barrier.wait() }
    return "machine"
  }) { transport, _ in transport.close() }
  let port = try #require(listener.port)

  // Each sends its handshake, then hangs up while it is being identified.
  let request = Array(handshake().utf8)
  for _ in 0..<maximumPendingHandshakes {
    let fd = connectTCP(port)
    _ = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    close(fd)
  }
  #expect(await identifying.reaching(maximumPendingHandshakes) == maximumPendingHandshakes)
  // Past the handshake deadline every connection is closed on the server's
  // side too, so only the lookups can still hold the slots.
  try await Task.sleep(for: .seconds(1))
  let over = await onThread { exchange(connectTCP(port), handshake()) }
  #expect(over.closed)
  #expect(over.reply.isEmpty)

  barrier.open()
  var after = ""
  for _ in 0..<50 where !after.hasPrefix("HTTP/1.1 101 ") {
    after = await onThread { exchange(connectTCP(port), handshake()) }.reply
    if !after.hasPrefix("HTTP/1.1 101 ") { try await Task.sleep(for: .milliseconds(100)) }
  }
  #expect(after.hasPrefix("HTTP/1.1 101 "))
  await listener.stop()
}
