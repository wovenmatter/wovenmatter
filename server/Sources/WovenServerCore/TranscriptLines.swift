import Foundation
import WovenProtocol

/// A saved item as one line of a transcript an agent reads: `read_session`,
/// and the conversation a chat's new native session is given when it
/// continues or moves. Nil for what says nothing (a turn's end, thinking).
/// A tool call's output keeps its first `toolOutput` characters, or its
/// last with `toolOutputTail`, where a command's result is.
package func transcriptLine(_ item: SessionItem, toolOutput: Int = 600, toolOutputTail: Bool = false) -> String? {
  let who = item.author?.name
  switch item.content {
  case .userMessage(let text, let attachments, _):
    let files = attachments.isEmpty ? "" : " [attached: \(attachments.map(\.name).joined(separator: ", "))]"
    return "#\(item.sequence) \(who ?? "person"): \(text)\(files)"
  case .assistantMessage(let text, let attachments):
    let files = attachments.isEmpty ? "" : " [sent: \(attachments.map(\.name).joined(separator: ", "))]"
    return "#\(item.sequence) \(who ?? "agent"): \(text)\(files)"
  case .toolCall(let tool):
    guard tool.kind != .thinking else { return nil }
    // Questions the agent asked, each with the person's answer.
    if let questions = tool.questions, tool.kind == .question, !tool.failed {
      let asked = questions.map { question in
        let answer = question.answer.map { $0.isEmpty ? "left unanswered" : $0.joined(separator: ", ") } ?? "not answered"
        return "\(question.text) → \(answer)"
      }
      return "#\(item.sequence) asked the person: \(asked.joined(separator: "; "))"
    }
    let full = tool.output ?? ""
    let output = toolOutputTail ? String(full.suffix(toolOutput)) : String(full.prefix(toolOutput))
    // A script names the tools it called.
    let called = (tool.calls ?? []).map { $0.name.isEmpty ? $0.title ?? "" : $0.name + ($0.failed ? " (failed)" : "") }
    return "#\(item.sequence) tool \(tool.title ?? tool.name)\(tool.failed ? " (failed)" : "")"
      + (called.isEmpty ? "" : " calling \(called.joined(separator: ", "))") + ": \(output)"
  case .notice(let notice):
    guard notice.kind != .turnEnded else { return nil }
    let subagents = notice.subagents.map { " (subagent sessions " + $0.map(\.sessionID).joined(separator: ", ") + ")" } ?? ""
    return "#\(item.sequence) notice: \(notice.text)\(subagents)"
  case .visualReply(let reply):
    return "#\(item.sequence) visual reply shown in the chat: \(reply.title)"
  }
}

/// The conversation so far, within `budget` characters, for a native
/// session of a chat to pick up from: the person's last message, the
/// agent's last words, the person's first message and the last tool call
/// come first, then the other messages newest first, then everything else
/// newest first; what fits is given in order, and what was left out is
/// named by sequence numbers. Nil when nothing was said.
/// `after`: only what was said after that item, without notices, for a
/// native session that has the items up to it (`native_sessions.seen`).
/// Every line starts with its item's `#sequence`, so a slash command quoted
/// from the conversation never opens the turn and runs; no harness Woven
/// runs acts on a command later in a message, so nothing more is quoted.
package func conversationExcerpt(_ items: [SessionItem], after: Int = 0, budget: Int = 64_000) -> String? {
  let read = items.filter { $0.sequence > after }
  let lines = excerptLines(read, after: after)
  guard !lines.isEmpty else { return nil }
  func isMessage(_ item: SessionItem) -> Bool {
    switch item.content {
    case .userMessage, .assistantMessage: true
    default: false
    }
  }
  func last(_ matching: (ItemContent) -> Bool) -> Int? { lines.lastIndex { matching($0.item.content) } }
  var order: [Int] = []
  if let index = last({ if case .userMessage = $0 { true } else { false } }) { order.append(index) }
  if let index = last({ if case .assistantMessage = $0 { true } else { false } }) { order.append(index) }
  if let index = lines.firstIndex(where: { if case .userMessage = $0.item.content { true } else { false } }) { order.append(index) }
  if let index = last({ if case .toolCall = $0 { true } else { false } }) { order.append(index) }
  order += lines.indices.reversed().filter { isMessage(lines[$0].item) }
  order += lines.indices.reversed()
  // Each chosen line, and how much of it fits: a long message gives its start.
  var chosen: [Int: Int] = [:], left = budget
  for index in order where chosen[index] == nil && left > 0 {
    // No one line takes more than half: the agent's last words still fit after the person's.
    let count = min(lines[index].line.count, budget / 2)
    if count < left {
      chosen[index] = count
      left -= count + 1
    } else if left > 2_000, isMessage(lines[index].item) {
      chosen[index] = left
      left = 0
    }
  }
  var given: [String] = [], omitted: [Int] = []
  for (index, entry) in lines.enumerated() {
    guard let kept = chosen[index] else {
      omitted.append(entry.item.sequence)
      continue
    }
    given.append(kept < entry.line.count ? String(entry.line.prefix(kept)) + " […]" : entry.line)
  }
  // Items not read at all, before and between those read, are left out too.
  var expected = after + 1
  for item in read.sorted(by: { $0.sequence < $1.sequence }) {
    if item.sequence > expected { omitted += Array(expected..<item.sequence) }
    expected = max(expected, item.sequence + 1)
  }
  let leftOut = ranges(omitted)
  let title = after == 0 ? "The conversation so far" : "What was said since"
  return title + (leftOut.isEmpty ? "" : " (left out here: \(leftOut))") + ":\n" + given.joined(separator: "\n")
}

/// The items `conversationExcerpt` reads, each with its line, in order:
/// those after `after` that say something, and with `after`, not notices.
package func excerptLines(_ items: [SessionItem], after: Int = 0) -> [(item: SessionItem, line: String)] {
  items.compactMap { item in
    guard item.sequence > after else { return nil }
    if after > 0, case .notice = item.content { return nil }
    return transcriptLine(item, toolOutput: 2_000, toolOutputTail: true).map { (item: item, line: $0) }
  }
}

/// What a native session that has the items up to `after` missed, by the
/// excerpt's lines: notices alone are nothing it needs to be handed.
func missedLines(_ items: [SessionItem], after: Int) -> [(item: SessionItem, line: String)] {
  excerptLines(items, after: after).filter { if case .notice = $0.item.content { false } else { true } }
}

/// Sequence numbers as ranges: `#3–#9, #12`.
private func ranges(_ numbers: [Int]) -> String {
  var parts: [String] = []
  var start: Int?, end = 0
  for number in numbers.sorted() {
    if start != nil, number == end + 1 {
      end = number
      continue
    }
    if let first = start { parts.append(first == end ? "#\(first)" : "#\(first)–#\(end)") }
    start = number
    end = number
  }
  if let first = start { parts.append(first == end ? "#\(first)" : "#\(first)–#\(end)") }
  return parts.joined(separator: ", ")
}
