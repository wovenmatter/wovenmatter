import Foundation
import Synchronization
import WovenLibrary
import WovenProtocol

/// Creating cloud workspaces, the boat API key they are made with, and the
/// passes this Mac's UI connects to them with. Only the UI on this machine may
/// ask: a peer (a cloud workspace among them) could otherwise spend the
/// person's boat account or take passes. `network` and `reverse` are nil where
/// this server links to no cloud workspace (Linux, and tests without a dialer);
/// `install` is nil where it carries no Linux release.
func registerCloud(_ router: inout Router, library: Library, peers: PeerSync, secrets: Secrets, creates: CloudCreates,
                   network: CloudLinkNetwork?, reverse: CloudLinkReverse?, install: LinuxInstall?) {
  router.on(CloudAccount.self) { _, caller in
    try onlyThisMachinesUI(caller)
    return CloudAccountStatus(hasBoatAPIKey: try await secrets.boatAPIKey() != nil)
  }

  router.on(SetBoatAPIKey.self) { request, caller in
    try onlyThisMachinesUI(caller)
    let key = request.key?.trimmingCharacters(in: .whitespacesAndNewlines)
    try await secrets.setBoatAPIKey(key?.isEmpty == false ? key : nil)
    return Done()
  }

  router.on(CloudLinkTicket.self) { request, caller in
    try onlyThisMachinesUI(caller)
    guard let network else { throw ProtocolError(.failed, "This machine links to no cloud workspace.") }
    guard let placement = try await library.cloudPlacement(of: request.machineID) else {
      throw ProtocolError(.notFound, "\(request.machineID) is not a cloud workspace.")
    }
    return try await network.pass(for: placement.sandbox)
  }

  router.subscription(CreateCloudWorkspace.self) { request, caller in
    try onlyThisMachinesUI(caller)
    guard let install, let reverse else { throw ProtocolError(.failed, "This machine cannot create cloud workspaces.") }
    guard let plan = CloudPlan.named(request.plan) else { throw ProtocolError(.badRequest, "\(request.plan) is not a plan.") }
    guard creates.begin() else {
      throw ProtocolError(.busy, "A cloud workspace is already being created, or an earlier one cleaned up.")
    }
    let apiKey: String
    do {
      // An earlier create cut short is settled first, with the key it was
      // made with, before a new key replaces it.
      let left = await settlePendingCreate(secrets: secrets, library: library)
      if let given = request.boatAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines), !given.isEmpty {
        try await secrets.setBoatAPIKey(given)
      }
      if let left { throw ProtocolError(.failed, "An earlier cloud workspace could not be cleaned up. " + left) }
      guard let saved = try await secrets.boatAPIKey() else { throw ProtocolError(.failed, "Add a boat API key first.") }
      apiKey = saved
    } catch {
      creates.end()
      throw error
    }
    let name = request.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Cloud \(plan.name)"
    let (events, continuation) = AsyncThrowingStream<InstallEvent, any Error>.makeStream()
    let reached = Mutex(-1)
    @Sendable func stage(_ stage: InstallStage) {
      let index = InstallStage.allCases.firstIndex(of: stage)!
      let forward = reached.withLock { last in
        guard index > last else { return false }
        last = index
        return true
      }
      if forward { continuation.yield(.stage(stage)) }
    }
    // Not the subscription's task: creating goes on to the end when its
    // subscriber leaves, which only stops the events.
    Task {
      defer { creates.end() }
      let boat = BoatClient(apiKey: apiKey)
      var pending = Secrets.PendingCloudCreate(idempotencyKey: UUID().uuidString, plan: plan.id, name: name, askedAt: Date(),
                                               keyID: Secrets.boatKeyID(of: apiKey))
      // boat may have made a machine whose reply never arrived.
      var unanswered = false
      let end: InstallEvent
      do {
        // Kept before boat is asked, so a create cut short is cleaned up at the next start.
        try await secrets.setPendingCloudCreate(pending)
        stage(.provisioning)
        let sandbox = try await createSandbox(boat, pending, unanswered: &unanswered)
        pending.sandbox = sandbox.id
        try await secrets.setPendingCloudCreate(pending)
        try await boat.waitUntilRunning(sandbox.id)
        let published = try await boat.publish(sandbox.id, port: wovenPort, title: "Woven Matter")
        // Saved before the install, so this Mac (and every other) can reach it
        // as soon as its server runs.
        let link = Secrets.CloudLink(url: try webSocketAddress(published), key: randomKey())
        try await secrets.setCloudLink(link, of: sandbox.id)
        // The key goes up as a file, never in a command, which boat records.
        let keyFile = "/home/user/.woven-link-\(UUID().uuidString.lowercased()).key"
        try await boat.upload(sandbox.id, data: Data((link.key.base64EncodedString() + "\n").utf8), to: keyFile)
        let target = LinuxInstall.Target(host: sandbox.id, user: nil,
                                         cloud: LinuxInstall.CloudRoute(plan: plan.id, sandbox: sandbox.id, apiKey: apiKey))
        let machineID = try await install.install(on: target, environment: ["WOVEN_LINK_KEY_FILE": keyFile], progress: stage)
        stage(.connecting)
        await reverse.nudge()
        // The new server writes its plan and boat machine onto its own row at
        // start, so the row arrives with it.
        let deadline = ContinuousClock.now + .seconds(180)
        while true {
          if await peers.isOnline(machineID), try await library.cloudPlacement(of: machineID)?.sandbox == sandbox.id { break }
          guard ContinuousClock.now < deadline else {
            // What its server said, before it is deleted with its machine.
            let log = (try? await install.log(on: target)).map(lastLines) ?? ""
            if try await library.machine(machineID) != nil { try? await library.removeMachine(machineID) }
            throw CreateFailure(message: "The workspace's server started but never answered this Mac over its link, so it was deleted."
                                  + (log.isEmpty ? "" : " Its log ended:\n" + log))
          }
          await peers.retryNow()
          try await Task.sleep(for: .seconds(1))
        }
        // Joined: from here nothing deletes it. A record left by a failed
        // write is cleared at the next start, which finds the workspace's row.
        try? await secrets.setPendingCloudCreate(nil)
        _ = try? await library.renameMachine(machineID, to: name)
        end = .finished(machineID: machineID)
      } catch {
        // Nothing half-made is left running up the boat bill.
        let left = await abandon(pending, boat: boat, secrets: secrets, mayHaveMade: unanswered)
        end = .failed(message: describe(error) + (left.map { " " + $0 } ?? ""))
      }
      continuation.yield(end)
      continuation.finish()
    }
    return (Done(), events)
  }
}

