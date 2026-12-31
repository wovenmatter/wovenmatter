import WovenProtocol

/// Threads deleted while the app runs, here or on another machine: what still shows one lets it go.
/// The library may hold one a while longer.
struct DeletedChannelThreads: Equatable {
    /// Who says which threads a channel has. Its runtime knows first; the library learns it later.
    enum Source { case library, runtime }
    private struct Deletion: Equatable {
        /// The place of the read that told, in the order of all (`ChannelReads`).
        let asked: Int
        let source: Source
    }

    private var channels: [String: [Int: Deletion]] = [:]

    func contains(_ conversationID: Int, in channelID: String) -> Bool { channels[channelID]?[conversationID] != nil }

    func contains(_ target: ChannelTarget) -> Bool {
        target.conversationID.map { contains($0, in: target.channelID) } ?? false
    }

    /// `source` listed a channel's threads. Of those `known` when it was asked, what it no longer has
    /// was deleted. What it has is back when it was asked after the deletion was told, except where
    /// the runtime told of it and only the library, which may be behind, still has it.
    mutating func listed(_ ids: Set<Int>, known: Set<Int>, in channelID: String, asked: Int, by source: Source) {
        var deletions = channels[channelID] ?? [:]
        for id in ids {
            if let deletion = deletions[id], asked > deletion.asked, source == .runtime || deletion.source == .library { deletions[id] = nil }
        }
        for id in known.subtracting(ids) where deletions[id] == nil || (source == .runtime && deletions[id]?.source == .library) {
            deletions[id] = Deletion(asked: asked, source: source)
        }
        channels[channelID] = deletions.isEmpty ? nil : deletions
    }

    /// A channel's threads without its deleted ones.
    func left(of threads: [ChannelThread], in channelID: String) -> [ChannelThread] {
        guard let gone = channels[channelID] else { return threads }
        return threads.filter { gone[$0.conversationId] == nil }
    }

    /// The chat of a channel that `conversationID` names, while it can be opened: nothing of a
    /// channel that is not in `channels`, and no deleted thread.
    func openableChat(channelID: String, conversationID: Int?, channels: [ChannelSummary], chats: [SavedChannelChat]) -> SavedChannelChat? {
        guard let conversationID, !contains(conversationID, in: channelID), channels.contains(where: { $0.id == channelID }) else { return nil }
        return chats.first { $0.channelID == channelID && $0.conversationID == conversationID }
    }
}
