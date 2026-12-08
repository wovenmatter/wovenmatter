import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// The MCP gateway on this machine: its servers and sign-ins, the relays
/// sessions reach them through, and the UI's requests.
final class GatewayService: Sendable {
  let store: GatewayStore
  let oauth: GatewayOAuth
  private let library: Library

  init(library: Library, secrets: Secrets) {
    self.library = library
    store = GatewayStore(library: library, secrets: secrets)
    oauth = GatewayOAuth(store: store)
  }

  /// A relay for one bridge that speaks for `owner` to `server`. A command
  /// server starts in the session's folder, or the home folder for a runtime
  /// that serves several sessions.
  func relay(owner: ToolGrant, server: String, deliver: @escaping @Sendable (Data) -> Void,
             end: @escaping @Sendable () -> Void) -> GatewayRelay {
    let library = library
    return GatewayRelay(name: server, directory: {
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      guard case .session(let id) = owner, let session = try? await library.session(id) else { return home }
      if !session.directory.isEmpty { return session.directory }
      if let folderID = session.folderID, let path = try? await library.folder(folderID)?.path, !path.isEmpty { return path }
      return home
    }, gateway: self, deliver: deliver, end: end)
  }

  /// Each URL server's last sign-in status, by name and address.
  private let statuses = Mutex<[String: (address: String, signIn: GatewaySignIn)]>([:])

  /// The gateway as the UI shows it, with each URL server's sign-in.
  /// `probing` asks each server again, for a few seconds at most; otherwise
  /// the last answer stands, so a change replies at once.
  func settings(probing: Bool = false) async -> MCPGatewaySettings {
    let config = await store.config()
    let states = await withTaskGroup(of: GatewayServerState.self) { group in
      for server in config.servers {
        group.addTask {
          guard case .http(let address, _) = server.transport else { return GatewayServerState(server: server, signIn: nil) }
          return GatewayServerState(server: server, signIn: await self.signIn(server.name, address: address, probing: probing))
        }
      }
      var states: [GatewayServerState] = []
      for await state in group { states.append(state) }
      return states.sorted { $0.server.name < $1.server.name }
    }
    let names = Set(config.servers.map(\.name))
    let found = AgentMCPConfigs.found(environment: ChildProcess.environment()).filter { !names.contains($0.server.name) }
    return MCPGatewaySettings(isEnabled: config.isEnabled, servers: states, found: found)
  }

  private func signIn(_ name: String, address: String, probing: Bool) async -> GatewaySignIn {
    let cached = statuses.withLock { $0[name] }.flatMap { $0.address == address ? $0.signIn : nil }
    if !probing, let cached {
      // Signing in or out is known here; nothing else changes without a probe.
      let signedIn = await store.token(name) != nil
      if signedIn { return .signedIn }
      return cached == .signedIn ? .signedOut : cached
    }
    let probed = await Self.within(.seconds(12)) { () async -> GatewaySignIn in
      guard let resolved = try? await self.store.resolved(name, forSettings: true) else { return .unreachable }
      return await self.oauth.status(resolved) ?? .unreachable
    } ?? .unreachable
    statuses.withLock { $0[name] = (address, probed) }
    return probed
  }

  /// What `work` returns, or nil once `limit` passes.
  private static func within<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
      group.addTask { await work() }
      group.addTask { try? await Task.sleep(for: limit); return nil }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }
}

func registerMCPGateway(_ router: inout Router, gateway: GatewayService) {
  @Sendable func local(_ caller: Caller) throws {
    guard case .local = caller.origin else { throw ProtocolError(.refused, "Only the UI on this machine sets up the MCP gateway.") }
  }
  @Sendable func resolved(_ name: String) async throws -> ResolvedGatewayServer {
    do { return try await gateway.store.resolved(name, forSettings: true) } catch let failure as GatewayFailure {
      throw ProtocolError(.failed, failure.description)
    }
  }
  router.on(GetMCPGateway.self) { _, caller in
    try local(caller)
    return await gateway.settings(probing: true)
  }
  router.on(SetMCPGatewayEnabled.self) { request, caller in
    try local(caller)
    try await gateway.store.setEnabled(request.isEnabled)
    return await gateway.settings()
  }
  router.on(SaveGatewayServer.self) { request, caller in
    try local(caller)
    try await gateway.store.save(request)
    return await gateway.settings()
  }
  router.on(RemoveGatewayServer.self) { request, caller in
    try local(caller)
    try? await gateway.oauth.signOut(request.name)
    try await gateway.store.remove(request.name)
    return await gateway.settings()
  }
  router.on(StartGatewaySignIn.self) { request, caller in
    // The browser comes back to a listener on this machine.
    try local(caller)
    do {
      return GatewaySignInPage(authorizationURL: try await gateway.oauth.start(try await resolved(request.name)))
    } catch let failure as GatewayFailure {
      throw ProtocolError(.failed, failure.description)
    }
  }
  router.on(FinishGatewaySignIn.self) { request, caller in
    try local(caller)
    do {
      try await gateway.oauth.finish(request.name)
    } catch is CancellationError {
      throw ProtocolError(.failed, "The sign-in to \(request.name) was stopped.")
    } catch {
      throw ProtocolError(.failed, "\(error)")
    }
    return await gateway.settings()
  }
  router.on(CancelGatewaySignIn.self) { request, caller in
    try local(caller)
    await gateway.oauth.cancel(request.name)
    return await gateway.settings()
  }
  router.on(SignOutGatewayServer.self) { request, caller in
    try local(caller)
    try await gateway.oauth.signOut(request.name)
    return await gateway.settings()
  }
}
