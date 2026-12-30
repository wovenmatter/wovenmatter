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
        print("Recents tests passed.")
    }
}
