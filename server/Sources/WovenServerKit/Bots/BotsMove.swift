import Foundation
import WovenLibrary
import WovenProtocol

// Moving one channel: its machine's server moves it to another machine's
// server, over their server-to-server connection. Each side is one state
// machine; each step below is taken in one place, on the `BotsHost` actor,
// and kept in a marker file so a restart ends the move in one of two states:
// the channel on the machine it was on, or on the new one.
//
// The machine it is on (`OutgoingStep`):
//  sending     The channel is stopped in the runtime (its running turns are
//              interrupted; Pi Durable picks its work up again wherever it
//              starts next). Its rows are written out with its folder as an
//              archive into `D/bots-transfer`; the target is told every file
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
//  receiving   Files arrive in `D/bots-incoming`.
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
// (`BotsRuntimeConfig.suspended`), so a restart never runs it on both machines.

/// A move this machine receives.
struct IncomingMove: Sendable {
  enum Phase: Sendable {
    case receiving, installing, confirmed, committing
  }

  var id: String
  var botID: String
  var source: String
  var files: [BotsTransferFile]
  var expected: BotsTransferExpected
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
}

/// A side's step, kept in a file so a restart knows how a move ended.
struct MoveMarker<Step: Codable & Sendable>: Codable, Sendable {
  var id: String
  var botID: String
  /// The other machine.
  var machineID: String
  var step: Step
}

extension BotsHost {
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

