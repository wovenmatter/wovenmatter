import Foundation
import WovenLibrary
import WovenProtocol

// The one Woven tool catalog. Each entry is what an agent sees and how this
// server carries it out. These are the tools every host offers; a machine
// adds its own groups (databases, places, bots, the UI's, the scheduler's).

/// The tools every host offers, in catalog order: sessions, visual replies,
/// notes and the rest, and goals.
package let coreTools = sessionTools + visualReplyTools + artifactTools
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
  case .running: return ["state": .string("running"), "awaitingPerson": .bool(state.awaiting)]
  case .nativeSessionGone: return ["state": .string("ended")]
  case .idle: return ["state": .string("idle"), "awaitingPerson": .bool(state.awaiting)]
  }
}

/// A session as a result shows it. `you` marks the caller's own.
private let sessionShape = Shape([
  "id": Field.string, "title": Field.string, "runtime": Field.string, "machineID": Field.string, "machine": Field.string,
  "lastActivityAt": Field.string, "archived": Field.boolean, "you": Field.boolean,
].merging(runStateFields) { first, _ in first }, required: ["id"])

private let sessionListing = Listing(name: "sessions", item: sessionShape)

/// A transcript: the session, then its items as text, one per line, and the
/// last item's sequence number, for `afterSequence`.
private let transcriptShape = sessionShape.adding(["text": Field.string, "lastSequence": Field.integer])

/// What `start_session` returns: the new session and the machine it runs on.
private let startedShape = Shape(["sessionID": Field.string, "machineID": Field.string], required: ["sessionID"])
private let sentShape = Shape(["sessionID": Field.string], required: ["sessionID"])
/// What `stop_session` returns: `stopped` says a turn was running.
private let stoppedShape = Shape(["sessionID": Field.string, "stopped": Field.boolean], required: ["sessionID"])

// MARK: Sessions

