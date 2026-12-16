import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol
#if canImport(Glibc)
import Glibc
#endif

/// The background server of one machine: the only thing that touches its
/// library, the owner of everything that runs there, and the end of every
/// connection from its UI and from other machines.
public final class WovenServer: Sendable {
  public struct Options: Sendable {
    /// Holds `library.sqlite` and the content store.
    public var dataFolder: URL
    /// The Unix socket for the UI on this machine, or nil for none.
    public var socketPath: String?
    /// A fixed TCP address for other machines, or nil for none. Port 0 picks one.
    public var listen: (host: String, port: Int)?
    /// The port for other machines on this machine's own tailnet address, or
    /// nil for none. The server listens there whenever Tailscale is connected:
    /// it starts when Tailscale connects, stops when it disconnects, and moves
    /// when the address changes.
    public var tailnetPort: Int?
    public var appVersion: String
    /// This machine's name the first time the library is created.
    public var machineName: String
    public var tailnet: any Tailnet
    public var runtimes: [any Runtime]
    /// How often the tailnet is looked at for new machines.
    public var discoveryInterval: Duration
    /// How often this machine's own tailnet address is looked at. Short, so a
    /// machine back on the tailnet listens within seconds; a look that finds
    /// nothing new only reads this machine's network addresses.
    public var tailnetLookInterval: Duration = .seconds(5)
    /// Where new blank folders are made.
    public var foldersRoot: URL
    /// Where this machine's private key and subscription sign-ins are kept;
    /// nil for the Keychain on a Mac and a private file on Linux.
    public var secretStore: (any SecretStore)?
    /// How this machine runs the bots when it is their host; tests give a stand-in.
    var botsHosting: BotsHosting = .standard
    /// The scheduler's clock; tests move it.
    var schedulerClock: @Sendable () -> Date = { Date() }
    /// How pull requests and runs are read; tests give a stand-in for `gh`.
    var gitHubReader: any GitHubReading = GitHubCLI()
    /// The runtime that names new chats.
    var titleRuntime: RuntimeKind = .codex
    /// The shape this server says its library has; tests give another.
    var libraryShape = Schema.shape
    /// A development instance's name: servers it installs elsewhere are that instance too.
    public var instance: String?
    /// It offers the stand-in runtime, and so do servers it installs.
    public var offersStandIn = false
    /// As it starts, it asks each ready runtime that has not reported here
    /// what it offers, so a new chat lists its models before any has run.
    public var learnsRuntimeOptions = false
    /// How a Mac reaches this machine over SSH, for a Linux server a Mac
    /// installed: written onto this machine's row before anything can read it.
    public var sshRoute: (host: String, user: String?)?
    /// The home folder whose harness histories (Codex, Claude Code, Grok
    /// Build, OpenCode, the Pi CLI) this server counts usage from, and whose
    /// Codex and Grok Build sign-ins Pi Durable and the bots use; nil for none.
    public var harnessHome: URL?
    /// Reads the harnesses' sign-ins in place of `harnessHome`'s; tests give a stand-in.
    var harnessCredentials: HarnessCredentials?
    /// It sends anonymous usage statistics. Only a release server does.
    public var sendsAnalytics = false
    /// Where those statistics go; tests give a stand-in.
    var analyticsDelivery: (any AnalyticsDelivery)?

    public init(dataFolder: URL, socketPath: String?, listen: (host: String, port: Int)?, appVersion: String,
                machineName: String, tailnet: any Tailnet, runtimes: [any Runtime], discoveryInterval: Duration = .seconds(30),
                foldersRoot: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Woven Matter")) {
      self.dataFolder = dataFolder
      self.socketPath = socketPath
      self.listen = listen
      self.appVersion = appVersion
      self.machineName = machineName
      self.tailnet = tailnet
      self.runtimes = runtimes
      self.discoveryInterval = discoveryInterval
      self.foldersRoot = foldersRoot
      self.secretStore = nil
    }
  }

