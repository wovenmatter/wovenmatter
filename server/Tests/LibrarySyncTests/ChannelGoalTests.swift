import Foundation
import Testing
import WovenLibrary
import WovenProtocol

/// A chat's goal waits for the sessions that chat started, until each has reported: also for one whose
/// thread is gone, in the main chat that takes its report now.
@Test func aChannelChatAwaitsTheReportsOfItsOwnSessions() async throws {
  let library = try await Library.open(
    folder: FileManager.default.temporaryDirectory.appendingPathComponent("woven-channel-goal-\(UUID().uuidString)"), machineName: "Studio")
  let ada = ChannelMirror.Channel(id: "b1", name: "Ada", trashed: false, createdAt: Date())
  let host = "channel:\(library.machineID):b1"
  let main = ChannelMirror.Chat(sessionID: "\(host):1", channelID: "b1", conversationID: 1, kind: .main, parentConversationID: nil,
                                title: "Ada", pinned: false, createdAt: Date())
  func save(deleted: [ChannelMirror.DeletedThread] = []) async throws {
    try await library.saveChannelMirror(ChannelMirror(channel: ada, chats: [main], deletedThreads: deleted, items: [],
                                                      checkpoint: "channel:b1", upTo: 0))
  }
  func awaits(_ conversationID: Int) async throws -> Bool {
    try await library.channelChatAwaitsReport(channelID: "b1", conversationID: conversationID)
  }
  try await save()
  #expect(try await !awaits(1))

  // A thread not saved yet starts one that wakes it, and one that does not.
  let author = ItemAuthor(channelID: "b1", name: "Ada", channelConversation: ChannelConversation(id: 7))
  func ask(_ session: Session, _ text: String) async throws {
    _ = try await library.appendItem(sessionID: session.id, content: .userMessage(text: text), author: author)
  }
  let quiet = try await library.createSession(runtime: .codex, title: "Quiet", parentID: "\(host):7", independent: true)
  try await ask(quiet, "Look around.")
  #expect(try await !awaits(7))
  let build = try await library.createSession(runtime: .codex, title: "Build", parentID: "\(host):7", independent: true, wakesParent: true)
  try await ask(build, "Build it.")
  #expect(try await awaits(7))
  #expect(try await !awaits(1))

  // Its turn ends, and the thread is told.
  let end = try await library.appendItem(sessionID: build.id, content: .notice(Notice(kind: .turnEnded, text: "")))
  #expect(try await awaits(7))
  var report = Notice(kind: .subagentReport, text: "“Build” finished.")
  report.subagents = [SubagentMark(sessionID: build.id, outcome: .finished, through: end.sequence)]
  _ = try await library.createSession(id: "\(host):7", runtime: .channels, title: "Mapping")
  _ = try await library.appendItem(sessionID: "\(host):7", content: .notice(report))
  #expect(try await !awaits(7))

  // Asked again, and its thread deleted: the main chat hears of it, so that one waits.
  try await Task.sleep(for: .milliseconds(5))
  try await ask(build, "Once more.")
  #expect(try await awaits(7))
  #expect(try await !awaits(1))
  try await save(deleted: [.init(channelID: "b1", conversationID: 7, deletedAt: Date())])
  #expect(try await awaits(1))
}
