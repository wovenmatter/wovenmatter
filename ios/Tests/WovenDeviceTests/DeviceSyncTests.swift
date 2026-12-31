import Foundation
import Synchronization
import Testing
import WovenLibrary
import WovenProtocol
import WovenServerCore
@testable import WovenDevice

// The device and a server's core standing in for a Mac, over the connection
// the device opens (an in-memory one in place of the tailnet). Sync through a
// real server over WebSocket is covered in server/Tests (DeviceTests).

private final class TestDirectory: Peers {
  private let entries = Mutex<[String: PeerStatus]>([:])

  func advertise(_ library: Library, at address: String, port: Int = wovenPort) async throws {
    let machine = try #require(try await library.machine(library.machineID))
    entries.withLock {
      $0[machine.id] = PeerStatus(online: true, syncs: true, appVersion: appVersion,
                                  address: address, port: port, machine: machine)
    }
  }

  func reached() async -> [String: PeerStatus] { entries.withLock { $0 } }
  func changes() async -> AsyncStream<Void> { AsyncStream { _ in } }
  func fetchContent(_ digest: String) async -> Bool { false }
  func client(for machineID: String) async -> Client? { nil }
}

/// The machine lists a UI hears (`machines.subscribe`).
private actor MachineLists {
  private(set) var lists: [[MachineStatus]] = []
  func start(_ stream: AsyncThrowingStream<[MachineStatus], any Error>) {
    Task { do { for try await list in stream { self.lists.append(list) } } catch {} }
  }
}

/// Whether the stand-in Mac answers, and whether it takes files.
private final class Reachable: Sendable {
  let on = Mutex(true)
  let takesFiles = Mutex(false)
}

/// A server that can't accept file parts or handle the readiness request.
/// Both failures must leave ordinary sync working.
private final class RefusingFiles: MessageTransport {
  let incoming: AsyncThrowingStream<String, any Error>
  private let inner: any MessageTransport
  private let reply: AsyncThrowingStream<String, any Error>.Continuation

  private let accepts: Reachable?
  init(_ inner: any MessageTransport, accepts: Reachable? = nil) {
    self.accepts = accepts
    self.inner = inner
    let (incoming, reply) = AsyncThrowingStream<String, any Error>.makeStream()
    self.incoming = incoming
    self.reply = reply
    Task {
      do { for try await text in inner.incoming { reply.yield(text) } } catch {}
      reply.finish()
    }
  }

  func send(_ text: String) throws {
    if accepts == nil, case .request(let id, DeviceReady.method, _)? = try? Message(text: text) {
      reply.yield(try Message.reply(id: id, result: .failure(ProtocolError(.refused, "Unknown request."))).text())
      return
    }
    if accepts?.takesFiles.withLock({ $0 }) != true, case .request(let id, PutContentPart.method, _)? = try? Message(text: text) {
      reply.yield(try Message.reply(id: id, result: .failure(ProtocolError(.failed, "The disk is full."))).text())
      return
    }
    try inner.send(text)
  }

  func close() { inner.close() }
}

func eventually(_ check: () async throws -> Bool) async throws -> Bool {
  for _ in 0..<400 {
    if try await check() { return true }
    try await Task.sleep(for: .milliseconds(25))
  }
  return false
}

