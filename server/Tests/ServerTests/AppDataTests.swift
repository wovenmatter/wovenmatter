import Foundation
import Testing
import WovenLibrary
import WovenProtocol
import WovenServerCore
@testable import WovenServerKit

private let appVersion = "test"

private struct TestServer {
  let server: WovenServer
  let client: Client
  let folder: URL

  static func start(name: String, tailnet: StandInTailnet = StandInTailnet(), listen: Bool = false,
                    runtime: StandInRuntime = StandInRuntime()) async throws -> TestServer {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvt-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: listen ? ("127.0.0.1", 0) : nil, appVersion: appVersion,
      machineName: name, tailnet: tailnet, runtimes: [runtime], discoveryInterval: .seconds(3600))
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    let server = try await WovenServer.start(options)
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return TestServer(server: server, client: client, folder: folder)
  }

  /// Has a chat call one Woven tool; `answer` is what the person says when asked.
  func tool(_ name: String, _ arguments: JSONValue, from sessionID: String, answer: PromptAnswer? = nil) async throws -> ToolCall {
    let subscription = try await client.subscribe(SubscribeSession(sessionID: sessionID))
    let text = String(decoding: try Wire.encoder.encode(arguments), as: UTF8.self)
    _ = try await client.call(SendTurn(sessionID: sessionID, text: "woven \(name) \(text)"))
    for try await event in subscription.events {
      if case .awaiting(let prompt) = event, let answer {
        _ = try await client.call(AnswerPrompt(sessionID: sessionID, promptID: prompt.id, answer: answer))
      }
      if case .itemFinished(let item) = event, case .toolCall(let call) = item.content {
        try await client.unsubscribe(subscription.id)
        return call
      }
    }
    throw ToolFailure("The session ended without a tool call.")
  }

  /// An app a chat here linked to `script`.
  func linkedApp(_ script: URL) async throws -> LinkedApp {
    let chat = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Builder"))
    let made = try await tool("create_artifact", .object(["kind": .string("app"), "title": .string("Hub"), "html": .string("<p>Hub</p>"),
                                                          "dataScript": .string(script.path)]), from: chat.id)
    #expect(!made.failed, "\(made.output ?? "")")
    let id = try #require(try JSONDecoder().decode(JSONValue.self, from: Data((made.output ?? "").utf8))["artifactID"]?.string)
    return LinkedApp(id: id, link: AppDataLink(machineID: server.machineID, script: script.path))
  }
}

private struct LinkedApp {
  let id: String
  let link: AppDataLink

  func ask(_ request: String, watching: Bool = false, known: String? = nil) -> AskAppData {
    AskAppData(artifactID: id, link: link, request: request, watching: watching, known: known)
  }
}

