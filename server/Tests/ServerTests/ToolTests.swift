import Foundation
import NIOCore
import NIOPosix
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private let appVersion = "test"

/// A server whose sessions run the stand-in, which calls Woven tools over the
/// session's own tool socket as a runtime's MCP client does.
private struct TestServer {
  let server: WovenServer
  let socket: String
  let folder: URL

  static func start(name: String, tailnet: StandInTailnet = StandInTailnet(), listen: Bool = false) async throws -> TestServer {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil, appVersion: appVersion,
      machineName: name, tailnet: tailnet, runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    return TestServer(server: try await WovenServer.start(options), socket: socket, folder: folder)
  }

  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return client
  }
}

/// Has the session call one Woven tool and returns the tool call it saved.
/// `fromMachine` is the machine whose app the person sends the turn from.
private func callTool(_ client: Client, from sessionID: String, _ name: String, _ arguments: String,
                      fromMachine: String? = nil) async throws -> ToolCall {
  let subscription = try await client.subscribe(SubscribeSession(sessionID: sessionID))
  _ = try await client.call(SendTurn(sessionID: sessionID, text: "woven \(name) \(arguments)", fromMachine: fromMachine))
  for try await event in subscription.events {
    if case .itemFinished(let item) = event, case .toolCall(let call) = item.content {
      try await client.unsubscribe(subscription.id)
      return call
    }
  }
  throw ToolFailure("The session ended without a tool call.")
}

/// The first message in a session that another session sent, once it is there.
private func messageFromAnotherSession(_ client: Client, in sessionID: String) async throws -> SessionItem? {
  for _ in 0..<400 {
    if let item = try await client.call(SessionItems(sessionID: sessionID)).first(where: { $0.author?.sessionID != nil }) {
      return item
    }
    try await Task.sleep(for: .milliseconds(25))
  }
  return nil
}

