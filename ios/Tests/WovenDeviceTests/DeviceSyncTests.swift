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

  func advertise(_ library: Library, at address: String) async throws {
    let machine = try #require(try await library.machine(library.machineID))
    entries.withLock {
      $0[machine.id] = PeerStatus(online: true, syncs: true, appVersion: appVersion,
                                  address: address, port: wovenPort, machine: machine)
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

/// A connection on which the server refuses every file part, as a full
/// disk or a file too large for it would.
private final class RefusingFiles: MessageTransport {
  let incoming: AsyncThrowingStream<String, any Error>
  private let inner: any MessageTransport
  private let reply: AsyncThrowingStream<String, any Error>.Continuation

  init(_ inner: any MessageTransport) {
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
    if case .request(let id, PutContentPart.method, _)? = try? Message(text: text) {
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

  // A Quick Chat with a visual reply, before the device knows any machine.
  let chat = try await phone.ui.call(CreateSession(runtime: .piDurable, title: "Quick Chat"))
  let watching = try await phone.watch(chat.id)
  _ = try await phone.ui.call(SendTurn(sessionID: chat.id, text: "show hi"))
  try await watching.idle(after: 1)
  let reply = try #require(await watching.finished.compactMap { item -> VisualReply? in
    if case .visualReply(let reply) = item.content { reply } else { nil }
  }.first)

  // Adding the Mac syncs both ways. A file the Mac does not take does not
  // hold up the rows; it reaches the Mac on the next connection that takes it.
  let code = try #require(ConnectionCode(code: "000-0AK"))
  try await phone.device.add(code)
  let saved = try await phone.device.library.items(sessionID: chat.id).count
  #expect(try await eventually { try await mac.items(sessionID: chat.id).count == saved })
  #expect(try await !mac.hasContent(reply.digest))
  reachable.takesFiles.withLock { $0 = true }
  await phone.device.setActive(false)
  await phone.device.setActive(true)
  #expect(try await eventually { try await mac.hasContent(reply.digest) })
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