private let sessionTools: [WovenTool] = [
  WovenTool(
    name: "list_sessions",
    description: "List agent sessions (chats) on every machine, newest first: id, title, runtime, machine, last activity, and whether a turn is running.\nFilter by machine or by words in the title. `you` marks your own session.",
    input: schema(["machineID": text("Only this machine's sessions."), "query": text("Words the title contains."),
                   "includeArchived": flag("Include archived sessions.")]),
    output: sessionListing.shape.schema,
    readOnly: true,
    groups: [.history],
    run: { call in
      let tools = call.tools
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
    description: "Read a session's saved transcript: whether a turn is running, then messages and tool calls in order, each with its sequence number.\nReturns the last `limit` items, or those after `afterSequence`, as `text`, and `lastSequence`. Works for any machine's session, and for bot chats and the Forum.",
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
      var result: [String] = []
      for item in items {
        let who = item.author?.name
        switch item.content {
        case .userMessage(let text, let attachments):
          let files = attachments.isEmpty ? "" : " [attached: \(attachments.map(\.name).joined(separator: ", "))]"
          result.append("#\(item.sequence) \(who ?? "person"): \(text)\(files)")
        case .assistantMessage(let text):
          result.append("#\(item.sequence) \(who ?? "agent"): \(text)")
        case .toolCall(let tool):
          guard tool.kind != .thinking else { continue }
          // Questions the agent asked, each with the person's answer.
          if let questions = tool.questions, tool.kind == .question, !tool.failed {
            let asked = questions.map { question in
              let answer = question.answer.map { $0.isEmpty ? "left unanswered" : $0.joined(separator: ", ") } ?? "not answered"
              return "\(question.text) → \(answer)"
            }
            result.append("#\(item.sequence) asked the person: \(asked.joined(separator: "; "))")
            continue
          }
          let output = (tool.output ?? "").prefix(600)
          // A script names the tools it called.
          let called = (tool.calls ?? []).map { $0.name.isEmpty ? $0.title ?? "" : $0.name + ($0.failed ? " (failed)" : "") }
          result.append("#\(item.sequence) tool \(tool.title ?? tool.name)\(tool.failed ? " (failed)" : "")"
                        + (called.isEmpty ? "" : " calling \(called.joined(separator: ", "))") + ": \(output)")
        case .notice(let notice):
          result.append("#\(item.sequence) notice: \(notice.text)")
        case .visualReply(let reply):
          result.append("#\(item.sequence) visual reply shown in the chat: \(reply.title)")
        }
      }
      var fields = await call.tools.fields(of: session, caller: call.caller).merging(runState(session, in: states)) { first, _ in first }
      fields["text"] = .string(result.joined(separator: "\n"))
      fields["lastSequence"] = items.last.map { .count($0.sequence) }
      return transcriptShape.result(fields)
    }),
  WovenTool(
    name: "start_session",
    description: "Start a new agent session on a machine and give it a first message; returns its `sessionID`.\nIt runs on that machine with the runtime given (from `list_places`). Use only when the work needs another agent; it does not report back by itself, so read it later with `read_session`, which says whether its turn is still running.",
    input: schema(["runtime": text("The runtime, as `list_places` names it (codex, claudeCode, grokBuild, openCode, piDurable)."),
                   "title": text("A short title."), "message": text("The first message: everything the agent needs."),
                   "folderID": text("Work in this folder (it decides the machine)."),
                   "machineID": text("Run on this machine when no folder is given; default this one.")],
                  required: ["runtime", "title", "message"]),
    output: startedShape.schema,
    forBots: true,
    groups: [.sessions],
    run: { call in
      let tools = call.tools
      var owner = call.arguments.optionalString("machineID") ?? tools.machineID
      if let folderID = call.arguments.optionalString("folderID") {
        guard let folder = try await tools.library.folder(folderID) else { throw ToolFailure("No folder \(folderID).") }
        owner = folder.machineID
      }
      if let forwarded = try await call.forward(to: owner) {
        // The caller addresses the session next from here: this machine holds it before it hears.
        if let id = forwarded.structuredContent?["sessionID"]?.string { await tools.waitForSession(id) }
        return forwarded
      }
      let runtime = RuntimeKind(rawValue: try call.arguments.string("runtime"))
      guard await tools.sessions.supports(runtime) else { throw ToolFailure(await tools.sessions.missing(runtime.rawValue)) }
      let session = try await tools.sessions.create(runtime: runtime, title: try call.arguments.string("title"),
                                                    folderID: call.arguments.optionalString("folderID"))
      try await tools.sessions.host(for: session.id).send(try call.arguments.string("message"), attachments: [],
                                                         author: try await tools.author(call.caller))
      return startedShape.result(["sessionID": .string(session.id), "machineID": .string(session.machineID)])
    }),
  WovenTool(
    name: "send_to_session",
    description: "Send a message to another agent session, on any machine: it starts a turn there, or joins the one running.\nIt returns once that session took it. The message is marked as coming from you. Fails while its machine is offline.",
    input: schema(["sessionID": text("The session to send to."), "text": text("The message.")], required: ["sessionID", "text"]),
    output: sentShape.schema,
    groups: [.sessions],
    run: { call in
      let session = try await call.tools.session(try call.arguments.string("sessionID"))
      guard session.id != call.caller.sessionID else { throw ToolFailure("That is your own session.") }
      guard session.runtime != .bots else {
        throw ToolFailure(call.caller.botID == nil ? "That is a bot chat; use `message_bot`." : "That is a bot chat, not an agent session.")
      }
      if let forwarded = try await call.forward(to: session.machineID) { return forwarded }
      try await call.tools.sessions.host(for: session.id).send(try call.arguments.string("text"), attachments: [],
                                                              author: try await call.tools.author(call.caller))
      return sentShape.result(["sessionID": .string(session.id)])
    }),
  WovenTool(
    name: "stop_session",
    description: "Stop the running turn of an agent session you manage (one you started or sent a message to), on any machine.\nIt stops as the person's Stop does; `stopped` says a turn was running. Never your own. The session stays, says you stopped it, and goes on with `send_to_session`. Fails while its machine is offline.",
    input: schema(["sessionID": text("The session to stop.")], required: ["sessionID"]),
    output: stoppedShape.schema,
    forBots: true,
    groups: [.sessions],
    run: { call in
      let session = try await call.tools.session(try call.arguments.string("sessionID"))
      guard session.id != call.caller.sessionID else { throw ToolFailure("That is your own session.") }
      guard session.runtime != .bots else { throw ToolFailure("That is a bot chat, not an agent session.") }
      if let forwarded = try await call.forward(to: session.machineID) { return forwarded }
      // Decided on the owning machine, from what is saved: the caller is an author in the session.
      let author = try await call.tools.author(call.caller)
      guard author.sessionID != nil || author.botID != nil,
            try await call.tools.library.hasItem(in: session.id, from: author) else {
        throw ToolFailure("You can stop only a session you started or have sent a message to.")
      }
      let running = try await call.tools.sessions.host(for: session.id).interrupt(by: author.name)
      return stoppedShape.result(["sessionID": .string(session.id), "stopped": .bool(running)])
    }),
]

