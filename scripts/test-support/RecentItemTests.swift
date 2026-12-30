import Foundation
import WovenProtocol

/// What the sidebar's Recents lists: channel chats take their place among the chats and notes.
@main
struct RecentItemTests {
    static func main() {
        func at(_ minute: Int) -> Date { Date(timeIntervalSince1970: Double(minute) * 60) }
        func chat(_ id: String, _ minute: Int, quiet: Bool = false) -> WorkspaceConversationRecord {
            WorkspaceConversationRecord(id: id, machineID: "m", runtime: .codex, runtimeName: "Codex", title: id,
                                        listedUnread: false, lastMessageAt: at(minute), pinOrder: 0, isArchived: false,
                                        activity: .idle, isQuiet: quiet)
        }
        func channelChat(_ id: String, _ minute: Int, thread: Int? = nil, hasMessages: Bool = true,
                         settled: Bool = false) -> ChannelChatSummary {
            ChannelChatSummary(sessionID: id, target: ChannelTarget(machineID: "m", channelID: "c", conversationID: thread),
                               kind: thread == nil ? .main : .thread, title: id, channelName: "c", preview: nil,
                               lastActivityAt: at(minute), unread: false, hasMessages: hasMessages, isPinned: false,
                               settledOrder: settled ? "1" : nil, inboxPinOrder: 0)
        }
        func note(_ id: String, _ minute: Int) -> WorkspaceNoteRecord {
            WorkspaceNoteRecord(id: id, title: id, kind: .note, pinOrder: 0, updatedAt: at(minute))
        }
        func recents(_ chats: [WorkspaceConversationRecord], _ channelChats: [ChannelChatSummary],
                     _ notes: [WorkspaceNoteRecord] = [], limit: Int = 50) -> [String] {
            RecentItem.newest(conversations: chats, channelChats: channelChats, notes: notes, limit: limit).map(\.id)
        }

        // Newest first across all of them, a main chat and its threads each by their own last message.
        precondition(recents([chat("a", 5), chat("b", 1)], [channelChat("main", 2), channelChat("thread", 4, thread: 7)], [note("n", 3)])
            == ["conversation:a", "channel:thread", "note:n", "channel:main", "conversation:b"])
        // The limit counts them together, and what Recents leaves out takes no place in it.
        precondition(recents([chat("quiet", 9, quiet: true), chat("a", 5), chat("b", 1)],
                             [channelChat("empty", 8, hasMessages: false), channelChat("main", 4)], limit: 2)
            == ["conversation:a", "channel:main"])
        // A settled channel chat stays, as a settled chat does.
        precondition(recents([], [channelChat("main", 1, settled: true)]) == ["channel:main"])

        func channel(_ id: String, name: String? = nil) -> ChannelSummary {
            ChannelSummary(id: id, name: name ?? id, machineID: "m", createdAt: at(0), profileId: nil, profileName: nil,
                           defaultProfile: false, modelStatus: nil)
        }
        func saved(_ id: String, _ channelID: String, thread: Int? = nil) -> SavedChannelChat {
            SavedChannelChat(session: Session(id: id, machineID: "m", runtime: .channels, title: id, folderID: nil, archived: false,
                                              goal: nil, createdAt: at(0), lastActivityAt: at(0)),
                             channelID: channelID, conversationID: thread ?? 1, kind: thread == nil ? .main : .thread,
                             parentConversationID: nil)
        }
        func thread(_ id: Int, pinned: Bool) -> ChannelThread {
            ChannelThread(conversationId: id, parentConversationId: nil, forkedAt: nil, title: nil, createdAt: at(0), isPinned: pinned)
        }
        var list = ChannelChatList()
        let kept = [saved("main", "c"), saved("thread", "c", thread: 7)]
        // A deleted channel's chats, which the library still holds, take no place in Recents.
        let shown = list.summaries(chats: [saved("gone", "deleted")] + kept, records: [chat("gone", 9), chat("main", 2), chat("thread", 1)],
                                   channels: [channel("c", name: "Cleo")], threads: [:])
        precondition(shown.map(\.sessionID) == ["main", "thread"] && shown.map(\.title) == ["Cleo", "thread"])
        precondition(recents([chat("a", 0)], shown, limit: 3) == ["channel:main", "channel:thread", "conversation:a"])

        // Asked again with nothing changed, the list is the one already made; a change makes it again.
        func summaries(name: String = "Cleo", threads: [String: [ChannelThread]] = [:]) -> [ChannelChatSummary] {
            list.summaries(chats: kept, records: [chat("main", 2), chat("thread", 1)], channels: [channel("c", name: name)], threads: threads)
        }
        func storage(_ values: [ChannelChatSummary]) -> UnsafeRawPointer? { values.withUnsafeBytes(\.baseAddress) }
        let first = summaries()
        precondition(storage(summaries()) == storage(first))
        precondition(summaries(name: "Renamed").map(\.channelName) == ["Renamed", "Renamed"])
        // A thread's pin is the one its channel's runtime lists, before the library has it.
        precondition(summaries().last?.isPinned == false)
        precondition(summaries(threads: ["c": [thread(7, pinned: true)]]).last?.isPinned == true)

        // The row of the open chat stays selected beside the main chat, and once its channel moved.
        let row = ChannelTarget(machineID: "m", channelID: "c", conversationID: 7)
        precondition(ChannelTarget(machineID: "m", channelID: "c", conversationID: 7, showsThreadBesideMain: true).isSameChat(as: row))
        precondition(ChannelTarget(machineID: "other", channelID: "c", conversationID: 7).isSameChat(as: row))
        precondition(!ChannelTarget(machineID: "m", channelID: "c").isSameChat(as: row))
        precondition(!ChannelTarget(machineID: "m", channelID: "d", conversationID: 7).isSameChat(as: row))
        print("Recents tests passed.")
    }
}