@Test(.timeLimit(.minutes(1)))
func aSessionIsRefusedTheToolsOfAGroupItMayNotUse() async throws {
  let machine = try await TestServer.start(name: "Studio")
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let caller = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Planner"))
  let target = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Builder"))
  _ = try await client.call(UpdateSession(sessionID: caller.id, tools: [.notes]))

  let call = try await callTool(client, from: caller.id, "send_to_session",
                                #"{"sessionID":"\#(target.id)","text":"Build the page."}"#)
  #expect(call.failed)
  #expect(try await client.call(SessionItems(sessionID: target.id)).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func aToolForAnotherMachineIsForwardedToItsOwner() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(name: "Studio", tailnet: tailnetA, listen: true)
  let b = try await TestServer.start(name: "Laptop", tailnet: tailnetB, listen: true)
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()

  let onA = try await a.connect(), onB = try await b.connect()
  let caller = try await onA.call(CreateSession(runtime: StandInRuntime.kind, title: "Planner"))
  let target = try await onB.call(CreateSession(runtime: StandInRuntime.kind, title: "Builder"))
  for _ in 0..<400 where try await onA.call(ListSessions()).contains(where: { $0.id == target.id }) == false {
    try await Task.sleep(for: .milliseconds(25))
  }

  let call = try await callTool(onA, from: caller.id, "send_to_session", #"{"sessionID":"\#(target.id)","text":"Run the tests."}"#)
  #expect(!call.failed, "\(call.output ?? "")")

  // The Laptop, which owns the session, saved the message and ran the turn.
  let item = try #require(try await messageFromAnotherSession(onB, in: target.id))
  #expect(item.content == .userMessage(text: "Run the tests."))
  #expect(item.author?.sessionID == caller.id)
  #expect(item.author?.name == "Planner")
}

@Test(.timeLimit(.minutes(1)))
func aUIToolFailsCleanlyWithNoUIConnected() async throws {
  let machine = try await TestServer.start(name: "Studio")
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Browsing"))

  let call = try await callTool(client, from: session.id, "browser", #"{"action":"tabs"}"#)
  #expect(call.failed)
  #expect(call.output?.contains("needs the Woven Matter app open") == true)
}

/// Two linked servers on the tailnet, with a session on the second.
private func twoLinkedMachines() async throws -> (a: TestServer, b: TestServer) {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(name: "Laptop", tailnet: tailnetA, listen: true)
  let b = try await TestServer.start(name: "Server", tailnet: tailnetB, listen: true)
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  return (a, b)
}

/// A window that answers each browser call with its own name as the tab's
/// title, and the calls it was asked, newest last.
private final class StandInWindow: Sendable {
  private final class Calls: Sendable { let list = Mutex<[UIToolCall]>([]) }
  private let asked = Calls()
  private let task: Task<Void, any Error>
  var calls: [UIToolCall] { asked.list.withLock { $0 } }

  init(_ client: Client, as title: String) async throws {
    let subscription = try await client.subscribe(SubscribeUITools())
    let asked = asked
    task = Task {
      for try await call in subscription.events {
        asked.list.withLock { $0.append(call) }
        _ = try await client.call(AnswerUITool(id: call.id, result: .text(#"[{"tabId":"t1","title":"\#(title)"}]"#)))
      }
    }
  }

  deinit { task.cancel() }
}

/// A session on a machine without the app open uses the browser of the Mac
/// that has it, and gets that window's answer.
@Test(.timeLimit(.minutes(1)))
func aBrowserCallReachesTheWindowOpenOnAnotherMachine() async throws {
  let (a, b) = try await twoLinkedMachines()
  defer { a.server.stopLater(); b.server.stopLater() }
  let windowA = try await StandInWindow(try await a.connect(), as: "Laptop")
  let onB = try await b.connect()
  let session = try await onB.call(CreateSession(runtime: StandInRuntime.kind, title: "Shopping"))

  let call = try await callTool(onB, from: session.id, "browser", #"{"action":"tabs"}"#)
  #expect(!call.failed, "\(call.output ?? "")")
  #expect(call.output?.contains("Laptop") == true)
  #expect(windowA.calls.map(\.sessionID) == [session.id])
}

/// With the app open on both Macs, a turn's browser calls go to the Mac the
/// person sent its message from, even when the other one would win by use
/// (here the caller's own, on a tie). A turn nobody sent from a Mac takes
/// the Mac used most recently; one sent from a Mac whose app has closed
/// takes it too, and says so.
@Test(.timeLimit(.minutes(1)))
func aBrowserCallUsesTheWindowOfTheMacThePersonSentFrom() async throws {
  let (a, b) = try await twoLinkedMachines()
  defer { a.server.stopLater(); b.server.stopLater() }
  let appA = try await a.connect()
  let windowA = try await StandInWindow(appA, as: "Laptop")
  let windowB = try await StandInWindow(try await b.connect(), as: "Server")
  let onB = try await b.connect()
  let session = try await onB.call(CreateSession(runtime: StandInRuntime.kind, title: "Shopping"))
  let laptop = a.server.library.machineID

  let sent = try await callTool(onB, from: session.id, "browser", #"{"action":"tabs"}"#, fromMachine: laptop)
  #expect(sent.output?.contains("Laptop") == true, "\(sent.output ?? "")")
  #expect(sent.output?.contains("note") == false)
  #expect(windowA.calls.count == 1)

  let unsent = try await callTool(onB, from: session.id, "browser", #"{"action":"tabs"}"#)
  #expect(unsent.output?.contains("Server") == true, "\(unsent.output ?? "")")
  #expect(windowB.calls.count == 1)

  // Asked as another machine's server asks, until the Laptop says its app is closed.
  await appA.close()
  let peer = Client(transport: try await connectWebSocket(.tcp(host: "127.0.0.1", port: a.server.port!)))
  _ = try await peer.open(Hello(role: .server, machine: Machine(id: "peer", name: "Peer"), appVersion: appVersion))
  for _ in 0..<400 where try await peer.call(BrowserWindowStatus()).open {
    try await Task.sleep(for: .milliseconds(25))
  }
  let closed = try await callTool(onB, from: session.id, "browser", #"{"action":"tabs"}"#, fromMachine: laptop)
  #expect(closed.output?.contains("Server") == true, "\(closed.output ?? "")")
  #expect(closed.output?.contains("Woven Matter is not open on Laptop") == true, "\(closed.output ?? "")")
}

/// A tab another machine's session opens belongs to that machine, so its
/// localhost is that machine's own; the address stays as given.
@Test(.timeLimit(.minutes(1)))
func aTabAnotherMachinesSessionOpensBelongsToThatMachine() async throws {
  let (a, b) = try await twoLinkedMachines()
  defer { a.server.stopLater(); b.server.stopLater() }
  let windowA = try await StandInWindow(try await a.connect(), as: "Laptop")
  let onB = try await b.connect()
  let session = try await onB.call(CreateSession(runtime: StandInRuntime.kind, title: "Dev server"))

  let call = try await callTool(onB, from: session.id, "browser", #"{"action":"open","url":"http://localhost:5173/app"}"#)
  #expect(!call.failed, "\(call.output ?? "")")
  #expect(windowA.calls.map(\.machineID) == [b.server.machineID])
  #expect(windowA.calls.map { $0.arguments["url"]?.string } == ["http://localhost:5173/app"])
}

/// A tab bound to another machine reaches a server that listens only on that
/// machine's loopback, through this machine's proxy and its link there, and
/// a WebSocket on it carries messages both ways for as long as it is open.
@Test(.timeLimit(.minutes(1)))
func aTabsLoopbackReachesItsMachinesOwnLoopback() async throws {
  let (a, b) = try await twoLinkedMachines()
  defer { a.server.stopLater(); b.server.stopLater() }
  // A server on the loopback alone, as a dev server listens by default.
  let devServer = try await Listener.start(.tcp(host: "127.0.0.1", port: 0)) { transport, _ in
    do { for try await text in transport.incoming { try transport.send("echo " + text) } } catch {}
  }
  defer { Task { await devServer.stop() } }
  let onA = try await a.connect()
  try await untilLinked(onA, to: b.server.machineID)
  let proxy = try await onA.call(LoopbackProxy(machineID: b.server.machineID)).port

  for host in ["localhost", "127.0.0.1"] {
    try await throughProxy(proxy, to: host, port: devServer.port!) { wire, answer in
      #expect(answer == 0)
      try await wire.send(Array("""
        GET / HTTP/1.1\r\nHost: \(host)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
        Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n
        """.utf8))
      #expect(try await wire.head().hasPrefix("HTTP/1.1 101"))
      // The last is past what the machine sends before the browser's side grants more.
      for message in ["hello", "again", String(repeating: "x", count: LoopbackGrant.window + (1 << 20))] {
        try await wire.sendText(message)
        #expect(try await wire.receiveText() == "echo " + message)
      }
    }
  }
}

/// The proxy reaches nothing but the other machine's loopback, and that
/// machine opens its loopback only for another machine's server.
@Test(.timeLimit(.minutes(1)))
func aTabsLoopbackReachesNothingElse() async throws {
  let (a, b) = try await twoLinkedMachines()
  defer { a.server.stopLater(); b.server.stopLater() }
  let onA = try await a.connect()
  try await untilLinked(onA, to: b.server.machineID)
  let proxy = try await onA.call(LoopbackProxy(machineID: b.server.machineID)).port
  for host in ["example.com", "fd00::1", "localhost.example.com"] {
    try await throughProxy(proxy, to: host, port: 80) { _, answer in #expect(answer == 2, "\(host)") }
  }

  let asServer = Client(transport: try await connectWebSocket(.tcp(host: "127.0.0.1", port: b.server.port!)))
  _ = try await asServer.open(Hello(role: .server, machine: Machine(id: "elsewhere", name: "Elsewhere"), appVersion: appVersion))
  await #expect(throws: ProtocolError.self) { _ = try await asServer.subscribe(OpenLoopback(host: "fd00::1", port: 80)) }
  let onB = try await b.connect()
  await #expect(throws: ProtocolError.self) { _ = try await onB.subscribe(OpenLoopback(host: "localhost", port: 80)) }
}

/// A sign-in made in the browser on one Mac reaches every other, sealed for
/// each; signing out reaches them too. A Mac behind on a sign-in does not
/// undo it. Loopback cookies stay where they were set, turning sync off
/// clears what is shared, and only a Mac's own window reads them. Linux
/// servers require an explicit grant for their own copy.
@Test(.enabled(if: MachinePlatform.current == .mac), .timeLimit(.minutes(1)))
func browserSignInsReachEveryMac() async throws {
  let (a, b) = try await twoLinkedMachines()
  defer { a.server.stopLater(); b.server.stopLater() }
  let onA = try await a.connect(), onB = try await b.connect()
  try await untilLinked(onA, to: b.server.machineID)
  func windowKey(_ server: TestServer) throws -> String {
    try #require(try FileSecretStore(file: server.folder.appendingPathComponent("secrets.json")).read(browserWindowSecret))
      .base64EncodedString()
  }
  let keyA = try windowKey(a), keyB = try windowKey(b)
  let session = BrowserCookie(name: "user_session", value: "secret-a", domain: "github.com", path: "/", secure: true,
                              httpOnly: true, expires: Date().timeIntervalSince1970 + 3600)
  let shared = BrowserCookie(name: "sid", value: "secret-b", domain: ".example.com", path: "/", secure: true, httpOnly: false)
  let devServer = BrowserCookie(name: "sid", value: "dev", domain: "localhost", path: "/", secure: false, httpOnly: true)
  func set(_ cookie: BrowserCookie, was: BrowserCookie? = nil) -> BrowserCookieChange {
    BrowserCookieChange(key: cookie.key, cookie: cookie, was: was)
  }
  _ = try await onA.call(SaveBrowserCookies(key: keyA, changes: [set(session), set(shared), set(devServer)]))

  try await until { Set(try await onB.call(ListBrowserCookies(key: keyB))) == [session, shared] }
  #expect(Set(try await onA.call(ListBrowserCookies(key: keyA))) == [session, shared])

  _ = try await onB.call(SaveBrowserCookies(key: keyB, changes: [BrowserCookieChange(key: session.key, cookie: nil, was: session)]))
  try await until { try await onA.call(ListBrowserCookies(key: keyA)) == [shared] }

  // A Mac that has not heard of a newer sign-in does not undo it.
  var newer = shared, stale = shared
  newer.value = "secret-c"
  stale.value = "secret-d"
  _ = try await onB.call(SaveBrowserCookies(key: keyB, changes: [set(newer, was: shared)]))
  try await until { try await onA.call(ListBrowserCookies(key: keyA)) == [newer] }
  #expect(try await onA.call(SaveBrowserCookies(key: keyA, changes: [set(stale, was: shared)])) == [newer])

  // Another program of the same user, without the window's key, gets nothing; nor does another machine.
  await #expect(throws: ProtocolError.self) { _ = try await onB.call(ListBrowserCookies(key: keyA)) }
  let asServer = Client(transport: try await connectWebSocket(.tcp(host: "127.0.0.1", port: b.server.port!)))
  _ = try await asServer.open(Hello(role: .server, machine: Machine(id: a.server.machineID, name: "Laptop"), appVersion: appVersion))
  await #expect(throws: ProtocolError.self) { _ = try await asServer.call(ListBrowserCookies(key: keyB)) }

  // Turning sync off clears what every Mac shares.
  _ = try await onA.call(SetSetting(key: BrowserSignIns.settingKey, value: .bool(false)))
  try await until { (try? await onB.call(ListBrowserCookies(key: keyB))) == nil }
  _ = try await onA.call(SetSetting(key: BrowserSignIns.settingKey, value: .bool(true)))
  try await until { (try? await onB.call(ListBrowserCookies(key: keyB))) == [] }
}

/// The browser's tabs are one set on every Mac: each shows where a tab is,
/// whose localhost it reaches and which Mac last showed it, and closing one
/// closes it everywhere.
@Test(.timeLimit(.minutes(1)))
func browserTabsAreOneSetOnEveryMac() async throws {
  let (a, b) = try await twoLinkedMachines()
  defer { a.server.stopLater(); b.server.stopLater() }
  let onA = try await a.connect(), onB = try await b.connect()
  try await untilLinked(onA, to: b.server.machineID)
  let id = UUID().uuidString.lowercased()
  let opened = BrowserTab(id: id, url: "http://me:pw@localhost:5173/app#token", title: "App",
                          machineID: b.server.machineID, sessionID: "s1", openedAt: 1)
  // Once A's library has B's row.
  try await until { (try? await onA.call(SaveBrowserTab(tab: opened))) != nil }
  try await until { try await onB.call(ListBrowserTabs()).first?.shownOn == a.server.machineID }
  let tab = try #require(try await onB.call(ListBrowserTabs()).first)
  #expect(tab.url == "http://localhost:5173/app" && tab.machineID == b.server.machineID && tab.sessionID == "s1")

  var moved = tab
  moved.url = "http://localhost:5173/settings"
  _ = try await onB.call(SaveBrowserTab(tab: moved))
  try await until { try await onA.call(ListBrowserTabs()).first?.shownOn == b.server.machineID }
  #expect(try await onA.call(ListBrowserTabs()).map(\.url) == ["http://localhost:5173/settings"])

  _ = try await onA.call(CloseBrowserTab(id: id))
  try await until { try await onB.call(ListBrowserTabs()).isEmpty }
  await #expect(throws: ProtocolError.self) { _ = try await onB.call(SaveBrowserTab(tab: moved)) }
}

/// Waits until `condition` holds.
private func until(_ condition: () async throws -> Bool) async throws {
  for _ in 0..<400 {
    if try await condition() { return }
    try await Task.sleep(for: .milliseconds(25))
  }
  throw ToolFailure("It never happened.")
}

/// Waits until this machine's server is linked to `machineID`'s.
private func untilLinked(_ client: Client, to machineID: String) async throws {
  for _ in 0..<400 {
    if try await client.call(ListMachines()).contains(where: { $0.machine.id == machineID && $0.online }) { return }
    try await Task.sleep(for: .milliseconds(25))
  }
  throw ToolFailure("The machines never linked.")
}

/// A connection through the browser's SOCKS5 proxy on `proxy` to `host`, as
/// Chromium makes one, with the proxy's answer (0 when it connected).
private func throughProxy(_ proxy: Int, to host: String, port: Int,
                          _ body: (inout Wire, UInt8) async throws -> Void) async throws {
  let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
    .connect(host: "127.0.0.1", port: proxy) { channel in
      channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
    }
  try await channel.executeThenClose { inbound, outbound in
    var wire = Wire(inbound: inbound.makeAsyncIterator(), outbound: outbound)
    try await wire.send([5, 1, 0])
    #expect(try await wire.receive(2) == [5, 0])
    let name = Array(host.utf8)
    try await wire.send([5, 1, 0, 3, UInt8(name.count)] + name + [UInt8(port >> 8), UInt8(port & 0xFF)])
    try await body(&wire, try await wire.receive(10)[1])
  }
}

/// Bytes both ways on one test connection, with just enough WebSocket framing
/// for short text messages.
private struct Wire {
  var inbound: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
  let outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
  var buffer = ByteBuffer()

  func send(_ bytes: [UInt8]) async throws {
    try await outbound.write(ByteBuffer(bytes: bytes))
  }

  mutating func receive(_ count: Int) async throws -> [UInt8] {
    while buffer.readableBytes < count {
      guard var more = try await inbound.next() else { throw ToolFailure("The connection closed.") }
      buffer.writeBuffer(&more)
    }
    return buffer.readBytes(length: count)!
  }

  /// An HTTP response's head.
  mutating func head() async throws -> String {
    var head: [UInt8] = []
    while !head.suffix(4).elementsEqual(Array("\r\n\r\n".utf8)) { head += try await receive(1) }
    return String(decoding: head, as: UTF8.self)
  }

  func sendText(_ text: String) async throws {
    let mask: [UInt8] = [1, 2, 3, 4]
    let payload = Array(text.utf8).enumerated().map { $0.element ^ mask[$0.offset % 4] }
    let length: [UInt8] = payload.count < 126 ? [0x80 | UInt8(payload.count)]
      : [0x80 | 127] + (0..<8).reversed().map { UInt8(truncatingIfNeeded: payload.count >> ($0 * 8)) }
    try await send([0x81] + length + mask + payload)
  }

  /// The next text message; control frames, such as pings, are skipped.
  mutating func receiveText() async throws -> String {
    while true {
      let header = try await receive(2)
      var length = Int(header[1] & 0x7F)
      if length >= 126 { length = try await receive(length == 126 ? 2 : 8).reduce(0) { $0 << 8 | Int($1) } }
      let payload = try await receive(length)
      if header[0] & 0x0F == 1 { return String(decoding: payload, as: UTF8.self) }
    }
  }
}

@Test(.timeLimit(.minutes(1)))
func aPreviewIsCarriedOutByThisMacsUIAndFailsPlainlyWithoutIt() async throws {
  let machine = try await TestServer.start(name: "Studio")
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Charts"))
  let image = FileManager.default.temporaryDirectory.appendingPathComponent("woven-\(UUID().uuidString).png")
  try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: image)
  defer { try? FileManager.default.removeItem(at: image) }
  let missing = "/nonexistent-\(UUID().uuidString)/chart.png"
  let arguments = #"{"html":"<p>Hi</p><img src=\"\#(image.path)\"><img src=\"\#(missing)\">","width":390,"appearance":"light"}"#

  let alone = try await callTool(client, from: session.id, "preview_html", arguments)
  #expect(alone.failed)
  #expect(alone.output?.contains("`render_html` still works") == true)

  let calls = try await client.subscribe(SubscribeUITools())
  let asked = Task { () -> UIToolCall? in
    for try await call in calls.events {
      _ = try await client.call(AnswerUITool(id: call.id, result: ToolResult(content: [
        .text(#"{"width":390,"contentHeight":120}"#), .image(data: "iVBORw0KGgo=", mimeType: "image/png")])))
      return call
    }
    return nil
  }
  let previewed = try await callTool(client, from: session.id, "preview_html", arguments)
  let call = try #require(try await asked.value)
  #expect(call.tool == "preview_html")
  #expect(call.arguments["width"]?.int == 390)
  #expect(call.arguments["appearance"]?.string == "light")
  #expect(call.arguments["html"]?.string?.contains("<p>Hi</p><img src=\"data:image/png;base64,") == true)
  #expect(!previewed.failed)
  let output = try JSONDecoder().decode(JSONValue.self, from: Data((previewed.output ?? "").utf8))
  #expect(output["contentHeight"]?.int == 120)
  #expect(output["missingImages"]?.array == [.string(missing)])
}

@Test func aNoteWrittenAsTextKeepsEachRunOfItemsInOneList() {
  let text = "Steps\n1. Mix\n2. Bake\n3. Cool\n- salt\n- sugar\nThen\n1. Serve\n- [ ] Plate\n- [x] Wash"
  let document = DocumentText.note(text)
  let lists = document.blocks.map { block -> String? in
    guard case .richText(let text) = block else { return nil }
    return text.list?.levels.first?.id
  }
  #expect(lists[0] == nil)
  #expect(lists[1] != nil && lists[1] == lists[2] && lists[2] == lists[3])
  #expect(lists[4] != nil && lists[4] == lists[5] && lists[4] != lists[3])
  #expect(lists[6] == nil)
  #expect(lists[7] != nil && lists[7] != lists[1])
  #expect(lists[8] != nil && lists[8] == lists[9] && lists[8] != lists[7])
  let checked = document.blocks.map { block -> Bool? in
    guard case .richText(let text) = block else { return nil }
    return text.checked
  }
  #expect(checked[8] == nil && checked[9] == true)
  #expect(DocumentText.text(of: document) == text)
}

@Test(.timeLimit(.minutes(1)))
func aStartWhoseRuntimeOpensSlowlyRepliesAtOnceAndARepeatFindsTheSameSession() async throws {
  let opening = StandInRuntime.Gate()
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
  var options = WovenServer.Options(
    dataFolder: folder, socketPath: "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock", listen: nil, appVersion: appVersion,
    machineName: "Studio", tailnet: StandInTailnet(), runtimes: [StandInRuntime(opening: opening)],
    discoveryInterval: .seconds(3600))
  options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
  let server = try await WovenServer.start(options)
  defer { server.stopLater() }
  let tools = try #require(await server.channels.toolsForTests)
  tools.replyLimit.withLock { $0 = .milliseconds(200) }
  let agent = ToolCaller(machineID: server.machineID)
  let arguments = JSONValue.object(["runtime": .string(StandInRuntime.kind.rawValue), "title": .string("Builder"),
                                    "message": .string("Build the page.")])

  // The runtime has not opened: the session exists, and the reply says its first message is still to go in.
  let started = await tools.call("start_session", arguments: arguments, caller: agent)
  #expect(started.structuredContent?["pending"] == .bool(true), "\(started)")
  let id = try #require(started.structuredContent?["sessionID"]?.string)

  // Asked again, as after a lost reply: the same session, not another.
  let again = await tools.call("start_session", arguments: arguments, caller: agent)
  #expect(again.structuredContent?["sessionID"] == .string(id) && again.structuredContent?["alreadyStarted"] == .bool(true), "\(again)")
  #expect(try await server.library.sessions().count == 1)

  // Once the runtime opens, the first message goes in, once.
  await opening.open()
  var messages: [SessionItem] = []
  for _ in 0..<400 {
    messages = try await server.library.items(sessionID: id, afterSequence: 0).filter {
      if case .userMessage = $0.content { true } else { false }
    }
    if !messages.isEmpty { break }
    try await Task.sleep(for: .milliseconds(25))
  }
  #expect(messages.count == 1)
  let finished = await tools.call("start_session", arguments: arguments, caller: agent)
  #expect(finished.structuredContent?["sessionID"] == .string(id) && finished.structuredContent?["pending"] == nil, "\(finished)")
}

/// `simulator` acts on the device named, by id or name, else on the one
/// booted simulator, and never guesses between several.
@Test
func theSimulatorToolActsOnTheDeviceNamedElseTheOneBooted() throws {
  let listed = """
    {"devices": {
      "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
        {"udid": "A1", "name": "iPhone 17", "state": "Shutdown", "isAvailable": true},
        {"udid": "B2", "name": "iPhone Air", "state": "Booted", "isAvailable": true},
        {"udid": "C3", "name": "iPhone 17e", "state": "Shutdown", "isAvailable": false}
      ],
      "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [
        {"udid": "D4", "name": "iPhone 17", "state": "Shutdown", "isAvailable": true}
      ]
    }}
    """
  let devices = try Simulators.parse(listed)
  #expect(devices.map(\.id) == ["B2", "D4", "A1"])
  #expect(devices.first?.runtime == "iOS 27.2")
  #expect(Simulators.runtimeName("com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4") == "iOS 27.2")
  #expect(try Simulators.device(nil, in: devices).id == "B2")
  #expect(try Simulators.device("a1", in: devices).id == "A1")
  #expect(try Simulators.device("iPhone Air", in: devices).id == "B2")
  #expect(throws: ToolFailure.self) { try Simulators.device("iPhone 17", in: devices) }
  var bothBooted = devices
  bothBooted[2].booted = true
  #expect(throws: ToolFailure.self) { try Simulators.device(nil, in: bothBooted) }
}

@Test(.timeLimit(.minutes(1)))
func backgroundAccessNeedsTheSignedMacWindow() async throws {
  let machine = try await TestServer.start(name: "Host")
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let id = machine.server.machineID
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Browser grants"))
  let tabs = #"{"action":"background-tabs"}"#
  #expect(try await callTool(client, from: session.id, "browser", tabs).failed)
  await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SetSetting(key: BackgroundAccess.key(machine: id), value: .bool(true)))
  }
  await #expect(throws: ProtocolError.self) {
    _ = try await client.call(SetBackgroundAccess(key: "", machine: id, channel: nil, enabled: true))
  }
  await #expect(throws: ProtocolError.self) {
    _ = try await client.call(RelayLiveBrowser(command: .init(.list, tab: nil, viewer: UUID())))
  }
  let secrets = FileSecretStore(file: machine.folder.appendingPathComponent("secrets.json"))
  let key = try secrets.read(browserWindowSecret)?.base64EncodedString() ?? "AA=="
  let grant = SetBackgroundAccess(key: key, machine: id, channel: nil, enabled: true)
  if MachinePlatform.current != .mac {
    await #expect(throws: ProtocolError.self) { _ = try await client.call(grant) }
    await #expect(throws: ProtocolError.self) { _ = try await client.call(ListBrowserCookies(key: key)) }
    return
  }
  _ = try await client.call(grant)
  let window = try await StandInWindow(client, as: "Visible")
  let visible = try await callTool(client, from: session.id, "browser", #"{"action":"tabs"}"#, fromMachine: id)
  #expect(visible.output?.contains("Visible") == true)
  let unattended = try await callTool(client, from: session.id, "browser", #"{"action":"tabs"}"#)
  #expect(unattended.output?.contains("Background browser") == true)
  #expect(window.calls.count == 1)
  #expect(try await !callTool(client, from: session.id, "browser", tabs).failed)
  _ = try await client.call(SetBackgroundAccess(key: key, machine: id, channel: nil, enabled: false))
  #expect(try await callTool(client, from: session.id, "browser", tabs).failed)
}

// An explicitly prepared application bundle keeps this test offline.
@Test(.enabled(if: MachinePlatform.current == .mac && ProcessInfo.processInfo.environment["WOVEN_TEST_BUNDLED_BROWSER"] == "1"),
      .timeLimit(.minutes(1)))
func backgroundBrowserAcrossServers() async throws {
  let (a, b) = try await twoLinkedMachines()
  defer { a.server.stopLater(); b.server.stopLater() }
  let viewer = try await a.connect(), host = try await b.connect()
  try await untilLinked(viewer, to: b.server.machineID)
  let key = try #require(try FileSecretStore(file: a.folder.appendingPathComponent("secrets.json"))
    .read(browserWindowSecret)).base64EncodedString()
  let session = try await host.call(CreateSession(runtime: StandInRuntime.kind, title: "Live"))
  let id = b.server.machineID
  _ = try await viewer.call(SetBackgroundAccess(key: key, machine: id, channel: nil, enabled: true))
  try await until { try await host.call(ListSettings()).contains { $0.key == BackgroundAccess.key(machine: id) } }
  let call = try await callTool(host, from: session.id, "browser", #"{"action":"open","url":"about:blank"}"#)
  try #require(!call.failed, "Opening failed: \(call.output ?? "")")
  let token = UUID()
  func send(_ action: LiveBrowserCommand.Action, _ tab: String? = nil) async throws -> LiveBrowserReply {
    try await viewer.call(ViewLiveBrowser(key: key, machine: id, command: .init(action, tab: tab, viewer: token)))
  }
  let tab = try #require(try await send(.list).tabs?.first?.id)
  #expect(try await send(.take, tab).controlling == true)
  let close = #"{"action":"close","tabId":"\#(tab)"}"#
  #expect(try await callTool(host, from: session.id, "browser", close).failed)
  #expect(try await send(.release, tab).controlling == false)
  #expect(try await !callTool(host, from: session.id, "browser", close).failed)
}

@Test(.timeLimit(.minutes(1)))
func anAppEmbedsTheFilesItNamesAndReadsThemBackAsStandInsThatAnEditRestores() async throws {
  let machine = try await TestServer.start(name: "Studio")
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Game"))
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-app-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  let sprite = folder.appendingPathComponent("sprite.png"), library = folder.appendingPathComponent("engine.js")
  let notImage = folder.appendingPathComponent("fake.png"), missing = folder.appendingPathComponent("gone.mp3")
  let icon = folder.appendingPathComponent("icon.svg")
  try (Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 7, count: 3_000)).write(to: sprite)
  try Data(("window.engine = '" + String(repeating: "e", count: 3_000) + "';").utf8).write(to: library)
  try Data("not an image".utf8).write(to: notImage)
  try Data(#"<svg xmlns="http://www.w3.org/2000/svg"/>"#.utf8).write(to: icon)
  func json(_ value: JSONValue) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
  func output(_ call: ToolCall) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data((call.output ?? "").utf8)) }

  let html = #"<script src="\#(library.path)"></script><img src='\#(sprite.path)'><img src="\#(notImage.path)">"#
    + #"<div style="background: url(\#(icon.path))"></div><audio src="\#(missing.path)"></audio>"#
  let created = try await callTool(client, from: session.id, "create_artifact",
                                   try json(.object(["kind": .string("app"), "title": .string("Game"), "html": .string(html)])))
  #expect(!created.failed, "\(created.output ?? "")")
  let id = try #require(try output(created)["artifactID"]?.string)
  #expect(try output(created)["missingFiles"]?.array == [.string(notImage.path), .string(missing.path)])
  let saved = NoteDocument.decode(try await client.call(ReadArtifact(artifactID: id)).body).html
  #expect(saved.contains(#"<script src="data:text/javascript;base64,"#))
  #expect(saved.contains("<img src='data:image/png;base64,"))
  #expect(saved.contains("url(data:image/svg+xml;base64,"))
  #expect(saved.contains(notImage.path) && saved.contains(missing.path))

  // Long embedded files read back as stand-ins; the short icon stays as it is.
  let read = try output(try await callTool(client, from: session.id, "read_artifact", try json(.object(["artifactID": .string(id)]))))
  let readHTML = try #require(read["html"]?.string)
  #expect(readHTML.components(separatedBy: "woven-asset:").count == 3)
  #expect(readHTML.contains("url(data:image/svg+xml;base64,"))
  #expect(!readHTML.contains("data:image/png") && !readHTML.contains("data:text/javascript"))
  #expect(read["assets"]?.array?.compactMap { $0["type"]?.string }.sorted() == ["image/png", "text/javascript"])

  // An edit made from what was read keeps the files' bytes.
  let edited = try await callTool(client, from: session.id, "edit_artifact", try json(.object([
    "artifactID": .string(id), "basedOn": read["basedOn"] ?? .null, "html": .string(readHTML + "<p>Level 2</p>")])))
  #expect(!edited.failed, "\(edited.output ?? "")")
  #expect(try output(edited)["missingFiles"]?.array == [.string(notImage.path), .string(missing.path)])
  let after = NoteDocument.decode(try await client.call(ReadArtifact(artifactID: id)).body).html
  #expect(after == saved + "<p>Level 2</p>")

  // A stand-in the app does not have is refused, and nothing changes.
  let unknown = try await callTool(client, from: session.id, "edit_artifact", try json(.object([
    "artifactID": .string(id), "basedOn": try output(edited)["basedOn"] ?? .null,
    "html": .string(#"<img src="woven-asset:0123456789abcdef0123456789abcdef">"#)])))
  #expect(unknown.failed)
  #expect(unknown.output?.contains("is not in this app") == true)
  #expect(NoteDocument.decode(try await client.call(ReadArtifact(artifactID: id)).body).html == after)

  // An app's whole HTML may come from a file.
  let page = folder.appendingPathComponent("page.html")
  try Data(#"<h1>From a file</h1><img src="\#(sprite.path)">"#.utf8).write(to: page)
  let fromFile = try await callTool(client, from: session.id, "edit_artifact", try json(.object([
    "artifactID": .string(id), "basedOn": try output(edited)["basedOn"] ?? .null, "path": .string(page.path)])))
  #expect(!fromFile.failed, "\(fromFile.output ?? "")")
  let fromFileHTML = NoteDocument.decode(try await client.call(ReadArtifact(artifactID: id)).body).html
  #expect(fromFileHTML.hasPrefix(#"<h1>From a file</h1><img src="data:image/png;base64,"#))
  let both = try await callTool(client, from: session.id, "edit_artifact", try json(.object([
    "artifactID": .string(id), "basedOn": .string("x"), "path": .string(page.path), "html": .string("<p>")])))
  #expect(both.failed && both.output?.contains("not both") == true)
}

@Test(.timeLimit(.minutes(1)))
func anAppPreviewRunsTheAppOnItsSavedStateInThisMacsUI() async throws {
  let machine = try await TestServer.start(name: "Studio")
  defer { machine.server.stopLater() }
  let client = try await machine.connect()
  let session = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Game"))
  func json(_ value: JSONValue) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
  func output(_ call: ToolCall) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data((call.output ?? "").utf8)) }
  let asset = "data:image/png;base64," + String(repeating: "A", count: 4_000)
  let created = try output(try await callTool(client, from: session.id, "create_artifact", try json(.object([
    "kind": .string("app"), "title": .string("Game"), "html": .string(#"<img src="\#(asset)"><p id="best"></p>"#)]))))
  let id = try #require(created["artifactID"]?.string)
  let stated = try await callTool(client, from: session.id, "edit_artifact", try json(.object([
    "artifactID": .string(id), "basedOn": created["basedOn"] ?? .null,
    "appState": .array([.object(["action": .string("set"), "key": .string("app:best"), "value": .integer(3)])])])))
  #expect(!stated.failed, "\(stated.output ?? "")")

  let calls = try await client.subscribe(SubscribeUITools())
  let asked = Task { () -> UIToolCall? in
    for try await call in calls.events {
      _ = try await client.call(AnswerUITool(id: call.id, result: ToolResult(content: [
        .text(#"{"width":720,"height":600,"state":{"app:best":4},"scriptResult":4}"#), .image(data: "iVBORw0KGgo=", mimeType: "image/png")])))
      return call
    }
    return nil
  }
  // New HTML, read with its stand-in, on the saved state.
  let readHTML = try #require(try output(try await callTool(client, from: session.id, "read_artifact",
                                                             try json(.object(["artifactID": .string(id)]))))["html"]?.string)
  let script = "wovenArtifact.set('best', 4); return wovenArtifact.get('best');"
  let previewed = try await callTool(client, from: session.id, "preview_html", try json(.object([
    "artifactID": .string(id), "html": .string(readHTML + "<p>new</p>"), "script": .string(script), "appearance": .string("light")])))
  let call = try #require(try await asked.value)
  #expect(!previewed.failed, "\(previewed.output ?? "")")
  #expect(call.arguments["app"]?.bool == true)
  #expect(call.arguments["html"]?.string == #"<img src="\#(asset)"><p id="best"></p><p>new</p>"#)
  #expect(call.arguments["state"]?["values"]?["app:best"]?.int == 3)
  #expect(call.arguments["script"]?.string == script)
  #expect(call.arguments["height"]?.int == 600)
  let result = try output(previewed)
  #expect(result["scriptResult"]?.int == 4)
  #expect(result["missingFiles"]?.array == [])
  // Nothing the preview saved reached the library.
  let state = NoteDocument.decode(try await client.call(ReadArtifact(artifactID: id)).body).artifactState
  #expect(state?["app:best"]?.value == .integer(3))

  let neither = try await callTool(client, from: session.id, "preview_html", try json(.object(["app": .bool(true)])))
  #expect(neither.failed && neither.output?.contains("`artifactID`") == true)
}

@Test
func anAppsFilesStayWithinItsLimitAndOutOfHiddenFoldersAndChannels() throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-app-limits-\(UUID().uuidString)")
  let hidden = folder.appendingPathComponent(".keys")
  try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }

  // A stand-in repeated past the limit is refused as it expands.
  let sound = folder.appendingPathComponent("hit.wav")
  try Data(repeating: 1, count: 3_000_000).write(to: sound)
  let saved = try AppHTML.prepared(#"<audio src="\#(sound.path)"></audio>"#, saved: nil, readingDisk: true).html
  let standIn = try #require(AppHTML.abbreviated(saved).assets.first?.standIn)
  #expect(AppHTML.abbreviated(saved).assets.first?.bytes == 3_000_000)
  #expect(throws: ToolFailure.self) {
    try AppHTML.prepared(String(repeating: #"<audio src="\#(standIn)"></audio>"#, count: 1_000), saved: saved, readingDisk: true)
  }
  // So is a second copy of a file that fits once.
  #expect(throws: ToolFailure.self) {
    try AppHTML.prepared(#"<audio src="\#(sound.path)"></audio><audio src="\#(sound.path)"></audio>"#, saved: nil, readingDisk: true)
  }

  // Nothing hidden is read: not a hidden file, not a file in a hidden folder, not through a link to one.
  let key = hidden.appendingPathComponent("token.txt"), dotFile = folder.appendingPathComponent(".env.json")
  let link = folder.appendingPathComponent("linked")
  try Data("secret".utf8).write(to: key)
  try Data("{}".utf8).write(to: dotFile)
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: hidden)
  let through = link.appendingPathComponent("token.txt").path
  let html = #"<script>const a = "\#(key.path)", b = "\#(dotFile.path)", c = "\#(through)";</script>"#
  let prepared = try AppHTML.prepared(html, saved: nil, readingDisk: true)
  #expect(prepared.html == html)
  #expect(prepared.missing == [key.path, dotFile.path, through])
  let page = hidden.appendingPathComponent("page.html")
  try Data("<p>".utf8).write(to: page)
  #expect(throws: ToolFailure.self) { try AppHTML.authored(Arguments(value: .object(["path": .string(page.path)])), readingDisk: true) }

  // A percent-encoded path is read as the file it names.
  let spaced = folder.appendingPathComponent("my notes.txt")
  try Data("hello".utf8).write(to: spaced)
  let encoded = try AppHTML.prepared(#"<script>const n = "\#(folder.path)/my%20notes.txt";</script>"#, saved: nil, readingDisk: true)
  #expect(encoded.missing.isEmpty && encoded.html.contains("data:text/plain;base64,aGVsbG8="))

  // A channel reads no file, and gives no path.
  let fromChannel = try AppHTML.prepared(#"<img src="\#(sound.path)">"#, saved: nil, readingDisk: false)
  #expect(fromChannel.missing == [sound.path] && !fromChannel.html.contains("data:"))
  #expect(throws: ToolFailure.self) {
    try AppHTML.authored(Arguments(value: .object(["path": .string(sound.path)])), readingDisk: false)
  }
  // An empty `html` beside a `path` is no `html`.
  let plain = folder.appendingPathComponent("plain.html")
  try Data("<p>plain</p>".utf8).write(to: plain)
  #expect(try AppHTML.authored(Arguments(value: .object(["path": .string(plain.path), "html": .string("")])), readingDisk: true) == "<p>plain</p>")
}
