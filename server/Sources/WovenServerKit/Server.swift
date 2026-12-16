import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol
@_exported import WovenServerCore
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
    /// How this machine runs the channels when it is their host; tests give a stand-in.
    var channelsHosting: ChannelsHosting = .standard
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
    /// Codex and Grok Build sign-ins Pi Durable and channels use; nil for none.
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

  let control: LocalServerControl
  private let core: ServerCore
  var library: Library { core.library }
  public var hello: Hello { core.hello }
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
  var sessions: SessionManager { core.sessions }
  private let peers: PeerSync
  private let secrets: Secrets
  private let github: GitHub
  let channels: ChannelsHost
  private let listeners: [Listener]
  private let tailnetListener: TailnetListener?
  /// Copies where the tailnet listener listens into the core, for this machine's status.
  private let following: Task<Void, Never>?
  private let fixedHost: String?
  private let endpoint: MCPEndpoint
  private let scheduler: Scheduler
  private let keepAwake: KeepAwake
  private let subagents: Subagents
  private let loopback: Loopback
  private let browser: BrowserStore
  private let background: BackgroundBrowsers
  private let usage: UsageScanner?
  private let connections = Mutex<[UUID: any MessageTransport]>([:])
  private let removal = Mutex<(removed: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))
  private let watcher = Mutex<Task<Void, Never>?>(nil)
  let dataFolder: URL
  let socketPath: String?

  public static func start(_ options: Options) async throws -> WovenServer {
    // Before anything opens the library or the channels' folders: what earlier
    // releases saved under the channels' earlier name. The library converts its
    // own part as it opens. Until the folder's part is done, the channels stay off.
    let dataFolder = options.dataFolder
    let convertChannels: @Sendable () throws -> Void = {
      for note in try ChannelsConversion.convertDataFolder(dataFolder, stopRuntime: { stopRuntimes(configuredBy: $0) }) {
        FileHandle.standardError.write(Data("woven-server: \(note)\n".utf8))
      }
    }
    var unconverted: String?
    do {
      try convertChannels()
    } catch {
      unconverted = ChannelsHost.unconvertedMessage(error)
      FileHandle.standardError.write(Data("woven-server: \(unconverted ?? "")\n".utf8))
    }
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
    if MachinePlatform.current == .mac { _ = try await secrets.browserWindowKey() }
    // Before any runtime starts, so every one inherits the git environment.
    let github = try await GitHub.start(library: library, secrets: secrets, dataFolder: options.dataFolder)
    let hello = Hello(role: .server, machine: machine, appVersion: options.appVersion, libraryShape: options.libraryShape)
    let toolKeys = ToolKeys(socketPath: try SocketFolder.path("tools.sock", for: options.dataFolder))
    let gateway = GatewayService(library: library, secrets: secrets)
    let scratch = options.dataFolder.appendingPathComponent("scratch", isDirectory: true)
    let sessions = SessionManager(library: library, runtimes: options.runtimes, scratch: scratch,
                                  worktrees: options.dataFolder.appendingPathComponent("worktrees", isDirectory: true),
                                  foldersRoot: options.foldersRoot,
                                  toolAccess: { toolKeys.access($0, servers: await gateway.store.launchNames()) },
                                  code: GitCodeMover())
    let privateFiles = options.dataFolder.appendingPathComponent("private-inputs")
    SecretFiles.resume(in: privateFiles)
    await sessions.start()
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
    // This machine's own routes, beside the core's.
    var routes = Router()
    routes.on(SubmitSecret.self) { request, caller in
      let local: Bool
      if case .local = caller.origin { local = true } else { local = false }
      try await sessions.host(for: request.sessionID).submitSecret(request, local: local)
      return Done()
    }
    registerRuntimes(&routes, sessions: sessions, secrets: secrets)
    registerDirectories(&routes, library: library)
    registerStorage(&routes, dataFolder: options.dataFolder)
    registerLocalModelServers(&routes, sessions: sessions, secrets: secrets)
    registerScheduledRuns(&routes, library: library)
    let databases = Databases(library: library, peers: peers,
                              folder: options.dataFolder.appendingPathComponent("databases", isDirectory: true))
    registerDatabases(&routes, databases: databases)
    registerGitHub(&routes, github: github)
    registerUsage(&routes, library: library, secrets: secrets, sessions: sessions, dataFolder: options.dataFolder)
    let channels = ChannelsHost(library: library, secrets: secrets, peers: peers, dataFolder: options.dataFolder,
                                foldersRoot: options.foldersRoot, instance: options.instance, hosting: options.channelsHosting,
                                unconverted: unconverted, convertEarlier: convertChannels)
    registerChannels(&routes, channels: channels, library: library, sessions: sessions)
    registerChannelsMove(&routes, channels: channels)
    let browser = BrowserStore(library: library, secrets: secrets)
    let background = BackgroundBrowsers(store: browser)
    registerBrowser(&routes, browser: browser, background: background, peers: peers)
    let ui = UIToolBroker()
    let tools = WovenTools(library: library, sessions: sessions, catalog: wovenToolCatalog(),
                           host: MachineToolsHost(peers: peers, databaseList: databases, channels: channels, ui: ui, background: background,
                                                  gateway: gateway.store, privateFiles: privateFiles,
                                                  pullRequests: pullRequests), peers: peers)
    registerTools(&routes, tools: tools, ui: ui)
    registerSubagents(&routes, subagents: tools.subagents)
    registerOutsideAgents(&routes, keys: toolKeys, library: library)
    registerMCPGateway(&routes, gateway: gateway)
    let loopback = Loopback(peers: peers)
    registerLoopback(&routes, loopback: loopback, library: library)
    await channels.offerTools(tools)
    await channels.offerGateway(gateway)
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
    let control = LocalServerControl(instance: options.instance, removed: { library.isRemoved })
    registerServerControl(&routes, control: control, library: library, sessions: sessions, peers: peers, tailnet: options.tailnet,
                          dataFolder: options.dataFolder, install: install)
    let keepAwake = KeepAwake(library: library)
    let stores: [(kind: PiStoreKind, url: URL)] = [
      (.piDurable, options.dataFolder.appendingPathComponent("pi-durable/pi-durable.sqlite")),
      (.channels, options.dataFolder.appendingPathComponent("channels/channels.sqlite")),
    ]
    let usage = options.harnessHome.map {
      UsageScanner(library: library, home: $0, environment: ProcessInfo.processInfo.environment, stores: stores)
    }
    if let usage {
      sessions.historyTurns.set { Task { await usage.nudge() } }
      channels.usage.set(ChannelsUsageHook.Actions(read: { await usage.readStores(.channels) },
                                           channelPlace: { await usage.channelPlace(prefix: $0) },
                                           installChannel: { try await usage.installChannelPlace(prefix: $0, $1) }))
    }
    let analytics = Analytics(library: library,
                              delivery: options.analyticsDelivery ?? (options.sendsAnalytics ? PostHogDelivery() : nil),
                              appVersion: options.appVersion, settled: { await peers.firstRoundDone })
    registerAnalytics(&routes, analytics: analytics)
    routes.handled = { method, params, caller in analytics.handled(method, params, caller) }
    let core = ServerCore(library: library, hello: hello, sessions: sessions, peers: peers, scratch: scratch,
                          foldersRoot: options.foldersRoot, titleRuntime: options.titleRuntime, routes: routes)
    await channels.offerTitles(core.titles)
    let pending = PendingServer()
    let tailnet = options.tailnet

    var listeners: [Listener] = []
    var following: Task<Void, Never>?
    do {
      if let path = options.socketPath {
        listeners.append(try await Listener.start(.unix(path: path)) { transport, _ in
          await pending.accept(transport, origin: .local)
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
          await pending.accept(transport, origin: .tailnet(name: name))
        }
      }
      if let listen = options.listen {
        let listener = try await listenForMachines(listen.host, listen.port)
        listeners.append(listener)
        core.listening.set((listen.host, listener.port ?? listen.port))
      }
      // Tailscale may not be connected yet, so this never fails the start.
      // Back on the tailnet later, it reaches for the other machines at once,
      // so each hears from it and links back.
      if let tailnetListener {
        let moves = await tailnetListener.changes()
        following = Task { [listening = core.listening] in
          for await _ in moves { listening.set(await tailnetListener.address) }
        }
        await tailnetListener.start(open: listenForMachines, opened: { await peers.retryNow() })
        core.listening.set(await tailnetListener.address)
      }
    } catch {
      for listener in listeners { await listener.stop() }
      following?.cancel()
      await tailnetListener?.stop()
      endpoint.stop()
      await sessions.closeAll()
      await github.stop()
      await library.close()
      throw error
    }
    let server = WovenServer(core: core, control: control, dataFolder: options.dataFolder, socketPath: options.socketPath,
                             port: listeners.compactMap(\.port).first, fixedHost: options.listen?.host,
                             peers: peers, secrets: secrets, github: github, channels: channels, listeners: listeners,
                             tailnetListener: tailnetListener, following: following,
                             endpoint: endpoint, scheduler: scheduler, keepAwake: keepAwake, usage: usage,
                             subagents: tools.subagents, loopback: loopback, browser: browser, background: background)
    pending.server.withLock { $0 = server }
    await peers.start()
    await channels.start()
    await scheduler.start()
    await tools.subagents.start()
    await keepAwake.start(board: sessions.board)
    await usage?.start()
    await analytics.start()
    server.watchLibrary()
    return server
  }

  private init(core: ServerCore, control: LocalServerControl, dataFolder: URL, socketPath: String?, port: Int?, fixedHost: String?,
               peers: PeerSync, secrets: Secrets, github: GitHub, channels: ChannelsHost, listeners: [Listener],
               tailnetListener: TailnetListener?, following: Task<Void, Never>?,
               endpoint: MCPEndpoint, scheduler: Scheduler, keepAwake: KeepAwake, usage: UsageScanner?,
               subagents: Subagents, loopback: Loopback, browser: BrowserStore, background: BackgroundBrowsers) {
    self.background = background
    self.loopback = loopback
    self.browser = browser
    self.core = core
    self.control = control
    self.keepAwake = keepAwake
    self.subagents = subagents
    self.usage = usage
    self.dataFolder = dataFolder
    self.socketPath = socketPath
    self.endpoint = endpoint
    self.scheduler = scheduler
    self.port = port
    self.fixedHost = fixedHost
    self.tailnetListener = tailnetListener
    self.following = following
    self.peers = peers
    self.secrets = secrets
    self.github = github
    self.channels = channels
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
    await control.close()
    watcher.withLock { $0?.cancel() }
    await scheduler.stop()
    await subagents.stop()
    await keepAwake.stop()
    await usage?.stop()
    for listener in listeners { await listener.stop() }
    following?.cancel()
    await tailnetListener?.stop()
    endpoint.stop()
    await background.stop()
    await loopback.stop()
    await channels.stop()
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
      // The channels stop once any move has ended.
      await self.background.stop()
      await self.channels.machineRemoved()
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

  fileprivate func serve(_ transport: any MessageTransport, origin: Caller.Origin) async {
    let id = UUID()
    connections.withLock { $0[id] = transport }
    await core.serve(transport, origin: origin)
    _ = connections.withLock { $0.removeValue(forKey: id) }
  }
}

/// Lets listeners started before the server exists hand it connections.
private final class PendingServer: Sendable {
  let server = Mutex<WovenServer?>(nil)

  func accept(_ transport: any MessageTransport, origin: Caller.Origin) async {
    guard let server = server.withLock({ $0 }) else {
      transport.close()
      return
    }
    await server.serve(transport, origin: origin)
  }
}
