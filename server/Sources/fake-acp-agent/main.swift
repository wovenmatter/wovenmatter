import Foundation

// A scripted ACP agent for tests. It keeps each native session as a file in
// $FAKE_ACP_STORE, so a session outlives the process the way a real
// runtime's does, and deleting the file loses it. Each turn answers
// "pid <process> turn <n>: <text>" and makes one tool call; a turn whose text
// contains "permission" first asks for permission and says which option was
// chosen; one containing "question" asks a one-field form and says the answer;
// one containing "thinks" first thinks without text, as Claude Code reports it;
// after one containing "idle compaction" the agent compacts by itself a moment
// later, as Claude Code's adapter does a session left idle (see `compactByItself`).
// With FAKE_ACP_ANTIGRAVITY set it behaves as `agy acp` does: it asks for
// authentication until told `oauth-personal`, and a turn containing "hold"
// waits for a second `session/prompt`, which steers it: the first prompt's
// reply comes, then the steer's text and its reply, then a `usage_update`;
// a steer containing "refuse" is refused before the first prompt's reply.

let store = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FAKE_ACP_STORE"] ?? NSTemporaryDirectory())
let pid = ProcessInfo.processInfo.processIdentifier
var nextRequest = 1000
var waiting: [Int: @MainActor ([String: Any]) -> Void] = [:]
var turns: [String: Int] = [:]
/// Whether the client takes ACP's `compaction_update`s (`session.compaction`).
var compactionUpdates = false
let antigravity = ProcessInfo.processInfo.environment["FAKE_ACP_ANTIGRAVITY"] != nil
var authenticated = !antigravity
/// A held turn's prompt, waiting for the prompt that steers it.
var held: Any?

func send(_ message: [String: Any]) {
  var object = message
  object["jsonrpc"] = "2.0"
  guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
  FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func update(_ session: String, _ update: [String: Any]) {
  send(["method": "session/update", "params": ["sessionId": session, "update": update]])
}

/// A model, a permission mode and two speed switches, as Codex has them, and
/// no thinking levels. Only the large model offers Ultrafast (`offered`).
var configOptions: [[String: Any]] = [
  ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "fake-small",
   "options": [["value": "fake-small", "name": "Fake small"], ["value": "fake-large", "name": "Fake large"]]],
  ["id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "ask",
   "options": [["value": "ask", "name": "Ask"], ["value": "auto", "name": "Auto"]]],
  speedSwitch("fast-mode", "Fast mode"),
  speedSwitch("ultrafast-mode", "Ultrafast mode"),
]

func speedSwitch(_ id: String, _ name: String) -> [String: Any] {
  ["id": id, "name": name, "category": "speed", "type": "select", "currentValue": "off",
   "options": [["value": "off", "name": "Off"], ["value": "on", "name": "On"]]]
}

/// The options the current model offers: Ultrafast only on the large model,
/// which another model turns off, as Codex's catalog has it for a model
/// without that tier.
@MainActor func offered() -> [[String: Any]] {
  let large = configOptions.first { $0["id"] as? String == "model" }?["currentValue"] as? String == "fake-large"
  if !large, let index = configOptions.firstIndex(where: { $0["id"] as? String == "ultrafast-mode" }) {
    configOptions[index]["currentValue"] = "off"
  }
  return configOptions.filter { large || $0["id"] as? String != "ultrafast-mode" }
}

func file(_ session: String) -> URL { store.appendingPathComponent(session) }

/// The sign-in, as Codex's adapter says it once it has read it, which may be
/// after a session opened: a ChatGPT account unless `FAKE_ACP_SIGN_IN` says.
var signInSaid = false
@MainActor func saySignIn() {
  guard !signInSaid else { return }
  signInSaid = true
  let kind = ProcessInfo.processInfo.environment["FAKE_ACP_SIGN_IN"] ?? "account"
  send(["method": "_auth/status_update", "params": ["authStatus": ["kind": kind]]])
}