  let library: Library
  public let hello: Hello
  /// The TCP port of the fixed address (`Options.listen`), when it has one.
  public let port: Int?
  /// Where other machines reach this server now: nil when it has no address
  /// for them, or follows Tailscale (`Options.tailnetPort`) and Tailscale is
  /// not connected.
  public var address: (host: String, port: Int)? {
    get async {
      if let tailnetListener { return await tailnetListener.address }
      return port.flatMap { port in fixedHost.map { ($0, port) } }
    }
  }
  var secretsForTests: Secrets { secrets }
  var toolKeysForTests: ToolKeys { endpoint.keys }
  /// This machine's permanent identifier.
  public var machineID: String { library.machineID }
  let sessions: SessionManager
  private let peers: PeerSync
  private let secrets: Secrets
  private let github: GitHub
  let bots: BotsHost
  private let listeners: [Listener]
  private let tailnetListener: TailnetListener?
  private let fixedHost: String?
  private let endpoint: MCPEndpoint
  private let scheduler: Scheduler
  private let titles: Titles
  private let keepAwake: KeepAwake
  private let subagents: Subagents
  private let loopback: Loopback
  private let browser: BrowserStore
  private let usage: UsageScanner?
  private let connections = Mutex<[UUID: any MessageTransport]>([:])
  private let removal = Mutex<(removed: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))
  private let watcher = Mutex<Task<Void, Never>?>(nil)
  let dataFolder: URL
  let socketPath: String?

  public static func start(_ options: Options) async throws -> WovenServer {
    let library = try await Library.open(folder: options.dataFolder, machineName: options.machineName)
    guard let machine = try await library.machine(library.machineID) else {
      throw ProtocolError(.failed, "The library has no row for this machine.")
    }
    // Before it listens or links, so its row never reaches another machine without it.
    if let route = options.sshRoute {
      try await library.setSSHRoute(of: library.machineID, host: route.host, user: route.user)
    }
    let harness = options.harnessCredentials ?? options.harnessHome.map {
      HarnessCredentials(home: $0, scratch: options.dataFolder.appendingPathComponent("scratch/sign-ins", isDirectory: true))
    } ?? .nothing()
    let secrets = try await Secrets.open(library: library, store: options.secretStore ?? standardSecretStore(
      dataFolder: options.dataFolder, machineID: library.machineID), harness: harness)
    for runtime in options.runtimes {
      (runtime as? PiDurableRuntime)?.credentials.attach(secrets)
      (runtime as? ACPRuntime)?.signIns?.attach(harness)
    }
    // Made before the window asks, so it can read it from the Keychain.
    _ = try await secrets.browserWindowKey()
    // Before any runtime starts, so every one inherits the git environment.
    let github = try await GitHub.start(library: library, secrets: secrets, dataFolder: options.dataFolder)
    let hello = Hello(role: .server, machine: machine, appVersion: options.appVersion, libraryShape: options.libraryShape)
    let toolKeys = ToolKeys(socketPath: try SocketFolder.path("tools.sock", for: options.dataFolder))
    let gateway = GatewayService(library: library, secrets: secrets)
    let sessions = SessionManager(library: library, runtimes: options.runtimes,
                                  scratch: options.dataFolder.appendingPathComponent("scratch", isDirectory: true),
                                  worktrees: options.dataFolder.appendingPathComponent("worktrees", isDirectory: true),
                                  foldersRoot: options.foldersRoot, toolKeys: toolKeys, gateway: gateway)
    await sessions.start()
    let titles = Titles(library: library, sessions: sessions, runtime: options.titleRuntime,
                        scratch: options.dataFolder.appendingPathComponent("scratch", isDirectory: true))
    let peers = PeerSync(library: library, tailnet: options.tailnet, hello: hello, interval: options.discoveryInterval)
    let pullRequests = PullRequestWatcher(library: library, sessions: sessions, reader: options.gitHubReader)
    let scheduler = Scheduler(library: library, sessions: sessions, now: options.schedulerClock,
                              online: { await peers.syncingMachineIDs().union([library.machineID]) },
                              settled: { await peers.firstRoundDone },
                              claim: { machineID, scheduleID, due in await peers.claimRun(machineID, scheduleID, due) },
                              woke: { await peers.newRound() }, pullRequests: pullRequests)
    await pullRequests.setPoke { await scheduler.poke() }
    sessions.pullRequestEvents.set { sessionID in await pullRequests.readSoon(sessionID) }
    await sessions.settle(on: { await peers.firstRoundDone })
    // A chat moving to another machine is handed to that machine's server.
    @Sendable func callPeer<R: Request>(_ request: R, on machineID: String, timeout: Duration) async throws -> R.Reply {
      let name = await library.deviceName(machineID)
      let unreachable = ProtocolError(.ownerUnreachable, "\(name) is not reachable, so the chat cannot move there now.",
                                      machineID: machineID)
      guard let client = await peers.client(for: machineID) else { throw unreachable }
      do {
        return try await client.call(request, timeout: timeout)
      } catch let error as ProtocolError {
        throw error
      } catch {
        throw unreachable
      }
    }
    await sessions.handOff(SessionManager.HandOff(
      check: { check, machineID in _ = try await callPeer(check, on: machineID, timeout: .seconds(30)) },
      // Setting up its code there can take a while: cloning its repository, say.
      take: { take, machineID in try await callPeer(take, on: machineID, timeout: .seconds(3600)) },
      reaches: { machineID in await peers.client(for: machineID) != nil }))
    if options.learnsRuntimeOptions { Task { await sessions.learnAll() } }
    let tailnetListener = options.tailnetPort.map {
      TailnetListener(tailnet: options.tailnet, port: $0, interval: options.tailnetLookInterval)
    }
    var routes = makeRouter(library: library, sessions: sessions, peers: peers, appVersion: options.appVersion,
                            libraryShape: options.libraryShape, fixedAddress: options.listen?.host, tailnetListener: tailnetListener)
    registerProjects(&routes, library: library, peers: peers, root: options.foldersRoot)
    registerRuntimes(&routes, sessions: sessions, secrets: secrets)
    registerStorage(&routes, dataFolder: options.dataFolder)
    registerLocalModelServers(&routes, sessions: sessions, secrets: secrets)
    registerArtifacts(&routes, library: library)
    registerLibraryItems(&routes, library: library)
    registerSchedules(&routes, library: library, sessions: sessions)
    registerGoals(&routes, library: library, sessions: sessions)
    let databases = Databases(library: library, peers: peers,
                              folder: options.dataFolder.appendingPathComponent("databases", isDirectory: true))
    registerDatabases(&routes, databases: databases)
    registerGitHub(&routes, github: github)
    registerUsage(&routes, library: library, secrets: secrets, sessions: sessions, dataFolder: options.dataFolder)
    let bots = BotsHost(library: library, secrets: secrets, peers: peers, dataFolder: options.dataFolder,
                        instance: options.instance, hosting: options.botsHosting)
    registerBots(&routes, bots: bots, library: library, sessions: sessions)
    registerBotsTransfer(&routes, bots: bots)
    registerBotsEngine(&routes, bots: bots)
    let tools = WovenTools(library: library, sessions: sessions, databases: databases, peers: peers, bots: bots,
                           pullRequests: pullRequests)
    registerTools(&routes, tools: tools)
    registerSubagents(&routes, subagents: tools.subagents)
    registerOutsideAgents(&routes, keys: toolKeys, library: library)
    registerMCPGateway(&routes, gateway: gateway)
    let loopback = Loopback(peers: peers)
    registerLoopback(&routes, loopback: loopback, library: library)
    let browser = BrowserStore(library: library, secrets: secrets)
    registerBrowser(&routes, browser: browser)
    await bots.offerTools(tools)
    await bots.offerGateway(gateway)
    let endpoint = MCPEndpoint(keys: toolKeys, tools: tools, gateway: gateway)
    try endpoint.start()
    #if os(macOS)
    let install: LinuxInstall? = LinuxInstall(bundle: LinuxInstall.standardBundle, instance: options.instance,
                                              port: options.tailnetPort ?? options.listen?.port ?? wovenPort,
                                              appVersion: options.appVersion,
                                              standIn: options.offersStandIn)
    #else
    let install: LinuxInstall? = nil
    #endif
    registerMachineInstall(&routes, library: library, peers: peers, tailnet: options.tailnet, install: install)
    registerServerControl(&routes, library: library, sessions: sessions, peers: peers, tailnet: options.tailnet,
                          dataFolder: options.dataFolder, instance: options.instance, install: install)
    let keepAwake = KeepAwake(library: library)
    let stores: [(kind: PiStoreKind, url: URL)] = [
      (.piDurable, options.dataFolder.appendingPathComponent("pi-durable/pi-durable.sqlite")),
      (.bots, options.dataFolder.appendingPathComponent("bots/bots.sqlite")),
    ]
    let usage = options.harnessHome.map {
      UsageScanner(library: library, home: $0, environment: ProcessInfo.processInfo.environment, stores: stores)
    }
    if let usage {
      sessions.historyTurns.set { Task { await usage.nudge() } }
      bots.usage.set(BotsUsageHook.Actions(read: { await usage.readStores(.bots) }, hold: { await usage.holdBots(limit: .seconds(30)) },
                                           release: { await usage.releaseBots() }, install: { try await usage.installBotsPlace($0) }))
    }
    let analytics = Analytics(library: library,
                              delivery: options.analyticsDelivery ?? (options.sendsAnalytics ? PostHogDelivery() : nil),
                              appVersion: options.appVersion, settled: { await peers.firstRoundDone })
    registerAnalytics(&routes, analytics: analytics)
    routes.handled = { method, params, caller in analytics.handled(method, params, caller) }
    let router = routes
    let pending = PendingServer()
    let tailnet = options.tailnet

    var listeners: [Listener] = []
    do {
      if let path = options.socketPath {
        listeners.append(try await Listener.start(.unix(path: path)) { transport, _ in
          await pending.accept(transport, origin: .local, router: router, hello: hello)
        })
      }
      // Identified before the upgrade, so a caller from outside the tailnet
      // is never upgraded.
      let listenForMachines: TailnetListener.Open = { host, port in
        try await Listener.start(.tcp(host: host, port: port), identify: { address in
          let name = await tailnet.caller(at: address)
          // A machine that connects is up: a link to it does not wait for its next attempt.
          if name != nil { await peers.heard(from: address) }
          return name
        }) { transport, name in
          guard let name else {
            transport.close()
            return
          }
          await pending.accept(transport, origin: .tailnet(name: name), router: router, hello: hello)
        }
      }
      if let listen = options.listen { listeners.append(try await listenForMachines(listen.host, listen.port)) }
      // Tailscale may not be connected yet, so this never fails the start.
      // Back on the tailnet later, it reaches for the other machines at once,
      // so each hears from it and links back.
      await tailnetListener?.start(open: listenForMachines, opened: { await peers.retryNow() })
    } catch {
      for listener in listeners { await listener.stop() }
      await tailnetListener?.stop()
      endpoint.stop()
      await sessions.closeAll()
      await github.stop()
      await library.close()
      throw error
    }
    let server = WovenServer(library: library, dataFolder: options.dataFolder, socketPath: options.socketPath,
                             hello: hello, port: listeners.compactMap(\.port).first, fixedHost: options.listen?.host,
                             sessions: sessions, peers: peers, secrets: secrets, github: github, bots: bots, listeners: listeners,
                             tailnetListener: tailnetListener,
                             endpoint: endpoint, scheduler: scheduler, titles: titles, keepAwake: keepAwake, usage: usage,
                             subagents: tools.subagents, loopback: loopback, browser: browser)
    pending.server.withLock { $0 = server }
    await peers.start()
    await bots.start()
    await scheduler.start()
    await tools.subagents.start()
    await keepAwake.start(board: sessions.board)
    await usage?.start()
    await analytics.start()
    server.watchLibrary()
    return server
  }

  private init(library: Library, dataFolder: URL, socketPath: String?, hello: Hello, port: Int?, fixedHost: String?,
               sessions: SessionManager, peers: PeerSync, secrets: Secrets,
               github: GitHub, bots: BotsHost, listeners: [Listener], tailnetListener: TailnetListener?,
               endpoint: MCPEndpoint, scheduler: Scheduler,
               titles: Titles, keepAwake: KeepAwake, usage: UsageScanner?, subagents: Subagents, loopback: Loopback,
               browser: BrowserStore) {
    self.loopback = loopback
    self.browser = browser
    self.keepAwake = keepAwake
    self.subagents = subagents
    self.usage = usage
    self.dataFolder = dataFolder
    self.socketPath = socketPath
    self.endpoint = endpoint
    self.scheduler = scheduler
    self.titles = titles
    self.library = library
    self.hello = hello
    self.port = port
    self.fixedHost = fixedHost
    self.tailnetListener = tailnetListener
    self.sessions = sessions
    self.peers = peers
    self.secrets = secrets
    self.github = github
    self.bots = bots
    self.listeners = listeners
  }

  /// Looks at the tailnet now, instead of at the next interval: for this
  /// machine's own address, then for other machines.
  public func discoverMachines() async {
    await tailnetListener?.lookNow()
    await peers.discover()
  }

  /// Retries every machine not linked now at once, as a wait for a server does.
  func retryMachinesNow() async {
    await peers.retryNow()
  }

  /// Returns once another machine has removed this one. The server has
  /// stopped serving by then; the caller should stop it and exit. The next
  /// start erases the library and begins as a new machine.
  public func waitUntilRemoved() async {
    await withCheckedContinuation { continuation in
      let done = removal.withLock { state in
        if state.removed { return true }
        state.waiters.append(continuation)
        return false
      }
      if done { continuation.resume() }
    }
  }

  /// Stops listening, closes every connection, stops every runtime process,
  /// and closes the library.
  public func stop() async {
    watcher.withLock { $0?.cancel() }
    await scheduler.stop()
    await subagents.stop()
    await keepAwake.stop()
    await usage?.stop()
    for listener in listeners { await listener.stop() }
    await tailnetListener?.stop()
    endpoint.stop()
    await loopback.stop()
    await bots.stop()
    await peers.stop()
    for transport in connections.withLock({ Array($0.values) }) { transport.close() }
    await sessions.closeAll()
    await github.stop()
    // While the library is still held, so no next server has made its sockets yet.
    if let socketPath { unlink(socketPath) }
    SocketFolder.remove(["server.sock", "tools.sock", "agent.sock", "runtime.sock"], for: dataFolder)
    await library.close()
  }

  /// Seals API keys and browser cookies for machines that lack a copy, and notices when this
  /// machine has been removed.
  private func watchLibrary() {
    let changes = library.changes()
    let task = Task { [weak self] in
      await self?.libraryChanged()
      for await _ in changes { await self?.libraryChanged() }
      guard let self, self.library.isRemoved else { return }
      for listener in self.listeners { await listener.stop() }
      await self.tailnetListener?.stop()
      for transport in self.connections.withLock({ Array($0.values) }) { transport.close() }
      // Nothing of the bots stays behind: the Mac's VM, or a Linux engine
      // where sudo asks for no password.
      await self.bots.machineRemoved()
      let waiters = self.removal.withLock { state in
        state.removed = true
        defer { state.waiters.removeAll() }
        return state.waiters
      }
      for waiter in waiters { waiter.resume() }
    }
    watcher.withLock { $0 = task }
  }

  /// What every server does after the library changes, wherever the change was made.
  private func libraryChanged() async {
    await secrets.sealForEveryMachine()
    await browser.libraryChanged()
  }

  fileprivate func serve(_ transport: any MessageTransport, origin: Caller.Origin, router: Router, hello: Hello) async {
    let id = UUID()
    connections.withLock { $0[id] = transport }
    await ServerConnection(transport: transport, router: router, origin: origin, hello: hello).run()
    _ = connections.withLock { $0.removeValue(forKey: id) }
  }
}

