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
// - Each request runs the command without a password first; the UI asks for
//   one only when sudo did.
// - When the bots have moved away, the old host records that its engine is
//   left, before it retires the transfer, then removes the engine by itself
//   where sudo asks for no password. Otherwise `ReadBotsEngine` offers the
//   removal until it is done or this machine is the bots' committed host again.
// - The host's engine (as the library names the host) is removed only when
//   the machine itself is being removed. A machine removed from Woven removes
//   its engine where that needs no password; the UI asks its server first,
//   with the password if needed.
// - One change to the engine runs at a time, never beside a transfer, and
//   none once the machine is being removed.

extension BotsHost {
  /// This machine's engine is left for removal after the bots moved away.
  var engineLeftFile: URL { runtimeFolder.appendingPathComponent("engine-left") }

  /// What the engine needs, as `BotsStatus.engineSetup` reports it on the host.
  var engineSetup: BotsEngineSetup? {
    if let engineWork { return BotsEngineSetup(action: engineWork, running: true) }
    return engineNeed.map { BotsEngineSetup(action: $0) }
  }

  func checkEngine() async {
    engineNeed = await engine.needs()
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
  /// for an engine the bots left, or what installing this machine's engine
  /// needs. Nothing needed there means ready for the bots: an engine that
  /// cannot take them fails, with why.
  func readEngine() async throws -> BotsEngineSetup? {
    if let engineWork { return BotsEngineSetup(action: engineWork, running: true) }
    if hostID == thisMachine { return engineSetup }
    if FileManager.default.fileExists(atPath: engineLeftFile.path), await engine.isInstalled() {
      return BotsEngineSetup(action: .remove)
    }
    if let action = await engine.needs() { return BotsEngineSetup(action: action) }
    try await engine.checkReady()
    return nil
  }

  /// `SetUpBotsEngine`. The host's own engine is removed only with the
  /// machine (`removingMachine`); an ordinary removal needs the library to
  /// name another host (or none) and something of the engine to be here, so
  /// a leftover's Remove that arrives after the bots came back is refused.
  func setUpEngine(_ action: BotsEngineSetup.Action, password: String?, removingMachine: Bool) async throws {
    guard !machineGone else { throw ProtocolError(.refused, "This machine is being removed.") }
    guard engineWork == nil else { throw ProtocolError(.busy, "The bots' container engine is already being changed.") }
    guard hold == nil, incoming == nil, outgoing == nil, ending == nil else {
      throw ProtocolError(.busy, "The bots are moving. Try again once they have.")
    }
    // Reserved before anything waits, so nothing else starts beside it.
    engineWork = action
    if action == .remove, !removingMachine {
      // The library's value: right after a start the cached host is not known yet.
      let stored: String?
      do {
        stored = try await library.setting(botsHostSetting)?.value.string.flatMap { $0.isEmpty ? nil : $0 }
      } catch {
        engineWork = nil
        throw ProtocolError(.failed, "This machine could not tell where the bots run, so their engine stays.")
      }
      let present = FileManager.default.fileExists(atPath: engineLeftFile.path) ? true : await engine.isInstalled()
      guard stored != thisMachine, hostID != thisMachine, present else {
        engineWork = nil
        if stored == thisMachine || hostID == thisMachine {
          throw ProtocolError(.refused, "The bots run on this machine, so their container engine stays.")
        }
        return
      }
    }
    try await changeEngine(action, password: password)
  }

  /// Does the work `engineWork` holds, and ends it once the status and the
  /// supervision are settled.
  private func changeEngine(_ action: BotsEngineSetup.Action, password: String?) async throws {
    // Nothing to remove: no sudo, and nothing stops.
    if action == .remove, !(await engine.isInstalled()) {
      engineInUse()
      engineWork = nil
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
    }
    // The command outlived its reply: the caller hears so now, and the work
    // stays reserved until the command has exited.
    if let failure, await engine.busy() {
      Task {
        await engine.settled()
        await finishEngineWork(action, failure: nil, here: here, stopped: stopped)
      }
      throw ProtocolError(failure)
    }
    await finishEngineWork(action, failure: failure, here: here, stopped: stopped)
    if let failure { throw ProtocolError(failure) }
  }

  /// Settles the status and supervision after `action`, then ends the work.
  private func finishEngineWork(_ action: BotsEngineSetup.Action, failure: (any Error)?, here: Bool, stopped: Bool) async {
    // Removed and verified gone: nothing is left to offer.
    let removed = action == .remove && failure == nil ? !(await engine.isInstalled()) : false
    if removed { engineInUse() }
    await checkEngine()
    if removed, here {
      engineWork = nil
      setStatus(localStatus(.failed, message: engine.kind == "mac-vm"
        ? "The bots' VM was removed from this machine." : "The bots' container engine was removed from this machine."))
    } else {
      // Supervision follows the host and any transfer as they are now; the
      // work stays reserved until it does.
      await reconcileHost()
      engineWork = nil
      if here, !stopped, hostID == thisMachine, status.state != .transferring {
        setStatus(localStatus(status.state, transfer: status.transfer))
      }
    }
    publishEngine()
  }

  /// After the bots moved away, before the transfer's record goes: the engine
  /// is left to remove, so a restart still offers it.
  func markEngineLeft() async throws {
    guard await engine.isInstalled() else { return }
    try FileManager.default.createDirectory(at: runtimeFolder, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    try Data().write(to: engineLeftFile, options: .atomic)
  }

  /// Then removes it by itself where sudo asks for no password. Otherwise the
  /// record stays for the person to remove it with theirs.
  func removeEngineLeftBehind() async {
    guard FileManager.default.fileExists(atPath: engineLeftFile.path), engineWork == nil, !machineGone else { return }
    engineWork = .remove
    do {
      try await changeEngine(.remove, password: nil)
    } catch let error as ProtocolError where error.code == .passwordNeeded {
    } catch {
      FileHandle.standardError.write(Data("woven-server: the bots' engine was not removed: \(ProtocolError(error).message)\n".utf8))
    }
  }

  /// This machine was removed from Woven: nothing new starts; once any change
  /// to the engine and any transfer has ended, the bots stop, and their engine
  /// goes where that needs no password. A transfer still running after two
  /// minutes keeps the engine.
  func machineRemoved() async {
    machineGone = true
    let deadline = ContinuousClock.now + .seconds(120)
    // A transfer recovered after a restart holds the bots without a task of its own.
    var moving: Bool { outgoing != nil || incoming != nil || ending != nil || hold != nil }
    while engineWork != nil || moving, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(200))
    }
    let stillMoving = moving
    await stop()
    guard engineWork == nil, !stillMoving else { return }
    engineWork = .remove
    if await engine.isInstalled() {
      try? await engine.perform(.remove, password: nil, resources: resources)
    }
    engineWork = nil
  }
}

func registerBotsEngine(_ router: inout Router, bots: BotsHost) {
  router.on(ReadBotsEngine.self) { _, _ in
    try await bots.readEngine()
  }
  router.on(SetUpBotsEngine.self) { request, _ in
    try await bots.setUpEngine(request.action, password: request.password, removingMachine: request.removingMachine)
    return Done()
  }
}