  var outgoingFolder: URL { dataFolder.appendingPathComponent("bots-transfer", isDirectory: true) }
  var incomingFolder: URL { dataFolder.appendingPathComponent("bots-incoming", isDirectory: true) }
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
    if let marker = readMarker(outgoingMarker, as: OutgoingStep.self) { held.append(marker.botID) }
    if let marker = readMarker(incomingMarker, as: IncomingStep.self), !committed(marker.id) { held.append(marker.botID) }
    return held
  }

  private func step(_ id: String, _ botID: String, _ target: String, _ step: OutgoingStep) throws {
    try writeMarker(MoveMarker(id: id, botID: botID, machineID: target, step: step), to: outgoingMarker)
  }

  private func committed(_ id: String) -> Bool {
    (try? String(contentsOf: committedFile, encoding: .utf8)) == id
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

  /// `MoveChannel`: moves `botID` to `target` and returns once it runs
  /// there. The move goes on if the caller goes away.
  func move(_ botID: String, to target: String) async throws {
    guard !machineGone else { throw ProtocolError(.busy, "This machine is being removed.") }
    let host = try await library.botHost(botID)
    guard host == thisMachine, isRunning else {
      throw ProtocolError(.notOwner, "This machine does not run that channel.", machineID: host)
    }
    guard target != thisMachine, let machine = try await library.machine(target), !machine.platform.isDevice else {
      throw ProtocolError(.badRequest, "Choose another of your machines.")
    }
    guard !moveBusy else { throw ProtocolError(.busy, "A channel is moving on this machine. Try again shortly.") }
    guard let client = await peers.client(for: target) else {
      throw ProtocolError(.ownerUnreachable, "\(machine.name) is not reachable.", machineID: target)
    }
    // Checked again with nothing waited on until `outgoing` is set.
    guard !machineGone, !moveBusy else { throw ProtocolError(.busy, "A channel is moving on this machine. Try again shortly.") }
    let id = UUID().uuidString.lowercased()
    let work = Task { try await self.sendChannel(id, botID, to: target, client: client) }
    outgoing = work
    defer { outgoing = nil }
    try await work.value
  }

  private func progress(_ botID: String, _ target: String, _ phase: BotsTransferPhase, sent: Int64? = nil,
                        total: Int64? = nil, message: String? = nil) {
    moving = BotsTransferProgress(botID: botID, targetMachineID: target, phase: phase, bytesSent: sent, bytesTotal: total,
                                  message: message)
  }

  /// Before asking the target anything but to give back.
  private func asking() {
    lastAsked = .now
  }

  private func sendChannel(_ id: String, _ botID: String, to target: String, client: Client) async throws {
    try step(id, botID, target, .sending)
    progress(botID, target, .stopping)
    var started = false
    do {
      _ = try await runtimeCall(.object(["type": .string("bots.suspend"), "botId": .string(botID)]))
      progress(botID, target, .exporting)
      try freshFolder(outgoingFolder)
      _ = try await runtimeCall(.object(["type": .string("bots.export"), "botId": .string(botID),
                                         "dir": .string(outgoingFolder.path)]))
      // The channel is stopped: its part of the store is read to its end, and the
      // target counts only what lies after it.
      let place = await usage.channelPlace(prefix: Self.prefix(botID))
      let expected = try await library.botsTransferExpected(botID)
      let files = try Self.listFiles(in: outgoingFolder)
      let total = files.reduce(0) { $0 + $1.size }
      progress(botID, target, .copying, sent: 0, total: total)
      asking()
      _ = try await client.call(ReceiveBots(transferID: id, botID: botID, files: files, expected: expected, usagePlace: place),
                                timeout: Self.callLimit)
      var sent: Int64 = 0
      for file in files {
        let handle = try FileHandle(forReadingFrom: outgoingFolder.appendingPathComponent(file.path))
        defer { try? handle.close() }
        var offset: Int64 = 0
        repeat {
          let data = try handle.read(upToCount: Self.pieceSize) ?? Data()
          asking()
          _ = try await client.call(ReceiveBotsPiece(transferID: id, path: file.path, offset: offset, data: data),
                                    timeout: Self.callLimit)
          offset += Int64(data.count)
          sent += Int64(data.count)
          progress(botID, target, .copying, sent: sent, total: total)
          if data.isEmpty { break }
        } while offset < file.size
      }
      progress(botID, target, .starting)
      try step(id, botID, target, .started)
      started = true
      try await startThere(id, client: client)
    } catch {
      if await giveUp(id, botID, target: target, started: started) { return }
      throw error
    }
    try step(id, botID, target, .committing)
    let committed: Bool
    do {
      asking()
      _ = try await client.call(CommitReceivedBots(transferID: id), timeout: Self.callLimit)
      committed = true
    } catch let refused as ProtocolError {
      // It answered: it does not hold the channel, and gives the move back.
      if await giveUp(id, botID, target: target, started: true) { return }
      throw refused
    } catch {
      committed = await outcome(id, botID, target: target)
    }
    guard committed else {
      if await giveUp(id, botID, target: target, started: true) { return }
      throw ProtocolError(.failed, "The connection to \(await name(of: target)) was lost. The channel runs here again.")
    }
    await removeCopy(id, botID, target: target)
  }

  /// Asks the target to start the channel, and asks how it stands every
  /// `heartbeat` meanwhile so it knows this machine still waits.
  private func startThere(_ id: String, client: Client) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        await self.asking()
        _ = try await client.call(StartReceivedBots(transferID: id), timeout: Self.installLimit + Self.callLimit)
      }
      group.addTask {
        while true {
          try await Task.sleep(for: Self.heartbeat)
          await self.asking()
          _ = try? await client.call(ReceivedBotsState(transferID: id), timeout: Self.heartbeat)
        }
      }
      try await group.next()
      group.cancelAll()
    }
  }

  /// A channel's table prefix in the runtime's database.
  static func prefix(_ botID: String) -> String { "bot_" + botID.replacingOccurrences(of: "-", with: "") + "_" }

  /// Every regular file directly in `folder`, with its size and digest.
  static func listFiles(in folder: URL) throws -> [BotsTransferFile] {
    try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
      .compactMap { url -> BotsTransferFile? in
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { return nil }
        return BotsTransferFile(path: url.lastPathComponent, size: Int64(values.fileSize ?? 0), digest: try Library.digest(ofFile: url))
      }
      .sorted { $0.path < $1.path }
  }

  /// The commit's reply was lost: asks the target until it says whether it
  /// holds the channel, or the channel's machine arrives here. Never guesses.
  private func outcome(_ id: String, _ botID: String, target: String) async -> Bool {
    while true {
      if (try? await library.botHost(botID)) == target { return true }
      if let client = await peers.client(for: target) {
        asking()
        switch try? await client.call(ReceivedBotsState(transferID: id), timeout: Self.callLimit) {
        case .committed?: return true
        case ReceivedBotsOutcome.none?: return false
        case .pending?:
          asking()
          if (try? await client.call(CommitReceivedBots(transferID: id), timeout: Self.callLimit)) != nil { return true }
        case nil: break
        }
      }
      progress(botID, target, .starting, message: "Waiting for \(await name(of: target)) to answer.")
      try? await Task.sleep(for: .seconds(2))
    }
  }

  /// Before the switch: the target gives back what it started, then the
  /// channel starts here again. Returns true when the target turned out to
  /// hold it after all (this machine then removed its copy).
  private func giveUp(_ id: String, _ botID: String, target: String, started: Bool) async -> Bool {
    // Once the target cannot have heard anything but "give back" for this
    // long, it has removed the channel by its own rule.
    let quiet = lastAsked + Self.targetSilence + Self.stopMargin
    while true {
      if let client = await peers.client(for: target) {
        do {
          _ = try await client.call(AbortReceivedBots(transferID: id), timeout: Self.callLimit)
          break
        } catch let refused as ProtocolError where refused.code == .busy {
          // It has begun to take the channel: only its answer decides.
          if await outcome(id, botID, target: target) {
            await removeCopy(id, botID, target: target)
            return true
          }
          break
        } catch {}
      }
      // A target that never started the channel cleans up by itself.
      guard started, ContinuousClock.now < quiet else { break }
      progress(botID, target, .starting, message: "Waiting for \(await name(of: target)) to stop the channel.")
      try? await Task.sleep(for: .seconds(2))
    }
    remove(outgoingFolder)
    remove(outgoingMarker)
    moving = nil
    // After a restart the runtime may still be starting, with the channel held by its config.
    try? await ensureRunning()
    _ = try? await runtimeCall(.object(["type": .string("bots.resume"), "botId": .string(botID)]))
    return false
  }

  /// After the switch: this machine removes its copy: the chats it saved
  /// first, so the runtime never finds a saved channel it no longer holds.
  func removeCopy(_ id: String, _ botID: String, target: String) async {
    try? step(id, botID, target, .removing)
    // The value the target wrote, written here too so it holds at once.
    try? await library.setBotHost(botID, target)
    progress(botID, target, .removing)
    try? await library.removeBotChats(botID)
    let removed: Bool
    do {
      try await ensureRunning()
      _ = try await runtimeCall(.object(["type": .string("bots.remove"), "botId": .string(botID)]))
      removed = true
    } catch {
      // The marker stays: the next start removes it, and keeps it closed until then.
      removed = false
    }
    tenure.end(botID)
    remove(outgoingFolder)
    moving = nil
    guard removed else { return }
    remove(outgoingMarker)
  }

  // MARK: The target

  /// Where the machine a channel came from had read its usage to, kept with what was received.
  static let usagePlaceFile = "usage-place"

  /// `ReceiveBots`: a move from the channel's machine begins.
  func receive(_ request: ReceiveBots, caller: Caller) async throws {
    let source = caller.hello.machine.id
    let host = try await library.botHost(request.botID)
    guard caller.hello.role == .server, source != thisMachine, host == nil || host == source else {
      throw ProtocolError(.refused, "Only the channel's machine sends it.")
    }
    await ending?.value
    if let incoming {
      guard incoming.id != request.transferID else { throw ProtocolError(.badRequest, "That move has begun.") }
      guard await abortIncoming(incoming.id) else { throw ProtocolError(.busy, "This machine is taking another channel.") }
    }
    guard incoming == nil, ending == nil, outgoing == nil, readMarker(outgoingMarker, as: OutgoingStep.self) == nil else {
      throw ProtocolError(.busy, "A channel is moving on \(await name(of: thisMachine)). Try again shortly.")
    }
    guard !machineGone else {
      throw ProtocolError(.busy, "\(await name(of: thisMachine)) is being removed.")
    }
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
    try writeMarker(MoveMarker(id: request.transferID, botID: request.botID, machineID: source, step: IncomingStep.receiving),
                    to: incomingMarker)
    incoming = IncomingMove(id: request.transferID, botID: request.botID, source: source, files: request.files,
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

  /// `ReceiveBotsPiece`: appends to one file.
  func receivePiece(_ request: ReceiveBotsPiece) throws {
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

  /// `StartReceivedBots`: checks, reads the channel in, starts it, and waits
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
      await abortIncoming(id)
      throw ProtocolError(error)
    }
  }

  /// Fails once move `id` is no longer the one this machine holds: after
  /// every wait, the install goes on only while it is.
  private func stillCurrent(_ id: String) throws {
    guard incoming?.id == id else { throw ProtocolError(.failed, "The move was given up.") }
  }

  private func install(_ move: IncomingMove) async throws {
    let id = move.id, botID = move.botID
    for file in move.files {
      let url = incomingFolder.appendingPathComponent(file.path)
      let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
      guard size == file.size, try Library.digest(ofFile: url) == file.digest else {
        throw ProtocolError(.failed, "\(file.path) arrived damaged.")
      }
    }
    try stillCurrent(id)
    try writeMarker(MoveMarker(id: id, botID: botID, machineID: move.source, step: IncomingStep.installed), to: incomingMarker)
    incoming?.phase = .installing
    receiving.add(botID)
    // Before its tables are here to be read: count only what the machine it came from did not.
    let place = (try? String(contentsOf: incomingFolder.appendingPathComponent(Self.usagePlaceFile), encoding: .utf8)) ?? ""
    if !place.isEmpty { try await usage.installChannel(prefix: Self.prefix(botID), place) }
    try await ensureRunning()
    try stillCurrent(id)
    // A new stint for the channel here: what this library still holds of an
    // earlier one is gone, so it saves its whole history again, under sessions
    // that carry what the person set on the other machine's.
    try await library.removeBotChats(botID)
    tenure.begin(botID)
    let sessions = tenure.sessions(botID)
    try await library.carryBotChats(move.expected, sessions: sessions)
    try stillCurrent(id)
    incoming?.imported = true
    _ = try await runtimeCall(.object(["type": .string("bots.import"), "dir": .string(incomingFolder.path)]))
    let deadline = ContinuousClock.now + Self.installLimit
    while true {
      try stillCurrent(id)
      if isReady, try await library.botsTransferMissing(move.expected, sessions: sessions) == nil { break }
      try stillCurrent(id)
      guard ContinuousClock.now < deadline else {
        let missing = try await library.botsTransferMissing(move.expected, sessions: sessions) ?? "nothing"
        throw ProtocolError(.failed, "\(await name(of: thisMachine)) did not receive \(missing) from the channel.")
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    try stillCurrent(id)
    incoming?.phase = .confirmed
  }

  /// `CommitReceivedBots`: this machine takes the channel. Once begun,
  /// nothing gives the move back.
  func commitReceived(_ id: String) async throws {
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
      try await library.setBotHost(move.botID, thisMachine)
    } catch {
      incoming?.phase = .confirmed
      throw error
    }
    try? id.write(to: committedFile, atomically: true, encoding: .utf8)
    // Its background-browser grant comes with it.
    let grant = BackgroundAccess.key(machine: move.source, bot: move.botID)
    if let granted = try? await library.setting(grant) {
      _ = try? await library.setSetting(BackgroundAccess.key(machine: thisMachine, bot: move.botID), to: granted.value)
      _ = try? await library.setSetting(grant, to: .null)
    }
    receiving.remove(move.botID)
    watchdog?.cancel()
    watchdog = nil
    incoming = nil
    remove(incomingFolder)
    remove(incomingMarker)
  }

  /// `AbortReceivedBots`: replies once this machine holds nothing of the
  /// move; refused once it has begun to take the channel.
  func abortReceived(_ id: String) async throws {
    guard !committed(id), await abortIncoming(id) else {
      throw ProtocolError(.busy, "\(await name(of: thisMachine)) is taking the channel.")
    }
  }

  /// `ReceivedBotsState`.
  func receivedState(_ id: String) -> ReceivedBotsOutcome {
    heard(id)
    if committed(id) { return .committed }
    return incoming?.id == id || ending != nil ? .pending : .none
  }

  /// Gives move `id` back: from now on it is not current, so the install
  /// stops at its next step; once the install has ended, what it started is
  /// removed. False when the commit has begun.
  @discardableResult
  func abortIncoming(_ id: String) async -> Bool {
    guard let move = incoming, move.id == id else {
      await ending?.value
      return true
    }
    guard move.phase != .committing else { return false }
    incoming = nil
    watchdog?.cancel()
    watchdog = nil
    await beginEnding { await self.giveBack(move) }.value
    return true
  }

  /// Starts a giving back, which `receive` and `ReceivedBotsState` wait for.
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

  private func giveBack(_ move: IncomingMove) async {
    _ = try? await move.work?.value
    if move.work != nil { await removeReceived(move.botID) }
    remove(incomingFolder)
    remove(incomingMarker)
  }

  /// The received channel and any chat it saved here meanwhile.
  private func removeReceived(_ botID: String) async {
    receiving.remove(botID)
    try? await library.removeBotChats(botID)
    tenure.end(botID)
    if isRunning { _ = try? await runtimeCall(.object(["type": .string("bots.remove"), "botId": .string(botID)])) }
  }

  /// Gives the move back once the machine it comes from has asked nothing of it for `targetSilence`.
  private func startWatchdog() {
    watchdog?.cancel()
    watchdog = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, let move = await self.incoming else { return }
        if move.phase != .committing, ContinuousClock.now - move.lastHeard > Self.targetSilence {
          await self.abortIncoming(move.id)
          return
        }
      }
    }
  }

  // MARK: After a restart

  /// A move the last run of this server left: each side ends it in one of
  /// the two states, the channel on the machine it was on or on the new one.
  func recoverMove() {
    if let marker = readMarker(incomingMarker, as: IncomingStep.self) {
      let library = library, me = thisMachine
      _ = beginEnding {
        let host = try? await library.botHost(marker.botID)
        await self.recoverIncoming(marker, committed: host == me)
      }
    }
    guard let marker = readMarker(outgoingMarker, as: OutgoingStep.self) else { return }
    let (id, botID, target) = (marker.id, marker.botID, marker.machineID)
    switch marker.step {
    case .removing:
      Task { await removeCopy(id, botID, target: target) }
    case .committing:
      Task {
        if await outcome(id, botID, target: target) { await removeCopy(id, botID, target: target) }
        else { _ = await giveUp(id, botID, target: target, started: true) }
      }
    case .sending, .started:
      // Nothing was asked of the target since this server stopped.
      lastAsked = .now
      Task { _ = await giveUp(id, botID, target: target, started: marker.step == .started) }
    }
  }

  private func recoverIncoming(_ marker: MoveMarker<IncomingStep>, committed: Bool) async {
    if committed {
      // It took the channel just before the restart.
      try? marker.id.write(to: committedFile, atomically: true, encoding: .utf8)
    } else if marker.step == .installed {
      try? await ensureRunning()
      await removeReceived(marker.botID)
    }
    remove(incomingFolder)
    remove(incomingMarker)
    // The runtime started holding the channel the marker named: it runs here now.
    if committed {
      try? await ensureRunning()
      _ = try? await runtimeCall(.object(["type": .string("bots.resume"), "botId": .string(marker.botID)]))
    }
  }
}

// MARK: Routes

func registerBotsMove(_ router: inout Router, bots: BotsHost) {
  router.on(MoveChannel.self) { request, _ in
    try await bots.move(request.botID, to: request.targetMachineID)
    return Done()
  }
  router.on(ReceiveBots.self) { request, caller in
    try await bots.receive(request, caller: caller)
    return Done()
  }
  router.on(ReceiveBotsPiece.self) { request, _ in
    try await bots.receivePiece(request)
    return Done()
  }
  router.on(StartReceivedBots.self) { request, _ in
    try await bots.startReceived(request.transferID)
    return Done()
  }
  router.on(CommitReceivedBots.self) { request, _ in
    try await bots.commitReceived(request.transferID)
    return Done()
  }
  router.on(AbortReceivedBots.self) { request, _ in
    try await bots.abortReceived(request.transferID)
    return Done()
  }
  router.on(ReceivedBotsState.self) { request, _ in
    await bots.receivedState(request.transferID)
  }
}