/// Lets listeners started before the server exists hand it connections.
private final class PendingServer: Sendable {
  let server = Mutex<WovenServer?>(nil)

  func accept(_ transport: any MessageTransport, origin: Caller.Origin, router: Router, hello: Hello) async {
    guard let server = server.withLock({ $0 }) else {
      transport.close()
      return
    }
    await server.serve(transport, origin: origin, router: router, hello: hello)
  }
}

// MARK: Handlers

private func makeRouter(library: Library, sessions: SessionManager, peers: PeerSync, appVersion: String,
                        libraryShape: String, fixedAddress: String?, tailnetListener: TailnetListener?) -> Router {
  var router = Router()
  let thisMachine = library.machineID

  @Sendable func machineStatuses() async throws -> [MachineStatus] {
    let statuses = await peers.statuses
    let known = try await library.machines()
    // A machine linked but never synced here (its library has another shape)
    // is listed as it described itself, so it still shows online. One that was
    // removed keeps its deleted row and stays out.
    var linkedOnly: [Machine] = []
    for (id, status) in statuses where status.online && !known.contains(where: { $0.id == id }) {
      if try await library.row("machines", id: id) == nil { linkedOnly.append(try await library.named(status.described)) }
    }
    linkedOnly.sort { $0.name < $1.name }
    // Where this machine listens for the others now: nowhere while it follows
    // Tailscale and Tailscale is not connected.
    let thisAddress = if let tailnetListener { await tailnetListener.address?.host } else { fixedAddress }
    return (known + linkedOnly).map { machine in
      if machine.id == thisMachine {
        return MachineStatus(machine: machine, isThisMachine: true, online: true, appVersion: appVersion, address: thisAddress)
      }
      let status = statuses[machine.id]
      return MachineStatus(machine: machine, isThisMachine: false, online: status?.online ?? false,
                           syncs: status?.syncs ?? true, appVersion: status?.appVersion, address: status?.machine.host, port: status?.machine.port)
    }
  }

  router.on(ListMachines.self) { _, _ in
    try await machineStatuses()
  }
  // A peer's status lives in memory, not in the library, and so does where
  // this machine listens, so the list is read again on any of these changes
  // and sent when it differs.
  router.subscription(SubscribeMachines.self) { _, _ in
    let (changes, statusChanges) = (library.changes(), await peers.statusChanges())
    let addressChanges = await tailnetListener?.changes()
    let (looks, look) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let watchers = [
      Task { for await _ in changes { look.yield() }; look.finish() },
      Task { for await _ in statusChanges { look.yield() }; look.finish() },
      Task { if let addressChanges { for await _ in addressChanges { look.yield() } } },
    ]
    let first: [MachineStatus]
    do { first = try await machineStatuses() } catch {
      for watcher in watchers { watcher.cancel() }
      throw error
    }
    let (events, continuation) = AsyncStream<[MachineStatus]>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let forward = Task {
      var last = first
      for await _ in looks {
        guard let now = try? await machineStatuses(), now != last else { continue }
        last = now
        continuation.yield(now)
      }
      continuation.finish()
    }
    continuation.onTermination = { _ in
      forward.cancel()
      for watcher in watchers { watcher.cancel() }
    }
    return (first, events.throwing)
  }
  router.on(RenameMachine.self) { request, _ in
    try await library.renameMachine(request.machineID ?? thisMachine, to: request.name)
  }

  router.on(ListSessions.self) { request, _ in
    try await library.sessions(machineID: request.machineID, includeArchived: request.includeArchived, ids: request.ids,
                               standing: true)
  }
  router.on(CreateSession.self) { request, _ in
    try await sessions.create(runtime: request.runtime, title: request.title, folderID: request.folderID, byPerson: true)
  }
  router.on(StartSession.self) { request, _ in
    let delivered = try deliveredText(request.text, context: request.context)
    // `/goal OBJECTIVE` sets the session's goal, as the app does in a chat already started.
    let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let goal = request.attachments.isEmpty && text.lowercased().hasPrefix("/goal ") ? String(text.dropFirst(6)) : nil
    let given = SessionChoices(model: request.model, thinking: request.thinking, permission: request.permission,
                               speed: request.speed)
    do {
      return try await sessions.start(runtime: request.runtime, title: request.title, folderID: request.folderID, given: given,
                                      tools: request.tools, byPerson: true, worktree: request.worktree) { host in
        if let goal {
          _ = try await Goals.set(host.sessionID, goal: goal, sessions: sessions, library: library)
        } else {
          try await host.send(request.text, attachments: request.attachments, delivered: delivered, fromMachine: request.fromMachine)
        }
      }.session
    } catch let failure as SessionNotStarted {
      if failure.kept != nil {
        throw ProtocolError(.failed, "The chat was kept, since a message reached it. \(failure.reason)")
      }
      throw ProtocolError(.failed, "The chat was not started. \(failure.reason)")
    }
  }
  router.on(UpdateSession.self) { request, _ in
    let folder: String?? = request.removeFromFolder == true ? .some(nil) : request.folderID.map { .some($0) }
    return try await library.updateSession(request.sessionID, title: request.title, archived: request.archived,
                                           pinned: request.pinned, pinOrder: request.pinOrder, read: request.read,
                                           settled: request.settled, inboxPinned: request.inboxPinned,
                                           inboxPinOrder: request.inboxPinOrder, folderID: folder)
  }
  router.on(DeleteSession.self) { request, _ in
    await sessions.close(request.sessionID)
    try await library.deleteSession(request.sessionID)
    return Done()
  }
  router.on(SessionItems.self) { request, _ in
    if let ids = request.ids { return try await library.items(sessionID: request.sessionID, ids: ids) }
    // Every page stops once its size is large, with or without a limit.
    return try await library.items(sessionID: request.sessionID, afterSequence: request.afterSequence,
                                   beforeSequence: request.beforeSequence, limit: request.limit ?? .max)
  }
  router.on(SessionTranscript.self) { request, _ in
    try await library.transcript(sessionID: request.sessionID, beforeSequence: request.beforeSequence ?? .max,
                                 messages: request.messages)
  }
  router.subscription(SubscribeSession.self) { request, _ in
    try await sessions.host(for: request.sessionID).subscribe()
  }
  router.subscription(SubscribeRunStates.self) { _, _ in
    let (current, changes) = sessions.board.subscribe()
    return (current, changes.throwing)
  }
  router.on(SendTurn.self) { request, _ in
    let delivered = try deliveredText(request.text, context: request.context)
    let host = try await sessions.host(for: request.sessionID)
    let chosen = SessionChoices(model: request.model, thinking: request.thinking, permission: request.permission)
    var switching: SessionManager.HarnessSwitch?
    if let runtime = request.runtime, runtime != (await host.runtimeKind) {
      switching = try await sessions.switching(request.sessionID, to: runtime, picked: chosen)
    } else if !chosen.isEmpty {
      // On the harness it runs on, the choices take as `ConfigureSession`'s do.
      let shown = try await host.configure(chosen)
      await host.chosenByPerson(chosen, as: shown)
    }
    try await host.send(request.text, attachments: request.attachments, delivered: delivered, fromMachine: request.fromMachine,
                        switching: switching)
    return Done()
  }
  router.on(SwitchChoices.self) { request, _ in
    try await sessions.switchChoices(request.sessionID, to: request.runtime,
                                     picked: SessionChoices(model: request.model, thinking: request.thinking,
                                                            permission: request.permission))
  }
  router.on(ConfigureSession.self) { request, _ in
    let host = try await sessions.host(for: request.sessionID)
    let chosen = SessionChoices(model: request.model, thinking: request.thinking, permission: request.permission,
                                speed: request.speed)
    let shown = try await host.configure(chosen)
    await host.chosenByPerson(chosen, as: shown)
    return shown
  }
  router.on(SubmitSecret.self) { request, caller in
    let local: Bool
    if case .local = caller.origin { local = true } else { local = false }
    try await sessions.host(for: request.sessionID).submitSecret(request, local: local)
    return Done()
  }
  router.on(AnswerPrompt.self) { request, _ in
    try await sessions.host(for: request.sessionID).answer(promptID: request.promptID, with: request.answer)
    return Done()
  }
  router.on(InterruptTurn.self) { request, _ in
    try await sessions.host(for: request.sessionID).interrupt()
    // The person's Stop stops the chat's working subagents too.
    let events = sessions.subagentEvents
    Task { await events.stopped(request.sessionID) }
    return Done()
  }
  router.on(StopSession.self) { request, _ in
    await sessions.close(request.sessionID)
    return Done()
  }
  router.on(ContinueSession.self) { request, _ in
    try await sessions.host(for: request.sessionID).continueSession()
    return Done()
  }
  router.on(MoveSession.self) { request, _ in
    try await sessions.move(request.sessionID, to: request.machineID, folderID: request.folderID, clone: request.clone,
                            keepGoing: request.keepGoing)
  }
  router.on(TakeOverSession.self) { request, _ in
    try await sessions.takeOver(request.sessionID, folderID: request.folderID)
  }
  router.on(CheckTakeSession.self) { request, caller in
    guard caller.hello.role == .server else {
      throw ProtocolError(.badRequest, "Only the server that owns a chat asks whether another machine can take it.")
    }
    try await sessions.checkTake(request)
    return Done()
  }
  router.on(TakeSession.self) { request, caller in
    guard caller.hello.role == .server else {
      throw ProtocolError(.badRequest, "Only the server that owns a chat hands it to another machine.")
    }
    // The chat's code comes from the content store of the machine it leaves.
    var bundle: URL?
    if let digest = request.code?.bundle {
      if try await library.contentFile(digest) == nil { _ = await peers.fetchContent(digest) }
      guard let file = try await library.contentFile(digest) else {
        throw ProtocolError(.failed, "The chat's code did not arrive here. Try again.")
      }
      bundle = file
    }
    return try await sessions.take(request, bundle: bundle, from: caller.hello.machine.id)
  }

  router.on(ListSettings.self) { _, _ in
    try await library.settings()
  }
  router.on(SetSetting.self) { request, _ in
    // Only `ChooseBotsHost` and a transfer write where the bots live.
    guard request.key != botsHostSetting else {
      throw ProtocolError(.badRequest, "The bots' host is chosen once, then changed by moving the bots.")
    }
    // What runtimes were last used with and offer is written by the servers they ran on.
    guard !request.key.hasPrefix(RuntimeChoices.lastUsedPrefix), !request.key.hasPrefix(RuntimeOptions.settingPrefix) else {
      throw ProtocolError(.badRequest, "Servers keep \(request.key) from what their runtimes do.")
    }
    // The gateway's servers are saved with their secrets, through its own requests.
    guard request.key != GatewayStore.settingKey else {
      throw ProtocolError(.badRequest, "MCP gateway servers are changed in Settings → MCP → MCP Gateway.")
    }
    return try await library.setSetting(request.key, to: request.value)
  }

  router.subscription(SubscribeLibrary.self) { _, _ in
    let changes = library.changes()
    let (events, continuation) = AsyncStream<LibraryEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let first = library.changed
    let forward = Task {
      var last = first
      for await changed in changes {
        let tables = (try? await library.tablesChanged(after: last)) ?? Schema.synced.map(\.name)
        let named = tables.contains("sessions") || tables.contains("session_items") || tables.contains("pull_requests")
          ? try? await library.sessionsChanged(after: last, limit: LibraryEvent.fewSessions) : []
        last = changed
        deliver(LibraryEvent(changed: changed, tables: tables, sessions: named), to: continuation)
      }
      continuation.finish()
    }
    continuation.onTermination = { _ in forward.cancel() }
    return (LibraryEvent(changed: first, tables: Schema.synced.map(\.name)), events.throwing)
  }
  router.on(SyncPull.self) { request, caller in
    // Libraries of different shapes do not sync, whatever the releases.
    guard caller.hello.libraryShape == libraryShape else {
      throw ProtocolError(.librariesDiffer, "This machine runs \(appVersion), with a library of another shape.",
                          machineID: thisMachine)
    }
    return try await library.pull(after: request.after, limit: min(max(request.limit, 1), 2000))
  }
  router.on(PutContent.self) { request, _ in
    ContentRef(digest: try await library.storeContent(request.data), size: Int64(request.data.count))
  }
  router.on(FetchContent.self) { request, caller in
    if let chunk = try await library.content(request.digest, offset: request.offset, length: min(request.length, 16 << 20)) {
      return chunk
    }
    // The local UI may ask for content another machine holds.
    if case .local = caller.origin, await peers.fetchContent(request.digest),
       let chunk = try await library.content(request.digest, offset: request.offset, length: min(request.length, 16 << 20)) {
      return chunk
    }
    throw ProtocolError(.notFound, "No content \(request.digest).")
  }
  return router
}

