import Foundation
import WovenLibrary
import WovenProtocol

// Moving one channel: its machine's server moves it to another machine's
// server, over their server-to-server connection. Each side is one state
// machine; each step below is taken in one place, on the `ChannelsHost` actor,
// and kept in a marker file so a restart ends the move in one of two states:
// the channel on the machine it was on, or on the new one.
//
// The machine it is on (`OutgoingStep`):
//  sending     The channel is stopped in the runtime (its running turns are
//              interrupted; Pi Durable picks its work up again wherever it
//              starts next). Its rows are written out with its folder as an
//              archive into `D/channels-transfer`; the target is told every file
//              with its size and digest, and what its library must hold; the
//              files are sent in pieces.
//  started     The target was asked to start the channel. While it works, this
//              machine asks it every `heartbeat` how it stands.
//  committing  The target was asked to take the channel. Only its answer (or
//              the channel's machine arriving by sync) decides what follows.
//  removing    The target holds the channel. This machine removes its copy,
//              its folder and the chats it saved.
//
// The target (`IncomingMove.Phase`):
//  receiving   Files arrive in `D/channels-incoming`.
//  installing  Every digest checked, the channel's usage place taken over, the
//              runtime started if it was not, the channel read in and started,
//              and the library filled until it holds every chat.
//  confirmed   It holds everything and waits for the commit.
//  committing  It writes itself as the channel's machine. From here nothing
//              gives the move back.
//
// Giving back: before `committing`, the target removes the channel when the
// machine it came from says so, when it has heard nothing of the move for
// `targetSilence`, or when it restarts. The machine it came from starts the
// channel again once the target has answered that it gave the move back, or,
// when it cannot reach the target, once `targetSilence` plus `stopMargin` have
// passed since it last asked the target anything other than to give back.
//
// A channel that a marker holds is not opened when the runtime starts
// (`ChannelsRuntimeConfig.suspended`), so a restart never runs it on both machines.

/// A move this machine receives.
struct IncomingMove: Sendable {
  enum Phase: Sendable {
    case receiving, installing, confirmed, committing
  }

  var id: String
  var channelID: String
  var source: String
  var files: [ChannelsTransferFile]
  var expected: ChannelsTransferExpected
  var phase = Phase.receiving
  /// When the machine it comes from last asked anything of this move.
  var lastHeard = ContinuousClock.now
  /// The install, once the machine it comes from asked for it.
  var work: Task<Void, any Error>?
  /// The channel was read into the runtime here.
  var imported = false
}

/// The steps of the machine a channel moves from.
enum OutgoingStep: String, Codable {
  case sending, started, committing, removing
}

/// The target's steps, as far as a restart needs them.
enum IncomingStep: String, Codable {
  case receiving, installed
  /// Given back, whatever the library says: what is left of it here is still to be removed.
  case gaveBack
}

/// A side's step, kept in a file so a restart knows how a move ended.
struct MoveMarker<Step: Codable & Sendable>: Codable, Sendable {
  var id: String
  var channelID: String
  /// The other machine.
  var machineID: String
  var step: Step
}

extension ChannelsHost {
  // MARK: Time limits

  /// A target that hears nothing of its move for this long gives it back.
  static let targetSilence = Duration.seconds(60)
  /// What the target may take to remove the channel once it has given up.
  static let stopMargin = Duration.seconds(30)
  /// How often the machine a channel moves from asks the target how it stands while it starts there.
  static let heartbeat = Duration.seconds(5)
  /// The longest one call waits for its reply.
  static let callLimit = Duration.seconds(30)
  /// How long the target has to read the channel in, start it, and hold every chat.
  static let installLimit = Duration.seconds(15 * 60)
  static let pieceSize = 4 << 20

  // MARK: Files

