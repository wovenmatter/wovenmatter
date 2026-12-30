import Foundation
import WovenLibrary
import WovenProtocol

/// Every scheduler entry, read from this host's library, which holds them all
/// through sync. A task belongs to its project, so any host saves and deletes
/// it, a device too, though no device runs one.
package func registerSchedules(_ router: inout Router, library: Library, sessions: SessionManager) {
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

/// Entries, for the routes and the Woven tools alike.
package enum ScheduleBook {
  /// Checks a draft and saves it: any task or channel's timer, or a timer or wake-up of this machine. `by`
  /// is the session writing it, or nil for the person.
  package static func save(_ id: String?, _ draft: ScheduleDraft, by sessionID: String? = nil, library: Library,
                   sessions: SessionManager) async throws -> ScheduleEntry {
    var draft = draft
    let here = library.machineID
    guard draft.kind == .task || draft.isOfChannel || draft.machineID == here else {
      throw ProtocolError(.notOwner, "Another machine runs this entry; ask its server.", machineID: draft.machineID)
    }
    if let id, let existing = try await library.schedule(id) {
      guard existing.kind == .task || existing.draft.isOfChannel || existing.machineID == here else {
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
      // A task runs on a machine, never on an iPhone or iPad in the project.
      let machines = Set(try await library.machines().map(\.id))
      if let projectID = draft.projectID {
        guard let project = try await library.project(projectID) else { throw ProtocolError(.notFound, "No project \(projectID).") }
        if draft.machineID.isEmpty {
          draft.machineID = ([project.defaultMachineID].compactMap { $0 } + project.machineIDs).first(where: machines.contains) ?? here
        }
      }
      if draft.machineID.isEmpty { draft.machineID = here }
      guard machines.contains(draft.machineID) else {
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
      draft.projectID = nil
      guard !draft.prompt.isEmpty else { throw ProtocolError(.badRequest, "Say what the session should be told.") }
      // The most the channels runtime takes (`message.send`'s text, in UTF-16 units).
      guard !draft.isOfChannel || draft.prompt.utf16.count <= 100_000 else {
        throw ProtocolError(.badRequest, "That is too long: at most 100,000 characters. Save the details in a file or note and name it here.")
      }
      guard let sessionID = draft.sessionID, let session = try await library.session(sessionID) else {
        throw ProtocolError(.notFound, "A timer or wake-up needs the session it is for.")
      }
      guard draft.isOfChannel || session.machineID == here else {
        throw await notOwner(session.machineID, "That session runs on another machine.", library: library)
      }
      if draft.title.isEmpty { draft.title = draft.kind == .timer ? "Timer" : "Wake-up" }
    }
    return try await library.saveSchedule(id: id, draft, by: sessionID)
  }

  /// Deletes an entry, or one occurrence of a series: any task or channel's timer, or a timer or
  /// wake-up this machine runs.
  package static func delete(_ id: String, occurrence: Int?, library: Library) async throws {
    guard let entry = try await library.schedule(id) else { return }
    guard entry.kind == .task || entry.draft.isOfChannel || entry.machineID == library.machineID else {
      throw ProtocolError(.notOwner, "Another machine runs this entry; ask its server.", machineID: entry.machineID)
    }
    if let occurrence, entry.draft.recurrence != nil {
      try await library.excludeOccurrence(id, occurrence)
    } else {
      try await library.deleteSchedule(id)
    }
  }
}
