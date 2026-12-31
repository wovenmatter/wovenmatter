import Foundation
import WovenLibrary
import WovenProtocol

// The one Woven tool catalog. Each entry is what an agent sees and how this
// server carries it out. These are the tools every host offers; a machine
// adds its own groups (places, channels, the UI's, the scheduler's).

/// The tools every host offers, in catalog order: sessions and their
/// subagents, visual replies, files handed to the person, notes and the
/// rest, and goals.
package let coreTools = sessionTools + sessionManagementTools + visualReplyTools + handedFileTools + artifactTools + [searchVault, readVaultFile]
package let goalTools = [goalMet]

// MARK: Schema helpers

package func schema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
  .object(["type": .string("object"), "properties": .object(properties),
           "required": .array(required.map(JSONValue.string)), "additionalProperties": .bool(false)])
}

package func text(_ description: String) -> JSONValue {
  .object(["type": .string("string"), "description": .string(description)])
}

package func choice(_ values: [String], _ description: String) -> JSONValue {
  .object(["type": .string("string"), "enum": .array(values.map(JSONValue.string)), "description": .string(description)])
}

package func integer(_ description: String) -> JSONValue {
  .object(["type": .string("integer"), "description": .string(description)])
}

package func flag(_ description: String) -> JSONValue {
  .object(["type": .string("boolean"), "description": .string(description)])
}

// MARK: Result helpers

/// The shape of an object in a tool's result: its part of the tool's output
/// schema, and the one way its values are made. A value leaves out nil and
/// false fields, and a field the shape does not declare stops a debug build,
/// so a schema and its values cannot drift. Schemas stay open (no
/// `additionalProperties: false`), so a runtime may add to a value, as Pi
/// Durable adds the images a script gets.
package struct Shape: Sendable {
  package let properties: [String: JSONValue]
  package let required: [String]

  package init(_ properties: [String: JSONValue], required: [String] = []) {
    self.properties = properties
    self.required = required
  }

  package var schema: JSONValue {
    var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
    if !required.isEmpty { schema["required"] = .array(required.map(JSONValue.string)) }
    return .object(schema)
  }

  /// A value of this shape.
  package func callAsFunction(_ fields: [String: JSONValue?]) -> JSONValue {
    var object: [String: JSONValue] = [:]
    for (key, value) in fields {
      assert(properties[key] != nil, "\(key) is not a field of this shape: \(properties.keys.sorted())")
      guard let value, value != .bool(false) else { continue }
      object[key] = value
    }
    return .object(object)
  }

  /// A tool's successful result whose value has these fields.
  package func result(_ fields: [String: JSONValue?], meta: JSONValue? = nil) -> ToolResult {
    .structured(self(fields), meta: meta)
  }

  /// This shape with more fields.
  package func adding(_ more: [String: JSONValue]) -> Shape {
    Shape(properties.merging(more) { _, added in added }, required: required)
  }
}

/// The types of a result's fields, for `Shape`.
package enum Field {
  package static let string: JSONValue = .object(["type": .string("string")])
  package static let integer: JSONValue = .object(["type": .string("integer")])
  package static let boolean: JSONValue = .object(["type": .string("boolean")])
  /// Any JSON object.
  package static let object: JSONValue = .object(["type": .string("object")])
  package static let strings: JSONValue = list(string)

  package static func choice(_ values: [String]) -> JSONValue {
    .object(["type": .string("string"), "enum": .array(values.map(JSONValue.string))])
  }

  package static func list(_ items: JSONValue) -> JSONValue { .object(["type": .string("array"), "items": items]) }
  package static func list(_ shape: Shape) -> JSONValue { list(shape.schema) }
}

/// A field's value from Swift's own types.
extension JSONValue {
  package static func time(_ date: Date) -> JSONValue { .string(date.formatted(.iso8601)) }
  package static func count(_ value: some BinaryInteger) -> JSONValue { .integer(Int64(value)) }
  /// A string, or nil when it is empty.
  package static func text(_ value: String?) -> JSONValue? { value.flatMap { $0.isEmpty ? nil : .string($0) } }
}

/// A result that is a list of one shape under one name: `{"sessions": [...]}`.
package struct Listing {
  package let name: String
  package let item: Shape
  package init(name: String, item: Shape) {
    self.name = name
    self.item = item
  }
  package var shape: Shape { Shape([name: Field.list(item)], required: [name]) }
  package func result(_ items: [JSONValue]) -> ToolResult { shape.result([name: .array(items)]) }
}

extension WovenTools {
  package func machineName(_ id: String) async -> String {
    id == machineID ? "this machine" : ((try? await library.machine(id))?.name ?? id)
  }

  /// Waits, a few seconds at most, until sync has brought another
  /// machine's new session here.
  package func waitForSession(_ id: String) async {
    for _ in 0..<400 {
      if (try? await library.session(id)) != nil { return }
      try? await Task.sleep(for: .milliseconds(25))
    }
  }

  package func session(_ id: String) async throws -> Session {
    guard let session = try await library.session(id) else { throw ToolFailure("No session \(id).") }
    return session
  }

  /// What the sessions are doing now, which is live state on each owner:
  /// this machine's, and those of each linked machine that answers; nil for
  /// a machine that did not.
  package func runStates(of machineIDs: Set<String>) async -> [String: [String: SessionRunState]] {
    var others = machineIDs
    others.remove(machineID)
    var result = others.isEmpty ? [:] : await host?.runStates(of: others) ?? [:]
    if machineIDs.contains(machineID) { result[machineID] = byID(sessions.board.current) }
    return result
  }