private extension WovenTools {
  /// A session's own fields, as `sessionShape` has them.
  func fields(of session: Session, caller: ToolCaller) async -> [String: JSONValue?] {
    ["id": .string(session.id), "title": .string(session.title), "runtime": .string(session.runtime.rawValue),
     "machineID": .string(session.machineID), "machine": .string(await machineName(session.machineID)),
     "lastActivityAt": .time(session.lastActivityAt), "archived": .bool(session.archived),
     "you": .bool(session.id == caller.sessionID)]
  }
}

extension WovenTools {
  /// How a message from `caller` is marked in the session it reaches.
  package func author(_ caller: ToolCaller) async throws -> ItemAuthor {
    if let sessionID = caller.sessionID, let session = try await library.session(sessionID) {
      return ItemAuthor(botID: nil, name: session.title, sessionID: sessionID)
    }
    if let botID = caller.botID {
      let name = (try? await library.savedBots())?.bots.first { $0.id == botID }?.name
      return ItemAuthor(botID: botID, name: name ?? "A bot")
    }
    return ItemAuthor(botID: nil, name: "An agent")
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
      in the chat. It is not a page or an app: it is not in the library and cannot be edited. It fills the chat's \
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
      let html = try VisualReplies.authored(call.arguments, fromBot: call.caller.botID != nil)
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
      // A bot runs in its own machine: nothing on this one is read for it.
      let fromBot = call.caller.botID != nil
      let prepared = try VisualReplies.prepare(html, readingDisk: !fromBot)
      guard fromBot || prepared.missingImages.isEmpty else {
        throw ToolFailure("These local images are missing, unreadable or not images, so nothing was shown: "
                          + prepared.missingImages.joined(separator: ", "))
      }
      guard call.caller.sessionID != nil || call.caller.botID != nil else {
        throw ToolFailure("`render_html` shows a visual reply in a Woven Matter chat, and this caller is not in one.")
      }
      let tools = call.tools
      let data = Data(prepared.html.utf8)
      var published = VisualReply(title: title, height: height, width: width, digest: try await tools.library.storeContent(data),
                               size: Int64(data.count))
      // A bot's chat and Forum seat are its runtime's own; the visual reply reaches it with the
      // call's result, and from a seat the runtime posts it to the Forum.
      guard let sessionID = call.caller.sessionID else {
        return shownShape.result([
          "shownIn": .string(call.caller.inForum == true ? "forum" : "chat"), "title": .text(title),
          "missingImages": prepared.missingImages.isEmpty ? nil : .array(prepared.missingImages.map(JSONValue.string)),
          "note": prepared.missingImages.isEmpty ? nil : .string("Local files are not embedded from a bot, so these stay as "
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
/// title, and from a bot the local images it could not embed.
private let shownShape = Shape(["shownIn": Field.choice(["chat", "forum"]), "title": Field.string,
                                "missingImages": Field.strings, "note": Field.string], required: ["shownIn"])

// MARK: Notes, pages, sheets and apps

private let artifactKinds: [String: NoteArtifactKind] = ["note": .note, "page": .canvas, "sheet": .spreadsheet, "app": .html]

private func kindName(_ kind: NoteArtifactKind) -> String {
  artifactKinds.first { $0.value == kind }?.key ?? kind.rawValue
}

/// A document is saved only when it is one this release can read whole.
private func checked(_ document: NoteDocument) throws -> String {
  let body = try document.encoded()
  do { _ = try NoteDocument.editableDocument(from: body) } catch {
    throw ToolFailure("That content cannot be saved: \(error.localizedDescription)")
  }
  if document.kind == .canvas, body.utf8.count > DocumentLimits.maximumBoardBytes { throw ToolFailure("The page would be too large.") }
  return body
}

/// An artifact as `list_artifacts` shows it.
private let artifactListing = Listing(name: "artifacts", item: Shape([
  "id": Field.string, "kind": Field.choice(artifactKinds.keys.sorted()), "title": Field.string, "preview": Field.string,
], required: ["id"]))

/// An artifact as `read_artifact` shows it: a note's or sheet's `text`, a
/// page's outline as `text`, or an app's `html` and saved `state`.
private let artifactShape = Shape([
  "id": Field.string, "kind": Field.choice(artifactKinds.keys.sorted()), "title": Field.string, "basedOn": Field.string,
  "text": Field.string, "html": Field.string, "state": Field.object,
], required: ["id", "basedOn"])

/// What `create_artifact` returns: the new artifact and the stamp to give `edit_artifact`.
private let createdArtifactShape = Shape(["artifactID": Field.string, "kind": Field.string, "basedOn": Field.string],
                                         required: ["artifactID", "basedOn"])

/// What `edit_artifact` returns: the stamp to give it next, and whether
/// another change since it was read was kept in its history.
private let editedArtifactShape = Shape(["artifactID": Field.string, "basedOn": Field.string, "changedSinceRead": Field.boolean],
                                        required: ["artifactID", "basedOn"])

private let artifactTools: [WovenTool] = [
  WovenTool(
    name: "list_artifacts",
    description: "List notes, pages, sheets and apps, most recently changed first: id, kind, title, a preview.",
    input: schema(["kind": choice(["note", "page", "sheet", "app"], "Only this kind."), "query": text("Words the title or text contains.")]),
    output: artifactListing.shape.schema,
    readOnly: true,
    groups: [.notes],
    run: { call in
      var artifacts = try await call.tools.library.artifacts()
      if let kind = call.arguments.optionalString("kind") {
        guard let wanted = artifactKinds[kind] else { throw ToolFailure("kind is note, page, sheet or app.") }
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
    description: "Read a note, page, sheet or app: its title, its content and the `basedOn` stamp `edit_artifact` needs.\nThe content is a note's `text`, a page's components with their ids and revisions as `text`, a sheet's rows of cells as `text`, or an app's `html` and saved `state`.",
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
      case .note, .spreadsheet: fields["text"] = .string(DocumentText.text(of: body))
      case .canvas: fields["text"] = .string(DocumentText.outline(of: body))
      case .html:
        fields["html"] = .string(body.html)
        if let state = body.artifactState, !state.isEmpty { fields["state"] = try? JSONValue(encoding: state) }
      }
      return artifactShape.result(fields)
    }),
  WovenTool(
    name: "create_artifact",
    description: "Create a note (plain text), a page (empty, then add components with `edit_artifact`) or an app (a whole HTML document); a sheet cannot be created here.\nAn app can link a database: give `databaseID` and `query`. The rows (an array of objects) arrive as `window.wovenMatterData`, often after the app has loaded, and each arrival fires a `wovenmatterdatachange` event on `window`, so render on that event too. Returns its `artifactID` and `basedOn` stamp.",
    input: schema(["kind": choice(["note", "page", "app"], "What to create."), "title": text("Its title."),
                   "text": text("A note's text: `# ` headings, `- ` and `1. ` lists, a paragraph per line."),
                   "html": text("An app's whole HTML document."), "folderID": text("File it in this folder."),
                   "databaseID": text("An app's linked database."), "query": text("The SELECT whose rows an app reads.")],
                  required: ["kind", "title"]),
    output: createdArtifactShape.schema,
    groups: [.notes],
    run: { call in
      guard let kind = call.arguments.optionalString("kind").flatMap({ artifactKinds[$0] }), kind != .spreadsheet else {
        throw ToolFailure("kind is note, page or app.")
      }
      var document = NoteDocument(kind: kind)
      if kind == .note, let text = call.arguments.optionalString("text") { document = DocumentText.note(text) }
      if kind == .html { document.html = call.arguments.optionalString("html") ?? "" }
      try await linkDatabase(call, into: &document)
      let created = try await call.tools.library.createArtifact(kind: kind, title: try call.arguments.string("title"),
                                                                folderID: call.arguments.optionalString("folderID"),
                                                                body: try checked(document))
      return createdArtifactShape.result(["artifactID": .string(created.artifact.id), "kind": .string(kindName(kind)),
                                         "basedOn": .string(created.artifact.stamp)])
    }),
  WovenTool(
    name: "edit_artifact",
    description: """
      Change a note, page or app you have read, or rename a sheet, with the `basedOn` stamp from `read_artifact`.
      Give any of: `title`; \
      a note's whole new `text`; an app's whole new `html`; `appState` edits; or `pageEdits` for a page. Each page \
      edit is an object with `action` (add, update, move, remove, setPurpose), `id` and `expectedRevision` from the \
      outline (for update, move and remove), `kind` (text, task or section, for add), `patch` (`text`, and for a \
      task `status` todo|doing|blocked|done, `outcome`, `details`), `position` (`parentID`, `afterID` or `atStart`; \
      add appends when omitted), `removal` (for a section: promoteChildren, or removeSubtree with the outline's \
      `subtreeRevision` as `expectedSubtreeRevision`), `purpose`. \
      `appState` edits are `{action: set|remove, key, value, expectedVersion}`. An app's `databaseID` and `query` \
      change the database it reads as `window.wovenMatterData` (see `create_artifact`). Returns the new `basedOn`, \
      and `changedSinceRead` when someone changed it since you read it; their version is kept in its history.
      """,
    input: schema(["artifactID": text("The artifact."), "basedOn": text("The stamp from when you read it."),
                   "title": text("A new title."), "text": text("A note's whole new text."), "html": text("An app's whole new HTML."),
                   "pageEdits": .object(["type": .string("array"), "items": .object(["type": .string("object")]),
                                         "description": .string("Page component edits, applied in order.")]),
                   "appState": .object(["type": .string("array"), "items": .object(["type": .string("object")]),
                                        "description": .string("Edits to an app's saved state.")]),
                   "databaseID": text("An app's linked database."), "query": text("The SELECT whose rows an app reads.")],
                  required: ["artifactID", "basedOn"]),
    output: editedArtifactShape.schema,
    groups: [.notes],
    run: { call in
      let library = call.tools.library
      let id = try call.arguments.string("artifactID")
      let current = try await library.artifact(id)
      let kind = current.artifact.kind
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
      if call.arguments.optionalString("html") != nil || call.arguments.optionalString("databaseID") != nil {
        guard kind == .html else { throw ToolFailure("`html` and `databaseID` change an app; this is a \(kindName(kind)).") }
        var document = try NoteDocument.editableDocument(from: (try await library.artifact(id)).body)
        if let html = call.arguments.optionalString("html") { document.html = html }
        try await linkDatabase(call, into: &document)
        body = try checked(document)
      }
      if let edits = call.arguments["pageEdits"], edits != .array([]) {
        guard kind == .canvas else { throw ToolFailure("`pageEdits` change a page; this is a \(kindName(kind)).") }
        var document = try NoteDocument.editableDocument(from: current.body)
        let decoded: [PageEdit]
        do { decoded = try edits.decode([PageEdit].self) } catch { throw ToolFailure("A page edit could not be read: \(error)") }
        for (index, edit) in decoded.enumerated() {
          do { try document.applyPageEdit(edit) } catch {
            throw ToolFailure("Page edit \(index + 1) failed, so nothing was changed: \(error.localizedDescription) Read the page again.")
          }
        }
        body = try checked(document)
      }
      let title = call.arguments.optionalString("title")
      guard title != nil || body != nil || call.arguments["appState"] != nil else { throw ToolFailure("Give something to change.") }
      if title == nil && body == nil {
        return editedArtifactShape.result(["artifactID": .string(id), "basedOn": .string(try await library.artifact(id).artifact.stamp)])
      }
      let (written, replaced) = try await library.writeArtifact(id, basedOn: try call.arguments.string("basedOn"),
                                                                title: title, body: body)
      return editedArtifactShape.result(["artifactID": .string(id), "basedOn": .string(written.artifact.stamp),
                                         "changedSinceRead": .bool(replaced)])
    }),
]

/// Links the database `databaseID` names to an app, read through `query`.
private func linkDatabase(_ call: ToolRequest, into document: inout NoteDocument) async throws {
  guard let databaseID = call.arguments.optionalString("databaseID") else { return }
  guard document.kind == .html else { throw ToolFailure("Only an app links a database here.") }
  guard let query = call.arguments.optionalString("query"), !query.isEmpty else { throw ToolFailure("Give the `query` the app reads.") }
  guard let database = try await call.tools.host?.databases().first(where: { $0.id == databaseID }) else {
    throw ToolFailure("No database \(databaseID).")
  }
  document.databaseLink = DatabaseArtifactLink(sourceID: database.machineID, databaseID: database.id,
                                               relativePath: "data.sqlite", sqliteQuery: query)
}

// MARK: Goals

extension ToolRequest {
  /// The calling session, which timers, wake-ups and goals are for.
  package func callingSession() async throws -> Session {
    guard let sessionID = caller.sessionID, let session = try await tools.library.session(sessionID) else {
      throw ToolFailure("Only an agent session can use this.")
    }
    return session
  }
}

private let goalMet = WovenTool(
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
  })

/// `goal_met`: the goal is cleared.
private let goalShape = Shape(["cleared": Field.boolean], required: ["cleared"])
