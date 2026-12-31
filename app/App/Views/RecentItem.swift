import Foundation

/// One row of the sidebar's Recents: a chat, a channel's main chat or thread, or a note.
enum RecentItem: Identifiable {
    case conversation(WorkspaceConversationRecord)
    case channel(ChannelChatSummary)
    case note(WorkspaceNoteRecord)

    /// The newest chats, channel chats and notes. Quiet subagents and channel chats with no
    /// message yet, as chats with none, are left out before the limit counts.
    static func newest(conversations: [WorkspaceConversationRecord], channelChats: [ChannelChatSummary],
                       notes: [WorkspaceNoteRecord], limit: Int = 50) -> [RecentItem] {
        let items = conversations.filter { !$0.isQuiet }.map(RecentItem.conversation)
            + channelChats.filter(\.hasMessages).map(RecentItem.channel)
            + notes.map(RecentItem.note)
        return Array(items.sorted { $0.ranksBefore($1) }.prefix(limit))
    }

    var id: String {
        switch self {
        case .conversation(let value): "conversation:\(value.id)"
        case .channel(let value): "channel:\(value.sessionID)"
        case .note(let value): "note:\(value.id)"
        }
    }

    var activityTimestamp: Date {
        let timestamp: Date? = switch self {
        case .conversation(let conversation): conversation.lastMessageAt
        case .channel(let chat): chat.lastActivityAt
        case .note(let note): note.updatedAt ?? note.createdAt
        }
        return timestamp ?? .distantPast
    }

    func ranksBefore(_ other: RecentItem) -> Bool {
        if activityTimestamp != other.activityTimestamp {
            return activityTimestamp > other.activityTimestamp
        }
        return id > other.id
    }
}
