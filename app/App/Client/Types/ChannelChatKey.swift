import Foundation

/// A channel's main chat or thread, whichever machine it is on: the session it is
/// saved under is another once the channel has moved, the channel and conversation stay.
struct ChannelChatKey: Hashable, Sendable {
    let channelID: String
    let conversationID: Int

    init(channelID: String, conversationID: Int) {
        self.channelID = channelID
        self.conversationID = conversationID
    }

    /// The chat a channel's session id names (`channel:<host>:<channel>:<conversation>`), or nil for another's.
    init?(sessionID: String) {
        let parts = sessionID.split(separator: ":")
        guard sessionID.hasPrefix("channel:"), parts.count > 3, let conversation = parts.last.flatMap({ Int($0) }) else { return nil }
        self.init(channelID: String(parts[parts.count - 2]), conversationID: conversation)
    }

    /// The sessions each channel chat started that are not archived, in the order given.
    static func sessions(_ conversations: [WorkspaceConversationRecord]) -> [Self: [WorkspaceConversationRecord]] {
        var found: [Self: [WorkspaceConversationRecord]] = [:]
        for conversation in conversations where !conversation.isArchived {
            if let key = conversation.managerID.flatMap(Self.init(sessionID:)) { found[key, default: []].append(conversation) }
        }
        return found
    }

    /// The sessions channels started whose card says where they stand while their machine can be
    /// reached, archived ones too, each with its machine. A deleted one is not among them.
    static func standing(_ conversations: [WorkspaceConversationRecord]) -> [String: String] {
        var found: [String: String] = [:]
        for conversation in conversations where conversation.managerID.flatMap(Self.init(sessionID:)) != nil
            && SubagentStatus(conversation, reachable: true) != nil { found[conversation.id] = conversation.machineID }
        return found
    }
}