@Test(.timeLimit(.minutes(1)))
func aDeviceSyncsWithTheMacItAddsAndStartsAgainWhenRemoved() async throws {
  let macFolder = FileManager.default.temporaryDirectory.appendingPathComponent("woven-mac-\(UUID().uuidString)")
  let mac = try await Library.open(folder: macFolder, machineName: "Studio", platform: .mac)
  let core = try await ServerCore.start(library: mac, appVersion: appVersion, runtimes: [StandInRuntime()],
                                        dataFolder: macFolder, peers: TestDirectory())
  @Sendable func connect(_ origin: Caller.Origin) -> any MessageTransport {
    let (ours, theirs) = InMemoryTransport.pair()
    Task { await core.serve(theirs, origin: origin) }
    return ours
  }
  let reachable = Reachable()
  let dial: Machines.Dial = { _, _ in
    guard reachable.on.withLock({ $0 }) else { throw ConnectionClosed() }
    let transport = connect(.tailnet(name: "phone"))
    return reachable.takesFiles.withLock { $0 } ? transport : RefusingFiles(transport)
  }
  let model = Model()
  await model.then(
    { $0.toolCall(id: "call-1", name: "render_html", arguments: ["html": "<html><body>Hi</body></html>", "title": "Hi"]) },
    { $0.text("Shown.") })
  let phone = try await Device.start(model, dial: dial)
  defer {
    Task {
      await core.stop(); await mac.close()
      try? FileManager.default.removeItem(at: phone.folder); try? FileManager.default.removeItem(at: macFolder)
    }
  }

  // A chat with a visual reply, before the device knows any machine.
  let chat = try await phone.ui.call(CreateSession(runtime: .piDurable, title: "Pi Durable"))
  let watching = try await phone.watch(chat.id)
  _ = try await phone.ui.call(SendTurn(sessionID: chat.id, text: "show hi"))
  try await watching.idle(after: 1)
  let reply = try #require(await watching.finished.compactMap { item -> VisualReply? in
    if case .visualReply(let reply) = item.content { reply } else { nil }
  }.first)

  let data = Data("A file saved offline".utf8)
  let storedFile = try await phone.ui.call(PutContent(data: data))
  let vaultFile = Attachment(name: "Offline.txt", mimeType: "text/plain", digest: storedFile.digest, size: storedFile.size)
  _ = try await phone.ui.call(SaveToVault(attachment: vaultFile))

  // Adding the Mac syncs both ways. A file the Mac does not take does not
  // hold up the rows; it reaches the Mac on the next connection that takes it.
  let code = try #require(ConnectionCode(code: "000-0AK"))
  try await phone.device.add(code)
  let saved = try await phone.device.library.items(sessionID: chat.id).count
  #expect(try await eventually { try await mac.items(sessionID: chat.id).count == saved })
  #expect(try await !mac.hasContent(reply.digest))
  #expect(try await eventually { try await mac.searchVault(SearchVault()).items.first?.attachment == vaultFile })
  #expect(try await !mac.hasContent(vaultFile.digest))
  reachable.takesFiles.withLock { $0 = true }
  await phone.device.setActive(false)
  await phone.device.setActive(true)
  #expect(try await eventually { try await mac.hasContent(reply.digest) })
  #expect(try await eventually { try await mac.content(vaultFile.digest)?.data == data })
  let onMac = Client(transport: connect(.local))
  _ = try await onMac.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI", platform: .mac), appVersion: appVersion))
  let note = try await onMac.call(CreateArtifact(kind: .note, title: "Groceries"))
  #expect(try await eventually { (try? await phone.device.library.artifact(note.artifact.id)) != nil })

  // The app opens a UI connection straight to the owner for project folders
  // and turns. The phone's own library receives the finished work by sync.
  let remote = Client(transport: connect(.tailnet(name: "phone")))
  _ = try await remote.open(Hello(role: .ui, machine: Machine(id: "ui-phone", name: "Phone"), appVersion: appVersion))
  let folder = try await remote.call(CreateFolder(name: "Mobile project"))
  #expect(try await eventually {
    try await phone.ui.call(ListProjects()).contains { $0.id == folder.projectID && $0.preferredMachineID == mac.machineID }
  })
  let projectNote = try await phone.ui.call(CreateArtifact(kind: .note, title: "Plan", projectID: folder.projectID))
  _ = try await phone.ui.call(WriteArtifact(artifactID: projectNote.artifact.id, basedOn: projectNote.artifact.stamp,
                                            body: NoteDocument(blocks: [.richText(NoteRichTextBlock(runs: [NoteTextRun(text: "From the phone")]))]).encoded()))
  #expect(try await eventually { (try? await NoteDocument.decode(mac.artifact(projectNote.artifact.id).body).plainText) == "From the phone" })

  let photo = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="))
  let stored = try await remote.call(PutContent(data: photo))
  let image = Attachment(name: "Photo.png", mimeType: "image/png", digest: stored.digest, size: stored.size)
  let started = try await remote.call(StartSession(runtime: StandInRuntime.kind, title: "From phone", folderID: folder.id,
                                                   text: "Look", attachments: [image], fromMachine: phone.device.library.machineID))
  #expect(started.machineID == mac.machineID && started.folderID == folder.id)
  #expect(try await eventually {
    let items = try await phone.device.library.items(sessionID: started.id)
    return items.contains { item in
      if case .userMessage("Look", let files, _) = item.content { return files == [image] }
      return false
    } && content(items).contains("assistant: Turn 1: Look")
  })
  _ = try await remote.call(SendTurn(sessionID: started.id, text: "Continue", fromMachine: phone.device.library.machineID))
  #expect(try await eventually {
    try await content(phone.device.library.items(sessionID: started.id)).contains("assistant: Turn 2: Continue")
  })
  await remote.close()

  // Reading and settling the Mac's chat on the device is an edit of its
  // session row, which reaches the Mac like any other.
  let macChat = try await mac.createSession(runtime: .codex, title: "On the Mac")
  _ = try await mac.appendItem(sessionID: macChat.id, content: .assistantMessage(text: "Done"))
  #expect(try await eventually {
    try await phone.ui.call(ListSessions()).first { $0.id == macChat.id }.map { $0.unread && !$0.settled } == true
  })
  _ = try await phone.ui.call(UpdateSession(sessionID: macChat.id, read: true, settled: true))
  #expect(try await eventually {
    try await mac.sessions().first { $0.id == macChat.id }.map { !$0.unread && $0.settled } == true
  })
  let listed = try await phone.ui.call(ListMachines())
  #expect(listed.map(\.machine.id) == [mac.machineID] && listed.first?.online == true)

  // The UI follows the machine list as the device's links change, though
  // nothing in the library does: forgotten, the Mac has no address; added
  // again, it is online where it answers.
  let lists = MachineLists()
  let following = try await phone.ui.subscribe(SubscribeMachines())
  #expect(following.reply.first?.address == code.address)
  await lists.start(following.events)
  await phone.device.disconnect()
  #expect(try await eventually { await lists.lists.last?.first?.address == nil })
  try await phone.device.add(code)
  #expect(try await eventually {
    await lists.lists.last?.first.map { $0.online && $0.address == code.address } == true
  })

  // A device on another release syncs while its library has the same shape.
  // One whose library has another shape links and shows the Mac online, as
  // it described itself, unable to sync; nothing passes either way.
  let older = try await Device.start(Model(), release: "older", dial: dial)
  defer { Task { await older.device.stop(); try? FileManager.default.removeItem(at: older.folder) } }
  try await older.device.add(code)
  #expect(try await eventually { (try? await older.device.library.artifact(note.artifact.id)) != nil })
  let reshaped = try await Device.start(Model(), shape: "other", dial: dial)
  defer { Task { await reshaped.device.stop(); try? FileManager.default.removeItem(at: reshaped.folder) } }
  try await reshaped.device.add(code)
  #expect(try await eventually {
    try await reshaped.ui.call(ListMachines()).first.map { $0.machine.id == mac.machineID && $0.online && !$0.syncs } == true
  })
  #expect(try await reshaped.device.library.machine(mac.machineID) == nil)

  // Started again while the Mac does not answer, the device still lists it
  // where it was last reached, offline, so the UI can keep trying it.
  await phone.device.stop()
  reachable.on.withLock { $0 = false }
  let again = try await Device.start(model, folder: phone.folder, dial: dial)
  defer { Task { await again.device.stop() } }
  let remembered = try await again.ui.call(ListMachines())
  #expect(remembered.map(\.machine.id) == [mac.machineID])
  #expect(remembered.first.map { [$0.address, $0.port.map(String.init), $0.appVersion] }
            == [code.address, String(code.port), appVersion])
  #expect(remembered.first?.online == false)
  reachable.on.withLock { $0 = true }
  await again.device.setActive(false)
  await again.device.setActive(true)

  // Removed from the Mac, the device starts again empty and forgets the Mac.
  let removed = again.device.library.machineID
  try await mac.removeMachine(removed)
  #expect(try await eventually { again.device.library.machineID != removed })
  #expect(try await again.device.library.sessions().isEmpty)
  #expect(!FileManager.default.fileExists(atPath: phone.folder.appendingPathComponent("machines.json").path))
}

