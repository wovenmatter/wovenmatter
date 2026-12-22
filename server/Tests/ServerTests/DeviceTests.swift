import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
@testable import WovenServerKit

private let appVersion = "test"

/// A server with its own temporary data folder, listening on the stand-in tailnet.
private struct TestServer {
  let server: WovenServer
  let socket: String

  static func start(name: String, tailnet: StandInTailnet, runtime: StandInRuntime = StandInRuntime()) async throws -> TestServer {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-server-\(UUID().uuidString)")
    let socket = "/tmp/wvd-\(UUID().uuidString.prefix(8)).sock"
    var options = WovenServer.Options(
      dataFolder: folder, socketPath: socket, listen: ("127.0.0.1", 0), appVersion: appVersion,
      machineName: name, tailnet: tailnet, runtimes: [runtime], discoveryInterval: .seconds(3600))
    options.foldersRoot = folder.appendingPathComponent("folders", isDirectory: true)
    options.secretStore = FileSecretStore(file: folder.appendingPathComponent("secrets.json"))
    return TestServer(server: try await WovenServer.start(options), socket: socket)
  }

  func connect() async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.unix(path: socket)))
    _ = try await client.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
    return client
  }

  /// A connection from the tailnet, as a device opens one.
  func dial(_ hello: Hello) async throws -> Client {
    let client = Client(transport: try await connectWebSocket(.tcp(host: "127.0.0.1", port: server.port!)))
    _ = try await client.open(hello)
    return client
  }
}

/// The servers a device's core has reached, as a test sets them.
private final class StandInPeers: Peers {
  private let clients: [String: Client]
  init(clients: [String: Client] = [:]) { self.clients = clients }

  private let statuses = Mutex<[String: PeerStatus]>([:])
  private let watchers = Mutex<[AsyncStream<Void>.Continuation]>([])

  func set(_ id: String, _ status: PeerStatus) {
    statuses.withLock { $0[id] = status }
    for watcher in watchers.withLock({ $0 }) { watcher.yield() }
  }

  func reached() async -> [String: PeerStatus] { statuses.withLock { $0 } }
  func changes() async -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    watchers.withLock { $0.append(continuation) }
    return stream
  }
  func fetchContent(_ digest: String) async -> Bool { false }
  func client(for machineID: String) async -> Client? { clients[machineID] }
}

/// The protocol error `body` failed with, or nil when it did not fail with one.
private func refusal(_ body: () async throws -> Void) async -> ProtocolError? {
  do {
    try await body()
    return nil
  } catch {
    return error as? ProtocolError
  }
}

private func eventually(_ check: () async throws -> Bool) async throws -> Bool {
  for _ in 0..<400 {
    if try await check() { return true }
    try await Task.sleep(for: .milliseconds(25))
  }
  return false
}