  private func byID(_ states: [SessionRunState]) -> [String: SessionRunState] {
    Dictionary(states.map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
  }
}

/// What a session is doing, as its result's fields: `state` is unknown while
/// its machine does not answer, and `awaitingPerson` says it waits on the person.
private let runStateFields: [String: JSONValue] = [
  "state": Field.choice(["idle", "running", "ended", "unknown"]), "awaitingPerson": Field.boolean,
]

private func runState(_ session: Session, in states: [String: [String: SessionRunState]]) -> [String: JSONValue?] {
  guard let known = states[session.machineID] else { return ["state": .string("unknown")] }
  guard let state = known[session.id] else { return ["state": .string("idle")] }
  switch state.run {
  case .running: return ["state": .string("running"), "awaitingPerson": .bool(state.awaiting != nil)]
  case .nativeSessionGone: return ["state": .string("ended")]
  case .idle: return ["state": .string("idle"), "awaitingPerson": .bool(state.awaiting != nil)]
  }
}

/// The model, thinking level and permission mode a session runs with, by
/// the runtime's own ids.
private let choiceFields: [String: JSONValue] = ["model": Field.string, "thinking": Field.string, "permission": Field.string]

private func choiceValues(_ model: String?, _ thinking: String?, _ permission: String?) -> [String: JSONValue?] {
  ["model": .text(model), "thinking": .text(thinking), "permission": .text(permission)]
}

/// The arguments that choose them. Runtimes call the thinking level the
/// reasoning or effort level too, so it is taken under each name.
package let choiceInputs: [String: JSONValue] = [
  "model": text("The model, by its id or name as `list_models` shows it."),
  "thinking": text("The thinking level, which runtimes also call the reasoning or effort level, by its id or name as `list_models` shows it."),
  "reasoning": text("The reasoning level: the same setting as `thinking`."),
  "effort": text("The effort level: the same setting as `thinking`."),
  "permission": text("The permission mode, by its id or name as `list_models` shows it."),
]

/// A session as a result shows it, with what it runs with. `you` marks the caller's own.
private let sessionShape = Shape([
  "id": Field.string, "title": Field.string, "runtime": Field.string, "machineID": Field.string, "machine": Field.string,
  "lastActivityAt": Field.string, "archived": Field.boolean, "you": Field.boolean,
].merging(runStateFields) { first, _ in first }.merging(choiceFields) { first, _ in first }, required: ["id"])

private let sessionListing = Listing(name: "sessions", item: sessionShape)

/// A subagent as `read_session` and `wait_session` show it: what it runs
/// with, and `status`: working, done, failed, stopped, interrupted (its
/// server stopped while it ran), idle (no turn has run), or what it waits on.
private let subagentShape = Shape([
  "sessionID": Field.string, "title": Field.string, "runtime": Field.string, "machineID": Field.string,
  "status": Field.choice(subagentStatuses),
].merging(choiceFields) { first, _ in first }, required: ["sessionID", "status"])
private let subagentStatuses = ["working", "needs approval", "needs input", "done", "failed", "stopped", "interrupted", "idle",
                                "unknown"]

/// What a session waits on, its parent and subagents, and what its last
/// finished turn came to, for an agent session's `read_session`.
private let subagentFields: [String: JSONValue] = [
  "awaiting": Field.choice(["approval", "question", "form"]), "parentID": Field.string,
  "managerID": Field.string, "independent": Field.boolean, "wake": Field.boolean,
  "waitingOnSubagents": Field.boolean, "outcome": Field.choice(["finished", "failed", "stopped", "interrupted"]),
  "result": Field.string, "subagents": Field.list(subagentShape),
]

/// A transcript: the session, then its items as text, one per line, and the
/// last item's sequence number, for `afterSequence`.
private let transcriptShape = sessionShape.adding(["text": Field.string, "lastSequence": Field.integer])
  .adding(subagentFields)

/// What `start_session` returns: the new session, the machine it runs on and
/// what it runs with; for an agent session, `next` says what to do now.
/// `pending`: its runtime is still opening, and the first message goes in once it has.
/// `alreadyStarted`: an earlier call with the same title and message started it.
private let startedShape = Shape(["sessionID": Field.string, "machineID": Field.string, "pending": Field.boolean,
                                  "independent": Field.boolean, "wake": Field.boolean,
                                  "alreadyStarted": Field.boolean, "next": Field.string].merging(choiceFields) { first, _ in first },
                                 required: ["sessionID"])
/// What `wait_session` returns: each subagent waited for, with its result or
/// question, whether the time ran out first, and what to do next.
private let waitedSubagentShape = subagentShape.adding([
  "outcome": Field.string, "result": Field.string, "promptID": Field.string, "question": Field.string,
])
private let waitedShape = Shape([
  "subagents": Field.list(waitedSubagentShape), "timedOut": Field.boolean, "next": Field.string,
], required: ["subagents"])
/// What `answer_session` returns.
private let answeredShape = Shape(["sessionID": Field.string, "promptID": Field.string], required: ["sessionID"])
/// What `configure_session` returns: what the session runs with now, and
/// whether a turn was running, which goes on as it started.
private let configuredShape = Shape(["sessionID": Field.string, "turnRunning": Field.boolean]
  .merging(choiceFields) { first, _ in first }, required: ["sessionID"])

/// An option a runtime offers, by its id, with its name.
private let optionShape = Shape(["id": Field.string, "name": Field.string, "detail": Field.string], required: ["id"])
/// A model: `thinkingLevels` is missing while it has not run on this machine or another.
private let modelShape = optionShape.adding(["thinkingLevels": Field.list(optionShape)])
/// What a runtime offers on a machine, and what a new session there starts
/// with when nothing is chosen. `optionsUnknown`: no machine has run it yet.
private let runtimeOptionsShape = Shape([
  "runtime": Field.string, "models": Field.list(modelShape), "permissionModes": Field.list(optionShape),
  "newSession": Shape(choiceFields).schema, "optionsUnknown": Field.boolean,
], required: ["runtime"])
private let modelsShape = Shape([
  "machineID": Field.string, "machine": Field.string, "runtimes": Field.list(runtimeOptionsShape), "session": sessionShape.schema,
], required: ["runtimes"])

private func option(_ option: SessionOption) -> JSONValue {
  optionShape(["id": .string(option.id), "name": .text(option.name), "detail": .text(option.detail)])
}
/// What `send_to_session` returns. `pending`: the session's runtime is still opening, and the message goes in once it has.
private let sentShape = Shape(["sessionID": Field.string, "pending": Field.boolean], required: ["sessionID"])
/// What `stop_session` returns: `stopped` says a turn was running, and `state` what the session does now.
private let stoppedShape = Shape(["sessionID": Field.string, "stopped": Field.boolean].merging(runStateFields) { first, _ in first },
                                 required: ["sessionID", "state"])

/// Whether the person agreed to move the caller's chat, and what to do now.
private let movingShape = Shape(["moving": Field.boolean, "note": Field.string], required: ["note"])

// MARK: Sessions

private let sessionTools: [WovenTool] = [
  WovenTool(
    name: "list_sessions",
    description: "List agent sessions (chats) on every machine, newest first: id, title, runtime, machine, last activity, and whether a turn is running.\nFilter by machine or by words in the title; a machine named is asked for its own sessions, which includes those it started a moment ago. `you` marks your own session.",
    input: schema(["machineID": text("Only this machine's sessions."), "query": text("Words the title contains."),
                   "includeArchived": flag("Include archived sessions.")]),
    output: sessionListing.shape.schema,
    readOnly: true,
    groups: [.history],
    run: { call in
      let tools = call.tools
      // The owner knows its sessions at once; the copy here waits on sync. One that does not answer has the copy.
      if let owner = call.arguments.optionalString("machineID"), let forwarded = try? await call.forward(to: owner, timeout: .seconds(5)) {
        return forwarded
      }
      var sessions = try await tools.library.sessions(machineID: call.arguments.optionalString("machineID"),
                                                      includeArchived: call.arguments.bool("includeArchived") ?? false)
      if let query = call.arguments.optionalString("query")?.lowercased(), !query.isEmpty {
        sessions = sessions.filter { $0.title.lowercased().contains(query) }
      }
      var result: [JSONValue] = []
      let shown = sessions.prefix(100)
      let states = await tools.runStates(of: Set(shown.map(\.machineID)))
      for session in shown {
        result.append(sessionShape(await tools.fields(of: session, caller: call.caller)
          .merging(runState(session, in: states)) { first, _ in first }))
      }
      return sessionListing.result(result)
    }),
  WovenTool(
    name: "read_session",
    description: "Read a session's saved transcript: whether a turn is running, then messages and tool calls in order, each with its sequence number.\nReturns the last `limit` items, or those after `afterSequence`, as `text`, and `lastSequence`. Works for any machine's session, and for channel chats.",
    input: schema(["sessionID": text("The session."), "afterSequence": integer("Only items after this sequence number."),
                   "limit": integer("At most this many items (default 40).")], required: ["sessionID"]),
    output: transcriptShape.schema,
    readOnly: true,
    groups: [.history],
    run: { call in
      let session = try await call.tools.session(try call.arguments.string("sessionID"))
      let limit = min(max(call.arguments.int("limit") ?? 40, 1), 200)
      var items = try await call.tools.library.items(sessionID: session.id, afterSequence: call.arguments.int("afterSequence") ?? 0)
      // A turn's end says nothing, so it neither shows nor takes a place in `limit`.
      items.removeAll { if case .notice(let notice) = $0.content { notice.kind == .turnEnded } else { false } }
      if call.arguments.int("afterSequence") == nil { items = Array(items.suffix(limit)) } else { items = Array(items.prefix(limit)) }
      let states = await call.tools.runStates(of: [session.machineID])
      let result = items.compactMap { transcriptLine($0) }
      var fields = await call.tools.fields(of: session, caller: call.caller).merging(runState(session, in: states)) { first, _ in first }
      fields["text"] = .string(result.joined(separator: "\n"))
      fields["lastSequence"] = items.last.map { .count($0.sequence) }
      if call.caller.channelID == nil {
        fields.merge(await call.tools.subagentFields(of: session, states: states, caller: call.caller)) { first, _ in first }
      }
      return transcriptShape.result(fields)
    }),
  WovenTool(
    name: "start_session",
    description: "Start a new agent session on a machine and give it a first message; returns its `sessionID` and the model, thinking level and permission mode it runs with.\nWhile its runtime takes long to open, it returns with `pending`: the session exists and the first message goes in once the runtime is open; do not start it again. A call that repeats one within ten minutes (same runtime, place, title, message, relationship and wake) returns the session that one started, with `alreadyStarted`.\nIt runs on that machine with the runtime given (from `list_places`). Choose the model, thinking level (also called the reasoning or effort level) and permission mode from `list_models`; each one left out is what a new chat with that runtime starts with there: the person's defaults, else what it was last used with. A choice the runtime does not take starts nothing and says what it offers. Use only when the work needs another agent. `read_session` shows how it is doing. Only the launching chat manages the session. It receives questions and, by default, results of turns it requests.",
    input: schema(["runtime": text("The runtime, as `list_places` names it (codex, claudeCode, grokBuild, openCode, piDurable)."),
                   "title": text("A short title."), "message": text("The first message: everything the agent needs."),
                   "projectID": text("Work in this project, in its folder on the machine; default the project of the chat that starts it."),
                   "machineID": text("Run on this machine; default where a new chat in the project given starts now, else this one."),
                   "independent": flag("Default false. Within a project set true only when the person explicitly requests an independent session. Always true across projects, and for a channel."),
                   "wake": flag("Report results of turns you request (default true). Questions still reach you when false.")]
                    .merging(choiceInputs) { first, _ in first },
                  required: ["runtime", "title", "message"]),
    output: startedShape.schema,
    forChannels: true,
    groups: [.sessions],
    run: { given in
      let tools = given.tools
      // A chat session's Stop during the start is checked where its own row is.
      let parentID = given.caller.isChatSession && !given.forwarded ? given.caller.sessionID : nil
      let underway = if let parentID { await tools.subagents.underway(from: parentID, to: nil) } else { Subagents.Underway?.none }
      let started: ToolResult
      let (call, owner, folderID) = try await tools.startingPlace(given)
      if let forwarded = try await call.forward(to: owner) {
        // The caller addresses the session next from here: this machine holds it before it hears.
        if let id = forwarded.structuredContent?["sessionID"]?.string { await tools.waitForSession(id) }
        started = forwarded
      } else {
        started = try await tools.startHere(call, folderID: folderID)
      }
      let childID = started.isError ? nil : started.structuredContent?["sessionID"]?.string
      guard let parentID, let underway else { return await tools.startedByChannel(started, call) }
      let result = await tools.subagentStarted(started, call)
      // Stop on this chat came while it started: it stops too.
      if let childID, let child = try? await tools.library.session(childID),
         await tools.subagents.went(from: parentID, to: child, underway) {
        throw ToolFailure("“\(child.title)” was started, then stopped with this chat, which was stopped meanwhile.")
      }
      return result
    }),
  WovenTool(
    name: "wait_session",
    description: "Wait for sessions you started to finish what you asked: at most `timeout` seconds (default 30, at most 45). Returns each one's status with its result, or the question it waits on.\nA timeout stops nothing. Use it only when you cannot go on without them: results arrive automatically when wake is enabled.",
    input: schema(["sessionIDs": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                          "description": .string("Sessions you manage. Defaults to working subagents. Name independent sessions explicitly.")]),
                   "timeout": integer("Seconds to wait at most (default 30, at most 45).")]),
    output: waitedShape.schema,
    readOnly: true,
    forChannels: false,
    groups: [.sessions],
    run: { call in
      let tools = call.tools
      guard call.caller.isChatSession, let own = call.caller.sessionID else {
        throw ToolFailure("Only an agent session waits for its subagents.")
      }
      let asked = call.arguments["sessionIDs"]?.array?.compactMap(\.string) ?? []
      let all = try await tools.library.subagents(of: own, includingIndependent: !asked.isEmpty)
      for id in asked where !all.contains(where: { $0.session.id == id }) {
        throw ToolFailure("Session \(id) is not your subagent: only the session that started one waits for it.")
      }
      let children = asked.isEmpty ? all.filter { $0.working || $0.waitingOnSubagents }.map(\.session.id) : asked
      guard !children.isEmpty else {
        return waitedShape.result(["subagents": .array([]), "next": .string("None of your subagents is working.")])
      }
      let seconds = min(max(call.arguments.int("timeout") ?? 30, 1), 45)
      let (progress, prompts, timedOut) = await tools.subagents.wait(own, for: children, timeout: .seconds(seconds))
      let approves = await tools.subagents.mayApprove(own)
      let states = await tools.runStates(of: Set(progress.map(\.session.machineID)))
      var listed: [JSONValue] = []
      for child in progress {
        var fields = await tools.subagentEntry(child, states: states)
        if let prompt = prompts[child.session.id] {
          fields["promptID"] = Subagents.tells(prompt, approves) ? .string(prompt.id) : nil
          fields["question"] = .string(Subagents.question(prompt, mayApprove: approves))
        } else if child.settled, !child.waitingOnSubagents, let turn = try? await tools.library.finishedTurn(of: child.session.id) {
          fields["outcome"] = .string(turn.outcome.rawValue)
          fields["result"] = .string(Subagents.result(turn))
        }
        listed.append(waitedSubagentShape(fields))
      }
      let next = timedOut
        ? "Some are still working. Unless you disabled reports, their results wake you when they are done: end your turn unless you cannot go on without them, then call `wait_session` again."
        : nil
      return waitedShape.result(["subagents": .array(listed), "timedOut": .bool(timedOut), "next": .text(next)])
    }),
  WovenTool(
    name: "answer_session",
    description: "Answer the question a session you started waits on, as the person would in its chat: an option's id, a written answer, or a form's values, by the `promptID` its question gave.\nAnswer it yourself from the task and the person's instructions. Only if you truly need the person, ask them in your own chat first, then answer with what they say; never guess. An approval you may give only when you were told you may: then allow it once, with the option you were given.",
    input: schema(["sessionID": text("The session you started."), "promptID": text("The question it waits on."),
                   "option": text("The id of the option chosen."), "text": text("A written answer."),
                   "values": .object(["type": .string("object"), "description": .string("A form's values, by field id.")])],
                  required: ["sessionID", "promptID"]),
    output: answeredShape.schema,
    forChannels: true,
    groups: [.sessions],
    run: { call in
      let tools = call.tools
      let session = try await tools.session(try call.arguments.string("sessionID"))
      guard try await tools.startedBy(call.caller, session) else {
        throw ToolFailure("Only the chat or channel that started a session answers its questions.")
      }
      let promptID = try call.arguments.string("promptID")
      let answer: PromptAnswer
      switch (call.arguments.optionalString("option"), call.arguments.optionalString("text"), call.arguments["values"]) {
      case (let option?, nil, nil): answer = .option(option)
      case (nil, let text?, nil): answer = .text(text)
      case (nil, nil, .object(let values)?): answer = .values(values)
      default: throw ToolFailure("Give one of `option`, `text` or `values`.")
      }
      if let forwarded = try await call.forward(to: session.machineID) { return forwarded }
      let host = try await tools.sessions.host(for: session.id)
      guard let prompt = await host.openPrompts.first(where: { $0.id == promptID }) else {
        throw ToolFailure("“\(session.title)” no longer waits on that question: it was answered or dismissed.")
      }
      if prompt.kind == .approval {
        // Only once, and only what the caller's own mode lets through: never more than it could do itself.
        let mayApprove = call.caller.channelID != nil || (call.caller.permissionRank ?? 0) >= 3
        guard mayApprove, await !host.asksItself(promptID), let once = prompt.options.first(where: \.allowsOnce) else {
          throw ToolFailure("That is an approval, which only the person gives, in “\(session.title)”.")
        }
        guard answer == .option(once.id) else { throw ToolFailure("Allow it only once: give `option` \(once.id).") }
      }
      try await host.answer(promptID: promptID, with: answer)
      let parent = try await tools.author(call.caller)
      try? await host.record(Notice(kind: .answeredByParent, text: "Answered by “\(parent.name)”."))
      return answeredShape.result(["sessionID": .string(session.id), "promptID": .string(promptID)])
    }),
]