/// One cloud workspace created at a time on this Mac, and a create cut short
/// (the server quit, the Mac slept) cleaned up when its server next starts.
final class CloudCreates: Sendable {
  private let busy = Mutex(false)

  /// Takes the one turn; false while a create or a cleanup has it.
  func begin() -> Bool {
    busy.withLock { busy in
      defer { busy = true }
      return !busy
    }
  }

  func end() {
    busy.withLock { $0 = false }
  }

  /// At start: settles a create record left from before. Skipped when a
  /// create already has the turn: the record is then that create's own.
  func finishInterrupted(secrets: Secrets, library: Library) async {
    guard begin() else { return }
    defer { end() }
    if let left = await settlePendingCreate(secrets: secrets, library: library) {
      FileHandle.standardError.write(Data("woven-server: \(left)\n".utf8))
    }
  }
}

/// Settles a create record left from before: cleared when its workspace
/// joined, so a joined workspace is never deleted; otherwise its boat machine
/// is deleted, only ever with the key it was made with. Returns what is left
/// for the person to do, or nil once settled.
func settlePendingCreate(secrets: Secrets, library: Library) async -> String? {
  guard let pending = try? await secrets.pendingCloudCreate() else { return nil }
  if let sandbox = pending.sandbox, let machines = try? await library.machines() {
    for machine in machines where (try? await library.cloudPlacement(of: machine.id))?.sandbox == sandbox {
      try? await secrets.setPendingCloudCreate(nil)
      return nil
    }
  }
  guard let apiKey = try? await secrets.boatAPIKey(), Secrets.boatKeyID(of: apiKey) == pending.keyID else {
    try? await secrets.setPendingCloudCreate(nil)
    let what = pending.sandbox.map { "boat machine \($0)" } ?? "any boat machine named \"\(pending.name)\""
    return "Delete \(what) in boat's dashboard: this Mac no longer has the boat API key it was made with."
  }
  // Cut short, it may have been made with no reply yet.
  return await abandon(pending, boat: BoatClient(apiKey: apiKey), secrets: secrets, mayHaveMade: true)
}

