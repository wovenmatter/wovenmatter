import Foundation
import WovenLibrary
import WovenProtocol

/// Server-to-server sync over the one protocol. Finds the other machines
/// through the tailnet, connects to each one that answers, pulls everything
/// past its cursor, then pulls again whenever that machine announces a change.
actor PeerSync {
  struct Status: Sendable {
    var online: Bool
    /// Its library has this one's shape, so the two sync.
    var syncs: Bool
    var appVersion: String
    /// The tailnet address its server answered on.
    var machine: TailnetMachine
    /// The machine as its server described itself, for one not yet synced here.
    var described: Machine
  }

  private struct SelfLink: Error {}
  /// A link that was up, and had been pulled from, ended.
  private struct LinkEnded: Error {}
  /// Another link already reaches the same machine (by its identifier).
  private struct DuplicateLink: Error {}

  private let library: Library
  private let tailnet: any Tailnet
  private let hello: Hello
  private let interval: Duration
  private var discovery: Task<Void, Never>?
  private var links: [TailnetMachine: Task<Void, Never>] = [:]
  /// The wait of each link asleep between attempts.
  private var naps: [TailnetMachine: Task<Void, Never>] = [:]
  private var clients: [String: Client] = [:]
  /// Addresses with a live link past its initial pull, or the start of the
  /// last attempt that failed. Discovery alone does not settle missed runs.
  private var ready: Set<TailnetMachine> = []
  private var failed: [TailnetMachine: ContinuousClock.Instant] = [:]
  private(set) var statuses: [String: Status] = [:] {
    didSet { for watcher in watchers.values { watcher.yield() } }
  }
  private var watchers: [UUID: AsyncStream<Void>.Continuation] = [:]
  /// The machines the first look at the tailnet found and has not yet
  /// pulled from or failed to reach; nil before that look.
  private var firstRound: Set<TailnetMachine>?
  /// The first look at the tailnet has run, and every machine it found has
  /// been pulled from once or could not be: the library holds what the other
  /// machines had when this server started.
  private(set) var firstRoundDone = false
  /// Tailnet addresses that turned out to be this machine.
  private var ownAddresses: Set<TailnetMachine> = []

  init(library: Library, tailnet: any Tailnet, hello: Hello, interval: Duration) {
    self.library = library
    self.tailnet = tailnet
    self.hello = hello
    self.interval = interval
  }

  func start() {
    guard discovery == nil else { return }
    let interval = interval
    discovery = Task { [weak self] in
      while !Task.isCancelled {
        await self?.discover()
        try? await Task.sleep(for: interval)
      }
    }
  }

  func stop() {
    discovery?.cancel()
    discovery = nil
    for link in links.values { link.cancel() }
    links.removeAll()
    for client in clients.values { Task { await client.close() } }
    clients.removeAll()
  }

  /// Looks at the tailnet now, connects to any address not yet linked, and
  /// drops links to addresses the tailnet no longer lists (a renamed or
  /// readdressed machine), so no dead duplicate stays behind.
  @discardableResult
  func discover() async -> Bool {
    guard let machines = try? await tailnet.machines() else {
      if firstRound == nil { firstRound = [] }
      reached(nil)
      return false
    }
    let listed = Set(machines)
    for (machine, task) in links where !listed.contains(machine) {
      task.cancel()
      links[machine] = nil
      failed[machine] = nil
    }
    let new = machines.filter { links[$0] == nil }
    for machine in new {
      links[machine] = Task { [weak self] in await self?.link(machine) }
    }
    if firstRound == nil { firstRound = Set(new) }
    reached(nil)
    return true
  }

  /// After this machine slept, when its links may be dead without its knowing: every
  /// link is made afresh and pulled from again, and `firstRoundDone` waits for that,
  /// as when the server started.
  func newRound() async {
    firstRoundDone = false
    let machines = ((try? await tailnet.machines()) ?? []).filter { !ownAddresses.contains($0) }
    firstRound = Set(machines)
    for client in clients.values { await client.close() }
    for machine in machines where links[machine] == nil {
      links[machine] = Task { [weak self] in await self?.link(machine) }
    }
    for nap in naps.values { nap.cancel() }
    reached(nil)
  }

  /// Looks at the tailnet now, and every link asleep between attempts tries
  /// again at once, its delay started afresh. A connect under way is left to
  /// finish. False when this machine could not even look at the tailnet.
  @discardableResult
  func retryNow() async -> Bool {
    let discovered = await discover()
    for nap in naps.values { nap.cancel() }
    return discovered
  }

  /// Before taking over or catching up, give a stalled connection time to
  /// finish and try again. An old failure or a pull still in flight is not
  /// evidence that no other machine ran the task.
  func checkScheduledRuns(interval: Duration) async -> Bool {
    let start = ContinuousClock.now
    for _ in 0..<2 {
      let discovered = await retryNow()
      do { try await Task.sleep(for: interval, clock: .suspending) } catch { return false }
      guard discovered, !Task.isCancelled else { return false }
    }
    return links.keys.allSatisfy { machine in
      ownAddresses.contains(machine) || ready.contains(machine) || failed[machine].map { $0 >= start } == true
    }
  }

  /// A connection has just come in from that tailnet address, so the machine
  /// there is up: a link to it asleep between attempts tries again at once.
  func heard(from host: String) {
    for (machine, nap) in naps where machine.host == host { nap.cancel() }
  }

  /// That machine has been pulled from once, or could not be.
  private func reached(_ machine: TailnetMachine?) {
    if let machine { firstRound?.remove(machine) }
    if firstRound?.isEmpty == true { firstRoundDone = true }
  }

  /// The connection to another machine's server, while it is linked.
  func client(for machineID: String) -> Client? {
    clients[machineID]
  }

  /// Every machine linked now, with its connection.
  func linked() -> [String: Client] {
    clients
  }

  /// Where another machine's server was last reached on the tailnet.
  func address(of machineID: String) -> TailnetMachine? {
    statuses[machineID]?.machine
  }

  /// Yields whenever another machine is linked or lost, until the stream ends.
  func statusChanges() -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    watchers[id] = continuation
    continuation.onTermination = { [weak self] _ in Task { await self?.unwatch(id) } }
    return stream
  }

  private func unwatch(_ id: UUID) {
    watchers[id] = nil
  }

  /// Whether this server is linked to that machine's server now.
  func isOnline(_ machineID: String) -> Bool {
    statuses[machineID]?.online == true
  }

  /// The machines whose servers this one is linked to now.
  func onlineMachineIDs() -> Set<String> {
    Set(statuses.filter(\.value.online).keys)
  }

  /// Looks at the tailnet until that machine's server answers, for up to
  /// `timeout`; true when it did.
  func waitForServer(of machineID: String, timeout: Duration) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if statuses[machineID]?.online == true { return true }
      await retryNow()
      try? await Task.sleep(for: .seconds(2))
    }
    return false
  }

  private func unlinked(_ machine: TailnetMachine) {
    links[machine] = nil
  }

  /// Fetches a file this machine lacks from whichever linked machine has
  /// it, writing it to disk piece by piece rather than holding it in memory.
  func fetchContent(_ digest: String) async -> Bool {
    for client in clients.values {
      guard let file = try? library.incomingFile() else { return false }
      do {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        var received: Int64 = 0
        do {
          while true {
            let chunk = try await client.call(FetchContent(digest: digest, offset: received))
            try handle.write(contentsOf: chunk.data)
            received += Int64(chunk.data.count)
            if chunk.data.isEmpty || received >= chunk.size { break }
          }
          try handle.close()
        } catch {
          try? handle.close()
          throw error
        }
        guard try Library.digest(ofFile: file) == digest else {
          try? FileManager.default.removeItem(at: file)
          continue
        }
        try await library.storeContent(movingFile: file)
        return true
      } catch {
        try? FileManager.default.removeItem(at: file)
        continue
      }
    }
    return false
  }

  /// Keeps one machine linked, reconnecting with backoff.
  private func link(_ machine: TailnetMachine) async {
    var delay = Duration.seconds(1)
    while !Task.isCancelled {
      // A link that was up has been reached already; only a failed attempt counts now.
      let started = ContinuousClock.now
      var linked = false
      do {
        try await follow(machine)
        linked = true
        delay = .seconds(1)
      } catch is LinkEnded {
        linked = true
      } catch is SelfLink {
        ownAddresses.insert(machine)
        reached(machine)
        return
      } catch is DuplicateLink {
        // The other link serves that machine; discovery may try this address again later.
        reached(machine)
        unlinked(machine)
        return
      } catch {}
      if !linked {
        if !Task.isCancelled { failed[machine] = started }
        reached(machine)
      }
      // A task of its own, so `retryNow` can end it early.
      let nap = Task { [delay] in _ = try? await Task.sleep(for: delay) }
      naps[machine] = nap
      await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
      if naps[machine] == nap { naps[machine] = nil }
      delay = nap.isCancelled ? .seconds(1) : min(delay * 2, .seconds(60))
    }
  }

  private func follow(_ machine: TailnetMachine) async throws {
    let client = Client(transport: try await connectWebSocket(.tcp(host: machine.host, port: machine.port)))
    // A machine that accepts the connection but never says hello is dropped.
    let timer = Task {
      try await Task.sleep(for: .seconds(10))
      await client.close()
    }
    let remote: Hello
    do {
      remote = try await client.open(hello)
      timer.cancel()
    } catch {
      timer.cancel()
      await client.close()
      throw error
    }
    let peerID = remote.machine.id
    guard peerID != library.machineID else {
      await client.close()
      throw SelfLink()
    }
    if clients[peerID] != nil {
      await client.close()
      throw DuplicateLink()
    }
    // Machines on any releases link and show online; they sync only while
    // their libraries have the same shape.
    let syncs = remote.libraryShape != nil && remote.libraryShape == hello.libraryShape
    failed[machine] = nil
    statuses[peerID] = Status(online: true, syncs: syncs, appVersion: remote.appVersion, machine: machine,
                              described: remote.machine)
    defer {
      ready.remove(machine)
      statuses[peerID]?.online = false
      if clients[peerID] === client { clients[peerID] = nil }
      Task { await client.close() }
    }
    clients[peerID] = client
    let changes = try await client.subscribe(SubscribeLibrary())
    guard syncs else {
      // Kept linked, so it stays online and is noticed when it goes, but
      // nothing is pulled until both run the same release.
      ready.insert(machine)
      reached(machine)
      do { for try await _ in changes.events {} } catch { throw LinkEnded() }
      return
    }
    try await pull(from: client, machineID: peerID)
    ready.insert(machine)
    reached(machine)
    do {
      for try await _ in changes.events {
        try await pull(from: client, machineID: peerID)
      }
    } catch {
      throw LinkEnded()
    }
  }

  /// Pulls everything past the cursor, then puts right what devices did apart, only
  /// once the whole of it has arrived, so a part of it is never acted on.
  private func pull(from client: Client, machineID: String) async throws {
    while true {
      let cursor = try await library.cursor(for: machineID)
      let page = try await client.call(SyncPull(after: cursor))
      try await library.apply(page, from: machineID)
      if !page.more { break }
    }
    try await library.settleProjects()
  }

  /// Asks `machineID`'s server to let this one run a task's occurrence. True when it
  /// grants it, and when it cannot be reached or does not answer in time, as then it
  /// is not running it either.
  func claimRun(_ machineID: String, _ scheduleID: String, _ due: Date) async -> Bool {
    guard let client = clients[machineID] else { return true }
    return (try? await client.call(ClaimScheduledRun(scheduleID: scheduleID, dueAt: due), timeout: .seconds(10))) ?? true
  }
}

extension PeerSync: Peers {
  func reached() -> [String: PeerStatus] {
    statuses.mapValues {
      PeerStatus(online: $0.online, syncs: $0.syncs, appVersion: $0.appVersion, address: $0.machine.host,
                 port: $0.machine.port, machine: $0.described)
    }
  }

  func changes() -> AsyncStream<Void> { statusChanges() }
}