private extension WovenTools {
  /// `start_session` on the machine the session runs on. A chat session's
  /// is its subagent, in a permission mode no broader than its own.
  func startHere(_ call: ToolRequest, folderID: String?) async throws -> ToolResult {
      let tools = self
      let runtime = RuntimeKind(rawValue: try call.arguments.string("runtime"))
      guard await tools.sessions.supports(runtime) else { throw ToolFailure(await tools.sessions.missing(runtime.rawValue)) }
      let title = try call.arguments.string("title"), message = try call.arguments.string("message")
      let author = try await tools.author(call.caller)
      var given = try call.arguments.sessionChoices()
      let wakes = call.arguments.bool("wake") ?? true
      let independent = call.arguments.bool("independent") ?? false
      let parent = call.caller.isChatSession ? call.caller.sessionID.map { (id: $0, wakes: wakes) } : nil
      // A channel's reports go to the chat it starts the session from; its start has no ceiling.
      let starter = parent ?? call.caller.channelChatID.map { (id: $0, wakes: wakes) }
      // A forwarded call without the caller's mode is held to the narrowest.
      let ceiling = parent == nil ? nil : call.caller.permissionRank ?? 0
      // Nor a tool group its own lacks; a forwarded call without them, none.
      let groups = parent == nil ? nil
        : await WovenTools.defaultGroups(runtime, on: tools.library.machineID, in: tools.library).intersection(call.caller.toolGroups ?? [])
      let ranks = PermissionRanks(await tools.sessions.runtime(runtime)?.permissionRanks)
      let explicit = given.permission != nil
      if let ceiling {
        if let asked = given.permission {
          let id = tools.sessions.named(SessionChoices(permission: asked), kind: runtime, current: nil).permission ?? asked
          if ranks.rank(id) > ceiling { throw ToolFailure("No session was started. " + tooBroad(id, ranks, ceiling, call.caller)) }
        } else if let next = await tools.sessions.newSessionChoices(runtime).permission, ranks.rank(next) > ceiling {
          let offered = tools.sessions.configurations.configuration(runtime)?.permissionModes.map(\.id) ?? []
          given.permission = ranks.broadest(of: offered.isEmpty ? (ranks.ranks ?? [:]).keys.sorted() : offered, within: ceiling,
                                            parentMode: call.caller.permission)
          if given.permission == nil { throw ToolFailure("No session was started. " + noneFits(runtime, ranks, ceiling, call.caller)) }
        }
      }
      let chosen = given
      // Stop on the parent, here or from its machine, that overtakes the start.
      let underway = if let parent { await subagents.underway(from: parent.id, to: nil) } else { Subagents.Underway?.none }
      let caller = starter?.id ?? call.caller.channelID.map { "channel:\($0)" } ?? "machine:\(call.caller.machineID)"
      let key = SessionStarts.Key(caller: caller, runtime: runtime.rawValue, folderID: folderID, title: title, message: message,
                                  independent: independent, wake: wakes)
      let sessions = tools.sessions
      // Carried out apart from this call, so a caller that stops waiting leaves it going.
      let begin: @Sendable (SessionStart) async throws -> (session: Session, shown: SessionConfiguration?) = { start in
        let started = try await sessions.start(runtime: runtime, title: title, folderID: folderID, given: chosen,
                                               tools: groups, parent: starter, independent: independent, created: { start.created($0) }) { host in
          // What it opened with, checked again against what its runtime offers here.
          if let ceiling {
            let now = await host.inEffect().configuration
            if ranks.rank(now.permission) > ceiling {
              guard !explicit else { throw ToolFailure(tools.tooBroad(now.permission ?? "", ranks, ceiling, call.caller)) }
              guard let lower = ranks.broadest(of: now.permissionModes.map(\.id), within: ceiling, parentMode: call.caller.permission)
              else { throw ToolFailure(tools.noneFits(runtime, ranks, ceiling, call.caller)) }
              _ = try await host.configure(SessionChoices(permission: lower))
            }
          }
          try await host.send(message, attachments: [], author: author)
        }
        // Its first message went after the call replied `pending`, or as Stop came: it stops as it starts.
        if let parent, let underway { _ = await tools.subagents.went(from: parent.id, to: started.session, underway) }
        return started
      }
      var (start, again) = await tools.starts.start(key, begin: begin)
      // A session started before and since removed is started again.
      if again, let earlier = start.session {
        let current = try await tools.library.session(earlier.id)
        if current == nil || current?.archived == true || current?.parentID != starter?.id {
          await tools.starts.forget(key, start)
          (start, again) = await tools.starts.start(key, begin: begin)
        }
      }
      guard let work = start.work else { throw ToolFailure("No session was started.") }
      // Waits for the start, then, once the limit is past, only for the session to exist.
      var outcome = await result(of: work, within: tools.replyLimit.withLock { $0 })
      while outcome == nil, start.session == nil { outcome = await result(of: work, within: .milliseconds(100)) }
      guard let outcome else {
        let session = start.session!
        return startedShape.result(["sessionID": .string(session.id), "machineID": .string(session.machineID),
                                    "pending": .bool(true), "independent": .bool(independent), "wake": .bool(wakes), "alreadyStarted": .bool(again)]
          .merging(choiceValues(session.model, session.thinking, session.permission)) { first, _ in first })
      }
      let session: Session, shown: SessionConfiguration?
      do {
        (session, shown) = try outcome.get()
      } catch let failure as SessionNotStarted {
        if let kept = failure.kept {
          throw ToolFailure("The first message was not sent. \(failure.reason) Session \(kept) was kept: a message reached it meanwhile.")
        }
        throw ToolFailure("No session was started. \(failure.reason)"
                          + (failure.refused ? " `list_models` shows what \(runtime.rawValue) offers." : ""))
      }
      // What it runs with, as its runtime said (after a mode stepped down to the ceiling), else as saved while it cannot start.
      let now = ceiling == nil ? nil : await tools.sessions.openHost(for: session.id)?.inEffect()
      let fields = (now?.running == true ? now?.configuration : shown).map { choiceValues($0.model, $0.thinking, $0.permission) }
        ?? choiceValues(session.model, session.thinking, session.permission)
      return startedShape.result(["sessionID": .string(session.id), "machineID": .string(session.machineID),
                                  "independent": .bool(independent), "wake": .bool(wakes), "alreadyStarted": .bool(again)]
        .merging(fields) { first, _ in first })
  }

  /// Where `start_session` starts: as `place` says, and with no project
  /// given, in the project of the chat or channel chat that starts it (a thread
  /// not saved yet, its channel's main chat). On that chat's machine it works in
  /// that chat's folder, on another in the project's folder there, which the
  /// call names as it goes on; in none when the project has no folder there.
  func startingPlace(_ call: ToolRequest) async throws -> (call: ToolRequest, machineID: String, folderID: String?) {
    var call = call
    var session: Session? = nil
    if !call.forwarded,
       let starter = call.caller.sessionID ?? call.caller.channelChatID {
      session = try? await library.session(starter)
      if session == nil, let channelID = call.caller.channelID,
         let main = try? await library.channelChatSession(channelID: channelID, conversationID: nil) {
        session = try? await library.session(main)
      }
    }
    if session?.archived == true { throw ToolFailure("Restore this chat before starting a session.") }
    let source = if let folderID = session?.folderID { try await library.folder(folderID) } else { Folder?.none }
    // A channel chat's start, in any project, and one into another project are
    // independent. Resolve on the caller's server, before forwarding. An
    // inherited project can be absent on the destination. That alone changes nothing.
    let project = call.arguments.optionalString("projectID")
    let across = if let project, let source { source.projectID != project } else { false }
    if !call.forwarded, call.caller.channelChatID != nil || across, case .object(var arguments) = call.arguments.value {
      arguments["independent"] = .bool(true)
      call = ToolRequest(arguments: Arguments(value: .object(arguments)), caller: call.caller, tools: call.tools,
                         name: call.name, forwarded: false, channelFile: call.channelFile)
    }
    guard project == nil, let folder = source else {
      let (machine, folder) = try await place(call)
      return (call, machine, folder)
    }
    let machine = call.arguments.optionalString("machineID") ?? machineID
    if machine == folder.machineID, machine == machineID { return (call, machine, folder.id) }
    guard case .object(var arguments) = call.arguments.value,
          (try? await library.currentFolder(of: folder.projectID, on: machine)) != nil else { return (call, machine, nil) }
    arguments["projectID"] = .string(folder.projectID)
    arguments["machineID"] = .string(machine)
    let named = ToolRequest(arguments: Arguments(value: .object(arguments)), caller: call.caller, tools: call.tools,
                            name: call.name, forwarded: call.forwarded, channelFile: call.channelFile)
    let (owner, placed) = try await place(named)
    return (named, owner, placed)
  }