  var outgoingFolder: URL { dataFolder.appendingPathComponent("channels-transfer", isDirectory: true) }
  var incomingFolder: URL { dataFolder.appendingPathComponent("channels-incoming", isDirectory: true) }
  var outgoingMarker: URL { runtimeFolder.appendingPathComponent("move-out.json") }
  var incomingMarker: URL { runtimeFolder.appendingPathComponent("move-in.json") }
  /// The last move this machine committed to as the target.
  private var committedFile: URL { runtimeFolder.appendingPathComponent("move-committed") }

  private func writeMarker<Step: Codable & Sendable>(_ marker: MoveMarker<Step>, to url: URL) throws {
    try FileManager.default.createDirectory(at: runtimeFolder, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(marker).write(to: url, options: .atomic)
  }

  func readMarker<Step: Codable & Sendable>(_ url: URL, as _: Step.Type) -> MoveMarker<Step>? {
    (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(MoveMarker<Step>.self, from: $0) }
  }

  /// The channels a move holds out of the runtime: not opened when it starts.
  var heldChannels: [String] {
    var held: [String] = []
    if let marker = readMarker(outgoingMarker, as: OutgoingStep.self) { held.append(marker.channelID) }
    if let marker = readMarker(incomingMarker, as: IncomingStep.self), !committed(marker.id) { held.append(marker.channelID) }
    return held
  }

  private func step(_ id: String, _ channelID: String, _ target: String, _ step: OutgoingStep) throws {
    try writeMarker(MoveMarker(id: id, channelID: channelID, machineID: target, step: step), to: outgoingMarker)
  }

  private func committed(_ id: String) -> Bool {
    (try? String(contentsOf: committedFile, encoding: .utf8)) == id
  }

  /// Until what earlier releases saved is converted, this machine cannot tell
  /// what it holds of a move, so it answers nothing about one. Not `.busy`:
  /// that tells the source it has begun to take the channel.
  private func answerableAfterConversion() throws {
    if let unconverted { throw ProtocolError(.failed, unconverted) }
  }

  func remove(_ url: URL) {
    try? FileManager.default.removeItem(at: url)
  }

  private func freshFolder(_ url: URL) throws {
    remove(url)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

  func name(of machineID: String) async -> String {
    (try? await library.machine(machineID))?.name ?? machineID
  }

  private var moveBusy: Bool {
    outgoing != nil || incoming != nil || ending != nil
      || readMarker(outgoingMarker, as: OutgoingStep.self) != nil || readMarker(incomingMarker, as: IncomingStep.self) != nil
  }

  // MARK: The machine the channel is on

  /// `MoveChannel`: moves `channelID` to `target` and returns once it runs
  /// there. The move goes on if the caller goes away.
  func move(_ channelID: String, to target: String) async throws {
    guard !machineGone else { throw ProtocolError(.busy, "This machine is being removed.") }
    let host = try await library.channelHost(channelID)
    guard host == thisMachine, isRunning else {
      throw ProtocolError(.notOwner, "This machine does not run that channel.", machineID: host)
    }
    guard target != thisMachine, let machine = try await library.machine(target), !machine.platform.isDevice else {
      throw ProtocolError(.badRequest, "Choose another of your machines.")
    }
    endLeftIncoming()
    guard !moveBusy else { throw ProtocolError(.busy, "A channel is moving on this machine. Try again shortly.") }
    if let unconverted { throw ProtocolError(.failed, unconverted) }
    guard let client = await peers.client(for: target) else {
      throw ProtocolError(.ownerUnreachable, "\(machine.name) is not reachable.", machineID: target)
    }
    // Checked again with nothing waited on until `outgoing` is set.
    guard !machineGone, !moveBusy else { throw ProtocolError(.busy, "A channel is moving on this machine. Try again shortly.") }
    let id = UUID().uuidString.lowercased()
    let work = Task { try await self.sendChannel(id, channelID, to: target, client: client) }
    outgoing = work
    defer { outgoing = nil }
    try await work.value
  }

  private func progress(_ channelID: String, _ target: String, _ phase: ChannelsTransferPhase, sent: Int64? = nil,
                        total: Int64? = nil, message: String? = nil) {
    moving = ChannelsTransferProgress(channelID: channelID, targetMachineID: target, phase: phase, bytesSent: sent, bytesTotal: total,
                                  message: message)
  }

  /// Before asking the target anything but to give back.
  private func asking() {
    lastAsked = .now
  }

  private func sendChannel(_ id: String, _ channelID: String, to target: String, client: Client) async throws {
    try step(id, channelID, target, .sending)
    progress(channelID, target, .stopping)
    var started = false
    do {
      _ = try await runtimeCall(.object(["type": .string("channels.suspend"), "channelId": .string(channelID)]))
      progress(channelID, target, .exporting)
      try freshFolder(outgoingFolder)
      _ = try await runtimeCall(.object(["type": .string("channels.export"), "channelId": .string(channelID),
                                         "dir": .string(outgoingFolder.path)]))
      // The channel is stopped: its part of the store is read to its end, and the
      // target counts only what lies after it.
      let place = await usage.channelPlace(prefix: Self.prefix(channelID))
      let expected = try await library.channelsTransferExpected(channelID)
      let files = try Self.listFiles(in: outgoingFolder)
      let total = files.reduce(0) { $0 + $1.size }
      progress(channelID, target, .copying, sent: 0, total: total)
      asking()
      _ = try await client.call(ReceiveChannels(transferID: id, channelID: channelID, files: files, expected: expected, usagePlace: place),
                                timeout: Self.callLimit)
      var sent: Int64 = 0
      for file in files {
        let handle = try FileHandle(forReadingFrom: outgoingFolder.appendingPathComponent(file.path))
        defer { try? handle.close() }
        var offset: Int64 = 0
        repeat {
          let data = try handle.read(upToCount: Self.pieceSize) ?? Data()
          asking()
          _ = try await client.call(ReceiveChannelsPiece(transferID: id, path: file.path, offset: offset, data: data),
                                    timeout: Self.callLimit)
          offset += Int64(data.count)
          sent += Int64(data.count)
          progress(channelID, target, .copying, sent: sent, total: total)
          if data.isEmpty { break }
        } while offset < file.size
      }
      progress(channelID, target, .starting)
      try step(id, channelID, target, .started)
      started = true
      try await startThere(id, client: client)
    } catch {
      if await giveUp(id, channelID, target: target, started: started) { return }
      throw error
    }
    try step(id, channelID, target, .committing)
    let committed: Bool
    do {
      asking()
      _ = try await client.call(await commit(id, channelID), timeout: Self.callLimit)
      committed = true
    } catch let refused as ProtocolError {
      // It answered: it does not hold the channel, and gives the move back.
      if await giveUp(id, channelID, target: target, started: true) { return }
      throw refused
    } catch {
      committed = await outcome(id, channelID, target: target)
    }
    guard committed else {
      if await giveUp(id, channelID, target: target, started: true) { return }
      throw ProtocolError(.failed, "The connection to \(await name(of: target)) was lost. The channel runs here again.")
    }
    await removeCopy(id, channelID, target: target)
  }

  /// The commit, with what the target may not know yet of the channel's timers, in no more rows than
  /// one piece of a file holds.
  func commit(_ id: String, _ channelID: String) async -> CommitReceivedChannels {
    CommitReceivedChannels(transferID: id, timers: try? await library.channelTimersToMove(channelID, size: Self.pieceSize))
  }

  /// Asks the target to start the channel, and asks how it stands every
  /// `heartbeat` meanwhile so it knows this machine still waits.
  private func startThere(_ id: String, client: Client) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        await self.asking()
        _ = try await client.call(StartReceivedChannels(transferID: id), timeout: Self.installLimit + Self.callLimit)
      }
      group.addTask {
        while true {
          try await Task.sleep(for: Self.heartbeat)
          await self.asking()
          _ = try? await client.call(ReceivedChannelsState(transferID: id), timeout: Self.heartbeat)
        }
      }
      try await group.next()
      group.cancelAll()
    }
  }

  /// A channel's table prefix in the runtime's database.
  static func prefix(_ channelID: String) -> String { "channel_" + channelID.replacingOccurrences(of: "-", with: "") + "_" }

  /// Every regular file directly in `folder`, with its size and digest.
  static func listFiles(in folder: URL) throws -> [ChannelsTransferFile] {
    try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
      .compactMap { url -> ChannelsTransferFile? in
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { return nil }
        return ChannelsTransferFile(path: url.lastPathComponent, size: Int64(values.fileSize ?? 0), digest: try Library.digest(ofFile: url))
      }
      .sorted { $0.path < $1.path }
  }

  /// The commit's reply was lost: asks the target until it says whether it
  /// holds the channel, or the channel's machine arrives here. Never guesses.
  private func outcome(_ id: String, _ channelID: String, target: String) async -> Bool {
    while true {
      if (try? await library.channelHost(channelID)) == target { return true }
      if let client = await peers.client(for: target) {
        asking()
        switch try? await client.call(ReceivedChannelsState(transferID: id), timeout: Self.callLimit) {
        case .committed?: return true
        case ReceivedChannelsOutcome.none?: return false
        case .pending?:
          asking()
          do {
            _ = try await client.call(await commit(id, channelID), timeout: Self.callLimit)
            return true
          } catch let refused as ProtocolError where refused.code == .notFound {
            // It answered: it does not hold the channel.
            return false
          } catch {}
        case nil: break
        }
      }
      progress(channelID, target, .starting, message: "Waiting for \(await name(of: target)) to answer.")
      try? await Task.sleep(for: .seconds(2))
    }
  }

  /// Before the switch: the target gives back what it started, then the
  /// channel starts here again. Returns true when the target turned out to
  /// hold it after all (this machine then removed its copy).
  private func giveUp(_ id: String, _ channelID: String, target: String, started: Bool) async -> Bool {
    // Once the target cannot have heard anything but "give back" for this
    // long, it has removed the channel by its own rule.
    let quiet = lastAsked + Self.targetSilence + Self.stopMargin
    while true {
      if let client = await peers.client(for: target) {
        do {
          _ = try await client.call(AbortReceivedChannels(transferID: id), timeout: Self.callLimit)
          break
        } catch let refused as ProtocolError where refused.code == .busy {
          // It has begun to take the channel: only its answer decides.
          if await outcome(id, channelID, target: target) {
            await removeCopy(id, channelID, target: target)
            return true
          }
          break
        } catch {}
      }
      // A target that never started the channel cleans up by itself.
      guard started, ContinuousClock.now < quiet else { break }
      progress(channelID, target, .starting, message: "Waiting for \(await name(of: target)) to stop the channel.")
      try? await Task.sleep(for: .seconds(2))
    }
    remove(outgoingFolder)
    remove(outgoingMarker)
    moving = nil
    // After a restart the runtime may still be starting, with the channel held by its config.
    try? await ensureRunning()
    _ = try? await runtimeCall(.object(["type": .string("channels.resume"), "channelId": .string(channelID)]))
    await channelsChanged?()
    return false
  }

  /// After the switch: this machine removes its copy: the chats it saved
  /// first, so the runtime never finds a saved channel it no longer holds.
  func removeCopy(_ id: String, _ channelID: String, target: String) async {
    try? step(id, channelID, target, .removing)
    // The value the target wrote, written here too so it holds at once.
    try? await library.setChannelHost(channelID, target)
    progress(channelID, target, .removing)
    try? await library.removeChannelChats(channelID)
    let removed: Bool
    do {
      try await ensureRunning()
      _ = try await runtimeCall(.object(["type": .string("channels.remove"), "channelId": .string(channelID)]))
      removed = true
    } catch {
      // The marker stays: the next start removes it, and keeps it closed until then.
      removed = false
    }
    tenure.end(channelID)
    remove(outgoingFolder)
    moving = nil
    guard removed else { return }
    remove(outgoingMarker)
  }

  // MARK: The target

  /// Where the machine a channel came from had read its usage to, kept with what was received.
  static let usagePlaceFile = "usage-place"

  /// `ReceiveChannels`: a move from the channel's machine begins.
  func receive(_ request: ReceiveChannels, caller: Caller) async throws {
    let source = caller.hello.machine.id
    let host = try await library.channelHost(request.channelID)
    guard caller.hello.role == .server, source != thisMachine, host == nil || host == source else {
      throw ProtocolError(.refused, "Only the channel's machine sends it.")
    }
    await ending?.value
    if let incoming {
      guard incoming.id != request.transferID else { throw ProtocolError(.badRequest, "That move has begun.") }
      guard try await abortIncoming(incoming.id) else { throw ProtocolError(.busy, "This machine is taking another channel.") }
    }
    // Its marker is needed for as long as that copy is here.
    endLeftIncoming()
    await ending?.value
    guard !moveBusy else {
      throw ProtocolError(.busy, "A channel is moving on \(await name(of: thisMachine)). Try again shortly.")
    }
    guard !machineGone else {
      throw ProtocolError(.busy, "\(await name(of: thisMachine)) is being removed.")
    }
    if let unconverted { throw ProtocolError(.failed, unconverted) }
    for file in request.files {
      guard Self.safe(file.path) else { throw ProtocolError(.badRequest, "Not a move's file: \(file.path)") }
    }
    try freshFolder(incomingFolder)
    for file in request.files {
      let url = incomingFolder.appendingPathComponent(file.path)
      guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
        throw ProtocolError(.failed, "Could not write \(url.path).")
      }
    }
    try Data((request.usagePlace ?? "").utf8).write(to: incomingFolder.appendingPathComponent(Self.usagePlaceFile))
    try writeMarker(MoveMarker(id: request.transferID, channelID: request.channelID, machineID: source, step: IncomingStep.receiving),
                    to: incomingMarker)
    incoming = IncomingMove(id: request.transferID, channelID: request.channelID, source: source, files: request.files,
                            expected: request.expected)
    startWatchdog()
  }

  /// The two files a move sends, nothing that climbs out.
  private static func safe(_ path: String) -> Bool {
    ["channel.sqlite", "files.tar"].contains(path)
  }

  /// The machine the channel comes from asked something of move `id`.
  private func heard(_ id: String) {
    if incoming?.id == id { incoming?.lastHeard = .now }
  }

  /// `ReceiveChannelsPiece`: appends to one file.
  func receivePiece(_ request: ReceiveChannelsPiece) throws {
    guard let move = incoming, move.id == request.transferID, move.phase == .receiving, move.work == nil else {
      throw ProtocolError(.notFound, "No such move.")
    }
    heard(move.id)
    guard let file = move.files.first(where: { $0.path == request.path }),
          request.offset + Int64(request.data.count) <= file.size else {
      throw ProtocolError(.badRequest, "Not a file of this move: \(request.path)")
    }
    let handle = try FileHandle(forWritingTo: incomingFolder.appendingPathComponent(file.path))
    defer { try? handle.close() }
    guard Int64(try handle.seekToEnd()) == request.offset else {
      throw ProtocolError(.badRequest, "\(request.path) is not at \(request.offset).")
    }
    try handle.write(contentsOf: request.data)
  }

  /// `StartReceivedChannels`: checks, reads the channel in, starts it, and waits
  /// until the library holds every chat. On any failure it gives it back.
  func startReceived(_ id: String) async throws {
    guard let move = incoming, move.id == id else { throw ProtocolError(.notFound, "No such move.") }
    heard(id)
    if let work = move.work { return try await work.value }
    guard move.phase == .receiving else { return }
    let work = Task { try await self.install(move) }
    incoming?.work = work
    do {
      try await work.value
    } catch {
      // One that cannot be given back yet is when the machine it comes from asks for that, or goes silent.
      _ = try? await abortIncoming(id)
      throw ProtocolError(error)
    }
  }

  /// Fails once move `id` is no longer the one this machine holds: after
  /// every wait, the install goes on only while it is.
  private func stillCurrent(_ id: String) throws {
    guard incoming?.id == id else { throw ProtocolError(.failed, "The move was given up.") }
  }

  private func install(_ move: IncomingMove) async throws {
    let id = move.id, channelID = move.channelID
    for file in move.files {
      let url = incomingFolder.appendingPathComponent(file.path)
      let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
      guard size == file.size, try Library.digest(ofFile: url) == file.digest else {
        throw ProtocolError(.failed, "\(file.path) arrived damaged.")
      }
    }
    try stillCurrent(id)
    try writeMarker(MoveMarker(id: id, channelID: channelID, machineID: move.source, step: IncomingStep.installed), to: incomingMarker)
    incoming?.phase = .installing
    receiving.add(channelID)
    // Before its tables are here to be read: count only what the machine it came from did not.
    let place = (try? String(contentsOf: incomingFolder.appendingPathComponent(Self.usagePlaceFile), encoding: .utf8)) ?? ""
    if !place.isEmpty { try await usage.installChannel(prefix: Self.prefix(channelID), place) }
    try await ensureRunning()
    try stillCurrent(id)
    // A new stint for the channel here: what this library still holds of an
    // earlier one is gone, so it saves its whole history again, under sessions
    // that carry what the person set on the other machine's.
    try await library.removeChannelChats(channelID)
    tenure.begin(channelID)
    let sessions = tenure.sessions(channelID)
    try await library.carryChannelChats(move.expected, sessions: sessions)
    try stillCurrent(id)
    incoming?.imported = true
    _ = try await runtimeCall(.object(["type": .string("channels.import"), "dir": .string(incomingFolder.path)]))
    let deadline = ContinuousClock.now + Self.installLimit
    while true {
      try stillCurrent(id)
      if isReady, try await library.channelsTransferMissing(move.expected, sessions: sessions) == nil { break }
      try stillCurrent(id)
      guard ContinuousClock.now < deadline else {
        let missing = try await library.channelsTransferMissing(move.expected, sessions: sessions) ?? "nothing"
        throw ProtocolError(.failed, "\(await name(of: thisMachine)) did not receive \(missing) from the channel.")
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    try stillCurrent(id)
    incoming?.phase = .confirmed
  }

  /// `CommitReceivedChannels`: this machine takes the channel. Once begun,
  /// nothing gives the move back.
  func commitReceived(_ id: String, timers: ChannelsCarriedTimers?) async throws {
    try answerableAfterConversion()
    // A restart may still be finding out that it was committed.
    if incoming == nil { await ending?.value }
    if committed(id) { return }
    guard let move = incoming, move.id == id else { throw ProtocolError(.notFound, "No such move.") }
    heard(id)
    if move.phase == .committing {
      // A repeated commit waits for the first.
      while incoming?.id == id { try await Task.sleep(for: .milliseconds(50)) }
      guard committed(id) else { throw ProtocolError(.failed, "The channel could not be moved here.") }
      return
    }
    guard move.phase == .confirmed else { throw ProtocolError(.notFound, "The channel has not started here yet.") }
    incoming?.phase = .committing
    await hosting.committing()
    do {
      try await library.setChannelHost(move.channelID, thisMachine, timers: timers)
    } catch {
      incoming?.phase = .confirmed
      throw error
    }
    try? id.write(to: committedFile, atomically: true, encoding: .utf8)
    // Its background-browser grant comes with it.
    let grant = BackgroundAccess.key(machine: move.source, channel: move.channelID)
    if let granted = try? await library.setting(grant) {
      _ = try? await library.setSetting(BackgroundAccess.key(machine: thisMachine, channel: move.channelID), to: granted.value)
      _ = try? await library.setSetting(grant, to: .null)
    }
    receiving.remove(move.channelID)
    watchdog?.cancel()
    watchdog = nil
    incoming = nil
    remove(incomingFolder)
    remove(incomingMarker)
    await channelsChanged?()
  }

  /// `AbortReceivedChannels`: replies once this machine holds nothing of the
  /// move; refused once it has begun to take the channel. It fails, to be asked
  /// again, while this machine cannot save that the move was given back.
  func abortReceived(_ id: String) async throws {
    try answerableAfterConversion()
    guard !committed(id), try await abortIncoming(id) else {
      throw ProtocolError(.busy, "\(await name(of: thisMachine)) is taking the channel.")
    }
  }

  /// `ReceivedChannelsState`.
  func receivedState(_ id: String) throws -> ReceivedChannelsOutcome {
    try answerableAfterConversion()
    heard(id)
    if committed(id) { return .committed }
    return incoming?.id == id || ending != nil || leftToGiveBack(id) != nil ? .pending : .none
  }

  /// Move `id` as a restart left it, while this machine could not save that it is given back.
  private func leftToGiveBack(_ id: String) -> MoveMarker<IncomingStep>? {
    guard incoming == nil, let marker = readMarker(incomingMarker, as: IncomingStep.self),
          marker.id == id, marker.step == .installed else { return nil }
    return marker
  }

  /// Gives move `id` back: from now on it is not current, so the install
  /// stops at its next step; once the install has ended, what it started is
  /// removed. False when the commit has begun. Throws, with nothing changed or
  /// removed, when it cannot save that the move was given back.
  @discardableResult
  func abortIncoming(_ id: String) async throws -> Bool {
    guard let move = incoming, move.id == id else {
      await ending?.value
      if let left = leftToGiveBack(id) {
        try markGivenBack(id, left.channelID, left.machineID)
        endLeftIncoming()
        await ending?.value
      }
      return true
    }
    guard move.phase != .committing else { return false }
    if move.work != nil { try markGivenBack(id, move.channelID, move.source) }
    incoming = nil
    watchdog?.cancel()
    watchdog = nil
    await beginEnding { await self.giveBack(move) }.value
    return true
  }

  /// Starts a giving back, which `receive` and `ReceivedChannelsState` wait for.
  private func beginEnding(_ body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
    endings += 1
    let mine = endings
    let task = Task {
      await body()
      self.ended(mine)
    }
    ending = task
    return task
  }

  private func ended(_ number: Int) {
    if endings == number { ending = nil }
  }

  /// Before anything of it is removed: a library can name this machine for the channel by an older record,
  /// and a marker that does not say so would then be read as a move that was committed.
  private func markGivenBack(_ id: String, _ channelID: String, _ source: String) throws {
    do {
      try writeMarker(MoveMarker(id: id, channelID: channelID, machineID: source, step: IncomingStep.gaveBack), to: incomingMarker)
    } catch {
      // Never `.busy`: that tells the source it has begun to take the channel.
      throw ProtocolError(.failed, "The move could not be given back yet: \(error.localizedDescription)")
    }
  }

  private func giveBack(_ move: IncomingMove) async {
    _ = try? await move.work?.value
    let removed = move.work == nil ? true : await removeReceived(move.channelID, imported: move.imported)
    remove(incomingFolder)
    if removed { remove(incomingMarker) }
  }

  /// The received channel and any chat it saved here meanwhile. False when something of it may still be here: the
  /// marker stays then, so the runtime does not open it when it starts and none of its timers fires here, until
  /// `endLeftIncoming` has removed it.
  private func removeReceived(_ channelID: String, imported: Bool) async -> Bool {
    receiving.giveBack(channelID)
    let chats: Void? = try? await library.removeChannelChats(channelID)
    tenure.end(channelID)
    guard isRunning else { return chats != nil && !imported }
    let copy = try? await runtimeCall(.object(["type": .string("channels.remove"), "channelId": .string(channelID)]))
    return chats != nil && copy != nil
  }

  /// Ends what the last run of this server, or a giving back that could not remove its copy, left of a move to this
  /// machine. Tried when the server and the runtime start, and before another move.
  func endLeftIncoming() {
    guard incoming == nil, ending == nil, unconverted == nil,
          let marker = readMarker(incomingMarker, as: IncomingStep.self) else { return }
    let library = library, me = thisMachine
    _ = beginEnding {
      let host = try? await library.channelHost(marker.channelID)
      await self.recoverIncoming(marker, committed: marker.step != .gaveBack && host == me)
    }
  }

  /// Gives the move back once the machine it comes from has asked nothing of it for `targetSilence`.
  private func startWatchdog() {
    watchdog?.cancel()
    watchdog = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, let move = await self.incoming else { return }
        if move.phase != .committing, ContinuousClock.now - move.lastHeard > Self.targetSilence {
          if (try? await self.abortIncoming(move.id)) != nil { return }
        }
      }
    }
  }

  // MARK: After a restart

  /// A move the last run of this server left: each side ends it in one of
  /// the two states, the channel on the machine it was on or on the new one.
  func recoverMove() {
    guard unconverted == nil else { return }
    endLeftIncoming()
    guard let marker = readMarker(outgoingMarker, as: OutgoingStep.self) else { return }
    let (id, channelID, target) = (marker.id, marker.channelID, marker.machineID)
    switch marker.step {
    case .removing:
      Task { await removeCopy(id, channelID, target: target) }
    case .committing:
      Task {
        if await outcome(id, channelID, target: target) { await removeCopy(id, channelID, target: target) }
        else { _ = await giveUp(id, channelID, target: target, started: true) }
      }
    case .sending, .started:
      // Nothing was asked of the target since this server stopped.
      lastAsked = .now
      Task { _ = await giveUp(id, channelID, target: target, started: marker.step == .started) }
    }
  }

  private func recoverIncoming(_ marker: MoveMarker<IncomingStep>, committed: Bool) async {
    if committed {
      // It took the channel just before the restart.
      try? marker.id.write(to: committedFile, atomically: true, encoding: .utf8)
    } else if marker.step != .receiving {
      // Until this is saved nothing is removed: `endLeftIncoming` tries again.
      guard (try? markGivenBack(marker.id, marker.channelID, marker.machineID)) != nil else { return }
      try? await ensureRunning()
      guard await removeReceived(marker.channelID, imported: true) else { return remove(incomingFolder) }
    }
    remove(incomingFolder)
    remove(incomingMarker)
    // The runtime started holding the channel the marker named: it runs here now.
    if committed {
      try? await ensureRunning()
      _ = try? await runtimeCall(.object(["type": .string("channels.resume"), "channelId": .string(marker.channelID)]))
    }
  }
}

// MARK: Routes

func registerChannelsMove(_ router: inout Router, channels: ChannelsHost) {
  router.on(MoveChannel.self) { request, _ in
    try await channels.move(request.channelID, to: request.targetMachineID)
    return Done()
  }
  router.on(ReceiveChannels.self) { request, caller in
    try await channels.receive(request, caller: caller)
    return Done()
  }
  router.on(ReceiveChannelsPiece.self) { request, _ in
    try await channels.receivePiece(request)
    return Done()
  }
  router.on(StartReceivedChannels.self) { request, _ in
    try await channels.startReceived(request.transferID)
    return Done()
  }
  router.on(CommitReceivedChannels.self) { request, _ in
    try await channels.commitReceived(request.transferID, timers: request.timers)
    return Done()
  }
  router.on(AbortReceivedChannels.self) { request, _ in
    try await channels.abortReceived(request.transferID)
    return Done()
  }
  router.on(ReceivedChannelsState.self) { request, _ in
    try await channels.receivedState(request.transferID)
  }
}
