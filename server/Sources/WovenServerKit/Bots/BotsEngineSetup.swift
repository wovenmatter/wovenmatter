import Foundation
import WovenProtocol

// Installing, updating and removing the bots' container engine. On Linux
// that runs `bots/engine/bots-engine.py` with sudo; on a Mac only removal
// does anything, deleting the bots' VM.
//
// - On the host, `BotsStatus.engineSetup` says when the engine is missing
//   (the bots cannot start) or differs from the installer this server
//   carries (the bots keep running). Any Linux machine installs its engine
//   when asked, so the bots can be moved there.
// - When the bots have moved away, the old host records that its engine is
//   left, before it retires the transfer, then removes the engine by itself
//   where sudo asks for no password. Otherwise `ReadBotsEngine` offers the
//   removal until it is done or this machine is the bots' committed host again.
// - The current host's engine is removed only when the machine itself is
//   being removed. A machine removed from Woven removes its engine where that
//   needs no password; the UI asks its server first, with the password if needed.
// - One change to the engine runs at a time, and never beside a transfer.

extension BotsHost {
  /// This machine's engine is left for removal after the bots moved away.
  var engineLeftFile: URL { runtimeFolder.appendingPathComponent("engine-left") }

  /// What the engine needs, as `BotsStatus.engineSetup` reports it on the host.
  var engineSetup: BotsEngineSetup? {
    if let engineWork { return BotsEngineSetup(action: engineWork, needsPassword: engineNeedsPassword, running: true) }
    return engineNeed.map { BotsEngineSetup(action: $0, needsPassword: engineNeedsPassword) }
  }

  /// Reads what the engine needs, with the hint whether sudo will ask.
  func checkEngine() async {
    engineNeed = await engine.needs()
    engineNeedsPassword = await passwordHint(for: engineNeed)
  }

  /// Whether sudo is likely to ask for a password for `action`. Read once per
  /// action, since each check is a line in the machine's authentication log,
  /// and set when sudo did ask.
  private func passwordHint(for action: BotsEngineSetup.Action?) async -> Bool {
    guard let action else { return false }
    if let engineHint, engineHint.action == action { return engineHint.needsPassword }
    let needed = await engine.needsPassword()
    engineHint = (action, needed)
    return needed
  }

  /// The status again with what the engine needs now.
  private func publishEngine() {
    guard status.hostMachineID == thisMachine, hostID == thisMachine, status.state != .transferring else { return }
    var updated = status
    updated.engineSetup = engineSetup
    setStatus(updated)
  }

  /// The bots use this engine as their committed host: it is not left for removal.
  func engineInUse() {
    try? FileManager.default.removeItem(at: engineLeftFile)
  }

  /// `ReadBotsEngine`: on the host what its status says; elsewhere `remove`
  /// for an engine the bots left, or what installing this machine's engine needs.
  func readEngine() async -> BotsEngineSetup? {
    if let engineWork { return BotsEngineSetup(action: engineWork, needsPassword: engineNeedsPassword, running: true) }
    if hostID == thisMachine { return engineSetup }
    var action = await engine.needs()
    if FileManager.default.fileExists(atPath: engineLeftFile.path), await engine.isInstalled() { action = .remove }
    guard let action else { return nil }
    return BotsEngineSetup(action: action, needsPassword: await passwordHint(for: action))
  }

  /// `SetUpBotsEngine`. The host's own engine is removed only with the
  /// machine (`removingMachine`); a leftover's Remove that arrives after the
  /// bots came back is refused.
  func setUpEngine(_ action: BotsEngineSetup.Action, password: String?, removingMachine: Bool) async throws {
    guard engineWork == nil else { throw ProtocolError(.busy, "The bots' container engine is already being changed.") }
    guard hold == nil, incoming == nil, outgoing == nil, ending == nil else {
      throw ProtocolError(.busy, "The bots are moving. Try again once they have.")
    }
    if action == .remove, hostID == thisMachine, !removingMachine {
      throw ProtocolError(.refused, "The bots run on this machine, so their container engine stays.")
    }
    // Reserved before anything waits, so nothing else starts beside it.
    engineWork = action
    try await changeEngine(action, password: password)
  }

  /// Does the work `engineWork` holds, and ends it.
  private func changeEngine(_ action: BotsEngineSetup.Action, password: String?) async throws {
    // Nothing to remove: no sudo, and nothing stops.
    if action == .remove, !(await engine.isInstalled()) {
      engineWork = nil
      engineInUse()
      return
    }
    let here = hostID == thisMachine
    // Installing, or updating an engine the bots failed on: they cannot
    // start until it is done, so they wait rather than retry. Removing the
    // host's own engine (the machine is being removed) stops them first.
    let stopped = here && supervisor != nil && (action != .update || status.state == .failed)
    if stopped { await detachFromHost(keepEngine: action != .remove) }
    if here {
      let doing = action == .install ? "Installing" : action == .update ? "Updating" : "Removing"
      setStatus(localStatus(stopped ? .starting : status.state, message: "\(doing) the bots' container engine…",
                            transfer: status.transfer))
    }
    var failure: (any Error)?
    do {
      try await engine.perform(action, password: password, resources: resources)
    } catch {
      failure = error
      if (error as? ProtocolError)?.code == .passwordNeeded { engineHint = (action, true) }
    }
    engineWork = nil
    // Removed and verified gone: nothing is left to offer.
    if action == .remove, failure == nil { engineInUse() }
    await checkEngine()
    if action == .remove, here, failure == nil {
      setStatus(localStatus(.failed, message: engine.kind == "mac-vm"
        ? "The bots' VM was removed from this machine." : "The bots' container engine was removed from this machine."))
    } else {
      // Supervision follows the host and any transfer as they are now.
      await reconcileHost()
      if here, !stopped, hostID == thisMachine, status.state != .transferring {
        setStatus(localStatus(status.state, transfer: status.transfer))
      }
    }
    publishEngine()
    if let failure { throw ProtocolError(failure) }
  }

  /// After the bots moved away, before the transfer's record goes: the engine
  /// is left to remove, so a restart still offers it.
  func markEngineLeft() async {
    guard await engine.isInstalled() else { return }
    try? FileManager.default.createDirectory(at: runtimeFolder, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    try? Data().write(to: engineLeftFile)
  }

  /// Then removes it by itself where sudo asks for no password. Otherwise the
  /// record stays for the person to remove it with theirs.
  func removeEngineLeftBehind() async {
    guard FileManager.default.fileExists(atPath: engineLeftFile.path), engineWork == nil else { return }
    engineWork = .remove
    do {
      try await changeEngine(.remove, password: nil)
    } catch let error as ProtocolError where error.code == .passwordNeeded {
    } catch {
      FileHandle.standardError.write(Data("woven-server: the bots' engine was not removed: \(ProtocolError(error).message)\n".utf8))
    }
  }

  /// This machine was removed from Woven: once any change to the engine has
  /// ended, the bots stop, and their engine goes where that needs no password.
  func machineRemoved() async {
    while engineWork != nil { try? await Task.sleep(for: .milliseconds(200)) }
    engineWork = .remove
    await stop()
    if await engine.isInstalled() {
      try? await engine.perform(.remove, password: nil, resources: resources)
    }
    engineWork = nil
  }
}

func registerBotsEngine(_ router: inout Router, bots: BotsHost) {
  router.on(ReadBotsEngine.self) { _, _ in
    await bots.readEngine()
  }
  router.on(SetUpBotsEngine.self) { request, _ in
    try await bots.setUpEngine(request.action, password: request.password, removingMachine: request.removingMachine)
    return Done()
  }
}
