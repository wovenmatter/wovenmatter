import Foundation
import Testing
import WovenProtocol
@testable import WovenServerKit

/// An isolated server and its actual Unix socket. No provider or system
/// credential store, even for the second machine on the stand-in tailnet.
private func machine(_ folder: URL, tailnet: StandInTailnet) async throws -> (WovenServer, String) {
  let socket = try SocketFolder.path("server.sock", for: folder)
  var options = WovenServer.Options(dataFolder: folder, socketPath: socket, listen: ("127.0.0.1", 0),
    appVersion: "test", machineName: folder.lastPathComponent, tailnet: tailnet, runtimes: [StandInRuntime()])
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  return (try await WovenServer.start(options), socket)
}

private func browser(port: Int, key: String, machineID: String? = nil) async throws -> any MessageTransport {
  let host = "127.0.0.1:\(port)"
  let path = machineID.map { "/socket/\($0)" } ?? "/socket"
  let transport = try await connectWebSocket(.tcp(host: "127.0.0.1", port: port),
    request: .init(version: .http1_1, method: .GET, uri: path,
                   headers: ["Host": host, "Origin": "http://" + host, "Sec-Fetch-Site": "same-origin"]))
  try transport.send(key)
  return transport
}

private func next(_ transport: any MessageTransport) async throws -> Message? {
  for try await text in transport.incoming { return try Message(text: text) }
  return nil
}

/// Exercise the browser path end to end, including a real subscription, a
/// second machine and rejection of direct server requests at both boundaries.
@Test(.timeLimit(.minutes(1)))
func browserBridgeUsesTheLocalServerAndOnlyItsKnownPeers() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let localFolder = folder.appendingPathComponent("local")
  let peerFolder = folder.appendingPathComponent("peer")
  defer { try? FileManager.default.removeItem(at: folder) }
  let tailnet = StandInTailnet()
  let (peer, _) = try await machine(peerFolder, tailnet: StandInTailnet())
  let (local, socket) = try await machine(localFolder, tailnet: tailnet)
  for file in ["index.html", "app.js", "artifact-state.js", "sandbox.html"] {
    try Data("UI".utf8).write(to: folder.appendingPathComponent(file))
  }
  let web = try WebInterface(folder: folder)
  let listener = try await Listener.startWeb(web, port: 0, accept: WebBridge(socket: socket, appVersion: "test").serve)
  let port = try #require(listener.port)
  let result = await Task {
    try await exercise(web, port: port, socket: socket, tailnet: tailnet, local: local, peer: peer)
  }.result
  await listener.stop()
  let stale = try await Listener.startWeb(web, port: 0, accept: WebBridge(socket: socket, appVersion: "stale").serve)
  let old = try await browser(port: #require(stale.port), key: web.key)
  if case .reply("hello", .failure(let error)) = try await next(old) {
    #expect(error.code == .refused && error.message.contains("--web"))
  } else { Issue.record("Expected the old launcher to request a restart") }
  old.close()
  await stale.stop()
  await local.stop()
  await peer.stop()
  try result.get()
}

private func exercise(_ web: WebInterface, port: Int, socket: String, tailnet: StandInTailnet,
                      local: WovenServer, peer: WovenServer) async throws {
  let wrong = try await browser(port: port, key: String(repeating: "x", count: web.key.count))
  #expect((try? await next(wrong)) == nil)
  let unknown = try await browser(port: port, key: web.key, machineID: "unknown")
  #expect(try await next(unknown) == nil)

  let page = try await browser(port: port, key: web.key)
  defer { page.close() }
  guard case .hello(let here) = try await next(page) else { Issue.record("Expected a local hello"); return }
  #expect(here.machine.id == local.machineID)
  try page.send(Message.request(id: "list", method: SubscribeMachines.method, params: .object([:])).text())
  guard case .reply("list", .success(let list)) = try await next(page) else { Issue.record("Expected machines"); return }
  #expect(try list.decode([MachineStatus].self).count == 1)
  tailnet.setMachines([TailnetMachine(name: "peer", host: "127.0.0.1", port: try #require(peer.port))])
  await local.discoverMachines()
  var linked = false
  while !linked, let event = try await next(page) {
    if case .event("list", let data) = event,
       try data.decode([MachineStatus].self).contains(where: { $0.machine.id == peer.machineID && $0.online }) { linked = true }
  }
  try #require(linked)

  let remote = try await browser(port: port, key: web.key, machineID: peer.machineID)
  defer { remote.close() }
  guard case .hello(let there) = try await next(remote) else { Issue.record("Expected a peer hello"); return }
  #expect(there.machine.id == peer.machineID)
  let start = StartSession(runtime: StandInRuntime.kind, title: "Remote chat", text: "Hello from the browser")
  try remote.send(Message.request(id: "start", method: StartSession.method, params: JSONValue(encoding: start)).text())
  guard case .reply("start", .success(let session)) = try await next(remote) else { Issue.record("Expected a session"); return }
  #expect(try session.decode(Session.self).machineID == peer.machineID)
  try remote.send(Message.request(id: "bad", method: ServerLog.method, params: .object([:])).text())
  guard case .reply("bad", .failure(let denied)) = try await next(remote) else { Issue.record("Expected refusal"); return }
  #expect(denied.code == .refused)
  try remote.send(Message.hello(Hello(role: .server, machine: here.machine, appVersion: "test")).text())
  #expect(try await next(remote) == nil)

  // Skip the bridge entirely. Both servers must enforce the role on their own.
  let tcp = Endpoint.tcp(host: "127.0.0.1", port: try #require(peer.port))
  for endpoint in [Endpoint.unix(path: socket), tcp] {
    let direct = Client(transport: try await connectWebSocket(endpoint))
    let server = try await direct.open(Hello(role: .browser, machine: here.machine, appVersion: "test"))
    do {
      _ = try await direct.call(ServerLog(machineID: server.machine.id))
      Issue.record("A browser role could read the server log")
    } catch let error as ProtocolError {
      #expect(error.code == .refused)
    }
    await direct.close()
  }
}
