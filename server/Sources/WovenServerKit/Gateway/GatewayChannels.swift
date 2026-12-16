import Foundation
import Synchronization
import WovenProtocol

/// The MCP gateway for the channels. The channels runtime reaches its tools over its
/// own connection to the server, not a bridge, so this server is the MCP
/// client: one connection to each gateway server, through the same relay a
/// session's bridge gets, shared by every channel. A command server starts in
/// the home folder of this machine.
actor GatewayChannels {
  private let gateway: GatewayService
  /// Each open connection, with its server as it was set up then.
  private var connections: [String: (client: GatewayClient, server: GatewayServer)] = [:]
  /// Called when a server says its tools changed, so the channels ask again.
  private let changed: @Sendable () -> Void

  init(gateway: GatewayService, changed: @escaping @Sendable () -> Void) {
    self.gateway = gateway
    self.changed = changed
  }

  /// Each server the channels get now, with its tools (`servers`); a server
  /// that doesn't answer in time is left out, and `incomplete` says to ask
  /// again.
  func list() async -> JSONValue {
    let names = await gateway.store.launchNames()
    for name in connections.keys where !names.contains(name) { connections.removeValue(forKey: name)?.client.close() }
    var clients: [String: GatewayClient] = [:]
    for name in names { clients[name] = await connection(name) }
    let listed = await withTaskGroup(of: (String, JSONValue?).self) { group in
      for (name, client) in clients {
        group.addTask { (name, try? await Self.tools(client)) }
      }
      var listed: [String: JSONValue] = [:]
      for await (name, tools) in group { if let tools { listed[name] = tools } }
      return listed
    }
    return .object([
      "servers": .array(names.compactMap { name in listed[name].map { .object(["server": .string(name), "tools": $0]) } }),
      "incomplete": .bool(listed.count < names.count),
    ])
  }

  /// Every page of a server's tools, up to a limit.
  private static func tools(_ client: GatewayClient) async throws -> JSONValue {
    var tools: [JSONValue] = []
    var cursor: JSONValue?
    for _ in 0..<20 {
      let page = try await client.request("tools/list", params: cursor.map { ["cursor": $0] } ?? [:], timeout: 30)
      tools += page["tools"]?.array ?? []
      guard let next = page["nextCursor"], next != .null else { break }
      cursor = next
    }
    return .array(tools)
  }

  /// Closes every connection, for when the channels stop here; the next ask opens them again.
  func closeAll() {
    for open in connections.values { open.client.close() }
    connections.removeAll()
  }

  /// One tool call, answered as MCP answers it.
  func call(server: String, name: String, arguments: JSONValue) async -> JSONValue {
    guard await gateway.store.launchNames().contains(server) else {
      return Self.error("\(server) is not in Woven Matter's MCP gateway, or is turned off there.")
    }
    do {
      return try await connection(server).request("tools/call", params: ["name": .string(name), "arguments": arguments],
                                                   timeout: 3600)
    } catch {
      return Self.error("\(error)")
    }
  }

  /// The open connection to `name`, or a new one when it ended or the
  /// server was set up differently since.
  private func connection(_ name: String) async -> GatewayClient {
    let server = await gateway.store.config().servers.first { $0.name == name }
    if let open = connections[name], !open.client.isEnded, open.server == server { return open.client }
    connections[name]?.client.close()
    let client = GatewayClient(name: name, gateway: gateway, changed: changed)
    if let server { connections[name] = (client, server) }
    return client
  }

  private static func error(_ text: String) -> JSONValue {
    .object(["content": .array([.object(["type": .string("text"), "text": .string(text)])]), "isError": .bool(true)])
  }
}

final class GatewayChannelsLink: Sendable {
  private let channels = Mutex<GatewayChannels?>(nil)
  func attach(_ value: GatewayChannels) { channels.withLock { $0 = value } }
  var current: GatewayChannels? { channels.withLock { $0 } }
}

/// An MCP client over one gateway relay: the handshake once, then requests
/// matched to their answers by id. Of the server's requests, only `ping` is
/// answered.
final class GatewayClient: Sendable {
  private struct State {
    var nextID = 1
    var waiting: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    var ended = false
    var opening: Task<Void, any Error>?
  }

