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

/// A model and a permission mode, and no thinking levels.
var configOptions: [[String: Any]] = [
  ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "fake-small",
   "options": [["value": "fake-small", "name": "Fake small"], ["value": "fake-large", "name": "Fake large"]]],
  ["id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "ask",
   "options": [["value": "ask", "name": "Ask"], ["value": "auto", "name": "Auto"]]],
]

func file(_ session: String) -> URL { store.appendingPathComponent(session) }

@MainActor func prompt(_ id: Any, _ session: String, _ text: String) {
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
    send(["id": id!, "result": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]]])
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
    let session = UUID().uuidString.lowercased()
    try? "0".write(to: file(session), atomically: true, encoding: .utf8)
    send(["id": id!, "result": ["sessionId": session, "configOptions": configOptions]])
  case "session/load":
    let session = params["sessionId"] as? String ?? ""
    guard FileManager.default.fileExists(atPath: file(session).path) else {
      send(["id": id!, "error": ["code": -32002, "message": "Resource not found"]])
      continue
    }
    // A resumed session replays its history first.
    update(session, ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "replayed history"]])
    send(["id": id!, "result": ["configOptions": configOptions]])
  case "session/prompt":
    let session = params["sessionId"] as? String ?? ""
    let text = (params["prompt"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: " ")
    prompt(id!, session, text)
  case "session/set_config_option":
    if let index = configOptions.firstIndex(where: { $0["id"] as? String == params["configId"] as? String }) {
      configOptions[index]["currentValue"] = params["value"]
    }
    send(["id": id!, "result": ["configOptions": configOptions]])
  case "session/cancel":
    break
  default:
    if let id { send(["id": id, "error": ["code": -32601, "message": "No method \(method)"]]) }
  }
}