  /// A channel started a session from one of its chats: the session's turns it
  /// asks for report to that chat, so it is told not to poll.
  func startedByChannel(_ given: ToolResult, _ call: ToolRequest) async -> ToolResult {
    guard call.caller.channelChatID != nil, !call.forwarded, !given.isError,
          case .object(var fields)? = given.structuredContent, let id = fields["sessionID"]?.string else { return given }
    var started = given
    // A channel's chat is its runtime's own; the notice a chat would save reaches it with the call's result,
    // whether or not the session has synced here yet.
    if fields["alreadyStarted"] != .bool(true), let runtime = call.arguments.optionalString("runtime"),
       let title = call.arguments.optionalString("title"),
       let notice = try? JSONValue(encoding: startedNotice(id, runtime: RuntimeKind(rawValue: runtime), title: title, fields)) {
      started.meta = .object(["wovenSession": notice])
    }
    guard let child = try? await library.session(id), child.parentID == call.caller.channelChatID else { return started }
    fields["next"] = .string(child.wakesParent
      ? "Its result comes to this chat when the turn you asked for ends: do not wait on it or poll it."
      : "Its questions still reach you. For results, read its result with `read_session` when you need it.")
    return .structured(.object(fields), meta: started.meta)
  }

  /// A chat session started a subagent: its chat shows it where it was
  /// started, and the session is told what to do now.
  func subagentStarted(_ started: ToolResult, _ call: ToolRequest) async -> ToolResult {
    guard call.caller.isChatSession, !call.forwarded, !started.isError, let own = call.caller.sessionID,
          case .object(var fields)? = started.structuredContent, let id = fields["sessionID"]?.string,
          let child = try? await library.session(id) else { return started }
    // A repeated call found the one it started: its chat shows it already.
    if child.subagentParentID == own, fields["alreadyStarted"] != .bool(true) {
      try? await sessions.host(for: own).record(startedNotice(id, runtime: child.runtime, title: child.title, fields))
    }
    fields["next"] = .string(child.wakesParent
      ? "Its result wakes you when the turn you asked for ends: do not wait on it or poll it. Go on with other work, and end your turn when none is left."
      : "Its questions still reach you. For results, read its result with `read_session` when you need it.")
    return .structured(.object(fields), meta: started.meta)
  }

  /// What the chat that started a session shows its card from. Its choices are
  /// named here, from what its runtime last reported, as the composer names them.
  private func startedNotice(_ id: String, runtime: RuntimeKind, title: String, _ fields: [String: JSONValue]) -> Notice {
    let configurations = sessions.configurations, permission = fields["permission"]?.string
    let mark = SubagentMark(sessionID: id, started: configurations.stamp(runtime, model: fields["model"]?.string,
                                                                         thinking: fields["thinking"]?.string),
                            permission: permission, permissionName: configurations.permissionName(runtime, permission))
    return Notice(kind: .subagentStarted, text: "Started “\(title)”.", subagents: [mark])
  }

  /// Why a mode is refused: it lets more through than the caller's own.
  func tooBroad(_ mode: String, _ ranks: PermissionRanks, _ ceiling: Int, _ caller: ToolCaller) -> String {
    let own = caller.permission.map { "your own mode, \($0)," } ?? "your own mode"
    return "Permission mode \(mode) \(PermissionRanks.meaning(ranks.rank(mode))), which is broader than \(own) which "
      + "\(PermissionRanks.meaning(ceiling)). Choose one no broader, or leave `permission` out."
  }

  func noneFits(_ runtime: RuntimeKind, _ ranks: PermissionRanks, _ ceiling: Int, _ caller: ToolCaller) -> String {
    let own = caller.permission.map { "your own mode, \($0)," } ?? "your own mode"
    let modes = ranks.ranks == nil ? "has no permission modes and asks for nothing" : "has no permission mode as narrow as that"
    return "\(runtime.rawValue) \(modes), which is broader than \(own) which \(PermissionRanks.meaning(ceiling))."
  }

  /// A session's subagent fields for an agent session's `read_session`: what
  /// it waits on, its parent and subagents, and what its last finished turn
  /// came to. Read by its parent, a finished result it was due is saved as
  /// read, so no report wakes the parent for it.
  func subagentFields(of session: Session, states: [String: [String: SessionRunState]], caller: ToolCaller)
    async -> [String: JSONValue?] {
    var fields: [String: JSONValue?] = ["parentID": .text(session.subagentParentID), "managerID": .text(session.parentID),
                                       "independent": .bool(session.independent == true), "wake": .bool(session.wakesParent)]
    fields["awaiting"] = states[session.machineID]?[session.id]?.awaiting.map { .string($0.rawValue) }
    let turn = try? await library.finishedTurn(of: session.id)
    if let turn {
      fields["outcome"] = .string(turn.outcome.rawValue)
      fields["result"] = .string(Subagents.result(turn))
    }
    let children = (try? await library.subagents(of: session.id)) ?? []
    fields["waitingOnSubagents"] = .bool(children.contains { $0.session.wakesParent && $0.owes })
    if !children.isEmpty {
      let childStates = await runStates(of: Set(children.map(\.session.machineID)))
      var listed: [JSONValue] = []
      for child in children { listed.append(subagentShape(await subagentEntry(child, states: childStates))) }
      fields["subagents"] = .array(listed)
    }
    // Only the result it returns: a turn that ended meanwhile still reports.
    if let parentID = session.parentID, caller.sessionID == parentID, let turn,
       let progress = try? await library.subagents(of: parentID, waking: true, includingIndependent: true).first(where: { $0.session.id == session.id }),
       progress.lastEnd == turn.end {
      await subagents.acknowledge(parentID, [progress])
    }
    return fields
  }

  /// One subagent as `subagentShape` has it.
  func subagentEntry(_ child: SubagentProgress, states: [String: [String: SessionRunState]]) async -> [String: JSONValue?] {
    let session = child.session
    let status: String
    if let state = states[session.machineID]?[session.id], let awaiting = state.awaiting {
      status = awaiting == .approval ? "needs approval" : "needs input"
    } else if states[session.machineID] == nil, !child.settled {
      status = "unknown"
    } else if !child.settled || child.waitingOnSubagents {
      status = child.lastAsk == nil && child.lastEnd == nil ? "idle" : "working"
    } else {
      switch (try? await library.finishedTurn(of: session.id))?.outcome {
      case .failed: status = "failed"
      case .stopped: status = "stopped"
      case .interrupted: status = "interrupted"
      case nil: status = "idle"
      default: status = "done"
      }
    }
    return ["sessionID": .string(session.id), "title": .string(session.title), "runtime": .string(session.runtime.rawValue),
            "machineID": .string(session.machineID), "status": .string(status)]
      .merging(choiceValues(session.model, session.thinking, session.permission)) { first, _ in first }
  }
}

