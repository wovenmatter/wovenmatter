import Foundation
import WovenProtocol
import WovenServerCore

/// The UI's native half. The browser supplies only a machine identifier.
/// The local server provides the address and the peer must identify itself
/// before any browser request can pass. Nothing here opens a library.
struct WebBridge: Sendable {
  let socket: String
  let appVersion: String

  private func hello() -> Hello {
    Hello(role: .browser, machine: Machine(id: "ui-" + UUID().uuidString.lowercased(), name: "Woven Matter"),
          appVersion: appVersion)
  }

  private func checkRelease(_ server: Hello) throws {
    guard server.appVersion == appVersion else {
      throw ProtocolError(.refused, "The server and web UI are different releases. Restart --web and open the new link.")
    }
  }

  private func destination(_ id: String?) async throws -> Endpoint {
    let local = Endpoint.unix(path: socket)
    guard let id else { return local }
    let client = Client(transport: try await connectWebSocket(local))
    let deadline = Task {
      try await Task.sleep(for: .seconds(10))
      await client.close()
    }
    defer { deadline.cancel() }
    do {
      let server = try await client.open(hello())
      try checkRelease(server)
      let machines = try await client.call(ListMachines())
      await client.close()
      if server.machine.id == id { return local }
      guard let peer = machines.first(where: { $0.machine.id == id && !$0.isThisMachine && $0.online }),
            let address = peer.address, let port = peer.port else { throw ConnectionClosed() }
      return .tcp(host: address, port: port)
    } catch {
      await client.close()
      throw error
    }
  }

  func serve(_ browser: WebSocketTransport, machineID: String?) async {
    defer { browser.close() }
    var opened = false
    do {
      let endpoint = try await destination(machineID)
      let server = try await connectWebSocket(endpoint)
      defer { server.close() }
      try server.send(Message.hello(hello()).text())
      let deadline = Task {
        try await Task.sleep(for: .seconds(10))
        server.close()
      }
      defer { deadline.cancel() }
      var messages = server.incoming.makeAsyncIterator()
      guard let first = try await messages.next(), case .hello(let remote) = try Message(text: first),
            remote.role == .server, machineID == nil || remote.machine.id == machineID else { return }
      deadline.cancel()
      if case .unix = endpoint { try checkRelease(remote) }
      try browser.send(first)
      opened = true
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
          // A page can never supply its own hello, answer a reverse request
          // or bypass the method check through ambiguous JSON.
          for try await text in browser.incoming {
            let request = try Message(text: text)
            guard case .request(let id, let method, _) = request else { throw ConnectionClosed() }
            guard BrowserMethods.allowed.contains(method) else {
              let error = ProtocolError(.refused, "This action is unavailable in the browser.")
              try browser.send(Message.reply(id: id, result: .failure(error)).text())
              continue
            }
            try await server.sendWhenWritten(request.text())
          }
        }
        group.addTask {
          for try await text in server.incoming {
            try await browser.sendWhenWritten(text)
          }
        }
        defer {
          group.cancelAll()
          server.close()
          browser.close()
        }
        _ = try await group.next()
      }
    } catch let error as ProtocolError where !opened {
      try? await browser.sendWhenWritten(Message.reply(id: "hello", result: .failure(error)).text())
    } catch {
      // The UI reconnects on close. Never retry a request here: the server
      // may have done the work even if no reply arrived.
    }
  }
}
