import Foundation
import WovenLibrary
import WovenProtocol

// The scheduler's and goals' entries in the one Woven tool catalog.
// Bots keep their own schedules in the bots' database, so these are not
// offered to them.

private func schema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
  .object(["type": .string("object"), "properties": .object(properties),
           "required": .array(required.map(JSONValue.string)), "additionalProperties": .bool(false)])
}

private func text(_ description: String) -> JSONValue {
  .object(["type": .string("string"), "description": .string(description)])
}

private func integer(_ description: String) -> JSONValue {
  .object(["type": .string("integer"), "description": .string(description)])
}

private func flag(_ description: String) -> JSONValue {
  .object(["type": .string("boolean"), "description": .string(description)])
}

private let scheduleKinds = ScheduleKind.allCases.map(\.rawValue)
private let repeatUnits = Recurrence.Unit.allCases.map(\.rawValue)

private let taskFields: [String: JSONValue] = [
  "title": text("A short title."),
  "prompt": text("What the agent is told on each run: everything it needs."),
  "startsAt": text("The first run, as ISO 8601 with a time zone offset, e.g. 2026-11-21T09:00:00-08:00."),
  "timeZone": text("The IANA time zone repeats keep to, e.g. America/Los_Angeles (default: the machine's)."),
  "repeatUnit": .object(["type": .string("string"), "enum": .array((repeatUnits + ["none"]).map(JSONValue.string)),
                         "description": .string("Repeat every `repeatInterval` of these; use none to stop repeating.")]),
  "repeatInterval": integer("How many units between runs (1 to 10000). Editing just this value keeps the unit."),
  "runtime": text("The runtime, as `list_places` names it (codex, claudeCode, grokBuild, openCode, piDurable)."),
  "projectID": text("Run in this project, in its current folder on the device running it."),
  "machineID": text("The preferred device: it runs there while that is online, else on the project's first online device. Default: the project's default device, else this one."),
  "details": text("Optional description shown alongside the title."),
  "directory": text("Absolute working directory on the running device. If unavailable, use the project folder."),
  "newSessionEachRun": flag("Start a new session for every run instead of continuing one."),
  "enabled": flag("Whether it runs (default true)."),
].merging(choiceInputs) { first, _ in first }

private func date(_ value: String?, _ key: String) throws -> Date? {
  guard let value else { return nil }
  let parser = ISO8601DateFormatter()
  if let date = parser.date(from: value) { return date }
  parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  if let date = parser.date(from: value) { return date }
  throw ToolFailure("`\(key)` is not an ISO 8601 time with an offset: \(value).")
}

private extension ToolRequest {
  /// Both task tools use the same settings. Omission on edit keeps the stored
  /// value, while an explicit empty choice goes back to the runtime default.
  func applyTaskSettings(to draft: inout ScheduleDraft) async throws {
    if let details = arguments.optionalString("details") { draft.details = details }
    if let directory = arguments.optionalString("directory") { draft.directory = directory.isEmpty ? nil : directory }
    if let unit = arguments.optionalString("repeatUnit") {
      if unit.isEmpty || unit == "none" {
        draft.recurrence = nil
      } else if let value = Recurrence.Unit(rawValue: unit) {
        draft.recurrence = Recurrence(unit: value, interval: draft.recurrence?.interval ?? 1)
      } else {
        throw ToolFailure("Unknown repeat unit \(unit).")
      }
    }
    if let interval = arguments.int("repeatInterval") {
      guard draft.recurrence != nil else { throw ToolFailure("A repeat interval needs a repeat unit.") }
      draft.recurrence?.interval = interval
    }

    guard let runtime = draft.runtime else { throw ToolFailure("A task needs a runtime.") }
    let choices = tools.sessions.named(try arguments.sessionChoices(), kind: runtime, current: draft.model)
    if arguments.optionalString("model") != nil { draft.model = choices.model }
    if Arguments.thinkingNames.contains(where: { arguments.optionalString($0) != nil }) { draft.thinking = choices.thinking }
    if arguments.optionalString("permission") != nil { draft.permission = choices.permission }
    if let mode = draft.permission, caller.isChatSession {
      let ranks = PermissionRanks(await tools.sessions.runtime(runtime)?.permissionRanks)
      guard ranks.rank(mode) <= (caller.permissionRank ?? 0) else {
        throw ToolFailure("The scheduled permission mode cannot be broader than your own.")
      }
    }
  }
}

