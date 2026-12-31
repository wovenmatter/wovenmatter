import Foundation
import WovenLibrary
import WovenProtocol
import WovenServerCore

/// The device's links to the person's machines. Each machine in the address
/// book gets one connection the device opens, as a device, kept up with
/// back-off; over it the device's library and that server's stay level.
/// Every server reached tells the device where the others are. A machine
/// whose library has another shape stays linked and online, and nothing is
/// pulled from it or pushed to it until both run the same release.
actor Machines: Peers {
  /// Opens a connection to a server; a test may give another.
  typealias Dial = @Sendable (_ host: String, _ port: Int) async throws -> any MessageTransport

  private let library: Library
  private let appVersion: String
  /// The shape this device says its library has.
  private let libraryShape: String
  private let dial: Dial
  private let network: DeviceNetwork
  private let handOff: ContentHandOff
  private var book: AddressBook {
    didSet { if book.entries != oldValue.entries { tell() } }
  }
  private var links: [String: Task<Void, Never>] = [:]
  private var clients: [String: Client] = [:]
  /// Each machine reached since launch, as it was last reached.
  private var statuses: [String: PeerStatus] = [:] {
    didSet { tell() }
  }
  private var active = true
  // An explicit disconnect invalidates discovery and dials already in flight.
  private var generation = UUID()
  private var stopped = false
  private var firstPull: Task<Void, any Error>?
  private var seeded = false
  private var watcher: Task<Void, Never>?
  /// Who hears that what `reached` reports may have changed (`changes`).
  private var watchers: [UUID: AsyncStream<Void>.Continuation] = [:]

  init(library: Library, appVersion: String, libraryShape: String, folder: URL, network: DeviceNetwork, dial: @escaping Dial) {
    self.library = library
    self.appVersion = appVersion
    self.libraryShape = libraryShape
    self.dial = dial
    self.network = network
    book = AddressBook(file: folder.appendingPathComponent("machines.json"), network: network)
    handOff = ContentHandOff(library: library, file: folder.appendingPathComponent("content-handed.json"))
  }

  /// Dials every machine in the address book, and forgets one the library
  /// says was removed.
  private weak var core: ServerCore?

  func start(core: ServerCore) {
    self.core = core
    for id in book.entries.keys { link(id) }
    let changes = library.changes()
    watcher = Task { [weak self] in
      for await _ in changes { await self?.forgetRemoved() }
    }
  }

  func stop() {
    generation = UUID()
    stopped = true
    watcher?.cancel()
    for watcher in watchers.values { watcher.finish() }
    watchers.removeAll()
    unlinkAll()
  }

  /// Leaves every machine while the app is in the background, and dials
  /// them all again at once when it comes back.
  func setActive(_ value: Bool) {
    guard value != active else { return }
    active = value
    if value {
      for id in book.entries.keys { link(id) }
    } else {
      unlinkAll()
    }
  }

  /// A route changed while the app was open. Wake only offline links.
  func retryOffline() {
    for id in book.entries.keys where clients[id] == nil {
      links.removeValue(forKey: id)?.cancel()
      link(id)
    }
  }

  func add(_ address: MachineAddress) async throws -> String {
    let start = generation
    let code = try await address.resolve()
    guard start == generation else { throw CancellationError() }
    return try await add(code)
  }

  /// Dials the server a connection code names. Once it answers as a Woven
  /// server that supports devices, every machine it knows is remembered.
  func add(_ code: ConnectionCode) async throws -> String {
    try await add(host: code.address, port: code.port)
  }

  func add(host: String, port: Int) async throws -> String {
    let start = generation
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    guard network.admits(host: host, port: port) else { throw DeviceConnectionError.unreachable(address: host, port: port) }
    let client: Client
    let remote: Hello
    do {
      (client, remote) = try await open(host: host, port: port)
    } catch let error as DeviceConnectionError {
      throw error
    } catch is ProtocolError {
      throw DeviceConnectionError.notWoven(address: host, port: port)
    } catch {
      throw DeviceConnectionError.unreachable(address: host, port: port)
    }
    defer { Task { await client.close() } }
    try Task.checkCancellation()
    guard start == generation, !library.isRemoved else { throw CancellationError() }
    // Only a new, explicit connection can replace a different machine here.
    for (id, entry) in book.entries where entry.host == host && entry.port == port && id != remote.machine.id {
      unlink(id)
      book.remove(id)
    }
    if let old = book.entries[remote.machine.id], old.host != host || old.port != port {
      unlink(remote.machine.id)
    }
    book.set(remote.machine.id, .init(name: remote.machine.name, host: host, port: port,
                                      appVersion: remote.appVersion))
    link(remote.machine.id)
    await learn(from: client)
    try Task.checkCancellation()
    guard start == generation, !library.isRemoved else { throw CancellationError() }
    return remote.machine.id
  }

  /// Forgets every machine. The library stays as it is.
  func forgetAll() async {
    generation = UUID()
    let ids = Array(book.entries.keys)
    unlinkAll()
    book.removeAll()
    statuses.removeAll()
    for id in ids { await handOff.forget(id) }
  }

  // MARK: Peers

  /// Every remembered machine, online or not, at its address, so the UI can
  /// reach it directly and keep trying while it is offline. A machine not
  /// reached since launch has the release it last said it runs, and is
  /// taken to sync, so nothing says it cannot before anything is known. Only
  /// one reached is ever listed as it described itself, so the others are
  /// described by their entries alone.
  func reached() -> [String: PeerStatus] {
    book.entries.reduce(into: [:]) { result, item in
      let (id, entry) = item
      let status = statuses[id]
      result[id] = PeerStatus(online: status?.online ?? false, syncs: status?.syncs ?? true,
                              appVersion: status?.appVersion ?? entry.appVersion ?? appVersion,
                              address: entry.host, port: entry.port,
                              machine: status?.machine ?? Machine(id: id, name: entry.name, platform: .mac))
    }
  }

  func changes() -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    watchers[id] = continuation
    continuation.onTermination = { [weak self] _ in Task { await self?.unwatch(id) } }
    return stream
  }

  private func unwatch(_ id: UUID) {
    watchers[id] = nil
  }

  private func tell() {
    for watcher in watchers.values { watcher.yield() }
  }

  func client(for machineID: String) -> Client? {
    clients[machineID]
  }

  func prepareMove(_ sessionID: String, to machineID: String, client: Client) async throws -> [String] {
    try await handOff.finish(sessionID, to: client, machineID: machineID)
  }

  /// Fetches a file from whichever linked server has it, a piece at a time,
  /// checks its digest and stores it.
  func fetchContent(_ digest: String) async -> Bool {
    for client in clients.values {
      guard let file = try? library.incomingFile() else { return false }
      do {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var received: Int64 = 0
        while true {
          let chunk = try await client.call(FetchContent(digest: digest, offset: received))
          try handle.write(contentsOf: chunk.data)
          received += Int64(chunk.data.count)
          if chunk.data.isEmpty || received >= chunk.size { break }
        }
        try handle.close()
        guard try Library.digest(ofFile: file) == digest else {
          try? FileManager.default.removeItem(at: file)
          continue
        }
        try await library.storeContent(movingFile: file)
        return true
      } catch {
        try? FileManager.default.removeItem(at: file)
      }
    }
    return false
  }

  // MARK: Links

  private func link(_ id: String) {
    guard !stopped, active, links[id] == nil, !library.isRemoved else { return }
    links[id] = Task { [weak self] in await self?.keep(id) }
  }

  private func unlink(_ id: String) {
    links.removeValue(forKey: id)?.cancel()
    if let client = clients.removeValue(forKey: id) { Task { await client.close() } }
    statuses[id] = nil
  }

  private func unlinkAll() {
    for link in links.values { link.cancel() }
    links.removeAll()
    for client in clients.values { Task { await client.close() } }
    clients.removeAll()
    for id in statuses.keys { statuses[id]?.online = false }
  }

  /// Keeps one machine linked, reconnecting with back-off, for as long as
  /// it is in the address book.
  private func keep(_ id: String) async {
    var delay = Duration.seconds(1)
    while !Task.isCancelled, active, !library.isRemoved, let entry = book.entries[id] {
      // A link that completed its first sync starts the back-off again when it drops.
      try? await follow(id, entry, linked: { delay = .seconds(1) })
      try? await Task.sleep(for: delay)
      delay = min(delay * 2, .seconds(60))
    }
    if links[id] != nil, !Task.isCancelled { links[id] = nil }
  }

  /// One connection's life: hello, then sync until it closes.
  private func follow(_ id: String, _ entry: AddressBook.Entry, linked: () -> Void) async throws {
    let (client, remote) = try await open(host: entry.host, port: entry.port)
    defer {
      // Only this link's own end says the machine is offline: a newer link may be up already.
      if clients[id] === client {
        clients[id] = nil
        statuses[id]?.online = false
      }
      Task { await client.close() }
    }
    // A link given up while it said hello leaves the machine to the newer one.
    try Task.checkCancellation()
    // Reuse of an address is not permission to trust a different server.
    guard remote.machine.id == id, book.entries[id]?.host == entry.host,
          book.entries[id]?.port == entry.port else { throw ConnectionClosed() }
    var reached = entry
    reached.name = remote.machine.name
    reached.appVersion = remote.appVersion
    book.set(id, reached)
    // Servers that support devices link and show online. They sync while
    // their libraries have the same shape.
    let syncs = remote.libraryShape != nil && remote.libraryShape == libraryShape
    clients[id] = client
    statuses[id] = PeerStatus(online: true, syncs: syncs, appVersion: remote.appVersion, address: entry.host,
                              port: entry.port, machine: remote.machine)
    await learn(from: client)
    try Task.checkCancellation()
    let library = library, handOff = handOff
    let announced = try await client.subscribe(SubscribeLibrary())
    guard syncs else {
      linked()
      // Kept linked, so it stays online and is noticed when it goes, but
      // nothing is pulled or pushed until their library shapes match.
      for try await _ in announced.events {}
      return
    }
    let changes = library.changes()
    try await initialPull(from: client, id: id)
    try Task.checkCancellation()
    try await library.push(to: client)
    try Task.checkCancellation()
    // A failure to accept commands must not interrupt two-way sync.
    try? await core?.answerDeviceRequests(over: client, from: remote)
    linked()
    let files = library.changes()
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        for try await _ in announced.events { try await library.pull(from: client, machineID: id) }
      }
      group.addTask {
        for await _ in changes { try await library.push(to: client) }
      }
      // A large or refused file must not hold up subsequent rows.
      group.addTask {
        try await handOff.handOver(to: client, machineID: id, fresh: true)
        for await _ in files { try await handOff.handOver(to: client, machineID: id) }
      }
      // Machines that join later, or answer somewhere new, are learned as they appear.
      group.addTask { [weak self] in
        while true {
          try await Task.sleep(for: .seconds(60))
          await self?.learn(from: client)
        }
      }
      defer { group.cancelAll() }
      try await group.next()
    }
  }

  /// Seed from one server. Others can then compare their indexes against
  /// those rows. A failed first connection lets another server take its place.
  private func initialPull(from client: Client, id: String) async throws {
    while !seeded, let pending = firstPull {
      _ = await pending.result
      try Task.checkCancellation()
      await Task.yield()
    }
    try Task.checkCancellation()
    if seeded { return try await library.pull(from: client, machineID: id) }
    let task = Task { [library] in try await library.pull(from: client, machineID: id) }
    firstPull = task
    defer { firstPull = nil }
    try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    seeded = true
  }

  /// Connects and says hello as this device; fails within ten seconds when
  /// nothing answers as a Woven server.
  private func open(host: String, port: Int) async throws -> (Client, Hello) {
    guard let device = try await library.machine(library.machineID) else { throw ConnectionClosed() }
    let client = Client(transport: try await dial(host, port))
    let timer = Task {
      try await Task.sleep(for: .seconds(10))
      await client.close()
    }
    defer { timer.cancel() }
    do {
      let remote = try await client.open(Hello(role: .device, machine: device, appVersion: appVersion,
                                               libraryShape: libraryShape))
      guard remote.role == .server, !remote.machine.platform.isDevice, !remote.machine.id.isEmpty else { throw DeviceConnectionError.notWoven(address: host, port: port) }
      return (client, remote)
    } catch let error as DeviceConnectionError {
      await client.close()
      throw error
    } catch {
      await client.close()
      throw DeviceConnectionError.notWoven(address: host, port: port)
    }
  }

  /// Remembers where every machine a server knows answers.
  private func learn(from client: Client) async {
    let start = generation
    guard !Task.isCancelled, !stopped,
          let listed = try? await client.call(ListMachines(), timeout: .seconds(20)),
          start == generation, !Task.isCancelled, !library.isRemoved else { return }
    for status in listed {
      guard let host = status.address, let port = status.port, !status.machine.platform.isDevice else { continue }
      // A peer's stale address cannot override a working link, or name
      // a different machine at an address already in use.
      let known = book.entries[status.machine.id]
      guard known == nil || (status.online && clients[status.machine.id] == nil),
            !book.entries.contains(where: { $0.key != status.machine.id && $0.value.host == host && $0.value.port == port })
      else { continue }
      let entry = AddressBook.Entry(name: status.machine.name, host: host, port: port,
                                    appVersion: known?.appVersion ?? status.appVersion)
      if book.set(status.machine.id, entry) { link(status.machine.id) }
    }
  }

  /// A machine removed from the library is forgotten here too.
  private func forgetRemoved() async {
    for id in book.entries.keys {
      guard let row = try? await library.row("machines", id: id), row.deleted else { continue }
      unlink(id)
      book.remove(id)
      await handOff.forget(id)
    }
  }
}

/// Why a connection code did not connect, for the person.
public enum DeviceConnectionError: Error, LocalizedError, Sendable, Hashable {
  /// A name produced no Tailscale IPv4 address.
  case unresolved
  /// Nothing answered there.
  case unreachable(address: String, port: Int)
  /// Something answered that is not a Woven Matter server.
  case notWoven(address: String, port: Int)

  public var errorDescription: String? {
    switch self {
    case .unresolved:
      "Couldn’t find that name on your tailnet. Check MagicDNS or enter the Tailscale IP address."
    case .unreachable(let address, let port):
      "Nothing answered at \(address):\(port). Check that the Mac is on and that Tailscale is connected on both."
    case .notWoven(let address, let port):
      "\(address):\(port) is not a Woven Matter server."
    }
  }
}