@Test(.timeLimit(.minutes(1)))
func learnedMachinesStayReachableAfterTheFirstMacIsGoneAndThePhoneRestarts() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let miniFolder = root.appendingPathComponent("mini")
  let airFolder = root.appendingPathComponent("air")
  let linuxFolder = root.appendingPathComponent("linux")
  let mini = try await Library.open(folder: miniFolder, machineName: "Mini", platform: .mac)
  let air = try await Library.open(folder: airFolder, machineName: "Air", platform: .mac)
  let linux = try await Library.open(folder: linuxFolder, machineName: "Linux", platform: .linux)
  let miniPeers = TestDirectory(), airPeers = TestDirectory()
  try await miniPeers.advertise(air, at: dotted(100, 65, 1, 2))
  let miniCore = try await ServerCore.start(library: mini, appVersion: appVersion, runtimes: [StandInRuntime()],
                                            dataFolder: miniFolder, peers: miniPeers)
  let airCore = try await ServerCore.start(library: air, appVersion: appVersion, runtimes: [StandInRuntime()],
                                           dataFolder: airFolder, peers: airPeers)
  let linuxCore = try await ServerCore.start(library: linux, appVersion: appVersion, runtimes: [StandInRuntime()],
                                             dataFolder: linuxFolder, peers: TestDirectory())
  defer {
    Task {
      await miniCore.stop(); await airCore.stop(); await linuxCore.stop()
      await mini.close(); await air.close(); await linux.close()
      try? FileManager.default.removeItem(at: root)
    }
  }

  // Setting the connections to nil makes the Mini permanently unavailable.
  let miniConnections = Mutex<[any MessageTransport]?>([])
  let dial: Machines.Dial = { host, _ in
    let (ours, theirs) = InMemoryTransport.pair()
    let service: ServerCore
    switch host {
    case dotted(100, 65, 1, 1):
      try miniConnections.withLock { connections in
        guard connections != nil else { throw ConnectionClosed() }
        connections?.append(theirs)
      }
      service = miniCore
    case dotted(100, 65, 1, 2): service = airCore
    case dotted(100, 65, 1, 3): service = linuxCore
    default: throw ConnectionClosed()
    }
    Task { await service.serve(theirs, origin: .tailnet(name: "phone")) }
    return ours
  }
  func online(_ phone: Device) async throws -> Set<String> {
    Set(try await phone.ui.call(ListMachines()).filter(\.online).map(\.machine.id))
  }

  let phone = try await Device.start(Model(), folder: root.appendingPathComponent("phone"), dial: dial)
  try await phone.device.add(#require(MachineAddress(dotted(100, 65, 1, 1))))
  try #require(try await eventually { try await online(phone) == [mini.machineID, air.machineID] })
  miniConnections.withLock { connections in
    connections?.forEach { $0.close() }
    connections = nil
  }
  try #require(try await eventually { try await online(phone) == [air.machineID] })
  let note = try await phone.ui.call(CreateArtifact(kind: .note, title: "After Mini went away"))
  #expect(try await eventually { (try? await air.artifact(note.artifact.id)) != nil })
  await phone.device.stop()

  // Only the Air can tell the relaunched phone about the Linux machine.
  try await airPeers.advertise(linux, at: dotted(100, 65, 1, 3))
  let again = try await Device.start(Model(), folder: phone.folder, dial: dial)
  try #require(try await eventually { try await online(again) == [air.machineID, linux.machineID] })
  let second = try await again.ui.call(CreateArtifact(kind: .note, title: "After restart"))
  #expect(try await eventually { (try? await linux.artifact(second.artifact.id)) != nil })
  await again.device.stop()
}

