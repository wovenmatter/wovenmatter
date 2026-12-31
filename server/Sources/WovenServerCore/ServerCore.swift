import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// Where the core finds the other machines. On a machine these are its links
/// to the other servers; on a device, the connections it opened to servers.
public protocol Peers: Sendable {
  /// Each other machine reached, by its identifier, as it was last reached.
  func reached() async -> [String: PeerStatus]
  /// Yields whenever what `reached` reports may have changed: another
  /// machine linked or lost, or where it answers. It ends when the caller
  /// stops reading it.
  func changes() async -> AsyncStream<Void>
  /// Fetches a file this library lacks from a machine that holds it, into
  /// the content store; true when it did.
  func fetchContent(_ digest: String) async -> Bool
  /// Hand over content that only this device can supply before its chat leaves.
  func prepareMove(_ sessionID: String, to machineID: String, client: Client) async throws -> [String]
  /// The connection to another machine's server, while it is reached.
  func client(for machineID: String) async -> Client?
}

extension Peers {
  public func prepareMove(_ sessionID: String, to machineID: String, client: Client) async throws -> [String] { [] }
}

/// Another machine as a host last reached it.
public struct PeerStatus: Sendable, Hashable {
  public var online: Bool
  /// Its library has this one's shape, so the two sync.
  public var syncs: Bool
  public var appVersion: String
  /// Where its server answered on the tailnet.
  public var address: String
  public var port: Int
  /// The machine as its server described itself, for one not synced here.
  public var machine: Machine

  public init(online: Bool, syncs: Bool, appVersion: String, address: String, port: Int, machine: Machine) {
    self.online = online
    self.syncs = syncs
    self.appVersion = appVersion
    self.address = address
    self.port = port
    self.machine = machine
  }
}

/// Where this server listens for other machines now: nil while it listens
/// for none, as on a device, or follows Tailscale and Tailscale is not
/// connected.
package final class Listening: Sendable {
  private let state = Mutex<(address: (host: String, port: Int)?, watchers: [UUID: AsyncStream<Void>.Continuation])>((nil, [:]))

  package init() {}

  package var address: (host: String, port: Int)? { state.withLock { $0.address } }

  /// Records where it listens now, telling every watcher when that moved.
  package func set(_ address: (host: String, port: Int)?) {
    let watchers = state.withLock { state -> [AsyncStream<Void>.Continuation] in
      guard state.address?.host != address?.host || state.address?.port != address?.port else { return [] }
      state.address = address
      return Array(state.watchers.values)
    }
    for watcher in watchers { watcher.yield() }
  }

  /// Yields whenever where it listens moves, until the caller stops reading.
  package func changes() -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    state.withLock { $0.watchers[id] = continuation }
    continuation.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.watchers.removeValue(forKey: id) } }
    return stream
  }
}

/// The server's portable core: it serves connections, the library and the
/// sessions this host owns, behind the runtime interface. A machine's server
/// is this core with the parts that need a machine added; a device runs it
/// in the app, listening on nothing, and hands it each connection.
public final class ServerCore: Sendable {
  public let library: Library
  /// What it says first to every client: role `server`, this host's row in
  /// `machines`, the app version and the library's shape.
  public let hello: Hello
  package let sessions: SessionManager
  package let listening = Listening()
  private let router: Router
  private let devices = DeviceLinks()
  package let titles: Titles
  package let appData: AppData
  /// Counts the usage of the runtimes' own stores, when the core started alone.
  private let usage: UsageScanner?
  /// The subagents of this host's sessions, when the core started alone.
  private let subagents: Subagents?

