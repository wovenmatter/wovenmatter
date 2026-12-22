import Foundation
import WovenLibrary
import WovenProtocol

/// Apple devices answer over the connections they opened. They never become
/// dialable peers, so machine-only services cannot pick one by accident.
actor DeviceLinks {
  private var clients: [String: Client] = [:]
  private var watchers: [UUID: AsyncStream<Set<String>>.Continuation] = [:]
  var connected: Set<String> { Set(clients.keys) }

  // On iOS, a shared computer can pass a handover to another phone. Those
  // destinations are never clients for general commands or project defaults.
  private var routes: [String: (link: Client, targets: Set<String>)] = [:]
  private var destinations: Set<String> {
    routes.values.reduce(into: connected) { $0.formUnion($1.targets) }
  }

  func observe(_ link: Client, server: String, ownID: String) async {
    routes[server] = (link, [])
    changed()
    defer {
      if routes[server]?.link === link {
        routes[server] = nil
        changed()
      }
    }
    do {
      let devices = try await link.subscribe(SubscribeConnectedDevices())
      guard routes[server]?.link === link else { return }
      routes[server]?.targets = devices.reply.subtracting([ownID])
      changed()
      for try await ids in devices.events {
        guard routes[server]?.link === link else { return }
        routes[server]?.targets = ids.subtracting([ownID])
        changed()
      }
    } catch { /* The link can still sync without device handovers. */ }
  }

  func relay(for id: String) -> (id: String, link: Client)? {
    guard let server = routes.keys.sorted().first(where: { routes[$0]?.targets.contains(id) == true }),
          let route = routes[server] else { return nil }
    return (server, route.link)
  }

  func add(_ link: Client, id: String) throws {
    try Task.checkCancellation()
    clients[id] = link
    changed()
  }

  func remove(_ link: Client) {
    guard let id = clients.first(where: { $0.value === link })?.key else { return }
    clients[id] = nil
    changed()
  }

  func client(for id: String) -> Client? { clients[id] }

  func subscribe() -> (Set<String>, AsyncThrowingStream<Set<String>, any Error>) {
    let id = UUID()
    let (events, sink) = AsyncStream<Set<String>>.makeStream(bufferingPolicy: .bufferingNewest(1))
    watchers[id] = sink
    sink.onTermination = { [weak self] _ in Task { await self?.removeWatcher(id) } }
    return (destinations, events.throwing)
  }

  private func removeWatcher(_ id: UUID) { watchers[id] = nil }
  private func changed() { for watcher in watchers.values { watcher.yield(destinations) } }
}

/// Only these UI commands may be addressed to another Apple device.
/// Session handovers go directly between the owning cores, never through a UI.
func registerDeviceActions(_ router: inout Router, library: Library, devices: DeviceLinks) {
  func register<R: Request>(_ type: R.Type, timeout: Duration = .seconds(90)) {
    router.on(OnDevice<R>.self) { call, caller in
      guard caller.hello.role == .ui, case .local = caller.origin else {
        throw ProtocolError(.refused, "Only the local app can ask a device to do that.")
      }
      guard try await library.machine(call.deviceID)?.platform.isDevice == true,
            let client = await devices.client(for: call.deviceID) else {
        throw await offline(call.deviceID, library)
      }
      do {
        return try await client.call(call.request, timeout: timeout)
      } catch let error as ProtocolError { throw error }
      catch { throw await offline(call.deviceID, library) }
    }
  }
  register(CreateFolder.self)
  register(DeleteFolder.self)
  register(MoveSession.self)
  register(StartSession.self)
  register(SendTurn.self)
  register(SetGoal.self)
  register(InterruptTurn.self)
  register(ContinueSession.self)
  register(ReadChatStatus.self)
  register(ReadResources.self, timeout: .seconds(4))
}

private func offline(_ id: String, _ library: Library) async -> ProtocolError {
  let name = await library.deviceName(id)
  return ProtocolError(.ownerUnreachable, "Open Woven Matter on \(name) and wait for it to connect.", machineID: id)
}

