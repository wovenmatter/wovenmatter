import Foundation
import WovenLibrary
import WovenProtocol

/// This machine's one scheduler. Timers and wake-ups are rows of `schedules` that
/// belong to this machine; it alone fires them. A scheduled task belongs to its
/// workspace and runs on its preferred device while that is online, else on the first
/// of the workspace's devices that is, in the order they joined it.
///
/// - When an entry next fires is kept in `schedule_state`, worked out from
///   the entry each time the entry changes: its first occurrence after the
///   last one fired, and never more than a minute in the past, so an entry
///   created or edited with a start already gone does not fire for it. Every
///   machine works it out for every task, and moves it on when another machine
///   records a run in `schedule_runs`.
/// - An occurrence is taken for firing in one write that also moves the entry on
///   to its next occurrence and, for a task, records the run for every machine, and
///   only then delivered. A server that stops at any point therefore never fires an
///   occurrence twice, and no machine runs a task's occurrence another has run.
/// - A machine that has just started fires no task until it has pulled from every
///   machine it can reach, so it knows what they ran while it was away.
/// - Missed runs: an entry that came due while its machines were off fires once,
///   late, when one that runs it is back, and then carries on from its first
///   occurrence after now. Missed occurrences are not each run.
/// - A timer, wake-up or task whose session is in a turn is tried again a
///   little later; it never steers that turn. A one-time timer or wake-up
///   is deleted once delivered.
actor Scheduler {
  /// How far into the past a new or edited entry's start still counts.
  static let grace: TimeInterval = 60
  /// How soon an occurrence whose session was busy is tried again.
  static let retry: TimeInterval = 10
  /// The longest the scheduler sleeps without looking again.
  static let longestSleep: TimeInterval = 60
  /// How soon a task due on another machine is looked at again, in case that one has gone.
  static let recheck: TimeInterval = 15

  private let library: Library
  private let sessions: SessionManager
  private let now: @Sendable () -> Date
  private let online: @Sendable () async -> Set<String>
  private let settled: @Sendable () async -> Bool
  private var loop: Task<Void, Never>?
  private var watcher: Task<Void, Never>?
  private var sleeper: Task<Void, Never>?
  private var poked = false
  private var stopped = false

  /// `online`: the machines that can be reached now, this one included. `settled`: this
  /// server has pulled once from every machine it could reach since it started.
  init(library: Library, sessions: SessionManager, now: @escaping @Sendable () -> Date,
       online: @escaping @Sendable () async -> Set<String>, settled: @escaping @Sendable () async -> Bool) {
    self.library = library
    self.sessions = sessions
    self.now = now
    self.online = online
    self.settled = settled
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
    guard let items = try? await library.runnableSchedules() else { return Self.longestSleep }
    let now = now()
    var soonest = Self.longestSleep
    var reachable: Set<String>?
    for item in items {
      // A chat moved to Trash has its timers and wake-ups paused; restoring it leaves them paused.
      if item.entry.kind == .timer || item.entry.kind == .wakeUp, item.entry.draft.enabled,
         let sessionID = item.entry.draft.sessionID, (try? await library.session(sessionID))??.archived == true {
        var draft = item.entry.draft
        draft.enabled = false
        _ = try? await ScheduleBook.save(item.entry.id, draft, library: library, sessions: sessions)
        continue
      }
      var next = item.entry.state?.nextFireAt
      // Another machine ran this occurrence, or a later one.
      let ranElsewhere = item.stateStamp != nil && item.run.map { run in next.map { run.dueAt >= $0 } ?? false } ?? false
      if item.stateStamp != item.stamp || ranElsewhere {
        let floor = item.stateStamp != item.stamp ? now.addingTimeInterval(-Self.grace) : .distantPast
        let after = [item.entry.state?.lastFiredAt, item.firedAt, item.run?.dueAt, item.run?.ranAt, floor].compactMap { $0 }.max()!
        next = item.entry.draft.enabled ? item.entry.draft.firstOccurrence(after: after) : nil
        guard (try? await library.setNextFire(item.entry.id, at: next, stamp: item.stamp)) != nil else { continue }
      }
      guard let due = next else { continue }
      guard due <= now else {
        soonest = min(soonest, due.timeIntervalSince(now))
        continue
      }
      if item.entry.kind == .task {
        guard await settled() else {
          soonest = min(soonest, 1)
          continue
        }
        if reachable == nil { reachable = await online() }
        guard await runner(of: item.entry, online: reachable!) == library.machineID else {
          soonest = min(soonest, Self.recheck)
          continue
        }
      }
      // Look again at once: what it fired may come due again soon.
      if await fire(item, due: due, at: now) { soonest = 0 }
    }
    return poked ? 0 : soonest
  }

  /// The machine that runs a task now: its preferred device while online, else the
  /// first of its workspace's devices online, in the order they joined it.
  private func runner(of entry: ScheduleEntry, online: Set<String>) async -> String? {
    var devices = [entry.draft.machineID]
    if let id = entry.draft.workspaceID, let workspace = try? await library.workspace(id) {
      devices += workspace.machineIDs.filter { $0 != entry.draft.machineID }
    }
    return devices.first(where: online.contains)
  }

  /// Returns whether it took the occurrence.
  private func fire(_ item: Library.RunnableSchedule, due: Date, at now: Date) async -> Bool {
    let entry = item.entry
    let draft = entry.draft
    let next = draft.recurrence == nil ? nil : draft.firstOccurrence(after: now)
    guard (try? await library.takeFire(entry.id, due: due, next: next, at: now)) == true else { return false }
    do {
      let sessionID = try await deliver(entry, run: item.run)
      try? await library.recordRun(entry.id, sessionID: sessionID, error: nil)
      if entry.kind != .task, draft.recurrence == nil { try? await library.deleteSchedule(entry.id) }
    } catch let error as ProtocolError where error.code == .busy {
      try? await library.retryFire(entry.id, at: now.addingTimeInterval(Self.retry))
    } catch let error as ProtocolError where error.code == .notFound && entry.kind != .task {
      // The session it was for is gone.
      try? await library.deleteSchedule(entry.id)
    } catch {
      try? await library.recordRun(entry.id, sessionID: nil, error: ProtocolError(error).message)
    }
    return true
  }

  /// Sends the entry's prompt where it goes and returns that session.
  private func deliver(_ entry: ScheduleEntry, run: ScheduleRun?) async throws -> String {
    let draft = entry.draft
    let here = library.machineID
    switch entry.kind {
    case .timer, .wakeUp:
      guard let sessionID = draft.sessionID else { throw ProtocolError(.notFound, "This entry has no session.") }
      let source: ItemSource = entry.kind == .timer ? .timer : .wakeUp
      try await sessions.host(for: sessionID).send(draft.prompt, attachments: [],
                                                   author: ItemAuthor(botID: nil, name: draft.title, source: source),
                                                   delivered: Self.delivered(entry), steers: false)
      return sessionID
    case .task:
      let author = ItemAuthor(botID: nil, name: draft.title, source: .scheduledTask)
      // The session this machine's runs continue: the one it last ran in, else the one chosen for the task.
      if !draft.newSessionEachRun, let sessionID = run?.sessions[here] ?? draft.sessionID,
         let session = try await library.session(sessionID), session.machineID == here, session.runtime == draft.runtime {
        do {
          try await sessions.host(for: sessionID).send(draft.prompt, attachments: [], author: author, delivered: draft.prompt,
                                                       steers: false)
          return sessionID
        } catch let error as ProtocolError where error.code == .nativeSessionGone {
          // The runtime lost that chat's session: the task goes on in a new one.
        }
      }
      guard let runtime = draft.runtime else { throw ProtocolError(.badRequest, "This task has no runtime.") }
      // The folder chosen last in the task's workspace on this machine.
      var folderID: String?
      if let workspaceID = draft.workspaceID { folderID = try await library.currentFolder(of: workspaceID, on: here)?.id }
      var directory = draft.directory
      var isDirectory: ObjCBool = false
      if let path = directory, !FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) || !isDirectory.boolValue {
        directory = nil
      }
      let session = try await sessions.create(runtime: runtime, title: draft.title, folderID: folderID, directory: directory)
      if !draft.newSessionEachRun { try? await library.recordRun(entry.id, sessionID: session.id, error: nil) }
      let host = try await sessions.host(for: session.id)
      let choices = SessionChoices(model: draft.model, thinking: draft.thinking, permission: draft.permission)
      if !choices.isEmpty { _ = try? await host.configure(choices) }
      try await host.send(draft.prompt, attachments: [], author: author, delivered: draft.prompt)
      return session.id
    }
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

// MARK: Entries, for the routes and the Woven tools alike

enum ScheduleBook {
  /// Checks a draft and saves it: any task, or a timer or wake-up of this machine. `by`
  /// is the session writing it, or nil for the person.
  static func save(_ id: String?, _ draft: ScheduleDraft, by sessionID: String? = nil, library: Library,
                   sessions: SessionManager) async throws -> ScheduleEntry {
    var draft = draft
    let here = library.machineID
    guard draft.kind == .task || draft.machineID == here else {
      throw ProtocolError(.notOwner, "Another machine runs this entry; ask its server.", machineID: draft.machineID)
    }
    if let id, let existing = try await library.schedule(id) {
      guard existing.kind == .task || existing.machineID == here else {
        throw ProtocolError(.notOwner, "Another machine runs this entry; ask its server.", machineID: existing.machineID)
      }
      guard existing.kind == draft.kind else { throw ProtocolError(.badRequest, "An entry keeps its kind.") }
    }
    draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
    draft.prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard TimeZone(identifier: draft.timeZone) != nil else { throw ProtocolError(.badRequest, "Unknown time zone \(draft.timeZone).") }
    if let recurrence = draft.recurrence, !(1...10_000).contains(recurrence.interval) {
      throw ProtocolError(.badRequest, "A repeat interval is 1 to 10,000.")
    }
    switch draft.kind {
    case .task:
      guard !draft.title.isEmpty, !draft.prompt.isEmpty else { throw ProtocolError(.badRequest, "A task needs a title and a prompt.") }
      if let workspaceID = draft.workspaceID {
        guard let workspace = try await library.workspace(workspaceID) else { throw ProtocolError(.notFound, "No workspace \(workspaceID).") }
        draft.workspaceID = workspace.id
        if draft.machineID.isEmpty { draft.machineID = workspace.defaultMachineID ?? workspace.machineIDs.first ?? here }
      }
      if draft.machineID.isEmpty { draft.machineID = here }
      guard try await library.machines().contains(where: { $0.id == draft.machineID }) else {
        throw ProtocolError(.notFound, "No device \(draft.machineID).")
      }
      if let sessionID = draft.sessionID, let session = try await library.session(sessionID) {
        guard session.machineID == draft.machineID else {
          throw ProtocolError(.badRequest, "That session runs on another device than the task prefers.")
        }
        draft.runtime = draft.runtime ?? session.runtime
      }
      // The runtime is checked where this server can see it: on its own device.
      guard let runtime = draft.runtime else { throw ProtocolError(.badRequest, "A task needs a runtime.") }
      if draft.machineID == here, await !sessions.supports(runtime) {
        throw ProtocolError(.badRequest, await sessions.missing(runtime.rawValue))
      }
      if let directory = draft.directory, directory.isEmpty || !directory.hasPrefix("/") {
        guard directory.isEmpty else { throw ProtocolError(.badRequest, "A working directory is an absolute path.") }
        draft.directory = nil
      }
    case .timer, .wakeUp:
      draft.workspaceID = nil
      guard !draft.prompt.isEmpty else { throw ProtocolError(.badRequest, "Say what the session should be told.") }
      guard let sessionID = draft.sessionID, let session = try await library.session(sessionID) else {
        throw ProtocolError(.notFound, "A timer or wake-up needs the session it is for.")
      }
      guard session.machineID == here else {
        throw ProtocolError(.notOwner, "That session runs on another machine.", machineID: session.machineID)
      }
      if draft.title.isEmpty { draft.title = draft.kind == .timer ? "Timer" : "Wake-up" }
    }
    return try await library.saveSchedule(id: id, draft, by: sessionID)
  }

  /// Deletes an entry, or one occurrence of a series: any task, or a timer or wake-up
  /// this machine runs.
  static func delete(_ id: String, occurrence: Int?, library: Library) async throws {
    guard let entry = try await library.schedule(id) else { return }
    guard entry.kind == .task || entry.machineID == library.machineID else {
      throw ProtocolError(.notOwner, "Another machine runs this entry; ask its server.", machineID: entry.machineID)
    }
    if let occurrence, entry.draft.recurrence != nil {
      try await library.excludeOccurrence(id, occurrence)
    } else {
      try await library.deleteSchedule(id)
    }
  }
}

func registerSchedules(_ router: inout Router, library: Library, sessions: SessionManager) {
  router.on(ListSchedules.self) { _, _ in
    try await library.schedules()
  }
  router.on(SaveSchedule.self) { request, _ in
    try await ScheduleBook.save(request.id, request.draft, library: library, sessions: sessions)
  }
  router.on(DeleteSchedule.self) { request, _ in
    try await ScheduleBook.delete(request.id, occurrence: request.occurrence, library: library)
    return Done()
  }
}