  /// Starts the core alone, as a device runs it. `library` is opened by the
  /// caller (on a device with the device's platform) and closed by it after
  /// `stop`. Scratch directories and new folders go in `dataFolder`. With
  /// `titleRuntime`, new chats are named by that runtime when titles are on.
  /// `routes` are the host's own, served on top of the core's: one for a
  /// method the core also serves replaces the core's, as on a machine.
  /// `piDurableStore` is the Pi Durable SQLite store the runtimes keep, whose
  /// usage the core counts as a machine's server does.
  public static func start(library: Library, appVersion: String, runtimes: [any Runtime], dataFolder: URL,
                           peers: any Peers, titleRuntime: RuntimeKind? = nil, piDurableStore: URL? = nil,
                           routes: Router = Router()) async throws -> ServerCore {
    guard let machine = try await library.machine(library.machineID) else {
      throw ProtocolError(.failed, "The library has no row for this machine.")
    }
    let scratch = dataFolder.appendingPathComponent("scratch", isDirectory: true)
    let sessions = SessionManager(library: library, runtimes: runtimes, scratch: scratch)
    // No bridge here: each session's runtime takes the core's tools in this process.
    let tools = WovenTools(library: library, sessions: sessions, catalog: coreTools + goalTools, host: nil, peers: peers,
                           appData: AppData(library: library, peers: peers, scripts: nil))
    sessions.inProcessTools.attach(tools)
    await sessions.start()
    await tools.subagents.start()
    let usage = piDurableStore.map { UsageScanner(library: library, home: nil, stores: [(.piDurable, $0)]) }
    if let usage {
      sessions.historyTurns.set { Task { await usage.nudge() } }
      await usage.start()
    }
    return await ServerCore(library: library,
                      hello: Hello(role: .server, machine: machine, appVersion: appVersion, libraryShape: Schema.shape),
                      sessions: sessions, peers: peers, scratch: scratch,
                      foldersRoot: dataFolder.appendingPathComponent("folders", isDirectory: true),
                      titleRuntime: titleRuntime, routes: routes, appData: tools.appData, usage: usage,
                      subagents: tools.subagents)
  }

  /// The core with `routes`, a machine's own, served beside the core's. A
  /// handler in `routes` for a method the core also serves replaces the core's.
  package init(library: Library, hello: Hello, sessions: SessionManager, peers: any Peers, scratch: URL, foldersRoot: URL,
               titleRuntime: RuntimeKind?, routes: Router, appData: AppData, usage: UsageScanner? = nil, subagents: Subagents? = nil) async {
    self.library = library
    self.appData = appData
    self.usage = usage
    self.subagents = subagents
    self.hello = hello
    self.sessions = sessions
    await sessions.handOff(.init(library: library, peers: peers, devices: devices))
    var all = Router()
    registerCore(&all, library: library, sessions: sessions, peers: peers, appVersion: hello.appVersion,
                 libraryShape: hello.libraryShape, listening: listening, devices: devices)
    registerProjects(&all, library: library, peers: peers, devices: devices, root: foldersRoot)
    registerArtifacts(&all, library: library)
    registerAppData(&all, appData: appData)
    Task { await appData.prune() }
    registerLibraryItems(&all, library: library)
    registerVault(&all, library: library)
    registerSchedules(&all, library: library, sessions: sessions)
    registerGoals(&all, library: library, sessions: sessions)
    registerRuntimeList(&all, sessions: sessions)
    registerRuntimeDiscovery(&all, sessions: sessions)
    registerUsageHistory(&all, library: library)
    if hello.machine.platform.isDevice { registerResources(&all) }
    all.add(routes)
    router = all
    titles = Titles(library: library, sessions: sessions, runtime: titleRuntime, scratch: scratch)
  }

  /// Serves one connection until it closes: the client's hello, then its
  /// requests and subscriptions. `origin` is `.local` for the UI on this host.
  public func serve(_ transport: any MessageTransport, origin: Caller.Origin) async {
    let reverse = Client(transport: transport)
    await ServerConnection(transport: transport, router: router, origin: origin, hello: hello, reverse: reverse).run()
    await devices.remove(reverse)
    await reverse.close()
  }

  /// Installed only on a remembered server's verified, synced link.
  /// No sign-in, settings, shell, sync or arbitrary filesystem requests.
  public func answerDeviceRequests(over client: Client, from server: Hello) async throws {
    guard hello.machine.platform.isDevice, server.role == .server, !server.machine.platform.isDevice,
          server.libraryShape == hello.libraryShape, await client.remote == server else { throw ConnectionClosed() }
    let caller = Caller(origin: .tailnet(name: server.machine.name), hello: server)
    await client.answerRequests { [weak self] method, params in
      do {
        guard let self, !library.isRemoved,
              [CreateFolder.method, DeleteFolder.method, MoveSession.method, StartSession.method, SendTurn.method,
               SetGoal.method, InterruptTurn.method, ContinueSession.method, ReadChatStatus.method, ReadResources.method,
               CheckTakeSession.method, TakeSession.method, TakeFromDevice.method].contains(method) else {
          throw ProtocolError(.refused, "This device cannot do that.")
        }
        try Task.checkCancellation()
        guard case .reply(let value) = try await router.handle(method, params, caller) else {
          throw ProtocolError(.badRequest, "Expected one reply.")
        }
        return .success(value)
      } catch { return .failure(ProtocolError(error)) }
    }
    _ = try await client.call(DeviceReady(), timeout: .seconds(15))
    Task { [devices, hello] in
      await devices.observe(client, server: server.machine.id, ownID: hello.machine.id)
    }
  }