/// Asks boat for a machine of the plan's size. A reply lost on the way is
/// asked for once more with the same idempotency key, which gets the same
/// machine rather than a second one. `unanswered` is set once a reply is
/// lost: boat may then have made the machine, whatever the retry says.
private func createSandbox(_ boat: BoatClient, _ pending: Secrets.PendingCloudCreate,
                           unanswered: inout Bool) async throws -> BoatClient.Sandbox {
  guard let plan = CloudPlan.named(pending.plan) else { throw ProtocolError(.badRequest, "\(pending.plan) is not a plan.") }
  func create() async throws -> BoatClient.Sandbox {
    try await boat.create(type: plan.boatType, name: pending.name,
                          labels: [BoatClient.workspaceLabel.0: BoatClient.workspaceLabel.1, "woven-plan": plan.id],
                          idempotencyKey: pending.idempotencyKey)
  }
  do {
    return try await create()
  } catch let failure as BoatClient.Failure where failure.isTransient {
    unanswered = true
    try await Task.sleep(for: .seconds(3))
    return try await create()
  }
}

/// boat keeps an idempotency key for a day; past that, asking again would
/// make a second machine rather than name the first.
private let idempotencyWindow: TimeInterval = 23 * 3600

/// Deletes what a create that failed made, and forgets it. `mayHaveMade`:
/// boat may have made a machine whose id never arrived, which the same
/// idempotency key names. The record is kept while anything may still be
/// billing, so the next create or start tries again. Returns what is left
/// for the person to do, or nil once nothing is.
private func abandon(_ pending: Secrets.PendingCloudCreate, boat: BoatClient, secrets: Secrets, mayHaveMade: Bool) async -> String? {
  var pending = pending
  if pending.sandbox == nil {
    guard mayHaveMade else {
      try? await secrets.setPendingCloudCreate(nil)
      return nil
    }
    guard Date().timeIntervalSince(pending.askedAt) < idempotencyWindow else {
      try? await secrets.setPendingCloudCreate(nil)
      return "boat may have made a machine named \"\(pending.name)\" that this Mac never heard back about; check boat's dashboard."
    }
    var lost = false
    do {
      pending.sandbox = try await createSandbox(boat, pending, unanswered: &lost).id
      try? await secrets.setPendingCloudCreate(pending)
    } catch {
      guard !lost else {
        return "boat did not confirm whether it made a machine named \"\(pending.name)\"; this Mac asks again before its next cloud workspace and when it restarts."
      }
      // A definite refusal: nothing was made.
      try? await secrets.setPendingCloudCreate(nil)
      return nil
    }
  }
  guard let sandbox = pending.sandbox else { return nil }
  do {
    try await boat.delete(sandbox)
  } catch {
    return "Its boat machine \(sandbox) could not be deleted (\(describe(error))); this Mac tries again before its next cloud workspace and when it restarts, or delete it in boat's dashboard."
  }
  try? await secrets.setCloudLink(nil, of: sandbox)
  try? await secrets.setPendingCloudCreate(nil)
  return nil
}

private struct CreateFailure: Error {
  let message: String
}

