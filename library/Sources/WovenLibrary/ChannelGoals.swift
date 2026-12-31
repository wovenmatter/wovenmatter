import Foundation

extension Library {
  /// Whether a session started from the channel's chat `conversationID` that wakes it still owes it a report.
  /// The chat's goal waits for it. A session whose own chat is gone reports to the chat
  /// `channelChatSession` names (`Subagents`), so that one waits for it.
  public func channelChatAwaitsReport(channelID: String, conversationID: Int) async throws -> Bool {
    guard let chat = try await channelChatSession(channelID: channelID, conversationID: conversationID, unsaved: true) else { return false }
    // As the channel's sessions, whose asks are its messages: a thread just begun is not saved as its chat yet.
    var children = try await subagents(of: chat, waking: true, includingIndependent: true).map { (id: $0.session.id, goneAt: Int64(0)) }
    for child in try await channelsLeftBehind() where child.channelID == channelID {
      if try await channelChatSession(channelID: channelID, conversationID: child.conversationID) == chat {
        children.append((child.sessionID, child.goneAt))
      }
    }
    return try await subagents(children, ofChannel: channelID, reportsIn: chat).contains { $0.session.wakesParent && $0.owes }
  }
}
