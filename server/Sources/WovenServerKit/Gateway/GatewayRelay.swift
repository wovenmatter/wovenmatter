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
/// and nowhere else. Before each message the server is resolved again, so a
/// server turned off, removed, or given other values ends the relay.
final class GatewayRelay: Sendable {
  private let input: AsyncStream<Data>.Continuation
  private let closed = Flag()
  /// The relay's work, cancelled on close so a stalled request ends with it.
  private let work = Mutex<Task<Void, Never>?>(nil)

  /// `deliver` takes each line for the agent; `end` is called once the
  /// server is gone, so the bridge can close. It may be called more than once.
  init(name: String, directory: @escaping @Sendable () async -> String, gateway: GatewayService,
       deliver: @escaping @Sendable (Data) -> Void, end: @escaping @Sendable () -> Void) {
    let (lines, input) = AsyncStream<Data>.makeStream()
    self.input = input
    let closed = closed
    let task = Task {
      var upstream: (any GatewayUpstream)?
      var opened: ResolvedGatewayServer?
      for await line in lines {
        if closed.isSet { break }
        let message = try? JSONDecoder().decode(JSONValue.self, from: line)
        func fail(_ text: String) {
          if let message, let reply = GatewayRelay.error(to: message, text) { deliver(reply) }
        }
        let server: ResolvedGatewayServer
        do {
          server = try await gateway.store.resolved(name)
        } catch {
          fail("\(error)")
          if upstream != nil { break }
          continue
        }
        if let opened, opened != server {
          fail("\(name) changed in Woven Matter. Start the chat again to use it.")
          break
        }
        if upstream == nil {
          do {
            switch server.transport {
            case .command:
              upstream = try CommandUpstream(server: server, directory: await directory(), deliver: deliver, end: end)
            case .http:
              upstream = HTTPUpstream(server: server, oauth: gateway.oauth, deliver: deliver)
            }
            opened = server
          } catch {
            fail("\(error)")
            continue
          }
        }
        await upstream?.handle(line)
      }
      // Cleaned up outside this task, which a close cancels.
      let started = upstream
      await Task { await started?.close() }.value
      end()
    }
    work.withLock { $0 = task }
  }

  func receive(_ line: Data) { input.yield(line) }

  /// Ends the relay; lines still queued are dropped.
  func close() {
    closed.set()
    input.finish()
    work.withLock { $0?.cancel() }
  }

  /// A JSON-RPC error answering `message`, when it is a request.
  static func error(to message: JSONValue, _ text: String) -> Data? {
    guard message["method"]?.string != nil, let id = message["id"], id != .null else { return nil }
    return try? Wire.encoder.encode(JSONValue.object([
      "jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .integer(-32001), "message": .string(text)]),
    ]))
  }
}