/// What the adapter received in the setup request, before any live changes.
@MainActor func setup(_ params: [String: Any], _ session: String) {
  let options = params["configOptions"] as? [[String: String]] ?? []
  if ProcessInfo.processInfo.environment["FAKE_ACP_RECORD_SETUP"] != nil {
    try? JSONEncoder().encode(options).write(to: file(session).appendingPathExtension("setup"))
  }
  for option in options {
    if option["configId"] == ProcessInfo.processInfo.environment["FAKE_ACP_REFUSE"] { continue }
    if let index = configOptions.firstIndex(where: { $0["id"] as? String == option["configId"] }),
       let values = configOptions[index]["options"] as? [[String: String]],
       values.contains(where: { $0["value"] == option["value"] }) {
      configOptions[index]["currentValue"] = option["value"]
    }
  }
}

@MainActor func openingModel() {
  guard let config = ProcessInfo.processInfo.environment["CODEX_CONFIG"],
        let model = ((try? JSONSerialization.jsonObject(with: Data(config.utf8))) as? [String: Any])?["model"] as? String,
        let index = configOptions.firstIndex(where: { $0["id"] as? String == "model" }) else { return }
  configOptions[index]["currentValue"] = model
}

@MainActor func prompt(_ id: Any, _ session: String, _ text: String) {
  // A faster speed a turn runs at, as Codex keeps a turn's service tier.
  if let on = offered().first(where: { $0["category"] as? String == "speed" && $0["currentValue"] as? String == "on" }) {
    try? (on["id"] as? String ?? "").write(to: file(session).appendingPathExtension("speed"), atomically: true, encoding: .utf8)
  }
  let number = (turns[session] ?? (Int((try? String(contentsOf: file(session), encoding: .utf8)) ?? "") ?? 0)) + 1
  turns[session] = number
  try? String(number).write(to: file(session), atomically: true, encoding: .utf8)
  func finish(_ chosen: String?) {
    update(session, ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "pid \(pid) turn \(number): "]])
    update(session, ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text + (chosen.map { " (\($0))" } ?? "")]])
    update(session, ["sessionUpdate": "tool_call", "toolCallId": "call-\(number)", "title": "List files", "kind": "execute",
                     "status": "in_progress", "rawInput": ["command": "ls"]])
    update(session, ["sessionUpdate": "tool_call_update", "toolCallId": "call-\(number)", "status": "completed",
                     "content": [["type": "content", "content": ["type": "text", "text": "a.txt"]]]])
    send(["id": id, "result": ["stopReason": "end_turn", "usage": ["inputTokens": 3, "outputTokens": 2]]])
    if text.contains("idle compaction") { compactByItself(session, number, updates: compactionUpdates) }
  }
  if text.contains("thinks") {
    for tokens in [40, 90] {
      send(["method": "_claude/sdkMessage", "params": ["sessionId": session, "message": [
        "type": "system", "subtype": "thinking_tokens", "estimated_tokens": tokens, "estimated_tokens_delta": 50,
      ]]])
    }
  }
  if text.hasPrefix("app access") {
    nextRequest += 1
    waiting[nextRequest] = { result in
      let content = result["content"] as? [String: String]
      let meta = result["_meta"] as? [String: String]
      finish([result["action"] as? String, content?["approval"], meta?["persist"]].compactMap { $0 }.joined(separator: " "))
    }
    var meta: [String: Any] = ["app_name": "Preview", "persist": ["session", "always"]]
    if text == "app access restricted" { meta = ["connector_id": "computer-use", "tool_params": ["app": "Preview"], "persist": ["session"]] }
    if text == "app access untagged" { meta = [:] }
    send(["id": nextRequest, "method": "elicitation/create", "params": [
      "sessionId": session, "mode": "form", "message": meta.isEmpty ? "Allow Preview?" : "Allow app access?",
      "_meta": meta,
      "requestedSchema": ["type": "object", "required": ["approval"], "properties": [
        "approval": ["type": "string", "oneOf": [["const": "once", "title": "Allow once"],
          ["const": "session", "title": "Allow for this session"], ["const": "always", "title": "Always allow Preview"]]],
      ]],
    ]])
    return
  }
  if text.contains("question") {
    nextRequest += 1
    waiting[nextRequest] = { result in
      let content = result["content"] as? [String: Any]
      finish(result["action"] as? String == "accept" ? content?["colour"] as? String : result["action"] as? String)
    }
    send(["id": nextRequest, "method": "elicitation/create", "params": [
      "sessionId": session, "mode": "form", "message": "Which colour?",
      "requestedSchema": ["type": "object", "required": ["colour"],
                          "properties": ["colour": ["type": "string", "enum": ["red", "blue"]]]],
    ]])
    return
  }
  guard text.contains("permission") else { return finish(nil) }
  nextRequest += 1
  waiting[nextRequest] = { result in
    let outcome = result["outcome"] as? [String: Any]
    finish(outcome?["optionId"] as? String ?? "cancelled")
  }
  if text == "app permission" {
    send(["id": nextRequest, "method": "session/request_permission", "params": [
      "sessionId": session, "toolCall": ["toolCallId": "elicitation:\(session):cua_repl:1", "title": "Question from MCP server",
        "rawInput": ["serverName": "cua_repl", "description": "com.apple.Preview\nAllow Computer Use to use \"Preview\"?\nExample risk warning",
                     "schema": ["type": "object", "properties": [:], "title": "Computer Use"]]],
      "options": [["optionId": "accept", "name": "Allow", "kind": "allow_once"],
                  ["optionId": "allow_session", "name": "Allow for this session", "kind": "allow_always"],
                  ["optionId": "decline", "name": "Deny", "kind": "reject_once"],
                  ["optionId": "cancel", "name": "Cancel", "kind": "reject_once"]],
    ]])
    return
  }
  send(["id": nextRequest, "method": "session/request_permission", "params": [
    "sessionId": session, "toolCall": ["toolCallId": "call-\(number)", "title": "Run ls"],
    "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"], ["optionId": "deny", "name": "Deny", "kind": "reject_once"]],
  ]])
}