/// On the loopback a device links to the instance it is given and to the one that
/// tells it of, on one address, and never dials a tailnet address, whether it was
/// saved, listed or entered. On the tailnet it is the other way round.
@Test(.timeLimit(.minutes(1)))
func aDeviceOnTheLoopbackReachesOnlyDevelopmentInstances() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-loopback-\(UUID().uuidString)")
  var libraries: [Library] = []
  for name in ["One", "Two", "Real"] {
    libraries.append(try await Library.open(folder: root.appendingPathComponent(name), machineName: name, platform: .mac))
  }
  let (one, two, real) = (libraries[0], libraries[1], libraries[2])
  let tailnetHost = dotted(100, 65, 1, 1)
  let peers = TestDirectory()
  try await peers.advertise(two, at: DeviceNetwork.loopbackHost, port: 5002)
  try await peers.advertise(real, at: tailnetHost)
  let first = try await ServerCore.start(library: one, appVersion: appVersion, runtimes: [StandInRuntime()],
                                         dataFolder: root.appendingPathComponent("One"), peers: peers)
  let second = try await ServerCore.start(library: two, appVersion: appVersion, runtimes: [StandInRuntime()],
                                          dataFolder: root.appendingPathComponent("Two"), peers: TestDirectory())
  let dialed = Mutex<Set<String>>([])
  let dial: Machines.Dial = { host, port in
    dialed.withLock { _ = $0.insert("\(host):\(port)") }
    guard host == DeviceNetwork.loopbackHost, let core = [5001: first, 5002: second][port] else { throw ConnectionClosed() }
    let (ours, theirs) = InMemoryTransport.pair()
    Task { await core.serve(theirs, origin: .tailnet(name: "phone")) }
    return ours
  }
  let folder = root.appendingPathComponent("phone")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  let saved = ["real": AddressBook.Entry(name: "Real", host: tailnetHost, port: wovenPort)]
  try JSONEncoder().encode(saved).write(to: folder.appendingPathComponent("machines.json"))

  let phone = try await Device.start(Model(), folder: folder, network: .loopback, dial: dial)
  try await phone.device.add(loopbackPort: 5001)
  try #require(try await eventually {
    Set(try await phone.ui.call(ListMachines()).filter(\.online).map(\.machine.id)) == [one.machineID, two.machineID]
  })
  let code = try #require(ConnectionCode(address: tailnetHost))
  await #expect(throws: DeviceConnectionError.self) { try await phone.device.add(code) }
  await #expect(throws: DeviceConnectionError.self) { try await phone.device.add(loopbackPort: 0) }
  #expect(dialed.withLock { $0 } == ["127.0.0.1:5001", "127.0.0.1:5002"])
  await phone.device.stop()

  dialed.withLock { $0 = [] }
  let normal = try await Device.start(Model(), folder: folder, dial: dial)
  await #expect(throws: DeviceConnectionError.self) { try await normal.device.add(loopbackPort: 5001) }
  await #expect(throws: DeviceConnectionError.self) { try await normal.device.add(code) }
  #expect(dialed.withLock { $0 } == ["\(tailnetHost):\(wovenPort)"])
  await normal.device.stop()
  await first.stop()
  await second.stop()
  for library in libraries { await library.close() }
  try FileManager.default.removeItem(at: root)
}

