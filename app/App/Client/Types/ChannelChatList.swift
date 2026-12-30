import WovenProtocol

/// Every channel's main chat and own threads, newest first. Kept until what it is made from
/// changes: Recents, the Inbox and its count each ask for it whenever they draw.
struct ChannelChatList {
    private struct Source: Equatable {
        let chats: [SavedChannelChat]
        let records: [WorkspaceConversationRecord]
        let channels: [ChannelSummary]
        let threads: [String: [ChannelThread]]
        let deleted: DeletedChannelThreads
    }

    private var made: (source: Source, summaries: [ChannelChatSummary])?

    /// `channels` are those listed now, so a deleted one's chats, which stay in the library, are
    /// left out, also while a machine's channels are being read. `threads` are those their
    /// channel's runtime lists, whose pins the library learns later. Those `deleted` are left out.
    mutating func summaries(chats: [SavedChannelChat], records: [WorkspaceConversationRecord], channels: [ChannelSummary],
                            threads: [String: [ChannelThread]], deleted: DeletedChannelThreads) -> [ChannelChatSummary] {
        let source = Source(chats: chats, records: records, channels: channels, threads: threads, deleted: deleted)
        let summaries = if let made, made.source == source { made.summaries } else { Self.make(source) }
        // Equal but rebuilt: keep the new arrays, so the next check is a quick identity match.
        made = (source, summaries)
        return summaries
    }

    private static func make(_ source: Source) -> [ChannelChatSummary] {
        let names = Dictionary(source.channels.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let records = Dictionary(source.records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pins = source.threads.mapValues { threads in
            Dictionary(threads.map { ($0.conversationId, $0.isPinned) }, uniquingKeysWith: { first, _ in first })
        }
        return source.chats.compactMap { chat -> ChannelChatSummary? in
            guard let record = records[chat.session.id], let channelName = names[chat.channelID] else { return nil }
            let target = ChannelTarget(machineID: chat.session.machineID, channelID: chat.channelID,
                                       conversationID: chat.kind == .thread ? chat.conversationID : nil)
            guard !source.deleted.contains(target) else { return nil }
            return ChannelChatSummary(
                sessionID: record.id, target: target, kind: chat.kind, title: chat.kind == .main ? channelName : record.title,
                channelName: channelName, preview: record.lastMessagePreview,
                lastActivityAt: record.lastMessageAt ?? chat.session.lastActivityAt, unread: record.unread,
                hasMessages: record.hasMessages, isPinned: pins[chat.channelID]?[chat.conversationID] ?? record.isPinned,
                settledOrder: record.settledOrder, inboxPinOrder: record.inboxPinOrder)
        }
        .sorted { ($0.lastActivityAt, $0.sessionID) > ($1.lastActivityAt, $1.sessionID) }
    }
}