private func lastLines(_ text: String) -> String {
  text.split(separator: "\n", omittingEmptySubsequences: false).suffix(15).joined(separator: "\n")
    .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// How this Mac reaches a cloud workspace's machine through boat, with the
/// boat API key it keeps: for update, start and stop, the log and removal.
/// nil for a machine that is not a cloud workspace. Only asked from this Mac
/// itself: another machine, the workspace among them, never makes this Mac
/// use its boat key.
func cloudTarget(of machine: Machine, library: Library, secrets: Secrets, caller: Caller) async throws -> LinuxInstall.Target? {
  guard let placement = try await library.cloudPlacement(of: machine.id) else { return nil }
  guard case .local = caller.origin else {
    throw ProtocolError(.refused, "\(machine.name) is a cloud workspace, managed only from a Mac that holds its boat API key.")
  }
  guard let apiKey = try await secrets.boatAPIKey() else {
    throw ProtocolError(.failed, "\(machine.name) is a cloud workspace, and this Mac has no boat API key to reach it with. "
                          + "Add it in Settings, Workspaces.")
  }
  return LinuxInstall.Target(host: placement.sandbox, user: nil, machineID: machine.id,
                             cloud: LinuxInstall.CloudRoute(plan: placement.plan, sandbox: placement.sandbox, apiKey: apiKey))
}

/// Deletes a cloud workspace's boat machine, its disk with it. Only a
/// machine boat labels as a workspace's, and, while it runs, only once the
/// server there is that machine: its row names the boat machine, and a row
/// can be written by any machine, so the row alone never decides what is deleted.
func deleteCloudWorkspace(_ target: LinuxInstall.Target, install: LinuxInstall?) async throws {
  guard let cloud = target.cloud else { return }
  let boat = BoatClient(apiKey: cloud.apiKey)
  do {
    let sandbox: BoatClient.Sandbox
    do {
      sandbox = try await boat.sandbox(cloud.sandbox)
    } catch let failure as BoatClient.Failure where failure.status == 404 {
      return
    }
    guard sandbox.isWorkspace else {
      throw ProtocolError(.refused, "boat machine \(cloud.sandbox) is not a Woven Matter cloud workspace, so it was not deleted.")
    }
    if sandbox.isRunning, let install {
      // Fails unless the server there is this machine.
      _ = try await install.shell(target, script: "true")
    }
    try await boat.delete(cloud.sandbox)
  } catch let failure as BoatClient.Failure {
    throw ProtocolError(.failed, failure.description)
  } catch let failure as LinuxInstall.Failure {
    throw ProtocolError(.failed, failure.description)
  }
}

/// Starts a cloud workspace's boat machine again when boat has stopped it,
/// and waits for it, so its server can be started.
func resumeCloudWorkspace(_ target: LinuxInstall.Target) async throws {
  guard let cloud = target.cloud else { return }
  let boat = BoatClient(apiKey: cloud.apiKey)
  do {
    guard try await boat.sandbox(cloud.sandbox).isStopped else { return }
    try await boat.resume(cloud.sandbox)
    try await boat.waitUntilRunning(cloud.sandbox)
  } catch let failure as BoatClient.Failure {
    throw ProtocolError(.failed, failure.description)
  }
}

private func onlyThisMachinesUI(_ caller: Caller) throws {
  guard case .local = caller.origin, caller.hello.role == .ui else {
    throw ProtocolError(.refused, "Only the UI on this Mac manages its cloud workspaces.")
  }
}

/// boat's `https://` address for the link port, as the `wss://` one it is dialed at.
private func webSocketAddress(_ published: URL) throws -> String {
  guard var parts = URLComponents(url: published, resolvingAgainstBaseURL: false), parts.scheme == "https" else {
    throw ProtocolError(.failed, "boat gave the link an address that is not HTTPS.")
  }
  parts.scheme = "wss"
  if parts.path.isEmpty { parts.path = "/" }
  guard let text = parts.string else { throw ProtocolError(.failed, "boat gave the link an unusable address.") }
  return text
}

/// A new link key: 32 random bytes.
private func randomKey() -> Data {
  var generator = SystemRandomNumberGenerator()
  return Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) })
}

private func describe(_ error: any Error) -> String {
  switch error {
  case let failure as LinuxInstall.Failure: failure.description
  case let failure as BoatClient.Failure: failure.description
  case let failure as ProtocolError: failure.message
  case let failure as CreateFailure: failure.message
  default: "\(error)"
  }
}