/// A listing previews long prompts. Looking up one id returns its full text.
private let entryShape = Shape([
  "id": Field.string, "kind": Field.choice(scheduleKinds), "title": Field.string,
  "startsAt": Field.string, "timeZone": Field.string, "repeatUnit": Field.string, "repeatInterval": Field.integer,
  "runtime": Field.string, "sessionID": Field.string, "newSessionEachRun": Field.boolean, "disabled": Field.boolean,
  "machineID": Field.string, "projectID": Field.string, "nextFireAt": Field.string, "lastError": Field.string,
  "prompt": Field.string, "details": Field.string, "directory": Field.string,
  "model": Field.string, "thinking": Field.string, "permission": Field.string,
], required: ["id"])

private let scheduleListing = Shape(["schedules": Field.list(entryShape)], required: ["schedules"])

/// What a new or changed scheduler entry returns: its id, and when it fires.
private let scheduleActionShape = Shape(["scheduleID": Field.string, "firesAt": Field.string], required: ["scheduleID"])
private let deletedShape = Shape(["scheduleID": Field.string], required: ["scheduleID"])

private func fields(_ entry: ScheduleEntry, full: Bool) -> JSONValue {
  let draft = entry.draft
  return entryShape([
    "id": .string(entry.id), "kind": .string(entry.kind.rawValue), "title": .text(draft.title), "startsAt": .time(draft.startsAt),
    "timeZone": .text(draft.timeZone), "repeatUnit": draft.recurrence.map { .string($0.unit.rawValue) },
    "repeatInterval": draft.recurrence.map { .count($0.interval) }, "runtime": draft.runtime.map { .string($0.rawValue) },
    "sessionID": draft.sessionID.map(JSONValue.string), "newSessionEachRun": .bool(draft.newSessionEachRun),
    "disabled": .bool(!draft.enabled), "machineID": .string(entry.machineID),
    "projectID": draft.projectID.map(JSONValue.string),
    "nextFireAt": entry.state?.nextFireAt.map(JSONValue.time), "lastError": .text(entry.state?.lastError),
    "details": .text(full ? draft.details : String(draft.details.prefix(200))),
    "prompt": .text(full ? draft.prompt : String(draft.prompt.prefix(200))),
    "directory": .text(draft.directory), "model": .text(draft.model),
    "thinking": .text(draft.thinking), "permission": .text(draft.permission),
  ])
}

/// When an entry this machine saved fires next: its next time, else its start.
private func firesAt(_ entry: ScheduleEntry) -> JSONValue { .time(entry.state?.nextFireAt ?? entry.draft.startsAt) }

private extension ToolRequest {
  /// The calling session, which timers, wake-ups and goals are for.
  func callingSession() async throws -> Session {
    guard let sessionID = caller.sessionID, let session = try await tools.library.session(sessionID) else {
      throw ToolFailure("Only an agent session can use this.")
    }
    return session
  }
}

