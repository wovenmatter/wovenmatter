import Foundation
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

  static func start(name: String, tailnet: StandInTailnet = StandInTailnet(), listen: Bool = false) async throws -> TestServer {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil, appVersion: appVersion,
      machineName: name, tailnet: tailnet, runtimes: [StandInRuntime()], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    return TestServer(server: try await WovenServer.start(options), socket: socket)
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

/// A page the agent serves on its own localhost opens in a window on another
/// Mac at the agent's machine's tailnet address; any other page as given.
@Test(.timeLimit(.minutes(1)))
func aLocalhostPageOpensInAnotherMacsWindowAtTheTailnetAddress() async throws {
  let (a, b) = try await twoLinkedMachines()
  defer { a.server.stopLater(); b.server.stopLater() }
  let windowA = try await StandInWindow(try await a.connect(), as: "Laptop")
  let onB = try await b.connect()
  let session = try await onB.call(CreateSession(runtime: StandInRuntime.kind, title: "Dev server"))

  let local = try await callTool(onB, from: session.id, "browser", #"{"action":"open","url":"http://localhost:5173/app?x=1"}"#)
  #expect(local.output?.contains("listens on 127.0.0.1 too") == true, "\(local.output ?? "")")
  let bare = try await callTool(onB, from: session.id, "browser", #"{"action":"open","url":"localhost:3000"}"#)
  #expect(bare.output?.contains("tailnet address") == true, "\(bare.output ?? "")")
  let site = try await callTool(onB, from: session.id, "browser", #"{"action":"open","url":"https://localhost.example.com/"}"#)
  #expect(site.output?.contains("tailnet address") == false, "\(site.output ?? "")")
  // The linked machines reach each other at 127.0.0.1.
  #expect(windowA.calls.map { $0.arguments["url"]?.string } ==
            ["http://127.0.0.1:5173/app?x=1", "http://127.0.0.1:3000", "https://localhost.example.com/"])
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
  let tools = try #require(await server.bots.toolsForTests)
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