@Test(.timeLimit(.minutes(1)))
func disconnectInvalidatesAnUnfinishedDial() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let mac = try await Library.open(folder: folder, machineName: "Mac", platform: .mac)
  let core = try await ServerCore.start(library: mac, appVersion: appVersion, runtimes: [StandInRuntime()],
                                        dataFolder: folder, peers: TestDirectory())
  let (started, ready) = AsyncStream<Void>.makeStream()
  let (gate, release) = AsyncStream<Void>.makeStream()
  let phone = try await Device.start(Model(), dial: { _, _ in
    ready.finish()
    for await _ in gate {}
    let (ours, theirs) = InMemoryTransport.pair()
    Task { await core.serve(theirs, origin: .tailnet(name: "phone")) }
    return ours
  })
  let code = try #require(ConnectionCode(code: "000-0AK"))
  let pending = Task { try await phone.device.add(code) }
  for await _ in started {}
  await phone.device.disconnect()
  release.finish()
  await #expect(throws: CancellationError.self) { try await pending.value }
  #expect(try await phone.ui.call(ListMachines()).isEmpty)
  #expect(!FileManager.default.fileExists(atPath: phone.folder.appendingPathComponent("machines.json").path))
  await phone.device.stop()
  await core.stop()
  await mac.close()
  try FileManager.default.removeItem(at: phone.folder)
  try FileManager.default.removeItem(at: folder)
}

@Test(.timeLimit(.minutes(1)))
func removalSurvivesTerminationBeforeTheAppCouldReset() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let folder = root.appendingPathComponent("phone")
  let mac = try await Library.open(folder: root.appendingPathComponent("mac"), machineName: "Mac", platform: .mac)
  let old = try await Library.open(folder: folder, machineName: "Phone", platform: .iPhone)
  let file = folder.appendingPathComponent("machines.json")
  var book = AddressBook(file: file)
  book.set(mac.machineID, .init(name: "Mac", host: dotted(100, 66, 2, 1), port: wovenPort))
  let scratch = folder.appendingPathComponent("pi-durable/old")
  try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
  try await mac.apply(old.pull(after: 0), from: old.machineID)
  try await mac.removeMachine(old.machineID)
  try await old.apply(mac.pull(after: 0), from: mac.machineID)
  #expect(old.isRemoved)
  await old.close()
  await mac.close()

  let phone = try await Device.start(Model(), folder: folder, dial: { _, _ in
    Issue.record("A removed device tried to rejoin")
    throw ConnectionClosed()
  })
  #expect(phone.device.library.machineID != old.machineID)
  #expect(!FileManager.default.fileExists(atPath: file.path))
  #expect(!FileManager.default.fileExists(atPath: scratch.path))
  await phone.device.stop()
}

@Test(.timeLimit(.minutes(1)))
func aReusedAddressCannotReplaceTheSavedMachine() async throws {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let file = folder.appendingPathComponent("machines.json")
  var book = AddressBook(file: file)
  book.set("saved", .init(name: "Mac", host: dotted(100, 65, 1, 2), port: wovenPort))
  let (phoneEnd, serverEnd) = InMemoryTransport.pair()
  let phone = try await Device.start(Model(), folder: folder, dial: { _, _ in phoneEnd })
  var incoming = serverEnd.incoming.makeAsyncIterator()
  let first = try #require(try await incoming.next())
  guard case .hello = try Message(text: first) else { throw ConnectionClosed() }
  let other = Hello(role: .server, machine: Machine(id: "other", name: "Other"), appVersion: appVersion,
                    libraryShape: Schema.shape)
  try serverEnd.send(Message.hello(other).text())
  // The phone must close without asking for a directory or syncing any rows.
  #expect(try await incoming.next() == nil)
  #expect(AddressBook(file: file).entries == book.entries)
  await phone.device.stop()
}