let scheduleTools: [WovenTool] = [
  WovenTool(
    name: "list_schedules",
    description: "The scheduler's entries on every machine: scheduled tasks, timers and wake-ups, with id, kind, title, when, repeat, runtime and, for this machine's, when each fires next.",
    input: schema(["scheduleID": text("Return just this entry with its full prompt and description instead of 200-character previews."),
                   "kind": .object(["type": .string("string"), "enum": .array(scheduleKinds.map(JSONValue.string)),
                                    "description": .string("Only this kind.")])]),
    output: scheduleListing.schema,
    readOnly: true,
    forBots: false,
    groups: [.scheduledTasks, .timers],
    run: { call in
      let id = call.arguments.optionalString("scheduleID")
      var entries: [ScheduleEntry]
      if let id {
        entries = try await call.tools.library.schedule(id).map { [$0] } ?? []
      } else {
        entries = try await call.tools.library.schedules()
      }
      if let kind = call.arguments.optionalString("kind") { entries = entries.filter { $0.kind.rawValue == kind } }
      return scheduleListing.result(["schedules": .array(entries.prefix(200).map { fields($0, full: id != nil) })])
    }),
  WovenTool(
    name: "create_scheduled_task",
    description: "Schedule a prompt to run in an agent session at a time, once or repeating; returns its `scheduleID`.\nEach run continues the task's session on the device running it (or starts a new one with `newSessionEachRun`). It runs on its preferred device, or on another of its project's devices while that one is offline, even while no one has the app open.",
    input: schema(taskFields, required: ["title", "prompt", "startsAt", "runtime"]),
    output: scheduleActionShape.schema,
    forBots: false,
    groups: [.scheduledTasks],
    run: { call in
      let tools = call.tools
      let arguments = call.arguments
      var draft = ScheduleDraft(
        machineID: arguments.optionalString("machineID") ?? "", kind: .task, title: try arguments.string("title"),
        prompt: try arguments.string("prompt"), newSessionEachRun: arguments.bool("newSessionEachRun") ?? false,
        runtime: RuntimeKind(rawValue: try arguments.string("runtime")), projectID: arguments.optionalString("projectID"),
        startsAt: try date(arguments.string("startsAt"), "startsAt")!,
        timeZone: arguments.optionalString("timeZone") ?? TimeZone.current.identifier,
        enabled: arguments.bool("enabled") ?? true)
      try await call.applyTaskSettings(to: &draft)
      let entry = try await ScheduleBook.save(nil, draft, by: call.caller.sessionID, library: tools.library, sessions: tools.sessions)
      return scheduleActionShape.result(["scheduleID": .string(entry.id), "firesAt": firesAt(entry)])
    }),
  WovenTool(
    name: "change_scheduled_task",
    description: "Change a scheduled task: give its id and only the fields to change. Clear details, directory, projectID, model, thinking or permission with an empty string. Session settings apply when starting a new session.",
    input: schema(taskFields
      .merging(["scheduleID": text("The task, from `list_schedules`.")]) { first, _ in first }, required: ["scheduleID"]),
    output: scheduleActionShape.schema,
    forBots: false,
    groups: [.scheduledTasks],
    run: { call in
      let tools = call.tools
      let arguments = call.arguments
      let id = try arguments.string("scheduleID")
      guard let entry = try await tools.library.schedule(id), entry.kind == .task else { throw ToolFailure("No scheduled task \(id).") }
      var draft = entry.draft
      if let projectID = arguments.optionalString("projectID") { draft.projectID = projectID.isEmpty ? nil : projectID }
      if let machineID = arguments.optionalString("machineID") { draft.machineID = machineID }
      if let title = arguments.optionalString("title") { draft.title = title }
      if let prompt = arguments.optionalString("prompt") { draft.prompt = prompt }
      if let startsAt = try date(arguments.optionalString("startsAt"), "startsAt") { draft.startsAt = startsAt }
      if let timeZone = arguments.optionalString("timeZone") { draft.timeZone = timeZone }
      if let runtime = arguments.optionalString("runtime") { draft.runtime = RuntimeKind(rawValue: runtime) }
      try await call.applyTaskSettings(to: &draft)
      if let each = arguments.bool("newSessionEachRun") { draft.newSessionEachRun = each }
      if let enabled = arguments.bool("enabled") { draft.enabled = enabled }
      let saved = try await ScheduleBook.save(id, draft, by: call.caller.sessionID, library: tools.library, sessions: tools.sessions)
      return scheduleActionShape.result(["scheduleID": .string(saved.id), "firesAt": firesAt(saved)])
    }),
  WovenTool(
    name: "delete_schedule",
    description: "Delete a scheduler entry (a scheduled task, timer or wake-up) by its id from `list_schedules`.\nSessions it already ran stay.",
    input: schema(["scheduleID": text("The entry.")], required: ["scheduleID"]),
    output: deletedShape.schema,
    forBots: false,
    groups: [.scheduledTasks, .timers],
    run: { call in
      let tools = call.tools
      let id = try call.arguments.string("scheduleID")
      guard let entry = try await tools.library.schedule(id) else { throw ToolFailure("No entry \(id).") }
      if entry.kind != .task, let forwarded = try await call.forward(to: entry.machineID) { return forwarded }
      try await ScheduleBook.delete(id, occurrence: nil, library: tools.library)
      return deletedShape.result(["scheduleID": .string(id)])
    }),
  WovenTool(
    name: "set_timer",
    description: "Have this session prompted again after a delay, with an instruction to yourself; returns its `scheduleID`.\nRepeats when `repeatMinutes` is given. Cancel it with `delete_schedule`.",
    input: schema(["afterSeconds": integer("Seconds from now until it fires."), "instruction": text("What you will be told when it fires."),
                   "repeatMinutes": integer("Fire again every this many minutes."), "title": text("A short name for it.")],
                  required: ["afterSeconds", "instruction"]),
    output: scheduleActionShape.schema,
    forBots: false,
    groups: [.timers],
    run: { call in
      let tools = call.tools
      let session = try await call.callingSession()
      guard let seconds = call.arguments.int("afterSeconds"), seconds >= 0 else { throw ToolFailure("Give `afterSeconds`, 0 or more.") }
      let repeatMinutes = call.arguments.int("repeatMinutes")
      let draft = ScheduleDraft(machineID: session.machineID, kind: .timer, title: call.arguments.optionalString("title") ?? "Timer",
                                prompt: try call.arguments.string("instruction"), sessionID: session.id,
                                startsAt: Date().addingTimeInterval(TimeInterval(seconds)),
                                recurrence: repeatMinutes.map { Recurrence(unit: .minute, interval: max($0, 1)) })
      let entry = try await ScheduleBook.save(nil, draft, by: session.id, library: tools.library, sessions: tools.sessions)
      return scheduleActionShape.result(["scheduleID": .string(entry.id), "firesAt": .time(entry.draft.startsAt)])
    }),
  WovenTool(
    name: "set_wake_up",
    description: "Have this session woken at a time with a message to yourself, e.g. to check on something later; returns its `scheduleID`.\nCancel it with `delete_schedule`.",
    input: schema(["at": text("When, as ISO 8601 with a time zone offset."), "message": text("What you will be told then.")],
                  required: ["at", "message"]),
    output: scheduleActionShape.schema,
    forBots: false,
    groups: [.timers],
    run: { call in
      let tools = call.tools
      let session = try await call.callingSession()
      let at = try date(call.arguments.string("at"), "at")!
      let draft = ScheduleDraft(machineID: session.machineID, kind: .wakeUp, title: "Wake-up",
                                prompt: try call.arguments.string("message"), sessionID: session.id, startsAt: at)
      let entry = try await ScheduleBook.save(nil, draft, by: session.id, library: tools.library, sessions: tools.sessions)
      return scheduleActionShape.result(["scheduleID": .string(entry.id), "firesAt": .time(at)])
    }),
  WovenTool(
    name: "goal_met",
    description: "Say that this session's goal is met, with what shows it.\nThe goal is cleared and you are no longer asked to continue toward it. Only call it when the goal truly is met.",
    input: schema(["evidence": text("What shows the goal is met.")], required: ["evidence"]),
    output: goalShape.schema,
    forBots: false,
    run: { call in
      let session = try await call.callingSession()
      if let forwarded = try await call.forward(to: session.machineID) { return forwarded }
      try await call.tools.sessions.host(for: session.id).goalMet(try call.arguments.string("evidence"))
      return goalShape.result(["cleared": .bool(true)])
    }),
]

/// `goal_met`: the goal is cleared.
private let goalShape = Shape(["cleared": Field.boolean], required: ["cleared"])