/// A turn the agent starts by itself, half a second after the prompt's: it
/// compacts the conversation, as Claude Code's adapter reports it. With
/// `updates`, as ACP compaction updates; else as its stand-in "Compact
/// conversation" call of kind `think`. Either way its token counts come
/// after the compaction completed, and nothing else ends the turn but, for
/// the stand-in, the cost of the cycle.
func compactByItself(_ session: String, _ number: Int, updates: Bool) {
  DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
    let id = "compaction-\(number)"
    let facts: [String: Any] = ["preTokens": 294_964, "postTokens": 15_000, "trigger": "idle"]
    if updates {
      update(session, ["sessionUpdate": "compaction_update", "compactionId": id, "status": "in_progress"])
      update(session, ["sessionUpdate": "compaction_summary_chunk", "compactionId": id,
                       "content": ["type": "text", "text": "The person asked for \(number) things."]])
      update(session, ["sessionUpdate": "compaction_update", "compactionId": id, "status": "completed"])
      update(session, ["sessionUpdate": "compaction_update", "compactionId": id, "status": "completed", "_meta": facts])
    } else {
      update(session, ["sessionUpdate": "tool_call", "toolCallId": id, "title": "Compact conversation", "kind": "think",
                       "status": "in_progress", "_meta": ["claudeCode": ["toolName": "compact"]]])
      update(session, ["sessionUpdate": "tool_call_update", "toolCallId": id, "status": "completed"])
      update(session, ["sessionUpdate": "tool_call_update", "toolCallId": id, "rawOutput": facts])
      update(session, ["sessionUpdate": "usage_update", "used": 15_000, "size": 1_000_000,
                       "cost": ["amount": 0.5, "currency": "USD"]])
    }
  }
}