/// What the runtime is given for a message the person sent with `context`,
/// what they had open beside the chat, such as artifacts and tabs; the text
/// alone is saved. Nil without one.
private func deliveredText(_ text: String, context: String?) throws -> String? {
  guard let context, !context.isEmpty else { return nil }
  guard context.utf16.count <= SendTurn.maximumContextLength else {
    throw ProtocolError(.badRequest, "The message context is longer than \(SendTurn.maximumContextLength) characters.")
  }
  return "\(context)\n\n\(text)"
}

/// Hands a library event to a subscriber that holds only the newest one. An
/// event that replaces one not yet taken carries that one's tables too, so
/// no change is lost to the subscriber.
func deliver(_ event: LibraryEvent, to continuation: AsyncStream<LibraryEvent>.Continuation) {
  guard case .dropped(let replaced) = continuation.yield(event), replaced != event else { return }
  var merged = event
  merged.tables = Array(Set(replaced.tables).union(event.tables)).sorted()
  // Both events' sessions, unless either named none in particular or together they are many.
  merged.sessions = replaced.sessions.flatMap { earlier in
    event.sessions.map { Array(Set(earlier).union($0)).sorted() }
  }.flatMap { $0.count > LibraryEvent.fewSessions ? nil : $0 }
  continuation.yield(merged)
}