private final class Flag: Sendable {
  private let value = Mutex(false)
  var isSet: Bool { value.withLock { $0 } }
  func set() { value.withLock { $0 = true } }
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
    let found: String?
    if command.contains("/") {
      let path = command.hasPrefix("/") ? command : URL(fileURLWithPath: directory).appendingPathComponent(command).path
      found = FileManager.default.isExecutableFile(atPath: path) ? path : nil
    } else {
      found = ChildProcess.find(command, path: ChildProcess.environment(environment)["PATH"])
    }
    guard found != nil else {
      throw GatewayFailure("\(server.name) runs \(command), which isn't installed on the machine running this chat.")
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
  /// A new handshake after the server forgot the session, which every
  /// request that found it gone waits for.
  private var reopening: Task<Void, Never>?
  private var listening: (id: UUID, task: Task<Void, Never>)?
  private var calls: [UUID: Task<Void, Never>] = [:]
  private var closed = false
  /// The last new handshake failed: the next request tries again.
  private var lost = false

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
    if method == "initialize" {
      handshake = line
      await post(line, message: message)
    } else if Self.isRequest(message) {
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

  private static func isRequest(_ message: JSONValue) -> Bool {
    message["method"]?.string != nil && message["id"].map { $0 != .null } == true
  }

  private func finished(_ id: UUID) { calls[id] = nil }

  func close() async {
    closed = true
    listening?.task.cancel()
    listening = nil
    reopening?.cancel()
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

  private var signInText: String { "Sign in to \(server.name) in Woven Matter: Settings → MCP → MCP Gateway." }

  /// Sends one message, passes on what answers it, and answers a request the
  /// server left unanswered. `quietly` sends the relay's own new handshake,
  /// after the server forgot the session: nothing of it reaches the agent.
  private func post(_ line: Data, message: JSONValue, quietly: Bool = false, retried: Bool = false) async {
    if !quietly, lost {
      lost = false
      reopen()
    }
    if !quietly, let reopening { await reopening.value }
    var request = await request("POST")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.httpBody = line
    let sentSession = sessionID
    let sentToken = request.value(forHTTPHeaderField: "Authorization").flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : nil }
    let isRequest = Self.isRequest(message)
    let isHandshake = message["method"]?.string == "initialize"
    let response: GatewayHTTP.Response
    do {
      response = try await GatewayHTTP.send(request, timeout: isHandshake ? 60 : 3600)
    } catch {
      if !quietly { fail(message, "\(server.name) couldn't be reached.") }
      return
    }
    switch response.status {
    case 200..<300:
      if isHandshake, let issued = response.header("mcp-session-id") { sessionID = issued }
      let answered = response.status == 202 ? false
        : await pass(response, quietly: quietly, answering: isRequest ? message["id"] : nil, handshake: isHandshake)
      if isRequest, !answered, !quietly { fail(message, "\(server.name) didn't answer.") }
    case 401 where !retried:
      // The server may have revoked the token early: refresh it once.
      if let sentToken, let next = await oauth.accessToken(server, refused: sentToken), next != sentToken {
        await post(line, message: message, quietly: quietly, retried: true)
      } else if !quietly {
        fail(message, signInText)
      }
    case 401:
      if !quietly { fail(message, signInText) }
    case 404 where sentSession != nil && !isHandshake && !retried && !quietly:
      // The server forgot the session: open a new one as the agent did, once
      // for every request that found it gone, then send again.
      if sessionID == sentSession { reopen() }
      await post(line, message: message, retried: true)
    case 300..<400:
      if !quietly { fail(message, "\(server.name) answered with a redirect, which Woven Matter does not follow.") }
    default:
      if !quietly { fail(message, "\(server.name) answered HTTP \(response.status).") }
    }
  }

  private func reopen() {
    guard reopening == nil, let handshake, let opening = try? JSONDecoder().decode(JSONValue.self, from: handshake) else { return }
    sessionID = nil
    protocolVersion = nil
    listening?.task.cancel()
    listening = nil
    reopening = Task {
      await self.post(handshake, message: opening, quietly: true, retried: true)
      if let initialized = try? Wire.encoder.encode(JSONValue.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")])) {
        await self.post(initialized, message: .object(["method": .string("notifications/initialized")]), quietly: true, retried: true)
      }
      self.reopened()
    }
  }

  private func reopened() {
    reopening = nil
    // A server that forgot one session issues another; without one, the
    // handshake failed.
    guard sessionID != nil else {
      lost = true
      return
    }
    listen()
  }

  /// Passes on a JSON or event-stream answer, one line per message, and says
  /// whether the request `answering` names got its answer. A stream is left
  /// once that answer has come.
  private func pass(_ response: GatewayHTTP.Response, quietly: Bool, answering id: JSONValue?, handshake: Bool) async -> Bool {
    var answered = false
    func forward(_ message: JSONValue) {
      if let id, message["id"] == id, message["method"] == nil {
        answered = true
        if handshake, let version = message["result"]?["protocolVersion"]?.string { protocolVersion = version }
      }
      guard !quietly, let data = try? Wire.encoder.encode(message) else { return }
      deliver(data)
    }
    if response.header("content-type")?.lowercased().hasPrefix("text/event-stream") == true {
      var parser = OpenCodeSSEParser()
      do {
        reading: for try await chunk in response.body {
          for message in parser.append(chunk) {
            forward(message)
            if answered { break reading }
          }
          // An event that never ends is dropped with its stream.
          if parser.buffered > 64 << 20 { break reading }
        }
      } catch {}
    } else if let data = try? await response.data(limit: 64 << 20), !data.isEmpty,
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) {
      for message in decoded.array ?? [decoded] { forward(message) }
    }
    return answered
  }

  private func fail(_ message: JSONValue, _ text: String) {
    if let reply = GatewayRelay.error(to: message, text) { deliver(reply) }
  }

  /// The GET stream for what the server sends unasked, opened again while
  /// the session lasts. A server that offers none says 405; one that forgot
  /// the session says 404, and the next request opens a new one.
  private func listen() {
    guard listening == nil, !closed else { return }
    let id = UUID()
    let task = Task {
      var wait = Duration.seconds(1)
      while !Task.isCancelled {
        var request = await self.request("GET")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let response = try? await GatewayHTTP.send(request, timeout: 3600)
        // A server that refuses the stream for good (405 for none, 404 for a
        // forgotten session) isn't asked again; a busy one is.
        if let response, (400..<500).contains(response.status), response.status != 408, response.status != 429 { break }
        if let response, response.status == 200,
           response.header("content-type")?.lowercased().hasPrefix("text/event-stream") == true {
          _ = await self.pass(response, quietly: false, answering: nil, handshake: false)
          wait = .seconds(1)
        } else {
          wait = min(wait * 2, .seconds(60))
        }
        try? await Task.sleep(for: wait)
      }
      self.stoppedListening(id)
    }
    listening = (id, task)
  }

  private func stoppedListening(_ id: UUID) {
    if listening?.id == id { listening = nil }
  }
}