private let sessionManagementTools: [WovenTool] = [
  WovenTool(
    name: "send_to_session",
    description: "Send a message to another agent session, on any machine: it starts a turn there, or joins the one running.\nIt returns once that session took it, or with `pending` while its runtime takes long to open: the message goes in once it is open; do not send it again. The message is marked as coming from you. For a channel, it also records the originating chat when there is one, updating the default destination for session replies. Fails while its machine is offline.",
    input: schema(["sessionID": text("The session to send to."), "text": text("The message.")], required: ["sessionID", "text"]),
    output: sentShape.schema,
    groups: [.sessions],
    run: { call in
      let session = try await call.tools.session(try call.arguments.string("sessionID"))
      guard session.id != call.caller.sessionID else { throw ToolFailure("That is your own session.") }
      guard session.runtime != .channels else {
        throw ToolFailure(call.caller.channelID == nil ? "That is a channel chat; use `message_channel`." : "That is a channel chat, not an agent session.")
      }
      // A parent's message to its subagent that Stop on the parent overtakes is stopped with it:
      // checked where the parent's row is, and where the subagent runs as the message lands.
      let parentID = call.caller.isChatSession && session.subagentParentID == call.caller.sessionID ? call.caller.sessionID : nil
      let starter = try await call.tools.startedBy(call.caller, session)
      let subagents = call.tools.subagents
      let underway = if let parentID { await subagents.underway(from: parentID, to: session.id) } else { Subagents.Underway?.none }
      let overtaken = "“\(session.title)” was stopped with this chat, which was stopped while the message went."
      if let forwarded = try await call.forward(to: session.machineID) {
        guard let parentID, let underway, !forwarded.isError,
              await subagents.went(from: parentID, to: session, underway) else { return forwarded }
        throw ToolFailure(overtaken)
      }
      let host = try await call.tools.sessions.host(for: session.id)
      // A message cannot answer a question: its parent answers with `answer_session`.
      if starter, let asked = await host.openPrompts.first(where: { $0.kind != .approval }) {
        throw ToolFailure("Nothing was sent: “\(session.title)” waits on a question, and a message cannot reach it. "
          + "Answer it yourself with `answer_session` (promptID \(asked.id)); only if you truly need the person, ask them "
          + "in your own chat first. Never guess an answer.\n\(asked.text)")
      }
      let text = try call.arguments.string("text")
      var sender = try await call.tools.author(call.caller)
      if sender.channelID != nil && !starter { sender.otherChannelChat = true }
      let author = sender
      let sending = Task {
        try await host.send(text, attachments: [], author: author)
        guard let parentID, let underway else { return false }
        return await subagents.went(from: parentID, to: session, underway)
      }
      guard let sent = await result(of: sending, within: call.tools.replyLimit.withLock { $0 }) else {
        return sentShape.result(["sessionID": .string(session.id), "pending": .bool(true)])
      }
      if try sent.get() { throw ToolFailure(overtaken) }
      return sentShape.result(["sessionID": .string(session.id)])
    }),
  WovenTool(
    name: "stop_session",
    description: "Stop the running turn of an agent session you started, on any machine.\nIt stops as the person's Stop does; `stopped` says a turn was running, and `state` what the session does once the turn has ended, or `running` while it is still ending. Never your own. The session stays, says you stopped it, and goes on with `send_to_session`. Fails while its machine is offline.",
    input: schema(["sessionID": text("The session to stop.")], required: ["sessionID"]),
    output: stoppedShape.schema,
    forChannels: true,
    groups: [.sessions],
    run: { call in
      let session = try await call.tools.session(try call.arguments.string("sessionID"))
      guard session.id != call.caller.sessionID else { throw ToolFailure("That is your own session.") }
      guard session.runtime != .channels else { throw ToolFailure("That is a channel chat, not an agent session.") }
      if let forwarded = try await call.forward(to: session.machineID) { return forwarded }
      let author = try await call.tools.manager(of: session, call.caller, "stop")
      let subagents = call.tools.subagents
      let running = await subagents.stopByParent(session.id, parentTitle: author.name)
      // The turn ends as the runtime stops it: the reply says the state after that, waiting a few seconds at most.
      var states = await call.tools.runStates(of: [session.machineID])
      for _ in 0..<100 where (runState(session, in: states)["state"] ?? nil) == .string("running") {
        try? await Task.sleep(for: .milliseconds(100))
        states = await call.tools.runStates(of: [session.machineID])
      }
      return stoppedShape.result(["sessionID": .string(session.id), "stopped": .bool(running)]
        .merging(runState(session, in: states)) { first, _ in first })
    }),
  WovenTool(
    name: "configure_session",
    description: "Change the model, thinking level (also called the reasoning or effort level) or permission mode of an agent session you started, on any machine, as the person's picker does. Never your own.\nGive any of them, from `list_models`; returns what the session runs with now. While a turn runs (`turnRunning`), that turn may go on as it started; the change applies from its next turn at the latest. Fails while its machine is offline.",
    input: schema(["sessionID": text("The session to change.")].merging(choiceInputs) { first, _ in first }, required: ["sessionID"]),
    output: configuredShape.schema,
    forChannels: true,
    groups: [.sessions],
    run: { call in
      let session = try await call.tools.session(try call.arguments.string("sessionID"))
      guard session.id != call.caller.sessionID else { throw ToolFailure("That is your own session.") }
      guard session.runtime != .channels else { throw ToolFailure("That is a channel chat, not an agent session.") }
      let given = try call.arguments.sessionChoices()
      guard !given.isEmpty else { throw ToolFailure("Give `model`, `thinking` or `permission`.") }
      if let forwarded = try await call.forward(to: session.machineID) { return forwarded }
      _ = try await call.tools.manager(of: session, call.caller, "change")
      let host = try await call.tools.sessions.host(for: session.id)
      // An agent session gives no mode broader than its own; a forwarded call without it, none above the narrowest.
      if call.caller.isChatSession, let asked = given.permission {
        let ceiling = call.caller.permissionRank ?? 0
        let offered = try await host.configure(SessionChoices()).permissionModes
        let id = offered.isEmpty ? asked
          : try ChoiceMatch.resolve(asked, in: offered, what: "\(session.runtime.rawValue) permission mode", partly: false)
        let ranks = PermissionRanks(await call.tools.sessions.runtime(session.runtime)?.permissionRanks)
        if ranks.rank(id) > ceiling { throw ToolFailure("Nothing was changed. " + call.tools.tooBroad(id, ranks, ceiling, call.caller)) }
      }
      let (shown, duringTurn) = try await call.tools.sessions.choose(given, kind: session.runtime, host: host)
      return configuredShape.result(["sessionID": .string(session.id), "turnRunning": .bool(duringTurn)]
        .merging(choiceValues(shown.model, shown.thinking, shown.permission)) { first, _ in first })
    }),
  WovenTool(
    name: "move_session",
    description: "Move your own chat, with its conversation, to another device of its project, or to another project: when the person is leaving this device, or the work belongs elsewhere. Between computers in a git repository its code comes along too (its branch, commits not pushed and uncommitted changes), into the copy of the repository in the project's folder there, cloned there first when it has none. An iPhone or iPad takes the history and uses Pi Durable, leaving the working files behind.\nCall it instead of asking in chat; the person is asked to agree in the chat, and for another project whether you go on there. Stop at a safe point first. Then end your turn: the chat moves when it ends, and the agent there starts at once with the conversation so far and `prompt`, unless the person said to stop. Projects and their devices are in `list_places`.",
    input: schema(["projectID": text("The project to move to; default your chat's own."),
                   "machineID": text("The device to move to (by id from `list_places`); default your chat's own, else where a new chat in the project starts now."),
                   "prompt": text("What is left to do: the agent there is sent it as it starts.")]),
    output: movingShape.schema,
    groups: [.sessions],
    run: { call in
      let tools = call.tools
      guard let own = call.caller.sessionID, call.caller.channelID == nil else { throw ToolFailure("Only an agent session moves itself.") }
      let session = try await tools.session(own)
      let library = tools.library
      let current = if let folderID = session.folderID, let folder = try await library.folder(folderID) {
        try await library.project(folder.projectID)
      } else { Project?.none }
      let given = call.arguments.optionalString("projectID")
      var project = current
      if let given {
        guard let chosen = try await library.project(given) else { throw ToolFailure("No project \(given).") }
        project = chosen
      }
      let asked = call.arguments.optionalString("machineID")
      guard given != nil || asked != nil else { throw ToolFailure("Give `projectID`, `machineID`, or both.") }
      let machineID = asked ?? project.flatMap { $0.machineIDs.contains(session.machineID) ? session.machineID : $0.preferredMachineID }
        ?? session.machineID
      guard try await library.machine(machineID) != nil else { throw ToolFailure("No device \(machineID).") }
      let device = await library.deviceName(machineID)
      let folderID: String?
      if let project {
        guard let folder = project.current(on: machineID) else {
          throw ToolFailure("\(project.name) has no folder on \(device). Its devices are in `list_places`.")
        }
        folderID = folder.id
      } else {
        folderID = nil
      }
      guard machineID != session.machineID || folderID != session.folderID else {
        return movingShape.result(["note": .string("Your chat is already there.")])
      }
      let sameProject = project?.id == current?.id
      let destination = if let project, !sameProject {
        machineID == session.machineID ? project.name : "\(project.name) on \(device)"
      } else { device }
      // Whether it can go there, before the person is asked.
      do { try await tools.sessions.checkMove(own, to: machineID, folderID: folderID) } catch let error as ProtocolError {
        throw ToolFailure(error.message)
      }
      let host = try await tools.sessions.host(for: own)
      // A chat in a git repository takes its code, cloning the repository there when the folder has none.
      let toDevice = try await library.machine(machineID)?.platform.isDevice == true && machineID != session.machineID
      let inRepository = toDevice ? false : await tools.sessions.code?.repository(of: session.directory) != nil
      let code = inRepository ? ", with its code," : ""
      let cloned = toDevice ? " Pi Durable takes the history. The working files stay here in \(session.directory)."
        : inRepository ? " If it doesn't have the repository, it is cloned there first." : ""
      // Within its project the agent goes on there; into another, the person says.
      let prompt = sameProject
        ? Prompt(id: UUID().uuidString.lowercased(), kind: .approval, text: "Move this chat to \(destination)\(code) and go on there?\(cloned)",
                 options: [PromptOption(id: "go", name: "Move to \(destination)", allowsOnce: true)])
        : Prompt(id: UUID().uuidString.lowercased(), kind: .approval,
                 text: "Move this chat to \(destination)\(inRepository ? ", with its code" : "")?\(cloned)",
                 options: [PromptOption(id: "go", name: "Move and keep going", allowsOnce: true),
                           PromptOption(id: "move", name: "Move and stop", allowsOnce: true)])
      let answer = await host.ask(prompt)
      guard let answer else {
        return movingShape.result(["note": .string("Your chat has no running turn to ask the person in, so it stays here.")])
      }
      let goesOn: Bool
      switch answer {
      case .option("go"): goesOn = true
      case .option("move"): goesOn = false
      default: return movingShape.result(["note": .string("The person said no: the chat stays here. Do not ask again.")])
      }
      let next = call.arguments.optionalString("prompt")
      let sessions = tools.sessions
      await host.moveAfterTurn {
        _ = try await sessions.move(own, to: machineID, folderID: folderID, clone: true, keepGoing: goesOn,
                                    continuation: goesOn ? next ?? SessionManager.continueText : nil)
      }
      let after = goesOn ? " and goes on there" + (next == nil ? "." : " with your `prompt`.")
        : ", where it waits for the person: they chose to stop it there."
      return movingShape.result(["moving": .bool(true), "note": .string(
        "The person agreed. End your turn now: when it ends, the chat moves to \(destination)\(after)")])
    }),
  WovenTool(
    name: "list_models",
    description: "What each runtime on a machine offers: its models, each with its thinking levels (which runtimes also call reasoning or effort levels), and its permission modes, by id and name, and what a new session there starts with when none is chosen (`newSession`; one missing there is the runtime's own default).\nName the machine, a project, or a session, which also shows what that session runs with now; default this machine. Give `runtime` for one runtime only. Use the ids or names with `start_session` and `configure_session`. A model without `thinkingLevels` has not run yet; a level given for it is checked as the session starts.",
    input: schema(["runtime": text("Only this runtime, as `list_places` names it."),
                   "machineID": text("This machine's runtimes; default this one."),
                   "projectID": text("The runtimes of the machine a new chat in this project starts on now."),
                   "sessionID": text("This session's runtime, on its machine, and what the session runs with now.")]),
    output: modelsShape.schema,
    readOnly: true,
    run: { call in
      let tools = call.tools
      var owner = call.arguments.optionalString("machineID") ?? tools.machineID
      var session: Session?
      if let sessionID = call.arguments.optionalString("sessionID") {
        // A session's own fields are its history, as `read_session` has them.
        if !call.forwarded, !(await tools.allows(.history, call.caller)) {
          let who = call.caller.sessionID != nil ? "this session" : call.caller.channelID != nil ? "this channel" : "outside agents"
          throw ToolFailure("\(ToolGroup.history.title) is disabled for \(who).")
        }
        let found = try await tools.session(sessionID)
        guard found.runtime != .channels else { throw ToolFailure("That is a channel chat, not an agent session.") }
        session = found
        owner = found.machineID
      } else if call.arguments.optionalString("projectID") != nil {
        owner = try await tools.place(call).machineID
      }
      if let forwarded = try await call.forward(to: owner) { return forwarded }
      let sessions = tools.sessions
      var kinds = await sessions.allRuntimes.map(\.kind).sorted { $0.rawValue < $1.rawValue }
      if let session {
        kinds = [session.runtime]
      } else if let name = call.arguments.optionalString("runtime"), !name.isEmpty {
        guard await sessions.supports(RuntimeKind(rawValue: name)) else { throw ToolFailure(await sessions.missing(name)) }
        kinds = [RuntimeKind(rawValue: name)]
      }
      var runtimes: [JSONValue] = []
      for kind in kinds {
        // Another machine may have said since what a runtime not yet run here offers.
        await sessions.configurations.refresh(kind)
        let offered = sessions.configurations.configuration(kind)
        let next = await sessions.newSessionChoices(kind)
        runtimes.append(runtimeOptionsShape([
          "runtime": .string(kind.rawValue),
          "models": .array((offered?.models ?? []).map { model in
            modelShape(["id": .string(model.id), "name": .text(model.name), "detail": .text(model.detail),
                        "thinkingLevels": sessions.thinkingLevels(kind, model: model.id).map { .array($0.map(option)) }])
          }),
          "permissionModes": .array((offered?.permissionModes ?? []).map(option)),
          "newSession": Shape(choiceFields)(choiceValues(next.model, next.thinking, next.permission)),
          "optionsUnknown": .bool(offered == nil),
        ]))
      }
      // Named as the caller sees it, which may be on another machine.
      let machine: JSONValue? = .text((try? await tools.library.machine(tools.machineID))?.name)
      var fields: [String: JSONValue?] = ["machineID": .string(tools.machineID), "machine": machine, "runtimes": .array(runtimes)]
      if let session {
        let states = await tools.runStates(of: [session.machineID])
        var shown = await tools.fields(of: session, caller: call.caller).merging(runState(session, in: states)) { first, _ in first }
        shown["machine"] = machine
        fields["session"] = sessionShape(shown)
      }
      return modelsShape.result(fields)
    }),
]

