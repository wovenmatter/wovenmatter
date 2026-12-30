import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// This machine's channels, one per server. Each channel runs on the machine
/// its library row names; this server runs a runtime for the channels here
/// once it has had any (`D/channels/channels.sqlite`), and starts one for a new
/// channel or one moving here. Each channel works in a folder of its own in
/// the folders root, where new projects' folders are made:
///
/// - It writes `D/channels-runtime/config.json`, starts the runtime and keeps it
///   running (restarting with backoff up to 30 s), and is the runtime's only
///   client over its Unix socket: requests pass through, pushes fan out to
///   subscribers, and the runtime's `host` requests are answered here.
/// - A call about a channel on another machine goes to that machine's server.
///   Subscriptions are answered for this machine's runtime only: the app
///   follows each machine's server itself.
///
/// A move (`ChannelsMove.swift`) holds one channel apart from the library row
/// while it runs: stopped here while it leaves, running on the target before
/// the switch.
actor ChannelsHost {
  typealias Events = AsyncThrowingStream<ChannelsEvent, any Error>

  /// How many events wait for a slow subscriber before it is ended.
  static let subscriberBuffer = 4096
  /// How long a call that needs the runtime waits for it to start.
  static let startLimit = Duration.seconds(120)

  private enum Pending {
    case call(CheckedContinuation<JSONValue, any Error>)
    /// A `conversation.open` for the subscriber `id`.
    case open(UUID, request: JSONValue, CheckedContinuation<JSONValue, any Error>)
    /// A close whose reply nobody waits for.
    case ignored
  }

  /// One conversation open in the runtime, shared by every
  /// subscriber to it: the runtime keeps one subscription per conversation
  /// for its one client, under the latest open's id.
  private struct Opened {
    var subscribers: Set<UUID>
    var subscriptionID: String
    var close: [String: JSONValue]
  }

  let library: Library
  let peers: PeerSync
  private let secrets: Secrets
  /// Keeps the channels' usage counted across a purge and a move.
  nonisolated let usage = ChannelsUsageHook()
  private let interface: ChannelsHostInterface
  let tenure: ChannelsTenure
  /// The channels a move brings here, before the switch.
  let receiving = ChannelsReceiving()
  /// What the runtime said last of the channels it runs (`readRunning`).
  private var running: Set<String> = []
  private var readRunningAt: ContinuousClock.Instant?
  /// The read begun last, the latest one answered, and how many have no answer yet.
  private var lastRead = 0, answeredRead = 0, openReads = 0
  private static let mostReads = 10
  /// Whether the last is still waited for, and whether another is wanted after it.
  private var readingRunning = false, readAgain = false
  /// The channels asked to stop, with the first read that can say they run (`stopping`).
  private var stopped: [String: Int] = [:]
  private(set) var runningChanged: (@Sendable () async -> Void)?
  let hosting: ChannelsHosting
  let dataFolder: URL
  /// Where each channel's own folder is made.
  let foldersRoot: URL
  /// A development instance's name.
  let instance: String?
  var thisMachine: String { library.machineID }

  /// The setting `channels.wovenTools` as last read: when it changes, the runtime asks for each channel's tools again.
  private var wovenTools: ChannelsWovenTools?
  /// The MCP gateway's setting as last read.
  private var gatewaySetting: JSONValue?
  /// The shared settings (`channels.settings`) as the runtime last had them.
  private var sharedSettings: JSONValue?
  private(set) var status: ChannelsStatus
  private var watcher: Task<Void, Never>?
  private var localServersWatcher: Task<Void, Never>?
  var supervisor: Task<Void, Never>?
  /// This machine is being removed from Woven: no channels start again.
  var machineGone = false
  // A move this server sends or receives (`ChannelsMove.swift`).
  var outgoing: Task<Void, any Error>?
  /// A channel leaving, while it does.
  var moving: ChannelsTransferProgress? {
    didSet { setStatus(localStatus(status.state, message: status.message)) }
  }
  /// When the machine a channel leaves last asked the target anything but to give back.
  var lastAsked = ContinuousClock.now
  var incoming: IncomingMove?
  var watchdog: Task<Void, Never>?
  /// The target giving a move back, or a restart ending one.
  var ending: Task<Void, Never>?
  var endings = 0

  // The connection to this machine's runtime.
  private var connection: (transport: any MessageTransport, generation: Int)?
  private var generation = 0
  private var nextID = 0
  private var pending: [String: Pending] = [:]
  private var restartRequested = false

  // Subscribers on this server.
  private var everyone: [UUID: Events.Continuation] = [:]
  private var waitingOpens: [UUID: Events.Continuation] = [:]
  private var openSubscribers: [UUID: (key: String, continuation: Events.Continuation)] = [:]
  private var opened: [String: Opened] = [:]

  /// Why what earlier releases saved for the channels is not converted yet
  /// (`ChannelsConversion.convertDataFolder`). Until it is, nothing starts the
  /// runtime, makes a store, takes or ends a move, or removes the earlier
  /// engine: each would act on a folder still to be converted as if it had no
  /// channels.
  private(set) var unconverted: String?
  /// Converts it again.
  private let convertEarlier: @Sendable () throws -> Void
  private var converting: Task<Void, Never>?

  init(library: Library, secrets: Secrets, peers: PeerSync, dataFolder: URL, foldersRoot: URL, instance: String? = nil,
       hosting: ChannelsHosting = .standard, unconverted: String? = nil, convertEarlier: @escaping @Sendable () throws -> Void = {}) {
    self.unconverted = unconverted
    self.convertEarlier = convertEarlier
    self.library = library
    self.peers = peers
    self.secrets = secrets
    let tenure = ChannelsTenure(folder: dataFolder.appendingPathComponent("channels-runtime", isDirectory: true),
                            machineID: library.machineID)
    self.tenure = tenure
    self.interface = ChannelsHostInterface(library: library, secrets: secrets, tenure: tenure, receiving: receiving, peers: peers)
    self.hosting = hosting
    self.dataFolder = dataFolder
    self.foldersRoot = foldersRoot
    self.instance = instance.flatMap { $0.isEmpty ? nil : $0 }
    self.status = ChannelsStatus(machineID: library.machineID, state: .off)
  }

  var runtimeFolder: URL { dataFolder.appendingPathComponent("channels-runtime", isDirectory: true) }
  var channelsFolder: URL { dataFolder.appendingPathComponent("channels", isDirectory: true) }
  /// Where each channel's folder is made: `Channels` in the folders root, apart from projects' folders.
  var channelFolders: URL { foldersRoot.appendingPathComponent("Channels", isDirectory: true) }
  var configURL: URL { runtimeFolder.appendingPathComponent("config.json") }
  private var logURL: URL { runtimeFolder.appendingPathComponent("runtime.log") }
  /// Channels live here: the runtime's store is here.
  private var hasStore: Bool { FileManager.default.fileExists(atPath: channelsFolder.appendingPathComponent("channels.sqlite").path) }

  /// The runtime runs (or is starting).
  var isRunning: Bool { supervisor != nil }
  /// The runtime is connected.
  var isReady: Bool { connection != nil }

  /// Thread titles, made with the same setup as every chat's.
  func offerTitles(_ titles: Titles) {
    interface.titles.attach { await titles.title(for: $0) }
  }

  /// The Woven MCP, offered to the channels here.
  func offerTools(_ tools: WovenTools) {
    interface.tools.attach(tools)
  }
  var toolsForTests: WovenTools? { interface.tools.current }

  /// The MCP gateway's servers, offered to every channel here. A server
  /// whose tools change has the channels ask again.
  func offerGateway(_ gateway: GatewayService) {
    interface.gateway.attach(GatewayChannels(gateway: gateway) { [weak self] in
      Task { await self?.refreshTools() }
    })
  }

  /// Has the runtime ask for each channel's tools again.
  private func refreshTools() {
    guard connection != nil else { return }
    _ = try? send(.object(["type": .string("tools.refresh")]), .ignored)
  }

  /// Has the runtime read this machine's local model servers again. A runtime
  /// that connects later reads them then.
  private func localServersChanged() {
    guard connection != nil else { return }
    _ = try? send(.object(["type": .string("localServers.changed")]), .ignored)
  }

  // MARK: Lifetime

  func start() {
    guard watcher == nil else { return }
    interface.route.attach { [weak self] request in
      guard let self else { throw ProtocolError(.failed, "The server is stopping.") }
      return try await self.call(request, relayed: false)
    }
    if let unconverted {
      setStatus(localStatus(.failed, message: unconverted))
      converting = Task { await self.convertAgain() }
    } else {
      begin()
    }
    let library = library
    Task { try? await library.removeForumChats() }
    let changes = library.changes()
    watcher = Task { [weak self] in
      await self?.settingsChanged()
      for await _ in changes { await self?.settingsChanged() }
    }
    // Added, changed, checked again or removed in Settings, as Pi Durable hears of it.
    let servers = secrets.localModelServersChanged.stream()
    localServersWatcher = Task { [weak self] in
      for await _ in servers { await self?.localServersChanged() }
    }
  }

  /// Picks up a move the last run left, then starts the runtime when this
  /// machine has channels.
  private func begin() {
    recoverMove()
    if hasStore { startRuntime() } else { removeEarlierEngine() }
  }

  /// Converts what earlier releases saved again, with the runtime's backoff,
  /// until it is done; then the channels start.
  private func convertAgain() async {
    var failures = 0
    while unconverted != nil, !Task.isCancelled, !machineGone {
      failures += 1
      try? await Task.sleep(for: .seconds(min(1 << min(failures - 1, 5), 30)))
      guard !Task.isCancelled, !machineGone else { return }
      let convert = convertEarlier
      let result = await Task.detached { Result { try convert() } }.value
      await hosting.converted()
      // Stopped, or this machine removed, while it converted: nothing starts.
      guard !Task.isCancelled, !machineGone else { return }
      switch result {
      case .success:
        unconverted = nil
        setStatus(localStatus(.off))
        begin()
      case .failure(let error):
        unconverted = Self.unconvertedMessage(error)
        setStatus(localStatus(.failed, message: unconverted))
      }
    }
  }

  /// What the person is told while the channels' earlier data is not converted.
  static func unconvertedMessage(_ error: any Error) -> String {
    "The channels' data from an earlier release could not be converted yet, so the channels are off: "
      + ProtocolError(error).message + " Woven Matter tries again shortly."
  }

  func stop() async {
    // A retry part way through a conversion finishes it, then starts nothing.
    let retry = converting
    converting = nil
    retry?.cancel()
    await retry?.value
    watcher?.cancel()
    watcher = nil
    localServersWatcher?.cancel()
    localServersWatcher = nil
    watchdog?.cancel()
    watchdog = nil
    await stopRuntime()
    for continuation in everyone.values { continuation.finish() }
    everyone.removeAll()
  }

  private func settingsChanged() async {
    // One that cannot be read now is compared at the next change.
    let newTools = try? await library.channelsWovenTools()
    let newGateway = ((try? await library.setting(GatewayStore.settingKey)) ?? nil)?.value
    guard !Task.isCancelled else { return }
    // The gateway's servers or sign-ins changed, the first set up included:
    // the channels ask for their tools again.
    if newGateway != gatewaySetting {
      gatewaySetting = newGateway
      refreshTools()
    }
    if let newTools, newTools != wovenTools {
      let changed = wovenTools != nil
      wovenTools = newTools
      // A runtime that connects later asks then.
      if changed { refreshTools() }
    }
    await pushSettings()
  }

  /// The shared settings changed (on another machine, or here): the runtime applies them at once.
  private func pushSettings() async {
    guard connection != nil, let stored = try? await library.setting(channelsSettingsSetting), stored.value != sharedSettings
    else { return }
    sharedSettings = stored.value
    _ = try? send(.object(["type": .string("settings.changed"), "settings": stored.value]), .ignored)
  }

  private func startRuntime() {
    guard supervisor == nil, !machineGone, unconverted == nil else { return }
    setStatus(localStatus(.starting))
    supervisor = Task { await self.supervise() }
  }

  private func stopRuntime() async {
    if let supervisor {
      supervisor.cancel()
      await supervisor.value
      self.supervisor = nil
    }
    // Command servers started for the channels stop with them.
    await interface.gateway.current?.closeAll()
    setStatus(localStatus(.off))
  }

  /// Starts the runtime if it is not running, and waits until it is connected.
  func ensureRunning() async throws {
    guard !machineGone else { throw ProtocolError(.busy, "This machine is being removed.") }
    if let unconverted { throw ProtocolError(.failed, unconverted) }
    startRuntime()
    let deadline = ContinuousClock.now + Self.startLimit
    while connection == nil {
      guard supervisor != nil else { throw ProtocolError(.failed, notReadyMessage) }
      guard ContinuousClock.now < deadline else { throw ProtocolError(.failed, notReadyMessage) }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  /// This machine was removed from Woven: nothing new starts, and once any
  /// move has ended (or after two minutes) the channels stop.
  func machineRemoved() async {
    machineGone = true
    let deadline = ContinuousClock.now + .seconds(120)
    // A move recovered after a restart holds a channel without a task of its own.
    var busy: Bool { outgoing != nil || incoming != nil || ending != nil || !heldChannels.isEmpty }
    while busy, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(200))
    }
    await stop()
  }

  // MARK: Supervision

  private func supervise() async {
    var failures = 0
    while !Task.isCancelled {
      let began = ContinuousClock.now
      let message: String
      do {
        setStatus(localStatus(.starting))
        try Task.checkCancellation()
        let config = try await writeConfig()
        unlink(config.socket)
        let process = try hosting.launch(configURL, logURL)
        message = await run(process, socket: config.socket, carrying: config.earlierEngine != nil)
      } catch is CancellationError {
        break
      } catch {
        message = ProtocolError(error).message
      }
      if Task.isCancelled { break }
      if restartRequested {
        restartRequested = false
        failures = 0
        continue
      }
      if ContinuousClock.now - began > .seconds(60) { failures = 0 }
      failures += 1
      setStatus(localStatus(.failed, message: message))
      try? await Task.sleep(for: .seconds(min(1 << min(failures - 1, 5), 30)))
    }
  }

  private func writeConfig() async throws -> ChannelsRuntimeConfig {
    let manager = FileManager.default
    try manager.createDirectory(at: runtimeFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeFolder.path)
    let pi = dataFolder.appendingPathComponent("pi-durable", isDirectory: true)
    try manager.createDirectory(at: channelsFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try manager.createDirectory(at: pi, withIntermediateDirectories: true)
    let socketPath = try SocketFolder.path("runtime.sock", for: dataFolder)
    let settings = try await library.setting(channelsSettingsSetting)?.value
    sharedSettings = settings
    let config = ChannelsRuntimeConfig(
      dataDir: channelsFolder.path, folders: channelFolders.path, socket: socketPath,
      piDurable: .init(bundle: Resources.defaultAgent.path, directory: pi.path),
      settings: settings, suspended: heldChannels, earlierEngine: earlierEngine)
    try config.write(to: configURL)
    return config
  }

  /// The Docker socket of the engine earlier releases ran channels' tools in, while it is there:
  /// the runtime carries each channel's files from it, then empties it. On Linux the engine
  /// itself is the system's (`woven-bots-engine`); on a Mac it ran in a VM of this app's.
  private var earlierEngine: String? {
    #if os(macOS)
    let path = SocketFolder.directory(for: dataFolder).appendingPathComponent("docker.sock").path
    #else
    let path = "/run/woven-bots-engine" + (instance.map { "-" + $0 } ?? "") + "/docker.sock"
    #endif
    let emptied = earlierEngineEmptied.path
    return FileManager.default.fileExists(atPath: path) && !FileManager.default.fileExists(atPath: emptied) ? path : nil
  }

  /// Written by the runtime once it has carried every channel's files out of the earlier
  /// engine and emptied it.
  private var earlierEngineEmptied: URL { channelsFolder.appendingPathComponent("earlier-engine-emptied") }

  /// Earlier releases ran channels' tools in an engine of their own: on a Mac a Linux VM, the
  /// launchd job `<bundle>.vm` with its disks in `vm/`; on Linux the root service
  /// `woven-bots-engine`. Once the runtime has emptied it, or with no channels here, it goes.
  /// Until then it stays: nothing else reads its files.
  func removeEarlierEngine() {
    guard unconverted == nil else { return }
    let emptied = earlierEngineEmptied.path
    guard !hasStore || FileManager.default.fileExists(atPath: emptied) else { return }
    let manager = FileManager.default
    #if os(macOS)
    guard let bundle = Bundle.main.bundleIdentifier else { return }
    let job = dataFolder.appendingPathComponent(bundle + ".vm.plist")
    let disks = dataFolder.appendingPathComponent("vm", isDirectory: true)
    guard manager.fileExists(atPath: job.path) || manager.fileExists(atPath: disks.path) else { return }
    let launchctl = Process()
    launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    launchctl.arguments = ["bootout", "gui/\(getuid())/\(bundle).vm"]
    launchctl.standardOutput = FileHandle.nullDevice
    launchctl.standardError = FileHandle.nullDevice
    if (try? launchctl.run()) != nil { launchctl.waitUntilExit() }
    for name in ["docker.sock", "control.sock"] {
      unlink(SocketFolder.directory(for: dataFolder).appendingPathComponent(name).path)
    }
    try? manager.removeItem(at: job)
    try? manager.removeItem(at: disks)
    #else
    guard manager.fileExists(atPath: "/usr/local/lib/woven-bots-engine" + (instance.map { "-" + $0 } ?? "") + "/bots-engine")
    else { return }
    let script = LinuxInstall.engineRemoval(instance: instance)
    Task.detached {
      let shell = Process()
      shell.executableURL = URL(fileURLWithPath: "/bin/sh")
      shell.arguments = ["-c", script]
      shell.standardOutput = FileHandle.nullDevice
      shell.standardError = FileHandle.nullDevice
      if (try? shell.run()) != nil { shell.waitUntilExit() }
    }
    #endif
  }

  /// Connects to a started runtime and serves it until it or the connection
  /// ends. Returns what to say about the end; the process is stopped by then.
  /// `carrying`: it copies an earlier engine's files first, which can take long.
  private func run(_ process: any ChannelsRuntimeProcess, socket: String, carrying: Bool) async -> String {
    let transport: (any MessageTransport)? = await withTaskGroup(of: (any MessageTransport)?.self) { group in
      group.addTask {
        await process.exited()
        return nil
      }
      group.addTask {
        // It listens once it has opened its database; that can take a while.
        for _ in 0..<(carrying ? 36_000 : 1200) where !Task.isCancelled {
          if let transport = try? await connectWebSocket(.unix(path: socket)) { return transport }
          try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      for await late in group { late?.close() }
      return first
    }
    guard let transport else {
      await process.stop()
      return "The channels runtime did not start. Its log is \(logURL.path)."
    }
    generation += 1
    let current = generation
    connection = (transport, current)
    setStatus(localStatus(.ready))
    // The runtime has carried what it could from an earlier engine first.
    removeEarlierEngine()
    // A change made while it started.
    Task { await self.pushSettings() }
    readRunning()
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await process.exited() }
      group.addTask {
        do {
          for try await text in transport.incoming { await self.received(text, generation: current) }
        } catch {}
      }
      _ = await group.next()
      group.cancelAll()
    }
    transport.close()
    endConnection(current)
    await process.stop()
    return "The channels runtime stopped. Restarting…"
  }

  /// The connection ended: every waiting request fails and every opened
  /// conversation ends (subscribers open it again).
  private func endConnection(_ ended: Int) {
    guard connection?.generation == ended else { return }
    connection = nil
    running = []
    (readingRunning, readAgain, openReads, readRunningAt) = (false, false, 0, nil)
    let failed = pending
    pending.removeAll()
    for waiting in failed.values {
      switch waiting {
      case .call(let continuation), .open(_, _, let continuation):
        continuation.resume(throwing: ProtocolError(.failed, "The channels runtime stopped."))
      case .ignored: break
      }
    }
    let ending = Array(openSubscribers.values.map(\.continuation)) + Array(waitingOpens.values)
    openSubscribers.removeAll()
    waitingOpens.removeAll()
    opened.removeAll()
    for continuation in ending { continuation.finish() }
  }

  func localStatus(_ state: ChannelsState, message: String? = nil) -> ChannelsStatus {
    ChannelsStatus(machineID: thisMachine, state: state, message: message, moving: moving)
  }

  func setStatus(_ new: ChannelsStatus) {
    guard new != status else { return }
    status = new
    let event = ChannelsEvent.status(new)
    for continuation in everyone.values { deliver(event, to: continuation) }
    for subscriber in openSubscribers.values { deliver(event, to: subscriber.continuation) }
  }

  // MARK: The runtime's messages

  private func received(_ text: String, generation current: Int) {
    guard connection?.generation == current,
          let message = try? Wire.decoder.decode(JSONValue.self, from: Data(text.utf8)) else { return }
    switch message["type"]?.string {
    case "runtime.updating":
      restartRequested = true
    case "channels.changed":
      readRunning()
      route(message)
    case "result", "error":
      guard let id = Self.idText(message["id"]), let waiting = pending.removeValue(forKey: id) else { return }
      let failure = message["type"]?.string == "error"
        ? ProtocolError(.failed, message["message"]?.string ?? "The channels runtime refused that.") : nil
      switch waiting {
      case .call(let continuation):
        if let failure { continuation.resume(throwing: failure) } else { continuation.resume(returning: message["data"] ?? .null) }
      case .open(let subscriber, let request, let continuation):
        if let failure {
          waitingOpens.removeValue(forKey: subscriber)
          continuation.resume(throwing: failure)
          return
        }
        let data = message["data"] ?? .null
        opened(subscriber, request: request, id: id, data: data)
        continuation.resume(returning: data)
      case .ignored:
        break
      }
    case "host":
      guard let id = message["id"], let method = message["method"]?.string, let transport = connection?.transport else { return }
      let params = message["params"] ?? .object([:])
      let interface = interface
      Task {
        let reply: JSONValue
        do {
          reply = .object(["type": .string("host.result"), "id": id, "data": try await interface.handle(method, params)])
        } catch {
          reply = .object(["type": .string("host.error"), "id": id, "message": .string(ProtocolError(error).message)])
        }
        if let text = try? String(decoding: Wire.encoder.encode(reply), as: UTF8.self) { try? transport.send(text) }
      }
    default:
      route(message)
    }
  }

  /// A push goes to those who opened its conversation; the rest to everyone.
  private func route(_ message: JSONValue) {
    let key: String? = message["type"]?.string == "event"
      ? message["channelId"]?.string.flatMap { channel in message["conversationId"]?.int.map { "c:\(channel):\($0)" } }
      : nil
    let event = ChannelsEvent.message(message)
    guard let key else {
      for continuation in everyone.values { deliver(event, to: continuation) }
      return
    }
    for id in opened[key]?.subscribers ?? [] {
      if let subscriber = openSubscribers[id] { deliver(event, to: subscriber.continuation) }
    }
  }

  /// Hands an event over without waiting; a subscriber too far behind is ended.
  private func deliver(_ event: ChannelsEvent, to continuation: Events.Continuation) {
    if case .dropped = continuation.yield(event) { continuation.finish(throwing: SubscriberTooSlow()) }
  }

  /// An open's reply arrived: its subscriber now hears that conversation.
  private func opened(_ subscriber: UUID, request: JSONValue, id: String, data: JSONValue) {
    guard let channel = data["channelId"]?.string ?? request["channelId"]?.string,
          let conversation = data["conversationId"]?.int else { return }
    let key = "c:\(channel):\(conversation)"
    let close: [String: JSONValue] = ["type": .string("conversation.close"), "channelId": .string(channel),
                                      "conversationId": .integer(Int64(conversation))]
    var entry = opened[key] ?? Opened(subscribers: [], subscriptionID: id, close: close)
    entry.subscriptionID = id
    if let continuation = waitingOpens.removeValue(forKey: subscriber) {
      entry.subscribers.insert(subscriber)
      openSubscribers[subscriber] = (key, continuation)
    }
    opened[key] = entry
    if entry.subscribers.isEmpty { closeInRuntime(key) }
  }

  private func closeInRuntime(_ key: String) {
    guard let entry = opened.removeValue(forKey: key) else { return }
    var close = entry.close
    close["subscriptionId"] = .string(entry.subscriptionID)
    _ = try? send(.object(close), .ignored)
  }

  /// A subscriber ended. The last to leave an opened conversation closes it.
  private func left(_ id: UUID) {
    everyone.removeValue(forKey: id)
    waitingOpens.removeValue(forKey: id)
    guard let subscriber = openSubscribers.removeValue(forKey: id) else { return }
    opened[subscriber.key]?.subscribers.remove(id)
    if opened[subscriber.key]?.subscribers.isEmpty == true { closeInRuntime(subscriber.key) }
  }

  /// Sends a request to the runtime under a fresh id, and returns that id.
  @discardableResult
  private func send(_ request: JSONValue, _ waiting: Pending) throws -> String {
    guard let connection else { throw ProtocolError(.failed, notReadyMessage) }
    guard case .object(var fields) = request, fields["type"]?.string != nil else {
      throw ProtocolError(.badRequest, "A channels request is a JSON object with a type.")
    }
    nextID += 1
    let id = "w\(nextID)"
    fields["id"] = .string(id)
    pending[id] = waiting
    do {
      try connection.transport.send(String(decoding: try Wire.encoder.encode(JSONValue.object(fields)), as: UTF8.self))
    } catch {
      pending[id] = nil
      throw ProtocolError(.failed, "The channels runtime stopped.")
    }
    return id
  }

  private var notReadyMessage: String {
    switch status.state {
    case .starting: "The channels on this machine are starting."
    case .failed: status.message ?? "The channels runtime is not running."
    default: supervisor == nil ? "No channels run on this machine." : "The channels runtime is not running."
    }
  }

  private static func idText(_ id: JSONValue?) -> String? {
    switch id {
    case .string(let text)?: text
    case .integer(let number)?: String(number)
    default: nil
    }
  }

  // MARK: The channels that run here

  /// The channels this machine runs, as its runtime says and not the library, whose record can be
  /// behind or wrong: none in the Trash, nor one a move holds, until it is committed here. The runtime
  /// announces a change, but not one that met an error, so an older answer is also asked for again.
  func runningChannels() -> Set<String> {
    if !readingRunning, readRunningAt.map({ .now - $0 > .seconds(5) }) ?? true { readRunning() }
    return running.isEmpty ? [] : running.subtracting(heldChannels)
  }

  /// `body` hears each time they changed.
  func onRunningChange(_ body: @escaping @Sendable () async -> Void) { runningChanged = body }

  /// Asks the runtime which channels it runs, one read at a time: a change announced meanwhile has it
  /// ask once more after. A read not answered in time is passed over, ever later, by at most
  /// `mostReads` in all, and its answer still counts when it comes.
  private func readRunning() {
    guard connection != nil else { return }
    guard !readingRunning, openReads < Self.mostReads else {
      readAgain = true
      return
    }
    openReads += 1
    lastRead += 1
    (readingRunning, readAgain) = (true, false)
    let number = lastRead, current = generation, wait = Duration.seconds(min(5 << (openReads - 1), 300))
    Task {
      let reply = try? await runtimeCall(.object(["type": .string("channels.list")]))
      await self.answered(number, reply?["channels"]?.array, generation: current)
    }
    Task { [weak self] in
      try? await Task.sleep(for: wait)
      await self?.endRead(number, again: true)
    }
  }

  private func answered(_ number: Int, _ channels: [JSONValue]?, generation current: Int) async {
    guard connection?.generation == current else { return }
    openReads -= 1
    guard let channels else {
      try? await Task.sleep(for: .seconds(1))
      return endRead(number, again: true)
    }
    let before = running
    // One that comes after a later read's says nothing new.
    if number > answeredRead {
      (answeredRead, readRunningAt) = (number, .now)
      stopped = stopped.filter { $0.value > number }
      running = Set(channels.filter { $0["moving"]?.bool != true }.compactMap { $0["id"]?.string }).subtracting(stopped.keys)
    }
    endRead(number, again: false)
    if running != before { await runningChanged?() }
  }

  /// Read `number` was answered, or passed over; the next starts if one is wanted.
  private func endRead(_ number: Int, again: Bool) {
    if number == lastRead, readingRunning {
      readingRunning = false
      if again { readAgain = true }
    }
    if readAgain, !readingRunning { readRunning() }
  }

  /// Sends the runtime a request that stops a channel. The channel no longer counts as running, and only
  /// a read begun after the runtime dealt with this can say that it does.
  private func stopping(_ channelID: String, _ body: () async throws -> JSONValue) async throws -> JSONValue {
    running.remove(channelID)
    stopped[channelID] = .max
    defer {
      stopped[channelID] = lastRead + 1
      readRunning()
    }
    return try await body()
  }

  // MARK: Requests

  /// One request to this machine's runtime. With `limit` it fails with `didNotAnswer` once that has
  /// passed without an answer.
  func runtimeCall(_ request: JSONValue, limit: Duration? = nil) async throws -> JSONValue {
    if ["channels.delete", "channels.suspend", "channels.remove"].contains(request["type"]?.string), let id = request["channelId"]?.string {
      return try await stopping(id) { try await ask(request, limit: limit) }
    }
    return try await ask(request, limit: limit)
  }

  private func ask(_ request: JSONValue, limit: Duration?) async throws -> JSONValue {
    try await withCheckedThrowingContinuation { continuation in
      do {
        let id = try send(request, .call(continuation))
        guard let limit else { return }
        Task {
          try? await Task.sleep(for: limit)
          self.stopWaiting(id)
        }
      } catch { continuation.resume(throwing: error) }
    }
  }

  static let didNotAnswer = ProtocolError(.failed, "The channels runtime did not answer.")

  /// An answer to call `id` that comes later is dropped.
  private func stopWaiting(_ id: String) {
    guard case .call(let continuation)? = pending[id] else { return }
    pending[id] = nil
    continuation.resume(throwing: Self.didNotAnswer)
  }

  /// The machine `channelID` runs on, when it is not this one: nil for a channel
  /// here, one moving here, or one no machine has saved yet.
  private func elsewhere(_ channelID: String?) async throws -> String? {
    guard let channelID, !receiving.contains(channelID), incoming?.channelID != channelID,
          let host = try await library.channelHost(channelID), host != thisMachine else { return nil }
    return host
  }

  /// `ChannelsCall`: a request about a channel runs on its machine; any other here.
  func call(_ request: JSONValue, caller: Caller) async throws -> JSONValue {
    try await call(request, relayed: caller.hello.role == .server)
  }

  /// `relayed`: another server sent it, so it is never sent on again.
  func call(_ request: JSONValue, relayed: Bool) async throws -> JSONValue {
    let type = request["type"]?.string
    if ["conversation.open", "conversation.close"].contains(type) {
      throw ProtocolError(.badRequest, "\(type ?? "") goes through SubscribeChannels.")
    }
    // Only this server asks these, for a move or a settings change.
    if ["channels.suspend", "channels.resume", "channels.export", "channels.import", "channels.remove", "settings.changed", "tools.refresh",
        "localServers.changed"]
      .contains(type) {
      throw ProtocolError(.badRequest, "\(type ?? "") is the server's own.")
    }
    if let host = try await elsewhere(request["channelId"]?.string) {
      guard !relayed else { throw ProtocolError(.notOwner, "This machine does not run that channel.", machineID: host) }
      guard let client = await peers.client(for: host) else { throw await unreachable(host) }
      do {
        return try await client.call(ChannelsCall(request: request))
      } catch let error as ProtocolError {
        throw error
      } catch {
        throw await unreachable(host)
      }
    }
    if type == "channels.create" {
      try await ensureRunning()
      return try await runtimeCall(request)
    }
    guard connection != nil else { throw ProtocolError(.failed, notReadyMessage) }
    // A purge drops the channel's tables: what they hold is counted first, or the purge waits.
    if type == "channels.purge", !(await usage.read()) {
      throw ProtocolError(.failed, "The channel's usage could not be counted before it is purged. Try again.")
    }
    return try await runtimeCall(request)
  }

  /// `SubscribeChannels`: the status and the messages for everyone, or with
  /// `open` that conversation, of this machine's runtime. A channel on
  /// another machine is opened on that machine's server.
  func subscribe(open: JSONValue?, caller: Caller) async throws -> (ChannelsOpened, Events) {
    guard let open else {
      let (events, continuation) = makeStream()
      everyone[continuation.id] = continuation.continuation
      return (ChannelsOpened(status: status), events)
    }
    if let host = try await elsewhere(open["channelId"]?.string) {
      throw ProtocolError(.notOwner, "Another machine runs this channel.", machineID: host)
    }
    guard connection != nil, open["type"]?.string == "conversation.open" else {
      if connection != nil { throw ProtocolError(.badRequest, "open is a conversation.open request.") }
      return (ChannelsOpened(status: status), Self.ended)
    }
    let (events, continuation) = makeStream()
    waitingOpens[continuation.id] = continuation.continuation
    do {
      let snapshot = try await withCheckedThrowingContinuation { (reply: CheckedContinuation<JSONValue, any Error>) in
        do { try send(open, .open(continuation.id, request: open, reply)) } catch { reply.resume(throwing: error) }
      }
      return (ChannelsOpened(status: status, opened: snapshot), events)
    } catch {
      waitingOpens.removeValue(forKey: continuation.id)
      continuation.continuation.finish()
      throw error
    }
  }

  private static var ended: Events { Events { $0.finish() } }

  private func makeStream() -> (Events, (id: UUID, continuation: Events.Continuation)) {
    let id = UUID()
    let (events, continuation) = Events.makeStream(bufferingPolicy: .bufferingOldest(Self.subscriberBuffer))
    continuation.onTermination = { [weak self] _ in Task { await self?.left(id) } }
    return (events, (id, continuation))
  }

  private func unreachable(_ host: String) async -> ProtocolError {
    let name = (try? await library.machine(host))?.name ?? host
    return ProtocolError(.ownerUnreachable, "\(name) runs this channel and is not reachable.", machineID: host)
  }
}

// MARK: Routes

func registerChannels(_ router: inout Router, channels: ChannelsHost, library: Library, sessions: SessionManager) {
  router.on(ChannelsCall.self) { request, caller in
    try await channels.call(request.request, caller: caller)
  }
  router.subscription(SubscribeChannels.self) { request, caller in
    try await channels.subscribe(open: request.open, caller: caller)
  }
  // A channel chat's title is the runtime's (the channel's name, a thread's title),
  // so renaming one goes to the runtime, and its next push brings the title
  // here. Other changes are the library's alone. Replaces the general handler.
  router.on(UpdateSession.self) { request, caller in
    if let title = request.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
       let chat = try await library.savedChannels().chats.first(where: { $0.session.id == request.sessionID }) {
      let rename: JSONValue = switch chat.kind {
      case .main: .object(["type": .string("channels.rename"), "channelId": .string(chat.channelID), "name": .string(title)])
      case .thread: .object(["type": .string("thread.setTitle"), "channelId": .string(chat.channelID),
                             "conversationId": .integer(Int64(chat.conversationID)), "title": .string(title)])
      }
      _ = try await channels.call(rename, caller: caller)
    }
    let isChannelChat = try await library.session(request.sessionID)?.runtime == .channels
    let folder: String?? = request.removeFromFolder == true ? .some(nil) : request.folderID.map { .some($0) }
    return try await library.updateSession(request.sessionID, title: isChannelChat ? nil : request.title, archived: request.archived,
                                           pinned: request.pinned, pinOrder: request.pinOrder, read: request.read,
                                           settled: request.settled, inboxPinned: request.inboxPinned,
                                           inboxPinOrder: request.inboxPinOrder, folderID: folder, tools: request.tools)
  }
  // A channel chat is deleted in the runtime first, so it is gone at the source
  // and the channel never saves it again (on this machine or the next). Replaces
  // the general handler.
  router.on(DeleteSession.self) { request, caller in
    if let chat = try await library.savedChannels().chats.first(where: { $0.session.id == request.sessionID }) {
      let delete: JSONValue = switch chat.kind {
      case .thread: .object(["type": .string("thread.delete"), "channelId": .string(chat.channelID),
                             "conversationId": .integer(Int64(chat.conversationID))])
      case .main: throw ProtocolError(.badRequest, "A channel's main chat goes with the channel.")
      }
      _ = try await channels.call(delete, caller: caller)
    } else {
      await sessions.close(request.sessionID)
    }
    try await library.deleteSession(request.sessionID)
    return Done()
  }
}

/// How a machine keeps its channels' usage counted across a purge and a move:
/// it reads its store first, hands a moving channel's place over with it,
/// and takes over the place of a channel that arrives before its tables do.
final class ChannelsUsageHook: Sendable {
  struct Actions: Sendable {
    /// Reads the store to its end; whether it could.
    var read: @Sendable () async -> Bool
    /// A channel's place, by its table prefix, after reading the store to its end; nil when it could not.
    var channelPlace: @Sendable (String) async -> String?
    /// Takes over a channel's place that came with it, by its table prefix.
    var installChannel: @Sendable (String, String) async throws -> Void
  }

  private let actions = Mutex<Actions?>(nil)

  func set(_ value: Actions) { actions.withLock { $0 = value } }
  /// With nothing counting usage on this machine there is nothing to read.
  func read() async -> Bool { await actions.withLock { $0 }?.read() ?? true }
  func channelPlace(prefix: String) async -> String? { await actions.withLock { $0 }?.channelPlace(prefix) }
  func installChannel(prefix: String, _ place: String) async throws { try await actions.withLock { $0 }?.installChannel(prefix, place) }
}
