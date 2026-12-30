import WovenProtocol

/// Threads deleted while the app runs, here or on another machine: what still shows one lets it go.
/// The library, and a list read before the deletion, may hold one a while longer.
struct DeletedChannelThreads: Equatable {
    private var conversations: [String: Set<Int>] = [:]

    func contains(_ conversationID: Int, in channelID: String) -> Bool {
        conversations[channelID]?.contains(conversationID) == true
    }

    func contains(_ target: ChannelTarget) -> Bool {
        target.conversationID.map { contains($0, in: target.channelID) } ?? false
    }

    mutating func insert(_ gone: Set<Int>, in channelID: String) {
        conversations[channelID, default: []].formUnion(gone)
    }

    /// A channel's threads without its deleted ones.
    func left(of threads: [ChannelThread], in channelID: String) -> [ChannelThread] {
        guard let gone = conversations[channelID] else { return threads }
        return threads.filter { !gone.contains($0.conversationId) }
    }

    /// The chat of a channel that `conversationID` names, while it can be opened: nothing of a
    /// channel that is not in `channels`, and no deleted thread.
    func openableChat(channelID: String, conversationID: Int?, channels: [ChannelSummary], chats: [SavedChannelChat]) -> SavedChannelChat? {
        guard let conversationID, !contains(conversationID, in: channelID), channels.contains(where: { $0.id == channelID }) else { return nil }
        return chats.first { $0.channelID == channelID && $0.conversationID == conversationID }
    }
}