@Test(.timeLimit(.minutes(1)))
func resourcesComeFromTheAddressedHostAndOnlyTheLocalUICanAskAPhone() async throws {
  let mac = try await TestServer.start(name: "Studio", tailnet: StandInTailnet())
  let ui = try await mac.connect()
  defer { mac.server.stopLater() }
  let local = try await ui.call(ReadResources())
  #expect((0...1).contains(try #require(local.cpu)))
  #expect(try #require(local.memory).totalBytes > 0)
  #expect(try #require(local.storage).capacityBytes > 0)

  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let phone = try await Library.open(folder: folder, machineName: "Phone", platform: .iPhone)
  let device = try #require(try await phone.machine(phone.machineID))
  let link = try await mac.dial(Hello(role: .device, machine: device, appVersion: appVersion, libraryShape: Schema.shape))
  let core = try await ServerCore.start(library: phone, appVersion: appVersion, runtimes: [StandInRuntime()],
                                        dataFolder: folder, peers: StandInPeers())
  defer {
    Task {
      await link.close()
      await ui.close()
      await core.stop()
      await phone.close()
      try? FileManager.default.removeItem(at: folder)
    }
  }
  _ = try await phone.push(to: link)
  let request = OnDevice(device.id, ReadResources())
  #expect(await refusal { _ = try await ui.call(request) }?.code == .ownerUnreachable)
  try await core.answerDeviceRequests(over: link, from: #require(await link.remote))
  let reading = try await ui.call(request)
  #expect(reading.memory != nil && reading.storage == nil)
  let remote = try await mac.dial(Hello(role: .ui, machine: Machine(id: "ui", name: "Other"), appVersion: appVersion))
  #expect(await refusal { _ = try await remote.call(request) }?.code == .refused)
  await remote.close()
}

@Test(.timeLimit(.minutes(1)))
func aDeviceAndTheServersConvergeOverTheConnectionTheDeviceOpens() async throws {
  let tailnetA = StandInTailnet(), tailnetB = StandInTailnet()
  let a = try await TestServer.start(name: "Studio", tailnet: tailnetA)
  let b = try await TestServer.start(name: "Laptop", tailnet: tailnetB)
  defer { a.server.stopLater(); b.server.stopLater() }
  tailnetA.setMachines([TailnetMachine(name: "b", host: "127.0.0.1", port: b.server.port!)])
  tailnetB.setMachines([TailnetMachine(name: "a", host: "127.0.0.1", port: a.server.port!)])
  await a.server.discoverMachines()
  await b.server.discoverMachines()

  // The device runs the server's core in the app, listening on nothing; its
  // UI talks to it over an in-memory connection and holds a chat there.
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-device-\(UUID().uuidString)")
  let phone = try await Library.open(folder: folder, machineName: "Phone", platform: .iPhone)
  let peers = StandInPeers()
  let core = try await ServerCore.start(library: phone, appVersion: appVersion, runtimes: [StandInRuntime()],
                                        dataFolder: folder, peers: peers)
  defer { Task { await core.stop(); await phone.close(); try? FileManager.default.removeItem(at: folder) } }
  let (uiEnd, coreEnd) = InMemoryTransport.pair()
  Task { await core.serve(coreEnd, origin: .local) }
  let ui = Client(transport: uiEnd)
  _ = try await ui.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
  // The UI follows the machine list, which changes with the device's links
  // and no library write: a server reached and not yet synced is listed as
  // it described itself, with where it answers and whether it syncs.
  let listed = try await ui.subscribe(SubscribeMachines())
  #expect(listed.reply.isEmpty)
  let studio = Machine(id: a.server.machineID, name: "Studio")
  peers.set(studio.id, PeerStatus(online: true, syncs: false, appVersion: "older", address: "127.0.0.1",
                                  port: a.server.port!, machine: studio))
  var heard = listed.events.makeAsyncIterator()
  let reached = try #require(try await heard.next()?.first { $0.machine.id == studio.id })
  #expect(reached.online && !reached.syncs && reached.address == "127.0.0.1" && reached.port == a.server.port)
  try await ui.unsubscribe(listed.id)
  let chat = try await ui.call(CreateSession(runtime: StandInRuntime.kind, title: ConversationTitles.untitled))
  let watching = try await ui.subscribe(SubscribeSession(sessionID: chat.id))
  var events = watching.events.makeAsyncIterator()
  /// Sends a turn and returns the items announced until the session is idle again.
  func turn(_ text: String) async throws -> [SessionItem] {
    _ = try await ui.call(SendTurn(sessionID: chat.id, text: text))
    var finished: [SessionItem] = []
    while let event = try await events.next() {
      if case .itemFinished(let item) = event { finished.append(item) }
      if event == .runState(.idle) { break }
    }
    return finished
  }
  let announced = try await turn("hello").map(\.id)
  // Each finished item is announced once and saved once, in order.
  #expect(try await phone.items(sessionID: chat.id).map(\.id) == announced)
  #expect(announced.count == 4)
  // With no title runtime, the chat is named from its first message.
  #expect(try await eventually { try await phone.session(chat.id)?.title == "hello" })

  // The runtime calls a Woven tool in the app, with no bridge, and only
  // while the session may use the tool's group.
  func toolCall(in items: [SessionItem]) -> ToolCall? {
    items.lazy.compactMap { if case .toolCall(let call) = $0.content { call } else { nil } }.first
  }
  _ = try await ui.call(UpdateSession(sessionID: chat.id, tools: [.history]))
  let refused = toolCall(in: try await turn(#"woven create_artifact {"kind":"note","title":"Groceries","text":"Milk"}"#))
  #expect(refused?.failed == true)
  _ = try await ui.call(UpdateSession(sessionID: chat.id, tools: [.notes]))
  let created = toolCall(in: try await turn(#"woven create_artifact {"kind":"note","title":"Groceries","text":"Milk"}"#))
  #expect(created?.failed == false)
  #expect(try await phone.artifacts().map(\.title) == ["Groceries"])
  // Vault is available offline on a device and only to enabled agents.
  let share = SaveToVault(url: "https://swift.org/blog/", title: "Swift news")
  _ = try await ui.call(share)
  let lookup = #"woven search_vault {"query":"swift"}"#
  #expect(toolCall(in: try await turn(lookup))?.failed == true)
  _ = try await ui.call(UpdateSession(sessionID: chat.id, tools: [.vault]))
  #expect(toolCall(in: try await turn(lookup))?.output?.contains("Swift news") == true)
  // The channels' saved chats are read from the device's own library.
  #expect(try await ui.call(ListSavedChannels()).channels.isEmpty)
  #expect(try await phone.session(chat.id)?.machineID == phone.machineID)

  let device = try #require(try await phone.machine(phone.machineID))
  let toA = try await a.dial(Hello(role: .device, machine: device, appVersion: "older", libraryShape: Schema.shape))
  // The Mac's own history is not uploaded back, even on first contact.
  let beforePull = try await phone.pull(after: 0)
  try await phone.pull(from: toA, machineID: a.server.machineID)
  #expect(phone.changed > beforePull.next)
  let sent = try await phone.push(to: toA)
  #expect(sent == beforePull.rows.count)
  #expect(try await phone.push(to: toA) == 0)

  let bytes = Data(repeating: 42, count: PutContentPart.partSize + 1)
  let digest = Library.digest(of: bytes)
  let tail = PutContentPart(digest: digest, offset: Int64(bytes.count - 1), size: Int64(bytes.count), data: Data(bytes.suffix(1)))
  #expect(await refusal { _ = try await toA.call(tail) }?.code == .badRequest)
  _ = try await toA.call(PutContentPart(digest: digest, offset: 0, size: Int64(bytes.count), data: bytes.dropLast()))
  #expect(try await !a.server.library.hasContent(digest))
  _ = try await toA.call(tail)
  #expect(try await a.server.library.content(digest)?.data == bytes)

  let following = Task { try await keepLevel(phone, with: toA, machineID: a.server.machineID) }
  defer { following.cancel() }

  // The device's chat reaches A, and from A a second server.
  let saved = try await phone.items(sessionID: chat.id).count
  #expect(try await eventually { try await a.server.library.items(sessionID: chat.id).count == saved })
  #expect(try await eventually { try await b.server.library.items(sessionID: chat.id).count == saved })
  #expect(try await b.server.library.session(chat.id)?.machineID == phone.machineID)

  // The saved link also reaches B. Edits and removal travel both ways.
  let onB = try await b.connect()
  #expect(try await eventually { try await onB.call(SearchVault()).items.first?.url == share.url })
  let link = try #require(try await onB.call(SearchVault()).items.first)
  _ = try await onB.call(EditVaultItem(id: link.id, title: link.title, note: "Discuss"))
  #expect(try await eventually { try await ui.call(SearchVault(query: "discuss")).items.first?.id == link.id })
  _ = try await ui.call(DeleteVaultItem(id: link.id))
  #expect(try await eventually { try await onB.call(SearchVault()).items.isEmpty })

  // A file saved on B is searchable by the device's agent and remains
  // available by digest after its metadata reaches A.
  let document = Data("File in Vault".utf8)
  let stored = try await onB.call(PutContent(data: document))
  let attachment = Attachment(name: "Field notes.txt", mimeType: "text/plain", digest: stored.digest, size: stored.size)
  _ = try await onB.call(SaveToVault(attachment: attachment))
  #expect(try await eventually { try await ui.call(SearchVault(query: "field")).items.first?.attachment == attachment })
  let found = toolCall(in: try await turn(#"woven search_vault {"query":"field"}"#))
  #expect(found?.output?.contains("Field notes.txt") == true)
  #expect(found?.output?.contains("text/plain") == true)
  let onA = try await a.connect()
  #expect(try await onA.call(FetchContent(digest: stored.digest)).data == document)

  // A note written on a server reaches the device.
  let note = try await onB.call(CreateArtifact(kind: .note, title: "Plans"))
  #expect(try await eventually { (try? await phone.artifact(note.artifact.id)) != nil })
  // So does a scheduled task, which the device's core lists from its own library.
  let task = try await onB.call(SaveSchedule(draft: ScheduleDraft(
    machineID: b.server.machineID, kind: .task, title: "Morning report", prompt: "Write the report.",
    runtime: StandInRuntime.kind, startsAt: Date().addingTimeInterval(86_400 * 365), timeZone: "UTC", enabled: false)))
  #expect(try await eventually { try await ui.call(ListSchedules()).contains { $0.id == task.id } })

  // A device is not a machine: it is listed only as a device, and what it
  // owns cannot be reached from a server.
  let machines = try await onA.call(ListMachines())
  #expect(Set(machines.map(\.machine.id)) == [a.server.machineID, b.server.machineID])
  let here = try #require(machines.first { $0.isThisMachine })
  #expect(here.address == "127.0.0.1" && here.port == a.server.port)
  let devices = try await onA.call(ListDevices())
  #expect(devices.map(\.device) == [device])
  #expect(devices.first?.lastSyncedAt != nil)
  let unreachable = await refusal { _ = try await onA.call(SendTurn(sessionID: chat.id, text: "more")) }
  #expect(unreachable?.code == .ownerUnreachable && unreachable?.machineID == phone.machineID)

  let takeover = await refusal { _ = try await onA.call(TakeOverSession(sessionID: chat.id, folderID: nil)) }
  #expect(takeover?.code == .badRequest)
  #expect(try await a.server.library.session(chat.id)?.machineID == phone.machineID)

  // A device on any release syncs with a server while their libraries have
  // one shape (the device above runs another release); with another shape
  // it hands nothing over and pulls nothing.
  let reshaped = try await a.dial(Hello(role: .device, machine: device, appVersion: appVersion, libraryShape: "other"))
  #expect(await refusal { _ = try await reshaped.call(SyncCursor()) }?.code == .librariesDiffer)
  #expect(await refusal { _ = try await reshaped.call(SyncPull(after: 0)) }?.code == .librariesDiffer)
  let empty = SyncPage(rows: [], next: 0, more: false)
  #expect(await refusal { _ = try await onA.call(SyncPush(page: empty)) }?.code == .refused)

  // A caller cannot move the cursor a server keeps for a machine, nor jump
  // a device's cursor with a page that carries nothing.
  let far = SyncPage(rows: [], next: 1_000_000, more: false)
  for claimed in [Machine(id: b.server.machineID, name: "Laptop", platform: .iPhone),
                  Machine(id: b.server.machineID, name: "Laptop", platform: .mac)] {
    let impostor = try await a.dial(Hello(role: .device, machine: claimed, appVersion: appVersion, libraryShape: Schema.shape))
    #expect(await refusal { _ = try await impostor.call(SyncPush(page: far)) }?.code == .refused)
  }
  #expect(try await a.server.library.cursor(for: b.server.machineID) < far.next)
  #expect(await refusal { _ = try await toA.call(SyncPush(page: far)) }?.code == .refused)

  // A server that holds a cursor ahead of the device's counter (a library
  // restored from an older backup) is handed everything again.
  _ = try await a.server.library.apply(far, from: phone.machineID)
  let later = try await phone.createArtifact(kind: .note, title: "After the restore", projectID: nil, body: nil)
  #expect(try await eventually { (try? await a.server.library.artifact(later.artifact.id)) != nil })
  #expect(try await a.server.library.cursor(for: phone.machineID) <= phone.changed)

  // Removing the device reaches its library, which then starts afresh, and
  // takes its chat from every library.
  _ = try await onB.call(RemoveMachine(machineID: phone.machineID))
  #expect(try await eventually { phone.isRemoved })
  #expect(try await eventually { try await a.server.library.session(chat.id) == nil })
  #expect(try await onA.call(ListDevices()).isEmpty)
}

@Test(.timeLimit(.minutes(1)), arguments: ["root", "nested", "unfiled"])
func aChatReturningFromAPhoneReopensItsOwnWorktree(location: String) async throws {
  let mac = try await TestServer.start(name: "Studio", tailnet: StandInTailnet(), runtime: StandInRuntime(kind: .piDurable))
  defer { mac.server.stopLater() }
  let ui = try await mac.connect()
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-return-\(UUID().uuidString)")
  let repo = root.appendingPathComponent("repo"), checkout = root.appendingPathComponent("checkout")
  try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
  try git(repo, "init", "-q")
  try git(repo, "commit", "--allow-empty", "-qm", "First")
  try git(repo, "worktree", "add", "-q", "-b", "feature", checkout.path)
  let file = checkout.appendingPathComponent("draft")
  try "unedited by the move".write(to: file, atomically: true, encoding: .utf8)
  let project = try await ui.call(CreateFolder(name: "Work", path: location == "nested" ? root.path : repo.path))
  let folderID = location == "unfiled" ? nil : project.id
  let chat = try await mac.server.library.createSession(runtime: .piDurable, title: "Work", folderID: folderID,
                                                        directory: checkout.path)
  _ = try await ui.call(SendTurn(sessionID: chat.id, text: "hello"))
  #expect(try await eventually { try await mac.server.library.items(sessionID: chat.id).count == 4 })

  let folder = root.appendingPathComponent("phone")
  let phone = try await Library.open(folder: folder, machineName: "Phone", platform: .iPhone)
  let device = try #require(try await phone.machine(phone.machineID))
  let link = try await mac.dial(Hello(role: .device, machine: device, appVersion: appVersion, libraryShape: Schema.shape))
  let peers = StandInPeers(clients: [mac.server.machineID: link])
  let core = try await ServerCore.start(library: phone, appVersion: appVersion, runtimes: [StandInRuntime(kind: .piDurable)],
                                        dataFolder: folder, peers: peers)
  let sync = Task { try await keepLevel(phone, with: link, machineID: mac.server.machineID) }
  defer {
    sync.cancel()
    Task {
      await link.close()
      await ui.close()
      await core.stop()
      await phone.close()
      try? FileManager.default.removeItem(at: root)
    }
  }
  #expect(try await eventually { try await mac.server.library.machine(phone.machineID) != nil })
  try await core.answerDeviceRequests(over: link, from: #require(await link.remote))
  let move = MoveSession(sessionID: chat.id, machineID: phone.machineID, folderID: nil)
  let question = await refusal { _ = try await ui.call(move) }
  #expect(question?.code == .historyOnlyNeeded)
  #expect(question?.message.contains(checkout.path) == true)
  #expect(try await mac.server.library.session(chat.id)?.machineID == mac.server.machineID)
  var confirmed = move
  confirmed.historyOnly = true
  // A new turn can start while the person answers. Agreeing to leave
  // the checkout behind must not interrupt the turn without asking.
  _ = try await ui.call(SendTurn(sessionID: chat.id, text: "hold this"))
  let running = await refusal { _ = try await ui.call(confirmed) }
  #expect(running?.code == .keepGoingNeeded)
  confirmed.keepGoing = false
  let away = try await ui.call(confirmed)
  #expect(away.machineID == phone.machineID)
  let back = MoveSession(sessionID: chat.id, machineID: mac.server.machineID, folderID: folderID)
  let home = try await ui.call(OnDevice(phone.machineID, back))
  #expect(home.directory == checkout.path)
  #expect(try String(contentsOf: file, encoding: .utf8) == "unedited by the move")
  #expect(try git(checkout, "branch", "--show-current") == "feature")
}

/// Keeps a device's library and a server's level, as the device does: pulls
/// whenever the server announces a change and pushes whenever the library changes.
private func keepLevel(_ library: Library, with client: Client, machineID: String) async throws {
  let announced = try await client.subscribe(SubscribeLibrary())
  let changes = library.changes()
  try await library.pull(from: client, machineID: machineID)
  try await library.push(to: client)
  try await withThrowingTaskGroup(of: Void.self) { group in
    group.addTask { for try await _ in announced.events { try await library.pull(from: client, machineID: machineID) } }
    group.addTask { for await _ in changes { try await library.push(to: client) } }
    defer { group.cancelAll() }
    try await group.next()
  }
}

/// A dotted IPv4 address, built so the tree holds no address but loopback.
private func dotted(_ octets: Int...) -> String {
  octets.map(String.init).joined(separator: ".")
}

@Test
func connectionCodeRoundTripsAndRefusesWhatIsNotATailnetAddress() throws {
  let plain = try #require(ConnectionCode(address: dotted(100, 101, 102, 103)))
  #expect(plain.code.count == 7)
  #expect(ConnectionCode(code: plain.code) == plain)
  #expect(ConnectionCode(code: plain.code.lowercased().replacingOccurrences(of: "-", with: " ")) == plain)
  #expect(ConnectionCode(link: plain.link(scheme: "wovenmatter")) == plain)
  #expect(ConnectionCode(plain.link(scheme: "wovenmatter-dev").absoluteString) == plain)
  #expect(ConnectionCode(link: URL(string: "https://connect/\(plain.code)")!) == nil)

  let development = try #require(ConnectionCode(address: dotted(100, 127, 255, 1), port: 47338))
  #expect(development.code.count == 12)
  let read = try #require(ConnectionCode(development.code))
  #expect(read.address == dotted(100, 127, 255, 1) && read.port == 47338)

  let outside = [dotted(192, 168, 1, 2), dotted(100, 63, 255, 255), dotted(100, 128, 0, 1), dotted(100, 64, 0),
                 dotted(100, 64, 0, 256), "fd7a:115c:a1e0::1"]
  for address in outside {
    #expect(ConnectionCode(address: address) == nil)
  }
  // A mistyped character is caught rather than read as another address.
  var typo = Array(plain.code)
  typo[1] = typo[1] == "X" ? "Y" : "X"
  #expect(ConnectionCode(code: String(typo)) == nil)
}