/// Only the shared computer constructs this request. The sending device
/// supplies no owner identifier. The recipient checks it against synced rows.
struct TakeFromDevice: Request {
  static let method = "session.takeFromDevice"
  typealias Reply = Session
  let owner: String
  let take: TakeSession
}

func registerDeviceHandovers(_ router: inout Router, library: Library, devices: DeviceLinks,
                             sessions: SessionManager, device: @escaping @Sendable (Caller) async throws -> String) {
  @Sendable func destination(_ id: String, caller: Caller) async throws -> Client {
    let source = try await device(caller)
    guard id != source, let current = await devices.client(for: source), current === caller.reverse,
          try await library.machine(id)?.platform.isDevice == true, let link = await devices.client(for: id) else {
      throw await offline(id, library)
    }
    return link
  }
  router.on(OnDevice<CheckTakeSession>.self) { check, caller in
    let link = try await destination(check.deviceID, caller: caller)
    guard check.request.repository == nil else { throw ProtocolError(.refused, "An iPhone or iPad takes history only.") }
    return try await link.call(check.request, timeout: .seconds(25))
  }
  router.on(OnDevice<TakeSession>.self) { call, caller in
    let link = try await destination(call.deviceID, caller: caller)
    let owner = caller.hello.machine.id
    guard call.request.code == nil, try await library.session(call.request.sessionID)?.machineID == owner else {
      throw ProtocolError(.refused, "Only this chat’s current owner can move it.")
    }
    return try await link.call(TakeFromDevice(owner: owner, take: call.request), timeout: .seconds(55))
  }
  router.on(TakeFromDevice.self) { call, caller in
    guard caller.hello.role == .server, !caller.hello.machine.platform.isDevice, call.take.code == nil,
          try await library.machine(library.machineID)?.platform.isDevice == true,
          try await library.machine(call.owner)?.platform.isDevice == true, call.owner != library.machineID else {
      throw ProtocolError(.refused, "This handover needs two connected Apple devices.")
    }
    return try await sessions.take(call.take, bundle: nil, from: call.owner)
  }
}

extension SessionManager.HandOff {
  init(library: Library, peers: any Peers, devices: DeviceLinks) {
    @Sendable func unavailable(_ id: String) async -> ProtocolError {
      let name = await library.deviceName(id)
      return ProtocolError(.ownerUnreachable, "\(name) is not reachable, so the chat cannot move there now.", machineID: id)
    }
    @Sendable func route(_ id: String) async throws -> (link: Client, relay: String?, mobile: Bool) {
      if try await library.machine(id)?.platform.isDevice == true {
        if let link = await devices.client(for: id) { return (link, nil, true) }
        if let relay = await devices.relay(for: id) { return (relay.link, relay.id, true) }
        throw await offline(id, library)
      }
      guard let link = await peers.client(for: id) else { throw await unavailable(id) }
      if await peers.reached()[id]?.syncs == false {
        throw ProtocolError(.librariesDiffer, "These devices cannot sync right now.", machineID: id)
      }
      return (link, nil, false)
    }
    self.init(
      check: { check, id in
        let (link, relay, _) = try await route(id)
        do {
          if relay != nil { _ = try await link.call(OnDevice(id, check), timeout: .seconds(30)) }
          else { _ = try await link.call(check, timeout: .seconds(30)) }
        } catch let error as ProtocolError { throw error }
        catch { throw await unavailable(id) }
      },
      take: { request, id in
        let (link, relay, mobile) = try await route(id)
        var take = request
        let missing = try await peers.prepareMove(take.sessionID, to: relay ?? id, client: link)
        if !missing.isEmpty { take.filesLeftBehind = missing }
        try Task.checkCancellation()
        do {
          if relay != nil { return try await link.call(OnDevice(id, take), timeout: .seconds(60)) }
          // Only a computer can spend a long time cloning a repository.
          return try await link.call(take, timeout: .seconds(mobile ? 60 : 3600))
        } catch let error as ProtocolError { throw error }
        catch { throw await unavailable(id) }
      },
      reaches: { id in
        if await devices.client(for: id) != nil { return true }
        return await peers.client(for: id) != nil
      })
  }
}