while let line = readLine() {
  guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
  let params = message["params"] as? [String: Any] ?? [:]
  guard let method = message["method"] as? String else {
    if let id = message["id"] as? Int, let reply = waiting.removeValue(forKey: id) { reply(message["result"] as? [String: Any] ?? [:]) }
    continue
  }
  let id = message["id"]
  switch method {
  case "initialize":
    let capabilities = params["clientCapabilities"] as? [String: Any]
    compactionUpdates = (capabilities?["session"] as? [String: Any])?["compaction"] is [String: Any]
    send(["id": id!, "result": ["protocolVersion": 1, "agentCapabilities": [
      "loadSession": true, "sessionCapabilities": ["options": [:]], "auth": ["status": [:]],
    ]]])
    saySignIn()
  case "authenticate":
    authenticated = params["methodId"] as? String == "oauth-personal"
    send(["id": id!, "result": [:]])
  case "session/new" where !authenticated, "session/load" where !authenticated:
    send(["id": id!, "error": ["code": -32000, "message": "Authentication required"]])
  case "session/prompt" where antigravity:
    let session = params["sessionId"] as? String ?? ""
    let text = (params["prompt"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: " ")
    if let first = held, text.contains("refuse") {
      held = nil
      send(["id": id!, "error": ["code": -32603, "message": "Steer refused"]])
      send(["id": first, "result": ["stopReason": "end_turn"]])
    } else if let first = held {
      held = nil
      send(["id": first, "result": ["stopReason": "end_turn"]])
      // The steer is answered a moment after the first reply, as a reply of its own.
      Thread.sleep(forTimeInterval: 0.3)
      update(session, ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "steered: \(text)"]])
      send(["id": id!, "result": ["stopReason": "end_turn"]])
      update(session, ["sessionUpdate": "usage_update", "used": 10, "size": 100])
    } else if text.contains("hold") {
      update(session, ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "holding "]])
      held = id
    } else {
      prompt(id!, session, text)
    }
  case "session/new":
    openingModel()
    let session = UUID().uuidString.lowercased()
    try? "0".write(to: file(session), atomically: true, encoding: .utf8)
    setup(params, session)
    send(["id": id!, "result": ["sessionId": session, "configOptions": offered()]])
  case "session/load":
    let session = params["sessionId"] as? String ?? ""
    guard FileManager.default.fileExists(atPath: file(session).path) else {
      send(["id": id!, "error": ["code": -32002, "message": "Resource not found"]])
      continue
    }
    // With a model setting, the model it resumed on, before anything chooses another.
    openingModel()
    if ProcessInfo.processInfo.environment["CODEX_CONFIG"] != nil {
      let resumedOn = configOptions.first { $0["id"] as? String == "model" }?["currentValue"] as? String ?? ""
      try? resumedOn.write(to: file(session).appendingPathExtension("resumed"), atomically: true, encoding: .utf8)
    }
    // A resumed session replays its history first.
    update(session, ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "replayed history"]])
    setup(params, session)
    send(["id": id!, "result": ["configOptions": offered()]])
  case "session/prompt":
    let session = params["sessionId"] as? String ?? ""
    let text = (params["prompt"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: " ")
    prompt(id!, session, text)
  case "session/set_config_option":
    if let refused = ProcessInfo.processInfo.environment["FAKE_ACP_REFUSE"], params["configId"] as? String == refused {
      send(["id": id!, "error": ["code": -32603, "message": "Change failed"]])
      continue
    }
    if let index = configOptions.firstIndex(where: { $0["id"] as? String == params["configId"] as? String }) {
      // One speed at a time.
      if configOptions[index]["category"] as? String == "speed", params["value"] as? String == "on" {
        for other in configOptions.indices where configOptions[other]["category"] as? String == "speed" {
          configOptions[other]["currentValue"] = "off"
        }
      }
      configOptions[index]["currentValue"] = params["value"]
    }
    send(["id": id!, "result": ["configOptions": offered()]])
  case "session/cancel":
    break
  default:
    if let id { send(["id": id, "error": ["code": -32601, "message": "No method \(method)"]]) }
  }
}
