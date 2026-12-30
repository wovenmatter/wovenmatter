import Foundation
import WovenLibrary
import WovenProtocol

/// This machine's one scheduler. Timers and wake-ups are rows of `schedules` that
/// belong to this machine, or to a channel it runs; it alone fires them. A scheduled task belongs to its
/// project and runs on its preferred device while that is online, else on the first
/// of the project's devices that is, in the order they joined it.
///
/// - When an entry next fires is kept in `schedule_state`, worked out from
///   the entry each time the entry changes: its first occurrence after the
///   last one fired, and never more than a minute before the entry was written,
///   so an entry created or edited with a start already gone does not fire for
///   it, and every machine works out the same. Every
///   machine works it out for every task, and moves it on when another machine
///   records a run in `schedule_runs`.
/// - An occurrence is taken for firing in one write that also moves the entry on
///   to its next occurrence, and only then delivered. A server that stops at any
///   point therefore never fires an occurrence twice.
/// - A task's occurrence, once taken, is claimed from each other device of the task
///   that is online, which tells apart two that took it at once (the lower machine
///   identifier runs it), and is then recorded in `schedule_runs` before it starts,
///   so no machine runs an occurrence another has run.
/// - A machine that has just started, or woken from sleep, fires no task until it
///   has pulled afresh from every machine it can reach, so it knows what they ran
///   while it was away.
/// - A backup gives earlier devices a fresh chance to connect before taking a
///   task, even one already overdue when this machine woke.
/// - Missed runs: an entry that came due while its machines were off fires once,
///   late, when one that runs it is back, and then carries on from its first
///   occurrence after now. Missed occurrences are not each run.
/// - A timer, wake-up or task whose session is in a turn is tried again a
///   little later; it never steers that turn. A one-time timer or wake-up
///   is deleted once delivered.
/// - A channel chat's timer or wake-up is delivered first and moved on after: the
///   channels runtime accepts an occurrence's delivery id once, so one that could not be
///   delivered, or whose delivery was not heard of, is sent again. Each is delivered beside
///   the passes, so a runtime that is slow or never answers holds up nothing else. One it
///   gets to after `channelDelivery` is refused, and looked at again here, as it may have been
///   deleted or turned off meanwhile; one it does not answer is sent again ever less often. The
///   machine that runs the channel when it is due fires it. It waits while the channel or its Timers
///   tools are off or in the Trash, and then fires once, late.
actor Scheduler {
  /// How far into the past a new or edited entry's start still counts.
  static let grace: TimeInterval = 60
  /// How soon an occurrence whose session was busy is tried again.
  static let retry: TimeInterval = 10
  /// How long the channels runtime may take to accept a timer or wake-up.
  static let channelDelivery: TimeInterval = 10
  /// The longest until one it did not answer is tried again; each wait is twice the one before.
  static let longestRetry: TimeInterval = 5 * 60
  /// The longest the scheduler sleeps without looking again.
  static let longestSleep: TimeInterval = 60
  /// How long a channel's timers wait, unless a change is announced, once its runtime said it does not run it.
  static let recheckChannel: TimeInterval = 60
  /// How soon a task due on another machine is looked at again, in case that one has gone.
  static let recheck: TimeInterval = 15

  private let library: Library
  private let sessions: SessionManager
  private let now: @Sendable () -> Date
  private let peers: PeerSync
  private let checkInterval: Duration
  private var resumedAt: Date
  /// A check covers just this occurrence, with the same task and device order.
  private struct Occurrence: Hashable {
    let id: String
    let stamp: String
    let due: Date
    let devices: [String]
  }
  private var checking: Task<Void, Never>?
  private var candidates: Set<Occurrence> = []
  /// Delivery to a busy session retries a run we already own.
  private var retries: [String: Date] = [:]
  /// The same for channel chats' timers, by entry and the stamp it was tried with, and how long this wait is.
  private var channelRetries: [String: (stamp: String, at: Date, wait: TimeInterval)] = [:]
  /// The channels the runtime here does not run now, and when to ask about each again (`rest`).
  private var notRunning: [String: Date] = [:]
  private var channelChanges = 0
  /// Channel chats' entries being delivered now.
  private var delivering: Set<String> = []
  /// This machine's channels, once the server has them, and how long their runtime has to answer.
  private var channels: (host: ChannelsHost, wait: Duration)?
  /// Reads this machine's chats' pull requests and runs on each pass.
  private let pullRequests: PullRequestWatcher?
  private var loop: Task<Void, Never>?
  private var watcher: Task<Void, Never>?
  private var sleeper: Task<Void, Never>?
  private var poked = false
  private var stopped = false
  /// When the last pass ran, by the wall clock, to notice this machine slept.
  private var lastPass: Date?

  init(library: Library, sessions: SessionManager, now: @escaping @Sendable () -> Date,
       peers: PeerSync, checkInterval: Duration, pullRequests: PullRequestWatcher? = nil) {
    self.pullRequests = pullRequests
    self.library = library
    self.sessions = sessions
    self.now = now
    self.peers = peers
    self.checkInterval = checkInterval
    self.resumedAt = now()
  }

  func serve(_ host: ChannelsHost, wait: Duration) {
    channels = (host, wait)
    poke()
  }

  /// A channel here may run again: its timers need not wait.
  func channelsChanged() {
    channelChanges += 1
    notRunning.removeAll()
    poke()
  }

  func start() {
    let changes = library.changes()
    watcher = Task { [weak self] in
      for await _ in changes { await self?.poke() }
    }
    loop = Task { [weak self] in
      while !Task.isCancelled, let self, await !self.stopped {
        let delay = await self.pass()
        await self.sleep(delay)
      }
    }
  }

  func stop() async {
    stopped = true
    checking?.cancel()
    watcher?.cancel()
    loop?.cancel()
    sleeper?.cancel()
    await loop?.value
  }

  /// Looks again now: an entry changed.
  func poke() {
    poked = true
    sleeper?.cancel()
  }

  private func sleep(_ delay: TimeInterval) async {
    guard !stopped else { return }
    if poked {
      poked = false
      return
    }
    let task = Task { _ = try? await Task.sleep(for: .milliseconds(Int(max(delay, 0.05) * 1000))) }
    sleeper = task
    await task.value
    sleeper = nil
    poked = false
  }

  /// Fires what is due and returns how long until the next entry is.
  private func pass() async -> TimeInterval {
    // A pass never waits longer than `longestSleep`; a longer gap means this machine slept.
    let now = now()
    if let lastPass, now.timeIntervalSince(lastPass) > Self.longestSleep + 30 {
      checking?.cancel()
      checking = nil
      candidates.removeAll()
      resumedAt = now
      await peers.newRound()
    }
    lastPass = now
    var soonest = Self.longestSleep
    if let pullRequests { soonest = await pullRequests.due(now: Date()) }
    // Before the entries are read, as it may change them.
    let held = Set(await channels?.host.heldChannels ?? [])
    let channelTimers = try? await library.channelTimers(held: held)
    let channelTools = try? await library.channelsWovenTools()
    guard let items = try? await library.runnableSchedules(held: held) else { return soonest }
    channelRetries = channelRetries.filter { id, retry in items.contains { $0.entry.id == id && $0.stamp == retry.stamp } }
    // Consume completed checks once. A check that finishes during this pass
    // wakes the next pass, which reads the runs that arrived in the meantime.
    let confirmed = checking == nil ? candidates : []
    if checking == nil { candidates.removeAll() }
    var pending: Set<Occurrence> = []
    retries = retries.filter { id, _ in items.contains { $0.entry.id == id && $0.stamp == $0.stateStamp } }
    for item in items {
      let ofChannel = item.entry.draft.isOfChannel
      // A chat moved to Trash has its timers and wake-ups paused; restoring it leaves them paused.
      if !ofChannel, item.entry.kind == .timer || item.entry.kind == .wakeUp, item.entry.draft.enabled,
         let sessionID = item.entry.draft.sessionID, (try? await library.session(sessionID))??.archived == true {
        var draft = item.entry.draft
        draft.enabled = false
        _ = try? await ScheduleBook.save(item.entry.id, draft, library: library, sessions: sessions)
        continue
      }
      var next = item.entry.state?.nextFireAt
      // Another machine ran or claimed this occurrence, or a later one.
      let elsewhere = [item.run?.dueAt, item.yieldedAt].compactMap { $0 }.max()
      let ranElsewhere = item.stateStamp != nil && elsewhere.map { done in next.map { done >= $0 } ?? false } ?? false
      if item.stateStamp != item.stamp || ranElsewhere {
        // A new or edited entry counts from when it was written, as every machine sees it.
        let written = item.entry.editedAt ?? item.entry.createdAt
        let floor = item.stateStamp != item.stamp ? written.addingTimeInterval(-Self.grace) : .distantPast
        let after = [item.entry.state?.lastFiredAt, item.firedAt, item.run?.dueAt, item.run?.ranAt, item.yieldedAt, floor]
          .compactMap { $0 }.max()!
        next = item.entry.draft.enabled ? item.entry.draft.firstOccurrence(after: after) : nil
        guard (try? await library.setNextFire(item.entry.id, at: next, stamp: item.stamp)) != nil else { continue }
      }
      guard let due = next else { continue }
      guard due <= now else {
        soonest = min(soonest, due.timeIntervalSince(now))
        continue
      }
      if item.entry.kind == .task {
        guard await peers.firstRoundDone else {
          soonest = min(soonest, 1)
          continue
        }
        let devices = await devices(of: item.entry)
        guard let here = devices.firstIndex(of: library.machineID) else { continue }
        // A linked server is online even when its library cannot sync with ours.
        // Read this per task: another delivery in the same pass can take seconds.
        let online = await peers.onlineMachineIDs()
        let earlier = devices[..<here]
        let retrying = retries.removeValue(forKey: item.entry.id).map { abs($0.timeIntervalSince(due)) < 0.001 } == true
          && item.run?.machineID == library.machineID
        guard retrying || online.isDisjoint(with: earlier) else {
          soonest = min(soonest, Self.recheck)
          continue
        }
        // The preferred device may itself have missed a backup's run while asleep.
        if !retrying, !earlier.isEmpty || (devices.count > 1 && due <= resumedAt) {
          let occurrence = Occurrence(id: item.entry.id, stamp: item.stamp, due: due, devices: devices)
          guard confirmed.contains(occurrence) else {
            pending.insert(occurrence)
            continue
          }
        }
        let others = devices.filter { $0 != library.machineID && online.contains($0) }
        // Look again at once: what it fired may come due again soon.
        if await fire(item, due: due, at: now, others: others) { soonest = 0 }
        continue
      }
      if ofChannel {
        guard channels != nil, !delivering.contains(item.entry.id), let timer = channelTimers?[item.entry.id],
              let channelTools, Self.mayFire(timer, channelTools) else { continue }
        if let again = notRunning[timer.channelID], again > now {
          soonest = min(soonest, again.timeIntervalSince(now))
        } else if let retry = channelRetries[item.entry.id], retry.at > now {
          soonest = min(soonest, retry.at.timeIntervalSince(now))
        } else {
          delivering.insert(item.entry.id)
          Task { await self.fire(item, due: due) }
        }
        continue
      }
      if await fire(item, due: due, at: now, others: []) { soonest = 0 }
    }
    checkRuns(pending)
    return poked ? 0 : soonest
  }

  /// Check once for all the due tasks without holding up timers or on-time
  /// preferred runs. A task that stopped being a candidate needs a new check.
  private func checkRuns(_ pending: Set<Occurrence>) {
    candidates.formIntersection(pending)
    guard !pending.isEmpty, candidates.isEmpty, checking == nil, !stopped else { return }
    candidates = pending
    checking = Task {
      let reached = await peers.checkScheduledRuns(interval: checkInterval)
      guard !Task.isCancelled else { return }
      if !reached { candidates.removeAll() }
      checking = nil
      poke()
    }
  }

  /// The devices that may run a task, first the one that should: its project's
  /// devices in the order they joined it, its preferred device first while that is one
  /// of them. A task in no project, or one since removed, runs on its preferred device.
  private func devices(of entry: ScheduleEntry) async -> [String] {
    let preferred = entry.draft.machineID
    guard let id = entry.draft.projectID, let project = try? await library.project(id), !project.machineIDs.isEmpty else {
      return [preferred]
    }
    guard let machines = try? await library.machines() else { return [] }
    let members = project.machineIDs.filter(Set(machines.map(\.id)).contains)
    return members.contains(preferred) ? [preferred] + members.filter { $0 != preferred } : members
  }

  /// Returns whether it took the occurrence. A task's occurrence is claimed from
  /// `others`, its other devices online, before it runs.
  private func fire(_ item: Library.RunnableSchedule, due: Date, at now: Date, others: [String]) async -> Bool {
    let entry = item.entry
    let draft = entry.draft
    let next = draft.recurrence == nil ? nil : draft.firstOccurrence(after: now)
    guard (try? await library.takeFire(entry.id, due: due, next: next, at: now, stamp: item.stamp)) == true else { return false }
    if entry.kind == .task {
      for machineID in others where await !peers.claimRun(machineID, entry.id, due) { return false }
      guard (try? await library.recordTaken(entry.id, due: due, at: now, stamp: item.stamp)) == true else { return false }
    }
    do {
      let sessionID = try await deliver(entry, ownSession: item.sessionID)
      try? await library.recordRun(entry.id, sessionID: sessionID, error: nil)
      if entry.kind != .task, draft.recurrence == nil { try? await library.deleteSchedule(entry.id) }
    } catch let error as ProtocolError where error.code == .busy {
      let retry = now.addingTimeInterval(Self.retry)
      if entry.kind == .task { retries[entry.id] = retry }
      try? await library.retryFire(entry.id, at: retry)
    } catch let error as ProtocolError where error.code == .notFound && entry.kind != .task {
      // The session it was for is gone.
      try? await library.deleteSchedule(entry.id)
    } catch {
      try? await library.recordRun(entry.id, sessionID: nil, error: ProtocolError(error).message)
    }
    return true
  }

  /// A channel's timer is held, still due, while its chat is in the Trash or the channel may not use timers.
  private static func mayFire(_ timer: Library.ChannelTimer, _ tools: ChannelsWovenTools) -> Bool {
    !timer.trashed && tools.allows(timer.channelID) && tools.groups(for: timer.channelID).contains(.timers)
  }

  /// Delivers a channel chat's timer or wake-up, and has the next pass look at it again.
  private func fire(_ item: Library.RunnableSchedule, due: Date) async {
    let id = item.entry.id
    let wait: TimeInterval? = switch await deliver(item, due: due) {
    case .settled: nil
    case .refused: Self.retry
    case .unanswered: channelRetries[id].map { min($0.wait * 2, Self.longestRetry) } ?? Self.retry
    }
    channelRetries[id] = wait.map { (item.stamp, now().addingTimeInterval($0), $0) }
    delivering.remove(item.entry.id)
    poke()
  }

  private enum ChannelDelivery {
    /// Delivered, or no longer to be, or its channel does not run here now (`notRunning`).
    case settled
    /// To be tried again: the chat is in a turn, or its runtime did not take it, or not in time.
    case refused
    /// The same, but its runtime said nothing, or has not dealt with the one before yet.
    case unanswered
  }

  /// Sends a channel chat's timer or wake-up to it, then moves the entry on.
  private func deliver(_ item: Library.RunnableSchedule, due: Date) async -> ChannelDelivery {
    let entry = item.entry
    let accepted: Date
    do {
      guard let channels else { return .refused }
      let expires = now().addingTimeInterval(Self.channelDelivery)
      // As they are now: the pass may have read them a while ago.
      guard let timer = try await library.channelTimers(held: Set(await channels.host.heldChannels))[entry.id],
            timer.stamp == item.stamp,
            Self.mayFire(timer, try await library.channelsWovenTools()) else { return .settled }
      let changes = channelChanges
      // One still starting does not run it yet, and says when it does.
      guard await channels.host.isReady else { return rest(timer.channelID, since: changes) }
      // Straight to the runtime here, wherever the library says the channel is: only it knows whether it runs it.
      let reply = try await channels.host.runtimeCall(.object([
        "type": .string("message.send"), "channelId": .string(timer.channelID), "conversationId": .integer(Int64(timer.conversationID)),
        "text": .string(entry.draft.prompt), "context": .string(Self.channelContext(entry)),
        "from": .object(["name": .string(Self.senderName(entry.draft.title)),
                         "source": .string(entry.kind == .wakeUp ? "wakeUp" : "timer")]),
        "whenBusy": .string("reject"),
        "deliveryId": .string("timer:\(entry.id)@\(Int64((due.timeIntervalSince1970 * 1000).rounded()))"),
        "expiresAt": .integer(Int64((expires.timeIntervalSince1970 * 1000).rounded())),
      ]), limit: channels.wait)
      if reply["notRunning"] != nil { return rest(timer.channelID, since: changes) }
      if reply["busy"]?.bool == true || reply["expired"]?.bool == true { return .refused }
      if reply["pending"]?.bool == true { return .unanswered }
      // Its answer can be late, or to one it had accepted before: what came due since is still to fire.
      // By whichever machine's clock, never before it was due: this occurrence is done.
      accepted = max(reply["acceptedAt"]?.int.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? now(), due)
    } catch {
      let error = ProtocolError(error)
      if !stopped, entry.state?.lastError != error.message {
        try? await library.recordRun(entry.id, sessionID: nil, error: error.message)
      }
      return error == ChannelsHost.didNotAnswer ? .unanswered : .refused
    }
    if entry.draft.recurrence == nil {
      // One changed meanwhile, on any machine, is looked at again as it is now.
      return (try? await library.deleteSchedule(entry.id, stamp: item.stamp)) != nil ? .settled : .refused
    }
    // From when it was accepted, which can be long after it was due.
    let next = entry.draft.firstOccurrence(after: accepted)
    return (try? await library.takeFire(entry.id, due: due, next: next, at: accepted, stamp: item.stamp)) != nil
      ? .settled : .refused
  }

  /// The channel does not run here now: its timers wait, unless a change was announced since it was asked.
  private func rest(_ channelID: String, since changes: Int) -> ChannelDelivery {
    if changes == channelChanges { notRunning[channelID] = now().addingTimeInterval(Self.recheckChannel) }
    return .settled
  }

  /// A title as the channels runtime takes a sender's name: at most 200 UTF-16 units.
  private static func senderName(_ title: String) -> String {
    var name = title
    while name.utf16.count > 200 { name.removeLast() }
    return name
  }

  /// What the model is told beside a channel's timer or wake-up; the chat shows its prompt alone.
  private static func channelContext(_ entry: ScheduleEntry) -> String {
    switch entry.kind {
    case .wakeUp:
      "You asked to be woken now (\(entry.draft.startsAt.formatted(.iso8601))). This is your message to yourself, not one from the user."
    default:
      "A timer you set has fired. This is its instruction to yourself, not a message from the user."
    }
  }

  /// Sends the entry's prompt where it goes and returns that session.
  private func deliver(_ entry: ScheduleEntry, ownSession: String?) async throws -> String {
    let draft = entry.draft
    let here = library.machineID
    switch entry.kind {
    case .timer, .wakeUp:
      guard let sessionID = draft.sessionID else { throw ProtocolError(.notFound, "This entry has no session.") }
      let source: ItemSource = entry.kind == .timer ? .timer : .wakeUp
      try await sessions.host(for: sessionID).send(draft.prompt, attachments: [],
                                                   author: ItemAuthor(channelID: nil, name: draft.title, source: source),
                                                   delivered: Self.delivered(entry), steers: false)
      return sessionID
    case .task:
      let author = ItemAuthor(channelID: nil, name: draft.title, source: .scheduledTask)
      // The session this machine's runs continue: the one it last ran in here, else the one chosen for the task.
      var projectID: String?
      if let id = draft.projectID { projectID = try await library.project(id)?.id }
      if !draft.newSessionEachRun, let sessionID = ownSession ?? draft.sessionID,
         let session = try await library.session(sessionID), session.machineID == here, session.runtime == draft.runtime,
         try await Self.project(of: session, library: library) == projectID {
        do {
          try await sessions.host(for: sessionID).send(draft.prompt, attachments: [], author: author, delivered: draft.prompt,
                                                       steers: false)
          return sessionID
        } catch let error as ProtocolError where error.code == .nativeSessionGone {
          // The runtime lost that chat's session: the task goes on in a new one.
        }
      }
      guard let runtime = draft.runtime else { throw ProtocolError(.badRequest, "This task has no runtime.") }
      // The folder chosen last in the task's project on this machine.
      var folderID: String?
      if let projectID { folderID = try await library.currentFolder(of: projectID, on: here)?.id }
      var directory = draft.directory
      var isDirectory: ObjCBool = false
      if let path = directory, !FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) || !isDirectory.boolValue {
        directory = nil
      }
      let session = try await sessions.create(runtime: runtime, title: draft.title, folderID: folderID, directory: directory,
                                              scheduleID: entry.id)
      let host = try await sessions.host(for: session.id)
      let choices = SessionChoices(model: draft.model, thinking: draft.thinking, permission: draft.permission)
      // Never send the task under defaults after a requested setting was refused.
      if !choices.isEmpty { _ = try await sessions.choose(choices, kind: runtime, host: host) }
      if !draft.newSessionEachRun { try? await library.recordRun(entry.id, sessionID: session.id, error: nil) }
      try await host.send(draft.prompt, attachments: [], author: author, delivered: draft.prompt)
      return session.id
    }
  }

  /// The project a session's folder is in now, if any.
  private static func project(of session: Session, library: Library) async throws -> String? {
    guard let folderID = session.folderID, let folder = try await library.folder(folderID), !folder.projectID.isEmpty else {
      return nil
    }
    return folder.projectID
  }

  /// What the runtime is told when a timer or wake-up reaches it.
  static func delivered(_ entry: ScheduleEntry) -> String {
    switch entry.kind {
    case .wakeUp:
      "You asked to be woken now (\(entry.draft.startsAt.formatted(.iso8601))). Your message to yourself:\n\n\(entry.draft.prompt)"
    default:
      "A timer you set has fired. Its instruction:\n\n\(entry.draft.prompt)"
    }
  }
}

// MARK: Routes

/// The claims of other machines' servers; the core saves, lists and deletes the entries.
func registerScheduledRuns(_ router: inout Router, library: Library) {
  router.on(ClaimScheduledRun.self) { request, caller in
    guard caller.hello.role == .server else { throw ProtocolError(.refused, "Only another machine's server claims a run.") }
    return try await library.yieldOccurrence(request.scheduleID, due: request.dueAt, to: caller.hello.machine.id)
  }
}
