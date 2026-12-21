import Foundation
import NIOCore
import NIOHTTP1
import NIOWebSocket
import WovenProtocol

/// The separately launched browser UI. Only the browser and this process see
/// the launch key. The HTTP server serves public assets and never returns it.
struct WebInterface: Sendable {
  private struct Asset: Sendable {
    let type: String
    let bytes: ByteBuffer
  }

  let key = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
  private var assets: [String: Asset] = [:]

  static func host(port: Int) -> String {
    port == 80 ? "127.0.0.1" : "127.0.0.1:\(port)"
  }

  init(folder: URL) throws {
    // Resolve paths once at launch. A request only looks up a literal name.
    let files = try FileManager.default.contentsOfDirectory(at: folder,
      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
    for file in files {
      let type: String
      switch file.lastPathComponent {
      case "index.html", "sandbox.html": type = "text/html; charset=utf-8"
      case "FONT_LICENSES.txt": type = "text/plain; charset=utf-8"
      default:
        switch file.pathExtension {
        case "js": type = "text/javascript; charset=utf-8"
        case "css": type = "text/css; charset=utf-8"
        case "svg": type = "image/svg+xml"
        case "png": type = "image/png"
        case "ttf": type = "font/ttf"
        default: continue
        }
      }
      let properties = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard properties.isRegularFile == true, properties.isSymbolicLink != true else { continue }
      assets["/" + file.lastPathComponent] = Asset(type: type, bytes: ByteBuffer(bytes: try Data(contentsOf: file)))
    }
    guard let index = assets["/index.html"], assets["/app.js"] != nil,
          assets["/artifact-state.js"] != nil, assets["/sandbox.html"] != nil else {
      throw ServerCommand.UsageError(description: "No Woven Matter web interface in \(folder.path). Pass --assets PATH.")
    }
    assets["/"] = index
  }

  /// The browser requests either this machine or an identifier. The actual
  /// address is always looked up on the local server after authentication.
  static func accepts(_ head: HTTPRequestHead, host: String) -> Bool {
    let id = head.uri.dropFirst("/socket/".count)
    let peer = head.uri.hasPrefix("/socket/") && !id.isEmpty && id.utf8.count <= 128
      && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    return (head.uri == "/socket" || peer)
      && head.headers["Host"] == [host]
      && head.headers["Origin"] == ["http://" + host]
      && (head.headers["Sec-Fetch-Site"].isEmpty || head.headers["Sec-Fetch-Site"] == ["same-origin"])
      && !head.headers.contains(name: "Sec-WebSocket-Origin")
  }

  func asset(_ head: HTTPRequestHead, host: String) -> (HTTPResponseHead, ByteBuffer)? {
    guard head.method == .GET, head.headers["Host"] == [host],
          !head.headers.contains(name: "Upgrade"), !head.headers.contains(name: "Transfer-Encoding"),
          !head.headers.contains(name: "Content-Length"), let file = assets[head.uri] else { return nil }
    // The app renderer is a separate response, sandboxed to an opaque origin
    // even if opened outside the frame. No inline script in the UI itself.
    let sandbox = head.uri == "/sandbox.html"
    let policy = sandbox
      ? "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
        + "img-src data:; font-src data:; frame-src 'self' about:; frame-ancestors 'self'; form-action 'none'; base-uri 'none'"
      : "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self' ws://\(host); "
        + "img-src 'self' data: blob:; font-src 'self'; frame-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'; worker-src 'none'"
    let headers: HTTPHeaders = [
      "Connection": "close", "Content-Type": file.type, "Content-Length": String(file.bytes.readableBytes),
      "Cache-Control": "no-store", "Content-Security-Policy": policy, "Referrer-Policy": "no-referrer",
      "Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Resource-Policy": "same-origin",
      "X-Content-Type-Options": "nosniff", "X-Frame-Options": sandbox ? "SAMEORIGIN" : "DENY",
    ]
    return (HTTPResponseHead(version: .http1_1, status: .ok, headers: headers), file.bytes)
  }
}

/// The HTTP upgrade proves only the origin. Another user on the same computer
/// can fake that, so keep the handshake size and time limits until the first
/// frame proves possession of the random fragment printed to the terminal.
final class WebLaunchGate: ChannelInboundHandler, RemovableChannelHandler {
  typealias InboundIn = WebSocketFrame
  private let key: String
  private let success: @Sendable () throws -> Void
  private let access: EventLoopPromise<Void>

  init(channel: any Channel, key: String, success: @escaping @Sendable () throws -> Void) {
    self.key = key
    self.success = success
    access = channel.eventLoop.makePromise(of: Void.self)
    channel.closeFuture.whenComplete { [access] _ in access.fail(ConnectionClosed()) }
  }

  var unlocked: EventLoopFuture<Void> { access.futureResult }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let frame = unwrapInboundIn(data)
    guard frame.fin, frame.opcode == .text, frame.maskKey != nil, frame.length == key.utf8.count,
          zip(frame.unmaskedData.readableBytesView, key.utf8).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else {
      access.fail(ConnectionClosed())
      context.close(promise: nil)
      return
    }
    do {
      try success()
      context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
      access.succeed(())
    } catch {
      context.close(promise: nil)
    }
  }
}