/// Data kept in a plain file, with the script that reads and saves it.
private func dataScript() throws -> URL {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-data-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  try Data(#"{"posts":1}"#.utf8).write(to: folder.appendingPathComponent("posts.json"))
  let script = folder.appendingPathComponent("data.sh")
  try Data(#"""
    #!/bin/sh
    request=$(cat)
    case "$request" in
      *save*) printf '%s' "$request" > posts.json; echo '{"saved":true}' ;;
      *fail*) echo "no such table: posts" >&2; exit 3 ;;
      *words*) echo hello ;;
      *slow*) sleep 30 ;;
      *stubborn*) (trap '' TERM; sh -c 'echo $PPID' > child; exec sleep 30) & wait ;;
      *no*) echo false ;;
      *big*) dd if=/dev/zero bs=1048576 count=40 2>/dev/null ;;
      *) cat posts.json ;;
    esac
    """#.utf8).write(to: script)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
  return script
}

private func failure<T>(_ body: () async throws -> T) async -> ProtocolError? {
  do { _ = try await body(); return nil } catch { return error as? ProtocolError }
}

@Test(.timeLimit(.minutes(1)))
func anAppReadsAndSavesItsDataThroughTheScriptAChatLinked() async throws {
  let script = try dataScript()
  let machine = try await TestServer.start(name: "Studio")
  defer { machine.server.stopLater() }
  let app = try await machine.linkedApp(script), client = machine.client

  let first = try await client.call(app.ask(#"{"read":"posts"}"#, watching: true))
  #expect(first.answer?.contains(#""posts":1"#) == true && first.kept == nil)
  // The same answer is not sent again, and a change made beside Woven Matter is.
  let same = try await client.call(app.ask(#"{"read":"posts"}"#, watching: true, known: first.digest))
  #expect(same.answer == nil && same.digest == first.digest)
  try Data(#"{"posts":2}"#.utf8).write(to: script.deletingLastPathComponent().appendingPathComponent("posts.json"))
  let changed = try await client.call(app.ask(#"{"read":"posts"}"#, watching: true, known: first.digest))
  #expect(changed.answer == #"{"posts":2}"#)

  let saved = try await client.call(app.ask(#"{"save":"To Try"}"#))
  #expect(saved.answer?.contains(#""saved":true"#) == true)
  #expect(try await client.call(app.ask("{}")).answer == #"{"save":"To Try"}"#)

  // Another agent reaches the same data, and sees where it is.
  let other = try await client.call(CreateSession(runtime: StandInRuntime.kind, title: "Analyst"))
  let read = try await machine.tool("ask_app_data", .object(["artifactID": .string(app.id), "request": .object([:])]), from: other.id)
  #expect(read.output == #"{"answer":{"save":"To Try"}}"#, "\(read.output ?? "")")
  let no = try await machine.tool("ask_app_data", .object(["artifactID": .string(app.id), "request": .object(["no": .bool(true)])]), from: other.id)
  #expect(no.output == #"{"answer":false}"#, "\(no.output ?? "")")
  let shown = try await machine.tool("read_artifact", .object(["artifactID": .string(app.id)]), from: other.id)
  #expect(shown.output?.contains(script.lastPathComponent) == true && shown.output?.contains("this machine") == true)
}

@Test(.timeLimit(.minutes(1)))
func aDataScriptThatFailsSaysWhy() async throws {
  let script = try dataScript()
  let machine = try await TestServer.start(name: "Studio")
  defer { machine.server.stopLater() }
  let app = try await machine.linkedApp(script), client = machine.client
  func problem(_ request: String) async -> String {
    await failure { try await client.call(app.ask(request)) }?.message ?? ""
  }
  #expect(await problem(#"{"fail":1}"#).contains("no such table: posts"))
  #expect(await problem("[1]").contains("must be a JSON object"))
  #expect(await problem(#"{"words":1}"#).contains("didn't write JSON"))
  #expect(await problem(#"{"big":1}"#).contains("more than 30 MB"))
  try FileManager.default.removeItem(at: script)
  #expect(await problem("{}").contains("There is no data script at"))

  let plain = try await client.call(CreateArtifact(kind: .html, title: "Plain"))
  let unlinked = await failure { try await client.call(AskAppData(artifactID: plain.artifact.id, link: app.link, request: "{}")) }
  #expect(unlinked?.message == "This app isn't linked to any data.")
}

/// Whether a process still runs. One that has ended stays listed on Linux until
/// its parent collects it, which the first process of a container may never do.
private func runs(_ pid: Int32) -> Bool {
  guard kill(pid, 0) == 0 else { return false }
  let stat = FileManager.default.contents(atPath: "/proc/\(pid)/stat").map { String(decoding: $0, as: UTF8.self) }
  return stat?.contains(") Z ") != true
}

@Test(.timeLimit(.minutes(1)))
func aDataScriptThatTakesTooLongIsStoppedWithWhatItStarted() async throws {
  let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("woven-scratch-\(UUID().uuidString)")
  let scripts = DataScripts(scratch: scratch, limit: .seconds(1))
  let script = try dataScript()
  let began = ContinuousClock.now
  let stopped = await failure { try await scripts.run(script.path, request: Data(#"{"slow":1}"#.utf8)) }
  #expect(stopped?.message.contains("took longer than 1 seconds") == true, "\(stopped?.message ?? "")")
  #expect(ContinuousClock.now - began < .seconds(10))
  // What it started is ended even when the script itself goes first.
  _ = await failure { try await scripts.run(script.path, request: Data(#"{"stubborn":1}"#.utf8)) }
  let child = try String(contentsOf: script.deletingLastPathComponent().appendingPathComponent("child"), encoding: .utf8)
  let pid = try #require(Int32(child.trimmingCharacters(in: .whitespacesAndNewlines)))
  for _ in 0..<100 where runs(pid) { try await Task.sleep(for: .milliseconds(20)) }
  #expect(!runs(pid))
  #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func anotherMachineUsesTheDataAndKeepsItsLastAnswerWhileTheOwnerIsAway() async throws {
  let script = try dataScript()
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(name: "Studio", tailnet: tailnetA, listen: true)
  let b = try await TestServer.start(name: "Laptop", tailnet: tailnetB, listen: true)
  defer { b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()
  let app = try await a.linkedApp(script), onB = b.client
  for _ in 0..<400 where await failure({ try await onB.call(ReadArtifact(artifactID: app.id)) }) != nil {
    try await Task.sleep(for: .milliseconds(25))
  }

  let read = app.ask(#"{"read":"posts"}"#, watching: true)
  let live = try await onB.call(read)
  #expect(live.answer == #"{"posts":1}"# && live.kept == nil)
  // The Laptop saves through the same script, which runs on the Studio.
  #expect(try await onB.call(app.ask(#"{"save":2}"#)).answer?.contains("saved") == true)
  // Opened again, the app has what it last showed at once, then what is there now.
  let opened = try await onB.call(read)
  #expect(opened.answer == live.answer && opened.kept == .opening)
  var next = read
  next.known = opened.digest
  #expect(try await onB.call(next).answer == #"{"save":2}"#)
  // A window that still has an older answer cannot pass it off as the kept one.
  let posts = script.deletingLastPathComponent().appendingPathComponent("posts.json")
  try Data(#"{"posts":1}"#.utf8).write(to: posts)
  next.known = live.digest
  _ = try await onB.call(next)
  #expect(try await onB.call(read).answer == live.answer)
  try Data(#"{"save":2}"#.utf8).write(to: posts)
  let now = try await onB.call(next)
  #expect(now.answer == #"{"save":2}"# && now.kept == nil)

  // One machine's request is never passed on by another.
  let asServer = await failure { try await b.server.appData.answer(read, forwarded: true) }
  #expect(asServer?.code == .notOwner)

  await a.server.stop()
  for _ in 0..<400 where try await onB.call(ListMachines()).contains(where: { $0.machine.id == a.server.machineID && $0.online }) {
    try await Task.sleep(for: .milliseconds(25))
  }
  next.known = nil
  #expect(try await onB.call(next).answer == #"{"save":2}"#)
  next.known = now.digest
  let away = try await onB.call(next)
  #expect(away.kept == .unreachable && away.answer == nil && abs(away.at.timeIntervalSince(now.at)) < 2)
  let save = await failure { try await onB.call(app.ask(#"{"save":3}"#)) }
  #expect(save?.code == .ownerUnreachable && save?.message.contains("Studio is offline") == true)
  let unseen = await failure { try await onB.call(app.ask(#"{"read":"other"}"#, watching: true)) }
  #expect(unseen?.message.contains("hasn't been shown on this device before") == true)

  // Its kept answers go with the app.
  let folder = b.folder.appendingPathComponent(Library.appDataFolder)
  #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
  try await onB.call(DeleteArtifact(artifactID: app.id))
  await b.server.appData.prune()
  #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func onlyAChatOnTheMachineLinksAScriptAndOneThatMustAskAsksThePerson() async throws {
  let script = try dataScript()
  let machine = try await TestServer.start(name: "Studio", runtime: StandInRuntime(kind: .claudeCode))
  defer { machine.server.stopLater() }
  let client = machine.client, tools = try #require(await machine.server.channels.toolsForTests)
  let chat = try await client.call(CreateSession(runtime: .claudeCode, title: "Builder"))
  try await machine.server.library.setSessionChoices(chat.id, model: nil, thinking: nil, permission: "default", clearingThinking: false)
  let app: JSONValue = .object(["kind": .string("app"), "title": .string("Hub"), "html": .string("<p>Hub</p>"),
                                "dataScript": .string(script.path)])
  let refused = try await machine.tool("create_artifact", app, from: chat.id, answer: .declined)
  #expect(refused.failed && refused.output?.contains("The person said no") == true, "\(refused.output ?? "")")
  #expect(try await client.call(ListArtifacts()).isEmpty)
  let agreed = try await machine.tool("create_artifact", app, from: chat.id, answer: .option("link"))
  #expect(!agreed.failed, "\(agreed.output ?? "")")

  // A channel, an agent outside Woven Matter and a call from another machine cannot.
  let id = machine.server.machineID
  for (caller, forwarded) in [(ToolCaller(machineID: id, channelID: "b1", channelConversation: ChannelConversation(id: 1)), false),
                              (ToolCaller(machineID: id), false), (ToolCaller(machineID: "other", sessionID: chat.id), true)] {
    let result = await tools.call("create_artifact", arguments: app, caller: caller, forwarded: forwarded)
    #expect(result.isError && result.textContent.contains("Only a chat on the machine"), "\(result.textContent)")
  }
  // A path that is no executable script is refused before anyone is asked.
  for path in ["data.sh", "/nowhere/data.sh", script.deletingLastPathComponent().appendingPathComponent("posts.json").path] {
    let made = try await machine.tool("create_artifact", .object(["kind": .string("app"), "title": .string("Hub"), "dataScript": .string(path)]),
                                      from: chat.id)
    #expect(made.failed, "\(path)")
  }
  // Editing the app keeps its link, and an empty path removes it.
  let made = try #require(try await client.call(ListArtifacts()).first)
  func edit(_ arguments: [String: JSONValue]) async throws -> NoteDocument {
    let stamp = try await client.call(ReadArtifact(artifactID: made.id)).artifact.stamp
    let edited = try await machine.tool("edit_artifact", .object(arguments.merging(
      ["artifactID": .string(made.id), "basedOn": .string(stamp)]) { first, _ in first }), from: chat.id)
    #expect(!edited.failed, "\(edited.output ?? "")")
    return NoteDocument.decode(try await client.call(ReadArtifact(artifactID: made.id)).body)
  }
  #expect(try await edit(["html": .string("<p>New</p>"), "dataScript": .string(script.path)]).dataLink?.script == script.path)
  // Nothing but the tool links an app, and a request meant for other data is refused.
  let link = AppDataLink(machineID: id, script: script.path), other = AppDataLink(machineID: id, script: "/bin/cat")
  let body = try NoteDocument(kind: .html, html: "<p>Hub</p>", dataLink: other).encoded()
  #expect(await failure { try await client.call(CreateArtifact(kind: .html, title: "Other", body: body)) }?.code == .refused)
  let stamp = try await client.call(ReadArtifact(artifactID: made.id)).artifact.stamp
  #expect(await failure { try await client.call(WriteArtifact(artifactID: made.id, basedOn: stamp, body: body)) }?.code == .refused)
  #expect(await failure { try await client.call(AskAppData(artifactID: made.id, link: other, request: "{}")) }?.code == .conflict)
  #expect(try await client.call(AskAppData(artifactID: made.id, link: link, request: "{}")).answer == #"{"posts":1}"#)
  #expect(try await edit(["dataScript": .string("")]).dataLink == nil)
}

/// Reaches one machine, as an iPhone does over the connection it opened.
private struct OnePeer: Peers {
  let id: String
  let link: Client
  func reached() async -> [String: PeerStatus] { [:] }
  func changes() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
  func fetchContent(_ digest: String) async -> Bool { false }
  func client(for machineID: String) async -> Client? { machineID == id ? link : nil }
}

@Test(.timeLimit(.minutes(1)))
func aPhoneReadsAnAppsDataFromTheMachineThatHoldsIt() async throws {
  let script = try dataScript()
  let mac = try await TestServer.start(name: "Studio", listen: true)
  defer { mac.server.stopLater() }
  let app = try await mac.linkedApp(script)
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-device-\(UUID().uuidString)")
  let phone = try await Library.open(folder: folder, machineName: "Phone", platform: .iPhone)
  let device = try #require(try await phone.machine(phone.machineID))
  let link = Client(transport: try await connectWebSocket(.tcp(host: "127.0.0.1", port: mac.server.port!)))
  _ = try await link.open(Hello(role: .device, machine: device, appVersion: appVersion, libraryShape: Schema.shape))
  _ = try await phone.pull(from: link, machineID: mac.server.machineID)
  let core = try await ServerCore.start(library: phone, appVersion: appVersion, runtimes: [StandInRuntime()], dataFolder: folder,
                                        peers: OnePeer(id: mac.server.machineID, link: link))
  defer { Task { await link.close(); await core.stop(); await phone.close(); try? FileManager.default.removeItem(at: folder) } }
  let (uiEnd, coreEnd) = InMemoryTransport.pair()
  Task { await core.serve(coreEnd, origin: .local) }
  let ui = Client(transport: uiEnd)
  _ = try await ui.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))

  let read = app.ask("{}", watching: true)
  #expect(try await ui.call(read).answer == #"{"posts":1}"#)
  #expect(try await ui.call(app.ask(#"{"save":4}"#)).answer?.contains("saved") == true)
  #expect(try await ui.call(read).kept == .opening)
}
