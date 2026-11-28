import Foundation
import WovenProtocol

// Installing, updating and removing the bots' container engine. On Linux
// that runs `bots/engine/bots-engine.py` with sudo; on a Mac only removal
// does anything, deleting the bots' VM.
//
// - On the host, `BotsStatus.engineSetup` says when the engine is missing
//   (the bots cannot start) or differs from the installer this server
//   carries (the bots keep running). Install stops the supervisor's retries
//   while it runs and starts the bots once it is done.
// - When the bots have moved away, the old host removes its engine as the
//   last step, by itself where sudo asks for no password. Otherwise it keeps
//   a record, `bots-runtime/engine-left`, and `ReadBotsEngine` offers the
//   removal until it is done or the bots use the engine again.
// - A machine removed from Woven removes its engine where that needs no
//   password; the UI asks its server first, with the password if needed.

extension BotsHost {
  /// This machine's engine is left for removal after the bots moved away.
  var engineLeftFile: URL { runtimeFolder.appendingPathComponent("engine-left") }

  /// What the engine needs, as `BotsStatus.engineSetup` reports it on the host.
  var engineSetup: BotsEngineSetup? {
    if let engineWork { return BotsEngineSetup(action: engineWork, needsPassword: engineNeedsPassword, running: true) }
    return engineNeed.map { BotsEngineSetup(action: $0, needsPassword: engineNeedsPassword) }
  }

  /// Reads what the engine needs. Whether sudo asks for a password is read
  /// again only when that changed: each check is a line in the machine's
  /// authentication log.
  func checkEngine() async {
    let need = await engine.needs()
    if need != engineNeed { engineNeedsPassword = need == nil ? false : await engine.needsPassword() }
    engineNeed = need
  }

  /// The status again with what the engine needs now.
  private func publishEngine() {
    guard status.hostMachineID == thisMachine, hostID == thisMachine, status.state != .transferring else { return }
    var updated = status
    updated.engineSetup = engineSetup
    setStatus(updated)
  }

  /// `ReadBotsEngine`.
  func readEngine() async -> BotsEngineSetup? {
    if hostID == thisMachine { return engineSetup }
    if let engineWork { return BotsEngineSetup(action: engineWork, needsPassword: engineNeedsPassword, running: true) }
    guard FileManager.default.fileExists(atPath: engineLeftFile.path), await engine.isInstalled() else { return nil }
    engineNeedsPassword = await engine.needsPassword()
    return BotsEngineSetup(action: .remove, needsPassword: engineNeedsPassword)
  }

  /// `SetUpBotsEngine`. A password problem is reported before anything stops.
  func setUpEngine(_ action: BotsEngineSetup.Action, password: String?) async throws {
    guard hold == nil, incoming == nil, outgoing == nil, ending == nil else {
      throw ProtocolError(.busy, "The bots are moving. Try again once they have.")
    }
    if action != .remove, hostID != thisMachine {
      throw ProtocolError(.notOwner, "This machine does not run the bots.", machineID: hostID)
    }
    try await changeEngine(action, password: password)
  }

  private func changeEngine(_ action: BotsEngineSetup.Action, password: String?) async throws {
    guard engineWork == nil else { throw ProtocolError(.busy, "The bots' container engine is already being changed.") }
    try await engine.authorize(password)
    guard engineWork == nil else { throw ProtocolError(.busy, "The bots' container engine is already being changed.") }
    engineWork = action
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
    let failure: (any Error)?
    do {
      try await engine.perform(action, password: password, resources: resources)
      failure = nil
    } catch {
      failure = error
    }
    engineWork = nil
    if action == .remove, failure == nil { try? FileManager.default.removeItem(at: engineLeftFile) }
    await checkEngine()
    if stopped, action != .remove || failure != nil {
      if hostID == thisMachine, supervisor == nil { attachToHost() }
    } else if stopped {
      setStatus(localStatus(.failed, message: engine.kind == "mac-vm"
        ? "The bots' VM was removed from this machine." : "The bots' container engine was removed from this machine."))
    } else if here {
      // An update keeps the bots running: the state stays, its note goes,
      // and a failure is the request's to report.
      setStatus(localStatus(status.state, transfer: status.transfer))
    }
    publishEngine()
    if let failure { throw ProtocolError(failure) }
  }

  /// After the bots moved away: their engine goes too, by itself where sudo
  /// asks for no password. Otherwise the record stays for the person to
  /// remove it with theirs.
  func removeEngineLeftBehind() async {
    guard await engine.isInstalled() else { return }
    try? FileManager.default.createDirectory(at: runtimeFolder, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    try? Data().write(to: engineLeftFile)
    do {
      try await changeEngine(.remove, password: nil)
    } catch let error as ProtocolError where error.code == .passwordNeeded {
    } catch {
      FileHandle.standardError.write(Data("woven-server: the bots' engine was not removed: \(ProtocolError(error).message)\n".utf8))
    }
  }

  /// This machine was removed from Woven: the bots stop, and their engine
  /// goes where that needs no password.
  func machineRemoved() async {
    await stop()
    guard await engine.isInstalled(), !(await engine.needsPassword()) else { return }
    try? await engine.perform(.remove, password: nil, resources: resources)
  }
}

func registerBotsEngine(_ router: inout Router, bots: BotsHost) {
  router.on(ReadBotsEngine.self) { _, _ in
    await bots.readEngine()
  }
  router.on(SetUpBotsEngine.self) { request, _ in
    try await bots.setUpEngine(request.action, password: request.password)
    return Done()
  }
}
