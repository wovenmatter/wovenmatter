import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import WovenProtocol

/// One bridge's MCP relayed to one gateway server: the agent's lines go to
/// the server and the server's come back, in order. A command server runs as
/// this server's child in the session's folder; a URL server is reached over
/// Streamable HTTP with its headers and Woven Matter's sign-in, added here
/// and nowhere else.
final class GatewayRelay: Sendable {
  private let input: AsyncStream<Data>.Continuation
  private let worker: Task<Void, Never>

  /// `deliver` takes each line for the agent; `end` is called once when
  /// the server is gone, so the bridge can close.
  init(name: String, directory: @escaping @Sendable () async -> String, gateway: GatewayService,
       deliver: @escaping @Sendable (Data) -> Void, end: @escaping @Sendable () -> Void) {
    let (lines, input) = AsyncStream<Data>.makeStream()
    self.input = input
    worker = Task {
      var upstream: (any GatewayUpstream)?
      var failure: String?
      for await line in lines {
        if upstream == nil, failure == nil {
          do {
            let server = try await gateway.store.resolved(name)
            switch server.transport {
            case .command:
              upstream = try CommandUpstream(server: server, directory: await directory(), deliver: deliver, end: end)
            case .http:
              upstream = HTTPUpstream(server: server, oauth: gateway.oauth, deliver: deliver)
            }
          } catch {
            failure = "\(error)"
          }
        }
        if let upstream {
          await upstream.handle(line)
        } else if let failure, let message = try? JSONDecoder().decode(JSONValue.self, from: line),
                  let reply = GatewayRelay.error(to: message, failure) {
          deliver(reply)
        }
      }
      await upstream?.close()
    }
  }

  func receive(_ line: Data) { input.yield(line) }

  func close() { input.finish() }

  /// A JSON-RPC error answering `message`, when it is a request.
  static func error(to message: JSONValue, _ text: String) -> Data? {
    guard message["method"]?.string != nil, let id = message["id"], id != .null else { return nil }
    return try? Wire.encoder.encode(JSONValue.object([
      "jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .integer(-32001), "message": .string(text)]),
    ]))
  }
}

protocol GatewayUpstream: Sendable {
  func handle(_ line: Data) async
  func close() async
}

/// A command server, started by this server for one bridge and stopped with it.
private final class CommandUpstream: GatewayUpstream {
  private let process: ChildProcess

  init(server: ResolvedGatewayServer, directory: String, deliver: @escaping @Sendable (Data) -> Void,
       end: @escaping @Sendable () -> Void) throws {
    guard case .command(let command, let arguments, let environment) = server.transport else {
      throw GatewayFailure("\(server.name) is not a command.")
    }
    process = try ChildProcess(executable: command, arguments: arguments, directory: directory, environment: environment)
    let lines = process.lines
    Task {
      for await line in lines { deliver(Data(line.utf8)) }
      end()
    }
  }

  func handle(_ line: Data) async { process.send(String(decoding: line, as: UTF8.self)) }

  func close() async { await process.stop() }
}