private extension WovenTools {
  /// A session's own fields, as `sessionShape` has them.
  func fields(of session: Session, caller: ToolCaller) async -> [String: JSONValue?] {
    ["id": .string(session.id), "title": .string(session.title), "runtime": .string(session.runtime.rawValue),
     "machineID": .string(session.machineID), "machine": .string(await machineName(session.machineID)),
     "lastActivityAt": .time(session.lastActivityAt), "archived": .bool(session.archived),
     "you": .bool(session.id == caller.sessionID)]
      .merging(choiceValues(session.model, session.thinking, session.permission)) { first, _ in first }
  }

  /// The chat session or channel that started `session`, whose reports and
  /// questions go to it, is `caller`.
  func startedBy(_ caller: ToolCaller, _ session: Session) async throws -> Bool {
    if caller.isChatSession { return session.parentID != nil && session.parentID == caller.sessionID }
    guard let channelID = caller.channelID, let chat = caller.channelChatID, session.parentID != nil else { return false }
    if session.parentID == chat { return true }
    return try await library.transferredManager(chat, channelID: channelID, of: session.id)
  }

  /// Only the designated manager may act. Decided on the owning machine, from what
  /// is saved. `doing` is what it may not do otherwise.
  func manager(of session: Session, _ caller: ToolCaller, _ doing: String) async throws -> ItemAuthor {
    let author = try await author(caller)
    // A subagent manages none of the sessions it works for, whatever it sent them.
    if let own = caller.sessionID, try await library.ancestors(of: own).contains(session.id) {
      throw ToolFailure("You can't \(doing) a session that started yours.")
    }
    guard try await startedBy(caller, session) else {
      throw ToolFailure("You can \(doing) only a session you started.")
    }
    return author
  }
}

extension WovenTools {
  /// How a message from `caller` is marked in the session it reaches.
  package func author(_ caller: ToolCaller) async throws -> ItemAuthor {
    if let sessionID = caller.sessionID {
      // Named by its id even before its row reaches this machine, so it counts as the sender it is.
      if let session = try await library.session(sessionID) {
        return ItemAuthor(channelID: nil, name: session.title, sessionID: sessionID)
      }
      if caller.channelID == nil { return ItemAuthor(channelID: nil, name: "An agent session", sessionID: sessionID) }
    }
    if let channelID = caller.channelID {
      let name = (try? await library.savedChannels())?.channels.first { $0.id == channelID }?.name
      return ItemAuthor(channelID: channelID, name: name ?? "A channel", channelConversation: caller.channelConversation)
    }
    return ItemAuthor(channelID: nil, name: "An agent")
  }
}

// MARK: Visual replies in the chat

/// Always offered, whatever groups a session may use: it shows something in
/// the caller's own chat and reaches nothing else.
private let visualReplyTools: [WovenTool] = [
  WovenTool(
    name: "render_html",
    description: """
      Show a chart, table, diagram or anything interactive in this chat as a visual reply: one whole self-contained \
      HTML document, given as `html` or as the `path` of an HTML file you wrote.
      Styles and scripts go inline; libraries may load over HTTPS. It appears above your text and stays \
      in the chat. It is not a note or an app: it is not in the library and cannot be edited. It fills the chat's \
      width unless you pass `width`, so pass `width` for anything narrower than the chat, such as a small table \
      (about 320). Its height fits its content; `height` is only where it starts, and `title` defaults to the \
      document's own <title>. The chat shows `title` \
      above it, so do not repeat it inside the document. The chat gives the body a little padding; draw no outer \
      card or border of your own. Absolute paths to local \
      images in it are embedded; every one must be there. Heights in vh, vmin or vmax are refused, since the frame \
      fits its content. It runs sandboxed, with no access to Woven Matter, your tools or this chat. For something \
      the person wants to keep and change, make an app with `create_artifact` instead.
      """,
    input: schema(["html": text("The whole self-contained HTML document, at most 512,000 characters. Give this or `path`."),
                   "path": text("Instead of `html`: the absolute path of an HTML file on this machine, written with your own tools."),
                   "title": text("A short title, at most 200 characters; default the document's <title>."),
                   "height": integer("Where its height starts, 80 to 2000 pixels; default 320."),
                   "width": integer("How wide it needs to be, 240 to 1600 CSS pixels (the chat shows at most 720), for something narrower than the chat such as a small table (one usually needs about 320); leave it out to fill the chat's width.")]),
    output: shownShape.schema,
    run: { call in
      let html = try VisualReplies.authored(call.arguments, fromChannel: call.caller.channelID != nil)
      let given = call.arguments.optionalString("title")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let title = given.isEmpty ? VisualReplies.title(of: html) ?? "" : given
      guard title.count <= 200 else { throw ToolFailure("Give a `title` of at most 200 characters.") }
      let height = call.arguments.int("height") ?? 320
      guard call.arguments["height"] == nil || call.arguments.int("height") != nil, (80...2000).contains(height) else {
        throw ToolFailure("Give `height` from 80 to 2000, or leave it out.")
      }
      let width = call.arguments.int("width")
      guard call.arguments["width"] == nil || width.map({ (240...1600).contains($0) }) == true else {
        throw ToolFailure("Give `width` from 240 to 1600, or leave it out.")
      }
      // A channel's visual reply carries its images itself: nothing on disk is read for it.
      let fromChannel = call.caller.channelID != nil
      let prepared = try VisualReplies.prepare(html, readingDisk: !fromChannel)
      guard fromChannel || prepared.missingImages.isEmpty else {
        throw ToolFailure("These local images are missing, unreadable or not images, so nothing was shown: "
                          + prepared.missingImages.joined(separator: ", "))
      }
      guard call.caller.sessionID != nil || call.caller.channelID != nil else {
        throw ToolFailure("`render_html` shows a visual reply in a Woven Matter chat, and this caller is not in one.")
      }
      let tools = call.tools
      let data = Data(prepared.html.utf8)
      var published = VisualReply(title: title, height: height, width: width, digest: try await tools.library.storeContent(data),
                               size: Int64(data.count))
      // A channel's chat is its runtime's own; the visual reply reaches it with the call's result.
      guard let sessionID = call.caller.sessionID else {
        return shownShape.result([
          "shownIn": .string("chat"), "title": .text(title),
          "missingImages": prepared.missingImages.isEmpty ? nil : .array(prepared.missingImages.map(JSONValue.string)),
          "note": prepared.missingImages.isEmpty ? nil : .string("Local files are not embedded from a channel, so these stay as "
            + "written and will not show. Put images in the HTML as data URIs."),
        ], meta: .object(["wovenVisualReply": try JSONValue(encoding: published)]))
      }
      // How the page starts, so a chat can place its caption before the page has loaded.
      published.opensWithTitle = VisualReply.lead(VisualReply.sourceLead(html: html), isTitle: title)
      try await tools.sessions.host(for: sessionID).publish(published)
      return shownShape.result(["shownIn": .string("chat"), "title": .text(title)])
    }),
]

/// What `render_html` returns: where the visual reply is shown, with its
/// title, and from a channel the local images it could not embed.
private let shownShape = Shape(["shownIn": Field.choice(["chat"]), "title": Field.string,
                                "missingImages": Field.strings, "note": Field.string], required: ["shownIn"])

// MARK: Files handed to the person