  /// Stops every runtime process, and the usage counting. The library stays open.
  public func stop() async {
    await subagents?.stop()
    await sessions.closeAll()
    await usage?.stop()
  }
}

// MARK: Handlers

/// The routes every host serves the same way: the library, the machines,
/// sessions on this host, sync and content.
private func registerCore(_ router: inout Router, library: Library, sessions: SessionManager, peers: any Peers,
                          appVersion: String, libraryShape: String?, listening: Listening, devices: DeviceLinks) {
  let thisMachine = library.machineID
  /// Libraries of different shapes do not sync, whatever the releases.
  @Sendable func checkShape(_ caller: Caller) throws {
    guard libraryShape != nil, caller.hello.libraryShape == libraryShape else {
      throw ProtocolError(.librariesDiffer, "This machine runs \(appVersion), with a library of another shape.",
                          machineID: thisMachine)
    }
  }
  /// The device on the other end, for the requests only a device makes.
  /// The cursors are kept by machine identifier, the same ones the server's
  /// own pulls use, so the caller must be a device and its identifier must
  /// not name a machine, or a device that was removed.
  @Sendable func device(_ caller: Caller) async throws -> String {
    let id = caller.hello.machine.id
    guard caller.hello.role == .device, caller.hello.machine.platform.isDevice, id != thisMachine else {
      throw ProtocolError(.refused, "Only an iPhone or iPad hands its rows to a server.")
    }
    if let row = try await library.row("machines", id: id) {
      guard !row.deleted else { throw ProtocolError(.refused, "This iPhone or iPad was removed. Connect it again.") }
      guard case .text(let platform)? = row.values["platform"], MachinePlatform(rawValue: platform)?.isDevice == true else {
        throw ProtocolError(.refused, "That identifier is a machine's, not an iPhone's or iPad's.")
      }
    }
    try checkShape(caller)
    return id
  }

  @Sendable func machineStatuses() async throws -> [MachineStatus] {
    let statuses = await peers.reached()
    let known = try await library.machines()
    // A machine linked but never synced here (its library has another shape)
    // is listed as it described itself, so it still shows online. One that was
    // removed keeps its deleted row and stays out.
    var linkedOnly: [Machine] = []
    for (id, status) in statuses where status.online && !known.contains(where: { $0.id == id }) {
      if try await library.row("machines", id: id) == nil { linkedOnly.append(try await library.named(status.machine)) }
    }
    linkedOnly.sort { $0.name < $1.name }
    return (known + linkedOnly).map { machine in
      if machine.id == thisMachine {
        let address = listening.address
        return MachineStatus(machine: machine, isThisMachine: true, online: true, appVersion: appVersion,
                             address: address?.host, port: address?.port)
      }
      let status = statuses[machine.id]
      return MachineStatus(machine: machine, isThisMachine: false, online: status?.online ?? false,
                           syncs: status?.syncs ?? true, appVersion: status?.appVersion,
                           address: status?.address, port: status?.port)
    }
  }

  router.on(ListMachines.self) { _, _ in
    try await machineStatuses()
  }
  // A peer's status lives in memory, not in the library, and so does where
  // this machine listens, so the list is read again on any of these changes
  // and sent when it differs.
  router.subscription(SubscribeMachines.self) { _, _ in
    let (changes, statusChanges, addressChanges) = (library.changes(), await peers.changes(), listening.changes())
    let (looks, look) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let watchers = [
      Task { for await _ in changes { look.yield() }; look.finish() },
      Task { for await _ in statusChanges { look.yield() }; look.finish() },
      Task { for await _ in addressChanges { look.yield() } },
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
  router.on(DeviceReady.self) { _, caller in
    let id = try await device(caller)
    guard let link = caller.reverse, try await library.machine(id)?.platform.isDevice == true else {
      throw ProtocolError(.refused, "Sync this device before using it.")
    }
    try await devices.add(link, id: id)
    return Done()
  }
  router.subscription(SubscribeConnectedDevices.self) { _, _ in await devices.subscribe() }
  registerDeviceActions(&router, library: library, devices: devices)
  registerDeviceHandovers(&router, library: library, devices: devices, sessions: sessions, device: device)
  router.on(ListDevices.self) { _, _ in
    var devices: [DeviceStatus] = []
    for device in try await library.devices() {
      devices.append(DeviceStatus(device: device, lastSyncedAt: try await library.lastReceived(from: device.id)))
    }
    return devices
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
  // A message addressed to a connected Apple device names attachments
  // already in the sending Mac's content store. Fetch by digest before the turn.
  @Sendable func receive(_ files: [Attachment], from caller: Caller) async throws {
    guard caller.hello.role == .server, !files.isEmpty,
          try await library.machine(thisMachine)?.platform.isDevice == true else { return }
    for file in files where try await !library.hasContent(file.digest) {
      guard await peers.fetchContent(file.digest) else {
        throw ProtocolError(.notFound, "Could not transfer \(file.name) to this device.")
      }
    }
  }
  router.on(StartSession.self) { request, caller in
    try await receive(request.attachments, from: caller)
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
  /// A channel's chat is renamed and deleted in its runtime, on the channel's
  /// machine (`registerChannels` replaces these handlers on every machine), so
  /// these are sent on there; nil for any other session.
  @Sendable func channelMachine(_ sessionID: String) async throws -> Client? {
    guard let chat = try await library.channelChat(sessionID), let host = try await library.channelHost(chat.channelID) else { return nil }
    guard let client = await peers.client(for: host) else {
      let name = (try? await library.machine(host))?.name ?? "Its machine"
      throw ProtocolError(.ownerUnreachable, "\(name) runs this channel and is not reachable.",
                          machineID: host)
    }
    return client
  }
  router.on(UpdateSession.self) { request, _ in
    if request.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
       let client = try await channelMachine(request.sessionID) {
      return try await client.call(request)
    }
    let folder: String?? = request.removeFromFolder == true ? .some(nil) : request.folderID.map { .some($0) }
    return try await library.updateSession(request.sessionID, title: request.title, archived: request.archived,
                                           pinned: request.pinned, pinOrder: request.pinOrder, read: request.read,
                                           settled: request.settled, inboxPinned: request.inboxPinned,
                                           inboxPinOrder: request.inboxPinOrder, folderID: folder, tools: request.tools)
  }
  router.on(DeleteSession.self) { request, _ in
    if let client = try await channelMachine(request.sessionID) { return try await client.call(request) }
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
  router.on(ReadChatStatus.self) { request, _ in
    guard let chat = try await library.session(request.sessionID), chat.machineID == thisMachine else {
      throw ProtocolError(.notFound, "This device does not own that chat.")
    }
    let state = sessions.board.current.first { $0.sessionID == request.sessionID }
    return ReadChatStatus.Reply(run: state?.run ?? .idle, goal: chat.goal)
  }
  router.on(SendTurn.self) { request, caller in
    try await receive(request.attachments, from: caller)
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
                            keepGoing: request.keepGoing, historyOnly: request.historyOnly == true)
  }
  router.on(TakeOverSession.self) { request, _ in
    try await sessions.takeOver(request.sessionID, folderID: request.folderID)
  }
  router.on(CheckTakeSession.self) { request, caller in
    if caller.hello.role == .device {
      _ = try await device(caller)
    } else if caller.hello.role != .server || caller.hello.machine.platform.isDevice {
      throw ProtocolError(.badRequest, "Only the server that owns a chat asks whether another machine can take it.")
    }
    try await sessions.checkTake(request)
    return Done()
  }
  router.on(TakeSession.self) { request, caller in
    if caller.hello.role == .device {
      _ = try await device(caller)
    } else if caller.hello.role != .server || caller.hello.machine.platform.isDevice {
      throw ProtocolError(.badRequest, "Only the server that owns a chat hands it to another machine.")
    }
    if request.code != nil, try await library.machine(thisMachine)?.platform.isDevice == true || caller.hello.role == .device {
      throw ProtocolError(.badRequest, "An Apple device cannot hand over a repository.")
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

  // The channels' chats as saved in the library, for reading while a
  // channel's machine is away.
  router.on(ListSavedChannels.self) { _, _ in
    try await library.savedChannels()
  }
  router.on(ListSettings.self) { _, _ in
    try await library.settings()
  }
  router.on(SetSetting.self) { request, _ in
    guard !request.key.hasPrefix(BackgroundAccess.prefix) else {
      throw ProtocolError(.refused, "Change background access in Browser settings.")
    }
    // What runtimes were last used with and offer is written by the servers they ran on.
    guard !request.key.hasPrefix(RuntimeChoices.lastUsedPrefix), !request.key.hasPrefix(RuntimeOptions.settingPrefix) else {
      throw ProtocolError(.badRequest, "Servers keep \(request.key) from what their runtimes do.")
    }
    // The gateway's servers are saved with their secrets, through its own requests.
    guard request.key != gatewaySetting else {
      throw ProtocolError(.badRequest, "MCP gateway servers are changed in Settings → MCP → MCP Gateway.")
    }
    return try await library.setSetting(request.key, to: request.value, replacing: request.replacing)
  }

  router.subscription(SubscribeLibrary.self) { _, _ in
    let changes = library.changes()
    let (events, continuation) = AsyncStream<LibraryEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let first = library.changed
    let forward = Task {
      var last = first
      for await changed in changes {
        let tables = (try? await library.tablesChanged(after: last)) ?? Schema.synced.map(\.name)
        let named = tables.contains("sessions") || tables.contains("session_titles")
          || tables.contains("session_items") || tables.contains("pull_requests")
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
    try checkShape(caller)
    if let keys = request.known {
      guard keys.count <= 500 else { throw ProtocolError(.badRequest, "Too many rows.") }
      let known = Set(keys)
      var page = try await library.pull(after: request.after, byteBudget: 1 << 20)
      page.rows.removeAll { known.contains(SyncKey($0)) }
      return page
    }
    return try await library.pull(after: request.after, limit: min(max(request.limit, 1), 2000))
  }
  router.on(SyncIndex.self) { request, caller in
    // A removed device still needs to pull its own tombstone.
    try checkShape(caller)
    return SyncSummary(try await library.pull(after: request.after, byteBudget: 1 << 20))
  }
  router.on(SyncOffer.self) { request, caller in
    let id = try await device(caller)
    let summary = request.summary
    guard (1...500).contains(summary.keys.count), summary.next >= Int64(summary.keys.count) else {
      throw ProtocolError(.refused, "That page's cursor does not match its rows.")
    }
    let missing = try await library.missing(summary.keys)
    if missing.isEmpty {
      try await library.apply(SyncPage(rows: [], next: summary.next, more: summary.more), from: id)
      if !summary.more { try await library.settleProjects() }
    }
    return missing
  }
  // A device cannot be dialed, so it hands its rows over its own connection.
  // The server keeps the cursor, as it does for what it pulls, and announces
  // what changed exactly as after a pull.
  router.on(SyncCursor.self) { _, caller in
    try await library.cursor(for: try await device(caller))
  }
  router.on(SyncPush.self) { request, caller in
    let id = try await device(caller)
    // A page is what `pull(after:)` returned: its `next` is the counter of
    // its last row, so with rows it is at least their count, and an empty
    // page (nothing left) never moves the cursor forward. A page may move it
    // back, as a device does that hands everything over again.
    let page = request.page
    let honest = page.rows.isEmpty ? page.next <= (try await library.cursor(for: id)) : page.next >= Int64(page.rows.count)
    guard honest, !page.rows.isEmpty || !page.more else {
      throw ProtocolError(.refused, "That page's cursor does not match its rows.")
    }
    try await library.apply(page, from: id)
    if !page.more { try await library.settleProjects() }
    return Done()
  }
  router.on(PutContentPart.self) { request, caller in
    _ = try await device(caller)
    try await caller.upload.receive(request, in: library)
    return Done()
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
package func deliver(_ event: LibraryEvent, to continuation: AsyncStream<LibraryEvent>.Continuation) {
  guard case .dropped(let replaced) = continuation.yield(event), replaced != event else { return }
  var merged = event
  merged.tables = Array(Set(replaced.tables).union(event.tables)).sorted()
  // Both events' sessions, unless either named none in particular or together they are many.
  merged.sessions = replaced.sessions.flatMap { earlier in
    event.sessions.map { Array(Set(earlier).union($0)).sorted() }
  }.flatMap { $0.count > LibraryEvent.fewSessions ? nil : $0 }
  continuation.yield(merged)
}