  private let name: String
  private let state = Mutex(State())
  private let relay = Mutex<GatewayRelay?>(nil)

  init(name: String, gateway: GatewayService, changed: @escaping @Sendable () -> Void) {
    self.name = name
    let opened = gateway.relay(owner: .outside, server: name, deliver: { [weak self] line in
      self?.receive(line, changed: changed)
    }, end: { [weak self] in
      self?.ended()
    })
    relay.withLock { $0 = opened }
  }

  /// The relay is gone: every request still waiting fails.
  private func ended() {
    let waiting = state.withLock { state in
      state.ended = true
      defer { state.waiting.removeAll() }
      return Array(state.waiting.values)
    }
    for continuation in waiting { continuation.resume(throwing: GatewayFailure("\(name) stopped.")) }
  }

  var isEnded: Bool { state.withLock { $0.ended } }

  func close() {
    relay.withLock { $0?.close() }
  }

  /// The result of one request, after the handshake.
  func request(_ method: String, params: [String: JSONValue] = [:], timeout: Double) async throws -> JSONValue {
    try await opened()
    return try await send(method, params: params, timeout: timeout)
  }

  private func opened() async throws {
    let opening = state.withLock { state -> Task<Void, any Error> in
      if let opening = state.opening { return opening }
      let opening = Task {
        _ = try await self.send("initialize", params: [
          "protocolVersion": .string("2025-06-18"), "capabilities": .object([:]),
          "clientInfo": .object(["name": .string("Woven Matter channels"), "version": .string("current")]),
        ], timeout: 60)
        self.write(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]))
      }
      state.opening = opening
      return opening
    }
    do {
      try await opening.value
    } catch {
      // A failed handshake is tried again by the next request.
      state.withLock { if $0.opening == opening { $0.opening = nil } }
      throw error
    }
  }

  private func send(_ method: String, params: [String: JSONValue], timeout: Double) async throws -> JSONValue {
    let id = state.withLock { state -> Int? in
      guard !state.ended else { return nil }
      defer { state.nextID += 1 }
      return state.nextID
    }
    guard let id else { throw GatewayFailure("\(name) stopped.") }
    let timer = Task { [weak self] in
      try await Task.sleep(for: .seconds(timeout))
      self?.answer(id, with: .failure(GatewayFailure("\(self?.name ?? "The server") didn't answer in time.")))
    }
    defer { timer.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
      let ended = state.withLock { state in
        if !state.ended { state.waiting[id] = continuation }
        return state.ended
      }
      if ended { return continuation.resume(throwing: GatewayFailure("\(name) stopped.")) }
      write(.object(["jsonrpc": .string("2.0"), "id": .integer(Int64(id)), "method": .string(method), "params": .object(params)]))
    }
  }

  private func write(_ message: JSONValue) {
    guard let line = try? Wire.encoder.encode(message) else { return }
    relay.withLock { $0?.receive(line) }
  }

  private func answer(_ id: Int, with result: Result<JSONValue, any Error>) {
    let continuation = state.withLock { $0.waiting.removeValue(forKey: id) }
    continuation?.resume(with: result)
  }

  private func receive(_ line: Data, changed: @Sendable () -> Void) {
    guard let message = try? JSONDecoder().decode(JSONValue.self, from: line) else { return }
    if let method = message["method"]?.string {
      if let id = message["id"], id != .null, method == "ping" {
        write(.object(["jsonrpc": .string("2.0"), "id": id, "result": .object([:])]))
      } else if let id = message["id"], id != .null {
        write(.object(["jsonrpc": .string("2.0"), "id": id,
                       "error": .object(["code": .integer(-32601), "message": .string("Woven Matter's channels don't answer \(method).")])]))
      } else if method == "notifications/tools/list_changed" {
        changed()
      }
      return
    }
    guard case .integer(let raw)? = message["id"] else { return }
    if let error = message["error"] {
      answer(Int(raw), with: .failure(GatewayFailure(error["message"]?.string ?? "\(name) refused the request.")))
    } else {
      answer(Int(raw), with: .success(message["result"] ?? .object([:])))
    }
  }
}