/// Always offered, whatever groups a session may use: it reads only a file
/// the agent can already read, and reaches only the caller's own chat.
private let handedFileTools: [WovenTool] = [
  WovenTool(
    name: "send_file",
    description: """
      Hand the person a file: a PDF, spreadsheet, document, image, screenshot, archive or anything else you made \
      or found for them. It arrives in this chat as an attachment on your message, which they can preview, open \
      and download on any of their machines, and it is kept in their Library. Whenever you create a file for the \
      person, or take a screenshot they should see, send it with this tool rather than writing its path in your \
      reply: a path opens only on the machine where the file is, and never from a channel's files. Write the file \
      first with your own tools, then give its absolute `path`. One file per call, at most 25 MB; put a folder \
      in a zip archive first. `caption` is a short line shown with it; say the rest in your reply as usual.
      """,
    input: schema(["path": text("The absolute path of the file, on the machine you run on (a channel: in your folder)."),
                   "name": text("The name it is shown and saved under; default the file's own name."),
                   "caption": text("A short line shown with the file, at most 2,000 characters; default none.")],
                  required: ["path"]),
    output: handedShape.schema,
    run: { call in
      guard call.caller.sessionID != nil || call.caller.channelID != nil else {
        throw ToolFailure("`send_file` hands a file to the person in a Woven Matter chat, and this caller is not in one.")
      }
      let caption = call.arguments.optionalString("caption")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard caption.count <= 2_000 else { throw ToolFailure("Give a `caption` of at most 2,000 characters.") }
      let file = try HandedFiles.file(call.arguments, channelFile: call.channelFile, fromChannel: call.caller.channelID != nil)
      let attachment = Attachment(name: file.name, mimeType: file.mimeType,
                                  digest: try await call.tools.library.storeContent(file.data), size: Int64(file.data.count))
      let fields: [String: JSONValue?] = ["name": .string(attachment.name), "mimeType": .string(attachment.mimeType),
                                          "size": .count(Int(attachment.size))]
      // A channel's chat is its runtime's own; the file reaches it with the call's result.
      guard let sessionID = call.caller.sessionID else {
        var sent = fields
        sent["sentIn"] = .string("chat")
        var meta: [String: JSONValue] = ["wovenAttachment": try JSONValue(encoding: attachment)]
        if !caption.isEmpty { meta["wovenCaption"] = .string(caption) }
        return handedShape.result(sent, meta: .object(meta))
      }
      try await call.tools.sessions.host(for: sessionID).hand(attachment, caption: caption)
      var sent = fields
      sent["sentIn"] = .string("chat")
      return handedShape.result(sent)
    }),
]

/// What `send_file` returns: where the file was sent, and the attachment as the person sees it.
private let handedShape = Shape(["sentIn": Field.choice(["chat"]), "name": Field.string, "mimeType": Field.string,
                               "size": Field.integer], required: ["sentIn", "name"])

// MARK: Notes and apps

private let artifactKinds: [String: NoteArtifactKind] = ["note": .note, "app": .html]

private func kindName(_ kind: NoteArtifactKind) -> String {
  artifactKinds.first { $0.value == kind }?.key ?? kind.rawValue
}

/// A document is saved only when it is one this release can read whole.
private func checked(_ document: NoteDocument) throws -> String {
  let body = try document.encoded()
  do { _ = try NoteDocument.editableDocument(from: body) } catch {
    throw ToolFailure("That content cannot be saved: \(error.localizedDescription)")
  }
  return body
}

/// An artifact as `list_artifacts` shows it.
private let artifactListing = Listing(name: "artifacts", item: Shape([
  "id": Field.string, "kind": Field.choice(artifactKinds.keys.sorted()), "title": Field.string, "preview": Field.string,
], required: ["id"]))

/// Where an app's data is, as `read_artifact` shows it.
private let dataLinkShape = Shape(["machineID": Field.string, "machine": Field.string, "script": Field.string],
                                  required: ["machineID", "script"])

/// An artifact as `read_artifact` shows it: a note's `text`, or an app's
/// `html`, saved `state` and `dataLink`.
private let artifactShape = Shape([
  "id": Field.string, "kind": Field.choice(artifactKinds.keys.sorted()), "title": Field.string, "basedOn": Field.string,
  "text": Field.string, "html": Field.string, "state": Field.object, "assets": Field.list(Field.object),
  "dataLink": dataLinkShape.schema,
], required: ["id", "basedOn"])

/// What `create_artifact` returns: the new artifact and the stamp to give `edit_artifact`.
private let createdArtifactShape = Shape(["artifactID": Field.string, "kind": Field.string, "basedOn": Field.string,
                                          "missingFiles": Field.strings], required: ["artifactID", "basedOn"])

/// What `edit_artifact` returns: the stamp to give it next, and whether
/// another change since it was read was kept in its history.
private let editedArtifactShape = Shape(["artifactID": Field.string, "basedOn": Field.string, "changedSinceRead": Field.boolean,
                                         "missingFiles": Field.strings], required: ["artifactID", "basedOn"])

/// What `ask_app_data` returns: whatever JSON the script answered with.
private let appDataShape = Shape(["answer": .object([:])], required: ["answer"])