@Test(.timeLimit(.minutes(2)))
func deviceProjectsAndChatHandoversUseTheSyncedConnection() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-moves-\(UUID().uuidString)")
  let mac = try await Library.open(folder: root, machineName: "Studio", platform: .mac)
  let core = try await ServerCore.start(library: mac, appVersion: appVersion,
    runtimes: [StandInRuntime(), StandInRuntime(kind: .piDurable)], dataFolder: root, peers: TestDirectory())
  @Sendable func connect(_ origin: Caller.Origin) -> any MessageTransport {
    let (ours, theirs) = InMemoryTransport.pair()
    Task { await core.serve(theirs, origin: origin) }
    return ours
  }
  let ui = Client(transport: connect(.local))
  _ = try await ui.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
  let model = Model()
  await model.then({ $0.text("First phone reply") }, { $0.text("Back on phone") })
  let phone = try await Device.start(model, dial: { _, _ in connect(.tailnet(name: "Phone")) })
  defer {
    Task {
      await phone.device.stop()
      await ui.close()
      await core.stop()
      await mac.close()
      try? FileManager.default.removeItem(at: phone.folder)
      try? FileManager.default.removeItem(at: root)
    }
  }
  let id = phone.device.library.machineID
  let links = try await ui.subscribe(SubscribeConnectedDevices())
  #expect(links.reply.isEmpty)
  var events = links.events.makeAsyncIterator()
  try await phone.device.add(#require(ConnectionCode(code: "000-0AK")))
  #expect(try await events.next() == [id])
  #expect(try await ui.call(ListMachines()).allSatisfy { !$0.machine.platform.isDevice })

  // Both directions of project creation, without a directory picker on the phone.
  let personal = try await ui.call(OnDevice(id, CreateFolder(name: "Personal")))
  #expect(personal.machineID == id && personal.managed)
  #expect(try await eventually {
    try await ui.call(ListProjects()).contains { $0.id == personal.projectID && $0.preferredMachineID == id }
  })
  let work = try await ui.call(CreateFolder(name: "Work"))
  #expect(try await eventually { try await phone.device.library.folder(work.id) != nil })
  let mobile = try await ui.call(OnDevice(id, CreateFolder(name: "Work", projectID: work.projectID)))
  #expect(try await eventually { try await mac.folder(mobile.id) != nil })
  _ = try await ui.call(UpdateProject(projectID: work.projectID, defaultMachineID: id))
  #expect(try await ui.call(ListProjects()).first { $0.id == work.projectID }?.preferredMachineID == id)
  do {
    _ = try await ui.call(OnDevice(id, CreateFolder(name: "Bad", path: phone.folder.path)))
    Issue.record("The phone accepted an external directory.")
  } catch let error as ProtocolError { #expect(error.code == .refused) }

  // A desktop-only runtime. The phone takes the same transcript and feeds
  // it into its first turn with its own Pi Durable and provider.
  let chat = try await ui.call(StartSession(runtime: StandInRuntime.kind, title: "Test", folderID: work.id,
                                            text: "remember the violet kite"))
  #expect(try await eventually { try await mac.items(sessionID: chat.id).count == 4 })
  let history = try await mac.items(sessionID: chat.id).map(\.id)
  let ontoPhone = MoveSession(sessionID: chat.id, machineID: id, folderID: mobile.id)
  let first = try await ui.call(ontoPhone)
  #expect(first.machineID == id && first.folderID == mobile.id && first.runtime == .piDurable)
  #expect(try await mac.session(chat.id)?.runtime == .piDurable)
  #expect(try await phone.device.library.items(sessionID: chat.id).prefix(history.count).map(\.id) == history)
  let watch = try await phone.watch(chat.id)
  _ = try await phone.ui.call(SendTurn(sessionID: chat.id, text: "What color?"))
  try await watch.idle(after: 1)
  #expect(await model.requests.last?.contains("violet kite") == true)
  let original = try #require(try await phone.device.library.nativeSession(for: chat.id)?.handle)

  // Moving from the Mac's UI still asks the phone to hand it over.
  let toMac = MoveSession(sessionID: chat.id, machineID: mac.machineID, folderID: work.id)
  let second = try await ui.call(OnDevice(id, toMac))
  #expect(second.machineID == mac.machineID && second.runtime == .piDurable && second.folderID == work.id)
  #expect(try await content(mac.items(sessionID: chat.id)).contains("assistant: First phone reply"))
  let again = try await ui.call(ontoPhone)
  #expect(again.machineID == id)
  let back = try await phone.watch(chat.id)
  _ = try await phone.ui.call(SendTurn(sessionID: chat.id, text: "back again"))
  try await back.idle(after: 1)
  #expect(await back.text == "Back on phone")
  #expect(try await phone.device.library.nativeSession(for: chat.id)?.handle != original)
  #expect(await model.requests.last?.contains("First phone reply") == true)

  await phone.device.setActive(false)
  #expect(try await events.next() == [])
  do {
    _ = try await ui.call(OnDevice(id, toMac))
    Issue.record("A disconnected phone handed over a chat.")
  } catch let error as ProtocolError { #expect(error.code == .ownerUnreachable) }
  #expect(try await mac.session(chat.id)?.machineID == id)
  await phone.device.setActive(true)
  #expect(try await events.next() == [id])
  let moved = try await phone.ui.call(toMac)
  #expect(moved.machineID == mac.machineID)

  // No scheduler or watch service on the destination. Refuse before the
  // source changes ownership or gives up a timer or GitHub watch.
  for kind in [ScheduleKind.timer, .wakeUp] {
    let timer = try await mac.saveSchedule(id: nil, ScheduleDraft(machineID: mac.machineID, kind: kind,
      title: "Check later", prompt: "Check later", sessionID: chat.id, startsAt: Date().addingTimeInterval(3600)))
    do {
      _ = try await ui.call(ontoPhone)
      Issue.record("An active timer or wake-up moved to the phone.")
    } catch let error as ProtocolError { #expect(error.code == .badRequest) }
    #expect(try await mac.schedule(timer.id)?.draft.enabled == true)
    try await mac.deleteSchedule(timer.id)
  }
  _ = try await mac.linkPullRequest(sessionID: chat.id, kind: .pullRequest, repository: "example/project", number: 1,
                                    url: "https://github.com/example/project/pull/1", watching: true)
  do {
    _ = try await ui.call(ontoPhone)
    Issue.record("A watched pull request moved to the phone.")
  } catch let error as ProtocolError { #expect(error.code == .badRequest) }
  #expect(try await mac.session(chat.id)?.machineID == mac.machineID)

  // The Mac can also start and interrupt a chat on its linked device. A
  // fetch by digest travels the other way on the same connection.
  await model.then({ $0.text("Got the attachment") }, { _ in try await Task.sleep(for: .seconds(30)) })
  let file = try await ui.call(PutContent(data: Data("Attachment from the Mac".utf8)))
  let attachment = Attachment(name: "note.txt", mimeType: "text/plain", digest: file.digest, size: file.size)
  let local = try await ui.call(OnDevice(id, StartSession(runtime: .piDurable, title: "Phone chat", folderID: personal.id,
                                                          text: "Read this", attachments: [attachment])))
  #expect(local.machineID == id && local.folderID == personal.id)
  #expect(try await phone.device.library.hasContent(file.digest))
  #expect(try await eventually {
    try await content(mac.items(sessionID: local.id)).contains("assistant: Got the attachment")
  })
  let status = OnDevice(id, ReadChatStatus(sessionID: local.id))
  _ = try await ui.call(OnDevice(id, SendTurn(sessionID: local.id, text: "Wait")))
  #expect(try await eventually { try await ui.call(status).run == .running })
  _ = try await ui.call(OnDevice(id, SetGoal(sessionID: local.id, goal: "Check the file")))
  #expect(try await ui.call(status).goal == "Check the file")
  _ = try await ui.call(OnDevice(id, SetGoal(sessionID: local.id, goal: nil)))
  _ = try await ui.call(OnDevice(id, InterruptTurn(sessionID: local.id)))
  #expect(try await eventually { try await ui.call(status).run == .idle })
  #expect(try await ui.call(status).goal == nil)

  let remote = Client(transport: connect(.tailnet(name: "Another computer")))
  _ = try await remote.open(Hello(role: .ui, machine: Machine(id: "remote", name: "UI"), appVersion: appVersion))
  do {
    _ = try await remote.call(status)
    Issue.record("Another machine could forward device commands through this Mac.")
  } catch let error as ProtocolError { #expect(error.code == .refused) }
  await remote.close()
}

@Test(.timeLimit(.minutes(2)))
func deviceHandoversRequireReadinessAndTransferOutstandingFiles() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("woven-devices-\(UUID().uuidString)")
  let mac = try await Library.open(folder: root, machineName: "Studio", platform: .mac)
  let core = try await ServerCore.start(library: mac, appVersion: appVersion,
    runtimes: [StandInRuntime(kind: .piDurable)], dataFolder: root, peers: TestDirectory())
  @Sendable func connect(_ origin: Caller.Origin) -> any MessageTransport {
    let (ours, theirs) = InMemoryTransport.pair()
    Task { await core.serve(theirs, origin: origin) }
    return ours
  }
  let ui = Client(transport: connect(.local))
  _ = try await ui.open(Hello(role: .ui, machine: Machine(id: "ui", name: "UI"), appVersion: appVersion))
  let accepts = Reachable()
  let model = Model()
  let phone = try await Device.start(model, signedIn: false, dial: { _, _ in
    RefusingFiles(connect(.tailnet(name: "First")), accepts: accepts)
  })
  let secondModel = Model()
  let other = try await Device.start(secondModel, dial: { _, _ in connect(.tailnet(name: "Second")) })
  defer {
    Task {
      for device in [phone, other] {
        await device.device.stop()
        try? FileManager.default.removeItem(at: device.folder)
      }
      await ui.close()
      await core.stop()
      await mac.close()
      try? FileManager.default.removeItem(at: root)
    }
  }
  let first = phone.device.library.machineID, second = other.device.library.machineID
  let code = try #require(ConnectionCode(code: "000-0AK"))
  let links = try await ui.subscribe(SubscribeConnectedDevices())
  var events = links.events.makeAsyncIterator()
  try await phone.device.add(code)
  #expect(try await events.next() == [first])
  let chat = try await ui.call(StartSession(runtime: .piDurable, title: "Busy", text: "hold this thought"))
  let status = ReadChatStatus(sessionID: chat.id)
  #expect(try await eventually { try await ui.call(status).run == .running })
  var move = MoveSession(sessionID: chat.id, machineID: first, folderID: nil)
  do {
    _ = try await ui.call(move)
    Issue.record("A signed-out phone took the chat.")
  } catch let error as ProtocolError { #expect(error.code == .refused) }
  #expect(try await ui.call(status).run == .running)
  _ = try await phone.ui.call(SetAPIKey(provider: "openai", key: "test-key"))
  do {
    _ = try await ui.call(move)
    Issue.record("A phone took a running turn without asking.")
  } catch let error as ProtocolError { #expect(error.code == .keepGoingNeeded) }
  #expect(try await ui.call(status).run == .running)
  await model.then({ $0.text("Continued on the phone") }, { $0.text("Saved a file") })
  move.keepGoing = true
  _ = try await ui.call(move)
  #expect(try await eventually { try await content(mac.items(sessionID: chat.id)).contains("assistant: Continued on the phone") })
  let file = try await phone.ui.call(PutContent(data: Data("Only on the phone".utf8)))
  let note = Attachment(name: "note.txt", mimeType: "text/plain", digest: file.digest, size: file.size)
  _ = try await phone.ui.call(SendTurn(sessionID: chat.id, text: "keep this", attachments: [note]))
  #expect(try await eventually { try await content(mac.items(sessionID: chat.id)).contains("assistant: Saved a file") })
  let back = MoveSession(sessionID: chat.id, machineID: mac.machineID, folderID: nil)
  do {
    _ = try await phone.ui.call(back)
    Issue.record("The move left a transferable attachment behind.")
  } catch let error as ProtocolError { #expect(error.message.contains("note.txt")) }
  #expect(try await phone.device.library.session(chat.id)?.machineID == first)
  accepts.takesFiles.withLock { $0 = true }
  _ = try await phone.ui.call(back)
  #expect(try await mac.hasContent(file.digest))

  // Stop here instead of continuing on the phone. The next transfer goes
  // directly from phone to phone through their shared computer.
  _ = try await ui.call(SendTurn(sessionID: chat.id, text: "hold another thought"))
  #expect(try await eventually { try await ui.call(status).run == .running })
  move.keepGoing = false
  _ = try await ui.call(move)
  #expect(try await phone.ui.call(status).run == .idle)
  let destinations = try await phone.ui.subscribe(SubscribeConnectedDevices())
  var choices = destinations.events.makeAsyncIterator()
  try await other.device.add(code)
  #expect(try await choices.next() == [second])
  #expect(try await eventually { try await phone.device.library.machine(second) != nil })
  let destination = MoveSession(sessionID: chat.id, machineID: second, folderID: nil)
  let handed = try await ui.call(OnDevice(first, destination))
  #expect(handed.machineID == second && handed.runtime == .piDurable)
  #expect(try await content(other.device.library.items(sessionID: chat.id)).contains("assistant: Saved a file"))
  await secondModel.then({ $0.text("On the second phone") })
  _ = try await other.ui.call(SendTurn(sessionID: chat.id, text: "remember?"))
  #expect(try await eventually { await secondModel.requests.last?.contains("Continued on the phone") == true })
}
