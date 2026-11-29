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

// MARK: Upgrades from web pages

/// What the server sends in reply to an upgrade request on the Unix socket at
/// `path` carrying `extra` header lines, and whether it then closed the
/// connection (rather than leaving it open until the read timed out).
private func upgradeReply(_ path: String, extra: [String]) -> (reply: String, closed: Bool) {
  #if canImport(Glibc)
  let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
  #else
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  #endif
  defer { close(fd) }
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  withUnsafeMutableBytes(of: &address.sun_path) { buffer in
    for (index, byte) in Array(path.utf8).enumerated() { buffer[index] = byte }
  }
  let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
  }
  guard connected == 0 else { return ("not connected", false) }
  var timeout = timeval(tv_sec: 5, tv_usec: 0)
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  let request = (["GET / HTTP/1.1", "Host: woven", "Upgrade: websocket", "Connection: Upgrade",
                  "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version: 13"] + extra)
    .joined(separator: "\r\n") + "\r\n\r\n"
  _ = Array(request.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
  var reply = Data()
  var chunk = [UInt8](repeating: 0, count: 4096)
  while true {
    let count = read(fd, &chunk, chunk.count)
    if count > 0 {
      reply.append(contentsOf: chunk[0..<count])
    } else if count == 0 {
      return (String(decoding: reply, as: UTF8.self), true)
    } else if errno != EINTR {
      return (String(decoding: reply, as: UTF8.self), false)
    }
  }
}

/// A page in a browser on a machine of the tailnet would otherwise pass the
/// tailnet check as that machine. Woven's own clients send no `Origin`.
@Test(.timeLimit(.minutes(1)))
func anUpgradeFromAWebPageIsRefused() async throws {
  let path = "/tmp/wvo-\(UUID().uuidString.prefix(8)).sock"
  let accepted = Mutex(0)
  let listener = try await Listener.start(.unix(path: path)) { transport, _ in
    accepted.withLock { $0 += 1 }
    transport.close()
  }
  defer { unlink(path) }

  let fromPage = await Task.detached { upgradeReply(path, extra: ["Origin: http://example.com"]) }.value
  let fromOldPage = await Task.detached { upgradeReply(path, extra: ["Sec-WebSocket-Origin: http://example.com"]) }.value
  let fromLocalPage = await Task.detached { upgradeReply(path, extra: ["origin: null"]) }.value
  let acceptedFromPages = accepted.withLock { $0 }
  let fromWoven = await Task.detached { upgradeReply(path, extra: []) }.value
  await listener.stop()

  for refused in [fromPage, fromOldPage, fromLocalPage] {
    #expect(refused.reply.hasPrefix("HTTP/1.1 403 "))
    #expect(refused.closed)
  }
  #expect(acceptedFromPages == 0)
  #expect(fromWoven.reply.hasPrefix("HTTP/1.1 101 "))
}