private let artifactTools: [WovenTool] = [
  WovenTool(
    name: "list_artifacts",
    description: "List notes and apps, most recently changed first: id, kind, title, a preview.",
    input: schema(["kind": choice(["note", "app"], "Only this kind."), "query": text("Words the title or text contains.")]),
    output: artifactListing.shape.schema,
    readOnly: true,
    groups: [.notes],
    run: { call in
      var artifacts = try await call.tools.library.artifacts()
      if let kind = call.arguments.optionalString("kind") {
        guard let wanted = artifactKinds[kind] else { throw ToolFailure("kind is note or app.") }
        artifacts = artifacts.filter { $0.kind == wanted }
      }
      if let query = call.arguments.optionalString("query")?.lowercased(), !query.isEmpty {
        artifacts = artifacts.filter { $0.title.lowercased().contains(query) || $0.preview.lowercased().contains(query) }
      }
      return artifactListing.result(artifacts.prefix(100).map {
        artifactListing.item(["id": .string($0.id), "kind": .string(kindName($0.kind)), "title": .text($0.title),
                              "preview": .text(String($0.preview.prefix(80)))])
      })
    }),
  WovenTool(
    name: "read_artifact",
    description: """
      Read a note or app: its title, its content and the `basedOn` stamp `edit_artifact` needs.
      The content is a note's `text`, or an app's `html` and saved `state`: `app:<key>` for `wovenArtifact` keys and \
      `form:…` for its inputs, each with its `version`. In the `html` each embedded file is a short `woven-asset:` \
      stand-in, listed in `assets`. `dataLink` is the script the app's data comes from, when it has one.
      """,
    input: schema(["artifactID": text("The artifact.")], required: ["artifactID"]),
    output: artifactShape.schema,
    readOnly: true,
    groups: [.notes],
    run: { call in
      let document = try await call.tools.library.artifact(try call.arguments.string("artifactID"))
      let artifact = document.artifact
      let body = NoteDocument.decode(document.body)
      var fields: [String: JSONValue?] = ["id": .string(artifact.id), "kind": .string(kindName(artifact.kind)),
                                          "title": .text(artifact.title), "basedOn": .string(artifact.stamp)]
      switch artifact.kind {
      case .note: fields["text"] = .string(DocumentText.text(of: body))
      case .html:
        let (html, assets) = AppHTML.abbreviated(body.html)
        fields["html"] = .string(html)
        if !assets.isEmpty {
          fields["assets"] = .array(assets.map { .object(["id": .string($0.standIn), "type": .string($0.type), "bytes": .integer(Int64($0.bytes))]) })
        }
        if let state = body.artifactState, !state.isEmpty { fields["state"] = try? JSONValue(encoding: state) }
        if let link = body.dataLink {
          fields["dataLink"] = dataLinkShape(["machineID": .string(link.machineID), "script": .string(link.script),
                                              "machine": .string(await call.tools.machineName(link.machineID))])
        }
      }
      return artifactShape.result(fields)
    }),
  WovenTool(
    name: "create_artifact",
    description: """
      Create a note (plain text) or an app: a page the person keeps in the library.
      An app is HTML with inline <style> and <script>, placed in a page's <body> (24px padding, the system font, \
      light and dark). It runs offline and reaches no network: no CDN libraries, web requests, links out or \
      localStorage. It may use canvas, WebGL, Web Audio, <audio>, <video>, workers, WebAssembly, eval, and \
      data: and blob: URLs. Any quoted string, src, href or url() that is the absolute path of a local file is \
      embedded: an image, sound, video or font, or a .js, .mjs, .css, .json, .wasm, .csv or .txt file, but nothing \
      hidden or in a hidden folder. To use a library, download it and name its file: \
      `<script src="/tmp/chart.umd.js"></script>`. At most 4 MB in all. With no \
      files on this machine, as in the iPhone and iPad app or a channel, write everything into `html`.
      The person opens it on a Mac, an iPhone or an iPad: fit any width from 360px, and answer touch as well as \
      mouse and keys (pointer events, no hover-only controls). On each, alert, confirm and prompt ask the person, \
      <input type=file> reads files they pick, and an <a download> with a blob: or data: href saves a file where \
      they choose.
      State: an input, select or textarea with an id, name or data-woven-key saves and restores itself \
      (data-woven-persist="false" opts out). Save anything else as JSON with `window.wovenArtifact`: \
      get(key, fallback), set(key, value) (a promise), remove(key), getAll(), and a `wovenartifactchange` window \
      event when values change, e.g. `let best = wovenArtifact.get('best', 0);` then `wovenArtifact.set('best', \
      score)`. Save on events, not every frame. At most 256 keys, 64 KB each, 256 KB in all: split long lists \
      across keys.
      Data: an app can also read and save data you keep on this machine in any form. Write a small executable \
      script (with a `#!` line) that reads one JSON object from standard input and writes one JSON answer to standard \
      output, and give its path as `dataScript`. It runs in its own folder, a process per request, for up to 60 \
      seconds; a nonzero exit fails the request with its standard error. You decide what the requests are: treat \
      their values as untrusted (bind SQL parameters), and answer with only what a view shows, a page at a time. In \
      the app, `wovenData.watch(request, (data, status) => …)` calls back with the answer and again whenever it \
      changes, so render from it; it returns a function that stops it. `data` is null until there is an answer, and \
      `status` is `{live, at, error}`. `await wovenData.ask(request)` sends a request once, to save for instance, and \
      refreshes every watch. While this machine is offline a watch keeps the last answer and `ask` rejects.
      Check an app with `preview_html` where it is offered. Returns its `artifactID`, `basedOn` stamp, and \
      `missingFiles`: named local files that were not embedded.
      """,
    input: schema(["kind": choice(["note", "app"], "What to create."), "title": text("Its title."),
                   "text": text("A note's text: `# ` headings, `- `, `1. ` and `- [ ] ` (or `- [x] `) lists, a paragraph per line."),
                   "html": text("An app's HTML."),
                   "path": text("Instead of `html`: the absolute path of an app's HTML file on this machine."),
                   "projectID": text("File it in this project."),
                   "dataScript": text("The absolute path here of the script an app's data comes from.")],
                  required: ["kind", "title"]),
    output: createdArtifactShape.schema,
    groups: [.notes],
    run: { call in
      guard let kind = call.arguments.optionalString("kind").flatMap({ artifactKinds[$0] }) else {
        throw ToolFailure("kind is note or app.")
      }
      var document = NoteDocument(kind: kind)
      var missing: [String] = []
      if kind == .note, let text = call.arguments.optionalString("text") { document = DocumentText.note(text) }
      let readingDisk = await call.hasFilesHere
      if kind == .html, let html = try AppHTML.authored(call.arguments, readingDisk: readingDisk) {
        (document.html, missing) = try AppHTML.prepared(html, saved: nil, readingDisk: readingDisk)
      }
      if let link = try await dataLink(call, kind: kind, now: nil) { document.dataLink = link }
      let created = try await call.tools.library.createArtifact(kind: kind, title: try call.arguments.string("title"),
                                                                projectID: call.arguments.optionalString("projectID"),
                                                                body: try checked(document))
      var fields: [String: JSONValue?] = ["artifactID": .string(created.artifact.id), "kind": .string(kindName(kind)),
                                          "basedOn": .string(created.artifact.stamp)]
      if kind == .html { fields["missingFiles"] = .array(missing.map(JSONValue.string)) }
      return createdArtifactShape.result(fields)
    }),
  WovenTool(
    name: "edit_artifact",
    description: """
      Change a note or app you have read, with the `basedOn` stamp from `read_artifact`.
      Give any of: `title`; a note's whole new `text`; an app's whole new `html` or its `path`; `appState` edits; \
      `dataScript`, which changes the script an app's data comes from (see `create_artifact`), and "" removes it.
      New HTML keeps the app's saved state and data link, so keep the state keys and input ids it uses. Keep \
      each `woven-asset:` stand-in as you read it, and name new files by absolute path (see `create_artifact`). An \
      open app reloads.
      `appState` edits are `{action: "set"|"remove", key, value, expectedVersion}`: `key` as `read_artifact` shows \
      it (`app:best` for `wovenArtifact.set('best', …)`), `expectedVersion` that entry's `version`, left out for a \
      new key.
      Returns the new `basedOn`, `missingFiles` (see `create_artifact`), and `changedSinceRead` when someone changed \
      it since you read it; their version is kept in its history.
      """,
    input: schema(["artifactID": text("The artifact."), "basedOn": text("The stamp from when you read it."),
                   "title": text("A new title."), "text": text("A note's whole new text."), "html": text("An app's whole new HTML."),
                   "path": text("Instead of `html`: the absolute path of the app's new HTML file on this machine."),
                   "appState": .object(["type": .string("array"), "description": .string("Edits to an app's saved state."),
                                        "items": .object(["type": .string("object"), "required": .array([.string("action"), .string("key")]),
                                                          "properties": .object([
                                                            "action": .object(["type": .string("string"), "enum": .array([.string("set"), .string("remove")])]),
                                                            "key": .object(["type": .string("string")]),
                                                            "value": .object([:]),
                                                            "expectedVersion": .object(["type": .string("integer")]),
                                                          ])])]),
                   "dataScript": text("The absolute path here of the script an app's data comes from.")],
                  required: ["artifactID", "basedOn"]),
    output: editedArtifactShape.schema,
    groups: [.notes],
    run: { call in
      let library = call.tools.library
      let id = try call.arguments.string("artifactID")
      let artifact = try await library.artifact(id)
      let kind = artifact.artifact.kind
      // Asked first, so nothing else is changed when the person says no.
      let link = try await dataLink(call, kind: kind, now: NoteDocument.decode(artifact.body).dataLink)
      if let edits = call.arguments["appState"], edits != .array([]) {
        guard kind == .html else { throw ToolFailure("Only an app has saved state.") }
        do { _ = try await library.editAppState(id, edits: try edits.decode([ArtifactStateEdit].self)) } catch {
          throw ToolFailure("The state edit failed: \(error.localizedDescription)")
        }
      }
      var body: String?
      if let text = call.arguments.optionalString("text") {
        guard kind == .note else { throw ToolFailure("`text` replaces a note's text; this is a \(kindName(kind)).") }
        body = try checked(DocumentText.note(text))
      }
      var missing: [String]?
      let readingDisk = await call.hasFilesHere
      let html = try AppHTML.authored(call.arguments, readingDisk: readingDisk)
      if html != nil || link != nil {
        guard kind == .html else { throw ToolFailure("`html` and `path` change an app; this is a \(kindName(kind)).") }
        var document = try NoteDocument.editableDocument(from: (try await library.artifact(id)).body)
        if let html {
          let prepared = try AppHTML.prepared(html, saved: document.html, readingDisk: readingDisk)
          document.html = prepared.html
          missing = prepared.missing
        }
        if let link { document.dataLink = link }
        body = try checked(document)
      }
      let title = call.arguments.optionalString("title")
      guard title != nil || body != nil || call.arguments["appState"] != nil || call.arguments.optionalString("dataScript") != nil else { throw ToolFailure("Give something to change.") }
      if title == nil && body == nil {
        return editedArtifactShape.result(["artifactID": .string(id), "basedOn": .string(try await library.artifact(id).artifact.stamp)])
      }
      let (written, replaced) = try await library.writeArtifact(id, basedOn: try call.arguments.string("basedOn"),
                                                                title: title, body: body)
      return editedArtifactShape.result(["artifactID": .string(id), "basedOn": .string(written.artifact.stamp),
                                         "changedSinceRead": .bool(replaced),
                                         "missingFiles": missing.map { .array($0.map(JSONValue.string)) }])
    }),
  WovenTool(
    name: "ask_app_data",
    description: "Send one request to the script an app's data comes from, as the app does, and get its `answer`.\nIt reads or changes the app's data from any machine and fails while the machine that holds it is offline. The app's `html` (`read_artifact`) shows the requests its script takes.",
    input: schema(["artifactID": text("The app."), "request": .object(["type": .string("object"), "description": .string("The request, as the script takes it.")])],
                  required: ["artifactID", "request"]),
    output: appDataShape.schema,
    groups: [.notes],
    run: { call in
      guard let request = call.arguments["request"], request.objectValue != nil else { throw ToolFailure("Give `request` as an object.") }
      let text = String(decoding: try Wire.encoder.encode(request), as: UTF8.self)
      let id = try call.arguments.string("artifactID")
      guard let link = NoteDocument.decode(try await call.tools.library.artifact(id).body).dataLink else {
        throw ToolFailure("This app isn't linked to any data.")
      }
      let answer = try await call.tools.appData.answer(AskAppData(artifactID: id, link: link, request: text), forwarded: false).answer ?? "null"
      guard answer.utf8.count <= 256 << 10 else {
        throw ToolFailure("The answer is \(answer.utf8.count >> 10) KB, too much to read here. If the request only reads, ask for less at a time.")
      }
      // Not through the shape, which leaves out what is false.
      return .structured(.object(["answer": try JSONDecoder().decode(JSONValue.self, from: Data(answer.utf8))]))
    }),
]

/// What `dataScript` asks for: nil leaves the app's data link as it is, and
/// `.some(nil)` removes it. The script runs whenever the app asks, outside
/// the chat's own permissions, so only a chat on the machine that has it can
/// link it, and one that may not do everything unasked asks the person.
private func dataLink(_ call: ToolRequest, kind: NoteArtifactKind, now current: AppDataLink?) async throws -> AppDataLink?? {
  guard let given = call.arguments.optionalString("dataScript") else { return nil }
  guard kind == .html else { throw ToolFailure("Only an app has a `dataScript`.") }
  guard !given.isEmpty else { return .some(nil) }
  let tools = call.tools
  guard let scripts = tools.appData.scripts else {
    throw ToolFailure("An iPhone or iPad runs no scripts. Link the app from a chat on the machine that holds its data.")
  }
  guard !call.forwarded, call.caller.isChatSession, let sessionID = call.caller.sessionID else {
    throw ToolFailure("Only a chat on the machine that holds the data can link an app to it. Start one there with `start_session`.")
  }
  let link = AppDataLink(machineID: tools.machineID, script: try scripts.checked(given))
  guard link != current else { return nil }
  if await tools.subagents.ceiling(of: sessionID).rank < 3 {
    let prompt = Prompt(id: UUID().uuidString.lowercased(), kind: .approval, text: """
      Let this app use \(link.script)? It runs on \(await tools.library.deviceName(link.machineID)) whenever the app \
      asks, without asking you again.
      """, options: [PromptOption(id: "link", name: "Link the app", allowsOnce: true)])
    guard let answer = try await tools.sessions.host(for: sessionID).ask(prompt) else {
      throw ToolFailure("Your chat has no running turn to ask the person in, so the app was not linked.")
    }
    guard case .option("link") = answer else { throw ToolFailure("The person said no, so the app was not linked. Do not ask again.") }
  }
  return .some(link)
}

// MARK: Goals

extension ToolRequest {
  /// The calling session, which goals are for.
  package func callingSession() async throws -> Session {
    guard let sessionID = caller.sessionID, let session = try await tools.library.session(sessionID) else {
      throw ToolFailure("Only an agent session can use this.")
    }
    return session
  }

  /// The chat timers and wake-ups are for: the calling session, or the channel's main chat or
  /// thread that called. A thread just begun is saved a moment after it first speaks, so it is waited for.
  package func callingChat() async throws -> Session {
    guard caller.sessionID == nil, let channelID = caller.channelID else { return try await callingSession() }
    let deadline = ContinuousClock.now + .seconds(10)
    repeat {
      if let id = try await tools.library.channelChatSession(channelID: channelID, conversationID: caller.channelConversation?.id,
                                                             unsaved: true),
         let session = try await tools.library.session(id) { return session }
      try await Task.sleep(for: .milliseconds(200))
    } while ContinuousClock.now < deadline
    throw ToolFailure("This chat is not saved yet. Try again in a moment.")
  }
}

private let goalMet = WovenTool(
  name: "goal_met",
  description: "Say that this session's goal is met, with what shows it.\nThe goal is cleared and you are no longer asked to continue toward it. Only call it when the goal truly is met.",
  input: schema(["evidence": text("What shows the goal is met.")], required: ["evidence"]),
  output: goalShape.schema,
  forChannels: false,
  run: { call in
    let session = try await call.callingSession()
    if let forwarded = try await call.forward(to: session.machineID) { return forwarded }
    try await call.tools.sessions.host(for: session.id).goalMet(try call.arguments.string("evidence"))
    return goalShape.result(["cleared": .bool(true)])
  })

/// `goal_met`: the goal is cleared.
private let goalShape = Shape(["cleared": Field.boolean], required: ["cleared"])
