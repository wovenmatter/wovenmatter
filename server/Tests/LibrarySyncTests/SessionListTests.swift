import Foundation
import Testing
@testable import WovenLibrary
import WovenProtocol

@Test func sessionListShowsTheLastMessageAndIsUnreadOnlyAfterSomethingNotThePersonsOwn() async throws {
  let library = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-list-\(UUID().uuidString)"), machineName: "a")
  let session = try await library.createSession(runtime: .codex, title: "Chat")
  let start = Date()
  func listed() async throws -> Session { try #require(try await library.sessions().first { $0.id == session.id }) }

  _ = try await library.appendItem(sessionID: session.id, content: .userMessage(text: "Hello\n  there"), createdAt: start)
  #expect(try await listed().unread == false)
  #expect(try await listed().preview == "Hello there")

  _ = try await library.appendItem(sessionID: session.id, content: .assistantMessage(text: "Hi"),
                                   createdAt: start.addingTimeInterval(1))
  _ = try await library.appendItem(sessionID: session.id, content: .toolCall(ToolCall(name: "echo", input: "{}")),
                                   createdAt: start.addingTimeInterval(2))
  let answered = try await listed()
  #expect(answered.unread && answered.preview == "Hi")
  // The work in a turn does not move the chat.
  #expect(abs(answered.lastActivityAt.timeIntervalSince(start)) < 0.01)

  #expect(try await library.updateSession(session.id, read: true).unread == false)
  // A turn's end, which no view draws, moves the chat but does not mark it unread.
  _ = try await library.appendItem(sessionID: session.id, content: .notice(Notice(kind: .turnEnded, text: "")),
                                   createdAt: start.addingTimeInterval(3))
  let ended = try await listed()
  #expect(!ended.unread && abs(ended.lastActivityAt.timeIntervalSince(start.addingTimeInterval(3))) < 0.01)
  _ = try await library.appendItem(sessionID: session.id, content: .assistantMessage(text: "More"),
                                   createdAt: start.addingTimeInterval(4))
  let more = try await listed()
  #expect(more.unread && abs(more.lastActivityAt.timeIntervalSince(start.addingTimeInterval(3))) < 0.01)
}

@Test func chatsMoveUpOnlyWhenThePersonSendsOrATurnEnds() async throws {
  let library = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-order-\(UUID().uuidString)"), machineName: "a")
  let first = try await library.createSession(runtime: .codex, title: "First")
  let second = try await library.createSession(runtime: .claudeCode, title: "Second")
  let start = Date().addingTimeInterval(10)
  func order() async throws -> [String] {
    try await library.sessions().map(\.id).filter { $0 == first.id || $0 == second.id }
  }
  func add(_ session: Session, _ content: ItemContent, at seconds: Double) async throws {
    _ = try await library.appendItem(sessionID: session.id, content: content, createdAt: start.addingTimeInterval(seconds))
  }

  try await add(first, .userMessage(text: "One"), at: 0)
  try await add(second, .userMessage(text: "Two"), at: 1)
  #expect(try await order() == [second.id, first.id])

  // Both run: their notes and tool calls move neither.
  try await add(first, .assistantMessage(text: "Checking."), at: 2)
  try await add(first, .toolCall(ToolCall(name: "echo", input: "{}")), at: 3)
  try await add(second, .assistantMessage(text: "Looking."), at: 4)
  try await add(second, .toolCall(ToolCall(name: "echo", input: "{}")), at: 5)
  #expect(try await order() == [second.id, first.id])

  // The first finishes and moves up; the second, stopped, then passes it.
  try await add(first, .assistantMessage(text: "Done."), at: 6)
  try await add(first, .notice(Notice(kind: .turnEnded, text: "")), at: 6.1)
  #expect(try await order() == [first.id, second.id])
  try await add(second, .notice(Notice(kind: .turnEnded, text: "stopped")), at: 7)
  #expect(try await order() == [second.id, first.id])

  // A new message moves its chat up at once.
  try await add(first, .userMessage(text: "Again"), at: 8)
  #expect(try await order() == [first.id, second.id])

  // A turn cut short when its server stopped ends it too.
  try await add(second, .userMessage(text: "Retry"), at: 9)
  try await add(first, .notice(Notice(kind: .interrupted, text: "The server stopped.")), at: 10)
  #expect(try await order() == [first.id, second.id])

  // A channel chat saves no turn ends, so its newest item counts.
  let channels = try await library.createSession(runtime: .channels, title: "Ada")
  _ = try await library.appendItem(sessionID: channels.id, content: .userMessage(text: "Hi"), createdAt: start.addingTimeInterval(11))
  _ = try await library.appendItem(sessionID: channels.id, content: .assistantMessage(text: "Hello"),
                                   createdAt: start.addingTimeInterval(12))
  let channel = try #require(try await library.sessions().first { $0.id == channels.id })
  #expect(abs(channel.lastActivityAt.timeIntervalSince(start.addingTimeInterval(12))) < 0.01)
}

@Test func aSettledSessionComesBackWithTheNextShownItem() async throws {
  let library = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-settle-\(UUID().uuidString)"), machineName: "a")
  let empty = try await library.createSession(runtime: .codex, title: "Empty")
  #expect(try await library.updateSession(empty.id, settled: true).settled)
  let session = try await library.createSession(runtime: .codex, title: "Chat")
  let start = Date()
  func listed() async throws -> Session { try #require(try await library.sessions().first { $0.id == session.id }) }

  _ = try await library.appendItem(sessionID: session.id, content: .assistantMessage(text: "Done"), createdAt: start)
  #expect(try await listed().settled == false)
  let settled = try await library.updateSession(session.id, settled: true)
  // Settling leaves whether it was read alone.
  #expect(settled.settled && settled.unread)
  // A turn's end, which no view draws, leaves it settled.
  _ = try await library.appendItem(sessionID: session.id, content: .notice(Notice(kind: .turnEnded, text: "")),
                                   createdAt: start.addingTimeInterval(1))
  #expect(try await listed().settled)
  _ = try await library.appendItem(sessionID: session.id, content: .userMessage(text: "One more thing"),
                                   createdAt: start.addingTimeInterval(2))
  #expect(try await listed().settled == false)
  _ = try await library.updateSession(session.id, settled: true)
  #expect(try await library.updateSession(session.id, settled: false).settled == false)
}

@Test func aPinInTheInboxIsApartFromAPinInAProjectAndGoesWhenSettled() async throws {
  let library = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-inbox-pins-\(UUID().uuidString)"), machineName: "a")
  let chat = try await library.createSession(runtime: .codex, title: "Chat")
  let other = try await library.createSession(runtime: .codex, title: "Other")

  // Each pin leaves the other alone.
  #expect(try await library.updateSession(chat.id, pinned: true).inboxPinOrder == 0)
  let inbox = try await library.updateSession(other.id, inboxPinned: true)
  #expect(inbox.inboxPinOrder > 0 && !inbox.pinned)

  // Settling unpins it in the Inbox alone, and un-settling does not pin it again.
  #expect(try await library.updateSession(chat.id, inboxPinned: true).inboxPinOrder > 0)
  #expect(try await library.updateSession(chat.id, inboxPinOrder: 2).inboxPinOrder == 2)
  let settled = try await library.updateSession(chat.id, settled: true)
  #expect(settled.settled && settled.inboxPinOrder == 0 && settled.pinned)
  // A move that comes after it was settled does not pin it.
  #expect(try await library.updateSession(chat.id, inboxPinOrder: 3).inboxPinOrder == 0)
  #expect(try await library.updateSession(chat.id, settled: false).inboxPinOrder == 0)

  // Pinning a settled one brings it back.
  _ = try await library.updateSession(chat.id, settled: true)
  let pinnedAgain = try await library.updateSession(chat.id, inboxPinned: true)
  #expect(!pinnedAgain.settled && pinnedAgain.inboxPinOrder > 0)
  let unpinned = try await library.updateSession(chat.id, inboxPinned: false)
  #expect(unpinned.inboxPinOrder == 0 && unpinned.pinned)
}

@Test func aPinGoesAfterThePinnedAndMovesOnlyWhenMoved() async throws {
  let library = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-pins-\(UUID().uuidString)"), machineName: "a")
  let first = try await library.createSession(runtime: .codex, title: "First")
  let second = try await library.createSession(runtime: .codex, title: "Second")
  let pinnedFirst = try await library.updateSession(first.id, pinned: true).pinOrder
  let pinnedSecond = try await library.updateSession(second.id, pinned: true).pinOrder
  #expect(pinnedFirst > 0 && pinnedSecond > pinnedFirst)

  // New activity and pinning again leave it in place; a move or unpinning changes it.
  _ = try await library.appendItem(sessionID: first.id, content: .userMessage(text: "Hi"), createdAt: Date())
  #expect(try await library.updateSession(first.id, pinned: true).pinOrder == pinnedFirst)
  #expect(try await library.updateSession(first.id, pinOrder: 2).pinOrder == 2)
  #expect(try await library.updateSession(first.id, pinned: false).pinned == false)

  let note = try await library.createArtifact(kind: .note, title: "Note", projectID: nil, body: nil).artifact
  let pinnedNote = try await library.updateArtifact(note.id, pinned: true).pinOrder
  #expect(pinnedNote > 0)
  #expect(try await library.updateArtifact(note.id, pinned: true).pinOrder == pinnedNote)
  #expect(try await library.updateArtifact(note.id, pinOrder: 1).pinOrder == 1)
  #expect(try await library.updateArtifact(note.id, pinned: false).pinned == false)
}

@Test func startingWorkInAnotherFolderBringsASettledChatBackEvenWithoutANewerTimestamp() async throws {
  let library = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-resume-\(UUID().uuidString)"), machineName: "a")
  let folder = try await library.createFolder(name: "Project", path: "/project")
  let chat = try await library.createSession(runtime: .codex, title: "Chat")
  let time = Date()
  _ = try await library.appendItem(sessionID: chat.id, content: .userMessage(text: "First"), createdAt: time)
  let settled = try await library.updateSession(chat.id, settled: true)
  let moved = try await library.updateSession(chat.id, folderID: folder.id)
  #expect(moved.settled && moved.settledOrder == settled.settledOrder)

  _ = try await library.appendItem(sessionID: chat.id, content: .userMessage(text: "Again"), createdAt: time,
                                   beginningTurn: .message(after: 1))
  #expect(try await library.session(chat.id)?.settled == false)
  _ = try await library.appendItem(sessionID: chat.id, content: .notice(Notice(kind: .turnEnded, text: "")), endingTurn: true)
  #expect(try await library.session(chat.id)?.settled == false)

  // A turn the runtime starts itself need not save a message.
  _ = try await library.updateSession(chat.id, settled: true)
  try await library.setTurnRunning(chat.id, true)
  try await library.setTurnRunning(chat.id, false)
  #expect(try await library.session(chat.id)?.settled == false)
}

@Test func aSessionsReportIsNoPreviewInAChatOrAChannel() async throws {
  let library = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-list-\(UUID().uuidString)"), machineName: "a")
  let started = ItemAuthor(channelID: nil, name: "Tests", sessionID: "s-1", source: .subagent, outcome: .finished)
  let report = "This message is from Woven Matter, not the person: the sessions you started report."

  // A chat saves the report as a notice.
  let session = try await library.createSession(runtime: .codex, title: "Chat")
  _ = try await library.appendItem(sessionID: session.id, content: .assistantMessage(text: "Started."))
  _ = try await library.appendItem(sessionID: session.id, content: .notice(Notice(kind: .subagentReport, text: "“Tests” finished.")), author: started)
  #expect(try await library.session(session.id)?.preview == "Started.")

  // A channel has it as a message from the session.
  let chat = ChannelMirror.Chat(sessionID: "channel:a:c:1", channelID: "c", conversationID: 1, kind: .main,
                                parentConversationID: nil, title: "Ada", pinned: false, createdAt: Date())
  var said = 0
  func preview(after text: String, from author: ItemAuthor? = nil, isReply: Bool = false) async throws -> String? {
    said += 1
    try await library.saveChannelMirror(ChannelMirror(channel: nil, chats: [chat], items: [.init(
      id: "\(chat.sessionID):\(said)", sessionID: chat.sessionID, content: isReply ? .assistantMessage(text: text) : .userMessage(text: text),
      author: author, createdAt: Date())], checkpoint: "channel:c", upTo: Int64(said)))
    return try await library.session(chat.sessionID)?.preview
  }
  #expect(try await preview(after: report, from: started) == nil)
  #expect(try await preview(after: "Started.", isReply: true) == "Started.")
  #expect(try await preview(after: report, from: started) == "Started.")
  // Another channel's message shows without the line that names it, however long its names are.
  let line = "[Message from channel \"\(String(repeating: "A", count: 80))\" (id \(UUID().uuidString)) in its thread “[x] \(String(repeating: "t", count: 196))” (conversation 4)]\n"
  let ada = ItemAuthor(channelID: "a-1", name: "Ada")
  #expect(try await preview(after: line + "Look [here]\n" + String(repeating: "x", count: 300), from: ada)
    == "Look [here] " + String(repeating: "x", count: 188))
  #expect(try await preview(after: "Plain words", from: ada) == "Plain words")
  let lineInName = "[Message from channel \"Ops]\nTeam\" (id a-1) in its main chat (conversation 1)]\n"
  #expect(try await preview(after: lineInName + "Hello", from: ada) == "Hello")
  // A chat that is no channel's shows what a channel sent it, word for word.
  let words = "[Message from support]\nPlease include the log."
  for text in [words, lineInName + "Hello"] {
    _ = try await library.appendItem(sessionID: session.id, content: .userMessage(text: text), author: ada)
    #expect(try await library.session(session.id)?.preview == text.replacing("\n", with: " "))
  }
  #expect(try await preview(after: words, from: ada) == words.replacing("\n", with: " "))
  // The person's own words stay, and so do a channel's in its reply.
  #expect(try await preview(after: "[Message from me]\nHello") == "[Message from me] Hello")
  #expect(try await preview(after: "[Message from me]\nHello", from: ada, isReply: true) == "[Message from me] Hello")
  // What the session itself says shows, whatever its words.
  #expect(try await preview(after: report, from: ItemAuthor(channelID: nil, name: "Tests", sessionID: "s-1")) == report)
}

@Test func onlyTheChatsWrittenSinceAreNamed() async throws {
  let library = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-changed-\(UUID().uuidString)"), machineName: "a")
  let first = try await library.createSession(runtime: .codex, title: "First")
  let second = try await library.createSession(runtime: .claudeCode, title: "Second")
  _ = try await library.appendItem(sessionID: first.id, content: .userMessage(text: "One"))

  let read = library.changed
  #expect(try await library.sessionsChanged(after: read, limit: 8) == [])
  _ = try await library.appendItem(sessionID: second.id, content: .userMessage(text: "Two"))
  _ = try await library.appendItem(sessionID: second.id, content: .assistantMessage(text: "Three"))
  #expect(try await library.sessionsChanged(after: read, limit: 8) == [second.id])
  _ = try await library.updateSession(first.id, pinned: true)
  #expect(try await library.sessionsChanged(after: read, limit: 8).map(Set.init) == [first.id, second.id])
  #expect(try await library.sessionsChanged(after: read, limit: 2)?.count == 2)
  // More than were asked for: none are named.
  #expect(try await library.sessionsChanged(after: read, limit: 1) == nil)

  // A chat's generated title and its rename are two rows, and one chat of the limit.
  let titled = library.changed
  try await library.setAutomaticTitle("Generated", for: first.id)
  _ = try await library.updateSession(first.id, title: "Renamed")
  #expect(try await library.tablesChanged(after: titled) == ["session_titles"])
  #expect(try await library.sessionsChanged(after: titled, limit: 1) == [first.id])
  try await library.setAutomaticTitle("Generated", for: second.id)
  #expect(try await library.sessionsChanged(after: titled, limit: 2).map(Set.init) == [first.id, second.id])
  #expect(try await library.sessionsChanged(after: titled, limit: 1) == nil)

  let linked = library.changed
  _ = try await library.linkPullRequest(sessionID: first.id, kind: .pullRequest, repository: "example/project", number: 1,
                                        url: "https://github.com/example/project/pull/1", watching: false)
  #expect(try await library.sessionsChanged(after: linked, limit: 8) == [first.id])

  // Asked as they change, so it reads what changed and never a whole table.
  let plan = try await library.read { db in
    try db.query("EXPLAIN QUERY PLAN " + Library.changedSessions, [.integer(0), .integer(9)]).compactMap { $0.text("detail") }
  }
  for table in ["session_items", "sessions", "session_titles", "pull_requests"] {
    #expect(plan.contains { $0.hasPrefix("SEARCH \(table) USING") && $0.contains("\(table)_changed") }, "\(plan)")
    #expect(!plan.contains { $0.hasPrefix("SCAN \(table) ") }, "\(plan)")
  }
}