/// A URL server over Streamable HTTP. The handshake goes first and alone;
/// then each request is its own POST, answered as JSON or as an event stream,
/// and a GET stream carries what the server sends unasked.
private actor HTTPUpstream: GatewayUpstream {
  private let server: ResolvedGatewayServer
  private let url: URL
  private let headers: [String: String]
  private let oauth: GatewayOAuth
  private let deliver: @Sendable (Data) -> Void
  private var sessionID: String?
  private var protocolVersion: String?
  private var handshake: Data?
  private var listening: Task<Void, Never>?
  private var calls: [UUID: Task<Void, Never>] = [:]
  private var closed = false

  init(server: ResolvedGatewayServer, oauth: GatewayOAuth, deliver: @escaping @Sendable (Data) -> Void) {
    self.server = server
    if case .http(let url, let headers) = server.transport {
      self.url = url
      self.headers = headers
    } else {
      self.url = URL(fileURLWithPath: "/")
      self.headers = [:]
    }
    self.oauth = oauth
    self.deliver = deliver
  }

  func handle(_ line: Data) async {
    guard !closed, let message = try? JSONDecoder().decode(JSONValue.self, from: line) else { return }
    let method = message["method"]?.string
    let isRequest = method != nil && message["id"].map { $0 != .null } == true
    if method == "initialize" {
      handshake = line
      await post(line, message: message)
    } else if isRequest {
      // Requests run side by side, so a long tool call holds up nothing.
      let id = UUID()
      calls[id] = Task {
        await self.post(line, message: message)
        self.finished(id)
      }
    } else {
      // Notifications and answers to the server's own requests, in order.
      await post(line, message: message)
      if method == "notifications/initialized" { listen() }
    }
  }

  private func finished(_ id: UUID) { calls[id] = nil }

  func close() async {
    closed = true
    listening?.cancel()
    for call in calls.values { call.cancel() }
    calls.removeAll()
    guard let sessionID else { return }
    var request = await request("DELETE")
    request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
    _ = try? await GatewayHTTP.send(request, timeout: 5)
  }

  private func request(_ method: String) async -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = method
    let token = await oauth.accessToken(server)
    for (name, value) in headers where !(token != nil && name.lowercased() == "authorization") {
      request.setValue(value, forHTTPHeaderField: name)
    }
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
    if let protocolVersion { request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
    return request
  }

  /// Sends one message and passes on what answers it. `quietly` sends it for
  /// the relay's own sake, after the server forgot the session: nothing of
  /// it reaches the agent.
  private func post(_ line: Data, message: JSONValue, quietly: Bool = false, retried: Bool = false) async {
    var request = await request("POST")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.httpBody = line
    let sentToken = request.value(forHTTPHeaderField: "Authorization").flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : nil }
    let response: GatewayHTTP.Response
    do {
      response = try await GatewayHTTP.send(request, timeout: 3600)
    } catch {
      if !quietly { fail(message, "\(server.name) couldn't be reached.") }
      return
    }
    let isHandshake = message["method"]?.string == "initialize"
    switch response.status {
    case 200..<300:
      if isHandshake, let issued = response.header("mcp-session-id") { sessionID = issued }
      guard response.status != 202 else { return }
      await pass(response, quietly: quietly, handshakeID: isHandshake ? message["id"] : nil)
    case 401 where !retried:
      // The server may have revoked the token early: refresh it once.
      if let sentToken, let next = await oauth.accessToken(server, refused: sentToken), next != sentToken {
        await post(line, message: message, quietly: quietly, retried: true)
      } else if !quietly {
        fail(message, "Sign in to \(server.name) in Woven Matter: Settings → MCP → MCP Gateway.")
      }
    case 401:
      if !quietly { fail(message, "Sign in to \(server.name) in Woven Matter: Settings → MCP → MCP Gateway.") }
    case 404 where sessionID != nil && !isHandshake && !retried:
      // The server forgot the session: open a new one as the agent did, then send again.
      sessionID = nil
      protocolVersion = nil
      if let handshake, let opening = try? JSONDecoder().decode(JSONValue.self, from: handshake) {
        await post(handshake, message: opening, quietly: true, retried: true)
        if let initialized = try? Wire.encoder.encode(JSONValue.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")])) {
          await post(initialized, message: .object(["method": .string("notifications/initialized")]), quietly: true, retried: true)
        }
      }
      await post(line, message: message, quietly: quietly, retried: true)
    case 300..<400:
      if !quietly { fail(message, "\(server.name) answered with a redirect, which Woven Matter does not follow.") }
    default:
      if !quietly { fail(message, "\(server.name) answered HTTP \(response.status).") }
    }
  }

  /// Passes on a JSON or event-stream answer, one line per message.
  private func pass(_ response: GatewayHTTP.Response, quietly: Bool, handshakeID: JSONValue?) async {
    let deliver = deliver
    func forward(_ message: JSONValue) {
      if let handshakeID, message["id"] == handshakeID, let version = message["result"]?["protocolVersion"]?.string {
        protocolVersion = version
      }
      guard !quietly, let data = try? Wire.encoder.encode(message) else { return }
      deliver(data)
    }
    if response.header("content-type")?.lowercased().hasPrefix("text/event-stream") == true {
      var parser = OpenCodeSSEParser()
      do {
        for try await chunk in response.body {
          for message in parser.append(chunk) { forward(message) }
        }
      } catch {}
    } else if let data = try? await response.data(limit: 64 << 20), !data.isEmpty,
              let message = try? JSONDecoder().decode(JSONValue.self, from: data) {
      forward(message)
    }
  }

  private func fail(_ message: JSONValue, _ text: String) {
    if let reply = GatewayRelay.error(to: message, text) { deliver(reply) }
  }

  /// The GET stream for what the server sends unasked, kept open while it
  /// answers one; a server that offers none says 405.
  private func listen() {
    guard listening == nil else { return }
    listening = Task {
      var wait = Duration.seconds(1)
      while !Task.isCancelled {
        var request = await self.request("GET")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        guard let response = try? await GatewayHTTP.send(request, timeout: 3600), response.status == 200,
              response.header("content-type")?.lowercased().hasPrefix("text/event-stream") == true else { return }
        await self.pass(response, quietly: false, handshakeID: nil)
        try? await Task.sleep(for: wait)
        wait = min(wait * 2, .seconds(30))
      }
    }
  }
}
